import 'package:drift/drift.dart';

/// Which log a row's changes go to.
sealed class RowScope {
  const RowScope();

  /// The row is a scope of its own, named by its uid (a story).
  const factory RowScope.own() = OwnScope;

  /// The row belongs to the row that [column] references, and so to its
  /// scope (a chapter belongs to its story, a message to its chapter). The
  /// row goes when that row is deleted on another device.
  const factory RowScope.via(String column) = ViaScope;

  /// Every row goes to the one log [name] (the library).
  const factory RowScope.fixed(String name) = FixedScope;
}

class OwnScope extends RowScope {
  const OwnScope();
}

class ViaScope extends RowScope {
  const ViaScope(this.column);

  final String column;
}

class FixedScope extends RowScope {
  const FixedScope(this.name);

  final String name;
}

/// How two devices' values for one field come together.
enum FieldMerge {
  /// The later change wins, by clock.
  lastWriter,

  /// Once either device sets it, it stays set (a suggestion once used).
  trueWins,
}

/// A local value that lost to another device's change of the same field,
/// made without seeing this one. The other device's value is in the row now.
class RowConflict {
  const RowConflict({
    required this.table,
    required this.uid,
    required this.key,
    required this.column,
    required this.lost,
    required this.kept,
    required this.keptBy,
  });

  final String table;
  final String uid;

  /// The row's local key.
  final Object key;
  final String column;

  /// This device's value, now replaced.
  final Object? lost;

  /// The value that won.
  final Object? kept;

  /// The device whose change won.
  final String keptBy;
}

/// What a round did to one row from another device.
enum AppliedKind { inserted, updated, deleted }

class AppliedChange {
  const AppliedChange(this.table, this.uid, this.kind, this.device);

  final String table;
  final String uid;
  final AppliedKind kind;

  /// The device that made the change.
  final String device;
}

/// A table that syncs: its name and columns as SQL knows them, the columns
/// that refer to other synced rows, and how its conflicts resolve.
///
/// Columns left out of [columns] stay on the device (ChapterAI's
/// `active_branch_id`). The table needs a text [uid] column, unique once
/// filled; a table whose key already is a text uuid names it as both.
class SyncedTable {
  const SyncedTable(
    this.name, {
    required this.columns,
    required this.scope,
    this.key = 'id',
    this.uid = 'uid',
    this.references = const {},
    this.merges = const {},
    this.onConflict,
    this.uidFrom,
  });

  final String name;

  /// The local primary key, an integer or text.
  final String key;

  /// The column holding the row's id across devices.
  final String uid;

  /// The columns that sync, without [key] and [uid].
  final List<String> columns;
  final RowScope scope;

  /// Columns holding another synced table's key, by that table's name.
  /// They travel as the other row's uid.
  final Map<String, String> references;

  /// How fields merge, where not [FieldMerge.lastWriter].
  final Map<String, FieldMerge> merges;

  /// Called after a round in which a value of this device lost to a
  /// concurrent change. Writes it makes are synced like any local write,
  /// so ChapterAI can keep a lost message text as a variant.
  final Future<void> Function(GeneratedDatabase db, RowConflict conflict)?
  onConflict;

  /// How a new row's uid is made from what it holds, as an SQL expression
  /// in which `{row}` stands for the row, such as
  /// `{row}.book_id || '/' || {row}.number`. Without it a new row gets a
  /// random UUIDv7.
  ///
  /// Two devices that write the same row on their own (the same book
  /// imported on both) then give it the same uid, so it comes together as
  /// one row instead of breaking the table's unique keys. A uid another row
  /// here already holds, or an expression that comes out empty, falls back
  /// to a random one. Re-creating a deleted row brings it back
  /// ([RowSync] revives a whole row written after the deletion).
  final String? uidFrom;

  /// [uidFrom] for the row that SQL names [row], or null.
  String? uidFor(String row) => uidFrom?.replaceAll('{row}', row);

  /// The column that ties the row to its owner, if any.
  String? get owner => switch (scope) {
    ViaScope(:final column) => column,
    _ => null,
  };

  FieldMerge mergeOf(String column) => merges[column] ?? FieldMerge.lastWriter;
}
