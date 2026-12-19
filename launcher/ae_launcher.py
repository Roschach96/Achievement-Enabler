r"""
Achievement_Enabler.exe - single-file launcher (built with PyInstaller).

Normal run (double-click / run from the game folder):
  1. Unpacks the bundled _Achievement_Enabler.bat + core\ + adapters\
     next to the .exe. Third-party adapter files are not bundled - the .bat
     reads them from %SystemDrive%\steamcmd\_AchievementEnabler\adapters\.
  2. Puts a temporary py.cmd / python.cmd shim first on PATH that points
     back at this .exe, so every existing `py` / `python` lookup in the
     .bat and .ps1 files uses the bundled Python - no Python install needed.
  3. Runs _Achievement_Enabler.bat and waits, showing [ERROR] / [WARN] /
     [FAIL] lines in red ([ OK ] in green). The .bat cleans up itself,
     core\ and adapters\ as before; if it did, the .exe deletes itself too.

Python mode (used by the shim and by scripts calling sys.executable):
  Achievement_Enabler.exe --ae-python [-3] script.py args...
  Achievement_Enabler.exe -m pip|playwright ...   /   -c "code"   /   --version
"""
import os
import queue
import runpy
import threading
import shutil
import subprocess
import sys
import tempfile

BAT_NAME = "_Achievement_Enabler.bat"
PAYLOAD_DIR = "ae_payload"
PY_FLAGS = {"-3", "-u", "-I", "-E", "-s", "-S", "-B", "-O", "-OO"}


# ── Python mode ──────────────────────────────────────────────────────────────
def is_python_mode(argv):
    if len(argv) < 2:
        return False
    a = argv[1]
    return (a in ("--ae-python", "-m", "-c", "--version", "-V") or a in PY_FLAGS
            or a.lower().endswith(".py"))


def run_python(args):
    if args and args[0] == "--ae-python":
        args = args[1:]
    while args and (args[0] in PY_FLAGS or args[0].startswith("-X") or args[0].startswith("-W")):
        args = args[1:] if args[0] not in ("-X", "-W") else args[2:]
    if not args:
        print("[ERROR] Bundled Python: no script given.")
        return 2
    if args[0] in ("--version", "-V"):
        print("Python " + sys.version.split()[0])
        return 0
    if args[0] == "-c":
        sys.argv = ["-c"] + args[2:]
        exec(compile(args[1], "<string>", "exec"), {"__name__": "__main__"})
        return 0
    if args[0] == "-m":
        mod, rest = args[1], args[2:]
        if mod == "pip":
            # Everything the scripts need is already bundled.
            print("[INFO] Bundled Python: packages are built in - pip step skipped.")
            return 0
        if mod == "playwright":
            from playwright.__main__ import main as pw_main
            sys.argv = ["playwright"] + rest
            try:
                pw_main()
            except SystemExit as e:
                return e.code if isinstance(e.code, int) else 0
            return 0
        sys.argv = [mod] + rest
        return _run(lambda: runpy.run_module(mod, run_name="__main__", alter_sys=True))

    # Output goes through the launcher's colour filter (a pipe) - keep it live.
    try:
        sys.stdout.reconfigure(line_buffering=True)
        sys.stderr.reconfigure(line_buffering=True)
    except Exception:
        pass
    script, rest = os.path.abspath(args[0]), args[1:]
    sys.argv = [script] + rest
    sys.path.insert(0, os.path.dirname(script))
    return _run(lambda: runpy.run_path(script, run_name="__main__"))


def _run(fn):
    try:
        fn()
    except SystemExit as e:
        if e.code is None:
            return 0
        if isinstance(e.code, int):
            return e.code
        print(e.code)
        return 1
    return 0


# ── Coloured console output ──────────────────────────────────────────────────
RED, GREEN, RESET = b"\x1b[91m", b"\x1b[92m", b"\x1b[0m"
# Line starts (after leading spaces) that get coloured.
MARKERS = ((b"[ERROR", RED), (b"[WARN", RED), (b"[FAIL", RED), (b"[ OK ]", GREEN))


def enable_vt():
    """Turn on ANSI colour handling in this console (Windows 10+)."""
    try:
        import ctypes
        k = ctypes.windll.kernel32
        h = k.GetStdHandle(-11)
        mode = ctypes.c_uint32()
        if k.GetConsoleMode(h, ctypes.byref(mode)):
            k.SetConsoleMode(h, mode.value | 0x0004)
            return True
    except Exception:
        pass
    return False


def pump_colored(stream, out, use_color):
    """Copy the child's output to the console byte by byte, colouring lines
    that start with a marker. Text without a line end (prompts such as
    "Select an option (1-3): ") is shown after a short pause instead of
    waiting for Enter."""
    q = queue.Queue()

    def reader():
        while True:
            chunk = os.read(stream.fileno(), 4096)
            q.put(chunk)
            if not chunk:
                return

    threading.Thread(target=reader, daemon=True).start()
    pending = b""        # start of the current line, colour not decided yet
    deciding = True      # still at the start of a line
    colored = False

    def flush_pending(color=None):
        nonlocal pending, deciding, colored
        if color and use_color:
            out.write(color)
            colored = True
        out.write(pending)
        pending, deciding = b"", False

    while True:
        try:
            chunk = q.get(timeout=0.15)
        except queue.Empty:
            if pending:
                flush_pending()
                out.flush()
            continue
        if not chunk:
            break
        for b in chunk:
            c = bytes((b,))
            if c in (b"\n", b"\r"):
                if pending:
                    flush_pending()
                if colored:
                    out.write(RESET)
                    colored = False
                out.write(c)
                deciding = True
                continue
            if not deciding:
                out.write(c)
                continue
            pending += c
            body = pending.lstrip(b" ")
            for marker, color in MARKERS:
                if body.startswith(marker):
                    flush_pending(color)
                    break
            else:
                if body and not any(m.startswith(body) for m, _ in MARKERS):
                    flush_pending()
        out.flush()
    if pending:
        flush_pending()
    if colored:
        out.write(RESET)
    out.flush()


# ── Launcher mode ────────────────────────────────────────────────────────────
def unpack(dest):
    src = os.path.join(getattr(sys, "_MEIPASS", os.path.dirname(__file__)), PAYLOAD_DIR)
    if not os.path.isdir(src):
        print("[ERROR] Bundled Achievement Enabler files are missing from this .exe.")
        return False
    for name in os.listdir(src):
        s, d = os.path.join(src, name), os.path.join(dest, name)
        if os.path.isdir(s):
            shutil.copytree(s, d, dirs_exist_ok=True)
        else:
            shutil.copy2(s, d)
    return True


def make_shim(exe):
    shim = tempfile.mkdtemp(prefix="AE_python_shim_")
    for name in ("py.cmd", "python.cmd"):
        with open(os.path.join(shim, name), "w", encoding="ascii", newline="\r\n") as f:
            f.write('@"%s" --ae-python %%*\n@exit /b %%errorlevel%%\n' % exe)
    return shim


def schedule_self_delete(exe):
    """Delete the .exe after this process has exited. The file stays locked
    for a while (the onefile bootloader first removes its temp folder, and
    Defender may be scanning it), so keep retrying for up to ~60 seconds."""
    cmd = ('cmd /d /c for /L %%i in (1,1,60) do @if exist "%s" '
           '(ping -n 2 127.0.0.1 >nul & del /f /q "%s" >nul 2>&1)') % (exe, exe)
    subprocess.Popen(cmd, creationflags=0x08000000 | 0x00000200,  # NO_WINDOW | NEW_PROCESS_GROUP
                     close_fds=True, cwd=os.environ.get("SystemRoot", "C:\\Windows"))


def launch():
    exe = os.path.abspath(sys.executable)
    game_folder = os.path.dirname(exe)
    if not unpack(game_folder):
        input("Press Enter to exit...")
        return 1

    shim = make_shim(exe)
    env = os.environ.copy()
    env["PATH"] = shim + os.pathsep + env.get("PATH", "")
    env["AE_BUNDLED_EXE"] = exe
    # Each bundled-Python call unpacks its own copy, so background jobs
    # (e.g. the SteamLadder refresh) survive this launcher exiting.
    env["PYINSTALLER_RESET_ENVIRONMENT"] = "1"

    env["PYTHONUNBUFFERED"] = "1"

    bat = os.path.join(game_folder, BAT_NAME)
    use_color = enable_vt()
    try:
        proc = subprocess.Popen(["cmd", "/c", bat], cwd=game_folder, env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        pump_colored(proc.stdout, sys.stdout.buffer, use_color)
        rc = proc.wait()
    finally:
        shutil.rmtree(shim, ignore_errors=True)

    # The .bat deletes itself only after a completed run (not after an
    # update/early exit) - mirror that for the .exe.
    if not os.path.exists(bat):
        schedule_self_delete(exe)
    return rc


if __name__ == "__main__":
    if is_python_mode(sys.argv):
        sys.exit(run_python(sys.argv[1:]))
    sys.exit(launch())
