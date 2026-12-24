part of 'row_sync.dart';

/// The part of a change every part of its scope needs.
const _shared = -1;

/// A fetched batch and what of it is still to apply: how many changes by
/// part, [_shared] for those every part needs.
class _Incoming {
  _Incoming(this.position, this.parts, {required this.alone});

  /// As `sync_incoming` holds it: `!` first for one that goes [alone], then
  /// `part:changes` for each.
  factory _Incoming.parse(int position, String text) => _Incoming(position, {
    for (final part in text.replaceFirst('!', '').split(','))
      int.parse(part.split(':').first): int.parse(part.split(':').last),
  }, alone: text.startsWith('!'));

  final int position;
  final Map<int, int> parts;

  /// Whether everything before it has to be in first, and nothing after it
  /// may: it deletes a row its parts belong to, and what the log said of
  /// them before must not come after that.
  final bool alone;

  String text(Set<int> without) =>
      '${alone ? '!' : ''}'
      '${[for (final MapEntry(:key, :value) in parts.entries)
        if (!without.contains(key)) '$key:$value'].join(',')}';
}

/// A decoded batch's changes by part, taken out as they are applied.
class _Opened {
  _Opened(this.batch, this.parts);

  final RowBatch batch;
  final Map<int, List<RowChange>> parts;

  int get size => parts.values.fold(0, (sum, part) => sum + part.length);
}

/// A sync in short steps ([RowSteps]).
extension _InSteps on RowSync {
  void _checkStopped() {
    if (_stopped) throw const RowSyncStopped();
  }

  /// Stamps all that waits in the outbox, a step at a time.
  Future<void> _stampAll() async {
    if (steps == null) {
      await _stamp();
      return;
    }
    // A row whose owner was written after it finds it stamped the next
    // time round.
    for (int? waiting; ;) {
      var still = 0;
      for (var after = 0; ;) {
        _checkStopped();
        final limit = _stampPace.size;
        final time = Stopwatch()..start();
        final step = await _stamp(after: after, limit: limit);
        _stampPace.took(step.taken, time.elapsed);
        after = step.last;
        still += step.waiting;
        if (step.taken < limit) break;
      }
      if (still == 0 || waiting != null && still >= waiting) return;
      waiting = still;
    }
  }

  /// Sends the stamped batches in order, the small ones that the steps made
  /// joined into large ones: each takes a trip to the log.
  Future<void> _sendJoined() async {
    while (true) {
      _checkStopped();
      final waiting = await _select(
        'SELECT seq, scope, substr(bytes, -4) AS tail FROM sync_pending '
        'WHERE scope = (SELECT scope FROM sync_pending ORDER BY seq LIMIT 1) '
        'ORDER BY seq',
      );
      if (waiting.isEmpty) return;
      final seqs = <int>[];
      var size = 0;
      for (final row in waiting) {
        size += RowBatch.unpackedSize(row.read<Uint8List>('tail'));
        if (seqs.isNotEmpty && size > maxBatchBytes) break;
        seqs.add(row.read<int>('seq'));
      }
      final batches = await _select(
        'SELECT id, scope, bytes FROM sync_pending WHERE seq '
        'IN (SELECT value FROM json_each(?)) ORDER BY seq',
        [jsonEncode(seqs)],
      );
      var id = batches.first.read<String>('id');
      var bytes = batches.first.read<Uint8List>('bytes');
      if (seqs.length > 1) {
        id = RowSync._newId();
        bytes = await RowBatch.join([
          for (final batch in batches) batch.read<Uint8List>('bytes'),
        ], id);
        // Kept before it is sent, so a retry sends it under the same id.
        await db.transaction(() async {
          await db.customStatement(
            'UPDATE sync_pending SET id = ?, bytes = ? WHERE seq = ?',
            [id, bytes, seqs.first],
          );
          await db.customStatement(
            'DELETE FROM sync_pending WHERE seq '
            'IN (SELECT value FROM json_each(?))',
            [jsonEncode(seqs.sublist(1))],
          );
        });
      }
      await this.log.commit(batches.first.read<String>('scope'), id, bytes);
      await db.customStatement('DELETE FROM sync_pending WHERE seq = ?', [
        seqs.first,
      ]);
    }
  }

  /// Pulls [scope] a step at a time. The batches are fetched beside the
  /// steps and kept (`sync_incoming`) until all of each is applied, so a
  /// pull cut short goes on where it was. The scope's position in its log
  /// moves past a batch only then.
  ///
  /// A few changes, as most rounds bring, go in at once.
  Future<void> _pullInSteps(String scope, RowSteps steps) async {
    final incoming = [
      for (final row in await _select(
        'SELECT position, parts FROM sync_incoming WHERE scope = ? '
        'ORDER BY position',
        [scope],
      ))
        _Incoming.parse(row.read<int>('position'), row.read<String>('parts')),
    ];
    final opened = <int, _Opened>{};
    final seen = {for (final batch in incoming) ...batch.parts.keys};
    var fetched = max(
      incoming.lastOrNull?.position ?? 0,
      await _position(scope),
    );
    var ended = false;
    (Object, StackTrace)? failure;

    final untold = <String>{};
    Stopwatch? told;
    void tell(Set<String> tables) {
      untold.addAll(tables);
      if (told != null && told!.elapsed < steps.tellEvery) return;
      told = Stopwatch()..start();
      _tell({...untold});
      untold.clear();
    }

    // Fetches a step's worth of changes, or what is left.
    Future<void> fetch() async {
      final entries = <LoggedBatch>[];
      final batches = <RowBatch>[];
      var changes = 0;
      try {
        while (!ended && changes <= _applyPace.size) {
          final from = entries.lastOrNull?.position ?? fetched;
          final page = switch (this.log) {
            final PagedRowLog paged => await paged.page(scope, from),
            final whole => await whole.after(scope, from),
          };
          if (page.isEmpty || this.log is! PagedRowLog) ended = true;
          final decoded = await RowBatch.decodeAll([
            for (final entry in page) entry.bytes,
          ]);
          entries.addAll(page);
          batches.addAll(decoded);
          changes += decoded.fold(0, (sum, b) => sum + b.changes.length);
        }
      } on Object catch (error, stackTrace) {
        // What came before it is applied first.
        failure = (error, stackTrace);
        ended = true;
      }
      if (entries.isEmpty) return;
      if (ended && incoming.isEmpty && changes <= _applyPace.size) {
        await _apply(scope, batches, entries.last.position, tell: tell);
        fetched = entries.last.position;
        return;
      }
      final parted = [for (final batch in batches) _part(batch, steps)];
      final kept = [
        for (final (i, entry) in entries.indexed)
          _Incoming(entry.position, {
            for (final MapEntry(:key, :value) in parted[i].parts.entries)
              key: value.length,
            if (parted[i].parts.isEmpty) _shared: 0,
          }, alone: parted[i].alone),
      ];
      await db.transaction(
        () => _write([
          for (final (i, entry) in entries.indexed)
            (
              'INSERT OR REPLACE INTO sync_incoming '
                  '(scope, position, parts, bytes) VALUES (?, ?, ?, ?)',
              [scope, entry.position, kept[i].text(const {}), entry.bytes],
            ),
        ]),
      );
      for (final (i, batch) in batches.indexed) {
        opened[kept[i].position] = _Opened(batch, parted[i].parts);
        seen.addAll(kept[i].parts.keys);
      }
      _closeSome(opened);
      incoming.addAll(kept);
      fetched = entries.last.position;
    }

    Future<void>? fetching;
    try {
      while (true) {
        _checkStopped();
        if (!ended && fetching == null) {
          fetching = fetch()
              .onError((error, stackTrace) {
                failure ??= (error!, stackTrace);
                ended = true;
              })
              .whenComplete(() => fetching = null);
        }
        final stepped =
            incoming.isNotEmpty &&
            await _step(
              scope,
              steps,
              incoming,
              opened,
              () => fetched,
              tell,
              seen: seen,
              more: !ended,
            );
        if (stepped) continue;
        if (fetching case final fetching?) {
          await fetching;
        } else if (incoming.isEmpty) {
          break;
        }
      }
    } finally {
      // Nothing of this pull may go on after it.
      await fetching;
      if (untold.isNotEmpty) _tell(untold);
    }
    if (failure case (final error, final stackTrace)?) {
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// [batch]'s changes by the part of the scope they are in.
  ({Map<int, List<RowChange>> parts, bool alone}) _part(
    RowBatch batch,
    RowSteps steps,
  ) {
    final parts = <int, List<RowChange>>{};
    for (final change in batch.changes) {
      final part = steps.partOf?.call(change.table, change.uid) ?? _shared;
      if (part == _shared && change is RowDelete) {
        return (parts: {_shared: batch.changes.toList()}, alone: true);
      }
      (parts[part] ??= []).add(change);
    }
    return (parts: parts, alone: false);
  }

  /// Applies the changes that come next, as many as fit in a step: what
  /// every part needs, then the parts nearest to where the user is.
  ///
  /// While [more] is on its way, a part the last batch holds waits for it,
  /// as it may go on there: a chapter shouldn't show up in part. And while
  /// the part the user is at isn't among those that came ([seen]), the rest
  /// waits too, so that it is fetched the sooner. Returns false when that
  /// leaves nothing to apply.
  Future<bool> _step(
    String scope,
    RowSteps steps,
    List<_Incoming> incoming,
    Map<int, _Opened> opened,
    int Function() fetched,
    void Function(Set<String> tables) tell, {
    required Set<int> seen,
    required bool more,
  }) async {
    final size = _applyPace.size;
    final first = incoming.first;
    final open = first.alone
        ? [first]
        : incoming.takeWhile((batch) => !batch.alone).toList();

    final chosen = <int>{};
    if (open.any((batch) => batch.parts.containsKey(_shared))) {
      chosen.add(_shared);
    } else {
      final sizes = <int, int>{};
      for (final batch in open) {
        batch.parts.forEach(
          (part, size) => sizes[part] = (sizes[part] ?? 0) + size,
        );
      }
      if (more) incoming.last.parts.keys.forEach(sizes.remove);
      if (sizes.isEmpty) return false;
      final at = await steps.placeIn?.call(scope);
      if (more && at != null && !seen.contains(at)) return false;
      final place = at ?? 0;
      final nearest = sizes.keys.toList()
        ..sort((a, b) {
          final byDistance = RowSteps.distance(
            a,
            place,
          ).compareTo(RowSteps.distance(b, place));
          return byDistance != 0 ? byDistance : b.compareTo(a);
        });
      var count = 0;
      for (final part in nearest) {
        count += sizes[part]!;
        if (chosen.isNotEmpty && count > size) break;
        chosen.add(part);
      }
    }

    final pieces = <RowBatch>[];
    final done = <_Incoming, Set<int>>{};
    final cut = <(List<RowChange>, int)>[];
    var count = 0;
    for (final batch in open) {
      final its = chosen.where(batch.parts.containsKey).toSet();
      if (its.isEmpty) continue;
      if (count >= size && chosen.contains(_shared)) break;
      final (source, parts) = switch (await _open(
        scope,
        batch,
        steps,
        opened,
      )) {
        _Opened(:final batch, :final parts) => (batch, parts),
      };
      final changes = <RowChange>[];
      for (final part in its) {
        final all = parts[part] ?? const <RowChange>[];
        // Only what every part needs may take several steps: a part comes
        // whole, so a chapter never shows half.
        final fits = part == _shared
            ? min(all.length, size - count)
            : all.length;
        changes.addAll(all.take(fits));
        cut.add((all, fits));
        count += fits;
        if (fits == all.length) (done[batch] ??= {}).add(part);
      }
      pieces.add(
        RowBatch(
          id: source.id,
          scope: scope,
          device: source.device,
          changes: changes,
          baseline: source.baseline,
        ),
      );
    }

    bool finishes(_Incoming batch) =>
        batch.parts.keys.every(done[batch]?.contains ?? (_) => false);
    final time = Stopwatch()..start();
    await _apply(
      scope,
      pieces,
      null,
      last: incoming.every(finishes),
      tell: tell,
      record: () async {
        for (final MapEntry(key: batch, value: parts) in done.entries) {
          final left = batch.text(parts);
          await db.customStatement(
            finishes(batch)
                ? 'DELETE FROM sync_incoming WHERE scope = ?1 AND position = ?2'
                : 'UPDATE sync_incoming SET parts = ?3 '
                      'WHERE scope = ?1 AND position = ?2',
            [scope, batch.position, if (!finishes(batch)) left],
          );
        }
        final next = (await _select(
          'SELECT min(position) AS next FROM sync_incoming WHERE scope = ?',
          [scope],
        )).single.readNullable<int>('next');
        await _moveTo(scope, next == null ? fetched() : next - 1);
      },
    );
    _applyPace.took(count, time.elapsed);

    for (final (all, fits) in cut) {
      if (all.isNotEmpty) all.removeRange(0, fits);
    }
    incoming.removeWhere((batch) {
      if (!finishes(batch)) return false;
      opened.remove(batch.position);
      return true;
    });
    for (final MapEntry(key: batch, value: parts) in done.entries) {
      parts.forEach(batch.parts.remove);
    }
    return true;
  }

  /// [incoming] decoded, with the parts it still has. The last few used stay
  /// in memory: neighbouring chapters are mostly in the same batches.
  Future<_Opened> _open(
    String scope,
    _Incoming incoming,
    RowSteps steps,
    Map<int, _Opened> opened,
  ) async {
    var found = opened.remove(incoming.position);
    if (found == null) {
      final row = (await _select(
        'SELECT bytes FROM sync_incoming WHERE scope = ? AND position = ?',
        [scope, incoming.position],
      )).single;
      final batch = (await RowBatch.decodeAll([
        row.read<Uint8List>('bytes'),
      ])).single;
      found = _Opened(
        batch,
        incoming.alone
            ? {_shared: batch.changes.toList()}
            : _part(batch, steps).parts,
      );
    }
    opened[incoming.position] = found;
    _closeSome(opened);
    return found;
  }

  /// Lets go of the batches used longest ago, which come first.
  void _closeSome(Map<int, _Opened> opened) {
    var size = opened.values.fold(0, (sum, batch) => sum + batch.size);
    while (size > _keptOpen && opened.length > 1) {
      size -= opened.remove(opened.keys.first)!.size;
    }
  }

  static const _keptOpen = 20000;
}
