import 'package:drift/drift.dart' show Variable;

import 'package:drift_row_sync/drift_row_sync.dart';
import 'package:drift_row_sync/testing/memory_row_log.dart';
import 'package:test/test.dart';

import 'support/devices.dart';

/// HonyakuAI in small: the library's books in one log, each book's batches
/// in a log of their own, and a web novel's Japanese kept on the device.
const _schema = [
  'CREATE TABLE books (id TEXT NOT NULL PRIMARY KEY, title TEXT NOT NULL)',
  'CREATE TABLE batches (id INTEGER PRIMARY KEY AUTOINCREMENT, uid TEXT, '
      'book_id TEXT NOT NULL, number INTEGER NOT NULL, '
      "source TEXT NOT NULL, english TEXT NOT NULL DEFAULT '', "
      'UNIQUE (book_id, number))',
];

const _tables = [
  SyncedTable(
    'books',
    uid: 'id',
    columns: ['title'],
    scope: RowScope.fixed('library'),
  ),
  SyncedTable(
    'batches',
    columns: ['book_id', 'number', 'source', 'english'],
    scope: RowScope.under('book_id'),
    references: {'book_id': 'books'},
    uidFrom: "{row}.book_id || '/' || {row}.number",
    localWhen: {'source': LocalWhen("{row}.book_id LIKE 'web-%'", fill: '')},
  ),
];

/// Each book in a log of its own, with its batches.
const _bookTables = [
  SyncedTable('books', uid: 'id', columns: ['title'], scope: RowScope.own()),
  SyncedTable(
    'batches',
    columns: ['book_id', 'number', 'source', 'english'],
    scope: RowScope.via('book_id'),
    references: {'book_id': 'books'},
    uidFrom: "{row}.book_id || '/' || {row}.number",
    localWhen: {'source': LocalWhen("{row}.book_id LIKE 'web-%'", fill: '')},
  ),
];

class _Device {
  _Device(this.db, this.sync);

  final TestDatabase db;
  final RowSync sync;

  static Future<_Device> open(
    String name,
    RowLog log, [
    List<SyncedTable> tables = _bookTables,
  ]) async {
    final db = TestDatabase();
    for (final statement in _schema) {
      await db.customStatement(statement);
    }
    final sync = RowSync(db, tables, device: name, log: log);
    await sync.install();
    return _Device(db, sync);
  }

  Future<void> run(String sql, [List<Object?> args = const []]) =>
      db.customStatement(sql, args);

  Future<void> addBook(String id) async {
    await run("INSERT INTO books (id, title) VALUES (?, 'Night')", [id]);
    for (var number = 1; number <= 2; number++) {
      await run(
        'INSERT INTO batches (book_id, number, source) VALUES (?, ?, ?)',
        [id, number, '夜 $number'],
      );
    }
  }

  Future<List<String>> sources(String book) async => [
    for (final row
        in await db
            .customSelect(
              'SELECT source FROM batches WHERE book_id = ? ORDER BY number',
              variables: [Variable<Object>(book)],
            )
            .get())
      row.read<String>('source'),
  ];

  Future<int> rows(String table) async =>
      (await db.customSelect('SELECT COUNT(*) AS n FROM $table').getSingle())
          .read<int>('n');
}

void main() {
  group('columns kept on the device', () {
    test('a web novel\'s text stays, a file\'s goes', () async {
      final log = MemoryRowLog();
      final a = await _Device.open('a', log);
      final b = await _Device.open('b', log);
      await a.addBook('web-n1');
      await a.addBook('file-x');
      await a.sync.sync(const []);
      await b.sync.sync(['web-n1', 'file-x']);

      expect(await b.sources('web-n1'), ['', '']);
      expect(await b.sources('file-x'), ['夜 1', '夜 2']);
      final sent = [
        for (final batch in await log.after('web-n1', 0))
          for (final change in RowBatch.decode(batch.bytes).changes)
            if (change is RowPut) ...change.fields.keys,
      ];
      expect(sent, isNot(contains('source')));
      expect(sent, contains('english'));
    });

    test('text fetched again on another device stays there', () async {
      final log = MemoryRowLog();
      final a = await _Device.open('a', log);
      final b = await _Device.open('b', log);
      await a.addBook('web-n1');
      await a.sync.sync(const []);
      await b.sync.sync(['web-n1']);
      await b.run("UPDATE batches SET source = '夜 again' WHERE number = 1");
      await b.run("UPDATE batches SET english = 'Night' WHERE number = 1");
      final before = log.length('web-n1');
      await b.sync.sync(['web-n1']);
      await a.sync.sync(['web-n1']);

      expect(log.length('web-n1'), before + 1, reason: 'only the English');
      expect(await a.sources('web-n1'), ['夜 1', '夜 2']);
      expect(await b.sources('web-n1'), ['夜 again', '']);
      final english = await a.db
          .customSelect('SELECT english FROM batches WHERE number = 1')
          .getSingle();
      expect(english.read<String>('english'), 'Night');
    });

    test('a baseline leaves them out too', () async {
      final log = MemoryRowLog();
      final a = await _Device.open('a', log);
      await a.addBook('web-n1');
      await a.sync.sync(const []);
      final baseline = await a.sync.baseline('web-n1');
      final b = await _Device.open('b', MemoryRowLog());
      await b.sync.startFrom('web-n1', baseline.bytes, baseline.position);
      expect(await b.sources('web-n1'), ['', '']);
    });
  });

  group('a book\'s rows under the library', () {
    test('go to the book\'s own log', () async {
      final log = MemoryRowLog();
      final a = await _Device.open('a', log, _tables);
      await a.addBook('file-x');
      await a.sync.sync(const []);
      expect(log.length('library'), 1);
      expect(log.length('file-x'), 1);

      final b = await _Device.open('b', log, _tables);
      await b.sync.sync(['library']);
      expect(await b.rows('books'), 1);
      expect(await b.rows('batches'), 0);

      await a.run("DELETE FROM books WHERE id = 'file-x'");
      await a.sync.sync(const []);
      await b.sync.sync(['library', 'file-x']);
      expect(await b.rows('books'), 0);
      expect(await b.rows('batches'), 0);
    });
  });

  group('forgetting a scope', () {
    test('deletes its rows here only, and takes it whole again', () async {
      final log = MemoryRowLog();
      final a = await _Device.open('a', log, _tables);
      final b = await _Device.open('b', log, _tables);
      await a.addBook('file-x');
      await a.sync.sync(const []);
      await b.sync.sync(['library', 'file-x']);
      expect(await b.rows('batches'), 2);

      await b.run("UPDATE batches SET english = 'Night' WHERE number = 2");
      await b.sync.forget('file-x');
      expect(await b.rows('batches'), 0);
      expect(await b.rows('books'), 1, reason: 'the library keeps the book');

      await a.sync.sync(['file-x']);
      expect(await a.rows('batches'), 2, reason: 'nothing was deleted');
      final english = await a.db
          .customSelect('SELECT english FROM batches WHERE number = 2')
          .getSingle();
      expect(
        english.read<String>('english'),
        'Night',
        reason: 'what waited went out before',
      );

      await b.sync.sync(['file-x']);
      expect(await b.rows('batches'), 2);
      expect(await b.sources('file-x'), ['夜 1', '夜 2']);
    });
  });
}
