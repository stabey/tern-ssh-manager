"""Private OpenSSH askpass entry point for the graphical SFTP backend.

Only a password prompt may access the existing saved-password helpers. Host-key
questions prefer Tern's native picker (`hostkey-<nonce>.req/.ans`), falling back
to macOS osascript dialogs or Tk. Other authentication challenges use macOS
osascript dialogs on macOS or Tk elsewhere. Answers go solely to OpenSSH's
private stdout pipe, never to application logs.
"""

import contextlib
import os
import shutil
import subprocess
import sys
import time
import uuid

# Isolated Python (-I) omits the script directory. Only trust bundled siblings.
_plugin_dir = os.path.dirname(os.path.realpath(__file__))
if not sys.path or sys.path[0] != _plugin_dir:
    sys.path.insert(0, _plugin_dir)

import sftp_i18n
from sftp_i18n import tr


def saved_password(prompt):
    path = os.environ.get("TERN_SFTP_SAVED_ASKPASS", "")
    if not path:
        return None
    if path.lower().endswith(".rules"):
        try:
            if os.name == "nt":
                from sftp_windows import protect
                protect(os.path.dirname(os.path.abspath(path)), directory=True)
                protect(path)
            with open(path, encoding="utf-8-sig") as rules:
                lines = rules.read().splitlines()
            chosen = None
            fallback = None
            for line in lines:
                parts = line.split("\t")
                if len(parts) == 3 and parts[0] == "P" and parts[1]:
                    # Prefix only: OpenSSH puts the hop label first, and a server
                    # must not obtain another hop's password by echoing its label.
                    if prompt.casefold().startswith(parts[1].casefold()):
                        chosen = parts[2]
                        break
                elif len(parts) == 2 and parts[0] == "F":
                    fallback = parts[1]
            chosen = chosen or fallback
            if chosen:
                if os.name == "nt":
                    protect(chosen)
                with open(chosen, "rb") as secret_file:
                    secret = secret_file.read(4097).rstrip(b"\r\n")
                if secret and len(secret) <= 4096 and b"\n" not in secret and b"\r" not in secret:
                    return secret
        except (OSError, UnicodeError):
            pass
    elif os.name != "nt" and path.endswith(".sh"):
        try:
            env = os.environ.copy()
            env["TSM_HOSTKEY_PROBE"] = "1"
            result = subprocess.run(
                ["/bin/sh", path, prompt], stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env, timeout=15,
            )
            secret = result.stdout.rstrip(b"\r\n")
            if result.returncode == 0 and secret and len(secret) <= 4096 and b"\n" not in secret and b"\r" not in secret:
                return secret
        except (OSError, subprocess.TimeoutExpired):
            pass
    return None


def _askpass_dir():
    raw = os.environ.get("TERN_SFTP_ASKPASS_DIR", "").strip()
    if raw:
        return raw
    saved = os.environ.get("TERN_SFTP_SAVED_ASKPASS", "").strip()
    if saved:
        return os.path.dirname(os.path.abspath(saved))
    return ""


def _wake_tern():
    if os.environ.get("SSH_MANAGER_REMOTE_READY") == "1":
        return
    tern_exe = os.environ.get("TERN_EXE") or shutil.which("tern")
    if not tern_exe:
        return
    env = os.environ.copy()
    env["TERN_PANE"] = ""
    env["TERN_WINDOW_KEY"] = os.environ.get("TERN_SFTP_WINDOW") or os.environ.get("SSH_MANAGER_WINDOW") or ""
    kwargs = {
        "stdin": subprocess.DEVNULL,
        "stdout": subprocess.DEVNULL,
        "stderr": subprocess.DEVNULL,
        "env": env,
        "timeout": 2,
    }
    if os.name == "nt":
        kwargs["creationflags"] = subprocess.CREATE_NO_WINDOW
    with contextlib.suppress(OSError, subprocess.TimeoutExpired):
        subprocess.run([tern_exe, "ctl", "plugins", "run", "plugin.ssh-manager.SSH_MANAGER_HOSTKEY_WAKE"], **kwargs)


def tern_hostkey_dialog(prompt):
    folder = _askpass_dir()
    if not folder:
        return None
    try:
        os.makedirs(folder, exist_ok=True)
        if os.name == "nt":
            from sftp_windows import protect
            protect(folder, directory=True)
        else:
            os.chmod(folder, 0o700)
    except OSError:
        return None

    nonce = uuid.uuid4().hex
    req_path = os.path.join(folder, f"hostkey-{nonce}.req")
    tmp_path = req_path + ".tmp"
    ans_path = os.path.join(folder, f"hostkey-{nonce}.ans")
    shown = prompt.replace("\r\n", "\n").replace("\r", "\n")

    try:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(ans_path)
        fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                handle.write(nonce + "\n" + shown)
        except BaseException:
            with contextlib.suppress(OSError):
                os.unlink(tmp_path)
            raise
        if os.name == "nt":
            from sftp_windows import protect
            protect(tmp_path)
        os.replace(tmp_path, req_path)
    except OSError:
        return None

    _wake_tern()
    deadline = time.monotonic() + 300.0
    try:
        while time.monotonic() < deadline:
            if os.path.exists(ans_path):
                try:
                    with open(ans_path, "r", encoding="utf-8", errors="replace") as handle:
                        text = handle.read(4096).strip()
                except OSError:
                    time.sleep(0.05)
                    continue
                if text.startswith(nonce + " "):
                    rest = text[len(nonce) + 1:].strip().lower()
                    return b"yes" if rest == "yes" else b"no"
            time.sleep(0.1)
    finally:
        with contextlib.suppress(OSError):
            os.unlink(req_path)
        with contextlib.suppress(OSError):
            os.unlink(ans_path)
    return b"no"


def macos_dialog(prompt, host_key, info_only, echo=False):
    if host_key:
        labels = (tr("native.sftp.hostIdentity"), tr("native.sftp.reject"), tr("native.sftp.trust"))
        script = (
            'on run argv\n'
            '  set promptText to item 1 of argv\n'
            '  try\n'
            '    set r to display dialog promptText with title (item 2 of argv) buttons {(item 3 of argv), (item 4 of argv)} default button 1 cancel button 1 with icon caution\n'
            '    if button returned of r is (item 4 of argv) then return "yes"\n'
            '    return "no"\n'
            '  on error number -128\n'
            '    return "no"\n'
            '  end try\n'
            'end run'
        )
    elif info_only:
        labels = (tr("native.sftp.authTitle"), tr("native.sftp.ok"))
        script = (
            'on run argv\n'
            '  set promptText to item 1 of argv\n'
            '  try\n'
            '    display dialog promptText with title (item 2 of argv) buttons {(item 3 of argv)} default button 1\n'
            '  end try\n'
            '  return ""\n'
            'end run'
        )
    else:
        labels = (tr("native.sftp.authTitle"), tr("native.sftp.cancel"), tr("native.sftp.ok"))
        hidden_clause = "" if echo else " with hidden answer"
        script = (
            'on run argv\n'
            '  set promptText to item 1 of argv\n'
            '  try\n'
            '    set r to display dialog promptText with title (item 2 of argv) default answer "" buttons {(item 3 of argv), (item 4 of argv)} default button 2 cancel button 1' + hidden_clause + '\n'
            '    return "OK:" & text returned of r\n'
            '  on error number -128\n'
            '    return "CANCEL"\n'
            '  end try\n'
            'end run'
        )
    try:
        res = subprocess.run(
            ["/usr/bin/osascript", "-e", script, "--", prompt, *labels],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=300,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if res.returncode != 0:
        return None
    out = res.stdout.decode("utf-8", "replace").rstrip("\r\n")
    if host_key:
        return b"yes" if out == "yes" else b"no"
    if info_only:
        return b""
    if out.startswith("OK:"):
        return out[3:].encode("utf-8")
    return None


def _ask_string(prompt, echo, root):
    # simpledialog.askstring hardcodes English button labels.
    import tkinter as tk
    from tkinter import simpledialog

    class Challenge(simpledialog.Dialog):
        def body(self, parent):
            tk.Label(parent, text=prompt, justify="left").pack(anchor="w")
            self.entry = tk.Entry(parent, show="" if echo else "*")
            self.entry.pack(fill="x")
            return self.entry

        def buttonbox(self):
            box = tk.Frame(self)
            tk.Button(box, text=tr("native.sftp.ok"), command=self.ok, default="active").pack(side="left", padx=5)
            tk.Button(box, text=tr("native.sftp.cancel"), command=self.cancel).pack(side="left", padx=5)
            box.pack(pady=5)
            self.bind("<Return>", self.ok)
            self.bind("<Escape>", self.cancel)

        def apply(self):
            self.result = self.entry.get()

    return Challenge(root, tr("native.sftp.authTitle")).result


def main():
    sftp_i18n.set_locale(os.environ.get("TERN_SFTP_LOCALE"))
    prompt = os.environ.get("TERN_SFTP_PROMPT") if os.name == "nt" else None
    if prompt is None:
        prompt = sys.argv[1] if len(sys.argv) > 1 else tr("native.sftp.authTitle")
    echo = os.environ.get("TSM_ASKPASS_ECHO") == "1"
    active_marker = os.environ.get("TERN_SFTP_ASKPASS_ACTIVE", "").strip()
    if active_marker:
        with contextlib.suppress(OSError):
            with open(active_marker, "wb"):
                pass
    try:
        lower = prompt.casefold()
        host_key = os.environ.get("SSH_ASKPASS_PROMPT") == "confirm" or any(
            text in lower for text in ("continue connecting", "authenticity of host", "or the fingerprint")
        )
        if host_key and os.environ.get("TSM_HOSTKEY_PROBE") == "1":
            sys.stdout.buffer.write(b"no\n")
            sys.stdout.buffer.flush()
            return 0
        answer = None
        if not host_key and "password" in lower and "passphrase" not in lower:
            answer = saved_password(prompt)
        if answer is None and host_key:
            answer = tern_hostkey_dialog(prompt)
        if answer is None:
            if os.environ.get("TERN_SFTP_FAKE_DISPLAY") == "1":
                sys.stderr.write("headless askpass requires a saved password or key without passphrase\n")
                sys.stderr.flush()
                return 1
            info_only = os.environ.get("SSH_ASKPASS_PROMPT") == "none"
            if sys.platform == "darwin" and os.path.exists("/usr/bin/osascript"):
                answer = macos_dialog(prompt, host_key, info_only, echo=echo)
                if answer is None:
                    return 1
            else:
                import tkinter as tk
                from tkinter import messagebox
                root = tk.Tk()
                root.withdraw()
                root.attributes("-topmost", True)
                try:
                    if host_key:
                        answer = b"yes" if messagebox.askyesno(
                            tr("native.sftp.hostIdentity"), prompt, parent=root, default="no", icon="warning",
                        ) else b"no"
                    elif info_only:
                        messagebox.showinfo(tr("native.sftp.authTitle"), prompt, parent=root)
                        answer = b""
                    else:
                        value = _ask_string(prompt, echo, root)
                        if value is None:
                            return 1
                        answer = value.encode("utf-8")
                finally:
                    root.destroy()
        sys.stdout.buffer.write(answer + b"\n")
        sys.stdout.buffer.flush()
        return 0
    finally:
        if active_marker:
            with contextlib.suppress(OSError):
                os.unlink(active_marker)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:
        # Never print exceptions: they may contain a prompt or credential.
        sys.exit(1)
