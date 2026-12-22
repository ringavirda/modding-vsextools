# extools

The build and release tooling for Vintage Story mods built on Expanded Library: `exmod`, one
CLI for the whole lifecycle of a repository (provision the toolchain and the game, build, test,
format, verify shipped assets, render shapes and schematics, run a client or a server, smoke-boot,
package, release), the packaging build it drives, the `exlib-verify` tool, and
the helper scripts behind them.

## Using it from a repository

A consuming repository checks in two files and a pin:

```
scripts/exmod.sh     the POSIX launcher   (copy of wrappers/exmod.sh)
scripts/exmod.ps1    the PowerShell launcher (copy of wrappers/exmod.ps1)
exmod.json           "tools": "<version>" plus what the repository holds
```

Both launchers find this checkout in the same order and stop at the first that holds `exmod.ps1`:
the `EXTOOLS_HOME` environment variable; the workspace sibling `../extools`; (`exmod.sh` only) the
`extools` beside the repository's main checkout, which a git worktree of it finds; a clone of the pinned
tag under `.extools/` (made on first use, moved when the pin changes; `EXTOOLS_URL` overrides the
clone source). They then run the dispatcher with the repository as its root. `bash scripts/exmod.sh`
lists every command; `exmod help <command>` describes one. The repository's `exmod.json` names its
mods, samples, test projects, packable projects, game series and dependencies; the field list is in
the Expanded Library wiki under Getting Started, "exmod in your repo".

## Commands

`bash scripts/exmod.sh` (or `exmod` inside a checkout with `pwsh` on `PATH`) prints this grouped;
`exmod help <command>` describes one in detail.

first run

| command | what it does |
|---|---|
| `provision` | fetch the toolchain, the game or dependency mods |
| `setup` | provision .NET, the game and dependency mods, then restore |
| `starter` | generate the standalone starter repository |
| `new` | scaffold an empty mod into this repository |
| `scaffold` (`g`) | scaffold a block, item, recipe, megablock, multiblock, node, blockbehavior, entitybehavior, config, migration or command into a mod |

source

| command | what it does |
|---|---|
| `build` | compile the mods for one or more game series |
| `test` | run the test suites, one lane per game version; `test live` runs the live files that carry a `live` key |
| `format` | rewrite with CSharpier, then dotnet format |
| `verify` | headless-check shipped assets, no game running |
| `codes` | regenerate a mod's block-code table |
| `check` | the gate: format, build, verify, test, smoke |
| `clean` | delete build output (bin/obj, TestResults) |
| `render` | render a shape file to textured views or animation frames |
| `schematic` | render a multiblock/megablock layout to a build schematic |
| `scene` | render a setup-scene/1 dump to corner views and layer plans |
| `block` | render one blocktype variant to the views a page shows |
| `item` | render one itemtype variant to its own picture, or its gui, tp, fp and ground views |
| `item-views` | render an item-views/1 dump to its gui, tp, fp, ground and iso pictures and a contact sheet |
| `shapes-build` | build the shapes tool when its output is stale |

`render`, `schematic`, `scene`, `block`, `item` and `item-views` run the built shape tool from the exshapes checkout (`EXSHAPES_HOME`, else the nearest ancestor of this checkout holding `exshapes/ExlibShapes`; with neither they refuse with `clone exshapes beside extools or set EXSHAPES_HOME`), and build it first only when its
output is missing or older than its sources, the assets project it references, the props it imports
or the game's `VintagestoryAPI.dll`; the tool references no exlib or mod assembly. A build rewrites
the tool's `bin/` and `obj/`, so `exmod shapes-build` also publishes the output to a new folder under
`.exmod/shapes/` of the exshapes checkout and switches the `current` symlink to it by rename, keeping the previous publish and
deleting older ones once they are over 10 minutes old. With `EXMOD_SHAPES_NO_BUILD` set, the commands
run `current` with no lock, so renders side by side are not held up by a build or suite; only the
build takes a workspace's build lock:

```sh
flock -w 240 -o LOCK exmod shapes-build
EXMOD_SHAPES_NO_BUILD=1 exmod render shape.json --out=DIR
```

With `EXMOD_SHAPES_NO_BUILD` set and nothing published, the command refuses and names `exmod shapes-build`.

run

| command | what it does |
|---|---|
| `client` | build, stage and launch the client |
| `server` | build, stage and run a dedicated server |
| `smoke` | boot a server, verify it, stop it |
| `scenario` | boot a server, run live scenarios on it, stop it |
| `worlds` | boot a server on a copy of each saved world under `EXMOD_WORLDS` and check that nothing is lost |
| `codes` | add the codes and block entity names of a packed version to the list `exmod.json` `shippedCodes` names; a Release `pack` does it |
| `stage` | copy built mods into a Mods folder |
| `logs` | tail a client or server log |

package

| command | what it does |
|---|---|
| `pack` | zip every mod for the current game version |
| `bundle` | the developer bundle: harness and generators |
| `nuget` | the NuGet packages |
| `release` | check that a version is ready to tag |

Before a build is handed out: `exmod pack` (the code guard), then `exmod worlds -Pack <folder of its zips>` (the world check).

machine

| command | what it does |
|---|---|
| `fix-registry` | repoint Windows' Vintage Story file association |

## Launching and debugging

`exmod client` runs the game client from the user store (`%LOCALAPPDATA%\exmod` on Windows,
`~/Library/Application Support/exmod` on macOS, `~/.local/share/exmod` on Linux) with its data in
the store's `data/default`. In WSL with interop it runs the Windows client from Windows' store;
`-Linux` keeps the Linux one. `exmod help client` has the rest.

The `.vscode/launch.json` of a generated repository runs the same client under the debugger. On
Windows and macOS, F5 uses the C# extension's own vsdbg. On Linux, each configuration's `linux`
block starts `scripts/exmod.sh debug-adapter` through a `pipeTransport` in place of vsdbg. In WSL
with interop, a Remote-WSL window, the adapter starts Windows' vsdbg from
`%LOCALAPPDATA%\exmod\vsdbg` and rewrites the launch request for the Windows client: the program
and every path under the Linux store move to Windows' store, any other absolute Linux path becomes
its `\\wsl.localhost` form, and the GPU preference and client settings are set as `exmod client`
sets them. Elsewhere on Linux it starts `~/.local/share/exmod/vsdbg/vsdbg` and passes everything
through. `exmod provision vsdbg`, which each launch-prep runs, installs the vsdbg the adapter needs.
The adapter is left out of the command list; `exmod help debug-adapter` describes it.

## Layout

```
exmod.ps1        the dispatcher: argument helpers, the manifest resolvers, command registration, help
exmod/           one file per lifecycle stage: provision, new, scaffold, src, run, debug, shapes, dist,
                 windows
wrappers/        the two launchers a consuming repository checks in
scripts/         the launchers again, pointed at this checkout, so extools drives itself
pack/            the packaging build (Cake Frosting), manifest-driven
verify/          exlib-verify, a .NET tool that checks a mod's shipped assets with no game running
assets/          the lenient asset store and block/item catalogue shared by verify and the shape tool
tools/           the API publicizer provisioning applies, the coverage gate, the released-codes derivation
templates/ci/    GitHub Actions templates for a consuming repository
```

## Starter

`exmod starter <dest>` generates a standalone starter monorepo at `<dest>`: every sample exlib's own
`exmod.json` names, in manifest order, as its own mod (`mods/twintubblower`, `mods/burdenmaker`, and
whatever else exlib ships samples for), their tests, a solution, the launcher scripts, an `exmod.json` naming
them, a `Directory.Packages.props` pinned to the exlib version it was generated from, CI and the
repo dotfiles - a repository that clones, restores from NuGet, builds, tests and smokes with nothing
hand-edited. `-ExlibRoot` points it at an exlib checkout other than the workspace sibling `../exlib`;
`-Version` pins a different `ExpandedLib` version than that checkout's own; `-Force` allows
generating into a non-empty `<dest>` that carries no marker of a previous run. Each mod/test csproj
and `modinfo.json` is generated from the matching sample's own files by a text transform, never a
hand-maintained template, so they cannot drift from what exlib's own gate already proves; the
solution, `Directory.Packages.props`, CI, the dotfiles and the README are written by the command
itself. Re-running it over an existing `<dest>` overwrites every path it owns and carries forward
any mod `exmod new` has added since into the fresh manifest and solution; `git status --porcelain`
in `<dest>` afterward reports what changed, including any of the owner's own unrelated edits.

`exmod new <modid>` scaffolds an empty mod into the current repository (the one its own `exmod.json`
names) - a package-mode csproj under `mods/<modid>/src`, `modinfo.json`, an asset skeleton and a
test project wired to the harness - and adds it to `exmod.json` and, when the repository names a
solution, to it too. `--module` scaffolds a framework module instead, the third-party shape the
wiki's Modules page documents: `[assembly: ExModule]`, an `IExModule` entry point and the empty
`ModSystem` the engine's Code-mod loader requires. It needs a root `Directory.Packages.props` carrying an
`ExpandedLib` `PackageVersion` to pin against, and always scaffolds a versionless, package-mode
`PackageReference` - the shape `exmod setup` produces, never a workspace `ProjectReference`. A
generated starter's own mods sit in the same family layout (`mods/<id>/src/<Name>.csproj`,
`modinfo.json` beside it), since they are generated from the samples directly.

`exmod scaffold <kind> <Name> [-Mod <id>]` (alias `g`) puts a compiling, tested `<kind>` - a block,
item, recipe, megablock, multiblock, node, blockbehavior, entitybehavior, config, migration or
command - into an existing mod, from the `dotnet new` templates exlib ships as
`ExpandedLib.Templates`: the sibling exlib checkout's own `templates/content/` in source mode, else
the version `Directory.Packages.props` pins. Lang keys the generated code reads are merged into
`assets/<id>/lang/en.json`.

## Branches

Day-to-day work lands on `dev`. `main` moves by fast-forward when a batch is green locally, and
that push is what runs CI; tags are cut from `main`. Push `dev` freely, it runs nothing.

## Releasing

Bump `"tools"` in `exmod.json` (it is also `exlib-verify`'s package version),
note the change in `CHANGELOG.md`, tag `v<version>`, push the tag. A consuming repository moves by
editing its own `"tools"` pin.

## Developing

`bash scripts/exmod.sh test latest` builds and tests the verify tool against a
provisioned game install (`bash scripts/exmod.sh provision game -Kind server` fetches the
dedicated-server archive, which needs no licence). A series' test projects build in one parallel MSBuild call. `exmod test -NoBuild` runs the suites against
what is already built and fails a lane whose test assembly is missing. In a lane worktree (a checkout under a `sessions/.worktrees` folder) `test` exits 2
before building when it has neither `-Filter` nor `-Affected`, when a `-Filter` term is only the `IronIndustryExpanded` namespace,
or when the `-Filter` names a class of the heavy list (`heavy-tests.txt` at the repository root, or the file `$EXMOD_HEAVY_TESTS` names); `EXMOD_HEAVY=1` lifts all three, and a run with
`EXMOD_RUN_TRIGGER=landing:...` is never refused. Under `EXMOD_HEAVY=1` a `-Filter` or `-Affected` run splits each assembly's selected
test methods into up to four test hosts at once (`-Shards <n>`, cut to the memory shares the budget holds; 1 runs one
host), balanced by the per-test seconds recorded under `~/.cache/exmod/test-times`, and merges their counts, failures
and times into one result. Shards may run on other machines over ssh: the lines of the file
`~/.config/exmod/hosts` (or `$EXMOD_TEST_HOSTS`, `;` between lines, `none` for no host) are
`<name> <ssh target> <memory GiB> <threads> [wsl=<distro>] [dotnet=<path>] [timeout=<minutes>]`; the run syncs the
checkout, the built test output, the exlib source, the docs and the dedicated-server install of the series to the host
by content (rsync), starts each shard there as `dotnet vstest` under the server install's assets, and copies its
results back, so it merges like a local shard (`... (on <name>)`). A host that cannot be reached fails its shards by
name; a link that stops ends the test process there. The scripts are PowerShell 7; `exmod.sh`
installs `pwsh` when the machine has none, into the workspace root's `.dotnet/tools` when an
`exmod.workspace.json` is above the checkout, else into the checkout's own.

A workspace's `exmod.workspace.json` may hold `"devConfig": "coded"`. Every start of the game on a data
folder (`exmod client`, `exmod server`, and the launches `exmod debug-adapter` relays) then first renames
that folder's `ModConfig/ex_values.json` and `ex_recipes.json` to `<name>.prev`, replacing an older
`.prev`, so the mods write their config again from the code instead of reading values stored by an
older build. One `devConfig:` line names each file; `-KeepConfig` skips it for one start
(`EXMOD_KEEP_CONFIG=1` for the adapter), and `-DryRun` only prints it. A `"devValues"` object beside
the key, such as `{"exlib": {"AllowPlayRecorder": true}}`, is then written as the new `ex_values.json`, so
those sections start from its values and every other key from the code. Without the key, or in a
standalone clone, nothing changes.

MIT licensed.
