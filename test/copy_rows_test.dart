import 'dart:io';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:drift_row_sync/drift_row_sync.dart';
import 'package:drift_row_sync/testing/memory_row_log.dart';
import 'package:test/test.dart';

import 'support/devices.dart';

class _FileDatabase extends GeneratedDatabase {
  _FileDatabase(File file) : super(NativeDatabase(file)) {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  }

  @override
  Iterable<TableInfo<Table, Object?>> get allTables => const [];

  @override
  int get schemaVersion => 1;
}

void main() {
  late Directory dir;

  setUp(() async => dir = await Directory.systemTemp.createTemp('copy_rows'));
  tearDown(() => dir.delete(recursive: true));

  Future<_FileDatabase> open(String name) async {
    final db = _FileDatabase(File('${dir.path}/$name.db'));
    for (final statement in schema) {
      await db.customStatement(statement);
    }
    return db;
  }

  Future<List<Map<String, Object?>>> rows(
    GeneratedDatabase db,
    String sql,
  ) async => [for (final row in await db.customSelect(sql).get()) row.data];

  test('rows made where nothing synced come over with their references '
      'translated, and go out at the next round', () async {
    // The database made signed out: no uids, as nothing ever synced it.
    final unsigned = await open('unsigned');
    await unsigned.customStatement(
      "INSERT INTO prompts (id, name, content) VALUES (1, 'Terse', 'Be brief')",
    );
    await unsigned.customStatement(
      "INSERT INTO stories (id, title) VALUES (1, 'Signed out story')",
    );
    await unsigned.customStatement(
      'INSERT INTO branches (id, story_id, name, root_message_id) '
      "VALUES (1, 1, 'main', 1)",
    );
    await unsigned.customStatement(
      'INSERT INTO chapters (id, story_id, number, summary) '
      "VALUES (1, 1, 1, 'Opening')",
    );
    await unsigned.customStatement(
      'INSERT INTO messages (id, chapter_id, branch_id, content, "order", '
      "prompt_id) VALUES (1, 1, 1, 'Once', 1.0, 1)",
    );
    await unsigned.customStatement(
      'INSERT INTO memories (id, story_id, chapter_id, name) '
      "VALUES ('mem-1', 1, 1, 'Hero')",
    );
    await unsigned.close();

    // The account's database: its own rows took the same keys.
    final account = await open('account');
    final sync = RowSync(
      account,
      registry(),
      device: 'here',
      log: MemoryRowLog(),
    );
    await sync.install();
    await account.customStatement(
      "INSERT INTO stories (id, title) VALUES (1, 'Account story')",
    );
    await account.customStatement(
      'INSERT INTO chapters (id, story_id, number, summary) '
      "VALUES (1, 1, 1, 'Theirs')",
    );
    await account.customStatement('DELETE FROM sync_outbox');

    await account.customStatement('ATTACH DATABASE ? AS incoming', [
      '${dir.path}/unsigned.db',
    ]);
    final copied = await copyRowsFrom(account, registry(), alias: 'incoming');
    await account.customStatement('DETACH DATABASE incoming');

    expect(copied.inserted['stories'], 1);
    expect(copied.inserted['messages'], 1);
    final story = (await rows(
      account,
      "SELECT id, uid FROM stories WHERE title = 'Signed out story'",
    )).single;
    expect(story['id'], isNot(1), reason: 'a key of the account\'s own');
    expect(story['uid'], isNotNull);
    final chapter = (await rows(
      account,
      "SELECT id, story_id FROM chapters WHERE summary = 'Opening'",
    )).single;
    expect(chapter['story_id'], story['id']);
    final message = (await rows(
      account,
      'SELECT id, chapter_id, branch_id, prompt_id FROM messages',
    )).single;
    expect(message['chapter_id'], chapter['id']);
    final branch = (await rows(
      account,
      'SELECT id, story_id, root_message_id FROM branches',
    )).single;
    expect(message['branch_id'], branch['id']);
    expect(branch['story_id'], story['id']);
    expect(
      branch['root_message_id'],
      message['id'],
      reason: 'a reference to a table copied later is set afterwards',
    );
    expect(
      message['prompt_id'],
      (await rows(account, 'SELECT id FROM prompts')).single['id'],
    );
    expect(
      (await rows(
        account,
        'SELECT chapter_id FROM memories',
      )).single['chapter_id'],
      chapter['id'],
    );
    final queued = await rows(account, 'SELECT tbl FROM sync_outbox');
    expect(
      queued.map((r) => r['tbl']).toSet(),
      containsAll(['stories', 'chapters', 'messages', 'branches', 'memories']),
    );
    await account.close();
  });

  test(
    'a row both databases have, by uid, stays as the target has it',
    () async {
      final other = await open('other');
      await other.customStatement(
        "INSERT INTO stories (id, uid, title) VALUES (5, 'u-1', 'Old title')",
      );
      await other.customStatement(
        'INSERT INTO chapters (id, uid, story_id, number, summary) '
        "VALUES (9, 'c-1', 5, 1, 'New chapter')",
      );
      await other.close();
      final db = await open('target');
      await db.customStatement(
        "INSERT INTO stories (id, uid, title) VALUES (1, 'u-1', 'Kept title')",
      );
      await db.customStatement('ATTACH DATABASE ? AS incoming', [
        '${dir.path}/other.db',
      ]);
      final copied = await copyRowsFrom(db, registry(), alias: 'incoming');
      await db.customStatement('DETACH DATABASE incoming');
      expect(copied.skipped['stories'], 1);
      expect(
        (await rows(db, 'SELECT title FROM stories')).single['title'],
        'Kept title',
      );
      expect(
        (await rows(db, 'SELECT story_id FROM chapters')).single['story_id'],
        1,
        reason: 'its chapter joins the story the target has',
      );
      await db.close();
    },
  );

  test(
    'a row referring to one further on in its own table gets its key',
    () async {
      const nodes = [
        SyncedTable(
          'nodes',
          columns: ['name', 'parent_id'],
          scope: RowScope.fixed('all'),
          references: {'parent_id': 'nodes'},
        ),
      ];
      Future<_FileDatabase> make(String name) async {
        final db = _FileDatabase(File('${dir.path}/$name.db'));
        await db.customStatement(
          'CREATE TABLE nodes (id INTEGER PRIMARY KEY AUTOINCREMENT, '
          'uid TEXT, name TEXT NOT NULL, parent_id INTEGER)',
        );
        return db;
      }

      final from = await make('from');
      await from.customStatement(
        "INSERT INTO nodes (id, name, parent_id) VALUES (1, 'child', 2), "
        "(2, 'parent', NULL)",
      );
      await from.close();
      final db = await make('into');
      await db.customStatement("INSERT INTO nodes (name) VALUES ('mine')");
      await db.customStatement('ATTACH DATABASE ? AS incoming', [
        '${dir.path}/from.db',
      ]);
      final copied = await copyRowsFrom(db, nodes, alias: 'incoming');
      await db.customStatement('DETACH DATABASE incoming');
      final byName = {
        for (final row in await rows(
          db,
          'SELECT id, name, parent_id FROM nodes',
        ))
          row['name']: row,
      };
      expect(byName['child']!['parent_id'], byName['parent']!['id']);
      expect(copied.keys['nodes'], {
        1: byName['child']!['id'],
        2: byName['parent']!['id'],
      });
      await db.close();
    },
  );

  group('rows named after what they belong to', () {
    const tables = [
      SyncedTable(
        'stories',
        columns: ['title'],
        scope: RowScope.fixed('library'),
        uidFrom: "'story/' || {row}.title",
      ),
      SyncedTable(
        'chapters',
        columns: ['story_id', 'number', 'summary'],
        scope: RowScope.fixed('library'),
        references: {'story_id': 'stories'},
        uidFrom:
            '(SELECT uid FROM stories WHERE id = {row}.story_id) '
            "|| '/chapter/' || {row}.number",
      ),
    ];

    Future<void> story(GeneratedDatabase db, String title, String text) async {
      await db.customStatement('INSERT INTO stories (title) VALUES (?)', [
        title,
      ]);
      await db.customStatement(
        'INSERT INTO chapters (story_id, number, summary) '
        'VALUES (last_insert_rowid(), 1, ?)',
        [text],
      );
    }

    for (final synced in [true, false]) {
      test('come over under their own parent, and one both have stays as it '
          'is here, ${synced ? 'synced' : 'never synced'}', () async {
        final other = await open('other');
        await story(other, 'Theirs', 'their text');
        await story(other, 'Both', 'their copy');
        await other.close();

        final db = await open('here');
        if (synced) {
          await RowSync(
            db,
            tables,
            device: 'here',
            log: MemoryRowLog(),
          ).install();
        }
        await story(db, 'Mine', 'my text');
        await story(db, 'Both', 'my copy');
        await db.customStatement('ATTACH DATABASE ? AS incoming', [
          '${dir.path}/other.db',
        ]);
        await copyRowsFrom(db, tables, alias: 'incoming');
        await db.customStatement('DETACH DATABASE incoming');

        expect(
          await rows(
            db,
            'SELECT s.title, c.summary, c.uid FROM chapters c '
            'JOIN stories s ON s.id = c.story_id ORDER BY s.title',
          ),
          [
            {
              'title': 'Both',
              'summary': 'my copy',
              'uid': 'story/Both/chapter/1',
            },
            {
              'title': 'Mine',
              'summary': 'my text',
              'uid': 'story/Mine/chapter/1',
            },
            {
              'title': 'Theirs',
              'summary': 'their text',
              'uid': 'story/Theirs/chapter/1',
            },
          ],
        );
        await db.close();
      });
    }
  });
}
