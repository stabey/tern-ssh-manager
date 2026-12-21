package main

import (
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
)

type forwardManager struct {
	mu        sync.Mutex
	listeners []net.Listener
	closed    bool
}

func (fm *forwardManager) addListener(ln net.Listener) {
	fm.mu.Lock()
	defer fm.mu.Unlock()
	if fm.closed {
		_ = ln.Close()
		return
	}
	fm.listeners = append(fm.listeners, ln)
}

func (fm *forwardManager) Close() {
	fm.mu.Lock()
	fm.closed = true
	lns := fm.listeners
	fm.listeners = nil
	fm.mu.Unlock()
	for _, ln := range lns {
		_ = ln.Close()
	}
}

func startForwards(client *ssh.Client, target TargetSpec) (*forwardManager, []string) {
	fm := &forwardManager{}
	var warnings []string

	for _, raw := range target.LocalForwards {
		bindAddr, destAddr, err := parsePortPairForward(raw)
		if err != nil {
			warnings = append(warnings, fmt.Sprintf("local forward %q: %v", raw, err))
			continue
		}
		ln, err := net.Listen("tcp", bindAddr)
		if err != nil {
			warnings = append(warnings, fmt.Sprintf("local forward %q listen: %v", raw, err))
			continue
		}
		fm.addListener(ln)
		go serveLocalForward(ln, client, destAddr)
	}

	for _, raw := range target.RemoteForwards {
		bindAddr, destAddr, err := parsePortPairForward(raw)
		if err != nil {
			warnings = append(warnings, fmt.Sprintf("remote forward %q: %v", raw, err))
			continue
		}
		ln, err := client.Listen("tcp", bindAddr)
		if err != nil {
			warnings = append(warnings, fmt.Sprintf("remote forward %q listen: %v", raw, err))
			continue
		}
		fm.addListener(ln)
		go serveRemoteForward(ln, destAddr)
	}

	for _, raw := range target.DynamicForwards {
		bindAddr, err := parseBindSpec(raw)
		if err != nil {
			warnings = append(warnings, fmt.Sprintf("dynamic forward %q: %v", raw, err))
			continue
		}
		ln, err := net.Listen("tcp", bindAddr)
		if err != nil {
			warnings = append(warnings, fmt.Sprintf("dynamic forward %q listen: %v", raw, err))
			continue
		}
		fm.addListener(ln)
		go serveDynamicForward(ln, client)
	}

	return fm, warnings
}

func parsePortPairForward(spec string) (bindAddr, destAddr string, err error) {
	fields := strings.Fields(strings.TrimSpace(spec))
	if len(fields) != 2 {
		return "", "", fmt.Errorf("expected '<[bind_addr:]port> <host:hostport>'")
	}
	bindAddr, err = parseBindSpec(fields[0])
	if err != nil {
		return "", "", err
	}
	host, port, err := net.SplitHostPort(fields[1])
	if err != nil || host == "" || port == "" {
		return "", "", fmt.Errorf("invalid destination %q", fields[1])
	}
	return bindAddr, net.JoinHostPort(host, port), nil
}

func parseBindSpec(spec string) (string, error) {
	s := strings.TrimSpace(spec)
	if s == "" {
		return "", fmt.Errorf("empty bind address")
	}
	if !strings.Contains(s, ":") {
		if _, err := strconv.Atoi(s); err != nil {
			return "", fmt.Errorf("invalid port %q", s)
		}
		return net.JoinHostPort("127.0.0.1", s), nil
	}
	host, port, err := net.SplitHostPort(s)
	if err != nil {
		return "", fmt.Errorf("invalid bind spec %q: %w", s, err)
	}
	if host == "" || host == "*" {
		host = "0.0.0.0"
	}
	return net.JoinHostPort(host, port), nil
}

func dialRemoteWithTimeout(client *ssh.Client, network, addr string, timeout time.Duration) (net.Conn, error) {
	type res struct {
		c   net.Conn
		err error
	}
	ch := make(chan res, 1)
	go func() {
		c, err := client.Dial(network, addr)
		ch <- res{c: c, err: err}
	}()
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case r := <-ch:
		return r.c, r.err
	case <-timer.C:
		go func() {
			r := <-ch
			if r.c != nil {
				_ = r.c.Close()
			}
		}()
		return nil, fmt.Errorf("dial %s timed out", addr)
	}
}

func serveLocalForward(ln net.Listener, client *ssh.Client, destAddr string) {
	for {
		localConn, err := ln.Accept()
		if err != nil {
			return
		}
		go func(c net.Conn) {
			remoteConn, err := dialRemoteWithTimeout(client, "tcp", destAddr, 15*time.Second)
			if err != nil {
				_ = c.Close()
				return
			}
			pipeConns(c, remoteConn)
		}(localConn)
	}
}

func serveRemoteForward(ln net.Listener, destAddr string) {
	for {
		remoteConn, err := ln.Accept()
		if err != nil {
			return
		}
		go func(c net.Conn) {
			localConn, err := net.DialTimeout("tcp", destAddr, 15*time.Second)
			if err != nil {
				_ = c.Close()
				return
			}
			pipeConns(c, localConn)
		}(remoteConn)
	}
}

func serveDynamicForward(ln net.Listener, client *ssh.Client) {
	for {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		go handleSOCKS5(c, client)
	}
}

func handleSOCKS5(c net.Conn, client *ssh.Client) {
	defer func() {
		if c != nil {
			_ = c.Close()
		}
	}()

	_ = c.SetDeadline(time.Now().Add(30 * time.Second))

	// 1. Version + auth method negotiation.
	var hdr [2]byte
	if _, err := io.ReadFull(c, hdr[:]); err != nil || hdr[0] != 5 {
		return
	}
	methods := make([]byte, hdr[1])
	if _, err := io.ReadFull(c, methods); err != nil {
		return
	}
	hasNoAuth := false
	for _, m := range methods {
		if m == 0x00 {
			hasNoAuth = true
			break
		}
	}
	if !hasNoAuth {
		_, _ = c.Write([]byte{0x05, 0xFF})
		return
	}
	if _, err := c.Write([]byte{0x05, 0x00}); err != nil {
		return
	}

	// 2. Request header: VER, CMD, RSV, ATYP.
	var req [4]byte
	if _, err := io.ReadFull(c, req[:]); err != nil || req[0] != 5 {
		return
	}
	if req[1] != 0x01 { // Only CONNECT is supported.
		_, _ = c.Write([]byte{0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}

	var host string
	switch req[3] {
	case 0x01: // IPv4
		var ip [4]byte
		if _, err := io.ReadFull(c, ip[:]); err != nil {
			return
		}
		host = net.IP(ip[:]).String()
	case 0x03: // Domain name
		var l [1]byte
		if _, err := io.ReadFull(c, l[:]); err != nil {
			return
		}
		dom := make([]byte, l[0])
		if _, err := io.ReadFull(c, dom); err != nil {
			return
		}
		host = string(dom)
	case 0x04: // IPv6
		var ip [16]byte
		if _, err := io.ReadFull(c, ip[:]); err != nil {
			return
		}
		host = net.IP(ip[:]).String()
	default:
		_, _ = c.Write([]byte{0x05, 0x08, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}

	var portBuf [2]byte
	if _, err := io.ReadFull(c, portBuf[:]); err != nil {
		return
	}
	port := binary.BigEndian.Uint16(portBuf[:])
	_ = c.SetDeadline(time.Time{})

	destAddr := net.JoinHostPort(host, strconv.Itoa(int(port)))
	remoteConn, err := dialRemoteWithTimeout(client, "tcp", destAddr, 15*time.Second)
	if err != nil {
		_, _ = c.Write([]byte{0x05, 0x04, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}

	if _, err := c.Write([]byte{0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0}); err != nil {
		_ = remoteConn.Close()
		return
	}

	localConn := c
	c = nil // ownership transferred to pipeConns
	pipeConns(localConn, remoteConn)
}

func pipeConns(a, b io.ReadWriteCloser) {
	var wg sync.WaitGroup
	wg.Add(2)
	copyOne := func(dst, src io.ReadWriteCloser) {
		defer wg.Done()
		_, _ = io.Copy(dst, src)
		if cw, ok := dst.(interface{ CloseWrite() error }); ok {
			_ = cw.CloseWrite()
		} else {
			_ = dst.Close()
		}
	}
	go copyOne(a, b)
	go copyOne(b, a)
	wg.Wait()
	_ = a.Close()
	_ = b.Close()
}
