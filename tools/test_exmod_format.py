"""Tests for the dotnet format pass of `exmod format` (Invoke-DotnetFormatWhitespace in src.ps1), against a
`dotnet` function that stands in for the tool. Run through pwsh ($PWSH, PATH, or the checkout's .dotnet/tools);
skipped when no pwsh is found."""

import os
import shutil
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from exmod_harness import PWSH, exmod_env, exmod_script, touch  # noqa: E402

CONFIG_LINE = "Project C#.csproj is using configuration from '/repo/.editorconfig'."


def fake_dotnet(*lines, code=0):
    """A `dotnet` function that prints `lines` and exits `code`; every call adds a line to $env:TEST_CALLS."""
    body = "; ".join("'" + line.replace("'", "''") + "'" for line in lines)
    return (f"function dotnet {{ Add-Content $env:TEST_CALLS ($args -join ' '); {body}; "
            f"$global:LASTEXITCODE = {code} }}\n")


@unittest.skipUnless(PWSH, "pwsh not found")
class DotnetFormatPassTests(unittest.TestCase):
    def setUp(self):
        self.tmp = os.path.realpath(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.repo = os.path.join(self.tmp, "repo")
        touch(os.path.join(self.repo, "exmod.json"), "{}")
        self.src = os.path.join(self.repo, "src")
        self.calls = os.path.join(self.tmp, "calls.txt")

    def source(self, text="class A {\n}\n"):
        touch(os.path.join(self.src, "A.cs"), text)

    def run_pass(self, fake):
        env = exmod_env(os.path.join(self.tmp, "local"), TEST_REPO=self.repo, TEST_CALLS=self.calls)
        proc = subprocess.run([PWSH, "-NoProfile", "-NonInteractive", "-Command",
                               exmod_script(fake + f"Invoke-DotnetFormatWhitespace '{self.src}'")],
                              env=env, capture_output=True, text=True, timeout=60)
        return proc.returncode, proc.stdout + proc.stderr

    def call_count(self):
        return len(open(self.calls).read().split("\n")) - 1 if os.path.exists(self.calls) else 0

    def test_a_report_with_files_formatted_passes(self):
        # Fails if a throw is added for a pass that formatted files.
        self.source()
        code, out = self.run_pass(fake_dotnet(CONFIG_LINE, "Formatted 3 of 5 files."))
        self.assertEqual(0, code, out)
        self.assertIn("Formatted 3 of 5 files.", out)

    def test_a_pass_that_read_no_editorconfig_fails_after_one_retry(self):
        # Fails if the missing .editorconfig line is not checked, or the retry is dropped.
        self.source()
        code, out = self.run_pass(fake_dotnet("Formatted 3 of 5 files."))
        self.assertNotEqual(0, code, out)
        self.assertIn("read no .editorconfig", out)
        self.assertEqual(2, self.call_count(), out)

    def test_a_pass_that_loads_no_file_fails(self):
        # Fails if a summary of zero files is accepted.
        self.source()
        code, out = self.run_pass(fake_dotnet(CONFIG_LINE, "Formatted 0 of 0 files."))
        self.assertNotEqual(0, code, out)
        self.assertIn("loaded no file", out)

    def test_a_pass_with_no_summary_fails(self):
        # Fails if a report without a formatted-files line is accepted.
        self.source()
        code, out = self.run_pass(fake_dotnet(CONFIG_LINE))
        self.assertNotEqual(0, code, out)
        self.assertIn("loaded no file", out)

    def test_a_pass_that_changes_nothing_while_a_lone_brace_stands_fails(self):
        # Fails if the Allman check after the pass is removed.
        self.source("class A\n{\n}\n")
        code, out = self.run_pass(fake_dotnet(CONFIG_LINE, "Formatted 0 of 5 files."))
        self.assertNotEqual(0, code, out)
        self.assertIn("changed nothing", out)

    def test_a_pass_that_changes_nothing_in_a_braceless_directory_passes(self):
        # Fails if a zero-change pass is rejected without looking for a lone brace.
        self.source("using System;\n")
        code, out = self.run_pass(fake_dotnet(CONFIG_LINE, "Formatted 0 of 5 files."))
        self.assertEqual(0, code, out)

    def test_a_non_zero_exit_fails_with_the_report(self):
        # Fails if the exit code is not checked.
        self.source()
        code, out = self.run_pass(fake_dotnet(CONFIG_LINE, "Formatted 3 of 5 files.", "boom", code=3))
        self.assertNotEqual(0, code, out)
        self.assertIn("exited 3", out)
        self.assertIn("boom", out)

    def test_a_directory_without_csharp_files_is_not_formatted(self):
        # Fails if the directory is handed to dotnet format regardless.
        touch(os.path.join(self.src, "readme.md"), "x")
        code, out = self.run_pass(fake_dotnet("unreached"))
        self.assertEqual(0, code, out)
        self.assertEqual(0, self.call_count(), out)


if __name__ == "__main__":
    unittest.main()
