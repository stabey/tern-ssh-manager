package main

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/agent"
)

type askpassRule struct {
	kind   string // "P" or "F"
	needle string
	pwPath string
}

func parseAskpassRules(rulesPath string) ([]askpassRule, string) {
	if strings.TrimSpace(rulesPath) == "" {
		return nil, ""
	}
	raw, err := os.ReadFile(rulesPath)
	if err != nil {
		return nil, ""
	}
	var rules []askpassRule
	var fallback string
	for _, line := range strings.Split(string(raw), "\n") {
		line = strings.TrimRight(line, "\r")
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		parts := strings.Split(line, "\t")
		if len(parts) == 3 && parts[0] == "P" {
			rules = append(rules, askpassRule{
				kind:   "P",
				needle: parts[1],
				pwPath: parts[2],
			})
		} else if len(parts) == 2 && parts[0] == "F" {
			fallback = parts[1]
		}
	}
	return rules, fallback
}

func lookupSavedPassword(rulesPath, user, host, promptText string, isSolo bool) (string, bool) {
	rules, fallback := parseAskpassRules(rulesPath)
	if len(rules) == 0 && (!isSolo || fallback == "") {
		return "", false
	}

	lowUser := strings.ToLower(user)
	lowHost := strings.ToLower(host)
	who := lowUser + "@" + lowHost
	pwPrompt := who + "'s password:"
	kbdPrefix := "(" + who + ") "
	lowPrompt := strings.ToLower(promptText)

	for _, r := range rules {
		needle := strings.ToLower(r.needle)
		if needle == "" {
			continue
		}
		matched := strings.HasPrefix(pwPrompt, needle) ||
			strings.HasPrefix(kbdPrefix, needle) ||
			needle == who ||
			needle == lowHost ||
			(lowPrompt != "" && (strings.HasPrefix(lowPrompt, needle) || strings.HasPrefix(kbdPrefix+lowPrompt, needle)))
		if !matched {
			continue
		}
		if pw, ok := readPasswordFile(r.pwPath); ok {
			return pw, true
		}
	}

	if isSolo && fallback != "" {
		if pw, ok := readPasswordFile(fallback); ok {
			return pw, true
		}
	}
	return "", false
}

func readPasswordFile(path string) (string, bool) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", false
	}
	pw := strings.TrimRight(string(data), "\r\n")
	if pw == "" {
		return "", false
	}
	return pw, true
}

func buildNodeAuthCallback(
	ctx context.Context,
	node NodeSpec,
	askpassPath string,
	isSolo bool,
	prompter Prompter,
) (func(*ssh.ClientAuthContext) (ssh.AuthMethod, error), func()) {
	var closers []func()
	cleanup := func() {
		for _, fn := range closers {
			fn()
		}
	}

	var pubkeyMethod ssh.AuthMethod
	if node.Identity != "" {
		pubkeyMethod = ssh.PublicKeysCallback(func() ([]ssh.Signer, error) {
			keyPath := expandHomePath(node.Identity)
			keyBytes, err := os.ReadFile(keyPath)
			if err != nil {
				return nil, nil
			}
			signer, err := ssh.ParsePrivateKey(keyBytes)
			if err == nil {
				return []ssh.Signer{signer}, nil
			}
			var pme *ssh.PassphraseMissingError
			if !errors.As(err, &pme) || prompter == nil {
				return nil, nil
			}
			for attempt := 0; attempt < 3; attempt++ {
				if ctx.Err() != nil {
					return nil, ctx.Err()
				}
				pass, pErr := prompter.Prompt(ctx, fmt.Sprintf("Enter passphrase for key '%s': ", node.Identity), false)
				if pErr != nil {
					return nil, pErr
				}
				signer, err = ssh.ParsePrivateKeyWithPassphrase(keyBytes, []byte(pass))
				if err == nil {
					return []ssh.Signer{signer}, nil
				}
			}
			return nil, nil
		})
	} else {
		var agentConn net.Conn
		if c, err := dialSSHAgent(); err == nil {
			agentConn = c
			closers = append(closers, func() { _ = c.Close() })
		}
		pubkeyMethod = ssh.PublicKeysCallback(func() ([]ssh.Signer, error) {
			var signers []ssh.Signer
			if agentConn != nil {
				if agSigners, err := agent.NewClient(agentConn).Signers(); err == nil {
					signers = append(signers, agSigners...)
				}
			}
			home := userHomeDir()
			if home != "" {
				for _, name := range []string{"id_ed25519", "id_ecdsa", "id_rsa"} {
					p := filepath.Join(home, ".ssh", name)
					if keyBytes, err := os.ReadFile(p); err == nil {
						if s, err := ssh.ParsePrivateKey(keyBytes); err == nil {
							signers = append(signers, s)
						}
					}
				}
			}
			return signers, nil
		})
	}

	triedPubkey := false
	triedSavedPw := false
	triedSavedKbd := false
	interactiveAttempts := 0
	const maxInteractiveAttempts = 3

	authCB := func(authCtx *ssh.ClientAuthContext) (ssh.AuthMethod, error) {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		allowed := func(m string) bool {
			return slices.Contains(authCtx.AllowedMethods, m)
		}

		// 1. Public key authentication (identity, agent, or unencrypted default keys).
		if !triedPubkey && allowed("publickey") {
			triedPubkey = true
			return pubkeyMethod, nil
		}

		// 2. Saved password from ask-<id>.rules (at most once per auth method, never looping).
		if !triedSavedPw && allowed("password") {
			if pw, ok := lookupSavedPassword(askpassPath, node.User, node.Host, "", isSolo); ok {
				triedSavedPw = true
				return ssh.Password(pw), nil
			}
			triedSavedPw = true
		}

		if !triedSavedKbd && allowed("keyboard-interactive") {
			// Probe whether a saved rule matches password-style prompts or solo fallback.
			if _, hasSaved := lookupSavedPassword(askpassPath, node.User, node.Host, "Password:", isSolo); hasSaved {
				triedSavedKbd = true
				return ssh.KeyboardInteractive(func(name, instruction string, questions []string, echos []bool) ([]string, error) {
					if len(questions) == 0 {
						return nil, nil
					}
					if len(questions) == 1 && !echos[0] {
						if pw, ok := lookupSavedPassword(askpassPath, node.User, node.Host, questions[0], isSolo); ok {
							return []string{pw}, nil
						}
					}
					if prompter == nil || interactiveAttempts >= maxInteractiveAttempts {
						return nil, errors.New("keyboard-interactive auth required")
					}
					interactiveAttempts++
					answers := make([]string, len(questions))
					for i, q := range questions {
						ans, err := prompter.Prompt(ctx, q, echos[i])
						if err != nil {
							return nil, err
						}
						answers[i] = ans
					}
					return answers, nil
				}), nil
			}
			triedSavedKbd = true
		}

		// 3. Interactive fallback via IPC AuthPrompt (max 3 attempts).
		if interactiveAttempts >= maxInteractiveAttempts {
			return nil, nil
		}
		if prompter == nil {
			return nil, nil
		}

		if allowed("password") {
			interactiveAttempts++
			return ssh.PasswordCallback(func() (string, error) {
				return prompter.Prompt(ctx, fmt.Sprintf("%s@%s's password: ", node.User, node.Host), false)
			}), nil
		}
		if allowed("keyboard-interactive") {
			interactiveAttempts++
			return ssh.KeyboardInteractive(func(name, instruction string, questions []string, echos []bool) ([]string, error) {
				if len(questions) == 0 {
					return nil, nil
				}
				answers := make([]string, len(questions))
				for i, q := range questions {
					promptText := q
					if i == 0 && strings.TrimSpace(instruction) != "" {
						promptText = strings.TrimSpace(instruction) + "\n" + q
					}
					ans, err := prompter.Prompt(ctx, promptText, echos[i])
					if err != nil {
						return nil, err
					}
					answers[i] = ans
				}
				return answers, nil
			}), nil
		}

		return nil, nil
	}

	return authCB, cleanup
}
