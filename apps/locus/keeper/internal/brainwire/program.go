// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode/utf8"
)

// Program is what a driver knows of its program beyond its protocol, held
// once for each driver: the program's title as a person reads it, its word
// in a managed command, its vendor's own commands to install and to update
// it, the words with which it names its version, the floor, the oldest
// version the driver was proved against, how it signs in without a
// terminal and the words that send it one short message. Nothing else of
// a vendor's release is CYFR's: the vendor's installer puts the program in
// the row's folder and the vendor's updater replaces it there.
type Program struct {
	Title string
	// Word names the program where its vendor's installer leaves it: a name
	// found on the box's PATH, or a path in the row's folder beginning with
	// `~/`. A row whose command is its driver then this word is managed:
	// installed on its terminal and updated by `update`.
	Word string
	// Install and Update are shell commands, run through the image's
	// shell with the row's folder as HOME (installEnv).
	Install, Update string
	// VersionWords follow the row's command to make the program name its
	// version.
	VersionWords []string
	Floor        [3]int
	// SignIn is the vendor's own login run without a terminal (signin.go),
	// its Way "" for a program that signs in only on its terminal.
	SignIn SignIn
	// Check follows the row's command to send the program one short
	// message, which it answers on its output and ends (signin.go).
	Check []string
}

const (
	// VersionWait bounds the program's naming of its version (the
	// vector's version_wait_ms).
	VersionWait = time.Minute
	// UpdateWait bounds the program's installer or updater (the vector's
	// update_wait_ms), the ten minutes a vendor's download of a few
	// hundred megabytes is given.
	UpdateWait = 10 * time.Minute
	// outputKept is how much of an updater's last output is kept for its
	// refusal, before it is cut to the wire's detail bound.
	outputKept = 64 << 10
)

// versionWord is a word naming a version: three dotted numbers first.
var versionWord = regexp.MustCompile(`^(\d+)\.(\d+)\.(\d+)`)

// ReadVersion reads a program's version from what it printed: the first
// word that begins with three dotted numbers, a leading `v` dropped and
// the rest of the word kept, or "" when no word does or the word is no id
// the wire takes.
func ReadVersion(output []byte) string {
	for _, word := range strings.Fields(string(output)) {
		word = strings.TrimPrefix(word, "v")
		if versionWord.MatchString(word) && IsID(word) && utf8.ValidString(word) {
			return word
		}
	}
	return ""
}

// below says whether `version` is older than `floor`, by its first three
// numbers.
func below(version string, floor [3]int) bool {
	parts := versionWord.FindStringSubmatch(version)
	for i := range floor {
		n, _ := strconv.Atoi(parts[i+1])
		if n != floor[i] {
			return n < floor[i]
		}
	}
	return false
}

func (p *Program) floor() string {
	return fmt.Sprintf("%d.%d.%d", p.Floor[0], p.Floor[1], p.Floor[2])
}

// HomeWord is a program word as run: one beginning with `~/` is that path
// in the row's folder, `home`; any other is as written. The box runs a
// row's command through its shell, which reads `~/` so already, and a
// driver run any other way reads it the same.
func HomeWord(word, home string) string {
	if rest, ok := strings.CutPrefix(word, "~/"); ok {
		return filepath.Join(home, rest)
	}
	return word
}

// installEnv is the environment of a vendor's installer and updater: the
// box's, with npm's global prefix in the row's own folder, so an installer
// that removes an npm install of its program (Claude Code's) removes none
// the person made in /work.
func installEnv(home string) []string {
	env := []string{}
	for _, kv := range os.Environ() {
		if !strings.HasPrefix(kv, "NPM_CONFIG_PREFIX=") {
			env = append(env, kv)
		}
	}
	return append(env, "NPM_CONFIG_PREFIX="+filepath.Join(home, ".local"))
}

// Runs binds c to the program its row's command runs, `command` the words
// after the driver, in the row's folder `home`: the program's version is
// read and held to its floor before the driver first runs it, and `update`
// runs its vendor's updater. It answers the command as run (HomeWord).
func (c *Conn) Runs(p Program, command []string, home string) []string {
	run := append([]string{HomeWord(command[0], home)}, command[1:]...)
	c.program, c.managed, c.run, c.home = &p, p.manages(command[0], home), run, home
	return run
}

// manages says whether a row's command whose first word is `word` runs
// the program where its installer leaves it: its word as written, or as
// the shell reads a word in the row's folder.
func (p *Program) manages(word, home string) bool {
	return HomeWord(word, home) == HomeWord(p.Word, home)
}

// Version is the program's version as the driver read it, or "" when it
// was not read.
func (c *Conn) Version() string { return c.version }

// checked is the outcome of the one reading of the program's version.
type checked struct {
	why   Why
	words string
}

// check reads the program's version, once, before the driver first runs
// it, apart from the loop (aside), and holds it to the floor: its refusal
// stays nil when the version is at or past the floor, or when the program
// could not be started, whose start then ends as the driver's own start of
// it says.
func (c *Conn) check(cancel <-chan struct{}) {
	p := c.program
	version, started := c.readVersion(cancel)
	switch {
	case !started:
	case version == "":
		c.refusal = &checked{WhyUnsupported, fmt.Sprintf("%s named no version CYFR reads; CYFR drives %s or later.", p.Title, p.floor())}
	case below(version, p.Floor):
		c.refusal = &checked{WhyOutdated, fmt.Sprintf("%s %s is older than %s, the first CYFR drives; update it on the Programs page.", p.Title, version, p.floor())}
	default:
		c.version = version
	}
}

// readVersion runs the row's command with the program's version words and
// reads what it prints, answering whether it started at all.
func (c *Conn) readVersion(cancel <-chan struct{}) (string, bool) {
	argv := append(append([]string{}, c.run...), c.program.VersionWords...)
	path, err := exec.LookPath(argv[0])
	if err != nil {
		return "", false
	}
	cmd := exec.Command(path, argv[1:]...)
	cmd.Args = argv
	out, _, err := runBounded(cmd, c.versionWait(), cancel)
	if err != nil {
		return "", false
	}
	return ReadVersion(out), true
}

// runBounded runs cmd in a process group of its own, its output and its
// standard error kept together (their last outputKept bytes), until it
// ends, `bound` passes or `cancel` closes, either of which kills the group.
// It answers the output, the status (-1 for a group killed) and an error
// for a command that did not start.
func runBounded(cmd *exec.Cmd, bound time.Duration, cancel <-chan struct{}) ([]byte, int, error) {
	out := &tail{}
	cmd.Stdout, cmd.Stderr = out, out
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true, Pdeathsig: syscall.SIGKILL}
	// A process of the group that holds the output open after the group is
	// killed (one that left it) holds Wait no longer than this.
	cmd.WaitDelay = closeWait
	if err := cmd.Start(); err != nil {
		return nil, 0, err
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	timer := time.NewTimer(bound)
	defer timer.Stop()
	select {
	case err := <-done:
		return out.bytes(), status(err), nil
	case <-timer.C:
	case <-cancel:
	}
	_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
	<-done
	return out.bytes(), -1, nil
}

// status is a process's exit as Wait answers it. ErrWaitDelay follows only
// an exit of 0 whose output a process that left the group held open past
// WaitDelay, so it reads as that exit.
func status(err error) int {
	if err == nil || errors.Is(err, exec.ErrWaitDelay) {
		return 0
	}
	var exit *exec.ExitError
	if errors.As(err, &exit) && exit.ExitCode() > 0 {
		return exit.ExitCode()
	}
	return 1
}

// tail keeps the last outputKept bytes written to it.
type tail struct {
	mu sync.Mutex
	b  []byte
}

func (t *tail) Write(p []byte) (int, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.b = append(t.b, p...)
	if len(t.b) > outputKept {
		t.b = append([]byte{}, t.b[len(t.b)-outputKept:]...)
	}
	return len(p), nil
}

func (t *tail) bytes() []byte {
	t.mu.Lock()
	defer t.mu.Unlock()
	return append([]byte{}, t.b...)
}

// lastWords are an output's last lines, cut between two characters to at
// most `room` bytes.
func lastWords(output []byte, room int) string {
	text := strings.TrimSpace(strings.ToValidUTF8(string(output), "�"))
	if len(text) <= room {
		return text
	}
	cut := len(text) - room
	for cut < len(text) && !utf8.RuneStart(text[cut]) {
		cut++
	}
	return text[cut:]
}

// aside is what the driver runs of its program apart from the loop, the
// version read or the updater, while the loop goes on reading the wire:
// `ended` closes once it has ended, the close of `cancel` kills its
// process group, and `then` is what the loop does after, told whether it
// was stopped.
type aside struct {
	ended, cancel chan struct{}
	then          func(stopped bool) error
}

// runAside runs `work` apart from the loop (aside). The loop takes no other
// command until it has ended, and stopAside ends it.
func (c *Conn) runAside(work func(cancel <-chan struct{}), then func(stopped bool) error) {
	a := &aside{ended: make(chan struct{}), cancel: make(chan struct{}), then: then}
	c.aside = a
	go func() {
		work(a.cancel)
		close(a.ended)
	}()
}

// asideEnded hands the loop what follows the aside that has ended.
func (c *Conn) asideEnded() error {
	a := c.aside
	c.aside = nil
	return a.then(false)
}

// stopAside kills the aside's process group, when one runs, and a login
// running beside the loop, and waits for their end: the driver's input
// ended, a TERM or a hangup came, or the driver ends. An update is still
// answered, refused, as the driver's last line; a command that waited on
// the version read, a sign-in or a check is not.
func (c *Conn) stopAside() {
	if a := c.aside; a != nil {
		c.aside = nil
		close(a.cancel)
		<-a.ended
		_ = a.then(true)
	}
	c.endLogin()
}

// startUpdate answers `update` (the wire's comment): it runs the program's
// own updater aside, or its installer when the program is missing, so
// either is killed when the driver's input ends or it is stopped.
func (c *Conn) startUpdate(id string) {
	var answer *Event
	c.runAside(func(cancel <-chan struct{}) { answer = c.update(id, cancel) },
		func(bool) error { return c.Emit(answer) })
}

func (c *Conn) update(id string, cancel <-chan struct{}) *Event {
	refuse := func(reason string) *Event {
		return NewEvent("refused").Set("id", id).Set("reason", reason)
	}
	p := c.program
	if p == nil || !c.managed {
		title, word := "its program", "PROGRAM"
		if p != nil {
			title, word = p.Title, p.Word
		}
		return refuse(fmt.Sprintf("This row's command does not run %s as its installer leaves it, so CYFR does not update it. Edit it to `%s %s`.", title, c.name, word))
	}
	if _, err := exec.LookPath(c.run[0]); err != nil {
		return c.installAside(id, cancel)
	}
	before, _ := c.readVersion(cancel)
	if before == "" {
		return refuse(fmt.Sprintf("%s named no version CYFR reads, so CYFR did not update it.", p.Title))
	}
	cmd := exec.Command("/bin/sh", "-c", p.Update)
	cmd.Env = installEnv(c.home)
	cmd.Dir = c.home
	out, st, err := runBounded(cmd, c.updateWait(), cancel)
	if err != nil || st != 0 {
		failed := p.Title + "'s updater failed: "
		if err != nil {
			return refuse(failed + "it did not start.")
		}
		words := lastWords(out, MaxDetailBytes-len(failed))
		if st < 0 {
			words = lastWords([]byte(strings.TrimSpace(string(out))+"\n[CYFR stopped it before it ended.]"), MaxDetailBytes-len(failed))
		}
		return refuse(failed + words)
	}
	after, _ := c.readVersion(cancel)
	if after == "" {
		return refuse(fmt.Sprintf("%s's updater ended, and then %s named no version CYFR reads.", p.Title, p.Title))
	}
	return NewEvent("updated").Set("id", id).Set("before", before).Set("after", after)
}

// installAside runs the vendor's installer of a managed program missing
// from the row's folder, answering `updated` with the version it then
// names and no `before`, or `refused` with the installer's last words.
func (c *Conn) installAside(id string, cancel <-chan struct{}) *Event {
	p := c.program
	cmd := exec.Command("/bin/sh", "-c", p.Install)
	cmd.Env = installEnv(c.home)
	cmd.Dir = c.home
	out, st, err := runBounded(cmd, c.updateWait(), cancel)
	if err != nil || st != 0 {
		failed := p.Title + "'s installer failed: "
		if err != nil {
			return NewEvent("refused").Set("id", id).Set("reason", failed+"it did not start.")
		}
		if st < 0 {
			out = []byte(strings.TrimSpace(string(out)) + "\n[CYFR stopped it before it ended.]")
		}
		return NewEvent("refused").Set("id", id).Set("reason", failed+lastWords(out, MaxDetailBytes-len(failed)))
	}
	after, _ := c.readVersion(cancel)
	if after == "" {
		return NewEvent("refused").Set("id", id).Set("reason", fmt.Sprintf("%s's installer ended, and then %s named no version CYFR reads.", p.Title, p.Title))
	}
	return NewEvent("updated").Set("id", id).Set("after", after)
}

func (c *Conn) updateWait() time.Duration {
	if c.UpdateWait > 0 {
		return c.UpdateWait
	}
	return UpdateWait
}

func (c *Conn) versionWait() time.Duration {
	if c.VersionWait > 0 {
		return c.VersionWait
	}
	return VersionWait
}

// install runs the program's vendor's installer on the terminal, in front
// of the person, and answers its status.
func install(name string, p Program, home string, in io.Reader, out, errOut io.Writer) int {
	fmt.Fprintf(errOut, "%s: %s is not in this folder yet; installing it with its vendor's installer.\n", name, p.Title)
	cmd := exec.Command("/bin/sh", "-c", p.Install)
	cmd.Env = installEnv(home)
	cmd.Dir = home
	cmd.Stdin, cmd.Stdout, cmd.Stderr = in, out, errOut
	if err := cmd.Run(); err != nil {
		st := status(err)
		var exit *exec.ExitError
		if !errors.As(err, &exit) {
			fmt.Fprintf(errOut, "%s: the installer did not start: %v\n", name, err)
		}
		return st
	}
	return 0
}

// installed is the program's path once it is found: on the terminal, a
// managed command's program that is missing is installed first, and an
// installer that fails ends the run with its status.
func installed(name string, p Program, command []string, home string, in io.Reader, out, errOut io.Writer) (string, int) {
	run := HomeWord(command[0], home)
	path, err := exec.LookPath(run)
	if err != nil && p.manages(command[0], home) {
		if st := install(name, p, home, in, out, errOut); st != 0 {
			return "", st
		}
		path, err = exec.LookPath(run)
	}
	if err != nil {
		fmt.Fprintf(errOut, "%s: %v\n", name, err)
		return "", 127
	}
	return path, 0
}
