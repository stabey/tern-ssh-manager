package main

import (
	"os"
	"strings"
)

// ResolveEndpoint returns the IPC endpoint for spec unless an explicit override is supplied.
func ResolveEndpoint(spec *Spec, pipeOverride string) string {
	if p := strings.TrimSpace(pipeOverride); p != "" {
		return p
	}
	if p := strings.TrimSpace(os.Getenv("TSM_MUX_PIPE")); p != "" {
		return p
	}
	return deterministicEndpoint(spec.EndpointHash())
}

func sanitizeUsername(name string) string {
	if name == "" {
		return "user"
	}
	var b strings.Builder
	b.Grow(len(name))
	for i := 0; i < len(name) && b.Len() < 32; i++ {
		c := name[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' {
			b.WriteByte(c)
		} else {
			b.WriteByte('_')
		}
	}
	if b.Len() == 0 {
		return "user"
	}
	return b.String()
}
