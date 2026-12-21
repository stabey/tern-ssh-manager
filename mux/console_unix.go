//go:build !windows

package main

import (
	"fmt"
	"io"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"golang.org/x/term"
)

func enterRawMode() (restore func(), isTTY bool, err error) {
	fd := int(os.Stdin.Fd())
	if !term.IsTerminal(fd) {
		return func() {}, false, nil
	}
	oldState, err := term.MakeRaw(fd)
	if err != nil {
		return func() {}, true, err
	}
	return func() {
		_ = term.Restore(fd, oldState)
	}, true, nil
}

func getTermSize() (cols, rows int) {
	for _, f := range []*os.File{os.Stdout, os.Stdin, os.Stderr} {
		fd := int(f.Fd())
		if term.IsTerminal(fd) {
			if w, h, err := term.GetSize(fd); err == nil && w > 0 && h > 0 {
				return w, h
			}
		}
	}
	return 80, 24
}

func watchResize(stop <-chan struct{}, initialCols, initialRows int) <-chan ResizeMsg {
	ch := make(chan ResizeMsg, 4)
	sigCh := make(chan os.Signal, 4)
	signal.Notify(sigCh, syscall.SIGWINCH)

	go func() {
		defer signal.Stop(sigCh)
		defer close(ch)
		ticker := time.NewTicker(150 * time.Millisecond)
		defer ticker.Stop()
		prevCols, prevRows := initialCols, initialRows
		check := func() {
			c, r := getTermSize()
			if c != prevCols || r != prevRows {
				prevCols, prevRows = c, r
				select {
				case ch <- ResizeMsg{Cols: c, Rows: r}:
				case <-stop:
				}
			}
		}
		for {
			select {
			case <-stop:
				return
			case <-sigCh:
				check()
			case <-ticker.C:
				check()
			}
		}
	}()
	return ch
}

func promptTerminal(prompt string, echo bool) (string, error) {
	_, _ = fmt.Fprint(os.Stderr, prompt)
	fd := int(os.Stdin.Fd())
	if !echo && term.IsTerminal(fd) {
		pw, err := term.ReadPassword(fd)
		_, _ = fmt.Fprintln(os.Stderr)
		if err != nil {
			return "", err
		}
		return string(pw), nil
	}
	return readLineByteByByte(os.Stdin)
}

func readLineByteByByte(r io.Reader) (string, error) {
	var buf []byte
	var one [1]byte
	for {
		n, err := r.Read(one[:])
		if n > 0 {
			if one[0] == '\n' {
				break
			}
			buf = append(buf, one[0])
		}
		if err != nil {
			if err == io.EOF && len(buf) > 0 {
				break
			}
			return "", err
		}
	}
	return strings.TrimRight(string(buf), "\r\n"), nil
}
