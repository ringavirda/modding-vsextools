"""Tests for the shards of a heavy `exmod test -Filter` run in exmod/src.ps1: the split of the listed test methods by
recorded seconds or count, the shard hosts and the merge of their results, counts and per-test files into one run.
Run through pwsh; skipped when none is found."""

import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from exmod_harness import PWSH, exmod_env, exmod_script, touch  # noqa: E402

TESTS = ["Mod.Tests.Law.A", "Mod.Tests.Law.B", "Mod.Tests.Law.C", "Mod.Tests.Law.D", "Mod.Tests.Law.E",
         "Mod.Tests.Rows.Case(row: a)", "Mod.Tests.Rows.Case(row: b)", "Mod.Tests.Rows.Case(row: c)",
         "Mod.Tests.Rows.Other", "Mod.Tests.Lone.Only"]

# A dotnet that knows TESTS (display names; a name's fully qualified name is the part before `(`). `vstest <dll>
# --ListFullyQualifiedTests --ListTestsTargetPath:<file> [--TestCaseFilter:<f>]` writes the distinct fully qualified
# names the filter selects, appending its argv to TEST_LISTS; TEST_LIST_FAIL makes it exit 1 writing nothing.
# `test ... [--filter <f>]` evaluates f (terms <Property>[!]~|=<value>, `\` escapes, `&`, `|` and parentheses), appends
# its argv to TEST_ARGV, writes the trx its logger names (every test 1 s) and prints the VSTest summary, failing the
# test TEST_FAIL names. `vstest <dll> --TestCaseFilter:<f> --ResultsDirectory:<d> --logger:trx;LogFileName=<n>` runs the
# same way, appending {argv, cwd, game, docs} (VINTAGE_STORY and EXDOCS_ROOT) to TEST_REMOTE instead. A run whose
# filter contains TEST_DIE prints an aborted host and exits 1 with no summary; one whose filter contains TEST_NOMATCH
# prints dotnet's no-match line and exits 0; one whose filter contains TEST_SLOW appends its pid to TEST_PIDS and
# sleeps 60 s first; one whose filter contains the needle of TEST_DELAY (`<needle>:<seconds>`) sleeps that long first.
STUB = r'''#!/usr/bin/env python3
import json, os, sys, time
tests = %r
a = sys.argv[1:]

def parse(f):
    pos = [0]
    def peek():
        return f[pos[0]] if pos[0] < len(f) else ""
    def term():
        if peek() == "(":
            pos[0] += 1
            e = alt()
            pos[0] += 1
            return e
        i = pos[0]
        while f[pos[0]] not in "!~=":
            pos[0] += 1
        prop = f[i:pos[0]]
        neg = peek() == "!"
        if neg:
            pos[0] += 1
        op = peek()
        pos[0] += 1
        v = ""
        while pos[0] < len(f) and f[pos[0]] not in "&|)":
            if f[pos[0]] == "\\":
                pos[0] += 1
            v += f[pos[0]]
            pos[0] += 1
        def m(n):
            text = n if prop == "DisplayName" else n.split("(")[0]
            hit = (v.lower() in text.lower()) if op == "~" else text == v
            return hit != neg
        return m
    def conj():
        parts = [term()]
        while peek() == "&":
            pos[0] += 1
            parts.append(term())
        return lambda n: all(p(n) for p in parts)
    def alt():
        parts = [conj()]
        while peek() == "|":
            pos[0] += 1
            parts.append(conj())
        return lambda n: any(p(n) for p in parts)
    return alt()

def select(f):
    return [n for n in tests if not f or parse(f)(n)]

def opt(prefix):
    return ([x[len(prefix):] for x in a if x.startswith(prefix)] or [""])[0]

if a[:1] == ["vstest"] and "--ListFullyQualifiedTests" not in a:
    f, rd, lg = opt("--TestCaseFilter:"), opt("--ResultsDirectory:"), opt("--logger:trx;LogFileName=")
    open(os.environ["TEST_REMOTE"], "a").write(json.dumps({"argv": a, "cwd": os.getcwd(), "game": os.environ.get("VINTAGE_STORY"),
                                                          "docs": os.environ.get("EXDOCS_ROOT")}) + "\n")
elif a[:1] == ["vstest"]:
    open(os.environ["TEST_LISTS"], "a").write(json.dumps(a) + "\n")
    if os.environ.get("TEST_LIST_FAIL"):
        print("listing failed")
        sys.exit(1)
    target = [x.split(":", 1)[1] for x in a if x.startswith("--ListTestsTargetPath:")][0]
    f = ([x.split(":", 1)[1] for x in a if x.startswith("--TestCaseFilter:")] or [""])[0]
    names = []
    for n in select(f):
        if n.split("(")[0] not in names:
            names.append(n.split("(")[0])
    open(target, "w").write("".join(n + "\n" for n in names))
    sys.exit(0)
elif a[:1] != ["test"]:
    sys.exit(0)
else:
    f = a[a.index("--filter") + 1] if "--filter" in a else ""
    rd = a[a.index("--results-directory") + 1] if "--results-directory" in a else ""
    lg = opt("trx;LogFileName=")
    open(os.environ["TEST_ARGV"], "a").write(json.dumps(a) + "\n")
if os.environ.get("TEST_SLOW") and os.environ["TEST_SLOW"] in f:
    open(os.environ["TEST_PIDS"], "a").write("%%d\n" %% os.getpid())
    time.sleep(60)
if os.environ.get("TEST_DELAY") and os.environ["TEST_DELAY"].split(":")[0] in f:
    time.sleep(float(os.environ["TEST_DELAY"].split(":")[1]))
if os.environ.get("TEST_DIE") and os.environ["TEST_DIE"] in f:
    print("The active test run was aborted. Reason: Test host process crashed")
    sys.exit(1)
if os.environ.get("TEST_NOMATCH") and os.environ["TEST_NOMATCH"] in f:
    print("No test matches the given testcase filter `%%s` in a.dll" %% f)
    sys.exit(0)
hit = select(f)
bad = [n for n in hit if n == os.environ.get("TEST_FAIL")]
if lg:
    os.makedirs(rd, exist_ok=True)
    ns = "http://microsoft.com/schemas/VisualStudio/TeamTest/2010"
    with open(os.path.join(rd, lg), "w") as t:
        t.write('<?xml version="1.0" encoding="UTF-8"?><TestRun xmlns="%%s"><Results>' %% ns)
        for i, n in enumerate(hit):
            t.write('<UnitTestResult testId="t%%d" duration="00:00:01.0000000" outcome="%%s"/>' %% (i, "Failed" if n in bad else "Passed"))
        t.write("</Results><TestDefinitions>")
        for i, n in enumerate(hit):
            t.write('<UnitTest name="%%s" id="t%%d"><TestMethod className="%%s" name="x"/></UnitTest>' %% (n, i, n.split("(")[0].rsplit(".", 1)[0]))
        t.write("</TestDefinitions></TestRun>")
for b in bad:
    print("  Failed %%s [1 ms]" %% b)
    print("  Error Message:")
    print("   boom")
print("%%s!  - Failed: %%d, Passed: %%d, Skipped: 0, Total: %%d" %% ("Failed" if bad else "Passed", len(bad), len(hit) - len(bad), len(hit)))
sys.exit(1 if bad else 0)
''' % (TESTS,)

RUN = r"""
function Resolve-DotnetHost { $env:TEST_STUB }
function Get-ExmodTestProjects {
  [ordered]@{ a = [pscustomobject]@{ Project = 'A.Tests'; Proj = 'a.csproj'; Series = @('1.22') } }
}
%s
try { Invoke-Test (@('1.22') + @(%s)) } catch { Write-Host "threw: $_" }
"""


def tsv(rows):
    """The text of a per-test file: rows of (seconds, class, display name), all passed."""
    return "".join(f"Passed\t{s:.3f}\t{c}\t{d}\n" for s, c, d in rows)


class Run:
    """One stubbed `exmod test` run: out, runs (argv of each test host), lists (argv of each listing), records (the
    run log's rows) and times (the per-test file names of the run, by run directory). `prepare(dir, repo)` runs
    once the repository and the dotnet stub exist and returns more environment; `inspect(dir, repo)` runs after
    the run, before the folders go, and its value is `found`."""

    def __init__(self, args, env_extra=None, body="", times=None, heavy=True, prepare=None, inspect=None):
        assert PWSH
        with tempfile.TemporaryDirectory() as d:
            repo = os.path.join(d, "repo")
            touch(os.path.join(repo, "exmod.json"), "{}")
            stub = os.path.join(d, "dotnet")
            touch(stub, STUB)
            os.chmod(stub, os.stat(stub).st_mode | stat.S_IEXEC)
            store = os.path.join(d, "times")
            for run_id, (age, files) in (times or {}).items():
                for name, rows in files.items():
                    touch(os.path.join(store, run_id, name), tsv(rows))
                os.utime(os.path.join(store, run_id), (1_000_000 + age, 1_000_000 + age))
            extra = prepare(d, repo) if prepare else {}
            argv = os.path.join(d, "argv.log")
            lists = os.path.join(d, "lists.log")
            env = exmod_env(os.path.join(d, "local"), TEST_REPO=repo, TEST_STUB=stub, TEST_ARGV=argv, TEST_LISTS=lists,
                            EXMOD_TIMES_DIR=store, EXMOD_RUN_ID="shardrun", EXMOD_PARKED=os.devnull,
                            **({"EXMOD_HEAVY": "1"} if heavy else {}), **extra, **(env_extra or {}))
            done = subprocess.run([PWSH, "-NoProfile", "-NonInteractive", "-Command",
                                   exmod_script(RUN % (body, args))], env=env, capture_output=True, text=True)
            self.out = done.stdout + done.stderr
            self.runs = self._lines(argv)
            self.lists = self._lines(lists)
            self.records = self._lines(env["EXMOD_RUN_LOG"])
            here = os.path.join(store, "shardrun")
            self.files = sorted(os.listdir(here)) if os.path.isdir(here) else []
            self.found = inspect(d, repo) if inspect else None

    @staticmethod
    def _lines(path):
        if not os.path.exists(path):
            return []
        with open(path) as f:
            return [json.loads(line) for line in f if line.strip()]

    def filters(self):
        return [a[a.index("--filter") + 1] if "--filter" in a else "" for a in self.runs]


def split(names, seconds, count):
    """The shards Split-ExmodTestShards makes, as a list of (names, seconds), and the By of the first."""
    body = ("$s = @{}; " + "".join(f"$s['{k}'] = {v}; " for k, v in seconds.items())
            + f"$r = Split-ExmodTestShards @({', '.join(repr(n) for n in names)}) $s {count}; "
            + "foreach ($x in $r) { Write-Host \"SHARD $($x.Seconds)|$($x.By)|$($x.Names -join ',')\" }; return")
    out = Run("", body=body).out
    rows = [line[len("SHARD "):].split("|") for line in out.splitlines() if line.startswith("SHARD ")]
    return [(r[2].split(","), float(r[0])) for r in rows], ({r[1] for r in rows} or {None}).pop()


@unittest.skipUnless(PWSH, "pwsh not found")
@unittest.skipIf(sys.platform == "win32", "the dotnet stub is a shell script")
class SplitTests(unittest.TestCase):
    def test_tests_go_heaviest_first_to_the_lightest_shard_by_recorded_seconds(self):
        # Fails when the weights are dropped for a count (3 and 3 by name) or the heaviest-first order is lost.
        names = [f"M.T.Law.{x}" for x in "ABCDEF"]
        shards, by = split(names, dict(zip(names, [10, 8, 6, 5, 4, 3])), 2)
        self.assertEqual("recorded seconds", by)
        self.assertEqual([(["M.T.Law.A", "M.T.Law.D", "M.T.Law.F"], 18.0), (["M.T.Law.B", "M.T.Law.C", "M.T.Law.E"], 18.0)],
                         sorted(shards, key=lambda s: s[0]))

    def test_a_class_within_its_fair_share_stays_whole_and_a_heavier_one_splits_by_test(self):
        # Fails when every test is its own unit (Small.y lands apart from Small.x) or every class is one (Big whole).
        names = ["M.T.Big.A", "M.T.Big.B", "M.T.Small.x", "M.T.Small.y"]
        shards, _ = split(names, {"M.T.Big.A": 10, "M.T.Big.B": 10, "M.T.Small.x": 0.5, "M.T.Small.y": 0.6}, 2)
        self.assertEqual([["M.T.Big.A", "M.T.Small.x", "M.T.Small.y"], ["M.T.Big.B"]], sorted(s[0] for s in shards))

    def test_a_test_with_no_record_weighs_the_mean_of_the_recorded_ones(self):
        # Fails when an unrecorded test weighs 0 or 1 in place of the mean: shards [A] and [B, C, D].
        names = ["M.T.Law.A", "M.T.Law.B", "M.T.Law.C", "M.T.Law.D"]
        shards, _ = split(names, {"M.T.Law.A": 10, "M.T.Law.C": 4, "M.T.Law.D": 4}, 2)
        self.assertEqual([["M.T.Law.A", "M.T.Law.D"], ["M.T.Law.B", "M.T.Law.C"]], sorted(s[0] for s in shards))

    def test_with_nothing_recorded_the_split_is_by_count(self):
        # Fails when the count fallback is dropped: with no weights every test weighs 0 and all land in one shard.
        names = [f"M.T.Law.{x}" for x in "ABCDE"]
        shards, by = split(names, {}, 2)
        self.assertEqual("count", by)
        self.assertEqual([2, 3], sorted(len(s[0]) for s in shards))

    def test_never_more_shards_than_test_methods(self):
        shards, _ = split(["M.T.Law.A", "M.T.Law.B"], {}, 4)
        self.assertEqual(2, len(shards))

    def test_a_theory_takes_the_seconds_of_all_its_rows_from_the_newest_run_that_holds_it(self):
        # Fails when a row's seconds replace the ones before (5, not 9) or an older run wins (30).
        times = {"old": (0, {"1.22-A.Tests.tsv": [(30, "M.T.Rows", "M.T.Rows.Case(row: a)")]}),
                 "new": (100, {"1.22-A.Tests-walks.tsv": [(4, "M.T.Rows", "M.T.Rows.Case(row: a)")],
                               "1.22-A.Tests-setup0.tsv": [(5, "M.T.Rows", "M.T.Rows.Case(row: b)")],
                               "1.22-B.Tests.tsv": [(7, "M.T.Rows", "M.T.Rows.Other")]})}
        body = ("$r = Get-ExmodRecordedTestSeconds 'A.Tests' @('M.T.Rows.Case', 'M.T.Rows.Other'); "
                "Write-Host \"CASE $($r['M.T.Rows.Case']) OTHER $($r.ContainsKey('M.T.Rows.Other'))\"; return")
        out = Run("", body=body, times=times).out
        self.assertIn("CASE 9 OTHER False", out)


@unittest.skipUnless(PWSH, "pwsh not found")
@unittest.skipIf(sys.platform == "win32", "the dotnet stub is a shell script")
class ShardRunTests(unittest.TestCase):
    LAW = "'-Filter', 'FullyQualifiedName~.Law.'"

    def test_a_heavy_filter_run_splits_into_four_shards_and_merges_their_counts_and_times(self):
        # Fails when the merged line says partitions.
        r = Run(self.LAW)
        self.assertEqual(4, len(r.runs), r.out)
        self.assertEqual(1, len(r.lists))
        self.assertRegex(r.out, r"PASS  1\.22/A\.Tests\s+5 tests in 4 shards")
        self.assertIn("shards: 1.22/A.Tests in 4 test processes of 5 test methods, by count", r.out)
        self.assertEqual([f"1.22-A.Tests-shard{i}.tsv" for i in (1, 2, 3, 4)], [f for f in r.files if f.endswith(".tsv")])
        self.assertIn("5.0 Mod.Tests.Law shard1,shard2,shard3,shard4", r.out)
        ran = sorted(r.filters())
        self.assertIn("(FullyQualifiedName~.Law.)&(FullyQualifiedName=Mod.Tests.Law.A|FullyQualifiedName=Mod.Tests.Law.E)", ran)

    def test_recorded_seconds_from_an_earlier_run_balance_the_next(self):
        times = {"before": (0, {"1.22-A.Tests.tsv": [(40, "Mod.Tests.Law", "Mod.Tests.Law.A")] +
                                [(1, "Mod.Tests.Law", f"Mod.Tests.Law.{x}") for x in "BCDE"]})}
        r = Run(self.LAW + ", '-Shards', '2'", times=times)
        self.assertIn("by recorded seconds: 1 test(s) 40 s, 4 test(s) 4 s", r.out)
        self.assertIn("(FullyQualifiedName~.Law.)&(FullyQualifiedName=Mod.Tests.Law.A)", r.filters())

    def test_a_theory_runs_its_rows_in_one_shard_and_only_the_rows_the_filter_selects(self):
        # Fails when a shard's filter loses the run's own filter: row c then runs too and the count is 4.
        r = Run("'-Filter', 'FullyQualifiedName~.Rows.&DisplayName!~row: c'")
        self.assertEqual(2, len(r.runs), r.out)
        self.assertRegex(r.out, r"PASS  1\.22/A\.Tests\s+3 tests in 2 shards")
        self.assertIn("FullyQualifiedName=Mod.Tests.Rows.Case", " ".join(r.filters()))

    def test_a_filter_that_selects_one_test_runs_as_one_host_under_that_filter(self):
        # Fails when one listed method still shards: the host then runs under a shard filter.
        r = Run("'-Filter', 'FullyQualifiedName~.Lone.'")
        self.assertIn("runs as one host: the filter selects 1 test method(s)", r.out)
        self.assertEqual(["FullyQualifiedName~.Lone."], r.filters())
        self.assertRegex(r.out, r"PASS  1\.22/A\.Tests\s+Passed!.*Total: 1")

    def test_shards_one_keeps_one_host_and_lists_nothing(self):
        # Fails when -Shards is not read: the heavy default of 4 then lists and splits.
        r = Run(self.LAW + ", '-Shards', '1'")
        self.assertEqual(["FullyQualifiedName~.Law."], r.filters())
        self.assertEqual([], r.lists)

    def test_a_filter_run_without_the_heavy_flag_is_not_sharded(self):
        # Fails when the default of 4 holds outside EXMOD_HEAVY=1.
        r = Run(self.LAW, heavy=False)
        self.assertEqual(["FullyQualifiedName~.Law."], r.filters())

    def test_the_memory_budget_cuts_the_shards_to_the_shares_it_holds(self):
        # Fails when the cut is dropped: four hosts of 2 GiB each in a 5 GiB budget.
        r = Run(self.LAW, {"EXMOD_MEMORY_GB": "5"})
        self.assertIn("shards: 1.22/A.Tests asks 4; the 5 GiB budget holds 2 share(s) of 2 GiB", r.out)
        self.assertEqual(2, len(r.runs))
        self.assertNotIn("Partitions:", r.out)

    def test_a_red_shard_fails_the_run_and_names_its_test(self):
        # Fails when the merge ignores the shards' verdicts (Ok = $true).
        r = Run(self.LAW + ", '-Shards', '2'", {"TEST_FAIL": "Mod.Tests.Law.B"})
        self.assertIn("FAIL  1.22/A.Tests", r.out)
        self.assertIn("Mod.Tests.Law.B: boom", r.out)
        self.assertIn("1 test run(s) failed: 1.22/A.Tests", r.out)

    def test_a_dead_shard_fails_the_run_and_leaves_no_partial_count(self):
        # Fails when the merged count sums the shards that printed one: `3 tests in 2 shards`.
        r = Run(self.LAW + ", '-Shards', '2'", {"TEST_DIE": "Law.B"})
        self.assertRegex(r.out, r"FAIL  1\.22/A\.Tests\s+ tests in 2 shards")
        self.assertRegex(r.out, r"shard\d\s+NO TEST SUMMARY")
        self.assertIn("1 test run(s) failed", r.out)

    def test_a_shard_that_matches_nothing_fails_the_run(self):
        # Fails when a shard's no-match reads as the ordinary empty filter run: the run then passes.
        r = Run(self.LAW + ", '-Shards', '2'", {"TEST_NOMATCH": "Law.B"})
        self.assertIn("FAIL  1.22/A.Tests", r.out)
        self.assertIn("1 test run(s) failed", r.out)

    def test_the_census_compare_sees_the_merged_count_of_the_shards(self):
        # Fails when the merged count is one shard's: the drop then reads (3, was 8).
        body = ("$parts = @([pscustomobject]@{ Name = '1.22/A.Tests'; Ok = $true; Total = 3; Part = 'shard1'; Shard = $true; Log = 'x' }, "
                "[pscustomobject]@{ Name = '1.22/A.Tests'; Ok = $true; Total = 4; Part = 'shard2'; Shard = $true; Log = 'y' }); "
                "$census = Join-Path $RepoRoot 'census.json'; Set-Content $census '{\"1.22/A.Tests\": 8}'; "
                "$merged = @(Merge-ExmodPartitionResults $parts); Write-Host \"LINE $($merged[0].Line)\"; "
                "Write-Host \"DROPS $(Compare-ExmodCensus $merged $census $false)\"; return")
        out = Run("", body=body).out
        self.assertIn("LINE 2 shards", out)
        self.assertIn("DROPS 1.22/A.Tests (7, was 8)", out)

    def test_a_failed_listing_runs_one_host(self):
        # Fails when the failed listing reads as an empty one: a `selects 0 test method(s)` line follows it.
        r = Run(self.LAW, {"TEST_LIST_FAIL": "1"})
        self.assertIn("shards: listing the tests of", r.out)
        self.assertNotIn("selects 0", r.out)
        self.assertEqual(["FullyQualifiedName~.Law."], r.filters())

    def test_a_shard_filter_past_the_limit_runs_one_host(self):
        # Fails when the length guard is dropped: the hosts then shard.
        r = Run(self.LAW, body="$ExmodShardFilterMax = 90")
        self.assertIn("runs as one host: a shard's filter would be", r.out)
        self.assertEqual(["FullyQualifiedName~.Law."], r.filters())

    def test_a_shard_records_its_name_as_shard_not_part(self):
        # Fails when a shard records its name as `part`: `-Parts red` would then take shards for partitions.
        r = Run(self.LAW + ", '-Shards', '2'")
        self.assertEqual([("1.22/A.Tests/shard1", None, "shard1"), ("1.22/A.Tests/shard2", None, "shard2")],
                         sorted((x["label"], x["part"], x["shard"]) for x in r.records))

    def test_shards_must_be_a_whole_number_of_at_least_one(self):
        self.assertIn("threw: -Shards takes a whole number of at least 1.", Run(self.LAW + ", '-Shards', '0'").out)

    def test_shards_above_one_need_a_filter(self):
        self.assertIn("threw: -Shards splits a -Filter or -Affected run", Run("'-Shards', '2'").out)


if __name__ == "__main__":
    unittest.main()
