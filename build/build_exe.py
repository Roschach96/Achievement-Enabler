"""
Builds dist\\Achievement_Enabler.exe (Windows only - PyInstaller can't cross-compile).

  py -3 build\\build_exe.py      (or just double-click build_exe.py)

Bundles _Achievement_Enabler.bat, core\\ and adapters\\ from this folder.

Third-party adapter files (each adapter.json's "thirdparty_files": steamstub
DLLs, UplayR1-*, GoldbergUplayR2-*, Origin Emulator, Origin Unwrapper) are
never put into the .exe, even if they sit in adapters\\ here. At run time AE
reads them from %SystemDrive%\\steamcmd\\_AchievementEnabler\\adapters\\<id>\\
(core\\common\\sync_thirdparty_adapters.ps1).

Login/credential files (dummy_account.txt etc.) are never bundled either.
"""
import argparse
import ast
import fnmatch
import json
import importlib.util
import os
import shutil
import stat
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BUNDLE = ["_Achievement_Enabler.bat", "core", "adapters"]
BASE_PACKAGES = ["pyinstaller", "requests", "beautifulsoup4", "playwright"]


def pip(*args):
    subprocess.check_call([sys.executable, "-m", "pip", "install", "--upgrade", *args])


IGNORE = shutil.ignore_patterns(".git", "__pycache__", "*.pyc")

# Never shipped in the .exe: credentials, login/session data, generator output.
SECRET_PATTERNS = ["dummy_account.txt", "my_login.txt", "account_name.txt",
                   "refresh_tokens.json", "*refresh*token*", "connection_log.txt",
                   "*.session", "login*.txt", "user_steam_id.txt"]


def _force_remove(func, path, _exc):
    """git marks its object files read-only - clear that and retry."""
    os.chmod(path, stat.S_IWRITE)
    func(path)


def stage(staging):
    if os.path.isdir(staging):
        if sys.version_info >= (3, 12):
            shutil.rmtree(staging, onexc=_force_remove)
        else:
            shutil.rmtree(staging, onerror=_force_remove)
    os.makedirs(staging)
    for name in BUNDLE:
        p = os.path.join(ROOT, name)
        if os.path.isdir(p):
            shutil.copytree(p, os.path.join(staging, name), dirs_exist_ok=True, ignore=IGNORE)
        else:
            shutil.copy2(p, os.path.join(staging, name))
    strip_thirdparty(staging)
    strip_secrets(staging)


def _remove(path):
    if os.path.isdir(path):
        shutil.rmtree(path, onerror=_force_remove)
    else:
        os.chmod(path, stat.S_IWRITE)
        os.remove(path)


def strip_thirdparty(staging):
    """Drop every adapter's "thirdparty_files" (top-level file or folder,
    wildcards allowed) from the staged adapters\\."""
    root = os.path.join(staging, "adapters")
    for adapter in sorted(os.listdir(root)) if os.path.isdir(root) else []:
        adir = os.path.join(root, adapter)
        meta = os.path.join(adir, "adapter.json")
        if not os.path.isfile(meta):
            continue
        try:
            globs = json.load(open(meta, encoding="utf-8-sig")).get("thirdparty_files") or []
        except ValueError:
            continue
        tops = {g.replace("/", "\\").split("\\")[0] for g in globs if g}
        for entry in os.listdir(adir):
            if any(fnmatch.fnmatch(entry.lower(), t.lower()) for t in tops):
                _remove(os.path.join(adir, entry))
                print(f"[BUILD] Left out third-party file: adapters\\{adapter}\\{entry}")


def strip_secrets(staging):
    for dirpath, dirnames, filenames in os.walk(staging):
        for f in filenames:
            if any(fnmatch.fnmatch(f.lower(), p) for p in SECRET_PATTERNS):
                _remove(os.path.join(dirpath, f))
                print(f"[BUILD] Left out credential file: {os.path.relpath(os.path.join(dirpath, f), staging)}")


def imports_in_tree(staging):
    """Top-level modules imported by every bundled .py (they run via runpy,
    so PyInstaller can't see them on its own)."""
    names, local = set(), set()
    for dirpath, _, files in os.walk(staging):
        for f in files:
            if not f.endswith(".py"):
                continue
            local.add(f[:-3])
            try:
                tree = ast.parse(open(os.path.join(dirpath, f), encoding="utf-8", errors="replace").read())
            except SyntaxError:
                continue
            for n in ast.walk(tree):
                if isinstance(n, ast.Import):
                    names.update(a.name.split(".")[0] for a in n.names)
                elif isinstance(n, ast.ImportFrom) and n.module and not n.level:
                    names.add(n.module.split(".")[0])
    return sorted(n for n in names - local if importlib.util.find_spec(n) is not None)


def main():
    if os.name != "nt":
        sys.exit("[BUILD] Must run on Windows.")
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=os.path.join(ROOT, "dist"))
    args = ap.parse_args()

    staging = os.path.join(ROOT, "build", "_staging")
    # Remove the previous .exe first, so a failed build can't leave an old
    # version in dist\ that looks like the new one.
    old_exe = os.path.join(args.out, "Achievement_Enabler.exe")
    if os.path.exists(old_exe):
        try:
            os.remove(old_exe)
            print(f"[BUILD] Deleted the previous {old_exe}")
        except OSError as e:
            sys.exit(f"[BUILD] Could not delete the previous {old_exe} ({e.strerror}) - "
                     "close it if it is running and try again.")

    stage(staging)

    pip(*BASE_PACKAGES)
    for dirpath, _, files in os.walk(staging):
        if "requirements.txt" in files:
            print(f"[BUILD] Installing {os.path.join(dirpath, 'requirements.txt')}")
            pip("-r", os.path.join(dirpath, "requirements.txt"))

    mods = imports_in_tree(staging)
    print(f"[BUILD] Bundled modules: {', '.join(mods)}")

    cmd = [sys.executable, "-m", "PyInstaller", "--noconfirm", "--clean", "--onefile",
           "--console", "--name", "Achievement_Enabler",
           "--distpath", args.out, "--workpath", os.path.join(ROOT, "build", "_work"),
           "--specpath", os.path.join(ROOT, "build", "_work"),
           "--add-data", f"{staging}{os.pathsep}ae_payload",
           "--collect-all", "playwright"]
    for m in mods:
        cmd += ["--hidden-import", m]
        if m not in sys.stdlib_module_names:
            cmd += ["--collect-submodules", m]
    cmd.append(os.path.join(ROOT, "launcher", "ae_launcher.py"))
    subprocess.check_call(cmd)
    print(f"[BUILD] Done: {os.path.join(args.out, 'Achievement_Enabler.exe')}")


def started_by_double_click():
    """True if this console window exists only for us (Explorer double-click)."""
    try:
        import ctypes
        return ctypes.windll.kernel32.GetConsoleProcessList((ctypes.c_uint * 4)(), 4) <= 2
    except Exception:
        return False


if __name__ == "__main__":
    pause = started_by_double_click()
    try:
        main()
    except SystemExit as e:
        if e.code not in (None, 0):
            print(e.code if isinstance(e.code, str) else f"[BUILD] Failed (exit code {e.code}).")
    except Exception:
        import traceback
        traceback.print_exc()
        print("[BUILD] Failed.")
    finally:
        if pause:
            input("\nPress Enter to close...")
