# drift_row_sync

A Dart package: row-level sync for Drift databases (uids, triggers into an
outbox, field clocks, per-table conflict rules), for Anttila.dev apps whose
data is tables. ChapterAI is its first user. README.md says how it works.

## Checks

- `dart format lib test` and `dart analyze` (must say "No issues found!")
  before every commit. CI fails on unformatted code.
- `dart test` runs the tests on in-memory SQLite; they need no network.
- A behaviour fix comes with a test that fails without it.
  `test/convergence_test.dart` is the net for rule changes: keep it passing
  rather than loosening it.

## Rules

- Plain Dart: nothing here may import Flutter, and no keys or servers. The
  app's `RowLog` seals and stores batches (`encrypted_sync`).
- Never change the batch format silently. A new format gets a new
  `rowBatchFormat`, and builds keep reading the old one.
- The bookkeeping tables (`sync_*`) live in the app's database; changing
  them needs a migration path for databases that already have them.
- Match the surrounding code. Doc comments are plain prose about what
  happens and why, not a restatement of the code.
