"""Tests for Get-ExlibShapesRunDll and Build-ExlibShapes in exmod/shapes.ps1 and the file selection of
Invoke-Format in exmod/src.ps1, run through pwsh with `dotnet`, CSharpier and the game lookup stubbed;
skipped when no pwsh is found. Each test names the mutation it fails under."""

import os
import shutil
import subprocess
import tempfile
import unittest
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from exmod_harness import PWSH, exmod_env, exmod_script, touch  # noqa: E402

BUILD_HEAD = r"""
$dll = Join-Path $env:TEST_TMP 'tool/exlib-shapes.dll'
function Get-ShapesRoot { 'shapes' }
function Get-ExlibShapesDll { $dll }
function Test-ExlibShapesStale([string]$Dll, [string]$Game) { $true }
function dotnet { 'MSBuild output line'; $global:LASTEXITCODE = 0 }
"""

FORMAT_HEAD = r"""
$seen = Join-Path $env:TEST_TMP 'seen.txt'
function Get-ExmodSourceRoots { @($RepoRoot) }
function Resolve-CSharpier { { param([string]$Verb) $args | Add-Content -LiteralPath $seen; Add-Content -LiteralPath $seen -Value '--'; $global:LASTEXITCODE = 0 }.GetNewClosure() }
function dotnet { "A.csproj is using configuration from '/r/.editorconfig'."; 'Formatted 1 of 1 files.'; $global:LASTEXITCODE = 0 }
"""


@unittest.skipUnless(PWSH, "pwsh not found")
class ShapesDllTests(unittest.TestCase):
    def setUp(self):
        self.tmp = os.path.realpath(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.repo = os.path.join(self.tmp, "repo")
        touch(os.path.join(self.repo, "exmod.json"), "{}")

    def run_body(self, body):
        script = exmod_script(body)
        env = exmod_env(os.path.join(self.tmp, "local"), TEST_REPO=self.repo, TEST_TMP=self.tmp)
        out = subprocess.run([PWSH, "-NoProfile", "-NonInteractive", "-Command", script],
                             env=env, capture_output=True, text=True)
        self.assertEqual(0, out.returncode, out.stdout + out.stderr)
        return out.stdout.splitlines()

    def test_stale_tool_build_leaves_only_the_path_on_the_pipeline(self):
        # Fails if Build-ExlibShapes lets the dotnet build output reach the pipeline again (no `| Out-Host`).
        touch(os.path.join(self.tmp, "tool", "exlib-shapes.dll"), "tool")
        body = BUILD_HEAD + r"""
$r = @(Get-ExlibShapesRunDll 'game')
"count=$($r.Count)"
"value=$($r[-1])"
"""
        lines = self.run_body(body)
        self.assertIn("count=1", lines)
        self.assertIn("value=" + os.path.join(self.tmp, "tool", "exlib-shapes.dll"), lines)

    def format_calls(self, files):
        for rel in files:
            touch(os.path.join(self.repo, rel), "x")
        self.run_body(FORMAT_HEAD + "Invoke-Format @()")
        seen = os.path.join(self.tmp, "seen.txt")
        text = open(seen).read() if os.path.exists(seen) else ""
        return [c.splitlines() for c in text.split("--\n") if c]

    def test_format_hands_csharpier_c_files_only(self):
        # Fails if Invoke-Format passes a directory (or any non-.cs file) to CSharpier, which rewrites
        # Directory.Build.props and .csproj files under a repository-root source root.
        calls = self.format_calls(["Directory.Build.props", "A/A.csproj", "A/a.cs", "A/sub/b.cs", "A/obj/c.cs", "A/bin/d.cs"])
        given = sorted(os.path.relpath(p, self.repo).replace(os.sep, "/") for c in calls for p in c)
        self.assertEqual(["A/a.cs", "A/sub/b.cs"], given)

    def test_format_splits_a_long_file_list_into_calls(self):
        # Fails if the chunking is dropped (one call with every file) or loses a file at a chunk edge.
        calls = self.format_calls([f"A/f{i}.cs" for i in range(450)])
        self.assertEqual(3, len(calls))
        self.assertEqual(450, sum(len(c) for c in calls))
        self.assertTrue(all(len(c) <= 200 for c in calls))


if __name__ == "__main__":
    unittest.main()
