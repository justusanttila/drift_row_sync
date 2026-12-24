import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import 'package:drift/drift.dart' show TableUpdate, TableUpdateQuery;
import 'package:drift_row_sync/drift_row_sync.dart';
import 'package:drift_row_sync/testing/memory_row_log.dart';
import 'package:test/test.dart';

import 'support/devices.dart';

void main() {
  late MemoryRowLog log;
  final open = <Device>[];

  setUp(() => log = MemoryRowLog());
  tearDown(() async {
    for (final device in open) {
      await device.close();
    }
    open.clear();
  });

  Future<Device> device(
    String name, {
    RowLog? through,
    Future<void> Function(Device device, RowConflict conflict)?
    onMessageConflict,
    int maxBatchBytes = RowSync.defaultMaxBatchBytes,
    Set<String> keptByLaterEdits = const {},
  }) async {
    final device = await Device.open(
      name,
      through ?? log,
      onMessageConflict: onMessageConflict,
      maxBatchBytes: maxBatchBytes,
      keptByLaterEdits: keptByLaterEdits,
    );
    open.add(device);
    return device;
  }

  /// A story with one chapter and one message on [device].
  Future<({int story, int chapter, int message})> story(Device device) async {
    final story = await device.insert('stories', {'title': 'Night'});
    final chapter = await device.insert('chapters', {
      'story_id': story,
      'number': 1,
      'summary': '',
    });
    final message = await device.insert('messages', {
      'chapter_id': chapter,
      'content': 'Once',
      'order': 1.0,
    });
    return (story: story, chapter: chapter, message: message);
  }

  Future<List<String>> scopesOf(Device device) => device.sync.scopes();

  /// Every device syncs every scope it knows of, twice over.
  Future<void> settle(List<Device> devices, List<String> scopes) async {
    for (var round = 0; round < 2; round++) {
      for (final device in devices) {
        await device.sync.sync(scopes);
      }
    }
  }

  group('capture', () {
    test('a new row gets a uid, and writes wait in the outbox', () async {
      final a = await device('a');
      final ids = await story(a);
      expect(await a.uidOf('stories', ids.story), matches(_uuidV7));
      expect(await a.value('SELECT count(*) FROM sync_outbox'), 3);

      await a.update('stories', ids.story, {'active_branch_id': 4});
      expect(
        await a.value('SELECT count(*) FROM sync_outbox'),
        3,
        reason: 'the active branch stays on the device',
      );
      await a.update('stories', ids.story, {'title': 'Day'});
      await a.delete('messages', ids.message);
      expect(await a.value('SELECT count(*) FROM sync_outbox'), 5);
    });

    test('a uid set again before the row synced makes it a new row', () async {
      final a = await device('a');
      final story = await a.insert('stories', {'title': 'Night'});
      await a.update('stories', story, {'uid': 'chosen-by-the-app'});
      await a.sync.push();
      expect(log.length('chosen-by-the-app'), 1);

      final b = await device('b');
      await b.sync.sync(['chosen-by-the-app']);
      expect(await b.uidOf('stories', 1), 'chosen-by-the-app');
      expect(await b.rows('stories'), hasLength(1));

      await expectLater(
        a.update('stories', story, {'uid': 'another'}),
        throwsA(anything),
        reason: 'once synced, a row keeps its uid',
      );
    });

    test('rows there before sync was installed get uids', () async {
      final db = TestDatabase();
      addTearDown(db.close);
      for (final statement in schema) {
        await db.customStatement(statement);
      }
      await db.customStatement("INSERT INTO stories (title) VALUES ('Old')");
      await RowSync(db, registry(), device: 'a', log: log).install();
      final uid = await db.customSelect('SELECT uid FROM stories').getSingle();
      expect(uid.read<String>('uid'), matches(_uuidV7));
    });

    test('rows written before sync was installed go out at the first '
        'round, once', () async {
      final db = TestDatabase();
      addTearDown(db.close);
      for (final statement in schema) {
        await db.customStatement(statement);
      }
      await db.customStatement("INSERT INTO stories (title) VALUES ('Old')");
      await db.customStatement(
        "INSERT INTO chapters (story_id, number, summary) VALUES (1, 1, 'A')",
      );
      await db.customStatement(
        "INSERT INTO prompts (name, content) VALUES ('Noir', 'Rain.')",
      );
      final sync = RowSync(db, registry(), device: 'a', log: log);
      await sync.install();
      await sync.install();
      final uid = (await db.customSelect('SELECT uid FROM stories').getSingle())
          .read<String>('uid');
      await sync.sync([uid, 'library']);

      final b = await device('b');
      await b.sync.sync([uid, 'library']);
      expect((await b.rows('stories')).single['title'], 'Old');
      expect((await b.rows('chapters')).single['summary'], 'A');
      expect((await b.rows('prompts')).single['content'], 'Rain.');

      await RowSync(db, registry(), device: 'a', log: log).install();
      expect(
        (await db
                .customSelect('SELECT count(*) AS n FROM sync_outbox')
                .getSingle())
            .read<int>('n'),
        0,
        reason: 'installed again, nothing is sent again',
      );
    });

    test('a row made and deleted between rounds never leaves', () async {
      final a = await device('a');
      final ids = await story(a);
      await a.delete('messages', ids.message);
      await a.sync.push();
      final b = await device('b');
      await b.sync.sync(await scopesOf(a));
      expect(await b.rows('messages'), isEmpty);
      expect(await b.rows('chapters'), hasLength(1));
    });
  });

  group('two devices', () {
    test('a story written on one shows on the other', () async {
      final a = await device('a');
      final ids = await story(a);
      await a.insert('memories', {
        'id': 'mem-1',
        'story_id': ids.story,
        'chapter_id': ids.chapter,
        'name': 'Ada',
      });
      await a.sync.push();
      final storyUid = await a.uidOf('stories', ids.story);
      expect(log.length(storyUid), 1, reason: 'one batch for the story');

      final b = await device('b');
      await b.sync.sync([storyUid]);
      expect(await b.snapshot(), await a.snapshot());
      expect(
        await b.value('SELECT count(*) FROM sync_outbox'),
        0,
        reason: 'what was pulled is not sent back',
      );
      expect(b.applied.map((c) => (c.table, c.kind, c.device)), [
        ('stories', AppliedKind.inserted, 'a'),
        ('chapters', AppliedKind.inserted, 'a'),
        ('messages', AppliedKind.inserted, 'a'),
        ('memories', AppliedKind.inserted, 'a'),
      ]);
      final chapter = await b.idOf('chapters', await a.uidOf('chapters', 1));
      final message = (await b.rows('messages')).single;
      expect(message['chapter_id'], chapter, reason: 'keys are local');
      expect(message['order'], 1.0);
    });

    test('each device changing a different field keeps both', () async {
      final a = await device('a');
      final b = await device('b');
      final ids = await story(a);
      final scope = await a.uidOf('stories', ids.story);
      await settle([a, b], [scope]);

      await a.update('stories', ids.story, {'title': 'Dawn'});
      final onB = (await b.idOf('stories', scope))!;
      await b.update('stories', onB, {'pacing': 5});
      await settle([a, b], [scope]);
      for (final device in [a, b]) {
        final row = (await device.rows('stories')).single;
        expect((row['title'], row['pacing']), ('Dawn', 5));
      }
      expect([...a.conflicts, ...b.conflicts], isEmpty);
    });

    test('an edit made after seeing another is no conflict', () async {
      final a = await device('a');
      final b = await device('b');
      final ids = await story(a);
      final scope = await a.uidOf('stories', ids.story);
      await settle([a, b], [scope]);
      await a.update('messages', ids.message, {'content': 'Twice'});
      await settle([a, b], [scope]);
      await b.update('messages', ids.message, {'content': 'Thrice'});
      await settle([a, b], [scope]);
      expect((await a.rows('messages')).single['content'], 'Thrice');
      expect([...a.conflicts, ...b.conflicts], isEmpty);
    });

    test('a concurrent edit that loses is handed to the app once', () async {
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

      final a = await device('a', onMessageConflict: keepAsVariant);
      final b = await device('b', onMessageConflict: keepAsVariant);
      final ids = await story(a);
      final scope = await a.uidOf('stories', ids.story);
      await settle([a, b], [scope]);

      await a.update('messages', ids.message, {'content': 'From a'});
      await a.sync.push();
      await Future<void>.delayed(const Duration(milliseconds: 3));
      final onB = (await b.idOf('messages', await a.uidOf('messages', 1)))!;
      await b.update('messages', onB, {'content': 'From b'});
      await settle([a, b], [scope]);

      expect(a.conflicts, hasLength(1), reason: "a's text lost");
      expect(a.conflicts.single.lost, 'From a');
      expect(a.conflicts.single.kept, 'From b');
      expect(a.conflicts.single.keptBy, 'b');
      expect(b.conflicts, isEmpty);
      for (final device in [a, b]) {
        expect([
          for (final row in await device.rows('messages')) row['content'],
        ], unorderedEquals(['From b', 'From a']));
      }
      expect(await b.snapshot(), await a.snapshot());
    });

    test('an offline edit keeps the time it was made, though the device '
        'wrote elsewhere later', () async {
      final a = await device('a');
      final b = await device('b');
      final ids = await story(a);
      final scope = await a.uidOf('stories', ids.story);
      await settle([a, b], [scope]);
      final onB = (await b.idOf('messages', await a.uidOf('messages', 1)))!;

      // b, offline, edits the message first, a edits it later, and only
      // then b renames the story (a table synced before messages).
      await b.update('messages', onB, {'content': 'From b'});
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await a.update('messages', ids.message, {'content': 'From a'});
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await b.update('stories', 1, {'title': 'Dawn'});
      await settle([a, b], [scope]);

      for (final device in [a, b]) {
        final message = (await device.rows('messages')).single;
        expect(message['content'], 'From a', reason: device.name);
        expect((await device.rows('stories')).single['title'], 'Dawn');
      }
    });

    test('a suggestion once used stays used', () async {
      final a = await device('a');
      final b = await device('b');
      final ids = await story(a);
      final suggestion = await a.insert('suggestions', {
        'message_id': ids.message,
        'text': 'Run',
      });
      final scope = await a.uidOf('stories', ids.story);
      await settle([a, b], [scope]);

      final onB = (await b.idOf(
        'suggestions',
        await a.uidOf('suggestions', suggestion),
      ))!;
      await b.update('suggestions', onB, {'is_used': 1});
      await b.sync.push();
      await Future<void>.delayed(const Duration(milliseconds: 3));
      await a.update('suggestions', suggestion, {'text': 'Hide'});
      await a.update('suggestions', suggestion, {'is_used': 0});
      await settle([a, b], [scope]);
      for (final device in [a, b]) {
        final row = (await device.rows('suggestions')).single;
        expect((row['text'], row['is_used']), ('Hide', 1));
      }
    });

    test('a device unsetting a used suggestion gets it back', () async {
      final a = await device('a');
      final b = await device('b');
      final ids = await story(a);
      final suggestion = await a.insert('suggestions', {
        'message_id': ids.message,
        'text': 'Run',
        'is_used': 1,
      });
      final scope = await a.uidOf('stories', ids.story);
      await settle([a, b], [scope]);
      await b.update(
        'suggestions',
        (await b.rows('suggestions')).single['id']!,
        {'is_used': 0},
      );
      await settle([b, a], [scope]);
      expect((await a.rows('suggestions')).single['is_used'], 1);
      expect((await b.rows('suggestions')).single['is_used'], 1);
      expect(suggestion, isPositive);
    });

    test('one unset on two devices comes back on both', () async {
      final devices = [for (final name in 'abc'.split('')) await device(name)];
      final [a, b, c] = devices;
      final ids = await story(a);
      await a.insert('suggestions', {
        'message_id': ids.message,
        'text': 'Run',
        'is_used': 1,
      });
      final scope = await a.uidOf('stories', ids.story);
      await settle(devices, [scope]);

      // c unsets it first but sends it last, so a hears of the later one
      // before the earlier.
      for (final device in [c, b]) {
        await device.update(
          'suggestions',
          (await device.rows('suggestions')).single['id']!,
          {'is_used': 0},
        );
        await Future<void>.delayed(const Duration(milliseconds: 3));
      }
      await b.sync.push();
      await c.sync.push();
      await settle([a, b, c], [scope]);
      for (final device in devices) {
        expect(
          (await device.rows('suggestions')).single['is_used'],
          1,
          reason: device.name,
        );
      }
    });

    test('what a conflict rule writes leaves in the same round', () async {
      Future<void> keepAsVariant(Device device, RowConflict conflict) async {
        await device.insert('messages', {
          'chapter_id': (await device.rows('chapters')).single['id'],
          'content': conflict.lost,
          'order': 1.0,
          'variant_index': 1,
        });
      }

      final a = await device('a', onMessageConflict: keepAsVariant);
      final b = await device('b');
      final ids = await story(a);
      final scope = await a.uidOf('stories', ids.story);
      await settle([a, b], [scope]);
      await a.update('messages', ids.message, {'content': 'From a'});
      await a.sync.push();
      await Future<void>.delayed(const Duration(milliseconds: 3));
      await b.update('messages', (await b.rows('messages')).single['id']!, {
        'content': 'From b',
      });
      await b.insert('prompts', {'name': 'Terse', 'content': 'Be brief.'});
      await b.sync.push();

      // The library comes after the story, and its round stamps the
      // variant before the last send.
      await a.sync.sync([scope, 'library']);
      expect(await a.value('SELECT count(*) FROM sync_pending'), 0);
      await b.sync.sync([scope]);
      expect(await b.rows('messages'), hasLength(2));
    });

    test('a conflict on a row deleted in the same round is let go', () async {
      final a = await device('a');
      final b = await device(
        'b',
        onMessageConflict: (device, conflict) async =>
            fail('the message is gone'),
      );
      final ids = await story(a);
      final scope = await a.uidOf('stories', ids.story);
      await settle([a, b], [scope]);
      await b.update('messages', (await b.rows('messages')).single['id']!, {
        'content': 'From b',
      });
      await Future<void>.delayed(const Duration(milliseconds: 3));
      await a.update('messages', ids.message, {'content': 'From a'});
      await a.sync.push();
      await a.delete('messages', ids.message);
      await a.sync.push();
      await b.sync.sync([scope]);
      expect(await b.rows('messages'), isEmpty);
    });

    test('blobs travel', () async {
      final a = await device('a');
      final b = await device('b');
      final ids = await story(a);
      await a.update('messages', ids.message, {
        'data': Uint8List.fromList([0, 1, 255]),
      });
      final scope = await a.uidOf('stories', ids.story);
      await settle([a, b], [scope]);
      expect((await b.rows('messages')).single['data'], [0, 1, 255]);
    });

    test('pulled rows wake the app\'s queries', () async {
      final a = await device('a');
      final b = await device('b');
      final ids = await story(a);
      await a.sync.push();
      final updates = <Set<TableUpdate>>[];
      final subscription = b.db
          .tableUpdates(TableUpdateQuery.onTableName('messages'))
          .listen(updates.add);
      addTearDown(subscription.cancel);
      await b.sync.sync([await a.uidOf('stories', ids.story)]);
      await Future<void>.delayed(Duration.zero);
      expect(updates, isNotEmpty);
    });
  });

  group('deletion', () {
    test(
      'a deleted chapter takes its messages, even ones made meanwhile',
      () async {
        final a = await device('a');
        final b = await device('b');
        final ids = await story(a);
        final scope = await a.uidOf('stories', ids.story);
        await settle([a, b], [scope]);

        await a.delete('messages', ids.message);
        await a.delete('chapters', ids.chapter);
        final chapter = (await b.rows('chapters')).single['id']! as int;
        final messageOnB = (await b.rows('messages')).single['id']!;
        await b.update('messages', messageOnB, {'content': 'Edited'});
        await b.insert('messages', {
          'chapter_id': chapter,
          'content': 'Added',
          'order': 2.0,
        });
        await a.sync.push();
        await settle([b, a], [scope]);

        for (final device in [a, b]) {
          expect(await device.rows('chapters'), isEmpty);
          expect(await device.rows('messages'), isEmpty);
          expect(await device.rows('stories'), hasLength(1));
        }
        expect(await b.snapshot(), await a.snapshot());
      },
    );

    test('a deleted branch leaves its messages unassigned', () async {
      final a = await device('a');
      final b = await device('b');
      final ids = await story(a);
      final branch = await a.insert('branches', {
        'story_id': ids.story,
        'name': 'Alt',
      });
      await a.update('messages', ids.message, {'branch_id': branch});
      final scope = await a.uidOf('stories', ids.story);
      await settle([a, b], [scope]);
      expect((await b.rows('messages')).single['branch_id'], isNotNull);

      await a.update('messages', ids.message, {'branch_id': null});
      await a.delete('branches', branch);
      await settle([a, b], [scope]);
      expect(await b.rows('branches'), isEmpty);
      expect((await b.rows('messages')).single['branch_id'], isNull);
      expect(await b.snapshot(), await a.snapshot());
    });

    test(
      'a row deleted elsewhere is not brought back by an old edit',
      () async {
        final offline = LossyLog(log);
        final a = await device('a');
        final b = await device('b', through: offline);
        final ids = await story(a);
        final scope = await a.uidOf('stories', ids.story);
        await settle([a, b], [scope]);

        offline.offline = true;
        final onB = (await b.rows('messages')).single['id']!;
        await b.update('messages', onB, {'content': 'Offline edit'});
        await a.delete('messages', ids.message);
        await a.sync.push();
        offline.offline = false;
        await settle([b, a], [scope]);
        for (final device in [a, b]) {
          expect(await device.rows('messages'), isEmpty);
        }
      },
    );
  });

  group('edits after a deletion', () {
    const kept = {'stories', 'chapters'};

    /// a deletes the story while b is offline; b edits its message before
    /// or after that, then comes back.
    Future<List<Device>> deleteWhileOffline({
      required bool editAfter,
      Device? third,
    }) async {
      final offline = LossyLog(log);
      final a = await device('a', keptByLaterEdits: kept);
      final b = await device('b', through: offline, keptByLaterEdits: kept);
      final ids = await story(a);
      final scope = await a.uidOf('stories', ids.story);
      await settle([a, b], [scope]);

      offline.offline = true;
      final onB = (await b.rows('messages')).single['id']!;
      Future<void> edit() async {
        await b.update('messages', onB, {'content': 'Went on'});
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }

      if (!editAfter) await edit();
      await a.delete('messages', ids.message);
      await a.delete('chapters', ids.chapter);
      await a.delete('stories', ids.story);
      await a.sync.push();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      if (editAfter) await edit();
      offline.offline = false;
      await settle([b, a], [scope]);
      return [a, b];
    }

    test('a story deleted on one device comes back with what another '
        'wrote in it after', () async {
      final devices = await deleteWhileOffline(editAfter: true);
      for (final device in devices) {
        expect(await device.rows('stories'), hasLength(1), reason: device.name);
        expect(await device.rows('chapters'), hasLength(1));
        expect((await device.rows('messages')).single['content'], 'Went on');
      }
      expect(await devices[0].snapshot(), await devices[1].snapshot());
    });

    test('edits made before the deletion do not keep it', () async {
      final devices = await deleteWhileOffline(editAfter: false);
      for (final device in devices) {
        expect(await device.rows('stories'), isEmpty, reason: device.name);
        expect(await device.rows('chapters'), isEmpty);
        expect(await device.rows('messages'), isEmpty);
      }
    });

    test('a chapter comes back whole when a message is added after its '
        'deletion, on a device that had seen the deletion of others', () async {
      final offline = LossyLog(log);
      final a = await device('a', keptByLaterEdits: kept);
      final b = await device('b', through: offline, keptByLaterEdits: kept);
      final c = await device('c', keptByLaterEdits: kept);
      final ids = await story(a);
      await a.insert('messages', {
        'chapter_id': ids.chapter,
        'content': 'Twice',
        'order': 2.0,
      });
      final scope = await a.uidOf('stories', ids.story);
      await settle([a, b, c], [scope]);

      offline.offline = true;
      await a.delete('messages', ids.message);
      await a.delete('messages', ids.message + 1);
      await a.delete('chapters', ids.chapter);
      await a.sync.sync([scope]);
      await c.sync.sync([scope]);
      expect(await c.rows('chapters'), isEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final chapter = (await b.rows('chapters')).single['id']!;
      await b.insert('messages', {
        'chapter_id': chapter,
        'content': 'Thrice',
        'order': 3.0,
      });
      offline.offline = false;
      await settle([b, a, c], [scope]);

      for (final device in [a, b, c]) {
        expect(
          [for (final m in await device.rows('messages')) m['content']],
          unorderedEquals(['Once', 'Twice', 'Thrice']),
          reason: device.name,
        );
        expect(await device.rows('chapters'), hasLength(1));
      }
      expect(await b.snapshot(), await a.snapshot());
      expect(await c.snapshot(), await a.snapshot());
    });

    test('a deletion known only by its time takes a story not written '
        'in since', () async {
      final a = await device('a', keptByLaterEdits: kept);
      final ids = await story(a);
      final scope = await a.uidOf('stories', ids.story);
      await a.sync.sync([scope]);
      await Future<void>.delayed(const Duration(milliseconds: 5));

      final stays = await a.sync.deletedElsewhere(
        'stories',
        scope,
        DateTime.now(),
      );
      expect(stays, isFalse);
      expect(await a.rows('stories'), isEmpty);
      expect(await a.rows('messages'), isEmpty);
    });

    test('a deletion known only by its time keeps a story written in '
        'after it, and sends it back', () async {
      final a = await device('a', keptByLaterEdits: kept);
      final b = await device('b', keptByLaterEdits: kept);
      final ids = await story(a);
      final scope = await a.uidOf('stories', ids.story);
      await settle([a, b], [scope]);

      final deletedAt = DateTime.now();
      final onB = (await b.rows('stories')).single['id']!;
      await b.db.customStatement('DELETE FROM messages');
      await b.db.customStatement('DELETE FROM chapters');
      await b.delete('stories', onB);
      await b.sync.push();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await a.update('messages', ids.message, {'content': 'Went on'});

      expect(
        await a.sync.deletedElsewhere('stories', scope, deletedAt),
        isTrue,
      );
      await settle([a, b], [scope]);
      for (final device in [a, b]) {
        expect(await device.rows('stories'), hasLength(1), reason: device.name);
        expect((await device.rows('messages')).single['content'], 'Went on');
      }
      expect(await b.snapshot(), await a.snapshot());
    });

    test('a table that has not opted in stays deleted', () async {
      final offline = LossyLog(log);
      final a = await device('a', keptByLaterEdits: kept);
      final b = await device('b', through: offline, keptByLaterEdits: kept);
      final ids = await story(a);
      final scope = await a.uidOf('stories', ids.story);
      await settle([a, b], [scope]);

      offline.offline = true;
      await a.delete('messages', ids.message);
      await a.sync.push();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final onB = (await b.rows('messages')).single['id']!;
      await b.update('messages', onB, {'content': 'Went on'});
      offline.offline = false;
      await settle([b, a], [scope]);
      for (final device in [a, b]) {
        expect(await device.rows('messages'), isEmpty);
      }
    });
  });

  group('required references', () {
    test('a row whose required reference came empty waits', () async {
      final a = await device('a');
      final b = await device('b');
      final ids = await story(a);
      // Written on a with a chapter that isn't there.
      await a.insert('memories', {
        'id': 'mem-1',
        'story_id': ids.story,
        'chapter_id': 999,
        'name': 'Ada',
      });
      await a.sync.push();
      await b.sync.sync([await a.uidOf('stories', ids.story)]);
      expect(
        await b.rows('chapters'),
        hasLength(1),
        reason: 'the rest went in',
      );
      expect(await b.rows('memories'), isEmpty);
      expect(await b.value('SELECT count(*) FROM sync_parked'), 1);
    });

    test('a deleted row takes the rows that require it', () async {
      final a = await device('a');
      final b = await device('b');
      final ids = await story(a);
      await a.insert('memories', {
        'id': 'mem-1',
        'story_id': ids.story,
        'chapter_id': ids.chapter,
        'name': 'Ada',
      });
      final scope = await a.uidOf('stories', ids.story);
      await settle([a, b], [scope]);
      await a.delete('messages', ids.message);
      await a.delete('memories', 'mem-1');
      await a.delete('chapters', ids.chapter);
      await a.sync.push();
      await b.insert('memories', {
        'id': 'mem-2',
        'story_id': (await b.rows('stories')).single['id'],
        'chapter_id': (await b.rows('chapters')).single['id'],
        'name': 'Bo',
      });
      await settle([b, a], [scope]);
      for (final device in [a, b]) {
        expect(await device.rows('memories'), isEmpty);
      }
    });
  });

  group('the log', () {
    test('a batch whose reply was lost is committed once', () async {
      final lossy = LossyLog(log);
      final a = await device('a', through: lossy);
      final ids = await story(a);
      lossy.loseNextReply = true;
      await expectLater(a.sync.push(), throwsStateError);
      await a.sync.push();
      expect(log.length(await a.uidOf('stories', ids.story)), 1);
    });

    test('a round with more than a batch holds sends several', () async {
      final a = await device('a', maxBatchBytes: 2000);
      final ids = await story(a);
      for (var i = 0; i < 40; i++) {
        await a.insert('messages', {
          'chapter_id': ids.chapter,
          'content': 'Line $i ${'x' * 200}',
          'order': i + 2.0,
        });
      }
      await a.sync.push();

      final scope = await a.uidOf('stories', ids.story);
      final batches = await log.after(scope, 0);
      expect(batches.length, greaterThan(3));
      for (final logged in batches) {
        final batch = RowBatch.decode(logged.bytes);
        final size = batch.changes.fold(0, (n, c) => n + RowBatch.sizeOf(c));
        expect(size, lessThanOrEqualTo(2000));
      }
      // The story comes first, so each part applies in order.
      expect(
        RowBatch.decode(batches.first.bytes).changes.first.table,
        'stories',
      );

      final b = await device('b');
      await b.sync.sync([scope]);
      expect(await b.snapshot(), await a.snapshot());
      expect(await b.value('SELECT count(*) FROM messages'), 41);
    });

    test('a change larger than a batch still goes, alone', () async {
      final a = await device('a', maxBatchBytes: 100);
      final ids = await story(a);
      await a.sync.push();
      await a.update('messages', ids.message, {'content': 'y' * 500});
      await a.sync.push();
      final scope = await a.uidOf('stories', ids.story);
      expect(log.length(scope), greaterThan(1));
      final last = RowBatch.decode((await log.after(scope, 0)).last.bytes);
      expect(last.changes, hasLength(1));
    });

    test('ten edits to one message send one change', () async {
      final a = await device('a');
      final ids = await story(a);
      await a.sync.push();
      for (var i = 0; i < 10; i++) {
        await a.update('messages', ids.message, {'content': 'Take $i'});
      }
      await a.sync.push();
      final scope = await a.uidOf('stories', ids.story);
      final batch = RowBatch.decode((await log.after(scope, 1)).single.bytes);
      expect(batch.changes, hasLength(1));
      final put = batch.changes.single as RowPut;
      expect(put.fields.keys, ['content']);
      expect(put.fields['content']!.value, 'Take 9');
    });

    test(
      'a batch in a newer format stops the scope with nothing applied',
      () async {
        final a = await device('a');
        final ids = await story(a);
        await a.sync.push();
        final scope = await a.uidOf('stories', ids.story);
        final newer = RowBatch(
          id: 'x',
          scope: scope,
          device: 'z',
          changes: const [],
        ).encode();
        final b = await device('b');
        await log.commit(scope, 'newer', _withFormat(newer, 2));
        await expectLater(
          b.sync.sync([scope]),
          throwsA(isA<RowBatchFormatException>()),
        );
        expect(await b.rows('stories'), isEmpty);
        expect(await b.value('SELECT count(*) FROM sync_scopes'), 0);
      },
    );

    test('a prompt from the library is filled in once it comes', () async {
      final a = await device('a');
      final b = await device('b');
      final ids = await story(a);
      final prompt = await a.insert('prompts', {
        'name': 'Terse',
        'content': 'Be brief.',
      });
      await a.update('messages', ids.message, {'prompt_id': prompt});
      await a.sync.push();
      final scope = await a.uidOf('stories', ids.story);

      await b.sync.sync([scope]);
      expect(
        (await b.rows('messages')).single['prompt_id'],
        isNull,
        reason: 'the message shows, its prompt still to come',
      );
      await b.sync.sync(['library']);
      final message = (await b.rows('messages')).single;
      expect(message['prompt_id'], (await b.rows('prompts')).single['id']);
      expect(await b.value('SELECT count(*) FROM sync_refs'), 0);
      expect(await b.snapshot(), await a.snapshot());
    });

    test('a baseline carries a reference still waiting', () async {
      final a = await device('a');
      final b = await device('b');
      final ids = await story(a);
      final prompt = await a.insert('prompts', {'name': 'T', 'content': 'c'});
      await a.update('messages', ids.message, {'prompt_id': prompt});
      await a.sync.push();
      final scope = await a.uidOf('stories', ids.story);
      await b.sync.sync([scope]);
      final baseline = await b.sync.baseline(scope);

      final c = await device('c');
      await c.sync.startFrom(scope, baseline.bytes, baseline.position);
      await c.sync.sync(['library']);
      expect(
        (await c.rows('messages')).single['prompt_id'],
        (await c.rows('prompts')).single['id'],
      );
    });

    test('rows that refer to each other arrive together', () async {
      final a = await device('a');
      final b = await device('b');
      final ids = await story(a);
      final branch = await a.insert('branches', {
        'story_id': ids.story,
        'name': 'Alt',
      });
      final message = await a.insert('messages', {
        'chapter_id': ids.chapter,
        'branch_id': branch,
        'content': 'First in Alt',
        'order': 2.0,
      });
      await a.update('branches', branch, {'root_message_id': message});
      await a.sync.push();
      await b.sync.sync([await a.uidOf('stories', ids.story)]);

      final onB = (await b.rows('branches')).single;
      final first = (await b.rows(
        'messages',
        "content = 'First in Alt'",
      )).single;
      expect(onB['root_message_id'], first['id']);
      expect(first['branch_id'], onB['id']);
      expect(await b.value('SELECT count(*) FROM sync_parked'), 0);
      expect(await b.snapshot(), await a.snapshot());
    });
  });

  group('baselines', () {
    test(
      'a new device starts from a baseline and the batches after it',
      () async {
        final a = await device('a');
        final ids = await story(a);
        final gone = await a.insert('messages', {
          'chapter_id': ids.chapter,
          'content': 'Gone',
          'order': 2.0,
        });
        await a.sync.push();
        await a.delete('messages', gone);
        await a.update('stories', ids.story, {'title': 'Noon'});
        await a.sync.push();
        final scope = await a.uidOf('stories', ids.story);
        final baseline = await a.sync.baseline(scope);
        expect(baseline.position, 0, reason: 'a has pulled nothing');
        await a.sync.sync([scope]);
        final later = await a.sync.baseline(scope);
        expect(later.position, 2);

        await a.update('messages', ids.message, {'content': 'After'});
        await a.sync.push();

        final c = await device('c');
        await c.sync.startFrom(scope, later.bytes, later.position);
        expect((await c.rows('stories')).single['title'], 'Noon');
        expect(await c.rows('messages'), hasLength(1));
        await c.sync.sync([scope]);
        expect(await c.snapshot(), await a.snapshot());
        expect(
          await c.value('SELECT count(*) FROM sync_tombstones'),
          1,
          reason: 'the deletion came along',
        );
        expect(c.conflicts, isEmpty);
      },
    );
  });
}

final _uuidV7 = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);

/// [bytes] rewritten to claim another format.
Uint8List _withFormat(Uint8List bytes, int format) {
  final json =
      jsonDecode(utf8.decode(GZipDecoder().decodeBytes(bytes)))
          as Map<String, Object?>;
  json['format'] = format;
  return Uint8List.fromList(_gzip(utf8.encode(jsonEncode(json))) ?? const []);
}

/// Archive 3's encoder may return null; 4's never does.
List<int>? _gzip(List<int> bytes) => GZipEncoder().encode(bytes);
