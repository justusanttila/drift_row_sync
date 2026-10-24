import 'package:drift_row_sync/drift_row_sync.dart';
import 'package:test/test.dart';

void main() {
  test('readings sort as their strings do', () {
    final readings = [
      const Hlc(5, 0, 'b'),
      const Hlc(5, 0, 'a'),
      const Hlc(4, 9, 'z'),
      const Hlc(0x1000, 1, 'a'),
      const Hlc(5, 0x10, 'a'),
    ];
    final byReading = [...readings]..sort();
    final byString = [...readings]..sort((a, b) => '$a'.compareTo('$b'));
    expect(byString, byReading);
    for (final reading in readings) {
      expect(Hlc.parse('$reading'), reading);
    }
  });

  test('a device id may hold dots', () {
    expect(Hlc.parse('${const Hlc(1, 2, 'pc.home')}').device, 'pc.home');
  });

  test('a change made with the clock behind still sorts later', () {
    const heard = Hlc(1000, 3, 'other');
    final mine = const Hlc.zero('me').observe(heard).stamp(10);
    expect(mine > heard, isTrue);
    expect(mine.device, 'me');
  });

  test('the counter overflows into the next millisecond', () {
    final next = const Hlc(7, 0xffff, 'me').stamp(7);
    expect((next.wall, next.counter), (8, 0));
  });

  test('a new millisecond starts the counter again', () {
    final next = const Hlc(7, 3, 'me').stamp(9);
    expect((next.wall, next.counter), (9, 0));
  });
}
