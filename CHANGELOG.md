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
