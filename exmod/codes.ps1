# The list of every code a handed-out version had, kept in the repository's files that
# $Manifest.shippedCodes names: one `<block|item|blockentity> <name>` a line, and a
# `# <modid> <version>` line for each packed version whose names it holds. A version's names are read
# off a server running its zips.
#
#   exmod codes     add the names of a folder of mod zips to the list

#region list

# The full paths of $Manifest.shippedCodes, the one new names are added to first; none when the
# manifest has no such key.
function Get-ShippedCodeFiles {
  if (-not $Manifest.PSObject.Properties['shippedCodes']) { return @() }
  return @($Manifest.shippedCodes | ForEach-Object { Join-Path $RepoRoot $_ })
}

# The lines of the list's files that exist.
function Read-ShippedLines([string[]]$Files) {
  return @($Files | Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { Get-Content -LiteralPath $_ } |
      Where-Object { $_ })
}

# `<modid> <version>` of a mod zip's file name, <modid>_<version>[_<game version>].zip; $null for another name.
function Get-ZipModVersion([string]$Name) {
  if ($Name -cmatch '^([a-z0-9]+)_(\d[^_]*?)(_\d+\.\d+\.\d+)?\.zip$') { return "$($Matches[1]) $($Matches[2])" }
  return $null
}

# The mod zips of the current series that the last pack left in dist/Releases.
function Get-PackedModZips {
  $releases = Join-Path $RepoRoot 'dist/Releases'
  if (-not (Test-Path -LiteralPath $releases)) { return @() }
  $mods = @($Manifest.mods.PSObject.Properties.Name)
  return @(Get-ChildItem -LiteralPath $releases -Directory |
      Where-Object { $_.Name -eq $CurrentGameVersion -or $_.Name.StartsWith("$CurrentGameVersion.") } |
      Get-ChildItem -File -Filter '*.zip' |
      Where-Object { $v = Get-ZipModVersion $_.Name; $v -and $mods -contains ($v -split ' ')[0] } |
      Sort-Object FullName)
}

# Throws while a version the last pack left in dist/Releases has no line in the list.
function Assert-PackedVersionsListed([string[]]$Files) {
  $listed = @(Read-ShippedLines $Files)
  foreach ($zip in Get-PackedModZips) {
    $version = Get-ZipModVersion $zip.Name
    if ($listed -cnotcontains "# $version") {
      throw "$version, packed before, is not in $($Files[0]). Add it first: exmod codes -Pack $($zip.DirectoryName)"
    }
  }
}

# Adds to the first of $Files the versions and the names no file holds yet, versions first, each part
# ordinally sorted. Returns the number of names added.
function Add-ShippedNames([string[]]$Files, [string[]]$Versions, [string[]]$Names) {
  $held = [System.Collections.Generic.HashSet[string]]::new([string[]]@(Read-ShippedLines $Files), [StringComparer]::Ordinal)
  $first = @(Read-ShippedLines $Files[0])
  $marks = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
  $codes = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
  foreach ($line in $first) {
    if ($line.StartsWith('#')) { $null = $marks.Add($line) } else { $null = $codes.Add($line) }
  }
  foreach ($version in $Versions) { if (-not $held.Contains("# $version")) { $null = $marks.Add("# $version") } }
  $added = 0
  foreach ($name in $Names) {
    if ($name -and -not $held.Contains($name) -and $codes.Add($name)) { $added++ }
  }
  New-Item -ItemType Directory -Force -Path (Split-Path $Files[0] -Parent) | Out-Null
  [System.IO.File]::WriteAllText($Files[0], ((@($marks) + @($codes)) -join "`n") + "`n")
  return $added
}

#endregion

#region codes

# Boots a server on a new world with the zips, the dependencies they do not hold and the live mod, and
# returns the names the live mod lists.
function Invoke-CodesDump([System.IO.FileInfo[]]$Zips, [string]$Version) {
  $stage = @{}
  Invoke-WithBuildLock {
    $live = Build-ScenarioLiveMod
    $stage.ServerDir = Resolve-SmokeServer $Version
    $held = @($Zips | ForEach-Object { ((Get-ZipModVersion $_.Name) -split ' ')[0] })
    $stage.ModDirs = @((Resolve-DependencyMods) | Where-Object { $held -notcontains $_.Id } | ForEach-Object { $_.Path }) + @($live)
  }
  $server = $null
  $reservation = $null
  $memory = $null
  try {
    $server = New-ScratchServer 'codes' $stage.ModDirs
    foreach ($zip in $Zips) { Copy-Item -LiteralPath $zip.FullName -Destination $server.Mods }
    Get-ScenarioServerConfig $false |
      ConvertTo-Json -Depth 8 | Set-Content -Path (Join-Path $server.Data 'serverconfig.json')
    $serverGb = Get-ExmodServerMemoryGb
    $memory = Lock-ExmodMemory -Gb $serverGb -Label 'codes'
    $reservation = Lock-ServerPorts (Get-SmokePorts) 1
    Start-ScratchServer $server $stage.ServerDir $reservation.Ports[0] $true
    Invoke-ProbeCommand $server 'codes' $serverGb
    $path = Join-Path $server.Data 'probe/codes.txt'
    if (-not (Test-Path -LiteralPath $path)) {
      $faults = @(Get-Content -LiteralPath $server.Log | Where-Object { $_ -match $WorldsLogFaults } | Select-Object -First 12)
      throw "The server listed no codes.`n$($faults -join "`n")"
    }
    return @(Get-Content -LiteralPath $path)
  }
  finally {
    if ($server) { Remove-ScratchServer $server $false }
    Unlock-ServerPorts $reservation
    Unlock-ExmodMemory $memory
  }
}

# Adds the names of the zips to the list and says what was added.
function Add-PackToShippedCodes([System.IO.FileInfo[]]$Zips, [string]$Version) {
  $files = @(Get-ShippedCodeFiles)
  $versions = @($Zips | ForEach-Object { Get-ZipModVersion $_.Name })
  $names = @(Invoke-CodesDump $Zips $Version)
  if (-not $names) { throw 'The server listed no codes.' }
  $added = Add-ShippedNames $files $versions $names
  Write-Host "shipped codes: $($names.Count) name(s) of $($versions -join ', '), $added new in $($files[0])"
}

function Invoke-Codes([string[]]$Argv) {
  $positional = @(Get-Positional $Argv @('-Pack', '-Version') @('-DryRun'))
  if ($positional) { throw "exmod codes takes no argument '$($positional[0])'." }
  $files = @(Get-ShippedCodeFiles)
  if (-not $files) { throw 'exmod.json names no shippedCodes file.' }
  $version = Get-Opt $Argv '-Version' $CurrentGameVersion
  $pack = Get-Opt $Argv '-Pack' $null
  $zips = @(if ($pack) { Get-WorldPackZips $pack } else { Get-PackedModZips })
  $zips = @($zips | Where-Object { Get-ZipModVersion $_.Name })
  if (-not $zips) { throw 'No mod zip to read: run exmod pack, or name a folder with -Pack.' }

  if (Get-Flag $Argv '-DryRun') {
    Write-Host "versions: $(@($zips | ForEach-Object { Get-ZipModVersion $_.Name }) -join ', ')"
    Write-Host "list: $($files -join ', ')"
    return
  }
  Add-PackToShippedCodes $zips $version
}

Add-ExmodCommand -Group package -Name codes -Summary 'add a packed version''s codes to the shipped list' -Action {
  param([string[]]$Argv) Invoke-Codes $Argv
} -Detail @'
exmod codes [-Pack <dir>] [-Version <x.y>] [-DryRun]

Boots a dedicated server on a new world with the zips of -Pack (without it, those the last pack left in
dist/Releases for the current series), the dependencies they do not hold and this checkout's live mod, and
adds to the list every block code, item code and block entity class name of the mods. The list is the files
exmod.json's `shippedCodes` names; new lines go to the first, with a `# <modid> <version>` line for each zip.
`exmod pack` does this for a Release pack.

  -Pack      a folder of mod zips named <modid>_<version>.zip
  -Version   the game series; only the current one, which the live mod is built for
  -DryRun    print the versions and the list's files; build and start nothing
'@

#endregion
