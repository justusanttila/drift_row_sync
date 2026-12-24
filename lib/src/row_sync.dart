import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:drift/drift.dart';

import 'batch.dart';
import 'hlc.dart';
import 'row_log.dart';
import 'row_steps.dart';
import 'schema.dart';
import 'synced_table.dart';

part 'row_sync_many.dart';
part 'row_sync_steps.dart';

/// A round ended early by [RowSync.stop].
class RowSyncStopped implements Exception {
  const RowSyncStopped();

  @override
  String toString() => 'RowSyncStopped';
}

/// A scope's rows as one batch, and the log position it covers.
class RowBaseline {
  const RowBaseline(this.bytes, this.position);

  final Uint8List bytes;
  final int position;
}

/// Syncs an app's tables with the account's other devices through [log].
///
/// Local writes are caught by triggers, whatever code makes them, and wait
/// in an outbox. A round stamps them with field clocks, packs them into one
/// batch per scope and sends them, then pulls each scope's new batches and
/// applies them in one transaction: per field, the later change wins, a
/// deleted row stays deleted, and rows go with the row that owns them.
class RowSync {
  RowSync(
    this.db,
    List<SyncedTable> tables, {
    required this.device,
    required this.log,
    this.onApplied,
    this.maxBatchBytes = defaultMaxBatchBytes,
    this.steps,
  }) : tables = List.unmodifiable(tables),
       _byName = {for (final table in tables) table.name: table} {
    for (final (index, table) in tables.indexed) {
      for (final MapEntry(key: column, value: target)
          in table.references.entries) {
        if (!_byName.containsKey(target)) {
          throw ArgumentError(
            '${table.name}.$column refers to $target, '
            'which is not synced',
          );
        }
        if (column == table.owner &&
            !tables.take(index).any((other) => other.name == target)) {
          throw ArgumentError(
            '${table.name} must come after its owner '
            '$target',
          );
        }
      }
      if (table.owner case final owner?
          when !table.references.containsKey(owner)) {
        throw ArgumentError('${table.name}.$owner must be a reference');
      }
    }
  }

  final GeneratedDatabase db;

  late final _revivable = tables.any((table) => table.keptByLaterEdits);

  /// Owners before the rows they own.
  final List<SyncedTable> tables;
  final String device;
  final RowLog log;

  /// Called after a round applied other devices' changes, inside its
  /// transaction. Writes it makes sync like any local write.
  final Future<void> Function(GeneratedDatabase db, List<AppliedChange>)?
  onApplied;

  /// How many bytes of changes, before compression, go in one batch. A
  /// round with more for a scope (a whole book on its first sync) sends
  /// several batches, in order, so each stays under what the log takes. A
  /// single change larger than this still goes, alone.
  final int maxBatchBytes;

  /// How a long sync is cut into short steps, or null to stamp and apply
  /// everything waiting in one transaction.
  final RowSteps? steps;

  /// How many outbox rows and how many pulled changes fit in a step.
  late final _stampPace = StepPace(steps!);
  late final _applyPace = StepPace(steps!);

  /// Well under the server's 4 MiB a batch, whatever the compression.
  static const defaultMaxBatchBytes = 3 * 1024 * 1024;

  final Map<String, SyncedTable> _byName;
  final _requiredColumns = <String, Set<String>>{};
  Future<void> _running = Future.value();

  static final _random = Random.secure();

  /// [changes] in order, cut into parts of at most [maxBatchBytes].
  List<List<RowChange>> _split(List<RowChange> changes) {
    final parts = <List<RowChange>>[];
    var part = <RowChange>[];
    var size = 0;
    for (final change in changes) {
      final bytes = RowBatch.sizeOf(change);
      if (part.isNotEmpty && size + bytes > maxBatchBytes) {
        parts.add(part);
        part = [];
        size = 0;
      }
      part.add(change);
      size += bytes;
    }
    if (part.isNotEmpty) parts.add(part);
    return parts;
  }

  /// Creates the bookkeeping tables and the triggers, and gives rows
  /// without a uid one. Run it on every open, after the app's migrations,
  /// so the triggers follow the registry.
  ///
  /// The rows a table already holds when its triggers are first made were
  /// written before anything recorded them: they go out as new rows at the
  /// next round, so turning sync on later sends what was there.
  Future<void> install() => db.transaction(() async {
    for (final statement in bookkeeping) {
      await db.customStatement(statement);
    }
    for (final table in tables) {
      final recorded = await _select(
        "SELECT 1 FROM sqlite_master WHERE type = 'trigger' AND name = ?",
        ['sync_${table.name}_insert'],
      );
      await fillUids(db, table);
      for (final statement in triggersFor(table)) {
        await db.customStatement(statement);
      }
      if (recorded.isEmpty) {
        await db.customStatement(
          'INSERT INTO sync_outbox (tbl, uid, op, cols, at) '
          "SELECT ?, ${q(table.uid)}, 'put', '*', $sqlNow "
          'FROM ${q(table.name)} WHERE ${q(table.uid)} NOT IN '
          '(SELECT uid FROM sync_rows WHERE tbl = ?) '
          'ORDER BY ${q(table.key)}',
          [table.name, table.name],
        );
      }
    }
  });

  /// A whole round: sends local changes, applies [scopes]' new batches,
  /// and sends again what the conflict rules wrote.
  Future<void> sync(Iterable<String> scopes) => _serial(() async {
    await _stampAll();
    await _send();
    for (final scope in scopes) {
      await _pull(scope);
    }
    // What the conflict rules wrote, stamped by now or still waiting.
    await _stampAll();
    await _send();
  });

  /// Ends what is running after its current step ([steps]), which then throws
  /// [RowSyncStopped], and anything asked for later: the database is about
  /// to close. What is left goes on the next time it opens.
  void stop() => _stopped = true;
  bool _stopped = false;

  /// Sends local changes only.
  Future<void> push() => _serial(() async {
    await _stampAll();
    await _send();
  });

  /// Joins the logs of [scopes] with rows this device made on its own from
  /// what the other devices had too, such as each device rewriting its books
  /// into new tables after an update. They are as old as can be: what the log says of
  /// a row wins, save where it holds a blank and this device something
  /// written ([SyncedTable.blanks]), and only what the log lacks goes out.
  /// Offered as new rows they would win by coming later, over everything
  /// edited since on the device that was first.
  ///
  /// Use it before the first [sync] or [push] after the rows were made, for
  /// all such scopes at once, as those stamp whatever waits. [settle] runs
  /// for a scope once its log is in, before what it lacks is looked up. A
  /// round that fails leaves it safe to call again.
  Future<void> joinLate(
    Iterable<String> scopes, {
    Future<void> Function(String scope)? settle,
  }) => _serial(() async {
    final joining = scopes.toSet();
    if (joining.isEmpty) return;
    final oldest = Hlc.zero(device);
    await db.transaction(() async {
      await _dropHeld();
      for (final table in tables) {
        final waiting = await _select(
          'SELECT DISTINCT o.uid FROM sync_outbox o '
          "WHERE o.tbl = ? AND o.op = 'put' AND o.uid IS NOT NULL "
          'AND NOT EXISTS (SELECT 1 FROM sync_rows r '
          'WHERE r.tbl = o.tbl AND r.uid = o.uid)',
          [table.name],
        );
        for (final entry in waiting) {
          final uid = entry.read<String>('uid');
          final rows = await _select(
            'SELECT * FROM ${q(table.name)} WHERE ${q(table.uid)} = ?',
            [uid],
          );
          if (rows.isEmpty) continue;
          final scope = await _scopeOf(table, uid, rows.single.data);
          if (scope == null || !joining.contains(scope)) continue;
          final local = await _keptHere(table, uid);
          for (final column in table.columns) {
            if (local.contains(column)) continue;
            await _setClock(table.name, uid, column, oldest);
          }
          await _remember(table.name, uid, scope);
          await db.customStatement(
            'DELETE FROM sync_outbox WHERE tbl = ? AND uid = ? '
            "AND op = 'put'",
            [table.name, uid],
          );
        }
      }
    });
    for (final scope in joining) {
      await _pull(scope);
      await settle?.call(scope);
      await db.customStatement(
        'INSERT INTO sync_outbox (tbl, uid, op, cols, at) '
        "SELECT r.tbl, r.uid, 'put', '*', $sqlNow FROM sync_rows r "
        'JOIN sync_clocks c ON c.tbl = r.tbl AND c.uid = r.uid '
        'WHERE r.scope = ? GROUP BY r.tbl, r.uid HAVING max(c.hlc) = ?',
        [scope, '$oldest'],
      );
    }
  });

  /// Applies a deletion this device can no longer read from the log: the
  /// row [uid] of [table], deleted on another device at [at] (the server
  /// dropped a deleted story's log, and says only when). It goes as a
  /// deletion pulled from the log would, with all that goes with it, unless
  /// [SyncedTable.keptByLaterEdits] spares it for a change made after [at]:
  /// then it goes out whole again. Returns whether the row is still here.
  Future<bool> deletedElsewhere(String table, String uid, DateTime at) =>
      _serial(() async {
        final scope = await _scopeOfSynced(table, uid);
        if (scope == null) return false;
        await _apply(scope, [
          RowBatch(
            id: _newId(),
            scope: scope,
            device: '',
            changes: [
              RowDelete(table, uid, Hlc(at.millisecondsSinceEpoch, 0, '')),
            ],
          ),
        ], await _position(scope));
        await _stamp();
        return await _scopeOfSynced(table, uid) != null;
      });

  /// Lets go of [scope] on this device: sends what waits for it, then
  /// deletes its rows here without telling the other devices, and forgets
  /// how far its log was read, so pulling it again later takes it whole.
  /// For a book a device no longer keeps (HonyakuAI's "Remove download").
  ///
  /// Rows of other scopes that refer to these are left as they are; a
  /// required reference stops the delete, so a scope others depend on can't
  /// be let go of this way.
  Future<void> forget(String scope) => _serial(() async {
    await _stampAll();
    await _send();
    await db.transaction(() async {
      await db.customStatement(
        'INSERT OR IGNORE INTO sync_applying (one) VALUES (1)',
      );
      for (final table in tables.reversed) {
        await db.customStatement(
          'DELETE FROM ${q(table.name)} WHERE ${q(table.uid)} IN '
          '(SELECT uid FROM sync_rows WHERE tbl = ? AND scope = ?)',
          [table.name, scope],
        );
      }
      for (final bookkeeping in ['sync_clocks', 'sync_refs', 'sync_spared']) {
        await db.customStatement(
          'DELETE FROM $bookkeeping WHERE (tbl, uid) IN '
          '(SELECT tbl, uid FROM sync_rows WHERE scope = ?)',
          [scope],
        );
      }
      for (final bookkeeping in [
        'sync_rows',
        'sync_tombstones',
        'sync_parked',
        'sync_incoming',
        'sync_scopes',
      ]) {
        await db.customStatement('DELETE FROM $bookkeeping WHERE scope = ?', [
          scope,
        ]);
      }
      await db.customStatement('DELETE FROM sync_applying');
    });
    db.notifyUpdates({for (final table in tables) TableUpdate(table.name)});
  });

  /// The scopes this device holds rows of or has pulled.
  Future<List<String>> scopes() async => [
    for (final row in await _select(
      'SELECT scope FROM sync_rows UNION SELECT scope FROM sync_scopes '
      'ORDER BY scope',
    ))
      row.read<String>('scope'),
  ];

  /// [scope]'s rows and deletions as one batch, for a device to start from
  /// instead of the whole log.
  Future<RowBaseline> baseline(String scope) => _serial(
    () => db.transaction(() async {
      await _stamp();
      final changes = <RowChange>[];
      for (final table in tables) {
        final rows = await _select(
          'SELECT t.* FROM ${q(table.name)} t JOIN sync_rows r '
          "ON r.tbl = '${table.name}' AND r.uid = t.${q(table.uid)} "
          'WHERE r.scope = ?',
          [scope],
        );
        for (final row in rows) {
          final uid = row.data[table.uid]! as String;
          final clocks = await _clocks(table.name, uid);
          final waiting = {
            for (final ref in await _select(
              'SELECT col, target FROM sync_refs WHERE tbl = ? AND uid = ?',
              [table.name, uid],
            ))
              ref.read<String>('col'): ref.read<String>('target'),
          };
          final local = await _keptHere(table, uid);
          changes.add(
            RowPut(table.name, uid, {
              for (final column in table.columns)
                if (!local.contains(column))
                  column: FieldChange(
                    waiting[column] ??
                        await _outgoing(table, column, row.data[column]),
                    clocks[column] ?? Hlc.zero(device),
                  ),
            }),
          );
        }
      }
      for (final row in await _select(
        'SELECT tbl, uid, hlc FROM sync_tombstones WHERE scope = ?',
        [scope],
      )) {
        changes.add(
          RowDelete(
            row.read<String>('tbl'),
            row.read<String>('uid'),
            Hlc.parse(row.read<String>('hlc')),
          ),
        );
      }
      return RowBaseline(
        RowBatch(
          id: _newId(),
          scope: scope,
          device: device,
          changes: changes,
          baseline: true,
        ).encode(),
        await _position(scope),
      );
    }),
  );

  /// Takes [scope] from a baseline, then from its log after [position].
  Future<void> startFrom(String scope, Uint8List bytes, int position) =>
      _serial(() async {
        final batch = RowBatch.decode(bytes);
        await _apply(scope, [batch], position);
      });

  Future<T> _serial<T>(Future<T> Function() work) {
    final result = _running.then((_) => work());
    _running = result.then((_) {}, onError: (_) {});
    return result;
  }

  /// Turns the outbox into stamped batches, one per scope: all of it, or
  /// its first [limit] rows after [after]. Says how many it took, the last
  /// of them, and how many of those still wait for their owner to sync.
  Future<({int taken, int last, int waiting})> _stamp({
    int after = 0,
    int? limit,
  }) => db.transaction(() async {
    final (count, last) = await _outboxEnd(after, limit);
    if (count == 0) return (taken: 0, last: after, waiting: 0);
    await _dropHeld(after, last);
    final outbox = await _select(
      'SELECT seq, tbl, uid, op, cols, at FROM sync_outbox '
      'WHERE seq > ? AND seq <= ? ORDER BY seq',
      [after, last],
    );
    if (outbox.isEmpty) return (taken: count, last: last, waiting: 0);
    var clock = await _clock();
    final pending = <(String, String), _Pending>{};
    for (final row in outbox) {
      final table = row.read<String>('tbl');
      final uid = row.readNullable<String>('uid');
      if (uid == null || !_byName.containsKey(table)) continue;
      final entry = pending.putIfAbsent((table, uid), _Pending.new);
      entry
        ..seqs.add(row.read<int>('seq'))
        ..at = max(entry.at, row.read<int>('at'));
      final cols = row.read<String>('cols');
      if (row.read<String>('op') == 'delete') {
        entry
          ..deleted = true
          ..columns.clear();
      } else if (entry.deleted || cols == '*') {
        entry
          ..deleted = false
          ..whole = true;
      } else {
        entry.columns.addAll(cols.split(',').where((c) => c.isNotEmpty));
      }
    }

    // Each row's change takes its clock in the order the edits were made,
    // not the order the tables go out in. Otherwise a row edited offline,
    // then another row of an earlier table edited later, would give the
    // first edit the later time, and it would win over what another device
    // wrote in between.
    final byTime = pending.values.toList()
      ..sort(
        (x, y) => x.at != y.at
            ? x.at.compareTo(y.at)
            : x.seqs.first.compareTo(y.seqs.first),
      );
    for (final entry in byTime) {
      clock = entry.clock = clock.stamp(entry.at);
    }

    final batches = <String, List<RowChange>>{};
    final kept = <int>{};
    for (final table in tables) {
      final entries = {
        for (final MapEntry(key: (name, uid), value: entry) in pending.entries)
          if (name == table.name && !entry.deleted) uid: entry,
      };
      if (entries.isEmpty) continue;
      kept.addAll(await _stampPuts(table, entries, batches));
    }
    for (final table in tables.reversed) {
      for (final MapEntry(key: (name, uid), value: entry) in pending.entries) {
        if (name != table.name || !entry.deleted) continue;
        final scope = await _scopeOfSynced(name, uid);
        if (scope == null) continue;
        await _bury(name, uid, scope, entry.clock);
        (batches[scope] ??= []).add(RowDelete(name, uid, entry.clock));
      }
    }

    for (final MapEntry(key: scope, value: changes) in batches.entries) {
      // Owners come before what they own, so each part applies in order.
      for (final part in _split(changes)) {
        final id = _newId();
        await db.customStatement(
          'INSERT INTO sync_pending (id, scope, bytes) VALUES (?, ?, ?)',
          [
            id,
            scope,
            RowBatch(
              id: id,
              scope: scope,
              device: device,
              changes: part,
            ).encode(),
          ],
        );
      }
    }
    final done = [
      for (final row in outbox)
        if (!kept.contains(row.read<int>('seq'))) row.read<int>('seq'),
    ];
    for (var i = 0; i < done.length; i += 500) {
      final part = done.skip(i).take(500).toList();
      await db.customStatement(
        'DELETE FROM sync_outbox WHERE seq IN '
        '(${List.filled(part.length, '?').join(', ')})',
        part,
      );
    }
    await _saveClock(clock);
    return (taken: count, last: last, waiting: kept.length);
  });

  /// Forgets the writes of rows that stay here ([SyncedTable.heldWhen]) and
  /// never synced. All at once, as a novel is thousands of them. Only the
  /// writes after [after] up to [last], when given.
  Future<void> _dropHeld([int after = 0, int last = 1 << 62]) async {
    for (final table in tables) {
      final held = table.heldFor('r0');
      if (held == null) continue;
      await db.customStatement(
        'DELETE FROM sync_outbox WHERE tbl = ?1 '
        'AND NOT EXISTS (SELECT 1 FROM sync_rows r '
        'WHERE r.tbl = ?1 AND r.uid = sync_outbox.uid) '
        'AND EXISTS (SELECT 1 FROM ${q(table.name)} AS r0 '
        'WHERE r0.${q(table.uid)} = sync_outbox.uid AND ($held)) '
        'AND seq BETWEEN ?2 AND ?3',
        [table.name, after + 1, last],
      );
    }
  }

  /// Sends the stamped batches in order. One the log already has keeps its
  /// place.
  Future<void> _send() async {
    if (steps != null) return _sendJoined();
    for (final row in await _select(
      'SELECT seq, id, scope, bytes FROM sync_pending ORDER BY seq',
    )) {
      await log.commit(
        row.read<String>('scope'),
        row.read<String>('id'),
        row.read<Uint8List>('bytes'),
      );
      await db.customStatement('DELETE FROM sync_pending WHERE seq = ?', [
        row.read<int>('seq'),
      ]);
    }
  }

  Future<void> _pull(String scope) async {
    if (steps case final steps?) return _pullInSteps(scope, steps);
    final logged = await log.after(scope, await _position(scope));
    if (logged.isEmpty) return;
    // Every batch is read before any is applied, so one this build can't
    // read leaves the scope as it was.
    final batches = [for (final entry in logged) RowBatch.decode(entry.bytes)];
    await _apply(scope, batches, logged.last.position);
  }

  /// Applies [batches] in one transaction and moves [scope]'s position to
  /// [position]. One step of a longer pull ([steps]) notes what it did
  /// itself with [record], leaves the changes that wait for a row to the
  /// [last] step, and tells drift's streams through [tell].
  Future<void> _apply(
    String scope,
    List<RowBatch> batches,
    int? position, {
    Future<void> Function()? record,
    bool last = true,
    void Function(Set<String> tables)? tell,
  }) async {
    final applied = _Applied();
    await db.transaction(() async {
      await _stamp();
      await db.customStatement(
        'INSERT OR IGNORE INTO sync_applying (one) VALUES (1)',
      );
      var clock = await _clock();
      await _spare(batches, applied);
      for (final batch in batches) {
        for (final change in batch.changes) {
          clock = switch (change) {
            RowPut(:final fields) => fields.values.fold(
              clock,
              (clock, field) => clock.observe(field.clock),
            ),
            RowDelete(clock: final deleted) => clock.observe(deleted),
          };
        }
        await _applyChanges(scope, batch.changes, batch.baseline, applied);
      }
      if (last) await _retryParked(applied);
      // Rows that come for spared rows later and were stamped before this
      // clock may have been dropped where the deletion was applied.
      for (final (table, uid) in applied.remember) {
        await _rememberSpared(table, uid, clock);
      }
      await _saveClock(clock);
      if (position != null) await _moveTo(scope, position);
      await record?.call();
      await db.customStatement('DELETE FROM sync_applying');
      for (final (table, uid) in applied.resend) {
        await db.customStatement(
          'INSERT INTO sync_outbox (tbl, uid, op, cols, at) '
          "VALUES (?, ?, 'put', '*', $sqlNow)",
          [table, uid],
        );
      }
      for (final MapEntry(key: (table, uid, column), value: beaten)
          in applied.reassert.entries) {
        // Another device sent it again already, or it changed since.
        final now = (await _clocks(table, uid))[column];
        if (now == null || now > beaten) continue;
        final synced = _byName[table]!;
        if (synced.blanks != null &&
            synced.mergeOf(column) == FieldMerge.lastWriter) {
          final rows = await _select(
            'SELECT * FROM ${q(table)} '
            'WHERE ${q(synced.uid)} = ?',
            [uid],
          );
          // Still blank everywhere: nothing to send.
          if (rows.isEmpty || synced.isBlank(column, rows.single.data)) {
            continue;
          }
        }
        await db.customStatement(
          'INSERT INTO sync_outbox (tbl, uid, op, cols, at) '
          "VALUES (?, ?, 'put', ?, $sqlNow)",
          [table, uid, '$column,'],
        );
      }

      for (final (table, conflict) in applied.conflicts) {
        // A row deleted later in the same round has nothing to keep.
        // One deleted and brought back in it has a new key.
        final rows = await _select(
          'SELECT ${q(table.key)} AS k FROM ${q(table.name)} '
          'WHERE ${q(table.uid)} = ?',
          [conflict.uid],
        );
        if (rows.isEmpty) continue;
        await table.onConflict?.call(
          db,
          RowConflict(
            table: conflict.table,
            uid: conflict.uid,
            key: rows.single.data['k']! as Object,
            column: conflict.column,
            lost: conflict.lost,
            kept: conflict.kept,
            keptBy: conflict.keptBy,
          ),
        );
      }
      if (applied.changes.isNotEmpty) {
        await onApplied?.call(db, applied.changes);
      }
    });
    if (applied.tables.isNotEmpty) (tell ?? _tell)(applied.tables);
  }

  void _tell(Set<String> tables) =>
      db.notifyUpdates({for (final name in tables) TableUpdate(name)});

  Future<void> _moveTo(String scope, int position) => db.customStatement(
    'INSERT INTO sync_scopes (scope, position) VALUES (?, ?) '
    'ON CONFLICT (scope) DO UPDATE SET '
    'position = max(position, excluded.position)',
    [scope, position],
  );

  /// Applies one change from another device, or returns false when it has
  /// to wait for a row it refers to.
  Future<bool> _applyChange(
    String scope,
    RowChange change,
    bool baseline,
    _Applied applied,
  ) async {
    final table = _byName[change.table];
    // A table a newer build added: this build has nowhere to put it.
    if (table == null) return true;
    final buried = await _buriedAt(table.name, change.uid);
    switch (change) {
      case RowDelete(:final clock):
        // A deletion older than the edit that spared the row passes it by;
        // one made after that edit takes it.
        if (applied.spared[(table.name, change.uid)] case final kept?
            when kept > clock) {
          applied.remember.add((table.name, change.uid));
          return true;
        }
        if (buried == null || clock > buried) {
          await _delete(table, change.uid, clock, scope, applied);
        }
        return true;
      case RowPut(:final fields):
        if (buried != null) {
          // A whole row written after the deletion (a book imported again)
          // brings it back; a late edit of the deleted row does not.
          final revived =
              table.isWhole(fields.keys) &&
              fields.values.every((field) => field.clock > buried);
          if (!revived) return true;
          await _unbury(table.name, change.uid);
        }
        return _put(table, change.uid, fields, scope, baseline, applied);
    }
  }

  Future<bool> _put(
    SyncedTable table,
    String uid,
    Map<String, FieldChange> fields,
    String scope,
    bool baseline,
    _Applied applied,
  ) async {
    final incoming = <String, Object?>{};
    // References whose row isn't here yet, by column: the column stays
    // empty until it comes.
    final waiting = <String, String>{};
    for (final MapEntry(key: column, value: field) in fields.entries) {
      if (!table.columns.contains(column)) continue;
      final target = table.references[column];
      final value = field.value;
      if (target == null || value == null) {
        // A required reference that came empty (its row was gone where it
        // was written) can't go in: the row waits rather than failing the
        // whole round.
        if (target != null && await _required(table, column)) return false;
        incoming[column] = value;
        continue;
      }
      final other = _byName[target]!;
      final rows = await _select(
        'SELECT ${q(other.key)} AS k FROM ${q(target)} '
        'WHERE ${q(other.uid)} = ?',
        [value],
      );
      if (rows.isNotEmpty) {
        incoming[column] = rows.single.data['k'];
      } else if (column == table.owner || await _required(table, column)) {
        // A row can't be without its owner, nor a required reference: it
        // waits for it, or goes too when that row was deleted.
        if (await _buriedAt(target, value as String) == null) return false;
        await _delete(table, uid, field.clock, scope, applied);
        return true;
      } else {
        // An optional one is filled in later, so two rows that refer to
        // each other (a branch's first message, that message's branch)
        // can't wait on each other for ever. A deleted row may yet come
        // back, sent again by a device that kept it.
        incoming[column] = null;
        waiting[column] = value as String;
      }
    }

    // The key named apart from the rest, for a table keyed by its rowid.
    final existing = await _select(
      'SELECT *, ${q(table.key)} AS sync_key FROM ${q(table.name)} '
      'WHERE ${q(table.uid)} = ?',
      [uid],
    );
    if (existing.isEmpty) {
      if (!table.isWhole(incoming.keys)) return false;
      final columns = [table.uid, ...table.columns];
      await db.customStatement(
        'INSERT INTO ${q(table.name)} (${columns.map(q).join(', ')}) '
        'VALUES (${List.filled(columns.length, '?').join(', ')})',
        [
          uid,
          for (final column in table.columns)
            incoming.containsKey(column)
                ? incoming[column]
                : table.localWhen[column]!.fill,
        ],
      );
      for (final MapEntry(key: column, value: field) in fields.entries) {
        await _setClock(table.name, uid, column, field.clock);
      }
      await _remember(table.name, uid, scope);
      await _await(table.name, uid, waiting, incoming.keys);
      await _spareLate(table, uid, incoming, fields, applied);
      applied.add(table, uid, AppliedKind.inserted, fields);
      return true;
    }

    final row = existing.single.data;
    final clocks = await _clocks(table.name, uid);
    final changed = <String, Object?>{};
    final taken = <String>[];
    for (final MapEntry(key: column, value: value) in incoming.entries) {
      final field = fields[column]!;
      final local = clocks[column];
      final current = row[column];
      switch (table.mergeOf(column)) {
        case FieldMerge.trueWins:
          if (_isTrue(value) && !_isTrue(current)) changed[column] = value;
          if (!_isTrue(value) && _isTrue(current)) {
            // The other device unset it: set it there again. Of two that
            // did, the later is the one to beat.
            applied.sendAgain(table, uid, column, field.clock);
          }
          if (local == null || field.clock > local) {
            await _setClock(table.name, uid, column, field.clock);
          }
        case FieldMerge.lastWriter:
          if (!baseline &&
              table.blanks != null &&
              local != null &&
              field.previous == null) {
            // Written by a device that made the row on its own: another,
            // or this one, reading back what it sent before it had seen
            // the others'.
            final blankThere = table.isBlank(column, incoming);
            final blankHere = table.isBlank(column, row);
            if (blankThere && !blankHere) {
              // Devices that had only the blank are sent the value again.
              if (field.clock > local) {
                applied.sendAgain(table, uid, column, field.clock);
              }
              continue;
            }
            if (blankHere && field.clock.device != device) {
              // As if the later of the two had never been written: the
              // earlier keeps its own clock, so what was written over it
              // before the later blank still applies.
              if (field.clock > local && blankThere) continue;
              if (local > field.clock) {
                if (current != value) changed[column] = value;
                taken.add(column);
                await _setClock(table.name, uid, column, field.clock);
                applied.sendAgain(table, uid, column, local);
                continue;
              }
            }
          }
          if (local != null && !(field.clock > local)) continue;
          taken.add(column);
          if (current != value) changed[column] = value;
          await _setClock(table.name, uid, column, field.clock);
          if (!baseline &&
              local != null &&
              local.device == device &&
              field.previous != local &&
              current != value) {
            applied.conflicts.add((
              table,
              RowConflict(
                table: table.name,
                uid: uid,
                key: row['sync_key']! as Object,
                column: column,
                lost: current,
                kept: value,
                keptBy: field.clock.device,
              ),
            ));
          }
      }
    }
    if (await _scopeOfSynced(table.name, uid) == null) {
      await _remember(table.name, uid, scope);
    }
    await _await(table.name, uid, waiting, taken);
    if (changed.isEmpty) return true;
    await db.customStatement(
      'UPDATE ${q(table.name)} SET '
      '${changed.keys.map((column) => '${q(column)} = ?').join(', ')} '
      'WHERE ${q(table.uid)} = ?',
      [...changed.values, uid],
    );
    applied.add(table, uid, AppliedKind.updated, fields);
    return true;
  }

  /// Finds the rows the deletions in [batches] would take though they were
  /// changed after them ([SyncedTable.keptByLaterEdits]), with all that
  /// goes with them, and notes them in [applied] to stay and go out whole.
  Future<void> _spare(List<RowBatch> batches, _Applied applied) async {
    for (final batch in batches) {
      for (final change in batch.changes) {
        if (change is! RowDelete) continue;
        final table = _byName[change.table];
        if (table == null || !table.keptByLaterEdits) continue;
        final family = <(String, String)>{};
        await _family(table, change.uid, family);
        Hlc? latest;
        for (final (name, uid) in family) {
          final rows = await _select(
            'SELECT max(hlc) AS latest FROM sync_clocks '
            'WHERE tbl = ? AND uid = ?',
            [name, uid],
          );
          if (rows.single.data['latest'] case final String text) {
            final clock = Hlc.parse(text);
            if (latest == null || clock > latest) latest = clock;
          }
        }
        if (latest == null || !(latest > change.clock)) continue;
        for (final row in family) {
          final kept = applied.spared[row];
          if (kept == null || latest > kept) applied.spared[row] = latest;
          applied.remember.add(row);
        }
        applied.resend.addAll(family);
        // Devices that deleted them cleared the references other rows hold
        // to them (a branch's first message): those go out again too, so
        // the references come back with the rows.
        applied.resend.addAll(await _referrers(family));
      }
    }
  }

  Future<void> _rememberSpared(String table, String uid, Hlc clock) =>
      db.customStatement(
        'INSERT INTO sync_spared (tbl, uid, hlc) VALUES (?, ?, ?) '
        'ON CONFLICT (tbl, uid) DO UPDATE SET hlc = max(hlc, excluded.hlc)',
        [table, uid, '$clock'],
      );

  /// A new row from another device that belongs to a row spared here: the
  /// devices that deleted it may have dropped it with its owner, unless it
  /// was made after the owner went out again. It goes out whole too, and
  /// rows that come for it later are seen to the same way.
  Future<void> _spareLate(
    SyncedTable table,
    String uid,
    Map<String, Object?> incoming,
    Map<String, FieldChange> fields,
    _Applied applied,
  ) async {
    for (final MapEntry(key: column, value: target)
        in table.references.entries) {
      final key = incoming[column];
      if (key == null) continue;
      if (column != table.owner && !await _required(table, column)) continue;
      final other = _byName[target]!;
      final rows = await _select(
        'SELECT t.${q(other.uid)} AS u, s.hlc FROM ${q(target)} t '
        'LEFT JOIN sync_spared s ON s.tbl = ? AND s.uid = t.${q(other.uid)} '
        'WHERE t.${q(other.key)} = ?',
        [target, key],
      );
      if (rows.isEmpty) continue;
      final owner = (target, rows.single.read<String>('u'));
      final sentAt = rows.single.data['hlc'];
      // An owner spared in this round goes out after it, so all that came
      // for it in the round does.
      final late =
          applied.remember.contains(owner) ||
          (sentAt is String &&
              fields.values.any((field) => !(field.clock > Hlc.parse(sentAt))));
      if (!late) continue;
      applied.resend.add((table.name, uid));
      applied.remember.add((table.name, uid));
      return;
    }
  }

  /// The rows that refer to [rows] through a reference they can be without.
  Future<Set<(String, String)>> _referrers(Set<(String, String)> rows) async {
    final found = <(String, String)>{};
    for (final (name, uid) in rows) {
      final table = _byName[name]!;
      for (final other in tables) {
        for (final MapEntry(key: column, value: target)
            in other.references.entries) {
          if (target != name || column == other.owner) continue;
          if (await _required(other, column)) continue;
          for (final row in await _select(
            'SELECT o.${q(other.uid)} AS u FROM ${q(other.name)} o '
            'JOIN ${q(name)} t ON o.${q(column)} = t.${q(table.key)} '
            'WHERE t.${q(table.uid)} = ?',
            [uid],
          )) {
            if (row.data['u'] case final String referrer) {
              found.add((other.name, referrer));
            }
          }
        }
      }
    }
    return found;
  }

  /// Adds the row [uid] of [table], if it is here, and the rows that would
  /// go with it to [into].
  Future<void> _family(
    SyncedTable table,
    String uid,
    Set<(String, String)> into,
  ) async {
    final rows = await _select(
      'SELECT ${q(table.key)} AS k FROM ${q(table.name)} '
      'WHERE ${q(table.uid)} = ?',
      [uid],
    );
    if (rows.isEmpty || !into.add((table.name, uid))) return;
    final key = rows.single.data['k'];
    for (final other in tables) {
      for (final MapEntry(key: column, value: target)
          in other.references.entries) {
        if (target != table.name) continue;
        if (column != other.owner && !await _required(other, column)) {
          continue;
        }
        for (final child in await _select(
          'SELECT ${q(other.uid)} AS u FROM ${q(other.name)} '
          'WHERE ${q(column)} = ?',
          [key],
        )) {
          final childUid = child.data['u'];
          if (childUid is String) await _family(other, childUid, into);
        }
      }
    }
  }

  /// Deletes a row another device deleted, and the rows it owns or that
  /// require it. Other references to it are cleared.
  Future<void> _delete(
    SyncedTable table,
    String uid,
    Hlc clock,
    String scope,
    _Applied applied,
  ) async {
    final rows = await _select(
      'SELECT ${q(table.key)} AS k FROM ${q(table.name)} '
      'WHERE ${q(table.uid)} = ?',
      [uid],
    );
    await _bury(
      table.name,
      uid,
      await _scopeOfSynced(table.name, uid) ?? scope,
      clock,
    );
    if (rows.isEmpty) return;
    final key = rows.single.data['k'];
    for (final other in tables) {
      for (final MapEntry(key: column, value: target)
          in other.references.entries) {
        if (target != table.name) continue;
        // A row that can't be without this one goes with it.
        if (column == other.owner || await _required(other, column)) {
          for (final child in await _select(
            'SELECT ${q(other.uid)} AS u FROM ${q(other.name)} '
            'WHERE ${q(column)} = ?',
            [key],
          )) {
            final childUid = child.data['u'];
            if (childUid is String) {
              await _delete(other, childUid, clock, scope, applied);
            }
          }
          await db.customStatement(
            'DELETE FROM ${q(other.name)} WHERE ${q(column)} = ?',
            [key],
          );
        } else {
          if (_revivable) {
            // The row may come back: the reference waits for it then.
            await db.customStatement(
              'INSERT OR REPLACE INTO sync_refs (tbl, uid, col, target) '
              'SELECT ?, ${q(other.uid)}, ?, ? FROM ${q(other.name)} '
              'WHERE ${q(column)} = ? AND ${q(other.uid)} IS NOT NULL',
              [other.name, column, uid, key],
            );
          }
          await db.customStatement(
            'UPDATE ${q(other.name)} SET ${q(column)} = NULL '
            'WHERE ${q(column)} = ?',
            [key],
          );
          applied.tables.add(other.name);
        }
      }
    }
    await db.customStatement(
      'DELETE FROM ${q(table.name)} WHERE ${q(table.uid)} = ?',
      [uid],
    );
    applied.add(table, uid, AppliedKind.deleted, {
      '': FieldChange(null, clock),
    });
  }

  /// The [SyncedTable.localWhen] columns that stay here for row [uid].
  Future<Set<String>> _keptHere(SyncedTable table, String uid) async {
    if (table.localWhen.isEmpty) return const {};
    final entries = table.localWhen.entries.toList();
    final rows = await _select(
      'SELECT ${[for (final (i, e) in entries.indexed) '(${e.value.condition.replaceAll('{row}', 'r0')}) AS w$i'].join(', ')} '
      'FROM ${q(table.name)} AS r0 WHERE r0.${q(table.uid)} = ?',
      [uid],
    );
    if (rows.isEmpty) return const {};
    return {
      for (final (i, e) in entries.indexed)
        if (_isTrue(rows.single.data['w$i'])) e.key,
    };
  }

  /// Whether [column] of [table] can't be empty.
  Future<bool> _required(SyncedTable table, String column) async {
    final required = _requiredColumns[table.name] ??= {
      for (final row in await _select('PRAGMA table_info(${q(table.name)})'))
        if (row.data['notnull'] == 1) row.data['name']! as String,
    };
    return required.contains(column);
  }

  /// Notes the references of [columns] that wait for their row, and drops
  /// any these columns' new values replace.
  Future<void> _await(
    String table,
    String uid,
    Map<String, String> waiting,
    Iterable<String> columns,
  ) async {
    for (final column in columns) {
      final target = waiting[column];
      if (target == null) {
        await db.customStatement(
          'DELETE FROM sync_refs WHERE tbl = ? AND uid = ? AND col = ?',
          [table, uid, column],
        );
      } else {
        await db.customStatement(
          'INSERT OR REPLACE INTO sync_refs (tbl, uid, col, target) '
          'VALUES (?, ?, ?, ?)',
          [table, uid, column, target],
        );
      }
    }
  }

  /// Fills in the references whose rows have come, and lets go of those
  /// whose rows were deleted (unless they may come back). Returns whether any changed.
  Future<bool> _resolveRefs(_Applied applied) async {
    var progress = false;
    for (final row in await _select(
      'SELECT tbl, uid, col, target FROM sync_refs',
    )) {
      final tableName = row.read<String>('tbl');
      final uid = row.read<String>('uid');
      final column = row.read<String>('col');
      final target = row.read<String>('target');
      final table = _byName[tableName];
      final other = _byName[table?.references[column]];
      if (table == null || other == null) continue;
      final keys = await _select(
        'SELECT ${q(other.key)} AS k FROM ${q(other.name)} '
        'WHERE ${q(other.uid)} = ?',
        [target],
      );
      // A deleted row may come back when some table keeps rows that later
      // edits spare: the reference waits for it then.
      if (keys.isEmpty &&
          (_revivable || await _buriedAt(other.name, target) == null)) {
        continue;
      }
      if (keys.isNotEmpty) {
        await db.customStatement(
          'UPDATE ${q(tableName)} SET ${q(column)} = ? '
          'WHERE ${q(table.uid)} = ?',
          [keys.single.data['k'], uid],
        );
        applied.tables.add(tableName);
      }
      await db.customStatement(
        'DELETE FROM sync_refs WHERE tbl = ? AND uid = ? AND col = ?',
        [tableName, uid, column],
      );
      progress = true;
    }
    return progress;
  }

  Future<void> _park(String scope, RowChange change) => db.customStatement(
    'INSERT INTO sync_parked (scope, bytes) VALUES (?, ?)',
    [
      scope,
      RowBatch(
        id: _newId(),
        scope: scope,
        device: device,
        changes: [change],
      ).encode(),
    ],
  );

  /// Tries the waiting changes again, for as long as one more goes in.
  Future<void> _retryParked(_Applied applied) async {
    var progress = true;
    while (progress) {
      progress = false;
      for (final row in await _select(
        'SELECT seq, scope, bytes FROM sync_parked ORDER BY seq',
      )) {
        final batch = RowBatch.decode(row.read<Uint8List>('bytes'));
        if (await _applyChange(
          row.read<String>('scope'),
          batch.changes.single,
          false,
          applied,
        )) {
          await db.customStatement('DELETE FROM sync_parked WHERE seq = ?', [
            row.read<int>('seq'),
          ]);
          progress = true;
        }
      }
      if (await _resolveRefs(applied)) progress = true;
    }
  }

  /// Which log [table]'s row goes to, or null while its owner hasn't
  /// synced.
  Future<String?> _scopeOf(
    SyncedTable table,
    String uid,
    Map<String, Object?> row,
  ) async {
    switch (table.scope) {
      case OwnScope():
        return uid;
      case FixedScope(:final name):
        return name;
      case UnderScope(:final column):
        final owner = await _outgoing(table, column, row[column]);
        return owner is String ? owner : null;
      case ViaScope(:final column):
        final owner = await _outgoing(table, column, row[column]);
        if (owner is! String) return null;
        return _scopeOfSynced(table.references[column]!, owner);
    }
  }

  /// [value] of [column] as it travels: a reference as the uid of the row
  /// it refers to.
  Future<Object?> _outgoing(
    SyncedTable table,
    String column,
    Object? value,
  ) async {
    final target = table.references[column];
    if (target == null || value == null) return value;
    final other = _byName[target]!;
    final rows = await _select(
      'SELECT ${q(other.uid)} AS u FROM ${q(target)} '
      'WHERE ${q(other.key)} = ?',
      [value],
    );
    return rows.isEmpty ? null : rows.single.data['u'];
  }

  Future<String?> _scopeOfSynced(String table, String uid) async {
    final rows = await _select(
      'SELECT scope FROM sync_rows WHERE tbl = ? AND uid = ?',
      [table, uid],
    );
    return rows.isEmpty ? null : rows.single.read<String>('scope');
  }

  Future<void> _remember(String table, String uid, String scope) =>
      db.customStatement(
        'INSERT OR REPLACE INTO sync_rows (tbl, uid, scope) VALUES (?, ?, ?)',
        [table, uid, scope],
      );

  Future<Hlc?> _buriedAt(String table, String uid) async {
    final rows = await _select(
      'SELECT hlc FROM sync_tombstones WHERE tbl = ? AND uid = ?',
      [table, uid],
    );
    return rows.isEmpty ? null : Hlc.parse(rows.single.read<String>('hlc'));
  }

  /// Marks the row deleted for good, and forgets its clocks.
  Future<void> _bury(String table, String uid, String scope, Hlc clock) async {
    await db.customStatement(
      'INSERT OR REPLACE INTO sync_tombstones (tbl, uid, scope, hlc) '
      'VALUES (?, ?, ?, ?)',
      [table, uid, scope, '$clock'],
    );
    await db.customStatement(
      'DELETE FROM sync_rows WHERE tbl = ? AND uid = ?',
      [table, uid],
    );
    await db.customStatement(
      'DELETE FROM sync_clocks WHERE tbl = ? AND uid = ?',
      [table, uid],
    );
    await db.customStatement(
      'DELETE FROM sync_refs WHERE tbl = ? AND uid = ?',
      [table, uid],
    );
    await db.customStatement(
      'DELETE FROM sync_spared WHERE tbl = ? AND uid = ?',
      [table, uid],
    );
  }

  Future<void> _unbury(String table, String uid) => db.customStatement(
    'DELETE FROM sync_tombstones WHERE tbl = ? AND uid = ?',
    [table, uid],
  );

  Future<Map<String, Hlc>> _clocks(String table, String uid) async => {
    for (final row in await _select(
      'SELECT col, hlc FROM sync_clocks WHERE tbl = ? AND uid = ?',
      [table, uid],
    ))
      row.read<String>('col'): Hlc.parse(row.read<String>('hlc')),
  };

  Future<void> _setClock(String table, String uid, String column, Hlc clock) =>
      db.customStatement(
        'INSERT OR REPLACE INTO sync_clocks (tbl, uid, col, hlc) '
        'VALUES (?, ?, ?, ?)',
        [table, uid, column, '$clock'],
      );

  Future<Hlc> _clock() async {
    final rows = await _select(
      "SELECT value FROM sync_meta WHERE key = 'clock'",
    );
    if (rows.isEmpty) return Hlc.zero(device);
    final saved = Hlc.parse(rows.single.read<String>('value'));
    return Hlc(saved.wall, saved.counter, device);
  }

  Future<void> _saveClock(Hlc clock) => db.customStatement(
    "INSERT OR REPLACE INTO sync_meta (key, value) VALUES ('clock', ?)",
    ['$clock'],
  );

  Future<int> _position(String scope) async {
    final rows = await _select(
      'SELECT position FROM sync_scopes WHERE scope = ?',
      [scope],
    );
    return rows.isEmpty ? 0 : rows.single.read<int>('position');
  }

  Future<List<QueryRow>> _select(String sql, [List<Object?> args = const []]) =>
      db
          .customSelect(
            sql,
            variables: [for (final arg in args) Variable<Object>(arg)],
          )
          .get();

  static bool _isTrue(Object? value) =>
      value != null && value != 0 && value != false && value != '';

  static String _newId() {
    final bytes = List.generate(16, (_) => _random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }
}

/// One row's writes waiting in the outbox.
class _Pending {
  final seqs = <int>[];
  final columns = <String>{};
  int at = 0;
  bool whole = false;
  bool deleted = false;

  /// The clock its change goes out with, given in the order of [at].
  late Hlc clock;
}

/// What applying pulled batches did.
class _Applied {
  final changes = <AppliedChange>[];
  final conflicts = <(SyncedTable, RowConflict)>[];
  final tables = <String>{};

  /// How many rows were deleted so far.
  int deletions = 0;

  /// Rows another device deleted that stay, as they or a row that goes
  /// with them changed after it, by the time of that latest change.
  final spared = <(String, String), Hlc>{};

  /// Rows to send whole again after the round.
  final resend = <(String, String)>{};

  /// Spared rows, and rows that came for them: the round's clock is noted
  /// for them, as what was stamped before it may not have reached the
  /// devices that deleted them.
  final remember = <(String, String)>{};

  /// Fields to send again, as a value that stays, by the clock of the
  /// change it has to beat.
  final reassert = <(String, String, String), Hlc>{};

  /// Notes a field to send again, to beat [clock] and any later one it was
  /// noted for.
  void sendAgain(SyncedTable table, String uid, String column, Hlc clock) {
    final key = (table.name, uid, column);
    final beaten = reassert[key];
    if (beaten == null || clock > beaten) reassert[key] = clock;
  }

  void add(
    SyncedTable table,
    String uid,
    AppliedKind kind,
    Map<String, FieldChange> fields,
  ) {
    tables.add(table.name);
    if (kind == AppliedKind.deleted) deletions++;
    changes.add(
      AppliedChange(table.name, uid, kind, fields.values.first.clock.device),
    );
  }
}
