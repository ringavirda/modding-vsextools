"""What every test that loads exmod.ps1 shares: the checkout root, the pwsh to run it with ($PWSH,
PATH, or the nearest .dotnet/tools above the checkout; None when there is none), the environment and the prelude
that keep a test off the Windows side of the machine it runs on, the network and the real store."""

import os
import shutil

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def _find_pwsh():
    if os.environ.get("PWSH"):
        return os.environ["PWSH"]
    if shutil.which("pwsh"):
        return shutil.which("pwsh")
    d = ROOT
    while True:
        p = os.path.join(d, ".dotnet", "tools", "pwsh")
        if os.access(p, os.X_OK):
            return p
        up = os.path.dirname(d)
        if up == d:
            return None
        d = up


PWSH = _find_pwsh()

# Defined after exmod.ps1 loads and before a test's body: Test-WslInterop is $false, and every
# Windows program exmod starts by name (cmd.exe through Invoke-WindowsCmd, reg, reg.exe, wsl.exe),
# Start-Process, Invoke-WebRequest and Invoke-RestMethod throw. A test body that turns interop on,
# installs or downloads must stub what it reaches.
PRELUDE = r"""
function Test-WslInterop { $false }
function Invoke-WindowsCmd { throw "cmd.exe reached in a test: $args" }
function reg { throw "reg reached in a test: $args" }
function reg.exe { throw "reg.exe reached in a test: $args" }
function wsl.exe { throw "wsl.exe reached in a test: $args" }
function Start-Process { throw "Start-Process reached in a test: $args" }
function Invoke-WebRequest { throw "download reached in a test: $args" }
function Invoke-RestMethod { throw "download reached in a test: $args" }
"""

# Register-ClientGpuPreference as a test sees it: one line, "gpu-stub: <exe>", " dry-run" appended
# under -DryRun; the registry is never read or written.
GPU_STUB = r"""
function Register-ClientGpuPreference([string]$ExePath, [switch]$DryRun) {
  Write-Host "gpu-stub: $ExePath$(if ($DryRun) { ' dry-run' })"
}
"""


def touch(path, text=""):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


MEMORY_VARS = ("EXMOD_MEMORY_GB", "EXMOD_HEAVY", "EXMOD_MEMORY_PRIORITY", "EXMOD_RUN_ID", "EXMOD_RUN_TRIGGER",
               "EXMOD_HOLD_PID", "EXMOD_HOLD_REPORT_S")


def exmod_env(local, **env):
    """The environment for a pwsh that runs exmod_script: this process's, with EXTOOLS_ROOT set to
    ROOT and LOCALAPPDATA to `local`, then `env` over both. `local` is a folder under the test's
    temporary directory, so on Windows the store (%LOCALAPPDATA%\\exmod) is never the user's. Unless
    the caller passes them, EXMOD_MEMORY_LOG is `local`/memory-peaks.jsonl, EXMOD_RUN_LOG `local`/test-runs.jsonl, EXMOD_PROC_DIR a folder that does not exist (no real-use admission, no sampling), EXMOD_TEST_HOSTS `none` (no remote test host, whatever ~/.config/exmod/hosts holds), EXMOD_MEMORY_DIR is `local`/memory and EXMOD_MEMINFO a meminfo file in `local`
    holding 64 GiB available, so no test touches the machine's memory budget or its MemAvailable. This process's
    EXMOD_MEMORY_GB, EXMOD_HEAVY and EXMOD_MEMORY_PRIORITY, EXMOD_RUN_ID, EXMOD_RUN_TRIGGER, EXMOD_HOLD_PID and EXMOD_HOLD_REPORT_S
    are not passed on."""
    meminfo = os.path.join(local, "meminfo")
    if "EXMOD_MEMINFO" not in env:
        touch(meminfo, "MemTotal:       67108864 kB\nMemAvailable:   67108864 kB\n")
    inherited = {k: v for k, v in os.environ.items() if k not in MEMORY_VARS}
    return {**inherited, "EXTOOLS_ROOT": ROOT, "LOCALAPPDATA": local,
            "EXMOD_MEMORY_DIR": os.path.join(local, "memory"), "EXMOD_MEMINFO": meminfo,
            "EXMOD_MEMORY_LOG": os.path.join(local, "memory-peaks.jsonl"),
            "EXMOD_RUN_LOG": os.path.join(local, "test-runs.jsonl"), "EXMOD_TEST_HOSTS": "none",
            "EXMOD_PROC_DIR": os.path.join(local, "noproc"), **env}


def exmod_script(body, stub_gpu=True):
    """The pwsh -Command text that dot-sources $env:EXTOOLS_ROOT/exmod.ps1 against $env:TEST_REPO
    with its load output discarded, runs PRELUDE and, unless stub_gpu is False, GPU_STUB, then
    `body`. The caller runs it in exmod_env with TEST_REPO set to a folder holding exmod.json."""
    return (". (Join-Path $env:EXTOOLS_ROOT 'exmod.ps1') -RepoRoot $env:TEST_REPO 6>$null; "
            + PRELUDE + (GPU_STUB if stub_gpu else "") + body)
