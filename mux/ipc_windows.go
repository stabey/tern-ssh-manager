//go:build windows

package main

import (
	"fmt"
	"net"
	"strings"
	"time"

	"github.com/Microsoft/go-winio"
	"golang.org/x/sys/windows"
)

func deterministicEndpoint(hash24 string) string {
	user := sanitizeUsername(defaultUsername())
	return `\\.\pipe\tsm-mux-` + user + `-` + hash24
}

type ipcServer struct {
	listener net.Listener
}

func (s *ipcServer) Accept() (net.Conn, error) {
	return s.listener.Accept()
}

func (s *ipcServer) Close() error {
	return s.listener.Close()
}

func currentUserPipeSDDL() (string, error) {
	tu, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		return "", fmt.Errorf("get token user SID: %w", err)
	}
	return fmt.Sprintf("D:P(A;;GA;;;%s)", tu.User.Sid.String()), nil
}

func listenEndpoint(endpoint string) (*ipcServer, error) {
	if !strings.HasPrefix(strings.ToLower(endpoint), `\\.\pipe\`) {
		endpoint = `\\.\pipe\` + strings.TrimLeft(endpoint, `\/`)
	}
	sddl, err := currentUserPipeSDDL()
	if err != nil {
		return nil, err
	}
	ln, err := winio.ListenPipe(endpoint, &winio.PipeConfig{
		SecurityDescriptor: sddl,
		InputBufferSize:    65536,
		OutputBufferSize:   65536,
	})
	if err != nil {
		return nil, err
	}
	return &ipcServer{listener: ln}, nil
}

func dialEndpoint(endpoint string, timeout time.Duration) (net.Conn, error) {
	if !strings.HasPrefix(strings.ToLower(endpoint), `\\.\pipe\`) {
		endpoint = `\\.\pipe\` + strings.TrimLeft(endpoint, `\/`)
	}
	return winio.DialPipe(endpoint, &timeout)
}
