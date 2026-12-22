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

  /// The row belongs to the row that [column] references, as with
  /// [RowScope.via], but goes to a log named by that row's uid rather than
  /// to that row's own log: HonyakuAI's books are in the library's log, and
  /// each book's chapters in a log of the book's own.
  const factory RowScope.under(String column) = UnderScope;
}

class OwnScope extends RowScope {
  const OwnScope();
}

class ViaScope extends RowScope {
  const ViaScope(this.column);

  final String column;
}

class UnderScope extends ViaScope {
  const UnderScope(super.column);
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

/// A column that stays on the device for the rows [condition] picks: their
/// value of it never goes out, and a new row arriving without it gets
/// [fill]. HonyakuAI keeps a web novel's Japanese text this way, since any
/// device can download it from the site again.
class LocalWhen {
  const LocalWhen(this.condition, {this.fill});

  /// An SQL expression, true for the rows whose value stays here, in which
  /// `{row}` stands for the row: `{row}.book_id LIKE 'syosetu-%'`.
  final String condition;

  /// The value a row that came without the column gets; it must fit the
  /// column (a NOT NULL column needs one).
  final Object? fill;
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
    this.localWhen = const {},
    this.heldWhen,
    this.keptByLaterEdits = false,
    this.blanks,
    this.blankTogether = const {},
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

  /// Columns that stay on the device for some rows, by column.
  ///
  /// A new row from another device may come without them, and goes in with
  /// [LocalWhen.fill]; one that already is here keeps its own value. A
  /// device that writes the column for such a row (fetching the text again)
  /// sends nothing.
  final Map<String, LocalWhen> localWhen;

  /// Which rows stay on the device whole, as an SQL expression in which
  /// `{row}` stands for the row; null when none do. HonyakuAI keeps the
  /// lines of a web novel here until they are translated: every device
  /// downloads the chapter from the site itself.
  ///
  /// It holds back rows that never synced: one goes out whole with the first
  /// change that makes the expression false, and from then on it is a row
  /// like any other, whatever the expression says. Rows that belong to one
  /// held back have to be held too, or they wait for it.
  final String? heldWhen;

  /// Whether a deletion from another device spares a row that was changed
  /// after it, here or on a device this one has heard from: the row itself
  /// or any row that would go with it (a story whose chapter someone went
  /// on writing after another device deleted the story).
  ///
  /// The row and everything that goes with it then stay, and go out whole
  /// again, so they come back on the devices that deleted them. A deletion
  /// made after every change still takes it all.
  final bool keptByLaterEdits;

  /// The values that mean "nothing written yet", by column (a batch's
  /// `is_translated: 0`), for a table whose rows two devices can make on
  /// their own ([uidFrom], or a natural key). Null and the empty text always
  /// do. Null, the default, turns the rule off.
  ///
  /// A book imported on a second device comes with every field an import
  /// leaves empty, and later than the first device's: by clock alone those
  /// would wipe what was written there. With this, a blank a row was made
  /// with never replaces something written, whichever is later, and the
  /// written value goes out again where the blank went first. Clearing a
  /// field another device filled still clears it.
  final Map<String, Object>? blanks;

  /// Columns written in one go, which are blank only when all of them are.
  /// A batch translated without problems has no notes, and those empty
  /// notes belong to its text: they must not give way to the notes on
  /// another device's translation of it.
  final Set<String> blankTogether;

  /// Whether the value of [column] in [row] (the columns of a row, or of a
  /// change to one) is one a row is only made with ([blanks]).
  bool isBlank(String column, Map<String, Object?> row) {
    bool blank(String column) {
      final value = row[column];
      return value == null || value == '' || value == blanks?[column];
    }

    return blankTogether.contains(column)
        ? blankTogether.every(blank)
        : blank(column);
  }

  /// Whether a new row can go in with [present] columns: every synced
  /// column but those [localWhen] may leave out.
  bool isWhole(Iterable<String> present) {
    final have = present.toSet();
    return columns.every(
      (column) => have.contains(column) || localWhen.containsKey(column),
    );
  }

  /// [uidFrom] for the row that SQL names [row], or null.
  String? uidFor(String row) => uidFrom?.replaceAll('{row}', row);

  /// [heldWhen] for the row that SQL names [row], or null.
  String? heldFor(String row) => heldWhen?.replaceAll('{row}', row);

  /// The column that ties the row to its owner, if any.
  String? get owner => switch (scope) {
    ViaScope(:final column) => column,
    _ => null,
  };

  FieldMerge mergeOf(String column) => merges[column] ?? FieldMerge.lastWriter;
}
