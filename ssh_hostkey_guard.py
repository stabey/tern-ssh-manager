#!/usr/bin/env python3
"""Interactive changed-host-key guard and staged known_hosts updater for OpenSSH.

Used both as a CLI wrapper around interactive Unix `ssh` sessions and as an
in-process helper from `sftp.py`. Reuses Tern's `askpass/hostkey-<nonce>.req/.ans`
protocol so host-key mismatches show the native fingerprint comparison dialog
and only update known_hosts after fingerprint-pinned verification.
"""

import base64
import contextlib
import hashlib
import hmac
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid

HOST_CHANGED_RE = re.compile(r"host key for (\S+) has changed", re.IGNORECASE)
OFFENDING_RE = re.compile(
    r"offending (?:[A-Za-z0-9_-]+ )?key (?:for (?:IP|(\S+)) )?(?:found )?in (.+?):(\d+)\s*$",
    re.IGNORECASE | re.MULTILINE,
)
SERVER_HOST_KEY_RE = re.compile(
    r"server host key:\s+(\S+)\s+(SHA256:[A-Za-z0-9+/=]+)",
    re.IGNORECASE,
)
VALID_FP_RE = re.compile(r"^SHA256:[A-Za-z0-9+/=]+$")


def _normalize_fp(fp):
    if not isinstance(fp, str):
        return ""
    if not fp.startswith("SHA256:"):
        return fp
    return "SHA256:" + fp[7:].rstrip("=")


def _sha256_fp(key_b64):
    raw = base64.b64decode(key_b64.encode("ascii"), validate=True)
    digest = hashlib.sha256(raw).digest()
    return "SHA256:" + base64.b64encode(digest).decode("ascii").rstrip("=")


def _extract_host_from_argv(ssh_argv):
    skip_next = False
    value_flags = {
        "-b", "-c", "-D", "-E", "-e", "-F", "-I", "-i", "-J",
        "-L", "-l", "-m", "-O", "-o", "-p", "-Q", "-R", "-S", "-w",
    }
    after_double_dash = False
    for token in ssh_argv[1:]:
        if skip_next:
            skip_next = False
            continue
        if after_double_dash:
            return token.rsplit("@", 1)[-1]
        if token == "--":
            after_double_dash = True
            continue
        if token in value_flags:
            skip_next = True
            continue
        if token.startswith("-"):
            continue
        return token.rsplit("@", 1)[-1]
    return ""


def _build_probe_argv(ssh_argv, prepend_opts, force_batchmode=False):
    if not ssh_argv:
        return []
    out = [ssh_argv[0]] + list(prepend_opts)
    if force_batchmode:
        out.extend(["-o", "BatchMode=yes"])
    value_flags = {
        "-b", "-c", "-D", "-E", "-e", "-F", "-I", "-i", "-J",
        "-L", "-l", "-m", "-O", "-o", "-p", "-Q", "-R", "-S", "-w",
    }
    skip_next = False
    after_double_dash = False
    had_subsystem = False
    host_seen = False
    i = 1
    while i < len(ssh_argv):
        tok = ssh_argv[i]
        if skip_next:
            skip_next = False
            i += 1
            continue
        if tok == "--" and not after_double_dash:
            after_double_dash = True
            out.append(tok)
            i += 1
            continue
        if not after_double_dash and tok == "-o" and i + 1 < len(ssh_argv):
            opt = ssh_argv[i + 1]
            lower_opt = opt.strip().lower()
            if lower_opt.startswith("localcommand=") or lower_opt.startswith("permitlocalcommand="):
                i += 2
                continue
            out.extend([tok, opt])
            i += 2
            continue
        if not after_double_dash and tok in value_flags:
            out.append(tok)
            skip_next = True
            if i + 1 < len(ssh_argv):
                out.append(ssh_argv[i + 1])
                skip_next = False
                i += 2
                continue
            i += 1
            continue
        if not after_double_dash and tok.startswith("-"):
            if tok in ("-N", "-s", "-T"):
                if tok == "-s":
                    had_subsystem = True
                i += 1
                continue
            # Keep other flags (e.g. -F<cfg> or -p22), strip bundled N/s/T only if pure flags.
            if re.fullmatch(r"-[A-Za-z]+", tok):
                cleaned = "".join(ch for ch in tok[1:] if ch not in ("N", "s", "T"))
                if "s" in tok:
                    had_subsystem = True
                if cleaned:
                    out.append("-" + cleaned)
                i += 1
                continue
            out.append(tok)
            i += 1
            continue
        if not host_seen:
            host_seen = True
            out.append(tok)
            i += 1
            break
        i += 1
    if had_subsystem or host_seen:
        out.append("exit")
    return out


def _probe_env(base_env):
    env = dict(os.environ if base_env is None else base_env)
    env["LC_ALL"] = "C"
    env["TSM_HOSTKEY_PROBE"] = "1"
    if env.get("SSH_ASKPASS"):
        env["SSH_ASKPASS_REQUIRE"] = "force"
        if os.name != "nt" and not env.get("DISPLAY") and not env.get("WAYLAND_DISPLAY"):
            env["DISPLAY"] = ":0"
    return env


def _run_probe(argv, env, timeout=15):
    kwargs = {
        "stdin": subprocess.DEVNULL,
        "stdout": subprocess.DEVNULL,
        "stderr": subprocess.PIPE,
        "env": env,
        "timeout": timeout,
    }
    if os.name == "nt":
        kwargs["creationflags"] = subprocess.CREATE_NO_WINDOW
    try:
        res = subprocess.run(argv, **kwargs)
        return res.stderr.decode("utf-8", "replace")
    except (OSError, subprocess.TimeoutExpired):
        return ""


def _parse_offending(text):
    hits = []
    for match in OFFENDING_RE.finditer(text or ""):
        off_host = (match.group(1) or "").strip()
        path = match.group(2).strip()
        try:
            line_no = int(match.group(3))
        except ValueError:
            continue
        if path and line_no > 0:
            hits.append((path, line_no, off_host))
    return hits


def _parse_kh_line(raw_line):
    line = raw_line.lstrip("\ufeff").rstrip("\r\n")
    stripped = line.strip()
    if not stripped or stripped.startswith("#"):
        return None
    parts = stripped.split()
    marker = ""
    idx = 0
    if parts and parts[0].startswith("@"):
        marker = parts[0].lower()
        idx = 1
    if len(parts) < idx + 3:
        return None
    hosts_field = parts[idx]
    key_type = parts[idx + 1]
    key_b64 = parts[idx + 2]
    comment = " ".join(parts[idx + 3:])
    return {
        "marker": marker,
        "hosts_field": hosts_field,
        "tokens": [t for t in hosts_field.split(",") if t],
        "key_type": key_type,
        "key_b64": key_b64,
        "comment": comment,
    }


def _token_matches_host(token, host):
    if not token or not host:
        return False
    neg = token.startswith("!")
    pat = token[1:] if neg else token
    if pat.startswith("|1|"):
        parts = pat.split("|")
        if len(parts) != 4:
            return False
        try:
            salt = base64.b64decode(parts[2].encode("ascii"), validate=True)
            want = base64.b64decode(parts[3].encode("ascii"), validate=True)
        except Exception:
            return False
        got = hmac.new(salt, host.encode("utf-8"), hashlib.sha1).digest()
        return hmac.compare_digest(got, want)
    if pat.lower() == host.lower():
        return True
    if host.startswith("[") and "]:" in host:
        bare = host[1:host.index("]:")]
        if pat.lower() == bare.lower():
            return True
    return False


def _inspect_known_hosts(kh_path, host, reported_lines):
    try:
        with open(kh_path, "r", encoding="utf-8", errors="replace") as f:
            lines = f.read().splitlines(keepends=True)
    except OSError:
        return None
    reported_set = set(reported_lines)
    matching_lines = set()
    old_type = ""
    old_fp = ""

    for idx, raw_line in enumerate(lines, start=1):
        parsed = _parse_kh_line(raw_line)
        is_reported = idx in reported_set
        matched = False
        if parsed:
            for tok in parsed["tokens"]:
                if _token_matches_host(tok, host):
                    matched = True
                    break
        if matched or is_reported:
            if parsed and parsed["marker"] in ("@revoked", "@cert-authority"):
                return {"blocked": True}
            matching_lines.add(idx)
            if parsed and (not old_fp or is_reported):
                try:
                    fp = _sha256_fp(parsed["key_b64"])
                    old_type = parsed["key_type"]
                    old_fp = fp
                except Exception:
                    pass
    return {
        "blocked": False,
        "lines": lines,
        "offending_lines": sorted(matching_lines),
        "old_type": old_type,
        "old_fp": old_fp,
    }


def _rewrite_known_hosts_lines(lines, host, reported_lines):
    reported_set = set(reported_lines)
    kept = []
    for idx, raw_line in enumerate(lines, start=1):
        parsed = _parse_kh_line(raw_line)
        is_reported = idx in reported_set
        if not parsed:
            kept.append(raw_line)
            continue
        remaining_tokens = [tok for tok in parsed["tokens"] if not _token_matches_host(tok, host)]
        removed_by_host = len(remaining_tokens) < len(parsed["tokens"])
        if parsed["marker"] in ("@revoked", "@cert-authority") and (removed_by_host or is_reported):
            return None
        if removed_by_host:
            if not remaining_tokens:
                continue
            newline = "\r\n" if raw_line.endswith("\r\n") else ("\n" if raw_line.endswith("\n") else "")
            rebuilt = ",".join(remaining_tokens) + " " + parsed["key_type"] + " " + parsed["key_b64"]
            if parsed["comment"]:
                rebuilt += " " + parsed["comment"]
            kept.append(rebuilt + newline)
            continue
        if is_reported:
            # OpenSSH can report an IP-only offending line (`Offending key for IP in ...`).
            continue
        kept.append(raw_line)
    if kept and not kept[-1].endswith(("\n", "\r\n")):
        kept[-1] = kept[-1] + "\n"
    return kept


def _wake_tern(env, window_key=""):
    if env.get("SSH_MANAGER_REMOTE_READY") == "1":
        return
    tern_exe = env.get("TERN_EXE") or shutil.which("tern")
    if not tern_exe:
        return
    wk = window_key or env.get("SSH_MANAGER_WINDOW") or ""
    wake_env = dict(env)
    wake_env["TERN_PANE"] = ""
    wake_env["TERN_WINDOW_KEY"] = wk
    kwargs = {
        "stdin": subprocess.DEVNULL,
        "stdout": subprocess.DEVNULL,
        "stderr": subprocess.DEVNULL,
        "env": wake_env,
        "timeout": 2,
    }
    if os.name == "nt":
        kwargs["creationflags"] = subprocess.CREATE_NO_WINDOW
    with contextlib.suppress(OSError, subprocess.TimeoutExpired):
        subprocess.run([tern_exe, "ctl", "plugins", "run", "plugin.ssh-manager.SSH_MANAGER_HOSTKEY_WAKE"], **kwargs)


def _prompt_changed_host_key(askpass_dir, host, kh_path, offending_lines, old_type, old_fp, new_type, new_fp, env, window_key=""):
    if not askpass_dir:
        return False
    try:
        os.makedirs(askpass_dir, exist_ok=True)
        if os.name != "nt":
            os.chmod(askpass_dir, 0o700)
    except OSError:
        return False

    nonce = uuid.uuid4().hex
    req_path = os.path.join(askpass_dir, f"hostkey-{nonce}.req")
    req_tmp = req_path + ".tmp"
    ans_path = os.path.join(askpass_dir, f"hostkey-{nonce}.ans")

    summary_lines = [
        "@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!",
        f"Host: {host}" if host else "Host: unknown",
        f"known_hosts: {kh_path}",
    ]
    if old_fp:
        summary_lines.append(f"Stored key ({old_type}): {old_fp}" if old_type else f"Stored key: {old_fp}")
    summary_lines.append(f"Presented key ({new_type}): {new_fp}" if new_type else f"Presented key: {new_fp}")

    payload_lines = [
        nonce,
        "CHANGED_HOST_KEY",
        f"host={host}",
        f"known_hosts={kh_path}",
        "offending_lines=" + ",".join(str(n) for n in offending_lines),
        f"old_type={old_type}",
        f"old_fingerprint={old_fp}",
        f"new_type={new_type}",
        f"new_fingerprint={new_fp}",
        *summary_lines,
    ]
    body = "\n".join(payload_lines) + "\n"

    try:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(ans_path)
        fd = os.open(req_tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                handle.write(body)
        except BaseException:
            with contextlib.suppress(OSError):
                os.unlink(req_tmp)
            raise
        os.replace(req_tmp, req_path)
    except OSError:
        return False

    _wake_tern(env, window_key)

    expected = f"{nonce} replace {new_fp}"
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
                    rest = text[len(nonce) + 1:].strip()
                    normalized_rest = rest
                    if rest.startswith("replace "):
                        normalized_rest = "replace " + _normalize_fp(rest[8:].strip())
                    return normalized_rest == expected or rest == f"replace {new_fp}"
            time.sleep(0.1)
    finally:
        with contextlib.suppress(OSError):
            os.unlink(req_path)
        with contextlib.suppress(OSError):
            os.unlink(ans_path)
    return False


def _replace_with_retry(src, dst):
    if os.name != "nt":
        os.chmod(src, 0o600)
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


def _verify_and_commit_known_hosts(ssh_argv, kh_path, host, reported_lines, expected_fp, env):
    try:
        with open(kh_path, "r", encoding="utf-8", errors="replace") as f:
            cur_lines = f.read().splitlines(keepends=True)
    except OSError:
        return False
    base_lines = _rewrite_known_hosts_lines(cur_lines, host, reported_lines)
    if base_lines is None:
        return False

    kh_dir = os.path.dirname(os.path.abspath(kh_path)) or "."
    staged_fd, staged_path = tempfile.mkstemp(prefix=".known_hosts.tsm-", dir=kh_dir)
    try:
        with os.fdopen(staged_fd, "w", encoding="utf-8") as handle:
            handle.writelines(base_lines)
        if os.name != "nt":
            os.chmod(staged_path, 0o600)

        learn_opts = [
            "-o", f"UserKnownHostsFile={staged_path}",
            "-o", "GlobalKnownHostsFile=none",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "UpdateHostKeys=no",
            "-o", "PermitLocalCommand=no",
            "-o", "ClearAllForwardings=yes",
            "-o", "RemoteCommand=none",
            "-o", "RequestTTY=no",
            "-o", "ConnectTimeout=8",
        ]
        learn_argv = _build_probe_argv(ssh_argv, learn_opts, force_batchmode=True)
        _run_probe(learn_argv, env, timeout=15)

        with open(staged_path, "r", encoding="utf-8", errors="replace") as handle:
            after_lines = handle.read().splitlines(keepends=True)

        base_nonempty = [ln.strip() for ln in base_lines if ln.strip() and not ln.lstrip().startswith("#")]
        after_nonempty = [ln.strip() for ln in after_lines if ln.strip() and not ln.lstrip().startswith("#")]

        # OpenSSH appends learned host keys to the end of UserKnownHostsFile.
        if len(after_nonempty) <= len(base_nonempty):
            return False
        if after_nonempty[:len(base_nonempty)] != base_nonempty:
            return False
        added_lines = after_nonempty[len(base_nonempty):]
        if not added_lines:
            return False

        want_norm = _normalize_fp(expected_fp)
        for added in added_lines:
            parsed = _parse_kh_line(added)
            if not parsed or parsed["marker"] in ("@revoked", "@cert-authority"):
                return False
            try:
                got_fp = _sha256_fp(parsed["key_b64"])
            except Exception:
                return False
            if _normalize_fp(got_fp) != want_norm:
                return False

        _replace_with_retry(staged_path, kh_path)
        staged_path = None
        return True
    except OSError:
        return False
    finally:
        if staged_path is not None:
            with contextlib.suppress(OSError):
                os.unlink(staged_path)


def resolve_changed_hostkey(ssh_argv, stderr_text, askpass_dir, env=None, window_key=""):
    """Handles a changed-host-key failure: probes SHA256 fingerprints, prompts Tern UI, and atomically updates known_hosts."""
    if not stderr_text or "remote host identification has changed" not in stderr_text.lower():
        return False
    if not askpass_dir or not ssh_argv:
        return False

    probe_env = _probe_env(env)
    probe_opts = [
        "-v",
        "-o", "FingerprintHash=sha256",
        "-o", "PermitLocalCommand=no",
        "-o", "ClearAllForwardings=yes",
        "-o", "RemoteCommand=none",
        "-o", "RequestTTY=no",
        "-o", "ConnectTimeout=8",
    ]
    probe_argv = _build_probe_argv(ssh_argv, probe_opts, force_batchmode=True)
    probe_stderr = _run_probe(probe_argv, probe_env, timeout=15)

    combined_for_meta = probe_stderr if "remote host identification has changed" in probe_stderr.lower() else stderr_text
    host_match = HOST_CHANGED_RE.search(combined_for_meta) or HOST_CHANGED_RE.search(stderr_text)
    host = host_match.group(1).rstrip(",.") if host_match else _extract_host_from_argv(ssh_argv)

    offending = _parse_offending(probe_stderr) or _parse_offending(stderr_text)
    if not offending:
        return False

    kh_path = ""
    for candidate_path, _ln, _oh in offending:
        if os.path.isfile(candidate_path):
            kh_path = candidate_path
            break
    if not kh_path:
        return False

    reported_lines = [ln for path, ln, _oh in offending if os.path.abspath(path) == os.path.abspath(kh_path)]

    # Extract the presented server host key right before the mismatch banner.
    mismatch_pos = probe_stderr.lower().find("remote host identification has changed")
    search_slice = probe_stderr[:mismatch_pos] if mismatch_pos >= 0 else probe_stderr
    fp_matches = list(SERVER_HOST_KEY_RE.finditer(search_slice))
    if not fp_matches:
        return False
    last_fp_match = fp_matches[-1]
    new_type = last_fp_match.group(1).strip()
    new_fp = _normalize_fp(last_fp_match.group(2).strip())
    if not VALID_FP_RE.match(new_fp):
        return False

    inspected = _inspect_known_hosts(kh_path, host, reported_lines)
    if not inspected or inspected["blocked"]:
        return False

    approved = _prompt_changed_host_key(
        askpass_dir=askpass_dir,
        host=host,
        kh_path=kh_path,
        offending_lines=inspected["offending_lines"] or reported_lines,
        old_type=inspected["old_type"],
        old_fp=inspected["old_fp"],
        new_type=new_type,
        new_fp=new_fp,
        env=probe_env,
        window_key=window_key,
    )
    if not approved:
        return False

    return _verify_and_commit_known_hosts(ssh_argv, kh_path, host, reported_lines, new_fp, probe_env)


def run_cli(askpass_dir, ssh_argv):
    if not ssh_argv:
        return 1
    try:
        proc = subprocess.Popen(ssh_argv, stderr=subprocess.PIPE)
    except OSError as err:
        sys.stderr.write(f"Could not start {ssh_argv[0]}: {err}\n")
        return 127

    prev_sigint = signal.getsignal(signal.SIGINT)
    prev_sigquit = signal.getsignal(signal.SIGQUIT) if hasattr(signal, "SIGQUIT") else None
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    if prev_sigquit is not None:
        signal.signal(signal.SIGQUIT, signal.SIG_IGN)

    def _forward_term(_signum, _frame):
        with contextlib.suppress(OSError):
            proc.terminate()

    prev_sigterm = signal.getsignal(signal.SIGTERM)
    signal.signal(signal.SIGTERM, _forward_term)
    prev_sighup = signal.getsignal(signal.SIGHUP) if hasattr(signal, "SIGHUP") else None
    if prev_sighup is not None:
        signal.signal(signal.SIGHUP, _forward_term)

    tail = b""
    stderr_fd = proc.stderr.fileno()
    try:
        while True:
            try:
                chunk = os.read(stderr_fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            with contextlib.suppress(OSError):
                os.write(2, chunk)
            tail = (tail + chunk)[-16384:]
    finally:
        with contextlib.suppress(OSError):
            proc.stderr.close()

    returncode = proc.wait()
    if returncode == 255 and b"remote host identification has changed" in tail.lower():
        if resolve_changed_hostkey(ssh_argv, tail.decode("utf-8", "replace"), askpass_dir, os.environ):
            with contextlib.suppress(OSError):
                os.write(2, b"\r\nUpdated known_hosts. Reconnecting...\r\n")
            signal.signal(signal.SIGINT, signal.SIG_DFL)
            if prev_sigquit is not None:
                signal.signal(signal.SIGQUIT, signal.SIG_DFL)
            signal.signal(signal.SIGTERM, prev_sigterm)
            if prev_sighup is not None:
                signal.signal(signal.SIGHUP, prev_sighup)
            os.execvp(ssh_argv[0], ssh_argv)
    return returncode


def main():
    argv = sys.argv[1:]
    askpass_dir = ""
    i = 0
    while i < len(argv):
        if argv[i] == "--askpass-dir" and i + 1 < len(argv):
            askpass_dir = argv[i + 1]
            i += 2
        elif argv[i] == "--":
            i += 1
            break
        else:
            break
    ssh_argv = argv[i:]
    return run_cli(askpass_dir, ssh_argv)


if __name__ == "__main__":
    sys.exit(main())
