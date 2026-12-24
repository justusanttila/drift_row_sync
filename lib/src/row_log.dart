import 'dart:typed_data';

/// A batch as the log holds it, at the position the log gave it.
class LoggedBatch {
  const LoggedBatch(this.position, this.bytes);

  final int position;
  final Uint8List bytes;
}

/// Where batches go: one ordered log per scope, shared by the account's
/// devices. The app provides it, sealing batches on the way in and opening
/// them on the way out (ChapterAI over encrypted_sync's change log), so
/// this package never sees a key and the server never sees a row.
abstract interface class RowLog {
  /// Appends [bytes] to [scope]'s log under [id] and returns its position.
  /// A batch committed again under the same id, after a lost reply, keeps
  /// its first position.
  Future<int> commit(String scope, String id, Uint8List bytes);

  /// The batches after [position] in [scope]'s log, in order.
  Future<List<LoggedBatch>> after(String scope, int position);
}

/// A log that hands out a long stretch in pages, so a device can start on
/// the first of a book's batches while the rest are on their way.
abstract interface class PagedRowLog implements RowLog {
  /// The first batches after [position] in [scope]'s log, in order, as many
  /// as the log gives at a time; none when [position] is its end.
  Future<List<LoggedBatch>> page(String scope, int position);
}
