// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"path/filepath"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
)

// Every command asks a person whose output goes elsewhere what it asks one whose
// output is at the terminal too, rather than that it has no terminal to ask at.
func TestEveryCommandAsksWhereTheOutputGoesElsewhere(t *testing.T) {
	const change = "Make this change? (yes/no) [no]: "
	ran := func(t *testing.T, args ...string) (string, error) { return runCommand(t, t.Context(), args...) }
	for name, c := range map[string]struct {
		asks string
		run  func(t *testing.T) (string, error)
	}{
		"access": {"Choose, or press Enter to keep it as it is: ", func(t *testing.T) (string, error) {
			newAccessProject(t)
			atTerminalAlone("")
			return ran(t, "access")
		}},
		"access browser": {change, func(t *testing.T) (string, error) {
			newAccessProject(t)
			atTerminalAlone("no")
			return ran(t, "access", "browser", "domain", "--domain", "cyfr.example.com")
		}},
		"access link off": {change, func(t *testing.T) (string, error) {
			linkScenario(t, "")
			atTerminalAlone("no")
			var out bytes.Buffer
			err := runLink(t.Context(), access.LinkOff, false, "", &out)
			return out.String(), err
		}},
		"access link rotate": {change, func(t *testing.T) (string, error) {
			linkScenario(t, "")
			atTerminalAlone("no")
			var out bytes.Buffer
			err := runLink(t.Context(), "rotate", false, "", &out)
			return out.String(), err
		}},
		"setup-link": {change, func(t *testing.T) (string, error) {
			setupLinkScenario(t, "running")
			atTerminalAlone("no")
			var out bytes.Buffer
			err := runSetupLink(t.Context(), false, &out)
			return out.String(), err
		}},
		"uninstall": {"Uninstall CYFR? (yes/no) [no]: ", func(t *testing.T) (string, error) {
			s := newUninstallScenario(t)
			t.Setenv(folderVar, filepath.Join(t.TempDir(), "cyfr"))
			openRealEngine(s.docker)
			atTerminalAlone("no")
			return ran(t, "uninstall")
		}},
		"up": {"Choose [1]: ", func(t *testing.T) (string, error) {
			newFirstRunScenario(t)
			atTerminalAlone("")
			return ran(t, "up", "--no-pull")
		}},
	} {
		t.Run(name, func(t *testing.T) {
			if out, err := c.run(t); err != nil || strings.Count(out, c.asks) != 1 {
				t.Errorf("it answered %v, and does not ask %q once:\n%s", err, c.asks, out)
			}
		})
	}
}

// atTerminalAlone has a person at the terminal, whose output goes elsewhere, type
// answer.
func atTerminalAlone(answer string) {
	atTerminal(true)
	drawsAtTerminal = func() bool { return false }
	askInput = strings.NewReader(answer + "\n")
}
