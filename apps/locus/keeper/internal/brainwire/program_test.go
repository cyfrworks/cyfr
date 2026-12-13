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
	if os.Getenv(terminalEnv) != "" {
		p := Program{Title: "Stand-in", Word: os.Getenv("STANDIN_WORD"), Install: os.Getenv("STANDIN_INSTALL")}
		os.Exit(Main("cyfr-standin", p, os.Args[1:], nil))
	}
	os.Exit(m.Run())
}

// standIn is a stand-in program: it names the version its home's
// `version` file holds, and otherwise writes the words it was run with to
// `ran` in its home.
const standIn = `#!/bin/sh
for word; do last=$word; done
case "$last" in
--version) if [ -f "$HOME/version" ]; then printf '%s\n' "$(cat "$HOME/version")"; else echo 'no version here'; fi ;;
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

func TestTheVersionIsTheFirstWordThatBeginsWithThreeNumbers(t *testing.T) {
	for output, want := range map[string]string{
		"2.1.337 (Claude Code)\n": "2.1.337",
		"codex-cli 0.174.0\n":     "0.174.0",
		"1.5.25\n":                "1.5.25",
		"opencode v2.4.5\n":       "2.4.5",
		"2026.12.05-a598c04\n":    "2026.12.05-a598c04",
		"Tip: start it with `agent`\n2026.12.05-a598c04": "2026.12.05-a598c04",
		"Usage: claude [options]\n":                      "",
		"1.5 is not three numbers":                       "",
		// A word holding a terminal's sequence is no version.
		"\x1b[1m2.1.337\x1b[0m (Claude Code)\n":          "",
		"2.1.337\x1b[31m-red\x1b[0m\x07 (Claude Code)\n": "",
	} {
		if got := ReadVersion([]byte(output)); got != want {
			t.Errorf("%q reads %q, not %q", output, got, want)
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
		if got := ReadVersion([]byte(word)); got != word {
			t.Errorf("%q reads %q, not itself", word, got)
		}
	}
	for _, word := range v.Invalid {
		if got := ReadVersion([]byte(word)); got != "" {
			t.Errorf("%q reads %q, not as no version", word, got)
		}
	}
}

// program is the test's stand-in driver's program, its version file in
// its home.
func program(word, install, update string, floor [3]int) Program {
	return Program{Title: "Stand-in", Word: word, Install: install, Update: update, VersionWords: []string{"--version"}, Floor: floor}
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
func (d *spawning) Close()                     {}
func (d *spawning) Deadline() <-chan time.Time { return nil }
func (d *spawning) Expired() error             { return nil }
func (d *spawning) Inbox() <-chan func() error { return nil }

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
	status, got, _ := served(t, program("standin", "", "", [3]int{1, 5, 16}), []string{"standin"}, home,
		`{"t":"start","gen":1,"config":{}}`+"\n")
	if status != 0 || len(got) != 1 || got[0]["t"] != "started" || got[0]["version"] != "1.5.16" {
		t.Fatalf("started names 1.5.16: %d %v", status, got)
	}
}

func TestAProgramBelowItsFloorDoesNotStartAndIsNotListed(t *testing.T) {
	home := scratchHome(t)
	put(t, home, ".local/bin/standin", "1.5.15")
	p := program("standin", "", "", [3]int{1, 5, 16})
	status, got, d := served(t, p, []string{"standin"}, home, `{"t":"start","gen":1,"config":{}}`+"\n")
	if status != 1 || len(got) != 1 || got[0]["why"] != "outdated" || len(d.got) != 0 {
		t.Fatalf("a start ends outdated and the driver never runs it: %d %v %v", status, got, d.got)
	}
	// A person's own command, any words after the driver, is held to the
	// same floor: the version is the program's word.
	put(t, home, ".local/bin/npx", "")
	status, got, d = served(t, p, []string{"npx", "-y", "standin@1.5.15"}, home, `{"t":"models","id":"m1"}`+"\n")
	_ = status
	if len(got) != 1 || got[0]["t"] != "refused" || got[0]["reason"] != "Stand-in 1.5.15 is older than 1.5.16, the first CYFR drives; update it on the Programs page." || len(d.got) != 0 {
		t.Fatalf("a listing is refused with the floor's words: %v %v", got, d.got)
	}
}

func TestAProgramThatNamesNoVersionIsUnsupported(t *testing.T) {
	home := scratchHome(t)
	put(t, home, ".local/bin/standin", "")
	status, got, _ := served(t, program("standin", "", "", [3]int{1, 0, 0}), []string{"standin"}, home,
		`{"t":"start","gen":1,"config":{}}`+"\n")
	if status != 1 || len(got) != 1 || got[0]["why"] != "unsupported" {
		t.Fatalf("a start ends unsupported: %d %v", status, got)
	}
}

func TestADrivenStartOfAMissingProgramEndsUnrunnableAndInstallsNothing(t *testing.T) {
	home := scratchHome(t)
	status, got, _ := served(t, program("standin", installerOf(".local/bin/standin"), "", [3]int{1, 0, 0}), []string{"standin"}, home,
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
	status, got, d := served(t, program("~/.opencode/bin/opencode", "", "", [3]int{2, 4, 1}), []string{"~/.opencode/bin/opencode"}, home,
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
	got := update(t, program("standin", "", `echo "$NPM_CONFIG_PREFIX" > "$HOME/prefix"; echo 2.1.337 > "$HOME/version"`, [3]int{9, 9, 9}), []string{"standin"}, home)
	if got["t"] != "updated" || got["before"] != "2.1.323" || got["after"] != "2.1.337" {
		t.Fatalf("updated from 2.1.323 to 2.1.337, whatever the floor: %v", got)
	}
	prefix, _ := os.ReadFile(filepath.Join(home, "prefix"))
	if string(prefix) != filepath.Join(home, ".local")+"\n" {
		t.Fatalf("the updater's npm prefix is the row's own: %q", prefix)
	}
	got = update(t, program("standin", "", "echo nothing newer", [3]int{1, 0, 0}), []string{"standin"}, home)
	if got["t"] != "updated" || got["before"] != "2.1.337" || got["after"] != "2.1.337" {
		t.Fatalf("an update that found nothing newer names one version twice: %v", got)
	}
}

func TestAFailingUpdaterIsRefusedWithItsLastWords(t *testing.T) {
	home := scratchHome(t)
	put(t, home, ".local/bin/standin", "2.1.323")
	got := update(t, program("standin", "", `i=0; while [ $i -lt 400 ]; do echo "line $i of the updater"; i=$((i+1)); done; echo 'Error: EACCES' >&2; exit 3`, [3]int{1, 0, 0}), []string{"standin"}, home)
	reason, _ := got["reason"].(string)
	if got["t"] != "refused" || !strings.HasPrefix(reason, "Stand-in's updater failed: ") || !strings.HasSuffix(reason, "line 399 of the updater\nError: EACCES") {
		t.Fatalf("refused with the updater's last words: %v", got)
	}
	if len(reason) > MaxDetailBytes || strings.Contains(reason, "line 0 of") {
		t.Fatalf("cut to the wire's detail bound from its end: %d bytes", len(reason))
	}
}

// The installer's and the updater's last words reach their refusal as
// plain text, a terminal's colours taken out on that path too.
func TestAFailingInstallerOrUpdaterIsRefusedInPlainWords(t *testing.T) {
	const fail = `printf '\033[31mquota\033[0m exhausted\n' >&2; exit 1`
	for _, installed := range []bool{false, true} {
		home := scratchHome(t)
		want := "Stand-in's installer failed: quota exhausted"
		if installed {
			put(t, home, ".local/bin/standin", "2.1.323")
			want = "Stand-in's updater failed: quota exhausted"
		}
		got := update(t, program("standin", fail, fail, [3]int{1, 0, 0}), []string{"standin"}, home)
		if got["t"] != "refused" || got["reason"] != want {
			t.Errorf("refused with the plain words, %q: %q", want, got)
		}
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
	got := update(t, program("standin", "", lingering, [3]int{1, 0, 0}), []string{"standin"}, home,
		func(c *Conn) { c.UpdateWait = 500 * time.Millisecond })
	if got["t"] != "refused" || got["reason"] != "Stand-in's updater failed: Downloading...\n[CYFR stopped it before it ended.]" {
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
	d := &spawning{c: c, command: c.Runs(program("standin", "", lingering, [3]int{1, 0, 0}), []string{"standin"}, home)}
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
	if status != 0 || len(got) != 1 || got[0]["t"] != "refused" || !strings.HasPrefix(got[0]["reason"].(string), "Stand-in's updater failed: ") {
		t.Fatalf("refused as its driver ends: %d %v", status, got)
	}
	if alive(t, home) {
		t.Fatal("the updater's group was killed")
	}
}

func TestAnUpdateOfARowNotManagedIsRefused(t *testing.T) {
	home := scratchHome(t)
	p := program("standin", installerOf(".local/bin/standin"), `touch "$HOME/updated"`, [3]int{1, 0, 0})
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

// onTerminal runs the test binary as the driver on a terminal of its own,
// with `word` its program word and `install` its installer, the command
// `args`, and answers its status.
func onTerminal(t *testing.T, home, word, install string, args ...string) int {
	t.Helper()
	ptmx, err := os.OpenFile("/dev/ptmx", os.O_RDWR|unix.O_NOCTTY, 0)
	if err != nil {
		t.Skipf("no terminal to run on: %v", err)
	}
	defer ptmx.Close()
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
	defer tty.Close()
	go func() { _, _ = io.Copy(io.Discard, ptmx) }()
	cmd := exec.Command(os.Args[0], args...)
	cmd.Env = append(os.Environ(), terminalEnv+"=1", "STANDIN_WORD="+word, "STANDIN_INSTALL="+install)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = tty, tty, tty
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	err = cmd.Run()
	return status(err)
}

func TestOnTheTerminalAMissingProgramIsInstalledThenRunWithItsWords(t *testing.T) {
	home := scratchHome(t)
	if st := onTerminal(t, home, "standin", installerOf(".local/bin/standin"), "standin", "login", "--device"); st != 0 {
		t.Fatalf("the program ran: %d", st)
	}
	prefix, _ := os.ReadFile(filepath.Join(home, "installed"))
	ran, _ := os.ReadFile(filepath.Join(home, "ran"))
	if string(prefix) != filepath.Join(home, ".local")+"\n" || string(ran) != "login --device\n" {
		t.Fatalf("installed with the row's npm prefix, then run with the words: %q %q", prefix, ran)
	}
	// Present now, it runs with no install.
	_ = os.Remove(filepath.Join(home, "installed"))
	if st := onTerminal(t, home, "standin", installerOf(".local/bin/standin"), "standin", "again"); st != 0 {
		t.Fatalf("the program ran: %d", st)
	}
	if _, err := os.Stat(filepath.Join(home, "installed")); !os.IsNotExist(err) {
		t.Fatalf("a program found is never installed again: %v", err)
	}
}

func TestOnTheTerminalAFailingInstallEndsWithItsStatusAndRunsNothing(t *testing.T) {
	home := scratchHome(t)
	if st := onTerminal(t, home, "standin", `echo 'curl: (6) Could not resolve host'; exit 6`, "standin", "login"); st != 6 {
		t.Fatalf("the install's status: %d", st)
	}
	if _, err := os.Stat(filepath.Join(home, "ran")); !os.IsNotExist(err) {
		t.Fatalf("nothing ran: %v", err)
	}
}

// A program word in the row's folder is managed as written and as the
// box's shell hands it on, `~/` read as the row's folder.
func TestOnTheTerminalAProgramWordInTheRowsFolderIsFoundThere(t *testing.T) {
	word := "~/.opencode/bin/opencode"
	for _, written := range []string{word, "$HOME/.opencode/bin/opencode"} {
		home := scratchHome(t)
		as := strings.Replace(written, "$HOME", home, 1)
		if st := onTerminal(t, home, word, installerOf(".opencode/bin/opencode"), as, "auth", "login"); st != 0 {
			t.Fatalf("%s: the program ran: %d", written, st)
		}
		ran, _ := os.ReadFile(filepath.Join(home, "ran"))
		if string(ran) != "auth login\n" {
			t.Fatalf("%s: installed into the row's folder and run from it: %q", written, ran)
		}
	}
}

func TestAProgramWordInTheRowsFolderIsUpdatedAsTheShellHandsItOn(t *testing.T) {
	home := scratchHome(t)
	put(t, home, ".opencode/bin/opencode", "2.4.1")
	got := update(t, program("~/.opencode/bin/opencode", "", `echo 2.4.5 > "$HOME/version"`, [3]int{2, 4, 1}),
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
	status, got, _ := served(t, program("standin", "", "", [3]int{1, 0, 0}), []string{"standin"}, home,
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
	d := &spawning{c: c, command: c.Runs(program("standin", "", "", [3]int{1, 0, 0}), []string{"standin"}, home)}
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
