import 'package:drift/drift.dart';

import 'schema.dart';
import 'synced_table.dart';

/// What [copyRowsFrom] did, by table.
class CopiedRows {
  const CopiedRows(this.inserted, this.skipped, this.keys);

  /// Rows [copyRowsFrom] added.
  final Map<String, int> inserted;

  /// Rows the database had already, by uid, and kept as they were.
  final Map<String, int> skipped;

  /// Each table's rows by their key in the other database, to their key in
  /// this one: for the app's own tables that refer to synced rows and are
  /// not synced themselves, copied after these.
  final Map<String, Map<Object, Object>> keys;
}

/// Copies into [db] the rows of [tables] that the database attached to it
/// as [alias] holds and [db] lacks, as if they had come from another device:
/// a row whose uid [db] has is the same row and stays as [db] has it; a new
/// row gets a key of [db]'s own, and its references the keys their rows
/// have in [db]. Only the synced columns travel, as in a round.
///
/// The rows are written as local writes, so the triggers [RowSync.install]
/// makes queue them for the next round (a database whose triggers are not
/// made yet sends them when they are). It is how an app merges two of its
/// databases: the one made signed out into an account's, or a deleted
/// account's into the one kept signed out.
///
/// A row with no uid yet (its database never synced) gets the one its
/// table's [SyncedTable.uidFrom] makes, else a new one. A reference to a
/// row that is in neither database stays empty. Attach the other database
/// first (`ATTACH DATABASE ? AS alias`, outside a transaction); the copy
/// runs in one transaction.
Future<CopiedRows> copyRowsFrom(
  GeneratedDatabase db,
  List<SyncedTable> tables, {
  required String alias,
}) => db.transaction(() async {
  final from = q(alias);
  final inserted = <String, int>{};
  final skipped = <String, int>{};
  // Each table's rows by their key in [alias], to their key in [db].
  final keys = <String, Map<Object, Object>>{};
  // References to rows of tables copied later, set once those are in.
  final later = <(SyncedTable, Object, String, String, Object)>[];

  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> args = const [],
  ]) async => [
    for (final row
        in await db
            .customSelect(
              sql,
              variables: [for (final arg in args) Variable<Object>(arg)],
            )
            .get())
      row.data,
  ];

  Future<Set<String>> columnsOf(String schema, String table) async => {
    for (final row in await select(
      'PRAGMA ${q(schema)}.table_info(${q(table)})',
    ))
      row['name']! as String,
  };

  // The uid the table makes for the row [key] of [alias]. The expression
  // looks up the rows this one belongs to in [db], so the row is given with
  // [references], their keys there: under its own keys it would take the uid
  // of whichever rows of [db] have the same numbers.
  Future<String?> madeUid(
    SyncedTable table,
    Set<String> source,
    Object key,
    Map<String, Object?> references,
  ) async {
    final made = table.uidFor('r');
    if (made == null) return null;
    final row = [
      for (final column in source)
        references.containsKey(column) ? '? AS ${q(column)}' : 's.${q(column)}',
    ].join(', ');
    final found = await select(
      'SELECT ($made) AS made FROM (SELECT $row FROM $from.${q(table.name)} '
      'AS s WHERE s.${q(table.key)} = ?) AS r',
      [
        for (final column in source)
          if (references.containsKey(column)) references[column],
        key,
      ],
    );
    return found.single['made'] as String?;
  }

  for (final table in tables) {
    final source = await columnsOf(alias, table.name);
    if (source.isEmpty) continue;
    final target = await columnsOf('main', table.name);
    final columns = [
      for (final column in table.columns)
        if (source.contains(column) && target.contains(column)) column,
    ];
    final textKey = table.key == table.uid;
    // A database that never synced has no uids yet. With them its rows are
    // told from the ones to copy.
    await fillUids(db, table);
    final map = keys[table.name] = {};
    var added = 0;
    var kept = 0;
    final rows = await select(
      'SELECT r.${q(table.key)} AS "_key", r.${q(table.uid)} AS "_uid"'
      '${[for (final c in columns) ', r.${q(c)}'].join()} '
      'FROM $from.${q(table.name)} AS r ORDER BY r.${q(table.key)}',
    );
    for (final row in rows) {
      final sourceKey = row['_key']!;
      final values = <Object?>[];
      final waiting = <(String, String, Object)>[];
      for (final column in columns) {
        final value = row[column];
        final referenced = table.references[column];
        if (referenced == null || value == null) {
          values.add(value);
          continue;
        }
        final mapped = keys[referenced]?[value];
        values.add(mapped);
        // A row of a table copied later, or of this one further on.
        if (mapped == null) waiting.add((column, referenced, value));
      }
      var uid = row['_uid'] as String?;
      if (uid == null || uid.isEmpty) {
        uid = await madeUid(table, source, sourceKey, {
          for (final (i, column) in columns.indexed)
            if (table.references.containsKey(column)) column: values[i],
        });
      }
      if (uid != null && uid.isNotEmpty) {
        final existing = await select(
          'SELECT ${q(table.key)} AS k FROM main.${q(table.name)} '
          'WHERE ${q(table.uid)} = ?',
          [uid],
        );
        if (existing.isNotEmpty) {
          map[sourceKey] = existing.single['k']!;
          kept++;
          continue;
        }
      } else {
        uid = (await select('SELECT $sqlUuid AS u')).single['u']! as String;
      }
      // The uid is the key where the table has no other.
      final names = [table.uid, ...columns].map(q).join(', ');
      await db.customInsert(
        'INSERT INTO main.${q(table.name)} ($names) '
        'VALUES (${List.filled(values.length + 1, '?').join(', ')})',
        variables: [
          Variable<Object>(uid),
          for (final value in values) Variable<Object>(value),
        ],
      );
      final targetKey = textKey
          ? uid
          : (await select(
              'SELECT ${q(table.key)} AS k FROM main.${q(table.name)} '
              'WHERE ${q(table.uid)} = ?',
              [uid],
            )).single['k']!;
      map[sourceKey] = targetKey;
      for (final (column, referenced, value) in waiting) {
        later.add((table, targetKey, column, referenced, value));
      }
      added++;
    }
    inserted[table.name] = added;
    skipped[table.name] = kept;
  }

  for (final (table, key, column, referenced, value) in later) {
    final mapped = keys[referenced]?[value];
    if (mapped == null) continue;
    await db.customUpdate(
      'UPDATE main.${q(table.name)} SET ${q(column)} = ? '
      'WHERE ${q(table.key)} = ?',
      variables: [Variable<Object>(mapped), Variable<Object>(key)],
    );
  }
  return CopiedRows(inserted, skipped, keys);
});
