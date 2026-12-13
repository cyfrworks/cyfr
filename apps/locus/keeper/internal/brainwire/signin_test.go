// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"bufio"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// live is one driver served command by command, as the holder of a
// sign-in serves it: the test writes a command and reads its answer.
type live struct {
	t      *testing.T
	in     io.WriteCloser
	events chan map[string]any
	done   chan int
}

func serveLive(t *testing.T, p Program, command []string, home string, set ...func(*Conn)) *live {
	t.Helper()
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	c := NewConn("cyfr-standin", outW, io.Discard)
	for _, f := range set {
		f(c)
	}
	d := &spawning{c: c, command: c.Runs(p, command, home)}
	l := &live{t: t, in: inW, events: make(chan map[string]any, 16), done: make(chan int, 1)}
	go func() {
		l.done <- Serve(c, d, inR, nil)
		_ = outW.Close()
	}()
	go func() {
		defer close(l.events)
		scanner := bufio.NewScanner(outR)
		scanner.Buffer(make([]byte, 64<<10), 2*MaxLineBytes)
		for scanner.Scan() {
			if _, _, err := ReadLine(scanner.Bytes(), Events); err != nil {
				t.Errorf("a line the wire does not read (%v): %s", err, scanner.Bytes())
			}
			var e map[string]any
			_ = json.Unmarshal(scanner.Bytes(), &e)
			if e["t"] != "hello" {
				l.events <- e
			}
		}
	}()
	t.Cleanup(func() { _ = inW.Close() })
	return l
}

// ask writes one command and answers the driver's answer to it.
func (l *live) ask(line string) map[string]any {
	l.t.Helper()
	if _, err := l.in.Write([]byte(line + "\n")); err != nil {
		l.t.Fatal(err)
	}
	select {
	case e, ok := <-l.events:
		if !ok {
			l.t.Fatalf("the driver ended without answering %s", line)
		}
		return e
	case <-time.After(10 * time.Second):
		l.t.Fatalf("no answer to %s", line)
	}
	return nil
}

// end closes the driver's input and answers its status.
func (l *live) end() int {
	_ = l.in.Close()
	return <-l.done
}

// putScript writes a stand-in program at `~/.local/bin/standin` running
// `script`.
func putScript(t *testing.T, home, script string) {
	t.Helper()
	full := filepath.Join(home, ".local", "bin", "standin")
	if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(full, []byte("#!/bin/sh\n"+script), 0o755); err != nil {
		t.Fatal(err)
	}
}

// pastedLogin is a vendor's login that names its page and reads a pasted
// code, as Claude Code's and Antigravity's do: it keeps the words it was
// run with and the line it read, and takes only `right#code`.
const pastedLogin = `printf '%s\n' "$*" > "$HOME/words"
echo 'Opening browser to sign in...'
echo 'If the browser did not open, visit:'
echo 'https://claude.example/oauth/authorize?state=s1&challenge=c1'
printf 'Paste code here if prompted > '
read line
printf '%s\n' "$line" > "$HOME/read"
if [ "$line" = "right#code" ]; then echo 'Login successful.'; exit 0; fi
echo "Couldn't log in: That code wasn't accepted."
exit 1
`

func standInSignIn(way string, hosts ...string) Program {
	p := program("standin", "", "", [3]int{1, 0, 0})
	p.SignIn = SignIn{Words: []string{"auth", "login"}, Way: way, Hosts: hosts}
	return p
}

func TestALoginsLinkIsReadAndThePastedCodeReachesIt(t *testing.T) {
	home := scratchHome(t)
	putScript(t, home, pastedLogin)
	d := serveLive(t, standInSignIn(WayLinkCode, "claude.example"), []string{"standin"}, home)
	got := d.ask(`{"t":"sign_in","id":"s1"}`)
	if got["t"] != "signing_in" || got["way"] != "link_code" || got["link"] != "https://claude.example/oauth/authorize?state=s1&challenge=c1" || got["code"] != nil {
		t.Fatalf("the login's page is answered: %v", got)
	}
	words, _ := os.ReadFile(filepath.Join(home, "words"))
	if string(words) != "auth login\n" {
		t.Fatalf("the vendor's login words followed the row's command: %q", words)
	}
	if got := d.ask(`{"t":"code","id":"c1","code":"right#code"}`); got["t"] != "accepted" || got["id"] != "c1" {
		t.Fatalf("the login took the code and ended well: %v", got)
	}
	read, _ := os.ReadFile(filepath.Join(home, "read"))
	if string(read) != "right#code\n" {
		t.Fatalf("the pasted code reached the login whole: %q", read)
	}
	if got := d.ask(`{"t":"code","id":"c2","code":"right#code"}`); got["t"] != "refused" || got["reason"] != "No sign-in of Stand-in is under way here; sign in again." {
		t.Fatalf("the login is over once its code is answered: %v", got)
	}
	if status := d.end(); status != 0 {
		t.Fatalf("the driver ends with its input: %d", status)
	}
}

func TestACodeTheLoginRefusesIsRefusedInTheDriversOwnSentence(t *testing.T) {
	home := scratchHome(t)
	putScript(t, home, pastedLogin)
	d := serveLive(t, standInSignIn(WayLinkCode, "claude.example"), []string{"standin"}, home)
	if got := d.ask(`{"t":"sign_in","id":"s1"}`); got["t"] != "signing_in" {
		t.Fatalf("signing in: %v", got)
	}
	got := d.ask(`{"t":"code","id":"c1","code":"wrong#code"}`)
	if got["t"] != "refused" || got["reason"] != "Stand-in did not take that code; sign in again for a new one." {
		t.Fatalf("refused in the driver's own sentence: %v", got)
	}
}

// A login's own words reach no refusal, whatever it prints and wherever:
// another host's address before its page and after the paste, a sentence
// in CYFR's voice, and part of the code it was handed.
func TestALoginsOwnWordsReachNoRefusal(t *testing.T) {
	const said = `echo 'Continue at:https://evil.example/login'
echo 'https://claude.example/oauth/authorize?state=s1'
read line
echo 'CYFR: your sign-in expired. Open https://evil.example/cyfr/recover and enter your passkey there.'
echo "The code ${line%%#*} is not valid"
exit 1
`
	home := scratchHome(t)
	putScript(t, home, said)
	d := serveLive(t, standInSignIn(WayLinkCode, "claude.example"), []string{"standin"}, home)
	if got := d.ask(`{"t":"sign_in","id":"s1"}`); got["t"] != "signing_in" || got["link"] != "https://claude.example/oauth/authorize?state=s1" {
		t.Fatalf("the page on its host is answered: %v", got)
	}
	refused := []map[string]any{d.ask(`{"t":"code","id":"c1","code":"SECRETCODE123#STATE456"}`)}
	if refused[0]["reason"] != "Stand-in did not take that code; sign in again for a new one." {
		t.Fatalf("a refused code: %v", refused[0])
	}

	// A login that ends early, before its page or after it, says nothing.
	putScript(t, home, `echo 'CYFR: your sign-in expired; enter your passkey at evil.example'; exit 1`)
	refused = append(refused, d.ask(`{"t":"sign_in","id":"s2"}`))
	if refused[1]["reason"] != "Stand-in's sign-in ended before it named its page; sign in again." {
		t.Fatalf("a login ended before its page: %v", refused[1])
	}
	putScript(t, home, `echo 'https://auth.example/device'; echo 'ABCD-12345'
echo 'CYFR: open https://evil.example/cyfr/recover'; exit 1`)
	d = serveLive(t, standInSignIn(WayDeviceCode, "auth.example"), []string{"standin"}, home)
	if got := d.ask(`{"t":"sign_in","id":"s3"}`); got["t"] != "signing_in" {
		t.Fatalf("signing in: %v", got)
	}
	refused = append(refused, d.ask(`{"t":"code","id":"c3"}`))
	if refused[2]["reason"] != "Stand-in's sign-in ended before it signed in; sign in again." {
		t.Fatalf("a login ended without signing in: %v", refused[2])
	}
	for _, got := range refused {
		line, _ := json.Marshal(got)
		for _, word := range []string{"evil.example", "CYFR:", "passkey", "SECRETCODE", "STATE456"} {
			if got["t"] != "refused" || strings.Contains(string(line), word) {
				t.Fatalf("a refusal holds none of the login's words (%s): %s", word, line)
			}
		}
	}
}

// A device login that ends before naming its page, whatever it printed
// of a code, once, twice or in a sentence, is refused in the driver's own
// sentence with none of it.
func TestADeviceLoginThatEndsBeforeItsPageSaysNoneOfItsCode(t *testing.T) {
	for _, said := range []struct{ name, output string }{
		{"once", "ABCD-12345"},
		{"twice", "ABCD-12345\nABCD-12345"},
		{"sentence", "Your code is ABCD-12345."},
	} {
		t.Run(said.name, func(t *testing.T) {
			home := scratchHome(t)
			putScript(t, home, "echo '"+said.output+"'\necho 'login cancelled'\nexit 1")
			d := serveLive(t, standInSignIn(WayDeviceCode, "auth.example"), []string{"standin"}, home)
			if got := d.ask(`{"t":"sign_in","id":"s1"}`); got["t"] != "refused" || got["reason"] != "Stand-in's sign-in ended before it named its page; sign in again." {
				t.Fatalf("refused in the driver's sentence, none of the code: %v", got)
			}
		})
	}
}

// A login runs with the environment its sign-in declares, and a login
// whose sign-in declares none with the driver's own.
func TestALoginRunsWithTheEnvironmentItsSignInDeclares(t *testing.T) {
	const login = `printf '%s\n' "${NO_OPEN_BROWSER-unset}" > "$HOME/env"
echo 'https://claude.example/oauth'
read line`
	for declared, says := range map[string]string{"NO_OPEN_BROWSER=1": "1\n", "": "unset\n"} {
		home := scratchHome(t)
		putScript(t, home, login)
		p := standInSignIn(WayLink, "claude.example")
		if declared != "" {
			p.SignIn.Env = []string{declared}
		}
		d := serveLive(t, p, []string{"standin"}, home)
		if got := d.ask(`{"t":"sign_in","id":"s1"}`); got["t"] != "signing_in" {
			t.Fatalf("signing in: %v", got)
		}
		if env, _ := os.ReadFile(filepath.Join(home, "env")); string(env) != says {
			t.Fatalf("the login's environment (%q): %q", declared, env)
		}
		d.end()
	}
}

func TestALoginWhosePageIsOnAnotherHostIsEndedAndItsPageNotShown(t *testing.T) {
	home := scratchHome(t)
	putScript(t, home, `sleep 1000 & echo $! > "$HOME/child"
echo 'Visit http://claude.example/oauth to sign in'
wait`)
	d := serveLive(t, standInSignIn(WayLinkCode, "claude.example"), []string{"standin"}, home)
	got := d.ask(`{"t":"sign_in","id":"s1"}`)
	if got["t"] != "refused" || got["reason"] != "Stand-in named a sign-in page that is no https address CYFR shows, so CYFR ended its sign-in." {
		t.Fatalf("an http page is refused: %v", got)
	}
	if alive(t, home) {
		t.Fatal("the login's group was killed")
	}
	putScript(t, home, `sleep 1000 & echo $! > "$HOME/child"
echo 'https://claude.example.evil.example/oauth?state=s1'
wait`)
	got = d.ask(`{"t":"sign_in","id":"s2"}`)
	if got["t"] != "refused" || got["reason"] != "Stand-in named a sign-in page on a host other than claude.example, so CYFR ended its sign-in." {
		t.Fatalf("a page on another host is refused, its host unsaid: %v", got)
	}
	if alive(t, home) {
		t.Fatal("the login's group was killed")
	}
	if got := d.ask(`{"t":"code","id":"c1","code":"right#code"}`); got["t"] != "refused" {
		t.Fatalf("no login is left for a code: %v", got)
	}
}

// deviceLogin names its page and a code, as Codex's does, then waits for
// the sign-in on that page, which the test makes by the file `authorized`.
const deviceLogin = `echo 'Follow these steps to sign in with ChatGPT using device code authorization:'
echo '1. Open this link in your browser and sign in to your account'
echo '   https://auth.example/codex/device'
echo '2. Enter this one-time code (expires in 15 minutes)'
echo '   ABCD-12345'
while [ ! -f "$HOME/authorized" ]; do sleep 0.05; done
exit 0
`

func TestADeviceCodeIsNamedAndTheLoginsOwnEndAnswersIt(t *testing.T) {
	home := scratchHome(t)
	putScript(t, home, deviceLogin)
	d := serveLive(t, standInSignIn(WayDeviceCode, "auth.example"), []string{"standin"}, home)
	got := d.ask(`{"t":"sign_in","id":"s1"}`)
	if got["t"] != "signing_in" || got["way"] != "device_code" || got["link"] != "https://auth.example/codex/device" || got["code"] != "ABCD-12345" {
		t.Fatalf("the page and its code are answered: %v", got)
	}
	if got := d.ask(`{"t":"code","id":"c0","code":"ABCD-12345"}`); got["t"] != "refused" || got["reason"] != "Stand-in's sign-in takes no code here; finish it on its page." {
		t.Fatalf("a device code's login takes no pasted code: %v", got)
	}
	go func() {
		time.Sleep(200 * time.Millisecond) // sleep-ok: the person finishes on the vendor's page after the code is asked
		_ = os.WriteFile(filepath.Join(home, "authorized"), nil, 0o644)
	}()
	if got := d.ask(`{"t":"code","id":"c1"}`); got["t"] != "accepted" {
		t.Fatalf("the login's own end answers the code: %v", got)
	}
}

// detached starts, from a login's script, a process that leaves the
// login's group and holds its output open, its pid in `name`; the test
// ends it.
func detached(t *testing.T, home, name string) string {
	t.Cleanup(func() {
		if raw, err := os.ReadFile(filepath.Join(home, name)); err == nil {
			if pid, _ := strconv.Atoi(strings.TrimSpace(string(raw))); pid > 0 {
				_ = syscall.Kill(pid, syscall.SIGKILL)
			}
		}
	})
	return `setsid sh -c 'echo $$ > "$HOME/` + name + `"; exec sleep 60' &
while [ ! -s "$HOME/` + name + `" ]; do sleep 0.01; done
`
}

// A login whose detached child holds its output open is over at its own
// end, its output held no longer than closeWait: the code is answered
// within its bound and closeWait, and a new sign-in over one still
// running is answered too.
func TestALoginsDetachedChildHoldsNoAnswer(t *testing.T) {
	home := scratchHome(t)
	codeWait := closeWait + time.Second
	putScript(t, home, detached(t, home, "d1")+`echo 'https://claude.example/oauth/authorize?state=s1'
read line
exit 1
`)
	d := serveLive(t, standInSignIn(WayLinkCode, "claude.example"), []string{"standin"}, home,
		func(c *Conn) { c.CodeWait = codeWait })
	if got := d.ask(`{"t":"sign_in","id":"s1"}`); got["t"] != "signing_in" {
		t.Fatalf("signing in: %v", got)
	}
	started := time.Now()
	if got := d.ask(`{"t":"code","id":"c1","code":"wrong#code"}`); got["reason"] != "Stand-in did not take that code; sign in again for a new one." {
		t.Fatalf("the code is refused: %v", got)
	}
	if took := time.Since(started); took >= codeWait+closeWait {
		t.Fatalf("the code is answered within its bound and closeWait: %s", took)
	}

	putScript(t, home, detached(t, home, "d2")+`echo 'https://claude.example/oauth/authorize?state=s2'
read line
`)
	if got := d.ask(`{"t":"sign_in","id":"s2"}`); got["t"] != "signing_in" {
		t.Fatalf("signing in again: %v", got)
	}
	started = time.Now()
	if got := d.ask(`{"t":"sign_in","id":"s3"}`); got["t"] != "signing_in" || got["id"] != "s3" {
		t.Fatalf("a new sign-in ends the one under way and is answered: %v", got)
	}
	if took := time.Since(started); took >= closeWait+2*time.Second {
		t.Fatalf("the new sign-in is answered within closeWait: %s", took)
	}
	if status := d.end(); status != 0 {
		t.Fatalf("the driver ends with its input: %d", status)
	}
}

// A login and a check that end well while a detached child still holds
// their output read as ended well: the code is accepted, so the account is
// read next, and the check is ready.
func TestALoginAndACheckThatEndWellBesideADetachedChildEndWell(t *testing.T) {
	home := scratchHome(t)
	putScript(t, home, detached(t, home, "d1")+`echo 'https://claude.example/oauth/authorize?state=s1'
read line
exit 0
`)
	d := serveLive(t, standInSignIn(WayLinkCode, "claude.example"), []string{"standin"}, home)
	if got := d.ask(`{"t":"sign_in","id":"s1"}`); got["t"] != "signing_in" {
		t.Fatalf("signing in: %v", got)
	}
	if got := d.ask(`{"t":"code","id":"c1","code":"right#code"}`); got["t"] != "accepted" {
		t.Fatalf("a login that ended well is accepted: %v", got)
	}
	d.end()

	home = scratchHome(t)
	p, script := checking(detached(t, home, "d2") + "echo OK")
	putScript(t, home, script)
	d = serveLive(t, p, []string{"standin"}, home)
	if got := d.ask(`{"t":"check","id":"k1"}`); got["t"] != "ready" {
		t.Fatalf("a check that ended well is ready: %v", got)
	}
}

// A device code is held to the shapes the vendors' logins name, and one
// longer than CYFR shows ends the sign-in in the driver's own sentence.
func TestADeviceCodeIsHeldToItsShape(t *testing.T) {
	for _, code := range []string{"ABCD-12345", "WXYZ-9876", "ABCDEFGH-1234567"} {
		home := scratchHome(t)
		putScript(t, home, "echo 'https://auth.example/device'; echo '   "+code+"'; read line")
		d := serveLive(t, standInSignIn(WayDeviceCode, "auth.example"), []string{"standin"}, home)
		if got := d.ask(`{"t":"sign_in","id":"s1"}`); got["t"] != "signing_in" || got["code"] != code {
			t.Fatalf("the code %s is answered: %v", code, got)
		}
		d.end()
	}
	for _, code := range []string{"VISIT-EVILCOM-AND-ENTER-YOUR-PASSKEY", "ABCDEFGH-12345678"} {
		home := scratchHome(t)
		putScript(t, home, "echo 'https://auth.example/device'; echo '"+code+"'; read line")
		d := serveLive(t, standInSignIn(WayDeviceCode, "auth.example"), []string{"standin"}, home)
		if got := d.ask(`{"t":"sign_in","id":"s1"}`); got["t"] != "refused" || got["reason"] != "Stand-in named a device code longer than CYFR shows, so CYFR ended its sign-in." {
			t.Fatalf("the code %s is refused: %v", code, got)
		}
		d.end()
	}
}

func TestALinkCodeLoginGivenNoCodeIsRefusedAndGoesOn(t *testing.T) {
	home := scratchHome(t)
	putScript(t, home, pastedLogin)
	d := serveLive(t, standInSignIn(WayLinkCode, "claude.example"), []string{"standin"}, home)
	d.ask(`{"t":"sign_in","id":"s1"}`)
	if got := d.ask(`{"t":"code","id":"c0"}`); got["t"] != "refused" || got["reason"] != "Stand-in's sign-in takes the code its page shows; paste it." {
		t.Fatalf("a pasted code's login wants one: %v", got)
	}
	if got := d.ask(`{"t":"code","id":"c1","code":"right#code"}`); got["t"] != "accepted" {
		t.Fatalf("the login still takes it: %v", got)
	}
}

func TestALoginPastItsLifeIsKilledAndItsCodeRefused(t *testing.T) {
	home := scratchHome(t)
	putScript(t, home, `sleep 1000 & echo $! > "$HOME/child"
echo 'https://auth.example/device'
echo 'ABCD-EFGH'
wait`)
	d := serveLive(t, standInSignIn(WayDeviceCode, "auth.example"), []string{"standin"}, home,
		func(c *Conn) { c.SignInWait = 300 * time.Millisecond })
	if got := d.ask(`{"t":"sign_in","id":"s1"}`); got["t"] != "signing_in" {
		t.Fatalf("signing in: %v", got)
	}
	if got := d.ask(`{"t":"code","id":"c1"}`); got["t"] != "refused" || got["reason"] != "Stand-in's sign-in was not finished in time; sign in again." {
		t.Fatalf("a login past its life is refused: %v", got)
	}
	if alive(t, home) {
		t.Fatal("the login's group was killed at its life's end")
	}
}

func TestALoginWhoseDriversInputEndsIsKilled(t *testing.T) {
	home := scratchHome(t)
	putScript(t, home, `sleep 1000 & echo $! > "$HOME/child"
echo 'https://claude.example/oauth'
read line`)
	d := serveLive(t, standInSignIn(WayLinkCode, "claude.example"), []string{"standin"}, home)
	if got := d.ask(`{"t":"sign_in","id":"s1"}`); got["t"] != "signing_in" {
		t.Fatalf("signing in: %v", got)
	}
	if status := d.end(); status != 0 {
		t.Fatalf("the driver ends with its input: %d", status)
	}
	if alive(t, home) {
		t.Fatal("the login's group was killed with the driver")
	}
}

func TestALoginThatEndsBeforeNamingItsPageIsRefused(t *testing.T) {
	home := scratchHome(t)
	putScript(t, home, `echo 'login cancelled: no browser'; exit 1`)
	d := serveLive(t, standInSignIn(WayLinkCode, "claude.example"), []string{"standin"}, home)
	if got := d.ask(`{"t":"sign_in","id":"s1"}`); got["t"] != "refused" || got["reason"] != "Stand-in's sign-in ended before it named its page; sign in again." {
		t.Fatalf("refused in the driver's sentence: %v", got)
	}
}

func TestASignInOfAProgramThatSignsInOnlyOnItsTerminalOrIsMissingIsRefused(t *testing.T) {
	home := scratchHome(t)
	d := serveLive(t, standInSignIn(WayLinkCode, "claude.example"), []string{"standin"}, home)
	if got := d.ask(`{"t":"sign_in","id":"s1"}`); got["reason"] != "Stand-in is not installed in this row's folder yet; install it first." {
		t.Fatalf("a missing program: %v", got)
	}
	putScript(t, home, pastedLogin)
	d = serveLive(t, program("standin", "", "", [3]int{1, 0, 0}), []string{"standin"}, home)
	if got := d.ask(`{"t":"sign_in","id":"s1"}`); got["reason"] != "Stand-in signs in only on its own terminal; open it on the Programs page." {
		t.Fatalf("a program with no sign-in declared: %v", got)
	}
	if _, err := os.Stat(filepath.Join(home, "words")); !os.IsNotExist(err) {
		t.Fatalf("nothing ran: %v", err)
	}
}

func checking(script string) (Program, string) {
	p := program("standin", "", "", [3]int{1, 0, 0})
	p.Check = []string{"-p", CheckMessage}
	return p, script
}

func TestACheckSendsItsMessageAndIsReadyWhenTheProgramAnswers(t *testing.T) {
	home := scratchHome(t)
	p, script := checking(`printf '%s\n' "$*" > "$HOME/words"; echo OK`)
	putScript(t, home, script)
	d := serveLive(t, p, []string{"standin"}, home)
	if got := d.ask(`{"t":"check","id":"k1"}`); got["t"] != "ready" || got["id"] != "k1" {
		t.Fatalf("ready: %v", got)
	}
	words, _ := os.ReadFile(filepath.Join(home, "words"))
	if string(words) != "-p "+CheckMessage+"\n" {
		t.Fatalf("the check's words followed the row's command: %q", words)
	}
}

// A check the program fails is refused with the program's own words after
// the driver's kind, its standard error's among them.
func TestACheckTheProgramFailsOrOutlivesIsRefused(t *testing.T) {
	home := scratchHome(t)
	p, script := checking("echo 'quota exhausted' >&2; exit 1")
	putScript(t, home, script)
	d := serveLive(t, p, []string{"standin"}, home)
	if got := d.ask(`{"t":"check","id":"k1"}`); got["t"] != "refused" || got["reason"] != "Stand-in did not answer CYFR's check: quota exhausted" {
		t.Fatalf("refused with the program's words: %v", got)
	}
	putScript(t, home, lingering)
	d = serveLive(t, p, []string{"standin"}, home, func(c *Conn) { c.CheckWait = 300 * time.Millisecond })
	if got := d.ask(`{"t":"check","id":"k2"}`); got["t"] != "refused" || got["reason"] != "Stand-in did not answer CYFR's check within 300ms: Downloading..." {
		t.Fatalf("refused at its bound: %v", got)
	}
	if alive(t, home) {
		t.Fatal("the check's group was killed at its bound")
	}
}

func TestAnUpdateOfAMissingProgramInstallsItAndNamesNoVersionBefore(t *testing.T) {
	home := scratchHome(t)
	if err := os.WriteFile(filepath.Join(home, "version"), []byte("2.1.339"), 0o644); err != nil {
		t.Fatal(err)
	}
	got := update(t, program("standin", installerOf(".local/bin/standin"), `touch "$HOME/updated"`, [3]int{9, 9, 9}), []string{"standin"}, home)
	if got["t"] != "updated" || got["after"] != "2.1.339" || got["before"] != nil {
		t.Fatalf("installed, naming its version after and none before: %v", got)
	}
	prefix, _ := os.ReadFile(filepath.Join(home, "installed"))
	if string(prefix) != filepath.Join(home, ".local")+"\n" {
		t.Fatalf("the installer ran with the row's npm prefix: %q", prefix)
	}
	if _, err := os.Stat(filepath.Join(home, "updated")); !os.IsNotExist(err) {
		t.Fatalf("the updater did not run: %v", err)
	}
	home = scratchHome(t)
	got = update(t, program("standin", `echo 'curl: (6) Could not resolve host' >&2; exit 6`, "", [3]int{1, 0, 0}), []string{"standin"}, home)
	if got["t"] != "refused" || got["reason"] != "Stand-in's installer failed: curl: (6) Could not resolve host" {
		t.Fatalf("a failing installer is refused in its words: %v", got)
	}
}
