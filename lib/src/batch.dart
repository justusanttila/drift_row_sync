import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import 'hlc.dart';

/// [bytes] gzipped. Written so it reads the same with archive 3 (which
/// may return null) and 4, for apps held at 3 by other packages (epubx).
List<int> _gzip(List<int> bytes) => _encode(bytes) ?? const [];

List<int>? _encode(List<int> bytes) => GZipEncoder().encode(bytes);

/// The batch format this build writes and reads. A batch in a newer one
/// stops its scope's sync with nothing applied.
const rowBatchFormat = 1;

/// A batch this build can't read.
class RowBatchFormatException implements Exception {
  const RowBatchFormatException(this.message);

  final String message;

  @override
  String toString() => 'RowBatchFormatException: $message';
}

/// One field's new value, the clock of the change, and the clock of the
/// value it replaced on the writing device. Two changes made from the same
/// earlier value are concurrent.
class FieldChange {
  const FieldChange(this.value, this.clock, [this.previous]);

  /// The value as SQLite holds it, with references as the other row's uid.
  final Object? value;
  final Hlc clock;
  final Hlc? previous;
}

/// A change to one row: new field values, or its deletion.
sealed class RowChange {
  const RowChange(this.table, this.uid);

  final String table;
  final String uid;
}

class RowPut extends RowChange {
  const RowPut(super.table, super.uid, this.fields);

  final Map<String, FieldChange> fields;
}

class RowDelete extends RowChange {
  const RowDelete(super.table, super.uid, this.clock);

  final Hlc clock;
}

/// The changes one device sends to one scope's log at a time, or a whole
/// scope as a baseline. Its id stays the same through retries, so the log
/// commits it once.
class RowBatch {
  const RowBatch({
    required this.id,
    required this.scope,
    required this.device,
    required this.changes,
    this.baseline = false,
  });

  final String id;
  final String scope;
  final String device;
  final List<RowChange> changes;

  /// A whole scope, for a device starting from it. Its fields carry no
  /// earlier clocks and raise no conflicts.
  final bool baseline;

  Uint8List encode() {
    final json = {
      'format': rowBatchFormat,
      'id': id,
      'scope': scope,
      'device': device,
      if (baseline) 'baseline': true,
      'changes': [for (final change in changes) _encodeChange(change)],
    };
    return Uint8List.fromList(_gzip(utf8.encode(jsonEncode(json))));
  }

  /// About how many bytes [change] adds to a batch before compression,
  /// for splitting a round's changes into batches the log takes.
  static int sizeOf(RowChange change) =>
      utf8.encode(jsonEncode(_encodeChange(change))).length + 1;

  static Map<String, Object?> _encodeChange(RowChange change) =>
      switch (change) {
        RowPut(:final fields) => {
          't': change.table,
          'u': change.uid,
          'f': {
            for (final MapEntry(:key, :value) in fields.entries)
              key: [
                _encodeValue(value.value),
                '${value.clock}',
                if (value.previous != null) '${value.previous}',
              ],
          },
        },
        RowDelete(:final clock) => {
          't': change.table,
          'u': change.uid,
          'd': '$clock',
        },
      };

  static RowBatch decode(Uint8List bytes) {
    final Object? json;
    try {
      json = jsonDecode(utf8.decode(GZipDecoder().decodeBytes(bytes)));
    } on Object catch (error) {
      throw RowBatchFormatException('Unreadable batch: $error');
    }
    if (json is! Map<String, Object?>) {
      throw const RowBatchFormatException('Not a batch');
    }
    final format = json['format'];
    if (format != rowBatchFormat) {
      throw RowBatchFormatException('Batch format $format');
    }
    try {
      return RowBatch(
        id: json['id']! as String,
        scope: json['scope']! as String,
        device: json['device']! as String,
        baseline: json['baseline'] == true,
        changes: [
          for (final change in json['changes']! as List<Object?>)
            _decodeChange(change! as Map<String, Object?>),
        ],
      );
    } on RowBatchFormatException {
      rethrow;
    } on Object catch (error) {
      throw RowBatchFormatException('Malformed batch: $error');
    }
  }

  static RowChange _decodeChange(Map<String, Object?> json) {
    final table = json['t']! as String;
    final uid = json['u']! as String;
    final deleted = json['d'];
    if (deleted is String) return RowDelete(table, uid, Hlc.parse(deleted));
    return RowPut(table, uid, {
      for (final MapEntry(:key, :value)
          in (json['f']! as Map<String, Object?>).entries)
        key: _decodeField(value! as List<Object?>),
    });
  }

  static FieldChange _decodeField(List<Object?> json) => FieldChange(
    _decodeValue(json[0]),
    Hlc.parse(json[1]! as String),
    json.length > 2 ? Hlc.parse(json[2]! as String) : null,
  );

  /// Blobs travel as base64 inside an object, so no text is mistaken for
  /// one.
  static Object? _encodeValue(Object? value) => switch (value) {
    Uint8List() => {'b': base64.encode(value)},
    _ => value,
  };

  static Object? _decodeValue(Object? json) => switch (json) {
    {'b': final String data} => base64.decode(data),
    Map<Object?, Object?>() ||
    List<Object?>() => throw const RowBatchFormatException('Unknown value'),
    _ => json,
  };
}
