package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"golang.org/x/term"
)

func runConnect(specPath, pipeOverride string) int {
	spec, err := LoadSpec(specPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "tsm-mux connect: %v\n", err)
		return 1
	}
	absSpec := specPath
	if abs, aErr := filepath.Abs(specPath); aErr == nil {
		absSpec = abs
	}
	endpoint := ResolveEndpoint(spec, pipeOverride)

	const maxMasterAttempts = 3
	for attempt := 0; attempt < maxMasterAttempts; attempt++ {
		conn, spawnedByMe, err := connectOrSpawnDaemon(absSpec, endpoint)
		if err != nil {
			fmt.Fprintf(os.Stderr, "tsm-mux connect: %v\n", err)
			return 1
		}

		retryMaster, initErr := performInitAuth(conn, promptTerminal)
		if initErr != nil {
			_ = conn.Close()
			if !spawnedByMe && retryMaster && attempt+1 < maxMasterAttempts {
				waitEndpointClosed(endpoint, 1500*time.Millisecond)
				continue
			}
			fmt.Fprintf(os.Stderr, "%v\n", initErr)
			return 1
		}

		code, retrySessionMaster, sessErr := runAttachedSession(conn, spec)
		_ = conn.Close()
		if retrySessionMaster && !spawnedByMe && attempt+1 < maxMasterAttempts {
			waitEndpointClosed(endpoint, 1500*time.Millisecond)
			continue
		}
		if sessErr != nil {
			fmt.Fprintf(os.Stderr, "tsm-mux connect: %v\n", sessErr)
			return 1
		}
		return code
	}
	return 1
}

func runSFTP(specPath, pipeOverride string) int {
	spec, err := LoadSpec(specPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "tsm-mux sftp: %v\n", err)
		return 1
	}
	absSpec := specPath
	if abs, aErr := filepath.Abs(specPath); aErr == nil {
		absSpec = abs
	}
	endpoint := ResolveEndpoint(spec, pipeOverride)

	const maxMasterAttempts = 3
	for attempt := 0; attempt < maxMasterAttempts; attempt++ {
		conn, spawnedByMe, err := connectOrSpawnDaemon(absSpec, endpoint)
		if err != nil {
			fmt.Fprintf(os.Stderr, "tsm-mux sftp: %v\n", err)
			return 1
		}

		retryMaster, initErr := performInitAuth(conn, promptAskpassHelper)
		if initErr != nil {
			_ = conn.Close()
			if !spawnedByMe && retryMaster && attempt+1 < maxMasterAttempts {
				waitEndpointClosed(endpoint, 1500*time.Millisecond)
				continue
			}
			fmt.Fprintf(os.Stderr, "%v\n", initErr)
			return 1
		}

		code, retrySessionMaster, sessErr := runSFTPSession(conn)
		_ = conn.Close()
		if retrySessionMaster && !spawnedByMe && attempt+1 < maxMasterAttempts {
			waitEndpointClosed(endpoint, 1500*time.Millisecond)
			continue
		}
		if sessErr != nil {
			fmt.Fprintf(os.Stderr, "tsm-mux sftp: %v\n", sessErr)
			return 1
		}
		return code
	}
	return 1
}

func waitEndpointClosed(endpoint string, maxWait time.Duration) {
	deadline := time.Now().Add(maxWait)
	for time.Now().Before(deadline) {
		c, err := dialEndpoint(endpoint, 50*time.Millisecond)
		if err != nil {
			return
		}
		_ = c.Close()
		time.Sleep(15 * time.Millisecond)
	}
}

func connectOrSpawnDaemon(absSpec, endpoint string) (conn net.Conn, spawnedByMe bool, err error) {
	if conn, dErr := dialEndpoint(endpoint, 400*time.Millisecond); dErr == nil {
		return conn, false, nil
	}

	exePath, err := os.Executable()
	if err != nil {
		return nil, false, fmt.Errorf("resolve executable: %w", err)
	}
	exitCh, err := spawnDetachedDaemon(exePath, []string{"daemon", "--spec", absSpec, "--pipe", endpoint}, os.Environ())
	if err != nil {
		return nil, false, fmt.Errorf("spawn daemon: %w", err)
	}

	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if c, dErr := dialEndpoint(endpoint, 200*time.Millisecond); dErr == nil {
			return c, true, nil
		}
		select {
		case procErr := <-exitCh:
			// Give a brief chance in case another daemon won a concurrent spawn race.
			if c, dErr := dialEndpoint(endpoint, 200*time.Millisecond); dErr == nil {
				return c, false, nil
			}
			if procErr != nil {
				return nil, true, fmt.Errorf("mux daemon exited early: %w", procErr)
			}
			return nil, true, errors.New("mux daemon exited before listening")
		case <-time.After(15 * time.Millisecond):
		}
	}
	return nil, true, fmt.Errorf("timed out waiting for mux daemon on %s", endpoint)
}

func promptAskpassHelper(prompt string, echo bool) (string, error) {
	pythonExe := strings.TrimSpace(os.Getenv("TERN_SFTP_PYTHON"))
	askScript := strings.TrimSpace(os.Getenv("TERN_SFTP_ASKPASS_SCRIPT"))
	if pythonExe != "" && askScript != "" {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
		defer cancel()
		echoFlag := "0"
		if echo {
			echoFlag = "1"
		}
		cmd := exec.CommandContext(ctx, pythonExe, askScript, prompt)
		cmd.Env = withEnvOverrides(os.Environ(), map[string]string{
			"TERN_SFTP_PROMPT": prompt,
			"TSM_ASKPASS_ECHO": echoFlag,
		})
		cmd.Stdin = nil
		var outBuf, errBuf bytes.Buffer
		cmd.Stdout = &outBuf
		cmd.Stderr = &errBuf
		configureHiddenCmd(cmd)
		err := cmd.Run()
		if errBuf.Len() > 0 {
			_, _ = os.Stderr.Write(errBuf.Bytes())
		}
		if err != nil {
			return "", errors.New("authentication cancelled")
		}
		return strings.TrimRight(outBuf.String(), "\r\n"), nil
	}
	if term.IsTerminal(int(os.Stdin.Fd())) {
		return promptTerminal(prompt, echo)
	}
	return "", errors.New("interactive authentication unavailable")
}

func performInitAuth(conn net.Conn, promptFn func(prompt string, echo bool) (string, error)) (retryable bool, err error) {
	if err := WriteFrame(conn, MsgInitAuth, nil); err != nil {
		return true, err
	}
	for {
		mt, pl, err := ReadFrame(conn)
		if err != nil {
			return true, fmt.Errorf("handshake interrupted: %w", err)
		}
		switch mt {
		case MsgReady:
			return false, nil
		case MsgAuthPrompt:
			var p AuthPromptMsg
			if err := json.Unmarshal(pl, &p); err != nil {
				return false, err
			}
			if promptFn == nil {
				_ = WriteJSONFrame(conn, MsgAuthReply, AuthReplyMsg{Cancel: true})
				return false, errors.New("interactive authentication unavailable")
			}
			ans, pErr := promptFn(p.Prompt, p.Echo)
			if pErr != nil {
				_ = WriteJSONFrame(conn, MsgAuthReply, AuthReplyMsg{Cancel: true})
				return false, fmt.Errorf("read prompt response: %w", pErr)
			}
			if err := WriteJSONFrame(conn, MsgAuthReply, AuthReplyMsg{Answer: ans}); err != nil {
				return false, err
			}
		case MsgError:
			var e ErrorMsg
			_ = json.Unmarshal(pl, &e)
			msg := strings.TrimSpace(e.Message)
			if msg == "" {
				msg = "authentication failed"
			}
			return isDeadMasterError(msg), errors.New(msg)
		default:
			return false, fmt.Errorf("unexpected handshake frame %d", mt)
		}
	}
}

func isDeadMasterError(msg string) bool {
	low := strings.ToLower(msg)
	return strings.Contains(low, "master connection lost") ||
		strings.Contains(low, "master connection closed") ||
		strings.Contains(low, "daemon shutting down")
}

// A shell can report success on automatic logout. Tern closes successful
// panes, so reserve a restartable exit for idle shells, never timed commands.
func paneExitCode(code int, command string, idle time.Duration) int {
	if code == 0 && idle >= 30*time.Second && strings.TrimSpace(command) == "" {
		return 255
	}
	return code
}

func runAttachedSession(conn net.Conn, spec *Spec) (exitCode int, retryMaster bool, err error) {
	cols, rows := getTermSize()
	restore, _, rawErr := enterRawMode()
	if rawErr != nil {
		restore = func() {}
	}
	defer restore()

	var writeMu sync.Mutex
	writeFrameSafe := func(mt byte, pl []byte) error {
		writeMu.Lock()
		defer writeMu.Unlock()
		return WriteFrame(conn, mt, pl)
	}
	writeJSONSafe := func(mt byte, v any) error {
		writeMu.Lock()
		defer writeMu.Unlock()
		return WriteJSONFrame(conn, mt, v)
	}

	termType := strings.TrimSpace(os.Getenv("TERM"))
	if termType == "" {
		termType = "xterm-256color"
	}

	if err := writeJSONSafe(MsgOpenSession, OpenSessionMsg{
		Cols:          cols,
		Rows:          rows,
		Term:          termType,
		Env:           []string(spec.Target.Env),
		RemoteCommand: spec.Target.RemoteCommand,
	}); err != nil {
		return 1, true, err
	}

	// Wait for MsgReady (meaning remote SSH session channel + PTY + shell/command started).
	for {
		mt, pl, err := ReadFrame(conn)
		if err != nil {
			return 1, true, err
		}
		if mt == MsgReady {
			break
		}
		if mt == MsgError {
			var e ErrorMsg
			_ = json.Unmarshal(pl, &e)
			msg := strings.TrimSpace(e.Message)
			if msg == "" {
				msg = "failed to open session"
			}
			return 1, isDeadMasterError(msg), errors.New(msg)
		}
		return 1, false, fmt.Errorf("unexpected frame %d waiting for session ready", mt)
	}

	// Store monotonic offsets, not wall time. Zero covers a never-used pane.
	started := time.Now()
	var lastInput atomic.Int64
	triggerReadinessNotification()

	stopCh := make(chan struct{})
	defer close(stopCh)

	resizeCh := watchResize(stopCh, cols, rows)
	go func() {
		for rz := range resizeCh {
			if err := writeJSONSafe(MsgResize, rz); err != nil {
				return
			}
		}
	}()

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, os.Interrupt, syscall.SIGTERM)
	defer signal.Stop(sigCh)
	go func() {
		select {
		case <-stopCh:
			return
		case <-sigCh:
			_ = writeJSONSafe(MsgSignal, SignalMsg{Name: "TERM"})
			_ = conn.Close()
		}
	}()

	go func() {
		buf := make([]byte, 32*1024)
		for {
			n, rErr := os.Stdin.Read(buf)
			if n > 0 {
				lastInput.Store(int64(time.Since(started)))
				if wErr := writeFrameSafe(MsgStdinData, buf[:n]); wErr != nil {
					return
				}
			}
			if rErr != nil {
				if rErr == io.EOF {
					_ = writeFrameSafe(MsgCloseStdin, nil)
				}
				return
			}
			select {
			case <-stopCh:
				return
			default:
			}
		}
	}()

	for {
		mt, pl, err := ReadFrame(conn)
		if err != nil {
			return 255, false, nil
		}
		switch mt {
		case MsgStdoutData:
			if len(pl) > 0 {
				_, _ = os.Stdout.Write(pl)
			}
		case MsgStderrData:
			if len(pl) > 0 {
				_, _ = os.Stderr.Write(pl)
			}
		case MsgExitStatus:
			var es ExitStatusMsg
			if err := json.Unmarshal(pl, &es); err != nil {
				return 0, false, nil
			}
			idle := time.Since(started) - time.Duration(lastInput.Load())
			code := paneExitCode(es.Code, spec.Target.RemoteCommand, idle)
			if code != es.Code {
				fmt.Fprint(os.Stderr, "\r\nSSH shell exited after inactivity. Use Restart to reconnect.\r\n")
			}
			return code, false, nil
		case MsgError:
			var e ErrorMsg
			_ = json.Unmarshal(pl, &e)
			return 1, false, errors.New(e.Message)
		}
	}
}

func runSFTPSession(conn net.Conn) (exitCode int, retryMaster bool, err error) {
	var writeMu sync.Mutex
	writeFrameSafe := func(mt byte, pl []byte) error {
		writeMu.Lock()
		defer writeMu.Unlock()
		return WriteFrame(conn, mt, pl)
	}
	writeJSONSafe := func(mt byte, v any) error {
		writeMu.Lock()
		defer writeMu.Unlock()
		return WriteJSONFrame(conn, mt, v)
	}

	if err := writeJSONSafe(MsgOpenSession, OpenSessionMsg{
		Subsystem: "sftp",
	}); err != nil {
		return 1, true, err
	}

	for {
		mt, pl, err := ReadFrame(conn)
		if err != nil {
			return 1, true, err
		}
		if mt == MsgReady {
			break
		}
		if mt == MsgError {
			var e ErrorMsg
			_ = json.Unmarshal(pl, &e)
			msg := strings.TrimSpace(e.Message)
			if msg == "" {
				msg = "failed to open sftp subsystem"
			}
			return 1, isDeadMasterError(msg), errors.New(msg)
		}
		return 1, false, fmt.Errorf("unexpected frame %d waiting for sftp ready", mt)
	}

	stopCh := make(chan struct{})
	defer close(stopCh)

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, os.Interrupt, syscall.SIGTERM)
	defer signal.Stop(sigCh)
	go func() {
		select {
		case <-stopCh:
			return
		case <-sigCh:
			_ = conn.Close()
		}
	}()

	go func() {
		buf := make([]byte, 32*1024)
		for {
			n, rErr := os.Stdin.Read(buf)
			if n > 0 {
				if wErr := writeFrameSafe(MsgStdinData, buf[:n]); wErr != nil {
					return
				}
			}
			if rErr != nil {
				if rErr == io.EOF {
					_ = writeFrameSafe(MsgCloseStdin, nil)
				}
				return
			}
			select {
			case <-stopCh:
				return
			default:
			}
		}
	}()

	for {
		mt, pl, err := ReadFrame(conn)
		if err != nil {
			return 255, false, nil
		}
		switch mt {
		case MsgStdoutData:
			if len(pl) > 0 {
				if wErr := writeAll(os.Stdout, pl); wErr != nil {
					_ = conn.Close()
					return 1, false, nil
				}
			}
		case MsgStderrData:
			if len(pl) > 0 {
				_ = writeAll(os.Stderr, pl)
			}
		case MsgExitStatus:
			var es ExitStatusMsg
			if err := json.Unmarshal(pl, &es); err != nil {
				return 0, false, nil
			}
			return es.Code, false, nil
		case MsgError:
			var e ErrorMsg
			_ = json.Unmarshal(pl, &e)
			return 1, false, errors.New(e.Message)
		}
	}
}

func triggerReadinessNotification() {
	readyToken := strings.TrimSpace(os.Getenv("TSM_MUX_READY"))
	if readyToken == "" {
		return
	}
	if strings.TrimSpace(os.Getenv("TSM_MUX_REMOTE_READY")) == "1" {
		askpassDir := strings.TrimSpace(os.Getenv("TSM_MUX_ASKPASS_DIR"))
		if askpassDir == "" {
			return
		}
		_ = os.MkdirAll(askpassDir, 0o700)
		readyFile := filepath.Join(askpassDir, "ready-"+readyToken)
		if f, err := os.OpenFile(readyFile, os.O_CREATE|os.O_WRONLY, 0o600); err == nil {
			_ = f.Close()
		}
		return
	}

	ternExe := strings.TrimSpace(os.Getenv("TERN_EXE"))
	if ternExe == "" {
		return
	}
	windowKey := os.Getenv("TSM_MUX_WINDOW")
	cmd := exec.Command(ternExe, "ctl", "plugins", "run", "plugin.ssh-manager."+readyToken)
	cmd.Env = withEnvOverrides(os.Environ(), map[string]string{
		"TERN_PANE":       "",
		"TERN_WINDOW_KEY": windowKey,
	})
	cmd.Stdin = nil
	cmd.Stdout = nil
	cmd.Stderr = nil
	if err := cmd.Start(); err == nil {
		go func() {
			_ = cmd.Wait()
		}()
	}
}

func withEnvOverrides(base []string, overrides map[string]string) []string {
	out := make([]string, 0, len(base)+len(overrides))
	seen := make(map[string]bool, len(overrides))
	for _, entry := range base {
		eq := strings.IndexByte(entry, '=')
		if eq <= 0 {
			continue
		}
		k := entry[:eq]
		if v, ok := overrides[k]; ok {
			out = append(out, k+"="+v)
			seen[k] = true
		} else {
			out = append(out, entry)
		}
	}
	for k, v := range overrides {
		if !seen[k] {
			out = append(out, k+"="+v)
		}
	}
	return out
}

func resolveControlEndpoint(specPath, pipeOverride string) (string, error) {
	if p := strings.TrimSpace(pipeOverride); p != "" {
		return p, nil
	}
	if p := strings.TrimSpace(os.Getenv("TSM_MUX_PIPE")); p != "" {
		return p, nil
	}
	spec, err := LoadSpec(specPath)
	if err != nil {
		return "", err
	}
	return ResolveEndpoint(spec, ""), nil
}

func runCheck(specPath, pipeOverride string) int {
	endpoint, err := resolveControlEndpoint(specPath, pipeOverride)
	if err != nil {
		fmt.Fprintf(os.Stderr, "tsm-mux check: %v\n", err)
		return 1
	}
	conn, err := dialEndpoint(endpoint, 1500*time.Millisecond)
	if err != nil {
		fmt.Println("No active ControlMaster")
		return 1
	}
	defer conn.Close()

	_ = conn.SetDeadline(time.Now().Add(3 * time.Second))
	if err := WriteFrame(conn, MsgCheck, nil); err != nil {
		fmt.Println("No active ControlMaster")
		return 1
	}
	mt, pl, err := ReadFrame(conn)
	if err != nil || mt != MsgCheckReply {
		fmt.Println("No active ControlMaster")
		return 1
	}
	var reply CheckReplyMsg
	if err := json.Unmarshal(pl, &reply); err != nil {
		fmt.Println("No active ControlMaster")
		return 1
	}
	fmt.Printf("ControlMaster active (pid=%d, sessions=%d)\n", reply.PID, reply.Sessions)
	return 0
}

func runExit(specPath, pipeOverride string) int {
	endpoint, err := resolveControlEndpoint(specPath, pipeOverride)
	if err != nil {
		fmt.Fprintf(os.Stderr, "tsm-mux exit: %v\n", err)
		return 1
	}
	conn, err := dialEndpoint(endpoint, 1500*time.Millisecond)
	if err != nil {
		fmt.Println("No active ControlMaster")
		return 1
	}
	_ = conn.SetDeadline(time.Now().Add(3 * time.Second))
	if err := WriteFrame(conn, MsgExit, nil); err != nil {
		_ = conn.Close()
		fmt.Println("No active ControlMaster")
		return 1
	}
	_, _, _ = ReadFrame(conn)
	_ = conn.Close()

	// Briefly wait for the daemon listener to tear down so an immediate check observes closure.
	deadline := time.Now().Add(1 * time.Second)
	for time.Now().Before(deadline) {
		c, dErr := dialEndpoint(endpoint, 50*time.Millisecond)
		if dErr != nil {
			break
		}
		_ = c.Close()
		time.Sleep(15 * time.Millisecond)
	}
	fmt.Println("ControlMaster closed")
	return 0
}
