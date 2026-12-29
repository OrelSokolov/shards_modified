# shards_modified

**`are_shards_modified` — find out which Crystal shards in `lib/` have been locally modified.**

A shard can be patched directly in `lib/<shard>/src/...` — it fixes the build
today and quietly haunts the project for months: builds behave differently
from a fresh checkout, `shards update` silently wipes the patch, and nobody
remembers why the change was made. This tool answers exactly one question:

> Which shards in `lib/` are modified and differ from their remote (locked) versions?

```console
$ are_shards_modified
/home/dev/myproject (shard.lock: 3 shards)

  MODIFIED  goban (1.8.0+git.commit.b076fb4e)
    modified:  src/goban.cr
    added:     NOTES.md
    removed:   examples/basic.cr
  MODIFIED  highlight_cr (0.1.2)
    modified:  src/highlight.cr
  ok        i18n (0.2.2)

2 of 3 shards modified
```

Runs in the current directory, or in the directory given as an argument,
and searches it recursively for Crystal projects — by default up to 5
levels deep (`--deep N`; `0` checks only the directory itself). Zero
dependencies, zero network by default, read-only.

## Usage

```console
$ are_shards_modified [directory] [options]

    -r, --remote   Also check the live remotes via git ls-remote (network)
    -q, --quiet    Print only the names of modified shards
    -d, --deep N   Search N levels below the directory (default: 5, 0 = only the directory itself)
    -h, --help     Show help
    -v, --version  Print version
```

Exit codes make it scriptable (CI guards, git hooks, sanity checks):

| Code | Meaning                                                              |
| ---- | -------------------------------------------------------------------- |
| 0    | all shards match their locked remote versions                        |
| 1    | at least one shard is modified                                       |
| 2    | error: not a project, bad arguments, no git, a project that could not be checked … |

`--remote` adds one `git ls-remote` call per shard and reports when the
remote itself has moved — a newer release than the locked version, a moved
tag, or a default branch that left a commit-pinned dependency behind:

```console
  ok        goban (1.8.0+git.commit.b076fb4e)
    remote:     remote HEAD is 7f81e24, pin is b076fb4
```

## Recursive search

The directory is scanned for Crystal projects — directories holding a
`shard.lock` or a `lib/.shards.info` — down to `--deep` levels below it
(the directory itself is level 0), so `are_shards_modified ~` answers
"what did I patch anywhere under home?" in one go:

```console
$ are_shards_modified --deep 3 ~/code
/home/dev/code - 4 projects, searched up to 3 levels deep

  MODIFIED  /home/dev/code/myproject (shard.lock: 3 shards)
    MODIFIED  goban (1.8.0+git.commit.b076fb4e)
      modified:  src/goban.cr
      added:     NOTES.md
    MODIFIED  highlight_cr (0.1.2)
      modified:  src/highlight.cr
  ok        /home/dev/code/site (shard.lock: 5 shards)
  unverified /home/dev/code/legacy (shard.lock: 3 shards) - pg: no shards cache, 1 shard not installed
  error     /home/dev/code/broken - cannot parse shard.lock: did not find expected node content …

1 of 4 projects modified (1 unverified, 1 could not be checked)
```

One line per project — `MODIFIED`, `ok` or `unverified` — followed by
only the shards that need a look: the modified and the extra ones. Shards
that are merely not installed or could not be verified are summed up on the
project line instead of getting a line each (`are_shards_modified <project>`
shows them in full). A project whose `shard.lock` cannot be read is
reported as `error` and the scan goes on. With `-q` each modified shard is
printed as `<project dir>: <shard>`. A run that finds exactly one project
keeps the single-project layout shown above.

Hidden directories, symlinks and the directories package managers install
their dependencies into — `lib/`, `node_modules/`, `vendor/`, `bower_components/`,
`deps/`, `Pods/` — are not searched; they hold copies, not projects.
`--deep 0` checks only the given directory itself.

## How it works

The reference for "unmodified" is the project's `shard.lock` — the versions
that were resolved from the remotes at `shards install` time. For every
locked git dependency:

1. The locked version (tag or `+git.commit.<sha>` pin) is resolved to a
   commit in the bare repository shards keeps in its cache
   (`~/.cache/shards/<host>/<owner>/<repo>.git`).
2. The pristine tree is read from that cache with `git ls-tree` and compared
   with `lib/<name>` file by file, using git blob hashes computed locally —
   no checkouts, no network, no writes. Modified, added and removed files
   are reported, down to the permission bit.
3. Projects where `lib/<name>` is a full git clone (older shards layouts)
   are verified through `git status` and a HEAD-vs-locked-revision comparison.

The `lib -> ..` symlink that shards itself creates inside every installed
dependency is ignored; so are path dependencies (symlinks) and `.git`
directories. Directories in `lib/` that `shard.lock` knows nothing about are
reported separately, and a dirty one is flagged as modified.

## Install

With [carat](https://github.com/OrelSokolov/carat.cr):

```console
$ carat install OrelSokolov/shards_modified
$ are_shards_modified --version
```

Prebuilt binaries live on the
[releases page](https://github.com/OrelSokolov/shards_modified/releases)
(`shards_modified-<version>-<os>-<arch>.tar.gz|.zip`); drop the
`are_shards_modified` binary anywhere on your PATH.

From source (Crystal ≥ 1.9 and git required):

```console
$ git clone https://github.com/OrelSokolov/shards_modified.git && cd shards_modified
$ shards install
$ crystal build --release src/are_shards_modified.cr -o bin/are_shards_modified
```

## Limitations

- Verification needs the shards cache (`~/.cache/shards`). After wiping the
  cache, run `shards install` again — or pass `--remote`, which refetches
  missing references.
- `--remote` uses the git transport, so private repositories follow your
  usual git authentication (ssh keys, credential helpers).
- On Windows the permission-bit comparison is skipped (NTFS has no exec bit).

## Development

```console
$ shards install
$ crystal spec
```

Specs build throwaway git repositories, bare caches and projects in a temp
directory — no fixtures are committed.

## License

MIT — see [LICENSE](LICENSE).
