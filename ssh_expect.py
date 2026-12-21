#!/usr/bin/env python3
"""Host-side PTY Expect wrapper for remote-only Tern sessions (when no local window half runs)."""

import codecs
import errno
import json
import os
import re
import select
import sys
import time

ANSI_RE = re.compile(
    r"\x1b(?:\][^\x07\x1b]*(?:\x07|\x1b\\)|\[[0-?]*[ -/]*[@-~]|[@-Z\\-_])"
)


def strip_ansi(text):
    return ANSI_RE.sub("", text)


def prompt_suffix(line):
    return line.rstrip(" ")


def load_spec(path):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            data = json.load(handle)
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass
    return data


def last_nonblank_line(screen_text):
    clean = strip_ansi(screen_text).replace("\r\n", "\n").replace("\r", "\n")
    final = ""
    for line in clean.split("\n"):
        if line.strip():
            final = prompt_suffix(line)
    return final, clean


def write_all(fd, data):
    view = memoryview(data)
    while view:
        try:
            written = os.write(fd, view)
        except OSError as exc:
            if exc.errno == errno.EINTR:
                continue
            if exc.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
                select.select([], [fd], [], 0.05)
                continue
            raise
        if written <= 0:
            raise OSError("short write")
        view = view[written:]


def step_matches(step, ready, line, signature, before_sig, previous_send):
    expect = step.get("expect", "")
    if expect == "":
        return ready
    if not line or signature == before_sig:
        return False
    if expect not in line:
        return False
    if previous_send:
        if line == previous_send:
            return False
        if len(previous_send) >= 2 and len(line) >= 2 and (
            line.endswith(previous_send) or previous_send.endswith(line)
        ):
            return False
    return True


def run_posix(spec, argv):
    import fcntl
    import pty
    import signal
    import termios
    import tty

    timeout = float(spec.get("timeout", 30))
    ready_file = spec.get("ready_file", "")
    steps = list(spec.get("steps") or [])
    deadline = time.monotonic() + timeout
    index = 0
    ready = False
    before_sig = ""
    previous_send = None
    buf = ""
    scanned_buf = None
    cached_line = ""
    cached_sig = ""
    decoder = codecs.getincrementaldecoder("utf-8")("replace")
    stdin_fd = sys.stdin.fileno()
    stdout_fd = sys.stdout.fileno()
    old_tty = None
    try:
        if os.isatty(stdin_fd):
            old_tty = termios.tcgetattr(stdin_fd)
    except OSError:
        old_tty = None

    pid, master_fd = pty.fork()
    if pid == 0:
        try:
            os.execvp(argv[0], argv)
        except BaseException:
            os._exit(127)
        os._exit(127)

    def sync_winsize(*_args):
        try:
            packed = fcntl.ioctl(stdin_fd, termios.TIOCGWINSZ, b"\x00" * 8)
            fcntl.ioctl(master_fd, termios.TIOCSWINSZ, packed)
        except OSError:
            pass

    sync_winsize()
    try:
        signal.signal(signal.SIGWINCH, sync_winsize)
    except (OSError, ValueError):
        pass

    if old_tty is not None:
        try:
            tty.setraw(stdin_fd)
        except OSError:
            pass

    status = 0
    watch_stdin = True
    try:
        while True:
            now = time.monotonic()
            active = index < len(steps) and now < deadline
            if index < len(steps) and now >= deadline:
                steps.clear()
                active = False

            if active and not ready and ready_file and os.path.exists(ready_file):
                ready = True
                try:
                    os.unlink(ready_file)
                except OSError:
                    pass

            if active:
                if buf != scanned_buf:
                    cached_line, cached_sig = last_nonblank_line(buf)
                    scanned_buf = buf
                if index < len(steps) and step_matches(
                    steps[index], ready, cached_line, cached_sig, before_sig, previous_send
                ):
                    step = steps[index]
                    payload = (step.get("send", "") + "\r").encode("utf-8")
                    try:
                        write_all(master_fd, payload)
                    except OSError:
                        break
                    before_sig = cached_sig
                    previous_send = (
                        None
                        if step.get("secret")
                        else prompt_suffix(step.get("send", ""))
                    )
                    step["send"] = ""
                    index += 1
                if index >= len(steps):
                    steps.clear()
                    active = False
            wait_s = 0.05 if active else None
            read_fds = [master_fd, stdin_fd] if watch_stdin else [master_fd]
            try:
                rlist, _, _ = select.select(read_fds, [], [], wait_s)
            except OSError as exc:
                if exc.errno == errno.EINTR:
                    continue
                break

            if master_fd in rlist:
                try:
                    chunk = os.read(master_fd, 16384)
                except OSError:
                    chunk = b""
                if not chunk:
                    break
                try:
                    write_all(stdout_fd, chunk)
                except OSError:
                    break
                if active:
                    buf = (buf + decoder.decode(chunk, False))[-8192:]
            if watch_stdin and stdin_fd in rlist:
                try:
                    user_in = os.read(stdin_fd, 4096)
                except OSError:
                    user_in = b""
                if not user_in:
                    watch_stdin = False
                else:
                    try:
                        write_all(master_fd, user_in)
                    except OSError:
                        break
    finally:
        steps.clear()
        if ready_file and os.path.exists(ready_file):
            try:
                os.unlink(ready_file)
            except OSError:
                pass
        if old_tty is not None:
            try:
                termios.tcsetattr(stdin_fd, termios.TCSADRAIN, old_tty)
            except OSError:
                pass
        try:
            os.close(master_fd)
        except OSError:
            pass
        try:
            _, wait_status = os.waitpid(pid, 0)
            if os.WIFEXITED(wait_status):
                status = os.WEXITSTATUS(wait_status)
            elif os.WIFSIGNALED(wait_status):
                status = 128 + os.WTERMSIG(wait_status)
            else:
                status = 1
        except OSError:
            status = 1
    return status


def main():
    if len(sys.argv) < 3:
        return 1
    spec_path = sys.argv[1]
    argv = sys.argv[2:]
    try:
        spec = load_spec(spec_path)
    except Exception:
        os.execvp(argv[0], argv)
        return 1
    if os.name != "posix":
        import subprocess

        return subprocess.call(argv)
    return run_posix(spec, argv)


if __name__ == "__main__":
    sys.exit(main())
