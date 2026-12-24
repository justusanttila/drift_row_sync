import 'package:archive/archive.dart';

/// Where there are no isolates, [work] runs where it is.
Future<T> inBackground<T>(T Function() work) async => work();

/// [bytes] gzipped. Written so it reads the same with archive 3 (which
/// may return null) and 4, for apps held at 3 by other packages (epubx).
List<int> gzip(List<int> bytes) => _encode(bytes) ?? const [];

List<int>? _encode(List<int> bytes) => GZipEncoder().encode(bytes);

List<int> gunzip(List<int> bytes) => GZipDecoder().decodeBytes(bytes);
