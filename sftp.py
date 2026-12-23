"""Graphical SFTP operations over local OpenSSH's binary SFTP v3 subsystem.

Stdout contains exactly one JSON result. --session serves fresh directory requests
through a private, ephemeral local mailbox; no remote shell commands are generated.
Python 3.8+, Tk for dialogs, and OpenSSH 8.4+ (forced askpass) are required;
Windows OpenSSH before 8.4 works only without password or host-key prompts.
Windows additionally uses the .NET Framework compiler once per helper revision.
"""

import argparse
import contextlib
import functools
import hashlib
import importlib.util
import json
import math
import os
from pathlib import Path
import posixpath
import queue
import re
import select
import shlex
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
import uuid

# Isolated Python (-I) omits the script directory. Only trust bundled siblings.
_plugin_dir = os.path.dirname(os.path.realpath(__file__))
if not sys.path or sys.path[0] != _plugin_dir:
    sys.path.insert(0, _plugin_dir)

import sftp_i18n
from sftp_i18n import tr

# OpenSSH sftp keeps 64 requests of 32 KiB in flight; so do transfers here.
CHUNK = 32768
WINDOW = 64
# Rows beyond this are counted but not sent, keeping the Luau view inside its budget.
MAX_ENTRIES = 2000
MAX_FOLDER_DEPTH = 32
PARTIAL_PREVIEW_BYTES = 262144  # 256 KiB


def _wait_readable_posix(fd, wake_fd=None, timeout=None):
    """Wait until fd (or optional wake_fd) is readable without holding Python I/O locks."""
    fds = [fd] if wake_fd is None else [fd, wake_fd]
    try:
        if hasattr(select, "poll") and max(fds) >= 1024:
            poller = select.poll()
            for item in fds:
                poller.register(item, select.POLLIN)
            timeout_ms = None if timeout is None else max(0, int(timeout * 1000))
            events = poller.poll(timeout_ms)
            if not events:
                return "timeout"
            ready_fds = {ready_fd for ready_fd, _ in events}
            if wake_fd is not None and wake_fd in ready_fds:
                return "wake"
            if fd in ready_fds:
                return "fd"
            return "timeout"
        readable, _, _ = select.select(fds, [], [], timeout)
    except InterruptedError:
        return "timeout"
    if wake_fd is not None and wake_fd in readable:
        return "wake"
    if fd in readable:
        return "fd"
    return "timeout"


class SftpError(Exception):
    pass


class StatusError(SftpError):
    def __init__(self, code):
        self.code = code
        super().__init__(tr({
            1: "native.sftp.unexpectedEof", 2: "native.sftp.remoteMissing",
            3: "native.sftp.remoteDenied", 4: "native.sftp.serverFailure",
            5: "native.sftp.rejectedPacket", 6: "native.sftp.noConnection",
            7: "native.sftp.lost", 8: "native.sftp.unsupported",
        }.get(code, "native.sftp.serverError")))


def u32(value):
    return struct.pack(">I", value)


def string(value):
    if isinstance(value, str):
        value = value.encode("utf-8", "surrogateescape")
    return u32(len(value)) + value


class Packet:
    def __init__(self, data):
        self.data = data
        self.offset = 0

    def take(self, count):
        end = self.offset + count
        if end > len(self.data):
            raise SftpError(tr("native.sftp.truncated"))
        value = self.data[self.offset:end]
        self.offset = end
        return value

    def uint(self):
        return struct.unpack(">I", self.take(4))[0]

    def string(self):
        return self.take(self.uint())

    def path(self):
        # Remote names are opaque bytes; only display() turns them into text.
        return self.string()

    def attrs(self):
        flags = self.uint()
        if flags & ~0x8000000F:
            raise SftpError(tr("native.sftp.attributes"))
        attrs = {}
        if flags & 1:
            attrs["size"] = struct.unpack(">Q", self.take(8))[0]
        if flags & 2:
            self.take(8)
        if flags & 4:
            attrs["mode"] = self.uint()
        if flags & 8:
            self.uint()
            attrs["modified"] = self.uint()
        if flags & 0x80000000:
            for _ in range(self.uint()):
                self.string()
                self.string()
        return attrs


def display(raw):
    return raw.decode("utf-8", "replace")


def describe(raw):
    """JSON-safe text plus, only when lossy, the hex bytes Luau passes back via --raw-path."""
    try:
        return {"path": raw.decode("utf-8")}
    except UnicodeDecodeError:
        return {"path": display(raw), "raw": raw.hex()}


RESERVED = {"CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"} | {
    prefix + digit for prefix in ("COM", "LPT") for digit in "123456789\u00b9\u00b2\u00b3"
}


def local_name(name, windows=os.name == "nt"):
    """Sanitized save-dialog suggestion; the remote name itself is never altered."""
    name = "".join("_" if ord(ch) < 32 or ch == "\x7f" or ch == "/" else ch for ch in name)
    if windows:
        name = re.sub(r'[\\:<>"|?*]', "_", name).rstrip(" .")
        if name.split(".", 1)[0].rstrip(" ").upper() in RESERVED:
            name = "_" + name
    return name if name not in ("", ".", "..") else "download"


def human_size(num):
    if not isinstance(num, int) or num < 0:
        return "0 B"
    if num < 1024:
        return "%d B" % num
    value = float(num)
    for unit in ("KiB", "MiB", "GiB", "TiB"):
        value /= 1024.0
        if value < 1024.0 or unit == "TiB":
            return "%.1f %s" % (value, unit)
    return "%d B" % num


def ensure_private_dir(local_dir):
    folder = Path(local_dir).resolve()
    folder.mkdir(parents=True, exist_ok=True)
    if os.name == "nt":
        from sftp_windows import protect
        protect(folder, directory=True)
    else:
        folder.chmod(0o700)
    return folder


def protect_private_file(path):
    if os.name == "nt":
        from sftp_windows import protect
        protect(path)
    else:
        os.chmod(path, 0o600)


def win_replace(src, dst):
    """Retry os.replace on Windows sharing/AV/indexer contention (WinError 5/32/33)."""
    if os.name != "nt":
        os.replace(src, dst)
        return
    deadline = time.monotonic() + 0.5
    while True:
        try:
            os.replace(src, dst)
            return
        except OSError as err:
            if getattr(err, "winerror", None) in (5, 32, 33) and time.monotonic() < deadline:
                time.sleep(0.015)
                continue
            raise


def _dir_visit_key(path, st):
    """Identify directories by (dev, ino) when available, else normalized realpath."""
    if st.st_ino != 0:
        return ("ino", st.st_dev, st.st_ino)
    return ("path", os.path.normcase(os.path.realpath(path)))


def prune_preview_dir(folder, max_files=32):
    """Keep at most `max_files` cached preview files and purge stale temp files."""
    try:
        entries = []
        now = time.time()
        with os.scandir(folder) as it:
            for item in it:
                try:
                    if not item.is_file(follow_symlinks=False):
                        continue
                    st = item.stat(follow_symlinks=False)
                except OSError:
                    continue
                if item.name.startswith(".tern-preview-"):
                    if now - st.st_mtime > 60:
                        with contextlib.suppress(OSError):
                            os.unlink(item.path)
                    continue
                entries.append((st.st_mtime, item.path))
        if len(entries) > max_files:
            entries.sort(key=lambda pair: pair[0], reverse=True)
            for _mtime, path in entries[max_files:]:
                with contextlib.suppress(OSError):
                    os.unlink(path)
    except OSError:
        pass


def _has_macos_osascript():
    return sys.platform == "darwin" and os.path.exists("/usr/bin/osascript")


PICKERS = ("choose_dir", "choose_upload_dir", "choose_files")


class Dialogs:
    def __init__(self, limit):
        self.root = None
        # Each dialog may stay open this long; it is not part of the SFTP idle timeout.
        self.limit = limit

    def _run_osascript(self, script, *args, language="AppleScript"):
        try:
            res = subprocess.run(
                ["/usr/bin/osascript", "-l", language, "-e", script, "--", *args],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                timeout=max(1.0, float(self.limit)),
            )
        except subprocess.TimeoutExpired:
            raise SftpError(tr("native.sftp.dialogTimeout")) from None
        except OSError:
            raise SftpError(tr("native.sftp.desktop")) from None
        if res.returncode != 0:
            raise SftpError(tr("native.sftp.desktop"))
        return res.stdout.decode("utf-8", "replace").rstrip("\r\n")

    def get(self):
        if self.root is None:
            try:
                import tkinter as tk
                import _tkinter  # noqa: F401
            except ImportError:
                raise SftpError(tr("native.sftp.tkMissing")) from None
            try:
                self.root = tk.Tk()
                self.root.withdraw()
                self.root.attributes("-topmost", True)
            except Exception:
                raise SftpError(tr("native.sftp.tkDesktop")) from None
        return self.root

    def modal(self, show):
        root = self.get()
        timer = root.after(max(1, int(self.limit * 1000)), self.expire)
        try:
            return show(root)
        except Exception:
            if self.root is None:
                raise SftpError(tr("native.sftp.dialogTimeout")) from None
            raise
        finally:
            if self.root is not None:
                with contextlib.suppress(Exception):
                    root.after_cancel(timer)

    def expire(self):
        root, self.root = self.root, None
        with contextlib.suppress(Exception):
            root.destroy()

    def choose_files(self):
        if _has_macos_osascript():
            # JSON preserves commas, newlines and trailing whitespace in paths.
            result = self._run_osascript(
                """
                function run(argv) {
                    const app = Application.currentApplication();
                    app.includeStandardAdditions = true;
                    try {
                        const files = app.chooseFile({withPrompt: argv[0], multipleSelectionsAllowed: true});
                        return JSON.stringify(files.map(function(file) { return file.toString(); }));
                    } catch (error) {
                        if (error.errorNumber === -128) return "[]";
                        throw error;
                    }
                }
                """,
                tr("native.sftp.uploadFiles"),
                language="JavaScript",
            )
            return json.loads(result)
        self.get()
        from tkinter import filedialog
        return self.modal(lambda root: filedialog.askopenfilenames(title=tr("native.sftp.uploadFiles"), parent=root))

    def pick(self, op, headless):
        if headless:
            raise SftpError(tr("native.sftp.localPath"))
        if op == "choose_files":
            paths = self.choose_files()
            if paths:
                return {"ok": True, "paths": [os.path.abspath(path) for path in paths]}
        else:
            chosen = self.choose_dir(tr("native.sftp.uploadFolder" if op == "choose_upload_dir" else "native.sftp.downloadSelected"))
            if chosen:
                return {"ok": True, "local": os.path.abspath(chosen)}
        return {"ok": True, "cancelled": True}

    def upload(self):
        if _has_macos_osascript():
            return self._run_osascript(
                'on run argv\n'
                '  try\n'
                '    set f to choose file with prompt (item 1 of argv)\n'
                '    return POSIX path of f\n'
                '  on error number -128\n'
                '    return ""\n'
                '  end try\n'
                'end run',
                tr("native.sftp.uploadFile"),
            )
        from tkinter import filedialog
        return self.modal(lambda root: filedialog.askopenfilename(title=tr("native.sftp.uploadFile"), parent=root))

    def download(self, name):
        if _has_macos_osascript():
            return self._run_osascript(
                'on run argv\n'
                '  set defName to item 1 of argv\n'
                '  try\n'
                '    set f to choose file name with prompt (item 2 of argv) default name defName\n'
                '    return POSIX path of f\n'
                '  on error number -128\n'
                '    return ""\n'
                '  end try\n'
                'end run',
                local_name(name), tr("native.sftp.downloadFile"),
            )
        from tkinter import filedialog
        return self.modal(lambda root: filedialog.asksaveasfilename(
            title=tr("native.sftp.downloadFile"), initialfile=local_name(name), confirmoverwrite=False, parent=root,
        ))

    def choose_dir(self, title=None):
        if title is None:
            title = tr("native.sftp.downloadFolder")
        if _has_macos_osascript():
            return self._run_osascript(
                'on run argv\n'
                '  try\n'
                '    set d to choose folder with prompt (item 1 of argv)\n'
                '    return POSIX path of d\n'
                '  on error number -128\n'
                '    return ""\n'
                '  end try\n'
                'end run',
                title,
            )
        self.get()
        from tkinter import filedialog
        return self.modal(lambda root: filedialog.askdirectory(title=title, parent=root))

    def overwrite(self, path):
        title = tr("native.sftp.replaceTitle")
        message = tr("native.sftp.replacePrompt") + "\n\n" + path
        if _has_macos_osascript():
            ans = self._run_osascript(
                'on run argv\n'
                '  set replaceLabel to item 4 of argv\n'
                '  try\n'
                '    set res to display dialog (item 1 of argv) with title (item 2 of argv) buttons {(item 3 of argv), replaceLabel} default button 1 cancel button 1 with icon caution\n'
                '    if button returned of res is replaceLabel then return "yes"\n'
                '    return "no"\n'
                '  on error number -128\n'
                '    return "no"\n'
                '  end try\n'
                'end run',
                message, title, tr("native.sftp.cancel"), tr("native.sftp.replace"),
            )
            return ans == "yes"
        from tkinter import messagebox
        return self.modal(lambda root: messagebox.askyesno(
            title, message,
            parent=root, default="no", icon="warning",
        ))

    def close(self):
        if self.root is not None:
            with contextlib.suppress(Exception):
                self.root.destroy()


class Askpass:
    def __init__(self, args):
        self.args = args
        self.temporary = None
        self.active_marker = None

    def askpass_dir(self):
        if self.args.data:
            return Path(self.args.data).resolve() / "askpass"
        if self.args.askpass:
            return Path(self.args.askpass).resolve().parent
        return Path(self.args.config).resolve().parent.parent / "askpass"

    def _apply_display_env(self, env):
        # Older OpenSSH gates askpass on DISPLAY even when it is forced; never
        # point a Wayland session (or an existing X display) somewhere else.
        if not env.get("DISPLAY") and not env.get("WAYLAND_DISPLAY"):
            env["DISPLAY"] = ":0"
            # On macOS/Windows Tk uses native windowing without DISPLAY; only Linux/BSD or --headless is displayless.
            if getattr(self.args, "headless", False) or (os.name != "nt" and sys.platform != "darwin"):
                env["TERN_SFTP_FAKE_DISPLAY"] = "1"
            else:
                env.pop("TERN_SFTP_FAKE_DISPLAY", None)
        else:
            env.pop("TERN_SFTP_FAKE_DISPLAY", None)

    def environment(self):
        env = os.environ.copy()
        script = str(Path(__file__).resolve().with_name("sftp_askpass.py"))
        ask_dir = self.askpass_dir()
        env["TERN_SFTP_PYTHON"] = sys.executable
        env["TERN_SFTP_LOCALE"] = sftp_i18n.current_locale()
        env["TERN_SFTP_ASKPASS_SCRIPT"] = script
        env["TERN_SFTP_SAVED_ASKPASS"] = os.path.abspath(self.args.askpass) if self.args.askpass else ""
        env["TERN_SFTP_ASKPASS_DIR"] = str(ask_dir)
        env["SSH_ASKPASS_REQUIRE"] = "force"
        self._apply_display_env(env)
        env["LC_ALL"] = "C"
        if os.name == "nt":
            ask_dir.mkdir(parents=True, exist_ok=True)
            self.active_marker = str(ask_dir / (".sftp-askpass-active-" + uuid.uuid4().hex))
            env["TERN_SFTP_ASKPASS_ACTIVE"] = self.active_marker
            env["SSH_ASKPASS"] = self.windows_helper()
        else:
            env["SHELL"] = "/bin/sh"
            self.temporary = tempfile.TemporaryDirectory(prefix="tern-sftp-askpass-")
            self.active_marker = str(Path(self.temporary.name) / "active")
            env["TERN_SFTP_ASKPASS_ACTIVE"] = self.active_marker
            wrapper = Path(self.temporary.name) / "askpass"
            wrapper.write_text(
                "#!/bin/sh\nexec " + shlex.quote(sys.executable) + " " + shlex.quote(script) + ' "$@"\n',
                encoding="utf-8",
            )
            wrapper.chmod(0o700)
            env["SSH_ASKPASS"] = str(wrapper)
        return env

    def mux_environment(self):
        env = os.environ.copy()
        script = str(Path(__file__).resolve().with_name("sftp_askpass.py"))
        ask_dir = self.askpass_dir()
        ask_dir.mkdir(parents=True, exist_ok=True)
        if os.name == "nt":
            from sftp_windows import protect
            protect(ask_dir, directory=True)
        else:
            ask_dir.chmod(0o700)
        saved_askpass = os.path.abspath(self.args.askpass) if self.args.askpass else ""
        if saved_askpass and os.path.isfile(saved_askpass):
            if os.name == "nt":
                from sftp_windows import protect
                protect(saved_askpass)
            env["TSM_MUX_ASKPASS"] = saved_askpass
        else:
            env.pop("TSM_MUX_ASKPASS", None)
        env["TSM_MUX_SPEC"] = os.path.abspath(self.args.mux_spec)
        env["TSM_MUX_ASKPASS_DIR"] = str(ask_dir)
        env["TSM_MUX_WINDOW"] = env.get("TERN_SFTP_WINDOW") or env.get("SSH_MANAGER_WINDOW") or ""
        if env.get("SSH_MANAGER_REMOTE_READY") == "1":
            env["TSM_MUX_REMOTE_READY"] = "1"
        env["TERN_SFTP_PYTHON"] = sys.executable
        env["TERN_SFTP_LOCALE"] = sftp_i18n.current_locale()
        env["TERN_SFTP_ASKPASS_SCRIPT"] = script
        env["TERN_SFTP_SAVED_ASKPASS"] = saved_askpass
        env["TERN_SFTP_ASKPASS_DIR"] = str(ask_dir)
        self.active_marker = str(ask_dir / (".sftp-askpass-active-" + uuid.uuid4().hex))
        env["TERN_SFTP_ASKPASS_ACTIVE"] = self.active_marker
        self._apply_display_env(env)
        env["LC_ALL"] = "C"
        return env

    def is_prompting(self):
        if self.active_marker and os.path.exists(self.active_marker):
            return True
        with contextlib.suppress(OSError):
            with os.scandir(self.askpass_dir()) as it:
                for entry in it:
                    if entry.name.startswith("hostkey-") and entry.name.endswith(".req"):
                        return True
        return False

    def windows_helper(self):
        from sftp_windows import protect
        if self.args.askpass:
            folder = Path(self.args.askpass).resolve().parent
        elif self.args.data:
            folder = Path(self.args.data).resolve() / "askpass"
        else:
            folder = Path(self.args.config).resolve().parent.parent / "askpass"
        folder.mkdir(parents=True, exist_ok=True)
        protect(folder, directory=True)
        if self.args.askpass:
            protect(os.path.abspath(self.args.askpass))
        source = Path(__file__).resolve().with_name("sftp-askpass.cs")
        digest = hashlib.sha256(source.read_bytes()).hexdigest()[:20]
        target = folder / ("sftp-askpass-" + digest + ".exe")
        if target.is_file():
            protect(target)
            return str(target)
        windows = Path(os.environ.get("SystemRoot", "C:/Windows"))
        candidates = [windows / "Microsoft.NET" / arch / "v4.0.30319" / "csc.exe" for arch in ("Framework64", "Framework")]
        compiler = next((str(path) for path in candidates if path.is_file()), None)
        if compiler is None:
            raise SftpError(tr("native.sftp.compiler"))
        with tempfile.TemporaryDirectory(prefix="sftp-build-", dir=str(folder)) as work:
            binary = Path(work) / "askpass.exe"
            result = subprocess.run(
                [compiler, "/nologo", "/optimize", "/target:exe", "/out:" + str(binary), str(source)],
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                creationflags=subprocess.CREATE_NO_WINDOW, timeout=60,
            )
            if result.returncode != 0 or not binary.is_file():
                raise SftpError(tr("native.sftp.buildHelper"))
            protect(binary)
            try:
                # Windows rename is atomic and refuses to replace a competing build.
                os.rename(binary, target)
            except FileExistsError:
                pass
        return str(target)

    def close(self):
        if self.active_marker is not None:
            with contextlib.suppress(OSError):
                os.unlink(self.active_marker)
            self.active_marker = None
        if self.temporary is not None:
            self.temporary.cleanup()
            self.temporary = None


@functools.lru_cache(maxsize=1)
def openssh_version():
    """(major, minor) of the ssh on PATH, or None when it cannot be identified."""
    try:
        result = subprocess.run(
            ["ssh", "-V"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            timeout=15, creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    match = re.search(rb"OpenSSH_(?:for_Windows_)?(\d+)\.(\d+)", result.stderr + result.stdout)
    return (int(match.group(1)), int(match.group(2))) if match else None


def _has_unix_tsm_sockets():
    if os.name == "nt":
        return False
    ssh_dir = os.path.join(os.path.expanduser("~"), ".ssh")
    with contextlib.suppress(OSError):
        with os.scandir(ssh_dir) as it:
            for entry in it:
                if entry.name.startswith("tsm-"):
                    with contextlib.suppress(OSError):
                        if stat.S_ISSOCK(entry.stat(follow_symlinks=False).st_mode):
                            return True
    return False


class Sftp:
    def __init__(self, args):
        self.args = args
        self.process = None
        self.job = None
        self.askpass = Askpass(args)
        self.watchdog = None
        self.stopping = threading.Event()
        self.activity = time.monotonic()
        self.paused = 0
        self.timed_out = False
        self._mux_stalled = False
        self._used_mux = False
        self.sequence = 0
        self.outstanding = set()
        self.replies = {}
        self.extensions = {}
        self.error_hint = "native.sftp.connection"
        self.stderr_thread = None
        self.raw_stderr = b""
        self._home_path = None

    def _has_mux(self):
        mux_bin = getattr(self.args, "mux_bin", "")
        mux_spec = getattr(self.args, "mux_spec", "")
        return bool(mux_bin and mux_spec and os.path.isfile(mux_bin) and os.path.isfile(mux_spec))

    def _reset_attempt_state(self):
        self.process = None
        self.job = None
        self.watchdog = None
        self.stderr_thread = None
        self.stopping.clear()
        self.timed_out = False
        self._mux_stalled = False
        self._used_mux = False
        self.sequence = 0
        self.outstanding.clear()
        self.replies.clear()
        self.extensions.clear()
        self.raw_stderr = b""
        self._home_path = None
        self.error_hint = "native.sftp.connection"

    def _connect_once(self, disable_mux=False):
        use_mux = self._has_mux() and not disable_mux
        self._used_mux = use_mux
        self._mux_stalled = False
        if use_mux:
            env = self.askpass.mux_environment()
            command = [
                os.path.abspath(self.args.mux_bin),
                "sftp",
                "--spec",
                os.path.abspath(self.args.mux_spec),
            ]
        else:
            if shutil.which("ssh") is None:
                raise SftpError(tr("native.sftp.missingSsh"))
            batch = []
            if os.name == "nt":
                # Windows OpenSSH before 8.4 ignores SSH_ASKPASS_REQUIRE and prompts on
                # the hidden console instead, which would wait for the idle timeout.
                version = openssh_version()
                if version is not None and version < (8, 4):
                    found = "%d.%d" % version
                    if self.args.askpass:
                        raise SftpError(tr("native.sftp.passwordVersion", version=found))
                    batch = ["-o", "BatchMode=yes"]
                    self.error_hint = "native.sftp.oldSsh"
                    self.old_ssh_version = found
            env = self.askpass.environment()
            mux_flags = ["-o", "ControlMaster=no", "-o", "ControlPath=none"] if disable_mux else []
            command = [
                "ssh", "-T", "-F", os.path.abspath(self.args.config),
                "-o", "ClearAllForwardings=yes", "-o", "RemoteCommand=none",
                *mux_flags, *batch,
                "-s", "--", self.args.host, "sftp",
            ]
        options = {"creationflags": subprocess.CREATE_NO_WINDOW} if os.name == "nt" else {"start_new_session": True}
        if self.stopping.is_set():
            self.close()
            raise SftpError(tr("native.sftp.closed"))
        try:
            self.process = subprocess.Popen(
                command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                env=env, **options,
            )
        except OSError as os_err:
            self.close()
            err = SftpError(tr("native.sftp.start"))
            err._tsm_spawn_error = True
            err._tsm_command = command
            err._tsm_env = env
            err._tsm_stderr = str(os_err).encode("utf-8", "replace")
            raise err from None
        # Do NOT wrap tsm-mux sftp in ChildJob on Windows: a cold-started daemon inherits
        # the job object and would be killed when the SFTP pane closes.
        if os.name == "nt" and not use_mux:
            from sftp_windows import ChildJob
            self.job = ChildJob(self.process)
        if self.stopping.is_set():
            self.close()
            raise SftpError(tr("native.sftp.closed"))
        self.stderr_thread = threading.Thread(target=self.drain_stderr, daemon=True)
        self.stderr_thread.start()
        self.activity = time.monotonic()
        self.watchdog = threading.Thread(target=self.watch, daemon=True)
        self.watchdog.start()
        mux_timer = None
        if not use_mux and not disable_mux and _has_unix_tsm_sockets():
            cfg_abs = os.path.abspath(self.args.config)
            host_alias = self.args.host

            def check_mux_stall():
                if self.stopping.is_set() or self.askpass.is_prompting():
                    return
                try:
                    chk = subprocess.run(
                        ["ssh", "-O", "check", "-F", cfg_abs, "--", host_alias],
                        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                        timeout=2.0,
                    )
                    if chk.returncode == 0:
                        self._mux_stalled = True
                        with contextlib.suppress(OSError, subprocess.TimeoutExpired):
                            subprocess.run(
                                ["ssh", "-O", "exit", "-F", cfg_abs, "--", host_alias],
                                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                timeout=2.0,
                            )
                        self.terminate()
                except (OSError, subprocess.TimeoutExpired):
                    pass

            mux_timer = threading.Timer(4.5, check_mux_stall)
            mux_timer.daemon = True
            mux_timer.start()
        try:
            self.send(bytes([1]) + u32(3))
            response = self.receive()
            if response.take(1) != bytes([2]) or response.uint() != 3:
                raise SftpError(tr("native.sftp.version"))
            while response.offset < len(response.data):
                name = response.string()
                value = response.string()
                self.extensions[name] = value
        except BaseException as err:
            if mux_timer is not None:
                mux_timer.cancel()
            stderr_snapshot = self.raw_stderr
            self.close()
            if isinstance(err, SftpError):
                err._tsm_command = command
                err._tsm_env = env
                err._tsm_stderr = stderr_snapshot
            raise
        finally:
            if mux_timer is not None:
                mux_timer.cancel()

    def __enter__(self):
        disable_mux = False
        mux_retried = False
        hostkey_retried = False
        mux_local_markers = (
            b"tsm-mux sftp: spawn daemon",
            b"timed out waiting for mux daemon",
            b"read spec",
            b"parse spec",
            b"mux daemon exited",
        )
        unix_mux_markers = (
            b"mux_client",
            b"controlsocket",
            b"control socket",
            b"master_conn",
        )
        while True:
            try:
                self._connect_once(disable_mux=disable_mux)
                return self
            except SftpError as err:
                stderr_snapshot = getattr(err, "_tsm_stderr", b"")
                low_stderr = stderr_snapshot.lower()
                was_mux = self._used_mux
                was_stalled = self._mux_stalled
                if self.stopping.is_set() and not was_stalled:
                    self.close()
                    raise
                if was_mux and not mux_retried:
                    if (
                        getattr(err, "_tsm_spawn_error", False)
                        or any(marker in low_stderr for marker in mux_local_markers)
                    ) and shutil.which("ssh") is not None:
                        mux_retried = True
                        disable_mux = True
                        self._reset_attempt_state()
                        continue
                if not was_mux and not disable_mux and not mux_retried:
                    if was_stalled or any(marker in low_stderr for marker in unix_mux_markers):
                        mux_retried = True
                        disable_mux = True
                        self._reset_attempt_state()
                        continue
                if not was_mux and not hostkey_retried and b"remote host identification has changed" in low_stderr:
                    hostkey_retried = True
                    command = getattr(err, "_tsm_command", None)
                    env = getattr(err, "_tsm_env", None)
                    self._reset_attempt_state()
                    try:
                        import ssh_hostkey_guard
                        if ssh_hostkey_guard.resolve_changed_hostkey(
                            command,
                            stderr_snapshot.decode("utf-8", "replace"),
                            str(self.askpass.askpass_dir()),
                            env=env,
                            window_key=os.environ.get("TERN_SFTP_WINDOW", ""),
                        ):
                            continue
                    except Exception:
                        pass
                self.close()
                raise
            except BaseException:
                self.close()
                raise

    def drain_stderr(self):
        # Discard raw diagnostics from the UI (ProxyCommand and server output can contain secrets).
        # Only fixed, allowlisted explanations can reach the UI; raw_stderr stays in memory only
        # for local changed-host-key fingerprint probing.
        pending = b""
        hints = (
            (b"host key verification failed", "native.sftp.hostVerification"),
            (b"remote host identification has changed", "native.sftp.hostChanged"),
            (b"too many authentication failures", "native.sftp.tooManyKeys"),
            (b"unprotected private key file", "native.sftp.keyPermissions"),
            (b"bad permissions", "native.sftp.sshPermissions"),
            (b"no matching host key type found", "native.sftp.hostAlgorithm"),
            (b"no matching key exchange method found", "native.sftp.exchangeAlgorithm"),
            (b"no matching cipher found", "native.sftp.cipher"),
            (b"kex_exchange_identification", "native.sftp.handshake"),
            (b"connection reset", "native.sftp.reset"),
            (b"broken pipe", "native.sftp.closed"),
            (b"network is unreachable", "native.sftp.network"),
            (b"no route to host", "native.sftp.route"),
            (b"permission denied", "native.sftp.authentication"),
            (b"could not resolve hostname", "native.sftp.resolve"),
            (b"connection refused", "native.sftp.refused"),
            (b"connection timed out", "native.sftp.sshTimeout"),
            (b"subsystem request failed", "native.sftp.subsystem"),
            (b"unable to authenticate", "native.sftp.authentication"),
            (b"authentication cancelled", "native.sftp.authCancelled"),
            (b"no such host", "native.sftp.resolve"),
            (b"actively refused", "native.sftp.refused"),
            (b"i/o timeout", "native.sftp.sshTimeout"),
            (b"headless askpass requires a saved password or key without passphrase", "native.sftp.headlessAuth"),
        )
        stderr_stream = self.process.stderr if self.process is not None else None
        if stderr_stream is None:
            return
        stderr_fd = None
        with contextlib.suppress(AttributeError, OSError, ValueError):
            stderr_fd = stderr_stream.fileno()
        win_pipe_status = None
        if os.name == "nt" and stderr_fd is not None:
            with contextlib.suppress(ImportError):
                from sftp_windows import pipe_read_status
                win_pipe_status = pipe_read_status
        stop_deadline = None
        try:
            while True:
                if self.stopping.is_set():
                    now = time.monotonic()
                    if stop_deadline is None:
                        stop_deadline = now + 0.15
                    elif now >= stop_deadline:
                        return
                if stderr_fd is not None:
                    if os.name != "nt":
                        status = _wait_readable_posix(stderr_fd, None, timeout=0.05 if self.stopping.is_set() else 0.2)
                        if status == "timeout":
                            if self.stopping.is_set():
                                return
                            continue
                    elif win_pipe_status is not None:
                        status = win_pipe_status(stderr_fd)
                        if status < 0:
                            return
                        if status == 0:
                            if self.stopping.wait(0.05):
                                return
                            continue
                    try:
                        chunk = os.read(stderr_fd, 4096)
                    except (InterruptedError, BlockingIOError):
                        continue
                else:
                    chunk = stderr_stream.read1(4096)
                if not chunk:
                    return
                self.raw_stderr = (self.raw_stderr + chunk)[-16384:]
                pending = (pending + chunk.lower())[-8192:]
                for needle, hint in hints:
                    if needle in pending:
                        self.error_hint = hint
        except (OSError, ValueError):
            pass

    def watch(self):
        # Idle timeout: any byte from ssh restarts it, local dialogs pause it.
        while not self.stopping.wait(0.5):
            if self.paused:
                self.activity = time.monotonic()
            elif time.monotonic() - self.activity > self.args.timeout:
                self.expire()
                return

    @contextlib.contextmanager
    def idle(self):
        self.paused += 1
        try:
            yield
        finally:
            self.paused -= 1
            self.activity = time.monotonic()

    def expire(self):
        self.timed_out = True
        self.terminate()

    def terminate(self):
        self.stopping.set()
        if self.job is not None:
            self.job.terminate()
        elif self.process is not None:
            with contextlib.suppress(OSError):
                if os.name == "nt":
                    self.process.kill()
                else:
                    os.killpg(self.process.pid, signal.SIGKILL)

    def connection_error(self):
        if self.timed_out:
            return SftpError(tr("native.sftp.stalled", seconds=int(self.args.timeout)))
        if self.stderr_thread is not None:
            self.stderr_thread.join(timeout=0.2)
        hint = (tr(self.error_hint, version=self.old_ssh_version)
                if self.error_hint == "native.sftp.oldSsh" else tr(self.error_hint))
        if not getattr(self.args, "headless", False) and not _has_macos_osascript() and (
            importlib.util.find_spec("tkinter") is None or importlib.util.find_spec("_tkinter") is None
        ):
            # Password and host-key prompts run in a Tk askpass child on non-macOS systems.
            return SftpError(hint + " " + tr("native.sftp.tkMissing"))
        return SftpError(hint)

    def send(self, body):
        try:
            self.process.stdin.write(u32(len(body)) + body)
            self.process.stdin.flush()
        except (OSError, ValueError):
            raise self.connection_error() from None

    def exact(self, size):
        data = bytearray()
        while len(data) < size:
            try:
                chunk = self.process.stdout.read1(size - len(data))
            except (OSError, ValueError):
                raise self.connection_error() from None
            if not chunk:
                raise self.connection_error()
            self.activity = time.monotonic()
            data.extend(chunk)
        return bytes(data)

    def receive(self):
        size = struct.unpack(">I", self.exact(4))[0]
        if not 1 <= size <= 16 * 1024 * 1024:
            raise SftpError(tr("native.sftp.responseSize"))
        return Packet(self.exact(size))

    def submit(self, kind, body=b""):
        self.sequence = (self.sequence + 1) & 0xFFFFFFFF
        self.send(bytes([kind]) + u32(self.sequence) + body)
        self.outstanding.add(self.sequence)
        return self.sequence

    def collect(self, ident, expected=101, eof=False):
        # Replies may arrive in any order; park the ones other requests still await.
        response = self.replies.pop(ident, None)
        while response is None:
            packet = self.receive()
            packet.kind = packet.take(1)[0]
            received = packet.uint()
            if received == ident:
                response = packet
            elif received in self.outstanding and received not in self.replies:
                self.replies[received] = packet
            else:
                raise SftpError(tr("native.sftp.responseId"))
        self.outstanding.discard(ident)
        if response.kind == 101:
            code = response.uint()
            if eof and code == 1:
                return None
            if code:
                raise StatusError(code)
            if expected != 101:
                raise SftpError(tr("native.sftp.status"))
        elif response.kind != expected:
            raise SftpError(tr("native.sftp.responseType"))
        return response

    def request(self, kind, body=b"", expected=101, eof=False):
        return self.collect(self.submit(kind, body), expected, eof)

    def _realpath_raw(self, raw):
        response = self.request(16, string(raw or b"."), 104)
        if response.uint() != 1:
            raise SftpError(tr("native.sftp.uniquePath"))
        absolute = response.path()
        if not absolute.startswith(b"/") or b"\x00" in absolute:
            raise SftpError(tr("native.sftp.absolutePath"))
        return absolute

    def realpath(self, path):
        if not path:
            raw = b"."
        elif isinstance(path, bytes):
            raw = path
        else:
            raw = path.encode("utf-8", "surrogateescape")
        if raw in (b".", b"~", b"~/"):
            if raw in (b"~", b"~/") and self._home_path is not None:
                return self._home_path
            absolute = self._realpath_raw(b".")
            self._home_path = absolute
            return absolute
        if raw.startswith(b"~/"):
            rel = raw[2:].lstrip(b"/")
            if not rel:
                return self.realpath(b"~")
            home = self._home_path if self._home_path is not None else self.realpath(b"~")
            return self._realpath_raw(posixpath.join(home, rel))
        if raw.startswith(b"~"):
            if b"expand-path@openssh.com" in self.extensions:
                try:
                    resp = self.request(200, string(b"expand-path@openssh.com") + string(raw), 104)
                    if resp.uint() == 1:
                        expanded = resp.path()
                        if expanded.startswith(b"/") and b"\x00" not in expanded:
                            return self._realpath_raw(expanded)
                except (StatusError, SftpError):
                    pass
            if raw == b"~root":
                raw = b"/root"
            elif raw.startswith(b"~root/"):
                raw = b"/root/" + raw[6:].lstrip(b"/")
        return self._realpath_raw(raw)

    def attrs(self, path, follow=True):
        return self.request(17 if follow else 7, string(path), 105).attrs()

    def exists(self, path):
        try:
            return self.attrs(path, follow=False)
        except StatusError as error:
            if error.code == 2:
                return None
            raise

    @contextlib.contextmanager
    def handle(self, kind, body):
        handle = self.request(kind, body, 102).string()
        try:
            yield handle
        except BaseException:
            with contextlib.suppress(SftpError):
                self.request(4, string(handle))
            raise
        else:
            self.request(4, string(handle))

    def classify(self, entries):
        # STAT (follows links) and READLINK every symlink, pipelined, so links to folders open,
        # links to files download, and link targets appear in the UI.
        links = [entry for entry in entries if entry["kind"] == "link"][:MAX_ENTRIES]
        step = max(1, WINDOW // 2)
        for start in range(0, len(links), step):
            batch = [
                (self.submit(17, string(entry["raw_path"])), self.submit(19, string(entry["raw_path"])), entry)
                for entry in links[start:start + step]
            ]
            for stat_id, link_id, entry in batch:
                attrs = None
                try:
                    attrs = self.collect(stat_id, 105).attrs()
                except StatusError:
                    attrs = None
                try:
                    rl = self.collect(link_id, 104)
                    if rl.uint() >= 1:
                        entry["link_target"] = display(rl.path())
                except (StatusError, SftpError):
                    pass
                if attrs is None:
                    continue
                mode = attrs.get("mode", 0)
                entry["link"] = True
                if stat.S_ISDIR(mode):
                    entry["kind"] = "directory"
                elif stat.S_ISREG(mode):
                    entry["kind"], entry["size"] = "file", attrs.get("size", entry["size"])

    def list(self, path):
        absolute = self.realpath(path)
        entries = []
        with self.handle(11, string(absolute)) as handle:
            while True:
                response = self.request(12, string(handle), 104, eof=True)
                if response is None:
                    break
                count = response.uint()
                if count == 0:
                    raise SftpError(tr("native.sftp.emptyDirectory"))
                for _ in range(count):
                    name = response.path()
                    response.string()  # v3 longname is presentation text, never parse it.
                    attrs = response.attrs()
                    # Skip (rather than fail the whole listing on) names that cannot be a single entry.
                    if name in (b".", b"..") or b"/" in name or b"\x00" in name or not name:
                        continue
                    mode = attrs.get("mode", 0)
                    kind = "directory" if stat.S_ISDIR(mode) else "link" if stat.S_ISLNK(mode) else "file"
                    entries.append({
                        "name": display(name), "raw_path": posixpath.join(absolute, name), "kind": kind,
                        "size": attrs.get("size", 0), "modified": attrs.get("modified", 0), "mode": mode & 0o7777,
                    })
        total = len(entries)
        entries.sort(key=lambda entry: (entry["name"].casefold(), entry["name"]))
        shown = entries[:MAX_ENTRIES]
        self.classify(shown)
        shown.sort(key=lambda entry: (entry["kind"] != "directory", entry["name"].casefold(), entry["name"]))
        for entry in shown:
            entry.update(describe(entry.pop("raw_path")))
        out = {"ok": True, **describe(absolute), "entries": shown, "total": total}
        if self._home_path is not None:
            home_desc = describe(self._home_path)
            if "raw" not in home_desc:
                out["home"] = home_desc["path"]
        return out

    def mkdir(self, directory, name):
        raw_name = self.entry_name(name)
        absolute = self.realpath(directory)
        target = posixpath.join(absolute, raw_name)
        self.request(14, string(target) + u32(4) + u32(0o755))
        return {"ok": True, **describe(target), "message": tr("native.sftp.created", name=display(raw_name))}

    def rename(self, path, name):
        raw_name = self.entry_name(name)
        if isinstance(path, str):
            path = path.encode("utf-8", "surrogateescape")
        if not path.startswith(b"/"):
            path = self.realpath(path)
        parent = posixpath.dirname(path)
        if path == b"/" or not parent:
            raise SftpError(tr("native.sftp.renameRoot"))
        target = posixpath.join(parent, raw_name)
        if target == path:
            return {"ok": True, **describe(target), "message": tr("native.sftp.unchanged")}
        if self.exists(target) is not None:
            raise SftpError(tr("native.sftp.nameExists"))
        self.request(18, string(path) + string(target))
        return {"ok": True, **describe(target), "message": tr("native.sftp.renamed", name=display(raw_name))}

    def delete(self, path):
        if isinstance(path, str):
            path = path.encode("utf-8", "surrogateescape")
        if not path.startswith(b"/"):
            path = self.realpath(path)
        if path == b"/":
            raise SftpError(tr("native.sftp.deleteRoot"))
        attrs = self.attrs(path, follow=False)
        mode = attrs.get("mode", 0)
        label = display(posixpath.basename(path))
        if stat.S_ISDIR(mode):
            self.request(15, string(path))
            return {"ok": True, "message": tr("native.sftp.deletedFolder", name=label)}
        self.request(13, string(path))
        return {"ok": True, "message": tr("native.sftp.deleted", name=label)}

    @staticmethod
    def entry_name(name):
        if not isinstance(name, str):
            raise SftpError(tr("native.sftp.invalidEntry"))
        raw = name.encode("utf-8", "surrogateescape")
        if not raw or raw in (b".", b"..") or b"/" in raw or b"\x00" in raw or any(ch < 32 or ch == 127 for ch in raw):
            raise SftpError(tr("native.sftp.singleName"))
        return raw

    def chmod(self, path, mode_str):
        if not isinstance(mode_str, str):
            raise SftpError(tr("native.sftp.invalidPermissions"))
        cleaned = mode_str.strip()
        if not re.fullmatch(r"[0-7]{3,4}", cleaned):
            raise SftpError(tr("native.sftp.invalidPermissions"))
        mode = int(cleaned, 8)
        if isinstance(path, str):
            path = path.encode("utf-8", "surrogateescape")
        if not path.startswith(b"/"):
            path = self.realpath(path)
        if path == b"/":
            raise SftpError(tr("native.sftp.chmodRoot"))
        self.request(9, string(path) + u32(4) + u32(mode))
        label = display(posixpath.basename(path))
        return {"ok": True, **describe(path), "mode": mode, "message": tr("native.sftp.permissions", name=label, mode=cleaned)}

    def preview(self, path, local_dir, max_bytes=524288, mode_hint="", progress_cb=None):
        absolute = self.realpath(path)
        attrs = self.attrs(absolute)
        if not stat.S_ISREG(attrs.get("mode", 0)):
            raise SftpError(tr("native.sftp.previewRegular"))
        size = attrs.get("size", 0)
        folder = ensure_private_dir(local_dir)
        safe_base = local_name(display(posixpath.basename(absolute)))
        digest = hashlib.sha256(absolute).hexdigest()[:10]
        local = str(folder / (digest + "-" + safe_base))
        partial_kind = None
        descriptor, temporary = tempfile.mkstemp(prefix=".tern-preview-", dir=str(folder))
        try:
            with os.fdopen(descriptor, "wb") as destination:
                with self.handle(3, string(absolute) + u32(1) + u32(0)) as handle:
                    opened = self.request(8, string(handle), 105).attrs()
                    if not stat.S_ISREG(opened.get("mode", 0)):
                        raise SftpError(tr("native.sftp.openedRegular"))
                    actual_size = opened.get("size", size)
                    if actual_size <= max_bytes:
                        self.fetch(handle, destination, expected_size=actual_size, progress_cb=progress_cb)
                    else:
                        lower_name = safe_base.lower()
                        is_tail = (mode_hint == "tail") or (mode_hint != "head" and lower_name.endswith((".log", ".out", ".err")))
                        partial_kind = tr("native.sftp.previewLast" if is_tail else "native.sftp.previewFirst")
                        read_len = min(PARTIAL_PREVIEW_BYTES, actual_size)
                        start_offset = (actual_size - read_len) if is_tail else 0
                        header = (tr("native.sftp.partialHeader", part=partial_kind, size=human_size(actual_size)) + "\n\n").encode("utf-8")
                        destination.write(header)
                        self.fetch_range(handle, destination, start_offset, read_len, dest_offset=len(header), progress_cb=progress_cb)
                destination.flush()
            protect_private_file(temporary)
            win_replace(temporary, local)
            if os.name == "nt":
                protect_private_file(local)
            temporary = None
        finally:
            if temporary is not None:
                with contextlib.suppress(FileNotFoundError):
                    os.unlink(temporary)
        prune_preview_dir(folder)
        msg = (tr("native.sftp.partialPreview", part=partial_kind, name=safe_base)
               if partial_kind else tr("native.sftp.preview", name=safe_base))
        return {"ok": True, "path": display(absolute), "local": local, "message": msg}

    def edit_get(self, path, local_dir, max_bytes=2097152, progress_cb=None):
        absolute = self.realpath(path)
        attrs = self.attrs(absolute)
        if not stat.S_ISREG(attrs.get("mode", 0)):
            raise SftpError(tr("native.sftp.editRegular"))
        size = attrs.get("size", 0)
        limit_label = ("%d MiB" % (max_bytes // (1024 * 1024))) if max_bytes >= 1024 * 1024 and max_bytes % (1024 * 1024) == 0 else ("%d KiB" % (max_bytes // 1024))
        if size > max_bytes:
            raise SftpError(tr("native.sftp.tooLarge", limit=limit_label))
        folder = ensure_private_dir(local_dir)
        safe_base = local_name(display(posixpath.basename(absolute)))
        digest = hashlib.sha256(absolute).hexdigest()[:10]
        local = str(folder / (digest + "-" + safe_base))
        descriptor, temporary = tempfile.mkstemp(prefix=".tern-edit-", dir=str(folder))
        final_size = size
        final_mtime = attrs.get("modified", 0)
        try:
            with os.fdopen(descriptor, "wb") as destination:
                with self.handle(3, string(absolute) + u32(1) + u32(0)) as handle:
                    opened = self.request(8, string(handle), 105).attrs()
                    if not stat.S_ISREG(opened.get("mode", 0)):
                        raise SftpError(tr("native.sftp.openedRegular"))
                    final_size = opened.get("size", size)
                    if final_size > max_bytes:
                        raise SftpError(tr("native.sftp.tooLarge", limit=limit_label))
                    final_mtime = opened.get("modified", final_mtime)
                    self.fetch(handle, destination, expected_size=final_size, progress_cb=progress_cb)
                destination.flush()
            protect_private_file(temporary)
            win_replace(temporary, local)
            if os.name == "nt":
                protect_private_file(local)
            temporary = None
        finally:
            if temporary is not None:
                with contextlib.suppress(FileNotFoundError):
                    os.unlink(temporary)
        return {
            "ok": True,
            **describe(absolute),
            "local": local,
            "remote_size": final_size,
            "remote_mtime": final_mtime,
            "message": tr("native.sftp.editing", name=safe_base),
        }

    def _write_handle_from_stream(self, handle, source, total_bytes, progress_cb=None, emit_initial=True):
        offset = 0
        acked = 0
        window = []
        finished = False
        last_report = 0.0
        last_sent = -1
        if progress_cb is not None and emit_initial:
            progress_cb(0, total_bytes)
            last_report = time.monotonic()
            last_sent = 0
        while window or not finished:
            while not finished and len(window) < WINDOW:
                chunk = source.read(CHUNK)
                if not chunk:
                    finished = True
                    break
                window.append((self.submit(6, string(handle) + struct.pack(">Q", offset) + string(chunk)), len(chunk)))
                offset += len(chunk)
            if window:
                ident, chunk_len = window.pop(0)
                self.collect(ident)
                acked += chunk_len
                if progress_cb is not None:
                    now = time.monotonic()
                    if now - last_report >= 0.12:
                        done = min(acked, total_bytes)
                        progress_cb(done, total_bytes)
                        last_report = now
                        last_sent = done
        if progress_cb is not None and emit_initial and last_sent != acked:
            progress_cb(acked, max(total_bytes, acked))
        elif progress_cb is not None and not emit_initial and last_sent != acked:
            progress_cb(acked, total_bytes)

    def edit_put(self, path, local_file, expected_mtime=None, expected_size=None, force=False, progress_cb=None):
        if not local_file or os.path.islink(local_file) or not os.path.isfile(local_file):
            raise SftpError(tr("native.sftp.editedMissing"))
        if isinstance(path, str):
            target = path.encode("utf-8", "surrogateescape")
        else:
            target = path
        if not target.startswith(b"/"):
            target = self.realpath(target)
        existing = self.exists(target)
        if existing is not None and stat.S_ISLNK(existing.get("mode", 0)):
            try:
                target = self.realpath(target)
            except StatusError as error:
                if error.code == 2:
                    raise SftpError(tr("native.sftp.brokenEditLink")) from None
                raise
            existing = self.exists(target)
        if existing is not None:
            if stat.S_ISDIR(existing.get("mode", 0)):
                raise SftpError(tr("native.sftp.editDirectory"))
            if not stat.S_ISREG(existing.get("mode", 0)):
                raise SftpError(tr("native.sftp.saveRemoteRegular"))
        if not force:
            if existing is None:
                if expected_mtime is not None or expected_size is not None:
                    return {"ok": False, "edit_conflict": True, "target": display(target), "error": tr("native.sftp.editConflict")}
            else:
                cur_mtime = existing.get("modified", 0)
                cur_size = existing.get("size", 0)
                if (expected_mtime is not None and cur_mtime != int(expected_mtime)) or (expected_size is not None and cur_size != int(expected_size)):
                    return {"ok": False, "edit_conflict": True, "target": display(target), "error": tr("native.sftp.editConflict")}
        can_posix_rename = self.extensions.get(b"posix-rename@openssh.com") == b"1"
        with open(local_file, "rb") as source:
            info = os.fstat(source.fileno())
            if not stat.S_ISREG(info.st_mode):
                raise SftpError(tr("native.sftp.saveLocalRegular"))
            total_bytes = info.st_size
            mode = (existing if existing is not None else {}).get("mode", info.st_mode) & 0o777
            if can_posix_rename:
                temporary = posixpath.join(posixpath.dirname(target), b".tern-edit-" + uuid.uuid4().hex.encode())
                created = False
                try:
                    with self.handle(3, string(temporary) + u32(2 | 8 | 32) + u32(4) + u32(mode)) as handle:
                        created = True
                        if existing is not None:
                            with contextlib.suppress(StatusError):
                                self.request(10, string(handle) + u32(4) + u32(mode))
                        self._write_handle_from_stream(handle, source, total_bytes, progress_cb=progress_cb)
                    self.request(200, string("posix-rename@openssh.com") + string(temporary) + string(target))
                    created = False
                except BaseException as error:
                    if created:
                        try:
                            self.request(13, string(temporary))
                        except SftpError:
                            reason = str(error) if isinstance(error, SftpError) else tr("native.sftp.saveFailed")
                            raise SftpError(tr("native.sftp.partialSave", reason=reason, path=display(temporary))) from error
                    raise
            else:
                with self.handle(3, string(target) + u32(2 | 8 | 16) + u32(4) + u32(mode)) as handle:
                    self._write_handle_from_stream(handle, source, total_bytes, progress_cb=progress_cb)
        after = self.attrs(target, follow=True)
        new_size = after.get("size", total_bytes)
        new_mtime = after.get("modified", 0)
        label = display(posixpath.basename(target))
        return {
            "ok": True,
            **describe(target),
            "remote_size": new_size,
            "remote_mtime": new_mtime,
            "message": tr("native.sftp.saved", name=label),
        }

    def _upload_file(self, target, local, label, dialogs, overwrite, progress_cb=None, emit_initial=True):
        existing = self.exists(target)
        replace = existing is not None
        if replace and stat.S_ISLNK(existing.get("mode", 0)):
            # Replace the link's final file, not the link itself.
            try:
                target = self.realpath(target)
            except StatusError as error:
                if error.code == 2:
                    raise SftpError(tr("native.sftp.brokenTargetLink")) from None
                raise
            existing = self.exists(target)
            if existing is None or stat.S_ISLNK(existing.get("mode", 0)):
                raise SftpError(tr("native.sftp.unresolvedLink"))
        if replace and stat.S_ISDIR(existing.get("mode", 0)):
            raise SftpError(tr("native.sftp.targetDirectory"))
        if replace and not stat.S_ISREG(existing.get("mode", 0)):
            raise SftpError(tr("native.sftp.replaceRegular"))
        can_replace = self.extensions.get(b"posix-rename@openssh.com") == b"1"
        if replace and not can_replace:
            raise SftpError(tr("native.sftp.atomicReplace"))
        if replace and not overwrite:
            if getattr(self.args, "headless", False):
                return {"ok": False, "conflict": True, "target": display(target), "error": tr("native.sftp.exists")}
            with self.idle():
                if not dialogs.overwrite(display(target)):
                    return {"ok": True, "cancelled": True}
        temporary = posixpath.join(posixpath.dirname(target), b".tern-upload-" + uuid.uuid4().hex.encode())
        created = False
        try:
            with open(local, "rb") as source:
                info = os.fstat(source.fileno())
                if not stat.S_ISREG(info.st_mode):
                    raise SftpError(tr("native.sftp.uploadRegular"))
                total_bytes = info.st_size
                # New files get the local mode (the server umask applies), like `sftp put`.
                mode = (existing if replace else {}).get("mode", info.st_mode) & 0o777
                # WRITE | CREAT | EXCL; never truncate the destination in place.
                with self.handle(3, string(temporary) + u32(2 | 8 | 32) + u32(4) + u32(mode)) as handle:
                    created = True
                    if replace:
                        # OPEN's mode is masked by the server umask; keep the replaced file's bits exactly.
                        with contextlib.suppress(StatusError):
                            self.request(10, string(handle) + u32(4) + u32(mode))
                    self._write_handle_from_stream(handle, source, total_bytes, progress_cb=progress_cb, emit_initial=emit_initial)
            if replace:
                self.request(200, string("posix-rename@openssh.com") + string(temporary) + string(target))
            else:
                # Standard v3 RENAME must fail if a target appeared during upload.
                self.request(18, string(temporary) + string(target))
            created = False
        except BaseException as error:
            if created:
                try:
                    self.request(13, string(temporary))
                except SftpError:
                    reason = str(error) if isinstance(error, SftpError) else tr("native.sftp.uploadFailed")
                    raise SftpError(tr("native.sftp.partialUpload", reason=reason, path=display(temporary))) from error
            raise
        if label is None:  # Folder uploads report one summary for the whole transfer.
            return {"ok": True}
        return {"ok": True, "path": display(target), "message": tr("native.sftp.uploaded", name=label)}

    def _ensure_remote_dir(self, remote_dir):
        existing = self.exists(remote_dir)
        if existing is None:
            self.request(14, string(remote_dir) + u32(4) + u32(0o755))
            return
        if stat.S_ISLNK(existing.get("mode", 0)):
            try:
                resolved = self.realpath(remote_dir)
            except StatusError as error:
                if error.code == 2:
                    raise SftpError(tr("native.sftp.brokenLink", name=display(remote_dir))) from None
                raise
            existing = self.attrs(resolved)
        if not stat.S_ISDIR(existing.get("mode", 0)):
            raise SftpError(tr("native.sftp.notDirectory", name=display(remote_dir)))

    def _upload_directory(self, remote_parent, local_dir, dialogs, overwrite, progress_cb=None):
        local_root = os.path.abspath(local_dir)
        label = os.path.basename(local_root)
        name = label.encode("utf-8") if os.name == "nt" else os.fsencode(label)
        if not name or name in (b".", b"..") or b"/" in name or b"\x00" in name:
            raise SftpError(tr("native.sftp.localDirectory"))
        remote_root = posixpath.join(remote_parent, name)
        root_stat = os.lstat(local_root)
        if stat.S_ISLNK(root_stat.st_mode) or (getattr(root_stat, "st_file_attributes", 0) & 0x400):
            raise SftpError(tr("native.sftp.uploadLink"))
        visited = {_dir_visit_key(local_root, root_stat)}
        dirs_to_create = [remote_root]
        files_to_upload = []
        queue_dirs = [(local_root, remote_root, 0)]
        while queue_dirs:
            cur_local, cur_remote, depth = queue_dirs.pop(0)
            with os.scandir(cur_local) as it:
                entries = sorted(it, key=lambda item: item.name)
            for entry in entries:
                if entry.is_symlink():
                    continue
                try:
                    st = entry.stat(follow_symlinks=False)
                except OSError:
                    continue
                if stat.S_ISLNK(st.st_mode) or (getattr(st, "st_file_attributes", 0) & 0x400):
                    continue
                child_bytes = entry.name.encode("utf-8") if os.name == "nt" else os.fsencode(entry.name)
                if not child_bytes or child_bytes in (b".", b"..") or b"/" in child_bytes or b"\x00" in child_bytes:
                    continue
                child_remote = posixpath.join(cur_remote, child_bytes)
                if stat.S_ISDIR(st.st_mode):
                    key = _dir_visit_key(entry.path, st)
                    if key in visited or depth >= MAX_FOLDER_DEPTH:
                        continue
                    visited.add(key)
                    dirs_to_create.append(child_remote)
                    queue_dirs.append((entry.path, child_remote, depth + 1))
                elif stat.S_ISREG(st.st_mode):
                    files_to_upload.append((entry.path, child_remote, st.st_size))
        for remote_dir in dirs_to_create:
            self._ensure_remote_dir(remote_dir)
        total_bytes = sum(sz for _, _, sz in files_to_upload)
        uploaded_bytes = 0
        if progress_cb is not None:
            progress_cb(0, total_bytes)
        for local_file, remote_file, file_size in files_to_upload:
            def file_cb(done, _file_total, base=uploaded_bytes):
                if progress_cb is not None:
                    progress_cb(min(base + done, total_bytes), total_bytes)
            res = self._upload_file(
                remote_file, local_file, None, dialogs, overwrite,
                progress_cb=file_cb if progress_cb is not None else None, emit_initial=False,
            )
            if not res.get("ok") or res.get("cancelled"):
                return res
            uploaded_bytes += file_size
        if progress_cb is not None:
            progress_cb(uploaded_bytes, max(total_bytes, uploaded_bytes))
        return {
            "ok": True,
            **describe(remote_root),
            "files": len(files_to_upload),
            "message": tr("native.sftp.uploadedFolder", name=label, count=len(files_to_upload)),
        }

    def upload(self, directory, local, dialogs, overwrite, progress_cb=None):
        absolute = self.realpath(directory)
        if not stat.S_ISDIR(self.attrs(absolute).get("mode", 0)):
            raise SftpError(tr("native.sftp.uploadDestination"))
        if os.path.isdir(local):
            return self._upload_directory(absolute, local, dialogs, overwrite, progress_cb=progress_cb)
        label = os.path.basename(local)
        name = label.encode("utf-8") if os.name == "nt" else os.fsencode(label)
        if not name or name in (b".", b"..") or b"/" in name or b"\x00" in name:
            raise SftpError(tr("native.sftp.localName"))
        target = posixpath.join(absolute, name)
        return self._upload_file(target, local, label, dialogs, overwrite, progress_cb=progress_cb)

    def fetch_range(self, handle, destination, start_offset, length, dest_offset=0, progress_cb=None):
        if length <= 0:
            if progress_cb is not None:
                progress_cb(0, 0)
            return
        window = {}
        offset = start_offset
        limit = start_offset + length
        eof_at = None
        received = 0
        last_report = 0.0
        last_sent = -1
        if progress_cb is not None:
            progress_cb(0, length)
            last_report = time.monotonic()
            last_sent = 0
        while window or (eof_at is None and offset < limit):
            while eof_at is None and offset < limit and len(window) < WINDOW:
                want = min(CHUNK, limit - offset)
                window[self.submit(5, string(handle) + struct.pack(">Q", offset) + u32(want))] = (offset, want)
                offset += want
            if not window:
                break
            ident = next(iter(window))
            start, req_len = window.pop(ident)
            response = self.collect(ident, 103, eof=True)
            if response is None:
                eof_at = start if eof_at is None else min(eof_at, start)
                continue
            chunk = response.string()
            if not chunk or len(chunk) > req_len or (eof_at is not None and start + len(chunk) > eof_at):
                raise SftpError(tr("native.sftp.previewData"))
            destination.seek(dest_offset + (start - start_offset))
            destination.write(chunk)
            received += len(chunk)
            if progress_cb is not None:
                now = time.monotonic()
                if now - last_report >= 0.12:
                    done = min(received, length)
                    progress_cb(done, length)
                    last_report = now
                    last_sent = done
            rest = start + len(chunk)
            if len(chunk) < req_len and rest < limit and (eof_at is None or rest < eof_at):
                rem = min(req_len - len(chunk), limit - rest)
                window[self.submit(5, string(handle) + struct.pack(">Q", rest) + u32(rem))] = (rest, rem)
        if eof_at is not None and eof_at < limit:
            destination.truncate(dest_offset + max(0, eof_at - start_offset))
        if progress_cb is not None and last_sent != received:
            progress_cb(received, max(length, received))

    def fetch(self, handle, destination, expected_size=None, progress_cb=None, emit_initial=True):
        # Pipelined READs by offset. A short reply asks again for its remainder;
        # data at or past a reported EOF means the file changed mid-download.
        window = {}
        offset = 0
        end = None
        written = 0
        received = 0
        total = expected_size if isinstance(expected_size, int) and expected_size >= 0 else 0
        last_report = 0.0
        last_sent = -1
        if progress_cb is not None and emit_initial:
            progress_cb(0, total)
            last_report = time.monotonic()
            last_sent = 0
        while window or end is None:
            while end is None and len(window) < WINDOW:
                window[self.submit(5, string(handle) + struct.pack(">Q", offset) + u32(CHUNK))] = (offset, CHUNK)
                offset += CHUNK
            ident = next(iter(window))
            start, length = window.pop(ident)
            response = self.collect(ident, 103, eof=True)
            if response is None:
                end = start if end is None else min(end, start)
                continue
            chunk = response.string()
            if not chunk or len(chunk) > length or (end is not None and start + len(chunk) > end):
                raise SftpError(tr("native.sftp.downloadData"))
            destination.seek(start)
            destination.write(chunk)
            written = max(written, start + len(chunk))
            received += len(chunk)
            if progress_cb is not None:
                now = time.monotonic()
                if now - last_report >= 0.12:
                    done = min(received, total) if total > 0 else received
                    progress_cb(done, total)
                    last_report = now
                    last_sent = done
            rest = start + len(chunk)
            if len(chunk) < length and (end is None or rest < end):
                window[self.submit(5, string(handle) + struct.pack(">Q", rest) + u32(length - len(chunk)))] = (rest, length - len(chunk))
        if written > end:
            raise SftpError(tr("native.sftp.downloadChanged"))
        destination.truncate(end)
        if progress_cb is not None:
            if emit_initial:
                final_total = max(total, end) if total > 0 else end
                if last_sent != end or final_total != total:
                    progress_cb(end, final_total)
            elif last_sent != end:
                progress_cb(end, max(total, end) if total > 0 else end)
        return end

    def _download_file(self, remote_path, local, expected_size, replace, progress_cb=None, emit_initial=True):
        descriptor, temporary = tempfile.mkstemp(prefix=".tern-download-", dir=os.path.dirname(local))
        actual_size = expected_size or 0
        try:
            with os.fdopen(descriptor, "wb") as destination:
                with self.handle(3, string(remote_path) + u32(1) + u32(0)) as handle:
                    opened = self.request(8, string(handle), 105).attrs()
                    if not stat.S_ISREG(opened.get("mode", 0)):
                        raise SftpError(tr("native.sftp.openedRegular"))
                    actual_size = self.fetch(
                        handle, destination, expected_size=opened.get("size", expected_size),
                        progress_cb=progress_cb, emit_initial=emit_initial,
                    )
                destination.flush()
                os.fsync(destination.fileno())
            if replace:
                win_replace(temporary, local)
            elif os.name == "nt":
                os.rename(temporary, local)  # Windows rename refuses an existing target.
            else:
                place_new(temporary, local)
            temporary = None
        except FileExistsError:
            raise SftpError(tr("native.sftp.appeared")) from None
        finally:
            if temporary is not None:
                with contextlib.suppress(FileNotFoundError):
                    os.unlink(temporary)
        return actual_size

    def _download_directory(self, absolute, local, dialogs, overwrite, progress_cb=None):
        folder_label = display(posixpath.basename(absolute)) or "folder"
        with self.idle():
            if not local:
                if getattr(self.args, "headless", False):
                    raise SftpError(tr("native.sftp.destinationPath"))
                chosen = dialogs.choose_dir()
                if not chosen:
                    return {"ok": True, "cancelled": True}
                local = os.path.join(os.path.abspath(chosen), local_name(folder_label))
            else:
                local = os.path.abspath(local)
            if os.path.islink(local):
                raise SftpError(tr("native.sftp.downloadLink"))
            if os.path.exists(local) and not os.path.isdir(local):
                raise SftpError(tr("native.sftp.downloadFileExists"))
        dirs_to_create = [local]
        files_to_download = []
        queue_dirs = [(absolute, local, 0)]
        while queue_dirs:
            cur_remote, cur_local, depth = queue_dirs.pop(0)
            raw_children = []
            with self.handle(11, string(cur_remote)) as handle:
                while True:
                    response = self.request(12, string(handle), 104, eof=True)
                    if response is None:
                        break
                    count = response.uint()
                    if count == 0:
                        raise SftpError(tr("native.sftp.emptyDirectory"))
                    for _ in range(count):
                        name = response.path()
                        response.string()
                        response.attrs()
                        if name in (b".", b"..") or b"/" in name or b"\x00" in name or not name:
                            continue
                        raw_children.append((name, posixpath.join(cur_remote, name)))
            child_entries = []
            for start in range(0, len(raw_children), WINDOW):
                batch = [
                    (self.submit(7, string(child_remote)), child_name, child_remote)
                    for child_name, child_remote in raw_children[start:start + WINDOW]
                ]
                for ident, child_name, child_remote in batch:
                    try:
                        lstat_attrs = self.collect(ident, 105).attrs()
                    except StatusError as error:
                        if error.code == 2:
                            continue
                        raise
                    child_entries.append((child_name, child_remote, lstat_attrs))
            seen_local = set()
            for child_name, child_remote, lstat_attrs in child_entries:
                child_mode = lstat_attrs.get("mode", 0)
                if stat.S_ISLNK(child_mode):
                    continue
                safe_child = local_name(display(child_name))
                seen_key = safe_child.casefold() if os.name == "nt" else safe_child
                if seen_key in seen_local:
                    raise SftpError(tr("native.sftp.duplicateName", name=safe_child))
                seen_local.add(seen_key)
                child_local = os.path.join(cur_local, safe_child)
                if stat.S_ISDIR(child_mode):
                    if depth >= MAX_FOLDER_DEPTH:
                        continue
                    dirs_to_create.append(child_local)
                    queue_dirs.append((child_remote, child_local, depth + 1))
                elif stat.S_ISREG(child_mode):
                    files_to_download.append((child_remote, child_local, lstat_attrs.get("size", 0)))
        with self.idle():
            for _remote_file, local_file, _sz in files_to_download:
                if os.path.lexists(local_file):
                    if os.path.isdir(local_file):
                        raise SftpError(tr("native.sftp.directoryInWay", name=local_file))
                    if not overwrite:
                        if getattr(self.args, "headless", False):
                            return {"ok": False, "conflict": True, "target": local_file, "error": tr("native.sftp.exists")}
                        if not dialogs.overwrite(local_file):
                            return {"ok": True, "cancelled": True}
        for folder_path in dirs_to_create:
            os.makedirs(folder_path, exist_ok=True)
        total_bytes = sum(sz for _, _, sz in files_to_download)
        downloaded_bytes = 0
        if progress_cb is not None:
            progress_cb(0, total_bytes)
        for remote_file, local_file, expected_sz in files_to_download:
            replace = os.path.lexists(local_file)
            def file_cb(done, _file_total, base=downloaded_bytes):
                if progress_cb is not None:
                    progress_cb(min(base + done, total_bytes), total_bytes)
            actual_sz = self._download_file(
                remote_file, local_file, expected_sz, replace,
                progress_cb=file_cb if progress_cb is not None else None, emit_initial=False,
            )
            downloaded_bytes += actual_sz
        if progress_cb is not None:
            progress_cb(downloaded_bytes, max(total_bytes, downloaded_bytes))
        return {
            "ok": True,
            "path": display(absolute),
            "local": local,
            "files": len(files_to_download),
            "message": tr("native.sftp.downloadedFolder", name=folder_label, count=len(files_to_download)),
        }

    def download(self, path, local, dialogs, overwrite, progress_cb=None):
        absolute = self.realpath(path)
        attrs = self.attrs(absolute)
        mode = attrs.get("mode", 0)
        if stat.S_ISDIR(mode):
            return self._download_directory(absolute, local, dialogs, overwrite, progress_cb=progress_cb)
        if not stat.S_ISREG(mode):
            raise SftpError(tr("native.sftp.downloadRegular"))
        with self.idle():
            if not local:
                if getattr(self.args, "headless", False):
                    raise SftpError(tr("native.sftp.destinationPath"))
                local = dialogs.download(display(posixpath.basename(absolute)))
                if not local:
                    return {"ok": True, "cancelled": True}
            local = os.path.abspath(local)
            replace = os.path.lexists(local)
            if replace and os.path.isdir(local):
                raise SftpError(tr("native.sftp.downloadDirectory"))
            if replace and not overwrite:
                if getattr(self.args, "headless", False):
                    return {"ok": False, "conflict": True, "target": local, "error": tr("native.sftp.exists")}
                if not dialogs.overwrite(local):
                    return {"ok": True, "cancelled": True}
        self._download_file(absolute, local, attrs.get("size"), replace, progress_cb=progress_cb)
        return {"ok": True, "path": display(absolute), "message": tr("native.sftp.downloaded", name=local)}

    def finish(self):
        self.process.stdin.close()
        try:
            status = self.process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            raise SftpError(tr("native.sftp.unclean")) from None
        if status != 0 or self.timed_out:
            raise self.connection_error()

    def close(self):
        self.stopping.set()
        if self.process is not None:
            if self.process.poll() is None or self.job is not None:
                self.terminate()
            with contextlib.suppress(subprocess.TimeoutExpired):
                self.process.wait(timeout=5)
        current_thread = threading.current_thread()
        if self.watchdog is not None and self.watchdog is not current_thread:
            self.watchdog.join(timeout=1.0)
        if self.stderr_thread is not None and self.stderr_thread is not current_thread:
            self.stderr_thread.join(timeout=0.5)
        stderr_alive = self.stderr_thread is not None and self.stderr_thread.is_alive()
        if self.process is not None:
            streams = (self.process.stdin, self.process.stdout) if stderr_alive else (self.process.stdin, self.process.stdout, self.process.stderr)
            for stream in streams:
                with contextlib.suppress(OSError, ValueError):
                    stream.close()
        if self.job is not None:
            self.job.close()
        self.askpass.close()

    def __exit__(self, kind, value, traceback):
        self.close()


def place_new(temporary, local):
    # Atomic create without overwriting a file that appeared mid-download.
    try:
        os.link(temporary, local)
    except FileExistsError:
        raise
    except OSError:
        # FAT/exFAT/SMB have no hard links: reserve the name exclusively, then
        # replace the empty placeholder. Only that reservation can race.
        os.close(os.open(local, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600))
        try:
            os.replace(temporary, local)
        except BaseException:
            with contextlib.suppress(OSError):
                os.unlink(local)
            raise
        return
    os.unlink(temporary)


SESSION_IDLE = 300
REQUEST_LIMIT = 65536
_MISSING = object()

def mailbox_io(operation, *args):
    """Only retry Windows sharing/lock contention, never permissions or SSH work."""
    deadline = time.monotonic() + 1
    while True:
        try:
            return operation(*args)
        except OSError as error:
            code = getattr(error, "winerror", None)
            if code in (32, 33) and time.monotonic() < deadline:
                time.sleep(0.01)
                continue
            raise SftpError(tr("native.sftp.mailbox", code=code if code is not None else error.errno)) from None



def mailbox_read(path):
    """Reject links/reparse points and bound local IPC input before decoding."""
    info = os.lstat(path)
    if not stat.S_ISREG(info.st_mode) or getattr(info, "st_file_attributes", 0) & 0x400:
        raise SftpError(tr("native.sftp.invalidRequest"))
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_BINARY", 0)
    with os.fdopen(os.open(path, flags), "rb") as stream:
        data = stream.read(REQUEST_LIMIT + 1)
    if len(data) > REQUEST_LIMIT:
        raise SftpError(tr("native.sftp.requestSize"))
    return data


def mailbox_write(folder, name, value):
    temporary = folder / (name + ".tmp")
    temporary.write_text(json.dumps(value, ensure_ascii=True), encoding="ascii")
    mailbox_io(os.replace, temporary, folder / name)


def directory_session(args):
    """One pane, one serialized SFTP connection, never a directory-result cache."""
    folder = Path(args.session)
    # Exclusive creation: never adopt a stale mailbox or follow an existing link.
    mailbox_io(os.mkdir, folder, 0o700)
    parent = None
    connection = None
    stopped = threading.Event()
    finished = threading.Event()
    request_deadline = None
    watcher = None
    try:
        parent_pid = os.getppid()
        if os.name == "nt":
            from sftp_windows import ParentProcess, protect
            protect(folder, directory=True)
            parent = ParentProcess(parent_pid)

        def watch_owner():
            while not finished.wait(0.25):
                alive = parent.alive() if parent is not None else os.getppid() == parent_pid
                expired = request_deadline is not None and time.monotonic() >= request_deadline
                if stopped.is_set() or not alive or expired or (folder / "close").exists():
                    stopped.set()
                    # Keep guarding startup too: ssh may be assigned after close arrives.
                    current = connection
                    if current is not None:
                        current.terminate()

        watcher = threading.Thread(target=watch_owner, daemon=True)
        watcher.start()
        def run_op(op, path, name, mode_hint=""):
            nonlocal connection
            try:
                if connection is None:
                    connection = Sftp(args)
                    connection.__enter__()
                if stopped.is_set():
                    return None
                if op == "list":
                    return connection.list(path)
                if op == "mkdir":
                    return connection.mkdir(path, name)
                if op == "rename":
                    return connection.rename(path, name)
                if op == "preview":
                    return connection.preview(path, name, mode_hint=mode_hint)
                if op == "chmod":
                    return connection.chmod(path, name)
                return connection.delete(path)
            except SftpError as error:
                if connection is not None and (
                    connection.process is None
                    or connection.timed_out
                    or connection.process.poll() is not None
                    or bool(connection.outstanding)
                    or bool(connection.replies)
                ):
                    connection.close()
                    connection = None
                return failure(error)
            except Exception as error:
                if connection is not None:
                    connection.close()
                    connection = None
                return failure(error)

        mailbox_write(folder, "ready.json", {"ready": True})
        sequence = 1
        request_deadline = time.monotonic() + args.timeout
        first_result = run_op(args.op, args.path, args.local if args.op == "preview" else args.name, getattr(args, "mode_hint", ""))
        request_deadline = None
        if first_result is not None and not stopped.is_set():
            mailbox_write(folder, "result-1.json", {"id": 1, "result": first_result})
        activity = time.monotonic()
        while not stopped.wait(0.012):
            marker = folder / "request.ready"
            if not marker.exists():
                if time.monotonic() - activity >= SESSION_IDLE:
                    break
                continue
            request = json.loads(mailbox_io(mailbox_read, folder / "request.json"))
            mailbox_io(mailbox_read, marker)  # Presence publishes the closed request file.
            mailbox_io(marker.unlink)
            if isinstance(request, dict) and "locale" in request:
                sftp_i18n.set_locale(request["locale"])
            ident = request.get("id") if isinstance(request, dict) else None
            if type(ident) is not int or ident != sequence + 1:
                raise SftpError(tr("native.sftp.sequence"))
            if sequence:
                with contextlib.suppress(FileNotFoundError):
                    mailbox_io((folder / ("result-%d.json" % sequence)).unlink)
            sequence = ident
            request_deadline = time.monotonic() + args.timeout
            op = request.get("op", "list")
            if op not in ("list", "mkdir", "rename", "delete", "preview", "chmod"):
                raise SftpError(tr("native.sftp.unsupportedOp"))
            path = request.get("path")
            raw = request.get("raw")
            name = request.get("name", "")
            mode_hint = request.get("mode_hint", "")
            if mode_hint is None:
                mode_hint = ""
            if (
                not isinstance(path, str)
                or (raw is not None and not isinstance(raw, str))
                or not isinstance(name, str)
                or not isinstance(mode_hint, str)
            ):
                raise SftpError(tr("native.sftp.invalidPath"))
            if raw:
                try:
                    path = bytes.fromhex(raw)
                except ValueError:
                    raise SftpError(tr("native.sftp.invalidPath")) from None
            if ("\x00" if isinstance(path, str) else b"\x00") in path:
                raise SftpError(tr("native.sftp.invalidPath"))
            result = run_op(op, path, name, mode_hint)
            if result is None or stopped.is_set():
                break
            # Never replace a destination Luau may hold open without FILE_SHARE_DELETE.
            mailbox_write(folder, "result-%d.json" % ident, {"id": ident, "result": result})
            activity = time.monotonic()
            request_deadline = None
        return {"ok": True}
    finally:
        stopped.set()
        finished.set()
        if watcher is not None:
            watcher.join()
        if connection is not None:
            connection.close()
        if parent is not None:
            parent.close()
        mailbox_io(shutil.rmtree, folder)


def stdio_session(args):
    """Persistent JSON-lines session over stdin/stdout keeping one warm Sftp connection across all ops."""
    parent = None
    connection = None
    stopped = threading.Event()
    finished = threading.Event()
    watcher = None
    reader = None
    wake_r = None
    wake_w = None
    sigterm_received = False
    lines_queue = queue.Queue()
    base_headless = getattr(args, "headless", False)
    in_op = False
    last_activity = time.monotonic()
    prev_sigterm = None
    has_sigterm = hasattr(signal, "SIGTERM") and threading.current_thread() is threading.main_thread()

    def emit(obj):
        line = (json.dumps(obj, ensure_ascii=True, separators=(",", ":")) + "\n").encode("utf-8")
        sys.stdout.buffer.write(line)
        sys.stdout.buffer.flush()

    def wake_reader():
        fd = wake_w
        if fd is not None:
            with contextlib.suppress(OSError):
                os.write(fd, b"\x00")

    def trigger_stop():
        stopped.set()
        wake_reader()
        current = connection
        if current is not None:
            current.terminate()
        lines_queue.put(None)

    try:
        parent_pid = os.getppid()
        win_pipe_status = None
        if os.name == "nt":
            from sftp_windows import ParentProcess, pipe_read_status
            parent = ParentProcess(parent_pid)
            win_pipe_status = pipe_read_status

        stdin_buf = getattr(sys.stdin, "buffer", None)
        stdin_fd = None
        if stdin_buf is not None:
            with contextlib.suppress(AttributeError, OSError, ValueError):
                stdin_fd = stdin_buf.fileno()
        if os.name != "nt" and stdin_fd is not None:
            wake_r, wake_w = os.pipe()
            os.set_blocking(wake_r, False)
            os.set_blocking(wake_w, False)

        def watch_owner():
            while not finished.wait(0.25):
                alive = parent.alive() if parent is not None else os.getppid() == parent_pid
                paused = getattr(connection, "paused", 0) if connection is not None else 0
                idle_expired = not in_op and paused == 0 and (time.monotonic() - last_activity >= SESSION_IDLE)
                if sigterm_received or stopped.is_set() or not alive or idle_expired:
                    trigger_stop()
                    return

        def read_stdin():
            pending = bytearray()
            try:
                while not stopped.is_set() and not sigterm_received:
                    if stdin_fd is None:
                        if stdin_buf is None:
                            lines_queue.put(None)
                            return
                        raw_line = stdin_buf.readline()
                        if not raw_line:
                            lines_queue.put(None)
                            return
                        lines_queue.put(raw_line)
                        continue
                    if os.name != "nt":
                        status = _wait_readable_posix(stdin_fd, wake_r)
                        if status == "wake" or sigterm_received or stopped.is_set():
                            if sigterm_received and not stopped.is_set():
                                trigger_stop()
                            return
                        if status != "fd":
                            continue
                    elif win_pipe_status is not None:
                        status = win_pipe_status(stdin_fd)
                        if status < 0:
                            if pending:
                                lines_queue.put(bytes(pending))
                                pending.clear()
                            lines_queue.put(None)
                            return
                        if status == 0:
                            if stopped.wait(0.02) or sigterm_received:
                                if sigterm_received and not stopped.is_set():
                                    trigger_stop()
                                return
                            continue
                    try:
                        chunk = os.read(stdin_fd, 4096)
                    except (InterruptedError, BlockingIOError):
                        continue
                    if not chunk:
                        if pending:
                            lines_queue.put(bytes(pending))
                            pending.clear()
                        lines_queue.put(None)
                        return
                    pending.extend(chunk)
                    while True:
                        nl = pending.find(b"\n")
                        if nl < 0:
                            break
                        lines_queue.put(bytes(pending[:nl + 1]))
                        del pending[:nl + 1]
                if sigterm_received and not stopped.is_set():
                    trigger_stop()
            except (OSError, ValueError):
                lines_queue.put(None)

        if has_sigterm:
            def handle_sigterm(_signum, _frame):
                nonlocal sigterm_received
                sigterm_received = True
                wake_reader()
            prev_sigterm = signal.signal(signal.SIGTERM, handle_sigterm)

        watcher = threading.Thread(target=watch_owner, daemon=True)
        watcher.start()
        reader = threading.Thread(target=read_stdin, daemon=True)
        reader.start()

        def run_op(ident, op, path, name, local_arg, overwrite, expected_mtime=None, expected_size=None, mode_hint=""):
            nonlocal connection
            started_at = time.monotonic()

            def on_progress(done, total):
                if stopped.is_set() or sigterm_received:
                    return
                elapsed = max(time.monotonic() - started_at, 0.001)
                bps = int(done / elapsed) if done > 0 else 0
                emit({"type": "progress", "id": ident, "bytes": done, "total": total, "rate": bps})

            try:
                if op in PICKERS:
                    idle_cm = connection.idle() if (connection is not None and hasattr(connection, "idle")) else contextlib.nullcontext()
                    with idle_cm, contextlib.closing(Dialogs(args.timeout)) as dialogs:
                        return dialogs.pick(op, args.headless)
                if op == "upload" and not local_arg and args.headless:
                    raise SftpError(tr("native.sftp.sourcePath"))
                if connection is not None:
                    proc = getattr(connection, "process", _MISSING)
                    if proc is not _MISSING and (
                        proc is None
                        or getattr(connection, "timed_out", False)
                        or proc.poll() is not None
                    ):
                        connection.close()
                        connection = None
                if connection is None:
                    conn = Sftp(args)
                    connection = conn
                    entered = conn.__enter__()
                    if entered is not None:
                        connection = entered
                if stopped.is_set() or sigterm_received:
                    return None
                if op == "list":
                    return connection.list(path)
                if op == "mkdir":
                    return connection.mkdir(path, name)
                if op == "rename":
                    return connection.rename(path, name)
                if op == "delete":
                    return connection.delete(path)
                if op == "chmod":
                    return connection.chmod(path, name)
                if op == "preview":
                    return connection.preview(path, local_arg or name, mode_hint=mode_hint, progress_cb=on_progress)
                if op == "edit_get":
                    return connection.edit_get(path, local_arg or name, progress_cb=on_progress)
                if op == "edit_put":
                    return connection.edit_put(
                        path, local_arg,
                        expected_mtime=expected_mtime, expected_size=expected_size,
                        force=overwrite, progress_cb=on_progress,
                    )
                idle_cm = connection.idle() if hasattr(connection, "idle") else contextlib.nullcontext()
                with contextlib.closing(Dialogs(args.timeout)) as dialogs:
                    if op == "upload":
                        if not local_arg:
                            if args.headless:
                                raise SftpError(tr("native.sftp.sourcePath"))
                            with idle_cm:
                                local_arg = dialogs.upload()
                            if not local_arg:
                                return {"ok": True, "cancelled": True}
                        return connection.upload(path, local_arg, dialogs, overwrite, progress_cb=on_progress)
                    return connection.download(path, local_arg, dialogs, overwrite, progress_cb=on_progress)
            except SftpError as error:
                proc = getattr(connection, "process", _MISSING)
                if connection is not None and (
                    proc is _MISSING
                    or proc is None
                    or getattr(connection, "timed_out", False)
                    or proc.poll() is not None
                    or bool(getattr(connection, "outstanding", False))
                    or bool(getattr(connection, "replies", False))
                ):
                    connection.close()
                    connection = None
                return failure(error)
            except Exception as error:
                if connection is not None:
                    connection.close()
                    connection = None
                return failure(error)

        emit({"type": "ready"})
        last_activity = time.monotonic()

        while not stopped.is_set() and not sigterm_received:
            try:
                raw_line = lines_queue.get(timeout=0.25)
            except queue.Empty:
                continue
            if raw_line is None:
                break
            if not raw_line.strip():
                continue
            ident = None
            in_op = True
            try:
                try:
                    text = raw_line.decode("utf-8")
                except UnicodeDecodeError:
                    raise SftpError(tr("native.sftp.invalidRequest")) from None
                try:
                    request = json.loads(text)
                except ValueError:
                    raise SftpError(tr("native.sftp.invalidRequest")) from None
                if not isinstance(request, dict):
                    raise SftpError(tr("native.sftp.invalidRequest"))
                if "locale" in request:
                    sftp_i18n.set_locale(request["locale"])
                maybe_id = request.get("id")
                if type(maybe_id) is not int:
                    raise SftpError(tr("native.sftp.invalidRequest"))
                ident = maybe_id
                op = request.get("op")
                if op not in ("list", "mkdir", "rename", "delete", "preview", "upload", "download", "edit_get", "edit_put", "chmod", *PICKERS):
                    raise SftpError(tr("native.sftp.unsupportedOp"))
                path = request.get("path", ".")
                raw = request.get("raw")
                name = request.get("name", "")
                local_arg = request.get("local", "")
                overwrite = request.get("overwrite", False)
                req_headless = request.get("headless", False)
                expected_mtime = request.get("expected_mtime")
                expected_size = request.get("expected_size")
                mode_hint = request.get("mode_hint", "")
                if name is None:
                    name = ""
                if local_arg is None:
                    local_arg = ""
                if req_headless is None:
                    req_headless = False
                if mode_hint is None:
                    mode_hint = ""
                if (
                    not isinstance(path, str)
                    or (raw is not None and not isinstance(raw, str))
                    or not isinstance(name, str)
                    or not isinstance(local_arg, str)
                    or not isinstance(overwrite, bool)
                    or not isinstance(req_headless, bool)
                    or not isinstance(mode_hint, str)
                ):
                    raise SftpError(tr("native.sftp.invalidRequest"))
                for num_val in (expected_mtime, expected_size):
                    if num_val is not None:
                        if isinstance(num_val, bool) or not isinstance(num_val, (int, float)) or not math.isfinite(num_val) or num_val < 0:
                            raise SftpError(tr("native.sftp.invalidRequest"))
                if raw:
                    try:
                        path = bytes.fromhex(raw)
                    except ValueError:
                        raise SftpError(tr("native.sftp.invalidPath")) from None
                if ("\x00" if isinstance(path, str) else b"\x00") in path:
                    raise SftpError(tr("native.sftp.invalidPath"))
                args.headless = base_headless or req_headless
                res = run_op(
                    ident, op, path, name, local_arg, overwrite,
                    expected_mtime=expected_mtime, expected_size=expected_size, mode_hint=mode_hint,
                )
            except Exception as error:
                res = failure(error)
            finally:
                in_op = False
                last_activity = time.monotonic()
            if res is not None and not stopped.is_set() and not sigterm_received:
                emit({"type": "result", "id": ident, "result": res})
        return None
    finally:
        stopped.set()
        finished.set()
        if has_sigterm and prev_sigterm is not None:
            with contextlib.suppress(Exception):
                signal.signal(signal.SIGTERM, prev_sigterm)
        wake_reader()
        if watcher is not None:
            watcher.join(timeout=1.0)
        if reader is not None:
            reader.join(timeout=1.0)
        both_stopped = (watcher is None or not watcher.is_alive()) and (reader is None or not reader.is_alive())
        if wake_w is not None and both_stopped:
            fd, wake_w = wake_w, None
            with contextlib.suppress(OSError):
                os.close(fd)
        if wake_r is not None and (reader is None or not reader.is_alive()):
            fd, wake_r = wake_r, None
            with contextlib.suppress(OSError):
                os.close(fd)
        if connection is not None:
            connection.close()
        if parent is not None:
            parent.close()


def failure(error):
    if isinstance(error, SftpError):
        return {"ok": False, "error": str(error)}
    if isinstance(error, ImportError):
        return {"ok": False, "error": tr("native.sftp.tkMissing")}
    if isinstance(error, subprocess.TimeoutExpired):
        return {"ok": False, "error": tr("native.sftp.helperTimeout")}
    if isinstance(error, OSError):
        return {"ok": False, "error": tr("native.sftp.access")}
    return {"ok": False, "error": tr("native.sftp.failed")}


class ArgumentParser(argparse.ArgumentParser):
    def error(self, message):
        raise SftpError(tr("native.sftp.arguments"))


def nonneg_int(value):
    try:
        fval = float(value)
    except ValueError:
        raise argparse.ArgumentTypeError(tr("native.sftp.invalidInteger")) from None
    if not math.isfinite(fval) or fval < 0:
        raise argparse.ArgumentTypeError(tr("native.sftp.negative"))
    return int(fval)


def main(argv=None):
    locale_parser = ArgumentParser(add_help=False, allow_abbrev=False)
    locale_parser.add_argument("--locale")
    locale_args, argv = locale_parser.parse_known_args(argv)
    sftp_i18n.set_locale(locale_args.locale)
    parser = ArgumentParser(parents=[locale_parser])
    show_help = "--help" in argv or "-h" in argv
    if show_help:
        parser.description = tr("native.sftp.description")
    parser.add_argument("--config", required=True)
    parser.add_argument("--host", required=True)
    parser.add_argument("--askpass", default="")
    parser.add_argument("--data", default="")
    parser.add_argument("--mux-bin", default="")
    parser.add_argument("--mux-spec", default="")
    parser.add_argument("--session", default="", help=tr("native.sftp.sessionHelp") if show_help else None)
    parser.add_argument("--stdio", action="store_true", help=tr("native.sftp.stdioHelp") if show_help else None)
    parser.add_argument("--op", choices=("list", "upload", "download", "mkdir", "rename", "delete", "preview", "edit_get", "edit_put", "chmod", *PICKERS))
    parser.add_argument("--path", default=".")
    # Hex bytes of a remote path that is not valid UTF-8 (the listing's "raw" field).
    parser.add_argument("--raw-path", default="")
    parser.add_argument("--name", default="")
    parser.add_argument("--local", default="")
    parser.add_argument("--overwrite", action="store_true")
    parser.add_argument("--expected-mtime", type=nonneg_int, default=None)
    parser.add_argument("--expected-size", type=nonneg_int, default=None)
    parser.add_argument("--mode-hint", default="", choices=("", "head", "tail"))
    parser.add_argument("--headless", action="store_true")
    # Seconds without SFTP progress (dialogs excluded) before the session is stopped.
    parser.add_argument("--timeout", type=float, default=600)
    args = parser.parse_args(argv)
    if not args.stdio and not args.op:
        raise SftpError(tr("native.sftp.arguments"))
    if args.stdio and args.session:
        raise SftpError(tr("native.sftp.arguments"))
    orig_display = os.environ.get("DISPLAY", "")
    orig_wayland = os.environ.get("WAYLAND_DISPLAY", "")
    if os.name != "nt" and sys.platform != "darwin" and not orig_display and not orig_wayland:
        args.headless = True
    if not args.host or args.host.startswith("-") or any(ch in args.host for ch in "\x00\r\n"):
        raise SftpError(tr("native.sftp.alias"))
    if not 0 < args.timeout <= 86400:
        raise SftpError(tr("native.sftp.timeoutRange"))
    if args.raw_path:
        try:
            args.path = bytes.fromhex(args.raw_path)
        except ValueError:
            raise SftpError(tr("native.sftp.invalidPath")) from None
    if ("\x00" if isinstance(args.path, str) else b"\x00") in args.path:
        raise SftpError(tr("native.sftp.invalidPath"))
    if not os.path.isfile(args.config):
        raise SftpError(tr("native.sftp.configMissing"))
    has_mux = bool(args.mux_bin and args.mux_spec and os.path.isfile(args.mux_bin) and os.path.isfile(args.mux_spec))
    if not has_mux and shutil.which("ssh") is None:
        raise SftpError(tr("native.sftp.missingSsh"))
    if args.stdio:
        return stdio_session(args)
    if args.session:
        if args.op not in ("list", "mkdir", "rename", "delete", "preview", "chmod"):
            raise SftpError(tr("native.sftp.directoryOnly"))
        return directory_session(args)
    dialogs = Dialogs(args.timeout)
    try:
        if args.op in PICKERS:
            return dialogs.pick(args.op, args.headless)
        if args.op == "upload" and not args.local:
            if args.headless:
                raise SftpError(tr("native.sftp.sourcePath"))
            args.local = dialogs.upload()
            if not args.local:
                return {"ok": True, "cancelled": True}
        with Sftp(args) as connection:
            if args.op == "list":
                result = connection.list(args.path)
            elif args.op == "mkdir":
                result = connection.mkdir(args.path, args.name)
            elif args.op == "rename":
                result = connection.rename(args.path, args.name)
            elif args.op == "delete":
                result = connection.delete(args.path)
            elif args.op == "chmod":
                result = connection.chmod(args.path, args.name)
            elif args.op == "preview":
                result = connection.preview(args.path, args.local or args.name, mode_hint=args.mode_hint)
            elif args.op == "edit_get":
                result = connection.edit_get(args.path, args.local or args.name)
            elif args.op == "edit_put":
                result = connection.edit_put(
                    args.path, args.local,
                    expected_mtime=args.expected_mtime, expected_size=args.expected_size, force=args.overwrite,
                )
            elif args.op == "upload":
                result = connection.upload(args.path, args.local, dialogs, args.overwrite)
            else:
                result = connection.download(args.path, args.local, dialogs, args.overwrite)
            connection.finish()
            return result
    finally:
        dialogs.close()


def run():
    try:
        result = main()
    except Exception as error:
        result = failure(error)
    except KeyboardInterrupt:
        result = {"ok": True, "cancelled": True}
    if result is None:
        return 0
    print(json.dumps(result, ensure_ascii=True))
    return 0 if result.get("ok") else 1


if __name__ == "__main__":
    sys.exit(run())
