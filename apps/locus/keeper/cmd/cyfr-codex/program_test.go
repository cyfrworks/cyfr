// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// startProgram runs the driver bound to its program, the stand-in its
// row's command, as Main binds it.
func startProgram(t *testing.T) *wireSession {
	t.Helper()
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv(fakeEnv, "1")
	t.Setenv("CLAUDE_CONFIG_DIR", "")
	t.Setenv("CODEX_HOME", "")
	return startDriverWith(t, home, []string{os.Args[0]}, func(c *brainwire.Conn) { c.Runs(program, []string{os.Args[0]}, home) })
}

// The program is held to the driver's floor, read from its own words
// before the driver runs it: at the floor a start names the version, below
// it a start ends outdated and a listing is refused with the floor's words.
func TestTheProgramIsHeldToTheDriversFloor(t *testing.T) {
	s := startProgram(t)
	s.expect("hello")
	s.send(map[string]any{"t": "start", "gen": 0, "config": map[string]any{}})
	if e := s.expect("started"); e["version"] != "0.167.0" {
		t.Fatalf("started names 0.167.0: %v", e)
	}
	s.end()

	t.Setenv("FAKE_VERSION", "0.166.9")
	s = startProgram(t)
	s.expect("hello")
	s.send(map[string]any{"t": "models", "id": "m1"})
	if e := s.expect("refused"); e["reason"] != "OpenAI Codex 0.166.9 is older than 0.167.0, the first CYFR drives; update it on the Programs page." {
		t.Fatalf("the listing is refused with the floor's words: %v", e)
	}
	s.end()

	s = startProgram(t)
	s.expect("hello")
	s.send(map[string]any{"t": "start", "gen": 0, "config": map[string]any{}})
	if status := s.exit(); status != 1 || s.why() != "outdated" || strings.Contains(s.output(), `"started"`) {
		t.Fatalf("the start ends outdated: %d %s", status, s.output())
	}
}

// Codex is signed in on its terminal: its login's page and code are the
// person's to read there, and the driver reads neither, whatever way that
// login writes them.
func TestCodexIsSignedInOnItsTerminalAlone(t *testing.T) {
	s := startProgram(t)
	s.expect("hello")
	s.send(map[string]any{"t": "sign_in", "id": "s1"})
	if e := s.expect("refused"); e["reason"] != "OpenAI Codex signs in only on its own terminal; open it on the Programs page." {
		t.Fatalf("the sign-in is the terminal's: %v", e)
	}
	s.end()
}

// A version the program names with a terminal's sequences and control
// characters in it is no version, so a listing's refusal carries none of
// them.
func TestAVersionsTerminalSequencesStayOffTheWire(t *testing.T) {
	t.Setenv("FAKE_VERSION", "0.166.9\x1b[31m-red\x1b[0m\x07")
	s := startProgram(t)
	s.expect("hello")
	s.send(map[string]any{"t": "models", "id": "m1"})
	if e := s.expect("refused"); e["reason"] != "OpenAI Codex named no version CYFR reads; CYFR drives 0.167.0 or later." {
		t.Fatalf("the listing is refused as naming no version: %q", e["reason"])
	}
	s.end()
}

// The program's own tools read as the wire's kinds: one that runs a
// command as run, and one the driver does not know as other.
func TestTheProgramsToolsReadAsTheWiresKinds(t *testing.T) {
	if ownKind("commandExecution") != brainwire.KindRun || ownKind("SomethingNew") != brainwire.KindOther {
		t.Fatalf("commandExecution is run and an unknown tool other: %q %q", ownKind("commandExecution"), ownKind("SomethingNew"))
	}
}

// Each of Codex's own item types reads as its kind.
func TestEachOfCodexsItemTypesReadsAsItsKind(t *testing.T) {
	for item, kind := range map[string]string{"fileChange": brainwire.KindEdit, "webSearch": brainwire.KindFetch,
		"imageView": brainwire.KindRead, "mcpToolCall": brainwire.KindOther, subAgentCall: brainwire.KindOther} {
		if got := ownKind(item); got != kind {
			t.Errorf("%s reads %q, not %q", item, got, kind)
		}
	}
}

// A listing names the model Codex marks its default.
func TestAListingNamesCodexsDefault(t *testing.T) {
	s := startDriver(t)
	s.expect("hello")
	s.send(map[string]any{"t": "models", "id": "m1"})
	if e := s.expect("models"); e["default"] != "fake-sol" {
		t.Fatalf("the listing names fake-sol, the default: %v", e)
	}
}

// codexInstallerStandIn is what a stand-in curl hands Codex's installer
// command: an installer that records whether CODEX_NON_INTERACTIVE is set
// in its environment, in `$HOME/<file>`, and puts a stand-in codex where
// OpenAI's installer leaves it.
const codexInstallerStandIn = `#!/bin/sh
cat <<'SCRIPT'
printf '%s\n' "${CODEX_NON_INTERACTIVE-unset}" >> "$HOME/saw"
mkdir -p "$HOME/.local/bin"
cat > "$HOME/.local/bin/codex" <<'CODEX'
#!/bin/sh
case "$1" in --version) echo "codex-cli 0.167.0" ;; *) printf '%s\n' "$*" > "$HOME/ran" ;; esac
CODEX
chmod 755 "$HOME/.local/bin/codex"
SCRIPT
`

// codexHomeWithCurl is a row's folder whose PATH finds the stand-in curl
// first, with CODEX_NON_INTERACTIVE set otherwise in the driver's own
// environment, so only the command can set it.
func codexHomeWithCurl(t *testing.T) string {
	t.Helper()
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("CODEX_NON_INTERACTIVE", "0")
	bin := filepath.Join(home, "stand-ins")
	if err := os.MkdirAll(bin, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(bin, "curl"), []byte(codexInstallerStandIn), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+":"+filepath.Join(home, ".local", "bin")+":/usr/bin:/bin")
	return home
}

// Codex's installer, run to install on the terminal and again to update,
// sees CODEX_NON_INTERACTIVE set, so it never asks on a terminal whether to
// start Codex, which the driver starts, here on its device login, as CYFR
// opens its sign-in.
func TestCodexsInstallerSeesItsQuestionSwitchedOff(t *testing.T) {
	home := codexHomeWithCurl(t)
	_, tty := openPTY(t)
	cmd := exec.Command(os.Args[0], "codex", brainwire.SignInWord)
	cmd.Env = append(os.Environ(), driverMainEnv+"=1")
	cmd.Stdin, cmd.Stdout, cmd.Stderr = tty, tty, tty
	if err := cmd.Run(); err != nil {
		t.Fatalf("the terminal installs codex and runs it: %v", err)
	}
	ran, _ := os.ReadFile(filepath.Join(home, "ran"))
	if string(ran) != "login --device-auth\n" {
		t.Fatalf("codex ran with the words once installed: %q", ran)
	}
	s := startDriverWith(t, home, []string{"codex"}, func(c *brainwire.Conn) { c.Runs(program, []string{"codex"}, home) })
	s.expect("hello")
	s.send(map[string]any{"t": "update", "id": "u1"})
	if e := s.expect("updated"); e["before"] != "0.167.0" || e["after"] != "0.167.0" {
		t.Fatalf("the update ran: %v", e)
	}
	saw, _ := os.ReadFile(filepath.Join(home, "saw"))
	if string(saw) != "1\n1\n" {
		t.Fatalf("the installer and the updater each saw CODEX_NON_INTERACTIVE=1: %q", saw)
	}
}
