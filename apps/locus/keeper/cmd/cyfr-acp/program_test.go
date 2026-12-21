// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/brainwire"
	"golang.org/x/sys/unix"
)

// The programs each ACP profile drives, the stand-in speaking as each: its
// environment, the version it names by default, and one below its floor.
var programCases = []struct {
	p              *profile
	env            string
	version, below string
}{
	{antigravity, "", "1.5.16", "1.5.15"},
	{opencode, "FAKE_OPENCODE", "2.4.1", "2.4.0"},
	{cursor, "FAKE_CURSOR", "2026.11.22-e9042b2", "2026.11.21-0000000"},
}

// startProgram runs the driver of `p` bound to its program, the stand-in
// its row's command, as Main binds it.
func startProgram(t *testing.T, p *profile, env string) *wireSession {
	t.Helper()
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("GEMINI_HOME", "")
	t.Setenv("CURSOR_CONFIG_DIR", "")
	t.Setenv("XDG_CONFIG_HOME", "")
	t.Setenv(fakeEnv, "1")
	if env != "" {
		t.Setenv(env, "1")
	}
	return startDriverWith(t, p, home, func(d *driver) { d.c.Runs(programOf(p), []string{os.Args[0]}, home) })
}

// Each program is held to its driver's floor, read from its own words
// before the driver runs it: at the floor a start names the version, below
// it a start ends outdated and a listing is refused with the floor's words.
func TestEachProgramIsHeldToItsDriversFloor(t *testing.T) {
	for _, c := range programCases {
		t.Run(c.p.title, func(t *testing.T) {
			s := startProgram(t, c.p, c.env)
			s.expect("hello")
			s.send(startCommand("", map[string]any{}, filesTool))
			if e := s.expect("started"); e["version"] != c.version {
				t.Fatalf("started names %s: %v", c.version, e)
			}
			s.end()

			t.Setenv("FAKE_VERSION", c.below)
			s = startProgram(t, c.p, c.env)
			s.expect("hello")
			s.send(map[string]any{"t": "models", "id": "mdl_1"})
			words := c.p.title + " " + c.below + " is older than "
			if e := s.expect("refused"); !strings.HasPrefix(e["reason"].(string), words) ||
				!strings.HasSuffix(e["reason"].(string), ", the first CYFR drives; update it on the Programs page.") {
				t.Fatalf("the listing is refused with the floor's words: %v", e)
			}
			s.end()

			s = startProgram(t, c.p, c.env)
			s.expect("hello")
			s.send(startCommand("", map[string]any{}, filesTool))
			if status := s.exit(); status != 1 || s.why() != "outdated" || strings.Contains(s.output(), `"started"`) {
				t.Fatalf("the start ends outdated: %d %s", status, s.output())
			}
		})
	}
}

// A version the program names with a terminal's sequences and control
// characters in it is no version, so a listing's refusal carries none of
// them.
func TestAVersionsTerminalSequencesStayOffTheWire(t *testing.T) {
	t.Setenv("FAKE_VERSION", "1.5.15\x1b[31m-red\x1b[0m\x07")
	s := startProgram(t, antigravity, "")
	s.expect("hello")
	s.send(map[string]any{"t": "models", "id": "mdl_1"})
	if e := s.expect("refused"); e["reason"] != "Antigravity named no version CYFR reads; CYFR drives 1.5.16 or later." {
		t.Fatalf("the listing is refused as naming no version: %q", e["reason"])
	}
	s.end()
}

// Each program's sign-in on a terminal is the login its vendor documents,
// with what it adds to the environment: Cursor's alone names
// NO_OPEN_BROWSER, and no program opened without the word has either.
func TestEachProgramsSignInIsItsOwnLoginOnTheTerminal(t *testing.T) {
	for _, c := range []struct{ driver, program, word, ran string }{
		{"cyfr-antigravity", ".local/bin/agy", brainwire.SignInWord, "acp --login, NO_OPEN_BROWSER=unset"},
		{"cyfr-opencode", ".opencode/bin/opencode", brainwire.SignInWord, "acp --login, NO_OPEN_BROWSER=unset"},
		{"cyfr-cursor", ".local/bin/cursor-agent", brainwire.SignInWord, "login, NO_OPEN_BROWSER=1"},
		{"cyfr-cursor", ".local/bin/cursor-agent", "--help", "--help, NO_OPEN_BROWSER=unset"},
	} {
		home := t.TempDir()
		full := filepath.Join(home, c.program)
		script := "#!/bin/sh\nprintf '%s, NO_OPEN_BROWSER=%s' \"$*\" \"${NO_OPEN_BROWSER-unset}\" > \"$HOME/ran\"\n"
		if err := errors.Join(os.MkdirAll(filepath.Dir(full), 0o755), os.WriteFile(full, []byte(script), 0o755)); err != nil {
			t.Fatal(err)
		}
		cmd := exec.Command(os.Args[0], full, c.word)
		cmd.Env = append(os.Environ(), driverMainEnv+"="+c.driver, "HOME="+home, "PATH=/usr/bin:/bin")
		cmd.Stdin = openPTY(t)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("%s runs its program on the terminal: %v, %s", c.driver, err, out)
		}
		if ran, _ := os.ReadFile(filepath.Join(home, "ran")); string(ran) != c.ran {
			t.Fatalf("%s opened with %s ran %q, not %q", c.driver, c.word, ran, c.ran)
		}
	}
}

// openPTY is the end of a pseudo-terminal a program runs on.
func openPTY(t *testing.T) *os.File {
	t.Helper()
	master, err := os.OpenFile("/dev/ptmx", os.O_RDWR|unix.O_NOCTTY, 0)
	if err != nil {
		t.Skipf("no pseudo-terminal here: %v", err)
	}
	if err := unix.IoctlSetPointerInt(int(master.Fd()), unix.TIOCSPTLCK, 0); err != nil {
		t.Fatal(err)
	}
	n, err := unix.IoctlGetInt(int(master.Fd()), unix.TIOCGPTN)
	if err != nil {
		t.Fatal(err)
	}
	tty, err := os.OpenFile(fmt.Sprintf("/dev/pts/%d", n), os.O_RDWR|unix.O_NOCTTY, 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { master.Close(); tty.Close() })
	return tty
}

// An ACP kind reads as the wire's kind of what a run does.
func TestAnACPKindReadsAsTheWiresKind(t *testing.T) {
	for kind, want := range map[string]string{
		"read": brainwire.KindRead, "edit": brainwire.KindEdit, "delete": brainwire.KindEdit, "move": brainwire.KindEdit,
		"search": brainwire.KindSearch, "execute": brainwire.KindRun, "fetch": brainwire.KindFetch,
		"think": brainwire.KindOther, "switch_mode": brainwire.KindOther, "other": brainwire.KindOther, "": brainwire.KindOther,
	} {
		if got := ownKind(&ownCall{name: kind, kind: kind}); got != want {
			t.Errorf("%q reads %q, not %q", kind, got, want)
		}
	}
	if got := ownKind(&ownCall{name: "mcp:github/search", kind: "execute"}); got != brainwire.KindOther {
		t.Errorf("an MCP call is other: %q", got)
	}
}

// commandStandIn puts at the program's word a stand-in that names its
// version, answers any other words with `says` and `status`, and keeps each
// run's words in `$HOME/asked`.
func commandStandIn(t *testing.T, p *profile, version, says string, status int) *wireSession {
	t.Helper()
	home := t.TempDir()
	t.Setenv("HOME", home)
	word := brainwire.HomeWord(p.program.Word, home)
	if !strings.Contains(word, "/") {
		word = filepath.Join(home, ".local", "bin", word)
	}
	t.Setenv("PATH", filepath.Dir(word)+":/usr/bin:/bin")
	script := fmt.Sprintf("#!/bin/sh\necho \"$*\" >> \"$HOME/asked\"\n[ \"$1\" = --version ] && echo '%s' && exit 0\ncat \"$HOME/says\"\nexit %d\n", version, status)
	if err := errors.Join(os.MkdirAll(filepath.Dir(word), 0o755), os.WriteFile(word, []byte(script), 0o755), os.WriteFile(filepath.Join(home, "says"), []byte(says), 0o600)); err != nil {
		t.Fatal(err)
	}
	s := startDriverWith(t, p, home, func(d *driver) { d.c.Runs(programOf(p), []string{p.program.Word}, home) })
	s.expect("hello")
	return s
}

func status(s *wireSession) map[string]any {
	s.t.Helper()
	s.send(map[string]any{"t": "status", "id": "s1"})
	return s.expect("status")
}

func askedOf(s *wireSession) string {
	words, _ := os.ReadFile(filepath.Join(s.home, "asked"))
	return string(words)
}

// Antigravity's account is `agy login --status`'s exit, whatever it prints,
// from the version that has it.
func TestAntigravitysAccountIsItsLoginStatusesExit(t *testing.T) {
	for _, c := range []struct {
		version, says string
		status        int
		account       any
		asked         string
	}{
		{"1.6.1", "", 0, "signed_in", "--version\nlogin --status\n"},
		{"1.6.1", "Error: not signed in; run 'agy login' to sign in\n", 0, "signed_in", "--version\nlogin --status\n"},
		{"1.5.28", "Signed in\n", 1, "signed_out", "--version\nlogin --status\n"},
		{"1.6.1", "", 2, nil, "--version\nlogin --status\n"},
	} {
		s := commandStandIn(t, antigravity, c.version, c.says, c.status)
		if e := status(s); e["account"] != c.account || e["version"] != c.version || fmt.Sprint(e["offers"]) != "[update check]" {
			t.Errorf("%s ending %d: %v, not %v", c.version, c.status, e, c.account)
		}
		if got := askedOf(s); got != c.asked {
			t.Errorf("%s was asked %q, not %q", c.version, got, c.asked)
		}
		s.end()
	}
}

// A program a signal ended while it was asked, as when its box ran out of
// memory, did not answer: that is no exit, so it is never read as one.
func TestAProgramASignalEndedDidNotSayItsAccount(t *testing.T) {
	for _, signal := range []string{"KILL", "SEGV", "TERM"} {
		home := t.TempDir()
		t.Setenv("HOME", home)
		word := filepath.Join(home, ".local", "bin", "agy")
		t.Setenv("PATH", filepath.Dir(word)+":/usr/bin:/bin")
		script := "#!/bin/sh\n[ \"$1\" = --version ] && echo 1.6.1 && exit 0\nkill -" + signal + " $$\n"
		if err := errors.Join(os.MkdirAll(filepath.Dir(word), 0o755), os.WriteFile(word, []byte(script), 0o755)); err != nil {
			t.Fatal(err)
		}
		s := startDriverWith(t, antigravity, home, func(d *driver) { d.c.Runs(programOf(antigravity), []string{"agy"}, home) })
		s.expect("hello")
		if e := status(s); e["program"] != "available" || e["account"] != nil {
			t.Errorf("ended by %s: %v, not an account it did not say", signal, e)
		}
		s.end()
	}
}

// An earlier Antigravity is asked in ACP's way where it says it has one, and
// otherwise cannot tell. Neither that nor Cursor's needs a session's own
// abilities, a load among them.
func TestAStatusByACPNeedsNoLoadAndAnEarlierAntigravityIsAskedSo(t *testing.T) {
	t.Setenv("FAKE_NO_LOAD", "1")
	for state, account := range map[string]any{"": "unknown", `{"state":"authenticated"}`: "signed_in"} {
		t.Setenv("FAKE_AUTH_STATUS", state)
		s := startProgram(t, cursor, "FAKE_CURSOR")
		s.expect("hello")
		if e := status(s); e["account"] != account {
			t.Errorf("Cursor, %s: %v, not %v", state, e, account)
		}
		s.end()
	}
	t.Setenv("FAKE_CURSOR", "")
	t.Setenv("FAKE_VERSION", "1.5.27")
	for state, account := range map[string]any{"": "unknown", `{"state":"unauthenticated"}`: "signed_out"} {
		t.Setenv("FAKE_AUTH_STATUS", state)
		s := startProgram(t, antigravity, "")
		s.expect("hello")
		if e := status(s); e["version"] != "1.5.27" || e["account"] != account {
			t.Errorf("Antigravity 1.5.27, %s: %v, not %v", state, e, account)
		}
		s.end()
	}
}

// Each program is updated by its vendor's own command, run once between two
// reads of its version.
func TestEachProgramIsUpdatedByItsVendorsOwnCommand(t *testing.T) {
	for _, c := range []struct {
		p              *profile
		version, words string
	}{{antigravity, "1.6.1", "update"}, {opencode, "opencode v2.6.6", "upgrade"}, {cursor, "2026.12.15-99da7c2", "update"}} {
		s := commandStandIn(t, c.p, c.version, "", 0)
		s.send(map[string]any{"t": "update", "id": "u1"})
		if e := s.expect("updated"); e["change"] != "unchanged" {
			t.Errorf("%s: %v", c.p.title, e)
		}
		if got := askedOf(s); got != "--version\n"+c.words+"\n--version\n" {
			t.Errorf("%s was asked %q", c.p.title, got)
		}
		s.end()
	}
}

// OpenCode's account is the keys it lists, each by its provider. A stored
// credential may be a key or a sign-in, which its list does not say, and so
// says nothing, as no connection does.
func TestOpenCodesAccountIsTheConnectionsItLists(t *testing.T) {
	// OpenCode 2.6.6's own answers, with nothing set up and with a made-up
	// OPENAI_API_KEY.
	const key = `[
  {
    "id": "openai",
    "name": "OpenAI",
    "connections": [
      {
        "type": "env",
        "name": "OPENAI_API_KEY"
      }
    ]
  }
]
`
	for _, c := range []struct {
		says        string
		status      int
		account     any
		connections string
	}{
		{"[]\n", 0, "unknown", "<nil>"},
		{key, 0, "key", "[OpenAI]"},
		{`[{"id":"a","name":"A","connections":[]}]`, 0, "unknown", "<nil>"},
		{`[{"id":"a","name":"A","connections":[null]}]`, 0, "unknown", "<nil>"},
		{`[{"id":"a","name":"A","connections":[{"type":"credential","id":"cred_1","label":"default"}]}]`, 0, "unknown", "<nil>"},
		{`[{"id":"a","name":"A","connections":[{"type":"credential","id":"cred_1","label":"default"},{"type":"env","name":"A_KEY"}]},{"id":"b","name":"B","connections":[{"type":"credential","id":"cred_2","label":"b"}]}]`, 0, "key", "[A]"},
		{"No authenticated integrations\n", 0, nil, "<nil>"},
		{key, 1, nil, "<nil>"},
		{"", 0, nil, "<nil>"},
	} {
		s := commandStandIn(t, opencode, "opencode v2.6.6", c.says, c.status)
		if e := status(s); e["account"] != c.account || fmt.Sprint(e["connections"]) != c.connections || e["version"] != "2.6.6" {
			t.Errorf("%q ending %d: %v, not %v of %s", c.says, c.status, e, c.account, c.connections)
		}
		if got := askedOf(s); got != "--version\nauth list --format json --standalone\n" {
			t.Errorf("OpenCode was asked %q", got)
		}
		s.end()
	}
}

// Cursor's account is ACP's `auth/status` where it says it has one, and
// otherwise it cannot tell; no session is made for it.
func TestCursorsAccountIsItsAuthStatusWhereItHasOne(t *testing.T) {
	for state, account := range map[string]any{
		"": "unknown", `{"state":"authenticated"}`: "signed_in", `{"state":"unauthenticated"}`: "signed_out",
		`{"state":"not_required"}`: "not_needed", `{"state":"unknown"}`: "unknown", `{"state":"another"}`: "unknown",
	} {
		t.Setenv("FAKE_AUTH_STATUS", state)
		s := startProgram(t, cursor, "FAKE_CURSOR")
		s.expect("hello")
		if e := status(s); e["account"] != account {
			t.Errorf("%s: %v, not %v", state, e, account)
		}
		if made, _ := os.ReadDir(filepath.Join(s.home, ".cursor", "acp-sessions")); len(made) != 0 {
			t.Errorf("%s: a status made a session: %v", state, made)
		}
		s.end()
	}
}
