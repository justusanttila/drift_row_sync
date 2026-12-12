import 'package:drift_row_sync/drift_row_sync.dart';
import 'package:drift_row_sync/testing/memory_row_log.dart';
import 'package:test/test.dart';

import 'support/devices.dart';

/// A chat's cast, keyed by its chat and character together as Firelit's
/// is: the table has no key column of its own, so it syncs by `rowid`, and
/// its uid is made from the two rows it joins.
const _schema = [
  'CREATE TABLE chats (id INTEGER PRIMARY KEY AUTOINCREMENT, uid TEXT, '
      'title TEXT NOT NULL)',
  'CREATE TABLE people (id INTEGER PRIMARY KEY AUTOINCREMENT, uid TEXT, '
      'name TEXT NOT NULL)',
  'CREATE TABLE cast_members (chat_id INTEGER NOT NULL, '
      'person_id INTEGER NOT NULL, position INTEGER NOT NULL, uid TEXT, '
      'PRIMARY KEY (chat_id, person_id))',
];

List<SyncedTable> _tables(List<RowConflict> conflicts) => [
  const SyncedTable('people', columns: ['name'], scope: RowScope.fixed('lib')),
  const SyncedTable('chats', columns: ['title'], scope: RowScope.own()),
  SyncedTable(
    'cast_members',
    key: 'rowid',
    columns: ['chat_id', 'person_id', 'position'],
    scope: RowScope.via('chat_id'),
    references: {'chat_id': 'chats', 'person_id': 'people'},
    uidFrom:
        "(SELECT uid FROM chats WHERE id = {row}.chat_id) || '/' || "
        '(SELECT uid FROM people WHERE id = {row}.person_id)',
    onConflict: (db, conflict) async => conflicts.add(conflict),
  ),
];

class _Phone {
  _Phone(this.db, this.sync, this.conflicts);

  final TestDatabase db;
  final RowSync sync;
  final List<RowConflict> conflicts;

  static Future<_Phone> open(String name, RowLog log) async {
    final db = TestDatabase();
    for (final statement in _schema) {
      await db.customStatement(statement);
    }
    final conflicts = <RowConflict>[];
    final sync = RowSync(db, _tables(conflicts), device: name, log: log);
    await sync.install();
    return _Phone(db, sync, conflicts);
  }

  Future<void> run(String sql, [List<Object?> args = const []]) =>
      db.customStatement(sql, args);

  Future<List<Map<String, Object?>>> rows(String sql) async => [
    for (final row in await db.customSelect(sql).get()) row.data,
  ];
}

void main() {
  test(
    'a table keyed by rowid syncs, and its conflicts name the row',
    () async {
      final log = MemoryRowLog();
      final a = await _Phone.open('a', log);
      final b = await _Phone.open('b', log);
      await a.run("INSERT INTO people (name) VALUES ('Ada')");
      await a.run("INSERT INTO chats (title) VALUES ('Night')");
      final chat = (await a.rows('SELECT uid FROM chats')).single['uid']!;
      await a.sync.sync(['lib', chat as String]);
      await b.sync.sync(['lib', chat]);

      // Both put Ada in the chat on their own, in different places.
      await a.run('INSERT INTO cast_members VALUES (1, 1, 1, NULL)');
      await b.run('INSERT INTO cast_members VALUES (1, 1, 2, NULL)');
      for (var round = 0; round < 2; round++) {
        for (final phone in [a, b]) {
          await phone.sync.sync(['lib', chat]);
        }
      }
      final cast = [
        for (final phone in [a, b])
          await phone.rows(
            'SELECT chat_id, person_id, position FROM cast_members',
          ),
      ];
      expect(cast[0], hasLength(1), reason: 'one row, not two');
      expect(cast[0], cast[1]);
      final lost = [...a.conflicts, ...b.conflicts];
      expect(lost, hasLength(1));
      expect(lost.single.key, 1, reason: 'the rowid');
      expect(lost.single.column, 'position');
    },
  );
}
