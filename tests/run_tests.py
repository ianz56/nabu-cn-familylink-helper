#!/usr/bin/env python3
"""Host test orchestrator for Lite-Nabu v2.3.0."""

import argparse
import os
import shutil
import subprocess
import sys

TESTS_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(TESTS_DIR, ".."))

SHELL_SUITES = [
    "test_common.sh",
    "test_cpu_thermal.sh",
    "test_user_lifecycle.sh",
    "test_auto_switch.sh",
    "test_post_fs_data.sh",
    "test_gate2_regressions.sh",
]


def find_sh_executable():
    """Locate POSIX sh executable on Windows or Linux."""
    env_sh = os.environ.get("NABU_TEST_SH")
    if env_sh and os.path.isfile(env_sh):
        return env_sh
    candidates = [
        shutil.which("sh"),
        r"C:\Program Files\Git\bin\sh.exe",
        r"C:\Program Files\Git\usr\bin\sh.exe",
        "/bin/sh",
        "/usr/bin/sh",
    ]
    for cand in candidates:
        if cand and os.path.isfile(cand):
            return cand
    return None


def to_sh_path(path, sh_exe):
    """Convert Windows path to MSYS/Git-Bash POSIX path if needed."""
    if os.name == "nt" and sh_exe and "Git" in sh_exe:
        norm = os.path.abspath(path).replace("\\", "/")
        if len(norm) >= 2 and norm[1] == ":":
            return f"/{norm[0].lower()}{norm[2:]}"
        return norm
    return os.path.abspath(path)


def run_python_suite(sh_exe):
    print("=== Running Static & Package Integrity Suite (test_static_and_pkg.py) ===")
    env = os.environ.copy()
    if sh_exe:
        env["NABU_TEST_SH"] = sh_exe
    proc = subprocess.run(
        [sys.executable, os.path.join(TESTS_DIR, "test_static_and_pkg.py")],
        cwd=REPO_ROOT,
        env=env,
        check=False,
    )
    print()
    return proc.returncode == 0


def run_shell_suite(sh_exe, script_name):
    script_path = os.path.join(TESTS_DIR, script_name)
    print(f"=== Running Shell Suite ({script_name}) ===")
    if not os.path.isfile(script_path):
        print(f"  [FAIL] Missing test script: {script_path}\n")
        return False
    sh_script = to_sh_path(script_path, sh_exe)
    env = os.environ.copy()
    env.pop("REPO_ROOT", None)
    proc = subprocess.run(
        [sh_exe, sh_script],
        cwd=REPO_ROOT,
        env=env,
        check=False,
    )
    print()
    return proc.returncode == 0


def main():
    parser = argparse.ArgumentParser(description="Run Lite-Nabu automated tests")
    parser.add_argument(
        "--static-only",
        action="store_true",
        help="Run only static analysis and package integrity checks",
    )
    args = parser.parse_args()

    sh_exe = find_sh_executable()
    if not sh_exe:
        print("ERROR: Could not find POSIX 'sh' executable.", file=sys.stderr)
        return 1

    print(f"Using sh: {sh_exe}")
    print(f"Repo root: {REPO_ROOT}\n")

    results = []
    results.append(("test_static_and_pkg.py", run_python_suite(sh_exe)))

    if not args.static_only:
        for suite in SHELL_SUITES:
            results.append((suite, run_shell_suite(sh_exe, suite)))

    passed = sum(1 for _, ok in results if ok)
    failed = len(results) - passed

    print("========================================")
    print(f"Suites: {len(results)} total, {passed} passed, {failed} failed")
    for name, ok in results:
        status = "PASS" if ok else "FAIL"
        print(f"  [{status}] {name}")
    print("========================================")

    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
