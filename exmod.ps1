#!/usr/bin/env pwsh
# exmod - one entry point for every stage of this repo's life: provisioning a fresh clone, building,
# testing, running the game, and packaging a release. Runs on Windows, Linux and macOS under
# PowerShell 7; the platform differences live in $OnWindows branches rather than in a second copy of
# each script that has to be kept in step. exmod.sh is a launcher for POSIX shells, not a second
# implementation - it finds pwsh (bootstrapping it, when absent, into the .dotnet/tools of the
# workspace root when an exmod.workspace.json is above the checkout, else of the checkout) and
# forwards here.
#
# This file is the dispatcher: the argument helpers and resolvers every command shares, and the
# registry they register themselves in. The commands live one file per stage under scripts/exmod/ -
# provision, src, run, debug, dist, windows - and each of those opens with the list of commands it
# owns.
#
#   exmod                   the command list, grouped
#   exmod help <command>    one command in detail
#   exmod -RepoRoot <path> <command>   act on a checkout other than the one containing this script

[CmdletBinding()]
param(
  [Parameter()][string]$RepoRoot,
  [Parameter(Position = 0)][string]$Command,
  [Parameter(Position = 1, ValueFromRemainingArguments = $true)][string[]]$Arguments = @()
)

$ErrorActionPreference = 'Stop'

# The nearest directory above $PWD that holds exmod.json, so exmod works run from any subdirectory
# of a checkout - not only its root - the way git finds .git. Falls back to the wrapper's own parent
# when nothing above $PWD has one (e.g. this script run against a bare template). -RepoRoot skips
# the search and overrides both.
function Get-ExmodRepoRoot([string]$Override) {
  if ($Override) {
    if (-not (Test-Path $Override)) { throw "-RepoRoot path not found: $Override" }
    return [System.IO.Path]::GetFullPath((Resolve-Path $Override).ProviderPath)
  }
  $dir = (Get-Location).ProviderPath
  while ($true) {
    if (Test-Path (Join-Path $dir 'exmod.json')) { return $dir }
    $parent = Split-Path $dir -Parent
    if (-not $parent -or $parent -eq $dir) { break }
    $dir = $parent
  }
  return [System.IO.Path]::GetFullPath((Resolve-Path (Join-Path $PSScriptRoot '..')).ProviderPath)
}

$RepoRoot = Get-ExmodRepoRoot $RepoRoot
# The tools checkout itself: the stage files, the packaging build, the verify tool and the helper
# scripts live beside this dispatcher, whatever repository it is driving.
$ToolsRoot = $PSScriptRoot
$OnWindows = [System.OperatingSystem]::IsWindows()
$ExeSuffix = if ($OnWindows) { '.exe' } else { '' }
# The slot suffix of this platform's client and the native library only a package built for it
# carries. A client built for another OS has Vintagestory.dll but not that library, so it cannot
# run here.
$PlatformSlot = if ($OnWindows) { 'windows' } elseif ($IsMacOS) { 'macos' } else { 'linux' }

# The nearest directory strictly above $RepoRoot holding exmod.workspace.json, the marker of a
# workspace whose sibling repositories share one .game and one .dotnet. $null for
# a standalone clone; a marker in $RepoRoot itself does not count.
function Get-ExmodWorkspaceRoot {
  $dir = Split-Path $RepoRoot -Parent
  while ($dir) {
    if (Test-Path -LiteralPath (Join-Path $dir 'exmod.workspace.json') -PathType Leaf) { return $dir }
    $parent = Split-Path $dir -Parent
    if ($parent -eq $dir) { break }
    $dir = $parent
  }
  return $null
}

# work/master/hold-tests under the workspace root, the file a frozen landing writes to hold other test runs back;
# $null for a standalone clone.
function Get-ExmodHoldFile {
  $workspace = Get-ExmodWorkspaceRoot
  if ($workspace) { Join-Path $workspace 'work/master/hold-tests' }
}

# The parked-setups list: $env:EXMOD_PARKED when set, else work/master/parked.txt under the workspace root; $null for a
# standalone clone without the variable.
function Get-ExmodParkedFile {
  if ($env:EXMOD_PARKED) { return $env:EXMOD_PARKED }
  $workspace = Get-ExmodWorkspaceRoot
  if ($workspace) { Join-Path $workspace 'work/master/parked.txt' }
}

# Reads the parked-setups list: lines `<feature> <section>: <setup> <setup> ...`, `#` to the end of a line a comment.
# An id is a setup id, or a setup id and `@<order>` for the one tick-order row of that setup, the order being the
# comma-joined ids SetupTickOrders.Name writes, or `<setup>/<variant>` for the one row of that variant. Returns { Path; Ids; Features }: the ids in file order without repeats,
# and the number of features that park at least one. A line that does not parse is ignored with a `Parked: line <n> of <path> ignored` warning; a missing or
# empty file, or /dev/null, parks nothing.
function Get-ExmodParked {
  $path = Get-ExmodParkedFile
  $ids = [System.Collections.Generic.List[string]]::new()
  $features = [System.Collections.Generic.HashSet[string]]::new()
  if ($path -and (Test-Path -LiteralPath $path -PathType Leaf)) {
    $n = 0
    foreach ($raw in [System.IO.File]::ReadAllLines($path)) {
      $n++
      $line = ($raw -replace '#.*$', '').Trim()
      if (-not $line) { continue }
      $m = [regex]::Match($line, '^([a-z0-9][a-z0-9-]*) ([a-z0-9][a-z0-9-]*):((?: +[a-z0-9][a-z0-9.-]*(?:/[a-z0-9][a-z0-9.-]*)?(?:@[a-z0-9][a-z0-9.-]*(?:,[a-z0-9][a-z0-9.-]*)*)?)*)$')
      if (-not $m.Success) { Write-Host "Parked: line $n of $path ignored" -ForegroundColor Yellow; continue }
      $found = @($m.Groups[3].Value -split ' +' | Where-Object { $_ })
      if ($found) { [void]$features.Add($m.Groups[1].Value) }
      foreach ($id in $found) { if (-not $ids.Contains($id)) { $ids.Add($id) } }
    }
  }
  [pscustomobject]@{ Path = $path; Ids = @($ids); Features = $features.Count }
}

# The full path <dir>/<Relative> for the nearest <dir> from $RepoRoot upward, $RepoRoot first, where
# that file or folder exists; $null when no directory up to the filesystem root holds it.
function Find-ExmodAbove([string]$Relative) {
  $dir = $RepoRoot
  while ($dir) {
    $candidate = [System.IO.Path]::GetFullPath((Join-Path $dir $Relative))
    if (Test-Path -LiteralPath $candidate) { return $candidate }
    $parent = Split-Path $dir -Parent
    if ($parent -eq $dir) { break }
    $dir = $parent
  }
  return $null
}

# Where a fresh .game or .dotnet is provisioned: the workspace root inside a workspace, else
# $RepoRoot.
function Get-ExmodProvisionRoot {
  $workspace = Get-ExmodWorkspaceRoot
  if ($workspace) { return $workspace }
  return $RepoRoot
}

# The per-user folder holding the runnable client and the game data, outside every checkout: a
# native library does not load from a network share, SQLite cannot lock a save on one, and a
# checkout under \\wsl.localhost is one. %LOCALAPPDATA%\exmod on Windows,
# ~/Library/Application Support/exmod on macOS, ~/.local/share/exmod on Linux. XDG_DATA_HOME is not
# read; the generated launch configurations name this same folder.
function Get-ExmodUserStore {
  if ($OnWindows) { return Join-Path $env:LOCALAPPDATA 'exmod' }
  if ($IsMacOS) { return Join-Path $HOME 'Library/Application Support/exmod' }
  return Join-Path $HOME '.local/share/exmod'
}

# The data profile's name: 'default' for every checkout, in a workspace or not, so `exmod client`
# and every generated launch configuration share one set of settings, saves and mod configs.
function Get-ExmodProfile {
  return 'default'
}

# This OS's runnable client for series $Slug: <user store>/game/<slug>. The folder may not exist.
function Get-ClientSlot([string]$Slug) {
  return Join-Path (Get-ExmodUserStore) "game/$Slug"
}

# The client's data folder (settings, saves, mod configs): <user store>/data/<profile>. The folder
# may not exist.
function Get-ClientDataPath {
  return Join-Path (Get-ExmodUserStore) "data/$(Get-ExmodProfile)"
}

# The client's log folder under $DataPath, one per repository so the runs of two repositories
# sharing a profile keep separate logs: <DataPath>/Logs/<repository folder>.
function Get-ClientLogPath([string]$DataPath) {
  return Join-Path $DataPath "Logs/$(Split-Path $RepoRoot -Leaf)"
}

# Whether the workspace's exmod.workspace.json holds "devConfig": "coded". $false in a standalone
# clone, with no such key, or when the file does not parse.
function Test-DevConfigCoded {
  $workspace = Get-ExmodWorkspaceRoot
  if (-not $workspace) { return $false }
  try { $json = Get-Content -LiteralPath (Join-Path $workspace 'exmod.workspace.json') -Raw | ConvertFrom-Json }
  catch { return $false }
  if (-not $json -or -not $json.PSObject.Properties['devConfig']) { return $false }
  return "$($json.devConfig)" -eq 'coded'
}

# The JSON text of the workspace's exmod.workspace.json "devValues" object, the sections an
# ex_values.json is seeded with after the reset; $null when the file, the key or an object under it
# is missing or the file does not parse.
function Get-DevValues {
  $workspace = Get-ExmodWorkspaceRoot
  if (-not $workspace) { return $null }
  try { $json = Get-Content -LiteralPath (Join-Path $workspace 'exmod.workspace.json') -Raw | ConvertFrom-Json }
  catch { return $null }
  if (-not $json -or -not $json.PSObject.Properties['devValues'] -or $json.devValues -isnot [pscustomobject]) { return $null }
  return ($json.devValues | ConvertTo-Json -Depth 10)
}

# Under a workspace whose devConfig is "coded", renames <DataPath>/ModConfig/ex_values.json and
# ex_recipes.json to <name>.prev, replacing an older .prev, so the game rewrites both from the code
# at this start; every other file in the data folder stays. When the workspace file also holds a
# "devValues" object, ex_values.json is then written holding it, so those sections start from its
# values and every other key from the code. One line per file names it. -DryRun
# prints the same lines as "would set aside" or "would write" and changes nothing. -Keep, or a
# non-empty $env:EXMOD_KEEP_CONFIG (the debug adapter has no flags), skips it. $DataPath is a path
# this process can read; a missing ModConfig or file is skipped, a missing ModConfig is created only
# for the devValues file.
function Reset-DevConfig([string]$DataPath, [switch]$Keep, [switch]$DryRun) {
  if ($Keep -or $env:EXMOD_KEEP_CONFIG -or -not (Test-DevConfigCoded)) { return }
  foreach ($name in 'ex_values.json', 'ex_recipes.json') {
    $file = Join-Path (Join-Path $DataPath 'ModConfig') $name
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { continue }
    if ($DryRun) { Write-Host "devConfig: would set aside $file -> $name.prev"; continue }
    Move-Item -LiteralPath $file -Destination "$file.prev" -Force
    Write-Host "devConfig: set aside $file -> $name.prev"
  }
  $values = Get-DevValues
  if (-not $values) { return }
  $file = Join-Path (Join-Path $DataPath 'ModConfig') 'ex_values.json'
  if ($DryRun) { Write-Host "devConfig: would write $file from devValues"; return }
  New-Item -ItemType Directory -Force -Path (Split-Path $file) | Out-Null
  Set-Content -LiteralPath $file -Value $values -Encoding utf8NoBOM
  Write-Host "devConfig: wrote $file from devValues"
}

# The .dotnet folder to use and provision into: $RepoRoot/.dotnet when it holds a dotnet muxer, else
# the workspace root's when it holds one, else <provision root>/.dotnet, which may not exist yet.
# No folder above the workspace root, or above $RepoRoot outside a workspace, is searched: the
# home folder's .dotnet is the user's own dotnet or the CLI's global-tools folder.
function Get-ExmodDotnetDir {
  $roots = @($RepoRoot, (Get-ExmodWorkspaceRoot)) | Where-Object { $_ }
  foreach ($root in $roots) {
    $dir = Join-Path $root '.dotnet'
    if (Test-Path -LiteralPath (Join-Path $dir "dotnet$ExeSuffix") -PathType Leaf) { return $dir }
  }
  return Join-Path (Get-ExmodProvisionRoot) '.dotnet'
}

# Whether a project's last build was another platform's: its MSBuild file list names paths in
# the other platform's form.
function Test-ForeignBuildState([string]$ProjectDir) {
  $lists = @(Get-ChildItem -Path (Join-Path $ProjectDir 'obj') -Recurse -Filter '*.FileListAbsolute.txt' -ErrorAction SilentlyContinue)
  foreach ($list in $lists) {
    $first = Get-Content $list.FullName -TotalCount 1 -ErrorAction SilentlyContinue
    if (-not $first) { continue }
    if ($OnWindows) { if ($first.StartsWith('/')) { return $true } }
    elseif ($first -match '^([A-Za-z]:\\|\\\\)') { return $true }
  }
  return $false
}

function Get-NativeMarker([string]$InstallDir) {
  $lib = if ($OnWindows) { 'Lib/e_sqlite3.dll' } elseif ($IsMacOS) { 'Lib/libe_sqlite3.dylib' } else { 'Lib/libe_sqlite3.so' }
  return Join-Path $InstallDir $lib
}

# MSBuild worker nodes are not kept alive after a build: on this install idle nodes never exit and
# a day of building left 74 of them holding 11 GB. Directory.Build.rsp says the same for builds
# started outside this script.
$env:MSBUILDDISABLENODEREUSE = '1'
# glibc 2.41 and later refuse to load a shared object that needs an executable stack; MonoMod's
# native helper for the .NET 7 lane (game 1.20) is one, so every Harmony patch there fails without
# this tunable. Harmless on older glibc and on the other lanes.
if (-not $OnWindows) { $env:GLIBC_TUNABLES = 'glibc.rtld.execstack=2' }

#region Argument helpers

# -Name <value>; returns $Default when absent.
function Get-Opt([string[]]$Argv, [string]$Name, $Default = $null) {
  for ($i = 0; $i -lt $Argv.Count; $i++) {
    if ($Argv[$i] -ieq $Name) {
      if ($i + 1 -ge $Argv.Count) { throw "$Name needs a value." }
      return $Argv[$i + 1]
    }
  }
  return $Default
}

# -Name used as a switch.
function Get-Flag([string[]]$Argv, [string]$Name) {
  foreach ($a in $Argv) { if ($a -ieq $Name) { return $true } }
  return $false
}

# Arguments that are neither an option name nor an option value.
function Get-Positional([string[]]$Argv, [string[]]$ValueOpts, [string[]]$FlagOpts) {
  $out = @()
  for ($i = 0; $i -lt $Argv.Count; $i++) {
    $a = $Argv[$i]
    if ($ValueOpts -contains $a) { $i++; continue }
    if ($FlagOpts -contains $a) { continue }
    $out += $a
  }
  # Returned bare. Every call site wraps the result in @(), which is what keeps a none- or one-element
  # result an array; returning `, $out` on top of that nests it, so the caller's [0] is the whole inner
  # array and interpolates as one space-joined string. That reads as a single malformed positional -
  # `exmod test 1.21 -Filter X` reported `Unknown version '1.21 -Filter X'` - and hides until a command
  # is given two positionals, which is why it survived in `test` and `stage` alike.
  return $out
}

function Assert-Windows([string]$What) {
  if (-not $OnWindows) { throw "$What is Windows-only." }
}

# One section header, so a command built out of several steps reads as those steps on the terminal.
function Write-Step([string]$Text) {
  Write-Host ''
  Write-Host "== $Text" -ForegroundColor Cyan
}

#endregion

#region Shared resolvers

# The three supported game series and what each one builds against - vendor knowledge, true in
# every repo that builds against this engine, so it stays here rather than in the manifest. Every
# version-taking command resolves through here, so a new series is added in one place.
$GameTfms = [ordered]@{ '1.22' = 'net10.0'; '1.21' = 'net8.0'; '1.20' = 'net7.0' }
$GameRuntimeMajors = @{ '1.22' = '10'; '1.21' = '8'; '1.20' = '7' }

#region Manifest

# Resolves a manifest-relative path to an absolute one. Fails naming the field and the path it
# named, rather than the missing-file error a downstream Get-ChildItem would give - the manifest
# naming a path that isn't there is a manifest bug, not a build that hasn't happened yet.
function Resolve-ManifestPath([string]$Field, [string]$RelPath) {
  if (-not $RelPath) { throw "exmod.json: '$Field' is required." }
  $full = if ([System.IO.Path]::IsPathRooted($RelPath)) { $RelPath } else { Join-Path $RepoRoot $RelPath }
  if (-not (Test-Path $full)) { throw "exmod.json: '$Field' names a path that does not exist: $RelPath" }
  return (Resolve-Path $full).ProviderPath
}

# The single .csproj directly under $Dir, or a naming error when there is none or more than one -
# the convention every mod, sample, test and package entry in the manifest relies on.
function Find-SingleCsproj([string]$Dir, [string]$Field) {
  $found = @(Get-ChildItem $Dir -Filter '*.csproj' -File)
  if ($found.Count -ne 1) {
    throw "exmod.json: '$Field' names $Dir, which holds $($found.Count) .csproj file(s) (want exactly one)."
  }
  return $found[0].FullName
}

# The directory a mod's project resolves under: <path>/src when that folder holds exactly one
# .csproj (the layout every real mod, sample and generated starter uses), otherwise <path> itself -
# a mod with no src/ split at all.
function Get-ModProjectDir([string]$Path) {
  $srcDir = Join-Path $Path 'src'
  if ((Test-Path $srcDir) -and @(Get-ChildItem $srcDir -Filter '*.csproj' -File).Count -eq 1) { return $srcDir }
  return $Path
}

# Reads exmod.json once and applies its defaults - this is the only place they're written down.
# ConvertFrom-Json keeps a PSCustomObject's property order as the file's order, so `mods` and
# `samples` are read through .PSObject.Properties everywhere, never Keys/Values, to keep that order.
function Get-ExmodManifest {
  if ($Script:ExmodManifestCache) { return $Script:ExmodManifestCache }

  $path = Join-Path $RepoRoot 'exmod.json'
  if (-not (Test-Path $path)) { throw "No exmod.json under $RepoRoot." }
  $m = Get-Content $path -Raw | ConvertFrom-Json

  # 'solution' is resolved lazily, by Get-ExmodSolution, so a repo with neither a 'solution' field
  # nor a .sln at its root still loads and runs every command that names no solution.
  if (-not $m.PSObject.Properties['series'] -or -not $m.series) {
    # No series named at all: the first entry of the vendor table above is "the current series".
    $m | Add-Member -NotePropertyName series -NotePropertyValue @(@($GameTfms.Keys)[0]) -Force
  }
  foreach ($p in @('mods', 'samples')) {
    if (-not $m.PSObject.Properties[$p]) { $m | Add-Member -NotePropertyName $p -NotePropertyValue ([pscustomobject]@{}) }
  }
  foreach ($p in @('tests', 'packages')) {
    if (-not $m.PSObject.Properties[$p]) { $m | Add-Member -NotePropertyName $p -NotePropertyValue @() }
  }

  $Script:ExmodManifestCache = $m
  return $m
}

# Every mod this repo builds as its own, in manifest order (the build order: exlib before iiex
# before siex is a real ProjectReference chain, not a discovery accident), id -> @{ Path; Project;
# Tests; Overlays } (all absolute except Overlays). A mod's project is the single .csproj under
# <path>/src when that folder holds one, or under <path> itself otherwise - every real mod, sample
# and generated starter mod carries the split; its test project is the single .csproj under
# <path>/tests when that folder exists.
function Get-ExmodMods {
  $manifest = Get-ExmodManifest
  $out = [ordered]@{}
  foreach ($prop in $manifest.mods.PSObject.Properties) {
    $id = $prop.Name
    $entry = $prop.Value
    $path = Resolve-ManifestPath "mods.$id.path" $entry.path
    $project = Find-SingleCsproj (Get-ModProjectDir $path) "mods.$id"
    $testsDir = Join-Path $path 'tests'
    $tests = if (Test-Path $testsDir) { Find-SingleCsproj $testsDir "mods.$id.tests" } else { $null }
    $out[$id] = [pscustomobject]@{ Path = $path; Project = $project; Tests = $tests; Overlays = $entry.overlays }
  }
  return $out
}

# Every sample this repo builds as its own mod, in manifest order, id -> @{ Path; Project; Tests }.
# A sample's project is the single .csproj under <path>/src when that folder holds one, or under
# <path> itself otherwise, the same rule Get-ExmodMods resolves a mod's project by; its test
# project, when the manifest names one, is the single .csproj under that named folder.
function Get-ExmodSamples {
  $manifest = Get-ExmodManifest
  $out = [ordered]@{}
  foreach ($prop in $manifest.samples.PSObject.Properties) {
    $id = $prop.Name
    $entry = $prop.Value
    $path = Resolve-ManifestPath "samples.$id.path" $entry.path
    $project = Find-SingleCsproj (Get-ModProjectDir $path) "samples.$id"
    $tests = if ($entry.PSObject.Properties['tests'] -and $entry.tests) {
      Find-SingleCsproj (Resolve-ManifestPath "samples.$id.tests" $entry.tests) "samples.$id.tests"
    } else { $null }
    $out[$id] = [pscustomobject]@{ Path = $path; Project = $project; Tests = $tests }
  }
  return $out
}

# Every mod/sample this repo builds as its own mod, in manifest order (mods, then samples), as
# folder-name key -> its project path. Shared by build, run and verify so none of them can drift on
# what "every mod" means.
function Get-ExmodBuildTargets {
  $out = [ordered]@{}
  foreach ($mod in (Get-ExmodMods).GetEnumerator()) { $out[$mod.Key] = $mod.Value.Project }
  foreach ($sample in (Get-ExmodSamples).GetEnumerator()) { $out[$sample.Key] = $sample.Value.Project }
  return $out
}

# Every test project this repo runs: each mod's, in mod order, then each sample's, then
# $Manifest.tests, each carrying the series it runs for - every series in the manifest for a mod
# and for a $Manifest.tests entry (a mod-level test project that simply lives outside its mod's own
# folder, e.g. exlib's own ExpandedLib.Tests), the current series only for a sample (a legacy lane
# buys it nothing). Shared by `test` and `build -Tests` so the two commands cannot drift on what
# "every test project" means.
function Get-ExmodTestProjects {
  $manifest = Get-ExmodManifest
  $series = @($manifest.series)
  $current = @($series[0])

  $out = [ordered]@{}
  foreach ($mod in (Get-ExmodMods).GetEnumerator()) {
    if (-not $mod.Value.Tests) { continue }
    $out[$mod.Key] = [pscustomobject]@{
      Project = [IO.Path]::GetFileNameWithoutExtension($mod.Value.Tests)
      Proj    = $mod.Value.Tests
      Series  = $series
    }
  }
  foreach ($sample in (Get-ExmodSamples).GetEnumerator()) {
    if (-not $sample.Value.Tests) { continue }
    $out[$sample.Key] = [pscustomobject]@{
      Project = [IO.Path]::GetFileNameWithoutExtension($sample.Value.Tests)
      Proj    = $sample.Value.Tests
      Series  = $current
    }
  }
  $i = 0
  foreach ($rel in @($manifest.tests)) {
    $proj = Find-SingleCsproj (Resolve-ManifestPath "tests[$i]" $rel) "tests[$i]"
    $name = [IO.Path]::GetFileNameWithoutExtension($proj)
    $id = ($name -replace '\.Tests$', '').ToLowerInvariant()
    $out[$id] = [pscustomobject]@{ Project = $name; Proj = $proj; Series = $series }
    $i++
  }
  return $out
}

# The packable project paths named by $Manifest.packages, each a folder holding exactly one
# .csproj.
function Get-ExmodPackages {
  $manifest = Get-ExmodManifest
  $i = 0
  $out = @()
  foreach ($rel in @($manifest.packages)) {
    $out += Find-SingleCsproj (Resolve-ManifestPath "packages[$i]" $rel) "packages[$i]"
    $i++
  }
  return $out
}

# The coverage floors file: $Manifest.coverageFloors when the manifest names one (a path that does
# not exist is a manifest error), else the first of tests/coverage-floors.json and
# infra/test/coverage-floors.json that exists, else $null - a repository with no floors runs no gate.
function Get-ExmodCoverageFloors {
  $manifest = Get-ExmodManifest
  if ($manifest.PSObject.Properties['coverageFloors'] -and $manifest.coverageFloors) {
    return Resolve-ManifestPath 'coverageFloors' $manifest.coverageFloors
  }
  foreach ($candidate in @('tests/coverage-floors.json', 'infra/test/coverage-floors.json')) {
    $full = Join-Path $RepoRoot $candidate
    if (Test-Path $full) { return (Resolve-Path $full).ProviderPath }
  }
  return $null
}

# The solution: $Manifest.solution, or the single .sln at the repo root when the manifest names none.
function Get-ExmodSolution {
  $manifest = Get-ExmodManifest
  if ($manifest.PSObject.Properties['solution'] -and $manifest.solution) {
    return Resolve-ManifestPath 'solution' $manifest.solution
  }
  $sln = @(Get-ChildItem $RepoRoot -Filter '*.sln' -File)
  if ($sln.Count -ne 1) { throw "exmod.json has no 'solution' and $RepoRoot does not hold exactly one .sln." }
  return $sln[0].FullName
}

#endregion

$Manifest = Get-ExmodManifest
$CurrentGameVersion = @($Manifest.series)[0]

# 'latest', 'all' or one series, as the list of series to act on.
function Resolve-GameVersions([string]$Spec) {
  switch ($Spec) {
    'latest' { return @($CurrentGameVersion) }
    'all' { return @($Manifest.series) }
    default {
      if (-not $GameTfms.Contains($Spec)) {
        throw "Unknown version '$Spec'. Use latest, all, or one of: $($GameTfms.Keys -join ', ')."
      }
      return @($Spec)
    }
  }
}

# The .NET runtime majors $Versions need that the system dotnet muxer does not have, as an array;
# empty when it has them all. A machine without a dotnet on PATH lacks every one.
function Get-MissingRuntimeMajors([string[]]$Versions) {
  $needed = @($Versions | ForEach-Object { $GameRuntimeMajors[$_] } | Select-Object -Unique)
  $sysRuntimes = try { (& dotnet --list-runtimes 2>$null) -join "`n" } catch { '' }
  return @($needed | Where-Object { $sysRuntimes -notmatch "Microsoft\.NETCore\.App $([regex]::Escape($_))\." })
}

# The dotnet muxer to drive for $Versions: the system one when it already has every runtime major
# they need, otherwise the one in Get-ExmodDotnetDir, provisioned first. The global muxer ignores
# DOTNET_ROOT, so runtimes provisioned into .dotnet are only visible through .dotnet/dotnet - which
# is what lets a machine with only .NET 10 installed still run the 1.21 and 1.20 lanes.
# -NoProvision returns that local muxer's path without provisioning; it may not exist.
function Resolve-DotnetHost([string[]]$Versions, [switch]$NoProvision) {
  $missing = @(Get-MissingRuntimeMajors $Versions)
  if ($missing.Count -eq 0) { return 'dotnet' }
  if ($NoProvision) { return (Join-Path (Get-ExmodDotnetDir) "dotnet$ExeSuffix") }
  Write-Host "Missing .NET runtime major(s) system-wide: $($missing -join ', ') - provisioning a local .dotnet..."
  Invoke-ProvisionDotnet @('-Version', ($Versions.Count -eq 1 ? $Versions[0] : 'all'))
  return (Join-Path (Get-ExmodDotnetDir) "dotnet$ExeSuffix")
}

# The name of the series' override variable: VINTAGE_STORY for 1.22, VINTAGE_STORY_121 for 1.21, VINTAGE_STORY_120
# for 1.20.
function Get-GameInstallVariable([string]$Slug) {
  if ($Slug -eq '1.22') { return 'VINTAGE_STORY' }
  return "VINTAGE_STORY_$($Slug.Replace('.', ''))"
}

# The install the series' override variable (Get-GameInstallVariable) names, the one the builds take before any
# lookup; $null when it is unset or empty. The folder may not exist.
function Get-GameInstallOverride([string]$Slug) {
  $value = [Environment]::GetEnvironmentVariable((Get-GameInstallVariable $Slug))
  if ($value) { return $value }
  return $null
}

# Every folder that may hold a $Kind install of series $Slug, in the order they are tried: the
# series' override variable (Get-GameInstallOverride) when set, this OS's client slot in the user
# store, then the nearest .game/<slug>-<kind>, .game/<slug>-<platform> and .game/<slug> holding the
# kind's entry assembly, each searched from $RepoRoot upward. A name found nowhere is left out; the
# client slot is always listed, whether or not it exists.
function Get-GameInstallCandidates([string]$Slug, [string]$Kind) {
  $entry = if ($Kind -eq 'server') { 'VintagestoryServer.dll' } else { 'Vintagestory.dll' }
  $out = @(Get-ClientSlot $Slug)
  $override = Get-GameInstallOverride $Slug
  if ($override) { $out = @($override) + $out }
  foreach ($name in @("$Slug-$Kind", "$Slug-$PlatformSlot", $Slug)) {
    $hit = Find-ExmodAbove ".game/$name/$entry"
    if ($hit) { $out += Split-Path $hit -Parent }
  }
  return $out
}

# A provisioned game install for $Version that can actually run here, preferring $Kind, from
# Get-GameInstallCandidates. A client package is a superset of a server one, so the client slot is
# searched even for a server. Provisions one when none answers, to provision game's default -Dest
# for $Kind.
function Resolve-GameInstall([string]$Version = $CurrentGameVersion, [string]$Kind = 'server') {
  if ($Kind -notin @('server', 'client')) { throw "Kind must be 'server' or 'client'." }
  $slug = ($Version -split '\.')[0..1] -join '.'
  $entry = if ($Kind -eq 'server') { 'VintagestoryServer.dll' } else { 'Vintagestory.dll' }

  # The entry assembly is in the archive for every platform; the native libraries beside it are not.
  # A package left over from another OS has the dll and none of them, and starts only far enough to
  # fail, so it does not count as an install here.
  $find = {
    foreach ($c in (Get-GameInstallCandidates $slug $Kind)) {
      if ((Test-Path (Join-Path $c $entry)) -and (Test-Path (Get-NativeMarker $c))) { return $c }
    }
    return $null
  }

  $hit = & $find
  if ($hit) { return $hit }

  Write-Host "No usable $Kind install for $Version - provisioning one..."
  $provisionArgs = @('-Version', $Version, '-Kind', $Kind)
  Invoke-ProvisionGame $provisionArgs

  $hit = & $find
  if (-not $hit) {
    throw "Provisioning completed but no usable $Kind install was found in $(Get-ClientSlot $slug) or a .game/$slug above $RepoRoot."
  }
  return $hit
}

# Every mod/sample the manifest names, as built output directories (the folder holding modinfo.json
# and the dll). A mod that has not been built yet is built first, so a fresh clone still works.
function Get-BuiltModDirs([string]$Configuration = 'Debug') {
  $out = @()
  foreach ($target in (Get-ExmodBuildTargets).GetEnumerator()) {
    $srcDir = Split-Path $target.Value -Parent
    $built = Join-Path $srcDir "bin/$Configuration/Mods/mod"
    if (-not (Test-Path (Join-Path $built 'modinfo.json'))) {
      Write-Host "Building $($target.Key) (not yet built) ..."
      dotnet build $target.Value -c $Configuration -clp:ErrorsOnly | Out-Host
      if ($LASTEXITCODE -ne 0) { throw "Build of $($target.Value) failed." }
    }
    $out += $built
  }
  return $out
}

# Resolves each caller-supplied path to one or more mod folders, so both "path/to/one/mod" and
# "path/to/several/mods" work wherever a -Mods list is accepted.
function Resolve-ModDirs([string[]]$Dirs) {
  $out = @()
  foreach ($d in $Dirs) {
    $full = if ([System.IO.Path]::IsPathRooted($d)) { $d } else { Join-Path $RepoRoot $d }
    if (-not (Test-Path $full)) { throw "Mod path not found: $full" }
    if (Test-Path (Join-Path $full 'modinfo.json')) {
      $out += $full
    }
    else {
      $subs = @(Get-ChildItem $full -Directory | Where-Object { Test-Path (Join-Path $_.FullName 'modinfo.json') })
      if (-not $subs) { throw "'$full' is neither a mod folder (no modinfo.json) nor a folder of mod folders." }
      $out += @($subs.FullName)
    }
  }
  return $out
}

#region Dependency mods

# A version string with any prerelease suffix (everything from the first '-' on) stripped, cast to
# [version] so two versions compare numerically rather than lexically ("0.7.10" > "0.7.9").
function Get-VersionCore([string]$Version) {
  return [version](($Version -split '-', 2)[0])
}

# The project of the mod $Id in the checkout at $Dir, or $null when $Dir holds no exmod.json, does
# not list $Id under `mods` or lacks the mod's folder. The manifest is read raw rather than through
# Get-ExmodManifest, which is fixed to this checkout's $RepoRoot.
function Get-ExmodDirMod([string]$Dir, [string]$Id) {
  $manifestPath = Join-Path $Dir 'exmod.json'
  if (-not (Test-Path $manifestPath -ErrorAction SilentlyContinue)) { return $null }
  $sib = $null
  try { $sib = Get-Content $manifestPath -Raw -ErrorAction Stop | ConvertFrom-Json } catch { return $null }
  if (-not $sib.PSObject.Properties['mods']) { return $null }
  $entry = $sib.mods.PSObject.Properties[$Id]
  if (-not $entry) { return $null }
  $modPath = Join-Path $Dir $entry.Value.path
  if (-not (Test-Path $modPath)) { return $null }
  return Find-SingleCsproj (Get-ModProjectDir $modPath) "sibling mods.$Id"
}

# The workspace-sibling project for a dependency id, or $null when none names it. The exlib checkout
# the build compiles against (Get-ScenarioExlibRoot: $env:ExlibRoot, else the exlib beside the
# nearest Directory.Build.props) is asked first, so a run stages what it compiled; otherwise the
# first directory next to this checkout whose exmod.json lists $Id under `mods`.
function Get-ExmodDependencySiblingProject([string]$Id) {
  if (Get-Command Get-ScenarioExlibRoot -ErrorAction SilentlyContinue) {
    $root = Get-ScenarioExlibRoot
    if ($root -and (Test-Path $root) -and (Join-Path (Resolve-Path $root).ProviderPath '.') -ne (Join-Path $RepoRoot '.')) {
      $found = Get-ExmodDirMod (Resolve-Path $root).ProviderPath $Id
      if ($found) { return $found }
    }
  }
  $parent = Split-Path $RepoRoot -Parent
  if (-not $parent -or -not (Test-Path $parent)) { return $null }
  foreach ($dir in Get-ChildItem $parent -Directory -ErrorAction SilentlyContinue) {
    if ($dir.FullName -eq $RepoRoot) { continue }
    $found = Get-ExmodDirMod $dir.FullName $Id
    if ($found) { return $found }
  }
  return $null
}

# The ModDB release to use for $Id at floor $Floor: the release whose modversion equals the floor
# exactly, else the lowest modversion above it. A prerelease floor ModDB never carries (it only ever
# publishes stable releases) fails naming the two branches that do carry one.
function Resolve-ModDbRelease([string]$Id, [string]$Floor) {
  $record = Invoke-RestMethod -Uri "https://mods.vintagestory.at/api/mod/$Id" -TimeoutSec 15
  if (-not $record.mod.releases) { throw "ModDB has no releases for '$Id'." }
  $exact = $record.mod.releases | Where-Object { $_.modversion -eq $Floor } | Select-Object -First 1
  if ($exact) { return $exact }
  $floorCore = Get-VersionCore $Floor
  $above = @($record.mod.releases | Where-Object { (Get-VersionCore $_.modversion) -gt $floorCore }) |
    Sort-Object { Get-VersionCore $_.modversion }
  if ($above) { return $above[0] }
  if ($Floor -match '-') {
    throw "No ModDB release of '$Id' at or above prerelease floor $Floor - ModDB does not carry prereleases. Name 'url' or 'github' for it in exmod.json's depends.$Id."
  }
  throw "No ModDB release of '$Id' at or above $Floor."
}

# Extracts $Zip into $Dest (replaced if present), unwrapping one top-level folder when the archive
# wraps its content that way (GitHub's "download zip" habit) - the same shape ExlibVerify's
# ModSource.Load applies to a mod zip.
function Expand-DependencyZip([string]$Zip, [string]$Dest) {
  if (Test-Path $Dest) { Remove-Item -Recurse -Force $Dest }
  New-Item -ItemType Directory -Force -Path $Dest | Out-Null
  Expand-Archive -Path $Zip -DestinationPath $Dest -Force
  if (Test-Path (Join-Path $Dest 'modinfo.json')) { return }
  $inner = Get-ChildItem $Dest -Directory | Where-Object { Test-Path (Join-Path $_.FullName 'modinfo.json') } |
    Select-Object -First 1
  if (-not $inner) { throw "$Zip has no modinfo.json at its root or one level down." }
  Get-ChildItem $inner.FullName -Force | Move-Item -Destination $Dest -Force
  Remove-Item -Recurse -Force $inner.FullName
}

# One dependency, resolved: a workspace sibling's build output (built first if missing; the exlib
# checkout Get-ScenarioExlibRoot names first, then the directories beside this checkout), else a
# cached extraction reused when its version already matches the floor, else a fresh download - the
# manifest's depends.<Id>.url (with {version}/{id} substituted), else depends.<Id>.github
# (owner/repo, resolved against its v<version> release tag), else the ModDB API. Downloads land
# under $RepoRoot/.exmod/cache and extract under $RepoRoot/.exmod/mods/<Id>.
function Resolve-OneDependency([string]$Id, [string]$Floor, [string]$Configuration) {
  $siblingProject = Get-ExmodDependencySiblingProject $Id
  if ($siblingProject) {
    $srcDir = Split-Path $siblingProject -Parent
    $built = Join-Path $srcDir "bin/$Configuration/Mods/mod"
    # A sibling another platform builds (a WSL checkout seen from Windows) is that platform's to
    # build, but its built mod is managed code and assets and runs anywhere: it is staged as it
    # stands, and only a sibling with no build falls back to the release the floor names.
    $foreign = Test-ForeignBuildState $srcDir
    if (-not (Test-Path (Join-Path $built 'modinfo.json'))) {
      if ($foreign) {
        Write-Host "$Id : workspace sibling built on another platform and not staged - using the release instead"
        $siblingProject = $null
      }
      else {
        Write-Host "Building $Id (workspace sibling, not yet built) ..."
        dotnet build $siblingProject -c $Configuration -clp:ErrorsOnly | Out-Host
        if ($LASTEXITCODE -ne 0) { throw "Build of $siblingProject failed." }
      }
    }
    if ($siblingProject) {
      $stamp = (Get-Item (Join-Path $built 'modinfo.json')).LastWriteTime.ToString('yyyy-MM-dd HH:mm')
      $note = if ($foreign) { " (built on the other platform, $stamp; rebuild it there after a change)" } else { "" }
      Write-Host "$Id : workspace sibling, built output at $built$note"
      return [pscustomobject]@{ Id = $Id; Version = $Floor; Path = $built; Source = 'workspace sibling' }
    }
  }

  $cacheDir = Join-Path $RepoRoot ".exmod/mods/$Id"
  $cacheModinfo = Join-Path $cacheDir 'modinfo.json'
  if (Test-Path $cacheModinfo) {
    $cached = Get-Content $cacheModinfo -Raw | ConvertFrom-Json
    if ($cached.version -eq $Floor) {
      Write-Host "$Id : cached release $Floor at $cacheDir"
      return [pscustomobject]@{ Id = $Id; Version = $Floor; Path = $cacheDir; Source = 'cache' }
    }
  }

  $manifest = Get-ExmodManifest
  $dependsEntry = $null
  if ($manifest.PSObject.Properties['depends']) {
    $prop = $manifest.depends.PSObject.Properties[$Id]
    if ($prop) { $dependsEntry = $prop.Value }
  }

  $version = $Floor
  if ($dependsEntry -and $dependsEntry.PSObject.Properties['url'] -and $dependsEntry.url) {
    $url = $dependsEntry.url.Replace('{version}', $Floor).Replace('{id}', $Id)
    $sourceLabel = "download: $url"
  }
  elseif ($dependsEntry -and $dependsEntry.PSObject.Properties['github'] -and $dependsEntry.github) {
    $url = "https://github.com/$($dependsEntry.github)/releases/download/v$Floor/${Id}_$Floor.zip"
    $sourceLabel = "GitHub release: $($dependsEntry.github) v$Floor"
  }
  else {
    $release = Resolve-ModDbRelease $Id $Floor
    $version = $release.modversion
    $url = $release.mainfile
    $sourceLabel = "ModDB release $version"
  }

  $cacheZipDir = Join-Path $RepoRoot '.exmod/cache'
  New-Item -ItemType Directory -Force -Path $cacheZipDir | Out-Null
  $zip = Join-Path $cacheZipDir "${Id}_$version.zip"
  if (-not (Test-Path $zip)) {
    Write-Host "Downloading $Id $version from $url"
    Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing
  }
  Expand-DependencyZip $zip $cacheDir
  Write-Host "$Id : $sourceLabel, extracted to $cacheDir"
  return [pscustomobject]@{ Id = $Id; Version = $version; Path = $cacheDir; Source = $sourceLabel }
}

# Every runtime dependency this repo does not build itself: the `dependencies` of every mod and
# sample the manifest names, minus 'game' and every id this repo's own mods/samples build, each
# resolved at the highest floor version any of them names for it. Returns an ordered list of
# @{ Id; Version; Path; Source }, in the order the ids were first seen.
function Resolve-DependencyMods([string]$Configuration = 'Debug') {
  $builtIds = @(@((Get-ExmodMods).Keys) + @((Get-ExmodSamples).Keys))

  $floors = [ordered]@{}
  foreach ($m in (@((Get-ExmodMods).Values) + @((Get-ExmodSamples).Values))) {
    $modinfoPath = Join-Path (Split-Path $m.Project -Parent) 'modinfo.json'
    if (-not (Test-Path $modinfoPath)) { continue }
    $modinfo = Get-Content $modinfoPath -Raw | ConvertFrom-Json
    if (-not $modinfo.dependencies) { continue }
    foreach ($dep in $modinfo.dependencies.PSObject.Properties) {
      if ($dep.Name -eq 'game') { continue }
      if ($builtIds -contains $dep.Name) { continue }
      if (-not $floors.Contains($dep.Name) -or (Get-VersionCore $dep.Value) -gt (Get-VersionCore $floors[$dep.Name])) {
        $floors[$dep.Name] = $dep.Value
      }
    }
  }

  $out = @()
  foreach ($id in $floors.Keys) {
    $out += Resolve-OneDependency $id $floors[$id] $Configuration
  }
  return $out
}

#endregion

#region Command registry

# Every command registers itself here, next to its own implementation, so the help text and the
# dispatch table cannot disagree about what exists.
$Script:ExmodCommands = [ordered]@{}

# Group orders the summary and titles its sections.
$Script:ExmodGroups = [ordered]@{
  start   = 'first run'
  source  = 'source'
  run     = 'run'
  package = 'package'
  machine = 'machine'
}

# Registers one command. Summary is its line in the grouped list; Detail is what `exmod help <name>`
# prints; Action receives the arguments after the command name as a string array. -Hidden leaves it
# out of the grouped list; `exmod help <name>` still prints its Detail.
function Add-ExmodCommand {
  param(
    [Parameter(Mandatory)][string]$Group,
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][string]$Summary,
    [Parameter(Mandatory)][string]$Detail,
    [Parameter(Mandatory)][scriptblock]$Action,
    [string[]]$Alias = @(),
    [switch]$Hidden
  )
  if (-not $Script:ExmodGroups.Contains($Group)) { throw "Unknown command group '$Group'." }
  $Script:ExmodCommands[$Name] = [pscustomobject]@{
    Group   = $Group
    Name    = $Name
    Summary = $Summary
    Detail  = $Detail.Trim()
    Action  = $Action
    Alias   = $Alias
    Hidden  = [bool]$Hidden
  }
}

function Resolve-ExmodCommand([string]$Name) {
  if (-not $Name) { return $null }
  if ($Script:ExmodCommands.Contains($Name)) { return $Script:ExmodCommands[$Name] }
  foreach ($c in $Script:ExmodCommands.Values) {
    if ($c.Alias -contains $Name) { return $c }
  }
  return $null
}

function Show-ExmodHelp([string]$Name) {
  if ($Name) {
    $cmd = Resolve-ExmodCommand $Name
    if (-not $cmd) {
      Write-Host "exmod: no such command: $Name" -ForegroundColor Red
      Show-ExmodHelp
      exit 1
    }
    Write-Host ''
    Write-Host $cmd.Detail
    Write-Host ''
    return
  }

  Write-Host ''
  Write-Host 'exmod - every task in this repo, from a fresh clone to a tagged release.'
  Write-Host ''
  Write-Host '  exmod <command> [arguments]        exmod help <command> for one in detail'
  $listed = @($Script:ExmodCommands.Values | Where-Object { -not $_.Hidden })
  $width = ($listed | ForEach-Object { $_.Name.Length } | Measure-Object -Maximum).Maximum
  foreach ($group in $Script:ExmodGroups.Keys) {
    $members = @($listed | Where-Object { $_.Group -eq $group })
    if (-not $members) { continue }
    Write-Host ''
    Write-Host $Script:ExmodGroups[$group] -ForegroundColor Cyan
    foreach ($c in $members) {
      Write-Host ('  {0}  {1}' -f $c.Name.PadRight($width), $c.Summary)
    }
  }
  Write-Host ''
}

#endregion

#region WSL

# The distro and Linux path behind a Windows path into a WSL share, \\wsl.localhost\<distro>\... or
# \\wsl$\<distro>\... in either slash direction and any case, as @{ Distro; LinuxPath }. The share's
# root, with or without a trailing slash, is LinuxPath '/'. $null for any other path.
function Get-WslShare([string]$Path) {
  if ($Path -notmatch '^[\\/]{2}wsl(\.localhost|\$)[\\/]([^\\/]+)([\\/].*)?$') { return $null }
  $linux = "$($Matches[3])".Replace('\', '/').TrimEnd('/')
  return [pscustomobject]@{ Distro = $Matches[2]; LinuxPath = ($linux ? $linux : '/') }
}

# Whether $Command with $Argv runs on Windows for a checkout on a WSL share instead of being handed
# to the distro: client, logs, help, every machine-group command, provision game -Kind client, which
# installs into the Windows user store, and provision vsdbg, which Windows leaves to the C#
# extension. Aliases resolve to their command first.
function Test-ExmodWindowsSideCommand([string]$Command, [string[]]$Argv = @()) {
  $cmd = Resolve-ExmodCommand $Command
  $name = if ($cmd) { $cmd.Name } else { $Command }
  if ($name -in @('client', 'logs', 'help')) { return $true }
  if ($cmd -and $cmd.Group -eq 'machine') { return $true }
  if ($name -eq 'provision') {
    if (@($Argv)[0] -eq 'vsdbg') { return $true }
    return (@($Argv)[0] -eq 'game') -and ((Get-Opt $Argv '-Kind' 'server') -eq 'client')
  }
  return $false
}

# Runs `bash scripts/exmod.sh <Argv>` inside WSL distro $Distro with $LinuxPath as the working
# directory, its output passed to the host, and returns its exit code. The arguments reach bash
# through wsl.exe --exec, so no shell expands or splits them. Windows only; the checkout's own
# launcher picks the tools and pwsh on the Linux side.
function Invoke-ExmodInWsl([string]$Distro, [string]$LinuxPath, [string[]]$Argv) {
  & wsl.exe -d $Distro --cd $LinuxPath --exec bash scripts/exmod.sh @Argv | Out-Host
  return $LASTEXITCODE
}

# Whether this is a WSL distro that can start Windows programs: Linux with the WSLInterop or
# WSLInterop-late binfmt handler registered. $false on Windows and macOS.
function Test-WslInterop {
  if ($OnWindows -or $IsMacOS) { return $false }
  return (Test-Path '/proc/sys/fs/binfmt_misc/WSLInterop') -or (Test-Path '/proc/sys/fs/binfmt_misc/WSLInterop-late')
}

# $Path converted by wslpath: to its Windows form with -ToWindows (a distro path becomes
# \\wsl.localhost\<distro>\...), else a Windows path to the form Linux reaches it by (/mnt/c/...).
# The path need not exist. Throws when wslpath fails. WSL only.
function Convert-WslPath([string]$Path, [switch]$ToWindows) {
  $out = & wslpath ($ToWindows ? '-w' : '-u') $Path
  if ($LASTEXITCODE -ne 0 -or -not $out) { throw "wslpath could not convert '$Path'." }
  return "$out".Trim()
}

# The first line cmd.exe prints for $Line on Windows, CR trimmed, or $null when it prints nothing,
# fails, or cmd.exe cannot be started. cmd.exe's warning about a Linux working directory goes to
# stderr and is dropped. cmd.exe gets an empty stdin: interop hands a Windows program this process's
# stdin otherwise, and it reads what it finds there. WSL only.
function Invoke-WindowsCmd([string]$Line) {
  $out = @(try { $null | & cmd.exe /c $Line 2>$null } catch { })
  if ($LASTEXITCODE -ne 0 -or -not $out) { return $null }
  $first = "$($out[0])".TrimEnd("`r").Trim()
  return ($first ? $first : $null)
}

# Windows' user store, %LOCALAPPDATA%\exmod as a Windows path, read through cmd.exe; $null when
# %LOCALAPPDATA% cannot be read. WSL only.
function Get-WindowsUserStore {
  $local = Invoke-WindowsCmd 'echo %LOCALAPPDATA%'
  if (-not $local -or $local -eq '%LOCALAPPDATA%') { return $null }
  return "$local\exmod"
}

# The Windows path of the first $Name on Windows' PATH (`where <name>`), or $null when there is
# none. WSL only.
function Get-WindowsProgram([string]$Name) {
  return Invoke-WindowsCmd "where $Name"
}

#endregion

#region GPU preference

# Windows renders a program on the GPU that drives the display unless this key holds a value named
# by the program's full path; 'GpuPreference=2;' asks for the high-performance GPU.
$GpuPreferencesKey = 'HKCU\Software\Microsoft\DirectX\UserGpuPreferences'
$HighPerformanceGpu = 'GpuPreference=2;'

# Gives the program at $ExePath, a full Windows path such as a client slot's Vintagestory.exe, the
# high-performance GPU under $GpuPreferencesKey. A value for that path exists when `reg query`
# exits 0 (WSL) or GetValue returns non-null (Windows). No value: writes $HighPerformanceGpu. A
# string value (REG_SZ, REG_EXPAND_SZ) with a `GpuPreference=` entry is the user's choice and is
# kept; one without gets $HighPerformanceGpu appended, its other entries kept and a `;` put before
# it when the value lacks a trailing one, and is written back as REG_SZ. A value of another type is
# kept with one warning. Reads and writes through the HKCU: drive on Windows and through reg.exe
# from WSL with interop, which gets an empty stdin as cmd.exe does in Invoke-WindowsCmd. Prints one
# line when it writes; a registry that cannot be read or written prints a warning and returns, since
# the game still runs without a preference. -DryRun writes nothing and prints `gpu: <value>` when
# the value holds a preference, `gpu: <value>, would append GpuPreference=2;` when it does not, and
# `gpu: none, would register GpuPreference=2;` when there is none.
function Register-ClientGpuPreference([string]$ExePath, [switch]$DryRun) {
  $drivePath = "HKCU:\$($GpuPreferencesKey.Substring(5))"
  $exists = $false
  $current = $null
  try {
    if ($OnWindows) {
      $key = Get-Item -LiteralPath $drivePath -ErrorAction SilentlyContinue
      if ($key) { $current = $key.GetValue($ExePath) }
      $exists = $null -ne $current
    }
    else {
      $out = @($null | & reg.exe query $GpuPreferencesKey /v $ExePath 2>$null)
      $exists = $LASTEXITCODE -eq 0
      if ($exists) {
        $line = $out | Where-Object { "$_" -match '\s{4}REG_[A-Z_]+' } | Select-Object -First 1
        if ("$line" -match '\s{4}(REG_(?:EXPAND_)?SZ)(?:\s{4}(.*))?$') { $current = "$($Matches[2])" }
      }
    }
  }
  catch {
    Write-Warning "Could not read the GPU preference for $ExePath : $($_.Exception.Message)"
    return
  }

  if ($exists -and $current -isnot [string]) {
    Write-Warning "The GPU preference value for $ExePath is not a string; left as it is."
    return
  }
  if ($exists -and $current -match '(^|;)\s*GpuPreference=') {
    if ($DryRun) { Write-Host "gpu: $current" }
    return
  }
  if ($DryRun) {
    Write-Host ($exists ? "gpu: $current, would append $HighPerformanceGpu" : "gpu: none, would register $HighPerformanceGpu")
    return
  }
  $value = if ($exists -and $current -and -not $current.TrimEnd().EndsWith(';')) { "$current;$HighPerformanceGpu" } else { "$current$HighPerformanceGpu" }
  try {
    if ($OnWindows) {
      if (-not (Test-Path -LiteralPath $drivePath)) { New-Item -Path $drivePath -Force | Out-Null }
      New-ItemProperty -LiteralPath $drivePath -Name $ExePath -Value $value -PropertyType String -Force | Out-Null
    }
    else {
      $null | & reg.exe add $GpuPreferencesKey /v $ExePath /t REG_SZ /d $value /f *> $null
      if ($LASTEXITCODE -ne 0) { throw "reg.exe add exited with $LASTEXITCODE." }
    }
  }
  catch {
    Write-Warning "Could not register the high-performance GPU for $ExePath : $($_.Exception.Message)"
    return
  }
  Write-Host "Registered $HighPerformanceGpu (the high-performance GPU) for $ExePath"
}

#endregion

# Returns the PID of the process, this one or an ancestor, that holds a FLOCK on $LockPath per /proc/locks;
# $null when /proc/locks or the file is missing or no ancestor holds it.
function Get-FlockAncestorHolder([string]$LockPath) {
  if (-not (Test-Path -LiteralPath '/proc/locks') -or -not (Test-Path -LiteralPath $LockPath)) { return $null }
  $st = @((& stat -L -c '%Hd %Ld %i' $LockPath 2>$null) -split '\s+' | Where-Object { $_ })
  if ($st.Count -ne 3) { return $null }
  $key = '{0:x2}:{1:x2}:{2}' -f [int]$st[0], [int]$st[1], $st[2]
  $holders = @(Get-Content -LiteralPath '/proc/locks' | ForEach-Object {
      $f = $_ -split '\s+' | Where-Object { $_ }
      if ($f.Count -ge 6 -and $f[1] -eq 'FLOCK' -and $f[5] -eq $key) { [int]$f[4] }
    })
  if (-not $holders) { return $null }
  $walk = $PID
  while ($walk -gt 1) {
    if ($walk -in $holders) { return $walk }
    $stat = Get-Content -LiteralPath "/proc/$walk/stat" -ErrorAction SilentlyContinue
    if (-not $stat) { return $null }
    $walk = [int]($stat.Substring($stat.LastIndexOf(')') + 2).Split(' ')[1])
  }
  return $null
}

# Runs $Run with an exclusive flock(2) on $LockPath held. The lock is taken in the kernel by a `flock`
# child that waits up to $LockWait seconds, prints `taken` and then blocks reading its stdin; closing
# that pipe, or this process dying, releases it. A take that runs out throws "<Label> <LockPath> not
# taken in <LockWait> s". -Report prints the take and release lines with their clock time and the
# seconds waited and held. A FLOCK lock on $LockPath that /proc/locks shows held by this process or one
# of its ancestors counts as held: $Run runs with no take and -Report prints `build lock: taken <path>
# by parent <pid> at <time>`. Without /proc/locks the lock is always taken.
function Invoke-WithFlock([string]$LockPath, [int]$LockWait, [scriptblock]$Run, [string]$Label = 'lock', [switch]$Report) {
  $flockCmd = Get-Command flock -CommandType Application -TotalCount 1 -ErrorAction SilentlyContinue
  if (-not $flockCmd) { throw "flock was not found on PATH; $Label $LockPath cannot be taken." }
  New-Item -ItemType Directory -Force -Path (Split-Path ([System.IO.Path]::GetFullPath($LockPath)) -Parent) | Out-Null
  $parentHolder = Get-FlockAncestorHolder $LockPath
  if ($parentHolder) {
    if ($Report) { Write-Host ("build lock: taken {0} by parent {1} at {2:HH:mm:ss}" -f $LockPath, $parentHolder, (Get-Date)) }
    & $Run
    return
  }
  $startInfo = [System.Diagnostics.ProcessStartInfo]::new($flockCmd.Source)
  foreach ($a in @('-w', "$LockWait", '-o', $LockPath, '-c', 'echo taken; read -r _')) { $startInfo.ArgumentList.Add($a) }
  $startInfo.RedirectStandardInput = $true
  $startInfo.RedirectStandardOutput = $true
  $startInfo.UseShellExecute = $false
  $lockAsked = Get-Date
  $lockHelper = [System.Diagnostics.Process]::Start($startInfo)
  if ($lockHelper.StandardOutput.ReadLine() -ne 'taken') {
    $lockHelper.WaitForExit()
    throw "$Label $LockPath not taken in $LockWait s"
  }
  $lockTaken = Get-Date
  if ($Report) { Write-Host ("build lock: taken {0} at {1:HH:mm:ss} after {2:0} s" -f $LockPath, $lockTaken, ($lockTaken - $lockAsked).TotalSeconds) }
  try { & $Run }
  finally {
    $lockHelper.StandardInput.Close()
    $lockHelper.WaitForExit()
    if ($Report) {
      $lockReleased = Get-Date
      Write-Host ("build lock: released {0} at {1:HH:mm:ss}, held {2:0} s" -f $LockPath, $lockReleased, ($lockReleased - $lockTaken).TotalSeconds)
    }
  }
}

# Runs $Body with the build lock named by $env:EXMOD_BUILD_LOCK held, waiting up to
# $env:EXMOD_BUILD_LOCK_WAIT seconds (default 3000). With the variable unset, or while this process
# or a parent exmod already holds the lock (EXMOD_BUILD_LOCK_HELD), $Body just runs; so does a lock
# held by an ancestor process, such as a `flock` wrapped round the command.
function Invoke-WithBuildLock([scriptblock]$Body) {
  $path = $env:EXMOD_BUILD_LOCK
  if (-not $path -or $env:EXMOD_BUILD_LOCK_HELD) { & $Body; return }
  $wait = if ($env:EXMOD_BUILD_LOCK_WAIT) { [int]$env:EXMOD_BUILD_LOCK_WAIT } else { 3000 }
  Invoke-WithFlock $path $wait -Label 'build lock' -Report -Run {
    $env:EXMOD_BUILD_LOCK_HELD = '1'
    try { & $Body } finally { $env:EXMOD_BUILD_LOCK_HELD = $null }
  }
}

# The machine's memory budget in whole GiB (at least 1): $env:EXMOD_MEMORY_GB when set, else MemTotal from
# /proc/meminfo ($env:EXMOD_MEMINFO names another file, for tests) rounded down to whole GiB, less 10. Read at every
# call. $null where the meminfo file is missing (Windows) or has no MemTotal line: no budget applies there.
function Get-ExmodMemoryBudget {
  $meminfo = if ($env:EXMOD_MEMINFO) { $env:EXMOD_MEMINFO } else { '/proc/meminfo' }
  if (-not (Test-Path -LiteralPath $meminfo -PathType Leaf)) { return $null }
  if ($env:EXMOD_MEMORY_GB) { return [Math]::Max(1, [int]$env:EXMOD_MEMORY_GB) }
  $m = [regex]::Match([System.IO.File]::ReadAllText($meminfo), '(?m)^MemTotal:\s+(\d+) kB')
  if (-not $m.Success) { return $null }
  return [Math]::Max(1, [int][Math]::Floor([double]$m.Groups[1].Value / 1048576) - 10)
}

# Takes a share of $Gb GiB of the machine's memory budget, waiting until it is granted. The budget is Get-ExmodMemoryBudget
# (MemTotal less 10 GiB, or $env:EXMOD_MEMORY_GB). A share above the budget is cut to the budget with a line saying so.
# On a system with a process table ($env:EXMOD_PROC_DIR, default /proc; none on Windows) the grant is by real use and no
# waiter holds a lock or a booking while it waits. charge is what the share is expected to reach: with 5 or more rows of
# $env:EXMOD_MEMORY_LOG (default ~/.cache/exmod/memory-peaks.jsonl, its last 8 MiB) of this label and share size, the
# p95 of the last 50 peaks plus 1 GiB, at least 1 and at most the budget, so it may exceed the share; otherwise the
# share. Each second the waiter takes turn.lock for one decision (retrying after 100 ms when it is held). A waiter that
# is not granted at its first decision leaves waiting-<id>.json {owner, label, gb, charge, asked} until it is granted or
# gives up, and the waiters that asked before this one are ahead of it. It is granted when no live booked-<id>.json
# exists and nobody is ahead, or when both of these hold: room = MemAvailable less $env:EXMOD_MEMORY_FLOOR_GB GiB
# (default 10) is at least its charge, and the charges of the live bookings (gb where a booking has none) plus its
# charge are at most this run's budget. The waiters ahead do not count, so a run that fits is granted past a larger one
# that does not; but when any waiter ahead has asked more than $env:EXMOD_MEMORY_STARVE_S seconds ago (default 1200) no
# run passes it and a run is granted only when it has nobody ahead.
# Bookings and waiting files whose owner is dead are ignored and deleted. The grant writes booked-<id>.json {owner, gb,
# charge, pids} before the turn is released, and the took line ends `(real use: <h> GiB available)`.
# Without a process table the waiter takes turn.lock and keeps it, keeps the first $Gb free of the budget's files
# <i>.lock in the memory dir (one per GiB, held open with FileShare.None, flock(2) on Linux) and re-probes each second
# until it holds $Gb; it is granted when MemAvailable (meminfo) is at least $Gb GiB or when every file was free. With
# $env:EXMOD_MEMORY_PRIORITY=1 it holds one of priority-0.lock .. priority-15.lock while it waits (retrying each second
# when all 16 are held), and a waiter without priority that holds the turn gives it up while one is held. A waiter
# that cannot get the turn or a priority file there prints `memory: <Label> waits for the turn at HH:mm:ss` (or `waits
# for a priority file`) and invokes $OnWait, once.
# Prints `memory: <Label> took <k> GiB of <B> at HH:mm:ss after <w> s`, once `memory: <Label> waits for <k> GiB at
# HH:mm:ss: <f> of <B> GiB free, MemAvailable <a> GiB` when the first probe does not grant (f is room, rounded down, on
# the real-use path, where `; <s> of <B> GiB charged to running hosts` follows when the budget is what refuses and
# `; ahead: <label> (<g> GiB), ...` in asking order when others are ahead), and appends one tab-separated row to waits.tsv in the memory dir: grant epoch s, wait s, GiB taken,
# budget GiB, free GiB at the first probe, MemAvailable GiB at the grant, priority 0 or 1, label, working directory. A
# row that cannot be written is ignored.
# While the hold file $HoldFile stands, nothing is granted, with or without a process table: the waiter gives up its
# waiting file, turn, priority file and lock files, keeps its place in the arrival order, prints `hold: waiting on <file>,
# pid <n>` (`pid none` for a legacy file) at once and every $env:EXMOD_HOLD_REPORT_S seconds (default 60), and invokes
# $OnWait, once; the wait has no timeout of its own. The file stands while the pid on its first line is a live process.
# A file whose first line is no positive whole number is legacy and stands for 4 hours from its last write. A dead pid
# and an older legacy file are ignored, with one `hold: <file> ignored, ...` line. A run whose $env:EXMOD_HOLD_PID equals
# the pid on the first line passes. $HoldFile defaults to Get-ExmodHoldFile; $null or a missing file holds nothing.
# Only Get-FlockAncestorHolder is called when $HoldFile is given, so a -Parallel runspace takes both functions as text
# and passes -HoldFile.
# $Gb: GiB to take, at least 1. $Label: names the holder in the lines and the log row. $OnWait: invoked once, with no
# arguments, when the first waits line is printed. $Abort: polled each second while waiting; when it returns true the wait
# ends by throwing a System.OperationCanceledException, with nothing taken. $Filtered: the run is filtered; the charge reads only recorded rows of the
# same label, share and filtered flag. $Source: where the share's size came from; when given, the took line carries `(share: <Source>)`.
# Returns {Gb; Budget; Label; Streams; Taken; Waited; Record; Released} (Waited in s; Record the path of its booked-<id>.json
# in the memory dir, {owner, gb, charge, pids}, where the sampler writes the host PIDs; Streams empty on the real-use path),
# or $null where there is no meminfo file. Throws when $env:EXMOD_BUILD_LOCK_HELD is set or a parent process holds
# $env:EXMOD_BUILD_LOCK (a holder of the build lock must never wait for memory) and when a slot file cannot be opened;
# every stream held is disposed first. When the process dies the OS drops a share held as lock files, and a later decision
# ignores and deletes a share held as a booked-<id>.json.
function Lock-ExmodMemory([int]$Gb, [string]$Label, [scriptblock]$OnWait, [switch]$Filtered, [scriptblock]$Abort, [string]$Source, [string]$HoldFile) {
  if (-not $PSBoundParameters.ContainsKey('HoldFile')) { $HoldFile = Get-ExmodHoldFile }
  if ($env:EXMOD_BUILD_LOCK_HELD) { throw "memory share asked for by $Label while the build lock is held" }
  if ($env:EXMOD_BUILD_LOCK) {
    $outer = Get-FlockAncestorHolder $env:EXMOD_BUILD_LOCK
    if ($outer) { throw "exmod takes the build lock itself: $env:EXMOD_BUILD_LOCK is held by parent process $outer; run it without the outer flock on that lock." }
  }
  $meminfo = if ($env:EXMOD_MEMINFO) { $env:EXMOD_MEMINFO } else { '/proc/meminfo' }
  if (-not (Test-Path -LiteralPath $meminfo -PathType Leaf)) { return $null }
  $budget = $null
  if ($env:EXMOD_MEMORY_GB) { $budget = [Math]::Max(1, [int]$env:EXMOD_MEMORY_GB) }
  else {
    $m = [regex]::Match([System.IO.File]::ReadAllText($meminfo), '(?m)^MemTotal:\s+(\d+) kB')
    if (-not $m.Success) { return $null }
    $budget = [Math]::Max(1, [int][Math]::Floor([double]$m.Groups[1].Value / 1048576) - 10)
  }
  $take = [Math]::Max(1, $Gb)
  if ($take -gt $budget) {
    Write-Host "memory: $Label asks $take GiB, over the $budget GiB budget; taking $budget"
    $take = $budget
  }
  $dir = if ($env:EXMOD_MEMORY_DIR) { $env:EXMOD_MEMORY_DIR } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.cache/exmod/memory' }
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  $priority = $env:EXMOD_MEMORY_PRIORITY -eq '1'
  $open = {
    param($path)
    try { [System.IO.File]::Open($path, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None) }
    catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] { throw }
    catch [System.IO.IOException] { $null }
  }
  $available = {
    $a = [regex]::Match([System.IO.File]::ReadAllText($meminfo), '(?m)^MemAvailable:\s+(\d+) kB')
    if ($a.Success) { [double]$a.Groups[1].Value / 1048576 } else { [double]::MaxValue }
  }
  $procDir = if ($env:EXMOD_PROC_DIR) { $env:EXMOD_PROC_DIR } else { '/proc' }
  $realUse = -not [System.OperatingSystem]::IsWindows() -and (Test-Path -LiteralPath $procDir -PathType Container)
  $floorGb = if ($env:EXMOD_MEMORY_FLOOR_GB) { [double]$env:EXMOD_MEMORY_FLOOR_GB } else { 10.0 }
  $alive = {
    param($owner)
    try { [void][System.Diagnostics.Process]::GetProcessById([int]$owner); $true } catch { $false }
  }
  $holdState = @{ Said = $null; Next = [DateTime]::MinValue; Waited = $false }
  $reportS = if ($env:EXMOD_HOLD_REPORT_S) { [double]$env:EXMOD_HOLD_REPORT_S } else { 60.0 }
  $ignoreHold = {
    param($why)
    if ($holdState.Said -ne $why) { $holdState.Said = $why; Write-Host "hold: $HoldFile ignored, $why" }
  }
  $holding = {
    if (-not $HoldFile) { return $false }
    try {
      if (-not [System.IO.File]::Exists($HoldFile)) { return $false }
      $first = [string]([System.IO.File]::ReadAllLines($HoldFile) | Select-Object -First 1)
      $written = [System.IO.File]::GetLastWriteTimeUtc($HoldFile)
    }
    catch [System.IO.IOException] { return $false }
    $holder = 0
    if ($first -cmatch '^[0-9]+$' -and [int]::TryParse($first, [ref]$holder) -and $holder -gt 0) {
      if ($env:EXMOD_HOLD_PID -ceq $first) { return $false }
      if (-not (& $alive $holder)) { & $ignoreHold "pid $holder is dead"; return $false }
    }
    else {
      if (([DateTime]::UtcNow - $written).TotalHours -ge 4) { & $ignoreHold 'it names no pid and is older than 4 hours'; return $false }
      $holder = 'none'
    }
    if ([DateTime]::UtcNow -ge $holdState.Next) {
      $holdState.Next = [DateTime]::UtcNow.AddSeconds($reportS)
      Write-Host "hold: waiting on $HoldFile, pid $holder"
    }
    if (-not $holdState.Waited) {
      $holdState.Waited = $true
      if ($OnWait) { & $OnWait }
    }
    return $true
  }
  $reserved = @{ Live = 0; Charged = 0.0; Bad = $false }
  $headroom = {
    $reserved.Live = 0
    $reserved.Charged = 0.0
    $reserved.Bad = $false
    foreach ($file in [System.IO.Directory]::GetFiles($dir, 'booked-*.json')) {
      try { $rec = [System.IO.File]::ReadAllText($file) | ConvertFrom-Json } catch { $reserved.Bad = $true; return $null }
      if (-not (& $alive $rec.owner)) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue; continue }
      $reserved.Live++
      $reserved.Charged += if ($null -ne $rec.charge) { [double]$rec.charge } else { [double]$rec.gb }
    }
    $a = & $available
    if ($a -ge [double]::MaxValue) { return $null }
    return $a - $floorGb
  }
  $writeJson = {
    param($path, $value)
    [System.IO.File]::WriteAllText("$path.tmp", (ConvertTo-Json $value -Compress))
    [System.IO.File]::Move("$path.tmp", $path, $true)
  }
  $waitersAhead = {
    param($askedAt, $id)
    $found = foreach ($file in [System.IO.Directory]::GetFiles($dir, 'waiting-*.json')) {
      try { $rec = [System.IO.File]::ReadAllText($file) | ConvertFrom-Json } catch { continue }
      if (-not (& $alive $rec.owner)) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue; continue }
      $other = [System.IO.Path]::GetFileNameWithoutExtension($file).Substring(8)
      if ($other -eq $id) { continue }
      if ([long]$rec.asked -lt $askedAt -or ([long]$rec.asked -eq $askedAt -and [string]::CompareOrdinal($other, $id) -lt 0)) { $rec }
    }
    @($found | Sort-Object { [long]$_.asked })
  }
  $chargeOf = {
    $log = if ($env:EXMOD_MEMORY_LOG) { $env:EXMOD_MEMORY_LOG } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.cache/exmod/memory-peaks.jsonl' }
    try {
      $peaks = [System.Collections.Generic.List[double]]::new()
      $fs = [System.IO.File]::Open($log, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
      try {
        $from = [Math]::Max(0L, $fs.Length - 8388608)
        [void]$fs.Seek($from, [System.IO.SeekOrigin]::Begin)
        $text = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8).ReadToEnd()
      }
      finally { $fs.Dispose() }
      $lines = $text.Split("`n")
      $first = if ($from -gt 0) { 1 } else { 0 }
      for ($i = $lines.Count - 1; $i -ge $first -and $peaks.Count -lt 50; $i--) {
        if (-not $lines[$i].Contains($Label)) { continue }
        try { $row = $lines[$i] | ConvertFrom-Json } catch { continue }
        if ($row.label -eq $Label -and [bool]$row.filtered -eq [bool]$Filtered -and $row.shareGb -eq $take -and $null -ne $row.peakGb) { $peaks.Add([double]$row.peakGb) }
      }
      if ($peaks.Count -lt 5) { return [double]$take }
      $last = @($peaks | Sort-Object)
      $p95 = $last[[int][Math]::Ceiling(0.95 * $last.Count) - 1]
      return [Math]::Min([double]$budget, [Math]::Max(1.0, $p95 + 1.0))
    }
    catch { return [double]$take }
  }
  $starveS = if ($env:EXMOD_MEMORY_STARVE_S) { [double]$env:EXMOD_MEMORY_STARVE_S } else { 1200.0 }
  $asked = Get-Date
  $held = [System.Collections.Generic.List[object]]::new()
  $heldIndex = [System.Collections.Generic.HashSet[int]]::new()
  $turn = $null
  $priorityFile = $null
  $granted = $false
  $byUse = $null
  $probed = $false
  $announced = $false
  $stalled = @{ Done = $false }
  $stall = {
    param($what)
    if ($stalled.Done) { return }
    $stalled.Done = $true
    Write-Host ("memory: {0} waits for {1} at {2:HH:mm:ss}" -f $Label, $what, (Get-Date))
    if ($OnWait -and -not $holdState.Waited) { & $OnWait }
  }
  $record = $null
  $ticket = $null
  $freeFirst = 0
  $free = 0
  $avail = 0.0
  try {
    if ($realUse) {
      $askId = [guid]::NewGuid().ToString('N')
      $charge = & $chargeOf
      $askedAt = [DateTime]::UtcNow.Ticks
      $ticket = Join-Path $dir "waiting-$askId.json"
      $ticketed = $false
      while ($true) {
        if ($Abort -and (& $Abort)) { throw [System.OperationCanceledException]::new("memory wait for $Label abandoned") }
        if (& $holding) {
          Remove-Item -LiteralPath $ticket -Force -ErrorAction SilentlyContinue
          $ticketed = $false
          Start-Sleep -Seconds 1
          continue
        }
        $turn = & $open (Join-Path $dir 'turn.lock')
        if (-not $turn) { Start-Sleep -Milliseconds 100; continue }
        try {
          $room = & $headroom
          $avail = & $available
          $ahead = @(& $waitersAhead $askedAt $askId)
          $starved = $false
          foreach ($w in $ahead) { if (([DateTime]::UtcNow.Ticks - [long]$w.asked) -gt $starveS * 1e7) { $starved = $true } }
          $overBudget = $reserved.Charged + $charge -gt $budget
          $fits = $false
          if ($reserved.Live -eq 0 -and $ahead.Count -eq 0 -and -not $reserved.Bad) { $fits = $true }
          elseif ($null -ne $room) { $fits = $room -ge $charge -and -not $overBudget -and -not $starved }
          if (-not $probed) { $probed = $true; $freeFirst = if ($null -ne $room) { [int][Math]::Floor($room) } else { 0 } }
          if ($fits) {
            $byUse = if ($null -ne $room) { $room } else { 0.0 }
            try {
              $record = Join-Path $dir "booked-$askId.json"
              & $writeJson $record ([ordered]@{ owner = [Environment]::ProcessId; gb = $take; charge = $charge; pids = @() })
            }
            catch { $record = $null }
            Remove-Item -LiteralPath $ticket -Force -ErrorAction SilentlyContinue
            $granted = $true
            break
          }
          if (-not $ticketed) {
            $ticketed = $true
            try { & $writeJson $ticket ([ordered]@{ owner = [Environment]::ProcessId; label = $Label; gb = $take; charge = $charge; asked = $askedAt }) }
            catch { }
          }
          if (-not $announced) {
            $announced = $true
            $shown = if ($null -ne $room) { [Math]::Floor($room) } else { 0 }
            $why = ''
            if ($reserved.Live -gt 0 -and $overBudget) { $why = '; {0:0} of {1} GiB charged to running hosts' -f [Math]::Ceiling($reserved.Charged), $budget }
            if ($ahead.Count) { $why += '; ahead: ' + (@($ahead | ForEach-Object { '{0} ({1} GiB)' -f $_.label, $_.gb }) -join ', ') }
            Write-Host ("memory: {0} waits for {1} GiB at {2:HH:mm:ss}: {3} of {4} GiB free, MemAvailable {5:0.0} GiB{6}" -f $Label, $take, (Get-Date), $shown, $budget, $avail, $why)
            if ($OnWait -and -not $stalled.Done -and -not $holdState.Waited) { & $OnWait }
          }
        }
        finally { $turn.Dispose(); $turn = $null }
        Start-Sleep -Seconds 1
      }
    }
    else {
      while ($true) {
        if ($Abort -and (& $Abort)) { throw [System.OperationCanceledException]::new("memory wait for $Label abandoned") }
        if (& $holding) {
          foreach ($s in $held) { $s.Dispose() }
          $held.Clear()
          $heldIndex.Clear()
          if ($turn) { $turn.Dispose(); $turn = $null }
          if ($priorityFile) { $priorityFile.Dispose(); $priorityFile = $null }
          Start-Sleep -Seconds 1
          continue
        }
        if ($priority -and -not $priorityFile) {
          for ($i = 0; $i -lt 16 -and -not $priorityFile; $i++) { $priorityFile = & $open (Join-Path $dir "priority-$i.lock") }
          if (-not $priorityFile) { & $stall 'a priority file'; Start-Sleep -Seconds 1; continue }
        }
        if (-not $turn) {
          $turn = & $open (Join-Path $dir 'turn.lock')
          if (-not $turn) { & $stall 'the turn'; Start-Sleep -Seconds 1; continue }
        }
        if (-not $priority) {
          $yield = $false
          for ($i = 0; $i -lt 16 -and -not $yield; $i++) {
            $p = & $open (Join-Path $dir "priority-$i.lock")
            if ($p) { $p.Dispose() } else { $yield = $true }
          }
          if ($yield) {
            foreach ($s in $held) { $s.Dispose() }
            $held.Clear()
            $heldIndex.Clear()
            $turn.Dispose()
            $turn = $null
            Start-Sleep -Seconds 1
            continue
          }
        }
        $free = $held.Count
        for ($i = 0; $i -lt $budget; $i++) {
          if ($heldIndex.Contains($i)) { continue }
          $s = & $open (Join-Path $dir "$i.lock")
          if (-not $s) { continue }
          $free++
          if ($held.Count -lt $take) { $held.Add($s); [void]$heldIndex.Add($i) } else { $s.Dispose() }
        }
        $avail = & $available
        if (-not $probed) { $probed = $true; $freeFirst = $free }
        if ($held.Count -ge $take -and ($avail -ge $take -or $free -eq $budget)) { $granted = $true; break }
        if (-not $announced) {
          $announced = $true
          Write-Host ("memory: {0} waits for {1} GiB at {2:HH:mm:ss}: {3} of {4} GiB free, MemAvailable {5:0.0} GiB" -f $Label, $take, (Get-Date), $free, $budget, $avail)
          if ($OnWait -and -not $stalled.Done -and -not $holdState.Waited) { & $OnWait }
        }
        Start-Sleep -Seconds 1
      }
    }
  }
  finally {
    if (-not $granted) { foreach ($s in $held) { $s.Dispose() } }
    if ($turn) { $turn.Dispose() }
    if ($priorityFile) { $priorityFile.Dispose() }
    if ($ticket) { Remove-Item -LiteralPath $ticket -Force -ErrorAction SilentlyContinue }
  }
  $taken = Get-Date
  $waited = ($taken - $asked).TotalSeconds
  $why = if ($null -ne $byUse) { ' (real use: {0:0} GiB available)' -f [Math]::Floor($byUse) } else { '' }
  if ($Source) { $why = " (share: $Source)$why" }
  Write-Host ("memory: {0} took {1} GiB of {2} at {3:HH:mm:ss} after {4:0} s{5}" -f $Label, $take, $budget, $taken, $waited, $why)
  $inv = [System.Globalization.CultureInfo]::InvariantCulture
  $row = @(
    ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0).ToString('0.000', $inv), $waited.ToString('0.000', $inv),
    $take, $budget, $freeFirst, ([Math]::Min($avail, 1e9)).ToString('0.0', $inv), $(if ($priority) { 1 } else { 0 }), $Label, (Get-Location).Path
  ) -join "`t"
  try {
    $log = [System.IO.File]::Open((Join-Path $dir 'waits.tsv'), [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
    try {
      $bytes = [System.Text.Encoding]::UTF8.GetBytes("$row`n")
      $log.Write($bytes, 0, $bytes.Length)
    }
    finally { $log.Dispose() }
  }
  catch { }
  return [pscustomobject]@{ Gb = $take; Budget = $budget; Label = $Label; Streams = $held; Taken = $taken; Waited = $waited; Record = $record; Released = $false }
}

# Releases the share Lock-ExmodMemory took and prints `memory: <Label> released <k> GiB at HH:mm:ss, held <h> s`, with
# `, peak <p> GiB` after it when $PeakGb (the host's largest resident size in GiB) is given.
# $null, and a share already released, are accepted and print nothing. Call it in the unit's `finally`.
function Unlock-ExmodMemory($Reservation, $PeakGb = $null) {
  if (-not $Reservation -or $Reservation.Released) { return }
  $Reservation.Released = $true
  foreach ($stream in $Reservation.Streams) { $stream.Dispose() }
  $Reservation.Streams.Clear()
  if ($Reservation.Record) { Remove-Item -LiteralPath $Reservation.Record -Force -ErrorAction SilentlyContinue }
  $now = Get-Date
  $peak = if ($null -ne $PeakGb) { ', peak ' + ([double]$PeakGb).ToString('0.0', [System.Globalization.CultureInfo]::InvariantCulture) + ' GiB' } else { '' }
  Write-Host ("memory: {0} released {1} GiB at {2:HH:mm:ss}, held {3:0} s{4}" -f $Reservation.Label, $Reservation.Gb, $now, ($now - $Reservation.Taken).TotalSeconds, $peak)
}

# Commands that take the build lock themselves around the parts that build, or never need it.
$NoBuildLockCommands = @('check', 'test', 'smoke', 'scenario', 'worlds', 'codes', 'pack', 'render', 'shapetool', 'server', 'client', 'debug-adapter', 'results')

function Invoke-ExmodCommand($Resolved, [string[]]$Argv) {
  if ($Resolved.Name -in $NoBuildLockCommands) { & $Resolved.Action $Argv; return }
  Invoke-WithBuildLock { & $Resolved.Action $Argv }
}

# The commands themselves, one file per stage. Dot-sourced, so everything above is in scope for them
# and their Add-ExmodCommand calls run before dispatch. A file that is not there is skipped rather
# than fatal: another repo copies this dispatcher with only the stages it wants (see
# templates/ci/tests.yml), and here a missing one shows up as a missing command in `exmod`.
foreach ($module in @('provision', 'new', 'scaffold', 'src', 'run', 'worlds', 'codes', 'debug', 'shapes', 'dist', 'windows')) {
  $path = Join-Path $PSScriptRoot "exmod/$module.ps1"
  if (Test-Path $path) { . $path }
}

if ($Command -in @('', $null, 'help', '-h', '--help', 'commands')) {
  Show-ExmodHelp ($Arguments | Select-Object -First 1)
  return
}

$resolved = Resolve-ExmodCommand $Command
if (-not $resolved) {
  # A mistyped command is a usage error, not a crash: the list is more use here than a stack trace.
  Write-Host "exmod: no such command: $Command" -ForegroundColor Red
  Show-ExmodHelp
  exit 1
}
$wslShare = if ($OnWindows) { Get-WslShare $RepoRoot } else { $null }
if ($wslShare -and -not (Test-ExmodWindowsSideCommand $resolved.Name $Arguments)) {
  Write-Host "Running '$Command' inside WSL ($($wslShare.Distro)): $($wslShare.LinuxPath)"
  exit (Invoke-ExmodInWsl $wslShare.Distro $wslShare.LinuxPath (@($Command) + $Arguments))
}
Invoke-ExmodCommand $resolved $Arguments
