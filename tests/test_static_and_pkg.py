#!/usr/bin/env python3
"""Static analysis, shell syntax/bashism checks, and package integrity tests."""

import os
import re
import shutil
import subprocess
import sys
import unittest
import zipfile

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))

REQUIRED_MODULE_SH = [
    "post-fs-data.sh",
    "service.sh",
    "auto_switch.sh",
    "action.sh",
    "customize.sh",
    os.path.join("lib", "common.sh"),
    os.path.join("lib", "cpu_thermal.sh"),
    os.path.join("lib", "user_lifecycle.sh"),
]

REQUIRED_ZIP_ENTRIES = [
    "module.prop",
    "config.conf",
    "post-fs-data.sh",
    "service.sh",
    "auto_switch.sh",
    "action.sh",
    "customize.sh",
    "lib/common.sh",
    "lib/cpu_thermal.sh",
    "lib/user_lifecycle.sh",
    "META-INF/com/google/android/update-binary",
    "META-INF/com/google/android/updater-script",
]


def find_sh_executable():
    """Locate a POSIX sh executable on Windows or Linux."""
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
    """Convert Windows path to POSIX /drive/... path if using MSYS/Git-Bash sh.exe."""
    if os.name == "nt" and sh_exe and "Git" in sh_exe:
        norm = os.path.abspath(path).replace("\\", "/")
        if len(norm) >= 2 and norm[1] == ":":
            return f"/{norm[0].lower()}{norm[2:]}"
        return norm
    return os.path.abspath(path)


def iter_module_shell_files():
    """Return existing root *.sh and lib/*.sh files (excluding tests/**)."""
    found = []
    for name in sorted(os.listdir(REPO_ROOT)):
        full = os.path.join(REPO_ROOT, name)
        if name.endswith(".sh") and os.path.isfile(full):
            found.append(full)
    lib_dir = os.path.join(REPO_ROOT, "lib")
    if os.path.isdir(lib_dir):
        for name in sorted(os.listdir(lib_dir)):
            full = os.path.join(lib_dir, name)
            if name.endswith(".sh") and os.path.isfile(full):
                found.append(full)
    return found


def iter_all_repo_shell_files():
    """Return all .sh files in repo (module scripts + tests/**), mocks/bin/*, and update-binary."""
    found = []
    for root, dirs, files in os.walk(REPO_ROOT):
        dirs[:] = [d for d in dirs if d != ".git"]
        norm_root = root.replace("\\", "/")
        in_mock_bin = norm_root.endswith("/tests/mocks/bin")
        for fname in sorted(files):
            if fname.endswith(".sh") or fname == "update-binary" or in_mock_bin:
                found.append(os.path.join(root, fname))
    return found


def strip_shell_comments(text):
    """Remove shell comment lines and trailing comments (# ...) conservatively."""
    lines = []
    for idx, line in enumerate(text.splitlines(), start=1):
        stripped = line.lstrip()
        if stripped.startswith("#"):
            continue
        # Remove inline comment when '#' is preceded by whitespace (not inside $#)
        code = re.sub(r"(^|\s)#.*$", "", line)
        lines.append((idx, code))
    return lines


def parse_semver(ver_str):
    ver = ver_str.strip().lstrip("vV")
    parts = ver.split(".")
    nums = []
    for p in parts:
        m = re.match(r"^(\d+)", p)
        nums.append(int(m.group(1)) if m else 0)
    while len(nums) < 3:
        nums.append(0)
    return tuple(nums[:3])


def parse_module_prop(content):
    props = {}
    for line in content.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        props[k.strip()] = v.strip()
    return props


class StaticAndPackageTests(unittest.TestCase):
    def test_required_module_scripts_exist(self):
        missing = [
            rel for rel in REQUIRED_MODULE_SH
            if not os.path.isfile(os.path.join(REPO_ROOT, rel))
        ]
        self.assertEqual(missing, [], f"Missing required module scripts: {missing}")

    def test_no_crlf_in_shell_files(self):
        bad = []
        for path in iter_all_repo_shell_files():
            with open(path, "rb") as f:
                if b"\r\n" in f.read():
                    bad.append(os.path.relpath(path, REPO_ROOT))
        self.assertEqual(bad, [], f"CRLF line endings found in shell files: {bad}")

    def test_sh_syntax_all_scripts(self):
        sh_exe = find_sh_executable()
        self.assertIsNotNone(sh_exe, "Could not locate POSIX sh executable")
        failures = []
        for path in iter_all_repo_shell_files():
            # Skip mock binaries only if not .sh, wait update-binary is checked too
            sh_path = to_sh_path(path, sh_exe)
            proc = subprocess.run(
                [sh_exe, "-n", sh_path],
                capture_output=True,
                text=True,
                check=False,
            )
            if proc.returncode != 0:
                rel = os.path.relpath(path, REPO_ROOT)
                failures.append(f"{rel}: {proc.stderr.strip()}")
        self.assertEqual(failures, [], "Syntax errors:\n" + "\n".join(failures))

    def test_no_bashisms_in_module_scripts(self):
        files = iter_module_shell_files()
        self.assertTrue(files, "No module shell scripts found")
        patterns = [
            ("declare -A", re.compile(r"\bdeclare\s+-[a-zA-Z]*[Aa]")),
            ("local -A", re.compile(r"\blocal\s+-[a-zA-Z]*[Aa]")),
            ("[[ ... ]]", re.compile(r"(?:^|[\s;|&(])\[\[(?:\s|$)")),
            ("<<< here-string", re.compile(r"<<<")),
            ("<(...) process substitution", re.compile(r"<\(")),
            ("${arr[key]} array indexing", re.compile(r"\$\{[A-Za-z_][A-Za-z0-9_]*\[[^\]]+\]\}")),
        ]
        violations = []
        for path in files:
            rel = os.path.relpath(path, REPO_ROOT)
            with open(path, "r", encoding="utf-8", errors="replace") as f:
                text = f.read()
            for lineno, code in strip_shell_comments(text):
                for label, rx in patterns:
                    if rx.search(code):
                        violations.append(f"{rel}:{lineno}: banned bashism '{label}' -> {code.strip()}")
        self.assertEqual(violations, [], "Bashism violations:\n" + "\n".join(violations))

    def test_no_hardcoded_ids_in_module_scripts(self):
        files = iter_module_shell_files()
        self.assertTrue(files, "No module shell scripts found")
        banned = [
            re.compile(r"\bpolicy0\b"),
            re.compile(r"\bpolicy4\b"),
            re.compile(r"\bpolicy7\b"),
            re.compile(r"users/10\b"),
            re.compile(r"users/11\b"),
            re.compile(r"\bthermal_zone0\b"),
            re.compile(r"\bthermal_zone74\b"),
        ]
        violations = []
        for path in files:
            rel = os.path.relpath(path, REPO_ROOT)
            with open(path, "r", encoding="utf-8", errors="replace") as f:
                text = f.read()
            for lineno, code in strip_shell_comments(text):
                for rx in banned:
                    if rx.search(code):
                        violations.append(f"{rel}:{lineno}: hardcoded ID ({rx.pattern}) -> {code.strip()}")
        self.assertEqual(violations, [], "Hardcoded ID violations:\n" + "\n".join(violations))

    def test_no_forbidden_commands_in_module_scripts(self):
        files = iter_module_shell_files()
        self.assertTrue(files, "No module shell scripts found")
        banned = [
            ("pm remove-user", re.compile(r"\bpm\s+remove-user\b")),
            ("setenforce 0", re.compile(r"\bsetenforce\s+0\b")),
            ("auto-reboot command", re.compile(r"(?:^|[;&|]\s*)reboot(?:\s|$)")),
        ]
        violations = []
        for path in files:
            rel = os.path.relpath(path, REPO_ROOT)
            with open(path, "r", encoding="utf-8", errors="replace") as f:
                text = f.read()
            for lineno, code in strip_shell_comments(text):
                for label, rx in banned:
                    if rx.search(code):
                        violations.append(f"{rel}:{lineno}: forbidden '{label}' -> {code.strip()}")
        self.assertEqual(violations, [], "Forbidden command violations:\n" + "\n".join(violations))

    def test_module_prop_version_incremented(self):
        prop_path = os.path.join(REPO_ROOT, "module.prop")
        self.assertTrue(os.path.isfile(prop_path), "module.prop missing")
        with open(prop_path, "r", encoding="utf-8") as f:
            props = parse_module_prop(f.read())
        self.assertEqual(props.get("id"), "nabu-global-helper")
        ver = props.get("version", "")
        self.assertGreater(
            parse_semver(ver),
            (2, 2, 1),
            f"version '{ver}' must be > v2.2.1",
        )
        ver_code = int(props.get("versionCode", "0"))
        self.assertGreater(ver_code, 221, f"versionCode {ver_code} must be > 221")

    def test_update_binary_kernelsu_compatible(self):
        ub_path = os.path.join(REPO_ROOT, "META-INF", "com", "google", "android", "update-binary")
        self.assertTrue(os.path.isfile(ub_path), "update-binary missing")
        with open(ub_path, "r", encoding="utf-8", errors="replace") as f:
            text = f.read()
        self.assertNotIn(
            "[ -f /data/adb/magisk/util_functions.sh ] || require_new_magisk",
            text,
            "update-binary must not abort when /data/adb/magisk/util_functions.sh is absent",
        )

    def test_github_workflow_includes_required_files(self):
        wf_path = os.path.join(REPO_ROOT, ".github", "workflows", "build-release.yml")
        self.assertTrue(os.path.isfile(wf_path), "build-release.yml missing")
        with open(wf_path, "r", encoding="utf-8", errors="replace") as f:
            text = f.read()
        for item in ("post-fs-data.sh", "config.conf", "lib"):
            self.assertIn(item, text, f"build-release.yml missing '{item}'")

    def test_build_py_and_zip_integrity(self):
        prop_path = os.path.join(REPO_ROOT, "module.prop")
        with open(prop_path, "r", encoding="utf-8") as f:
            props = parse_module_prop(f.read())
        mod_id = props.get("id", "nabu-global-helper")
        ver = props.get("version", "")
        self.assertGreater(parse_semver(ver), (2, 2, 1), f"module.prop version '{ver}' <= v2.2.1")

        proc = subprocess.run(
            [sys.executable, "build.py"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(
            proc.returncode,
            0,
            f"build.py failed:\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}",
        )

        zip_path = os.path.join(REPO_ROOT, f"{mod_id}-{ver}.zip")
        self.assertTrue(os.path.isfile(zip_path), f"Expected output ZIP missing: {zip_path}")

        with zipfile.ZipFile(zip_path, "r") as zf:
            names = set(zf.namelist())
            for req in REQUIRED_ZIP_ENTRIES:
                self.assertIn(req, names, f"ZIP missing required entry: {req}")
            for name in names:
                if name.endswith(".sh") or name.endswith("/update-binary"):
                    data = zf.read(name)
                    self.assertNotIn(b"\r\n", data, f"ZIP entry '{name}' contains CRLF")
            zip_props = parse_module_prop(zf.read("module.prop").decode("utf-8"))
            self.assertGreater(
                parse_semver(zip_props.get("version", "")),
                (2, 2, 1),
                "ZIP module.prop version must be > v2.2.1",
            )


if __name__ == "__main__":
    unittest.main(verbosity=2)
