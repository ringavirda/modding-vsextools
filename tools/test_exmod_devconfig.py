"""Tests for the workspace's "devConfig": "coded" switch (Reset-DevConfig in exmod.ps1) and the
starts that carry it: `exmod client` (Windows client from WSL and Linux client), `exmod server`
and the launch requests of `exmod debug-adapter`. They run through pwsh ($PWSH, PATH, or the
checkout's .dotnet/tools) with exmod_harness's prelude, every launch stubbed so no game starts;
skipped when no pwsh is found. Each test names the mutation it fails under."""

import json
import os
import shutil
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from exmod_harness import PWSH, exmod_env, exmod_script, touch  # noqa: E402
from test_exmod_wsl import STUBS as WSL_STUBS, run  # noqa: E402
import test_exmod_debug_adapter as adapter  # noqa: E402

CODED = '{"devConfig": "coded"}'
FILES = ("ex_values.json", "ex_recipes.json")
VALUES = '{"devConfig": "coded", "devValues": {"exlib": {"AllowPlayRecorder": true}}}'


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = os.path.realpath(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.home = os.path.join(self.tmp, "home")
        os.makedirs(self.home)
        self.ws = os.path.join(self.tmp, "ws")
        self.repo = os.path.join(self.ws, "exmods")
        touch(os.path.join(self.repo, "exmod.json"), "{}")

    def workspace(self, text):
        touch(os.path.join(self.ws, "exmod.workspace.json"), text)

    def seed(self, data, names=FILES):
        for name in names:
            touch(os.path.join(data, "ModConfig", name), f"stored {name}")
        touch(os.path.join(data, "ModConfig", "exmod_preferences.json"), "prefs")
        touch(os.path.join(data, "ModConfig", "other.json"), "other")

    def listing(self, data):
        return sorted(os.listdir(os.path.join(data, "ModConfig")))

    def assert_set_aside(self, data, names=FILES):
        left = self.listing(data)
        for name in names:
            self.assertIn(name + ".prev", left)
            self.assertNotIn(name, left)
        self.assertIn("exmod_preferences.json", left)
        self.assertIn("other.json", left)

    def assert_untouched(self, data):
        self.assertEqual(sorted(FILES + ("exmod_preferences.json", "other.json")), self.listing(data))


@unittest.skipUnless(PWSH, "pwsh not found")
class ResetTests(Base):
    def reset(self, flags="", data=None, **env):
        data = data or os.path.join(self.tmp, "data")
        return run(self.repo, f"Reset-DevConfig '{data}' {flags}", self.home, env)

    def test_the_coded_key_sets_both_files_aside_and_names_each(self):
        # Fails if Test-DevConfigCoded is always $false, a name leaves the list, the files are copied
        # instead of renamed, another file in ModConfig is moved, or no line names a file.
        self.workspace(CODED)
        data = os.path.join(self.tmp, "data")
        self.seed(data)
        code, lines = self.reset()
        self.assertEqual(0, code, lines)
        self.assert_set_aside(data)
        self.assertEqual("stored ex_values.json", open(os.path.join(data, "ModConfig", "ex_values.json.prev")).read())
        self.assertEqual([f"devConfig: set aside {data}/ModConfig/{n} -> {n}.prev" for n in FILES], lines)

    def test_without_the_key_nothing_changes(self):
        # Fails if Test-DevConfigCoded is always $true or reads only that the file exists.
        self.workspace("{}")
        data = os.path.join(self.tmp, "data")
        self.seed(data)
        code, lines = self.reset()
        self.assertEqual((0, []), (code, lines))
        self.assert_untouched(data)

    def test_another_value_of_the_key_changes_nothing(self):
        # Fails if Test-DevConfigCoded tests that the key is present instead of that it reads coded.
        self.workspace('{"devConfig": "stored"}')
        data = os.path.join(self.tmp, "data")
        self.seed(data)
        self.assertEqual((0, []), self.reset())
        self.assert_untouched(data)

    def test_a_standalone_clone_changes_nothing(self):
        # Fails if the key is read from a file other than the one in a workspace above the checkout,
        # or a missing workspace file throws.
        data = os.path.join(self.tmp, "data")
        self.seed(data)
        self.assertEqual((0, []), self.reset())
        self.assert_untouched(data)

    def test_a_workspace_file_in_the_checkout_itself_does_not_count(self):
        # Fails if the lookup starts at the checkout instead of the folder above it.
        touch(os.path.join(self.repo, "exmod.workspace.json"), CODED)
        data = os.path.join(self.tmp, "data")
        self.seed(data)
        self.assertEqual((0, []), self.reset())
        self.assert_untouched(data)

    def test_keep_config_skips_the_reset(self):
        # Fails if -Keep is ignored.
        self.workspace(CODED)
        data = os.path.join(self.tmp, "data")
        self.seed(data)
        self.assertEqual((0, []), self.reset("-Keep"))
        self.assert_untouched(data)

    def test_the_keep_variable_skips_the_reset(self):
        # Fails if $env:EXMOD_KEEP_CONFIG is not read (the debug adapter's only switch).
        self.workspace(CODED)
        data = os.path.join(self.tmp, "data")
        self.seed(data)
        self.assertEqual((0, []), self.reset(EXMOD_KEEP_CONFIG="1"))
        self.assert_untouched(data)

    def test_a_dry_run_prints_what_it_would_set_aside_and_renames_nothing(self):
        # Fails if -DryRun renames, or prints the "set aside" wording of a real run.
        self.workspace(CODED)
        data = os.path.join(self.tmp, "data")
        self.seed(data)
        code, lines = self.reset("-DryRun")
        self.assertEqual(0, code, lines)
        self.assert_untouched(data)
        self.assertEqual([f"devConfig: would set aside {data}/ModConfig/{n} -> {n}.prev" for n in FILES], lines)

    def test_dev_values_seed_ex_values_after_the_set_aside(self):
        # Fails if devValues is not read, the file is written before the old one is set aside, the
        # object is flattened or its boolean written as text, or no line names the file.
        self.workspace(VALUES)
        data = os.path.join(self.tmp, "data")
        self.seed(data)
        code, lines = self.reset()
        self.assertEqual(0, code, lines)
        seeded = os.path.join(data, "ModConfig", "ex_values.json")
        self.assertEqual({"exlib": {"AllowPlayRecorder": True}}, json.load(open(seeded)))
        self.assertEqual("stored ex_values.json", open(seeded + ".prev").read())
        self.assertEqual([f"devConfig: set aside {data}/ModConfig/{n} -> {n}.prev" for n in FILES]
                         + [f"devConfig: wrote {seeded} from devValues"], lines)

    def test_dev_values_create_a_missing_mod_config(self):
        # Fails if the write assumes the folder exists.
        self.workspace(VALUES)
        data = os.path.join(self.tmp, "data")
        code, lines = self.reset()
        self.assertEqual(0, code, lines)
        self.assertEqual(["ex_values.json"], self.listing(data))

    def test_dev_values_without_the_coded_key_change_nothing(self):
        # Fails if devValues is written outside a coded workspace.
        self.workspace('{"devValues": {"exlib": {"AllowPlayRecorder": true}}}')
        data = os.path.join(self.tmp, "data")
        self.seed(data)
        self.assertEqual((0, []), self.reset())
        self.assert_untouched(data)

    def test_keep_config_skips_the_dev_values(self):
        # Fails if -Keep skips the set aside but not the seeding.
        self.workspace(VALUES)
        data = os.path.join(self.tmp, "data")
        self.seed(data)
        self.assertEqual((0, []), self.reset("-Keep"))
        self.assert_untouched(data)

    def test_a_dry_run_names_the_dev_values_file_and_writes_nothing(self):
        # Fails if -DryRun writes the file or prints the "wrote" wording.
        self.workspace(VALUES)
        data = os.path.join(self.tmp, "data")
        self.seed(data)
        code, lines = self.reset("-DryRun")
        self.assertEqual(0, code, lines)
        self.assert_untouched(data)
        self.assertEqual(f"devConfig: would write {data}/ModConfig/ex_values.json from devValues", lines[-1])

    def test_a_missing_mod_config_is_skipped_without_creating_it(self):
        # Fails if the folder is created, or a missing file throws.
        self.workspace(CODED)
        data = os.path.join(self.tmp, "data")
        self.assertEqual((0, []), self.reset())
        self.assertFalse(os.path.exists(os.path.join(data, "ModConfig")))

    def test_only_the_file_that_exists_is_named(self):
        # Fails if a missing ex_recipes.json is reported or makes the loop stop.
        self.workspace(CODED)
        data = os.path.join(self.tmp, "data")
        self.seed(data, ("ex_values.json",))
        code, lines = self.reset()
        self.assertEqual((0, [f"devConfig: set aside {data}/ModConfig/ex_values.json -> ex_values.json.prev"]),
                         (code, lines))

    def test_an_existing_prev_is_replaced_and_only_one_generation_is_kept(self):
        # Fails if the rename stops on an existing .prev, or keeps the older one.
        self.workspace(CODED)
        data = os.path.join(self.tmp, "data")
        self.seed(data)
        touch(os.path.join(data, "ModConfig", "ex_values.json.prev"), "older")
        code, lines = self.reset()
        self.assertEqual(0, code, lines)
        self.assert_set_aside(data)
        self.assertEqual("stored ex_values.json", open(os.path.join(data, "ModConfig", "ex_values.json.prev")).read())
        self.assertEqual(sorted(f + ".prev" for f in FILES) + ["exmod_preferences.json", "other.json"],
                         self.listing(data))


@unittest.skipUnless(PWSH, "pwsh not found")
@unittest.skipIf(sys.platform == "win32", "the stubs map a Linux path under WSL")
class StartTests(Base):
    def setUp(self):
        super().setUp()
        self.c = os.path.join(self.tmp, "c")
        win = os.path.join(self.c, "Users", "A B", "AppData", "Local", "exmod")
        self.win_data = os.path.join(win, "data", "default")
        touch(os.path.join(win, "game", "1.22", "Vintagestory.exe"))
        touch(os.path.join(win, "game", "1.22", "Lib", "e_sqlite3.dll"))
        self.linux_store = os.path.join(self.home, ".local", "share", "exmod")
        self.linux_data = os.path.join(self.linux_store, "data", "default")
        touch(os.path.join(self.linux_store, "game", "1.22", "Vintagestory.dll"))
        touch(os.path.join(self.linux_store, "game", "1.22", "Lib", "libe_sqlite3.so"))

    def client(self, args, **env):
        base = {"TEST_C": self.c, "WSL_DISTRO_NAME": "test", "LOCALAPPDATA": os.path.join(self.tmp, "local")}
        base.update(env)
        argv = ", ".join(f"'{a}'" for a in args)
        return run(self.repo, WSL_STUBS + f"Invoke-Client @({argv})", self.home, base)

    def named(self, data, lines):
        return [l for l in lines if l.startswith("devConfig:") and data in l]

    def test_a_dry_run_of_the_windows_client_names_the_windows_data_folder_and_renames_nothing(self):
        # Fails if Invoke-WindowsClientFromWsl does not call Reset-DevConfig, passes it the data path
        # in its Windows form, or does not pass -DryRun on.
        self.workspace(CODED)
        self.seed(self.win_data)
        code, lines = self.client(["-NoBuild", "-DryRun"])
        self.assertEqual(0, code, lines)
        self.assertEqual([f"devConfig: would set aside {self.win_data}/ModConfig/{n} -> {n}.prev" for n in FILES],
                         self.named(self.win_data, lines))
        self.assert_untouched(self.win_data)

    def test_a_dry_run_of_the_windows_client_names_the_dev_values_file(self):
        # Fails if the client's reset call drops devValues, or -DryRun writes the file.
        self.workspace(VALUES)
        self.seed(self.win_data)
        code, lines = self.client(["-NoBuild", "-DryRun"])
        self.assertEqual(0, code, lines)
        self.assertIn(f"devConfig: would write {self.win_data}/ModConfig/ex_values.json from devValues",
                      self.named(self.win_data, lines))
        self.assert_untouched(self.win_data)

    def test_a_dry_run_of_the_linux_client_names_the_linux_data_folder_and_renames_nothing(self):
        # Fails if Invoke-Client's Linux branch does not call Reset-DevConfig or ignores -DryRun.
        self.workspace(CODED)
        self.seed(self.linux_data)
        code, lines = self.client(["-NoBuild", "-DryRun", "-Linux"])
        self.assertEqual(0, code, lines)
        self.assertEqual([f"devConfig: would set aside {self.linux_data}/ModConfig/{n} -> {n}.prev" for n in FILES],
                         self.named(self.linux_data, lines))
        self.assert_untouched(self.linux_data)

    def test_the_keep_flag_skips_the_reset_on_both_clients(self):
        # Fails if -KeepConfig is not a flag of client (it would take the next word as a value) or
        # is dropped on the way to the WSL branch.
        self.workspace(CODED)
        self.seed(self.win_data)
        self.seed(self.linux_data)
        for args in (["-NoBuild", "-DryRun", "-KeepConfig"], ["-NoBuild", "-DryRun", "-Linux", "-KeepConfig"]):
            code, lines = self.client(args)
            self.assertEqual(0, code, lines)
            self.assertEqual([], [l for l in lines if l.startswith("devConfig:")], args)

    def test_a_client_without_the_key_prints_no_devconfig_line(self):
        # Fails if either client branch resets without the key.
        self.workspace("{}")
        self.seed(self.win_data)
        self.seed(self.linux_data)
        for args in (["-NoBuild", "-DryRun"], ["-NoBuild", "-DryRun", "-Linux"]):
            code, lines = self.client(args)
            self.assertEqual([], [l for l in lines if l.startswith("devConfig:")], (args, lines))

    def test_a_real_linux_client_start_sets_the_files_aside_before_the_launch(self):
        # Fails if the reset is skipped outside -DryRun, or runs after the launch.
        self.workspace(CODED)
        self.seed(self.linux_data)
        code, lines = self.client(["-NoBuild", "-Linux"])
        self.assertEqual(0, code, lines)
        self.assert_set_aside(self.linux_data)
        at = [i for i, l in enumerate(lines) if l.startswith("devConfig:")]
        launch = [i for i, l in enumerate(lines) if l.startswith("launch:")]
        self.assertTrue(at and launch and max(at) < min(launch), lines)

    def server(self, args, data):
        argv = ", ".join(f"'{a}'" for a in args)
        body = ("function Resolve-SmokeServer { 'srv' }; function Publish-RunMods { 'mods' }; "
                "function dotnet { Write-Host \"dotnet: $args\"; $global:LASTEXITCODE = 0 }; "
                f"Invoke-Server @({argv}, '-NoBuild', '-DataPath', '{data}')")
        return run(self.repo, body, self.home)

    def test_the_server_sets_aside_on_its_data_path_and_keep_config_skips_it(self):
        # Fails if Invoke-Server does not call Reset-DevConfig on its -DataPath, runs it after the
        # server starts, or does not know -KeepConfig.
        self.workspace(CODED)
        data = os.path.join(self.tmp, "server")
        self.seed(data)
        code, lines = self.server(["-KeepConfig"], data)
        self.assertEqual(0, code, lines)
        self.assert_untouched(data)
        code, lines = self.server([], data)
        self.assertEqual(0, code, lines)
        self.assert_set_aside(data)
        self.assertEqual(f"devConfig: set aside {data}/ModConfig/ex_values.json -> ex_values.json.prev", lines[0])
        self.assertTrue(lines[-1].startswith("dotnet:"), lines)


@unittest.skipUnless(PWSH, "pwsh not found")
@unittest.skipIf(sys.platform == "win32", "the fake adapter and the Linux store are POSIX")
class AdapterTests(Base):
    def session(self, interop, key=True, **env):
        if key:
            self.workspace(CODED)
        store = os.path.join(self.home, ".local", "share", "exmod")
        c = os.path.join(self.tmp, "c")
        data = os.path.join(c, "Users", "A B", "AppData", "Local", "exmod", "data", "default") \
            if interop == "1" else os.path.join(store, "data", "default")
        self.seed(data)
        adapter.fake_vsdbg(os.path.join(self.tmp, "fake-vsdbg"))
        record = os.path.join(self.tmp, "record")
        launch = adapter.frame(adapter.launch_request(store, self.repo))
        e = exmod_env(os.path.join(self.tmp, "local"), TEST_REPO=self.repo, HOME=self.home, TEST_C=c,
                      TEST_INTEROP=interop, EXMOD_VSDBG=os.path.join(self.tmp, "fake-vsdbg"),
                      FAKE_RECORD=record, **env)
        s = adapter.Session(exmod_script(adapter.STUBS + adapter.ADAPTER), e, record,
                            [adapter.INITIALIZE + launch, adapter.TWO])
        return s, data, adapter.INITIALIZE + launch + adapter.TWO

    def test_a_windows_launch_sets_the_windows_data_folder_aside_and_reports_on_stderr(self):
        # Fails if Update-WindowsLaunch does not reset the folder after --dataPath, resets before it
        # is converted to its Linux view, or the line reaches stdout.
        s, data, _ = self.session("1")
        self.assertEqual(0, s.code, s.err)
        self.assert_set_aside(data)
        self.assertIn(f"devConfig: set aside {data}/ModConfig/ex_values.json -> ex_values.json.prev", s.err)
        self.assertEqual(adapter.CANNED, s.out)

    def test_a_linux_launch_sets_the_folder_aside_and_forwards_every_byte(self):
        # Fails if the Linux relay never reads the launch request, rewrites the frame, or drops the
        # byte-for-byte relay of the other messages.
        s, data, sent = self.session("0")
        self.assertEqual(0, s.code, s.err)
        self.assert_set_aside(data)
        self.assertEqual(sent, s.record)
        self.assertIn("devConfig: set aside", s.err)
        self.assertEqual(adapter.CANNED, s.out)

    def test_the_keep_variable_leaves_both_adapters_data_alone(self):
        # Fails if the adapter ignores $env:EXMOD_KEEP_CONFIG.
        for interop in ("1", "0"):
            s, data, _ = self.session(interop, EXMOD_KEEP_CONFIG="1")
            self.assertEqual(0, s.code, s.err)
            self.assert_untouched(data)
            shutil.rmtree(os.path.join(data, "ModConfig"))

    def test_a_launch_without_the_key_leaves_the_data_alone(self):
        # Fails if either adapter resets without the key.
        for interop in ("1", "0"):
            self.workspace("{}")
            s, data, _ = self.session(interop, key=False)
            self.assertEqual(0, s.code, s.err)
            self.assert_untouched(data)
            shutil.rmtree(os.path.join(data, "ModConfig"))


if __name__ == "__main__":
    unittest.main()
