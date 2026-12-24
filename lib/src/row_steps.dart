/// How [RowSync] cuts a long sync into short steps, so the app can go on
/// using its database meanwhile, and which part of a scope comes first.
///
/// Without it a scope's new batches are applied in one transaction, and
/// everything else that reads the database waits until it ends: for a novel
/// of thousands of chapters, minutes.
class RowSteps {
  const RowSteps({
    this.partOf,
    this.placeIn,
    this.busy = const Duration(milliseconds: 50),
    this.tellEvery = const Duration(seconds: 2),
    this.smallest = 50,
  });

  /// Which numbered part of its scope the row [uid] of [table] is in (the
  /// chapter a paragraph belongs to), or null for a row every part needs
  /// (the chapters themselves), which go in first. A row's changes are
  /// applied in the log's order within its part, so a row has to stay in
  /// one, and rows that belong to it have to be in the same one.
  final int? Function(String table, String uid)? partOf;

  /// The part of a scope the user is at, asked again before every step. The
  /// parts from there on come first, with some of those before it in
  /// between. Null starts from the first part.
  final Future<int?> Function(String scope)? placeIn;

  /// About how long one step keeps the database.
  final Duration busy;

  /// How many changes a step takes at least, however slow the device.
  final int smallest;

  /// How often, at most, drift's streams hear of what the steps wrote; the
  /// first step and the last are told at once.
  final Duration tellEvery;

  /// How soon [part] comes for a user at [place]: four parts on for each
  /// one back.
  static int distance(int part, int place) =>
      part >= place ? part - place : (place - part) * 4;
}

/// How many changes fit in a step, learned from how long the last took.
class StepPace {
  StepPace(RowSteps steps) : busy = steps.busy, smallest = steps.smallest;

  final Duration busy;
  final int smallest;

  int get size => _size;
  late int _size = smallest * 4;

  void took(int changes, Duration time) {
    if (changes < _size ~/ 2) return;
    final fits =
        changes *
        busy.inMicroseconds ~/
        (time.inMicroseconds.clamp(1, 1 << 40));
    _size = fits.clamp(_size ~/ 4, _size * 2).clamp(smallest, 5000);
  }
}
