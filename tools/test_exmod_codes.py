"""Tests for the shipped-codes list in exmod/codes.ps1: the version a zip's name gives, what is added to the
list, the refusal of a pack while the last packed version is missing, the pack step, and the dump with the
server stubbed. Run through pwsh ($PWSH, PATH, or the nearest .dotnet/tools above the checkout) with
exmod_harness's prelude; skipped when no pwsh is found."""

import json
import os
import shutil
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

# Cake and the server: Invoke-CakeTarget leaves the zips $global:Packs names, Invoke-CodesDump returns
# $global:Names.
PACK_STUBS = r"""
$global:Ran = @()
$global:Names = @('block iiex:a', 'item iiex:b')
$global:Packs = @('iiex_0.7.0.zip')
function Invoke-CakeTarget($Target, $Configuration) {
  $global:Ran += 'cake'
  $dir = Join-Path $RepoRoot 'dist/Releases/1.22.0'
  Remove-Item -Recurse -Force (Join-Path $RepoRoot 'dist') -ErrorAction SilentlyContinue
  New-Item -ItemType Directory -Force $dir | Out-Null
  foreach ($zip in $global:Packs) { Set-Content (Join-Path $dir $zip) 'z' }
}
function Invoke-CodesDump($Zips, $Version) {
  $global:Ran += "dump $(@($Zips).Name -join ',')"
  return $global:Names
}
function Run-Pack([string[]]$Argv) {
  $out = & { try { Invoke-Pack $Argv } catch { "threw: $($_.Exception.Message)" } } *>&1
  return @($out | ForEach-Object { "$_" })
}
"""


@unittest.skipUnless(PWSH, "pwsh not found")
class CodesTests(unittest.TestCase):
    def setUp(self):
        self.tmp = os.path.realpath(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.repo = os.path.join(self.tmp, "checkout")
        self.now = os.path.join(self.repo, "list", "now.txt")
        self.gone = os.path.join(self.repo, "list", "gone.txt")
        self.manifest(shippedCodes=["list/now.txt", "list/gone.txt"])

    def manifest(self, **keys):
        touch(os.path.join(self.repo, "exmod.json"), json.dumps({"mods": {"iiex": {"path": "mods/iiex"}}, **keys}))

    def read(self, path):
        with open(path, newline="") as f:
            return f.read()

    def run_cases(self, body):
        script = exmod_script(TRY_CASE + body + "\nConvertTo-Json -Compress -Depth 6 -InputObject $global:CaseOut")
        out = subprocess.run([PWSH, "-NoProfile", "-NonInteractive", "-Command", script],
                             env=exmod_env(os.path.join(self.repo, "local"), TEST_REPO=self.repo, HOME=self.repo),
                             capture_output=True, text=True, timeout=120)
        if out.returncode != 0 and not out.stdout.strip():
            raise AssertionError(f"pwsh failed ({out.returncode}): {out.stderr}")
        return json.loads(out.stdout.strip().splitlines()[-1])

    def test_a_zip_name_gives_its_mod_and_version(self):
        # Fails if a game-version suffix is read as part of the version, a pre-release is cut off, or the
        # harness bundle counts as a mod.
        got = self.run_cases(r"""
foreach ($n in 'iiex_0.7.0.zip', 'iiex_0.7.0-preview.6.zip', 'exlib_0.8.5_1.21.0.zip', 'exlib-testing_0.8.4.zip') {
  Try-Case $n { "$(Get-ZipModVersion $n)" }
}
""")
        self.assertEqual({"iiex_0.7.0.zip": "iiex 0.7.0", "iiex_0.7.0-preview.6.zip": "iiex 0.7.0-preview.6",
                          "exlib_0.8.5_1.21.0.zip": "exlib 0.8.5", "exlib-testing_0.8.4.zip": ""}, got)

    def test_names_no_file_holds_are_added_to_the_first_with_their_version(self):
        # Fails if a name of the second file is added again, a held line is dropped, a version is marked
        # twice, or the file is not sorted with the versions first.
        touch(self.now, "# iiex 0.1.0\nblock iiex:m\n")
        touch(self.gone, "block iiex:old\n")
        got = self.run_cases(r"""
$files = @(Get-ShippedCodeFiles)
$names = @('item iiex:z', 'block iiex:old', 'block iiex:B', 'block iiex:m', 'block iiex:a', 'block iiex:a')
Try-Case 'added' { Add-ShippedNames $files @('iiex 0.2.0', 'iiex 0.1.0') $names }
Try-Case 'again' { Add-ShippedNames $files @('iiex 0.2.0') $names }
""")
        self.assertEqual({"added": 3, "again": 0}, got)
        self.assertEqual("# iiex 0.1.0\n# iiex 0.2.0\nblock iiex:B\nblock iiex:a\nblock iiex:m\nitem iiex:z\n",
                         self.read(self.now))
        self.assertEqual("block iiex:old\n", self.read(self.gone))

    def test_a_pack_adds_the_names_of_what_it_packed(self):
        # Fails if the pack step is not run, or reads something other than the zips just packed.
        got = self.run_cases(PACK_STUBS + r"""
Try-Case 'pack' { Run-Pack @() }
Try-Case 'ran' { $global:Ran }
""")
        self.assertEqual(["cake", "dump iiex_0.7.0.zip"], got["ran"])
        self.assertEqual("# iiex 0.7.0\nblock iiex:a\nitem iiex:b\n", self.read(self.now))

    def test_a_pack_is_refused_while_the_last_packed_version_is_missing(self):
        # Fails if nothing is checked, the check comes after the build, another version's line passes, or
        # a listed version still refuses.
        touch(os.path.join(self.repo, "dist", "Releases", "1.22.0", "iiex_0.6.0.zip"), "z")
        touch(os.path.join(self.repo, "dist", "Releases", "1.21.0", "iiex_0.5.0_1.21.0.zip"), "z")
        touch(self.now, "# iiex 0.6.0-preview.1\nblock iiex:m\n")
        got = self.run_cases(PACK_STUBS + r"""
Try-Case 'refused' { Run-Pack @() }
Try-Case 'ran' { @($global:Ran).Count }
Add-Content $env:TEST_REPO/list/now.txt '# iiex 0.6.0'
Try-Case 'passed' { $null = Run-Pack @(); $global:Ran }
""")
        self.assertIn("iiex 0.6.0, packed before, is not in ", str(got["refused"]))
        self.assertIn("exmod codes -Pack ", str(got["refused"]))
        self.assertEqual(0, got["ran"])
        self.assertEqual(["cake", "dump iiex_0.7.0.zip"], got["passed"])

    def test_a_debug_pack_and_a_repository_without_a_list_add_nothing(self):
        # Fails if a Debug pack is taken as handed out, or a manifest without the key needs a list.
        touch(os.path.join(self.repo, "dist", "Releases", "1.22.0", "iiex_0.6.0.zip"), "z")
        got = self.run_cases(PACK_STUBS + r"""
Try-Case 'debug' { $null = Run-Pack @('-Configuration', 'Debug'); $global:Ran }
""")
        self.assertEqual("cake", got["debug"])
        self.assertFalse(os.path.exists(self.now))
        self.manifest()
        got = self.run_cases(PACK_STUBS + r"""
Try-Case 'none' { $null = Run-Pack @(); $global:Ran }
""")
        self.assertEqual("cake", got["none"])
        self.assertFalse(os.path.exists(self.now))

    def test_the_verb_adds_a_folders_names_and_a_dry_run_starts_nothing(self):
        # Fails if -Pack is not read, -DryRun reaches the server, or a listing of nothing is taken.
        pack = os.path.join(self.tmp, "pack")
        touch(os.path.join(pack, "iiex_0.7.0-preview.6.zip"), "z")
        touch(os.path.join(pack, "notes.zip"), "z")
        got = self.run_cases(PACK_STUBS + rf"""
Try-Case 'dry' {{ $null = & {{ Invoke-Codes @('-Pack', '{pack}', '-DryRun') }} *>&1; @($global:Ran).Count }}
Try-Case 'run' {{ $null = & {{ Invoke-Codes @('-Pack', '{pack}') }} *>&1; $global:Ran }}
$global:Names = @()
Try-Case 'empty' {{ Invoke-Codes @('-Pack', '{pack}') }}
""")
        self.assertEqual(0, got["dry"])
        self.assertEqual("dump iiex_0.7.0-preview.6.zip", got["run"])
        self.assertEqual("error: The server listed no codes.", got["empty"])
        self.assertTrue(self.read(self.now).startswith("# iiex 0.7.0-preview.6\n"))

    def test_the_dump_boots_the_zips_with_the_dependencies_they_lack(self):
        # Fails if a zip is left out, a dependency the zips hold is loaded twice or a missing one not at
        # all, another command is sent, or a server that lists nothing passes.
        pack = os.path.join(self.tmp, "pack")
        touch(os.path.join(pack, "iiex_0.7.0.zip"), "z")
        touch(os.path.join(pack, "exlib_0.8.5.zip"), "z")
        for mod in ("live", "exlib", "other"):
            touch(os.path.join(self.repo, mod, "modinfo.json"), json.dumps({"modid": mod}))
        got = self.run_cases(rf"""
function Build-ScenarioLiveMod {{ Join-Path $RepoRoot 'live' }}
function Resolve-SmokeServer {{ 'server' }}
function Resolve-DependencyMods {{
  foreach ($id in 'exlib', 'other') {{ [pscustomobject]@{{ Id = $id; Path = (Join-Path $RepoRoot $id) }} }}
}}
function Lock-ExmodMemory {{ $null }}
function Unlock-ExmodMemory {{ }}
function Wait-ScratchServer {{ }}
function Stop-ScratchServer {{ }}
$global:Listing = $true
function Start-ScratchServer($Server) {{
  $global:Seen = [ordered]@{{ Mods = @(Get-ChildItem $Server.Mods | Sort-Object Name).Name -join ',' }}
  $in = [pscustomobject]@{{ Data = $Server.Data; Log = $Server.Log }}
  $in | Add-Member -MemberType ScriptMethod -Name WriteLine -Value {{
    param($line)
    $global:Seen.Command = $line
    New-Item -ItemType Directory -Force (Join-Path $this.Data 'probe'), (Split-Path $this.Log) | Out-Null
    if ($global:Listing) {{ Set-Content (Join-Path $this.Data 'probe/codes.txt') "block iiex:a`nitem iiex:b" }}
    Set-Content $this.Log $(if ($global:Listing) {{ '[probe] codes done: there' }} else {{ 'x [Error] [probe] codes failed: no list' }})
  }}
  $Server.Proc = [pscustomobject]@{{ StandardInput = $in; HasExited = $false }}
  $Server.Proc | Add-Member -MemberType ScriptMethod -Name Dispose -Value {{ }}
  $Server.Proc | Add-Member -MemberType ScriptMethod -Name Kill -Value {{ param($tree) }}
}}
$zips = @(Get-WorldPackZips '{pack}')
Try-Case 'names' {{ @(Invoke-CodesDump $zips '1.22') }}
Try-Case 'seen' {{ $global:Seen }}
$global:Listing = $false
Try-Case 'silent' {{ Invoke-CodesDump $zips '1.22' }}
""")
        self.assertEqual(["block iiex:a", "item iiex:b"], got["names"])
        self.assertEqual("exlib_0.8.5.zip,iiex_0.7.0.zip,live,other", got["seen"]["Mods"])
        self.assertEqual("/exmod probe codes", got["seen"]["Command"])
        self.assertIn("The server listed no codes.", got["silent"])
        self.assertIn("x [Error] [probe] codes failed: no list", got["silent"])


if __name__ == "__main__":
    unittest.main()
