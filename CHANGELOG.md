# Changelog

## [Unreleased]

### Added

- `exmod codes [-Pack <dir>]` adds every block code, item code and block entity class name of a folder of mod zips to the files `exmod.json` `shippedCodes` names. A Release `pack` of such a repository runs it on what it packed, and is refused while the version packed before is not in the list.
- `exmod worlds [-Pack <dir>] [-World <name>] [-Record] [-DryRun]` loads a copy of every saved world under `EXMOD_WORLDS` on a dedicated server, counts its blocks, block entities and stacks through the live mod, and fails on an error line, a dropped block entity, an unknown code or a count that differs from the world's `<world>.counts.json`. An unknown code, or a log line by its text, named with its reason in the world's `<world>.losses.json` passes. A record's `uncounted` object, domain to reason, leaves that domain's counts out of the comparison.
- `exmod test live` runs the `tests/live` files that carry a `live` key (why the file needs a live server) on `exmod scenario`; `-All` runs every file and `-DryRun` lists the files by key, with their counts, and starts nothing.
- The asset library (`assets/ExlibAssets`) reads and edits a mod folder by its `modinfo.json` (at the folder or in its `src/`): `AssetIndex` lists every asset by kind from the folder rules and the references between them (layouts, codes, job ids, shape elements); `PositionedJson` reads the game's lenient JSON with the span of every value and sets one value by JSON pointer changing only its span; `AssetWriter` writes a file back byte-for-byte and refuses when the file changed since it was read; `SchemaCheck` checks a document against a JSON Schema draft 2020-12. Its tests are `assets/ExlibAssets.Tests`, listed in `exmod.json`.
- `exmod test -Shards <n>` (default 4 under `EXMOD_HEAVY=1`, else 1) splits each assembly of a `-Filter` or `-Affected` run into at most `n` test hosts running at once, each with its own Harmony patches: the test methods the filter selects (`dotnet vstest --ListFullyQualifiedTests`) go heaviest first to the lightest shard by the seconds recorded under `~/.cache/exmod/test-times` (a class stays whole unless it outweighs its fair share; with nothing recorded, by count), the count cut to the shares the memory budget holds. Each shard runs under `(<filter>)&(FullyQualifiedName=...)`, records `shard` in the run log, and merges into one result per assembly (`<n> tests in <k> shards`) with the slowest classes; a red, dead or empty shard fails the run.
- Test hosts for shards: the lines `<name> <ssh target> <memory GiB> <threads> [wsl=<distro>] [dotnet=<path>] [timeout=<minutes>]` of `~/.config/exmod/hosts` or `$EXMOD_TEST_HOSTS` (`none` for no host) add machines a sharded run places shards on, each by the smallest fraction of its slots in use (memory over the share, at most its threads). The run first syncs the checkout, the built test output, the exlib source, the docs and the series' dedicated-server install to the host by content, runs each shard there as `dotnet vstest` over ssh (through `wsl.exe` with `wsl=`), stops its test process when the link ends or stays silent for 90 s, and copies the results back; a shard that ends there merges as a local one with `(on <name>)`, and one whose host cannot be reached, whose link is lost, that times out or whose results do not come back fails the run by name. `exmod_harness.exmod_env` sets `EXMOD_TEST_HOSTS=none`.
- The test units of a run start longest first, by the median seconds of each label's last 5 green unfiltered runs in the whole `EXMOD_MEMORY_LOG`; units with no such run follow, largest share first.
- A run that asks for a test memory share waits while the workspace's `work/master/hold-tests` exists and the pid on its first line lives, printing `hold: waiting on <file>, pid <n>` once a minute with no timeout of its own and keeping no place among the memory waiters. A run whose `EXMOD_HOLD_PID` equals that line passes. The file of a dead pid, and one naming no pid older than 4 hours, is ignored with a line saying so.
- `exmod item` passes `--views-dump DIR` to the shapes tool, defaulting to `EX_ITEM_VIEWS` when that names an existing folder and no `--views-dump` is given, so an exlib mod item is drawn from the views exlib computed; an explicit `--views-dump` wins.
- `exmod test -Affected [-Base <ref>] [-List]` runs only the test classes a change can fail, as one `-Filter` run that leaves the census alone. From `git diff --name-only <base>...HEAD` (default base `dev`) it takes every class with tests in a changed test `.cs` file; every class whose file names, as a whole word, a type declared in another changed `.cs` file (a deleted file's types are read from the base); the classes the manifest lists under `affectedAlways`, which must each be declared in a test file; and, for a changed `.json` file or one under an `assets` folder, the classes whose file names its base name (three characters or more). A class in `$EXMOD_HEAVY_TESTS` (default `heavy-tests.txt` at the repository root) enters only through the first two. The plan prints each class with why it is in; `-List` stops there. It cannot be combined with `-Filter`, `-Parts` or `-Coverage`.
- `-Affected` sees more than the repository's own files. The manifest's `affectedSetups` (`{ class, files, recordings }`, folders relative to the repository root) makes a changed setup file select the rows of its setup (and of the setup files that name it as `setups/<id>"`) and a changed recording the rows of its setup, as `DisplayName~row: <id>\)`, `row: <id>/` and `row: <id>@` terms, whatever the class's heaviness and unless the class is selected whole. The manifest's `affectedMembers` (type names) makes a changed source file that declares one select the test files that name the type and a member whose lines the diff touched, and the source files naming such a member as though they had changed, falling back to the type when a changed line sits in no member. A manifest that `depends` on exlib reads the exlib checkout (`$ExlibRoot`, else `exlib` beside the nearest `Directory.Build.props` that sets it): the types of its changed `src/` `.cs` files, diffed from the merge-base of its HEAD with `int` (`dev` when `int` holds the HEAD; `-ExlibBase <ref>` names another), select like local ones, and the plan prints the checkout and base it read.
- A `-Filter` run takes a memory share sized from what such a run used: the largest `peakGb` in `EXMOD_MEMORY_LOG` for the same assembly and filter text, rounded up, plus 1 GiB; with none, the heap limit it starts under plus 1 GiB, and 2 GiB for an assembly with no `testMemory` entry (it was 4). A rerun after an `OutOfMemoryException` takes its larger limit plus 1 GiB. The `took` line ends `(share: <source>)` saying which. Unfiltered runs and partitions keep their configured share.
- A `-Filter` run under `filterStartGb` starts under `ceil(peak) + 1` of the largest recorded peak of its filter, at least `filterStartGb` and at most `filterHeapGb`, rows whose peak reached their own `limitGb` less 0.5 left out; with no peak, under `filterStartGb` plus `ceil(tests the filter matches / filterTestsPerGb)` (new `testMemory` key, default 100) counted in the newest recorded test names, at most `filterHeapGb`. The rerun under `filterHeapGb` after an `OutOfMemoryException` stays while the start is below it.
- The `testMemory` entry takes `rowHeapGb` (whole GiB): a `-Filter` that is one `DisplayName~row: <setup>\)` term, which selects the one row of a setup theory whose display name ends `(row: <setup>)`, runs under that limit (share that plus 1 GiB) whatever `EXMOD_HEAVY` says, and reruns once under `filterHeapGb` after an `OutOfMemoryException` when that is higher. Any other filter keeps the filter limits.
- `exmod results [<commit prefix>|last]` prints the newest run recorded in `EXMOD_RUN_LOG` at this repository root (or that commit's newest run): run id, trigger, commit, dirty and time, one line per host (label, part, exit, tests, failed, seconds, `stopped`), then the failing test names. It exits 0 when every host is green, 1 when any is red or stopped, 2 when no run matches, and skips log lines that are not records.
- Stop on red: when `EXMOD_RUN_TRIGGER` starts with `landing:` or `-StopOnRed` is given, the first partition host that exits non-zero ends the process trees of the hosts still running, starts none that are queued and releases any that wait for a memory share (`Lock-ExmodMemory` takes an `-Abort` block). Each of those writes a run record with `stopped: true` and `exit: null`, prints as `stopped`, and the run exits non-zero; the zero-test and census gates ignore them, and `-Parts red` selects them. `EXMOD_STOP_ON_RED=0` turns it off. Only partitioned assemblies trigger or are stopped, and hosts are stopped only where `EXMOD_PROC_DIR` (default `/proc`) exists.
- `exmod test -Parts <names>|red` runs only the named partitions of the partitioned assemblies, so a fix re-runs the red parts. `red` takes the parts of the last run at this repository root in `EXMOD_RUN_LOG` that exited non-zero or were stopped, and exits 2 with a message when there are none. An unknown name is an error naming the valid parts, `-Parts` with `-Filter` is an error, and a `-Parts` run neither reads nor writes the census.
- After each test host ends (a `-Coverage` run writes none), `exmod test` appends one JSON line to `EXMOD_RUN_LOG` (default `~/.cache/exmod/test-runs.jsonl`): `run` (`EXMOD_RUN_ID`, else one id per exmod process), `trigger` (`EXMOD_RUN_TRIGGER`, else `direct`), `root`, `commit`, `dirty`, `label`, `part`, `filter`, `filtered`, `exit`, `seconds`, `time`, `tests`, `passed`, `failed`, `skipped`, `failures` (at most 50, then `truncated: true`) and `classes` (seconds of the 40 largest test classes, read from a trx file the host writes beside its blame results and exmod deletes). A failure to write or read it changes nothing about the run.
- `exmod test -Coverage` writes the cobertura report to `.exmod/out/coverage.xml` under the repo root instead of `coverage.xml` at its root.
- A test assembly may declare `partitions` in the repo's `exmod.json` (`{ "<assembly>": { "parts": [{ "name", "filter", "heapGb" }, ..., { "name" }] } }`): the test command without `-Filter` runs it as one `dotnet test` process per part, the last part being the complement of the others' filters (terms `Property~value` or `Property=value`, `|`-joined), and sums their counts, failures and logs so the census, zero and drop rules see one assembly. Each part's log is `<series>-<assembly>-<part>.log`. With `-Filter`, or no declaration, the assembly runs whole. `memoryGb` is no longer read.
- Every test host takes a share of the machine's memory budget (MemTotal less 10 GiB, or `EXMOD_MEMORY_GB`) before it starts, without a process table as the budget's `<i>.lock` files in `EXMOD_MEMORY_DIR`, and releases it when the host ends; units ask in the order of the entry above, manifest order breaking ties, and the `memory:` lines say what was taken, waited for and released. The manifest's `testMemory` (`{ "<assembly>": { "heapGb": n, "filterHeapGb": m } }`, whole GiB) sets the host's `DOTNET_GCHeapHardLimit` and its share (that plus 1 GiB); a part's own `heapGb` overrides the assembly's; a `-Filter` run of an assembly with `filterHeapGb` runs under that limit and under `heapGb` with `EXMOD_HEAVY=1`, and says so on its result line when it fails with `OutOfMemoryException`; an assembly with no entry takes 4 GiB under no limit. `-Coverage` takes the whole budget. Without a process table a waiter with `EXMOD_MEMORY_PRIORITY=1` is granted before the others, and one that cannot get the turn or a priority file prints `memory: <label> waits for the turn` (or `a priority file`).
- The `testMemory` entry takes `filterStartGb` (whole GiB): a `-Filter` run starts under it (share that plus 1 GiB) and, when its output shows `OutOfMemoryException`, reruns once under `filterHeapGb` after a `memory:` line naming the retry; with `EXMOD_HEAVY=1` the rerun takes instead the `heapGb` of the parts the filter can reach, or the assembly's when that cannot be shown. On Linux a test host's process tree is sampled every `EXMOD_MEMORY_SAMPLE_MS` (default 3000) ms: the `released` line ends with `, peak <p> GiB`, and one JSON line per host run (label, filtered, filter, shareGb, limitGb, peakGb, seconds, exit, time) is appended to `EXMOD_MEMORY_LOG` (default `~/.cache/exmod/memory-peaks.jsonl`).
- On Linux a memory share is granted on real use with no queue held: a waiter holds no lock while it waits, and each second takes `turn.lock` for one decision only. `charge` is the p95 of the label's last 50 peaks in `EXMOD_MEMORY_LOG` (its last 8 MiB) plus 1 GiB (5 or more rows; at least 1, at most the budget, so it may exceed the share), else the share. A run not granted at its first decision leaves `waiting-<id>.json` until it is granted or gives up, and runs that ask later count it as ahead of them. A run is granted when no test host is running and nobody is ahead, or when `MemAvailable` less `EXMOD_MEMORY_FLOOR_GB` (default 10) holds its own charge and the running hosts' charges plus its own fit its budget, so a run that fits is granted past a larger waiter that does not; once a waiter ahead has asked more than `EXMOD_MEMORY_STARVE_S` seconds ago (default 1200) no run passes it. The wait line says when the budget refuses and lists the waiters ahead. `EXMOD_MEMORY_PRIORITY` is accepted and ignored here; `EXMOD_MEMORY_SMALL_GB` and `EXMOD_MEMORY_BIG_WAIT_S` are gone. Bookings and waiting files of dead owners are deleted. Without a process table the booking files, turn and priority files decide as before.
- `exmod smoke` takes a share of the memory budget of the manifest's `serverMemoryGb` (default 4) before it boots its server, and `exmod scenario` one share of the shard count times that figure, both held until the run ends; `scenario -Keep` takes none. Each prints `server peak RSS <n> MB (estimate <k> GiB)` before it stops a server.
- A build lock that a parent process already holds counts as held: `Invoke-WithFlock` finds the lock file's inode in `/proc/locks` and, when this process or an ancestor holds a FLOCK lock on it, runs without a take and prints `build lock: taken <path> by parent <pid> at <time>`, so `flock -o LOCK env EXMOD_BUILD_LOCK=LOCK exmod build` no longer waits on its own parent. Without `/proc/locks` the lock is taken as before.
- `EXMOD_BUILD_LOCK=<file>` makes exmod take that flock itself, for `EXMOD_BUILD_LOCK_WAIT` seconds (default 3000), instead of the caller wrapping the command in `flock`: `build`, `verify` and every command but `check`, `test`, `smoke`, `scenario`, `render`, `server`, `client` and `debug-adapter` hold it for their whole run, and `check` and `test` hold it to build (format, build and verify, then the test build; `test -Coverage` for its whole step), and `smoke` and `scenario` hold it to stage (below). The take and release print `build lock:` lines with the wait and hold times, `test` runs its lanes under the checkout's `.exmod/test-phase.lock` between `test phase:` lines, and `provision` takes the lock around installing a dotnet and extracting a game, the game into a sibling folder renamed into place. Unset, nothing is locked.
- `exmod smoke` and `exmod scenario` hold the build lock only while they build, find the install and copy the mods into their scratch servers, and boot with it free, each server on the first free port from 42499 (smoke) or from `-Port` (scenario, default 42498, skipping 42499) upward: a port is taken when its reservation file under `$EXMOD_PORTS_DIR` (default `~/.cache/exmod/ports`) locks and a TCP and a UDP bind of it succeed, and the run fails with `no free port among the 64 from <P>` when none does. Both print the port and the clock (`smoke server on port`, `Server is up at`, `Smoke passed at`, `shard <n> on port`, `shard <n> up at`, `scenario done at`), a server that exits on a port taken since the probe says `port <P> is in use now`, and `.game/.scenario-last` is built beside itself and swapped in whole under `.game/.scenario-lock`, so two scenario runs of one checkout no longer interleave it.
- `exmod test -NoBuild` skips the build and runs the lanes against what is already built; a lane whose Debug test assembly for its framework is missing fails with a `Not built` line. The census, count-drop, discovery and golden-wave checks after the build are unchanged.
- `exmod scenario` boots a dedicated server with the built mods and the checkout's live mod (exmod.json's
  `live` key), copies tests/live into its Scenarios folder, runs the named scenarios (every one when none is
  named), prints the run's lines (every step line under `-Verbose`) and stops the server. It exits 1 when the count line is missing or reports no
  case, a case fails or errors, or an [Error] or [Fatal] line falls outside a case. `exmod smoke` and it share
  the scratch-server steps.
- `exmod scenario` takes `-Shards <n>` (n servers on the ports from `-Port` upward, smoke's 42499 skipped, the names dealt out over them, one count line over all), `-Mods <dir>[,...]` (extra mod folders staged beside the live mod) and `-KeepData` (each scratch data path kept and printed).
- `exmod scenario -Keep` leaves the plots standing and the server up: it prints the port, the data path and how to join, relays the terminal's lines to the server console until Ctrl+C or a closed stdin, then stops it, with the exit code a run without `-Keep` gives; the count line prints before the hold, and a joining player is an admin. Run from a repository without a `live` key (exmods), it builds the live mod and the exlib mod from exlib's source (`ExlibRoot`, else the workspace's exlib) and copies each mod's tests/live into Scenarios/<modid>; a bare stem belongs to the first mod of exmod.json.
- `exmod shapes-build`'s help names `scene` among the commands that build the tool themselves.
- `exmod render`, `schematic`, `block` and `item` run the built shapes tool and build it only when
  its output is missing or older than its inputs. `exmod shapes-build` builds it on its own and
  publishes the output to a new folder under `.exmod/shapes/`, switching the `current` symlink to it
  by rename, keeping the previous publish and deleting older ones past 10 minutes. With
  `EXMOD_SHAPES_NO_BUILD` set those commands run `current` with no lock and refuse when nothing is
  published, so renders are not held up by a build or suite.
- A partition part may take `paths` instead of `filter`: folders of the test project, relative to its folder, which become one `FullyQualifiedName~.<Class>.` and one `FullyQualifiedName~.<Class>+` term per top-level class declared there; a part takes a filter or paths, never both. `exmod test -List` without `-Affected` lists the partitions of every partitioned assembly; `-Base` alone throws `-Base needs -Affected.`, where `-Base` and `-List` both needed `-Affected` before.
- Every test host keeps its per-test seconds in `$EXMOD_TIMES_DIR` (default `~/.cache/exmod/test-times`), one folder per run id holding a `<series>-<project>[-<part>].tsv` per host and a `run.json` (root, commit, branch, `filtered`, trigger, time); the newest 60 filtered run folders and, apart from them, the newest 60 unfiltered ones are kept. A run's log row names its folder in the `times` key. A run prints `Slowest classes:` after its results: the 25 classes with the most seconds, summed across parts, each with the parts it ran in.

### Fixed

- `exmod format` and `exmod new` stop with an error when `dotnet format` fails, reads no `.editorconfig`, formats no file or changes nothing while a lone `{` line stands, instead of passing over unformatted files.
- A filtered `exmod test` run whose matched tests are all skipped prints the host's `Skipped!` summary instead of stopping with `does not contain a method named 'Trim'`.
- `exmod shapes`, `render` and the other shape-tool commands no longer fail with "Unrecognized command" on the first run after the tool went stale: the rebuild's output went onto the pipeline with the dll path.
- `exmod format` hands CSharpier the C# files only, so a repository whose source root is its own root (exshapes) no longer has Directory.Build.props and the .csproj files rewritten on every run.
- A filtered `exmod test` run with no summary line passes as `no test matched the filter` only when dotnet printed its no-match line; an assembly xunit skipped in discovery (`Skipping: ... could not find dependent assembly`) or reported as `No test is available in` fails the run, naming the skip reason.
- A variant group that names a worldproperties file and lists `states` of its own expands to its listed states and then the file's, as the game does; the listed states alone were used before (`ingot-iron` was not a variant of the vanilla ingot).
- A variant group with a `states` list and no `code` drops the listed states with a warning, as the game does; it no longer takes the worldproperties file's code for them.

### Changed

- `exmod pack` builds for game version 1.22 only and zips one archive per mod; the 1.21 and 1.20 targets are gone.
- The heavy test list is read from `heavy-tests.txt` at the root of the repository under test, beside `exmod.json`, instead of a file in a claude-tools checkout; `EXMOD_HEAVY_TESTS` still names another file, and a missing file is an empty list.
- `exmod render`, `schematic`, `scene`, `block`, `item`, `item-views`, `shapetool` and `shapes-build` run the shape tool from the exshapes checkout: `EXSHAPES_HOME`, else the nearest ancestor of the tools checkout holding `exshapes/ExlibShapes`; with neither they refuse with `clone exshapes beside extools or set EXSHAPES_HOME`. The published copy is `exshapes/.exmod/shapes/current`. The tool's sources left this repository with `shapes/`.
- `exmod test` and `exmod build -Tests` build a series' test projects in one parallel MSBuild call (a project file under `.exmod/`) instead of one `dotnet build` per project, so the mod projects they share build once; a failed call is followed by a build of each project alone to name the ones that failed.
- `exmod test` runs each suite with `dotnet test --blame`, its results in `.exmod/test-results/`, so an aborted
  test host names the tests it was running, and keeps every run's full output in `.exmod/test-logs/`; a failed
  run, or one below the census, prints that log's path.

## [0.3.5] - 2026-10-05

### Added

- `exmod test` keeps a census of each test assembly's last green count per series in
  `.exmod/census/<branch>.json`, in the lanes and under `-Coverage`. An unfiltered run fails on an
  assembly that discovers no tests or counts fewer than the census holds, naming the assembly and
  both counts; `-AcceptDrop` records the lower count, and `exmod check -AcceptDrop` passes it to the
  test step. A `-Filter` run neither reads nor writes the census.
- `exmod test` with `EXLIB_WRITE_GOLDENS` set runs the current series' lanes first and the older
  series' lanes once they have finished, since an older series' golden write compares against the
  shared goldens the current series' write rewrites. Any other run starts every lane at once.
- `exmod test -Coverage` runs a side gate after the coverage floors: every block guarded by a
  client-side test (`Side == EnumAppSide.Client`, `Side != EnumAppSide.Server`, `IsClient`,
  `is ICoreClientAPI`, `is not ICoreServerAPI`, the code after a server-side early return, and the
  else of a server-side test) in the gated assemblies needs a covered line in `.exmod/out/coverage.xml` or an
  entry in `side-gate-allowlist.json` beside the floors file, naming its file, member and reason. A
  client body that is only `return;`, `break;` or `continue;` is skipped; one returning a value
  counts. It prints `side gates: N client blocks, C covered, A allowed` and fails naming each
  uncovered block's file and member, an entry with no reason, an entry that allows nothing, a gated
  source outside `obj/` missing from disk, and a run that finds no client block.
- `exmod provision vsdbg [-Linux] [-DryRun]` installs vsdbg with Microsoft's GetVsDbg script into
  the user store's `vsdbg/`: in WSL with interop the Windows one, into `%LOCALAPPDATA%\exmod\vsdbg`
  through Windows' `pwsh.exe`, else `powershell.exe`; on Linux the Linux one. It is skipped when
  the debugger is there, and on Windows and macOS it prints one line and installs nothing.
- `exmod debug-adapter`, left out of the command list, is the debug adapter the generated launch
  configurations' `linux` block starts through `pipeTransport`. In WSL with interop it runs Windows'
  vsdbg and rewrites the launch request for the Windows client in Windows' store, other absolute
  Linux paths becoming their `\\wsl.localhost` form, and registers the GPU preference and seeds
  the client settings as `exmod client` does; elsewhere on Linux it runs the store's Linux vsdbg
  and rewrites nothing. It writes only the debug protocol to stdout.

### Fixed

- A build that provisions the game publicises `IPlayer`: the API patcher ran from the building
  project's folder, where `dotnet run` ran that project instead and left the install unpatched. A
  patcher failure now fails provisioning before the install is stamped, so the next run retries.
- `exmod smoke` fails when `/exmod verify` prints no summary line, which it passed as a clean
  verify while no loaded check had run.
- `exmod test` names a failing theory row whose display name holds spaces; the failure list missed
  it.
- `scripts/exmod.ps1` run by Windows pwsh from a checkout on a `\\wsl.localhost\` or `\\wsl$\`
  share clones `.extools` into the checkout; it passed git a provider-qualified path, which failed
  and left a `Microsoft.PowerShell.Core` folder in the current directory. `exmod` run with its
  current directory on such a share finds the repository there.
- `exmod test` no longer reads a test's own output line such as `Failed to load asset [game:x]` as
  a failure, nor ends the search for the previous failure's message there.

### Changed

- `exmod check` runs `exmod smoke` after the tests, so the loaded checks `/exmod verify` runs in a
  booted server are part of the gate. Smoke runs on the current series (1.22) for `check` and
  `check latest`, once on 1.22 for `check all`, and is skipped for `check 1.21` or `check 1.20`; the
  summary lists it as its own step.
- The published old mods are read from a repository whose root holds each mod's folder
  (`<root>/<mod>/assets`, the exmods-legacy layout) instead of a `legacy/` subtree: blocktypes,
  asset roots and `domain:` textures resolve there, and a block in such a folder settles a code
  both sides declare toward the old side.
- The client and its data live in the user store on every OS: `%LOCALAPPDATA%\exmod` on Windows,
  `~/Library/Application Support/exmod` on macOS, `~/.local/share/exmod` on Linux (XDG_DATA_HOME
  is not read). `exmod client` looks for the client in the store's `game/<series>` before any
  `.game`, and runs it with data in `data/default` and logs in
  `data/default/Logs/<repository folder>`, which `exmod logs client` reads;
  `provision game -Kind client` installs there by default. In WSL with interop,
  `provision game -Kind client` without `-Dest` installs the Windows client into Windows' store
  through Windows' `pwsh.exe`; `-Linux` keeps the Linux store. `provision game -DryRun` prints
  the folder it would install into and, from WSL, the Windows command, and installs nothing.
- An `exmod.workspace.json` above a repository marks a workspace: a `.game` or `.dotnet` is
  provisioned at its root. Installs and `.game/.cache` are
  found in the nearest folder from the repository upward that holds them, so sibling repositories
  share them without symlinks; extools' own build and the vanilla blocktypes `exlib-shapes` indexes
  for each root are found the same way. `.dotnet` is the repository's, else the workspace root's, and counts
  only when it holds the dotnet muxer.
- `VINTAGE_STORY`, `VINTAGE_STORY_121` and `VINTAGE_STORY_120` name the install extools uses for
  their series before any lookup, as the builds already did: `client`, `verify`, `smoke`, `pack`,
  `bundle` and the shape renders take it first.
- WSL in both directions. On Windows, a checkout under `\\wsl.localhost\<distro>\` or
  `\\wsl$\<distro>\` runs every command but `client`, `logs`, `help`, the machine commands,
  `provision game -Kind client` and `provision vsdbg` inside that distro through `wsl.exe --exec`,
  so no shell reads the arguments, and `client` stages there and runs the Windows client from the
  store on the staged folder's share path. In WSL with interop, `client` runs the Windows client
  from Windows' store on Windows' .NET, `-Provision` installs it through Windows' `pwsh.exe`, and
  `logs client` reads Windows' store; `-Linux` keeps the Linux client. `client -DryRun` prints the
  program, arguments and environment it would launch with, and provisions nothing. On Windows,
  `client` for a checkout on a WSL share runs on Windows' own .NET and stops naming the runtime
  when it is missing.
- The Windows client runs on the high-performance GPU. On Windows and from WSL, `client` starts the
  install's `Vintagestory.exe` instead of `dotnet Vintagestory.dll` and registers `GpuPreference=2;`
  for that exe under `HKCU\Software\Microsoft\DirectX\UserGpuPreferences`, as does
  `provision game -Kind client` on Windows: written when the exe has no value there, appended to a
  string value without a `GpuPreference=` entry, and never changing a value that has one or is not a
  string. Without a preference, Windows renders the game on the GPU driving the display.
  `client -DryRun` prints what it finds and would do as a `gpu:` line.
- Generated launch configurations run the client from the user store on every OS (the
  `Vintagestory.exe` apphost on Windows) with `--dataPath` in the store's `data/default` and
  `--logPath` in its `Logs/<workspace folder name>`; the `linux` block debugs through
  `scripts/exmod.sh debug-adapter`, and each launch-prep runs `provision vsdbg` between
  provisioning the client and staging. The provision tasks run
  `provision game -Version <series> -Kind client` without `-Dest` on every OS, naming the bare
  series as `client -Provision` does. No configuration sets `DOTNET_ROOT` and no task provisions
  `.dotnet`: every series runs on the machine's .NET, and a legacy series' launch-prep is
  `provision-game`, `provision-vsdbg`, then `stage-mods`. Both files end in a newline.
- `provision game -Dest` takes a path as given only when it is fully qualified, and joins any other
  path onto the repository root.
- `scripts/exmod.sh` looks for pwsh in the repository's `.dotnet/tools`, then in the workspace
  root's, and installs it into the workspace root's when an `exmod.workspace.json` is above the
  repository.

## [0.3.4] - 2026-09-15

### Added

- `render` and `block` take `--selective PATTERN,...`, the same `selectiveElements` syntax a
  shape entry's own list carries, so the wiki can draw a subset of a shape's elements. On `block`
  it narrows the shape entry's own list further, an element needing both to draw.
- `exmod release` checks the tools repository itself: the version is the manifest's `tools` value,
  the changelog the repo's own, and the archives check gives way to the packages the workflow ships.

### Fixed

- The verify build lock file is ignored by git, so a checkout that has run `exmod verify` still
  reads clean.

- An itemtype's `selectiveElements` is applied once when its picture is composed; a second pass
  over the wrapped tree emptied every item picture with a list.
- A shape element that shares its name with a sibling (the vanilla steam engine's 24-tooth gear,
  whose second bank of twelve teeth are all named `Tooth13`) gets a numbered `#2`, `#3`, ... on its
  own address, so the renderer's per-element maps no longer collapse every one of them onto the
  last sibling's own transform and draw the rest nowhere.
- `exmod verify` builds ExlibVerify (and its ExlibAssets dependency) once, up front, under a lock,
  instead of once per mod: two mods verifying at the same time - two lanes, any two `exmod verify`
  processes on the same checkout - no longer race MSBuild's incremental state for that shared obj
  directory (`CS0006`, or a missing `libhostpolicy.so` for a self-contained apphost caught
  mid-write).

## [0.3.3] - 2026-09-14

A client built for another platform no longer passes for this one: the launcher looks for the
native library only this platform's package carries (`Lib/e_sqlite3.dll`, `libe_sqlite3.dylib`,
`libe_sqlite3.so`) on Windows as on Linux and macOS, and a client request into a slot holding a
foreign client goes to `<slot>-client` the way a server request already did. The generated launch
configurations give each platform its own client slot, `.game/<series>-linux` and `-macos` in the
checkout and `%LOCALAPPDATA%\exmod\game\<series>` on Windows, where a client on a network share
(a checkout under `\\wsl.localhost`) cannot load its native libraries, so a checkout shared
between Windows and WSL keeps both clients and F5 works from either side. The Windows client's data lives beside it under
`%LOCALAPPDATA%\exmod\data\<repo>`, since SQLite cannot lock a save file over a share. On Linux the client runs on X11: GLFW's Wayland backend cannot place the cursor, which
mouse look needs, so the launcher and the launch configuration hand GLFW a display name no
compositor answers to and it falls back to XWayland. `exmod client -Software` runs the game on
Mesa's software rasterizer for a GPU driver that hangs it.
On Windows the client installer runs into a local temporary folder as a per-user install, which
needs no elevation and works for a checkout on a network share (WSL seen from Windows), and the
tree is copied into the slot; the generated tasks run pwsh with `-ExecutionPolicy Bypass`, so a
script on a share no longer asks before every step.
`stage` and `client` build the mods every time (an incremental build, seconds when nothing
changed) instead of only when nothing was built yet, so F5 never runs a mod older than its source.
A project last built on another platform (a checkout shared between Windows and WSL) is built from
clean, because MSBuild's incremental clean, fed the other platform's file list, deleted the copied
modinfo.json and modicon.png and `stage` then found no mod to stage. A workspace sibling the
other platform built is left to it: the build takes the release the floor names instead of
building the sibling across the share.

`exlib-verify` now catches the client's own "Missing mapping for texture code" defect headlessly: a
new check reads every shape a blocktype's or itemtype's `shape`/`shapeByType` (alternates included)
names, and reports a face's `#code` that neither the shape's own `textures` nor the definition's
`textures`/`texturesByType` for that variant covers - the `all`/`sides`/`horizontals`/`verticals`
shorthands honoured the same way `exlib-shapes` reads them. A block finding is an error and an item
finding is informational - the client logs this for an item exactly as for a block, but vanilla
itself ships this defect (its own metalbit mapping only `#ore` against `game:item/nugget`'s
`#granite`), so an item finding stays a note rather than failing a mod's run for a defect the mod
inherited from the game.

`sides` now covers exactly the six cardinal/up/down face names, matching
`TextureAtlasManager.ResolveTextureDict`, instead of standing in for any code at all; `westeast`
and `northsouth` are honoured beside it, and a face carrying `"enabled": false` is no longer
checked, since the client never tesselates one. A code-first mod's own `tests/goldens/<domain>`
tree is read the same way its shipped assets would be, so `exlib-verify` (and `exmod verify`) now
covers a domain whose blocktypes/itemtypes exist only there.

`exlib-verify` resolves a recipe ingredient the way the game's loader does: a variant group loaded
from properties is left to the game whatever sits beside it, and `allowedVariants` and
`skipVariants` match as wildcards, so a vanilla item such as `game:leather-normal-plain` no longer
reads as unresolved. ExlibVerify also reports a texture code a shape names that no map covers, an
error on a blocktype (the client logs it) and an information line on an itemtype (the client is
silent there); the ByType resolver it shares with the shapes tool lives in ExlibAssets.

A blocktype's `selectiveElements` are honoured the way the game reads them, segment by segment
down an element's path with a parent kept for the children a pattern names, and a machine raised
by right-click is drawn at its last stage, every stage's `addElements` united with the placed
block's own list, so a charge filling or a later course never counts against a footprint or shows
in a picture the game would not draw.

## [0.3.2] - 2026-09-14

`exlib-shapes item FILE --out DIR [--variant CODE]` renders an itemtype variant: the isometric view
of its own shape, painted with the itemtype's texture map, and its flat inventory texture enlarged
four times on the renders' own paper. `exmod item` runs it.

A picture shows the front of a machine whatever the files say about facing. A structure or
megablock is turned so its starter block stands on the camera-facing edge of the footprint it
reserves - the player works from that side - and every block of it turns with the structure, so the
blast furnace's door and the cowper stove's intake face the reader instead of a blank wall. A block
family with no facing variant to choose between is turned by its own art instead, toward whichever
quarter turn brings the most of its detail to the camera, and `block` takes `--angle` to override
either. Both manifests name the turn and the side the front then looks toward.

A block's views leave out a part its own shape animates away from where the rest pose parks it - the
puddling door's rabble and paddle, the chimney cap's control rod - and `--full` keeps them; the
manifest says which was used and what it left out. Static art keeps its place however far past the
block's own cells it reaches.

A blocktype's texture entries resolve the way the game resolves them: `overlays` are composited over
the base, `baseByType` is read through the ByType rule, and the `all`, `sides`, `horizontals` and
`verticals` shorthands stand in for the faces a shape names one by one, which is what left the
slab-lined furnace cores painted magenta. A face no texture is assigned to is named in the manifest
under `unpaintedFaces`, apart from the `missingTextures` whose value names a file that is not there;
and a hollow model reads as hollow - back faces are drawn, and an opening a view looks straight
through is closed behind with a neutral interior shade instead of showing the paper.

Plan and footprint SVGs are as wide as their own caption, which used to be clipped at both ends on
every megablock page; every drawn cell carries its legend number in ink the fill's own luminance
chooses; an optional cell is outlined and hatched rather than left off the picture the legend
promises it on; the legend's rows are numbered for display in the manifest beside the mod's own
number; and the edges are labelled for the machine - `front` under the near edge, `back` over the
far one - instead of the compass letters `x` and `z`. The isometric composite's layer scale reads on
the corner column nearest the camera, each tick carried across the picture as a faint guide, so a
layer can be counted where a reader is actually looking.
Raster labels are set in a Latin subset of Noto Sans carried inside the tool, so a picture is the same
on every machine whatever fonts it has.

`exlib-shapes block FILE --out DIR [--variant CODE]` renders one blocktype variant the way the game
draws it - its own shape under the turn its `shape`/`shapeByType` entry carries for that variant,
painted with the blocktype's texture map - one PNG per view, the plan of the footprint it reserves,
and a manifest naming the variant, the textures it could not find and its warnings. `exmod block`
runs it.

`shape.rotateYByType` (and the X/Z forms) are read through the game's own ByType rule, which is
where the old mods keep a boiler's or an engine's spin, and a variant group naming only a
worldproperties file reads it from the domain the reference names - `game` when it names none,
which is where `abstract/horizontalorientation` actually lives.

A megablock's schematic now stands its declared footprint in the frame its model is drawn in: the
cells turn onto the body rather than away from it at every facing, a megablock that also declares a
`multiblockStructure` included, its own body is drawn over a thin outline of the cells it reserves
instead of under grey boxes, and a structure's filler cells keep theirs. Every plan SVG carries the
layer it draws as a caption, the manifest lists each plan with its layer under `plans`, and the
isometric composite carries a vertical scale, one tick per layer.

`schematic` and `block` draw an oriented family at its presentation facing. A machine is placed
facing away from the player, so its front - the boiler's firebox, the engine's cylinder end, the
furnace's door - is the side opposite the variant's facing, and the drawing takes the facing that
turns that front toward the isometric camera, which stands to the south-east. `--variant` and
`--angle` still override the choice, the plans keep north up, and both manifests name the side the
front looks toward under `front`.

A first run of a generated repository's launcher no longer prints git's
`refs/tags/v0.3.1 ... is not a commit!`: the clone of the pinned tools takes the default branch
with nothing checked out, and the annotated tag is fetched and checked out after it, the way an
already-cloned `.extools/` moves between pins. The generated README says plain `setup` provisions
the dedicated server only and names what fetches the client the launch configurations point at,
`.game/<series>/Vintagestory.dll`.

The generated `.vscode/tasks.json` runs the launcher itself, `scripts/exmod.sh` through bash and
`scripts/exmod.ps1` through pwsh on Windows, so a task no longer needs pwsh on PATH; the current
series' launch configuration runs the game on the system .NET, and only the legacy series carry
`DOTNET_ROOT` and provision their own. `stage` keeps the build's console lines out of the list of
staged mods it returns, which used to surface as `modinfo.json has no modid to stage under`. A data
folder the game has never written is seeded windowed with vsync off, so a debug session keeps the
editor in reach.

## [0.3.1] - 2026-09-14

A fresh clone works: `setup` used to run the API patcher from inside the tools checkout, where
this repository's own build props demand a game install the consumer's `.extools/` never has,
so the patch failed and every test that mocks a player failed with it; the patcher now runs
from a scratch copy, and a failure is a warning that names the cause. `exmod test` prints each
failing test's name and first message line under its project's FAIL line. `exmod starter` and
`exmod new` write `.vscode/tasks.json` and `.vscode/launch.json` (the stage, pack, test and
launch-prep tasks and one launch configuration per game series, like the family repositories
carry), and the generated README opens with what a new modder needs before the first `setup`.

## [0.3.0] - 2026-09-14

`exmod scaffold` (alias `g`) puts a compiling, tested block, item, recipe, megablock, multiblock,
node, blockbehavior, entitybehavior, config, migration or command into an existing mod, from the
`dotnet new` templates exlib ships as `ExpandedLib.Templates`; the lang keys the generated code
reads are merged into the mod's `en.json`. `exmod starter` now reads its sample list from exlib's
own manifest, in manifest order, and generates every mod in the family layout
(`mods/<id>/{src,assets,tests}`), the same shape a real mod or `exmod new` scaffold uses - the
README's mods paragraph is a table read from each sample's own `modinfo.json`, and a cross-sample
`ProjectReference` (e.g. a mill depending on a grain catalogue) is rewritten generically instead of
by name.

A second .NET tool, `exlib-shapes` (`ExpandedLib.Shapes`, packed alongside `ExpandedLib.Verify`):
renders a shape file to textured views and animation frames, and a multiblock or megablock
blocktype file to a build schematic (a plan-grid SVG per Y layer, an isometric textured composite,
a manifest). Every reference render matches within a small pixel tolerance, except the `iso`
view, where a few hundred pixels on exactly-touching faces flip a strict z-test on a float
rounding difference (documented on `RendererTests.Matches_the_reference_render`). `exmod render`
and `exmod schematic` run it through `dotnet run --project` the way `exmod verify` runs
`exlib-verify`; `--out` needs the `=` form there (`--out=DIR`), since PowerShell's own parameter
binder treats a bare `--out` as an ambiguous prefix of its common `-OutVariable`/`-OutBuffer`
parameters. A shared `assets/ExlibAssets` library (the lenient asset store, the block/item
catalogue, the game install resolver, the mod source) now backs both tools; `verify/ExlibVerify`
carries no copies of its own.

## [0.2.4] - 2026-09-07

The coverage gate finds the floors file where the manifest names it, else at `tests/` or
`infra/test/`, and runs no gate in a repository that has none, instead of failing the test command.

## [0.2.3] - 2026-09-07

The manifest names the coverage floors file (`coverageFloors`, default `infra/test/coverage-floors.json`),
and `format`, `check` and `clean` cover the parents of its `tests` entries, so a repository whose
tests are not under a mod folder is formatted whole. A manifest tests entry runs across every
declared series. A generated tests workflow provisions the dependency mods before the tests; a
generated starter is formatted with the same two passes as `exmod format` and follows exlib's
current samples and layout.

## [0.2.2] - 2026-09-07

A generated tests workflow provisions the dependency mods before the tests, so the harness guards
that read exlib's shipped assets pass in a standalone clone. The starter transform follows exlib's
samples, which now declare `AssetDomain` instead of hand-rolling the asset glob.

## [0.2.1] - 2026-09-07

`format`, `check` and `clean` no longer fail in a repository whose manifest names no samples
(the starter, the family). A generated starter is formatted with the pinned CSharpier before its
first commit.

## [0.2.0] - 2026-09-07

Two commands for a new repository. `exmod starter <dest>` generates the standalone starter
repository from exlib's HelloModule and HelloExpanded samples: the four csproj files and each
modinfo are transformed from the samples' own text (package mode, versions pinned to the exlib
checkout), and the command writes the solution, the launchers, the manifest, the packages props,
CI pinned to a game patch, the dotfiles, an MIT licence template and a README. A re-run
regenerates what it owns and carries forward every mod added since. `exmod new <modid>` scaffolds
an empty mod, or with `--module` an exlib module, into the current repository and registers it in
the manifest and the solution.

## [0.1.2] - 2026-09-07

Output of a build or an archive extraction run inside a helper that returns paths no longer joins
the returned list; the smoke lane on a fresh checkout failed on an empty path where a build had
printed a line. The coverage gate reads the floors file by an explicit path under the repository
root instead of the working directory.

## [0.1.1] - 2026-09-07

A checkout of this repository ends MSBuild's search for Directory.Build.props and .targets, so a
consumer's `.extools/` clone no longer takes that repository's build logic: under exlib, the
publicizer's build inherited the auto-provisioning target and re-entered the provision lock, and
every CI provision hung. The lock wait is bounded at twenty minutes and fails with the cause. The
provisioning web calls time out and retry, and the shared `.game` and `.dotnet` installs are no
longer tracked.

## [0.1.0] - 2026-09-07

The tooling of the Expanded family monorepo in its own repository: the `exmod` dispatcher and
its five stages, the two launchers a consuming repository checks in, the manifest-driven packaging
build, the standalone `exlib-verify` tool, the publicizer, the coverage gate and the released-codes
derivation, and the CI templates. Every repository-specific fact is read from the consuming
repository's `exmod.json`; runtime dependency mods resolve from a workspace sibling or a release.
