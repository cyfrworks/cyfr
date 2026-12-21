// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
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
// in its environment, in `$HOME/saw`, and puts a stand-in codex where
// OpenAI's installer leaves it, which records the words of its update there.
const codexInstallerStandIn = `#!/bin/sh
cat <<'SCRIPT'
printf '%s\n' "${CODEX_NON_INTERACTIVE-unset}" >> "$HOME/saw"
mkdir -p "$HOME/.local/bin"
cat > "$HOME/.local/bin/codex" <<'CODEX'
#!/bin/sh
case "$1" in --version) echo "codex-cli 0.167.0" ;; update) echo "$*" >> "$HOME/saw" ;; *) printf '%s\n' "$*" > "$HOME/ran" ;; esac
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

// Codex is installed by OpenAI's installer, which sees CODEX_NON_INTERACTIVE
// set, so it asks nothing, and updated by its own `codex update`. Its
// sign-in on a terminal is its device login.
func TestCodexIsInstalledByItsInstallerAndUpdatedByItsOwnCommand(t *testing.T) {
	home := codexHomeWithCurl(t)
	for _, wants := range []map[string]any{
		{"t": "updated", "id": "u1", "change": "installed", "after": "0.167.0"},
		{"t": "updated", "id": "u1", "change": "unchanged", "before": "0.167.0", "after": "0.167.0"},
	} {
		s := startDriverWith(t, home, []string{"codex"}, func(c *brainwire.Conn) { c.Runs(program, []string{"codex"}, home) })
		s.expect("hello")
		s.send(map[string]any{"t": "update", "id": "u1"})
		if e := s.expect("updated"); !reflect.DeepEqual(e, wants) {
			t.Fatalf("%v, not %v", e, wants)
		}
		s.end()
	}
	if saw, _ := os.ReadFile(filepath.Join(home, "saw")); string(saw) != "1\nupdate\n" {
		t.Fatalf("the installer once, asking nothing, then Codex's own update: %q", saw)
	}
	_, tty := openPTY(t)
	cmd := exec.Command(os.Args[0], "codex", brainwire.SignInWord)
	cmd.Env = append(os.Environ(), driverMainEnv+"=1")
	cmd.Stdin, cmd.Stdout, cmd.Stderr = tty, tty, tty
	if err := cmd.Run(); err != nil {
		t.Fatalf("the terminal runs codex: %v", err)
	}
	if ran, _ := os.ReadFile(filepath.Join(home, "ran")); string(ran) != "login --device-auth\n" {
		t.Fatalf("its sign-in is the device login: %q", ran)
	}
}

// What a status says of the account is Codex's own `account/read` answer,
// asked with no thread and no turn; one that did not say leaves it out.
func TestAStatusSaysWhatCodexsAccountReadSays(t *testing.T) {
	for _, c := range accountAnswers {
		t.Run(c.answer, func(t *testing.T) {
			t.Setenv("FAKE_ACCOUNT", c.answer)
			s := startProgram(t)
			s.expect("hello")
			s.send(map[string]any{"t": "status", "id": "s1"})
			e := s.expect("status")
			if e["program"] != "available" || e["version"] != "0.167.0" || e["account"] != c.says || e["plan"] != c.plan {
				t.Fatalf("%v, not %v and the plan %v", e, c.says, c.plan)
			}
			if asked, _ := os.ReadFile(filepath.Join(s.home, "asked")); string(asked) != "initialize\ninitialized\naccount/read\n" {
				t.Fatalf("nothing else is asked of Codex: %q", asked)
			}
			if strings.Contains(s.output(), "FAKE-ACCOUNT-CANARY") {
				t.Fatal("nothing of the account's email reaches the wire")
			}
		})
	}
}

// A check is one turn of a thread Codex keeps nothing of, ready only once
// it completed having said something; a failed turn is refused in the words
// of its error, and a question ends it unanswered.
func TestACheckIsReadyOnlyOnACompletedTurnThatSaidSomething(t *testing.T) {
	for words, reason := range map[string]string{
		"":        "",
		"silent":  "OpenAI Codex did not answer CYFR's check: its answer was empty",
		"fail":    "OpenAI Codex did not answer CYFR's check: HARNESS-WORDS unexpected status 401 Unauthorized, sign in at https://example.invalid",
		"approve": "OpenAI Codex did not answer CYFR's check: it asked a question, which a check does not answer",
	} {
		t.Run(words, func(t *testing.T) {
			t.Setenv("FAKE_CHECK", words)
			s := startProgram(t)
			s.expect("hello")
			s.send(map[string]any{"t": "check", "id": "k1"})
			e := s.next()
			if reason == "" && e["t"] != "ready" || reason != "" && e["reason"] != reason {
				t.Fatalf("%v, not %q", e, reason)
			}
			if asked, _ := os.ReadFile(filepath.Join(s.home, "asked")); strings.Count(string(asked), "turn/start") != 1 {
				t.Fatalf("one message: %q", asked)
			}
		})
	}
}
