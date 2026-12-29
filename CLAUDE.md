# CLAUDE.md

pit is a Git-compatible command-line tool written only in Object Pascal (Puy). Its purpose is to test how well Puy serves
for a program of this size; it is not meant to replace Git.

## Commands

Puy 0.4.0 and Git 2.43.0 are needed (see the README for installing Puy).

```
puy fmt                                  # format; CI runs `puy fmt --check`
puy build                                # writes dist/<target>/pit
puy build && puy test                    # all tests; about 8 minutes on 4 cores
puy test --filter Rebase                 # only the tests whose names contain a text
PIT_TEST_FORMAT=sha256 puy test          # the same tests with SHA-256 repositories
puy run tests/fuzz.pas -- --merges --packs --more --wider 1 20    # random operations, seeds 1 to 20
```

The tests run the built executable, so always run `puy build` before `puy test`.

## Layout

- `bin/pit.pas`: the entry point. `src/Pit/App.pas` chooses the command.
- `src/Pit/*.pas`: one unit for each area. What differs between systems belongs in `Platform.pas`.
- `tests/Pit/*_test.pas`: the tests. `Harness.pas` runs `git` and `pit` side by side and compares output, references, index,
  files and logs. `Generator.pas` makes the random operations.
- `docs/reports/`: the reports on Puy. Read `PROGRESS.md` first when continuing the work.

## Rules

- **Do not read or copy the source of Git or of other implementations** (D-01). Git is GPLv2 and pit is MIT. Work from the
  official documentation of the formats and from what `git` 2.43.0 does when it is run.
- **Write long hints and help texts in your own words** (D-30). Keep short errors and status output the same as in Git, since
  scripts and editors read them. Keep the first line of an advice and the commands it names.
  When the wording differs from Git, add the passage to `Passages` in `Harness.pas`, so that the tests skip just that.
- The program never runs `git` itself. It only starts what the user has configured (D-03).
- Refuse an option that is not supported and would change the result; never ignore it (D-17).
- Never lose untracked files or uncommitted changes, even where Git does.
- Do not change the order in which `Generator.pas` draws random numbers, or old seeds lose their meaning. Add new operations
  behind a new field of `TFuzzOptions`.
- When a behavior is changed, compare it with `git` in a test.

## Documents

- The README, this file, code comments and commit messages are in English. The reports in `docs/reports/` are in Japanese.
- Record a decision in `DECISIONS.md` (`D-nn`), and a problem of Puy in `FRICTION.md` (`F-nn`) with code to reproduce it.
  Numbers are never reused.
- Update "既知の不一致" in `REPORT.md` and the differences in the README together.

## Releases

1. Set the version in `puy.toml`, `PitVersion` in `src/Pit/Misc.pas` and `Agent` in `src/Pit/Serving.pas`.
2. Merge into `main` once CI has passed on all three systems.
3. Publish a GitHub release with the tag `vX.Y.Z`. `release.yml` tests, builds, and attaches the zip files.
