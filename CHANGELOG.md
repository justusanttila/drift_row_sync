## Unreleased

- `RowSteps`: a round applies and stamps in short transactions, the parts
  nearest the user's place first, so an app can go on reading its database
  while a long book syncs. Without it a scope's pull is one transaction, as
  before. `PagedRowLog` gives such a round its log page by page, and
  `RowSync.stop()` ends it between two steps. Adds the table `sync_incoming`,
  which `install()` makes.
- Rows are looked up and written many at a time instead of one by one, with
  or without steps, and large batches are packed and read outside the main
  isolate.
- `SyncedTable.heldWhen`: rows that stay on the device whole until they
  change into something worth sending, such as the lines of a web novel
  before they are translated.
- `RowSync.joinLate`: a scope whose rows every device made on its own (after
  an update rewrote its tables) joins the log another device was first to
  fill, without its rows winning by coming later.
- Rows that never synced get the uids their table makes all at once, not one
  by one, which took minutes for a table of a hundred thousand rows.
- A table without a key column of its own (one keyed by two columns,
  Firelit's chat casts) can sync with `key: 'rowid'`; a conflict on it no
  longer fails the round.
- `SyncedTable.blanks`: for rows two devices can make on their own (a book
  imported on both), a field a row was only made with never replaces one
  that was written, whichever is later. Importing a book again on a second
  device used to wipe the title and text translated on the first.
- `copyRowsFrom` makes the uid of a row that never synced from the rows it
  belongs to in the database it is copied into. It used to look those up by
  the other database's keys, so a row could pass for one of another parent
  and be left out.
- `copyRowsFrom` into a database that never synced knows its rows by the
  uids their tables make, instead of failing on the unique keys of a row
  both have.
- `SyncedTable.keptByLaterEdits`: a deletion from another device spares a
  row that it, or a row that would go with it, changed after the deletion
  was made. The device keeps them all and sends them whole again, so they
  come back on the devices that deleted them, as ChapterAI's Google Drive
  sync used to bring back a story written in after its deletion.
  References other rows held to them wait for them meanwhile instead of
  being let go, so they come back filled in.
- `RowSync.deletedElsewhere` applies a deletion known only by its time (a
  story whose log the server dropped), by the same rule.

- An edit keeps the time it was made when its round stamps it. A round used
  to hand out clocks in the order the tables go out, so a row edited
  offline took the time of a later edit to a row of an earlier table (a
  book opened after a passage was translated) and won over what another
  device wrote in between: the same book imported on two devices lost the
  first device's translation.

## 0.1.4

- `SyncedTable.uidFrom`: a table can make a new row's uid from what the row
  holds (an SQL expression over `{row}`), so the same row written on two
  devices on their own comes together as one row instead of failing the
  round on the table's unique keys. A uid another row already holds falls
  back to a random one.
- A whole row written again after it was deleted (a book imported again)
  comes back on every device. A tombstone used to keep it away for good,
  so a re-created row with the same uid stayed on the device that made it.
  Edits made without seeing the deletion still don't bring it back.

## 0.1.3

- A round that has more for a scope than `maxBatchBytes` (3 MiB before
  compression by default) sends it as several batches, in order, instead
  of one the server refuses for its 4 MiB limit. A whole book or story on
  its first sync used to fail every round.
- Takes drift from 2.28 and archive 3 or 4, so an app held at archive 3
  by another package (HonyakuAI by epubx) can use it.

## 0.1.2

- The rows a table already holds when `install()` first makes its triggers
  go out at the next round. They used to stay on the device until edited,
  so turning sync on in an app with data sent nothing of it.

## 0.1.1

- An optional reference to a row not here yet stays empty until the row
  comes, instead of holding back its whole row; two rows that referred to
  each other used to wait for ever.
- A required (NOT NULL) reference is kept like an owner: the row goes when
  the row it refers to is deleted, and waits when it came empty, where
  both used to fail the whole round.
- A uid set again before the row first synced makes it a new row (the app
  choosing a new story's id); it used to leave the row unsynced. A synced
  row's uid can't be changed.

## 0.1.0

- First version: table registry, uids, capture triggers, HLC field clocks,
  batches per scope, last-writer and true-wins merges, conflict and applied
  hooks, tombstones with cascades, waiting references, baselines.
