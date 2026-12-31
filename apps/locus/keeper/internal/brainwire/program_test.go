// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// terminalEnv runs the test binary as a driver on a terminal (TestMain),
// its program the one the environment names.
const terminalEnv = "BRAINWIRE_TEST_TERMINAL"

func TestMain(m *testing.M) {
	markSpace()
	if os.Getenv(terminalEnv) != "" {
		p := Program{Title: "Stand-in", Word: os.Getenv("STANDIN_WORD"), Install: os.Getenv("STANDIN_INSTALL"),
			SignIn: []string{"auth", "login"}}
		os.Exit(Main("cyfr-standin", p, os.Args[1:], nil))
	}
	os.Exit(m.Run())
}

// standIn is a stand-in program: it names the version its home's
// `version` file holds, runs its home's `updater` to update, and otherwise writes the words it was run with to
// `ran` in its home.
const standIn = `#!/bin/sh
for word; do last=$word; done
case "$last" in
--version) if [ -f "$HOME/version" ]; then printf '%s\n' "$(cat "$HOME/version")"; else echo 'no version here'; fi ;;
update) sh "$HOME/updater" ;;
*) printf '%s\n' "$*" > "$HOME/ran" ;;
esac
`

// scratchHome is a row's folder for the test, its `~/.local/bin` first on
// PATH as a kept program's box puts it.
func scratchHome(t *testing.T) string {
	t.Helper()
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("PATH", filepath.Join(home, ".local", "bin")+":/usr/bin:/bin")
	t.Setenv("NPM_CONFIG_PREFIX", "/work/.local")
	return home
}

// put writes a stand-in program at `path` in `home`, naming `version`.
func put(t *testing.T, home, path, version string) {
	t.Helper()
	full := filepath.Join(home, path)
	if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(full, []byte(standIn), 0o755); err != nil {
		t.Fatal(err)
	}
	if version != "" {
		if err := os.WriteFile(filepath.Join(home, "version"), []byte(version), 0o644); err != nil {
			t.Fatal(err)
		}
	}
}

// installerOf is a stand-in installer: it records its npm prefix in the
// home's `installed` and puts the stand-in program at `path`.
func installerOf(path string) string {
	return fmt.Sprintf(`echo "$NPM_CONFIG_PREFIX" > "$HOME/installed" && mkdir -p "$(dirname "$HOME/%[1]s")" && cat > "$HOME/%[1]s" <<'EOF'
%[2]sEOF
chmod 755 "$HOME/%[1]s"`, path, standIn)
}

// Each program's version is the whole line it writes: the same version among
// other words is none, whatever they say.
func TestTheVersionIsTheWholeLineTheProgramWrites(t *testing.T) {
	for _, c := range []struct{ line, output, version string }{
		{"%s (Claude Code)", "2.1.353 (Claude Code)\n", "2.1.353"},
		{"codex-cli %s", "codex-cli 0.179.0\n", "0.179.0"},
		{"%s", "1.6.1\n", "1.6.1"},
		{"opencode v%s", "opencode v2.6.6\n", "2.6.6"},
		{"%s", "2026.12.15-99da7c2\n", "2026.12.15-99da7c2"},
		{"%s", "Tip: start it with `agent`\n2026.12.15-99da7c2\n", ""},
		{"codex-cli %s", "Update available! 0.180.0\ncodex-cli 0.179.0\n", ""},
		{"codex-cli %s", "0.179.0\n", ""},
		{"%s (Claude Code)", "2.1.353 (Claude Code) is out of date\n", ""},
		{"grok %s (*", "grok 2.0.25 (d45bc0d81417, public 1.0.116) [unified]\n", "2.0.25"},
		{"grok %s (*", "grok 2.0.25\n", ""},
		{"grok %s (*", "grok 2.0.25 (d45bc0d81417)\nUpdate available: 2.0.26\n", ""},
		{"%s", "1.5 is not three numbers", ""},
		{"%s", "", ""},
		// A word holding a terminal's sequence is no version.
		{"%s (Claude Code)", "\x1b[1m2.1.337\x1b[0m (Claude Code)\n", ""},
		{"%s (Claude Code)", "2.1.337\x1b[31m-red\x1b[0m\x07 (Claude Code)\n", ""},
	} {
		if got := readVersionLine(c.line, []byte(c.output)); got != c.version {
			t.Errorf("%q reads %q, not %q", c.output, got, c.version)
		}
	}
}

// A version is the vector's grammar or none: its pattern is the vector's,
// each valid word reads as itself and each invalid one as no version, an
// address or a control character in it included.
func TestAVersionIsTheVectorsGrammarOrNothing(t *testing.T) {
	v := loadWireVectors(t).ProgramVersion
	if versionWord.String() != v.Pattern || maxVersionBytes != v.MaxBytes || len(v.Valid) == 0 || len(v.Invalid) == 0 {
		t.Errorf("the version's grammar is the vector's: %q of %d bytes, not %q of %d", versionWord.String(), maxVersionBytes, v.Pattern, v.MaxBytes)
	}
	for _, word := range v.Valid {
		if got := readVersionLine("%s", []byte(word)); got != word {
			t.Errorf("%q reads %q, not itself", word, got)
		}
	}
	for _, word := range v.Invalid {
		if got := readVersionLine("%s", []byte(word)); got != "" {
			t.Errorf("%q reads %q, not as no version", word, got)
		}
	}
}

// program is the test's stand-in driver's program, its version file in
// its home.
func program(word, install string, update []string, floor [3]int) Program {
	return Program{Title: "Stand-in", Word: word, Install: install, Update: update, VersionWords: []string{"--version"}, VersionLine: "%s", Floor: floor}
}

// spawning is a driver whose start runs its program, as every driver's
// does through Spawn, and whose listing answers an empty one.
type spawning struct {
	c       *Conn
	command []string
	p       *Process
	got     []string
}

func (d *spawning) Command(t string, members map[string]json.RawMessage) error {
	d.got = append(d.got, t)
	switch t {
	case "start":
		p, err := d.c.Spawn(append(append([]string{}, d.command...), "serve"))
		if err != nil {
			return Fail(1, WhyUnrunnable, "")
		}
		d.p = p
		return d.c.Emit(NewEvent("started").Set("session", "s").Set("fresh", true).Set("held", []string{}).SetOptional("version", d.c.Version()))
	case "models":
		return d.c.Emit(NewEvent("models").Set("id", Str(members, "id")).Set("models", []Model{}).Set("access", []Choice{}))
	}
	return nil
}
func (d *spawning) Process() *Process          { return nil }
func (d *spawning) Line([]byte) error          { return nil }
func (d *spawning) Ended() error               { return nil }
func (d *spawning) Deadline() <-chan time.Time { return nil }
func (d *spawning) Expired() error             { return nil }
func (d *spawning) Inbox() <-chan func() error { return nil }
func (d *spawning) Begins([]byte) bool         { return false }
func (d *spawning) Quiet() bool                { return false }
func (d *spawning) Over() error                { return nil }
func (d *spawning) Close() {
	if d.p != nil {
		d.p.Stop()
	}
}

// served runs one driver bound to `p` and `command` in `home` on the
// command `in`, its input held open until it has answered, as the holder
// holds it, answering its status and the events it wrote after hello.
func served(t *testing.T, p Program, command []string, home string, in string, set ...func(*Conn)) (int, []map[string]any, *spawning) {
	t.Helper()
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	c := NewConn("cyfr-standin", outW, io.Discard)
	for _, f := range set {
		f(c)
	}
	d := &spawning{c: c, command: c.Runs(p, command, home)}
	done := make(chan int, 1)
	go func() {
		done <- Serve(c, d, inR, nil)
		_ = outW.Close()
	}()
	answered := make(chan struct{})
	go func() {
		_, _ = inW.Write([]byte(in))
		<-answered
		_ = inW.Close()
	}()
	status, got := readEvents(t, outR, done, answered)
	return status, got, d
}

// readEvents reads the events a driver writes after its hello, and its
// status once it has ended.
// `answered`, when there is one, closes at the first.
func readEvents(t *testing.T, r io.Reader, done chan int, answered chan struct{}) (int, []map[string]any) {
	t.Helper()
	var got []map[string]any
	defer func() {
		if answered != nil && len(got) == 0 {
			close(answered)
		}
	}()
	scanner := bufio.NewScanner(r)
	scanner.Buffer(make([]byte, 64<<10), 2*MaxLineBytes)
	for scanner.Scan() {
		line := scanner.Bytes()
		if _, _, err := ReadLine(line, Events); err != nil {
			t.Fatalf("a line the wire does not read (%v): %s", err, line)
		}
		var e map[string]any
		_ = json.Unmarshal(line, &e)
		if e["t"] != "hello" {
			got = append(got, e)
			if answered != nil && len(got) == 1 {
				close(answered)
			}
		}
	}
	return <-done, got
}

func TestAStartAtTheFloorNamesTheProgramsVersion(t *testing.T) {
	home := scratchHome(t)
	put(t, home, ".local/bin/standin", "1.5.16")
	status, got, _ := served(t, program("standin", "", nil, [3]int{1, 5, 16}), []string{"standin"}, home,
		`{"t":"start","gen":1,"config":{}}`+"\n")
	if status != 0 || len(got) != 1 || got[0]["t"] != "started" || got[0]["version"] != "1.5.16" {
		t.Fatalf("started names 1.5.16: %d %v", status, got)
	}
}

func TestAProgramBelowItsFloorDoesNotStartAndIsNotListed(t *testing.T) {
	home := scratchHome(t)
	put(t, home, ".local/bin/standin", "1.5.15")
	p := program("standin", "", nil, [3]int{1, 5, 16})
	status, got, d := served(t, p, []string{"standin"}, home, `{"t":"start","gen":1,"config":{}}`+"\n")
	if status != 1 || len(got) != 1 || got[0]["why"] != "outdated" || len(d.got) != 0 {
		t.Fatalf("a start ends outdated and the driver never runs it: %d %v %v", status, got, d.got)
	}
	// A person's own command, any words after the driver, is held to the
	// same floor: the version is the program's word.
	put(t, home, ".local/bin/npx", "")
	status, got, d = served(t, p, []string{"npx", "-y", "standin@1.5.15"}, home, `{"t":"models","id":"m1"}`+"\n")
	_ = status
	if len(got) != 1 || got[0]["t"] != "refused" || got[0]["reason"] != "Stand-in 1.5.15 is older than 1.5.16, the first CYFR drives." || len(d.got) != 0 {
		t.Fatalf("a listing is refused with the floor's words: %v %v", got, d.got)
	}
}

func TestAProgramThatNamesNoVersionIsUnsupported(t *testing.T) {
	home := scratchHome(t)
	put(t, home, ".local/bin/standin", "")
	status, got, _ := served(t, program("standin", "", nil, [3]int{1, 0, 0}), []string{"standin"}, home,
		`{"t":"start","gen":1,"config":{}}`+"\n")
	if status != 1 || len(got) != 1 || got[0]["why"] != "unsupported" {
		t.Fatalf("a start ends unsupported: %d %v", status, got)
	}
}

func TestADrivenStartOfAMissingProgramEndsUnrunnableAndInstallsNothing(t *testing.T) {
	home := scratchHome(t)
	status, got, _ := served(t, program("standin", installerOf(".local/bin/standin"), nil, [3]int{1, 0, 0}), []string{"standin"}, home,
		`{"t":"start","gen":1,"config":{}}`+"\n")
	if status != 1 || len(got) != 1 || got[0]["why"] != "unrunnable" {
		t.Fatalf("a start ends unrunnable: %d %v", status, got)
	}
	if _, err := os.Stat(filepath.Join(home, "installed")); !os.IsNotExist(err) {
		t.Fatalf("the installer never ran: %v", err)
	}
}

func TestAProgramWordInTheRowsFolderIsFoundThere(t *testing.T) {
	home := scratchHome(t)
	put(t, home, ".opencode/bin/opencode", "2.4.5")
	status, got, d := served(t, program("~/.opencode/bin/opencode", "", nil, [3]int{2, 4, 1}), []string{"~/.opencode/bin/opencode"}, home,
		`{"t":"start","gen":1,"config":{}}`+"\n")
	if status != 0 || len(got) != 1 || got[0]["version"] != "2.4.5" {
		t.Fatalf("the program in the row's folder starts: %d %v", status, got)
	}
	<-d.p.Done
	ran, err := os.ReadFile(filepath.Join(home, "ran"))
	if err != nil || string(ran) != "serve\n" {
		t.Fatalf("the driver ran it from the row's folder: %q %v", ran, err)
	}
}

// update serves one `update` and answers the driver's answer.
func update(t *testing.T, p Program, command []string, home string, set ...func(*Conn)) map[string]any {
	t.Helper()
	_, got, _ := served(t, p, command, home, `{"t":"update","id":"u1"}`+"\n", set...)
	if len(got) != 1 {
		t.Fatalf("one answer: %v", got)
	}
	return got[0]
}

func TestAnUpdateAnswersTheVersionsBeforeAndAfter(t *testing.T) {
	home := scratchHome(t)
	put(t, home, ".local/bin/standin", "2.1.323")
	updater(t, home, `echo "$NPM_CONFIG_PREFIX" > "$HOME/prefix"; echo 2.1.337 > "$HOME/version"`)
	got := update(t, updatable([3]int{9, 9, 9}), []string{"standin"}, home)
	if got["t"] != "updated" || got["change"] != "changed" || got["before"] != "2.1.323" || got["after"] != "2.1.337" {
		t.Fatalf("updated from 2.1.323 to 2.1.337, whatever the floor: %v", got)
	}
	prefix, _ := os.ReadFile(filepath.Join(home, "prefix"))
	if string(prefix) != filepath.Join(home, ".local")+"\n" {
		t.Fatalf("the updater's npm prefix is the row's own: %q", prefix)
	}
	// Its words change nothing: the version it leaves does.
	updater(t, home, "echo Successfully updated to 9.9.9")
	got = update(t, updatable([3]int{1, 0, 0}), []string{"standin"}, home)
	if got["t"] != "updated" || got["change"] != "unchanged" || got["before"] != "2.1.337" || got["after"] != "2.1.337" {
		t.Fatalf("an update that found nothing newer names one version twice: %v", got)
	}
}

// updater is what the home's stand-in runs to update.
func updater(t *testing.T, home, script string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(home, "updater"), []byte(script), 0o644); err != nil {
		t.Fatal(err)
	}
}

func updatable(floor [3]int) Program { return program("standin", "", []string{"update"}, floor) }

// What an installer or an updater did is read from the program it left: its
// refusal is the driver's sentence and how the program stands, with none of
// its words, and one that ended well leaving no version to read claims
// neither.
func TestAnUpdateSaysWhatItLeft(t *testing.T) {
	const words = `echo 'Successfully updated to 9.9.9'; echo 'Error: EACCES' >&2; `
	for _, c := range []struct {
		name, installer, updater string
		wants                    map[string]any
	}{
		{"a failing installer", words + "exit 6", "", map[string]any{"t": "refused", "reason": "Stand-in's installer did not finish. Install it again.", "program": "missing"}},
		{"an installer that installs nothing", words + "exit 0", "", map[string]any{"t": "refused", "reason": "Stand-in's installer left no program CYFR can run. Install it again.", "program": "missing"}},
		{"a failing updater", "", words + "exit 3", map[string]any{"t": "refused", "reason": "Stand-in's updater did not finish. Try Update again. If it fails again, reset its folder, then install it again.", "program": "available", "version": "2.1.323"}},
		{"a failing updater that replaced the program", "", `echo 2.1.337 > "$HOME/version"; exit 1`, map[string]any{"t": "refused", "reason": "Stand-in's updater did not finish. Try Update again. If it fails again, reset its folder, then install it again.", "program": "available", "version": "2.1.337"}},
		{"an updater a signal ended", "", `kill -KILL $PPID`, map[string]any{"t": "refused", "reason": "Stand-in's updater was stopped before it finished. Try Update again. If it fails again, reset its folder, then install it again.", "program": "available", "version": "2.1.323"}},
		{"an updater that broke the program", "", words + `rm "$HOME/.local/bin/standin"; exit 0`, map[string]any{"t": "refused", "reason": "Stand-in's updater left no program CYFR can run. Install it again.", "program": "missing"}},
		{"an updater that left no version", "", words + `echo soon > "$HOME/version"`, map[string]any{"t": "updated", "change": "unknown", "before": "2.1.323"}},
		{"an installer that left no version", installerOf(".local/bin/standin"), "", map[string]any{"t": "updated", "change": "unknown"}},
	} {
		t.Run(c.name, func(t *testing.T) {
			home := scratchHome(t)
			if c.updater != "" {
				put(t, home, ".local/bin/standin", "2.1.323")
				updater(t, home, c.updater)
			}
			c.wants["id"] = "u1"
			got := update(t, program("standin", c.installer, []string{"update"}, [3]int{1, 0, 0}), []string{"standin"}, home)
			if !reflect.DeepEqual(got, c.wants) {
				t.Fatalf("%v, not %v", got, c.wants)
			}
		})
	}
}

// A program that is there and cannot be run, or names no version, is not
// updated: neither command runs.
func TestAnUpdateOfAProgramItCannotReadRunsNothing(t *testing.T) {
	home := scratchHome(t)
	put(t, home, ".local/bin/standin", "")
	updater(t, home, `touch "$HOME/updated"`)
	p := program("standin", `touch "$HOME/updated"`, []string{"update"}, [3]int{1, 0, 0})
	if got := update(t, p, []string{"standin"}, home); got["program"] != "unknown" || got["reason"] != "Stand-in named no version CYFR reads, so it was not updated. Try Update again. If it fails again, reset its folder, then install it again." {
		t.Fatalf("no version: %v", got)
	}
	_ = os.Chmod(filepath.Join(home, ".local", "bin", "standin"), 0o644)
	if got := update(t, p, []string{"standin"}, home); got["program"] != "blocked" || got["reason"] != "Stand-in is in its folder and cannot be run. Reset its folder, then install it again." {
		t.Fatalf("blocked: %v", got)
	}
	if _, err := os.Stat(filepath.Join(home, "updated")); !os.IsNotExist(err) {
		t.Fatalf("nothing ran: %v", err)
	}
}

// alive says whether the process the updater left in `home`'s `child`
// still runs.
func alive(t *testing.T, home string) bool {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(home, "child"))
	if err != nil {
		t.Fatalf("the updater's child: %v", err)
	}
	pid, _ := strconv.Atoi(strings.TrimSpace(string(raw)))
	// A killed child is reaped by whoever adopts it: until then it is a
	// zombie, which no longer runs.
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); time.Sleep(20 * time.Millisecond) { // sleep-ok: a bounded poll for the kernel's reaping
		stat, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
		if err != nil || strings.Contains(string(stat), ") Z ") {
			return false
		}
	}
	return true
}

// lingering is an updater that starts a child of its own and waits.
const lingering = `sleep 1000 & echo $! > "$HOME/child"; echo 'Downloading...'; wait`

func TestAnUpdaterPastItsBoundHasItsGroupKilledAndIsRefused(t *testing.T) {
	home := scratchHome(t)
	put(t, home, ".local/bin/standin", "2.1.323")
	updater(t, home, lingering)
	got := update(t, updatable([3]int{1, 0, 0}), []string{"standin"}, home,
		func(c *Conn) { c.UpdateWait = 500 * time.Millisecond })
	if got["t"] != "refused" || got["reason"] != "Stand-in's updater took too long, so CYFR stopped it. Try Update again. If it fails again, reset its folder, then install it again." || got["program"] != "available" {
		t.Fatalf("refused at the bound: %v", got)
	}
	if alive(t, home) {
		t.Fatal("the updater's group was killed")
	}
}

func TestAnUpdaterWhoseDriversInputEndsHasItsGroupKilledAndIsRefused(t *testing.T) {
	home := scratchHome(t)
	put(t, home, ".local/bin/standin", "2.1.323")
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	c := NewConn("cyfr-standin", outW, io.Discard)
	updater(t, home, lingering)
	d := &spawning{c: c, command: c.Runs(updatable([3]int{1, 0, 0}), []string{"standin"}, home)}
	done := make(chan int, 1)
	go func() {
		done <- Serve(c, d, inR, nil)
		_ = outW.Close()
	}()
	type ended struct {
		status int
		got    []map[string]any
	}
	read := make(chan ended, 1)
	go func() {
		status, got := readEvents(t, outR, done, nil)
		read <- ended{status, got}
	}()
	if _, err := inW.Write([]byte(`{"t":"update","id":"u1"}` + "\n")); err != nil {
		t.Fatal(err)
	}
	// The input ends once the updater has started its child.
	for deadline := time.Now().Add(10 * time.Second); ; time.Sleep(10 * time.Millisecond) { // sleep-ok: a bounded poll for the updater's own file
		if _, err := os.Stat(filepath.Join(home, "child")); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the updater never started")
		}
	}
	_ = inW.Close()
	e := <-read
	status, got := e.status, e.got
	if status != 0 || len(got) != 1 || got[0]["t"] != "refused" || got[0]["reason"] != "Stand-in's updater took too long, so CYFR stopped it. Try Update again. If it fails again, reset its folder, then install it again." {
		t.Fatalf("refused as its driver ends: %d %v", status, got)
	}
	if alive(t, home) {
		t.Fatal("the updater's group was killed")
	}
}

func TestAnUpdateOfARowNotManagedIsRefused(t *testing.T) {
	home := scratchHome(t)
	p := program("standin", installerOf(".local/bin/standin"), []string{"update"}, [3]int{1, 0, 0})
	got := update(t, p, []string{"npx", "-y", "standin@2.1.323"}, home)
	if got["t"] != "refused" || got["reason"] != "This row's command does not run Stand-in as its installer leaves it, so CYFR does not update it. Edit it to `cyfr-standin standin`." {
		t.Fatalf("a row that is not managed: %v", got)
	}
	for _, f := range []string{"updated", "installed"} {
		if _, err := os.Stat(filepath.Join(home, f)); !os.IsNotExist(err) {
			t.Fatalf("neither the updater nor the installer ran: %s %v", f, err)
		}
	}
}

// terminal opens a pseudo-terminal: its far end, and the end a program runs
// on.
func terminal(t *testing.T) (*os.File, *os.File) {
	t.Helper()
	ptmx, err := os.OpenFile("/dev/ptmx", os.O_RDWR|unix.O_NOCTTY, 0)
	if err != nil {
		t.Skipf("no terminal to run on: %v", err)
	}
	t.Cleanup(func() { _ = ptmx.Close() })
	if err := unix.IoctlSetPointerInt(int(ptmx.Fd()), unix.TIOCSPTLCK, 0); err != nil {
		t.Fatal(err)
	}
	n, err := unix.IoctlGetInt(int(ptmx.Fd()), unix.TIOCGPTN)
	if err != nil {
		t.Fatal(err)
	}
	tty, err := os.OpenFile(fmt.Sprintf("/dev/pts/%d", n), os.O_RDWR|unix.O_NOCTTY, 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = tty.Close() })
	return ptmx, tty
}

// onTerminal runs the test binary as the driver on a terminal of its own,
// with `word` its program word and `install` its installer, the command
// `args`, and answers its status.
func onTerminal(t *testing.T, home, word, install string, args ...string) int {
	t.Helper()
	ptmx, tty := terminal(t)
	go func() { _, _ = io.Copy(io.Discard, ptmx) }()
	cmd := exec.Command(os.Args[0], args...)
	cmd.Env = append(os.Environ(), terminalEnv+"=1", "STANDIN_WORD="+word, "STANDIN_INSTALL="+install)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = tty, tty, tty
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	return status(cmd.Run())
}

// The terminal installs nothing: a program that is not there is said, and
// one that is runs with its words.
func TestOnTheTerminalAProgramRunsWithItsWordsAndIsNeverInstalled(t *testing.T) {
	word := "~/.opencode/bin/opencode"
	for _, written := range []string{word, "$HOME/.opencode/bin/opencode"} {
		home := scratchHome(t)
		as := strings.Replace(written, "$HOME", home, 1)
		if st := onTerminal(t, home, word, installerOf(".opencode/bin/opencode"), as, "auth", "login"); st != 127 {
			t.Fatalf("%s: not there: %d", written, st)
		}
		if _, err := os.Stat(filepath.Join(home, "installed")); !os.IsNotExist(err) {
			t.Fatalf("the installer never ran: %v", err)
		}
		put(t, home, ".opencode/bin/opencode", "2.4.5")
		if st := onTerminal(t, home, word, installerOf(".opencode/bin/opencode"), as, "auth", "login"); st != 0 {
			t.Fatalf("%s: the program ran: %d", written, st)
		}
		if ran, _ := os.ReadFile(filepath.Join(home, "ran")); string(ran) != "auth login\n" {
			t.Fatalf("%s: run from the row's folder with its words: %q", written, ran)
		}
	}
}

func TestAProgramWordInTheRowsFolderIsUpdatedAsTheShellHandsItOn(t *testing.T) {
	home := scratchHome(t)
	put(t, home, ".opencode/bin/opencode", "2.4.1")
	updater(t, home, `echo 2.4.5 > "$HOME/version"`)
	got := update(t, program("~/.opencode/bin/opencode", "", []string{"update"}, [3]int{2, 4, 1}),
		[]string{filepath.Join(home, ".opencode", "bin", "opencode")}, home)
	if got["t"] != "updated" || got["before"] != "2.4.1" || got["after"] != "2.4.5" {
		t.Fatalf("a row whose shell read its `~/` is managed: %v", got)
	}
}

// hangingOnItsVersion is a stand-in program that never names its version:
// it starts a child of its own, writes the child's pid to its home's
// `child`, and waits.
const hangingOnItsVersion = `#!/bin/sh
sleep 1000 & echo $! > "$HOME/child"; wait
`

func putHanging(t *testing.T, home string) {
	t.Helper()
	path := filepath.Join(home, ".local", "bin", "standin")
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(hangingOnItsVersion), 0o755); err != nil {
		t.Fatal(err)
	}
}

// A program that hangs on its version words is ended at the version read's
// bound, its process group with it, and its start is unsupported.
func TestAProgramHangingOnItsVersionIsEndedAtTheBoundAndUnsupported(t *testing.T) {
	home := scratchHome(t)
	putHanging(t, home)
	status, got, _ := served(t, program("standin", "", nil, [3]int{1, 0, 0}), []string{"standin"}, home,
		`{"t":"start","gen":1,"config":{}}`+"\n", func(c *Conn) { c.VersionWait = 300 * time.Millisecond })
	if status != 1 || len(got) != 1 || got[0]["why"] != "unsupported" {
		t.Fatalf("the start ends unsupported at the bound: %d %v", status, got)
	}
	if alive(t, home) {
		t.Fatal("the version read's group was killed")
	}
}

// The driver's input ending while the version is read ends the driver at
// once, the version read's process group with it, and nothing is written.
func TestADriverWhoseInputEndsWhileItReadsTheVersionEndsAtOnceAndLeavesNoProcess(t *testing.T) {
	home := scratchHome(t)
	putHanging(t, home)
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	c := NewConn("cyfr-standin", outW, io.Discard)
	d := &spawning{c: c, command: c.Runs(program("standin", "", nil, [3]int{1, 0, 0}), []string{"standin"}, home)}
	done := make(chan int, 1)
	go func() {
		done <- Serve(c, d, inR, nil)
		_ = outW.Close()
	}()
	type ended struct {
		status int
		got    []map[string]any
	}
	read := make(chan ended, 1)
	go func() {
		status, got := readEvents(t, outR, done, nil)
		read <- ended{status, got}
	}()
	if _, err := inW.Write([]byte(`{"t":"start","gen":1,"config":{}}` + "\n")); err != nil {
		t.Fatal(err)
	}
	for deadline := time.Now().Add(10 * time.Second); ; time.Sleep(10 * time.Millisecond) { // sleep-ok: a bounded poll for the stand-in's own file
		if _, err := os.Stat(filepath.Join(home, "child")); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the version read never started")
		}
	}
	closed := time.Now()
	_ = inW.Close()
	var e ended
	select {
	case e = <-read:
	case <-time.After(5 * time.Second):
		t.Fatal("the driver did not end at once")
	}
	if took := time.Since(closed); e.status != 0 || len(e.got) != 0 || len(d.got) != 0 || took > 2*time.Second {
		t.Fatalf("the driver ends at once, writing nothing and starting nothing: %d %v %v %v", e.status, e.got, d.got, took)
	}
	if alive(t, home) {
		t.Fatal("the version read's group was killed")
	}
}
