#region worlds

# Seconds a world's server has to report running, and seconds the counting has after the command.
$WorldsBootSeconds = 300
$WorldsCountSeconds = 900

# Log lines that fail a world: the game's errors, and the block entities it drops with a notification only.
$WorldsLogFaults = '\[(Server )?(Error|Fatal)\]|Won''t load this block entity|initialize a block entity'

# The count tables a world's record holds, in the order differences are listed.
$WorldsTables = @('blocks', 'blockEntities', 'stacks')

# Every .vcdbs under $EXMOD_WORLDS, by path. Throws when the variable is unset or names no save, or when
# $Names (file names without .vcdbs) holds one that is not there.
function Get-WorldSaves([string[]]$Names = @()) {
  $root = $env:EXMOD_WORLDS
  if (-not $root) { throw 'EXMOD_WORLDS is not set: the folder holding the worlds to check.' }
  if (-not (Test-Path -LiteralPath $root -PathType Container)) { throw "EXMOD_WORLDS: no folder at $root" }
  $saves = @(Get-ChildItem -LiteralPath $root -Recurse -File -Filter '*.vcdbs' | Sort-Object FullName)
  if (-not $saves) { throw "No .vcdbs under $root." }
  if (-not $Names) { return $saves }
  foreach ($name in $Names) {
    if ($saves.BaseName -notcontains $name) { throw "No world named '$name' under $root." }
  }
  return @($saves | Where-Object { $Names -contains $_.BaseName })
}

# The count record beside a save: <world>.counts.json.
function Get-WorldRecordPath($Save) {
  return Join-Path $Save.DirectoryName "$($Save.BaseName).counts.json"
}

# The losses a world is expected to have, from <world>.losses.json beside its save: an object of
# `<kind> <code>`, or `log <text of a faulting log line>`, to the reason. Empty when there is no file; throws
# when an entry gives no reason.
function Get-WorldLosses($Save) {
  $losses = @{}
  $path = Join-Path $Save.DirectoryName "$($Save.BaseName).losses.json"
  if (-not (Test-Path -LiteralPath $path)) { return $losses }
  foreach ($p in (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).PSObject.Properties) {
    if ([string]::IsNullOrWhiteSpace($p.Value)) { throw "$path gives no reason for '$($p.Name)'." }
    $losses[$p.Name] = $p.Value
  }
  return $losses
}

# The zips of a -Pack folder; throws when it holds none.
function Get-WorldPackZips([string]$Dir) {
  if (-not (Test-Path -LiteralPath $Dir -PathType Container)) { throw "-Pack: no folder at $Dir" }
  $zips = @(Get-ChildItem -LiteralPath $Dir -File -Filter '*.zip' | Sort-Object Name)
  if (-not $zips) { throw "-Pack: no zip in $Dir" }
  return $zips
}

# Copies a save and its -wal and -shm files, writable, to Saves/default.vcdbs of a data path.
function Copy-WorldSave($Save, [string]$DataPath) {
  $saves = Join-Path $DataPath 'Saves'
  New-Item -ItemType Directory -Force -Path $saves | Out-Null
  foreach ($suffix in '', '-wal', '-shm') {
    $source = $Save.FullName + $suffix
    if (-not (Test-Path -LiteralPath $source)) { continue }
    $copy = Join-Path $saves "default.vcdbs$suffix"
    Copy-Item -LiteralPath $source -Destination $copy
    (Get-Item -LiteralPath $copy).IsReadOnly = $false
  }
}

# The scratch server's config for a saved world: the scenario's loopback config, the calendar standing while
# no player is on, and the save named.
function Get-WorldsServerConfig([string]$SavePath) {
  $config = Get-ScenarioServerConfig $false
  $config.PassTimeWhenEmpty = $false
  $config.WorldConfig.SaveFileLocation = $SavePath
  return $config
}

# The domains a record leaves out of the comparison, from its `uncounted` object of domain to reason. Empty
# when the record or the object is absent; throws, naming $Path, when an entry gives no reason.
function Get-WorldUncounted($Record, [string]$Path) {
  $uncounted = @{}
  if (-not $Record -or -not $Record.PSObject.Properties['uncounted']) { return $uncounted }
  foreach ($p in $Record.uncounted.PSObject.Properties) {
    if ([string]::IsNullOrWhiteSpace($p.Value)) { throw "$Path gives no reason for '$($p.Name)'." }
    $uncounted[$p.Name] = $p.Value
  }
  return $uncounted
}

# One line per code whose count differs between a record and a report, as `<table> <code>: <was> -> <is>`,
# then `columns: <was> -> <is>` when the columns counted differ. Codes of the record's uncounted domains are
# left out.
function Compare-WorldCounts($Record, $Report) {
  $out = @()
  $uncounted = Get-WorldUncounted $Record
  foreach ($table in $WorldsTables) {
    $was = @{}
    $is = @{}
    foreach ($p in $Record.$table.PSObject.Properties) { $was[$p.Name] = $p.Value }
    foreach ($p in $Report.$table.PSObject.Properties) { $is[$p.Name] = $p.Value }
    foreach ($code in (@($was.Keys) + @($is.Keys) | Sort-Object -Unique -CaseSensitive)) {
      if ($uncounted.ContainsKey((($code -replace '^(block|item) ', '') -split ':')[0])) { continue }
      $a = [long]($was[$code] ?? 0)
      $b = [long]($is[$code] ?? 0)
      if ($a -ne $b) { $out += "$table ${code}: $a -> $b" }
    }
  }
  if ($Record.columns -ne $Report.columns) { $out += "columns: $($Record.columns) -> $($Report.columns)" }
  return $out
}

# The text of each `log <text>` loss; an entry with no text is left out.
function Get-WorldLogLosses([hashtable]$Losses) {
  return @($Losses.Keys | Where-Object { $_ -match '^log \s*\S' } | ForEach-Object { $_.Substring(4) })
}

# What a world's run says is wrong: the faulting log lines and unknown codes $Losses does not name and, when
# $Record is given, the counts that differ from it. $Report is $null when the server wrote none. Empty for a
# world that passes.
function Get-WorldProblems([string[]]$LogLines, $Report, $Record, [hashtable]$Losses = @{}) {
  $problems = @()
  $expected = @(Get-WorldLogLosses $Losses)
  $faults = @($LogLines | Where-Object { $_ -match $WorldsLogFaults } | Where-Object {
      $line = $_
      -not @($expected | Where-Object { $line.Contains($_) }).Count
    })
  if ($faults) { $problems += "$($faults.Count) error or discard line(s) in the log"; $problems += $faults | Select-Object -First 12 }
  if (-not $Report) { return $problems + 'the server wrote no count report' }
  $unknown = @($Report.unknown | Where-Object { -not $Losses.ContainsKey($_) })
  if ($unknown) { $problems += "$($unknown.Count) unknown code(s)"; $problems += $unknown | Select-Object -First 20 }
  if ($Record) {
    $diff = @(Compare-WorldCounts $Record $Report)
    if ($diff) { $problems += "$($diff.Count) count(s) differ from the record"; $problems += $diff | Select-Object -First 30 }
  }
  return $problems
}

# Waits for a started server to run, sends it `/exmod probe <Name>`, waits for the probe's done or failed
# line and stops it.
function Invoke-ProbeCommand($Server, [string]$Name, $ServerGb) {
  Wait-ScratchServer $Server $WorldsBootSeconds
  $Server.Proc.StandardInput.WriteLine("/exmod probe $Name")
  $deadline = [DateTime]::UtcNow.AddSeconds($WorldsCountSeconds)
  while ([DateTime]::UtcNow -lt $deadline -and -not $Server.Proc.HasExited) {
    if (Select-String -Path $Server.Log -Pattern "\[probe\] $Name (done|failed)" -Quiet) { break }
    Start-Sleep -Seconds 1
  }
  Stop-ScratchServer $Server $ServerGb
}

# Boots a server on a copy of one world with the mods, has the live mod count it and stops it. Returns the
# server log's lines and the report, $null when none was written; both are also copied to $KeepDir.
function Invoke-WorldCount($Save, [System.IO.FileInfo[]]$Zips, [string[]]$ModDirs, [string]$ServerDir, [string]$KeepDir, [bool]$KeepData) {
  $server = $null
  $reservation = $null
  $memory = $null
  try {
    $server = New-ScratchServer 'worlds' $ModDirs
    foreach ($zip in $Zips) { Copy-Item -LiteralPath $zip.FullName -Destination $server.Mods }
    Copy-WorldSave $Save $server.Data
    Get-WorldsServerConfig (Join-Path $server.Data 'Saves/default.vcdbs') |
      ConvertTo-Json -Depth 8 | Set-Content -Path (Join-Path $server.Data 'serverconfig.json')
    $serverGb = Get-ExmodServerMemoryGb
    $memory = Lock-ExmodMemory -Gb $serverGb -Label 'worlds'
    $reservation = Lock-ServerPorts (Get-SmokePorts) 1
    Start-ScratchServer $server $ServerDir $reservation.Ports[0] $true
    Invoke-ProbeCommand $server 'counts' $serverGb

    $path = Join-Path $server.Data 'probe/worldcounts.json'
    $lines = @(Get-Content -LiteralPath $server.Log)
    $text = if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path -Raw } else { $null }
    New-Item -ItemType Directory -Force -Path $KeepDir | Out-Null
    Copy-Item -LiteralPath $server.Log -Destination (Join-Path $KeepDir 'server-main.log') -Force
    if ($text) { Set-Content -LiteralPath (Join-Path $KeepDir 'counts.json') -Value $text -NoNewline }
    return [pscustomobject]@{ Lines = $lines; Text = $text }
  }
  finally {
    if ($server) { Remove-ScratchServer $server $KeepData }
    Unlock-ServerPorts $reservation
    Unlock-ExmodMemory $memory
  }
}

# Counts every world of $EXMOD_WORLDS on a server with the pack's mods, or the built ones, and throws when
# one fails. With -Record a world without a record gets one in place of the comparison.
function Invoke-Worlds([string[]]$Argv) {
  $positional = @(Get-Positional $Argv @('-Pack', '-World', '-Version') @('-Record', '-KeepData', '-DryRun'))
  if ($positional) { throw "exmod worlds takes no argument '$($positional[0])'." }
  $version = Get-Opt $Argv '-Version' $CurrentGameVersion
  $pack = Get-Opt $Argv '-Pack' $null
  $record = Get-Flag $Argv '-Record'
  $keepData = Get-Flag $Argv '-KeepData'
  $worlds = Get-Opt $Argv '-World' $null
  $saves = @(Get-WorldSaves $(if ($worlds) { @($worlds -split ',') } else { @() }))
  $zips = @(if ($pack) { Get-WorldPackZips $pack })

  if (Get-Flag $Argv '-DryRun') {
    Write-Host "mods: $(if ($pack) { $zips.Name -join ', ' } else { 'the built mods' }), and the live mod"
    foreach ($save in $saves) {
      $recordPath = Get-WorldRecordPath $save
      $state = if (Test-Path -LiteralPath $recordPath) { 'compare with' } elseif ($record) { 'write' } else { 'missing' }
      Write-Host "world: $($save.FullName) ($state $recordPath)"
    }
    return
  }

  $losses = @{}
  $records = @{}
  $uncounted = @{}
  foreach ($save in $saves) {
    $losses[$save.FullName] = Get-WorldLosses $save
    $recordPath = Get-WorldRecordPath $save
    if (-not (Test-Path -LiteralPath $recordPath)) { continue }
    $records[$save.FullName] = Get-Content -LiteralPath $recordPath -Raw | ConvertFrom-Json
    $uncounted[$save.FullName] = Get-WorldUncounted $records[$save.FullName] $recordPath
  }

  $stage = @{}
  Invoke-WithBuildLock {
    $live = Build-ScenarioLiveMod
    $stage.ServerDir = Resolve-SmokeServer $version
    $stage.ModDirs = if ($pack) { @($live) } else { @(Get-ScratchDefaultModDirs) + @($live) }
  }

  $failed = @()
  foreach ($save in $saves) {
    $recordPath = Get-WorldRecordPath $save
    $known = $records[$save.FullName]
    Write-Host ("== {0} at {1:HH:mm:ss}" -f $save.BaseName, (Get-Date))
    if (-not $known -and -not $record) {
      Write-Host "  no record at $recordPath (write it with -Record)"
      $failed += $save.BaseName
      continue
    }
    $keep = Join-Path $RepoRoot ".game/.worlds-last/$($save.BaseName)"
    $run = Invoke-WorldCount $save $zips $stage.ModDirs $stage.ServerDir $keep $keepData
    $report = if ($run.Text) { $run.Text | ConvertFrom-Json } else { $null }
    $expected = $losses[$save.FullName]
    $problems = @(Get-WorldProblems $run.Lines $report $known $expected)
    if ($report) {
      $sums = foreach ($table in $WorldsTables) {
        $total = 0L
        foreach ($p in $report.$table.PSObject.Properties) { $total += $p.Value }
        "$table $total"
      }
      Write-Host "  columns $($report.columns) (skipped $($report.skipped)), $($sums -join ', ')"
      if ($known) {
        foreach ($domain in $uncounted[$save.FullName].Keys | Sort-Object) {
          Write-Host "  counts not compared: $domain ($($uncounted[$save.FullName][$domain]))"
        }
      }
      foreach ($code in @($report.unknown | Where-Object { $expected.ContainsKey($_) })) {
        Write-Host "  expected loss: $code ($($expected[$code]))"
      }
      foreach ($text in Get-WorldLogLosses $expected) {
        if (-not @($run.Lines | Where-Object { $_.Contains($text) })) { continue }
        Write-Host "  expected log line: $text ($($expected["log $text"]))"
      }
    }
    if ($problems) {
      foreach ($line in $problems) { Write-Host "  $line" }
      Write-Host "  FAIL; log and counts in $keep"
      $failed += $save.BaseName
      continue
    }
    if (-not $known) {
      Set-Content -LiteralPath $recordPath -Value $run.Text -NoNewline
      Write-Host "  record written: $recordPath"
    }
    else { Write-Host '  ok' }
  }
  if ($failed) { throw "exmod worlds failed: $($failed -join ', ')" }
  Write-Host "$($saves.Count) world(s) ok"
}

Add-ExmodCommand -Group run -Name worlds -Summary 'check that saved worlds load with nothing lost' -Action {
  param([string[]]$Argv) Invoke-Worlds $Argv
} -Detail @'
exmod worlds [-Pack <dir>] [-World <name>[,...]] [-Record] [-Version <x.y>] [-KeepData] [-DryRun]

For each .vcdbs under the folder EXMOD_WORLDS names: boots a dedicated server on a writable copy, with the
zips of -Pack (every built mod without it) and this checkout's live mod, has the live mod load every saved
chunk column and count blocks, block entities and stacks by code, and stops the server. The save itself is
only read. No game client is started.

A world fails on an [Error] or [Fatal] log line, a block entity the game drops, a code the loaded mods do
not know, or a count that differs from its record <world>.counts.json beside the save; so does a world with
no record. A code the world is expected to lose is named in <world>.losses.json beside the save, an object
of "<block|item> <code>" to the reason, and does not fail it; "log <text>" does the same for the log lines
holding that text. A record may carry "uncounted", an object of domain to reason: the counts of that
domain's codes are not compared, while an unknown code of any domain still fails. The log and counts of each world's last run are kept in .game/.worlds-last/<name>.

  -Pack      a folder of mod zips to load in place of the built mods
  -World     only these, named by file name without .vcdbs
  -Record    write the record of a world that has none and passes; an existing record is compared, never
             overwritten
  -Version   the game series; only the current one, which the live mod is built for
  -KeepData  keep each scratch data path, the world copy included, and print it
  -DryRun    print the mods, the worlds and what each would be compared with; build and start nothing

With EXMOD_BUILD_LOCK set it holds the build lock while it builds the live mod. One server runs at a time and
takes exmod.json's `serverMemoryGb` from the memory budget. Exits 1 when a world fails.
'@

#endregion
