import 'dart:io' as io;
import 'dart:isolate';

/// Runs [work] on an isolate of its own, so the app's screens don't wait
/// for it. What it captures has to be sendable.
Future<T> inBackground<T>(T Function() work) => Isolate.run(work);

List<int> gzip(List<int> bytes) => io.gzip.encode(bytes);

List<int> gunzip(List<int> bytes) => io.gzip.decode(bytes);
