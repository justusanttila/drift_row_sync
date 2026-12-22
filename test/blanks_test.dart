import 'dart:math';

import 'package:drift_row_sync/drift_row_sync.dart';
import 'package:drift_row_sync/testing/memory_row_log.dart';
import 'package:test/test.dart';

import 'support/devices.dart';

/// Books any device can import on its own, with a translation written into
/// them later, as HonyakuAI's are.
List<SyncedTable> _tables({bool rule = true}) => [
  SyncedTable(
    'books',
    uid: 'id',
    columns: ['title', 'english', 'notes', 'done'],
    scope: const RowScope.fixed('library'),
    blanks: rule ? const {'done': 0} : null,
    blankTogether: const {'english', 'notes', 'done'},
  ),
];

class _Shelf {
  _Shelf(this.db, this.sync);

  final TestDatabase db;
  final RowSync sync;

  static Future<_Shelf> open(
    String name,
    RowLog log, {
    bool rule = true,
  }) async {
    final db = TestDatabase();
    await db.customStatement(
      'CREATE TABLE books (id TEXT NOT NULL PRIMARY KEY, '
      'title TEXT NOT NULL, english TEXT, notes TEXT, done INTEGER NOT NULL DEFAULT 0)',
    );
    final sync = RowSync(
      db,
      _tables(rule: rule),
      device: name,
      log: log,
    );
    await sync.install();
    return _Shelf(db, sync);
  }

  Future<void> run(String sql) => db.customStatement(sql);

  Future<void> import() =>
      run("INSERT OR IGNORE INTO books (id, title) VALUES ('n1', '夜')");

  Future<void> translate(String english) =>
      run("UPDATE books SET english = '$english', done = 1 WHERE id = 'n1'");

  /// Translates it and notes a problem.
  Future<void> translateWithNote(String english, String note) => run(
    "UPDATE books SET english = '$english', notes = '$note', done = 1 "
    "WHERE id = 'n1'",
  );

  Future<void> round() => sync.sync(['library']);

  Future<Map<String, Object?>> book() async =>
      (await db
              .customSelect('SELECT title, english, done FROM books')
              .getSingle())
          .data;
}

/// Lets the clock move on, so what follows is later.
Future<void> tick() => Future<void>.delayed(const Duration(milliseconds: 3));

const _night = {'title': '夜', 'english': 'Night', 'done': 1};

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

  Future<_Shelf> shelf(String name, {bool rule = true}) async {
    final shelf = await _Shelf.open(name, log, rule: rule);
    open.add(shelf);
    return shelf;
  }

  Future<void> settle() async {
    for (var i = 0; ; i++) {
      expect(i, lessThan(6), reason: 'it settles');
      final before = log.length('library');
      for (final shelf in open) {
        await shelf.round();
      }
      if (log.length('library') == before) break;
    }
  }

  test('a row made later on another device keeps what was written', () async {
    final a = await shelf('a');
    final b = await shelf('b');
    await a.import();
    await a.translate('Night');
    await a.round();
    await tick();
    await b.import();
    await settle();
    expect(await a.book(), _night);
    expect(await b.book(), _night);
  });

  test('the device that made it later puts it right by itself, also when '
      'the value was written after the row had synced', () async {
    final a = await shelf('a');
    final b = await shelf('b');
    await a.import();
    await a.round();
    await tick();
    await a.translate('Night');
    await a.round();
    await tick();
    await b.import();
    await b.round();
    expect(await b.book(), _night);

    // A build without the rule ends with the value too.
    final old = await shelf('old', rule: false);
    await old.round();
    expect(await old.book(), _night);
  });

  test('a value sent after the later blank still wins', () async {
    final a = await shelf('a');
    final b = await shelf('b');
    await a.import();
    await a.translate('Night');
    await tick();
    await b.import();
    await b.round();
    await settle();
    expect(await a.book(), _night);
    expect(await b.book(), _night);
  });

  test('clearing a value another device wrote still clears it', () async {
    final a = await shelf('a');
    final b = await shelf('b');
    await a.import();
    await a.translate('Night');
    await settle();
    await b.run('UPDATE books SET english = NULL, done = 0');
    await settle();
    for (final d in [a, b]) {
      expect(await d.book(), {'title': '夜', 'english': null, 'done': 0});
    }

    // A device that imports it afterwards doesn't bring it back.
    await tick();
    final c = await shelf('c');
    await c.import();
    await settle();
    expect((await c.book())['english'], isNull);
  });

  test('two translations made apart: the later one stays whole, its empty '
      'notes included', () async {
    final a = await shelf('a');
    final b = await shelf('b');
    await a.import();
    await a.translateWithNote('Nite', 'spelling');
    await tick();
    await b.import();
    await b.translate('Night');
    await settle();
    for (final d in [a, b]) {
      expect(await d.book(), _night);
      final row = await d.db
          .customSelect('SELECT notes FROM books')
          .getSingle();
      expect(row.data['notes'], isNull);
    }
  });

  test('with nothing new, rounds send nothing', () async {
    final a = await shelf('a');
    final b = await shelf('b');
    await a.import();
    await b.import();
    await settle();
    await a.translate('Night');
    await settle();
    final sent = log.length('library');
    final c = await shelf('c');
    await c.round();
    await settle();
    expect(log.length('library'), sent);
    expect(await c.book(), _night);
  });

  for (var seed = 1; seed <= 40; seed++) {
    test('run $seed: devices import, translate and clear at random, and end '
        'the same', () async {
      final random = Random(seed);
      for (var i = 0; i < 3; i++) {
        await shelf('d$i');
      }
      for (var i = 0; i < 40; i++) {
        final d = open[random.nextInt(3)];
        switch (random.nextInt(10)) {
          case 0 || 1:
            await d.import();
          case 2:
            await d.translateWithNote('t$i', 'n$i');
          case 3 || 4:
            await d.translate('t$i');
          case 5:
            await d.run('UPDATE books SET english = NULL, done = 0');
          case 6:
            await tick();
          default:
            await d.round();
        }
      }
      await settle();
      final expected = await open.first.db
          .customSelect('SELECT * FROM books')
          .get();
      for (final d in open.skip(1)) {
        final rows = await d.db.customSelect('SELECT * FROM books').get();
        expect(
          [for (final r in rows) r.data],
          [for (final r in expected) r.data],
        );
      }
    });
  }
}
