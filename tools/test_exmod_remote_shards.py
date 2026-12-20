"""Tests for the remote test hosts of a sharded `exmod test` run in exmod/src.ps1: the host lines, the placement of
shards, the sync, the ssh script a shard runs there and what a lost link, a dead or slow test process, a red shard
or results that do not come back do to the run. The remote host is a fake ssh (EXMOD_SSH) that runs the script in a
session of its own, so a stopped link reaches the script as the end of its stdin. Run through pwsh; skipped when
none is found."""

import hashlib
import json
import os
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from exmod_harness import PWSH, exmod_env, exmod_script, touch  # noqa: E402
from test_exmod_shards import Run  # noqa: E402

# An ssh. After the options and the target, `bash -c '...' <tag>` runs through bash in a session of its own with
# stdin, stdout and stderr piped through this process, so killing or ending it closes the script's stdin; any other
# command (rsync's server, which splits user@host into -l user host) runs here. HOME is FAKE_SSH_HOME. Every call is appended to FAKE_SSH_LOG as {target,
# tag|argv}. FAKE_SSH_DOWN=<tag prefix> fails a call with that tag at once, exit 255; FAKE_SSH_LOSE=<seconds> ends a
# `exmod-shard` call after that long with exit 255 and the script still running; FAKE_SSH_MUTE=1 passes a
# `exmod-shard` call's script on and nothing after it; FAKE_SSH_RSYNC_FAIL=<path part> fails an rsync whose
# arguments hold the part.
FAKE_SSH = r'''#!/usr/bin/env python3
import json, os, re, subprocess, sys, threading, time
a = sys.argv[1:]
i = 0
user = ""
while a[i].startswith("-"):
    if a[i] == "-l":
        user = a[i + 1] + "@"
    i += 2 if a[i] in ("-o", "-l") else 1
target, rest = user + a[i], a[i + 1:]
env = {**os.environ, "HOME": os.environ["FAKE_SSH_HOME"]}
script = len(rest) == 2 and rest[0].startswith("bash -c ")
tag = rest[1] if script else ""
open(os.environ["FAKE_SSH_LOG"], "a").write(json.dumps({"target": target, "tag": tag, "argv": [] if script else rest}) + "\n")
down = os.environ.get("FAKE_SSH_DOWN")
if down and tag.startswith(down):
    sys.stderr.write("ssh: connect to host h port 22: Connection timed out\n")
    sys.exit(255)
part = os.environ.get("FAKE_SSH_RSYNC_FAIL")
if part and not script and any(part in x for x in rest):
    sys.stderr.write("rsync: connection unexpectedly closed\n")
    sys.exit(12)
if not script:
    os.execvpe(rest[0], rest, env)
shard = tag.startswith("exmod-shard")
child = subprocess.Popen(["bash", "-c", rest[0] + " " + tag], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE, env=env, start_new_session=True)
payload = int(re.search(r"-N (\d+)", rest[0]).group(1))

def pump(src, dst):
    for line in iter(src.readline, b""):
        dst.write(line)
        dst.flush()

def feed():
    sent = 0
    while True:
        chunk = os.read(0, 65536)
        if not chunk:
            break
        if shard and os.environ.get("FAKE_SSH_MUTE"):
            chunk = chunk[:max(0, payload - sent)]
        sent += len(chunk)
        if chunk:
            try:
                child.stdin.write(chunk)
                child.stdin.flush()
            except OSError:
                break
    child.stdin.close()

threading.Thread(target=feed, daemon=True).start()
out = threading.Thread(target=pump, args=(child.stdout, sys.stdout.buffer))
err = threading.Thread(target=pump, args=(child.stderr, sys.stderr.buffer))
out.start()
err.start()
lose = os.environ.get("FAKE_SSH_LOSE")
if lose and shard:
    time.sleep(float(lose))
    sys.stderr.write("client_loop: send disconnect: Broken pipe\n")
    sys.stderr.flush()
    os._exit(255)
code = child.wait()
out.join()
err.join()
sys.exit(code)
'''

# Each run shares one test output with a real ExpandedLib.Testing.dll (ExlibSource pointing at the exlib folder of the
# run), the server install of 1.22 and a docs folder.
METADATA_CS = ('using System.Reflection; [assembly: AssemblyMetadata("ExlibSource", "%s")] '
               'namespace M { public class Marker { } }')

PROJECTS = r"""
function Get-ExmodTestProjects {
  [ordered]@{ a = [pscustomobject]@{ Project = 'A.Tests'; Proj = (Join-Path $env:TEST_REPO 'tests/A.Tests.csproj'); Series = @('1.22') } }
}
"""

LAW = "'-Filter', 'FullyQualifiedName~.Law.', '-Shards', '2'"


def make_dll(path, exlib):
    """A managed dll at `path` carrying AssemblyMetadata("ExlibSource", exlib), made by Add-Type."""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    script = f"Add-Type -OutputAssembly '{path}' -TypeDefinition '{METADATA_CS % exlib}'"
    subprocess.run([PWSH, "-NoProfile", "-NonInteractive", "-Command", script], check=True, capture_output=True)


def key_of(repo):
    """The folder name Sync-ExmodTestHost keeps a checkout under there."""
    return "repo-" + hashlib.sha1(repo.encode()).hexdigest()[:8]


def alive(pid):
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    try:
        with open(f"/proc/{pid}/stat") as f:
            return f.read().rsplit(")", 1)[1].split()[0] != "Z"
    except OSError:
        return False


def pids_of(path):
    if not os.path.exists(path):
        return []
    with open(path) as f:
        return [int(x) for x in f.read().split()]


def settle(pids, seconds=15):
    """Waits up to `seconds` for every pid to end; returns those still alive after killing them."""
    end = time.time() + seconds
    while time.time() < end and any(alive(p) for p in pids):
        time.sleep(0.2)
    left = [p for p in pids if alive(p)]
    for p in left:
        os.kill(p, signal.SIGKILL)
    return left


class Remote(Run):
    """A Run of the LAW shards with one fake host, `fake`: shard1 stays here and shard2 goes there (the budget holds two
    shares and the host two threads). `host_opts` is appended to the host line. `found` holds `log` (the fake ssh's
    calls), `calls` (the vstest runs on the host: argv, cwd, game, docs), `left` (the test processes still alive when
    the run ended, which are then killed), `files` (the text of every file under the checkout's folder there, by
    relative path) and `game` (whether the server install is there)."""

    def __init__(self, args=LAW, env_extra=None, host_opts="", hosts=None, setup=None, **kw):
        def prepare(d, repo):
            ssh = os.path.join(d, "ssh")
            touch(ssh, FAKE_SSH)
            os.chmod(ssh, os.stat(ssh).st_mode | stat.S_IEXEC)
            exlib = os.path.join(d, "exlib", "src", "ExpandedLib")
            touch(os.path.join(exlib, "Lib.cs"), "lib")
            make_dll(os.path.join(repo, "tests", "bin", "Debug", "net10.0", "ExpandedLib.Testing.dll"), exlib)
            touch(os.path.join(repo, "tests", "bin", "Debug", "net10.0", "A.Tests.dll"), "dll")
            touch(os.path.join(repo, "tests", "A.Tests.csproj"), "<Project/>")
            touch(os.path.join(repo, "exmod.json"), json.dumps({"docs": "../exdocs/design"}))
            touch(os.path.join(repo, "src", "Code.cs"), "code")
            touch(os.path.join(repo, ".git", "HEAD"), "ref")
            touch(os.path.join(repo, "src", "obj", "o.txt"), "o")
            touch(os.path.join(d, "exdocs", "design", "page.md"), "page")
            touch(os.path.join(d, "workbench", "w.txt"), "w")
            touch(os.path.join(d, "workbench", ".git", "HEAD"), "ref")
            server = os.path.join(d, "server")
            touch(os.path.join(server, "VintagestoryServer.dll"), "srv")
            os.makedirs(os.path.join(d, "rhome"))
            line = hosts if hosts is not None else f"fake fake@h 4 2 dotnet={os.path.join(d, 'dotnet')} {host_opts}"
            env = {"EXMOD_SSH": ssh, "FAKE_SSH_HOME": os.path.join(d, "rhome"), "FAKE_SSH_LOG": os.path.join(d, "ssh.log"),
                   "TEST_REMOTE": os.path.join(d, "remote.log"), "TEST_PIDS": os.path.join(d, "pids.log"),
                   "EXMOD_MEMORY_GB": "4", "EXMOD_TEST_HOSTS": line, "VINTAGE_STORY": server}
            if setup:
                env.update(setup(d, repo) or {})
            return env

        def inspect(d, repo):
            home = os.path.join(d, "rhome")
            base = os.path.join(home, ".cache", "exmod", "remote", key_of(repo))
            files = {}
            for top, _, names in os.walk(base):
                for n in names:
                    path = os.path.join(top, n)
                    files[os.path.relpath(path, base)] = open(path, errors="replace").read()
            left = settle(pids_of(os.path.join(d, "pids.log")))
            return {"log": self._lines(os.path.join(d, "ssh.log")), "calls": self._lines(os.path.join(d, "remote.log")),
                    "left": left, "home": home, "base": base,
                    "files": files, "game": os.path.exists(os.path.join(home, ".cache/exmod/remote/game/1.22/VintagestoryServer.dll"))}

        super().__init__(args, env_extra, body=PROJECTS + kw.pop("body", ""), prepare=prepare, inspect=inspect, **kw)


def pwsh(body, env=None):
    """The output of `body` run after exmod loads, in a store of its own."""
    with tempfile.TemporaryDirectory() as d:
        repo = os.path.join(d, "repo")
        touch(os.path.join(repo, "exmod.json"), "{}")
        e = exmod_env(os.path.join(d, "local"), TEST_REPO=repo, **(env or {}))
        done = subprocess.run([PWSH, "-NoProfile", "-NonInteractive", "-Command", exmod_script(body)], env=e,
                              capture_output=True, text=True)
        return done.stdout + done.stderr


HOSTS = ("$h = Get-ExmodTestHosts; foreach ($x in $h) { Write-Host \"HOST $($x.Name)|$($x.Target)|$($x.MemoryGb)|"
         "$($x.Threads)|$($x.Wsl)|$($x.Dotnet)|$($x.TimeoutS)\" }; Write-Host \"COUNT $($h.Count)\"")


@unittest.skipUnless(PWSH, "pwsh not found")
@unittest.skipIf(sys.platform == "win32", "the fakes are shell and python scripts")
class HostLineTests(unittest.TestCase):
    def test_a_line_names_the_host_its_target_memory_threads_and_options(self):
        # Fails when an option is read into the wrong field (wsl, dotnet, timeout minutes into seconds) or a default is lost.
        out = pwsh(HOSTS, {"EXMOD_TEST_HOSTS": "a u@h 30 16 wsl=Ubuntu dotnet=/d/dotnet timeout=1.5; b v@k 8 4 # tail"})
        self.assertIn("HOST a|u@h|30|16|Ubuntu|/d/dotnet|90", out)
        self.assertIn("HOST b|v@k|8|4||~/.dotnet/dotnet|7200", out)
        self.assertIn("COUNT 2", out)

    def test_none_names_no_host_and_an_unset_variable_reads_the_hosts_file(self):
        # Fails when `none` is read as a line (a throw) or the file is not read when the variable is empty.
        self.assertIn("COUNT 0", pwsh(HOSTS, {"EXMOD_TEST_HOSTS": "none"}))
        with tempfile.TemporaryDirectory() as home:
            touch(os.path.join(home, ".config", "exmod", "hosts"), "# mine\nfile f@h 12 3\n")
            out = pwsh(HOSTS, {"EXMOD_TEST_HOSTS": "", "HOME": home})
        self.assertIn("HOST file|f@h|12|3||~/.dotnet/dotnet|7200", out)

    def test_a_line_that_does_not_parse_throws_naming_it(self):
        # Each fails when its check is dropped: short line, zero memory, repeated name, name local, unknown option, timeout 0.
        for text, why in (("a u@h 30", "is not <name>"), ("a u@h 0 4", "is not <name>"), ("a u@h 8 4;a v@k 8 4", "repeats the name a"),
                          ("local u@h 8 4", "takes the name local"), ("a u@h 8 4 fast=1", "has 'fast=1'"),
                          ("a u@h 8 4 timeout=0", "has 'timeout=0'")):
            out = pwsh("try { Get-ExmodTestHosts | Out-Null } catch { Write-Host \"THREW $_\" }", {"EXMOD_TEST_HOSTS": text})
            self.assertIn("THREW test hosts:", out, text)
            self.assertIn(why, out, text)


PLACE = ("$hosts = Get-ExmodTestHosts; $p = (Get-ExmodShardPlacement %d %d $hosts %s); "
         "Write-Host \"PLACED $($p.Count) $(($p | ForEach-Object { if ($_) { $_.Name } else { 'here' } }) -join ',')\"")


@unittest.skipUnless(PWSH, "pwsh not found")
@unittest.skipIf(sys.platform == "win32", "the fakes are shell and python scripts")
class PlacementTests(unittest.TestCase):
    def place(self, count, local, hosts, share=2):
        return pwsh(PLACE % (count, local, share), {"EXMOD_TEST_HOSTS": hosts})

    def test_shards_go_to_the_place_whose_slots_are_least_used(self):
        # Fails when the fraction is dropped for fewest used (here, a and b would take turns) or a tie goes to the later place.
        out = self.place(6, 2, "a u@h 8 8; b v@k 4 8")
        self.assertIn("PLACED 6 a,here,a,b,a,here", out)

    def test_a_tie_goes_to_this_machine_then_the_earlier_host(self):
        # Fails when the tie goes to the later place.
        self.assertIn("PLACED 3 here,a,b", self.place(3, 2, "a u@h 4 2; b v@k 4 2"))

    def test_a_host_takes_no_more_than_its_threads(self):
        # Fails when the thread cap is dropped for the memory share: the host would take all four.
        self.assertIn("PLACED 3 a,here,a", self.place(3, 1, "a u@h 30 2"))

    def test_a_host_with_no_slot_takes_none_and_the_places_return_fewer_when_slots_run_out(self):
        # Fails when a host of less memory than a share is given one (zero slots read as free).
        out = self.place(4, 1, "a u@h 1 4", share=2)
        self.assertIn("PLACED 1 here", out)

    def test_the_slots_of_a_host_are_its_memory_over_the_share_rounded_down(self):
        # Fails when the rounding goes up (15 GiB over 2 GiB is 7, not 8) or the share is ignored.
        out = pwsh("$h = (Get-ExmodTestHosts)[0]; Write-Host \"SLOTS $(Get-ExmodHostSlots $h 2) $(Get-ExmodHostSlots $h 0) "
                   "$(Get-ExmodHostSlots $h 100)\"", {"EXMOD_TEST_HOSTS": "a u@h 15 12"})
        self.assertIn("SLOTS 7 12 0", out)


@unittest.skipUnless(PWSH, "pwsh not found")
@unittest.skipIf(sys.platform == "win32", "the fakes are shell and python scripts")
class CommandStringTests(unittest.TestCase):
    def test_the_command_runs_bash_on_the_hosts_shell_or_through_wsl(self):
        # Fails when the distribution or the wsl.exe path is lost, or the plain host gets the wsl form.
        out = pwsh("$h = Get-ExmodTestHosts; foreach ($x in $h) { Write-Host \"CMD $(Get-ExmodRemoteCommand $x 17)\" }",
                   {"EXMOD_TEST_HOSTS": "w u@h 8 4 wsl=Ubuntu; p v@k 8 4"})
        self.assertIn('CMD "C:\\Program Files\\WSL\\wsl.exe" -d Ubuntu --exec /bin/bash -c "read -r -N 17 s; source <(base64 -d <<<$s)"', out)
        self.assertIn("CMD bash -c 'read -r -N 17 s; source <(base64 -d <<<$s)'", out)

    def test_rsync_goes_through_the_ssh_with_its_options_and_a_wsl_host_starts_rsync_in_its_distribution(self):
        # Fails when -e loses the ssh options, --checksum or --mkpath is dropped, or the wsl host's --rsync-path is.
        out = pwsh("$h = Get-ExmodTestHosts; foreach ($x in $h) { Write-Host \"RSYNC $(@(Get-ExmodRsyncArgs $x) -join ' ')\" }",
                   {"EXMOD_TEST_HOSTS": "w u@h 8 4 wsl=Ubuntu; p v@k 8 4", "EXMOD_SSH": "/x/ssh"})
        opts = "-e /x/ssh -T -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 -o LogLevel=ERROR"
        self.assertIn(f'RSYNC -a --checksum --mkpath {opts} --rsync-path="C:\\Program Files\\WSL\\wsl.exe" -d Ubuntu --exec rsync', out)
        self.assertIn(f"RSYNC -a --checksum --mkpath {opts}\n", out + "\n")

    def test_the_assembly_metadata_of_a_dll_made_by_add_type_reads_back_and_a_missing_key_or_file_is_null(self):
        # Fails when the attribute is read by position (the wrong key returns the value) or a non-assembly throws.
        with tempfile.TemporaryDirectory() as d:
            dll = os.path.join(d, "m.dll")
            make_dll(dll, "/some/exlib")
            touch(os.path.join(d, "text.dll"), "not an assembly")
            out = pwsh(f"Write-Host \"META [$(Get-ExmodAssemblyMetadata '{dll}' 'ExlibSource')] [$(Get-ExmodAssemblyMetadata '{dll}' 'Other')] "
                       f"[$(Get-ExmodAssemblyMetadata '{d}/text.dll' 'ExlibSource')] [$(Get-ExmodAssemblyMetadata '{d}/none.dll' 'ExlibSource')]\"")
        self.assertIn("META [/some/exlib] [] [] []", out)


@unittest.skipUnless(PWSH, "pwsh not found")
@unittest.skipIf(sys.platform == "win32", "the fakes are shell and python scripts")
class RemoteRunTests(unittest.TestCase):
    def test_a_shard_on_a_host_runs_there_and_merges_as_a_local_one(self):
        # Fails when the shard's line loses "(on fake)", the run does not merge both shards or shard2 stays here.
        r = Remote()
        self.assertRegex(r.out, r"PASS  1\.22/A\.Tests\s+5 tests in 2 shards", r.out)
        self.assertIn("shards: 1.22/A.Tests places shard2 on fake (fake@h); the rest run here", r.out)
        self.assertRegex(r.out, r"shard2\s+Passed!.*\(on fake\)")
        self.assertNotRegex(r.out, r"shard1\s+Passed!.*\(on fake\)")
        self.assertEqual(1, len(r.runs), r.out)
        self.assertEqual(1, len(r.found["calls"]))
        self.assertIn("remote: 1.22/A.Tests synced to fake in", r.out)

    def test_the_host_runs_the_synced_assembly_under_its_game_install_docs_and_filter(self):
        # Fails when the test assembly, the game variable or EXDOCS_ROOT is not the synced one.
        r = Remote()
        call = r.found["calls"][0]
        base = r.found["base"]
        self.assertEqual(f"{base}/repo/tests/bin/Debug/net10.0", call["cwd"])
        self.assertEqual(f"{r.found['home']}/.cache/exmod/remote/game/1.22", call["game"])
        self.assertEqual(f"{base}/exdocs", call["docs"])
        self.assertEqual(f"{base}/repo/tests/bin/Debug/net10.0/A.Tests.dll", call["argv"][1])
        flt = [x for x in call["argv"] if x.startswith("--TestCaseFilter:")][0]
        self.assertRegex(flt, r"^--TestCaseFilter:\(FullyQualifiedName~\.Law\.\)&\(FullyQualifiedName=Mod\.Tests\.Law\.")
        self.assertIn("--Blame", call["argv"])
        self.assertIn(f"--ResultsDirectory:{base}/results/1.22-A.Tests-shard2", call["argv"])

    def test_the_host_gets_the_checkout_test_output_exlib_docs_workbench_and_game_and_not_git_or_obj(self):
        # Fails when a copy is dropped, an exclude is lost (git, obj) or the test output (inside bin/) is left out with bin/.
        r = Remote()
        f = r.found
        for rel in ("repo/exmod.json", "repo/src/Code.cs", "repo/tests/bin/Debug/net10.0/A.Tests.dll", "exlib/src/ExpandedLib/Lib.cs",
                    "exdocs/design/page.md", "workbench/w.txt"):
            self.assertIn(rel, f["files"])
        for rel in ("repo/.git/HEAD", "repo/src/obj/o.txt", "workbench/.git/HEAD"):
            self.assertNotIn(rel, f["files"])
        self.assertTrue(f["game"])
        self.assertEqual(1, sum(1 for x in f["log"] if x["tag"] == "exmod-sync"))

    def test_the_docs_come_from_exdocs_root_when_it_is_set(self):
        # Fails when EXDOCS_ROOT is ignored: the page of the checkout's own docs folder is synced instead.
        def setup(d, repo):
            touch(os.path.join(d, "other", "design", "page.md"), "other page")
            return {"EXDOCS_ROOT": os.path.join(d, "other")}
        r = Remote(setup=setup)
        self.assertEqual("other page", r.found["files"]["exdocs/design/page.md"])

    def test_a_host_that_cannot_be_reached_at_sync_fails_its_shard_by_name_and_the_rest_run(self):
        # Fails when the sync's failure is dropped (the shard runs with no sync) or takes the local shard down.
        r = Remote(env_extra={"FAKE_SSH_DOWN": "exmod-sync"})
        self.assertRegex(r.out, r"FAIL  1\.22/A\.Tests", r.out)
        self.assertIn("sync to fake failed at ssh (exit 255): ssh: connect to host h port 22: Connection timed out", r.out)
        self.assertRegex(r.out, r"shard1\s+Passed!")
        self.assertEqual([], r.found["calls"])

    def test_a_link_lost_mid_run_fails_the_shard_and_stops_the_test_process_there(self):
        # Fails when exit 255 reads as a test result, or the script does not stop its test host at the end of stdin.
        r = Remote(args=LAW, env_extra={"FAKE_SSH_LOSE": "3", "TEST_SLOW": "Law.B"})
        self.assertRegex(r.out, r"lost ssh to fake \(fake@h\), exit 255", r.out)
        self.assertIn("FAIL  1.22/A.Tests", r.out)
        self.assertEqual([], r.found["left"], "the test process outlived its link")
        self.assertTrue(r.found["calls"], "the shard did not start there")

    def test_a_silent_link_stops_the_test_process_after_the_silence_limit(self):
        # Fails when the silence watch is dropped: the test process runs its 60 s and is killed by the test.
        r = Remote(env_extra={"FAKE_SSH_MUTE": "1", "TEST_SLOW": "Law.B"}, body="$ExmodRemoteSilenceS = 2")
        self.assertEqual([], r.found["left"], "the test process outlived the silence")
        self.assertIn("FAIL  1.22/A.Tests", r.out)
        self.assertRegex(r.out, r"shard2\s+NO TEST SUMMARY", r.out)

    def test_the_empty_lines_sent_down_ssh_keep_a_quiet_shard_past_the_silence_limit(self):
        # Fails when the beat is dropped: the script stops the test process after 3 s of silence and the shard reds.
        r = Remote(env_extra={"TEST_DELAY": "Law.B:6"}, body="$ExmodRemoteSilenceS = 3; $ExmodRemoteBeatS = 1")
        self.assertRegex(r.out, r"shard2\s+Passed!.*\(on fake\)", r.out)
        self.assertRegex(r.out, r"PASS  1\.22/A\.Tests", r.out)

    def test_a_dead_test_process_there_fails_the_shard_with_its_line(self):
        # Fails when the remote exit is read as the shard's pass: the run then ends green.
        r = Remote(env_extra={"TEST_DIE": "Law.B"})
        self.assertRegex(r.out, r"shard2\s+NO TEST SUMMARY.*\(on fake\)", r.out)
        self.assertIn("1 test run(s) failed", r.out)

    def test_a_test_process_past_the_host_timeout_is_stopped_and_the_shard_names_it(self):
        # Fails when the timeout is not applied (the stub's 60 s pass) or exit 124 is read as a plain failure.
        r = Remote(host_opts="timeout=0.05", env_extra={"TEST_SLOW": "Law.B"})
        self.assertIn("timed out on fake after 3 s", r.out)
        self.assertEqual([], r.found["left"])

    def test_results_that_do_not_come_back_fail_the_shard_naming_the_host(self):
        # Fails when the copy's exit code is not read: the shard then reads its (empty) output and the run differs.
        r = Remote(env_extra={"FAKE_SSH_RSYNC_FAIL": "/results/"})
        self.assertRegex(r.out, r"shard2\s+results not brought back from fake \(rsync exit \d+\)", r.out)
        self.assertIn("FAIL  1.22/A.Tests", r.out)

    def test_a_red_shard_here_with_stop_on_red_kills_the_shard_there(self):
        # Fails when the remote shard's needle is not the ssh's last argument: the ssh and the test process there go on.
        r = Remote(args=LAW + ", '-StopOnRed'", env_extra={"EXMOD_PROC_DIR": "/proc", "TEST_SLOW": "Law.B", "TEST_FAIL": "Mod.Tests.Law.A",
                                                           "TEST_DELAY": "Law.A:4"})
        self.assertIn("Stopped on red: 1.22/A.Tests/shard1 failed first; 1 part(s) stopped or not started.", r.out)
        self.assertEqual([], r.found["left"], "the remote test process outlived the stop")

    def test_the_pid_files_a_lost_run_left_are_swept_at_the_next_sync(self):
        # Fails when the sweep is dropped: the leftover group lives on and its pid file stays.
        holder = {}

        def setup(d, repo):
            run = os.path.join(d, "rhome", ".cache", "exmod", "remote", key_of(repo), "run")
            os.makedirs(run)
            p = subprocess.Popen(["sleep", "60"], start_new_session=True)
            holder["pid"] = p.pid
            touch(os.path.join(run, "old.pid"), f"{p.pid}\n")
            return {}
        try:
            r = Remote(setup=setup)
            self.assertNotIn("run/old.pid", r.found["files"])
            self.assertEqual([], settle([holder["pid"]], 5) and [holder["pid"]], "the leftover test process lives")
        finally:
            if holder and alive(holder["pid"]):
                os.kill(holder["pid"], signal.SIGKILL)

    def test_the_server_install_refuses_a_client_folder(self):
        # Fails when a folder holding Vintagestory.dll is taken: the run then syncs a client.
        def setup(d, repo):
            touch(os.path.join(d, "server", "Vintagestory.dll"), "client")
            return {}
        r = Remote(setup=setup)
        self.assertIn("sync to fake failed at the game: no dedicated-server install of 1.22", r.out)
        self.assertEqual([], r.found["calls"])

    def test_the_cut_message_names_each_host_and_the_run_keeps_what_they_hold(self):
        # Fails when the hosts' slots are left out of the cut: six shards run where four fit.
        r = Remote(args="'-Filter', 'FullyQualifiedName~.Law.', '-Shards', '6'")
        self.assertIn("shards: 1.22/A.Tests asks 6; the hosts hold 4 share(s) of 2 GiB (here 2 of the 4 GiB budget, fake 2 of 4 GiB)", r.out)
        self.assertEqual(2, len(r.runs))
        self.assertEqual(2, len(r.found["calls"]))
