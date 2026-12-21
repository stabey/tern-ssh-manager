//go:build windows

package main

import (
	"fmt"
	"io"
	"os"
	"strings"
	"time"

	"golang.org/x/sys/windows"
	"golang.org/x/term"
)

func enterRawMode() (restore func(), isTTY bool, err error) {
	inHandle := windows.Handle(os.Stdin.Fd())
	var oldIn uint32
	if err := windows.GetConsoleMode(inHandle, &oldIn); err != nil {
		// Non-console stdin (e.g. pipe in automated tests).
		return func() {}, false, nil
	}

	outHandle := windows.Handle(os.Stdout.Fd())
	var oldOut uint32
	hasOut := windows.GetConsoleMode(outHandle, &oldOut) == nil

	errHandle := windows.Handle(os.Stderr.Fd())
	var oldErr uint32
	hasErr := windows.GetConsoleMode(errHandle, &oldErr) == nil

	newIn := (oldIn &^ (windows.ENABLE_ECHO_INPUT | windows.ENABLE_LINE_INPUT | windows.ENABLE_PROCESSED_INPUT)) | windows.ENABLE_VIRTUAL_TERMINAL_INPUT
	if err := windows.SetConsoleMode(inHandle, newIn); err != nil {
		return func() {}, true, err
	}
	if hasOut {
		_ = windows.SetConsoleMode(outHandle, oldOut|windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING)
	}
	if hasErr {
		_ = windows.SetConsoleMode(errHandle, oldErr|windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING)
	}

	restore = func() {
		_ = windows.SetConsoleMode(inHandle, oldIn)
		if hasOut {
			_ = windows.SetConsoleMode(outHandle, oldOut)
		}
		if hasErr {
			_ = windows.SetConsoleMode(errHandle, oldErr)
		}
	}
	return restore, true, nil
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
	go func() {
		defer close(ch)
		ticker := time.NewTicker(150 * time.Millisecond)
		defer ticker.Stop()
		prevCols, prevRows := initialCols, initialRows
		for {
			select {
			case <-stop:
				return
			case <-ticker.C:
				c, r := getTermSize()
				if c != prevCols || r != prevRows {
					prevCols, prevRows = c, r
					select {
					case ch <- ResizeMsg{Cols: c, Rows: r}:
					case <-stop:
						return
					}
				}
			}
		}
	}()
	return ch
}

func promptTerminal(prompt string, echo bool) (string, error) {
	shown := strings.ReplaceAll(strings.ReplaceAll(prompt, "\r\n", "\n"), "\n", "\r\n")
	_, _ = fmt.Fprint(os.Stderr, shown)
	fd := int(os.Stdin.Fd())
	if !echo && term.IsTerminal(fd) {
		pw, err := term.ReadPassword(fd)
		_, _ = fmt.Fprint(os.Stderr, "\r\n")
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
