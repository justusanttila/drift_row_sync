import 'package:drift/drift.dart' show Variable;
import 'package:drift_row_sync/drift_row_sync.dart';
import 'package:drift_row_sync/testing/memory_row_log.dart';
import 'package:test/test.dart';

import 'support/devices.dart';

/// Books keyed by an id that names them everywhere, and chapters whose uid
/// is made from their book and number, as HonyakuAI's are.
const _schema = [
  'CREATE TABLE books (id TEXT NOT NULL PRIMARY KEY, title TEXT NOT NULL)',
  'CREATE TABLE chapters (id INTEGER PRIMARY KEY AUTOINCREMENT, uid TEXT, '
      'book_id TEXT NOT NULL, number INTEGER NOT NULL, title TEXT NOT NULL, '
      'UNIQUE (book_id, number))',
];

const _tables = [
  SyncedTable('books', uid: 'id', columns: ['title'], scope: RowScope.own()),
  SyncedTable(
    'chapters',
    columns: ['book_id', 'number', 'title'],
    scope: RowScope.via('book_id'),
    references: {'book_id': 'books'},
    uidFrom: "{row}.book_id || '/' || {row}.number",
  ),
];

class _Shelf {
  _Shelf(this.db, this.sync);

  final TestDatabase db;
  final RowSync sync;

  static Future<_Shelf> open(String name, RowLog log) async {
    final db = TestDatabase();
    for (final statement in _schema) {
      await db.customStatement(statement);
    }
    final sync = RowSync(db, _tables, device: name, log: log);
    await sync.install();
    return _Shelf(db, sync);
  }

  Future<void> run(String sql, [List<Object?> args = const []]) =>
      db.customStatement(sql, args);

  Future<void> addBook({String title = 'Night'}) async {
    await run("INSERT INTO books (id, title) VALUES ('n1', ?)", [title]);
    for (var number = 1; number <= 3; number++) {
      await run(
        "INSERT INTO chapters (book_id, number, title) VALUES ('n1', ?, ?)",
        [number, 'Chapter $number'],
      );
    }
  }

  Future<List<Map<String, Object?>>> chapters() async => [
    for (final row
        in await db
            .customSelect(
              'SELECT uid, number, title FROM chapters ORDER BY number',
            )
            .get())
      row.data,
  ];

  Future<int> count(String sql, [List<Object?> args = const []]) async =>
      (await db
                  .customSelect(
                    sql,
                    variables: [for (final a in args) Variable<Object>(a)],
                  )
                  .getSingle())
              .data
              .values
              .single!
          as int;
}

void main() {
  late MemoryRowLog log;
  final open = <_Shelf>[];

  setUp(() => log = MemoryRowLog());
  tearDown(() async {
    for (final shelf in open) {
      await shelf.db.close();
    }
    open.clear();
  });

  Future<_Shelf> shelf(String name) async {
    final shelf = await _Shelf.open(name, log);
    open.add(shelf);
    return shelf;
  }

  test('a row gets the uid its table makes from it', () async {
    final a = await shelf('a');
    await a.addBook();
    expect(
      [for (final c in await a.chapters()) c['uid']],
      ['n1/1', 'n1/2', 'n1/3'],
    );
  });

  test('rows there before sync was installed get made uids too', () async {
    final db = TestDatabase();
    addTearDown(db.close);
    for (final statement in _schema) {
      await db.customStatement(statement);
    }
    await db.customStatement("INSERT INTO books VALUES ('n1', 'Night')");
    await db.customStatement(
      "INSERT INTO chapters (book_id, number, title) VALUES ('n1', 1, 'One')",
    );
    await RowSync(db, _tables, device: 'a', log: log).install();
    final uid = await db.customSelect('SELECT uid FROM chapters').getSingle();
    expect(uid.read<String>('uid'), 'n1/1');
  });

  test('a made uid another row holds falls back to a random one', () async {
    final a = await shelf('a');
    await a.addBook();
    // Chapter 1 renumbered keeps its uid; a new chapter 1 can't have it.
    await a.run("UPDATE chapters SET number = 9 WHERE uid = 'n1/1'");
    await a.run(
      "INSERT INTO chapters (book_id, number, title) VALUES ('n1', 1, 'New')",
    );
    final uids = [for (final c in await a.chapters()) c['uid']];
    expect(uids.first, isNot('n1/1'));
    expect(uids.first, matches(RegExp(r'^[0-9a-f]{8}-')));
    expect(uids.last, 'n1/1');
  });

  test('the same book written on two devices comes together', () async {
    final a = await shelf('a');
    final b = await shelf('b');
    await a.addBook();
    await b.addBook();
    await b.run("UPDATE chapters SET title = 'Dawn' WHERE number = 2");
    await a.sync.sync(['n1']);
    await b.sync.sync(['n1']);
    await a.sync.sync(['n1']);
    expect(await a.chapters(), await b.chapters());
    expect(await a.chapters(), hasLength(3));
    expect((await a.chapters())[1]['title'], 'Dawn');
  });

  test('a book deleted and imported again comes back everywhere', () async {
    final a = await shelf('a');
    final b = await shelf('b');
    await a.addBook();
    await a.sync.sync(['n1']);
    await b.sync.sync(['n1']);

    await a.run("DELETE FROM chapters WHERE book_id = 'n1'");
    await a.run("DELETE FROM books WHERE id = 'n1'");
    await a.sync.sync(['n1']);
    await b.sync.sync(['n1']);
    expect(await b.chapters(), isEmpty);

    await a.addBook(title: 'Night again');
    expect(await a.chapters(), hasLength(3), reason: 'same uids again');
    await a.sync.sync(['n1']);
    await b.sync.sync(['n1']);
    expect(await b.chapters(), await a.chapters());
    expect(
      await b.count('SELECT count(*) FROM books WHERE title = ?', [
        'Night again',
      ]),
      1,
    );
    expect(await a.count('SELECT count(*) FROM sync_tombstones'), 0);
    expect(await b.count('SELECT count(*) FROM sync_tombstones'), 0);

    // Edits after the return go both ways again.
    await b.run("UPDATE chapters SET title = 'Late' WHERE number = 3");
    await b.sync.sync(['n1']);
    await a.sync.sync(['n1']);
    expect((await a.chapters())[2]['title'], 'Late');
  });

  test('an edit of a deleted row made without seeing the deletion stays '
      'deleted', () async {
    final a = await shelf('a');
    final b = await shelf('b');
    await a.addBook();
    await a.sync.sync(['n1']);
    await b.sync.sync(['n1']);

    await a.run('DELETE FROM chapters WHERE number = 2');
    await b.run("UPDATE chapters SET title = 'Edited' WHERE number = 2");
    await a.sync.sync(['n1']);
    await b.sync.sync(['n1']);
    await a.sync.sync(['n1']);
    expect(await a.chapters(), hasLength(2));
    expect(await b.chapters(), hasLength(2));
  });
}
