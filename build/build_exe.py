"""
Builds dist\\Achievement_Enabler.exe (Windows only - PyInstaller can't cross-compile).

  py -3 build\\build_exe.py      (or just double-click build_exe.py)

Bundles _Achievement_Enabler.bat, core\\ and adapters\\ from this folder as they
are - including any third-party adapter files you put there yourself
(Origin Emulator, Origin Unwrapper, UplayR1-*, GoldbergUplayR2-*, steamstub
DLLs... - see the README; .gitignore keeps them out of git).

Optional: --payload <folder> takes the adapter files from another folder
instead (e.g. an extracted release zip); --payload backup uses AE's Backup
folder from %SystemDrive%\\steamcmd\\_AchievementEnabler\\backup_folder.cfg.
"""
import argparse
import ast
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


def find_payload_root(path):
    """Release zips may or may not wrap everything in one folder."""
    for dirpath, dirnames, filenames in os.walk(path):
        if "adapters" in dirnames or "_Achievement_Enabler.bat" in filenames:
            return dirpath
    return path


IGNORE = shutil.ignore_patterns(".git", "__pycache__", "*.pyc")


def _force_remove(func, path, _exc):
    """git marks its object files read-only - clear that and retry."""
    os.chmod(path, stat.S_IWRITE)
    func(path)


def stage(payload, staging):
    if os.path.isdir(staging):
        if sys.version_info >= (3, 12):
            shutil.rmtree(staging, onexc=_force_remove)
        else:
            shutil.rmtree(staging, onerror=_force_remove)
    os.makedirs(staging)
    if payload:
        src = find_payload_root(payload)
        for name in BUNDLE:
            p = os.path.join(src, name)
            if os.path.isdir(p):
                shutil.copytree(p, os.path.join(staging, name), dirs_exist_ok=True, ignore=IGNORE)
        print(f"[BUILD] Payload taken from: {src}")
    for name in BUNDLE:  # repo files win
        p = os.path.join(ROOT, name)
        if os.path.isdir(p):
            shutil.copytree(p, os.path.join(staging, name), dirs_exist_ok=True, ignore=IGNORE)
        else:
            shutil.copy2(p, os.path.join(staging, name))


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


def backup_folder_from_cfg():
    """AE's own Backup folder (asked once by the .bat) holds the last
    downloaded release, incl. the non-GitHub adapter files."""
    cfg = os.path.join(os.environ.get("SystemDrive", "C:") + "\\", "steamcmd",
                       "_AchievementEnabler", "backup_folder.cfg")
    try:
        raw = open(cfg, "rb").read()
    except OSError:
        return None
    # cmd's "echo >file" writes in the console (OEM) codepage, not UTF-8.
    for enc in ("utf-8-sig", "oem", "mbcs"):
        try:
            text = raw.decode(enc)
            break
        except (UnicodeDecodeError, LookupError):
            continue
    else:
        text = raw.decode("latin-1")
    path = (text.splitlines() or [""])[0].strip().strip('"')
    if path:
        print(f"[BUILD] Using Backup folder from {cfg}")
    return path or None


def main():
    if os.name != "nt":
        sys.exit("[BUILD] Must run on Windows.")
    ap = argparse.ArgumentParser()
    ap.add_argument("--payload", help="folder (or 'backup') to take third-party adapter files from")
    ap.add_argument("--out", default=os.path.join(ROOT, "dist"))
    args = ap.parse_args()
    if args.payload == "backup":
        args.payload = backup_folder_from_cfg()
    if args.payload and not os.path.isdir(args.payload):
        sys.exit(f"[BUILD] Payload folder not found: {args.payload}")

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

    stage(args.payload, staging)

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
