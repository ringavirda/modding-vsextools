# The source tree: everything that reads, rewrites or compiles it without running the game.
#
#   exmod build     compile
#   exmod test      the suites, one lane per game version
#   exmod format    CSharpier, then dotnet format
#   exmod verify    the shipped assets, checked the way the game loads them
#   exmod codes     regenerate a mod's block-code table
#   exmod check     all of the above in one pass - the gate
#   exmod clean     delete build output

#region build

# Get-ExmodTestProjects and Get-ExmodBuildTargets live in exmod.ps1: they read the manifest, so
# every stage that needs "every test project" or "every mod/sample" shares the one resolver.

# The directories holding the manifest's mods, samples and standalone test projects - what format,
# clean and check treat as this repo's own source, as opposed to infra/ and templates/, which stay
# literal: they are tool conventions, true of every repo this CLI runs in, not something exmod.json
# names. A mod or sample's own parent (mods/, samples/) is walked whole rather than just its own
# path, so a test project sitting beside it (mods/<mod>/tests, samples/<Sample>.Tests) is covered
# too. $Manifest.tests entries (e.g. tests/ExpandedLib.Tests) contribute their own parent (tests/)
# the same way, so a repository whose tests live outside any mod folder is still covered.
function Get-ExmodSourceRoots {
  $manifest = Get-ExmodManifest
  $paths = @((Get-ExmodMods).Values.Path) + @((Get-ExmodSamples).Values.Path) + @($manifest.tests | ForEach-Object { Join-Path $RepoRoot $_ })
  return @($paths | Where-Object { $_ } | ForEach-Object { Split-Path $_ -Parent } | Select-Object -Unique)
}

# Compiles the mod projects (and, with -Tests, the test projects) for one or more game series.
# Mods build serially, across mods and across series: the projects share intermediate
# assemblies (exlib -> iiex -> siex), so building two of them in separate calls at once races on the
# same obj/ files and fails with CS2012. A series' test projects build in one MSBuild call instead. Warnings are never suppressed -
# a warning count is the point of this command - so nothing here passes -clp:ErrorsOnly or -v q.
# A project last built on another platform starts from clean. MSBuild's incremental clean reads
# the previous build's file list, whose paths from the other platform resolve here to the files
# this build just copied (modinfo.json, modicon.png), and deletes them; bin and obj go instead.
function Reset-ForeignBuildState([string]$ProjectDir) {
  if (-not (Test-ForeignBuildState $ProjectDir)) { return }
  Write-Host "$(Split-Path (Split-Path $ProjectDir -Parent) -Leaf): last built on another platform - starting from clean"
  Remove-Item -Recurse -Force (Join-Path $ProjectDir 'bin'), (Join-Path $ProjectDir 'obj') -ErrorAction SilentlyContinue
}

# Builds one series' test projects in a single MSBuild call, restored one after another (parallel restores
# of a shared project write its project.assets.json at once) and built across cores, so a project the
# test projects share (the mod, exlib) builds once instead of once per test project. $Items carry
# Proj, Tfm and Legacy, all of one series. Returns the Proj of every item whose project failed: when the
# call fails, each project is built again on its own (an up-to-date one costs seconds) and the ones
# that still fail are named. $QuietArgs is passed to the dotnet build lines as given; $Discard drops
# their output.
function Invoke-ExmodParallelBuild([string]$Dotnet, [object[]]$Items, [string]$Configuration, [string[]]$QuietArgs, [bool]$Discard = $false) {
  $first = $Items[0]
  # Restore leaves TargetFramework out, as `dotnet build -f` does: restored under the test projects' framework, a
  # project they reference on another one (the generators, netstandard2.0) has no assets for its own.
  $restoreProps = "Configuration=$Configuration"
  if ($first.Legacy) { $restoreProps += ';Legacy=true' }
  $props = "$restoreProps;TargetFramework=$($first.Tfm)"
  $list = ($Items | ForEach-Object { [Security.SecurityElement]::Escape([IO.Path]::GetFullPath($_.Proj, $PWD.ProviderPath)) }) -join ';'
  $dir = Join-Path $RepoRoot '.exmod'
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  $traversal = Join-Path $dir "parallel-build-$($first.Version).proj"
  Set-Content -LiteralPath $traversal -Value @"
<Project DefaultTargets="Build">
  <ItemGroup><TestProject Include="$list" /></ItemGroup>
  <Target Name="Restore">
    <MSBuild Projects="@(TestProject)" Targets="Restore" Properties="$restoreProps" BuildInParallel="false" />
  </Target>
  <Target Name="Build">
    <MSBuild Projects="@(TestProject)" Targets="Build" Properties="$props" BuildInParallel="true" StopOnFirstFailure="false" />
  </Target>
</Project>
"@
  if ($Discard) { & $Dotnet build $traversal -m @QuietArgs | Out-Null } else { & $Dotnet build $traversal -m @QuietArgs | Out-Host }
  if ($LASTEXITCODE -eq 0) { return @() }
  Write-Host "parallel build failed: building each test project alone ($($first.Version))"
  $failed = foreach ($item in $Items) {
    $buildArgs = @('build', $item.Proj, '-f', $item.Tfm, '-c', $Configuration) + $QuietArgs
    if ($item.Legacy) { $buildArgs += '-p:Legacy=true' }
    if ($Discard) { & $Dotnet @buildArgs | Out-Null } else { & $Dotnet @buildArgs | Out-Host }
    if ($LASTEXITCODE -ne 0) { $item.Proj }
  }
  return @($failed)
}

function Invoke-Build([string[]]$Argv) {
  $positional = @(Get-Positional $Argv @('-Mod', '-Configuration') @('-Tests'))
  $version = if ($positional.Count -gt 0) { $positional[0] } else { 'latest' }
  $modFilter = Get-Opt $Argv '-Mod' $null
  $configuration = Get-Opt $Argv '-Configuration' 'Debug'
  $withTests = Get-Flag $Argv '-Tests'

  $wanted = Resolve-GameVersions $version
  $dotnet = Resolve-DotnetHost $wanted
  Write-Host "Using dotnet host: $dotnet"

  $targets = Get-ExmodBuildTargets
  $testTargets = Get-ExmodTestProjects
  $sampleIds = @((Get-ExmodSamples).Keys)
  if ($modFilter) {
    $key = $modFilter.ToLowerInvariant()
    if (-not $targets.Contains($key)) { throw "Unknown mod '$modFilter'. Known: $($targets.Keys -join ', ')." }
    $targets = [ordered]@{ $key = $targets[$key] }
    $testTargets = if ($testTargets.Contains($key)) { [ordered]@{ $key = $testTargets[$key] } } else { [ordered]@{} }
  }

  foreach ($proj in @($targets.Values) + @($testTargets.Values | ForEach-Object { $_.Proj })) {
    Reset-ForeignBuildState (Split-Path $proj -Parent)
  }
  foreach ($v in $wanted) {
    $tfm = $GameTfms[$v]
    Write-Step "Building $v ($tfm, $configuration)"
    foreach ($mod in $targets.Keys) {
      # A sample targets $(CurrentGameTfm) only (see samples/*/*.csproj) - the legacy series buys
      # it nothing, so it is skipped the same way `exmod test` skips it.
      if ($mod -in $sampleIds -and $v -ne $CurrentGameVersion) {
        Write-Host "-- $mod ($v) skipped, targets $($GameTfms[$CurrentGameVersion]) only --"
        continue
      }
      $buildArgs = @('build', $targets[$mod], '-f', $tfm, '-c', $configuration)
      if ($tfm -ne 'net10.0') { $buildArgs += '-p:Legacy=true' }
      Write-Host "-- $mod ($v/$tfm) --"
      & $dotnet @buildArgs
      if ($LASTEXITCODE -ne 0) { throw "Build failed: $mod ($v/$tfm)." }
    }

    if ($withTests) {
      $seriesItems = foreach ($mod in $testTargets.Keys) {
        if ($v -notin $testTargets[$mod].Series) {
          Write-Host "-- $($testTargets[$mod].Project) ($v) skipped, targets $($GameTfms[$CurrentGameVersion]) only --"
          continue
        }
        [pscustomobject]@{ Version = $v; Tfm = $tfm; Legacy = ($tfm -ne 'net10.0'); Proj = $testTargets[$mod].Proj; Project = $testTargets[$mod].Project }
      }
      if ($seriesItems) {
        Write-Host "-- test projects ($v/$tfm) --"
        $failed = @(Invoke-ExmodParallelBuild $dotnet @($seriesItems) $configuration @())
        if ($failed.Count -gt 0) {
          $names = ($seriesItems | Where-Object { $_.Proj -in $failed } | ForEach-Object { $_.Project }) -join ', '
          throw "Build failed: $names ($v/$tfm)."
        }
      }
    }
  }

  Write-Host "`nBuild succeeded."
}


Add-ExmodCommand -Group source -Name build -Summary 'compile the mods for one or more game series' -Action {
  param([string[]]$Argv) Invoke-Build $Argv
} -Detail @'
exmod build [latest|all|1.22|1.21|1.20] [-Mod <name>] [-Configuration Debug|Release] [-Tests]

Compiles the mod projects, in their dependency order (exlib -> iiex -> siex, then the
HelloExpanded sample), for the requested series. Mods build one after another, on purpose: the
projects share intermediate assemblies, and separate builds at once race on the same obj/ files
(CS2012). Warnings are never suppressed - a warning count is exactly what this command is for.

  latest          1.22 only (the default)
  all             every supported series
  -Mod <name>     build just one mod or sample (see exmod.json's mods and samples)
  -Configuration  Debug (the default) or Release
  -Tests          also build the test projects `exmod test` would build, for the same series(es), each
                  series in one parallel MSBuild call
'@

#endregion

#region test

# The census file: the last green test count per series and test assembly on this branch, a flat
# JSON object keyed "<series>/<assembly>" in .exmod/census/<branch>.json. exmods-legacy's run-tests
# scripts write the same format. With setups parked ($Parked, the ids) the file is
# <branch>-parked-<first 8 hex of the SHA-1 of the sorted ids joined by one space>.json.
function Get-ExmodCensusPath([string[]]$Parked) {
  $branch = & git -C $RepoRoot rev-parse --abbrev-ref HEAD 2>$null
  if (-not $branch) { $branch = 'detached' }
  $name = $branch -replace '/', '-'
  if ($Parked) {
    $sorted = [string[]]@($Parked)
    [Array]::Sort($sorted, [StringComparer]::Ordinal)
    $hash = [System.Security.Cryptography.SHA1]::HashData([System.Text.Encoding]::UTF8.GetBytes($sorted -join ' '))
    $name += '-parked-' + ([System.BitConverter]::ToString($hash).Replace('-', '').ToLowerInvariant().Substring(0, 8))
  }
  return Join-Path $RepoRoot ".exmod/census/$name.json"
}

# Compares each result carrying a Total against the census, prints one census line per result, and
# returns the names whose count fell below the recorded one; with $AcceptDrop a fall is printed as
# accepted and not returned. Reads the file only.
function Compare-ExmodCensus($Results, [string]$Census, [bool]$AcceptDrop) {
  $recorded = Read-ExmodCensus $Census
  $drops = @()
  foreach ($r in $Results | Where-Object { $null -ne $_.Total } | Sort-Object Name) {
    $was = $recorded[$r.Name]
    $note = if ($null -eq $was) { 'new' }
    elseif ($r.Total -ge $was) { "was $was" }
    elseif ($AcceptDrop) { "was $was, drop accepted" }
    else { $drops += "$($r.Name) ($($r.Total), was $was)"; "was $was, a drop" }
    if ($null -ne $was -and $r.Total -lt $was -and $r.Log) { $note += "; log: $($r.Log)" }
    Write-Host ("census  {0,-40} {1} ({2})" -f $r.Name, $r.Total, $note)
  }
  return $drops
}

function Read-ExmodCensus([string]$Census) {
  $recorded = [ordered]@{}
  if (Test-Path $Census) {
    (Get-Content $Census -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $recorded[$_.Name] = [int]$_.Value }
  }
  return $recorded
}

# Records each result's Total over the census, keeping the entries this run did not count (other
# series, other assemblies).
function Write-ExmodCensus($Results, [string]$Census) {
  $recorded = Read-ExmodCensus $Census
  foreach ($r in $Results) { $recorded[$r.Name] = $r.Total }
  $sorted = [ordered]@{}
  foreach ($k in $recorded.Keys | Sort-Object) { $sorted[$k] = $recorded[$k] }
  New-Item -ItemType Directory -Force -Path (Split-Path $Census) | Out-Null
  $sorted | ConvertTo-Json | Set-Content -Path $Census
}

# Throws naming the failed runs and the census drops, when there are any. $Drops is what
# Compare-ExmodCensus returned.
function Assert-ExmodTestRun($Results, $Drops, [string]$Census) {
  $failed = @($Results | Where-Object { -not $_.Ok })
  if (-not $failed -and -not $Drops) { return }
  $reasons = @()
  if ($failed) { $reasons += "$($failed.Count) test run(s) failed: $($failed.Name -join ', ')" }
  if ($Drops) { $reasons += "$(@($Drops).Count) test count(s) fell below ${Census}: $($Drops -join ', '); -AcceptDrop records them" }
  throw ($reasons -join '; ')
}

# Runs the suite per game version, each version's projects in parallel. The mods stay single-target;
# legacy versions are tested by building the test projects with -p:Legacy=true against that version's
# TFM. Each build auto-provisions its game version on demand (Directory.Build.props), so a clean
# checkout just works.
#
# Every unfiltered run, -Coverage included, checks each assembly's test count against the census and
# fails on a count below the recorded one; only an unfiltered run with every assembly green writes
# the census. A -Filter run neither reads nor writes it: its counts are a subset.
# The failures a dotnet test console log names, as { Name, Message }, pulled from the console
# logger's own failure block: "  Failed <display name> [duration]", where the name is one token
# or a theory row's token plus its argument list (Bar(x: 1, name: "a b")), followed a line or two
# later by "  Error Message:" and the message itself on the next line. A test's own output line
# such as "Failed to load asset [game:x]" is not a failure. Empty when nothing failed.
function Get-ExmodTestFailures([string[]]$Lines) {
  $failed = '^\s*Failed\s+(\S+?(\(.*\))?)\s+\[[^\[\]]*\]\s*$'
  $failures = @()
  for ($i = 0; $i -lt $Lines.Count; $i++) {
    if ($Lines[$i] -match $failed) {
      $name = $Matches[1]
      $message = ''
      for ($j = $i + 1; $j -lt $Lines.Count; $j++) {
        if ($Lines[$j] -match $failed) { break }
        if ($Lines[$j] -match '^\s*Error Message:\s*$') {
          if ($j + 1 -lt $Lines.Count) { $message = $Lines[$j + 1].Trim() }
          break
        }
      }
      $failures += [pscustomobject]@{ Name = $name; Message = $message }
    }
  }
  return $failures
}

# The wave a lane of <Version> runs in: 0, or 1 for an older series while EXLIB_WRITE_GOLDENS is set.
# A golden write on an older series compares against the shared goldens the current series' write
# rewrites, so it starts only once every current-series lane has finished.
function Get-ExmodTestWave([string]$Version) {
  if ($env:EXLIB_WRITE_GOLDENS -and $Version -ne $CurrentGameVersion) { 1 } else { 0 }
}

# Runs $Body, the parallel run of a test phase, between `test phase:` clock lines. With the build
# lock in use ($env:EXMOD_BUILD_LOCK set) it holds this checkout's .exmod/test-phase.lock for the
# run, so two test phases in one checkout take turns: they share .exmod/test-results, the test logs
# and the census. Test phases of different checkouts overlap.
function Invoke-WithTestPhase([scriptblock]$Body) {
  $phase = {
    Write-Host ("test phase: {0:HH:mm:ss} start" -f (Get-Date))
    try { & $Body } finally { Write-Host ("test phase: {0:HH:mm:ss} end" -f (Get-Date)) }
  }
  if (-not $env:EXMOD_BUILD_LOCK) { & $phase; return }
  $wait = if ($env:EXMOD_BUILD_LOCK_WAIT) { [int]$env:EXMOD_BUILD_LOCK_WAIT } else { 3000 }
  Invoke-WithFlock (Join-Path $RepoRoot '.exmod/test-phase.lock') $wait -Label 'test phase lock' -Run $phase
}

# The partitions the manifest declares for the test assembly $Project, or $null. The manifest's
# `partitions` is keyed by assembly name; an entry is { parts: [{ name, filter | paths, heapGb? }, ..., { name }] }.
# Every part but the last carries either a `dotnet test` filter made only of `|`-joined terms such as
# `FullyQualifiedName~.Walk.`, or `paths`, folders of the test project (relative to its folder) that
# Resolve-ExmodPartPaths turns into one `FullyQualifiedName~.<Class>.` term per class declared there; never both.
# The last part carries neither and runs the complement of the others, so a class added later always lands in a
# partition. Returns { Parts = @({ Name; Filter; HeapGb }) } with the last part's Filter built by
# Get-ExmodComplementFilter and HeapGb the part's own `heapGb` in GiB or $null; throws on a malformed entry, a
# `heapGb` that is not a whole number above 0, or a folder that does not exist or holds no class left to claim.
function Get-ExmodPartitions([string]$Project) {
  $m = Get-ExmodManifest
  if (-not $m.PSObject.Properties['partitions'] -or -not $m.partitions.PSObject.Properties[$Project]) { return $null }
  $entry = $m.partitions.$Project
  $parts = @($entry.parts)
  if ($parts.Count -lt 2) { throw "exmod.json: partitions.$Project needs at least two parts." }
  $declared = @()
  $filters = @()
  $explicit = @()
  $claimed = [System.Collections.Generic.HashSet[string]]::new()
  $source = $null
  for ($i = 0; $i -lt $parts.Count; $i++) {
    $p = $parts[$i]
    if (-not $p.name) { throw "exmod.json: partitions.$Project.parts[$i] has no name." }
    $last = ($i -eq $parts.Count - 1)
    $hasFilter = [bool]($p.PSObject.Properties['filter'] -and $p.filter)
    $hasPaths = [bool]($p.PSObject.Properties['paths'] -and @($p.paths).Count -gt 0)
    if ($hasFilter -and $hasPaths) { throw "exmod.json: partitions.$Project.parts[$i] ($($p.name)) has both filter and paths." }
    if ($last -and ($hasFilter -or $hasPaths)) { throw "exmod.json: the last part of partitions.$Project is the complement and takes no filter." }
    if (-not $last -and -not $hasFilter -and -not $hasPaths) { throw "exmod.json: partitions.$Project.parts[$i] ($($p.name)) has no filter." }
    if ($last) { continue }
    if ($hasPaths) {
      if (-not $source) { $source = Get-ExmodTestSource $Project }
      $terms = Resolve-ExmodPartPaths $Project $i $p $source $explicit $claimed
      $filters += ($terms -join '|')
      $declared += ($terms -join '|')
    }
    else {
      $filters += $p.filter
      $declared += $p.filter
      $explicit += $p.filter
    }
  }
  $heap = for ($i = 0; $i -lt $parts.Count; $i++) {
    $p = $parts[$i]
    if ($p.PSObject.Properties['heapGb']) {
      if (-not (Test-ExmodWholeGb $p.heapGb)) { throw "exmod.json: partitions.$Project.parts[$i].heapGb must be a whole number of GiB above 0" }
      [int]$p.heapGb
    }
    else { $null }
  }
  $heap = @($heap)
  $out = @()
  for ($i = 0; $i -lt $parts.Count - 1; $i++) { $out += [pscustomobject]@{ Name = $parts[$i].name; Filter = $filters[$i]; HeapGb = $heap[$i] } }
  $out += [pscustomobject]@{ Name = $parts[-1].name; Filter = Get-ExmodComplementFilter $declared; HeapGb = $heap[-1] }
  return [pscustomobject]@{ Parts = $out }
}

# The folder of the test project $Project and its namespace segments: { Dir; Segments } with Segments the set of
# every name between the dots of a `namespace` declaration in the project's .cs files. Throws when the manifest
# has no test project of that name.
function Get-ExmodTestSource([string]$Project) {
  $entry = @((Get-ExmodTestProjects).Values | Where-Object { $_.Project -eq $Project }) | Select-Object -First 1
  if (-not $entry) { throw "exmod.json: partitions.$Project names no test project." }
  $dir = if (Test-Path -LiteralPath $entry.Proj -PathType Container) { $entry.Proj } else { Split-Path -Parent $entry.Proj }
  $segments = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($f in Get-ChildItem -LiteralPath $dir -Filter *.cs -Recurse -File) {
    foreach ($m in [regex]::Matches((Get-Content -LiteralPath $f.FullName -Raw), '(?m)^\s*namespace\s+([\w.]+)')) {
      foreach ($seg in $m.Groups[1].Value.Split('.')) { [void]$segments.Add($seg) }
    }
  }
  return [pscustomobject]@{ Dir = $dir; Segments = $segments }
}

# The `FullyQualifiedName~.<Class>.` and `FullyQualifiedName~.<Class>+` (its nested classes) terms of the part $Part
# (index $Index) of partitions.$Project that names `paths`: a pair per top-level class (declared at column 0) in a .cs
# file under each folder, sorted by name, in the order the folders are listed. $Source is Get-ExmodTestSource's. A class is left out, and so falls to the complement, when $Claimed (the
# classes of earlier path parts, added to here) holds it, when a term of $EarlierFilters (the explicit filters of
# earlier parts) contains `.<Class>.`, or when it is also a namespace segment, as `.<Class>.` would then match every
# test under that namespace. Throws on a folder that does not exist and on a part left with no class.
function Resolve-ExmodPartPaths([string]$Project, [int]$Index, $Part, $Source, [string[]]$EarlierFilters, $Claimed) {
  $terms = @()
  foreach ($rel in @($Part.paths)) {
    $folder = Join-Path $Source.Dir $rel
    if (-not (Test-Path -LiteralPath $folder -PathType Container)) { throw "exmod.json: partitions.$Project.parts[$Index] ($($Part.name)) names the folder $rel, which is not under $($Source.Dir)." }
    $names = foreach ($f in Get-ChildItem -LiteralPath $folder -Filter *.cs -Recurse -File) {
      foreach ($m in [regex]::Matches((Get-Content -LiteralPath $f.FullName -Raw), '(?m)^(?:(?:public|internal|sealed|static|abstract|partial|file)\s+)*(?:class|record)\s+(\w+)')) { $m.Groups[1].Value }
    }
    foreach ($name in @($names | Sort-Object -Unique -CaseSensitive)) {
      if ($Claimed.Contains($name)) { continue }
      if ($Source.Segments.Contains($name)) { continue }
      $needle = ".$name."
      if (@($EarlierFilters | Where-Object { $_.Contains($needle) }).Count -gt 0) { continue }
      [void]$Claimed.Add($name)
      $terms += "FullyQualifiedName~$needle"
      $terms += "FullyQualifiedName~.$name+"
    }
  }
  if (-not $terms) { throw "exmod.json: partitions.$Project.parts[$Index] ($($Part.name)) has no class left under $(@($Part.paths) -join ', ')." }
  return $terms
}

# True when $Value is a JSON integer of at least 1.
function Test-ExmodWholeGb($Value) {
  return ($Value -is [int] -or $Value -is [long]) -and $Value -ge 1
}

# The manifest's `testMemory` entry for the test assembly $Project: { HeapGb; FilterHeapGb; FilterStartGb; RowHeapGb; FilterTestsPerGb },
# the heaps in GiB, FilterHeapGb, FilterStartGb and RowHeapGb $null when the entry has none, or $null when the manifest has no entry for the assembly.
# `heapGb` is the GC heap limit the assembly's test host runs under unfiltered; `filterHeapGb` the lower one it runs under
# with -Filter; `filterStartGb` the still lower one a -Filter run tries first, rerun under filterHeapGb on an
# OutOfMemoryException; `rowHeapGb` the one a -Filter that names a single setup row runs under (Test-ExmodRowFilter),
# in place of filterStartGb, rerun under filterHeapGb on an OutOfMemoryException; `filterTestsPerGb` (default 100) the
# tests a filtered run counts per GiB above filterStartGb (Get-ExmodFilterStart). Throws
# `exmod.json: testMemory.<assembly>.heapGb must be a whole number of GiB above 0` (the same for filterHeapGb,
# filterStartGb, rowHeapGb and filterTestsPerGb) when a value is missing, fractional, below 1 or not a number.
function Get-ExmodTestMemory([string]$Project) {
  $m = Get-ExmodManifest
  if (-not $m.PSObject.Properties['testMemory'] -or -not $m.testMemory.PSObject.Properties[$Project]) { return $null }
  $entry = $m.testMemory.$Project
  $heap = if ($entry.PSObject.Properties['heapGb']) { $entry.heapGb } else { $null }
  if (-not (Test-ExmodWholeGb $heap)) { throw "exmod.json: testMemory.$Project.heapGb must be a whole number of GiB above 0" }
  $filterHeap = $null
  if ($entry.PSObject.Properties['filterHeapGb']) {
    if (-not (Test-ExmodWholeGb $entry.filterHeapGb)) { throw "exmod.json: testMemory.$Project.filterHeapGb must be a whole number of GiB above 0" }
    $filterHeap = [int]$entry.filterHeapGb
  }
  $filterStart = $null
  if ($entry.PSObject.Properties['filterStartGb']) {
    if (-not (Test-ExmodWholeGb $entry.filterStartGb)) { throw "exmod.json: testMemory.$Project.filterStartGb must be a whole number of GiB above 0" }
    $filterStart = [int]$entry.filterStartGb
  }
  $rowHeap = $null
  if ($entry.PSObject.Properties['rowHeapGb']) {
    if (-not (Test-ExmodWholeGb $entry.rowHeapGb)) { throw "exmod.json: testMemory.$Project.rowHeapGb must be a whole number of GiB above 0" }
    $rowHeap = [int]$entry.rowHeapGb
  }
  $testsPerGb = 100
  if ($entry.PSObject.Properties['filterTestsPerGb']) {
    if (-not (Test-ExmodWholeGb $entry.filterTestsPerGb)) { throw "exmod.json: testMemory.$Project.filterTestsPerGb must be a whole number of GiB above 0" }
    $testsPerGb = [int]$entry.filterTestsPerGb
  }
  return [pscustomobject]@{ HeapGb = [int]$heap; FilterHeapGb = $filterHeap; FilterStartGb = $filterStart; RowHeapGb = $rowHeap; FilterTestsPerGb = $testsPerGb }
}

# True when $Filter is one `DisplayName~row: <name>\)` term and nothing else: the filter that selects the one xunit row
# of a SetupTheory test whose display name ends `(row: <name>)`. A `|` or `&` joined filter is not one row.
function Test-ExmodRowFilter([string]$Filter) {
  return [bool]$Filter -and $Filter -match '^\s*DisplayName\s*~\s*row: [^|&()]+\\\)\s*$'
}

# GiB added to a test host's GC heap limit to make its share of the memory budget: the host's memory outside the
# heap and its `dotnet test`, vstest.console and blame collector processes.
$ExmodHostOverheadGb = 1

# GiB a test unit with no `testMemory` figure takes, run under no limit.
$ExmodUnlimitedTestShareGb = 4

# The most GiB of heap a `-Filter` run can need under EXMOD_HEAVY=1: the largest `heapGb` among the partition parts of
# $Project whose classes $Filter can reach, a part with no `heapGb` counting as the assembly's. $Filter is `|`-joined
# `FullyQualifiedName~<value>` or `FullyQualifiedName=<value>` terms. A term reaches only the first declared part that
# one of its own terms is contained in (`~` part term: the value contains the part's value; `=` part term: the values are
# equal), as every name it matches then also matches that part; any other term reaches every part, the complement
# included. Returns $null, meaning the assembly's whole heap, when $Project has no partitions or testMemory figure, or
# when $Filter has a term of another property, a negation, `&` or parentheses, or is empty.
function Get-ExmodFilterReachGb([string]$Project, [string]$Filter) {
  $mem = Get-ExmodTestMemory $Project
  if (-not $mem -or -not $Filter) { return $null }
  try { $partitions = Get-ExmodPartitions $Project } catch { return $null }
  if (-not $partitions) { return $null }
  $declared = @($partitions.Parts | Select-Object -SkipLast 1)
  $terms = @()
  foreach ($t in ($Filter -split '\|')) {
    if ($t -notmatch '^\s*FullyQualifiedName\s*([~=])\s*([^()&|!~=]+?)\s*$') { return $null }
    $terms += [pscustomobject]@{ Op = $Matches[1]; Value = $Matches[2] }
  }
  $reached = [System.Collections.Generic.HashSet[int]]::new()
  foreach ($term in $terms) {
    $owner = -1
    for ($i = 0; $i -lt $declared.Count -and $owner -lt 0; $i++) {
      foreach ($pt in ($declared[$i].Filter -split '\|')) {
        if ($pt -notmatch '^\s*FullyQualifiedName\s*([~=])\s*(.+?)\s*$') { continue }
        $claims = if ($Matches[1] -eq '~') { $term.Value.Contains($Matches[2]) } else { $term.Op -eq '=' -and $term.Value -ceq $Matches[2] }
        if ($claims) { $owner = $i; break }
      }
    }
    if ($owner -ge 0) { [void]$reached.Add($owner) }
    else { return $null }
  }
  $most = 0
  foreach ($i in $reached) {
    $h = if ($null -ne $declared[$i].HeapGb) { [int]$declared[$i].HeapGb } else { $mem.HeapGb }
    if ($h -gt $most) { $most = $h }
  }
  return $most
}

# GiB added to the memory a filtered run is expected to use (its recorded peak, or the heap it starts under) to make its share.
$ExmodFilterHeadroomGb = 1

# GiB a filtered run of a test unit with no `testMemory` figure and no recorded peak takes, run under no limit.
$ExmodFilterDefaultShareGb = 2

# The largest `peakGb` recorded in $EXMOD_MEMORY_LOG (its last 256 KiB) for a filtered run of the assembly $Project, in any
# game series, with the filter text $Filter; $null when no such row has a peak or the log cannot be read. A row whose peak
# reached its own `limitGb` less 0.5 is skipped: a run held at its limit shows nothing of what the filter needs.
function Get-ExmodFilterPeakGb([string]$Project, [string]$Filter) {
  $log = if ($env:EXMOD_MEMORY_LOG) { $env:EXMOD_MEMORY_LOG } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.cache/exmod/memory-peaks.jsonl' }
  try {
    $fs = [System.IO.File]::Open($log, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
      $from = [Math]::Max(0L, $fs.Length - 262144)
      [void]$fs.Seek($from, [System.IO.SeekOrigin]::Begin)
      $text = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8).ReadToEnd()
    }
    finally { $fs.Dispose() }
    $lines = $text.Split("`n")
    $pattern = '^(?:[^/]+/)?' + [regex]::Escape($Project) + '$'
    $most = $null
    for ($i = $(if ($from -gt 0) { 1 } else { 0 }); $i -lt $lines.Count; $i++) {
      try { $row = $lines[$i] | ConvertFrom-Json } catch { continue }
      if ($row.filtered -ne $true -or $null -eq $row.peakGb -or $row.filter -cne $Filter -or "$($row.label)" -notmatch $pattern) { continue }
      if ($null -ne $row.limitGb -and [double]$row.peakGb -ge [double]$row.limitGb - 0.5) { continue }
      if ($null -eq $most -or [double]$row.peakGb -gt $most) { $most = [double]$row.peakGb }
    }
    return $most
  }
  catch { return $null }
}

# For each of $Labels, the median `seconds` of its last 5 unfiltered runs that exited 0 in $EXMOD_MEMORY_LOG (the whole
# log), as a hashtable by label. A label with no such run, or every label when the log cannot be read, has no entry.
function Get-ExmodRecordedSeconds([string[]]$Labels) {
  $found = @{}
  $log = if ($env:EXMOD_MEMORY_LOG) { $env:EXMOD_MEMORY_LOG } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.cache/exmod/memory-peaks.jsonl' }
  try {
    $lines = [System.Collections.Generic.List[string]]::new()
    $fs = [System.IO.File]::Open($log, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
      $reader = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8)
      while ($null -ne ($line = $reader.ReadLine())) { if ($line.Contains('"filtered":false')) { $lines.Add($line) } }
    }
    finally { $fs.Dispose() }
    $seen = @{}
    $full = 0
    for ($i = $lines.Count - 1; $i -ge 0 -and $full -lt $Labels.Count; $i--) {
      try { $row = $lines[$i] | ConvertFrom-Json } catch { continue }
      $label = "$($row.label)"
      if ($label -cnotin $Labels -or $row.exit -ne 0 -or $null -eq $row.seconds) { continue }
      if (-not $seen.ContainsKey($label)) { $seen[$label] = [System.Collections.Generic.List[double]]::new() }
      if ($seen[$label].Count -lt 5) {
        $seen[$label].Add([double]$row.seconds)
        if ($seen[$label].Count -eq 5) { $full++ }
      }
    }
    foreach ($label in $seen.Keys) {
      $sorted = @($seen[$label] | Sort-Object)
      $found[$label] = $sorted[[int][Math]::Floor($sorted.Count / 2)]
    }
  }
  catch { }
  return $found
}

# The folder of the per-test files: $EXMOD_TIMES_DIR, else ~/.cache/exmod/test-times. One subfolder per run id.
function Get-ExmodTestTimesRoot {
  if ($env:EXMOD_TIMES_DIR) { return $env:EXMOD_TIMES_DIR }
  return Join-Path ([Environment]::GetFolderPath('UserProfile')) '.cache/exmod/test-times'
}

# The tests of one per-test file $Path (Write-ExmodTestTimes), a line `outcome<TAB>seconds<TAB>class<TAB>display name`
# as { Outcome; Seconds; Class; Display }; a line of any other shape is skipped.
function Read-ExmodTestTimesFile([string]$Path) {
  foreach ($line in [System.IO.File]::ReadLines($Path)) {
    $cols = $line.Split("`t", 4)
    if ($cols.Count -ne 4) { continue }
    $seconds = 0.0
    [void][double]::TryParse($cols[1], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$seconds)
    [pscustomobject]@{ Outcome = $cols[0]; Seconds = $seconds; Class = $cols[2]; Display = $cols[3] }
  }
}

# The test names of the newest unfiltered recorded run of the assembly $Project, from the per-test files Add-ExmodTestRunRecord
# keeps under Get-ExmodTestTimesRoot: the run directory last written that holds a file of $Project and whose run.json
# does not say `filtered: true`, read by
# Read-ExmodTestTimesFile. Returns its { Class; Display } pairs, or $null when no run directory has a file of $Project
# or the store cannot be read.
function Get-ExmodTestNames([string]$Project) {
  try {
    $pattern = '^[^-]+-' + [regex]::Escape($Project) + '(?:-[^-]+)?\.tsv$'
    foreach ($dir in (Get-ChildItem -LiteralPath (Get-ExmodTestTimesRoot) -Directory | Sort-Object LastWriteTimeUtc -Descending)) {
      $files = @(Get-ChildItem -LiteralPath $dir.FullName -File | Where-Object { $_.Name -match $pattern })
      if (-not $files) { continue }
      $meta = Join-Path $dir.FullName 'run.json'
      if ((Test-Path -LiteralPath $meta -PathType Leaf) -and ((Get-Content -LiteralPath $meta -Raw | ConvertFrom-Json).filtered -eq $true)) { continue }
      $names = [System.Collections.Generic.List[object]]::new()
      foreach ($f in $files) {
        foreach ($t in (Read-ExmodTestTimesFile $f.FullName)) { $names.Add([pscustomobject]@{ Class = $t.Class; Display = $t.Display }) }
      }
      return , $names.ToArray()
    }
  }
  catch { }
  return $null
}

# The number of tests of the newest recorded run of $Project (Get-ExmodTestNames) that $Filter matches, or $null when the
# filter is not `|`-joined `FullyQualifiedName~`, `FullyQualifiedName=` and `DisplayName~` terms, bare class names and
# trait terms, has trait terms only, or no names are recorded. A trait term (`<property>=<value>` of any other property)
# adds nothing to the count, as the recorded names carry no traits. A display name that starts with its class and a dot is the fully qualified name, else the
# fully qualified name is the class, a dot and the display name; `=` matches it whole or up to the display name's `(`,
# `~` ignores case, and a bare name is a `FullyQualifiedName~` term.
function Get-ExmodFilterTestCount([string]$Project, [string]$Filter) {
  if (-not $Filter) { return $null }
  $terms = @()
  foreach ($t in ($Filter -split '\|')) {
    if ($t -match '^\s*(FullyQualifiedName|DisplayName)\s*([~=])\s*([^()&|!~=]+?)\s*$') { $terms += [pscustomobject]@{ Prop = $Matches[1]; Op = $Matches[2]; Value = $Matches[3] } }
    elseif ($t -match '^\s*([^()&|!~=\s]+)\s*$') { $terms += [pscustomobject]@{ Prop = 'FullyQualifiedName'; Op = '~'; Value = $Matches[1] } }
    elseif ($t -notmatch '^\s*(?!(?:FullyQualifiedName|DisplayName|Name)\b)[\w.]+\s*=\s*[^()&|!~=]+?\s*$') { return $null }
  }
  if (-not $terms) { return $null }
  $names = Get-ExmodTestNames $Project
  if ($null -eq $names) { return $null }
  $count = 0
  foreach ($n in $names) {
    foreach ($term in $terms) {
      $full = if ($n.Display.StartsWith($n.Class + '.', [StringComparison]::Ordinal)) { $n.Display } else { $n.Class + '.' + $n.Display }
      $text = if ($term.Prop -eq 'DisplayName') { $n.Display } else { $full }
      $hit = if ($term.Op -eq '~') { $text.IndexOf($term.Value, [StringComparison]::OrdinalIgnoreCase) -ge 0 } else { $text -ceq $term.Value -or $full.Split('(')[0] -ceq $term.Value }
      if ($hit) { $count++; break }
    }
  }
  return $count
}

# The heap limit a -Filter run of $Project starts under, as { Gb; Source }, from the entry $Mem of Get-ExmodTestMemory;
# $Mem.FilterHeapGb or $Mem.FilterStartGb must be set. With a recorded peak of the filter (Get-ExmodFilterPeakGb) it is
# ceil(peak) + the headroom, at least filterStartGb and at most filterHeapGb. With none, it is filterStartGb plus
# ceil(tests the filter matches / filterTestsPerGb) (Get-ExmodFilterTestCount), at most filterHeapGb; with no count,
# filterStartGb. Without filterStartGb the start is filterHeapGb.
function Get-ExmodFilterStart([string]$Project, [string]$Filter, $Mem) {
  $cap = if ($null -ne $Mem.FilterHeapGb) { $Mem.FilterHeapGb } else { $Mem.FilterStartGb }
  $floor = if ($null -ne $Mem.FilterStartGb) { [Math]::Min($Mem.FilterStartGb, $cap) } else { $cap }
  $peak = Get-ExmodFilterPeakGb $Project $Filter
  if ($null -ne $peak) {
    $gb = [int][Math]::Min($cap, [Math]::Max($floor, [Math]::Ceiling($peak + $ExmodFilterHeadroomGb)))
    return [pscustomobject]@{ Gb = $gb; Source = ("recorded peak {0:0.0} GiB, heap {1} GiB + {2}" -f $peak, $gb, $ExmodFilterHeadroomGb) }
  }
  $count = Get-ExmodFilterTestCount $Project $Filter
  if ($null -ne $count) {
    $gb = [int][Math]::Min($cap, $floor + [Math]::Ceiling($count / $Mem.FilterTestsPerGb))
    return [pscustomobject]@{ Gb = $gb; Source = "$count tests, heap $gb GiB + $ExmodFilterHeadroomGb" }
  }
  return [pscustomobject]@{ Gb = $floor; Source = "heap $floor GiB + $ExmodFilterHeadroomGb" }
}

# The memory a test unit takes: { ShareGb; ShareSource; LimitGb; FilterLimitGb; HeavyGb; RetryLimitGb; RetryShareGb }. ShareGb is
# the whole GiB taken from the budget and ShareSource the text saying where it came from. LimitGb is the GC heap limit the
# host runs under, or $null for none; FilterLimitGb and HeavyGb are set only when the run is under the filter limit, as
# that limit and as the limit EXMOD_HEAVY=1 would run it under. RetryLimitGb and RetryShareGb are set only when the run
# has a larger limit to rerun under after an OutOfMemoryException: that limit and that rerun's share, its limit plus the
# headroom and never below ShareGb.
# An unfiltered run takes its configured share (Get-ExmodConfiguredTestShare). A run with -Filter under the filter limit
# takes the limit Get-ExmodFilterStart chose plus the headroom. A run with -Filter under the assembly's whole heap takes
# the largest peak the memory log records for the same assembly and filter text (Get-ExmodFilterPeakGb) rounded up plus
# the headroom; with no such peak, the heap limit it starts under plus the headroom; with no `testMemory` entry either,
# the small default.
# $Project: the test assembly. $PartHeapGb: the partition's own `heapGb`, or $null. $Filtered: the run has -Filter.
# $Filter: the run's -Filter expression, or $null.
function Get-ExmodTestShare([string]$Project, $PartHeapGb, [bool]$Filtered, [string]$Filter = $null) {
  $share = Get-ExmodConfiguredTestShare $Project $PartHeapGb $Filtered $Filter
  $source = "heap $($share.LimitGb) GiB + $ExmodFilterHeadroomGb"
  if ($Filtered -and $share.StartSource) { $source = $share.StartSource }
  elseif ($Filtered) {
    $peak = Get-ExmodFilterPeakGb $Project $Filter
    if ($null -ne $peak) {
      $share.ShareGb = [int][Math]::Ceiling($peak + $ExmodFilterHeadroomGb)
      $source = "recorded peak {0:0.0} GiB + {1}" -f $peak, $ExmodFilterHeadroomGb
    }
    elseif ($null -eq $share.LimitGb) {
      $share.ShareGb = $ExmodFilterDefaultShareGb
      $source = 'default for a filtered run with no testMemory entry'
    }
    else { $share.ShareGb = $share.LimitGb + $ExmodFilterHeadroomGb }
  }
  if ($Filtered) {
    if ($null -ne $share.RetryLimitGb) { $share.RetryShareGb = [Math]::Max($share.RetryLimitGb + $ExmodFilterHeadroomGb, $share.ShareGb) }
  }
  else { $source = 'configured heap' }
  $share | Add-Member -NotePropertyName ShareSource -NotePropertyValue $source -Force
  return $share
}

# The configured memory a test unit takes, before any recorded peak: { ShareGb; LimitGb; FilterLimitGb; HeavyGb; RetryLimitGb; RetryShareGb }. ShareGb is the whole GiB taken
# from the budget; LimitGb the GC heap limit the host runs under, or $null for none; FilterLimitGb and HeavyGb are set only
# when the run is under the filter limit, as that limit and as the limit EXMOD_HEAVY=1 would run it under. RetryLimitGb
# and RetryShareGb are set only when the run starts under a limit below the one it may rerun under after an
# OutOfMemoryException: that limit and that rerun's share. StartSource, set when the run is under the filter limit, says
# where the limit came from. A filtered run starts under the limit Get-ExmodFilterStart chooses and may rerun under
# `filterHeapGb`; under EXMOD_HEAVY=1 it may rerun under the largest `heapGb` of the partition parts its filter can reach
# (Get-ExmodFilterReachGb), or under the whole heap when the filter cannot be shown to miss a heavier part.
# $Project: the test assembly. $PartHeapGb: the partition's own `heapGb`, or $null. $Filtered: the run has -Filter.
# $Filter: the run's -Filter expression, or $null. A filter that names one setup row (Test-ExmodRowFilter) of an assembly
# with `rowHeapGb` starts under that limit whatever EXMOD_HEAVY says, with `filterHeapGb` as the rerun limit when it is higher.
function Get-ExmodConfiguredTestShare([string]$Project, $PartHeapGb, [bool]$Filtered, [string]$Filter = $null) {
  $mem = Get-ExmodTestMemory $Project
  $heap = if ($null -ne $PartHeapGb) { [int]$PartHeapGb } elseif ($mem) { $mem.HeapGb } else { $null }
  if ($Filtered -and $mem -and $null -ne $mem.RowHeapGb -and (Test-ExmodRowFilter $Filter)) {
    $row = $mem.RowHeapGb
    $retry = if ($null -ne $mem.FilterHeapGb -and $mem.FilterHeapGb -gt $row) { $mem.FilterHeapGb } else { $null }
    return [pscustomobject]@{ ShareGb = $row + $ExmodHostOverheadGb; LimitGb = $row; FilterLimitGb = $row; HeavyGb = $heap; RetryLimitGb = $retry; RetryShareGb = $(if ($retry) { $retry + $ExmodHostOverheadGb }) }
  }
  $useFilterLimit = $Filtered -and $mem -and $null -ne $mem.FilterHeapGb
  $heavyGb = $null
  if ($useFilterLimit -and $env:EXMOD_HEAVY -eq '1') {
    $reach = Get-ExmodFilterReachGb $Project $Filter
    if ($null -ne $reach) { $heap = $reach }
    $heavyGb = $heap
  }
  if ($useFilterLimit) {
    $chosen = Get-ExmodFilterStart $Project $Filter $mem
    $start = $chosen.Gb
    $larger = if ($null -ne $heavyGb) { $heavyGb } else { $mem.FilterHeapGb }
    $retry = if ($start -lt $larger) { $larger } else { $null }
    return [pscustomobject]@{ ShareGb = $start + $ExmodHostOverheadGb; LimitGb = $start; FilterLimitGb = $start; HeavyGb = $heap; RetryLimitGb = $retry; RetryShareGb = $(if ($retry) { $retry + $ExmodHostOverheadGb }); StartSource = $chosen.Source }
  }
  if ($null -eq $heap) {
    return [pscustomobject]@{ ShareGb = $ExmodUnlimitedTestShareGb; LimitGb = $null; FilterLimitGb = $null; HeavyGb = $null; RetryLimitGb = $null; RetryShareGb = $null }
  }
  return [pscustomobject]@{ ShareGb = $heap + $ExmodHostOverheadGb; LimitGb = $heap; FilterLimitGb = $null; HeavyGb = $null; RetryLimitGb = $null; RetryShareGb = $null }
}

# Starts sampling the resident memory of a test host's process tree every EXMOD_MEMORY_SAMPLE_MS (default 3000) ms.
# The host is the child of this process whose command line holds $Needle (its unique results directory), with every
# descendant of it, read from $env:EXMOD_PROC_DIR (default /proc). The PIDs of the host are written to the `pids` of
# $RecordPath, the reservation's booked-<id>.json, whenever they change. Returns the sampler for Stop-ExmodMemorySampler,
# or $null where the process table does not exist (Windows).
function Start-ExmodMemorySampler([string]$Needle, [string]$RecordPath) {
  $procDir = if ($env:EXMOD_PROC_DIR) { $env:EXMOD_PROC_DIR } else { '/proc' }
  if ([System.OperatingSystem]::IsWindows() -or -not (Test-Path -LiteralPath $procDir -PathType Container)) { return $null }
  $state = [hashtable]::Synchronized(@{ Stop = $false; PeakBytes = [int64]0 })
  $interval = if ($env:EXMOD_MEMORY_SAMPLE_MS) { [int]$env:EXMOD_MEMORY_SAMPLE_MS } else { 3000 }
  $ps = [powershell]::Create()
  [void]$ps.AddScript({
      param($Needle, $Parent, $Interval, $State, $ProcDir, $RecordPath)
      $written = ''
      while (-not $State.Stop) {
        $parentOf = @{}
        foreach ($dir in [System.IO.Directory]::GetDirectories($ProcDir)) {
          $id = [System.IO.Path]::GetFileName($dir)
          if ($id -notmatch '^\d+$') { continue }
          try { $stat = [System.IO.File]::ReadAllText("$dir/stat") } catch { continue }
          $parentOf[[int]$id] = [int]($stat.Substring($stat.LastIndexOf(')') + 2).Split(' ')[1])
        }
        $tree = [System.Collections.Generic.HashSet[int]]::new()
        foreach ($id in $parentOf.Keys) {
          if ($parentOf[$id] -ne $Parent) { continue }
          try { $cmd = [System.IO.File]::ReadAllText("$ProcDir/$id/cmdline") } catch { continue }
          if ($cmd.Contains($Needle, [System.StringComparison]::Ordinal)) { [void]$tree.Add($id) }
        }
        $roots = (@($tree) | Sort-Object) -join ','
        if ($RecordPath -and $roots -and $roots -ne $written) {
          try {
            $rec = [System.IO.File]::ReadAllText($RecordPath) | ConvertFrom-Json
            $rec.pids = @($tree | Sort-Object)
            [System.IO.File]::WriteAllText("$RecordPath.tmp", (ConvertTo-Json $rec -Compress))
            [System.IO.File]::Move("$RecordPath.tmp", $RecordPath, $true)
            $written = $roots
          }
          catch { }
        }
        do {
          $grew = $false
          foreach ($id in $parentOf.Keys) {
            if (-not $tree.Contains($id) -and $tree.Contains($parentOf[$id])) { [void]$tree.Add($id); $grew = $true }
          }
        } while ($grew)
        $bytes = [int64]0
        foreach ($id in $tree) {
          try { $bytes += [int64]([System.IO.File]::ReadAllText("$ProcDir/$id/statm").Split(' ')[1]) * 4096 } catch { }
        }
        if ($bytes -gt $State.PeakBytes) { $State.PeakBytes = $bytes }
        for ($waited = 0; $waited -lt $Interval -and -not $State.Stop; $waited += 100) { Start-Sleep -Milliseconds 100 }
      }
    }).AddArgument($Needle).AddArgument([Environment]::ProcessId).AddArgument($interval).AddArgument($state).AddArgument($procDir).AddArgument($RecordPath)
  return [pscustomobject]@{ Shell = $ps; Handle = $ps.BeginInvoke(); State = $state }
}

# Stops a sampler Start-ExmodMemorySampler returned and gives the largest resident size it saw in GiB, or $null for a
# $null sampler or when it never saw the host.
function Stop-ExmodMemorySampler($Sampler) {
  if (-not $Sampler) { return $null }
  $Sampler.State.Stop = $true
  try { $Sampler.Shell.EndInvoke($Sampler.Handle) } catch { }
  $Sampler.Shell.Dispose()
  if ($Sampler.State.PeakBytes -le 0) { return $null }
  return $Sampler.State.PeakBytes / 1GB
}

# Writes the per-test file of one finished host into Get-ExmodTestTimesRoot/$RunId/<$Label with / as ->.tsv, one line per
# test of $Tests (Read-ExmodTrxTests): outcome, seconds (3 decimals), class and display name, tab-separated, with tabs
# and line breaks of a name made spaces; and run.json beside it (root, commit, branch, whether the run was filtered, trigger, UTC time). Keeps the
# newest 60 run directories. Returns the run directory, or $null when it cannot be written.
function Write-ExmodTestTimes([string]$RunId, [string]$Root, $Tree, [string]$Label, $Tests, [bool]$Filtered = $false) {
  try {
    $store = Get-ExmodTestTimesRoot
    $dir = Join-Path $store $RunId
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $lines = @(foreach ($t in $Tests) {
        $name = $t.Name -replace '[\t\r\n]+', ' '
        '{0}{4}{1}{4}{2}{4}{3}' -f $t.Outcome, $t.Seconds.ToString('0.000', [System.Globalization.CultureInfo]::InvariantCulture), $t.Class, $name, "`t"
      })
    [System.IO.File]::WriteAllLines((Join-Path $dir (($Label -replace '/', '-') + '.tsv')), [string[]]$lines)
    $saved = $global:LASTEXITCODE
    $branch = $null
    try {
      $head = @(git -C $Root rev-parse --abbrev-ref HEAD 2>$null)
      if ($LASTEXITCODE -eq 0 -and $head.Count -eq 1) { $branch = $head[0] }
    }
    catch { }
    $global:LASTEXITCODE = $saved
    $run = [ordered]@{
      root = $Root; commit = $Tree.Commit; branch = $branch; filtered = $Filtered
      trigger = if ($env:EXMOD_RUN_TRIGGER) { $env:EXMOD_RUN_TRIGGER } else { 'direct' }
      time = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
    }
    [System.IO.File]::WriteAllText((Join-Path $dir 'run.json'), (ConvertTo-Json $run -Compress))
    $kept = @{ $true = 0; $false = 0 }
    foreach ($old in @(Get-ChildItem -LiteralPath $store -Directory | Sort-Object LastWriteTimeUtc -Descending)) {
      $wasFiltered = $false
      $runJson = Join-Path $old.FullName 'run.json'
      if (Test-Path -LiteralPath $runJson) {
        try { $wasFiltered = [bool](Get-Content -LiteralPath $runJson -Raw -ErrorAction Stop | ConvertFrom-Json).filtered } catch { }
      }
      $kept[$wasFiltered]++
      if ($kept[$wasFiltered] -gt 60) { Remove-Item -LiteralPath $old.FullName -Recurse -Force -ErrorAction SilentlyContinue }
    }
    return $dir
  }
  catch { return $null }
}

# The lines of `Slowest classes:` for the run directory $Dir: the $Top classes of its per-test files with the most
# seconds, summed across files, as `<seconds> <class> <parts>` largest first. A file name is
# `<version>-<project>[-<part>].tsv`; $Prefixes are the `<version>-<project>` of the run's hosts, and <parts> is the
# comma-joined part names of the files holding the class, `-` for a host without parts. Empty when $Dir holds no file.
function Get-ExmodSlowestClasses([string]$Dir, [string[]]$Prefixes, [int]$Top = 25) {
  $seconds = @{}
  $parts = @{}
  foreach ($f in @(Get-ChildItem -LiteralPath $Dir -Filter '*.tsv' -File -ErrorAction SilentlyContinue)) {
    $base = [System.IO.Path]::GetFileNameWithoutExtension($f.Name)
    $part = '-'
    foreach ($prefix in $Prefixes) { if ($base.StartsWith("$prefix-")) { $part = $base.Substring($prefix.Length + 1) } }
    foreach ($t in (Read-ExmodTestTimesFile $f.FullName)) {
      $seconds[$t.Class] = [double]$seconds[$t.Class] + $t.Seconds
      if (-not $parts.ContainsKey($t.Class)) { $parts[$t.Class] = [System.Collections.Generic.SortedSet[string]]::new() }
      [void]$parts[$t.Class].Add($part)
    }
  }
  foreach ($entry in ($seconds.GetEnumerator() | Sort-Object @{ Expression = { $_.Value }; Descending = $true }, Key | Select-Object -First $Top)) {
    '{0} {1} {2}' -f $entry.Value.ToString('0.0', [System.Globalization.CultureInfo]::InvariantCulture), $entry.Key, ($parts[$entry.Key] -join ',')
  }
}

# Appends one JSON line for a finished test host to $EXMOD_MEMORY_LOG (default ~/.cache/exmod/memory-peaks.jsonl):
# label, filtered, filter, shareGb, limitGb (null for none), peakGb (null when not sampled), seconds the share was
# held, exit code and UTC time. $Reservation is the one Lock-ExmodMemory returned. Failing to write is ignored.
function Add-ExmodMemoryPeakRecord([string]$Label, [bool]$Filtered, [string]$Filter, $Reservation, $LimitGb, $PeakGb, [int]$ExitCode) {
  try {
    $path = if ($env:EXMOD_MEMORY_LOG) { $env:EXMOD_MEMORY_LOG } else { Join-Path $HOME '.cache/exmod/memory-peaks.jsonl' }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
    $row = [ordered]@{
      label = $Label; filtered = $Filtered; filter = $Filter; shareGb = $Reservation.Gb; limitGb = $LimitGb
      peakGb = if ($null -ne $PeakGb) { [Math]::Round($PeakGb, 2) } else { $null }
      seconds = [Math]::Round(((Get-Date) - $Reservation.Taken).TotalSeconds); exit = $ExitCode
      time = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
    }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $row -Compress) + "`n")
    $log = [System.IO.File]::Open($path, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
    try { $log.Write($bytes, 0, $bytes.Length) }
    finally { $log.Dispose() }
  }
  catch { }
}

# The id of this exmod process's test run: $EXMOD_RUN_ID when set, else one id made on first use and kept, so every
# host of the process records the same one.
function Get-ExmodRunId {
  if ($env:EXMOD_RUN_ID) { return $env:EXMOD_RUN_ID }
  if (-not $script:ExmodRunId) { $script:ExmodRunId = [guid]::NewGuid().ToString('N').Substring(0, 12) }
  return $script:ExmodRunId
}

# HEAD of the checkout at $Root and whether its tracked files differ from it, as { Commit; Dirty }; both $null when git
# cannot say. Leaves $LASTEXITCODE as it found it.
function Get-ExmodRunTree([string]$Root) {
  $saved = $global:LASTEXITCODE
  $tree = [pscustomobject]@{ Commit = $null; Dirty = $null }
  try {
    $head = @(git -C $Root rev-parse HEAD 2>$null)
    if ($LASTEXITCODE -eq 0 -and $head.Count -eq 1 -and $head[0] -match '^[0-9a-f]{40,64}$') {
      $changes = @(git -C $Root status --porcelain --untracked-files=no 2>$null)
      if ($LASTEXITCODE -eq 0) { $tree = [pscustomobject]@{ Commit = $head[0]; Dirty = ($changes.Count -gt 0) } }
      else { $tree = [pscustomobject]@{ Commit = $head[0]; Dirty = $null } }
    }
  }
  catch { }
  $global:LASTEXITCODE = $saved
  return $tree
}

# The tests of the trx file $Path as { Outcome; Seconds; Class; Name } in file order (Name is the display name), read
# with a streaming XmlReader (a result's outcome and duration by test id, then the class and name of each test
# definition; a test without a result is left out). $null when the file is missing or unreadable.
function Read-ExmodTrxTests([string]$Path) {
  $reader = $null
  try {
    $settings = [System.Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
    $reader = [System.Xml.XmlReader]::Create($Path, $settings)
    $seconds = @{}
    $outcomes = @{}
    $tests = [System.Collections.Generic.List[object]]::new()
    while ($reader.Read()) {
      if ($reader.NodeType -ne [System.Xml.XmlNodeType]::Element) { continue }
      if ($reader.LocalName -eq 'UnitTestResult') {
        $id = $reader.GetAttribute('testId')
        $duration = $reader.GetAttribute('duration')
        if ($id -and $duration) {
          $seconds[$id] = [double]$seconds[$id] + [TimeSpan]::Parse($duration, [System.Globalization.CultureInfo]::InvariantCulture).TotalSeconds
          $outcomes[$id] = $reader.GetAttribute('outcome')
        }
      }
      elseif ($reader.LocalName -eq 'UnitTest') {
        $id = $reader.GetAttribute('id')
        $name = $reader.GetAttribute('name')
        if ($id -and $reader.ReadToDescendant('TestMethod')) {
          $class = $reader.GetAttribute('className')
          if ($class -and $seconds.ContainsKey($id)) {
            $tests.Add([pscustomobject]@{ Outcome = "$($outcomes[$id])"; Seconds = $seconds[$id]; Class = $class; Name = "$name" })
          }
        }
      }
    }
    return , $tests.ToArray()
  }
  catch { return $null }
  finally { if ($reader) { $reader.Dispose() } }
}

# Seconds per class of $Tests (Read-ExmodTrxTests) as an ordered map of the $Top largest.
function Get-ExmodClassSeconds($Tests, [int]$Top = 40) {
  $byClass = @{}
  foreach ($t in $Tests) { $byClass[$t.Class] = [double]$byClass[$t.Class] + $t.Seconds }
  $classes = [ordered]@{}
  foreach ($entry in ($byClass.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First $Top)) {
    $classes[$entry.Key] = [Math]::Round($entry.Value, 3)
  }
  return $classes
}

# Seconds per test class in the trx file $Path as an ordered map of the $Top largest. $null when the file is missing or
# unreadable.
function Read-ExmodTrxClassSeconds([string]$Path, [int]$Top = 40) {
  $tests = Read-ExmodTrxTests $Path
  if ($null -eq $tests) { return $null }
  return Get-ExmodClassSeconds $tests $Top
}

# The file of test-run records: $EXMOD_RUN_LOG, else ~/.cache/exmod/test-runs.jsonl.
function Get-ExmodRunLogPath {
  if ($env:EXMOD_RUN_LOG) { return $env:EXMOD_RUN_LOG }
  return Join-Path $HOME '.cache/exmod/test-runs.jsonl'
}

# The records of the run log in file order, each as an object; a line that is not a JSON object with a `run` key
# (concurrent appends can interleave) is skipped. Empty when the file is missing or unreadable.
function Read-ExmodRunLog {
  $path = Get-ExmodRunLogPath
  $rows = @()
  if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $rows }
  try { $lines = @(Get-Content -LiteralPath $path -ErrorAction Stop) } catch { return $rows }
  foreach ($line in $lines) {
    if (-not "$line".Trim()) { continue }
    try { $row = ConvertFrom-Json "$line" -ErrorAction Stop } catch { continue }
    if ($row -is [pscustomobject] -and $row.PSObject.Properties['run']) { $rows += $row }
  }
  return $rows
}

# The last record of each label in $Rows, in file order of those records.
function Select-ExmodLastPerLabel($Rows) {
  $rows = @($Rows)
  return @(for ($i = 0; $i -lt $rows.Count; $i++) {
      $later = $false
      for ($j = $i + 1; $j -lt $rows.Count; $j++) { if ($rows[$j].label -eq $rows[$i].label) { $later = $true; break } }
      if (-not $later) { $rows[$i] }
    })
}

# The labels of the partition hosts, in the newest run at $Root whose records name a part, that exited non-zero or
# were stopped (a record without `stopped` was not); $null when no such run is in the log. The newest run is the one
# of the last such record in file order.
function Get-ExmodRedParts([string]$Root) {
  $rows = @(Read-ExmodRunLog | Where-Object { $_.root -eq $Root -and $_.part })
  if (-not $rows) { return $null }
  $run = $rows[-1].run
  return @(Select-ExmodLastPerLabel @($rows | Where-Object { $_.run -eq $run }) | Where-Object { ($_.exit -ne 0 -or $_.stopped -eq $true) } |
      ForEach-Object { $_.label } | Select-Object -Unique)
}

# Appends one JSON line for a finished test host to $EXMOD_RUN_LOG (default ~/.cache/exmod/test-runs.jsonl): run
# ($RunId), trigger ($EXMOD_RUN_TRIGGER, else "direct"), root, commit, dirty ($Tree), label, part, filter, filtered,
# exit, seconds, UTC time, the tests/passed/failed/skipped counts of the host's summary line (null without one), the
# names of up to 50 failing tests (and truncated: true when there were more) and the seconds of the 40 largest test
# classes from $TrxPath (null when it cannot be read) and `times`, the run directory Write-ExmodTestTimes wrote the
# host's per-test file into (null when there is none), then `shard`, the shard name $Shard of a sharded -Filter host (null
# for any other). With $Stopped the host was stopped or never started: exit is null and `stopped: true` is added. $Output is the host's output lines. $TrxPath is deleted. The
# append holds the file exclusively (retrying while another host holds it), as concurrent appends overwrite each other.
# Writes nothing else and never throws.
function Add-ExmodTestRunRecord([string]$RunId, [string]$Root, $Tree, [string]$Label, [string]$Part, [bool]$Filtered, [string]$Filter, [int]$ExitCode, [double]$Seconds, $Output, [string]$TrxPath, [string]$Shard = '', [switch]$Stopped) {
  try {
    $classes = $null
    $times = $null
    if ($TrxPath -and (Test-Path -LiteralPath $TrxPath)) {
      $tests = Read-ExmodTrxTests $TrxPath
      if ($null -ne $tests) {
        $classes = Get-ExmodClassSeconds $tests
        $times = Write-ExmodTestTimes $RunId $Root $Tree $Label $tests $Filtered
      }
      Remove-Item -LiteralPath $TrxPath -Force -ErrorAction SilentlyContinue
    }
    $path = Get-ExmodRunLogPath
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
    $counts = @($Output | Select-String -Pattern 'Failed:\s*(\d+),\s*Passed:\s*(\d+),\s*Skipped:\s*(\d+),\s*Total:\s*(\d+)' -AllMatches |
        ForEach-Object { $_.Matches } | Select-Object -Last 1)
    $failures = @(Get-ExmodTestFailures @($Output | ForEach-Object { "$_" }))
    $names = @($failures | Select-Object -First 50 | ForEach-Object { $_.Name })
    $row = [ordered]@{
      run = $RunId
      trigger = if ($env:EXMOD_RUN_TRIGGER) { $env:EXMOD_RUN_TRIGGER } else { 'direct' }
      root = $Root; commit = $Tree.Commit; dirty = $Tree.Dirty
      label = $Label; part = if ($Part) { $Part } else { $null }
      filter = if ($Filter) { $Filter } else { $null }; filtered = $Filtered
      exit = if ($Stopped) { $null } else { $ExitCode }; seconds = [Math]::Round($Seconds, 1)
      time = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
      tests = if ($counts) { [int]$counts[0].Groups[4].Value } else { $null }
      passed = if ($counts) { [int]$counts[0].Groups[2].Value } else { $null }
      failed = if ($counts) { [int]$counts[0].Groups[1].Value } else { $null }
      skipped = if ($counts) { [int]$counts[0].Groups[3].Value } else { $null }
      failures = $names
    }
    if ($failures.Count -gt 50) { $row['truncated'] = $true }
    if ($Stopped) { $row['stopped'] = $true }
    $row['classes'] = $classes
    $row['times'] = $times
    $row['shard'] = if ($Shard) { $Shard } else { $null }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $row -Compress -Depth 4) + "`n")
    $log = $null
    for ($try = 0; $try -lt 300 -and -not $log; $try++) {
      try { $log = [System.IO.File]::Open($path, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None) }
      catch [System.IO.IOException] { Start-Sleep -Milliseconds (10 + (Get-Random -Maximum 20)) }
    }
    try { $log.Write($bytes, 0, $bytes.Length) }
    finally { $log.Dispose() }
  }
  catch { }
}

# Kills the process trees of the test hosts of this process still running: the children whose command line holds one of
# $Needles (a host's unique results directory, followed by the argument separator so a name that is a prefix of another
# does not match). Reads $env:EXMOD_PROC_DIR (default /proc); does nothing where the process table does not exist
# (Windows) and ignores a host that has ended meanwhile.
function Stop-ExmodTestHosts([string[]]$Needles) {
  $procDir = if ($env:EXMOD_PROC_DIR) { $env:EXMOD_PROC_DIR } else { '/proc' }
  if ([System.OperatingSystem]::IsWindows() -or -not (Test-Path -LiteralPath $procDir -PathType Container)) { return }
  $parent = [Environment]::ProcessId
  foreach ($dir in [System.IO.Directory]::GetDirectories($procDir)) {
    $id = [System.IO.Path]::GetFileName($dir)
    if ($id -notmatch '^\d+$') { continue }
    try {
      $stat = [System.IO.File]::ReadAllText("$dir/stat")
      if ([int]($stat.Substring($stat.LastIndexOf(')') + 2).Split(' ')[1]) -ne $parent) { continue }
      $cmd = [System.IO.File]::ReadAllText("$dir/cmdline")
      foreach ($needle in $Needles) {
        if ($cmd.Contains("$needle$([char]0)", [System.StringComparison]::Ordinal)) {
          [System.Diagnostics.Process]::GetProcessById([int]$id).Kill($true)
          break
        }
      }
    }
    catch { }
  }
}

# The `dotnet test` filter that selects what none of $Filters selects. Each filter is `|`-joined terms
# of the form <Property>~<value> or <Property>=<value>; the complement joins the negated terms
# (!~, !=) with `&`. Throws on a filter with parentheses, `&` or an already negated term.
function Get-ExmodComplementFilter([string[]]$Filters) {
  $terms = foreach ($f in $Filters) {
    foreach ($t in ($f -split '\|')) {
      if ($t -notmatch '^\s*(\w+)\s*([~=])\s*([^()&|!]+?)\s*$') {
        throw "Partition filter term '$t' is not <Property>~<value> or <Property>=<value>; a complement cannot be built from it."
      }
      "$($Matches[1])!$($Matches[2])$($Matches[3])"
    }
  }
  return ($terms -join '&')
}

# One result per assembly from the results of its partition runs (those carrying a Part): Ok when
# every part is, Total the sum (null when a part has none), Failures and Log gathered, Parts kept.
# Results without a Part pass through. Order follows each name's first result.
function Merge-ExmodPartitionResults($Results) {
  $out = @()
  foreach ($group in ($Results | Group-Object Name)) {
    $parts = @($group.Group | Where-Object { $_.Part })
    if (-not $parts) { $out += $group.Group; continue }
    $out += [pscustomobject]@{
      Name = $group.Name
      Ok = -not @($parts | Where-Object { -not $_.Ok })
      Line = "$($parts.Count) $(if ($parts[0].Shard) { 'shards' } else { 'partitions' })"
      Failures = @($parts | ForEach-Object { $_.Failures })
      Total = if (@($parts | Where-Object { $null -eq $_.Total })) { $null } else { [int](($parts | Measure-Object Total -Sum).Sum) }
      Log = (($parts | ForEach-Object { $_.Log }) -join ', ')
      Parts = $parts
    }
  }
  return $out
}

# The fully qualified names of the tests of the built test assembly $Dll that $Filter selects (every test when it is
# empty), one per test method, so a theory's rows are one name, in the order vstest lists them; empty when the filter
# matches nothing. Asks `$Dotnet vstest --ListFullyQualifiedTests`, writing its list into the folder $Dir. $null when the
# listing exits non-zero or writes no file.
function Get-ExmodListedTests([string]$Dotnet, [string]$Dll, [string]$Filter, [string]$Dir) {
  New-Item -ItemType Directory -Force -Path $Dir | Out-Null
  $list = Join-Path $Dir 'listed.txt'
  Remove-Item -LiteralPath $list -Force -ErrorAction SilentlyContinue
  $listArgs = @('vstest', $Dll, '--ListFullyQualifiedTests', "--ListTestsTargetPath:$list")
  if ($Filter) { $listArgs += "--TestCaseFilter:$Filter" }
  $out = & $Dotnet @listArgs 2>&1
  if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $list -PathType Leaf)) {
    Write-Host "shards: listing the tests of $Dll failed (exit $LASTEXITCODE): $(@($out | Select-Object -Last 3) -join ' ')"
    return $null
  }
  return , [string[]]@([System.IO.File]::ReadAllLines($list) | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
}

# The recorded seconds of each of the test methods $Names (fully qualified, a theory's rows summed under its method) of the
# assembly $Project, as a hashtable by name, from the per-test files under Get-ExmodTestTimesRoot, filtered runs too: a
# name takes its seconds from the newest run directory holding it, summed across that directory's files of $Project. A
# name no file holds has no entry; an empty table when the store cannot be read.
function Get-ExmodRecordedTestSeconds([string]$Project, [string[]]$Names) {
  $found = @{}
  $wanted = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Names), [StringComparer]::Ordinal)
  $classes = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($n in $wanted) { [void]$classes.Add($n.Substring(0, [Math]::Max(0, $n.LastIndexOf('.')))) }
  $pattern = '^[^-]+-' + [regex]::Escape($Project) + '(?:-[^-]+)?\.tsv$'
  try {
    foreach ($dir in (Get-ChildItem -LiteralPath (Get-ExmodTestTimesRoot) -Directory | Sort-Object LastWriteTimeUtc -Descending)) {
      if ($found.Count -ge $wanted.Count) { break }
      $here = @{}
      foreach ($f in @(Get-ChildItem -LiteralPath $dir.FullName -File | Where-Object { $_.Name -match $pattern })) {
        foreach ($line in [System.IO.File]::ReadLines($f.FullName)) {
          $cols = $line.Split("`t", 4)
          if ($cols.Count -ne 4 -or -not $classes.Contains($cols[2])) { continue }
          $full = if ($cols[3].StartsWith($cols[2] + '.', [StringComparison]::Ordinal)) { $cols[3] } else { $cols[2] + '.' + $cols[3] }
          $name = $full.Split('(')[0]
          if (-not $wanted.Contains($name) -or $found.ContainsKey($name)) { continue }
          $seconds = 0.0
          [void][double]::TryParse($cols[1], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$seconds)
          $here[$name] = [double]$here[$name] + $seconds
        }
      }
      foreach ($k in $here.Keys) { $found[$k] = $here[$k] }
    }
  }
  catch { }
  return $found
}

# The longest filter text a shard host is handed; a split whose shard filter is longer runs as one host.
$ExmodShardFilterMax = 100000

# $Names (test methods, Get-ExmodListedTests) split into at most $Count shards of about equal recorded seconds ($Seconds,
# Get-ExmodRecordedTestSeconds). A class is one unit unless its seconds are above the total over $Count, when each of its
# tests is a unit; a test with no recorded seconds weighs the mean of the recorded ones, and with none recorded every test
# weighs 1, so the split is by count. Units go heaviest first (ties by name) to the lightest shard (ties to the first).
# Returns one { Names; Seconds; Filter } per non-empty shard, heaviest first, Filter the shard's `FullyQualifiedName=`
# terms joined with `|` (filter characters escaped with `\`), and By, `recorded seconds` or `count`. Fewer than two
# names give one shard.
function Split-ExmodTestShards([string[]]$Names, [hashtable]$Seconds, [int]$Count) {
  $known = @($Names | Where-Object { $Seconds.ContainsKey($_) })
  $by = if ($known) { 'recorded seconds' } else { 'count' }
  $mean = if ($known) { ($known | ForEach-Object { [double]$Seconds[$_] } | Measure-Object -Sum).Sum / $known.Count } else { 1.0 }
  $weight = @{}
  foreach ($n in $Names) { $weight[$n] = if (-not $known) { 1.0 } elseif ($Seconds.ContainsKey($n)) { [double]$Seconds[$n] } else { $mean } }
  $total = ($Names | ForEach-Object { $weight[$_] } | Measure-Object -Sum).Sum
  $byClass = [ordered]@{}
  foreach ($n in $Names) {
    $class = $n.Substring(0, [Math]::Max(0, $n.LastIndexOf('.')))
    if (-not $byClass.Contains($class)) { $byClass[$class] = [System.Collections.Generic.List[string]]::new() }
    $byClass[$class].Add($n)
  }
  $units = foreach ($class in $byClass.Keys) {
    $tests = @($byClass[$class])
    $sum = ($tests | ForEach-Object { $weight[$_] } | Measure-Object -Sum).Sum
    if ($Count -gt 1 -and $sum -gt $total / $Count) {
      foreach ($t in $tests) { [pscustomobject]@{ Key = $t; Names = @($t); Weight = $weight[$t] } }
    }
    else { [pscustomobject]@{ Key = $class; Names = $tests; Weight = $sum } }
  }
  $shards = @(for ($i = 0; $i -lt [Math]::Max(1, $Count); $i++) { [pscustomobject]@{ Names = [System.Collections.Generic.List[string]]::new(); Seconds = 0.0; Filter = '' } })
  $sorted = [System.Collections.Generic.List[object]]::new()
  foreach ($u in @($units)) { $sorted.Add($u) }
  $sorted.Sort([Comparison[object]] { param($a, $b)
      $c = $b.Weight.CompareTo($a.Weight)
      if ($c -ne 0) { $c } else { [string]::CompareOrdinal($a.Key, $b.Key) } })
  foreach ($u in $sorted) {
    $light = $shards[0]
    foreach ($s in $shards) { if ($s.Seconds -lt $light.Seconds) { $light = $s } }
    foreach ($t in $u.Names) { $light.Names.Add($t) }
    $light.Seconds += $u.Weight
  }
  $out = @($shards | Where-Object { $_.Names.Count -gt 0 } | Sort-Object @{ Expression = { $_.Seconds }; Descending = $true })
  foreach ($s in $out) {
    $s.Filter = (@($s.Names | ForEach-Object { 'FullyQualifiedName=' + ($_ -replace '([\\()&|=!~])', '\$1') }) -join '|')
    $s | Add-Member -NotePropertyName By -NotePropertyValue $by
  }
  return , $out
}

# The shards a heavy -Filter run of the built unit $Item splits into, as Split-ExmodTestShards returns them with Host added
# (Get-ExmodShardPlacement: $null for this machine, else a host of Get-ExmodTestHosts), or $null for one host. $RunFilter
# is the filter the host would run under (the parked rows left out); $Count the shards asked for, cut to the shares of
# $ShareGb the memory budget (Get-ExmodMemoryBudget, when there is one) holds plus those the test hosts hold
# (Get-ExmodHostSlots). One host when $Count is below 2, the listing fails, the filter selects fewer than two test
# methods or a shard's filter would pass $ExmodShardFilterMax characters; each case but the first prints a `shards:`
# line. A plan placing a shard on a test host prints a `shards:` line naming each such shard and its host.
function Get-ExmodShardPlan([string]$Dotnet, $Item, [string]$RunFilter, [int]$Count, $ShareGb) {
  if ($Count -lt 2) { return $null }
  $budget = Get-ExmodMemoryBudget
  $hosts = Get-ExmodTestHosts
  $label = "$($Item.Version)/$($Item.Project)"
  $localSlots = if ($null -ne $budget -and $ShareGb -gt 0) { [int][Math]::Floor($budget / $ShareGb) } else { $Count }
  $hostSlots = @($hosts | ForEach-Object { Get-ExmodHostSlots $_ $ShareGb })
  $slots = $localSlots + [int](($hostSlots | Measure-Object -Sum).Sum)
  if ($slots -lt $Count) {
    $cut = [int][Math]::Max(1, $slots)
    if ($hosts) {
      $each = (@(for ($i = 0; $i -lt $hosts.Count; $i++) { "$($hosts[$i].Name) $($hostSlots[$i]) of $($hosts[$i].MemoryGb) GiB" }) -join ', ')
      Write-Host "shards: $label asks $Count; the hosts hold $cut share(s) of $ShareGb GiB (here $localSlots of the $budget GiB budget, $each)"
    }
    else { Write-Host "shards: $label asks $Count; the $budget GiB budget holds $cut share(s) of $ShareGb GiB" }
    $Count = $cut
    if ($Count -lt 2) { return $null }
  }
  $projDir = if (Test-Path -LiteralPath $Item.Proj -PathType Container) { $Item.Proj } else { Split-Path -Parent $Item.Proj }
  $dll = [System.IO.Path]::Combine($projDir, "bin/Debug/$($Item.Tfm)/$($Item.Project).dll")
  $names = Get-ExmodListedTests $Dotnet $dll $RunFilter "$($Item.Blame)-list"
  if ($null -eq $names) { return $null }
  if ($names.Count -lt 2) {
    Write-Host "shards: $label runs as one host: the filter selects $($names.Count) test method(s)"
    return $null
  }
  $shards = Split-ExmodTestShards $names (Get-ExmodRecordedTestSeconds $Item.Project $names) $Count
  $longest = ($shards | ForEach-Object { $_.Filter.Length } | Measure-Object -Maximum).Maximum
  if ($longest + $RunFilter.Length + 5 -gt $ExmodShardFilterMax) {
    Write-Host "shards: $label runs as one host: a shard's filter would be $longest characters"
    return $null
  }
  $sizes = ($shards | ForEach-Object { if ($_.By -eq 'count') { "$($_.Names.Count) test(s)" } else { '{0} test(s) {1:0} s' -f $_.Names.Count, $_.Seconds } }) -join ', '
  Write-Host "shards: $label in $($shards.Count) test processes of $($names.Count) test methods, by $($shards[0].By): $sizes"
  $places = Get-ExmodShardPlacement $shards.Count $localSlots $hosts $ShareGb
  for ($i = 0; $i -lt $shards.Count; $i++) { $shards[$i] | Add-Member -NotePropertyName Host -NotePropertyValue $places[$i] -Force }
  $away = @(for ($i = 0; $i -lt $shards.Count; $i++) { if ($places[$i]) { "shard$($i + 1) on $($places[$i].Name) ($($places[$i].Target))" } })
  if ($away) { Write-Host "shards: $label places $($away -join ', '); the rest run here" }
  return , $shards
}

# The test hosts a sharded run places shards on besides this machine: the lines of $env:EXMOD_TEST_HOSTS when it is set
# and not empty (`none` names no host), else of the file ~/.config/exmod/hosts, which may be missing. A line is
# `<name> <ssh target> <memory GiB> <threads> [wsl=<distro>] [dotnet=<path>] [timeout=<minutes>]`; the variable may also
# separate lines with `;`, and `#` starts a comment. Memory is what the host's test hosts may take in all and threads
# the most test hosts it runs at once. With wsl the ssh server is Windows and every command runs in that WSL
# distribution through C:\Program Files\WSL\wsl.exe; without it the ssh login shell runs them, which needs bash, rsync,
# setsid and timeout. dotnet is the host's dotnet (default ~/.dotnet/dotnet); timeout is the most minutes one test host
# there runs (default 120, a fraction allowed). Returns { Name; Target; MemoryGb; Threads; Wsl; Dotnet; TimeoutS } in
# line order. Throws naming the line on one that does not parse, a repeated name or the name `local`.
function Get-ExmodTestHosts {
  $text = if ($env:EXMOD_TEST_HOSTS) { $env:EXMOD_TEST_HOSTS -replace ';', "`n" }
  else {
    $path = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.config/exmod/hosts'
    if (Test-Path -LiteralPath $path -PathType Leaf) { [System.IO.File]::ReadAllText($path) } else { '' }
  }
  if ($text.Trim() -eq 'none') { return , @() }
  $hosts = [System.Collections.Generic.List[object]]::new()
  foreach ($raw in ($text -split "`r?`n")) {
    $line = ($raw -replace '#.*$', '').Trim()
    if (-not $line) { continue }
    $f = @($line -split '\s+')
    if ($f.Count -lt 4 -or $f[2] -notmatch '^[1-9]\d*$' -or $f[3] -notmatch '^[1-9]\d*$') {
      throw "test hosts: '$line' is not <name> <ssh target> <memory GiB> <threads> [wsl=<distro>] [dotnet=<path>] [timeout=<minutes>]."
    }
    if ($f[0] -eq 'local' -or @($hosts | Where-Object { $_.Name -eq $f[0] })) { throw "test hosts: '$line' repeats the name $($f[0]) or takes the name local." }
    $h = [pscustomobject]@{ Name = $f[0]; Target = $f[1]; MemoryGb = [int]$f[2]; Threads = [int]$f[3]; Wsl = $null; Dotnet = '~/.dotnet/dotnet'; TimeoutS = 7200 }
    foreach ($opt in @($f | Select-Object -Skip 4)) {
      $minutes = 0.0
      if ($opt -match '^wsl=(\S+)$') { $h.Wsl = $Matches[1] }
      elseif ($opt -match '^dotnet=(\S+)$') { $h.Dotnet = $Matches[1] }
      elseif ($opt -match '^timeout=(\S+)$' -and [double]::TryParse($Matches[1], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$minutes) -and $minutes -gt 0) {
        $h.TimeoutS = [int][Math]::Ceiling($minutes * 60)
      }
      else { throw "test hosts: '$line' has '$opt', which is not wsl=<distro>, dotnet=<path> or timeout=<minutes above 0>." }
    }
    $hosts.Add($h)
  }
  return , $hosts.ToArray()
}

# The most shards of $ShareGb GiB the test host $TestHost (Get-ExmodTestHosts) takes: its memory over the share, rounded
# down, and at most its threads; its threads when $ShareGb is not above 0.
function Get-ExmodHostSlots($TestHost, $ShareGb) {
  if (-not ($ShareGb -gt 0)) { return [int]$TestHost.Threads }
  return [int][Math]::Min($TestHost.Threads, [Math]::Floor($TestHost.MemoryGb / $ShareGb))
}

# The place of each of $Count shards, heaviest first: $null for this machine, which takes at most $LocalSlots, else a
# host of $Hosts, which takes at most Get-ExmodHostSlots of $ShareGb. Each shard goes to the place whose slots would be
# the smallest fraction in use with it, ties to this machine and then to the earlier host. Returns fewer than $Count
# places when the slots run out.
function Get-ExmodShardPlacement([int]$Count, [int]$LocalSlots, $Hosts, $ShareGb) {
  $places = @([pscustomobject]@{ Host = $null; Slots = $LocalSlots; Used = 0 }) +
    @($Hosts | ForEach-Object { [pscustomobject]@{ Host = $_; Slots = (Get-ExmodHostSlots $_ $ShareGb); Used = 0 } })
  $out = [System.Collections.Generic.List[object]]::new()
  for ($i = 0; $i -lt $Count; $i++) {
    $best = $null
    foreach ($p in $places) {
      if ($p.Used -ge $p.Slots) { continue }
      if ($null -eq $best -or ($p.Used + 1) / $p.Slots -lt ($best.Used + 1) / $best.Slots) { $best = $p }
    }
    if ($null -eq $best) { break }
    $best.Used++
    $out.Add($best.Host)
  }
  return , $out.ToArray()
}

# $Text as one bash word: single-quoted, each ' in it written '\''.
function ConvertTo-ExmodBashWord([string]$Text) { return "'" + $Text.Replace("'", "'\''") + "'" }

# The program remote test hosts are reached with: $env:EXMOD_SSH, else ssh.
function Get-ExmodSsh { if ($env:EXMOD_SSH) { return $env:EXMOD_SSH } else { return 'ssh' } }

# The ssh options of every connection to a test host: no prompt, no terminal, 10 s to connect, a link that stops
# answering for a minute dropped (ssh then exits 255), warnings left out.
function Get-ExmodSshOptions {
  return @('-T', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', '-o', 'ServerAliveInterval=15', '-o', 'ServerAliveCountMax=4', '-o', 'LogLevel=ERROR')
}

# The command ssh asks $TestHost (Get-ExmodTestHosts) to run: bash reading $Length characters from its stdin, the
# base64 of a script, and running that script with stdin left to it. Through wsl.exe in the host's distribution when it
# has Wsl, else through its login shell.
function Get-ExmodRemoteCommand($TestHost, [int]$Length) {
  $inner = "read -r -N $Length s; source <(base64 -d <<<`$s)"
  if ($TestHost.Wsl) { return "`"C:\Program Files\WSL\wsl.exe`" -d $($TestHost.Wsl) --exec /bin/bash -c `"$inner`"" }
  return "bash -c '$inner'"
}

# The rsync arguments, before the two paths, that copy to or from $TestHost (`<target>:<path>` on its side): archive
# mode, files compared by content, missing folders made, through Get-ExmodSsh with Get-ExmodSshOptions, and with the
# host's Wsl rsync started in that distribution.
function Get-ExmodRsyncArgs($TestHost) {
  $a = @('-a', '--checksum', '--mkpath', '-e', ((@(Get-ExmodSsh) + @(Get-ExmodSshOptions)) -join ' '))
  if ($TestHost.Wsl) { $a += "--rsync-path=`"C:\Program Files\WSL\wsl.exe`" -d $($TestHost.Wsl) --exec rsync" }
  return $a
}

# Runs the bash script $Script on $TestHost (Get-ExmodTestHosts) over ssh: the script goes base64-encoded down ssh's
# stdin (Get-ExmodRemoteCommand), which then carries an empty line every $BeatS seconds until ssh ends and closes when
# this process ends, so a script watching it (Get-ExmodRemoteShardScript) sees a run that stopped or lost its link.
# $Tag is ssh's last argument, the script's $0, the needle Stop-ExmodTestHosts matches; it holds no character cmd.exe
# or a shell reads. Returns { Exit; Lines }: ssh's exit code (255 when ssh itself failed or could not start) and its
# output lines, stderr after stdout.
function Invoke-ExmodRemote($TestHost, [string]$Script, [string]$Tag, [int]$BeatS = 15) {
  $payload = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Script))
  $psi = [System.Diagnostics.ProcessStartInfo]::new((Get-ExmodSsh))
  foreach ($a in @(Get-ExmodSshOptions) + @($TestHost.Target, (Get-ExmodRemoteCommand $TestHost $payload.Length), $Tag)) { $psi.ArgumentList.Add($a) }
  $psi.UseShellExecute = $false
  $psi.RedirectStandardInput = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  try { $p = [System.Diagnostics.Process]::Start($psi) }
  catch { return [pscustomobject]@{ Exit = 255; Lines = @("$(Get-ExmodSsh) did not start: $($_.Exception.Message)") } }
  $err = $p.StandardError.ReadToEndAsync()
  $lines = [System.Collections.Generic.List[string]]::new()
  try {
    try { $p.StandardInput.Write($payload); $p.StandardInput.Flush() } catch { }
    $beat = [System.Diagnostics.Stopwatch]::StartNew()
    $next = $p.StandardOutput.ReadLineAsync()
    while ($true) {
      if ($next.Wait(500)) {
        if ($null -eq $next.Result) { break }
        $lines.Add($next.Result)
        $next = $p.StandardOutput.ReadLineAsync()
      }
      if ($beat.Elapsed.TotalSeconds -ge $BeatS) {
        try { $p.StandardInput.WriteLine(); $p.StandardInput.Flush() } catch { }
        $beat.Restart()
      }
    }
    $p.WaitForExit()
  }
  finally { try { $p.StandardInput.Close() } catch { } }
  foreach ($l in ($err.Result -split "`r?`n")) { if ($l) { $lines.Add($l) } }
  return [pscustomobject]@{ Exit = $p.ExitCode; Lines = $lines.ToArray() }
}

# The value of the AssemblyMetadata attribute named $Key on the assembly at $Path; $null when it has none or the file
# cannot be read as an assembly.
function Get-ExmodAssemblyMetadata([string]$Path, [string]$Key) {
  $serString = {
    param([byte[]]$b, [ref]$at)
    $i = $at.Value
    if ($i -ge $b.Length -or $b[$i] -eq 0xFF) { $at.Value = $i + 1; return $null }
    if ($b[$i] -lt 0x80) { $n = $b[$i]; $i += 1 }
    elseif (($b[$i] -band 0xC0) -eq 0x80) { $n = (($b[$i] -band 0x3F) -shl 8) -bor $b[$i + 1]; $i += 2 }
    else { $n = (($b[$i] -band 0x1F) -shl 24) -bor ($b[$i + 1] -shl 16) -bor ($b[$i + 2] -shl 8) -bor $b[$i + 3]; $i += 4 }
    $at.Value = $i + $n
    return [System.Text.Encoding]::UTF8.GetString($b, $i, $n)
  }
  $stream = $null
  $pe = $null
  try {
    $stream = [System.IO.File]::OpenRead($Path)
    $pe = [System.Reflection.PortableExecutable.PEReader]::new($stream)
    $md = [System.Reflection.Metadata.PEReaderExtensions]::GetMetadataReader($pe)
    foreach ($h in $md.GetAssemblyDefinition().GetCustomAttributes()) {
      $attr = $md.GetCustomAttribute($h)
      if ($attr.Constructor.Kind -ne [System.Reflection.Metadata.HandleKind]::MemberReference) { continue }
      $parent = $md.GetMemberReference([System.Reflection.Metadata.MemberReferenceHandle]$attr.Constructor).Parent
      if ($parent.Kind -ne [System.Reflection.Metadata.HandleKind]::TypeReference) { continue }
      if ($md.GetString($md.GetTypeReference([System.Reflection.Metadata.TypeReferenceHandle]$parent).Name) -ne 'AssemblyMetadataAttribute') { continue }
      $blob = $md.GetBlobBytes($attr.Value)
      $at = 2
      if ((& $serString $blob ([ref]$at)) -ne $Key) { continue }
      return (& $serString $blob ([ref]$at))
    }
  }
  catch { }
  finally {
    if ($pe) { $pe.Dispose() }
    if ($stream) { $stream.Dispose() }
  }
  return $null
}

# The dedicated-server install of series $Slug a remote test host is sent: of the folder the series' override variable
# names, the nearest .game/<slug>-server and the nearest .game/<slug> from $RepoRoot upward, the first holding
# VintagestoryServer.dll and no Vintagestory.dll, so never a client; $null when none does.
function Get-ExmodServerInstall([string]$Slug) {
  $dirs = @(Get-GameInstallOverride $Slug) + @(".game/$Slug-server", ".game/$Slug" | ForEach-Object {
      $hit = Find-ExmodAbove "$_/VintagestoryServer.dll"
      if ($hit) { Split-Path $hit -Parent } })
  foreach ($d in @($dirs | Where-Object { $_ })) {
    if ((Test-Path -LiteralPath (Join-Path $d 'VintagestoryServer.dll') -PathType Leaf) -and -not (Test-Path -LiteralPath (Join-Path $d 'Vintagestory.dll'))) { return $d }
  }
  return $null
}

# The checkout folders a remote test host is not sent: rsync exclude patterns.
$ExmodRemoteExcludes = @('.git', 'bin/', 'obj/', '/.exmod/', '/.game/', '/.dotnet/', '/.compat/', '/.extools/', 'node_modules/')

# The folders test assemblies read beside the checkout or beside one of its parents, the nearest walking up (iiex's
# WorkbenchPaths reads workbench so).
$ExmodRemoteSiblings = @('workbench')

# Copies onto $TestHost (Get-ExmodTestHosts) what a test host of the built unit $Item (Invoke-Test) reads, by content,
# under ~/.cache/exmod/remote/<name>-<hash> there (<name> the folder name of $RepoRoot, <hash> 8 hex digits of its path):
# the checkout as <name>/ without $ExmodRemoteExcludes, the unit's built test output into it, the exlib source the
# test output's ExpandedLib.Testing.dll was built beside (its ExlibSource, else the checkout's sibling exlib/src/ExpandedLib)
# as exlib/src/ExpandedLib, and the docs folder exmod.json names (under $env:EXDOCS_ROOT when that is set) as
# exdocs/<folder name>, and each $ExmodRemoteSiblings folder found from the checkout's parent upward beside the
# checkout's copy, without $ExmodRemoteExcludes; a source, docs or sibling folder that does not exist is not sent. The dedicated-server install of the
# unit's series (Get-ExmodServerInstall) goes to ~/.cache/exmod/remote/game/<series>, which every checkout shares. First
# kills the process groups of the pid files under run/ there, left by a run of this checkout that lost its link.
# Returns { Ok; Error; Base; Dll; Game; GameVariable; Docs }, the folders and test assembly as absolute paths there
# (Docs the exdocs folder or $null); Ok is false and Error names the host, the step that failed and its last output line.
function Sync-ExmodTestHost($TestHost, $Item) {
  $fail = { param($step, $why) [pscustomobject]@{ Ok = $false; Error = "sync to $($TestHost.Name) failed at $($step): $(@($why | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) | Select-Object -Last 1)" } }
  $projDir = if (Test-Path -LiteralPath $Item.Proj -PathType Container) { $Item.Proj } else { Split-Path -Parent $Item.Proj }
  $bin = [System.IO.Path]::GetFullPath((Join-Path $projDir "bin/Debug/$($Item.Tfm)"))
  $rel = [System.IO.Path]::GetRelativePath($RepoRoot, $bin) -replace '\\', '/'
  if ($rel -eq '..' -or $rel.StartsWith('../') -or [System.IO.Path]::IsPathRooted($rel)) { return (& $fail 'the test output' "$bin is outside $RepoRoot") }
  $slug = ($Item.Version -split '\.')[0..1] -join '.'
  $server = Get-ExmodServerInstall $slug
  if (-not $server) { return (& $fail 'the game' "no dedicated-server install of $slug (exmod provision game -Kind server)") }
  $rsync = Get-Command rsync -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $rsync) { return (& $fail 'rsync' 'rsync is not installed here') }
  $leaf = Split-Path $RepoRoot -Leaf
  $hash = [System.Convert]::ToHexString([System.Security.Cryptography.SHA1]::HashData([System.Text.Encoding]::UTF8.GetBytes($RepoRoot))).Substring(0, 8).ToLowerInvariant()
  $key = "$($leaf -replace '[^A-Za-z0-9._-]', '_')-$hash"
  $prep = @"
set -e
b="`$HOME/.cache/exmod/remote/$key"
mkdir -p "`$b/run" "`$b/results" "`$HOME/.cache/exmod/remote/game"
for f in "`$b"/run/*.pid; do [ -f "`$f" ] || continue; kill -KILL -- "-`$(cat "`$f")" 2>/dev/null || true; rm -f "`$f"; done
printf 'exmod-home=%s\n' "`$HOME"
"@
  $ran = Invoke-ExmodRemote $TestHost $prep 'exmod-sync'
  $remoteHome = @($ran.Lines | Where-Object { $_ -match '^exmod-home=(/.*)$' } | ForEach-Object { $Matches[1] }) | Select-Object -First 1
  if ($ran.Exit -ne 0 -or -not $remoteHome) { return (& $fail "ssh (exit $($ran.Exit))" $ran.Lines) }
  $base = "$remoteHome/.cache/exmod/remote/$key"
  $game = "$remoteHome/.cache/exmod/remote/game/$slug"
  $rsyncArgs = @(Get-ExmodRsyncArgs $TestHost)
  $copies = [System.Collections.Generic.List[object]]::new()
  $copies.Add(@('the checkout', (@('--delete') + @($ExmodRemoteExcludes | ForEach-Object { "--exclude=$_" })), $RepoRoot, "$base/$leaf"))
  $copies.Add(@('the test output', @('--delete'), $bin, "$base/$leaf/$rel"))
  $exlib = Get-ExmodAssemblyMetadata (Join-Path $bin 'ExpandedLib.Testing.dll') 'ExlibSource'
  if (-not $exlib -or -not (Test-Path -LiteralPath $exlib -PathType Container)) { $exlib = Join-Path (Split-Path $RepoRoot -Parent) 'exlib/src/ExpandedLib' }
  if (Test-Path -LiteralPath $exlib -PathType Container) { $copies.Add(@('the exlib source', @('--delete'), [System.IO.Path]::GetFullPath($exlib), "$base/exlib/src/ExpandedLib")) }
  $docsEntry = (Get-ExmodManifest).PSObject.Properties['docs']
  $docs = $null
  if ($docsEntry -and $docsEntry.Value) {
    $localDocs = [System.IO.Path]::GetFullPath((Join-Path $RepoRoot $docsEntry.Value)).TrimEnd('/', '\')
    if ($env:EXDOCS_ROOT) { $localDocs = Join-Path ([System.IO.Path]::GetFullPath($env:EXDOCS_ROOT)) (Split-Path $localDocs -Leaf) }
    if (Test-Path -LiteralPath $localDocs -PathType Container) {
      $docs = "$base/exdocs"
      $copies.Add(@('the docs', @('--delete'), $localDocs, "$docs/$(Split-Path $localDocs -Leaf)"))
    }
  }
  foreach ($sibling in $ExmodRemoteSiblings) {
    for ($dir = Split-Path $RepoRoot -Parent; $dir; $dir = Split-Path $dir -Parent) {
      $found = Join-Path $dir $sibling
      if (-not (Test-Path -LiteralPath $found -PathType Container)) { continue }
      $copies.Add(@("the $sibling folder", (@('--delete') + @($ExmodRemoteExcludes | ForEach-Object { "--exclude=$_" })), $found, "$base/$sibling"))
      break
    }
  }
  $copies.Add(@('the game', @('--delete'), $server, $game))
  foreach ($c in $copies) {
    $out = & $rsync.Source @rsyncArgs @($c[1]) "$($c[2].TrimEnd('/'))/" "$($TestHost.Target):$($c[3])/" 2>&1
    if ($LASTEXITCODE -ne 0) { return (& $fail "$($c[0]) (rsync exit $LASTEXITCODE)" $out) }
  }
  return [pscustomobject]@{
    Ok = $true; Error = $null; Base = $base; Dll = "$base/$leaf/$rel/$($Item.Project).dll"; Game = $game
    GameVariable = (Get-GameInstallVariable $slug); Docs = $docs
  }
}

# The seconds between the empty lines Invoke-ExmodRemote sends down a remote shard's stdin, and the seconds of silence
# after which the shard's script stops its test host.
$ExmodRemoteBeatS = 15
$ExmodRemoteSilenceS = 90

# The bash script one shard runs on a remote test host through Invoke-ExmodRemote, $Sync the host's Sync-ExmodTestHost
# result: `dotnet vstest` of the synced test assembly under $Filter with --Blame and the trx logger writing $TrxName,
# both into results/$Name (emptied first), with stdin closed, the game install in its variable, EXDOCS_ROOT at the synced
# docs when there are any and DOTNET_GCHeapHardLimit at $LimitGb GiB when that is not $null. The test host runs in a
# process group of its own under `timeout` (the host's TimeoutS, then killed 30 s later), its pid in run/$Name.pid while
# it runs, and the group is killed when the script's stdin ends or stays silent $SilenceS seconds. Exits with the test
# host's code: 124 on the timeout, 143 when the group was stopped.
function Get-ExmodRemoteShardScript($TestHost, $Sync, [string]$Name, [string]$Filter, [string]$TrxName, $LimitGb, [int]$SilenceS) {
  $q = { param($t) ConvertTo-ExmodBashWord $t }
  $dotnet = if ($TestHost.Dotnet.StartsWith('~/')) { '"$HOME"/' + (& $q $TestHost.Dotnet.Substring(2)) } else { & $q $TestHost.Dotnet }
  $results = "$($Sync.Base)/results/$Name"
  $lines = @(
    'exec 3<&0'
    "r=$(& $q $results)"
    "pidfile=$(& $q "$($Sync.Base)/run/$Name.pid")"
    'rm -rf "$r"; mkdir -p "$r"'
    "cd $(& $q (Split-Path $Sync.Dll -Parent))"
    "export $($Sync.GameVariable)=$(& $q $Sync.Game)"
  )
  if ($Sync.Docs) { $lines += "export EXDOCS_ROOT=$(& $q $Sync.Docs)" }
  if ($null -ne $LimitGb) { $lines += ('export DOTNET_GCHeapHardLimit=0x{0:X}' -f ([int64]$LimitGb * 1GB)) }
  $lines += @(
    "setsid timeout -k 30 $($TestHost.TimeoutS) $dotnet vstest $(& $q $Sync.Dll) $(& $q "--TestCaseFilter:$Filter") --Blame `"--ResultsDirectory:`$r`" $(& $q "--logger:trx;LogFileName=$TrxName") </dev/null 3<&- &"
    'p=$!'
    'echo "$p" > "$pidfile"'
    "( while read -r -t $SilenceS _ <&3; do :; done; kill -TERM -- -`$p 2>/dev/null; sleep 5; kill -KILL -- -`$p 2>/dev/null ) &"
    'w=$!'
    'wait "$p"; rc=$?'
    'kill "$w" 2>/dev/null'
    'rm -f "$pidfile"'
    'exit "$rc"'
  )
  return ($lines -join "`n") + "`n"
}

# Copies the results folder results/$Name of a shard on $TestHost ($Sync its Sync-ExmodTestHost result) into the local
# folder $Dir. Returns $null, or the line saying the copy failed.
function Receive-ExmodRemoteResults($TestHost, $Sync, [string]$Name, [string]$Dir) {
  $out = & rsync @(Get-ExmodRsyncArgs $TestHost) "$($TestHost.Target):$($Sync.Base)/results/$Name/" "$($Dir.TrimEnd('/'))/" 2>&1
  if ($LASTEXITCODE -eq 0) { return $null }
  return "results not brought back from $($TestHost.Name) (rsync exit $LASTEXITCODE): $(@($out | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) | Select-Object -Last 1)"
}

# The types a C# file declares: { Name; Indent; Start }, Indent the column of the declaration and Start its offset in $Text.
function Get-ExmodCsTypes([string]$Text) {
  $decl = '(?m)^([ \t]*)(?:\[[^\]\r\n]*\][ \t]*)*(?:(?:public|internal|private|protected|file|static|sealed|abstract|partial|unsafe|readonly|ref|new)[ \t]+)*(?:class|struct|interface|enum|record(?:[ \t]+(?:class|struct))?)[ \t]+([A-Za-z_]\w*)'
  foreach ($m in [regex]::Matches($Text, $decl)) {
    [pscustomobject]@{ Name = $m.Groups[2].Value; Indent = $m.Groups[1].Length; Start = $m.Index }
  }
}

# The outermost types of a test file: { Name; HasTests }, HasTests when the text from the type to the next outermost
# one holds a [Fact] or [Theory] style attribute. A type nested in another is not listed: a filter term cannot name it.
function Get-ExmodTestClasses([string]$Text) {
  $types = @(Get-ExmodCsTypes $Text)
  if (-not $types) { return }
  $top = ($types | Measure-Object -Property Indent -Minimum).Minimum
  $tops = @($types | Where-Object { $_.Indent -eq $top })
  for ($i = 0; $i -lt $tops.Count; $i++) {
    $end = if ($i + 1 -lt $tops.Count) { $tops[$i + 1].Start } else { $Text.Length }
    $body = $Text.Substring($tops[$i].Start, $end - $tops[$i].Start)
    [pscustomobject]@{ Name = $tops[$i].Name; HasTests = [bool]($body -match '\[\w*(?:Fact|Theory)\b') }
  }
}

# The member names a changed C# file's diff touches: from `git diff -U0 $Base...HEAD`, the declaration on each changed or
# removed line, or for a comment or attribute line the declaration below it, or for a line inside a member the nearest
# declaration above it at a smaller indent. Returns the names, or
# $null when the file is deleted, has no diff or a changed line sits outside every member (the caller then takes the type).
function Get-ExmodChangedMembers([string]$Root, [string]$Rel, [string]$Base) {
  $path = Join-Path $Root $Rel
  if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
  $lines = @(Get-Content -LiteralPath $path)
  $diff = @(git -C $Root diff -U0 "$Base...HEAD" -- $Rel 2>$null)
  if ($LASTEXITCODE -ne 0 -or -not $diff) { return $null }
  $decl = '^\s*(?:\[[^\]]*\]\s*)*(?:(?:public|internal|private|protected|static|readonly|const|sealed|override|virtual|abstract|required|new|unsafe|volatile|partial)\s+)+(?!.*\b(?:class|struct|interface|enum|record)\b)[\w<>\[\],.?\s]+?\s+(\w+)\s*(?:=>|=|\(|\{|;)'
  $indent = { param($l) $l.Length - $l.TrimStart().Length }
  $enclosing = {
    param($i)
    if ($lines[$i].TrimStart() -match '^(//|\[)') {
      for ($j = $i + 1; $j -lt $lines.Count; $j++) {
        if (-not $lines[$j].Trim() -or $lines[$j].TrimStart() -match '^(//|\[)') { continue }
        if ($lines[$j] -match $decl) { return $Matches[1] }
        break
      }
    }
    $mine = & $indent $lines[$i]
    for ($j = $i - 1; $j -ge 0; $j--) {
      if (-not $lines[$j].Trim() -or (& $indent $lines[$j]) -ge $mine) { continue }
      if ($lines[$j] -match $decl) { return $Matches[1] }
    }
    return $null
  }
  $names = [System.Collections.Generic.List[string]]::new()
  foreach ($l in $diff) {
    if ($l -match '^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@') {
      $start = [int]$Matches[1]
      $count = if ($Matches[2]) { [int]$Matches[2] } else { 1 }
      $range = if ($count -eq 0) { @($start) } else { @($start..($start + $count - 1)) }
      foreach ($n in $range) {
        $i = $n - 1
        if ($i -lt 0 -or $i -ge $lines.Count -or -not $lines[$i].Trim()) { continue }
        $name = if ($lines[$i] -match $decl) { $Matches[1] } else { & $enclosing $i }
        if (-not $name) { return $null }
        if ($name -notin $names) { $names.Add($name) }
      }
    }
    elseif ($l -match '^-(?!--)' -and $l.Substring(1) -match $decl) {
      if ($Matches[1] -notin $names) { $names.Add($Matches[1]) }
    }
  }
  if ($names.Count -eq 0) { return $null }
  return @($names)
}

# The names a test file reaches a type by: the type, and for a `...Config` type the `...Values` accessor the config
# generator emits for it.
function Get-ExmodTypeAliases([string]$Type) {
  $Type
  if ($Type.EndsWith('Config') -and $Type.Length -gt 6) { $Type.Substring(0, $Type.Length - 6) + 'Values' }
}

# The `dotnet test` filter terms of every row of setup $Setup: the main row (`row: <id>)`) and its variants and tick
# orders (`row: <id>/...`, `row: <id>@...`), exactly, so a setup whose id starts with another's is not selected. An id
# with `@` or `/` names one tick-order or variant row and gives its one term.
function Get-ExmodSetupRowTerms([string]$Setup) {
  if ($Setup.Contains('@') -or $Setup.Contains('/')) { return @("DisplayName~row: $Setup\)") }
  @("DisplayName~row: $Setup\)", "DisplayName~row: $Setup/", "DisplayName~row: $Setup@")
}

# True when $Filter is only `DisplayName~row: <setup>` terms joined by `|` and every setup is one of $Parked: such a
# partition selects no test while they are parked. False for an empty filter or any other term.
function Test-ExmodAllParked([string]$Filter, [string[]]$Parked) {
  if (-not $Filter -or -not $Parked) { return $false }
  foreach ($term in $Filter.Split('|')) {
    if ($term -notmatch '^DisplayName~row: (.+)$' -or $Matches[1] -notin $Parked) { return $false }
  }
  $true
}

# The setup ids a changed path reaches for one `affectedSetups` entry { class; files; recordings } (folders relative to
# $Root): a changed file under `files` its own `setup` id (its base name when deleted or unnamed) and the setups whose
# file names that id as `setups/<id>"`; a changed file under `recordings` the id of its base name. Returns
# { Id; Why } per id.
function Get-ExmodSetupIds([string]$Root, [string[]]$Changed, $Entry, [string]$Base) {
  $files = ([string]$Entry.files).TrimEnd('/') + '/'
  $recordings = ([string]$Entry.recordings).TrimEnd('/') + '/'
  $found = [ordered]@{}
  foreach ($rel in $Changed) {
    if ($rel.StartsWith($files, [StringComparison]::Ordinal) -and $rel.EndsWith('.json') -and $rel.IndexOf('/', $files.Length) -lt 0) {
      $id = [IO.Path]::GetFileNameWithoutExtension($rel)
      $path = Join-Path $Root $rel
      $text = if (Test-Path -LiteralPath $path -PathType Leaf) { Get-Content -LiteralPath $path -Raw } else { (git -C $Root show "${Base}:$rel" 2>$null) -join "`n" }
      if ($text -match '"setup"\s*:\s*"([^"]+)"') { $id = $Matches[1] }
      if (-not $found.Contains($id)) { $found[$id] = "changed setup file $rel" }
      $dir = Join-Path $Root $files
      if (Test-Path -LiteralPath $dir -PathType Container) {
        foreach ($f in (Get-ChildItem -LiteralPath $dir -Filter '*.json' -File)) {
          $other = Get-Content -LiteralPath $f.FullName -Raw
          if ($other -notmatch ('setups/' + [regex]::Escape($id) + '"')) { continue }
          $oid = $f.BaseName
          if ($other -match '"setup"\s*:\s*"([^"]+)"') { $oid = $Matches[1] }
          if (-not $found.Contains($oid)) { $found[$oid] = "setup file $($f.Name) follows changed $rel" }
        }
      }
    }
    elseif ($rel.StartsWith($recordings, [StringComparison]::Ordinal) -and $rel.EndsWith('.json')) {
      $id = [IO.Path]::GetFileNameWithoutExtension($rel)
      if (-not $found.Contains($id)) { $found[$id] = "changed recording $rel" }
    }
  }
  foreach ($id in $found.Keys) { [pscustomobject]@{ Id = $id; Why = $found[$id] } }
}

# The exlib checkout a repository builds against and what changed in it: { Root; Ref; Base; Changed; Note }, or $null
# when the manifest has no `depends.exlib`. The root is $env:ExlibRoot, else `exlib` beside the nearest
# Directory.Build.props above $Root that sets ExlibRoot. The base is the merge-base of the checkout's HEAD with
# $BaseRef, default `int`. Without $BaseRef a checkout that is not on a lane branch (on `int`, `dev` or `main`, or
# detached) reads no changes. Changed is empty with a Note when no checkout or base is found, or when it reads none.
function Get-ExmodExlibChanges([string]$Root, $Manifest, [string]$BaseRef) {
  $deps = if ($Manifest.PSObject.Properties['depends']) { $Manifest.depends } else { $null }
  if (-not $deps -or -not $deps.PSObject.Properties['exlib']) { return $null }
  $lib = $env:ExlibRoot
  if (-not $lib) {
    for ($dir = Split-Path -Parent $Root; $dir; $dir = Split-Path -Parent $dir) {
      $props = Join-Path $dir 'Directory.Build.props'
      if ((Test-Path -LiteralPath $props -PathType Leaf) -and (Get-Content -LiteralPath $props -Raw) -match '<ExlibRoot') { $lib = Join-Path $dir 'exlib'; break }
    }
  }
  $none = { param($why) [pscustomobject]@{ Root = $lib; Ref = ''; Base = ''; Changed = @(); Note = "exlib: $why, its changes are not read." } }
  if (-not $lib -or -not (Test-Path -LiteralPath $lib -PathType Container)) { return (& $none 'no exlib checkout found (ExlibRoot unset or missing)') }
  $lib = (Resolve-Path -LiteralPath $lib).Path.TrimEnd('/', '\')
  if ($lib -eq $Root.TrimEnd('/', '\')) { return $null }
  $ref = $BaseRef
  if (-not $ref) {
    $branch = @(git -C $lib symbolic-ref --quiet --short HEAD 2>$null)
    if ($LASTEXITCODE -ne 0) { return (& $none "$lib is detached and no -ExlibBase names a base") }
    if ($branch[0] -in @('int', 'dev', 'main')) { return (& $none "$lib is on $($branch[0]) and no -ExlibBase names a base") }
    $ref = 'int'
  }
  $sha = @(git -C $lib merge-base HEAD $ref 2>&1)
  if ($LASTEXITCODE -ne 0) { return (& $none "no merge-base of HEAD with $ref at $lib") }
  $changed = @(git -C $lib diff --name-only "$($sha[0])...HEAD" 2>&1)
  if ($LASTEXITCODE -ne 0) { return (& $none "git diff failed at ${lib}: $($changed -join ' ')") }
  [pscustomobject]@{ Root = $lib; Ref = $ref; Base = $sha[0]; Changed = $changed; Note = "exlib: read $lib, base merge-base HEAD $ref ($($sha[0].Substring(0, [Math]::Min(9, $sha[0].Length)))), $($changed.Count) changed file(s)." }
}

function Add-ExmodAffected($Entries, [string]$Name, [string]$Why, [bool]$Direct) {
  if (-not $Entries.Contains($Name)) { $Entries[$Name] = [pscustomobject]@{ Name = $Name; Why = [System.Collections.Generic.List[string]]::new(); Direct = $false } }
  if ($Why -notin $Entries[$Name].Why) { $Entries[$Name].Why.Add($Why) }
  if ($Direct) { $Entries[$Name].Direct = $true }
}

# The test classes a change can fail, from the changed paths $Changed (relative to $Root, `/`-separated) and the test
# project folders $TestDirs (absolute). Returns { Classes = @({ Name; Why; Direct }); SkippedHeavy = @(names); Filter }.
#   1. every class with tests declared in a changed .cs file under a test folder;
#   2. every class with tests in a test file that names, as a whole word, a type declared in another changed .cs file
#      (a deleted file's types are read from $Base);
#   3. every class of $Always, which must be declared in some test file;
#   a changed .json file, or file under an `assets` folder, takes the classes of the test files that name its base name
#   (of three characters or more, so a locale file `en.json` names nothing).
#   $Setups (manifest `affectedSetups`, { class; files; recordings } with folders relative to $Root): a changed setup file
#   or recording selects only the rows of its setup in that class, as `DisplayName~row: <id>` terms; a class already in
#   whole drops them, and a heavy class does not hide them.
#   $MemberTypes (manifest `affectedMembers`): a changed source file declaring one of these types selects the test files
#   that name the type (a `...Config` type also as its generated `...Values`) and a member whose lines the diff touched,
#   not every file that names the type; a source file naming such a member also selects as though it had changed.
#   $Exlib (Get-ExmodExlibChanges): the types of its changed `src/` .cs files select like those of $Changed.
# A class of $Heavy stays out unless 1 or 2 put it in (Direct). Filter is `FullyQualifiedName~.<class>.` terms joined by
# `|` (a row selection its own terms), empty with no class.
function Get-ExmodAffectedPlan([string]$Root, [string[]]$Changed, [string[]]$TestDirs, [string[]]$Always, [string[]]$Heavy, [string]$Base, $Setups = @(), [string[]]$MemberTypes = @(), $Exlib = $null) {
  $prefixes = @($TestDirs | ForEach-Object { [IO.Path]::GetRelativePath($Root, $_).Replace('\', '/').TrimEnd('/') + '/' })
  $inTests = { param($rel) foreach ($pre in $prefixes) { if ($rel.StartsWith($pre, [StringComparison]::Ordinal)) { return $true } }; return $false }

  $tests = @()
  foreach ($dir in $TestDirs) {
    foreach ($f in (Get-ChildItem -LiteralPath $dir -Recurse -Filter '*.cs' -File | Where-Object { $_.FullName -notmatch '[\\/](bin|obj)[\\/]' })) {
      $text = Get-Content -LiteralPath $f.FullName -Raw
      $tests += [pscustomobject]@{ Rel = [IO.Path]::GetRelativePath($Root, $f.FullName).Replace('\', '/'); Text = $text; Classes = @(Get-ExmodTestClasses $text) }
    }
  }

  $entries = [ordered]@{}
  $changedTests = @($Changed | Where-Object { $_.EndsWith('.cs') -and (& $inTests $_) })
  foreach ($t in ($tests | Where-Object { $_.Rel -in $changedTests })) {
    foreach ($c in ($t.Classes | Where-Object { $_.HasTests })) { Add-ExmodAffected $entries $c.Name "changed test file $($t.Rel)" $true }
  }

  $sourceTypes = [ordered]@{}
  $memberSets = [ordered]@{}
  foreach ($rel in ($Changed | Where-Object { $_.EndsWith('.cs') -and -not (& $inTests $_) })) {
    $path = Join-Path $Root $rel
    $text = if (Test-Path -LiteralPath $path -PathType Leaf) { Get-Content -LiteralPath $path -Raw } else { (git -C $Root show "${Base}:$rel" 2>$null) -join "`n" }
    foreach ($ty in (Get-ExmodCsTypes $text)) {
      if ($ty.Name -in $MemberTypes) {
        $members = Get-ExmodChangedMembers $Root $rel $Base
        if ($members) {
          if (-not $memberSets.Contains($ty.Name)) { $memberSets[$ty.Name] = [ordered]@{} }
          foreach ($m in $members) { if (-not $memberSets[$ty.Name].Contains($m)) { $memberSets[$ty.Name][$m] = $rel } }
          continue
        }
      }
      foreach ($alias in $(if ($ty.Name -in $MemberTypes) { Get-ExmodTypeAliases $ty.Name } else { $ty.Name })) {
        if (-not $sourceTypes.Contains($alias)) { $sourceTypes[$alias] = $rel }
      }
    }
  }
  if ($memberSets.Count -gt 0) {
    $members = @($memberSets.Values | ForEach-Object { $_.Keys } | Select-Object -Unique)
    $memberRx = [regex]::new('(?<![A-Za-z0-9_])(?:' + (($members | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')(?![A-Za-z0-9_])')
    $configFiles = @($memberSets.Values | ForEach-Object { $_.Values })
    foreach ($rel in @(git -C $Root ls-files '*.cs')) {
      if ((& $inTests $rel) -or $rel -in $configFiles) { continue }
      $path = Join-Path $Root $rel
      if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
      $text = Get-Content -LiteralPath $path -Raw
      $read = @($memberRx.Matches($text) | ForEach-Object { $_.Value } | Select-Object -First 1)
      if (-not $read) { continue }
      foreach ($ty in (Get-ExmodCsTypes $text)) {
        if (-not $sourceTypes.Contains($ty.Name)) { $sourceTypes[$ty.Name] = "$rel, reads member $($read[0])" }
      }
    }
  }
  if ($Exlib) {
    foreach ($rel in ($Exlib.Changed | Where-Object { $_.EndsWith('.cs') -and $_.StartsWith('src/', [StringComparison]::Ordinal) })) {
      $path = Join-Path $Exlib.Root $rel
      $text = if (Test-Path -LiteralPath $path -PathType Leaf) { Get-Content -LiteralPath $path -Raw } else { (git -C $Exlib.Root show "$($Exlib.Base):$rel" 2>$null) -join "`n" }
      foreach ($ty in (Get-ExmodCsTypes $text)) { if (-not $sourceTypes.Contains($ty.Name)) { $sourceTypes[$ty.Name] = "exlib $rel" } }
    }
  }
  $assetNames = [ordered]@{}
  foreach ($rel in ($Changed | Where-Object { -not $_.EndsWith('.cs') -and ($_.EndsWith('.json') -or $_ -match '(^|/)assets/') })) {
    $name = [IO.Path]::GetFileNameWithoutExtension($rel)
    if ($name.Length -ge 3 -and -not $assetNames.Contains($name)) { $assetNames[$name] = $rel }
  }
  foreach ($set in @(@{ Names = $sourceTypes; Direct = $true }, @{ Names = $assetNames; Direct = $false })) {
    if ($set.Names.Count -eq 0) { continue }
    $named = [regex]::new('(?<![A-Za-z0-9_])(?:' + (($set.Names.Keys | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')(?![A-Za-z0-9_])')
    foreach ($t in $tests) {
      $hit = @($named.Matches($t.Text) | ForEach-Object { $_.Value } | Select-Object -Unique -First 3)
      if (-not $hit) { continue }
      $why = ($hit | ForEach-Object { "names $_ ($($set.Names[$_]))" }) -join ', '
      foreach ($c in ($t.Classes | Where-Object { $_.HasTests })) { Add-ExmodAffected $entries $c.Name $why $set.Direct }
    }
  }

  foreach ($type in $memberSets.Keys) {
    $aliases = Get-ExmodTypeAliases $type
    $typeRx = [regex]::new('(?<![A-Za-z0-9_])(?:' + (($aliases | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')(?![A-Za-z0-9_])')
    $memberRx = [regex]::new('(?<![A-Za-z0-9_])(?:' + (($memberSets[$type].Keys | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')(?![A-Za-z0-9_])')
    foreach ($t in $tests) {
      if (-not $typeRx.IsMatch($t.Text)) { continue }
      $hit = @($memberRx.Matches($t.Text) | ForEach-Object { $_.Value } | Select-Object -Unique -First 3)
      if (-not $hit) { continue }
      $via = $typeRx.Match($t.Text).Value
      $why = ($hit | ForEach-Object { "names $via.$_ ($($memberSets[$type][$_]))" }) -join ', '
      foreach ($c in ($t.Classes | Where-Object { $_.HasTests })) { Add-ExmodAffected $entries $c.Name $why $true }
    }
  }

  $declared = @($tests | ForEach-Object { $_.Classes } | ForEach-Object { $_.Name })
  foreach ($name in $Always) {
    if ($name -notin $declared) { throw "exmod.json: affectedAlways names $name, which no test file declares." }
    Add-ExmodAffected $entries $name 'affectedAlways' $false
  }

  $skipped = @($entries.Values | Where-Object { -not $_.Direct -and $_.Name -in $Heavy } | ForEach-Object { $_.Name })
  $classes = @($entries.Values | Where-Object { $_.Name -notin $skipped } | Sort-Object Name)
  $terms = @($classes | ForEach-Object { "FullyQualifiedName~.$($_.Name)." })
  foreach ($entry in $Setups) {
    $class = [string]$entry.class
    if ($class -in $classes.Name) { continue }
    $ids = @(Get-ExmodSetupIds $Root $Changed $entry $Base)
    if (-not $ids) { continue }
    $classes += [pscustomobject]@{ Name = $class; Why = [System.Collections.Generic.List[string]]@($ids | ForEach-Object { "rows of $($_.Id): $($_.Why)" }); Direct = $true }
    $terms += @($ids | ForEach-Object { Get-ExmodSetupRowTerms $_.Id })
  }
  $filter = ($terms -join '|')
  return [pscustomobject]@{ Classes = $classes; SkippedHeavy = $skipped; Filter = $filter }
}

# The heavy test classes: one per line of $EXMOD_HEAVY_TESTS when set, else of heavy-tests.txt at $RepoRoot beside exmod.json,
# text after `#` ignored; empty when the file is missing.
function Get-ExmodHeavyClasses {
  $path = if ($env:EXMOD_HEAVY_TESTS) { $env:EXMOD_HEAVY_TESTS } else { Join-Path $RepoRoot 'heavy-tests.txt' }
  if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return @() }
  return @(Get-Content -LiteralPath $path | ForEach-Object { ($_ -split '#')[0].Trim() } | Where-Object { $_ })
}

# Get-ExmodAffectedPlan for this checkout: the paths `git diff` names between $Base and HEAD, the manifest's test projects
# and `affectedAlways`, and the heavy classes. Throws when git cannot diff $Base.
function Get-ExmodAffectedPlanHere([string]$Base, [string]$ExlibBase = '') {
  $changed = @(git -C $RepoRoot diff --name-only --relative "$Base...HEAD" 2>&1)
  if ($LASTEXITCODE -ne 0) { throw "git diff $Base...HEAD failed at ${RepoRoot}: $($changed -join ' ')" }
  $manifest = Get-ExmodManifest
  $always = if ($manifest.PSObject.Properties['affectedAlways']) { @($manifest.affectedAlways) } else { @() }
  $dirs = @((Get-ExmodTestProjects).Values | ForEach-Object { if (Test-Path -LiteralPath $_.Proj -PathType Container) { $_.Proj } else { Split-Path -Parent $_.Proj } } | Select-Object -Unique)
  $setups = if ($manifest.PSObject.Properties['affectedSetups']) { @($manifest.affectedSetups) } else { @() }
  $memberTypes = if ($manifest.PSObject.Properties['affectedMembers']) { @($manifest.affectedMembers) } else { @() }
  $exlib = Get-ExmodExlibChanges $RepoRoot $manifest $ExlibBase
  $plan = Get-ExmodAffectedPlan $RepoRoot $changed $dirs $always (Get-ExmodHeavyClasses) $Base $setups $memberTypes $exlib
  $plan | Add-Member -NotePropertyName Notes -NotePropertyValue @(if ($exlib) { $exlib.Note })
  $plan | Add-Member -NotePropertyName ChangedCount -NotePropertyValue $changed.Count -PassThru
}

function Write-ExmodAffectedPlan($Plan, [string]$Base) {
  Write-Host "Affected test classes (base $Base, $($Plan.ChangedCount) changed file(s)):"
  foreach ($note in $Plan.Notes) { Write-Host $note }
  foreach ($c in $Plan.Classes) {
    $why = ($c.Why | Select-Object -First 3) -join '; '
    $more = if ($c.Why.Count -gt 3) { " (+$($c.Why.Count - 3) more)" } else { '' }
    Write-Host ("  {0,-44} {1}{2}" -f $c.Name, $why, $more)
  }
  if ($Plan.SkippedHeavy) { Write-Host "Left out, heavy and not directly affected: $($Plan.SkippedHeavy -join ', ')" }
  Write-Host "$($Plan.Classes.Count) class(es)."
}

function Invoke-Test([string[]]$Argv) {
  $positional = @(Get-Positional $Argv @('-Throttle', '-Filter', '-Parts', '-Base', '-ExlibBase', '-Shards') @('-Coverage', '-AcceptDrop', '-NoBuild', '-StopOnRed', '-Affected', '-List'))
  $version = if ($positional.Count -gt 0) { $positional[0] } else { 'latest' }
  $throttle = [int](Get-Opt $Argv '-Throttle' 0)
  $coverage = Get-Flag $Argv '-Coverage'
  $acceptDrop = Get-Flag $Argv '-AcceptDrop'
  $noBuild = Get-Flag $Argv '-NoBuild'
  # Passed straight to `dotnet test --filter`, so it takes that expression grammar
  # (`FullyQualifiedName~Boiler`, `Name=X|Name=Y`). A bare class name works because the runner treats
  # an unqualified term as a substring match on the fully qualified name.
  $filter = Get-Opt $Argv '-Filter' ''
  $partsArg = Get-Opt $Argv '-Parts' ''
  $stopOnRed = ((Get-Flag $Argv '-StopOnRed') -or "$env:EXMOD_RUN_TRIGGER".StartsWith('landing:')) -and $env:EXMOD_STOP_ON_RED -ne '0'
  if ($partsArg -and $filter) { throw "-Parts and -Filter cannot be combined: -Filter runs an assembly whole." }
  $affected = Get-Flag $Argv '-Affected'
  $baseArg = Get-Opt $Argv '-Base' ''
  $exlibBaseArg = Get-Opt $Argv '-ExlibBase' ''
  $listOnly = Get-Flag $Argv '-List'
  $shardsArg = Get-Opt $Argv '-Shards' ''
  if ($shardsArg -and $shardsArg -notmatch '^\s*[1-9]\d*\s*$') { throw "-Shards takes a whole number of at least 1." }
  $shardCount = if ($shardsArg) { [int]$shardsArg } elseif ($env:EXMOD_HEAVY -eq '1') { 4 } else { 1 }
  if ($baseArg -and -not $affected) { throw "-Base needs -Affected." }
  if ($exlibBaseArg -and -not $affected) { throw "-ExlibBase needs -Affected." }
  if ($listOnly -and -not $affected) {
    foreach ($p in (Get-ExmodTestProjects).Values) {
      $partitions = Get-ExmodPartitions $p.Project
      if (-not $partitions) { continue }
      Write-Host "$($p.Project):"
      foreach ($part in $partitions.Parts) {
        $heap = if ($part.HeapGb) { "$($part.HeapGb) GiB" } else { 'default heap' }
        Write-Host ("  {0,-12} {1,-14} {2} term(s)" -f $part.Name, $heap, @($part.Filter -split '[|&]').Count)
      }
    }
    return
  }
  if ($affected) {
    if ($filter -or $partsArg -or $coverage) { throw "-Affected builds its own filter: it cannot be combined with -Filter, -Parts or -Coverage." }
    $baseRef = if ($baseArg) { $baseArg } else { 'dev' }
    $plan = Get-ExmodAffectedPlanHere $baseRef $exlibBaseArg
    Write-ExmodAffectedPlan $plan $baseRef
    if ($listOnly) { return }
    if (-not $plan.Classes) { Write-Host 'Nothing affected: no test run.'; return }
    $filter = $plan.Filter
  }
  if ($shardsArg -and [int]$shardsArg -gt 1 -and -not $filter) { throw "-Shards splits a -Filter or -Affected run: it needs one of them." }
  $parked = Get-ExmodParked
  $parkedFilter = (@($parked.Ids | ForEach-Object { Get-ExmodSetupRowTerms $_ } | ForEach-Object { $_ -replace '^DisplayName~', 'DisplayName!~' }) -join '&')
  $census = Get-ExmodCensusPath $parked.Ids
  # A short -Filter term reaches a heavy class through its method names.
  if ($filter -and -not $affected -and (Test-ExmodLaneLimits)) {
    $heavyFilter = (@(Get-ExmodHeavyClasses | ForEach-Object { "FullyQualifiedName!~.$_." }) -join '&')
    if ($heavyFilter) { $filter = "($filter)&$heavyFilter" }
  }

  # The units wait for memory shares while the caller's flock holds the build lock, and a -Coverage run that holds
  # the whole budget waits for that lock; exmod takes it itself.
  if ($env:EXMOD_BUILD_LOCK) {
    $outer = Get-FlockAncestorHolder $env:EXMOD_BUILD_LOCK
    if ($outer) { throw "exmod test takes the build lock itself: $env:EXMOD_BUILD_LOCK is held by parent process $outer; run it without the outer flock on that lock." }
  }

  # Dependency order and project paths come from Get-ExmodTestProjects, shared with
  # `build -Tests` so the two commands can't drift on what "every test project" means.
  $projects = Get-ExmodTestProjects

  $wanted = Resolve-GameVersions $version
  $dotnet = Resolve-DotnetHost $wanted
  Write-Host "Using dotnet host: $dotnet"

  # Mirrors .github/workflows/tests.yml: collect cobertura over the solution and ratchet against
  # coverage_gate.py. The gate floors track the current build, so this always uses the latest version.
  # -Filter does not apply here; the solution run is always whole.
  if ($coverage) {
    $reservation = Lock-ExmodMemory -Gb (Get-ExmodMemoryBudget) -Label 'coverage'
    try {
      Invoke-WithBuildLock {
        $toolsDir = Join-Path (Get-ExmodDotnetDir) 'tools'
        & $dotnet tool install dotnet-coverage --tool-path $toolsDir 2>$null | Out-Null
        $dc = Join-Path $toolsDir "dotnet-coverage$ExeSuffix"
        $cov = Join-Path $RepoRoot '.exmod/out/coverage.xml'
        New-Item -ItemType Directory -Force -Path (Split-Path $cov) | Out-Null
        Write-Host "Collecting coverage over the latest suite..."
        $parkedArg = if ($parkedFilter) { " --filter `"$parkedFilter`"" } else { '' }
        & $dc collect -f cobertura -o $cov "$dotnet test `"$(Get-ExmodSolution)`" -c Debug --nologo$parkedArg" 2>&1 |
          Tee-Object -Variable collected | Out-Host
        $collectOk = ($LASTEXITCODE -eq 0)

        # One VSTest summary per assembly: "Passed!  - Failed: 0, Passed: 12, Skipped: 0, Total: 12,
        # Duration: 3 s - ExpandedLib.Tests.dll (net10.0)". A latest-series test project with no such
        # line discovered no tests.
        $series = $CurrentGameVersion
        $counted = @{}
        foreach ($line in $collected) {
          if ("$line" -match '(Passed|Failed)!.*Total:\s*(\d+).*\s-\s+(\S+)\.dll\b') {
            $counted["$series/$($Matches[3])"] = [pscustomobject]@{
              Name = "$series/$($Matches[3])"; Ok = ($Matches[1] -eq 'Passed' -and [int]$Matches[2] -gt 0); Total = [int]$Matches[2]
            }
          }
        }
        foreach ($p in $projects.Values | Where-Object { $series -in $_.Series }) {
          $name = "$series/$($p.Project)"
          if (-not $counted.Contains($name)) { $counted[$name] = [pscustomobject]@{ Name = $name; Ok = $false; Total = $null } }
        }
        $results = @($counted.Values | Sort-Object Name)
        Write-Host ""
        foreach ($r in $results | Where-Object { $null -eq $_.Total }) {
          Write-Host ("FAIL  {0,-40} NO TEST SUMMARY - the assembly discovered no tests" -f $r.Name)
        }
        foreach ($r in $results | Where-Object { $_.Total -eq 0 }) {
          Write-Host ("FAIL  {0,-40} zero tests discovered" -f $r.Name)
        }
        $drops = Compare-ExmodCensus $results $census $acceptDrop
        if (-not $collectOk) { throw "Coverage collection failed." }
        Assert-ExmodTestRun $results $drops $census
        Write-ExmodCensus $results $census

        $py = (Get-Command python -ErrorAction SilentlyContinue) ?? (Get-Command python3 -ErrorAction SilentlyContinue)
        if (-not $py) { throw "Python is required for the coverage gate but was not found (coverage.xml was still written)." }
        $floors = Get-ExmodCoverageFloors
        if (-not $floors) {
          Write-Host "No coverage floors file (manifest coverageFloors, tests/ or infra/test/) - coverage collected, no gate."
          return
        }
        & $py.Source (Join-Path $ToolsRoot 'tools/coverage_gate.py') $cov $floors
        $floorsOk = ($LASTEXITCODE -eq 0)
        # Every client-guarded block needs a covered line or an entry in the allowlist beside the floors.
        Write-Host ""
        Push-Location $RepoRoot
        try {
          & $py.Source (Join-Path $ToolsRoot 'tools/side_gate_coverage.py') $cov $floors (Join-Path (Split-Path $floors -Parent) 'side-gate-allowlist.json')
          $sideOk = ($LASTEXITCODE -eq 0)
        } finally { Pop-Location }
        if (-not $floorsOk) { throw "Coverage gate failed." }
        if (-not $sideOk) { throw "Side gate failed." }
        Write-Host "Coverage gate passed."
      }
    }
    finally { Unlock-ExmodMemory $reservation }
    return
  }

  # -Parts: the partition names to run, or `red`, the parts that failed or were stopped in the last partitioned run.
  $partNames = $null
  $redLabels = $null
  if ($partsArg) {
    $declared = @()
    foreach ($v in $wanted) {
      foreach ($p in $projects.Values | Where-Object { $v -in $_.Series }) {
        $declared += @((Get-ExmodPartitions $p.Project).Parts | ForEach-Object { $_.Name })
      }
    }
    $declared = @($declared | Select-Object -Unique)
    if ($partsArg -eq 'red') {
      $redLabels = Get-ExmodRedParts $RepoRoot
      if (-not $redLabels) {
        Write-Host "-Parts red: no red part in the last partitioned run at $RepoRoot ($(Get-ExmodRunLogPath))."
        exit 2
      }
    }
    else {
      $partNames = @($partsArg -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
      $unknown = @($partNames | Where-Object { $_ -notin $declared })
      if ($unknown) { throw "-Parts: no partition named $($unknown -join ', '); the parts are $($declared -join ', '), or red." }
    }
  }

  $work = foreach ($v in $wanted) {
    foreach ($mod in $projects.Keys) {
      # A sample or an extra project (samples/HelloExpanded.csproj, verify/ExlibVerify.Tests/ExlibVerify.Tests.csproj)
      # only targets $(CurrentGameTfm) - a legacy matrix buys it nothing, so it is skipped rather
      # than failed on '-f net8.0'/'net7.0'.
      if ($v -notin $projects[$mod].Series) { continue }
      [pscustomobject]@{
        Version = $v
        Tfm     = $GameTfms[$v]
        Project = $projects[$mod].Project
        Proj    = $projects[$mod].Proj
        Legacy  = ($GameTfms[$v] -ne 'net10.0')   # legacy TFMs need the multi-target opt-in
        Log     = Join-Path $RepoRoot ".exmod/test-logs/$v-$($projects[$mod].Project).log"
        Blame   = Join-Path $RepoRoot ".exmod/test-results/$v-$($projects[$mod].Project)"
      }
    }
  }

  # One parallel MSBuild call per series builds the shared mod projects once. This also auto-provisions each version's game binaries once, up
  # front, letting the test phase run in parallel with --no-build. With -NoBuild nothing is built:
  # an item counts as built when its Debug test assembly for the TFM exists.
  if ($noBuild) { Write-Host "Not building: testing $($work.Count) target(s) across version(s): $($wanted -join ', ')" }
  else { Write-Host "Building $($work.Count) test target(s) across version(s): $($wanted -join ', ')" }
  $failedProj = @()
  if (-not $noBuild) {
    $failedProj += @(Invoke-WithBuildLock {
        foreach ($group in ($work | Group-Object Version)) {
          Invoke-ExmodParallelBuild $dotnet @($group.Group) 'Debug' @('--nologo', '-v', 'q') $true
        }
      })
  }
  $built = foreach ($item in $work) {
    if ($noBuild) {
      $projDir = if (Test-Path -LiteralPath $item.Proj -PathType Container) { $item.Proj } else { Split-Path -Parent $item.Proj }
      $dll = Join-Path $projDir "bin/Debug/$($item.Tfm)/$($item.Project).dll"
      $have = Test-Path -LiteralPath $dll -PathType Leaf
      $item | Add-Member -NotePropertyName BuildOk -NotePropertyValue $have -PassThru |
        Add-Member -NotePropertyName BuildLine -NotePropertyValue "Not built for $($item.Version): $dll is missing; drop -NoBuild or build first" -PassThru
      continue
    }
    $item | Add-Member -NotePropertyName BuildOk -NotePropertyValue ($item.Proj -notin $failedProj) -PassThru |
      Add-Member -NotePropertyName BuildLine -NotePropertyValue 'build failed' -PassThru
  }

  # Without -Filter an assembly with manifest partitions runs as one process per partition; with it, whole, or split
  # into shards of its tests.
  $units = foreach ($item in $built) {
    $partitions = if ($filter) { $null } else { Get-ExmodPartitions $item.Project }
    if (-not $partitions) {
      if ($partsArg) { continue }
      $share = Get-ExmodTestShare $item.Project $null ([bool]$filter) $filter
      $listFilter = if ($parkedFilter) { "($filter)&$parkedFilter" } else { $filter }
      $shards = if ($filter -and $item.BuildOk) { Get-ExmodShardPlan $dotnet $item $listFilter $shardCount $share.ShareGb } else { $null }
      if (-not $shards) {
        $item | Select-Object * |
          Add-Member -NotePropertyName Share -NotePropertyValue $share -PassThru -Force
        continue
      }
      for ($i = 0; $i -lt $shards.Count; $i++) {
        $name = "shard$($i + 1)"
        $item | Select-Object * |
          Add-Member -NotePropertyName Part -NotePropertyValue $name -PassThru -Force |
          Add-Member -NotePropertyName Shard -NotePropertyValue $true -PassThru -Force |
          Add-Member -NotePropertyName PartFilter -NotePropertyValue "($filter)&($($shards[$i].Filter))" -PassThru -Force |
          Add-Member -NotePropertyName Share -NotePropertyValue $share -PassThru -Force |
          Add-Member -NotePropertyName Log -NotePropertyValue ($item.Log -replace '\.log$', "-$name.log") -PassThru -Force |
          Add-Member -NotePropertyName Blame -NotePropertyValue "$($item.Blame)-$name" -PassThru -Force |
          Add-Member -NotePropertyName RemoteHost -NotePropertyValue $shards[$i].Host -PassThru -Force |
          Add-Member -NotePropertyName Needle -NotePropertyValue ('exmod-shard:' + ("$($item.Blame)-$name" -replace '[^A-Za-z0-9._/-]', '_')) -PassThru -Force
      }
      continue
    }
    foreach ($part in $partitions.Parts) {
      if ($partNames -and $part.Name -notin $partNames) { continue }
      if ($redLabels -and "$($item.Version)/$($item.Project)/$($part.Name)" -notin $redLabels) { continue }
      $share = Get-ExmodTestShare $item.Project $part.HeapGb $false
      $item | Select-Object * |
        Add-Member -NotePropertyName Part -NotePropertyValue $part.Name -PassThru -Force |
        Add-Member -NotePropertyName PartFilter -NotePropertyValue $part.Filter -PassThru -Force |
        Add-Member -NotePropertyName AllParked -NotePropertyValue (Test-ExmodAllParked $part.Filter $parked.Ids) -PassThru -Force |
        Add-Member -NotePropertyName Share -NotePropertyValue $share -PassThru -Force |
        Add-Member -NotePropertyName Log -NotePropertyValue ($item.Log -replace '\.log$', "-$($part.Name).log") -PassThru -Force |
        Add-Member -NotePropertyName Blame -NotePropertyValue "$($item.Blame)-$($part.Name)" -PassThru -Force
    }
  }
  if ($partsArg -and -not @($units)) {
    Write-Host "-Parts $partsArg selects no partition of the series run ($($wanted -join ', '))."
    exit 2
  }
  $manifestIndex = 0
  $unitLabel = { param($u) "$($u.Version)/$($u.Project)$(if ($u.Part) { "/$($u.Part)" })" }
  $recorded = if ($filter) { @{} } else { Get-ExmodRecordedSeconds @($units | ForEach-Object { & $unitLabel $_ }) }
  $units = @($units | ForEach-Object { $_ | Add-Member -NotePropertyName ManifestIndex -NotePropertyValue ($manifestIndex++) -PassThru -Force } |
      Sort-Object @{ Expression = { [double]$recorded[(& $unitLabel $_)] }; Descending = $true },
        @{ Expression = { $_.Share.ShareGb }; Descending = $true }, ManifestIndex)
  if ($throttle -le 0) {
    $throttle = $units.Count
    $budget = Get-ExmodMemoryBudget
    $partUnits = @($units | Where-Object { $_.Part -and -not $_.Shard })
    if ($null -ne $budget -and $partUnits.Count -gt 0) {
      $shares = ($partUnits | ForEach-Object { "$($_.Part) $($_.Share.ShareGb)" }) -join ', '
      Write-Host "Partitions: $($units.Count) test process(es), each started when the $budget GiB memory budget holds its share ($shares)."
    }
  }

  $waves = @($units | ForEach-Object { Get-ExmodTestWave $_.Version } | Sort-Object -Unique)
  foreach ($wave in $waves) {
    $seq = 0
    foreach ($u in @($units | Where-Object { (Get-ExmodTestWave $_.Version) -eq $wave })) {
      $u | Add-Member -NotePropertyName Seq -NotePropertyValue ($seq++) -Force
    }
  }
  if ($waves.Count -gt 1) {
    Write-Host "EXLIB_WRITE_GOLDENS is set: the $CurrentGameVersion lanes run first, the older series after them."
  }
  $stop = [System.Collections.Concurrent.ConcurrentDictionary[string, string]]::new()
  $results = @(Invoke-WithTestPhase {
      foreach ($item in $units) {
        if (Test-Path -LiteralPath $item.Blame) { Remove-Item -LiteralPath $item.Blame -Recurse -Force }
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $item.Log) | Out-Null
      }
      $syncs = @{}
      foreach ($item in @($units | Where-Object { $_.RemoteHost -and $_.BuildOk })) {
        $key = "$($item.RemoteHost.Name)|$($item.Version)|$($item.Project)"
        if (-not $syncs.ContainsKey($key)) {
          $watch = [System.Diagnostics.Stopwatch]::StartNew()
          $syncs[$key] = Sync-ExmodTestHost $item.RemoteHost $item
          if ($syncs[$key].Ok) { Write-Host ("remote: {0}/{1} synced to {2} in {3:0.0} s" -f $item.Version, $item.Project, $item.RemoteHost.Name, $watch.Elapsed.TotalSeconds) }
          else { Write-Host "remote: $($syncs[$key].Error)" }
        }
        $item | Add-Member -NotePropertyName Sync -NotePropertyValue $syncs[$key] -Force
      }
      Write-Host "Running tests in parallel..."
      # A -Parallel runspace sees none of this script's functions; the parser goes in as its text.
      $failuresFn = ${function:Get-ExmodTestFailures}.ToString()
      $holderFn = ${function:Get-FlockAncestorHolder}.ToString()
      $lockFn = ${function:Lock-ExmodMemory}.ToString()
      $holdFile = Get-ExmodHoldFile
      $unlockFn = ${function:Unlock-ExmodMemory}.ToString()
      $startSamplerFn = ${function:Start-ExmodMemorySampler}.ToString()
      $stopSamplerFn = ${function:Stop-ExmodMemorySampler}.ToString()
      $recordFn = ${function:Add-ExmodMemoryPeakRecord}.ToString()
      $runRecordFn = ${function:Add-ExmodTestRunRecord}.ToString()
      $runLogPathFn = ${function:Get-ExmodRunLogPath}.ToString()
      $trxFn = ${function:Read-ExmodTrxTests}.ToString()
      $classSecondsFn = ${function:Get-ExmodClassSeconds}.ToString()
      $timesFn = ${function:Write-ExmodTestTimes}.ToString()
      $timesRootFn = ${function:Get-ExmodTestTimesRoot}.ToString()
      $stopHostsFn = ${function:Stop-ExmodTestHosts}.ToString()
      $remoteFns = @('ConvertTo-ExmodBashWord', 'Get-ExmodSsh', 'Get-ExmodSshOptions', 'Get-ExmodRemoteCommand', 'Get-ExmodRsyncArgs',
        'Invoke-ExmodRemote', 'Get-ExmodRemoteShardScript', 'Receive-ExmodRemoteResults') | ForEach-Object { @{ Name = $_; Text = (Get-Item "function:$_").ScriptBlock.ToString() } }
      $remoteBeatS = $ExmodRemoteBeatS
      $remoteSilenceS = $ExmodRemoteSilenceS
      $stopOn = $stopOnRed
      $needles = @($units | Where-Object { $_.Part } | ForEach-Object { if ($_.RemoteHost) { $_.Needle } else { "$($_.Blame)" } })
      $runId = Get-ExmodRunId
      $runRoot = $RepoRoot
      $runTree = Get-ExmodRunTree $RepoRoot
      $started = [System.Collections.Concurrent.ConcurrentDictionary[string, bool]]::new()
      foreach ($wave in $waves) {
        $units | Where-Object { (Get-ExmodTestWave $_.Version) -eq $wave } | ForEach-Object -ThrottleLimit $throttle -Parallel {
          $dotnet = $using:dotnet
          $filter = $using:filter
          $parkedFilter = $using:parkedFilter
          ${function:Get-ExmodTestFailures} = $using:failuresFn
          ${function:Get-FlockAncestorHolder} = $using:holderFn
          ${function:Lock-ExmodMemory} = $using:lockFn
          ${function:Unlock-ExmodMemory} = $using:unlockFn
          ${function:Start-ExmodMemorySampler} = $using:startSamplerFn
          ${function:Stop-ExmodMemorySampler} = $using:stopSamplerFn
          ${function:Add-ExmodMemoryPeakRecord} = $using:recordFn
          ${function:Add-ExmodTestRunRecord} = $using:runRecordFn
          ${function:Get-ExmodRunLogPath} = $using:runLogPathFn
          ${function:Read-ExmodTrxTests} = $using:trxFn
          ${function:Get-ExmodClassSeconds} = $using:classSecondsFn
          ${function:Write-ExmodTestTimes} = $using:timesFn
          ${function:Get-ExmodTestTimesRoot} = $using:timesRootFn
          ${function:Stop-ExmodTestHosts} = $using:stopHostsFn
          foreach ($fn in $using:remoteFns) { Set-Item -Path "function:$($fn.Name)" -Value ([scriptblock]::Create($fn.Text)) }
          $stopOn = $using:stopOn
          $needles = $using:needles
          $stop = $using:stop
          $runId = $using:runId
          $runRoot = $using:runRoot
          $runTree = $using:runTree
          $started = $using:started
          $item = $_
          $remote = $item.RemoteHost
          $wave = $using:wave
          $gateKey = { param($seq) "$wave/$seq" }
          if (-not $item.BuildOk) {
            $started[(& $gateKey $item.Seq)] = $true
            return [pscustomobject]@{ Name = "$($item.Version)/$($item.Project)"; Ok = $false; Line = $item.BuildLine; Total = $null; Part = $item.Part }
          }
          $trxName = "run-$($item.Version)-$($item.Project)$(if ($item.Part) { "-$($item.Part)" }).trx"
          $trxPath = Join-Path $item.Blame $trxName
          $testArgs = @('test', $item.Proj, '-f', $item.Tfm, '--no-build', '--nologo', '--blame', '--results-directory', $item.Blame,
            '--logger', "trx;LogFileName=$trxName")
          $runFilter = if ($item.PartFilter) { $item.PartFilter } else { $filter }
          if ($parkedFilter) { $runFilter = if ($runFilter) { "($runFilter)&$parkedFilter" } else { $parkedFilter } }
          if ($runFilter) { $testArgs += @('--filter', $runFilter) }
          if ($item.Legacy) { $testArgs += '-p:Legacy=true' }
          # Units ask for their share in the order of $units: this one waits until the unit before it has taken its
          # share or is waiting for it.
          if ($item.Seq -gt 0) {
            $before = & $gateKey ($item.Seq - 1)
            while (-not $started.ContainsKey($before)) { Start-Sleep -Milliseconds 50 }
          }
          $mine = & $gateKey $item.Seq
          $label = "$($item.Version)/$($item.Project)$(if ($item.Part) { "/$($item.Part)" })"
          $recordPart = if ($item.Shard) { '' } else { $item.Part }
          $recordShard = if ($item.Shard) { $item.Part } else { '' }
          $partUnit = $stopOn -and $item.Part
          $abort = { $partUnit -and $stop.ContainsKey('red') }
          $abandon = {
            $started[$mine] = $true
            [void](Add-ExmodTestRunRecord $runId $runRoot $runTree $label $recordPart ([bool]$filter) $runFilter 0 0 @() '' $recordShard -Stopped)
            [pscustomobject]@{
              Name = "$($item.Version)/$($item.Project)"; Ok = $false; Line = 'stopped'; Failures = @(); Total = $null
              Log = $item.Log; Part = $item.Part; Shard = [bool]$item.Shard
            }
          }
          if (& $abort) { return (& $abandon) }
          if ($remote -and -not $item.Sync.Ok) {
            $started[$mine] = $true
            [void](Add-ExmodTestRunRecord $runId $runRoot $runTree $label $recordPart ([bool]$filter) $runFilter 0 0 @() '' $recordShard -Stopped)
            return [pscustomobject]@{
              Name = "$($item.Version)/$($item.Project)"; Ok = $false; Line = $item.Sync.Error; Failures = @(); Total = $null
              Log = $item.Log; Part = $item.Part; Shard = $true
            }
          }
          $limitGb = $item.Share.LimitGb
          $shareGb = $item.Share.ShareGb
          $shareSource = $item.Share.ShareSource
          $retryGb = $item.Share.RetryLimitGb
          while ($true) {
            $attemptArgs = $testArgs
            if ($null -ne $limitGb) { $attemptArgs += @('-e', ('DOTNET_GCHeapHardLimit=0x{0:X}' -f ([int64]$limitGb * 1GB))) }
            $reservation = $null
            $sampler = $null
            $hostWatch = $null
            $hostOut = $null
            $hostExit = $null
            $gaveUp = $false
            $killed = $false
            $remoteError = $null
            try {
              if ($remote) {
                $started[$mine] = $true
                $hostWatch = [System.Diagnostics.Stopwatch]::StartNew()
                $resultsName = Split-Path $item.Blame -Leaf
                $script = Get-ExmodRemoteShardScript $remote $item.Sync $resultsName $runFilter $trxName $limitGb $using:remoteSilenceS
                $ran = Invoke-ExmodRemote $remote $script $item.Needle $using:remoteBeatS
                $out = @($ran.Lines | Where-Object { "$_" -notmatch '^\s*Results File: .*run-.*\.trx\s*$' })
                $ranExit = $ran.Exit
                $remoteError = Receive-ExmodRemoteResults $remote $item.Sync $resultsName $item.Blame
              }
              else {
                $reservation = Lock-ExmodMemory -Gb $shareGb -Label $label -Filtered:([bool]$filter) -Source $shareSource -HoldFile $using:holdFile -OnWait { $started[$mine] = $true } -Abort $abort
                $started[$mine] = $true
                $sampler = Start-ExmodMemorySampler $item.Blame $reservation.Record
                $hostWatch = [System.Diagnostics.Stopwatch]::StartNew()
                $out = & $dotnet @attemptArgs 2>&1
                $out = @($out | Where-Object { "$_" -notmatch '^\s*Results File: .*run-.*\.trx\s*$' })
                $ranExit = $LASTEXITCODE
              }
              $hostWatch.Stop()
              $hostOut = $out
              $hostExit = $ranExit
              if ($partUnit -and $ranExit -ne 0) {
                $retrying = $null -ne $retryGb -and ($out | Select-String -Pattern 'OutOfMemoryException' -Quiet)
                if ($stop.ContainsKey('red')) { $killed = $true }
                elseif (-not $retrying -and $stop.TryAdd('red', $label)) { Stop-ExmodTestHosts $needles }
              }
            }
            catch [System.OperationCanceledException] { $gaveUp = $true }
            finally {
              $started[$mine] = $true
              $peakGb = Stop-ExmodMemorySampler $sampler
              Unlock-ExmodMemory $reservation -PeakGb $peakGb
              if ($reservation -and -not $killed) { Add-ExmodMemoryPeakRecord $label ([bool]$filter) $runFilter $reservation $limitGb $peakGb $ranExit }
              if ($null -ne $hostExit) {
                [void](Add-ExmodTestRunRecord $runId $runRoot $runTree $label $recordPart ([bool]$filter) $runFilter $hostExit $hostWatch.Elapsed.TotalSeconds $hostOut $trxPath $recordShard -Stopped:$killed)
              }
            }
            if ($gaveUp) { return (& $abandon) }
            if ($null -ne $retryGb -and $ranExit -ne 0 -and ($out | Select-String -Pattern 'OutOfMemoryException' -Quiet)) {
              Write-Host "memory: $label ran out of memory under $limitGb GiB, retrying once under $retryGb GiB"
              $limitGb = $retryGb
              $shareGb = $item.Share.RetryShareGb
              $shareSource = "rerun under $limitGb GiB after out of memory"
              $retryGb = $null
              continue
            }
            break
          }
          $LASTEXITCODE = $ranExit
          $out | Set-Content -LiteralPath $item.Log
          if ($killed) {
            return [pscustomobject]@{
              Name = "$($item.Version)/$($item.Project)"; Ok = $false; Line = 'stopped'; Failures = @(); Total = $null
              Log = $item.Log; Part = $item.Part; Shard = [bool]$item.Shard
            }
          }
          $ok = ($LASTEXITCODE -eq 0)
          $line = ($out | Select-String -Pattern 'Passed!|Failed!|Skipped!|error' | Select-Object -Last 1)

          # The exit code is not enough. An assembly that fails to load during discovery exits 0 with no
          # summary line, so the run would read as a blank PASS while every test in the suite had vanished.
          # Xunit names the cause on a "Skipping:" line and dotnet adds "No test is available in ...".
          $total = ($out | Select-String -Pattern 'Total:\s*(\d+)' -AllMatches |
            ForEach-Object { $_.Matches } | Select-Object -Last 1)
          if (-not $total) {
            $skipped = ($out | Select-String -Pattern 'Skipping:' | Select-Object -Last 1)
            $unavailable = ($out | Select-String -Pattern 'No test is available in' | Select-Object -Last 1)
            $noMatch = ($out | Select-String -Pattern 'No test matches the given testcase filter' | Select-Object -Last 1)
            # Under a filter, a suite holding nothing that matches is the ordinary case - the filter names a
            # class that lives in one project of three - and reports zero. Only dotnet's no-match line shows it:
            # a skipped or unavailable assembly fails with its reason.
            if ($filter -and $ok -and $noMatch -and -not $skipped -and -not $unavailable -and -not $item.Shard) {
              $line = 'no test matched the filter'
            }
            elseif ($item.AllParked -and $ok -and $noMatch -and -not $skipped -and -not $unavailable) {
              $line = 'every setup parked'
            }
            elseif ($skipped) {
              $ok = $false
              $line = 'DISCOVERY SKIPPED THE ASSEMBLY - ' + ($skipped.Line -replace '^.*?Skipping:\s*', '')
            }
            else {
              $ok = $false
              $line = 'NO TEST SUMMARY - the assembly discovered no tests (a type-load failure during ' +
              'discovery does this and still exits 0).'
            }
          }
          elseif (-not $filter -and [int]$total.Groups[1].Value -eq 0) {
            $ok = $false
            $line = 'zero tests discovered'
          }

          if (-not $ok -and $null -ne $item.Share.FilterLimitGb -and $env:EXMOD_HEAVY -ne '1' -and ($out | Select-String -Pattern 'OutOfMemoryException' -Quiet)) {
            $line = "$(($line | Out-String).Trim()) (ran under the $limitGb GiB filter limit; EXMOD_HEAVY=1 runs it under $($item.Share.HeavyGb) GiB)"
          }

          if ($remote) {
            if ($ranExit -eq 255) {
              $ok = $false
              $line = "lost ssh to $($remote.Name) ($($remote.Target)), exit 255: $(@($out | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) | Select-Object -Last 1)"
            }
            elseif ($ranExit -eq 124) {
              $ok = $false
              $line = "timed out on $($remote.Name) after $($remote.TimeoutS) s"
            }
            elseif ($remoteError) {
              $ok = $false
              $line = $remoteError
            }
            else { $line = "$(($line | Out-String).Trim()) (on $($remote.Name))" }
          }

          $failures = @(Get-ExmodTestFailures $out)

          [pscustomobject]@{
            Name = "$($item.Version)/$($item.Project)"; Ok = $ok; Line = $line; Failures = $failures
            Total = if ($total) { [int]$total.Groups[1].Value } else { $null }; Log = $item.Log; Part = $item.Part; Shard = [bool]$item.Shard
          }
        }
      }

  })
  $results = @(Merge-ExmodPartitionResults $results)

  Write-Host ""
  Write-Host "===== Results ====="
  foreach ($r in $results | Sort-Object Name) {
    $tag = if ($r.Ok) { 'PASS' } else { 'FAIL' }
    $where = if (-not $r.Ok -and $r.Log) { " (log: $($r.Log))" } else { '' }
    $line = if ($r.Parts) { "$($r.Total) tests in $($r.Line)" } else { ($r.Line -replace '\s+', ' ').Trim() }
    Write-Host ("{0}  {1,-40} {2}{3}" -f $tag, $r.Name, $line, $where)
    foreach ($p in $r.Parts) {
      Write-Host ("      {0,-10} {1}" -f $p.Part, ($p.Line -replace '\s+', ' ').Trim())
    }
    foreach ($f in $r.Failures) {
      Write-Host ("         {0}: {1}" -f $f.Name, $f.Message)
    }
  }

  $slowest = @(Get-ExmodSlowestClasses (Join-Path (Get-ExmodTestTimesRoot) (Get-ExmodRunId)) @($units | ForEach-Object { "$($_.Version)-$($_.Project)" } | Select-Object -Unique))
  if ($slowest) {
    Write-Host ""
    Write-Host "Slowest classes:"
    foreach ($l in $slowest) { Write-Host "  $l" }
  }

  if ($parked.Ids) {
    Write-Host "Parked: $(@($parked.Ids).Count) setup(s) of $($parked.Features) feature(s) not run ($($parked.Path))"
  }

  if ($stop.ContainsKey('red')) {
    $stoppedParts = @($results | ForEach-Object { $_.Parts } | Where-Object { $_.Line -eq 'stopped' })
    Write-Host "Stopped on red: $($stop['red']) failed first; $($stoppedParts.Count) part(s) stopped or not started."
  }

  if ($filter -or $partsArg) {
    Write-Host "Census not read or written: $(if ($filter) { '-Filter' } else { '-Parts' }) counts a subset."
    Assert-ExmodTestRun $results @() $census
  }
  else {
    $drops = Compare-ExmodCensus $results $census $acceptDrop
    Assert-ExmodTestRun $results $drops $census
    Write-ExmodCensus $results $census
  }
  Write-Host "All $($results.Count) test run(s) passed."
}


# Whether the limits on a lane's test runs hold: $RepoRoot is under sessions/.worktrees, EXMOD_HEAVY is not 1 and
# EXMOD_RUN_TRIGGER does not start with `landing:`.
function Test-ExmodLaneLimits {
  if ($env:EXMOD_HEAVY -eq '1' -or "$env:EXMOD_RUN_TRIGGER".StartsWith('landing:')) { return $false }
  $segments = @(($RepoRoot -replace '\\', '/') -split '/')
  for ($i = 0; $i -lt $segments.Count - 1; $i++) {
    if ($segments[$i] -ceq 'sessions' -and $segments[$i + 1] -ceq '.worktrees') { return $true }
  }
  return $false
}

# The reason `exmod test` refuses $Argv, or $null: in a lane worktree (a $RepoRoot under sessions/.worktrees) with
# EXMOD_HEAVY not 1 and EXMOD_RUN_TRIGGER not starting with `landing:`, a run with neither -Filter nor -Affected,
# a -Filter with a `|`, `&` or parenthesis separated term that is only the IronIndustryExpanded namespace
# (`<property>~` or `=`, optionally `.Tests`), or a -Filter naming a Get-ExmodHeavyClasses class as a whole word.
function Get-ExmodLaneTestRefusal([string[]]$Argv) {
  if (-not (Test-ExmodLaneLimits)) { return $null }
  $filter = Get-Opt $Argv '-Filter' ''
  if (-not $filter) {
    if (Get-Flag $Argv '-Affected') { return $null }
    return 'it has no -Filter, and a lane never runs a test project unfiltered; the full suite runs at landing. Name the tests the lane changed with -Filter, or use -Affected'
  }
  foreach ($class in Get-ExmodHeavyClasses) {
    if ($filter -cmatch ('(?<!\w)' + [regex]::Escape($class) + '(?!\w)')) {
      return "its -Filter names $class, a heavy class. Heavy classes run once at the lane's end, or in the loop when the lane's task changes that class or what it guards, with EXMOD_HEAVY=1"
    }
  }
  foreach ($term in ($filter -split '[|&()]')) {
    if ($term -cmatch '^\s*\w+\s*[~=]\s*IronIndustryExpanded(\.Tests)?\s*$') {
      return "its -Filter is only a namespace, which selects the whole suite. Name the classes or tests the lane changed; a run of the namespace is the landing's, or the lane's end with EXMOD_HEAVY=1"
    }
  }
  return $null
}

Add-ExmodCommand -Group source -Name test -Summary 'run the test suites, one lane per game version' -Action {
  param([string[]]$Argv)
  if ($Argv.Count -gt 0 -and $Argv[0] -eq 'live') {
    Invoke-LiveTest @($Argv | Select-Object -Skip 1)
    return
  }
  $refusal = Get-ExmodLaneTestRefusal $Argv
  if ($refusal) {
    Write-Host "exmod test refused in a lane worktree: $refusal." -ForegroundColor Red
    exit 2
  }
  Invoke-Test $Argv
} -Detail @'
exmod test live [<name>...] [-All] [-DryRun] [scenario options]
exmod test [latest|all|1.22|1.21|1.20] [-Filter <expr>] [-Parts <names>|red] [-Affected [-Base <ref>] [-ExlibBase <ref>] [-List]] [-StopOnRed] [-Shards <n>] [-Throttle <n>] [-Coverage] [-AcceptDrop] [-NoBuild]

Builds every test project for the requested series (unless -NoBuild), then runs the suites in parallel - one lane per
(series, project). Missing runtimes and game binaries are provisioned on demand, so a fresh clone
needs nothing installed first. A series' test projects build in one parallel MSBuild call, so the
mod projects they share build once.

  live        `exmod scenario` over the tests/live files that carry a `live` key; -All runs every file, a name
              runs that file whatever its key, and -DryRun lists the files by tag and starts nothing
  latest      1.22 only (the default)
  all         every supported series
  -Filter     handed to dotnet test --filter, so it takes that grammar: FullyQualifiedName~Boiler,
              Name=X|Name=Y, or a bare class name (an unqualified term is a substring match)
  -Parts      run only the named partitions (comma-separated) of the assemblies the manifest partitions, or `red`: the
              parts that exited non-zero or were stopped in the last run at this repository root that has partition
              records in $EXMOD_RUN_LOG. An unknown name errors naming the valid ones, `red` with none exits 2, and
              -Parts with -Filter errors. Like -Filter it neither reads nor writes the census
  -Affected   run only the test classes the change can fail, as one -Filter run (it neither reads nor writes the census):
              from `git diff --name-only <base>...HEAD` (-Base, default dev) every class with tests in a changed test
              .cs file; every class whose file names, as a whole word, a type declared in another changed .cs file; the
              classes of the manifest's `affectedAlways`, which a repo lists for its guards that read the whole tree;
              and, for a changed .json file or one under an `assets` folder, the classes whose file names its base name
              (three characters or more); a type of the manifest's `affectedMembers` selects by the members whose lines
              changed (`Type`, or `...Values` for a `...Config` type, and the member both named in the test file); the manifest's `affectedSetups` ({ class, files,
              recordings }) make a changed setup file or recording select only its setup's rows of that class, heavy or not;
              and a repo that `depends` on exlib reads the exlib checkout ($ExlibRoot) the same way, its `src/` .cs
              files diffed from the merge-base of its HEAD with `int`, -ExlibBase <ref> names another; a checkout on
              `int`, `dev` or `main`, or detached, reads no exlib changes without -ExlibBase. The plan prints the
              checkout and base it read.
              A class listed in $EXMOD_HEAVY_TESTS (default heavy-tests.txt at the repository root)
              enters only through the first two. Prints each class with why it is in; -List stops there and runs nothing.
              Without -Affected, -List prints each partition of each test assembly: its name, heap and term count.
              Combined with -Filter, -Parts or -Coverage it errors
  -StopOnRed  on the first partition host that exits non-zero, stop the hosts still running and start no more, each
              recorded as stopped; on by default when EXMOD_RUN_TRIGGER starts with `landing:`, and
              EXMOD_STOP_ON_RED=0 turns it off. Only partition and shard hosts stop or trigger it
  -Shards     split each assembly of a -Filter or -Affected run into at most <n> test hosts running at once (below);
              the default is 4 with EXMOD_HEAVY=1, else 1, and 1 runs the assembly as one host. Above 1 without
              -Filter or -Affected it errors
  -Throttle   lanes to run at once; the default is all of them
  -Coverage   instead of the lanes, collect cobertura over the solution and ratchet it against
              the manifest's coverageFloors file, else tests/ or infra/test/coverage-floors.json;
              no floors file, no gate - the same gate CI runs. The side gate follows: every
              client-guarded block needs a covered line or an entry in side-gate-allowlist.json
              beside the floors file
  -AcceptDrop record a test count below the census instead of failing on it
  -NoBuild    skip the build and run the lanes against what is already built; a lane whose
              Debug test assembly for its framework is missing fails with 'Not built'.
              Ignored by -Coverage

Setups listed in work/master/parked.txt of the workspace ($EXMOD_PARKED names another file; /dev/null parks nothing)
are not run: every unit's filter gains a `DisplayName!~row: <id>` term per setup, the run ends with a `Parked: <n>
setup(s) of <m> feature(s) not run` line, and the census is kept per parked set. A line is
`<feature> <section>: <setup> <setup> ...`; `#` starts a comment. A setup may be `<setup>@<a>,<b>,...` to park only
its tick-order row of that name.

In a lane worktree (this repository's root under a sessions/.worktrees folder) the command refuses, before any build,
provisioning or lock, and exits 2 when: it has neither -Filter nor -Affected (-Coverage and -Parts count as unfiltered);
a -Filter term (terms split at `|`, `&` and parentheses) is only the IronIndustryExpanded namespace, as
`FullyQualifiedName~IronIndustryExpanded` or `=IronIndustryExpanded.Tests`; or the -Filter names, as a whole word, a class
of $EXMOD_HEAVY_TESTS (default heavy-tests.txt at the repository root). A -Filter that
reaches such a class by a shorter term runs without it. EXMOD_HEAVY=1 lifts all of this, and a run whose EXMOD_RUN_TRIGGER starts with `landing:` is never
refused. `exmod check` is not refused.

With EXMOD_BUILD_LOCK set to a file, the build and provisioning part of the run holds that file's flock
(waiting up to EXMOD_BUILD_LOCK_WAIT seconds, default 3000) and the lanes run with it free; -Coverage holds
the whole step. The lanes run under this checkout's .exmod/test-phase.lock, so two runs here take turns,
and print `test phase:` lines with their clock time. Do not also wrap the command in `flock` on that file.

With EXLIB_WRITE_GOLDENS set, the current series' lanes run first and the older series' after them:
an older series' golden write compares against the shared goldens the current series' write rewrites.

A test assembly the manifest lists under `partitions` runs, without -Filter, as one process per partition
(see Get-ExmodPartitions): each partition but the last is a `|`-joined filter or `paths`, folders of the test project
resolved on every run into one `FullyQualifiedName~.<Class>.` term per class declared there (a class an earlier part
claims or names, or that is a namespace segment, is left to the complement); the last runs everything they leave out. The counts, failures and logs are summed, so the census, zero and drop rules see one
assembly. A partition of setup rows that are all parked runs nothing and passes as `every setup parked`. A -Filter
run is not partitioned.

A -Filter or -Affected run with -Shards above 1 (by default under EXMOD_HEAVY=1) lists the test methods its filter
selects in each assembly (`dotnet vstest --ListFullyQualifiedTests`, the parked rows left out; a theory's rows are one
method) and splits them into shards, each its own test host with its own Harmony patches, all asking for their
memory share at once. The count is cut to the shares of the run's share the memory budget holds. A class is one unit
unless its recorded seconds pass the total over the count, when each of its methods is; a method weighs its seconds in
the newest run directory under ~/.cache/exmod/test-times that holds it, filtered runs included and a theory's rows
summed, a method with none the mean of the others, and with nothing recorded every method weighs 1. Units go heaviest
first to the lightest shard. A shard runs under `(<filter>)&(FullyQualifiedName=<method>|...)`, its label, log and
per-test file named `shard<k>`, and its run-log record carries `shard` with `part` null. Its counts, failures, logs and
per-test seconds merge into the assembly's one result (`<n> tests in <k> shards`) and the slowest classes; a shard
that fails, ends with no summary or matches none of its tests fails the run. One host runs, with a `shards:` line
saying why, when the filter selects fewer than two methods, the listing fails or a shard's filter would pass 100000
characters.

Shards may run on other machines. The lines of $EXMOD_TEST_HOSTS (`;` between lines, `none` for no host), else of
~/.config/exmod/hosts, are `<name> <ssh target> <memory GiB> <threads> [wsl=<distro>] [dotnet=<path>] [timeout=<minutes>]`
(`#` starts a comment): the memory is what the host's test hosts may take in all, the threads the most it runs at once,
wsl= names the WSL distribution every command runs in when the ssh server is Windows (else the login shell needs bash,
rsync, setsid and timeout), dotnet= the host's dotnet (default ~/.dotnet/dotnet) and timeout= the most minutes one test
host there runs (default 120). Each shard goes to the place, this machine or a host, whose slots are the smallest fraction
in use with it, ties to this machine and then the earlier host; a host's slots are its memory over the share, at most its
threads, and they add to the count the run is cut to. Before the shards start each host used is sent, by content through
rsync under ~/.cache/exmod/remote there, the checkout, the built test output, the exlib source, the docs folder, the
workbench folder and the series' dedicated-server install (never a client); the shard then runs there as `dotnet vstest`
under the same filter with the install in the series' variable, and its results are copied back and read as a local
shard's, its result line ending `(on <name>)`. A shard reads the assets of the server install, not of this machine's
game. The host's test process stops when the ssh ends, is silent for 90 s or passes its timeout, and `-StopOnRed` stops
it. A host that is off, a link lost, a timeout or results that do not come back fail that shard by name; the other
shards run. $EXMOD_SSH names the ssh program.

Every test host takes a share of the machine's memory budget (MemTotal less 10 GiB, $EXMOD_MEMORY_GB sets it) before it
starts, waiting when the budget is held, and gives it back when it ends; the units ask longest first, by the median seconds
of each label's last 5 green unfiltered runs in all of EXMOD_MEMORY_LOG, then those with none, largest share first, manifest
order breaking ties.
The manifest's `testMemory` is { "<assembly>": { "heapGb": n, "filterHeapGb": m, "filterStartGb": k, "filterTestsPerGb": t } } (whole numbers, at least 1;
filterHeapGb, filterStartGb and filterTestsPerGb optional, t default 100): the host runs under a GC heap limit of heapGb (DOTNET_GCHeapHardLimit, passed as `dotnet test -e`) and its
share is heapGb + 1 GiB. A partition may carry its own `heapGb`. A -Filter run of an assembly with filterHeapGb runs under
that limit; when it fails with an OutOfMemoryException its result line says so. With EXMOD_HEAVY=1 it starts under the
same limit and, when its output shows an OutOfMemoryException, reruns once under the heapGb of the parts its filter can
reach (the assembly's when that cannot be shown) when that is above the starting limit.
With filterStartGb too, a -Filter run starts under a limit of at least filterStartGb (share the limit + 1 GiB) and, when its output
shows an OutOfMemoryException, reruns once under filterHeapGb when the limit is below it. The limit is ceil(peak) + 1 of the largest peak
recorded for the same assembly and filter text, rows that reached their own limit less 0.5 GiB left out, at most filterHeapGb; with no peak,
filterStartGb plus ceil(tests the filter matches / filterTestsPerGb) for a filter of FullyQualifiedName~, FullyQualifiedName= and DisplayName~
terms or bare class names (a trait term such as exmod=codes counts nothing), counted in the newest test names kept under ~/.cache/exmod/test-times; any other filter starts at filterStartGb. While a host runs, its process tree's resident memory is
sampled every EXMOD_MEMORY_SAMPLE_MS (3000) ms on Linux; the `released` line ends with `, peak <p> GiB`, and one JSON
line per run (label, filtered, filter, shareGb, limitGb, peakGb, seconds, exit, time) is appended to $EXMOD_MEMORY_LOG
(~/.cache/exmod/memory-peaks.jsonl).
A -Filter run under the assembly's whole heap takes a share of the largest peak recorded in that log for the same assembly and filter text, rounded up, plus 1 GiB;
without one, of its starting heap limit plus 1 GiB (an assembly with no entry: 2 GiB). The took line ends `(share: <source>)`.
After each host ends one JSON line is appended to $EXMOD_RUN_LOG (~/.cache/exmod/test-runs.jsonl): run ($EXMOD_RUN_ID, else
one id per exmod process), trigger ($EXMOD_RUN_TRIGGER, else direct), root, commit, dirty, label, part, filter, filtered,
exit, seconds, time, tests, passed, failed, skipped, failures (at most 50, then truncated: true) and classes (seconds of the
40 largest test classes, from a trx file the host writes beside its blame results and exmod deletes) and times (the run's
directory under $EXMOD_TIMES_DIR, default ~/.cache/exmod/test-times, holding one tab-separated file per host,
<label with / as ->.tsv, a line per test: outcome, seconds, class, display name; and run.json with root, commit, branch,
trigger, time and filtered; the newest 60 filtered and the newest 60 unfiltered run directories stay). A run that wrote
per-test seconds ends its results with `Slowest classes:`, the 25 classes with the most seconds summed across parts,
each line `<seconds> <class> <parts>`. A -Coverage run writes no record. A failure to write or read it changes nothing
else about the run.
Where there is a process table (EXMOD_PROC_DIR, /proc; none on Windows) a share is granted on real use and no waiter holds
a lock while it waits: each second takes one decision. The charge is the p95 of the label's last 50 peaks in
EXMOD_MEMORY_LOG plus 1 GiB once 5 are recorded for the label and share, at most the budget (it may exceed the share), else
the share. A run not granted at its first decision leaves a waiting file until it is granted or gives up, and runs that ask
later count it as ahead of them. A run is granted when no test host is running and nobody is ahead, or when MemAvailable
less EXMOD_MEMORY_FLOOR_GB (10) holds the charges of every waiter ahead plus its own and the running hosts' charges plus
those fit its budget. The wait line lists the waiters ahead; EXMOD_MEMORY_PRIORITY is accepted and changes nothing. The
took line ends `(real use: <h> GiB available)`. Without a process table the booking files in EXMOD_MEMORY_DIR decide, a
waiter holding the turn and its files.
A run asking for a share also waits while work/master/hold-tests exists in the workspace and the pid on its first line
lives, with no timeout of its own, holding no place among the waiters; `hold: waiting on <file>, pid <n>` is printed once
a minute (EXMOD_HOLD_REPORT_S, seconds). A run whose EXMOD_HOLD_PID equals that line passes. The file of a dead pid, and
one naming no pid that is older than 4 hours, is ignored with a line saying so.
An assembly with no entry takes 4 GiB and runs under no limit. -Coverage takes the whole budget and runs alone. The
share lines are `memory: <label> took <k> GiB of <B> ...` and `... released ...`.

Each run's full output is kept in .exmod/test-logs/<series>-<assembly>.log (<series>-<assembly>-<partition>.log
for a partition), overwritten by the next run,
and a failed run or one below the census prints that log's path. dotnet test runs with --blame, its
results in .exmod/test-results/<series>-<assembly>/, so an aborted test host names the tests it was
running.

The census, .exmod/census/<branch>.json, holds each assembly's last green test count per series.
An unfiltered run fails on an assembly that discovers no tests and on a count below the census, and
writes the census when every assembly passed; a -Filter run neither reads nor writes it.
'@

# Prints the newest run at $RepoRoot in the run log (or the newest of the commit starting with the first positional
# argument), its parts and its failing test names. Exit 0 when every record is green, 1 when any exited non-zero or was
# stopped, 2 when no such run exists.
function Invoke-Results([string[]]$Argv) {
  $positional = @(Get-Positional $Argv @() @())
  $which = if ($positional.Count -gt 0) { $positional[0] } else { 'last' }
  $rows = @(Read-ExmodRunLog | Where-Object { $_.root -eq $RepoRoot -and ($which -eq 'last' -or "$($_.commit)".StartsWith($which)) })
  if (-not $rows) {
    Write-Host "No run at $RepoRoot$(if ($which -ne 'last') { " for commit $which" }) in $(Get-ExmodRunLogPath)."
    exit 2
  }
  $run = $rows[-1].run
  $rows = @(Select-ExmodLastPerLabel @($rows | Where-Object { $_.run -eq $run }))
  $head = $rows[-1]
  $time = $rows[-1].time
  if ($time -is [datetime]) { $time = $time.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture) }
  Write-Host "run $run  trigger $($head.trigger)  commit $($head.commit)  dirty $($head.dirty)  time $time"
  $red = $false
  $failing = @()
  $cut = $false
  foreach ($r in $rows) {
    $stopped = $r.stopped -eq $true
    if ($stopped -or $r.exit -ne 0) { $red = $true }
    $part = if ($r.part) { $r.part } else { '-' }
    $exitText = if ($null -eq $r.exit) { '-' } else { "$($r.exit)" }
    Write-Host ("{0}  part {1}  exit {2}  tests {3}  failed {4}  {5} s{6}" -f $r.label, $part, $exitText, $r.tests, $r.failed, $r.seconds, $(if ($stopped) { '  stopped' } else { '' }))
    $failing += @($r.failures)
    if ($r.truncated -eq $true) { $cut = $true }
  }
  if ($failing) {
    Write-Host 'Failing:'
    foreach ($name in $failing) { Write-Host "  $name" }
    if ($cut) { Write-Host '  (the list is truncated at 50 per part)' }
  }
  if ($red) { exit 1 }
}

Add-ExmodCommand -Group source -Name results -Summary 'print the verdict of a recorded test run' -Action {
  param([string[]]$Argv) Invoke-Results $Argv
} -Detail @'
exmod results [<commit prefix>|last]

Reads $EXMOD_RUN_LOG (~/.cache/exmod/test-runs.jsonl) and prints the newest run recorded at this repository root, or the
newest run of the commit whose hash starts with the prefix: run id, trigger, commit, dirty and time, one line per host
(label, part, exit, tests, failed, seconds, and `stopped` for a host that was stopped), then the names of the failing
tests, with a line when a host's list was truncated. Lines of the log that are not records are skipped.
Exit 0 when every host is green, 1 when any exited non-zero or was stopped, 2 when no run matches.
'@

#endregion

#region format

# Formats every C# file under the manifest's mods, samples and tests entries, and under infra/, in
# two passes, and the order is load-bearing. CSharpier wraps lines to the printWidth in
# .csharpierrc but always emits Allman braces and cannot be configured; dotnet format then applies
# .editorconfig, which moves the braces onto the same line.
# Running the pair is idempotent. Running CSharpier alone afterwards would undo the brace style.
#
# `csharpier check` exits 1 on the finished result, so -Check formats and compares against git rather
# than using the tool's own check mode.
# The formatter, installed into .dotnet/tools (Get-ExmodDotnetDir) when the machine has none - the same
# bootstrap scripts/exmod.sh does for pwsh, and for the same reason: a contributor should not have to
# install anything by hand before the format gate will run.
# Pinned so every checkout formats identically; a local install of another version is removed
# from .dotnet/tools and reinstalled at this one.
$CSharpierVersion = '1.3.0'

function Resolve-CSharpier() {
  $toolsDir = Join-Path (Get-ExmodDotnetDir) 'tools'
  $local = Join-Path $toolsDir "csharpier$ExeSuffix"
  if (Test-Path $local) {
    $have = @(& $local --version 2>$null)[0]
    if ($have -eq $CSharpierVersion) { return $local }
    Write-Host "CSharpier $have found, $CSharpierVersion pinned - reinstalling into .dotnet/tools ..."
    dotnet tool uninstall csharpier --tool-path $toolsDir | Out-Null
  } else {
    Write-Host 'CSharpier not found - installing it into .dotnet/tools ...'
  }
  dotnet tool install csharpier --version $CSharpierVersion --tool-path $toolsDir | Out-Null
  if (-not (Test-Path $local)) { throw 'Could not install CSharpier into .dotnet/tools.' }
  return $local
}

# The dotnet format pass over one directory, run at diagnostic verbosity so its report can be read. Without an
# .editorconfig in reach dotnet format exits 0 and formats to its defaults - Allman braces, four-space indent -
# which leaves CSharpier's output standing. So the pass throws when the report names no .editorconfig or no
# formatted-files line, when it loads no file of a directory that holds C# files, and when it changes nothing
# while a lone `{` line stands. A report without an .editorconfig line is retried once. A directory with no
# C# files is skipped.
function Invoke-DotnetFormatWhitespace([string]$Dir) {
  $files = @(Get-ChildItem -LiteralPath $Dir -Recurse -File -Filter '*.cs' |
    Where-Object { $_.FullName -notmatch '[\\/](bin|obj)[\\/]' })
  if ($files.Count -eq 0) { return }
  for ($attempt = 1; $attempt -le 2; $attempt++) {
    $report = @(dotnet format whitespace $Dir --folder --verbosity diagnostic 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) {
      $report | Where-Object { $_ -notmatch '^Formatted code file ' } | ForEach-Object { Write-Host $_ }
      throw "dotnet format exited $LASTEXITCODE on $Dir"
    }
    if ($report -match "is using configuration from '.*\.editorconfig'") { break }
  }
  if (-not ($report -match "is using configuration from '.*\.editorconfig'")) {
    throw "dotnet format read no .editorconfig for $Dir; its formatting would be the defaults."
  }
  $summary = @($report | Where-Object { $_ -match '^Formatted \d+ of \d+ files' })
  if ($summary.Count -eq 0 -or $summary[-1] -match '^Formatted \d+ of 0 files') {
    throw "dotnet format loaded no file under $Dir ($($files.Count) C# files there)."
  }
  Write-Host $summary[-1]
  if ($summary[-1] -match '^Formatted 0 of ') {
    $allman = @($files | Where-Object { Select-String -LiteralPath $_.FullName -Pattern '^\s*\{\s*$' -Quiet })
    if ($allman.Count -gt 0) {
      throw "dotnet format changed nothing under $Dir and $($allman.Count) files still hold Allman braces, first $($allman[0].FullName)."
    }
  }
}

function Invoke-Format([string[]]$Argv) {
  $check = Get-Flag $Argv '-Check'
  $dirs = @(Get-ExmodSourceRoots) + @(@('infra') | Where-Object { Test-Path (Join-Path $RepoRoot $_) })
  Push-Location $RepoRoot
  try {
    if ($check -and (git status --porcelain -- @dirs)) {
      Write-Host "the mod/sample directories or infra/ have uncommitted changes - -Check needs a clean tree." -ForegroundColor Red
      exit 1
    }

    # CSharpier also rewrites .csproj and .props, so it is handed C# files only: a source root can be the repository root.
    $files = @($dirs | ForEach-Object {
      Get-ChildItem -LiteralPath $_ -Recurse -File -Filter '*.cs' |
        Where-Object { $_.FullName -notmatch '[\\/](bin|obj)[\\/]' } |
        ForEach-Object { $_.FullName }
    } | Select-Object -Unique)
    $csharpier = Resolve-CSharpier
    for ($i = 0; $i -lt $files.Count; $i += 200) {
      & $csharpier format @($files[$i..([Math]::Min($i + 199, $files.Count - 1))])
      if ($LASTEXITCODE -ne 0) { throw "csharpier exited $LASTEXITCODE" }
    }

    foreach ($dir in $dirs) { Invoke-DotnetFormatWhitespace ([IO.Path]::Combine($RepoRoot, $dir)) }

    if ($check) {
      if (git status --porcelain -- @dirs) {
        Write-Host "`nThese files are not formatted:" -ForegroundColor Red
        git diff --name-only -- @dirs | ForEach-Object { Write-Host "  $_" }
        Write-Host "`nRun scripts/exmod format and commit the result." -ForegroundColor Yellow
        exit 1
      }
      Write-Host "Formatting is clean." -ForegroundColor Green
    }
  } finally {
    Pop-Location
  }
}


Add-ExmodCommand -Group source -Name format -Summary 'rewrite with CSharpier, then dotnet format' -Action {
  param([string[]]$Argv) Invoke-Format $Argv
} -Detail @'
exmod format [-Check]

Formats every C# file under every mod, sample and tests directory the manifest names, and under
infra/, in two passes, and the order is load-bearing: CSharpier wraps lines but always emits Allman
braces and cannot be configured out of it, then dotnet format applies .editorconfig and puts the
braces back. The pair is idempotent; CSharpier alone afterwards would undo the brace style.

  -Check   format, then fail if git sees a change. It needs a clean tree and refuses on a dirty
           one, where every finding would be an edit of your own.

CSharpier is installed into .dotnet/tools on first use when the machine has none, the same way the
POSIX launcher bootstraps pwsh.
'@

#endregion

#region verify

# Every mod/sample this repo can verify, as folder-name key -> its build-output source directory
# (mods/<mod>/src, or samples/<Sample> directly) - the same directories Get-BuiltModDirs builds
# from. Keyed by folder name, which is also every mod's own modid here.
function Get-ExmodVerifySources {
  $out = [ordered]@{}
  foreach ($target in (Get-ExmodBuildTargets).GetEnumerator()) {
    $out[$target.Key] = Split-Path $target.Value -Parent
  }
  return $out
}

# Runs $Body with an exclusive OS-level lock on $LockPath held for its duration: a second call
# (any process, not just this one) blocks here until the first releases it, rather than racing it.
# ExlibVerify's own build is the one thing this guards - two `exmod verify` runs (two mods, two
# lanes, whatever launched them) building it at the same time hit MSBuild mid-write on the shared
# obj directory of its ExlibAssets dependency (CS0006 metadata file not found), or on a
# self-contained apphost's own libhostpolicy.so.
function Invoke-WithLock([string]$LockPath, [scriptblock]$Body) {
  New-Item -ItemType Directory -Force -Path (Split-Path $LockPath -Parent) | Out-Null
  $stream = $null
  $deadline = (Get-Date).AddMinutes(5)
  while (-not $stream) {
    try {
      $stream = [System.IO.File]::Open($LockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    } catch [System.IO.IOException] {
      if ((Get-Date) -gt $deadline) { throw "Timed out waiting for the build lock at $LockPath (another `exmod verify` still holds it?)." }
      Start-Sleep -Milliseconds 200
    }
  }
  try { & $Body } finally { $stream.Close() }
}

# Runs verify/ExlibVerify - the headless check of shipped assets (patch application, recipe
# codes, handbook lang coverage) - over one or more built mods, with no game running. Each named
# mod is checked in its own run, with every OTHER named mod's built folder passed as --mods, so a
# cross-mod patch (e.g. iiex patching into exlib's or the game's own assets) still resolves
# against its real target the way it would when both are loaded together.
function Invoke-Verify([string[]]$Argv) {
  $modsCsv = Get-Opt $Argv '-Mod' $null
  $version = Get-Opt $Argv '-Version' $CurrentGameVersion
  $configuration = Get-Opt $Argv '-Configuration' 'Debug'
  $strict = Get-Flag $Argv '-Strict'
  $json = Get-Flag $Argv '-Json'
  if (-not $GameTfms.Contains($version)) {
    throw "Unknown version '$version'. Use one of: $($GameTfms.Keys -join ', ')."
  }

  $sources = Get-ExmodVerifySources
  $names = if ($modsCsv) {
    @($modsCsv -split ',' | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ })
  } else {
    @($sources.Keys)
  }
  foreach ($n in $names) {
    if (-not $sources.Contains($n)) { throw "Unknown mod '$n'. Known: $($sources.Keys -join ', ')." }
  }

  # Get-BuiltModDirs already builds anything missing when it is asked for every mod; a named
  # subset gets the same on-demand build here, one at a time, so `exmod verify -Mod exlib` on a
  # fresh clone works without building iiex/siex first.
  $built = [ordered]@{}
  foreach ($n in $names) {
    $srcDir = $sources[$n]
    $dir = Join-Path $srcDir "bin/$configuration/Mods/mod"
    if (-not (Test-Path (Join-Path $dir 'modinfo.json'))) {
      $csproj = Get-ChildItem $srcDir -Filter '*.csproj' -File | Select-Object -First 1
      if (-not $csproj) { throw "No .csproj under $srcDir to build." }
      Write-Host "Building $n (not yet built) ..."
      dotnet build $csproj.FullName -c $configuration -clp:ErrorsOnly
      if ($LASTEXITCODE -ne 0) { throw "Build of $csproj failed." }
    }
    $built[$n] = $dir
  }

  $game = Resolve-GameInstall $version 'server'
  $exlibVerifyProj = Join-Path $ToolsRoot 'verify/ExlibVerify/ExlibVerify.csproj'

  # Built once, up front, under the lock: every per-mod run below shares this same build (and its
  # ExlibAssets dependency) and passes --no-build, rather than each one triggering `dotnet run`'s
  # own implicit build of it.
  Invoke-WithLock (Join-Path $ToolsRoot 'verify/ExlibVerify/.build.lock') {
    dotnet build $exlibVerifyProj -c Debug -p:GamePath=$game -clp:ErrorsOnly
    if ($LASTEXITCODE -ne 0) { throw "Build of $exlibVerifyProj failed." }
  }

  $results = @()
  foreach ($n in $names) {
    $others = @($built.Keys | Where-Object { $_ -ne $n } | ForEach-Object { $built[$_] })
    $toolArgs = @($built[$n], '--game', $game)
    if ($others) { $toolArgs += @('--mods') + $others }
    if ($strict) { $toolArgs += '--strict' }
    if ($json) { $toolArgs += '--json' }

    Write-Host "`n-- $n --"
    dotnet run --project $exlibVerifyProj --no-build -p:GamePath=$game -- @toolArgs
    $exit = $LASTEXITCODE
    $results += [pscustomobject]@{ Name = $n; Ok = ($exit -eq 0); Exit = $exit }
  }

  Write-Host ""
  Write-Host "===== Results ====="
  foreach ($r in $results) {
    $tag = if ($r.Ok) { 'PASS' } else { 'FAIL' }
    Write-Host ("{0}  {1} (exit {2})" -f $tag, $r.Name, $r.Exit)
  }

  $failed = @($results | Where-Object { -not $_.Ok })
  if ($failed) { throw "$($failed.Count) mod(s) failed verification: $($failed.Name -join ', ')" }
  Write-Host "All $($results.Count) mod(s) verified."
}


Add-ExmodCommand -Group source -Name verify -Summary 'headless-check shipped assets, no game running' -Action {
  param([string[]]$Argv) Invoke-Verify $Argv
} -Detail @'
exmod verify [-Mod <name>[,<name>...]] [-Version <x.y>] [-Configuration Debug] [-Strict] [-Json]

Runs verify/ExlibVerify over the built mods: does every patch apply against its real target,
does every recipe/handbook code resolve, all without the game running. Builds anything not yet
built first. Each mod is checked in its own run, against a --game install, with every other named
mod's built folder passed as --mods so a cross-mod patch still resolves the way it would with both
mods loaded together.

  -Mod            one or more mods/samples to check, comma-separated (default: every mod built)
  -Version <x.y>  the game series to check against (default: 1.22)
  -Configuration  the build configuration to read (default: Debug)
  -Strict         an informational finding fails the run too, not only an error
  -Json           ExlibVerify's own --json report instead of its plain-text one
'@

#endregion

#region codes

# Regenerates one mod's `{Mod}Blocks.g.cs` code-code table from its code-first block definitions.
# There is no separate emitter tool: every mod's suite already carries the test that checks the
# table against the definitions and, with EXLIB_WRITE_BLOCKCODES=1 in the environment, writes it
# instead - [Trait("exmod", "codes")] on that test class is the one filter every mod's table
# regenerates through. Builds the mod first (so the test reads today's definitions), runs that
# test to write the table, then rebuilds so a change that no longer compiles is caught here rather
# than by the next `exmod test`.
function Invoke-Codes([string[]]$Argv) {
  $mod = if ($Argv.Count -gt 0) { $Argv[0] } else { $null }
  $mods = Get-ExmodMods
  $samples = Get-ExmodSamples
  $entry = if ($mod -and $mods.Contains($mod)) { $mods[$mod] }
  elseif ($mod -and $samples.Contains($mod)) { $samples[$mod] }
  else { $null }
  if (-not $mod -or -not $entry) {
    $known = @($mods.Keys) + @($samples.Keys)
    throw "codes needs a mod: one of $($known -join ', ')."
  }
  if (-not $entry.Tests) {
    Write-Host "$mod has no test project - nothing to regenerate."
    return
  }

  Push-Location $RepoRoot
  try {
    Write-Host "Building $mod..."
    dotnet build $entry.Project -clp:ErrorsOnly
    if ($LASTEXITCODE -ne 0) { throw "Build of $mod failed." }

    Write-Host "Regenerating $mod's block-code table..."
    $env:EXLIB_WRITE_BLOCKCODES = '1'
    try {
      dotnet test $entry.Tests --filter 'exmod=codes'
      if ($LASTEXITCODE -ne 0) { throw "Regeneration test run failed for $mod." }
    } finally {
      Remove-Item Env:\EXLIB_WRITE_BLOCKCODES -ErrorAction SilentlyContinue
    }

    Write-Host "Rebuilding $mod against the regenerated table..."
    dotnet build $entry.Project -clp:ErrorsOnly
    if ($LASTEXITCODE -ne 0) { throw "Rebuild of $mod failed after regenerating its block codes." }
  } finally {
    Pop-Location
  }
}

Add-ExmodCommand -Group source -Name codes -Summary "regenerate a mod's block-code table" -Action {
  param([string[]]$Argv) Invoke-Codes $Argv
} -Detail @'
exmod codes <exlib|iiex|siex>

Regenerates one mod's {Mod}Blocks.g.cs from its code-first block definitions. There is no separate
emitter tool: builds the mod, runs its test project with EXLIB_WRITE_BLOCKCODES=1 in the
environment and --filter "exmod=codes" (the trait every mod's *BlocksCodeTests class carries, so
one filter reaches whichever mod is asked for), then rebuilds - so a table that no longer compiles
fails here rather than in the next test run.

Takes a mod id from exmod.json's mods, or a sample id if its test project carries a test with that
trait - none of the samples do today, so `codes <sample>` reports it has nothing to regenerate.
'@

#endregion

#region check

# The gate: format, build, verify, test, in that order, stopping at the first failure. `format
# -Check` runs in a child pwsh (its own -Check fails by calling `exit`, which would otherwise take
# this whole process down with it before the summary below ever printed) so its result is read
# back the ordinary way, from $LASTEXITCODE.
function Invoke-Check([string[]]$Argv) {
  $positional = @(Get-Positional $Argv @() @('-Coverage', '-NoFormat', '-AcceptDrop'))
  $version = if ($positional.Count -gt 0) { $positional[0] } else { 'latest' }
  $coverage = Get-Flag $Argv '-Coverage'
  $noFormat = Get-Flag $Argv '-NoFormat'

  $results = [ordered]@{
    format = 'PENDING'; build = 'PENDING'; verify = 'PENDING'; test = 'PENDING'; smoke = 'PENDING'
  }
  $state = @{ Stop = $false }

  Invoke-WithBuildLock {
    Write-Step 'format'
    if ($noFormat) {
      Write-Host "Skipped: -NoFormat was given."
      $results.format = 'SKIPPED'
    }
    elseif (git -C $RepoRoot status --porcelain -- @(Get-ExmodSourceRoots) infra) {
      Write-Host ("Skipped: the mod/sample directories or infra/ have uncommitted changes - the format " +
        "gate compares against git, so on a dirty tree every finding would be one of this run's own edits.")
      $results.format = 'SKIPPED'
    }
    else {
      $pwshExe = Join-Path $PSHOME "pwsh$ExeSuffix"
      & $pwshExe -NoProfile -File (Join-Path $ToolsRoot 'exmod.ps1') -RepoRoot $RepoRoot format -Check
      if ($LASTEXITCODE -eq 0) { $results.format = 'PASS' } else { $results.format = 'FAIL'; $state.Stop = $true }
    }

    if (-not $state.Stop) {
      Write-Step 'build'
      try { Invoke-Build @($version); $results.build = 'PASS' }
      catch { Write-Host $_.Exception.Message -ForegroundColor Red; $results.build = 'FAIL'; $state.Stop = $true }
    } else { $results.build = 'SKIPPED' }

    if (-not $state.Stop) {
      Write-Step 'verify'
      try { Invoke-Verify @(); $results.verify = 'PASS' }
      catch { Write-Host $_.Exception.Message -ForegroundColor Red; $results.verify = 'FAIL'; $state.Stop = $true }
    } else { $results.verify = 'SKIPPED' }
  }

  if (-not $state.Stop) {
    Write-Step 'test'
    $testArgv = @($version)
    if ($coverage) { $testArgv += '-Coverage' }
    if (Get-Flag $Argv '-AcceptDrop') { $testArgv += '-AcceptDrop' }
    try { Invoke-Test $testArgv; $results.test = 'PASS' }
    catch { Write-Host $_.Exception.Message -ForegroundColor Red; $results.test = 'FAIL'; $state.Stop = $true }
  } else { $results.test = 'SKIPPED' }

  # Smoke loads the current series' build output (Get-BuiltModDirs), so it runs on that series
  # alone, and only when this check built it.
  if (-not $state.Stop) {
    Write-Step 'smoke'
    if ((Resolve-GameVersions $version) -notcontains $CurrentGameVersion) {
      Write-Host "Skipped: smoke runs on $CurrentGameVersion only, which this check did not build."
      $results.smoke = 'SKIPPED'
    }
    else {
      if ($version -eq 'all') { Write-Host "Smoke runs once, on ${CurrentGameVersion}: the only series it loads a build of." }
      try { Invoke-Smoke @('-Version', $CurrentGameVersion); $results.smoke = 'PASS' }
      catch { Write-Host $_.Exception.Message -ForegroundColor Red; $results.smoke = 'FAIL'; $state.Stop = $true }
    }
  } else { $results.smoke = 'SKIPPED' }

  Write-Host ''
  Write-Host '===== check summary =====' -ForegroundColor Cyan
  foreach ($step in $results.Keys) { Write-Host ("{0,-8} {1}" -f $step, $results[$step]) }

  if ($results.Values -contains 'FAIL') { throw "exmod check failed." }
  Write-Host "`nAll steps passed." -ForegroundColor Green
}


Add-ExmodCommand -Group source -Name check -Summary 'the gate: format, build, verify, test, smoke' -Action {
  param([string[]]$Argv) Invoke-Check $Argv
} -Detail @'
exmod check [latest|all|1.22|1.21|1.20] [-Coverage] [-NoFormat] [-AcceptDrop]

One command that answers "is this tree good". Runs format -Check, build, verify, test, then smoke
(a dedicated server boots the built mods and runs /exmod verify, the loaded checks among them), in
that order, stopping at the first failing step. Ends with a PASS/FAIL/SKIPPED summary of every
step and exits nonzero if any of them did.

With EXMOD_BUILD_LOCK set to a file, format, build and verify hold that file's flock as one hold, the
test build holds it again, the test lanes run with it free, and the smoke step holds it while it stages
its server and boots with it free (waiting up to EXMOD_BUILD_LOCK_WAIT seconds, default 3000, for each take). Do not also wrap the
command in `flock` on that file.

  latest      1.22 only (the default), for the build, test and smoke steps
  all         every supported series, for the build and test steps; smoke runs once, on 1.22, the
              only series whose build it loads
  1.21, 1.20  that series for the build and test steps; smoke is skipped
  -Coverage   passed through to the test step, in place of its own per-version lanes
  -AcceptDrop passed through to the test step, which records a count below the census
  -NoFormat   skip the format step outright. It is also skipped, for a different reason, when
              mods/ or infra/ already has uncommitted changes - the format gate compares against
              git, so on a dirty tree every finding would be one of your own edits, not a real one.
'@

#endregion

#region clean

# Every directory literally named bin or obj under $Roots (each absolute or repo-relative), at any
# depth, collected before any deletion happens and sorted shallowest-first - so removing a parent
# (mods/exlib/src/obj) doesn't leave a later Remove-Item call finding nothing left where one of its
# own children used to be.
function Get-ExmodCleanTargets([string[]]$Roots) {
  $found = @()
  foreach ($root in $Roots) {
    $base = if ([System.IO.Path]::IsPathRooted($root)) { $root } else { Join-Path $RepoRoot $root }
    if (-not (Test-Path $base)) { continue }
    $found += Get-ChildItem $base -Recurse -Directory -Force |
      Where-Object { $_.Name -in @('bin', 'obj') }
  }
  return @($found | Sort-Object { $_.FullName.Length })
}

# Deletes build output. Never touches .game/, .dotnet/ or .compat/: those are the expensive
# downloads `exmod provision` fetches, and `exmod provision -Force` is how they get replaced -
# not this command.
function Invoke-Clean([string[]]$Argv) {
  $deep = Get-Flag $Argv '-Deep'
  $removed = 0

  foreach ($dir in Get-ExmodCleanTargets (@(Get-ExmodSourceRoots) + @('infra', 'templates'))) {
    if (-not (Test-Path $dir.FullName)) { continue }   # a parent already removed this one
    Write-Host "Removing $($dir.FullName)"
    Remove-Item -Recurse -Force $dir.FullName
    $removed++
  }

  $extras = @((Join-Path $RepoRoot 'TestResults'))
  $extras += @(Get-ChildItem $RepoRoot -Filter 'coverage.*' -File -ErrorAction SilentlyContinue |
    ForEach-Object { $_.FullName })
  if ($deep) {
    # Never Saves/, Backups/, BackupSaves/ or Playerdata/ under .gamedata - those hold the owner's
    # worlds. Cache/ and Logs/ are the only .gamedata folders that are pure churn.
    $extras += @(
      (Join-Path $RepoRoot 'dist/Releases'),
      (Join-Path $RepoRoot 'dist/nuget'),
      (Join-Path $RepoRoot 'dist/assets'),
      (Join-Path $RepoRoot '.gamedata/Cache'),
      (Join-Path $RepoRoot '.gamedata/Logs')
    )
  }
  foreach ($path in $extras) {
    if (-not (Test-Path $path)) { continue }
    Write-Host "Removing $path"
    Remove-Item -Recurse -Force $path
    $removed++
  }

  Write-Host "`nRemoved $removed path(s)."
}


Add-ExmodCommand -Group source -Name clean -Summary 'delete build output (bin/obj, TestResults)' -Action {
  param([string[]]$Argv) Invoke-Clean $Argv
} -Detail @'
exmod clean [-Deep]

Deletes build output: every bin/ and obj/ under the manifest's mods, samples and tests entries,
and under infra/ and templates/, plus the root-level TestResults/ folder and any coverage.* file.
Never touches .game/, .dotnet/ or .compat/ - those are expensive downloads, and `exmod provision
-Force` is how they get replaced, not this command.

  -Deep   also remove dist/Releases, dist/nuget, dist/assets, and .gamedata/Cache and
          .gamedata/Logs. Never Saves/, Backups/, BackupSaves/ or Playerdata/ under .gamedata -
          those hold the owner's worlds.
'@

#endregion
