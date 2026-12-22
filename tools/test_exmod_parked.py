"""Tests for the parked-setups list in `exmod test` (Get-ExmodParked in exmod.ps1, the filter site and the Parked line in
exmod/src.ps1): the filter every unit gets, the Parked line and the census path. Each case runs Invoke-Test on the Repo of
test_exmod_affected with EXMOD_PARKED naming a list. Run through pwsh; skipped when none is found."""

import hashlib
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from exmod_harness import PWSH, touch  # noqa: E402
from test_exmod_affected import DOTNET, Repo  # noqa: E402

BELT = "belt lathe: belt-a pulley-b\n"
TERMS = r"DisplayName!~row: {0}\)&DisplayName!~row: {0}/&DisplayName!~row: {0}@"
BELT_TERMS = TERMS.format("belt-a") + "&" + TERMS.format("pulley-b")

# DOTNET with no test behind a filter of setup rows.
NO_ROWS = DOTNET.replace('print("Passed!', '''if "(DisplayName~row: " in " ".join(a):
    print("No test matches the given testcase filter `" + a[a.index("--filter") + 1] + "` in /x/A.Tests.dll")
    sys.exit(0)
print("Passed!''')


@unittest.skipUnless(PWSH, "pwsh not available")
class ParkedTests(unittest.TestCase):
    def repo(self, parked, **kw):
        r = Repo(**kw)
        self.addCleanup(r.close)
        self.list = os.path.join(r.dir.name, "parked.txt")
        touch(self.list, parked)
        r.env["EXMOD_PARKED"] = self.list
        return r

    def test_a_filter_run_is_wrapped_and_excludes_each_parked_setup_by_its_row_terms(self):
        # Fails when the filter is passed unwrapped (the exclusion then binds to the last `|` term only) or the
        # parentheses are dropped, and when the Parked line is not printed.
        r = self.repo("# held\n" + BELT)
        out, runs = r.run("'-Filter', 'FullyQualifiedName~X|FullyQualifiedName~Y'")
        self.assertEqual(1, len(runs), out)
        argv = runs[0]
        self.assertEqual("(FullyQualifiedName~X|FullyQualifiedName~Y)&" + BELT_TERMS, argv[argv.index("--filter") + 1])
        self.assertIn(f"Parked: 2 setup(s) of 1 feature(s) not run ({self.list})", out)

    def test_an_unfiltered_run_excludes_the_parked_setups_alone_and_a_partition_wraps_its_own_filter(self):
        # Fails when a partitioned unit's PartFilter is left unwrapped (only $filter is wrapped) or an unfiltered,
        # unpartitioned run gets no exclusion.
        r = self.repo(BELT)
        out, runs = r.run("'-AcceptDrop'")
        self.assertEqual(BELT_TERMS, runs[0][runs[0].index("--filter") + 1], out)
        parts = {"partitions": {"A.Tests": {"parts": [{"name": "one", "filter": "FullyQualifiedName~.One."}, {"name": "rest"}]}}}
        r = self.repo(BELT, manifest=parts)
        out, runs = r.run("'-AcceptDrop'")
        filters = sorted(a[a.index("--filter") + 1] for a in runs)
        self.assertEqual(2, len(filters), out)
        self.assertTrue(all(f.endswith("&" + BELT_TERMS) for f in filters), filters)
        self.assertTrue(any(f.startswith("(FullyQualifiedName~.One.)&") for f in filters), filters)

    def test_a_partition_of_parked_setups_alone_passes_and_one_naming_another_setup_fails(self):
        # Fails when a partition whose setups are all parked is red for having no test, or when an empty partition
        # passes while it names a setup that is not parked.
        for row, passes in (("pulley-b", True), ("gone", False)):
            rows = f"DisplayName~row: belt-a|DisplayName~row: {row}"
            r = self.repo(BELT, manifest={"partitions": {"A.Tests": {"parts": [{"name": "setups", "filter": rows}, {"name": "rest"}]}}})
            touch(r.stub, NO_ROWS)
            os.chmod(r.stub, 0o755)
            out, runs = r.run("'-AcceptDrop'")
            self.assertEqual(2, len(runs), out)
            self.assertRegex(out, r"setups\s+every setup parked" if passes else r"setups\s+NO TEST SUMMARY")
            self.assertEqual(not passes, "threw:" in out, out)

    def test_no_parked_setup_leaves_the_filter_as_given_and_prints_no_parked_line(self):
        # Fails when the Parked line prints unconditionally or the filter is wrapped with nothing to add.
        r = self.repo("")
        r.env["EXMOD_PARKED"] = "/dev/null"
        out, runs = r.run("'-Filter', 'FullyQualifiedName~X'")
        self.assertEqual("FullyQualifiedName~X", runs[0][runs[0].index("--filter") + 1], out)
        self.assertNotIn("Parked:", out)

    def test_an_unfiltered_run_with_ids_parked_keeps_its_census_under_the_parked_set_name(self):
        # Fails when the census is written to the plain <branch>.json.
        r = self.repo("belt lathe: pulley-b belt-a\n")
        r.commit()
        out, _ = r.run("'-AcceptDrop'")
        digest = hashlib.sha1(b"belt-a pulley-b").hexdigest()[:8]
        census = os.path.join(r.root, ".exmod", "census")
        self.assertEqual([f"dev-parked-{digest}.json"], os.listdir(census), out)

    def test_a_line_that_does_not_parse_is_ignored_with_one_warning(self):
        # Fails when a malformed line parks its words or is dropped without the warning.
        r = self.repo("Belt lathe: x\n" + BELT)
        out, runs = r.run("'-Filter', 'F'")
        self.assertIn(f"Parked: line 1 of {self.list} ignored", out)
        self.assertEqual(1, out.count("ignored"), out)
        self.assertEqual("(F)&" + BELT_TERMS, runs[0][runs[0].index("--filter") + 1])

    def test_a_row_id_excludes_its_one_row_and_no_setup_terms(self):
        # Fails when a row id gets the three setup terms (excluding every row of the setup) or its `\\)` term is dropped.
        r = self.repo("steam power: steam-power@a,b\n")
        out, runs = r.run("'-Filter', 'F'")
        self.assertEqual(r"(F)&DisplayName!~row: steam-power@a,b\)", runs[0][runs[0].index("--filter") + 1], out)

    def test_a_variant_id_excludes_its_one_row(self):
        # Fails when the id pattern refuses `/<variant>`, or the variant id gets the three setup terms.
        r = self.repo("boilers later: hand-cast/lumped\n")
        out, runs = r.run("'-Filter', 'F'")
        self.assertNotIn("ignored", out)
        self.assertEqual(r"(F)&DisplayName!~row: hand-cast/lumped\)", runs[0][runs[0].index("--filter") + 1], out)

    def test_a_line_mixing_setup_and_row_ids_parses(self):
        # Fails when the id pattern accepts only plain setup ids, so the line is ignored.
        r = self.repo("steam power: belt-a steam-power@a,b\n")
        out, runs = r.run("'-Filter', 'F'")
        self.assertNotIn("ignored", out)
        self.assertEqual("(F)&" + TERMS.format("belt-a") + r"&DisplayName!~row: steam-power@a,b\)", runs[0][runs[0].index("--filter") + 1], out)

    def test_a_malformed_row_id_makes_the_line_ignored(self):
        # Fails when the order part may be empty or hold upper case or a trailing comma.
        for bad in ("x@", "x@A", "x@a,"):
            with self.subTest(bad=bad):
                r = self.repo(f"steam power: {bad}\n" + BELT)
                out, runs = r.run("'-Filter', 'F'")
                self.assertIn(f"Parked: line 1 of {self.list} ignored", out)
                self.assertEqual("(F)&" + BELT_TERMS, runs[0][runs[0].index("--filter") + 1], out)


if __name__ == "__main__":
    unittest.main()
