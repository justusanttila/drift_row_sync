import 'dart:typed_data';

import '../src/row_log.dart';

/// A log held in memory, shared by the devices of a test, which see only
/// the bytes the others committed.
class MemoryRowLog implements PagedRowLog {
  MemoryRowLog({this.pageSize = 2});

  /// How many batches [page] gives at a time.
  final int pageSize;

  final _logs = <String, List<(String, Uint8List)>>{};

  /// How many batches each scope's log holds.
  int length(String scope) => _logs[scope]?.length ?? 0;

  @override
  Future<int> commit(String scope, String id, Uint8List bytes) async {
    final log = _logs.putIfAbsent(scope, () => []);
    final index = log.indexWhere((entry) => entry.$1 == id);
    if (index >= 0) return index + 1;
    log.add((id, Uint8List.fromList(bytes)));
    return log.length;
  }

  @override
  Future<List<LoggedBatch>> after(String scope, int position) async => [
    for (final (index, entry) in (_logs[scope] ?? const []).indexed)
      if (index + 1 > position) LoggedBatch(index + 1, entry.$2),
  ];

  @override
  Future<List<LoggedBatch>> page(String scope, int position) async =>
      (await after(scope, position)).take(pageSize).toList();
}
