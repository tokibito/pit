# pit

A Git-compatible command-line tool written entirely in Object Pascal, with [Puy](https://github.com/puy-lang/puy).
It uses the same repository format as Git, so `git` and `pit` can work on the same repository in turn.

> [!IMPORTANT]
> **pit is an experiment, and for everyday work you should use [Git](https://git-scm.com/).**
> It was written to find out how well Puy serves for a program of this size. It is slower than Git, supports fewer
> options, and has known differences. If you try it on a repository that matters, make a backup first.

pit is an independent project. It is not affiliated with or endorsed by the Git project or Software Freedom Conservancy.

## Features

- About 110 commands, from `init`, `add` and `commit` to `rebase -i`, `bisect`, `worktree`, `submodule` and `fast-import`
- `clone`, `fetch` and `push` over HTTP(S), ssh, `git://`, local paths and bundles
- SHA-1 and SHA-256 repositories, packs, commit-graph, multi-pack-index and reftable
- Hooks, attributes and filters (such as git-lfs), and OpenPGP and ssh signatures
- A single executable that needs neither Git nor other libraries. As Git does, it starts the programs you configure,
  such as editors, hooks, ssh and gpg.

## Installation

Download the zip for your system from [Releases](https://github.com/tokibito/pit/releases), unpack it, and put `pit` in a
directory on your `PATH`. There are builds for Linux, macOS and Windows, each for x64 and arm64.

| System | Tested in CI | Notes |
| --- | --- | --- |
| Linux | x64 | |
| macOS | arm64 | Not notarized by Apple. If macOS blocks a copy downloaded with a browser, run `xattr -d com.apple.quarantine ./pit`. |
| Windows | x64 | Not signed, so SmartScreen may warn. Hooks and shell aliases need an `sh`, such as the one of Git for Windows. |

The other builds are compiled but not tested.

## Usage

The arguments are those of `git`:

```
pit init demo
cd demo
echo hello > hello.txt
pit add hello.txt
pit commit -m "First commit"
pit log --oneline --graph
```

pit reads the same configuration files as Git, such as `~/.gitconfig`. Its messages name commands as `git ...`; the same
arguments work with `pit`.

To sign in to GitHub over HTTPS, choose a credential helper first. `store` (a plain text file) and `cache` (in memory, not
on Windows) are built in. Helpers of the system, such as `osxkeychain` and `manager`, work if they are installed.

```
pit config --global credential.helper store
pit clone https://github.com/OWNER/REPO
```

Pushing to GitHub and cloning private repositories have not been tried against GitHub itself, only against local servers.

## Limitations

Not supported:

- **Commands**: `gui`, `gitk`, `send-email`, `svn`, `p4`, `daemon`, `http-backend`, `filter-branch`, `difftool`, `mergetool`,
  `fsmonitor` and a few others
- **Options**: only the main ones of each command. An option that would change the result is refused with `unknown option`,
  not ignored.
- **Transport**: the dumb HTTP protocol, `remote-xxx` helpers, signed pushes, `--bundle-uri`, and proxy authentication other
  than Basic
- **Formats**: single objects over 2 GiB, file names that are not UTF-8, and writing split or sparse indexes. Pack bitmaps
  are skipped.
- **Hooks**: `proc-receive`, `fsmonitor-watchman`, and those of p4 and send-email

## Differences from Git

pit is compared with Git 2.43.0. The results can differ in these cases, among others:

- Merges where a conflict between a file and a symbolic link meets a rename
- The place of a hunk, when several differences of the same length are possible. The patch is still correct.
- `rev-list` and `log` that combine excluded commits (`^X`) with paths, in histories whose clocks were wrong
- `blame --ignore-rev`, `-s subtree` without a path, and the commit that `bisect skip` picks next
- Messages: long hints and help texts are worded differently, and some are left out. The order of some listings (`fsck`,
  `name-rev --all`) and the compressed bytes of zip and tar.gz archives differ too.

In a few places pit deliberately does not follow Git 2.43.0, mostly where that would lose files. For example, `mv -k` does
not delete a file when the target directory is missing, and `tag -s` fails when the ssh signature fails. It also warns when
`http.sslVerify` or `GIT_SSL_NO_VERIFY` has turned off the verification of TLS certificates, where Git says nothing.

The random tests that compare the two programs still find differences now and then, so expect some that are not listed.
The full list is in the [report](docs/reports/REPORT.md) (in Japanese).

## Performance

pit is fast enough for interactive use in small and medium repositories, but clearly slower than Git. Starting the program
alone takes about 46 ms, which is most of the time of a short command.

| Operation | git | pit |
| --- | ---: | ---: |
| `--version` | 1 ms | 46 ms |
| `status` | 11 ms | 88 ms |
| `log --oneline` (10,000 commits) | 41 ms | 387 ms |
| `diff HEAD~100 HEAD` | 25 ms | 198 ms |
| `blame` of a file | 45 ms | 2.29 s |
| `add` of 1 file | 10 ms | 80 ms |
| `commit` of 1 file | 13 ms | 59 ms |
| `switch` (about 1,000 files) | 66 ms | 329 ms |
| `clone` (`file://`) | 1.12 s | 4.64 s |
| `repack -a -d` | 388 ms | 3.61 s |
| `fsck` | 474 ms | 4.72 s |

Elapsed time, the best of 3 runs, measured shortly before v0.1.0 with a generated repository of 10,000 commits, 1,000 files
and a 13 MB pack, on a 4-core Xeon at 2.30 GHz with Linux and Git 2.43.0. More results are in the
[benchmarks](docs/reports/BENCH.md) (in Japanese).

## Building from source

Install Puy 0.4.0 and build (on Windows, use `install.ps1` of the same release):

```
curl -fsSL https://github.com/puy-lang/puy/releases/download/v0.4.0/install.sh | PUY_VERSION=0.4.0 sh
export PATH="$HOME/.puy/bin:$PATH"
puy build
dist/linux-x64/pit --version
```

## Development

The tests run the pit of `dist/` next to `git`, in temporary directories, and compare the results. They need Git 2.43.0.

```
puy fmt --check
puy build && puy test
PIT_TEST_FORMAT=sha256 puy test                                   # the same tests with SHA-256 repositories
puy run tests/fuzz.pas -- --merges --packs --more --wider 1 20    # random operations
```

`.github/workflows/ci.yml` runs the tests on Linux, macOS and Windows for each pull request and each push to `main`.
Publishing a release on GitHub starts `release.yml`, which tests, builds, and attaches the zip files. The version number is
in `puy.toml`, `PitVersion` in `src/Pit/Misc.pas` and `Agent` in `src/Pit/Serving.pas`.

## Reports on Puy

What was learned about Puy is written down in [docs/reports](docs/reports), in Japanese:

| Document | Contents |
| --- | --- |
| [REPORT.md](docs/reports/REPORT.md) | What is supported, the known differences, and an assessment of Puy |
| [FRICTION.md](docs/reports/FRICTION.md) | Bugs, gaps and rough edges of Puy, with code to reproduce them |
| [DECISIONS.md](docs/reports/DECISIONS.md) | Decisions made in the implementation |
| [BENCH.md](docs/reports/BENCH.md) | Speed compared with Git |
| [PROGRESS.md](docs/reports/PROGRESS.md) | Current state and next steps |

## License

[MIT](LICENSE). The executables contain the runtime of Puy and other third-party software, whose licenses are in
`THIRD-PARTY-LICENSES.txt` in each release zip.

Git and the Git logo are either registered trademarks or trademarks of Software Freedom Conservancy, Inc., corporate home of
the Git Project, in the United States and/or other countries.
