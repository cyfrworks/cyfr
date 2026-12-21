// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"bufio"
	"encoding/json"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// live is one driver served command by command, as its holder serves it:
// the test writes a command and reads its answer.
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

// detached starts, from a stand-in's script, a process that leaves its
// group and holds its output open, its pid in `name`; the test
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

// A check's command that ends well while a detached child still holds its
// output reads as ended well.
func TestACheckThatEndsWellBesideADetachedChildEndsWell(t *testing.T) {
	home := scratchHome(t)
	putScript(t, home, `case "$1" in --version) echo 2.1.337; exit 0 ;; esac
`+detached(t, home, "d1")+"echo OK")
	p := program("standin", "", nil, [3]int{1, 0, 0})
	p.Check = []string{"-p"}
	d := serveLive(t, p, []string{"standin"}, home)
	if got := d.ask(`{"t":"check","id":"k1"}`); got["t"] != "ready" {
		t.Fatalf("a check that ended well is ready: %v", got)
	}
}

func TestAnUpdateOfAMissingProgramInstallsItAndNamesNoVersionBefore(t *testing.T) {
	home := scratchHome(t)
	if err := os.WriteFile(filepath.Join(home, "version"), []byte("2.1.339"), 0o644); err != nil {
		t.Fatal(err)
	}
	got := update(t, program("standin", installerOf(".local/bin/standin"), []string{"update"}, [3]int{9, 9, 9}), []string{"standin"}, home)
	if got["t"] != "updated" || got["change"] != "installed" || got["after"] != "2.1.339" || got["before"] != nil {
		t.Fatalf("installed, naming its version after and none before: %v", got)
	}
	prefix, _ := os.ReadFile(filepath.Join(home, "installed"))
	if string(prefix) != filepath.Join(home, ".local")+"\n" {
		t.Fatalf("the installer ran with the row's npm prefix: %q", prefix)
	}
}

// login is a stand-in's login on a terminal: it keeps the words it was run
// with and what its sign-in set in its environment, writes what `says`
// holds, and keeps the line typed to it.
const login = `printf '%s\n' "$*" > "$HOME/ran"
printf '%s\n' "${NO_OPEN_BROWSER-unset}" > "$HOME/env"
cat "$HOME/says"
printf '\001'
read line
printf '%s\n' "$line" > "$HOME/typed"
`

// programLogins are what the five programs' own logins write
// (tests/fixtures/program_logins.json).
func programLogins(t *testing.T) map[string]string {
	t.Helper()
	raw, err := os.ReadFile("../../../../../tests/fixtures/program_logins.json")
	if err != nil {
		t.Fatal(err)
	}
	var v struct {
		Logins []struct{ Program, Writes string } `json:"logins"`
	}
	if err := json.Unmarshal(raw, &v); err != nil || len(v.Logins) != 5 {
		t.Fatalf("the five programs' logins: %d, %v", len(v.Logins), err)
	}
	says := map[string]string{}
	for _, l := range v.Logins {
		says[l.Program] = l.Writes
	}
	return says
}

// A sign-in is the program's own login on the person's terminal: started
// with the one word, it runs with the words and the environment its driver
// holds, and the terminal is its own, whatever it writes, each program's
// own screen or one of another colour and tongue, reaching the person as
// written and what they type reaching it. A program opened with any other
// words is given them, and nothing more.
func TestTheSignInWordRunsTheProgramsOwnLoginOnTheTerminal(t *testing.T) {
	type opened struct{ says, word, ran, env string }
	cases := map[string]opened{
		"reworded": {"\x1b[1;35mWeiter unter\x1b[0m https://vendor.example/a?state=s\n> ", SignInWord, "auth login", "1"},
		"own":      {"Usage\n", "--help", "--help", "unset"},
	}
	for program, says := range programLogins(t) {
		cases[program] = opened{says, SignInWord, "auth login", "1"}
	}
	for name, c := range cases {
		home := scratchHome(t)
		putScript(t, home, login)
		if err := os.WriteFile(filepath.Join(home, "says"), []byte(c.says), 0o600); err != nil {
			t.Fatal(err)
		}
		shown, st := followed(t, []string{"standin", c.word}, "typed by the person\r")
		if st != 0 {
			t.Fatalf("%s: the login ran on the terminal: %d, %q", name, st, shown)
		}
		if !strings.HasPrefix(shown, strings.ReplaceAll(c.says, "\n", "\r\n")+"\x01") {
			t.Fatalf("%s: what it writes reaches the person as written: %q", name, shown)
		}
		for file, want := range map[string]string{"ran": c.ran, "env": c.env, "typed": "typed by the person"} {
			if got, _ := os.ReadFile(filepath.Join(home, file)); string(got) != want+"\n" {
				t.Fatalf("%s: %s, opened with %q: %q, not %q", name, file, c.word, got, want)
			}
		}
	}
}

// A variable the driver sets for its login stands there once, as the
// driver set it, though the row names it too: some programs read the first
// of two and some the last.
func TestALoginsEnvironmentIsTheDriversOverTheRowsOwn(t *testing.T) {
	home := scratchHome(t)
	putScript(t, home, `tr '\0' '\n' < /proc/$$/environ | grep '^NO_OPEN_BROWSER' > "$HOME/named"`)
	t.Setenv("NO_OPEN_BROWSER", "")
	t.Setenv("NO_OPEN_BROWSER_TOO", "the row's")
	if shown, st := followed(t, []string{"standin", SignInWord}, ""); st != 0 {
		t.Fatalf("the login ran: %d, %q", st, shown)
	}
	named, _ := os.ReadFile(filepath.Join(home, "named"))
	if got := strings.Fields(strings.ReplaceAll(string(named), "the row's", "row")); !slices.Equal(got, []string{"NO_OPEN_BROWSER_TOO=row", "NO_OPEN_BROWSER=1"}) {
		t.Fatalf("one value of the driver's, and the row's other variables as they were: %q", got)
	}
}

// followed runs the stand-in's driver on a terminal, types `line` once the
// program has written what it says, and answers what the terminal showed and
// the driver's status.
func followed(t *testing.T, command []string, line string) (string, int) {
	t.Helper()
	ptmx, tty := terminal(t)
	cmd := exec.Command(os.Args[0], command...)
	cmd.Env = append(os.Environ(), terminalEnv+"=1", "STANDIN_WORD=standin")
	cmd.Stdin, cmd.Stdout, cmd.Stderr = tty, tty, tty
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	var shown strings.Builder
	read := make(chan struct{})
	go func() {
		defer close(read)
		buf := make([]byte, 4096)
		for typed := false; ; {
			n, err := ptmx.Read(buf)
			shown.Write(buf[:n])
			if err != nil {
				return
			}
			if !typed && strings.HasSuffix(shown.String(), "\x01") {
				typed = true
				_, _ = ptmx.Write([]byte(line))
			}
		}
	}()
	err := cmd.Wait()
	_ = tty.Close()
	<-read
	return shown.String(), status(err)
}
