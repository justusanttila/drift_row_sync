# Contributing to drift_row_sync

Thanks for helping. This is a small project run by one developer, so a
focused change with a clear reason is the easiest to take in.

## Before you start

Open an issue in this repository for bugs and ideas. For anything bigger
than a small fix, open one before you start, so we can agree on the
approach before you spend time on it.

## Building

A plain Dart package (no Flutter): row-level sync for Drift databases.
The README says how it works.

## Checks

```sh
dart format lib test
dart analyze
dart test
```

`test/convergence_test.dart` is the net for rule changes: keep it passing
rather than loosening it. Never change the batch format silently; a new
format gets a new `rowBatchFormat`.

## Writing the change

- Match the surrounding code. Comments are plain prose about what happens
  and why, not a restatement of the code.
- A behaviour fix comes with a test that fails without it.
- Keep a pull request to one topic. The commit subject says the visible
  change; the body says the cause.
- Pull requests run CI (format, analyze, tests).

## License

By contributing you agree that your contribution is licensed under this
repository's license, MIT ([LICENSE](LICENSE)). Please sign off your commits
(`git commit -s`) to certify the
[Developer Certificate of Origin](https://developercertificate.org/).

## Security

Please don't report security problems in public issues; see
[SECURITY.md](SECURITY.md).
