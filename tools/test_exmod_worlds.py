"""Tests for `exmod worlds` in exmod/worlds.ps1: which saves it takes, the copy and config a world boots
with, the count comparison, what fails a world, the record, and the run with the server stubbed. Run through
pwsh ($PWSH, PATH, or the nearest .dotnet/tools above the checkout) with exmod_harness's prelude; skipped when
no pwsh is found."""

import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from exmod_harness import PWSH, exmod_env, exmod_script, touch  # noqa: E402

TRY_CASE = r"""
$global:CaseOut = [ordered]@{}
function Try-Case([string]$Name, [scriptblock]$Body) {
  try { $global:CaseOut[$Name] = & $Body }
  catch { $global:CaseOut[$Name] = "error: $($_.Exception.Message)" }
}
"""

# A report as the live mod writes it, and the run of one world as Invoke-WorldCount returns it, from
# $global:Fake: the log lines and the report text of the next run.
RUN_STUBS = r"""
function Build-ScenarioLiveMod { Join-Path $RepoRoot 'live' }
function Resolve-SmokeServer { 'server' }
function Invoke-WorldCount($Save, $Zips, $ModDirs, $ServerDir, $KeepDir, $KeepData) {
  Write-Host "counted $($Save.BaseName) mods $(@($ModDirs).Count) zips $(@($Zips).Count)"
  return $global:Fake
}
function New-Report([int]$Rock = 5, [string[]]$Unknown = @()) {
  [ordered]@{ columns = 2; skipped = 0; blocks = @{ 'game:rock' = $Rock }; blockEntities = @{}; stacks = @{}
    unknown = @($Unknown) } | ConvertTo-Json -Compress
}
function Run-Worlds([string[]]$Argv) {
  $out = & { try { Invoke-Worlds $Argv } catch { "threw: $($_.Exception.Message)" } } *>&1
  return @($out | ForEach-Object { "$_" })
}
"""


@unittest.skipUnless(PWSH, "pwsh not found")
class WorldsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = os.path.realpath(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.repo = os.path.join(self.tmp, "checkout")
        self.worlds = os.path.join(self.tmp, "worlds")
        self.pack = os.path.join(self.tmp, "pack")
        touch(os.path.join(self.repo, "exmod.json"), "{}")
        touch(os.path.join(self.repo, "live", "modinfo.json"), '{"modid": "exliblive"}')
        os.makedirs(self.worlds)
        touch(os.path.join(self.pack, "exlib.zip"), "z")

    def world(self, *parts, text="save"):
        path = os.path.join(self.worlds, *parts)
        touch(path, text)
        return path

    def run_cases(self, body, **env):
        script = exmod_script(TRY_CASE + body + "\nConvertTo-Json -Compress -Depth 6 -InputObject $global:CaseOut")
        env = {"EXMOD_WORLDS": self.worlds, **env}
        out = subprocess.run([PWSH, "-NoProfile", "-NonInteractive", "-Command", script],
                             env=exmod_env(os.path.join(self.repo, "local"), TEST_REPO=self.repo,
                                           HOME=self.repo, **env),
                             capture_output=True, text=True, timeout=120)
        if out.returncode != 0 and not out.stdout.strip():
            raise AssertionError(f"pwsh failed ({out.returncode}): {out.stderr}")
        return json.loads(out.stdout.strip().splitlines()[-1])

    def test_the_saves_are_every_vcdbs_under_the_folder_and_a_named_one_alone(self):
        # Fails if subfolders are not searched, another extension is taken, or an unknown name passes.
        self.world("b.vcdbs")
        self.world("old", "a.vcdbs")
        self.world("b.vcdbs-wal")
        got = self.run_cases(r"""
Try-Case 'all' { @(Get-WorldSaves).BaseName -join ',' }
Try-Case 'one' { @(Get-WorldSaves @('a')).BaseName -join ',' }
Try-Case 'typo' { Get-WorldSaves @('c') }
$env:EXMOD_WORLDS = ''
Try-Case 'unset' { Get-WorldSaves }
$env:EXMOD_WORLDS = Join-Path $RepoRoot 'none'
Try-Case 'gone' { Get-WorldSaves }
$env:EXMOD_WORLDS = Join-Path $RepoRoot 'live'
Try-Case 'bare' { Get-WorldSaves }
""")
        self.assertEqual("b,a", got["all"])
        self.assertEqual("a", got["one"])
        self.assertIn("No world named 'c'", got["typo"])
        self.assertIn("EXMOD_WORLDS is not set", got["unset"])
        self.assertIn("no folder at", got["gone"])
        self.assertIn("No .vcdbs under", got["bare"])

    def test_a_pack_folder_without_a_zip_is_refused(self):
        # Fails if an empty or missing -Pack folder boots a server with the live mod alone.
        got = self.run_cases(r"""
Try-Case 'empty' { Get-WorldPackZips (Join-Path $RepoRoot 'live') }
Try-Case 'gone' { Get-WorldPackZips (Join-Path $RepoRoot 'none') }
""")
        self.assertIn("no zip in", got["empty"])
        self.assertIn("no folder at", got["gone"])

    def test_the_config_stops_the_calendar_and_names_the_copy(self):
        # Fails if time passes on the empty server or the save is not named.
        got = self.run_cases(r"""
Try-Case 'c' { $c = Get-WorldsServerConfig '/x/default.vcdbs'; @($c.PassTimeWhenEmpty, $c.WorldConfig.SaveFileLocation, $c.Ip) }
""")
        self.assertEqual([False, "/x/default.vcdbs", "127.0.0.1"], got["c"])

    def test_counts_that_differ_are_listed_by_table_and_code(self):
        # Fails if a vanished code, a new one, a changed count or the column count goes unreported.
        got = self.run_cases(r"""
$a = '{"columns":2,"blocks":{"iiex:a":3,"game:b":1,"game:c":4},"blockEntities":{},"stacks":{"item x":2}}' | ConvertFrom-Json
$b = '{"columns":1,"blocks":{"game:b":1,"game:c":5,"game:d":1},"blockEntities":{"game:c":1},"stacks":{"item x":2}}' | ConvertFrom-Json
Try-Case 'diff' { @(Compare-WorldCounts $a $b) }
Try-Case 'same' { @(Compare-WorldCounts $a $a).Count }
""")
        self.assertEqual(
            ["blocks game:c: 4 -> 5", "blocks game:d: 0 -> 1", "blocks iiex:a: 3 -> 0",
             "blockEntities game:c: 0 -> 1", "columns: 2 -> 1"], got["diff"])
        self.assertEqual(0, got["same"])

    def test_a_record_leaves_out_the_counts_of_the_domains_it_names_and_no_others(self):
        # Fails if a named domain is still compared, another domain or the column count is left out, or an
        # unknown code of a named domain passes.
        got = self.run_cases(r"""
$a = '{"uncounted":{"game":"torn column"},"columns":2,"blocks":{"iiex:a":3,"game:b":1},"blockEntities":{"game:c":1},"stacks":{"block game:d":2,"item game:e":1,"item iiex:f":1}}' | ConvertFrom-Json
$b = '{"columns":1,"blocks":{"iiex:a":2},"blockEntities":{},"stacks":{},"unknown":["block game:z"]}' | ConvertFrom-Json
Try-Case 'diff' { @(Compare-WorldCounts $a $b) }
Try-Case 'problems' { @(Get-WorldProblems @() $b $a) }
""")
        self.assertEqual(["blocks iiex:a: 3 -> 2", "stacks item iiex:f: 1 -> 0", "columns: 2 -> 1"], got["diff"])
        self.assertEqual(["1 unknown code(s)", "block game:z"], got["problems"][:2])

    def test_a_run_says_what_it_does_not_compare_and_refuses_a_domain_without_a_reason(self):
        # Fails if the run compares a named domain, leaves the exception unsaid, gives it to a world whose
        # record names none, or boots on an entry without a reason.
        self.world("a.vcdbs")
        self.world("b.vcdbs")
        record = '{"uncounted":{"game":"torn column"},"columns":2,"blocks":{"game:rock":9},"blockEntities":{},"stacks":{}}'
        touch(os.path.join(self.worlds, "a.counts.json"), record)
        touch(os.path.join(self.worlds, "b.counts.json"), record.replace('"uncounted":{"game":"torn column"},', ''))
        got = self.run_cases(RUN_STUBS + r"""
$global:Fake = [pscustomobject]@{ Lines = @(); Text = (New-Report) }
Try-Case 'run' { Run-Worlds @('-Pack', $env:PACK) }
Set-Content (Join-Path $env:EXMOD_WORLDS 'b.counts.json') '{"uncounted":{"game":" "}}'
Try-Case 'bare' { Run-Worlds @('-Pack', $env:PACK) }
""", PACK=self.pack)
        self.assertIn("  counts not compared: game (torn column)", got["run"])
        self.assertEqual(1, sum("not compared" in line for line in got["run"]))
        self.assertIn("  blocks game:rock: 9 -> 5", got["run"])
        self.assertIn("threw: exmod worlds failed: b", got["run"])
        # one line: nothing was built or counted before the throw
        self.assertRegex(got["bare"], r"^threw: .*b\.counts\.json gives no reason for 'game'")

    def test_each_fault_fails_a_world_and_a_quiet_log_does_not(self):
        # Fails if any one of the log patterns, the unknown list, the missing report or the record is skipped.
        got = self.run_cases(r"""
$report = '{"columns":1,"blocks":{},"blockEntities":{},"stacks":{},"unknown":[]}' | ConvertFrom-Json
$unknown = '{"columns":1,"blocks":{},"blockEntities":{},"stacks":{},"unknown":["block iiex:a"]}' | ConvertFrom-Json
$record = '{"columns":2,"blocks":{},"blockEntities":{},"stacks":{}}' | ConvertFrom-Json
$lines = @{
  error = '1.1.2026 10:00:00 [Error] broke'
  server = '1.1.2026 10:00:00 [Server Fatal] broke'
  noblock = "1.1.2026 [Notification] Block entity with classname X at 1, 2, 3 has a block that is null or whose code is null o.O? Won't load this block entity!"
  init = '1.1.2026 [Notification] Exception thrown when trying to initialize a block entity @1, 2, 3: boom'
}
foreach ($k in $lines.Keys) { Try-Case $k { @(Get-WorldProblems @($lines[$k]) $report $null) } }
Try-Case 'unknown' { @(Get-WorldProblems @() $unknown $null) }
Try-Case 'noreport' { @(Get-WorldProblems @() $null $null) }
Try-Case 'differs' { @(Get-WorldProblems @() $report $record) }
Try-Case 'quiet' { @(Get-WorldProblems @('1.1.2026 [Notification] Error free', '1.1.2026 [Warning] minor') $report $null).Count }
""")
        for name in ("error", "server", "noblock", "init"):
            self.assertIn("1 error or discard line(s) in the log", got[name], name)
        self.assertEqual(["1 unknown code(s)", "block iiex:a"], got["unknown"])
        self.assertEqual("the server wrote no count report", got["noreport"])
        self.assertEqual(["1 count(s) differ from the record", "columns: 2 -> 1"], got["differs"])
        self.assertEqual(0, got["quiet"])

    def test_a_dry_run_builds_and_starts_nothing_and_says_what_it_would_compare(self):
        # Fails if -DryRun reaches the build or the server, or a present record reads as missing.
        self.world("a.vcdbs")
        self.world("b.vcdbs")
        touch(os.path.join(self.worlds, "a.counts.json"), "{}")
        got = self.run_cases(r"""
function Build-ScenarioLiveMod { throw 'built' }
function Invoke-WorldCount { throw 'booted' }
Try-Case 'dry' { @(& { Invoke-Worlds @('-DryRun','-Pack',$env:PACK) } *>&1 | ForEach-Object { "$_" }) }
Try-Case 'record' { @(& { Invoke-Worlds @('-DryRun','-Record') } *>&1 | ForEach-Object { "$_" }) }
""", PACK=self.pack)
        self.assertEqual("mods: exlib.zip, and the live mod", got["dry"][0])
        self.assertIn("a.vcdbs (compare with ", got["dry"][1])
        self.assertIn("b.vcdbs (missing ", got["dry"][2])
        self.assertEqual("mods: the built mods, and the live mod", got["record"][0])
        self.assertIn("b.vcdbs (write ", got["record"][2])
        self.assertFalse(os.path.exists(os.path.join(self.worlds, "b.counts.json")))

    def test_a_record_is_written_once_and_a_later_difference_fails(self):
        # Fails if -Record is not needed to write, overwrites a record, records a faulty world, or a world
        # without a record passes.
        self.world("a.vcdbs")
        got = self.run_cases(RUN_STUBS + r"""
$record = Join-Path $env:EXMOD_WORLDS 'a.counts.json'
$global:Fake = [pscustomobject]@{ Lines = @(); Text = (New-Report) }
Try-Case 'bare' { Run-Worlds @('-Pack', $env:PACK) }
$global:Fake = [pscustomobject]@{ Lines = @('x [Error] broke'); Text = (New-Report) }
Try-Case 'faulty' { Run-Worlds @('-Pack', $env:PACK, '-Record') }
Try-Case 'faultyRecorded' { Test-Path $record }
$global:Fake = [pscustomobject]@{ Lines = @(); Text = (New-Report) }
Try-Case 'record' { Run-Worlds @('-Pack', $env:PACK, '-Record') }
Try-Case 'again' { Run-Worlds @('-Pack', $env:PACK) }
$global:Fake = [pscustomobject]@{ Lines = @(); Text = (New-Report) -replace '"skipped":0', '"skipped":7' }
Try-Case 'rewrite' { $null = Run-Worlds @('-Pack', $env:PACK, '-Record'); (Get-Content $record -Raw | ConvertFrom-Json).skipped }
$global:Fake = [pscustomobject]@{ Lines = @(); Text = (New-Report -Rock 4) }
Try-Case 'differs' { Run-Worlds @('-Pack', $env:PACK, '-Record') }
Try-Case 'kept' { (Get-Content $record -Raw | ConvertFrom-Json).blocks.'game:rock' }
""", PACK=self.pack)
        self.assertIn("threw: exmod worlds failed: a", got["bare"])
        self.assertIn("threw: exmod worlds failed: a", got["faulty"])
        self.assertFalse(got["faultyRecorded"])
        self.assertIn("counted a mods 1 zips 1", got["record"])
        self.assertIn("1 world(s) ok", got["record"])
        self.assertIn("  ok", got["again"])
        self.assertEqual(0, got["rewrite"])
        self.assertIn("  blocks game:rock: 5 -> 4", got["differs"])
        self.assertIn("threw: exmod worlds failed: a", got["differs"])
        self.assertEqual(5, got["kept"])

    def test_one_failing_world_does_not_stop_the_others(self):
        # Fails if the run ends at the first failure or names only one.
        self.world("a.vcdbs")
        self.world("b.vcdbs")
        got = self.run_cases(RUN_STUBS + r"""
$global:Fake = [pscustomobject]@{ Lines = @(); Text = (New-Report -Unknown 'block iiex:a') }
Try-Case 'run' { Run-Worlds @('-Record') }
""")
        self.assertIn("threw: exmod worlds failed: a, b", got["run"])

    def test_a_named_loss_passes_its_world_and_any_other_fails_it(self):
        # Fails if the loss file is not read, excuses every unknown code, or excuses another world's.
        self.world("a.vcdbs")
        self.world("b.vcdbs")
        touch(os.path.join(self.worlds, "a.losses.json"), '{"block iwex:a": "older mod"}')
        got = self.run_cases(RUN_STUBS + r"""
$global:Fake = [pscustomobject]@{ Lines = @(); Text = (New-Report -Unknown 'block iwex:a') }
Try-Case 'named' { Run-Worlds @('-Record', '-World', 'a') }
Try-Case 'other' { Run-Worlds @('-Record', '-World', 'b') }
Try-Case 'both' { Run-Worlds @('-Record') }
$global:Fake = [pscustomobject]@{ Lines = @(); Text = (New-Report -Unknown 'block iwex:a', 'block iwex:b') }
Try-Case 'more' { Run-Worlds @('-World', 'a') }
""")
        self.assertIn("  expected loss: block iwex:a (older mod)", got["named"])
        self.assertIn("1 world(s) ok", got["named"])
        self.assertIn("threw: exmod worlds failed: b", got["other"])
        self.assertIn("threw: exmod worlds failed: b", got["both"])
        self.assertIn("  1 unknown code(s)", got["more"])
        self.assertIn("  block iwex:b", got["more"])
        self.assertIn("threw: exmod worlds failed: a", got["more"])

    def test_a_named_log_line_passes_and_any_other_still_fails(self):
        # Fails if a log loss is not read, excuses every faulting line, or one with no text excuses any.
        self.world("a.vcdbs")
        touch(os.path.join(self.worlds, "a.losses.json"), '{"log Discarding column.": "torn save", "log ": "none"}')
        got = self.run_cases(RUN_STUBS + r"""
$global:Fake = [pscustomobject]@{ Lines = @('1 [Error] Discarding column.'); Text = (New-Report) }
Try-Case 'named' { Run-Worlds @('-Record') }
$global:Fake = [pscustomobject]@{ Lines = @('1 [Error] Discarding column.', '2 [Error] broke'); Text = (New-Report) }
Try-Case 'more' { Run-Worlds @() }
""")
        self.assertIn("  expected log line: Discarding column. (torn save)", got["named"])
        self.assertIn("1 world(s) ok", got["named"])
        self.assertIn("  1 error or discard line(s) in the log", got["more"])
        self.assertIn("  2 [Error] broke", got["more"])
        self.assertIn("threw: exmod worlds failed: a", got["more"])

    def test_a_loss_without_a_reason_stops_the_run_before_any_server(self):
        # Fails if an empty reason is taken as one.
        self.world("a.vcdbs")
        touch(os.path.join(self.worlds, "a.losses.json"), '{"block iwex:a": " "}')
        got = self.run_cases(RUN_STUBS + r"""
$global:Fake = [pscustomobject]@{ Lines = @(); Text = (New-Report -Unknown 'block iwex:a') }
Try-Case 'run' { Run-Worlds @('-Record') }
""")
        self.assertIn("gives no reason for 'block iwex:a'", got["run"])
        self.assertNotIn("counted", got["run"])

    def test_a_run_boots_on_a_copy_and_leaves_the_save_as_it_was(self):
        # Fails if the server gets the save itself, a companion file or zip is left out, the copy stays
        # read-only, the count command is not sent, or the scratch folder outlives the run.
        save = self.world("a.vcdbs", text="original")
        self.world("a.vcdbs-wal", text="wal")
        os.chmod(save, stat.S_IRUSR)
        self.addCleanup(os.chmod, save, stat.S_IRUSR | stat.S_IWUSR)
        got = self.run_cases(r"""
function Lock-ExmodMemory { $null }
function Unlock-ExmodMemory { }
function Wait-ScratchServer { }
function Stop-ScratchServer { }
function Start-ScratchServer($Server) {
  $global:Booted = $Server
  $saves = Join-Path $Server.Data 'Saves'
  $global:Seen = [ordered]@{
    Files = @(Get-ChildItem $saves | Sort-Object Name).Name -join ','
    Mods = @(Get-ChildItem $Server.Mods | Sort-Object Name).Name -join ','
    Writable = -not (Get-Item (Join-Path $saves 'default.vcdbs')).IsReadOnly
    Save = (Get-Content (Join-Path $Server.Data 'serverconfig.json') -Raw | ConvertFrom-Json).WorldConfig.SaveFileLocation
  }
  Set-Content (Join-Path $saves 'default.vcdbs') 'ticked'
  $in = [pscustomobject]@{ Data = $Server.Data; Log = $Server.Log }
  $in | Add-Member -MemberType ScriptMethod -Name WriteLine -Value {
    param($line)
    $global:Seen.Command = $line
    New-Item -ItemType Directory -Force (Join-Path $this.Data 'probe'), (Split-Path $this.Log) | Out-Null
    Set-Content (Join-Path $this.Data 'probe/worldcounts.json') '{"columns":1}' -NoNewline
    Set-Content $this.Log '[probe] counts done: there'
  }
  $Server.Proc = [pscustomobject]@{ StandardInput = $in; HasExited = $false }
  $Server.Proc | Add-Member -MemberType ScriptMethod -Name Dispose -Value { }
  $Server.Proc | Add-Member -MemberType ScriptMethod -Name Kill -Value { param($tree) }
}
$save = @(Get-WorldSaves)[0]
$zips = @(Get-WorldPackZips $env:PACK)
Try-Case 'run' { $r = Invoke-WorldCount $save $zips @((Join-Path $RepoRoot 'live')) 'server' (Join-Path $RepoRoot 'keep') $false; @($r.Text, "$($r.Lines)") }
Try-Case 'seen' { $global:Seen }
Try-Case 'scratch' { Test-Path $global:Booted.Root }
""", PACK=self.pack)
        self.assertEqual(['{"columns":1}', "[probe] counts done: there"], got["run"])
        self.assertEqual("default.vcdbs,default.vcdbs-wal", got["seen"]["Files"])
        self.assertEqual("exlib.zip,exliblive", got["seen"]["Mods"])
        self.assertTrue(got["seen"]["Writable"])
        self.assertTrue(got["seen"]["Save"].endswith("data/Saves/default.vcdbs"), got["seen"]["Save"])
        self.assertTrue(got["seen"]["Save"].startswith(self.repo), got["seen"]["Save"])
        self.assertEqual("/exmod probe counts", got["seen"]["Command"])
        self.assertFalse(got["scratch"])
        with open(save) as f:
            self.assertEqual("original", f.read())
        with open(os.path.join(self.repo, "keep", "counts.json")) as f:
            self.assertEqual('{"columns":1}', f.read())


if __name__ == "__main__":
    unittest.main()
