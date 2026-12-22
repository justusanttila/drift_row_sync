import 'package:drift/drift.dart' show Variable;
import 'package:drift_row_sync/drift_row_sync.dart';
import 'package:drift_row_sync/testing/memory_row_log.dart';
import 'package:test/test.dart';

import 'support/devices.dart';

/// HonyakuAI in small: a book's lines in the book's own log, a web novel's
/// kept on the device until they are translated.
const _schema = [
  'CREATE TABLE books (id TEXT NOT NULL PRIMARY KEY, title TEXT NOT NULL)',
  'CREATE TABLE lines (id INTEGER PRIMARY KEY AUTOINCREMENT, uid TEXT, '
      'book_id TEXT NOT NULL, place INTEGER NOT NULL, '
      "source TEXT NOT NULL, english TEXT NOT NULL DEFAULT '')",
  'CREATE TABLE notes (id INTEGER PRIMARY KEY AUTOINCREMENT, uid TEXT, '
      'line_id INTEGER NOT NULL, message TEXT NOT NULL)',
];

const _tables = [
  SyncedTable(
    'books',
    uid: 'id',
    columns: ['title'],
    scope: RowScope.fixed('library'),
  ),
  SyncedTable(
    'lines',
    columns: ['book_id', 'place', 'source', 'english'],
    scope: RowScope.under('book_id'),
    references: {'book_id': 'books'},
    uidFrom: "{row}.book_id || '/' || {row}.place",
    blanks: {},
    heldWhen: "{row}.book_id LIKE 'web-%' AND {row}.english = ''",
  ),
  SyncedTable(
    'notes',
    columns: ['line_id', 'message'],
    scope: RowScope.via('line_id'),
    references: {'line_id': 'lines'},
    heldWhen:
        'EXISTS (SELECT 1 FROM lines l WHERE l.id = {row}.line_id '
        "AND l.book_id LIKE 'web-%' AND l.english = '')",
  ),
];

class _Device {
  _Device(this.db, this.sync);

  final TestDatabase db;
  final RowSync sync;

  static Future<_Device> open(
    String name,
    RowLog log, {
    Future<void> Function(TestDatabase db)? before,
  }) async {
    final db = TestDatabase();
    for (final statement in _schema) {
      await db.customStatement(statement);
    }
    await before?.call(db);
    final sync = RowSync(db, _tables, device: name, log: log);
    await sync.install();
    return _Device(db, sync);
  }

  Future<void> run(String sql, [List<Object?> args = const []]) =>
      db.customStatement(sql, args);

  Future<void> addBook(String id, {List<String> english = const []}) =>
      _addBook(db, id, english: english);

  Future<List<String>> lines(String book) async => [
    for (final row
        in await db
            .customSelect(
              "SELECT source || '=' || english AS line FROM lines "
              'WHERE book_id = ? ORDER BY place',
              variables: [Variable<Object>(book)],
            )
            .get())
      row.read<String>('line'),
  ];

  Future<int> count(String table) async =>
      (await db.customSelect('SELECT COUNT(*) AS n FROM $table').getSingle())
          .read<int>('n');
}

Future<void> _addBook(
  TestDatabase db,
  String id, {
  List<String> english = const [],
}) async {
  await db.customStatement(
    "INSERT INTO books (id, title) VALUES (?, 'Night')",
    [id],
  );
  for (var place = 1; place <= 3; place++) {
    await db.customStatement(
      'INSERT INTO lines (book_id, place, source, english) '
      'VALUES (?, ?, ?, ?)',
      [id, place, '夜$place', english.elementAtOrNull(place - 1) ?? ''],
    );
  }
}

void main() {
  group('rows held on the device', () {
    test('stay until they change into something to send', () async {
      final log = MemoryRowLog();
      final a = await _Device.open('a', log);
      final b = await _Device.open('b', log);
      await a.addBook('web-1');
      await a.addBook('file-1');
      await a.sync.sync(const []);
      expect(log.length('web-1'), 0);
      expect(log.length('file-1'), 1);
      expect(await a.count('sync_outbox'), 0, reason: 'nothing waits');

      await a.run("UPDATE lines SET english = 'Night' WHERE place = 2");
      await a.sync.sync(const []);
      await b.sync.sync(['library', 'web-1']);
      expect(await b.lines('web-1'), ['夜2=Night']);
    });

    test('a line here takes the translation made elsewhere', () async {
      final log = MemoryRowLog();
      final a = await _Device.open('a', log);
      final b = await _Device.open('b', log);
      await a.addBook('web-1');
      await b.addBook('web-1');
      await a.run("UPDATE lines SET english = 'Night' WHERE place = 2");
      await a.sync.sync(const []);
      await b.sync.sync(['library', 'web-1']);
      expect(await b.lines('web-1'), ['夜1=', '夜2=Night', '夜3=']);
    });

    test('one that went out before goes on syncing', () async {
      final log = MemoryRowLog();
      final a = await _Device.open('a', log);
      final b = await _Device.open('b', log);
      await a.addBook('web-1', english: ['Night']);
      await a.sync.sync(const []);
      await b.sync.sync(['library', 'web-1']);
      await a.run("UPDATE lines SET english = '' WHERE place = 1");
      await a.sync.sync(const []);
      await b.sync.sync(['web-1']);
      expect(await b.lines('web-1'), ['夜1=']);
    });

    test('what belongs to one is held with it', () async {
      final log = MemoryRowLog();
      final a = await _Device.open('a', log);
      await a.addBook('web-1');
      await a.run("INSERT INTO notes (line_id, message) VALUES (1, 'Hm')");
      await a.sync.sync(const []);
      expect(await a.count('sync_outbox'), 0);
      expect(log.length('web-1'), 0);
    });

    test('go when the book is deleted elsewhere', () async {
      final log = MemoryRowLog();
      final a = await _Device.open('a', log);
      final b = await _Device.open('b', log);
      await a.addBook('web-1');
      await b.addBook('web-1');
      await a.sync.sync(['library']);
      await b.sync.sync(['library']);
      await a.run('DELETE FROM lines');
      await a.run('DELETE FROM books');
      await a.sync.sync(const []);
      await b.sync.sync(['library']);
      expect(await b.count('books'), 0);
      expect(await b.count('lines'), 0);
    });
  });

  group('joining a log late with rows made here', () {
    test('the log wins, but for what only this device wrote', () async {
      final log = MemoryRowLog();
      final a = await _Device.open('a', log);
      await a.addBook('file-1', english: ['Night', 'Dark']);
      await a.sync.sync(const []);
      await a.run("UPDATE lines SET english = 'Evening' WHERE place = 1");
      await a.sync.sync(const []);

      // Made later, from what both had before, and with a line of its own.
      final b = await _Device.open(
        'b',
        log,
        before: (db) =>
            _addBook(db, 'file-1', english: ['Night', 'Dark', 'Black']),
      );
      await b.run(
        "INSERT INTO lines (book_id, place, source) VALUES ('file-1', 4, '夜4')",
      );
      await b.sync.joinLate('file-1');
      await b.sync.sync(['library', 'file-1']);
      const both = ['夜1=Evening', '夜2=Dark', '夜3=Black', '夜4='];
      expect(await b.lines('file-1'), both);
      await a.sync.sync(['file-1']);
      expect(await a.lines('file-1'), both);
      expect(await b.count('sync_outbox'), 0);
    });

    test('nothing new to say sends nothing', () async {
      final log = MemoryRowLog();
      final a = await _Device.open('a', log);
      await a.addBook('file-1', english: ['Night']);
      await a.sync.sync(const []);
      final b = await _Device.open(
        'b',
        log,
        before: (db) => _addBook(db, 'file-1', english: ['Night']),
      );
      final before = log.length('file-1');
      await b.sync.joinLate('file-1');
      await b.sync.sync(['file-1']);
      expect(log.length('file-1'), before);
    });

    test('settle can drop rows before they are offered', () async {
      final log = MemoryRowLog();
      final a = await _Device.open('a', log);
      await a.addBook('file-1');
      await a.sync.sync(const []);
      final b = await _Device.open(
        'b',
        log,
        before: (db) => _addBook(db, 'file-1'),
      );
      await b.run(
        "INSERT INTO lines (book_id, place, source) VALUES ('file-1', 4, 'x')",
      );
      await b.sync.joinLate(
        'file-1',
        settle: () => b.run('DELETE FROM lines WHERE place > 3'),
      );
      await b.sync.sync(['file-1']);
      await a.sync.sync(['file-1']);
      expect(await a.count('lines'), 3);
      expect(await b.count('lines'), 3);
    });
  });

  test('rows from before sync get their uids all at once', () async {
    final a = await _Device.open(
      'a',
      MemoryRowLog(),
      before: (db) async {
        await _addBook(db, 'file-1');
        // Two in one place: one gets the uid, the other its own.
        await db.customStatement(
          'INSERT INTO lines (book_id, place, source) VALUES '
          "('file-1', 1, '夜')",
        );
      },
    );
    final uids = [
      for (final row in await a.db.customSelect('SELECT uid FROM lines').get())
        row.read<String>('uid'),
    ];
    expect(uids.toSet(), hasLength(4));
    expect(uids, containsAll(['file-1/1', 'file-1/2', 'file-1/3']));
  });
}
