## 0.1.1

- An optional reference to a row not here yet stays empty until the row
  comes, instead of holding back its whole row; two rows that referred to
  each other used to wait for ever.
- A required (NOT NULL) reference is kept like an owner: the row goes when
  the row it refers to is deleted, and waits when it came empty, where
  both used to fail the whole round.

## 0.1.0

- First version: table registry, uids, capture triggers, HLC field clocks,
  batches per scope, last-writer and true-wins merges, conflict and applied
  hooks, tombstones with cascades, waiting references, baselines.
