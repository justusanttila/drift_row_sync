import 'dart:typed_data';

import 'package:drift/drift.dart' show TableUpdateQuery;
import 'package:drift_row_sync/drift_row_sync.dart';
import 'package:drift_row_sync/testing/memory_row_log.dart';
import 'package:test/test.dart';

import 'support/devices.dart';

/// A story taken in short steps, its messages in parts named by their
/// chapter's number.
void main() {
  late MemoryRowLog log;
  final open = <Device>[];

  setUp(() => log = MemoryRowLog(pageSize: 1));
  tearDown(() async {
    for (final device in open) {
      await device.close();
    }
    open.clear();
  });

  int? partOf(String table, String uid) =>
      table == 'messages' ? int.parse(uid.split('/').first) : null;

  Future<Device> device(
    String name, {
    RowLog? through,
    Future<int?> Function(String scope)? placeIn,
    bool inSteps = true,
    int maxBatchBytes = 12000,
  }) async {
    final device = await Device.open(
      name,
      through ?? log,
      maxBatchBytes: maxBatchBytes,
      steps: inSteps
          ? RowSteps(
              partOf: partOf,
              placeIn: placeIn,
              busy: Duration.zero,
              smallest: 4,
            )
          : null,
    );
    open.add(device);
    return device;
  }

  /// A story of [chapters] chapters of ten messages. Returns its scope.
  Future<String> story(Device device, {int chapters = 20}) async {
    final story = await device.insert('stories', {'title': 'Long'});
    for (var number = 0; number < chapters; number++) {
      final chapter = await device.insert('chapters', {
        'story_id': story,
        'number': number,
        'summary': '',
      });
      for (var i = 0; i < 10; i++) {
        await device.insert('messages', {
          'uid': '$number/$i',
          'chapter_id': chapter,
          'content': 'text $number/$i',
          'order': i,
        });
      }
    }
    return device.uidOf('stories', story);
  }

  /// The parts of the messages [device] took, in the order they came.
  List<int> partsOf(Device device) => {
    for (final change in device.applied)
      if (change.table == 'messages') partOf('messages', change.uid)!,
  }.toList();

  test('what the steps stamp goes to the log in large batches', () async {
    final laptop = await device('laptop', maxBatchBytes: 1 << 20);
    final scope = await story(laptop);
    await laptop.sync.sync([]);
    expect(log.length(scope), 1);
    expect(await laptop.value('SELECT count(*) FROM sync_pending'), 0);

    final phone = await device('phone', inSteps: false);
    await phone.sync.sync([scope]);
    expect(await phone.snapshot(), await laptop.snapshot());
  });

  test('a story comes in its order', () async {
    final laptop = await device('laptop');
    final scope = await story(laptop);
    await laptop.sync.sync([]);
    expect(log.length(scope), greaterThan(3));

    final phone = await device('phone');
    await phone.sync.sync([scope]);
    expect(await phone.snapshot(), await laptop.snapshot());
    expect(partsOf(phone), [for (var i = 0; i < 20; i++) i]);
  });

  test('the chapters around where the user is come first, and the user can '
      'move on meanwhile', () async {
    // All in one page: what is not fetched yet can't come first.
    log = MemoryRowLog(pageSize: 1000);
    final laptop = await device('laptop');
    final scope = await story(laptop);
    await laptop.sync.sync([]);

    late final Device phone;
    var place = 12;
    phone = await device(
      'phone',
      placeIn: (_) async {
        if (partsOf(phone).length == 6) place = 2;
        return place;
      },
    );
    await phone.sync.sync([scope]);
    expect(await phone.snapshot(), await laptop.snapshot());
    expect(partsOf(phone).take(6), [12, 13, 14, 15, 16, 11]);
    expect(partsOf(phone).skip(6).take(5), [2, 3, 4, 5, 6]);
  });

  test('the database is free between two steps, and never shows a chapter '
      'in part', () async {
    final laptop = await device('laptop');
    final scope = await story(laptop);
    await laptop.sync.sync([]);

    final phone = await device('phone');
    final seen = <int>{};
    var done = false;
    final reading = () async {
      while (!done) {
        final counts = await phone.db
            .customSelect(
              'SELECT count(*) AS n FROM messages GROUP BY chapter_id',
            )
            .get();
        seen.add(counts.length);
        for (final row in counts) {
          expect(row.read<int>('n'), 10);
        }
      }
    }();
    await phone.sync.sync([scope]);
    done = true;
    await reading;
    expect(seen.length, greaterThan(10));
  });

  test('a pull cut short goes on where it was', () async {
    final laptop = await device('laptop');
    final scope = await story(laptop);
    await laptop.sync.sync([]);

    final link = _CutLog(log)..pagesLeft = 2;
    final phone = await device('phone', through: link);
    await expectLater(phone.sync.sync([scope]), throwsStateError);
    // What came is in.
    final before = partsOf(phone);
    expect(before, isNotEmpty);
    expect(before.length, lessThan(20));
    expect(await phone.value('SELECT count(*) FROM sync_incoming'), 0);

    phone.applied.clear();
    link
      ..pagesLeft = 1000
      ..from.clear();
    await phone.sync.sync([scope]);
    expect(link.from.first, 2, reason: 'not fetched twice');
    expect(await phone.snapshot(), await laptop.snapshot());
  });

  test('batches fetched but not applied yet are applied by the next '
      'round', () async {
    final laptop = await device('laptop');
    final scope = await story(laptop);
    await laptop.sync.sync([]);

    late final Device phone;
    var stop = true;
    phone = await device(
      'phone',
      placeIn: (_) async =>
          stop && partsOf(phone).length > 3 ? throw StateError('closed') : 15,
    );
    await expectLater(phone.sync.sync([scope]), throwsStateError);
    expect(await phone.value('SELECT count(*) FROM sync_incoming'), isNot(0));
    // Edited meanwhile, later than what is still to come says.
    final id = await phone.value('SELECT max(id) FROM messages');
    await phone.update('messages', id! as int, {'content': 'edited'});

    stop = false;
    await phone.sync.sync([scope]);
    await laptop.sync.sync([scope]);
    expect(await phone.value('SELECT count(*) FROM sync_incoming'), 0);
    expect(await phone.snapshot(), await laptop.snapshot());
    expect(
      await laptop.value(
        "SELECT count(*) FROM messages WHERE content = 'edited'",
      ),
      1,
    );
  });

  test('stopped, a pull ends after its step', () async {
    final laptop = await device('laptop');
    final scope = await story(laptop);
    await laptop.sync.sync([]);

    late final Device phone;
    phone = await device(
      'phone',
      placeIn: (_) async {
        if (partsOf(phone).length > 3) phone.sync.stop();
        return 0;
      },
    );
    await expectLater(phone.sync.sync([scope]), throwsA(isA<RowSyncStopped>()));
    expect(partsOf(phone).length, inInclusiveRange(4, 6));
  });

  test('a batch from a newer build stops the pull after what came before '
      'it', () async {
    final laptop = await device('laptop');
    final scope = await story(laptop, chapters: 4);
    await laptop.sync.sync([]);
    await log.commit(scope, 'newer', Uint8List.fromList([1, 2, 3]));

    final phone = await device('phone');
    await expectLater(
      phone.sync.sync([scope]),
      throwsA(isA<RowBatchFormatException>()),
    );
    expect(partsOf(phone), [0, 1, 2, 3]);
  });

  test("a deleted chapter's messages from before stay gone", () async {
    final laptop = await device('laptop');
    final scope = await story(laptop, chapters: 6);
    await laptop.sync.sync([]);
    await laptop.db.customStatement(
      'DELETE FROM messages WHERE chapter_id = 3',
    );
    await laptop.delete('chapters', 3);
    await laptop.sync.sync([]);

    final phone = await device('phone');
    await phone.sync.sync([scope]);
    expect(await phone.rows('chapters'), hasLength(5));
    expect(await phone.snapshot(), await laptop.snapshot());
  });

  test("drift's streams hear of the first step at once and of the last, "
      'not of each', () async {
    final laptop = await device('laptop');
    final scope = await story(laptop);
    await laptop.sync.sync([]);

    final phone = await device('phone');
    var told = 0;
    final updates = phone.db
        .tableUpdates(const TableUpdateQuery.any())
        .listen((_) => told++);
    await phone.sync.sync([scope]);
    await Future<void>.delayed(Duration.zero);
    await updates.cancel();
    expect(told, 2);
  });
}

/// A log that goes offline after [pagesLeft] pages.
class _CutLog implements PagedRowLog {
  _CutLog(this.inner);

  final MemoryRowLog inner;
  int pagesLeft = 0;

  /// The positions pages were asked from.
  final from = <int>[];

  @override
  Future<int> commit(String scope, String id, Uint8List bytes) =>
      inner.commit(scope, id, bytes);

  @override
  Future<List<LoggedBatch>> after(String scope, int position) =>
      inner.after(scope, position);

  @override
  Future<List<LoggedBatch>> page(String scope, int position) {
    from.add(position);
    if (pagesLeft-- <= 0) throw StateError('offline');
    return inner.page(scope, position);
  }
}
