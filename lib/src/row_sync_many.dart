part of 'row_sync.dart';

/// The same rules as for one row, with what they look up read for many rows
/// at once. A book is a hundred thousand rows: asking the database a dozen
/// times for each, over to its isolate and back, took minutes.
extension _Many on RowSync {
  /// Which of [values] a query names, passed as one argument.
  static const _among = 'IN (SELECT value FROM json_each(?))';

  Future<Map<String, Map<String, Object?>>> _rowsOf(
    SyncedTable table,
    Iterable<String> uids,
  ) async => {
    for (final row in await _select(
      'SELECT *, ${q(table.uid)} AS sync_uid FROM ${q(table.name)} '
      'WHERE ${q(table.uid)} $_among',
      [
        jsonEncode([...uids]),
      ],
    ))
      row.read<String>('sync_uid'): row.data,
  };

  Future<Map<String, String>> _scopesOfSynced(
    String table,
    Iterable<String> uids,
  ) async => {
    for (final row in await _select(
      'SELECT uid, scope FROM sync_rows WHERE tbl = ? AND uid $_among',
      [
        table,
        jsonEncode([...uids]),
      ],
    ))
      row.read<String>('uid'): row.read<String>('scope'),
  };

  Future<Set<String>> _buriedAmong(String table, Iterable<String> uids) async =>
      {
        for (final row in await _select(
          'SELECT uid FROM sync_tombstones WHERE tbl = ? AND uid $_among',
          [
            table,
            jsonEncode([...uids]),
          ],
        ))
          row.read<String>('uid'),
      };

  Future<Map<String, Map<String, Hlc>>> _clocksOf(
    String table,
    Iterable<String> uids,
  ) async {
    final clocks = <String, Map<String, Hlc>>{};
    for (final row in await _select(
      'SELECT uid, col, hlc FROM sync_clocks WHERE tbl = ? AND uid $_among',
      [
        table,
        jsonEncode([...uids]),
      ],
    )) {
      (clocks[row.read<String>('uid')] ??= {})[row.read<String>('col')] =
          Hlc.parse(row.read<String>('hlc'));
    }
    return clocks;
  }

  /// [SyncedTable.localWhen]'s columns that stay here, by row.
  Future<Map<String, Set<String>>> _keptHereOf(
    SyncedTable table,
    Iterable<String> uids,
  ) async {
    if (table.localWhen.isEmpty) return const {};
    final entries = table.localWhen.entries.toList();
    return {
      for (final row in await _select(
        'SELECT r0.${q(table.uid)} AS sync_uid, ${[for (final (i, e) in entries.indexed) '(${e.value.condition.replaceAll('{row}', 'r0')}) AS w$i'].join(', ')} '
        'FROM ${q(table.name)} AS r0 WHERE r0.${q(table.uid)} $_among',
        [
          jsonEncode([...uids]),
        ],
      ))
        row.read<String>('sync_uid'): {
          for (final (i, e) in entries.indexed)
            if (RowSync._isTrue(row.data['w$i'])) e.key,
        },
    };
  }

  /// The uids of the rows [rows] refer to, by column and local key.
  Future<Map<String, Map<Object, String>>> _outgoingOf(
    SyncedTable table,
    Iterable<Map<String, Object?>> rows,
  ) async {
    final found = <String, Map<Object, String>>{};
    for (final MapEntry(key: column, value: target)
        in table.references.entries) {
      final other = _byName[target]!;
      final keys = {for (final row in rows) ?row[column]};
      found[column] = {
        if (keys.isNotEmpty)
          for (final row in await _select(
            'SELECT ${q(other.key)} AS k, ${q(other.uid)} AS u '
            'FROM ${q(target)} WHERE ${q(other.key)} $_among',
            [
              jsonEncode([...keys]),
            ],
          ))
            if (row.data['u'] case final String uid)
              row.data['k']! as Object: uid,
      };
    }
    return found;
  }

  /// How many outbox rows after [after] come next, at most [limit], and
  /// the last of them.
  Future<(int, int)> _outboxEnd(int after, int? limit) async {
    final row = (await _select(
      'SELECT count(*) AS n, max(seq) AS last FROM '
      '(SELECT seq FROM sync_outbox WHERE seq > ? ORDER BY seq LIMIT ?)',
      [after, limit ?? -1],
    )).single;
    return (row.read<int>('n'), row.readNullable<int>('last') ?? after);
  }

  /// Runs [statements] in order, sent to the database as one.
  Future<void> _write(List<(String, List<Object?>)> statements) async {
    if (statements.isEmpty) return;
    await db.batch((batch) {
      for (final (sql, args) in statements) {
        batch.customStatement(sql, args);
      }
    });
  }

  /// How many rows are looked up and written at once at most.
  static const _together = 2000;

  static const _setClockSql =
      'INSERT OR REPLACE INTO sync_clocks (tbl, uid, col, hlc) '
      'VALUES (?, ?, ?, ?)';
  static const _rememberSql =
      'INSERT OR REPLACE INTO sync_rows (tbl, uid, scope) VALUES (?, ?, ?)';

  /// Stamps the written rows of [table], [entries] by uid, into [batches].
  /// Returns the outbox entries that have to wait, as the row's owner isn't
  /// synced yet.
  Future<Set<int>> _stampPuts(
    SyncedTable table,
    Map<String, _Pending> entries,
    Map<String, List<RowChange>> batches,
  ) async {
    final name = table.name;
    final kept = <int>{};
    final rows = await _rowsOf(table, entries.keys);
    if (rows.isEmpty) return kept;
    final uids = rows.keys;
    final synced = await _scopesOfSynced(name, uids);
    final buried = await _buriedAmong(name, uids);
    final clocks = await _clocksOf(name, uids);
    final keptHere = await _keptHereOf(table, uids);
    final outgoing = await _outgoingOf(table, rows.values);
    final owners = switch (table.scope) {
      UnderScope() => const <String, String>{},
      ViaScope(:final column) => await _scopesOfSynced(
        table.references[column]!,
        outgoing[column]!.values.toSet(),
      ),
      _ => const <String, String>{},
    };
    final references = (await _select(
      'SELECT 1 FROM sync_refs LIMIT 1',
    )).isNotEmpty;

    Object? travelling(String column, Object? value) =>
        value == null || !table.references.containsKey(column)
        ? value
        : outgoing[column]![value];

    final writes = <(String, List<Object?>)>[];
    for (final MapEntry(key: uid, value: entry) in entries.entries) {
      final row = rows[uid];
      if (row == null) continue;
      final scope = switch (table.scope) {
        OwnScope() => uid,
        FixedScope(:final name) => name,
        UnderScope(:final column) => travelling(column, row[column]) as String?,
        ViaScope(:final column) => owners[travelling(column, row[column])],
      };
      if (scope == null) {
        // Its owner isn't synced: it waits for it.
        kept.addAll(entry.seqs);
        continue;
      }
      // A row deleted here before and written again goes out whole, so it
      // comes back on the other devices too.
      if (buried.contains(uid)) {
        writes.add((
          'DELETE FROM sync_tombstones WHERE tbl = ? AND uid = ?',
          [name, uid],
        ));
        entry.whole = true;
      }
      final known = synced.containsKey(uid);
      if (!known) writes.add((_rememberSql, [name, uid, scope]));
      final local = keptHere[uid] ?? const {};
      final previous = clocks[uid] ?? const {};
      final fields = <String, FieldChange>{};
      for (final column in table.columns) {
        if (local.contains(column) ||
            !(entry.whole || !known || entry.columns.contains(column))) {
          continue;
        }
        fields[column] = FieldChange(
          travelling(column, row[column]),
          entry.clock,
          previous[column],
        );
        writes.add((_setClockSql, [name, uid, column, '${entry.clock}']));
        // What was written here replaces a reference still waiting.
        if (references) {
          writes.add((
            'DELETE FROM sync_refs WHERE tbl = ? AND uid = ? AND col = ?',
            [name, uid, column],
          ));
        }
      }
      if (fields.isEmpty) continue;
      (batches[scope] ??= []).add(RowPut(name, uid, fields));
      if (writes.length > _together * 8) {
        await _write(writes);
        writes.clear();
      }
    }
    await _write(writes);
    return kept;
  }

  /// Applies [changes] in order; those that have to wait for a row they
  /// refer to are parked. New rows of one table go in together, and rows
  /// that already are as the log says are passed over together.
  Future<void> _applyChanges(
    String scope,
    List<RowChange> changes,
    bool baseline,
    _Applied applied,
  ) async {
    Future<void> one(RowChange change) async {
      if (!await _applyChange(scope, change, baseline, applied)) {
        await _park(scope, change);
      }
    }

    for (var at = 0; at < changes.length;) {
      final first = changes[at];
      final table = _byName[first.table];
      final run = <RowPut>[];
      final seen = <String>{};
      for (final change in changes.skip(at)) {
        if (change is! RowPut || change.table != first.table) break;
        if (run.length == _together || !seen.add(change.uid)) break;
        run.add(change);
      }
      if (table == null || run.length < 4) {
        await one(first);
        at++;
        continue;
      }
      final known = await _lookUp(table, run, applied);
      final deletions = applied.deletions;
      var next = 0;
      // A deletion on the way may have taken a row the others refer to:
      // they are looked up again then.
      while (next < run.length && applied.deletions == deletions) {
        final fresh = <(RowPut, Map<String, Object?>)>[];
        for (; next < run.length; next++) {
          if (known.same.contains(run[next].uid)) continue;
          final row = known.fresh[run[next].uid];
          if (row == null) break;
          fresh.add((run[next], row));
        }
        await _insertFresh(table, fresh, scope, applied);
        if (next < run.length) await one(run[next++]);
      }
      at += next;
    }
  }

  /// Sorts out [run], rows of [table] another device wrote: those not here
  /// that can go in as they are, with the values that go in, and those
  /// already here just as they came. The rest take the long way.
  Future<({Map<String, Map<String, Object?>> fresh, Set<String> same})> _lookUp(
    SyncedTable table,
    List<RowPut> run,
    _Applied applied,
  ) async {
    final uids = [for (final put in run) put.uid];
    final here = {
      for (final row in await _select(
        'SELECT ${q(table.uid)} AS u FROM ${q(table.name)} '
        'WHERE ${q(table.uid)} $_among',
        [jsonEncode(uids)],
      ))
        row.read<String>('u'),
    };
    final buried = await _buriedAmong(table.name, uids);
    final same = <String>{};
    if (here.isNotEmpty && table.merges.isEmpty) {
      final clocks = await _clocksOf(table.name, here);
      for (final put in run) {
        final mine = clocks[put.uid];
        if (mine != null &&
            here.contains(put.uid) &&
            !buried.contains(put.uid) &&
            put.fields.entries.every(
              (field) =>
                  !table.columns.contains(field.key) ||
                  mine[field.key] == field.value.clock,
            )) {
          same.add(put.uid);
        }
      }
    }

    // The local keys of the rows they refer to, by column and uid. A row
    // that comes for one spared a deletion is seen to on its own.
    final keys = <String, Map<String, Object>>{};
    for (final MapEntry(key: column, value: target)
        in table.references.entries) {
      final other = _byName[target]!;
      final wanted = {
        for (final put in run) ?put.fields[column]?.value as String?,
      };
      keys[column] = {
        if (wanted.isNotEmpty)
          for (final row in await _select(
            'SELECT t.${q(other.key)} AS k, t.${q(other.uid)} AS u '
            'FROM ${q(target)} t WHERE t.${q(other.uid)} $_among '
            'AND NOT EXISTS (SELECT 1 FROM sync_spared s '
            'WHERE s.tbl = ? AND s.uid = t.${q(other.uid)})',
            [
              jsonEncode([...wanted]),
              target,
            ],
          ))
            if (!applied.remember.contains((target, row.read<String>('u'))))
              row.read<String>('u'): row.data['k']! as Object,
      };
    }

    final fresh = <String, Map<String, Object?>>{};
    for (final put in run) {
      if (here.contains(put.uid) ||
          buried.contains(put.uid) ||
          !table.isWhole(put.fields.keys)) {
        continue;
      }
      final row = <String, Object?>{};
      var fits = true;
      for (final column in table.columns) {
        final field = put.fields[column];
        final value = field == null
            ? table.localWhen[column]!.fill
            : field.value;
        if (field == null || !table.references.containsKey(column)) {
          row[column] = value;
        } else if (value != null) {
          final key = keys[column]![value];
          if (key == null) fits = false;
          row[column] = key;
        } else {
          if (await _required(table, column)) fits = false;
          row[column] = null;
        }
      }
      if (fits) fresh[put.uid] = row;
    }
    return (fresh: fresh, same: same);
  }

  Future<void> _insertFresh(
    SyncedTable table,
    List<(RowPut, Map<String, Object?>)> rows,
    String scope,
    _Applied applied,
  ) async {
    if (rows.isEmpty) return;
    final columns = [table.uid, ...table.columns];
    final insert =
        'INSERT INTO ${q(table.name)} (${columns.map(q).join(', ')}) '
        'VALUES (${List.filled(columns.length, '?').join(', ')})';
    await _write([
      for (final (put, row) in rows) ...[
        (insert, [put.uid, for (final column in table.columns) row[column]]),
        for (final MapEntry(key: column, value: field) in put.fields.entries)
          (_setClockSql, [table.name, put.uid, column, '${field.clock}']),
        (_rememberSql, [table.name, put.uid, scope]),
      ],
    ]);
    for (final (put, _) in rows) {
      applied.add(table, put.uid, AppliedKind.inserted, put.fields);
    }
  }
}
