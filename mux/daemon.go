package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/agent"
)

type daemonState int

const (
	stateUninit daemonState = iota
	stateConnecting
	stateReady
	stateClosed
)

type masterDaemon struct {
	spec           *Spec
	endpoint       string
	askpassPath    string
	askpassDir     string
	knownHostsPath string
	khMu           sync.Mutex

	ipc    *ipcServer
	ctx    context.Context
	cancel context.CancelFunc

	mu             sync.Mutex
	state          daemonState
	authDoneCh     chan struct{}
	authErr        error
	initWG         sync.WaitGroup
	clients        []*ssh.Client
	forwards       *forwardManager
	activeSessions int
	idleTimer      *time.Timer
	conns          map[net.Conn]struct{}

	deadCh   chan struct{}
	deadOnce sync.Once

	aliveMu   sync.Mutex
	lastAlive time.Time
	probeMu   sync.Mutex

	shutdownOnce sync.Once
	doneCh       chan struct{}
}

func runDaemon(specPath, pipeOverride string) int {
	spec, err := LoadSpec(specPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "tsm-mux daemon: %v\n", err)
		return 1
	}
	endpoint := ResolveEndpoint(spec, pipeOverride)
	srv, err := listenEndpoint(endpoint)
	if err != nil {
		// Another daemon may have won a concurrent cold-start race.
		fmt.Fprintf(os.Stderr, "tsm-mux daemon: listen %s: %v\n", endpoint, err)
		return 1
	}

	ctx, cancel := context.WithCancel(context.Background())
	d := &masterDaemon{
		spec:           spec,
		endpoint:       endpoint,
		askpassPath:    strings.TrimSpace(os.Getenv("TSM_MUX_ASKPASS")),
		askpassDir:     strings.TrimSpace(os.Getenv("TSM_MUX_ASKPASS_DIR")),
		knownHostsPath: resolveKnownHostsPath(),
		ipc:            srv,
		ctx:            ctx,
		cancel:         cancel,
		state:          stateUninit,
		conns:          make(map[net.Conn]struct{}),
		deadCh:         make(chan struct{}),
		doneCh:         make(chan struct{}),
	}

	d.serve()
	return 0
}

func (d *masterDaemon) serve() {
	defer d.shutdown()

	go func() {
		<-d.ctx.Done()
		_ = d.ipc.Close()
	}()

	for {
		conn, err := d.ipc.Accept()
		if err != nil {
			select {
			case <-d.ctx.Done():
				return
			default:
				return
			}
		}
		d.trackConn(conn, true)
		go func(c net.Conn) {
			defer func() {
				d.trackConn(c, false)
				_ = c.Close()
			}()
			d.handleConn(c)
		}(conn)
	}
}

func (d *masterDaemon) trackConn(c net.Conn, add bool) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if add {
		if d.state == stateClosed {
			_ = c.Close()
			return
		}
		d.conns[c] = struct{}{}
	} else {
		delete(d.conns, c)
	}
}

func (d *masterDaemon) markDead() {
	d.deadOnce.Do(func() {
		close(d.deadCh)
	})
}

func (d *masterDaemon) isDead() bool {
	select {
	case <-d.deadCh:
		return true
	default:
		return false
	}
}

func (d *masterDaemon) setLastAlive(t time.Time) {
	d.aliveMu.Lock()
	d.lastAlive = t
	d.aliveMu.Unlock()
}

func (d *masterDaemon) getLastAlive() time.Time {
	d.aliveMu.Lock()
	t := d.lastAlive
	d.aliveMu.Unlock()
	return t
}

func (d *masterDaemon) shutdown() {
	d.shutdownOnce.Do(func() {
		d.mu.Lock()
		d.state = stateClosed
		if d.idleTimer != nil {
			d.idleTimer.Stop()
			d.idleTimer = nil
		}
		fwds := d.forwards
		d.forwards = nil
		clients := d.clients
		d.clients = nil
		conns := make([]net.Conn, 0, len(d.conns))
		for c := range d.conns {
			conns = append(conns, c)
		}
		d.mu.Unlock()

		d.markDead()
		d.cancel()
		_ = d.ipc.Close()

		for _, c := range conns {
			_ = c.Close()
		}
		if fwds != nil {
			fwds.Close()
		}
		for i := len(clients) - 1; i >= 0; i-- {
			_ = clients[i].Close()
		}
		close(d.doneCh)
	})
}

func (d *masterDaemon) resetIdleTimerLocked() {
	if d.idleTimer != nil {
		d.idleTimer.Stop()
		d.idleTimer = nil
	}
	if d.activeSessions == 0 && d.state == stateReady {
		dur := time.Duration(d.spec.PersistSeconds) * time.Second
		d.idleTimer = time.AfterFunc(dur, func() {
			d.shutdown()
		})
	}
}

type connPrompter struct {
	conn net.Conn
	mu   sync.Mutex
}

func (p *connPrompter) Prompt(ctx context.Context, prompt string, echo bool) (string, error) {
	p.mu.Lock()
	defer p.mu.Unlock()

	if ctx.Err() != nil {
		return "", ctx.Err()
	}
	if err := WriteJSONFrame(p.conn, MsgAuthPrompt, AuthPromptMsg{
		Prompt: prompt,
		Echo:   echo,
	}); err != nil {
		return "", err
	}

	type readRes struct {
		msgType byte
		payload []byte
		err     error
	}
	ch := make(chan readRes, 1)
	go func() {
		mt, pl, err := ReadFrame(p.conn)
		ch <- readRes{msgType: mt, payload: pl, err: err}
	}()

	select {
	case <-ctx.Done():
		_ = p.conn.Close()
		return "", ctx.Err()
	case r := <-ch:
		if r.err != nil {
			return "", r.err
		}
		if r.msgType != MsgAuthReply {
			return "", fmt.Errorf("unexpected auth frame type %d", r.msgType)
		}
		var reply AuthReplyMsg
		if err := json.Unmarshal(r.payload, &reply); err != nil {
			return "", err
		}
		if reply.Cancel {
			return "", errors.New("authentication cancelled")
		}
		return reply.Answer, nil
	}
}

func (d *masterDaemon) ensureInitialized(conn net.Conn, allowPrompt bool) error {
	reportErr := func(err error) error {
		if err != nil && conn != nil {
			_ = WriteJSONFrame(conn, MsgError, ErrorMsg{Message: err.Error()})
		}
		return err
	}

	d.mu.Lock()
	switch d.state {
	case stateClosed:
		d.mu.Unlock()
		return reportErr(errors.New("daemon shutting down"))
	case stateReady:
		d.mu.Unlock()
		if d.isDead() {
			_ = d.ipc.Close()
			go d.shutdown()
			return reportErr(errors.New("master connection lost"))
		}
		if time.Since(d.getLastAlive()) >= 15*time.Second && !d.ensureAlive(2*time.Second) {
			_ = d.ipc.Close()
			go d.shutdown()
			return reportErr(errors.New("master connection lost"))
		}
		return nil
	case stateConnecting:
		ch := d.authDoneCh
		d.initWG.Add(1)
		d.mu.Unlock()
		defer d.initWG.Done()
		select {
		case <-ch:
			return reportErr(d.authErr)
		case <-d.ctx.Done():
			return reportErr(errors.New("daemon shutting down"))
		}
	case stateUninit:
		if !allowPrompt {
			d.mu.Unlock()
			return reportErr(errors.New("master not initialized"))
		}
		d.state = stateConnecting
		ch := make(chan struct{})
		d.authDoneCh = ch
		d.initWG.Add(1)
		d.mu.Unlock()
		defer d.initWG.Done()

		var prompter Prompter
		if conn != nil {
			prompter = &connPrompter{conn: conn}
		}
		go d.runDial(prompter, ch)

		select {
		case <-ch:
			return reportErr(d.authErr)
		case <-d.ctx.Done():
			return reportErr(errors.New("daemon shutting down"))
		}
	default:
		d.mu.Unlock()
		return reportErr(errors.New("invalid daemon state"))
	}
}

func (d *masterDaemon) runDial(prompter Prompter, doneCh chan struct{}) {
	dialCtx, dialCancel := context.WithCancel(d.ctx)
	defer dialCancel()

	clients, err := d.dialChain(dialCtx, prompter)
	if err != nil {
		d.mu.Lock()
		d.authErr = err
		d.mu.Unlock()
		close(doneCh)
		go func() {
			d.initWG.Wait()
			d.shutdown()
		}()
		return
	}

	targetClient := clients[len(clients)-1]
	d.setupAgentForwarding(targetClient)
	fwds, _ := startForwards(targetClient, d.spec.Target)

	d.mu.Lock()
	if d.state == stateClosed {
		d.authErr = errors.New("daemon shutting down")
		d.mu.Unlock()
		fwds.Close()
		for i := len(clients) - 1; i >= 0; i-- {
			_ = clients[i].Close()
		}
		close(doneCh)
		return
	}
	d.clients = clients
	d.forwards = fwds
	d.state = stateReady
	d.setLastAlive(time.Now())
	d.resetIdleTimerLocked()
	d.mu.Unlock()

	for _, c := range clients {
		go func(sc *ssh.Client) {
			_ = sc.Wait()
			d.markDead()
			d.shutdown()
		}(c)
	}
	go d.keepaliveLoop(targetClient)

	close(doneCh)
}

func (d *masterDaemon) dialChain(ctx context.Context, prompter Prompter) ([]*ssh.Client, error) {
	nodes := d.spec.Nodes()
	isSolo := len(d.spec.Hops) == 0
	opened := make([]*ssh.Client, 0, len(nodes))

	closeOpened := func() {
		for i := len(opened) - 1; i >= 0; i-- {
			_ = opened[i].Close()
		}
	}

	for i, node := range nodes {
		addr := net.JoinHostPort(node.Host, strconv.Itoa(node.Port))
		var openedClient *ssh.Client

		for attempt := 0; attempt < 2; attempt++ {
			authCB, cleanup := buildNodeAuthCallback(ctx, node, d.askpassPath, isSolo && i == len(nodes)-1, prompter)

			var rawConn net.Conn
			var err error
			if i == 0 {
				dialer := &net.Dialer{Timeout: 15 * time.Second, KeepAlive: 30 * time.Second}
				rawConn, err = dialer.DialContext(ctx, "tcp", addr)
			} else {
				prev := opened[len(opened)-1]
				rawConn, err = dialRemoteWithTimeout(prev, "tcp", addr, 15*time.Second)
			}
			if err != nil {
				cleanup()
				closeOpened()
				return nil, fmt.Errorf("connect %s (%s): %w", node.User, addr, err)
			}

			// Close rawConn immediately if ctx cancels during SSH handshake.
			hsDone := make(chan struct{})
			go func(c net.Conn) {
				select {
				case <-ctx.Done():
					_ = c.Close()
				case <-hsDone:
				}
			}(rawConn)

			cfg := &ssh.ClientConfig{
				User:            node.User,
				AuthCallback:    authCB,
				HostKeyCallback: makeHostKeyCallback(ctx, &d.khMu, d.knownHostsPath, node, d.askpassPath, d.askpassDir, prompter),
				Timeout:         15 * time.Second,
			}
			sshConn, chans, reqs, err := ssh.NewClientConn(rawConn, addr, cfg)
			close(hsDone)
			cleanup()
			if err == nil {
				openedClient = ssh.NewClient(sshConn, chans, reqs)
				break
			}
			_ = rawConn.Close()

			var changedErr *hostKeyChangedError
			if attempt == 0 && errors.As(err, &changedErr) {
				accepted, confirmErr := confirmChangedHostKey(ctx, d.askpassDir, prompter, changedErr)
				if confirmErr != nil {
					closeOpened()
					return nil, fmt.Errorf("ssh %s@%s: %w", node.User, addr, confirmErr)
				}
				if accepted {
					if rErr := replaceKnownHost(&d.khMu, d.knownHostsPath, changedErr); rErr != nil {
						closeOpened()
						return nil, fmt.Errorf("ssh %s@%s: update known_hosts: %w", node.User, addr, rErr)
					}
					continue
				}
			}

			closeOpened()
			return nil, fmt.Errorf("ssh %s@%s: %w", node.User, addr, err)
		}

		opened = append(opened, openedClient)
	}
	return opened, nil
}

func (d *masterDaemon) setupAgentForwarding(targetClient *ssh.Client) {
	if !d.spec.Target.Agent {
		return
	}
	chans := targetClient.HandleChannelOpen("auth-agent@openssh.com")
	if chans == nil {
		return
	}
	go func() {
		for newCh := range chans {
			agentConn, err := dialSSHAgent()
			if err != nil {
				_ = newCh.Reject(ssh.Prohibited, "ssh agent unavailable")
				continue
			}
			ch, reqs, err := newCh.Accept()
			if err != nil {
				_ = agentConn.Close()
				continue
			}
			go ssh.DiscardRequests(reqs)
			go func(sc ssh.Channel, ac net.Conn) {
				_ = agent.ServeAgent(agent.NewClient(ac), sc)
				_ = sc.Close()
				_ = ac.Close()
			}(ch, agentConn)
		}
	}()
}

func (d *masterDaemon) targetClient() *ssh.Client {
	d.mu.Lock()
	defer d.mu.Unlock()
	if len(d.clients) == 0 {
		return nil
	}
	return d.clients[len(d.clients)-1]
}

func (d *masterDaemon) ensureAlive(timeout time.Duration) bool {
	if d.isDead() {
		return false
	}
	d.probeMu.Lock()
	defer d.probeMu.Unlock()

	if d.isDead() {
		return false
	}
	if time.Since(d.getLastAlive()) < 100*time.Millisecond {
		return true
	}
	client := d.targetClient()
	if client == nil {
		return false
	}
	if d.sendKeepalive(client, timeout) {
		d.setLastAlive(time.Now())
		return true
	}
	d.markDead()
	return false
}

func (d *masterDaemon) sendKeepalive(client *ssh.Client, timeout time.Duration) bool {
	resCh := make(chan error, 1)
	go func() {
		_, _, err := client.SendRequest("keepalive@openssh.com", true, nil)
		resCh <- err
	}()
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case err := <-resCh:
		return err == nil
	case <-d.deadCh:
		return false
	case <-d.ctx.Done():
		return false
	case <-timer.C:
		return false
	}
}

func (d *masterDaemon) allClients() []*ssh.Client {
	d.mu.Lock()
	defer d.mu.Unlock()
	if len(d.clients) == 0 {
		return nil
	}
	out := make([]*ssh.Client, len(d.clients))
	copy(out, d.clients)
	return out
}

func (d *masterDaemon) keepaliveLoop(client *ssh.Client) {
	intervalSec := d.spec.Target.Keepalive
	if intervalSec <= 0 {
		intervalSec = 30
	}
	interval := time.Duration(intervalSec) * time.Second
	probeTimeout := 10 * time.Second
	if interval < probeTimeout {
		probeTimeout = interval
	}

	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	misses := 0
	for {
		select {
		case <-d.deadCh:
			return
		case <-d.ctx.Done():
			return
		case <-ticker.C:
			clients := d.allClients()
			if len(clients) == 0 && client != nil {
				clients = []*ssh.Client{client}
			}
			ok := len(clients) > 0
			for _, c := range clients {
				if !d.sendKeepalive(c, probeTimeout) {
					ok = false
					break
				}
			}
			if ok {
				misses = 0
				d.setLastAlive(time.Now())
			} else {
				misses++
				if misses >= 3 || d.isDead() {
					d.markDead()
					d.shutdown()
					return
				}
			}
		}
	}
}

func (d *masterDaemon) handleConn(conn net.Conn) {
	for {
		msgType, payload, err := ReadFrame(conn)
		if err != nil {
			return
		}
		switch msgType {
		case MsgCheck:
			d.mu.Lock()
			st := d.state
			sessions := d.activeSessions
			d.mu.Unlock()
			if st == stateReady && !d.ensureAlive(2*time.Second) {
				_ = d.ipc.Close()
				go d.shutdown()
				_ = WriteJSONFrame(conn, MsgError, ErrorMsg{Message: "master connection lost"})
				return
			}
			if st == stateClosed || d.isDead() {
				_ = WriteJSONFrame(conn, MsgError, ErrorMsg{Message: "master connection lost"})
				return
			}
			_ = WriteJSONFrame(conn, MsgCheckReply, CheckReplyMsg{
				PID:      os.Getpid(),
				Sessions: sessions,
			})
			return

		case MsgExit:
			_ = WriteFrame(conn, MsgReady, nil)
			go d.shutdown()
			return

		case MsgInitAuth:
			if err := d.ensureInitialized(conn, true); err != nil {
				return
			}
			if err := WriteFrame(conn, MsgReady, nil); err != nil {
				return
			}

		case MsgOpenSession:
			var req OpenSessionMsg
			if len(payload) > 0 {
				if err := json.Unmarshal(payload, &req); err != nil {
					_ = WriteJSONFrame(conn, MsgError, ErrorMsg{Message: fmt.Sprintf("invalid OpenSession: %v", err)})
					return
				}
			}
			if err := d.ensureInitialized(conn, true); err != nil {
				return
			}
			d.runSession(conn, req)
			return

		default:
			_ = WriteJSONFrame(conn, MsgError, ErrorMsg{Message: fmt.Sprintf("unexpected frame type %d", msgType)})
			return
		}
	}
}

func openSessionWithTimeout(client *ssh.Client, deadCh, doneCh <-chan struct{}, timeout time.Duration) (*ssh.Session, bool, error) {
	type sessionRes struct {
		sess *ssh.Session
		err  error
	}
	ch := make(chan sessionRes)
	abort := make(chan struct{})
	go func() {
		s, err := client.NewSession()
		select {
		case ch <- sessionRes{sess: s, err: err}:
		case <-abort:
			if s != nil {
				_ = s.Close()
			}
		}
	}()
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case res := <-ch:
		return res.sess, false, res.err
	case <-deadCh:
		close(abort)
		return nil, true, errors.New("master connection lost")
	case <-doneCh:
		close(abort)
		return nil, true, errors.New("daemon shutting down")
	case <-timer.C:
		close(abort)
		return nil, true, errors.New("open ssh session timed out")
	}
}

func (d *masterDaemon) runSession(conn net.Conn, req OpenSessionMsg) {
	client := d.targetClient()
	if client == nil || d.isDead() {
		_ = WriteJSONFrame(conn, MsgError, ErrorMsg{Message: "master connection lost"})
		return
	}

	session, timedOutOrDead, err := openSessionWithTimeout(client, d.deadCh, d.ctx.Done(), 5*time.Second)
	if timedOutOrDead {
		d.markDead()
		_ = d.ipc.Close()
		go d.shutdown()
		_ = WriteJSONFrame(conn, MsgError, ErrorMsg{Message: "master connection lost"})
		return
	}
	if err != nil {
		// If channel open failed because underlying transport died, shut down stale master.
		if !d.ensureAlive(2 * time.Second) {
			_ = d.ipc.Close()
			go d.shutdown()
			_ = WriteJSONFrame(conn, MsgError, ErrorMsg{Message: "master connection lost"})
			return
		}
		_ = WriteJSONFrame(conn, MsgError, ErrorMsg{Message: fmt.Sprintf("open ssh session: %v", err)})
		return
	}
	defer session.Close()
	d.setLastAlive(time.Now())

	d.mu.Lock()
	if d.state != stateReady {
		d.mu.Unlock()
		_ = WriteJSONFrame(conn, MsgError, ErrorMsg{Message: "master connection closed"})
		return
	}
	d.activeSessions++
	if d.idleTimer != nil {
		d.idleTimer.Stop()
		d.idleTimer = nil
	}
	d.mu.Unlock()

	defer func() {
		d.mu.Lock()
		d.activeSessions--
		d.resetIdleTimerLocked()
		d.mu.Unlock()
	}()

	subsys := strings.TrimSpace(req.Subsystem)
	if subsys == "" {
		for _, kv := range req.Env {
			if eq := strings.IndexByte(kv, '='); eq > 0 {
				_ = session.Setenv(kv[:eq], kv[eq+1:])
			}
		}

		if d.spec.Target.Agent {
			_ = agent.RequestAgentForwarding(session)
		}

		cols := req.Cols
		rows := req.Rows
		if cols > 0 && rows > 0 {
			termType := strings.TrimSpace(req.Term)
			if termType == "" {
				termType = "xterm-256color"
			}
			modes := ssh.TerminalModes{
				ssh.ECHO:          1,
				ssh.TTY_OP_ISPEED: 38400,
				ssh.TTY_OP_OSPEED: 38400,
			}
			if err := session.RequestPty(termType, rows, cols, modes); err != nil {
				_ = WriteJSONFrame(conn, MsgError, ErrorMsg{Message: fmt.Sprintf("request pty: %v", err)})
				return
			}
		}
	}

	stdinPipe, err := session.StdinPipe()
	if err != nil {
		_ = WriteJSONFrame(conn, MsgError, ErrorMsg{Message: fmt.Sprintf("stdin pipe: %v", err)})
		return
	}
	stdoutPipe, err := session.StdoutPipe()
	if err != nil {
		_ = WriteJSONFrame(conn, MsgError, ErrorMsg{Message: fmt.Sprintf("stdout pipe: %v", err)})
		return
	}
	stderrPipe, err := session.StderrPipe()
	if err != nil {
		_ = WriteJSONFrame(conn, MsgError, ErrorMsg{Message: fmt.Sprintf("stderr pipe: %v", err)})
		return
	}

	if subsys != "" {
		err = session.RequestSubsystem(subsys)
		if err != nil {
			_ = WriteJSONFrame(conn, MsgError, ErrorMsg{Message: fmt.Sprintf("subsystem request failed (%s): %v", subsys, err)})
			return
		}
	} else if strings.TrimSpace(req.RemoteCommand) != "" {
		err = session.Start(req.RemoteCommand)
		if err != nil {
			_ = WriteJSONFrame(conn, MsgError, ErrorMsg{Message: fmt.Sprintf("start remote session: %v", err)})
			return
		}
	} else {
		err = session.Shell()
		if err != nil {
			_ = WriteJSONFrame(conn, MsgError, ErrorMsg{Message: fmt.Sprintf("start remote session: %v", err)})
			return
		}
	}

	var writeMu sync.Mutex
	writeFrameSafe := func(msgType byte, payload []byte) error {
		writeMu.Lock()
		defer writeMu.Unlock()
		return WriteFrame(conn, msgType, payload)
	}
	writeJSONSafe := func(msgType byte, v any) error {
		writeMu.Lock()
		defer writeMu.Unlock()
		return WriteJSONFrame(conn, msgType, v)
	}

	if err := writeFrameSafe(MsgReady, nil); err != nil {
		return
	}

	var ioWG sync.WaitGroup
	ioWG.Add(2)
	pumpOut := func(r io.Reader, msgType byte) {
		defer ioWG.Done()
		buf := make([]byte, 32*1024)
		for {
			n, rErr := r.Read(buf)
			if n > 0 {
				if msgType == MsgStdoutData && time.Since(d.getLastAlive()) > time.Second {
					d.setLastAlive(time.Now())
				}
				if wErr := writeFrameSafe(msgType, buf[:n]); wErr != nil {
					return
				}
			}
			if rErr != nil {
				return
			}
		}
	}
	go pumpOut(stdoutPipe, MsgStdoutData)
	go pumpOut(stderrPipe, MsgStderrData)

	sessionDone := make(chan struct{})
	kaStop := make(chan struct{})
	defer close(kaStop)
	go func() {
		sec := d.spec.Target.Keepalive
		if sec <= 0 {
			sec = 30
		}
		kaTicker := time.NewTicker(time.Duration(sec) * time.Second)
		defer kaTicker.Stop()
		for {
			select {
			case <-kaStop:
				return
			case <-sessionDone:
				return
			case <-d.deadCh:
				return
			case <-d.ctx.Done():
				return
			case <-kaTicker.C:
				_, _ = session.SendRequest("keepalive@openssh.com", true, nil)
			}
		}
	}()
	go func() {
		defer close(sessionDone)
		for {
			mt, pl, rErr := ReadFrame(conn)
			if rErr != nil {
				if subsys == "" {
					_ = session.Signal(ssh.SIGHUP)
				}
				_ = stdinPipe.Close()
				_ = session.Close()
				return
			}
			switch mt {
			case MsgStdinData:
				if len(pl) > 0 {
					_, _ = stdinPipe.Write(pl)
				}
			case MsgCloseStdin:
				_ = stdinPipe.Close()
			case MsgResize:
				if subsys == "" {
					var rz ResizeMsg
					if json.Unmarshal(pl, &rz) == nil && rz.Cols > 0 && rz.Rows > 0 {
						_ = session.WindowChange(rz.Rows, rz.Cols)
					}
				}
			case MsgSignal:
				if subsys == "" {
					var sg SignalMsg
					if json.Unmarshal(pl, &sg) == nil && sg.Name != "" {
						_ = session.Signal(ssh.Signal(sg.Name))
					}
				}
			}
		}
	}()

	ioWG.Wait()
	var waitErr error
	if subsys == "" {
		waitErr = session.Wait()
	}

	code := 0
	if waitErr != nil {
		var exitErr *ssh.ExitError
		if errors.As(waitErr, &exitErr) {
			code = exitErr.ExitStatus()
		} else {
			code = 255
		}
	}
	_ = writeJSONSafe(MsgExitStatus, ExitStatusMsg{Code: code})
	_ = stdinPipe.Close()
	_ = session.Close()
	_ = conn.Close()
	<-sessionDone
}
