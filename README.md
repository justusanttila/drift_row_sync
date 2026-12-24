# drift_row_sync

Row-level sync for Drift databases, for Anttila.dev apps whose data is
tables (ChapterAI first). Every synced row gets an id that is the same on
every device, SQLite triggers record each local write, and a round sends
the changes as batches to a log the account's devices share and applies
theirs. It is plain Dart on `drift`, without Flutter or code generation.

It knows nothing of keys or servers. The app hands it a `RowLog`; in
ChapterAI that log seals each batch with the story's key and keeps it in
`encrypted_sync`'s change log, so the server only orders ciphertext.

## How it works

- **The registry.** The app lists its synced tables as `SyncedTable`s,
  owners before the rows they own: each table's synced columns, the columns
  that refer to other synced rows, which log its rows go to
  (`RowScope.own()` for a story, `RowScope.via('story_id')` for its rows,
  `RowScope.fixed('library')` for what isn't inside a story), and how its
  fields merge. Columns left out stay on the device.
- **Row ids.** Each table has a text `uid` column, which the app adds in a
  Drift migration. `RowSync.install()`, run on every open, fills it with a
  UUIDv7 on insert and for older rows. Local integer keys and foreign keys
  stay as they are: references travel as the other row's uid and are
  turned back into local keys on arrival. A table keyed by a text uuid
  already names that key as its uid. A table whose rows have a natural key
  can make the uid from it instead (`uidFrom`, an SQL expression over the
  row), so the same row written on two devices on their own (a book
  imported on both) arrives as one row, not a clash with a unique key.
- **Columns kept on the device for some rows.** `localWhen` names columns
  whose value stays here for the rows an SQL condition picks (HonyakuAI's
  web novel Japanese, which any device can download from the site again).
  Their changes never go out; a new row arriving without them goes in with
  the column's `fill`, and a row already here keeps its own value.
- **Rows kept on the device.** `heldWhen` holds back whole rows that never
  synced for as long as an SQL condition is true (the lines of a web novel
  until they are translated). A row goes out whole with the first change
  that makes it false, and is like any other from then on.
- **Capture.** Triggers on each table write `(table, uid, op, changed
  columns)` into `sync_outbox` in the same transaction as the write, so
  every code path is caught. While pulled changes are written, the triggers
  are off, so nothing echoes back. The rows a table holds when its
  triggers are first installed go out as new rows, so an app can turn
  sync on long after the data was written.
- **Stamping.** A round first turns the outbox into batches: ten edits to
  one row become one change, each changed field gets a hybrid logical clock
  reading (`Hlc`: wall time of the edit, a counter, the device), and one
  batch per scope waits in `sync_pending` until the log has it. A scope with
  more than `maxBatchBytes` of changes (a whole book on its first sync) is
  cut into several batches, owners first, so each stays under what the log
  takes. A batch keeps its id through retries, so a lost reply doesn't
  commit it twice.
- **Applying.** A scope's new batches are all decoded before any is
  applied (a newer format stops that scope with nothing changed), then
  applied in one transaction with the scope's position in its log. With
  `RowSteps` a long pull is applied in parts instead; see below.
  - A field takes the change with the later clock (`FieldMerge.lastWriter`),
    or stays set once either device set it (`FieldMerge.trueWins`).
  - Each field change carries the clock of the value it replaced. When this
    device's value loses to a change made without seeing it, the table's
    `onConflict` gets the lost value; ChapterAI keeps a lost message text as
    a variant. Only the device whose value lost is told, so the variant is
    made once.
  - A table with `blanks` tells a field a row was only made with from one
    that was written: a book imported on a second device comes with no
    translated title, and later than the title given on the first. Such a
    blank never replaces a written value; the device that notices sends the
    value again, so builds without the rule end with it too.
  - A deleted row leaves a tombstone, and no later edit brings it back.
    Only the whole row written again after the deletion does (a book
    deleted and imported again), on every device. Rows it owns or that
    require it (a NOT NULL reference) go with it, even ones another device
    added meanwhile, and other references to it are cleared.
  - A table with `keptByLaterEdits` turns that round for its rows: a
    deletion doesn't take a row that it, or anything that would go with
    it, changed after (by clock). The device that finds such a change keeps
    them all and sends them whole again, which brings them back where they
    were deleted. ChapterAI keeps a story someone went on writing on
    another device after it was deleted on this one; edits made before the
    deletion still go with it.
    `deletedElsewhere` applies the same rule to a deletion the log no
    longer holds (the server dropped a deleted story's log), known only by
    its time.
  - A reference to a row this device doesn't have yet (a prompt in the
    library, pulled after the story) leaves an optional column empty until
    that row comes (`sync_refs`), so rows that refer to each other can't
    wait on each other. A row whose owner or a required reference is
    missing waits whole in `sync_parked`.
  - `onApplied` sees every row the round inserted, updated or deleted, with
    the device that made the change, for rules that look across rows (a
    continuation forked into a branch).

  What the hooks write is captured like any local write and sent at the end
  of the round. Drift's streams hear about the changed tables.
- **In steps.** One transaction for a whole book keeps every other read of
  the database waiting until it is done. A `RowSync` made with `RowSteps`
  works in short transactions instead, each about `busy` long (its size
  follows how fast the device is), so the app goes on reading in between.
  - Fetched batches wait in `sync_incoming`, so a round that is cut off goes
    on from there without fetching them again.
  - `partOf` says which part of its scope a row belongs to (the chapter), and
    `placeIn` which part the user is at. Rows that are in no part come
    first, then the parts nearest that place, those ahead of it before those
    behind. The place is asked again before each step, so the order follows
    the user. Rows that refer to each other belong in the same part.
  - A part is written when everything fetched for it can be. The scope's
    batches are thus not applied all at once: a newer format stops the scope
    where it stands, with the batches before it applied.
  - A batch that deletes a row other parts hang from is applied on its own,
    after everything before it.
  - The outbox is stamped in steps too, and the small batches of one scope
    are joined before they are sent.
  - A `PagedRowLog` is read page by page, so a long log needn't be held in
    memory whole. `RowSync.stop()` ends a round after the step it is in;
    the round throws `RowSyncStopped`, and the next one goes on from there.
- **Rows under another row's log.** `RowScope.under(column)` puts a row in
  a log named by the uid of the row it references, while that row itself
  may sit in another log: HonyakuAI's books are in the library's log, so
  every device lists them, and each book's chapters in the book's own.
- **Letting go of a scope.** `forget(scope)` sends what waits for it, then
  deletes its rows on this device only and forgets its log position, so a
  later pull takes it whole again (a book a device no longer keeps).
- **Baselines.** `baseline(scope)` packs a scope's rows, clocks and
  tombstones into one batch, so the log can be trimmed and a new device can
  `startFrom` it and the batches after.

## Limits

- A row keeps its uid once it has synced: setting it again is refused.
  Before that, the app may set its own (ChapterAI gives a new story the id
  it chose).
- A row stays in the scope it was first synced to: changing its owner
  column (moving a chapter to another story) is not supported.
- A single row change larger than `maxBatchBytes` still goes as a batch of
  its own, which the log may refuse: keep huge values out of synced
  columns. `baseline()` packs a whole scope into one batch.
- A row that comes without a `localWhen` column waits in `sync_parked` on
  builds before 0.1.5, which need every column of a new row.
- A table only a newer build syncs is skipped by older builds; a change
  the batch format can't carry needs a new `rowBatchFormat`.

## Using it

```yaml
dependencies:
  drift_row_sync:
    path: ../packages/drift_row_sync
```

```dart
final sync = RowSync(
  db,
  [
    const SyncedTable('stories', columns: ['title'], scope: RowScope.own()),
    const SyncedTable(
      'chapters',
      columns: ['story_id', 'summary'],
      scope: RowScope.via('story_id'),
      references: {'story_id': 'stories'},
    ),
  ],
  device: deviceId,
  log: sealedLog,
);
await sync.install();
await sync.sync(storyUids);
```

`lib/testing/memory_row_log.dart` is an in-memory log for apps' tests.

### Merging another database

`copyRowsFrom(db, tables, alias: 'incoming')` copies into `db` the rows of
the database attached as `incoming` that `db` lacks, as if another device
had sent them: a row with a uid `db` has stays as it is, a new row gets a
key of `db`'s own and its references the keys their rows have in `db`.
They are written as local writes, so the next round sends them. Apps with a
database per account use it to merge the one made signed out into an
account's.

## Tests

`dart test` runs them on in-memory SQLite. `test/convergence_test.dart`
lets three devices write, delete, go offline, lose replies and sync in
random order, then checks that all of them end with the same rows.

## License

MIT. See [LICENSE](LICENSE).
