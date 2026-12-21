package main

import (
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
)

const maxFrameSize = 16 * 1024 * 1024

// IPC wire frame message types: [1-byte type][4-byte big-endian len][payload].
const (
	// Client -> Daemon
	MsgInitAuth    byte = 1
	MsgAuthReply   byte = 2
	MsgOpenSession byte = 3
	MsgStdinData   byte = 4
	MsgResize      byte = 5
	MsgCloseStdin  byte = 6
	MsgSignal      byte = 7
	MsgCheck       byte = 8
	MsgExit        byte = 9

	// Daemon -> Client
	MsgAuthPrompt byte = 101
	MsgReady      byte = 102
	MsgStdoutData byte = 103
	MsgStderrData byte = 104
	MsgExitStatus byte = 105
	MsgError      byte = 106
	MsgCheckReply byte = 107
)

type AuthPromptMsg struct {
	Prompt string `json:"prompt"`
	Echo   bool   `json:"echo"`
}

type AuthReplyMsg struct {
	Answer string `json:"answer"`
	Cancel bool   `json:"cancel,omitempty"`
}

type OpenSessionMsg struct {
	Cols          int      `json:"cols"`
	Rows          int      `json:"rows"`
	Term          string   `json:"term"`
	Env           []string `json:"env"`
	RemoteCommand string   `json:"remoteCommand"`
	Subsystem     string   `json:"subsystem,omitempty"`
}

type ResizeMsg struct {
	Cols int `json:"cols"`
	Rows int `json:"rows"`
}

type SignalMsg struct {
	Name string `json:"name"`
}

type ExitStatusMsg struct {
	Code int `json:"code"`
}

type ErrorMsg struct {
	Message string `json:"message"`
}

type CheckReplyMsg struct {
	PID      int `json:"pid"`
	Sessions int `json:"sessions"`
}

// WriteFrame writes one framed packet to w.
func WriteFrame(w io.Writer, msgType byte, payload []byte) error {
	if len(payload) > maxFrameSize {
		return fmt.Errorf("frame payload too large (%d bytes)", len(payload))
	}
	var hdr [5]byte
	hdr[0] = msgType
	binary.BigEndian.PutUint32(hdr[1:5], uint32(len(payload)))
	if err := writeAll(w, hdr[:]); err != nil {
		return err
	}
	if len(payload) > 0 {
		return writeAll(w, payload)
	}
	return nil
}

// WriteJSONFrame marshals v as JSON and writes it as a frame.
func WriteJSONFrame(w io.Writer, msgType byte, v any) error {
	if v == nil {
		return WriteFrame(w, msgType, nil)
	}
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return WriteFrame(w, msgType, b)
}

// ReadFrame reads one framed packet from r.
func ReadFrame(r io.Reader) (byte, []byte, error) {
	var hdr [5]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return 0, nil, err
	}
	msgType := hdr[0]
	n := binary.BigEndian.Uint32(hdr[1:5])
	if n > maxFrameSize {
		return 0, nil, fmt.Errorf("incoming frame too large (%d bytes)", n)
	}
	if n == 0 {
		return msgType, nil, nil
	}
	buf := make([]byte, n)
	if _, err := io.ReadFull(r, buf); err != nil {
		return 0, nil, err
	}
	return msgType, buf, nil
}

func writeAll(w io.Writer, data []byte) error {
	for len(data) > 0 {
		n, err := w.Write(data)
		if err != nil {
			return err
		}
		if n == 0 {
			return io.ErrShortWrite
		}
		data = data[n:]
	}
	return nil
}
