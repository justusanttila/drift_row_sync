/// A hybrid logical clock reading: the wall time in milliseconds, a counter
/// for changes within one millisecond or made while this device's clock is
/// behind one it has heard from, and the device that made it.
///
/// Readings sort by wall time, then counter, then device, and so do their
/// strings, which is how they are stored and sent. A change stamped after
/// this device has seen another's always sorts after it, even when the two
/// devices' clocks disagree.
class Hlc implements Comparable<Hlc> {
  const Hlc(this.wall, this.counter, this.device);

  /// The reading before anything has happened on [device].
  const Hlc.zero(this.device) : wall = 0, counter = 0;

  final int wall;
  final int counter;
  final String device;

  static const _maxCounter = 0xffff;

  /// The reading as stored: fixed-width hex, so strings sort as readings do.
  @override
  String toString() =>
      '${wall.toRadixString(16).padLeft(12, '0')}.'
      '${counter.toRadixString(16).padLeft(4, '0')}.$device';

  static Hlc parse(String text) {
    final first = text.indexOf('.');
    final second = text.indexOf('.', first + 1);
    if (first != 12 || second != 17) {
      throw FormatException('Not a clock reading', text);
    }
    return Hlc(
      int.parse(text.substring(0, first), radix: 16),
      int.parse(text.substring(first + 1, second), radix: 16),
      text.substring(second + 1),
    );
  }

  /// The device's next reading for a change made at [at] (milliseconds),
  /// later than this one.
  Hlc stamp(int at) {
    if (at > wall) return Hlc(at, 0, device);
    if (counter < _maxCounter) return Hlc(wall, counter + 1, device);
    return Hlc(wall + 1, 0, device);
  }

  /// This device's reading after hearing [other], so that its own next
  /// change sorts after [other].
  Hlc observe(Hlc other) {
    if (other.wall > wall) return Hlc(other.wall, other.counter, device);
    if (other.wall == wall && other.counter > counter) {
      return Hlc(wall, other.counter, device);
    }
    return this;
  }

  @override
  int compareTo(Hlc other) {
    final byWall = wall.compareTo(other.wall);
    if (byWall != 0) return byWall;
    final byCounter = counter.compareTo(other.counter);
    if (byCounter != 0) return byCounter;
    return device.compareTo(other.device);
  }

  bool operator >(Hlc other) => compareTo(other) > 0;

  @override
  bool operator ==(Object other) =>
      other is Hlc &&
      other.wall == wall &&
      other.counter == counter &&
      other.device == device;

  @override
  int get hashCode => Object.hash(wall, counter, device);
}
