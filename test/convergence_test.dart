import 'dart:math';

import 'package:drift_row_sync/drift_row_sync.dart';
import 'package:drift_row_sync/testing/memory_row_log.dart';
import 'package:test/test.dart';

import 'support/devices.dart';

/// Three devices write at random, go offline, lose replies and sync in any
/// order; once all have synced, all hold the same rows.
void main() {
  for (var seed = 1; seed <= 40; seed++) {
    test('run $seed', () => _run(seed), timeout: const Timeout.factor(4));
  }
  // Stories and chapters that later edits keep come together the same.
  for (var seed = 41; seed <= 60; seed++) {
    test(
      'run $seed, kept by later edits',
      () => _run(seed, keptByLaterEdits: {'stories', 'chapters'}),
      timeout: const Timeout.factor(4),
    );
  }
  // Suggestions used here and unset there, which once came out different.
  for (final seed in [152, 199, 245, 376]) {
    test('run $seed', () => _run(seed), timeout: const Timeout.factor(4));
  }
  // Some of the devices take what comes in steps of a change or two, with
  // messages in parts of their own, each with its suggestions.
  for (var seed = 61; seed <= 100; seed++) {
    test(
      'run $seed, in steps',
      () => _run(
        seed,
        keptByLaterEdits: seed.isEven ? {'stories', 'chapters'} : const {},
        inSteps: true,
      ),
      timeout: const Timeout.factor(4),
    );
  }
}

int? _part(String table, String uid) => switch (table) {
  'messages' => uid.codeUnits.last % 4,
  'suggestions' => int.parse(uid.split('-').last) % 4,
  _ => null,
};

Future<void> _run(
  int seed, {
  Set<String> keptByLaterEdits = const {},
  bool inSteps = false,
}) async {
  final random = Random(seed);
  final log = MemoryRowLog();
  final scopes = <String>['library'];

  Future<void> keepAsVariant(Device device, RowConflict conflict) async {
    final message = (await device.rows(
      'messages',
      'id = ${conflict.key}',
    )).single;
    await device.insert('messages', {
      'chapter_id': message['chapter_id'],
      'content': conflict.lost,
      'order': message['order'],
      'variant_index': 1,
    });
  }

  final links = [for (var i = 0; i < 3; i++) LossyLog(log)];
  final devices = [
    for (final (i, link) in links.indexed)
      await Device.open(
        'device$i',
        link,
        onMessageConflict: (device, conflict) async {
          if (conflict.column == 'content') {
            await keepAsVariant(device, conflict);
          }
        },
        keptByLaterEdits: keptByLaterEdits,
        maxBatchBytes: inSteps ? 2000 : RowSync.defaultMaxBatchBytes,
        steps: inSteps && i > 0
            ? RowSteps(
                partOf: _part,
                placeIn: (_) async => i,
                busy: Duration.zero,
                smallest: i,
              )
            : null,
      ),
  ];

  Future<int?> pick(Device device, String table) async {
    final rows = await device.rows(table);
    if (rows.isEmpty) return null;
    return rows[random.nextInt(rows.length)]['id']! as int;
  }

  Future<void> step(Device device, LossyLog link) async {
    switch (random.nextInt(40)) {
      case 0 when (await device.rows('stories')).length < 3:
        final story = await device.insert('stories', {'title': 'S'});
        scopes.add(await device.uidOf('stories', story));
      case 1 || 2:
        if (await pick(device, 'stories') case final story?) {
          await device.insert('chapters', {
            'story_id': story,
            'number': random.nextInt(9),
            'summary': '',
          });
        }
      case >= 3 && <= 8:
        if (await pick(device, 'chapters') case final chapter?) {
          await device.insert('messages', {
            'chapter_id': chapter,
            'content': 'm${random.nextInt(1000)}',
            'order': random.nextDouble(),
            if (random.nextBool()) 'prompt_id': await pick(device, 'prompts'),
          });
        }
      case >= 9 && <= 17:
        if (await pick(device, 'messages') case final message?) {
          await device.update('messages', message, {
            'content': 'e${random.nextInt(1000)}',
          });
        }
      case 18:
        if (await pick(device, 'stories') case final story?) {
          await device.update('stories', story, {
            if (random.nextBool()) 'title': 't${random.nextInt(99)}',
            'pacing': random.nextInt(5),
          });
        }
      case 19:
        if (await pick(device, 'messages') case final message?) {
          await device.db.customStatement(
            'DELETE FROM suggestions WHERE message_id = ?',
            [message],
          );
          await device.db.customStatement(
            'UPDATE branches SET root_message_id = NULL '
            'WHERE root_message_id = ?',
            [message],
          );
          await device.delete('messages', message);
        }
      case 20 when random.nextInt(3) == 0:
        if (await pick(device, 'chapters') case final chapter?) {
          // As the app does: the chapter's rows first.
          await device.db.customStatement(
            'DELETE FROM suggestions WHERE message_id IN '
            '(SELECT id FROM messages WHERE chapter_id = ?)',
            [chapter],
          );
          await device.db.customStatement(
            'UPDATE branches SET root_message_id = NULL WHERE root_message_id '
            'IN (SELECT id FROM messages WHERE chapter_id = ?)',
            [chapter],
          );
          await device.db.customStatement(
            'DELETE FROM messages WHERE chapter_id = ?',
            [chapter],
          );
          await device.db.customStatement(
            'DELETE FROM memories WHERE chapter_id = ?',
            [chapter],
          );
          await device.delete('chapters', chapter);
        }
      case 21 || 22:
        if (await pick(device, 'messages') case final message?) {
          await device.insert('suggestions', {
            // In the part of its message ([_part]).
            'uid':
                's${random.nextInt(1 << 32)}-'
                '${(await device.uidOf('messages', message)).codeUnits.last}',
            'message_id': message,
            'text': 'x',
          });
        }
      case 23 || 24:
        if (await pick(device, 'suggestions') case final suggestion?) {
          await device.update('suggestions', suggestion, {
            'is_used': random.nextInt(2),
          });
        }
      case 25:
        if (await pick(device, 'stories') case final story?) {
          final branch = await device.insert('branches', {
            'story_id': story,
            'name': 'b',
          });
          if (await pick(device, 'messages') case final message?) {
            await device.update('messages', message, {'branch_id': branch});
            await device.update('branches', branch, {
              'root_message_id': message,
            });
          }
        }
      case 26:
        if (await pick(device, 'branches') case final branch?) {
          await device.db.customStatement(
            'UPDATE messages SET branch_id = NULL WHERE branch_id = ?',
            [branch],
          );
          await device.delete('branches', branch);
        }
      case 27:
        await device.insert('prompts', {'name': 'p', 'content': 'c'});
      case 28:
        if (await pick(device, 'chapters') case final chapter?) {
          await device.insert('memories', {
            'id': 'mem-${random.nextInt(1 << 32)}',
            'story_id': await device.value(
              'SELECT story_id FROM chapters WHERE id = ?',
              [chapter],
            ),
            'chapter_id': chapter,
            'name': 'n',
          });
        }
      case 29:
        link.offline = random.nextInt(3) == 0;
        link.loseNextReply = random.nextInt(4) == 0;
      case >= 30:
        final some = [
          for (final scope in scopes)
            if (random.nextBool()) scope,
        ];
        try {
          await device.sync.sync(some);
        } on StateError {
          // Offline, or the reply was lost: the next round retries.
        }
    }
  }

  for (var i = 0; i < 300; i++) {
    final index = random.nextInt(devices.length);
    await step(devices[index], links[index]);
  }

  for (final link in links) {
    link
      ..offline = false
      ..loseNextReply = false;
  }
  // Rounds until one sends nothing: what the conflict rules write after a
  // round needs another to reach the others.
  var rounds = 0;
  int logged() => scopes.fold(0, (sum, scope) => sum + log.length(scope));
  for (var before = -1; before != logged(); rounds++) {
    expect(rounds, lessThan(6), reason: 'it settles');
    before = logged();
    for (final device in devices) {
      await device.sync.sync(scopes);
    }
  }
  final expected = await devices.first.snapshot();
  for (final device in devices.skip(1)) {
    expect(await device.snapshot(), expected, reason: device.name);
  }
  for (final device in devices) {
    expect(await device.value('SELECT count(*) FROM sync_outbox'), 0);
    expect(await device.value('SELECT count(*) FROM sync_pending'), 0);
    expect(await device.value('SELECT count(*) FROM sync_parked'), 0);
    expect(await device.value('SELECT count(*) FROM sync_incoming'), 0);
    await device.close();
  }
}
