import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:drift_row_sync/drift_row_sync.dart';
import 'package:drift_row_sync/testing/memory_row_log.dart';

/// A database with no generated tables: the tests speak SQL.
class TestDatabase extends GeneratedDatabase {
  TestDatabase() : super(NativeDatabase.memory()) {
    // Each device of a test has a database of its own.
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  }

  @override
  Iterable<TableInfo<Table, Object?>> get allTables => const [];

  @override
  int get schemaVersion => 1;
}

/// ChapterAI's tables in small: a library of prompts, stories with
/// branches and chapters, messages in chapters, suggestions on messages,
/// and memory rows keyed by a text uuid.
const schema = [
  'CREATE TABLE prompts (id INTEGER PRIMARY KEY AUTOINCREMENT, uid TEXT, '
      'name TEXT NOT NULL, content TEXT NOT NULL)',
  'CREATE TABLE stories (id INTEGER PRIMARY KEY AUTOINCREMENT, uid TEXT, '
      'title TEXT NOT NULL, pacing INTEGER NOT NULL DEFAULT 3, '
      'active_branch_id INTEGER)',
  'CREATE TABLE branches (id INTEGER PRIMARY KEY AUTOINCREMENT, uid TEXT, '
      'story_id INTEGER NOT NULL, name TEXT NOT NULL, root_message_id INTEGER)',
  'CREATE TABLE chapters (id INTEGER PRIMARY KEY AUTOINCREMENT, uid TEXT, '
      'story_id INTEGER NOT NULL, number INTEGER NOT NULL, '
      'summary TEXT NOT NULL)',
  'CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, uid TEXT, '
      'chapter_id INTEGER NOT NULL, branch_id INTEGER, '
      'content TEXT NOT NULL, "order" REAL NOT NULL, '
      'variant_index INTEGER NOT NULL DEFAULT 0, prompt_id INTEGER, '
      'data BLOB)',
  'CREATE TABLE suggestions (id INTEGER PRIMARY KEY AUTOINCREMENT, '
      'uid TEXT, message_id INTEGER NOT NULL, text TEXT NOT NULL, '
      'is_used INTEGER NOT NULL DEFAULT 0)',
  'CREATE TABLE memories (id TEXT NOT NULL PRIMARY KEY, '
      'story_id INTEGER NOT NULL, chapter_id INTEGER NOT NULL, '
      'name TEXT NOT NULL)',
];

List<SyncedTable> registry({
  Future<void> Function(GeneratedDatabase db, RowConflict conflict)?
  onMessageConflict,
  Set<String> keptByLaterEdits = const {},
}) => [
  for (final table in _registry(onMessageConflict: onMessageConflict))
    keptByLaterEdits.contains(table.name)
        ? SyncedTable(
            table.name,
            columns: table.columns,
            scope: table.scope,
            key: table.key,
            uid: table.uid,
            references: table.references,
            merges: table.merges,
            onConflict: table.onConflict,
            uidFrom: table.uidFrom,
            localWhen: table.localWhen,
            keptByLaterEdits: true,
          )
        : table,
];

List<SyncedTable> _registry({
  Future<void> Function(GeneratedDatabase db, RowConflict conflict)?
  onMessageConflict,
}) => [
  const SyncedTable(
    'prompts',
    columns: ['name', 'content'],
    scope: RowScope.fixed('library'),
  ),
  const SyncedTable(
    'stories',
    columns: ['title', 'pacing'],
    scope: RowScope.own(),
  ),
  const SyncedTable(
    'branches',
    columns: ['story_id', 'name', 'root_message_id'],
    scope: RowScope.via('story_id'),
    references: {'story_id': 'stories', 'root_message_id': 'messages'},
  ),
  const SyncedTable(
    'chapters',
    columns: ['story_id', 'number', 'summary'],
    scope: RowScope.via('story_id'),
    references: {'story_id': 'stories'},
  ),
  SyncedTable(
    'messages',
    columns: [
      'chapter_id',
      'branch_id',
      'content',
      'order',
      'variant_index',
      'prompt_id',
      'data',
    ],
    scope: const RowScope.via('chapter_id'),
    references: const {
      'chapter_id': 'chapters',
      'branch_id': 'branches',
      'prompt_id': 'prompts',
    },
    onConflict: onMessageConflict,
  ),
  const SyncedTable(
    'suggestions',
    columns: ['message_id', 'text', 'is_used'],
    scope: RowScope.via('message_id'),
    references: {'message_id': 'messages'},
    merges: {'is_used': FieldMerge.trueWins},
  ),
  const SyncedTable(
    'memories',
    key: 'id',
    uid: 'id',
    columns: ['story_id', 'chapter_id', 'name'],
    scope: RowScope.via('story_id'),
    references: {'story_id': 'stories', 'chapter_id': 'chapters'},
  ),
];

/// One of the account's devices: its own database, syncing through the
/// shared log.
class Device {
  Device._(this.name, this.db, this.sync);

  final String name;
  final TestDatabase db;
  final RowSync sync;

  final applied = <AppliedChange>[];
  final conflicts = <RowConflict>[];

  static Future<Device> open(
    String name,
    RowLog log, {
    Future<void> Function(Device device, RowConflict conflict)?
    onMessageConflict,
    int maxBatchBytes = RowSync.defaultMaxBatchBytes,
    Set<String> keptByLaterEdits = const {},
    RowSteps? steps,
  }) async {
    final db = TestDatabase();
    for (final statement in schema) {
      await db.customStatement(statement);
    }
    late final Device device;
    final sync = RowSync(
      db,
      registry(
        onMessageConflict: (db, conflict) async {
          device.conflicts.add(conflict);
          await onMessageConflict?.call(device, conflict);
        },
        keptByLaterEdits: keptByLaterEdits,
      ),
      device: name,
      log: log,
      onApplied: (db, changes) async => device.applied.addAll(changes),
      maxBatchBytes: maxBatchBytes,
      steps: steps,
    );
    device = Device._(name, db, sync);
    await sync.install();
    return device;
  }

  Future<void> close() => db.close();

  Future<int> insert(String table, Map<String, Object?> values) async {
    await db.customStatement(
      'INSERT INTO $table (${values.keys.map((c) => '"$c"').join(', ')}) '
      'VALUES (${List.filled(values.length, '?').join(', ')})',
      values.values.toList(),
    );
    final row = await db
        .customSelect('SELECT last_insert_rowid() AS id')
        .getSingle();
    return row.read<int>('id');
  }

  Future<void> update(String table, Object id, Map<String, Object?> values) =>
      db.customStatement(
        'UPDATE $table SET ${values.keys.map((c) => '"$c" = ?').join(', ')} '
        'WHERE id = ?',
        [...values.values, id],
      );

  Future<void> delete(String table, Object id) =>
      db.customStatement('DELETE FROM $table WHERE id = ?', [id]);

  Future<List<Map<String, Object?>>> rows(
    String table, [
    String where = '1',
  ]) async => [
    for (final row
        in await db
            .customSelect('SELECT * FROM $table WHERE $where ORDER BY id')
            .get())
      row.data,
  ];

  Future<Object?> value(String sql, [List<Object?> args = const []]) async {
    final rows = await db
        .customSelect(
          sql,
          variables: [for (final a in args) Variable<Object>(a)],
        )
        .get();
    return rows.isEmpty ? null : rows.single.data.values.first;
  }

  Future<String> uidOf(String table, int id) async =>
      (await value('SELECT uid FROM $table WHERE id = ?', [id]))! as String;

  Future<int?> idOf(String table, String uid) async =>
      await value('SELECT id FROM $table WHERE uid = ?', [uid]) as int?;

  /// The synced content, as other devices must see it too: rows by uid,
  /// references as uids, local ids and local-only columns left out.
  Future<Map<String, List<String>>> snapshot() async {
    final result = <String, List<String>>{};
    for (final table in sync.tables) {
      final lines = <String>[];
      for (final row in await rows(table.name)) {
        final values = <String>[row[table.uid].toString()];
        for (final column in table.columns) {
          final target = table.references[column];
          final value = row[column];
          if (target != null && value != null) {
            final other = sync.tables.firstWhere((t) => t.name == target);
            values.add(
              '$column=${await this.value('SELECT "${other.uid}" FROM $target WHERE "${other.key}" = ?', [value])}',
            );
          } else {
            values.add('$column=$value');
          }
        }
        lines.add(values.join(' '));
      }
      result[table.name] = lines..sort();
    }
    return result;
  }
}

/// A log whose reply to a commit can be lost after the batch went in.
class LossyLog implements PagedRowLog {
  LossyLog(this.inner);

  final MemoryRowLog inner;
  bool loseNextReply = false;
  bool offline = false;

  @override
  Future<int> commit(String scope, String id, Uint8List bytes) async {
    if (offline) throw StateError('offline');
    final position = await inner.commit(scope, id, bytes);
    if (loseNextReply) {
      loseNextReply = false;
      throw StateError('reply lost');
    }
    return position;
  }

  @override
  Future<List<LoggedBatch>> after(String scope, int position) async {
    if (offline) throw StateError('offline');
    return inner.after(scope, position);
  }

  @override
  Future<List<LoggedBatch>> page(String scope, int position) async {
    if (offline) throw StateError('offline');
    return inner.page(scope, position);
  }
}
