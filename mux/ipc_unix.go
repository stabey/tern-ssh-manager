//go:build !windows

package main

import (
	"fmt"
	"net"
	"os"
	"path/filepath"
	"syscall"
	"time"
)

func deterministicEndpoint(hash24 string) string {
	dir := os.TempDir()
	if len(dir) > 60 {
		dir = "/tmp"
	}
	name := fmt.Sprintf("tsm-%d-%s.sock", os.Getuid(), hash24)
	full := filepath.Join(dir, name)
	if len(full) >= 100 {
		full = filepath.Join("/tmp", name)
	}
	return full
}

type ipcServer struct {
	listener net.Listener
	sockPath string
	lockFile *os.File
}

func (s *ipcServer) Accept() (net.Conn, error) {
	return s.listener.Accept()
}

func (s *ipcServer) Close() error {
	err := s.listener.Close()
	_ = os.Remove(s.sockPath)
	if s.lockFile != nil {
		_ = syscall.Flock(int(s.lockFile.Fd()), syscall.LOCK_UN)
		_ = s.lockFile.Close()
		_ = os.Remove(s.sockPath + ".lock")
	}
	return err
}

func listenEndpoint(endpoint string) (*ipcServer, error) {
	if err := os.MkdirAll(filepath.Dir(endpoint), 0o700); err != nil {
		return nil, err
	}
	lockPath := endpoint + ".lock"
	lockFile, err := os.OpenFile(lockPath, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, fmt.Errorf("open ipc lock %s: %w", lockPath, err)
	}
	if err := syscall.Flock(int(lockFile.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		_ = lockFile.Close()
		return nil, fmt.Errorf("ipc endpoint already active: %w", err)
	}

	// Exclusive lock held: safe to remove stale socket left by an earlier crash.
	_ = os.Remove(endpoint)
	ln, err := net.Listen("unix", endpoint)
	if err != nil {
		_ = syscall.Flock(int(lockFile.Fd()), syscall.LOCK_UN)
		_ = lockFile.Close()
		return nil, err
	}
	_ = os.Chmod(endpoint, 0o600)
	return &ipcServer{
		listener: ln,
		sockPath: endpoint,
		lockFile: lockFile,
	}, nil
}

func dialEndpoint(endpoint string, timeout time.Duration) (net.Conn, error) {
	return net.DialTimeout("unix", endpoint, timeout)
}
