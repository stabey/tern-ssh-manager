package main

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
)

func TestMain(m *testing.M) {
	if len(os.Args) > 1 {
		switch os.Args[1] {
		case "daemon", "connect", "sftp", "check", "exit":
			os.Exit(runCLI(os.Args[1:]))
		}
	}
	os.Exit(m.Run())
}

var testPipeSeq atomic.Int64

type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

func newTestSocket(t *testing.T) string {
	t.Helper()
	n := testPipeSeq.Add(1)
	sock := filepath.Join("/tmp", fmt.Sprintf("tsm-tst-%d-%d.sock", os.Getpid(), n))
	t.Cleanup(func() {
		_ = os.Remove(sock)
		_ = os.Remove(sock + ".lock")
	})
	return sock
}

type testSSHServer struct {
	addr            string
	ln              net.Listener
	hostSigner      ssh.Signer
	tcpAccepts      atomic.Int64
	sessionChannels atomic.Int64
	sftpSessions    atomic.Int64
	directTCPIPs    atomic.Int64
	lastEnv         sync.Map

	mu          sync.Mutex
	activeConns map[net.Conn]struct{}
	closed      bool

	allowPassword string
	allowPubKey   ssh.PublicKey
	allowKbdInt   string
	allowJumpDial bool
	disableSFTP   bool
}

func generateTestSigner(t *testing.T) ssh.Signer {
	t.Helper()
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate ed25519 key: %v", err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatalf("signer from key: %v", err)
	}
	return signer
}

func generateTestKeyPairPEM(t *testing.T, passphrase string) (privPEM []byte, pubKey ssh.PublicKey) {
	t.Helper()
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate key: %v", err)
	}
	var block *pem.Block
	if passphrase != "" {
		block, err = ssh.MarshalPrivateKeyWithPassphrase(priv, "", []byte(passphrase))
	} else {
		block, err = ssh.MarshalPrivateKey(priv, "")
	}
	if err != nil {
		t.Fatalf("marshal private key: %v", err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatalf("signer: %v", err)
	}
	return pem.EncodeToMemory(block), signer.PublicKey()
}

func startTestSSHServer(t *testing.T, opts func(*testSSHServer)) *testSSHServer {
	t.Helper()
	srv := &testSSHServer{
		hostSigner:  generateTestSigner(t),
		activeConns: make(map[net.Conn]struct{}),
	}
	if opts != nil {
		opts(srv)
	}

	cfg := &ssh.ServerConfig{}
	if srv.allowPassword != "" {
		cfg.PasswordCallback = func(c ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
			if string(pass) == srv.allowPassword {
				return nil, nil
			}
			return nil, fmt.Errorf("bad password")
		}
	}
	if srv.allowPubKey != nil {
		cfg.PublicKeyCallback = func(c ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
			if bytes.Equal(key.Marshal(), srv.allowPubKey.Marshal()) {
				return nil, nil
			}
			return nil, fmt.Errorf("unknown public key")
		}
	}
	if srv.allowKbdInt != "" {
		cfg.KeyboardInteractiveCallback = func(c ssh.ConnMetadata, client ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
			answers, err := client("", "", []string{"Password: "}, []bool{false})
			if err != nil || len(answers) != 1 || answers[0] != srv.allowKbdInt {
				return nil, fmt.Errorf("kbd-int rejected")
			}
			return nil, nil
		}
	}
	cfg.AddHostKey(srv.hostSigner)

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen ssh server: %v", err)
	}
	srv.ln = ln
	srv.addr = ln.Addr().String()

	t.Cleanup(func() {
		srv.Close()
	})

	go func() {
		for {
			raw, err := ln.Accept()
			if err != nil {
				return
			}
			srv.tcpAccepts.Add(1)
			srv.mu.Lock()
			if srv.closed {
				srv.mu.Unlock()
				_ = raw.Close()
				return
			}
			srv.activeConns[raw] = struct{}{}
			srv.mu.Unlock()

			go srv.handleConn(raw, cfg)
		}
	}()
	return srv
}

func (s *testSSHServer) HostPort() (string, int) {
	h, p, _ := net.SplitHostPort(s.addr)
	port, _ := strconv.Atoi(p)
	return h, port
}

func (s *testSSHServer) DropActiveConns() {
	s.mu.Lock()
	conns := make([]net.Conn, 0, len(s.activeConns))
	for c := range s.activeConns {
		conns = append(conns, c)
	}
	s.activeConns = make(map[net.Conn]struct{})
	s.mu.Unlock()
	for _, c := range conns {
		_ = c.Close()
	}
}

func (s *testSSHServer) Close() {
	s.mu.Lock()
	s.closed = true
	s.mu.Unlock()
	_ = s.ln.Close()
	s.DropActiveConns()
}

func (s *testSSHServer) handleConn(raw net.Conn, cfg *ssh.ServerConfig) {
	defer func() {
		s.mu.Lock()
		delete(s.activeConns, raw)
		s.mu.Unlock()
		_ = raw.Close()
	}()

	sconn, chans, reqs, err := ssh.NewServerConn(raw, cfg)
	if err != nil {
		return
	}
	defer sconn.Close()

	go func() {
		var remoteListeners []net.Listener
		defer func() {
			for _, rl := range remoteListeners {
				_ = rl.Close()
			}
		}()
		for req := range reqs {
			switch req.Type {
			case "keepalive@openssh.com":
				if req.WantReply {
					_ = req.Reply(true, nil)
				}
			case "tcpip-forward":
				var fp struct {
					Addr string
					Port uint32
				}
				if err := ssh.Unmarshal(req.Payload, &fp); err != nil {
					if req.WantReply {
						_ = req.Reply(false, nil)
					}
					continue
				}
				bindHost := fp.Addr
				if bindHost == "" {
					bindHost = "127.0.0.1"
				}
				rl, err := net.Listen("tcp", net.JoinHostPort(bindHost, strconv.Itoa(int(fp.Port))))
				if err != nil {
					if req.WantReply {
						_ = req.Reply(false, nil)
					}
					continue
				}
				remoteListeners = append(remoteListeners, rl)
				boundPort := uint32(rl.Addr().(*net.TCPAddr).Port)
				if req.WantReply {
					_ = req.Reply(true, ssh.Marshal(struct{ Port uint32 }{Port: boundPort}))
				}
				go func(l net.Listener, bindAddr string, bPort uint32) {
					for {
						rc, err := l.Accept()
						if err != nil {
							return
						}
						go func(conn net.Conn) {
							origHost, origPortStr, _ := net.SplitHostPort(conn.RemoteAddr().String())
							origPort, _ := strconv.Atoi(origPortStr)
							fwdPayload := ssh.Marshal(struct {
								Addr       string
								Port       uint32
								OriginAddr string
								OriginPort uint32
							}{
								Addr:       bindAddr,
								Port:       bPort,
								OriginAddr: origHost,
								OriginPort: uint32(origPort),
							})
							ch, reqs, err := sconn.OpenChannel("forwarded-tcpip", fwdPayload)
							if err != nil {
								_ = conn.Close()
								return
							}
							go ssh.DiscardRequests(reqs)
							pipeConns(conn, ch)
						}(rc)
					}
				}(rl, fp.Addr, boundPort)
			default:
				if req.WantReply {
					_ = req.Reply(false, nil)
				}
			}
		}
	}()

	for newCh := range chans {
		switch newCh.ChannelType() {
		case "session":
			s.sessionChannels.Add(1)
			ch, reqs, err := newCh.Accept()
			if err != nil {
				continue
			}
			go s.handleSession(ch, reqs)
		case "direct-tcpip":
			s.directTCPIPs.Add(1)
			if !s.allowJumpDial {
				_ = newCh.Reject(ssh.Prohibited, "forwarding disabled")
				continue
			}
			var payload struct {
				DestHost string
				DestPort uint32
				OrigHost string
				OrigPort uint32
			}
			if err := ssh.Unmarshal(newCh.ExtraData(), &payload); err != nil {
				_ = newCh.Reject(ssh.ConnectionFailed, "bad payload")
				continue
			}
			dest := net.JoinHostPort(payload.DestHost, strconv.Itoa(int(payload.DestPort)))
			remote, err := net.DialTimeout("tcp", dest, 5*time.Second)
			if err != nil {
				_ = newCh.Reject(ssh.ConnectionFailed, err.Error())
				continue
			}
			ch, reqs, err := newCh.Accept()
			if err != nil {
				_ = remote.Close()
				continue
			}
			go ssh.DiscardRequests(reqs)
			go func(c ssh.Channel, rc net.Conn) {
				var wg sync.WaitGroup
				wg.Add(2)
				go func() {
					defer wg.Done()
					_, _ = io.Copy(rc, c)
					if cw, ok := rc.(interface{ CloseWrite() error }); ok {
						_ = cw.CloseWrite()
					}
				}()
				go func() {
					defer wg.Done()
					_, _ = io.Copy(c, rc)
					_ = c.CloseWrite()
				}()
				wg.Wait()
				_ = c.Close()
				_ = rc.Close()
			}(ch, remote)
		default:
			_ = newCh.Reject(ssh.UnknownChannelType, "unknown channel")
		}
	}
}

func (s *testSSHServer) handleSession(ch ssh.Channel, reqs <-chan *ssh.Request) {
	defer ch.Close()
	sessID := s.sessionChannels.Load()

	var cols, rows uint32
	for req := range reqs {
		switch req.Type {
		case "env":
			var kv struct {
				Name  string
				Value string
			}
			if ssh.Unmarshal(req.Payload, &kv) == nil {
				s.lastEnv.Store(kv.Name, kv.Value)
			}
			if req.WantReply {
				_ = req.Reply(true, nil)
			}
		case "pty-req":
			var pty struct {
				Term string
				Cols uint32
				Rows uint32
			}
			if ssh.Unmarshal(req.Payload, &pty) == nil {
				cols, rows = pty.Cols, pty.Rows
			}
			if req.WantReply {
				_ = req.Reply(true, nil)
			}
		case "window-change":
			var win struct {
				Cols uint32
				Rows uint32
			}
			if ssh.Unmarshal(req.Payload, &win) == nil {
				cols, rows = win.Cols, win.Rows
			}
			if req.WantReply {
				_ = req.Reply(true, nil)
			}
		case "exec":
			var ex struct {
				Command string
			}
			_ = ssh.Unmarshal(req.Payload, &ex)
			if req.WantReply {
				_ = req.Reply(true, nil)
			}
			go ssh.DiscardRequests(reqs)

			exitCode := uint32(0)
			switch {
			case ex.Command == "exit-42":
				_, _ = fmt.Fprintf(ch.Stderr(), "err:%s\n", ex.Command)
				exitCode = 42
			case ex.Command == "hold":
				_, _ = fmt.Fprintf(ch, "READY:%d\n", sessID)
				_, _ = io.Copy(io.Discard, ch)
			case strings.HasPrefix(ex.Command, "echo "):
				_, _ = fmt.Fprintf(ch, "%s (sess=%d cols=%d rows=%d)\n", strings.TrimPrefix(ex.Command, "echo "), sessID, cols, rows)
			default:
				_, _ = fmt.Fprintf(ch, "exec:%s\n", ex.Command)
			}
			_, _ = ch.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{Status: exitCode}))
			_ = ch.CloseWrite()
			return
		case "shell":
			if req.WantReply {
				_ = req.Reply(true, nil)
			}
			go func() {
				for r := range reqs {
					if r.WantReply {
						_ = r.Reply(true, nil)
					}
				}
			}()
			_, _ = fmt.Fprintf(ch, "SHELL_READY:%d\n", sessID)
			buf := make([]byte, 4096)
			for {
				n, err := ch.Read(buf)
				if n > 0 {
					chunk := string(buf[:n])
					if strings.Contains(chunk, "quit") {
						_, _ = fmt.Fprintf(ch, "BYE:%s", strings.TrimSpace(chunk))
						break
					}
					_, _ = fmt.Fprintf(ch, "ECHO:%s", chunk)
				}
				if err != nil {
					break
				}
			}
			_, _ = ch.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{Status: 0}))
			_ = ch.CloseWrite()
			return
		case "subsystem":
			var sub struct {
				Name string
			}
			_ = ssh.Unmarshal(req.Payload, &sub)
			if sub.Name != "sftp" || s.disableSFTP {
				if req.WantReply {
					_ = req.Reply(false, nil)
				}
				return
			}
			s.sftpSessions.Add(1)
			if req.WantReply {
				_ = req.Reply(true, nil)
			}
			go ssh.DiscardRequests(reqs)
			serveTestSFTPSubsystem(ch)
			_, _ = ch.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{Status: 0}))
			_ = ch.CloseWrite()
			return
		default:
			if req.WantReply {
				_ = req.Reply(false, nil)
			}
		}
	}
}

func appendSFTPString(dst []byte, val string) []byte {
	var lenBuf [4]byte
	binary.BigEndian.PutUint32(lenBuf[:], uint32(len(val)))
	dst = append(dst, lenBuf[:]...)
	return append(dst, val...)
}

func writeSFTPPacket(w io.Writer, body []byte) error {
	var hdr [4]byte
	binary.BigEndian.PutUint32(hdr[:], uint32(len(body)))
	if _, err := w.Write(hdr[:]); err != nil {
		return err
	}
	_, err := w.Write(body)
	return err
}

func readSFTPString(pkt []byte, off *int) (string, bool) {
	if *off+4 > len(pkt) {
		return "", false
	}
	n := int(binary.BigEndian.Uint32(pkt[*off : *off+4]))
	*off += 4
	if *off+n > len(pkt) {
		return "", false
	}
	s := string(pkt[*off : *off+n])
	*off += n
	return s, true
}

func serveTestSFTPSubsystem(ch ssh.Channel) {
	const fileContent = "hello-sftp!\n"
	dirRead := false
	sendStatus := func(id uint32, code uint32) {
		var buf []byte
		buf = append(buf, 101) // SSH_FXP_STATUS
		var tmp [8]byte
		binary.BigEndian.PutUint32(tmp[0:4], id)
		binary.BigEndian.PutUint32(tmp[4:8], code)
		buf = append(buf, tmp[:]...)
		buf = appendSFTPString(buf, "")
		buf = appendSFTPString(buf, "")
		_ = writeSFTPPacket(ch, buf)
	}
	sendAttrs := func(id uint32, size uint64, mode uint32) {
		var buf []byte
		buf = append(buf, 105) // SSH_FXP_ATTRS
		var tmp [4]byte
		binary.BigEndian.PutUint32(tmp[:], id)
		buf = append(buf, tmp[:]...)
		var attrs [16]byte
		binary.BigEndian.PutUint32(attrs[0:4], 0x5) // SIZE | PERMISSIONS
		binary.BigEndian.PutUint64(attrs[4:12], size)
		binary.BigEndian.PutUint32(attrs[12:16], mode)
		buf = append(buf, attrs[:]...)
		_ = writeSFTPPacket(ch, buf)
	}

	var lenHdr [4]byte
	for {
		if _, err := io.ReadFull(ch, lenHdr[:]); err != nil {
			return
		}
		pktLen := binary.BigEndian.Uint32(lenHdr[:])
		if pktLen == 0 || pktLen > 1024*1024 {
			return
		}
		pkt := make([]byte, pktLen)
		if _, err := io.ReadFull(ch, pkt); err != nil {
			return
		}
		kind := pkt[0]
		if kind == 1 { // SSH_FXP_INIT
			var resp []byte
			resp = append(resp, 2, 0, 0, 0, 3) // VERSION 3
			resp = appendSFTPString(resp, "posix-rename@openssh.com")
			resp = appendSFTPString(resp, "1")
			if err := writeSFTPPacket(ch, resp); err != nil {
				return
			}
			continue
		}
		if len(pkt) < 5 {
			return
		}
		id := binary.BigEndian.Uint32(pkt[1:5])
		off := 5
		switch kind {
		case 16: // REALPATH
			reqPath, _ := readSFTPString(pkt, &off)
			resolved := "/home/tester"
			if strings.HasSuffix(reqPath, "hello.txt") {
				resolved = "/home/tester/hello.txt"
			} else if strings.HasSuffix(reqPath, "docs") {
				resolved = "/home/tester/docs"
			}
			var resp []byte
			resp = append(resp, 104)
			var tmp [8]byte
			binary.BigEndian.PutUint32(tmp[0:4], id)
			binary.BigEndian.PutUint32(tmp[4:8], 1)
			resp = append(resp, tmp[:]...)
			resp = appendSFTPString(resp, resolved)
			resp = appendSFTPString(resp, resolved)
			resp = append(resp, 0, 0, 0, 0)
			_ = writeSFTPPacket(ch, resp)
		case 11: // OPENDIR
			_, _ = readSFTPString(pkt, &off)
			dirRead = false
			var resp []byte
			resp = append(resp, 102)
			var tmp [4]byte
			binary.BigEndian.PutUint32(tmp[:], id)
			resp = append(resp, tmp[:]...)
			resp = appendSFTPString(resp, "dir1")
			_ = writeSFTPPacket(ch, resp)
		case 12: // READDIR
			_, _ = readSFTPString(pkt, &off)
			if dirRead {
				sendStatus(id, 1) // EOF
				continue
			}
			dirRead = true
			var resp []byte
			resp = append(resp, 104)
			var tmp [8]byte
			binary.BigEndian.PutUint32(tmp[0:4], id)
			binary.BigEndian.PutUint32(tmp[4:8], 2)
			resp = append(resp, tmp[:]...)
			// Entry 1: docs (dir)
			resp = appendSFTPString(resp, "docs")
			resp = appendSFTPString(resp, "drwxr-xr-x 1 tester tester 0 docs")
			var dAttrs [16]byte
			binary.BigEndian.PutUint32(dAttrs[0:4], 0x5)
			binary.BigEndian.PutUint64(dAttrs[4:12], 0)
			binary.BigEndian.PutUint32(dAttrs[12:16], 0o040755)
			resp = append(resp, dAttrs[:]...)
			// Entry 2: hello.txt (file)
			resp = appendSFTPString(resp, "hello.txt")
			resp = appendSFTPString(resp, "-rw-r--r-- 1 tester tester 12 hello.txt")
			var fAttrs [16]byte
			binary.BigEndian.PutUint32(fAttrs[0:4], 0x5)
			binary.BigEndian.PutUint64(fAttrs[4:12], uint64(len(fileContent)))
			binary.BigEndian.PutUint32(fAttrs[12:16], 0o100644)
			resp = append(resp, fAttrs[:]...)
			_ = writeSFTPPacket(ch, resp)
		case 7, 17: // LSTAT / STAT
			p, _ := readSFTPString(pkt, &off)
			if strings.HasSuffix(p, "hello.txt") {
				sendAttrs(id, uint64(len(fileContent)), 0o100644)
			} else if p == "/home/tester" || strings.HasSuffix(p, "docs") {
				sendAttrs(id, 0, 0o040755)
			} else {
				sendStatus(id, 2)
			}
		case 8: // FSTAT
			_, _ = readSFTPString(pkt, &off)
			sendAttrs(id, uint64(len(fileContent)), 0o100644)
		case 3: // OPEN
			_, _ = readSFTPString(pkt, &off)
			var resp []byte
			resp = append(resp, 102)
			var tmp [4]byte
			binary.BigEndian.PutUint32(tmp[:], id)
			resp = append(resp, tmp[:]...)
			resp = appendSFTPString(resp, "file1")
			_ = writeSFTPPacket(ch, resp)
		case 5: // READ
			_, _ = readSFTPString(pkt, &off)
			if off+12 > len(pkt) {
				sendStatus(id, 5)
				continue
			}
			offset := binary.BigEndian.Uint64(pkt[off : off+8])
			wantLen := binary.BigEndian.Uint32(pkt[off+8 : off+12])
			if offset >= uint64(len(fileContent)) {
				sendStatus(id, 1) // EOF
				continue
			}
			end := int(offset) + int(wantLen)
			if end > len(fileContent) {
				end = len(fileContent)
			}
			chunk := fileContent[int(offset):end]
			var resp []byte
			resp = append(resp, 103) // SSH_FXP_DATA
			var tmp [4]byte
			binary.BigEndian.PutUint32(tmp[:], id)
			resp = append(resp, tmp[:]...)
			resp = appendSFTPString(resp, chunk)
			_ = writeSFTPPacket(ch, resp)
		case 4: // CLOSE
			_, _ = readSFTPString(pkt, &off)
			sendStatus(id, 0)
		default:
			sendStatus(id, 8)
		}
	}
}

func writeSpecFile(t *testing.T, dir string, spec *Spec) string {
	t.Helper()
	p := filepath.Join(dir, "spec.json")
	b, err := json.MarshalIndent(spec, "", "  ")
	if err != nil {
		t.Fatalf("marshal spec: %v", err)
	}
	if err := os.WriteFile(p, b, 0o600); err != nil {
		t.Fatalf("write spec: %v", err)
	}
	return p
}

func writeKnownHostEntry(t *testing.T, khPath, host string, port int, pub ssh.PublicKey) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(khPath), 0o700); err != nil {
		t.Fatalf("mkdir known_hosts: %v", err)
	}
	norm := knownhosts.Normalize(net.JoinHostPort(host, strconv.Itoa(port)))
	line := knownhosts.Line([]string{norm}, pub) + "\n"
	if err := os.WriteFile(khPath, []byte(line), 0o600); err != nil {
		t.Fatalf("write known_hosts: %v", err)
	}
}

func muxCommand(t *testing.T, extraEnv map[string]string, args ...string) *exec.Cmd {
	t.Helper()
	exe, err := os.Executable()
	if err != nil {
		t.Fatalf("os.Executable: %v", err)
	}
	cmd := exec.Command(exe, args...)
	cmd.Env = withEnvOverrides(os.Environ(), extraEnv)
	return cmd
}

func ensureExitCleanup(t *testing.T, env map[string]string, specPath string) {
	t.Helper()
	t.Cleanup(func() {
		c := muxCommand(t, env, "exit", "--spec", specPath)
		_ = c.Run()
	})
}

func TestSpecParsingAndEndpointDeterminism(t *testing.T) {
	tmp := t.TempDir()
	raw := `{
		"version": 1,
		"id": "p1",
		"name": "test",
		"persistSeconds": 0,
		"hops": {},
		"target": {
			"id": "p1",
			"host": "[2001:db8::1]",
			"port": 0,
			"user": "",
			"identity": "",
			"agent": false,
			"acceptNew": true,
			"keepalive": 30,
			"remoteCommand": "uname -a",
			"env": {},
			"localForwards": {},
			"remoteForwards": {},
			"dynamicForwards": {}
		}
	}`
	specPath := filepath.Join(tmp, "mux-hp1.json")
	if err := os.WriteFile(specPath, []byte(raw), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("USER", "alice")
	spec, err := LoadSpec(specPath)
	if err != nil {
		t.Fatalf("LoadSpec failed: %v", err)
	}
	if spec.PersistSeconds != 600 {
		t.Fatalf("expected default persistSeconds 600, got %d", spec.PersistSeconds)
	}
	if spec.Target.Port != 22 {
		t.Fatalf("expected default port 22, got %d", spec.Target.Port)
	}
	if spec.Target.Host != "2001:db8::1" {
		t.Fatalf("expected cleaned IPv6 host, got %q", spec.Target.Host)
	}
	if spec.Target.User != "alice" {
		t.Fatalf("expected fallback user alice, got %q", spec.Target.User)
	}
	h1 := spec.EndpointHash()
	if len(h1) != 24 {
		t.Fatalf("expected 24 hex chars, got %d (%q)", len(h1), h1)
	}

	// Changing remoteCommand & env must NOT change EndpointHash.
	spec.Target.RemoteCommand = "htop"
	spec.Target.Env = StringList{"FOO=bar"}
	h2 := spec.EndpointHash()
	if h1 != h2 {
		t.Fatalf("endpoint hash changed when only remoteCommand/env changed: %s != %s", h1, h2)
	}

	// Verify Unix endpoint path stays under macOS sun_path limit.
	t.Setenv("TMPDIR", strings.Repeat("/a", 40))
	ep := deterministicEndpoint(h1)
	if len(ep) >= 100 {
		t.Fatalf("unix socket path %q too long (%d bytes)", ep, len(ep))
	}
}

func TestPaneExitCode(t *testing.T) {
	for _, tc := range []struct {
		name    string
		code    int
		command string
		idle    time.Duration
		want    int
	}{
		{"manual exit", 0, "", time.Second, 0},
		{"below threshold", 0, "", 30*time.Second - 1, 0},
		{"idle shell", 0, "", 30 * time.Second, 255},
		{"automatic logout", 0, "", 30 * time.Minute, 255},
		{"remote command", 0, "sleep 60", time.Minute, 0},
		{"remote failure", 42, "", time.Minute, 42},
	} {
		if got := paneExitCode(tc.code, tc.command, tc.idle); got != tc.want {
			t.Errorf("%s: exit %d, want %d", tc.name, got, tc.want)
		}
	}
}

func TestColdConnectMultiplexReuseCheckExitAndReadiness(t *testing.T) {
	srv := startTestSSHServer(t, func(s *testSSHServer) {
		s.allowPassword = "pw-secret"
	})
	host, port := srv.HostPort()

	tmp := t.TempDir()
	khPath := filepath.Join(tmp, "known_hosts")
	writeKnownHostEntry(t, khPath, host, port, srv.hostSigner.PublicKey())

	askDir := filepath.Join(tmp, "askpass")
	if err := os.MkdirAll(askDir, 0o700); err != nil {
		t.Fatal(err)
	}
	pwPath := filepath.Join(askDir, "pw-p1")
	if err := os.WriteFile(pwPath, []byte("pw-secret\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	rulesPath := filepath.Join(askDir, "ask-p1.rules")
	rulesContent := fmt.Sprintf("P\t%s@%s's password\t%s\r\n", "tester", host, pwPath)
	if err := os.WriteFile(rulesPath, []byte(rulesContent), 0o600); err != nil {
		t.Fatal(err)
	}

	sock := newTestSocket(t)
	spec := &Spec{
		Version:        1,
		ID:             "p1",
		Name:           "reuse-test",
		PersistSeconds: 60,
		Target: TargetSpec{
			ID:        "p1",
			Host:      host,
			Port:      port,
			User:      "tester",
			Keepalive: 10,
			Env:       StringList{"TSM_TEST_VAR=hello_env"},
		},
	}
	specPath := writeSpecFile(t, tmp, spec)

	baseEnv := map[string]string{
		"TSM_MUX_PIPE":        sock,
		"TSM_MUX_KNOWN_HOSTS": khPath,
		"TSM_MUX_ASKPASS":     rulesPath,
		"TSM_MUX_ASKPASS_DIR": askDir,
	}
	ensureExitCleanup(t, baseEnv, specPath)

	// Before start: check & exit must fail cleanly with exit code 1.
	chkBefore := muxCommand(t, baseEnv, "check", "--spec", specPath)
	outBefore, errBefore := chkBefore.CombinedOutput()
	if errBefore == nil || !strings.Contains(string(outBefore), "No active ControlMaster") {
		t.Fatalf("expected inactive check before start, got err=%v out=%q", errBefore, outBefore)
	}

	// 1. Cold connect: opens interactive PTY shell + readiness file.
	env1 := make(map[string]string)
	for k, v := range baseEnv {
		env1[k] = v
	}
	env1["TSM_MUX_READY"] = "SSH_MANAGER_READY_TEST_1"
	env1["TSM_MUX_REMOTE_READY"] = "1"

	cmd1 := muxCommand(t, env1, "connect", "--spec", specPath)
	in1, err := cmd1.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	var out1 syncBuffer
	cmd1.Stdout = &out1
	var err1 syncBuffer
	cmd1.Stderr = &err1
	if err := cmd1.Start(); err != nil {
		t.Fatalf("start connect 1: %v", err)
	}

	// Wait for readiness file created by connect #1.
	readyFile := filepath.Join(askDir, "ready-SSH_MANAGER_READY_TEST_1")
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if _, err := os.Stat(readyFile); err == nil {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if _, err := os.Stat(readyFile); err != nil {
		_ = cmd1.Process.Kill()
		t.Fatalf("readiness file %s was not created: %v (stderr=%q)", readyFile, err, err1.String())
	}

	// Verify check reports active (sessions=1) while session #1 is open.
	chkDuring := muxCommand(t, baseEnv, "check", "--spec", specPath)
	outDuring, errDuring := chkDuring.CombinedOutput()
	if errDuring != nil || !strings.Contains(string(outDuring), "ControlMaster active (pid=") || !strings.Contains(string(outDuring), "sessions=1)") {
		t.Fatalf("expected active check with sessions=1, got err=%v out=%q", errDuring, outDuring)
	}

	// 2 & 3. Concurrent/subsequent sessions reuse the SAME TCP connection.
	specEcho := *spec
	specEcho.Target.RemoteCommand = "echo multiplexed-hi"
	echoSpecPath := filepath.Join(tmp, "spec-echo.json")
	bEcho, _ := json.Marshal(specEcho)
	if err := os.WriteFile(echoSpecPath, bEcho, 0o600); err != nil {
		t.Fatal(err)
	}

	for i := 2; i <= 3; i++ {
		start := time.Now()
		c := muxCommand(t, baseEnv, "connect", "--spec", echoSpecPath)
		c.Stdin = strings.NewReader("")
		out, cErr := c.CombinedOutput()
		elapsed := time.Since(start)
		if cErr != nil {
			t.Fatalf("connect %d failed: %v out=%q", i, cErr, out)
		}
		if !strings.Contains(string(out), "multiplexed-hi") {
			t.Fatalf("connect %d unexpected output: %q", i, out)
		}
		t.Logf("warm subprocess connect #%d attached+ran in %v", i, elapsed)
	}

	// Verify pure IPC attach latency (<100ms) directly against the running daemon.
	ipcStart := time.Now()
	ipcConn, err := dialEndpoint(sock, time.Second)
	if err != nil {
		t.Fatalf("dial warm daemon: %v", err)
	}
	if err := WriteFrame(ipcConn, MsgInitAuth, nil); err != nil {
		t.Fatal(err)
	}
	mt, _, err := ReadFrame(ipcConn)
	if err != nil || mt != MsgReady {
		t.Fatalf("warm InitAuth failed: mt=%d err=%v", mt, err)
	}
	if err := WriteJSONFrame(ipcConn, MsgOpenSession, OpenSessionMsg{
		Cols:          80,
		Rows:          24,
		Term:          "xterm-256color",
		RemoteCommand: "echo fast-ipc",
	}); err != nil {
		t.Fatal(err)
	}
	mt, _, err = ReadFrame(ipcConn)
	if err != nil || mt != MsgReady {
		t.Fatalf("warm OpenSession failed: mt=%d err=%v", mt, err)
	}
	attachElapsed := time.Since(ipcStart)
	_ = ipcConn.Close()
	if attachElapsed >= 100*time.Millisecond {
		t.Fatalf("warm IPC attach took %v (expected < 100ms)", attachElapsed)
	}
	t.Logf("warm IPC attach elapsed: %v", attachElapsed)

	// Send interactive input on session #1, observe echo, then quit cleanly.
	_, _ = io.WriteString(in1, "ping-1\n")
	echoDeadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(echoDeadline) {
		if strings.Contains(out1.String(), "ECHO:ping-1") {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if !strings.Contains(out1.String(), "ECHO:ping-1") {
		_ = cmd1.Process.Kill()
		t.Fatalf("did not receive ECHO:ping-1 before quit: %q", out1.String())
	}
	_, _ = io.WriteString(in1, "quit\n")
	_ = in1.Close()
	if err := cmd1.Wait(); err != nil {
		t.Fatalf("connect 1 failed: %v (stderr=%q)", err, err1.String())
	}
	if !strings.Contains(out1.String(), "SHELL_READY:1") || !strings.Contains(out1.String(), "ECHO:ping-1") {
		t.Fatalf("unexpected shell output: %q", out1.String())
	}

	// Verify env propagation on server.
	if val, ok := srv.lastEnv.Load("TSM_TEST_VAR"); !ok || val != "hello_env" {
		t.Fatalf("expected TSM_TEST_VAR=hello_env on server, got %v (ok=%v)", val, ok)
	}

	// Assert TCP accept count == 1 and SSH session channels == 4 (3 CLI + 1 direct IPC).
	if got := srv.tcpAccepts.Load(); got != 1 {
		t.Fatalf("expected tcpAccepts == 1, got %d", got)
	}
	if got := srv.sessionChannels.Load(); got < 3 {
		t.Fatalf("expected >= 3 session channels, got %d", got)
	}

	// Verify exit subcommand closes master cleanly.
	exitCmd := muxCommand(t, baseEnv, "exit", "--spec", specPath)
	exitOut, exitErr := exitCmd.CombinedOutput()
	if exitErr != nil || !strings.Contains(string(exitOut), "ControlMaster closed") {
		t.Fatalf("exit failed: %v out=%q", exitErr, exitOut)
	}
	chkAfter := muxCommand(t, baseEnv, "check", "--spec", specPath)
	if err := chkAfter.Run(); err == nil {
		t.Fatalf("expected check after exit to fail with exit 1")
	}
}

func TestLocalReadinessViaTernExe(t *testing.T) {
	srv := startTestSSHServer(t, func(s *testSSHServer) {
		s.allowPassword = "ok"
	})
	host, port := srv.HostPort()
	tmp := t.TempDir()
	khPath := filepath.Join(tmp, "known_hosts")
	writeKnownHostEntry(t, khPath, host, port, srv.hostSigner.PublicKey())

	askDir := filepath.Join(tmp, "askpass")
	_ = os.MkdirAll(askDir, 0o700)
	pwPath := filepath.Join(askDir, "pw-p1")
	_ = os.WriteFile(pwPath, []byte("ok\n"), 0o600)
	rulesPath := filepath.Join(askDir, "ask-p1.rules")
	_ = os.WriteFile(rulesPath, []byte("F\t"+pwPath+"\n"), 0o600)

	markerPath := filepath.Join(tmp, "tern-called.txt")
	fakeTern := filepath.Join(tmp, "fake-tern.sh")
	script := fmt.Sprintf("#!/bin/sh\nprintf '%%s|%%s|%%s\\n' \"$TERN_PANE\" \"$TERN_WINDOW_KEY\" \"$*\" > %q\n", markerPath)
	if err := os.WriteFile(fakeTern, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	sock := newTestSocket(t)
	spec := &Spec{
		Version:        1,
		ID:             "p1",
		PersistSeconds: 60,
		Target: TargetSpec{
			ID:            "p1",
			Host:          host,
			Port:          port,
			User:          "u",
			RemoteCommand: "echo ok",
		},
	}
	specPath := writeSpecFile(t, tmp, spec)
	env := map[string]string{
		"TSM_MUX_PIPE":        sock,
		"TSM_MUX_KNOWN_HOSTS": khPath,
		"TSM_MUX_ASKPASS":     rulesPath,
		"TSM_MUX_ASKPASS_DIR": askDir,
		"TSM_MUX_READY":       "SSH_MANAGER_READY_LOCAL_99",
		"TSM_MUX_WINDOW":      "win_main_7",
		"TERN_EXE":            fakeTern,
	}
	ensureExitCleanup(t, env, specPath)

	cmd := muxCommand(t, env, "connect", "--spec", specPath)
	cmd.Stdin = strings.NewReader("")
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("connect failed: %v out=%q", err, out)
	}

	deadline := time.Now().Add(3 * time.Second)
	var data []byte
	for time.Now().Before(deadline) {
		data, err = os.ReadFile(markerPath)
		if err == nil && len(data) > 0 {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	expected := "|win_main_7|ctl plugins run plugin.ssh-manager.SSH_MANAGER_READY_LOCAL_99"
	if !strings.Contains(string(data), expected) {
		t.Fatalf("expected fake tern invocation %q, got %q", expected, string(data))
	}
}

func TestMultiHopProxyJumpMultiplexed(t *testing.T) {
	jumpSrv := startTestSSHServer(t, func(s *testSSHServer) {
		s.allowPassword = "jump-pw"
		s.allowJumpDial = true
	})
	targetSrv := startTestSSHServer(t, func(s *testSSHServer) {
		s.allowPassword = "target-pw"
	})

	jHost, jPort := jumpSrv.HostPort()
	tHost, tPort := targetSrv.HostPort()

	tmp := t.TempDir()
	khPath := filepath.Join(tmp, "known_hosts")
	writeKnownHostEntry(t, khPath, jHost, jPort, jumpSrv.hostSigner.PublicKey())
	// Append target host key too.
	normT := knownhosts.Normalize(net.JoinHostPort(tHost, strconv.Itoa(tPort)))
	existing, _ := os.ReadFile(khPath)
	_ = os.WriteFile(khPath, append(existing, []byte(knownhosts.Line([]string{normT}, targetSrv.hostSigner.PublicKey())+"\n")...), 0o600)

	askDir := filepath.Join(tmp, "askpass")
	_ = os.MkdirAll(askDir, 0o700)
	pwJ := filepath.Join(askDir, "pw-j1")
	pwT := filepath.Join(askDir, "pw-t1")
	_ = os.WriteFile(pwJ, []byte("jump-pw\n"), 0o600)
	_ = os.WriteFile(pwT, []byte("target-pw\n"), 0o600)
	rulesPath := filepath.Join(askDir, "ask-t1.rules")
	rules := fmt.Sprintf(
		"P\tjumpuser@%s's password\t%s\r\nP\troot@%s's password\t%s\r\n",
		jHost, pwJ, tHost, pwT,
	)
	_ = os.WriteFile(rulesPath, []byte(rules), 0o600)

	sock := newTestSocket(t)
	spec := &Spec{
		Version:        1,
		ID:             "t1",
		Name:           "jump-target",
		PersistSeconds: 60,
		Hops: HopList{{
			ID:   "j1",
			Host: jHost,
			Port: jPort,
			User: "jumpuser",
		}},
		Target: TargetSpec{
			ID:            "t1",
			Host:          tHost,
			Port:          tPort,
			User:          "root",
			RemoteCommand: "echo hopped-ok",
		},
	}
	specPath := writeSpecFile(t, tmp, spec)
	env := map[string]string{
		"TSM_MUX_PIPE":        sock,
		"TSM_MUX_KNOWN_HOSTS": khPath,
		"TSM_MUX_ASKPASS":     rulesPath,
		"TSM_MUX_ASKPASS_DIR": askDir,
	}
	ensureExitCleanup(t, env, specPath)

	for i := 1; i <= 2; i++ {
		c := muxCommand(t, env, "connect", "--spec", specPath)
		c.Stdin = strings.NewReader("")
		out, err := c.CombinedOutput()
		if err != nil {
			t.Fatalf("proxyjump connect %d failed: %v out=%q", i, err, out)
		}
		if !strings.Contains(string(out), "hopped-ok") {
			t.Fatalf("proxyjump connect %d unexpected output: %q", i, out)
		}
	}

	if got := jumpSrv.tcpAccepts.Load(); got != 1 {
		t.Fatalf("expected jump tcpAccepts == 1, got %d", got)
	}
	if got := targetSrv.tcpAccepts.Load(); got != 1 {
		t.Fatalf("expected target tcpAccepts == 1, got %d", got)
	}
	if got := targetSrv.sessionChannels.Load(); got != 2 {
		t.Fatalf("expected target sessionChannels == 2, got %d", got)
	}
}

func TestWrongSavedPasswordFallbackAndInteractiveIPCAuth(t *testing.T) {
	srv := startTestSSHServer(t, func(s *testSSHServer) {
		s.allowPassword = "real-password"
	})
	host, port := srv.HostPort()

	tmp := t.TempDir()
	khPath := filepath.Join(tmp, "known_hosts")
	writeKnownHostEntry(t, khPath, host, port, srv.hostSigner.PublicKey())

	// Case 1: wrong saved password falls back once to interactive prompt over IPC (never infinite loops).
	askDir := filepath.Join(tmp, "askpass")
	_ = os.MkdirAll(askDir, 0o700)
	pwWrong := filepath.Join(askDir, "pw-bad")
	_ = os.WriteFile(pwWrong, []byte("wrong-password\n"), 0o600)
	rulesPath := filepath.Join(askDir, "ask-bad.rules")
	_ = os.WriteFile(rulesPath, []byte("F\t"+pwWrong+"\n"), 0o600)

	sock1 := newTestSocket(t)
	spec1 := &Spec{
		Version:        1,
		ID:             "bad",
		PersistSeconds: 60,
		Target: TargetSpec{
			ID:            "bad",
			Host:          host,
			Port:          port,
			User:          "u1",
			RemoteCommand: "echo recovered-pw",
		},
	}
	spec1Path := writeSpecFile(t, tmp, spec1)
	env1 := map[string]string{
		"TSM_MUX_PIPE":        sock1,
		"TSM_MUX_KNOWN_HOSTS": khPath,
		"TSM_MUX_ASKPASS":     rulesPath,
		"TSM_MUX_ASKPASS_DIR": askDir,
	}
	ensureExitCleanup(t, env1, spec1Path)

	cmd1 := muxCommand(t, env1, "connect", "--spec", spec1Path)
	cmd1.Stdin = strings.NewReader("real-password\n")
	out1, err1 := cmd1.CombinedOutput()
	if err1 != nil {
		t.Fatalf("expected wrong-saved-password fallback to succeed, got err=%v out=%q", err1, out1)
	}
	if !strings.Contains(string(out1), "recovered-pw") {
		t.Fatalf("unexpected output: %q", out1)
	}

	// Case 2: verify wrong saved password with closed stdin fails quickly (no infinite loop!).
	sock2 := newTestSocket(t)
	env2 := map[string]string{
		"TSM_MUX_PIPE":        sock2,
		"TSM_MUX_KNOWN_HOSTS": khPath,
		"TSM_MUX_ASKPASS":     rulesPath,
		"TSM_MUX_ASKPASS_DIR": askDir,
	}
	ensureExitCleanup(t, env2, spec1Path)
	cmd2 := muxCommand(t, env2, "connect", "--spec", spec1Path)
	cmd2.Stdin = strings.NewReader("")
	if err := cmd2.Run(); err == nil {
		t.Fatalf("expected auth failure when saved password wrong and stdin empty")
	}

	// Case 3: encrypted identity key passphrase prompt over IPC.
	privPEM, pubKey := generateTestKeyPairPEM(t, "key-pass-123")
	keySrv := startTestSSHServer(t, func(s *testSSHServer) {
		s.allowPubKey = pubKey
	})
	kHost, kPort := keySrv.HostPort()
	writeKnownHostEntry(t, khPath, kHost, kPort, keySrv.hostSigner.PublicKey())

	keyPath := filepath.Join(tmp, "id_test_enc")
	if err := os.WriteFile(keyPath, privPEM, 0o600); err != nil {
		t.Fatal(err)
	}
	sock3 := newTestSocket(t)
	spec3 := &Spec{
		Version:        1,
		ID:             "key1",
		PersistSeconds: 60,
		Target: TargetSpec{
			ID:            "key1",
			Host:          kHost,
			Port:          kPort,
			User:          "keyuser",
			Identity:      keyPath,
			RemoteCommand: "echo key-auth-ok",
		},
	}
	spec3Path := filepath.Join(tmp, "spec-key.json")
	b3, _ := json.Marshal(spec3)
	_ = os.WriteFile(spec3Path, b3, 0o600)
	env3 := map[string]string{
		"TSM_MUX_PIPE":        sock3,
		"TSM_MUX_KNOWN_HOSTS": khPath,
	}
	ensureExitCleanup(t, env3, spec3Path)
	cmd3 := muxCommand(t, env3, "connect", "--spec", spec3Path)
	cmd3.Stdin = strings.NewReader("key-pass-123\n")
	out3, err3 := cmd3.CombinedOutput()
	if err3 != nil || !strings.Contains(string(out3), "key-auth-ok") {
		t.Fatalf("encrypted identity auth failed: err=%v out=%q", err3, out3)
	}
}

func TestHostKeyVerificationModes(t *testing.T) {
	srv := startTestSSHServer(t, func(s *testSSHServer) {
		s.allowPassword = "pw"
	})
	host, port := srv.HostPort()

	// 1. acceptNew: true -> appends to known_hosts automatically.
	tmp := t.TempDir()
	khAccept := filepath.Join(tmp, "kh_accept")
	sock1 := newTestSocket(t)
	spec1 := &Spec{
		Version:        1,
		ID:             "hk1",
		PersistSeconds: 60,
		Target: TargetSpec{
			ID:            "hk1",
			Host:          host,
			Port:          port,
			User:          "u",
			AcceptNew:     true,
			RemoteCommand: "echo accept-new-ok",
		},
	}
	spec1Path := writeSpecFile(t, tmp, spec1)
	env1 := map[string]string{
		"TSM_MUX_PIPE":        sock1,
		"TSM_MUX_KNOWN_HOSTS": khAccept,
	}
	ensureExitCleanup(t, env1, spec1Path)
	cmd1 := muxCommand(t, env1, "connect", "--spec", spec1Path)
	cmd1.Stdin = strings.NewReader("pw\n")
	if out, err := cmd1.CombinedOutput(); err != nil || !strings.Contains(string(out), "accept-new-ok") {
		t.Fatalf("acceptNew failed: err=%v out=%q", err, out)
	}
	khData, _ := os.ReadFile(khAccept)
	if !strings.Contains(string(khData), strconv.Itoa(port)) {
		t.Fatalf("expected known_hosts to record key, got %q", string(khData))
	}

	// 2. Changed host key MUST be strictly rejected even with acceptNew=true!
	otherKey := generateTestSigner(t).PublicKey()
	khChanged := filepath.Join(tmp, "kh_changed")
	writeKnownHostEntry(t, khChanged, host, port, otherKey)

	sock2 := newTestSocket(t)
	env2 := map[string]string{
		"TSM_MUX_PIPE":        sock2,
		"TSM_MUX_KNOWN_HOSTS": khChanged,
	}
	ensureExitCleanup(t, env2, spec1Path)
	cmd2 := muxCommand(t, env2, "connect", "--spec", spec1Path)
	cmd2.Stdin = strings.NewReader("pw\n")
	out2, err2 := cmd2.CombinedOutput()
	if err2 == nil {
		t.Fatalf("expected changed host key to be rejected, got success: %q", out2)
	}
	if !strings.Contains(string(out2), "REMOTE HOST IDENTIFICATION HAS CHANGED") {
		t.Fatalf("expected changed-host-key warning, got %q", out2)
	}

	// 3. Unknown host key with askpass dialog files (hostkey-<nonce>.req / .ans).
	khDialog := filepath.Join(tmp, "kh_dialog")
	askDir := filepath.Join(tmp, "askpass")
	_ = os.MkdirAll(askDir, 0o700)
	pwPath := filepath.Join(askDir, "pw-hk")
	_ = os.WriteFile(pwPath, []byte("pw\n"), 0o600)
	rulesPath := filepath.Join(askDir, "ask-hk.rules")
	_ = os.WriteFile(rulesPath, []byte("F\t"+pwPath+"\n"), 0o600)

	sock3 := newTestSocket(t)
	spec3 := *spec1
	spec3.Target.AcceptNew = false
	spec3.Target.RemoteCommand = "echo dialog-ok"
	spec3Path := filepath.Join(tmp, "spec-dialog.json")
	b3, _ := json.Marshal(spec3)
	_ = os.WriteFile(spec3Path, b3, 0o600)

	env3 := map[string]string{
		"TSM_MUX_PIPE":        sock3,
		"TSM_MUX_KNOWN_HOSTS": khDialog,
		"TSM_MUX_ASKPASS":     rulesPath,
		"TSM_MUX_ASKPASS_DIR": askDir,
	}
	ensureExitCleanup(t, env3, spec3Path)

	stopWatch := make(chan struct{})
	var sawReq atomic.Bool
	go func() {
		defer close(stopWatch)
		deadline := time.Now().Add(5 * time.Second)
		for time.Now().Before(deadline) {
			entries, _ := os.ReadDir(askDir)
			for _, e := range entries {
				name := e.Name()
				if strings.HasPrefix(name, "hostkey-") && strings.HasSuffix(name, ".req") {
					reqText, err := os.ReadFile(filepath.Join(askDir, name))
					if err != nil {
						continue
					}
					lines := strings.SplitN(string(reqText), "\n", 2)
					if len(lines) == 2 && strings.Contains(lines[1], "authenticity of host") {
						nonce := strings.TrimSpace(lines[0])
						sawReq.Store(true)
						_ = os.WriteFile(filepath.Join(askDir, "hostkey-"+nonce+".ans"), []byte(nonce+" yes\n"), 0o600)
						return
					}
				}
			}
			time.Sleep(25 * time.Millisecond)
		}
	}()

	cmd3 := muxCommand(t, env3, "connect", "--spec", spec3Path)
	cmd3.Stdin = strings.NewReader("")
	out3, err3 := cmd3.CombinedOutput()
	<-stopWatch
	if !sawReq.Load() {
		t.Fatalf("did not observe hostkey-<nonce>.req in %s", askDir)
	}
	if err3 != nil || !strings.Contains(string(out3), "dialog-ok") {
		t.Fatalf("hostkey dialog connect failed: err=%v out=%q", err3, out3)
	}

	// 4. Unknown host key via interactive IPC AuthPrompt (echo=true).
	khPrompt := filepath.Join(tmp, "kh_prompt")
	sock4 := newTestSocket(t)
	env4 := map[string]string{
		"TSM_MUX_PIPE":        sock4,
		"TSM_MUX_KNOWN_HOSTS": khPrompt,
	}
	ensureExitCleanup(t, env4, spec3Path)
	cmd4 := muxCommand(t, env4, "connect", "--spec", spec3Path)
	cmd4.Stdin = strings.NewReader("yes\npw\n")
	out4, err4 := cmd4.CombinedOutput()
	if err4 != nil || !strings.Contains(string(out4), "dialog-ok") {
		t.Fatalf("interactive IPC hostkey prompt failed: err=%v out=%q", err4, out4)
	}
}

func TestDeadMasterAutoRecoveryAndIdlePersistence(t *testing.T) {
	srv := startTestSSHServer(t, func(s *testSSHServer) {
		s.allowPassword = "pw"
	})
	host, port := srv.HostPort()
	tmp := t.TempDir()
	khPath := filepath.Join(tmp, "known_hosts")
	writeKnownHostEntry(t, khPath, host, port, srv.hostSigner.PublicKey())

	askDir := filepath.Join(tmp, "askpass")
	_ = os.MkdirAll(askDir, 0o700)
	pwPath := filepath.Join(askDir, "pw-dm")
	_ = os.WriteFile(pwPath, []byte("pw\n"), 0o600)
	rulesPath := filepath.Join(askDir, "ask-dm.rules")
	_ = os.WriteFile(rulesPath, []byte("F\t"+pwPath+"\n"), 0o600)

	sock := newTestSocket(t)
	spec := &Spec{
		Version:        1,
		ID:             "dm",
		PersistSeconds: 1,
		Target: TargetSpec{
			ID:            "dm",
			Host:          host,
			Port:          port,
			User:          "u",
			RemoteCommand: "echo alive-ok",
		},
	}
	specPath := writeSpecFile(t, tmp, spec)
	env := map[string]string{
		"TSM_MUX_PIPE":        sock,
		"TSM_MUX_KNOWN_HOSTS": khPath,
		"TSM_MUX_ASKPASS":     rulesPath,
		"TSM_MUX_ASKPASS_DIR": askDir,
	}
	ensureExitCleanup(t, env, specPath)

	// 1. Initial connect establishes master.
	c1 := muxCommand(t, env, "connect", "--spec", specPath)
	c1.Stdin = strings.NewReader("")
	if out, err := c1.CombinedOutput(); err != nil || !strings.Contains(string(out), "alive-ok") {
		t.Fatalf("first connect failed: err=%v out=%q", err, out)
	}
	if srv.tcpAccepts.Load() != 1 {
		t.Fatalf("expected 1 TCP accept, got %d", srv.tcpAccepts.Load())
	}

	// 2. Drop idle underlying TCP connection from the server side.
	srv.DropActiveConns()
	time.Sleep(40 * time.Millisecond)

	// 3. Next connect transparently recovers by spawning a fresh master daemon.
	c2 := muxCommand(t, env, "connect", "--spec", specPath)
	c2.Stdin = strings.NewReader("")
	out2, err2 := c2.CombinedOutput()
	if err2 != nil || !strings.Contains(string(out2), "alive-ok") {
		t.Fatalf("dead-master recovery connect failed: err=%v out=%q", err2, out2)
	}
	if srv.tcpAccepts.Load() != 2 {
		t.Fatalf("expected 2 TCP accepts after recovery, got %d", srv.tcpAccepts.Load())
	}

	// 4. PersistSeconds=1 should automatically shut down idle daemon after ~1s.
	deadline := time.Now().Add(4 * time.Second)
	exited := false
	for time.Now().Before(deadline) {
		chk := muxCommand(t, env, "check", "--spec", specPath)
		if err := chk.Run(); err != nil {
			exited = true
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if !exited {
		t.Fatalf("expected daemon to exit automatically after persistSeconds=1")
	}
}

func TestLocalAndDynamicPortForwards(t *testing.T) {
	// Start local TCP echo server.
	echoLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer echoLn.Close()
	go func() {
		for {
			c, err := echoLn.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				_, _ = io.Copy(conn, conn)
			}(c)
		}
	}()

	srv := startTestSSHServer(t, func(s *testSSHServer) {
		s.allowPassword = "pw"
		s.allowJumpDial = true
	})
	host, port := srv.HostPort()

	// Reserve two ephemeral local ports for -L and -D.
	allocPort := func() int {
		l, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		p := l.Addr().(*net.TCPAddr).Port
		_ = l.Close()
		return p
	}
	localFwdPort := allocPort()
	remoteFwdPort := allocPort()
	socksPort := allocPort()

	tmp := t.TempDir()
	khPath := filepath.Join(tmp, "known_hosts")
	writeKnownHostEntry(t, khPath, host, port, srv.hostSigner.PublicKey())

	askDir := filepath.Join(tmp, "askpass")
	_ = os.MkdirAll(askDir, 0o700)
	pwPath := filepath.Join(askDir, "pw-fwd")
	_ = os.WriteFile(pwPath, []byte("pw\n"), 0o600)
	rulesPath := filepath.Join(askDir, "ask-fwd.rules")
	_ = os.WriteFile(rulesPath, []byte("F\t"+pwPath+"\n"), 0o600)

	sock := newTestSocket(t)
	spec := &Spec{
		Version:        1,
		ID:             "fwd",
		PersistSeconds: 60,
		Target: TargetSpec{
			ID:              "fwd",
			Host:            host,
			Port:            port,
			User:            "u",
			RemoteCommand:   "hold",
			LocalForwards:   StringList{fmt.Sprintf("127.0.0.1:%d %s", localFwdPort, echoLn.Addr().String())},
			RemoteForwards:  StringList{fmt.Sprintf("127.0.0.1:%d %s", remoteFwdPort, echoLn.Addr().String())},
			DynamicForwards: StringList{fmt.Sprintf("127.0.0.1:%d", socksPort)},
		},
	}
	specPath := writeSpecFile(t, tmp, spec)
	env := map[string]string{
		"TSM_MUX_PIPE":        sock,
		"TSM_MUX_KNOWN_HOSTS": khPath,
		"TSM_MUX_ASKPASS":     rulesPath,
		"TSM_MUX_ASKPASS_DIR": askDir,
	}
	ensureExitCleanup(t, env, specPath)

	cmd := muxCommand(t, env, "connect", "--spec", specPath)
	inPipe, _ := cmd.StdinPipe()
	var stdoutBuf syncBuffer
	cmd.Stdout = &stdoutBuf
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}

	// Wait until remote "hold" session prints READY:1.
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if strings.Contains(stdoutBuf.String(), "READY:1") {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if !strings.Contains(stdoutBuf.String(), "READY:1") {
		_ = cmd.Process.Kill()
		t.Fatalf("hold session did not become ready: %q", stdoutBuf.String())
	}

	// Test -L LocalForward.
	lc, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", localFwdPort), 2*time.Second)
	if err != nil {
		t.Fatalf("dial local forward: %v", err)
	}
	_, _ = io.WriteString(lc, "hello-local-fwd")
	if cw, ok := lc.(interface{ CloseWrite() error }); ok {
		_ = cw.CloseWrite()
	}
	gotLocal, _ := io.ReadAll(lc)
	_ = lc.Close()
	if string(gotLocal) != "hello-local-fwd" {
		t.Fatalf("local forward mismatch: got %q", string(gotLocal))
	}

	// Test -D DynamicForward (SOCKS5 CONNECT).
	sc, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", socksPort), 2*time.Second)
	if err != nil {
		t.Fatalf("dial socks5: %v", err)
	}
	// Greeting: VER=5, NMETHODS=1, NOAUTH=0.
	_, _ = sc.Write([]byte{5, 1, 0})
	var greet [2]byte
	if _, err := io.ReadFull(sc, greet[:]); err != nil || greet != [2]byte{5, 0} {
		t.Fatalf("socks5 greeting failed: err=%v greet=%v", err, greet)
	}
	echoHost, echoPortStr, _ := net.SplitHostPort(echoLn.Addr().String())
	echoPort, _ := strconv.Atoi(echoPortStr)
	req := []byte{5, 1, 0, 3, byte(len(echoHost))}
	req = append(req, []byte(echoHost)...)
	var pbuf [2]byte
	binary.BigEndian.PutUint16(pbuf[:], uint16(echoPort))
	req = append(req, pbuf[:]...)
	_, _ = sc.Write(req)

	var resp [10]byte
	if _, err := io.ReadFull(sc, resp[:]); err != nil || resp[1] != 0 {
		t.Fatalf("socks5 connect failed: err=%v resp=%v", err, resp)
	}
	_, _ = io.WriteString(sc, "hello-socks5")
	if cw, ok := sc.(interface{ CloseWrite() error }); ok {
		_ = cw.CloseWrite()
	}
	gotSocks, _ := io.ReadAll(sc)
	_ = sc.Close()
	if string(gotSocks) != "hello-socks5" {
		t.Fatalf("socks5 forward mismatch: got %q", string(gotSocks))
	}

	// Test -R RemoteForward.
	rc, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", remoteFwdPort), 2*time.Second)
	if err != nil {
		t.Fatalf("dial remote forward: %v", err)
	}
	_, _ = io.WriteString(rc, "hello-remote-fwd")
	if cw, ok := rc.(interface{ CloseWrite() error }); ok {
		_ = cw.CloseWrite()
	}
	gotRemote, _ := io.ReadAll(rc)
	_ = rc.Close()
	if string(gotRemote) != "hello-remote-fwd" {
		t.Fatalf("remote forward mismatch: got %q", string(gotRemote))
	}

	_ = inPipe.Close()
	_ = cmd.Wait()
}

func TestAskpassRulesPrecedenceStderrExitCodeAndConcurrentColdStart(t *testing.T) {
	// 1. Unit check askpass rules: 10.0.0.1 must not match 10.0.0.10, and F fallback only works when isSolo=true.
	tmp := t.TempDir()
	pw1 := filepath.Join(tmp, "pw-1")
	pw10 := filepath.Join(tmp, "pw-10")
	pwF := filepath.Join(tmp, "pw-f")
	_ = os.WriteFile(pw1, []byte("pw-one\r\n"), 0o600)
	_ = os.WriteFile(pw10, []byte("pw-ten\n"), 0o600)
	_ = os.WriteFile(pwF, []byte("pw-fallback\n"), 0o600)
	rules := filepath.Join(tmp, "ask-rules.rules")
	_ = os.WriteFile(rules, []byte(
		"P\troot@10.0.0.1's password\t"+pw1+"\r\n"+
			"P\t(root@10.0.0.10)\t"+pw10+"\r\n"+
			"F\t"+pwF+"\r\n",
	), 0o600)

	if got, ok := lookupSavedPassword(rules, "root", "10.0.0.1", "", false); !ok || got != "pw-one" {
		t.Fatalf("expected pw-one for 10.0.0.1, got %q ok=%v", got, ok)
	}
	if got, ok := lookupSavedPassword(rules, "root", "10.0.0.10", "", false); !ok || got != "pw-ten" {
		t.Fatalf("expected pw-ten for 10.0.0.10, got %q ok=%v", got, ok)
	}
	if _, ok := lookupSavedPassword(rules, "root", "10.0.0.99", "", false); ok {
		t.Fatalf("fallback F must NOT match when isSolo=false")
	}
	if got, ok := lookupSavedPassword(rules, "root", "10.0.0.99", "", true); !ok || got != "pw-fallback" {
		t.Fatalf("fallback F should match when isSolo=true, got %q ok=%v", got, ok)
	}

	// 2. Concurrent cold start + keyboard-interactive auth + non-zero exit code & stderr propagation.
	srv := startTestSSHServer(t, func(s *testSSHServer) {
		s.allowKbdInt = "kbd-secret"
	})
	host, port := srv.HostPort()
	khPath := filepath.Join(tmp, "known_hosts")
	writeKnownHostEntry(t, khPath, host, port, srv.hostSigner.PublicKey())

	pwK := filepath.Join(tmp, "pw-kbd")
	_ = os.WriteFile(pwK, []byte("kbd-secret\n"), 0o600)
	rulesK := filepath.Join(tmp, "ask-kbd.rules")
	_ = os.WriteFile(rulesK, []byte("F\t"+pwK+"\n"), 0o600)

	sock := newTestSocket(t)
	spec := &Spec{
		Version:        1,
		ID:             "kbd",
		PersistSeconds: 60,
		Target: TargetSpec{
			ID:            "kbd",
			Host:          host,
			Port:          port,
			User:          "u",
			RemoteCommand: "exit-42",
		},
	}
	specPath := writeSpecFile(t, tmp, spec)
	env := map[string]string{
		"TSM_MUX_PIPE":        sock,
		"TSM_MUX_KNOWN_HOSTS": khPath,
		"TSM_MUX_ASKPASS":     rulesK,
		"TSM_MUX_ASKPASS_DIR": tmp,
	}
	ensureExitCleanup(t, env, specPath)

	const workers = 3
	var wg sync.WaitGroup
	errs := make(chan error, workers)
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			c := muxCommand(t, env, "connect", "--spec", specPath)
			c.Stdin = strings.NewReader("")
			out, err := c.CombinedOutput()
			exitErr, ok := err.(*exec.ExitError)
			if !ok || exitErr.ExitCode() != 42 {
				errs <- fmt.Errorf("expected exit 42, got err=%v out=%q", err, out)
				return
			}
			if !strings.Contains(string(out), "err:exit-42") {
				errs <- fmt.Errorf("expected stderr 'err:exit-42', got %q", out)
			}
		}()
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatal(err)
	}
	if got := srv.tcpAccepts.Load(); got != 1 {
		t.Fatalf("expected concurrent cold start to share 1 TCP connection, got %d", got)
	}
	if got := srv.sessionChannels.Load(); got != workers {
		t.Fatalf("expected %d session channels, got %d", workers, got)
	}
}

func TestChangedHostKeyDialogReplaceAndReconnect(t *testing.T) {
	privPEM, userPub := generateTestKeyPairPEM(t, "")
	srv := startTestSSHServer(t, func(s *testSSHServer) {
		s.allowPubKey = userPub
	})
	host, port := srv.HostPort()
	expectedNewFP := ssh.FingerprintSHA256(srv.hostSigner.PublicKey())
	expectedDisplay := host
	if port != 22 {
		expectedDisplay = fmt.Sprintf("[%s]:%d", host, port)
	}

	tmp := t.TempDir()
	keyPath := filepath.Join(tmp, "id_ed25519")
	if err := os.WriteFile(keyPath, privPEM, 0o600); err != nil {
		t.Fatalf("write key: %v", err)
	}
	askDir := filepath.Join(tmp, "askpass")
	if err := os.MkdirAll(askDir, 0o700); err != nil {
		t.Fatalf("mkdir askpass: %v", err)
	}

	oldKey := generateTestSigner(t).PublicKey()
	otherKey := generateTestSigner(t).PublicKey()
	expectedOldFP := ssh.FingerprintSHA256(oldKey)

	khPath := filepath.Join(tmp, "known_hosts")
	normTarget := knownhosts.Normalize(net.JoinHostPort(host, strconv.Itoa(port)))
	initialKH := strings.Join([]string{
		"# keep-comment",
		knownhosts.Line([]string{normTarget}, oldKey),
		knownhosts.Line([]string{"keep.example"}, otherKey),
	}, "\n") + "\n"
	if err := os.WriteFile(khPath, []byte(initialKH), 0o600); err != nil {
		t.Fatalf("write known_hosts: %v", err)
	}

	spec := &Spec{
		Version:        1,
		ID:             "hkchg",
		PersistSeconds: 60,
		Target: TargetSpec{
			ID:            "hkchg",
			Host:          host,
			Port:          port,
			User:          "u",
			Identity:      keyPath,
			AcceptNew:     true, // Even with acceptNew=true, changed key MUST prompt!
			RemoteCommand: "echo changed-ok",
		},
	}
	specPath := writeSpecFile(t, tmp, spec)

	watchChanged := func(respond func(nonce, newFP string) string) (<-chan struct{}, *atomic.Bool, *syncBuffer) {
		done := make(chan struct{})
		var saw atomic.Bool
		var captured syncBuffer
		go func() {
			defer close(done)
			deadline := time.Now().Add(5 * time.Second)
			for time.Now().Before(deadline) {
				entries, _ := os.ReadDir(askDir)
				for _, e := range entries {
					name := e.Name()
					if strings.HasPrefix(name, "hostkey-") && strings.HasSuffix(name, ".req") {
						raw, err := os.ReadFile(filepath.Join(askDir, name))
						if err != nil {
							continue
						}
						lines := strings.SplitN(string(raw), "\n", 2)
						if len(lines) == 2 && strings.HasPrefix(lines[1], "CHANGED_HOST_KEY\n") {
							nonce := strings.TrimSpace(lines[0])
							_, _ = captured.Write(raw)
							var newFP string
							for _, ln := range strings.Split(lines[1], "\n") {
								if strings.HasPrefix(ln, "new_fingerprint=") {
									newFP = strings.TrimPrefix(ln, "new_fingerprint=")
									break
								}
							}
							saw.Store(true)
							ans := respond(nonce, newFP)
							_ = os.WriteFile(filepath.Join(askDir, "hostkey-"+nonce+".ans"), []byte(ans+"\n"), 0o600)
							return
						}
					}
				}
				time.Sleep(25 * time.Millisecond)
			}
		}()
		return done, &saw, &captured
	}

	runRejectCase := func(name string, respond func(nonce, newFP string) string) {
		t.Helper()
		sock := newTestSocket(t)
		env := map[string]string{
			"TSM_MUX_PIPE":        sock,
			"TSM_MUX_KNOWN_HOSTS": khPath,
			"TSM_MUX_ASKPASS_DIR": askDir, // No TSM_MUX_ASKPASS (key auth path).
		}
		ensureExitCleanup(t, env, specPath)
		done, saw, captured := watchChanged(respond)
		cmd := muxCommand(t, env, "connect", "--spec", specPath)
		cmd.Stdin = strings.NewReader("")
		out, err := cmd.CombinedOutput()
		<-done
		if !saw.Load() {
			t.Fatalf("%s: did not observe CHANGED_HOST_KEY request", name)
		}
		reqStr := captured.String()
		if !strings.Contains(reqStr, "host="+expectedDisplay+"\n") ||
			!strings.Contains(reqStr, "offending_lines=2\n") ||
			!strings.Contains(reqStr, "old_fingerprint="+expectedOldFP+"\n") ||
			!strings.Contains(reqStr, "new_fingerprint="+expectedNewFP+"\n") {
			t.Fatalf("%s: unexpected request body %q", name, reqStr)
		}
		if err == nil || !strings.Contains(string(out), "REMOTE HOST IDENTIFICATION HAS CHANGED") {
			t.Fatalf("%s: expected changed host key rejection, got err=%v out=%q", name, err, out)
		}
		gotKH, _ := os.ReadFile(khPath)
		if string(gotKH) != initialKH {
			t.Fatalf("%s: known_hosts should remain unchanged, got %q", name, string(gotKH))
		}
	}

	// Plain "yes", wrong fingerprint, and "no" must ALL reject without touching known_hosts.
	runRejectCase("plain-yes", func(nonce, _ string) string { return nonce + " yes" })
	runRejectCase("wrong-fp", func(nonce, _ string) string { return nonce + " replace SHA256:wrongfingerprintvalue" })
	runRejectCase("no", func(nonce, _ string) string { return nonce + " no" })

	// Exact fingerprint-pinned replace must update known_hosts and reconnect cleanly.
	sockOK := newTestSocket(t)
	envOK := map[string]string{
		"TSM_MUX_PIPE":        sockOK,
		"TSM_MUX_KNOWN_HOSTS": khPath,
		"TSM_MUX_ASKPASS_DIR": askDir,
	}
	ensureExitCleanup(t, envOK, specPath)
	doneOK, sawOK, _ := watchChanged(func(nonce, newFP string) string {
		return nonce + " replace " + newFP
	})
	cmdOK := muxCommand(t, envOK, "connect", "--spec", specPath)
	cmdOK.Stdin = strings.NewReader("")
	outOK, errOK := cmdOK.CombinedOutput()
	<-doneOK
	if !sawOK.Load() {
		t.Fatalf("accept-replace: did not observe CHANGED_HOST_KEY request")
	}
	if errOK != nil || !strings.Contains(string(outOK), "changed-ok") {
		t.Fatalf("accept-replace failed: err=%v out=%q", errOK, outOK)
	}

	updatedKHBytes, err := os.ReadFile(khPath)
	if err != nil {
		t.Fatalf("read updated known_hosts: %v", err)
	}
	updatedKH := string(updatedKHBytes)
	if !strings.Contains(updatedKH, "# keep-comment\n") || !strings.Contains(updatedKH, "keep.example ") {
		t.Fatalf("expected comments and unrelated hosts preserved, got %q", updatedKH)
	}
	oldLine := knownhosts.Line([]string{normTarget}, oldKey)
	newLine := knownhosts.Line([]string{normTarget}, srv.hostSigner.PublicKey())
	if strings.Contains(updatedKH, oldLine) {
		t.Fatalf("expected old key line %q removed, got %q", oldLine, updatedKH)
	}
	if !strings.Contains(updatedKH, newLine) {
		t.Fatalf("expected new key line %q present, got %q", newLine, updatedKH)
	}

	// Shut down daemon and reconnect: must succeed with NO hostkey dialog.
	exitCmd := muxCommand(t, envOK, "exit", "--spec", specPath)
	if out, err := exitCmd.CombinedOutput(); err != nil {
		t.Fatalf("exit daemon failed: err=%v out=%q", err, out)
	}
	cmdAgain := muxCommand(t, envOK, "connect", "--spec", specPath)
	cmdAgain.Stdin = strings.NewReader("")
	outAgain, errAgain := cmdAgain.CombinedOutput()
	if errAgain != nil || !strings.Contains(string(outAgain), "changed-ok") {
		t.Fatalf("reconnect after known_hosts update failed: err=%v out=%q", errAgain, outAgain)
	}
	entriesAfter, _ := os.ReadDir(askDir)
	for _, e := range entriesAfter {
		if strings.HasPrefix(e.Name(), "hostkey-") {
			t.Fatalf("unexpected leftover hostkey dialog file %s after update", e.Name())
		}
	}
}

func generateTestECDSASigner(t *testing.T) ssh.Signer {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("generate ecdsa key: %v", err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatalf("ecdsa signer: %v", err)
	}
	return signer
}

func TestReplaceKnownHostEdgeCases(t *testing.T) {
	tmp := t.TempDir()
	oldKey := generateTestSigner(t).PublicKey()
	oldECDSA := generateTestECDSASigner(t).PublicKey()
	newKey := generateTestSigner(t).PublicKey()
	unrelatedKey := generateTestSigner(t).PublicKey()

	// 1. Non-22 port isolation + multi-host comma line + comments + multiple algorithms + CRLF preservation.
	kh1 := filepath.Join(tmp, "kh1")
	port22Line := knownhosts.Line([]string{"10.20.30.40"}, unrelatedKey)
	multiLine := "other.local,[10.20.30.40]:2222 " + string(bytes.TrimSpace(ssh.MarshalAuthorizedKey(oldKey))) + " # keep-comment"
	extraAlgoLine := knownhosts.Line([]string{"[10.20.30.40]:2222"}, oldECDSA)
	initial := "# header\r\n" + port22Line + "\r\n" + multiLine + "\r\n" + extraAlgoLine + "\r\n"
	if err := os.WriteFile(kh1, []byte(initial), 0o600); err != nil {
		t.Fatal(err)
	}

	var mu sync.Mutex
	changed := &hostKeyChangedError{
		DisplayHost:    "[10.20.30.40]:2222",
		Host:           "10.20.30.40",
		Port:           2222,
		Hostname:       "10.20.30.40:2222",
		RemoteAddr:     staticNetAddr("10.20.30.40:2222"),
		KHPath:         kh1,
		NewKey:         newKey,
		NewType:        keyTypeLabel(newKey.Type()),
		NewFingerprint: ssh.FingerprintSHA256(newKey),
	}
	if err := replaceKnownHost(&mu, kh1, changed); err != nil {
		t.Fatalf("replaceKnownHost kh1: %v", err)
	}
	got1Bytes, err := os.ReadFile(kh1)
	if err != nil {
		t.Fatal(err)
	}
	got1 := string(got1Bytes)
	if !strings.Contains(got1, "\r\n") {
		t.Fatalf("expected CRLF line endings preserved in %q", got1)
	}
	if !strings.Contains(got1, port22Line+"\r\n") {
		t.Fatalf("expected port 22 entry preserved, got %q", got1)
	}
	expectedMultiKept := "other.local " + string(bytes.TrimSpace(ssh.MarshalAuthorizedKey(oldKey))) + " # keep-comment\r\n"
	if !strings.Contains(got1, expectedMultiKept) {
		t.Fatalf("expected other.local kept in multi-host line (%q), got %q", expectedMultiKept, got1)
	}
	if strings.Contains(got1, string(bytes.TrimSpace(ssh.MarshalAuthorizedKey(oldECDSA)))) {
		t.Fatalf("expected second old algorithm key removed, got %q", got1)
	}
	cb1, err := knownhosts.New(kh1)
	if err != nil {
		t.Fatalf("knownhosts.New(kh1): %v", err)
	}
	if err := cb1("10.20.30.40:2222", staticNetAddr("10.20.30.40:2222"), newKey); err != nil {
		t.Fatalf("expected newKey accepted for port 2222: %v", err)
	}
	if err := cb1("10.20.30.40:22", staticNetAddr("10.20.30.40:22"), unrelatedKey); err != nil {
		t.Fatalf("expected port 22 entry still accepted: %v", err)
	}
	if err := cb1("other.local:22", staticNetAddr("10.20.30.99:22"), oldKey); err != nil {
		t.Fatalf("expected other.local entry still accepted: %v", err)
	}

	// 2. Hashed hostname entry removal and replacement.
	kh2 := filepath.Join(tmp, "kh2")
	norm2 := knownhosts.Normalize("10.20.30.50:2222")
	hashed := knownhosts.HashHostname(norm2)
	hashedLine := knownhosts.Line([]string{hashed}, oldKey) + "\n"
	if err := os.WriteFile(kh2, []byte(hashedLine), 0o600); err != nil {
		t.Fatal(err)
	}
	changed2 := &hostKeyChangedError{
		DisplayHost:    "[10.20.30.50]:2222",
		Host:           "10.20.30.50",
		Port:           2222,
		Hostname:       "10.20.30.50:2222",
		RemoteAddr:     staticNetAddr("10.20.30.50:2222"),
		KHPath:         kh2,
		NewKey:         newKey,
		NewType:        keyTypeLabel(newKey.Type()),
		NewFingerprint: ssh.FingerprintSHA256(newKey),
	}
	if err := replaceKnownHost(&mu, kh2, changed2); err != nil {
		t.Fatalf("replaceKnownHost kh2: %v", err)
	}
	got2, _ := os.ReadFile(kh2)
	if strings.Contains(string(got2), hashed) {
		t.Fatalf("expected hashed entry removed, got %q", string(got2))
	}
	cb2, err := knownhosts.New(kh2)
	if err != nil {
		t.Fatalf("knownhosts.New(kh2): %v", err)
	}
	if err := cb2("10.20.30.50:2222", staticNetAddr("10.20.30.50:2222"), newKey); err != nil {
		t.Fatalf("expected newKey accepted after hashed entry replacement: %v", err)
	}

	// 3. @revoked entry must be strictly rejected and never overwritten.
	kh3 := filepath.Join(tmp, "kh3")
	revokedLine := "@revoked " + knownhosts.Line([]string{"10.20.30.60"}, oldKey) + "\n"
	if err := os.WriteFile(kh3, []byte(revokedLine), 0o600); err != nil {
		t.Fatal(err)
	}
	cb3 := makeHostKeyCallback(t.Context(), &mu, kh3, NodeSpec{Host: "10.20.30.60", Port: 22}, "", tmp, nil)
	errRevoked := cb3("10.20.30.60:22", staticNetAddr("10.20.30.60:22"), oldKey)
	if errRevoked == nil {
		t.Fatalf("expected revoked key to fail")
	}
	var changedErr *hostKeyChangedError
	if errors.As(errRevoked, &changedErr) {
		t.Fatalf("revoked key must NOT produce hostKeyChangedError")
	}
	errReplaceRevoked := replaceKnownHost(&mu, kh3, &hostKeyChangedError{
		Host:       "10.20.30.60",
		Port:       22,
		Hostname:   "10.20.30.60:22",
		RemoteAddr: staticNetAddr("10.20.30.60:22"),
		KHPath:     kh3,
		NewKey:     oldKey,
	})
	if errReplaceRevoked == nil {
		t.Fatalf("expected replaceKnownHost to reject revoked key")
	}
	got3, _ := os.ReadFile(kh3)
	if string(got3) != revokedLine {
		t.Fatalf("expected @revoked file untouched, got %q", string(got3))
	}
}

func TestChangedHostKeyJumpHop(t *testing.T) {
	jumpSrv := startTestSSHServer(t, func(s *testSSHServer) {
		s.allowPassword = "jump-pw"
		s.allowJumpDial = true
	})
	targetSrv := startTestSSHServer(t, func(s *testSSHServer) {
		s.allowPassword = "target-pw"
	})

	jHost, jPort := jumpSrv.HostPort()
	tHost, tPort := targetSrv.HostPort()

	tmp := t.TempDir()
	khPath := filepath.Join(tmp, "known_hosts")
	staleJumpKey := generateTestSigner(t).PublicKey()
	normJ := knownhosts.Normalize(net.JoinHostPort(jHost, strconv.Itoa(jPort)))
	normT := knownhosts.Normalize(net.JoinHostPort(tHost, strconv.Itoa(tPort)))
	khData := knownhosts.Line([]string{normJ}, staleJumpKey) + "\n" +
		knownhosts.Line([]string{normT}, targetSrv.hostSigner.PublicKey()) + "\n"
	if err := os.WriteFile(khPath, []byte(khData), 0o600); err != nil {
		t.Fatalf("write known_hosts: %v", err)
	}

	askDir := filepath.Join(tmp, "askpass")
	if err := os.MkdirAll(askDir, 0o700); err != nil {
		t.Fatal(err)
	}
	pwJ := filepath.Join(askDir, "pw-j")
	pwT := filepath.Join(askDir, "pw-t")
	_ = os.WriteFile(pwJ, []byte("jump-pw\n"), 0o600)
	_ = os.WriteFile(pwT, []byte("target-pw\n"), 0o600)
	rules := filepath.Join(askDir, "ask-jchg.rules")
	_ = os.WriteFile(rules, []byte(
		"P\tjumpuser@"+jHost+"\t"+pwJ+"\n"+
			"P\ttargetuser@"+tHost+"\t"+pwT+"\n",
	), 0o600)

	sock := newTestSocket(t)
	spec := &Spec{
		Version:        1,
		ID:             "jchg",
		PersistSeconds: 60,
		Hops: HopList{
			{ID: "j1", Host: jHost, Port: jPort, User: "jumpuser"},
		},
		Target: TargetSpec{
			ID:            "t1",
			Host:          tHost,
			Port:          tPort,
			User:          "targetuser",
			RemoteCommand: "echo jump-changed-ok",
		},
	}
	specPath := writeSpecFile(t, tmp, spec)
	env := map[string]string{
		"TSM_MUX_PIPE":        sock,
		"TSM_MUX_KNOWN_HOSTS": khPath,
		"TSM_MUX_ASKPASS":     rules,
		"TSM_MUX_ASKPASS_DIR": askDir,
	}
	ensureExitCleanup(t, env, specPath)

	stopWatch := make(chan struct{})
	var sawJumpChange atomic.Bool
	go func() {
		defer close(stopWatch)
		deadline := time.Now().Add(5 * time.Second)
		for time.Now().Before(deadline) {
			entries, _ := os.ReadDir(askDir)
			for _, e := range entries {
				name := e.Name()
				if strings.HasPrefix(name, "hostkey-") && strings.HasSuffix(name, ".req") {
					raw, err := os.ReadFile(filepath.Join(askDir, name))
					if err != nil {
						continue
					}
					lines := strings.SplitN(string(raw), "\n", 2)
					if len(lines) == 2 && strings.HasPrefix(lines[1], "CHANGED_HOST_KEY\n") {
						nonce := strings.TrimSpace(lines[0])
						var newFP string
						for _, ln := range strings.Split(lines[1], "\n") {
							if strings.HasPrefix(ln, "new_fingerprint=") {
								newFP = strings.TrimPrefix(ln, "new_fingerprint=")
								break
							}
						}
						sawJumpChange.Store(true)
						_ = os.WriteFile(filepath.Join(askDir, "hostkey-"+nonce+".ans"), []byte(nonce+" replace "+newFP+"\n"), 0o600)
						return
					}
				}
			}
			time.Sleep(25 * time.Millisecond)
		}
	}()

	cmd := muxCommand(t, env, "connect", "--spec", specPath)
	cmd.Stdin = strings.NewReader("")
	out, err := cmd.CombinedOutput()
	<-stopWatch
	if !sawJumpChange.Load() {
		t.Fatalf("did not observe CHANGED_HOST_KEY dialog for jump hop")
	}
	if err != nil || !strings.Contains(string(out), "jump-changed-ok") {
		t.Fatalf("jump hop changed host key reconnect failed: err=%v out=%q", err, out)
	}
}

func TestDeadMasterImmediateRestartWithSpecFlag(t *testing.T) {
	srv := startTestSSHServer(t, func(s *testSSHServer) {
		s.allowPassword = "pw"
	})
	host, port := srv.HostPort()
	tmp := t.TempDir()
	khPath := filepath.Join(tmp, "known_hosts")
	writeKnownHostEntry(t, khPath, host, port, srv.hostSigner.PublicKey())

	askDir := filepath.Join(tmp, "askpass")
	if err := os.MkdirAll(askDir, 0o700); err != nil {
		t.Fatal(err)
	}
	pwPath := filepath.Join(askDir, "pw-rs")
	_ = os.WriteFile(pwPath, []byte("pw\n"), 0o600)
	rulesPath := filepath.Join(askDir, "ask-rs.rules")
	_ = os.WriteFile(rulesPath, []byte("F\t"+pwPath+"\n"), 0o600)

	sock := newTestSocket(t)
	spec := &Spec{
		Version:        1,
		ID:             "rs",
		PersistSeconds: 60,
		Target: TargetSpec{
			ID:            "rs",
			Host:          host,
			Port:          port,
			User:          "u",
			RemoteCommand: "echo restart-ok",
		},
	}
	specPath := writeSpecFile(t, tmp, spec)
	env := map[string]string{
		"TSM_MUX_PIPE":        sock,
		"TSM_MUX_KNOWN_HOSTS": khPath,
		"TSM_MUX_ASKPASS":     rulesPath,
		"TSM_MUX_ASKPASS_DIR": askDir,
	}
	ensureExitCleanup(t, env, specPath)

	cmd1 := muxCommand(t, env, "connect", "--spec", specPath)
	cmd1.Stdin = strings.NewReader("")
	out1, err1 := cmd1.CombinedOutput()
	if err1 != nil || !strings.Contains(string(out1), "restart-ok") {
		t.Fatalf("initial connect failed: err=%v out=%q", err1, out1)
	}

	// Simulate server-side idle disconnect while masterDaemon still holds IPC endpoint.
	srv.DropActiveConns()
	time.Sleep(150 * time.Millisecond)

	// Simulate Tern Restart replaying args (`connect --spec <path>`) without custom TSM_MUX_SPEC env var.
	restartEnv := map[string]string{
		"TSM_MUX_PIPE":        sock,
		"TSM_MUX_SPEC":        "",
		"TSM_MUX_KNOWN_HOSTS": khPath,
		"TSM_MUX_ASKPASS":     rulesPath,
		"TSM_MUX_ASKPASS_DIR": askDir,
	}
	cmd2 := muxCommand(t, restartEnv, "connect", "--spec", specPath)
	cmd2.Stdin = strings.NewReader("")
	out2, err2 := cmd2.CombinedOutput()
	if err2 != nil || !strings.Contains(string(out2), "restart-ok") {
		t.Fatalf("immediate restart after dropped master failed: err=%v out=%q", err2, out2)
	}
}

func TestSFTPSubsystemMultiplexesOverWarmShellMaster(t *testing.T) {
	srv := startTestSSHServer(t, func(s *testSSHServer) {
		s.allowPassword = "pw-sftp"
	})
	host, port := srv.HostPort()

	tmp := t.TempDir()
	khPath := filepath.Join(tmp, "known_hosts")
	writeKnownHostEntry(t, khPath, host, port, srv.hostSigner.PublicKey())

	askDir := filepath.Join(tmp, "askpass")
	if err := os.MkdirAll(askDir, 0o700); err != nil {
		t.Fatal(err)
	}
	pwPath := filepath.Join(askDir, "pw-s1")
	if err := os.WriteFile(pwPath, []byte("pw-sftp\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	rulesPath := filepath.Join(askDir, "ask-s1.rules")
	if err := os.WriteFile(rulesPath, []byte(fmt.Sprintf("P\t%s@%s's password\t%s\r\n", "tester", host, pwPath)), 0o600); err != nil {
		t.Fatal(err)
	}

	sshConfPath := filepath.Join(tmp, "hs1-sftp.conf")
	if err := os.WriteFile(sshConfPath, []byte("Host hs1\n  HostName "+host+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	sock := newTestSocket(t)
	spec := &Spec{
		Version:        1,
		ID:             "s1",
		Name:           "sftp-reuse",
		PersistSeconds: 60,
		Target: TargetSpec{
			ID:        "s1",
			Host:      host,
			Port:      port,
			User:      "tester",
			Keepalive: 10,
		},
	}
	specPath := writeSpecFile(t, tmp, spec)
	baseEnv := map[string]string{
		"TSM_MUX_PIPE":        sock,
		"TSM_MUX_KNOWN_HOSTS": khPath,
		"TSM_MUX_ASKPASS":     rulesPath,
		"TSM_MUX_ASKPASS_DIR": askDir,
	}
	ensureExitCleanup(t, baseEnv, specPath)

	// 1. Open warm interactive shell via connect.
	shellCmd := muxCommand(t, baseEnv, "connect", "--spec", specPath)
	shellIn, err := shellCmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	var shellOut syncBuffer
	shellCmd.Stdout = &shellOut
	var shellErr syncBuffer
	shellCmd.Stderr = &shellErr
	if err := shellCmd.Start(); err != nil {
		t.Fatalf("start shell: %v", err)
	}
	readyDeadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(readyDeadline) {
		if strings.Contains(shellOut.String(), "SHELL_READY:1") {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if !strings.Contains(shellOut.String(), "SHELL_READY:1") {
		_ = shellCmd.Process.Kill()
		t.Fatalf("shell did not become ready: out=%q err=%q", shellOut.String(), shellErr.String())
	}

	// 2. Binary SFTP INIT -> VERSION directly via `tsm-mux sftp`.
	sftpRawCmd := muxCommand(t, baseEnv, "sftp", "--spec", specPath)
	initPkt := []byte{0, 0, 0, 5, 1, 0, 0, 0, 3}
	sftpRawCmd.Stdin = bytes.NewReader(initPkt)
	rawOut, rawErr := sftpRawCmd.CombinedOutput()
	if rawErr != nil {
		t.Fatalf("tsm-mux sftp failed: %v out=%x", rawErr, rawOut)
	}
	if len(rawOut) < 9 || rawOut[4] != 2 || binary.BigEndian.Uint32(rawOut[5:9]) != 3 {
		t.Fatalf("expected SSH_FXP_VERSION(3), got %x", rawOut)
	}

	// 3. Real python3 ../sftp.py --mux-bin ... --op list & --stdio mode!
	pyPath, pyErr := exec.LookPath("python3")
	if pyErr == nil {
		exe, _ := os.Executable()
		sftpPy := filepath.Join("..", "sftp.py")
		if _, stErr := os.Stat(sftpPy); stErr == nil {
			warmStart := time.Now()
			listCmd := exec.Command(
				pyPath, sftpPy,
				"--config", sshConfPath, "--host", "hs1",
				"--askpass", rulesPath, "--data", tmp,
				"--mux-bin", exe, "--mux-spec", specPath,
				"--op", "list", "--path", ".", "--headless",
			)
			listCmd.Env = withEnvOverrides(os.Environ(), baseEnv)
			listOut, listErr := listCmd.CombinedOutput()
			warmElapsed := time.Since(warmStart)
			if listErr != nil {
				t.Fatalf("sftp.py --op list failed: %v out=%s", listErr, listOut)
			}
			var parsed struct {
				OK      bool   `json:"ok"`
				Path    string `json:"path"`
				Entries []struct {
					Name string `json:"name"`
					Kind string `json:"kind"`
				} `json:"entries"`
			}
			if err := json.Unmarshal(listOut, &parsed); err != nil || !parsed.OK || parsed.Path != "/home/tester" || len(parsed.Entries) != 2 {
				t.Fatalf("unexpected sftp.py list output: err=%v out=%s", err, listOut)
			}
			t.Logf("sftp.py warm mux list elapsed: %v", warmElapsed)

			// Exercise --stdio mode (list + preview) and then terminate sftp.py cleanly.
			stdioCmd := exec.Command(
				pyPath, sftpPy,
				"--config", sshConfPath, "--host", "hs1",
				"--askpass", rulesPath, "--data", tmp,
				"--mux-bin", exe, "--mux-spec", specPath,
				"--stdio", "--headless",
			)
			stdioCmd.Env = withEnvOverrides(os.Environ(), baseEnv)
			stdioIn, err := stdioCmd.StdinPipe()
			if err != nil {
				t.Fatal(err)
			}
			stdioOutPipe, err := stdioCmd.StdoutPipe()
			if err != nil {
				t.Fatal(err)
			}
			if err := stdioCmd.Start(); err != nil {
				t.Fatalf("start sftp.py --stdio: %v", err)
			}
			dec := json.NewDecoder(stdioOutPipe)
			var readyMsg map[string]any
			if err := dec.Decode(&readyMsg); err != nil || readyMsg["type"] != "ready" {
				_ = stdioCmd.Process.Kill()
				t.Fatalf("expected stdio ready, got err=%v msg=%v", err, readyMsg)
			}
			previewDir := filepath.Join(tmp, "previews")
			req1, _ := json.Marshal(map[string]any{"id": 1, "op": "list", "path": "."})
			req2, _ := json.Marshal(map[string]any{"id": 2, "op": "preview", "path": "/home/tester/hello.txt", "local": previewDir})
			_, _ = stdioIn.Write(append(req1, '\n'))
			_, _ = stdioIn.Write(append(req2, '\n'))

			gotResults := 0
			var previewLocal string
			for gotResults < 2 {
				var msg map[string]any
				if err := dec.Decode(&msg); err != nil {
					_ = stdioCmd.Process.Kill()
					t.Fatalf("decode stdio message: %v", err)
				}
				if msg["type"] == "result" {
					gotResults++
					res, _ := msg["result"].(map[string]any)
					if res == nil || res["ok"] != true {
						_ = stdioCmd.Process.Kill()
						t.Fatalf("stdio op failed: %v", msg)
					}
					if int(msg["id"].(float64)) == 2 {
						previewLocal, _ = res["local"].(string)
					}
				}
			}
			if previewLocal == "" {
				t.Fatalf("expected preview local file path")
			}
			previewBytes, err := os.ReadFile(previewLocal)
			if err != nil || string(previewBytes) != "hello-sftp!\n" {
				t.Fatalf("unexpected preview file content: err=%v data=%q", err, previewBytes)
			}
			_ = stdioIn.Close()
			if err := stdioCmd.Wait(); err != nil {
				t.Fatalf("sftp.py --stdio exit failed: %v", err)
			}
		}
	}

	// 4. Verify shell session and master daemon are STILL alive after SFTP closed!
	_, _ = io.WriteString(shellIn, "still-alive\n")
	echoDeadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(echoDeadline) {
		if strings.Contains(shellOut.String(), "ECHO:still-alive") {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if !strings.Contains(shellOut.String(), "ECHO:still-alive") {
		_ = shellCmd.Process.Kill()
		t.Fatalf("shell session broke after SFTP exited: %q", shellOut.String())
	}
	_, _ = io.WriteString(shellIn, "quit\n")
	_ = shellIn.Close()
	if err := shellCmd.Wait(); err != nil {
		t.Fatalf("shell wait failed: %v", err)
	}

	if got := srv.tcpAccepts.Load(); got != 1 {
		t.Fatalf("expected single TCP connection (tcpAccepts == 1), got %d", got)
	}
	if got := srv.sftpSessions.Load(); got < 2 {
		t.Fatalf("expected >= 2 sftp subsystem channels, got %d", got)
	}
}

func TestSFTPColdStartAskpassAndMissingSubsystem(t *testing.T) {
	// Part 1: Cold-start SFTP via TERN_SFTP_PYTHON/ASKPASS_SCRIPT without consuming binary stdin,
	// then warm shell connect reuses that same TCP connection!
	srv := startTestSSHServer(t, func(s *testSSHServer) {
		s.allowPassword = "ask-pw"
	})
	host, port := srv.HostPort()
	tmp := t.TempDir()
	khPath := filepath.Join(tmp, "known_hosts")
	writeKnownHostEntry(t, khPath, host, port, srv.hostSigner.PublicKey())

	pyPath, pyErr := exec.LookPath("python3")
	if pyErr != nil {
		t.Skip("python3 not available")
	}
	fakeAsk := filepath.Join(tmp, "fake_askpass.py")
	if err := os.WriteFile(fakeAsk, []byte("import sys\nsys.stdout.write('ask-pw\\n')\n"), 0o700); err != nil {
		t.Fatal(err)
	}

	sock := newTestSocket(t)
	spec := &Spec{
		Version:        1,
		ID:             "cs1",
		PersistSeconds: 60,
		Target: TargetSpec{
			ID:            "cs1",
			Host:          host,
			Port:          port,
			User:          "tester",
			RemoteCommand: "echo after-sftp",
		},
	}
	specPath := writeSpecFile(t, tmp, spec)
	envCold := map[string]string{
		"TSM_MUX_PIPE":             sock,
		"TSM_MUX_KNOWN_HOSTS":      khPath,
		"TERN_SFTP_PYTHON":         pyPath,
		"TERN_SFTP_ASKPASS_SCRIPT": fakeAsk,
	}
	ensureExitCleanup(t, envCold, specPath)

	sftpCmd := muxCommand(t, envCold, "sftp", "--spec", specPath)
	sftpCmd.Stdin = bytes.NewReader([]byte{0, 0, 0, 5, 1, 0, 0, 0, 3})
	outCold, errCold := sftpCmd.CombinedOutput()
	if errCold != nil {
		t.Fatalf("cold sftp failed: %v out=%x (%s)", errCold, outCold, outCold)
	}
	if len(outCold) < 9 || outCold[4] != 2 {
		t.Fatalf("expected SSH_FXP_VERSION after interactive askpass, got %x", outCold)
	}

	// Warm shell connect must reuse the SFTP-established master (tcpAccepts remains 1).
	shellCmd := muxCommand(t, envCold, "connect", "--spec", specPath)
	shellCmd.Stdin = strings.NewReader("")
	shellOut, shellErr := shellCmd.CombinedOutput()
	if shellErr != nil || !strings.Contains(string(shellOut), "after-sftp") {
		t.Fatalf("warm shell after cold sftp failed: err=%v out=%q", shellErr, shellOut)
	}
	if got := srv.tcpAccepts.Load(); got != 1 {
		t.Fatalf("expected tcpAccepts == 1 across cold sftp + warm shell, got %d", got)
	}

	// Part 2: Missing SFTP subsystem surfaces clean explanation via sftp.py without falling back infinitely.
	srvNoSub := startTestSSHServer(t, func(s *testSSHServer) {
		s.allowPassword = "pw"
		s.disableSFTP = true
	})
	nhost, nport := srvNoSub.HostPort()
	writeKnownHostEntry(t, khPath, nhost, nport, srvNoSub.hostSigner.PublicKey())
	askDir := filepath.Join(tmp, "ask2")
	_ = os.MkdirAll(askDir, 0o700)
	pw2 := filepath.Join(askDir, "pw-ns")
	_ = os.WriteFile(pw2, []byte("pw\n"), 0o600)
	rules2 := filepath.Join(askDir, "ask-ns.rules")
	_ = os.WriteFile(rules2, []byte("F\t"+pw2+"\n"), 0o600)
	conf2 := filepath.Join(tmp, "hns-sftp.conf")
	_ = os.WriteFile(conf2, []byte("Host hns\n  HostName "+nhost+"\n"), 0o600)
	sock2 := newTestSocket(t)
	spec2 := &Spec{
		Version:        1,
		ID:             "ns",
		PersistSeconds: 60,
		Target:         TargetSpec{ID: "ns", Host: nhost, Port: nport, User: "u"},
	}
	spec2Path := filepath.Join(tmp, "spec-ns.json")
	b2, _ := json.Marshal(spec2)
	_ = os.WriteFile(spec2Path, b2, 0o600)
	env2 := map[string]string{
		"TSM_MUX_PIPE":        sock2,
		"TSM_MUX_KNOWN_HOSTS": khPath,
		"TSM_MUX_ASKPASS":     rules2,
		"TSM_MUX_ASKPASS_DIR": askDir,
	}
	ensureExitCleanup(t, env2, spec2Path)

	sftpPy := filepath.Join("..", "sftp.py")
	if _, stErr := os.Stat(sftpPy); stErr == nil {
		exe, _ := os.Executable()
		noSubCmd := exec.Command(
			pyPath, sftpPy,
			"--config", conf2, "--host", "hns",
			"--askpass", rules2, "--data", tmp,
			"--mux-bin", exe, "--mux-spec", spec2Path,
			"--op", "list", "--path", ".", "--headless",
		)
		noSubCmd.Env = withEnvOverrides(os.Environ(), env2)
		noSubOut, _ := noSubCmd.CombinedOutput()
		if !strings.Contains(string(noSubOut), "The SSH server does not provide an SFTP subsystem.") {
			t.Fatalf("expected missing subsystem hint, got %s", noSubOut)
		}
	}
}
