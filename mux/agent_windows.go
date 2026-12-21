//go:build windows

package main

import (
	"net"
	"os"
	"strings"
	"time"

	"github.com/Microsoft/go-winio"
)

func dialSSHAgent() (net.Conn, error) {
	timeout := 2 * time.Second
	if sock := strings.TrimSpace(os.Getenv("SSH_AUTH_SOCK")); sock != "" {
		if strings.HasPrefix(strings.ToLower(sock), `\\.\pipe\`) {
			return winio.DialPipe(sock, &timeout)
		}
		if c, err := net.DialTimeout("unix", sock, timeout); err == nil {
			return c, nil
		}
	}
	return winio.DialPipe(`\\.\pipe\openssh-ssh-agent`, &timeout)
}
