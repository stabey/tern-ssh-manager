package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"os/user"
	"runtime"
	"strings"
)

// StringList unmarshals a JSON string array, null, or empty object ({}) as []string.
// Luau's tern.json.encode may serialize an empty Lua table {} as {} instead of [].
type StringList []string

func (s *StringList) UnmarshalJSON(data []byte) error {
	trimmed := bytes.TrimSpace(data)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) || bytes.Equal(trimmed, []byte("{}")) {
		*s = nil
		return nil
	}
	var out []string
	if err := json.Unmarshal(trimmed, &out); err != nil {
		return err
	}
	*s = out
	return nil
}

// HopList unmarshals a JSON hop array, null, or empty object ({}) as []HopSpec.
type HopList []HopSpec

func (h *HopList) UnmarshalJSON(data []byte) error {
	trimmed := bytes.TrimSpace(data)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) || bytes.Equal(trimmed, []byte("{}")) {
		*h = nil
		return nil
	}
	var out []HopSpec
	if err := json.Unmarshal(trimmed, &out); err != nil {
		return err
	}
	*h = out
	return nil
}

// Spec describes a multiplexed SSH target and optional ProxyJump hop chain.
type Spec struct {
	Version        int        `json:"version"`
	ID             string     `json:"id"`
	Name           string     `json:"name"`
	PersistSeconds int        `json:"persistSeconds"`
	Hops           HopList    `json:"hops"`
	Target         TargetSpec `json:"target"`
}

// HopSpec describes a single jump host in the ProxyJump chain.
type HopSpec struct {
	ID        string `json:"id"`
	Host      string `json:"host"`
	Port      int    `json:"port"`
	User      string `json:"user"`
	Identity  string `json:"identity"`
	Agent     bool   `json:"agent"`
	AcceptNew bool   `json:"acceptNew"`
	Keepalive int    `json:"keepalive"`
}

// TargetSpec describes the final SSH destination and per-session/forward options.
type TargetSpec struct {
	ID              string     `json:"id"`
	Host            string     `json:"host"`
	Port            int        `json:"port"`
	User            string     `json:"user"`
	Identity        string     `json:"identity"`
	Agent           bool       `json:"agent"`
	AcceptNew       bool       `json:"acceptNew"`
	Keepalive       int        `json:"keepalive"`
	RemoteCommand   string     `json:"remoteCommand"`
	Env             StringList `json:"env"`
	LocalForwards   StringList `json:"localForwards"`
	RemoteForwards  StringList `json:"remoteForwards"`
	DynamicForwards StringList `json:"dynamicForwards"`
}

// NodeSpec captures connection and authentication fields shared by hops and target.
type NodeSpec struct {
	ID        string
	Host      string
	Port      int
	User      string
	Identity  string
	Agent     bool
	AcceptNew bool
	Keepalive int
}

// LoadSpec reads and normalizes a mux spec JSON file from path.
func LoadSpec(path string) (*Spec, error) {
	if strings.TrimSpace(path) == "" {
		return nil, fmt.Errorf("missing spec path (set TSM_MUX_SPEC or --spec)")
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read spec %s: %w", path, err)
	}
	var spec Spec
	if err := json.Unmarshal(data, &spec); err != nil {
		return nil, fmt.Errorf("parse spec %s: %w", path, err)
	}
	spec.Normalize()
	if spec.Target.Host == "" {
		return nil, fmt.Errorf("spec %s: missing target host", path)
	}
	for i, hop := range spec.Hops {
		if hop.Host == "" {
			return nil, fmt.Errorf("spec %s: hop %d missing host", path, i)
		}
	}
	return &spec, nil
}

// Normalize fills default ports, persistSeconds, and username fallbacks.
func (s *Spec) Normalize() {
	if s.PersistSeconds <= 0 {
		s.PersistSeconds = 600
	}
	fallbackUser := defaultUsername()
	for i := range s.Hops {
		s.Hops[i].Host = cleanHost(s.Hops[i].Host)
		if s.Hops[i].Port <= 0 {
			s.Hops[i].Port = 22
		}
		if s.Hops[i].User == "" {
			s.Hops[i].User = fallbackUser
		}
	}
	s.Target.Host = cleanHost(s.Target.Host)
	if s.Target.Port <= 0 {
		s.Target.Port = 22
	}
	if s.Target.User == "" {
		s.Target.User = fallbackUser
	}
}

// Nodes returns the ordered connection chain [hops..., target].
func (s *Spec) Nodes() []NodeSpec {
	nodes := make([]NodeSpec, 0, len(s.Hops)+1)
	for _, h := range s.Hops {
		nodes = append(nodes, NodeSpec(h))
	}
	nodes = append(nodes, NodeSpec{
		ID:        s.Target.ID,
		Host:      s.Target.Host,
		Port:      s.Target.Port,
		User:      s.Target.User,
		Identity:  s.Target.Identity,
		Agent:     s.Target.Agent,
		AcceptNew: s.Target.AcceptNew,
		Keepalive: s.Target.Keepalive,
	})
	return nodes
}

type canonicalTarget struct {
	ID              string   `json:"id"`
	Host            string   `json:"host"`
	Port            int      `json:"port"`
	User            string   `json:"user"`
	Identity        string   `json:"identity"`
	Agent           bool     `json:"agent"`
	AcceptNew       bool     `json:"acceptNew"`
	Keepalive       int      `json:"keepalive"`
	LocalForwards   []string `json:"localForwards"`
	RemoteForwards  []string `json:"remoteForwards"`
	DynamicForwards []string `json:"dynamicForwards"`
}

type canonicalSpecKey struct {
	Hops   []HopSpec       `json:"hops"`
	Target canonicalTarget `json:"target"`
}

// EndpointHash returns the 24-hex-char SHA-256 hash of canonical {hops, target}
// excluding per-session remoteCommand and env.
func (s *Spec) EndpointHash() string {
	hops := make([]HopSpec, len(s.Hops))
	copy(hops, s.Hops)
	nonNil := func(xs []string) []string {
		if xs == nil {
			return []string{}
		}
		cp := make([]string, len(xs))
		copy(cp, xs)
		return cp
	}
	key := canonicalSpecKey{
		Hops: hops,
		Target: canonicalTarget{
			ID:              s.Target.ID,
			Host:            s.Target.Host,
			Port:            s.Target.Port,
			User:            s.Target.User,
			Identity:        s.Target.Identity,
			Agent:           s.Target.Agent,
			AcceptNew:       s.Target.AcceptNew,
			Keepalive:       s.Target.Keepalive,
			LocalForwards:   nonNil(s.Target.LocalForwards),
			RemoteForwards:  nonNil(s.Target.RemoteForwards),
			DynamicForwards: nonNil(s.Target.DynamicForwards),
		},
	}
	raw, _ := json.Marshal(key)
	sum := sha256.Sum256(raw)
	return hex.EncodeToString(sum[:])[:24]
}

func cleanHost(host string) string {
	h := strings.TrimSpace(host)
	if strings.HasPrefix(h, "[") && strings.HasSuffix(h, "]") && len(h) > 2 {
		return h[1 : len(h)-1]
	}
	return h
}

func defaultUsername() string {
	if runtime.GOOS == "windows" {
		if u := strings.TrimSpace(os.Getenv("USERNAME")); u != "" {
			return u
		}
		if u := strings.TrimSpace(os.Getenv("USER")); u != "" {
			return u
		}
	} else {
		if u := strings.TrimSpace(os.Getenv("USER")); u != "" {
			return u
		}
		if u := strings.TrimSpace(os.Getenv("USERNAME")); u != "" {
			return u
		}
	}
	if cur, err := user.Current(); err == nil && cur.Username != "" {
		// On Windows, cur.Username may be DOMAIN\user; strip domain prefix.
		if idx := strings.LastIndexAny(cur.Username, `\/`); idx >= 0 && idx+1 < len(cur.Username) {
			return cur.Username[idx+1:]
		}
		return cur.Username
	}
	return ""
}
