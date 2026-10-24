## 0.1.1

- An optional reference to a row not here yet stays empty until the row
  comes, instead of holding back its whole row; two rows that referred to
  each other used to wait for ever.

## 0.1.0

- First version: table registry, uids, capture triggers, HLC field clocks,
  batches per scope, last-writer and true-wins merges, conflict and applied
  hooks, tombstones with cascades, waiting references, baselines.
