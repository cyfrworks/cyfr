// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"bytes"
	"context"
	"os"
	"regexp"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
)

// On a running CYFR, cyfr's log since its start decides the list: the
// boot's not-set-up line with no set-up line after it leaves the list out,
// and after the change the setup link at the new address is the next
// step, except at the private address over SSH, where it opens nothing
// where the person sits; a set-up line after it, or neither line, keeps
// the list and says nothing after the change, as a log that cannot be
// read does.
func TestAccessReadsWhetherAnyoneIsSetUpFromTheLog(t *testing.T) {
	const startedAt = "2026-10-28T00:01:02.123456789Z"
	const notSetUp = "[Cyfr] Not set up: no one is set up on this CYFR yet.\n"
	const setUp = "[Cyfr] Set up: this CYFR has its first person.\n"
	const token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	lead := "CYFR will be reached from this computer at " + testPrivate + ".\n  Ports opened on this machine: 80 and 443 → none\n"
	list := "The address changes, so:\n  1. Every browser signs in again.\n" + access.AccountsUnchanged + "\n"
	done := "Done. CYFR is reached from this computer at " + testPrivate + ".\n" + "CYFR's address on this computer: " + testPrivate + "\n"
	for _, c := range []struct {
		name, log, exit, setup, want string
		remote                       bool
	}{
		{"no one set up", "booting\n" + notSetUp, "0", token, lead + done + "Open " + testPrivate + "/setup#" + token + " to set up its first person.\n", false},
		{"no one set up, over SSH", "booting\n" + notSetUp, "0", token, lead + done, true},
		{"no one set up and no setup token", "booting\n" + notSetUp, "0", "", lead + done, false},
		{"set up since the boot", notSetUp + setUp, "0", token, lead + list + done, false},
		{"set up at the boot", "booting\n", "0", token, lead + list + done, false},
		{"a log unread", notSetUp, "1", token, lead + list + done, false},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			env := scenarioEnv
			if c.setup != "" {
				env += "CYFR_SETUP_TOKEN=" + c.setup + "\n"
			}
			s.edit(".env", env)
			s.engine.addressChanges = []string{"Every browser signs in again."}
			s.answer("ps.out", "c0ffee\n")
			s.answer("inspect.out", startedAt+"\n")
			s.answer("logs.out", c.log)
			s.answer("logs.exit", c.exit)
			stubLauncher(t, true, nil)
			saved := machine.remote
			t.Cleanup(func() { machine.remote = saved })
			machine.remote = func() bool { return c.remote }
			var out bytes.Buffer
			if err := runAccess(context.Background(), access.BrowserNone, accessOptions{}, true, &out); err != nil {
				t.Fatalf("cyfr access browser none: %v\n%s", err, out.String())
			}
			if out.String() != c.want {
				t.Errorf("cyfr access printed\n%s\nwant\n%s", out.String(), c.want)
			}
		})
	}
}

// With no setup token in .env there is no setup link: on a CYFR that never
// booted the change ends with no setup step.
func TestAccessSaysNoSetupLinkWithoutASetupToken(t *testing.T) {
	s := newAccessProject(t)
	s.addressChanges = []string{"Every browser signs in again."}
	env := regexp.MustCompile(`(?m)^CYFR_SETUP_TOKEN=.*\n`).ReplaceAllString(read(t, ".env"), "")
	if err := os.WriteFile(".env", []byte(env), 0o600); err != nil {
		t.Fatal(err)
	}
	askTerminal = func() bool { return true }
	askInput = strings.NewReader("yes\n")
	var out bytes.Buffer
	if err := runAccess(context.Background(), access.BrowserDomain, accessOptions{domain: "cyfr.example.com"}, false, &out); err != nil {
		t.Fatalf("cyfr access browser domain: %v\n%s", err, out.String())
	}
	want := "CYFR will be reached by anyone on the internet, who still has to sign in, at https://cyfr.example.com, through ports 80 and 443 on this machine.\n" +
		"Make this change? (yes/no) [no]: " +
		"Done. CYFR is reached by anyone on the internet, who still has to sign in, at https://cyfr.example.com, through ports 80 and 443 on this machine.\n" +
		addressShown(t, "https://cyfr.example.com")
	if out.String() != want {
		t.Errorf("cyfr access printed:\n%s\nwant:\n%s", out.String(), want)
	}
}
