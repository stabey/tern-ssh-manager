package main

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha1"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
)

type hostKeyChangedError struct {
	DisplayHost    string
	Host           string
	Port           int
	Hostname       string
	RemoteAddr     net.Addr
	KHPath         string
	NewKey         ssh.PublicKey
	NewType        string
	NewFingerprint string
	OldType        string
	OldFingerprint string
	Want           []knownhosts.KnownKey
}

func (e *hostKeyChangedError) Error() string {
	return fmt.Sprintf(
		"@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@\n"+
			"@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\n"+
			"@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@\n"+
			"IT IS POSSIBLE THAT SOMEONE IS DOING SOMETHING NASTY!\n"+
			"Offending key for host %s found in %s.\n"+
			"Host key verification failed.",
		e.DisplayHost, e.KHPath,
	)
}

func (e *hostKeyChangedError) OffendingLines() []int {
	cleanKH := filepath.Clean(e.KHPath)
	seen := make(map[int]bool)
	var lines []int
	for _, w := range e.Want {
		if w.Line > 0 && filepath.Clean(w.Filename) == cleanKH && !seen[w.Line] {
			seen[w.Line] = true
			lines = append(lines, w.Line)
		}
	}
	sort.Ints(lines)
	return lines
}

// Prompter delivers interactive auth or host-key prompts back to the initializer client.
type Prompter interface {
	Prompt(ctx context.Context, prompt string, echo bool) (string, error)
}

func userHomeDir() string {
	if runtime.GOOS == "windows" {
		if h := strings.TrimSpace(os.Getenv("USERPROFILE")); h != "" {
			return h
		}
		if h := strings.TrimSpace(os.Getenv("HOME")); h != "" {
			return h
		}
	} else {
		if h := strings.TrimSpace(os.Getenv("HOME")); h != "" {
			return h
		}
		if h := strings.TrimSpace(os.Getenv("USERPROFILE")); h != "" {
			return h
		}
	}
	h, _ := os.UserHomeDir()
	return h
}

func expandHomePath(p string) string {
	if p == "~" {
		return userHomeDir()
	}
	if strings.HasPrefix(p, "~/") || strings.HasPrefix(p, `~\`) {
		home := userHomeDir()
		if home == "" {
			return p
		}
		return filepath.Join(home, filepath.FromSlash(strings.ReplaceAll(p[2:], `\`, "/")))
	}
	return p
}

func resolveKnownHostsPath() string {
	if p := strings.TrimSpace(os.Getenv("TSM_MUX_KNOWN_HOSTS")); p != "" {
		return expandHomePath(p)
	}
	home := userHomeDir()
	return filepath.Join(home, ".ssh", "known_hosts")
}

func ensureKnownHostsFile(path string) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("create known_hosts directory %s: %w", dir, err)
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_RDONLY, 0o600)
	if err != nil {
		return fmt.Errorf("create known_hosts %s: %w", path, err)
	}
	_ = f.Close()
	return nil
}

func appendKnownHost(mu *sync.Mutex, khPath string, host string, port int, key ssh.PublicKey) error {
	mu.Lock()
	defer mu.Unlock()

	if err := ensureKnownHostsFile(khPath); err != nil {
		return err
	}
	existing, _ := os.ReadFile(khPath)
	needLeadingNewline := len(existing) > 0 && existing[len(existing)-1] != '\n'

	addr := knownhosts.Normalize(net.JoinHostPort(host, strconv.Itoa(port)))
	line := knownhosts.Line([]string{addr}, key)

	f, err := os.OpenFile(khPath, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o600)
	if err != nil {
		return fmt.Errorf("open known_hosts for append: %w", err)
	}
	defer f.Close()

	var entry string
	if needLeadingNewline {
		entry = "\n" + line + "\n"
	} else {
		entry = line + "\n"
	}
	if _, err := f.WriteString(entry); err != nil {
		return fmt.Errorf("write known_hosts: %w", err)
	}
	return nil
}

func makeHostKeyCallback(
	ctx context.Context,
	khMu *sync.Mutex,
	khPath string,
	node NodeSpec,
	askpassPath string,
	askpassDir string,
	prompter Prompter,
) ssh.HostKeyCallback {
	return func(hostname string, remote net.Addr, key ssh.PublicKey) error {
		khMu.Lock()
		errInit := ensureKnownHostsFile(khPath)
		var cb ssh.HostKeyCallback
		if errInit == nil {
			cb, errInit = knownhosts.New(khPath)
		}
		khMu.Unlock()
		if errInit != nil {
			return fmt.Errorf("load known_hosts %s: %w", khPath, errInit)
		}

		err := cb(hostname, remote, key)
		if err == nil {
			return nil
		}

		var keyErr *knownhosts.KeyError
		if !errors.As(err, &keyErr) {
			return err
		}

		displayHost := node.Host
		if node.Port != 22 {
			displayHost = fmt.Sprintf("[%s]:%d", node.Host, node.Port)
		}

		fp := ssh.FingerprintSHA256(key)
		ktype := keyTypeLabel(key.Type())

		// Changed host key: abort handshake immediately with structured details so
		// dialChain can prompt outside the SSH handshake timeout window.
		if len(keyErr.Want) > 0 {
			var oldKey ssh.PublicKey
			for _, w := range keyErr.Want {
				if w.Key != nil && w.Key.Type() == key.Type() {
					oldKey = w.Key
					break
				}
			}
			if oldKey == nil {
				for _, w := range keyErr.Want {
					if w.Key != nil {
						oldKey = w.Key
						break
					}
				}
			}
			var oldType, oldFP string
			if oldKey != nil {
				oldType = keyTypeLabel(oldKey.Type())
				oldFP = ssh.FingerprintSHA256(oldKey)
			}
			wantCopy := make([]knownhosts.KnownKey, len(keyErr.Want))
			copy(wantCopy, keyErr.Want)
			return &hostKeyChangedError{
				DisplayHost:    displayHost,
				Host:           node.Host,
				Port:           node.Port,
				Hostname:       hostname,
				RemoteAddr:     remote,
				KHPath:         khPath,
				NewKey:         key,
				NewType:        ktype,
				NewFingerprint: fp,
				OldType:        oldType,
				OldFingerprint: oldFP,
				Want:           wantCopy,
			}
		}

		// Unknown host key: acceptNew, askpass file dialog, or interactive IPC prompt.
		if node.AcceptNew {
			return appendKnownHost(khMu, khPath, node.Host, node.Port, key)
		}

		var accepted bool
		if askpassPath != "" && askpassDir != "" {
			accepted, err = runHostKeyDialog(ctx, askpassDir, displayHost, ktype, fp)
			if err != nil {
				return err
			}
		} else {
			if prompter == nil {
				return fmt.Errorf("Host key verification failed for %s (no interactive terminal).", displayHost)
			}
			prompt := fmt.Sprintf(
				"The authenticity of host '%s' can't be established.\n"+
					"%s key fingerprint is %s.\n"+
					"Are you sure you want to continue connecting (yes/no)? ",
				displayHost, ktype, fp,
			)
			ans, pErr := prompter.Prompt(ctx, prompt, true)
			if pErr != nil {
				return fmt.Errorf("Host key verification failed: %w", pErr)
			}
			accepted = strings.EqualFold(strings.TrimSpace(ans), "yes")
		}

		if !accepted {
			return fmt.Errorf("Host key verification failed.")
		}
		return appendKnownHost(khMu, khPath, node.Host, node.Port, key)
	}
}

func cleanSingleLineField(s string) string {
	return strings.NewReplacer("\r", "", "\n", "").Replace(s)
}

func triggerHostKeyWake() {
	if strings.TrimSpace(os.Getenv("TSM_MUX_REMOTE_READY")) == "1" {
		return
	}
	ternExe := strings.TrimSpace(os.Getenv("TERN_EXE"))
	if ternExe == "" {
		return
	}
	windowKey := os.Getenv("TSM_MUX_WINDOW")
	cmd := exec.Command(ternExe, "ctl", "plugins", "run", "plugin.ssh-manager.SSH_MANAGER_HOSTKEY_WAKE")
	cmd.Env = withEnvOverrides(os.Environ(), map[string]string{
		"TERN_PANE":       "",
		"TERN_WINDOW_KEY": windowKey,
	})
	cmd.Stdin = nil
	cmd.Stdout = nil
	cmd.Stderr = nil
	configureHiddenCmd(cmd)
	if err := cmd.Start(); err == nil {
		go func() {
			_ = cmd.Wait()
		}()
	}
}

func publishAndWaitHostKeyDialog(
	ctx context.Context,
	askpassDir string,
	displayHost string,
	buildBody func(nonce string) string,
) (string, error) {
	if err := os.MkdirAll(askpassDir, 0o700); err != nil {
		return "", fmt.Errorf("create askpass dir: %w", err)
	}
	var rnd [16]byte
	if _, err := rand.Read(rnd[:]); err != nil {
		return "", fmt.Errorf("generate hostkey nonce: %w", err)
	}
	nonce := hex.EncodeToString(rnd[:])

	reqPath := filepath.Join(askpassDir, "hostkey-"+nonce+".req")
	tmpPath := reqPath + ".tmp"
	ansPath := filepath.Join(askpassDir, "hostkey-"+nonce+".ans")
	_ = os.Remove(ansPath)

	body := buildBody(nonce)
	if err := os.WriteFile(tmpPath, []byte(body), 0o600); err != nil {
		return "", fmt.Errorf("write hostkey request: %w", err)
	}
	if err := os.Rename(tmpPath, reqPath); err != nil {
		_ = os.Remove(tmpPath)
		return "", fmt.Errorf("publish hostkey request: %w", err)
	}
	triggerHostKeyWake()
	defer func() {
		_ = os.Remove(reqPath)
		_ = os.Remove(ansPath)
	}()

	deadline := time.NewTimer(5 * time.Minute)
	defer deadline.Stop()
	ticker := time.NewTicker(100 * time.Millisecond)
	defer ticker.Stop()

	prefix := nonce + " "
	for {
		if raw, err := os.ReadFile(ansPath); err == nil {
			text := strings.TrimSpace(strings.ReplaceAll(string(raw), "\r", ""))
			if strings.HasPrefix(text, prefix) {
				return strings.TrimSpace(strings.TrimPrefix(text, prefix)), nil
			}
		}
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case <-deadline.C:
			return "", fmt.Errorf("Host key verification timed out for %s.", displayHost)
		case <-ticker.C:
		}
	}
}

func runHostKeyDialog(ctx context.Context, askpassDir, displayHost, keyType, fingerprint string) (bool, error) {
	ans, err := publishAndWaitHostKeyDialog(ctx, askpassDir, displayHost, func(nonce string) string {
		return fmt.Sprintf(
			"%s\nThe authenticity of host '%s' can't be established.\n%s key fingerprint is %s.\nAre you sure you want to continue connecting (yes/no/[fingerprint])? ",
			nonce, displayHost, keyType, fingerprint,
		)
	})
	if err != nil {
		return false, err
	}
	return strings.EqualFold(ans, "yes"), nil
}

func runChangedHostKeyDialog(ctx context.Context, askpassDir string, changed *hostKeyChangedError) (bool, error) {
	offending := changed.OffendingLines()
	lineStrs := make([]string, len(offending))
	for i, n := range offending {
		lineStrs[i] = strconv.Itoa(n)
	}
	ans, err := publishAndWaitHostKeyDialog(ctx, askpassDir, changed.DisplayHost, func(nonce string) string {
		return fmt.Sprintf(
			"%s\nCHANGED_HOST_KEY\nhost=%s\nknown_hosts=%s\noffending_lines=%s\nold_type=%s\nold_fingerprint=%s\nnew_type=%s\nnew_fingerprint=%s\n"+
				"Remote host identification has changed for '%s'.\n"+
				"Old key: %s %s\n"+
				"New key: %s %s\n"+
				"Offending key found in %s.",
			nonce,
			cleanSingleLineField(changed.DisplayHost),
			cleanSingleLineField(changed.KHPath),
			strings.Join(lineStrs, ","),
			cleanSingleLineField(changed.OldType),
			cleanSingleLineField(changed.OldFingerprint),
			cleanSingleLineField(changed.NewType),
			cleanSingleLineField(changed.NewFingerprint),
			cleanSingleLineField(changed.DisplayHost),
			cleanSingleLineField(changed.OldType), cleanSingleLineField(changed.OldFingerprint),
			cleanSingleLineField(changed.NewType), cleanSingleLineField(changed.NewFingerprint),
			cleanSingleLineField(changed.KHPath),
		)
	})
	if err != nil {
		return false, err
	}
	// Require exact fingerprint-pinned acceptance; plain "yes" is strictly rejected.
	return ans == "replace "+changed.NewFingerprint, nil
}

func confirmChangedHostKey(ctx context.Context, askpassDir string, prompter Prompter, changed *hostKeyChangedError) (bool, error) {
	if askpassDir != "" {
		return runChangedHostKeyDialog(ctx, askpassDir, changed)
	}
	if prompter != nil {
		oldDesc := strings.TrimSpace(changed.OldType + " " + changed.OldFingerprint)
		if oldDesc == "" {
			oldDesc = "unknown"
		}
		newDesc := strings.TrimSpace(changed.NewType + " " + changed.NewFingerprint)
		prompt := fmt.Sprintf(
			"@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@\n"+
				"@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\n"+
				"@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@\n"+
				"IT IS POSSIBLE THAT SOMEONE IS DOING SOMETHING NASTY!\n"+
				"Host:        %s\n"+
				"Known hosts: %s\n"+
				"Stored key:  %s\n"+
				"New key:     %s\n"+
				"Replace the old host key in known_hosts and continue connecting (yes/no)? ",
			changed.DisplayHost, changed.KHPath, oldDesc, newDesc,
		)
		ans, err := prompter.Prompt(ctx, prompt, true)
		if err != nil {
			if ctx.Err() != nil {
				return false, ctx.Err()
			}
			return false, nil
		}
		return strings.EqualFold(strings.TrimSpace(ans), "yes"), nil
	}
	return false, nil
}

type staticNetAddr string

func (a staticNetAddr) Network() string { return "tcp" }
func (a staticNetAddr) String() string  { return string(a) }

func replaceKnownHost(mu *sync.Mutex, khPath string, changed *hostKeyChangedError) error {
	mu.Lock()
	defer mu.Unlock()

	if err := ensureKnownHostsFile(khPath); err != nil {
		return err
	}

	hostname := changed.Hostname
	if hostname == "" {
		hostname = net.JoinHostPort(changed.Host, strconv.Itoa(changed.Port))
	}
	remoteAddr := changed.RemoteAddr
	if remoteAddr == nil {
		remoteAddr = staticNetAddr(hostname)
	}

	cb, err := knownhosts.New(khPath)
	if err != nil {
		return fmt.Errorf("load known_hosts %s: %w", khPath, err)
	}
	err = cb(hostname, remoteAddr, changed.NewKey)
	if err == nil {
		// Another concurrent connection already updated known_hosts to NewKey.
		return nil
	}
	var freshKeyErr *knownhosts.KeyError
	if !errors.As(err, &freshKeyErr) {
		return err
	}

	cleanKH := filepath.Clean(khPath)
	offendingLines := make(map[int]bool, len(freshKeyErr.Want))
	for _, w := range freshKeyErr.Want {
		if w.Line > 0 && filepath.Clean(w.Filename) == cleanKH {
			offendingLines[w.Line] = true
		}
	}

	raw, err := os.ReadFile(khPath)
	if err != nil {
		return fmt.Errorf("read known_hosts %s: %w", khPath, err)
	}
	eol := "\n"
	if bytes.Contains(raw, []byte("\r\n")) {
		eol = "\r\n"
	}

	var lines []string
	if len(raw) > 0 {
		trimmed := strings.TrimSuffix(string(raw), "\n")
		parts := strings.Split(trimmed, "\n")
		lines = make([]string, len(parts))
		for i, p := range parts {
			lines[i] = strings.TrimRight(p, "\r")
		}
	}

	targetNorm := knownhosts.Normalize(net.JoinHostPort(changed.Host, strconv.Itoa(changed.Port)))
	keptLines := make([]string, 0, len(lines)+1)
	for idx, line := range lines {
		lineNum := idx + 1
		if !offendingLines[lineNum] {
			keptLines = append(keptLines, line)
			continue
		}
		updated, keep := pruneHostFromKnownHostsLine(line, targetNorm)
		if keep {
			keptLines = append(keptLines, updated)
		}
	}
	keptLines = append(keptLines, knownhosts.Line([]string{targetNorm}, changed.NewKey))

	out := strings.Join(keptLines, eol) + eol
	return atomicWriteFile(khPath, []byte(out), 0o600)
}

func pruneHostFromKnownHostsLine(line, targetNorm string) (string, bool) {
	marker, hosts, _, _, _, err := ssh.ParseKnownHosts([]byte(line))
	if err != nil || marker != "" || len(hosts) == 0 {
		return line, true
	}
	if len(hosts) == 1 {
		if strings.ContainsAny(hosts[0], "*?") || strings.HasPrefix(hosts[0], "!") {
			return line, true
		}
		return "", false
	}

	start := 0
	for start < len(line) && (line[start] == ' ' || line[start] == '\t') {
		start++
	}
	end := start
	for end < len(line) && line[end] != ' ' && line[end] != '\t' {
		end++
	}
	if start >= end {
		return line, true
	}

	tokens := strings.Split(line[start:end], ",")
	kept := make([]string, 0, len(tokens))
	removed := false
	for _, tok := range tokens {
		if knownHostTokenMatches(tok, targetNorm) {
			removed = true
			continue
		}
		kept = append(kept, tok)
	}
	if !removed {
		return line, true
	}
	if len(kept) == 0 {
		return "", false
	}
	return line[:start] + strings.Join(kept, ",") + line[end:], true
}

func knownHostTokenMatches(tok, targetNorm string) bool {
	if tok == "" || strings.ContainsAny(tok, "*?") || strings.HasPrefix(tok, "!") {
		return false
	}
	if strings.HasPrefix(tok, "|") {
		parts := strings.Split(tok, "|")
		if len(parts) != 4 || parts[1] != "1" {
			return false
		}
		salt, err1 := base64.StdEncoding.DecodeString(parts[2])
		wantHash, err2 := base64.StdEncoding.DecodeString(parts[3])
		if err1 != nil || err2 != nil {
			return false
		}
		mac := hmac.New(sha1.New, salt)
		mac.Write([]byte(targetNorm))
		if hmac.Equal(mac.Sum(nil), wantHash) {
			return true
		}
		lowerNorm := strings.ToLower(targetNorm)
		if lowerNorm != targetNorm {
			mac2 := hmac.New(sha1.New, salt)
			mac2.Write([]byte(lowerNorm))
			return hmac.Equal(mac2.Sum(nil), wantHash)
		}
		return false
	}
	return strings.EqualFold(knownhosts.Normalize(tok), targetNorm)
}

func atomicWriteFile(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, ".known_hosts.tmp.*")
	if err != nil {
		return fmt.Errorf("create temp known_hosts: %w", err)
	}
	tmpPath := tmp.Name()
	cleanupTmp := true
	defer func() {
		if cleanupTmp {
			_ = os.Remove(tmpPath)
		}
	}()

	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp known_hosts: %w", err)
	}
	_ = tmp.Chmod(perm)
	_ = tmp.Sync()
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp known_hosts: %w", err)
	}

	var renameErr error
	for attempt := 0; attempt < 5; attempt++ {
		if renameErr = os.Rename(tmpPath, path); renameErr == nil {
			cleanupTmp = false
			return nil
		}
		time.Sleep(25 * time.Millisecond)
	}
	return fmt.Errorf("replace known_hosts: %w", renameErr)
}

func keyTypeLabel(sshType string) string {
	switch sshType {
	case ssh.KeyAlgoED25519:
		return "ED25519"
	case ssh.KeyAlgoRSA, ssh.KeyAlgoRSASHA256, ssh.KeyAlgoRSASHA512:
		return "RSA"
	case ssh.KeyAlgoECDSA256, ssh.KeyAlgoECDSA384, ssh.KeyAlgoECDSA521:
		return "ECDSA"
	default:
		return sshType
	}
}
