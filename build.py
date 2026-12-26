#!/usr/bin/env python3
"""Build script for Nabu Global Auto-Switch & Display Helper module.

Packages all module files into a flashable KernelSU/Magisk/APatch ZIP archive.
Reads module id and version dynamically from module.prop and normalizes
shell scripts, installer metadata, and config files to LF line endings.
"""

import os
import sys
import zipfile

ROOT_FILES = [
    "module.prop",
    "config.conf",
    "post-fs-data.sh",
    "service.sh",
    "action.sh",
    "auto_switch.sh",
    "customize.sh",
    os.path.join("META-INF", "com", "google", "android", "update-binary"),
    os.path.join("META-INF", "com", "google", "android", "updater-script"),
]

LF_NORMALIZE_BASENAMES = {
    "update-binary",
    "updater-script",
    "module.prop",
    "config.conf",
}


def read_module_metadata(prop_path="module.prop"):
    """Parse id and version from module.prop."""
    if not os.path.isfile(prop_path):
        raise FileNotFoundError(f"Missing required metadata file: {prop_path}")

    meta = {}
    with open(prop_path, "r", encoding="utf-8") as f:
        for raw_line in f:
            line = raw_line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            meta[key.strip()] = value.strip()

    module_id = meta.get("id", "")
    version = meta.get("version", "")
    if not module_id or not version:
        raise ValueError("module.prop must define both 'id' and 'version'")
    return module_id, version


def needs_lf_normalization(local_path):
    """Return True for shell scripts, installer scripts, and module configs."""
    _, ext = os.path.splitext(local_path)
    basename = os.path.basename(local_path)
    return ext == ".sh" or basename in LF_NORMALIZE_BASENAMES


def is_executable_entry(local_path):
    """Return True if entry should carry executable UNIX mode in the ZIP."""
    _, ext = os.path.splitext(local_path)
    basename = os.path.basename(local_path)
    return ext == ".sh" or basename == "update-binary"


def add_file(zf, local_path, archive_path):
    """Add a file to the ZIP archive, normalizing LF where required."""
    zinfo = zipfile.ZipInfo(archive_path)
    zinfo.compress_type = zipfile.ZIP_DEFLATED
    mode = 0o755 if is_executable_entry(local_path) else 0o644
    zinfo.external_attr = (0o100000 | mode) << 16

    if needs_lf_normalization(local_path):
        with open(local_path, "rb") as f:
            content = f.read().replace(b"\r\n", b"\n")
        zf.writestr(zinfo, content)
        print(f"  + {archive_path} (LF normalized)")
    else:
        with open(local_path, "rb") as f:
            zf.writestr(zinfo, f.read())
        print(f"  + {archive_path}")


def collect_lib_files():
    """Collect all .sh files under the 'lib' directory."""
    if not os.path.isdir("lib"):
        return []
    lib_files = []
    for root, _dirs, files in os.walk("lib"):
        for fname in sorted(files):
            if fname.endswith(".sh"):
                lib_files.append(os.path.join(root, fname))
    return sorted(lib_files)


def collect_system_files():
    """Recursively collect optional files under the 'system' directory."""
    system_files = []
    if os.path.isdir("system"):
        for root, _dirs, files in os.walk("system"):
            for fname in sorted(files):
                system_files.append(os.path.join(root, fname))
    return sorted(system_files)


def main():
    try:
        module_id, version = read_module_metadata("module.prop")
    except (OSError, ValueError) as exc:
        print(f"Error: {exc}", file=sys.stderr)
        sys.exit(1)

    lib_files = collect_lib_files()
    missing = [path for path in ROOT_FILES if not os.path.isfile(path)]
    if not lib_files:
        missing.append("lib/*.sh")

    if missing:
        print("Build failed: missing required source file(s):", file=sys.stderr)
        for path in missing:
            print(f"  - {path}", file=sys.stderr)
        sys.exit(1)

    zip_name = f"{module_id}-{version}.zip"
    zip_path = os.path.join(os.getcwd(), zip_name)

    if os.path.exists(zip_path):
        os.remove(zip_path)
        print(f"Removed old {zip_name}")

    print(f"Building {zip_name} ...")

    files_to_include = list(ROOT_FILES) + lib_files + collect_system_files()

    with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED) as zf:
        for file_path in files_to_include:
            archive_path = file_path.replace(os.sep, "/")
            add_file(zf, file_path, archive_path)

    if os.path.exists(zip_path):
        size = os.path.getsize(zip_path)
        print()
        print("Build successful!")
        print(f"Output: {zip_name} ({size:,} bytes)")
    else:
        print("Build failed!", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
