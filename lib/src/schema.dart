import 'package:drift/drift.dart';

import 'synced_table.dart';

/// The milliseconds since 1970, as SQLite knows them. 'now' holds still
/// through one statement, so the parts of one uid agree.
const sqlNow = "CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER)";

/// A UUIDv7 made by SQLite: the time first, so new rows sort late, then
/// random bits.
const sqlUuid =
    "printf('%08x-%04x-7', $sqlNow / 65536, $sqlNow % 65536)"
    ' || substr(lower(hex(randomblob(2))), 2)'
    " || '-' || substr('89ab', 1 + abs(random()) % 4, 1)"
    ' || substr(lower(hex(randomblob(2))), 2)'
    " || '-' || lower(hex(randomblob(6)))";

/// Quotes [name] for SQL.
String q(String name) => '"${name.replaceAll('"', '""')}"';

/// The tables this package keeps beside the app's.
const bookkeeping = [
  // A row while pulled changes are written, which turns the triggers off.
  'CREATE TABLE IF NOT EXISTS sync_applying (one INTEGER PRIMARY KEY)',
  'CREATE TABLE IF NOT EXISTS sync_meta '
      '(key TEXT PRIMARY KEY, value TEXT NOT NULL)',
  // Local writes not yet stamped: '*' in cols for a new row.
  'CREATE TABLE IF NOT EXISTS sync_outbox ('
      'seq INTEGER PRIMARY KEY AUTOINCREMENT, tbl TEXT NOT NULL, '
      'uid TEXT, op TEXT NOT NULL, cols TEXT NOT NULL, at INTEGER NOT NULL)',
  // The scope of every row that has synced, kept for when it is deleted.
  'CREATE TABLE IF NOT EXISTS sync_rows ('
      'tbl TEXT NOT NULL, uid TEXT NOT NULL, scope TEXT NOT NULL, '
      'PRIMARY KEY (tbl, uid)) WITHOUT ROWID',
  'CREATE INDEX IF NOT EXISTS sync_rows_scope ON sync_rows (scope)',
  // The clock of each field's current value.
  'CREATE TABLE IF NOT EXISTS sync_clocks ('
      'tbl TEXT NOT NULL, uid TEXT NOT NULL, col TEXT NOT NULL, '
      'hlc TEXT NOT NULL, PRIMARY KEY (tbl, uid, col)) WITHOUT ROWID',
  'CREATE TABLE IF NOT EXISTS sync_tombstones ('
      'tbl TEXT NOT NULL, uid TEXT NOT NULL, scope TEXT NOT NULL, '
      'hlc TEXT NOT NULL, PRIMARY KEY (tbl, uid)) WITHOUT ROWID',
  'CREATE INDEX IF NOT EXISTS sync_tombstones_scope '
      'ON sync_tombstones (scope)',
  // Rows another device deleted that stayed, as they changed after it, and
  // this device's clock when it kept them: rows stamped before that which
  // come for them later go out again.
  'CREATE TABLE IF NOT EXISTS sync_spared ('
      'tbl TEXT NOT NULL, uid TEXT NOT NULL, hlc TEXT NOT NULL, '
      'PRIMARY KEY (tbl, uid)) WITHOUT ROWID',
  // Stamped batches, until the log has them.
  'CREATE TABLE IF NOT EXISTS sync_pending ('
      'seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE, '
      'scope TEXT NOT NULL, bytes BLOB NOT NULL)',
  // Each scope's position in its log.
  'CREATE TABLE IF NOT EXISTS sync_scopes ('
      'scope TEXT PRIMARY KEY, position INTEGER NOT NULL)',
  // References to rows not here yet, held while the column stays empty.
  'CREATE TABLE IF NOT EXISTS sync_refs ('
      'tbl TEXT NOT NULL, uid TEXT NOT NULL, col TEXT NOT NULL, '
      'target TEXT NOT NULL, PRIMARY KEY (tbl, uid, col)) WITHOUT ROWID',
  // Pulled changes that wait for a row they refer to.
  'CREATE TABLE IF NOT EXISTS sync_parked ('
      'seq INTEGER PRIMARY KEY AUTOINCREMENT, scope TEXT NOT NULL, '
      'bytes BLOB NOT NULL)',
  // Fetched batches applied in steps, until all of each is: the parts of
  // the scope it still has changes for, with how many (RowSteps).
  'CREATE TABLE IF NOT EXISTS sync_incoming ('
      'scope TEXT NOT NULL, position INTEGER NOT NULL, '
      'parts TEXT NOT NULL, bytes BLOB NOT NULL, '
      'PRIMARY KEY (scope, position))',
];

/// The uid a new row of [table] gets, the row named [row] in SQL: the
/// table's own [SyncedTable.uidFrom] while no other row holds it, else a
/// random UUIDv7.
String uidFill(SyncedTable table, String row) {
  final made = table.uidFor(row);
  if (made == null) return sqlUuid;
  return 'CASE WHEN ($made) IS NULL OR ($made) = \'\' OR EXISTS '
      '(SELECT 1 FROM ${q(table.name)} WHERE ${q(table.uid)} = ($made)) '
      'THEN $sqlUuid ELSE ($made) END';
}

/// The statements that make [table] record its writes: its uid filled on
/// insert, and each write noted in the outbox unless pulled changes are
/// being applied.
List<String> triggersFor(SyncedTable table) {
  final t = q(table.name);
  final name = table.name;
  final uid = q(table.uid);
  final key = q(table.key);
  final idle = 'NOT EXISTS (SELECT 1 FROM sync_applying)';
  final changed = [
    for (final column in table.columns)
      'CASE WHEN OLD.${q(column)} IS NOT NEW.${q(column)} '
          "THEN '$column,' ELSE '' END",
  ].join(' || ');
  final anyChanged = [
    for (final column in table.columns)
      'OLD.${q(column)} IS NOT NEW.${q(column)}',
  ].join(' OR ');
  final fill = table.uid == table.key
      ? ''
      : 'UPDATE $t SET $uid = ${uidFill(table, 'NEW')} '
            'WHERE $key = NEW.$key AND $uid IS NULL; ';
  return [
    'DROP TRIGGER IF EXISTS ${q('sync_${name}_insert')}',
    'DROP TRIGGER IF EXISTS ${q('sync_${name}_update')}',
    'DROP TRIGGER IF EXISTS ${q('sync_${name}_delete')}',
    'DROP TRIGGER IF EXISTS ${q('sync_${name}_rename')}',
    'CREATE TRIGGER ${q('sync_${name}_insert')} AFTER INSERT ON $t '
        'WHEN $idle BEGIN $fill'
        'INSERT INTO sync_outbox (tbl, uid, op, cols, at) VALUES '
        "('$name', (SELECT $uid FROM $t WHERE $key = NEW.$key), 'put', '*', "
        '$sqlNow); END',
    if (anyChanged.isNotEmpty)
      'CREATE TRIGGER ${q('sync_${name}_update')} AFTER UPDATE ON $t '
          'WHEN $idle AND ($anyChanged) BEGIN '
          'INSERT INTO sync_outbox (tbl, uid, op, cols, at) VALUES '
          "('$name', NEW.$uid, 'put', $changed, $sqlNow); END",
    // A uid set again before the row first synced (the app giving a new
    // story the id it chose) makes it a new row. Once other devices know
    // the row by its uid, it keeps it.
    'CREATE TRIGGER ${q('sync_${name}_rename')} AFTER UPDATE OF $uid ON $t '
        'WHEN $idle AND OLD.$uid IS NOT NULL AND OLD.$uid IS NOT NEW.$uid '
        'BEGIN '
        "SELECT RAISE(ABORT, 'A synced row keeps its uid') WHERE EXISTS "
        "(SELECT 1 FROM sync_rows WHERE tbl = '$name' AND uid = OLD.$uid); "
        'INSERT INTO sync_outbox (tbl, uid, op, cols, at) VALUES '
        "('$name', OLD.$uid, 'delete', '', $sqlNow); "
        'INSERT INTO sync_outbox (tbl, uid, op, cols, at) VALUES '
        "('$name', NEW.$uid, 'put', '*', $sqlNow); END",
    'CREATE TRIGGER ${q('sync_${name}_delete')} AFTER DELETE ON $t '
        'WHEN $idle BEGIN '
        'INSERT INTO sync_outbox (tbl, uid, op, cols, at) VALUES '
        "('$name', OLD.$uid, 'delete', '', $sqlNow); END",
  ];
}

/// Makes the index that keeps two rows of [table] from having one uid.
Future<void> indexUids(GeneratedDatabase db, SyncedTable table) async {
  if (table.uid == table.key) return;
  await db.customStatement(
    'CREATE UNIQUE INDEX IF NOT EXISTS ${q('sync_${table.name}_uid')} '
    'ON ${q(table.name)} (${q(table.uid)})',
  );
}

/// Gives the rows of [table] that have no uid one: what
/// [SyncedTable.uidFrom] makes, else a random UUIDv7.
Future<void> fillUids(GeneratedDatabase db, SyncedTable table) async {
  if (table.uid == table.key) return;
  // Before the uids, which are looked for in it.
  await indexUids(db, table);
  if (table.uidFrom == null) {
    await db.customStatement(
      'UPDATE ${q(table.name)} SET ${q(table.uid)} = $sqlUuid '
      'WHERE ${q(table.uid)} IS NULL',
    );
    return;
  }
  // All at once where the uid is free. What is left has a uid another row
  // holds, or none could be made.
  await db.customStatement(
    'UPDATE OR IGNORE ${q(table.name)} AS r0 SET ${q(table.uid)} = '
    "NULLIF((${table.uidFor('r0')}), '') WHERE ${q(table.uid)} IS NULL",
  );
  // Those go one row at a time, so each sees the uids given before it.
  for (final row
      in await db
          .customSelect(
            'SELECT ${q(table.key)} AS k FROM ${q(table.name)} '
            'WHERE ${q(table.uid)} IS NULL ORDER BY ${q(table.key)}',
          )
          .get()) {
    await db.customStatement(
      'UPDATE ${q(table.name)} AS r0 SET ${q(table.uid)} = '
      '${uidFill(table, 'r0')} WHERE ${q(table.key)} = ?',
      [row.data['k']],
    );
  }
}
