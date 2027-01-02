// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/cyfr/locus/keeper/internal/drivers/keyrelay"
)

// Program is what a driver knows of its program beyond its protocol, held
// once for each driver: the program's title as a person reads it, its word
// in a managed command, its vendor's own commands to install and to update
// it, the words with which it names its version and the whole of what it
// then writes, the floor, the oldest version the driver was proved
// against, and its documented ways to say its account, to sign in and to
// answer one short message. Nothing else of a vendor's release is CYFR's:
// the vendor's installer puts the program in the row's folder and the
// vendor's updater replaces it there.
type Program struct {
	Title string
	// Word names the program where its vendor's installer leaves it: a name
	// found on the box's PATH, or a path in the row's folder beginning with
	// `~/`. A row whose command is its driver then this word is managed:
	// installed and updated by `update`, and by nothing else.
	Word string
	// Install is a shell command, run through the image's shell with the
	// row's folder as HOME (installEnv).
	Install string
	// Update are the words after the program's own path that run its
	// vendor's updater, nil for a program whose vendor documents none,
	// which CYFR does not update.
	Update []string
	// VersionWords follow the row's command to make the program name its
	// version, and VersionLine is the one line it then writes, the version
	// standing at its %s, and whatever more it says there at a `*` that ends
	// it.
	VersionWords []string
	VersionLine  string
	Floor        [3]int
	// Beside is what the driver needs of the program's vendor beside the
	// program, nil for nothing (beside.go).
	Beside *Beside
	// Account reads what the program says of its account by its documented
	// way (status.go), nil for one that has none.
	Account func(*Probe) (Account, error)
	// SignIn are the words of the vendor's own login, as its documentation
	// has it, which follow the row's command on the terminal the person signs
	// in on, in SignInWord's place (signin.go). None for a program whose own
	// start leads its person through the sign-in and all else that it asks
	// first.
	SignIn []string
	// KeyEnv is what has the program ask each provider it was given a key for
	// where and as `keys` say, by its documented ways: the variables that are
	// set for it, those drivers.json declares of its driver and no other. Nil
	// for a program that is given no key.
	KeyEnv func(keys []keyrelay.Key) ([]string, error)
	// SignedIn says whether the program has a sign-in of its own that it uses
	// before any key, nil for one that puts a key it was given first.
	SignedIn func(*Probe) (bool, error)
}

const (
	// VersionWait bounds the program's naming of its version (the
	// vector's version_wait_ms).
	VersionWait = time.Minute
	// UpdateWait bounds the program's installer or updater (the vector's
	// update_wait_ms), the ten minutes a vendor's download of a few
	// hundred megabytes is given.
	UpdateWait = 10 * time.Minute
	// AnswerWait bounds each answer of a program's start: a first start may
	// fetch what it needs.
	AnswerWait = 150 * time.Second
	// ModelsWait bounds a program's listing of its models, from its start
	// (the vector's models_wait_ms): a person waits on it at a page.
	ModelsWait = 15 * time.Second
	// outputKept bounds what the driver reads of a command's output: past
	// it the output reads as none.
	outputKept = 64 << 10
)

// versionWord is the grammar of a program's version and maxVersionBytes
// its bound (the vector's program_version): three dotted numbers, then
// only ASCII letters, digits, `.`, `+` and `-`, so no address or
// credential rides in one.
var versionWord = regexp.MustCompile(`^([0-9]+)\.([0-9]+)\.([0-9]+)[A-Za-z0-9.+-]*\z`)

const maxVersionBytes = 64

// readVersionLine reads a program's version from what its version command
// wrote: the whole of it is `line` with the version at its %s (versionWord,
// at most maxVersionBytes bytes) and any one line's end at its last `*`, or it
// is "". Nothing is looked for in other words.
func readVersionLine(line string, output []byte) string {
	before, after, _ := strings.Cut(line, "%s")
	word, begins := strings.CutPrefix(strings.TrimSuffix(string(output), "\n"), before)
	ends := false
	if after, open := strings.CutSuffix(after, "*"); open {
		var more string
		word, more, ends = strings.Cut(word, after)
		ends = ends && !strings.Contains(more, "\n")
	} else {
		word, ends = strings.CutSuffix(word, after)
	}
	if !begins || !ends || len(word) > maxVersionBytes || !versionWord.MatchString(word) {
		return ""
	}
	return word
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
	return environ([]string{"NPM_CONFIG_PREFIX=" + filepath.Join(home, ".local")})
}

// environ is the driver's environment with `set` in it, each variable `set`
// names there once: a second of its name, the row's own, would be the one
// some programs read.
func environ(set []string) []string {
	env := slices.DeleteFunc(os.Environ(), func(kv string) bool {
		name, _, _ := strings.Cut(kv, "=")
		return slices.ContainsFunc(set, func(own string) bool { return strings.HasPrefix(own, name+"=") })
	})
	return append(env, set...)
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
	why              Why
	words            string
	program, version string
}

// check reads the program's version, once, before the driver first runs
// it, apart from the loop (aside), and holds it to the floor: its refusal
// stays nil when the version is at or past the floor, or when the program
// is not there or cannot be run, whose start then ends as the driver's own
// start of it says.
func (c *Conn) check(cancel <-chan struct{}) {
	p := c.program
	stop, done := Within(c.versionWait(), cancel)
	defer done()
	version, program := c.readVersion(stop)
	switch program {
	case Unknown:
		c.refusal = &checked{WhyUnsupported, fmt.Sprintf("%s named no version CYFR reads; CYFR drives %s or later.", p.Title, p.floor()), program, version}
	case Outdated:
		words := fmt.Sprintf("%s %s is older than %s, the first CYFR drives", p.Title, version, p.floor())
		switch {
		case !below(version, p.Floor) && !c.managed:
			words = fmt.Sprintf("In Programs, change the command to `%s %s`, then choose Update", c.name, p.Word)
		case !below(version, p.Floor):
			words = p.Title + " needs an update; choose Update on the Programs page"
		case len(p.Update) > 0:
			words += "; update it on the Programs page"
		}
		c.refusal = &checked{WhyOutdated, words + ".", program, version}
	default:
		c.version, c.stands = version, program
		if program != Available {
			return
		}
		switch signedIn, err := c.outranked(version, stop); {
		case err != nil:
			fmt.Fprintf(c.ErrOut, "%s: the account: %v\n", c.name, err)
			c.refusal = &checked{WhyUnanswered, p.Title + " did not say whether it is signed in, so nothing was asked with its key.", program, version}
		case signedIn:
			c.refusal = &checked{WhySignedIn, c.ownSignIn(), program, version}
		}
	}
}

// readVersion says how the row's program stands, from the file its command
// runs and what its version command then writes, and the version it names,
// "" for a program that is Missing, Blocked or Unknown.
func (c *Conn) readVersion(stop <-chan struct{}) (version, program string) {
	path, program := find(c.run[0], c.home)
	if program != "" {
		return "", program
	}
	argv := append(append([]string{}, c.run...), c.program.VersionWords...)
	ran, err := c.runBounded(exec.Command(path, argv[1:]...), argv, stop)
	if err != nil {
		return "", Blocked
	}
	if ran.Status == 0 {
		version = readVersionLine(c.program.VersionLine, ran.Out)
	}
	switch {
	case version == "":
		return "", Unknown
	case below(version, c.program.Floor), !c.program.Beside.stands(c.home):
		return version, Outdated
	}
	return version, Available
}

// find is the file the command word `word` runs, or how it stands without
// one: Missing when no file has its name, a link to nothing among them, and
// Blocked when a file has and cannot be run, or a look for one failed, which
// is no word that it is not there. A folder of PATH outside the
// row's own that cannot be searched holds nothing of the row's.
func find(word, home string) (path, program string) {
	if path, err := exec.LookPath(word); err == nil {
		return path, ""
	}
	if strings.Contains(word, "/") {
		if _, err := os.Stat(word); errors.Is(err, fs.ErrNotExist) {
			return "", Missing
		}
		return "", Blocked
	}
	for _, dir := range filepath.SplitList(os.Getenv("PATH")) {
		_, err := os.Stat(filepath.Join(dir, word))
		switch {
		case errors.Is(err, fs.ErrNotExist), errors.Is(err, syscall.ENOTDIR):
		case errors.Is(err, fs.ErrPermission) && !strings.HasPrefix(dir, home):
		default:
			return "", Blocked
		}
	}
	return "", Missing
}

// Ran is what a command of the program's own wrote on its output, none of
// it past outputKept, and its exit, `stopped` or `killed` for one that had
// none: it said nothing, whatever it wrote.
type Ran struct {
	Out    []byte
	Status int
}

const (
	// stopped is a command the driver ended, at its bound or its own end.
	stopped = -1
	// killed is one a signal of another's ended, as when memory ran out.
	killed = -2
)

// Within is a channel closed once `bound` has passed or `cancel` closes,
// and what frees it.
func Within(bound time.Duration, cancel <-chan struct{}) (<-chan struct{}, func()) {
	stop, freed := make(chan struct{}), make(chan struct{})
	timer := time.NewTimer(bound)
	go func() {
		defer timer.Stop()
		select {
		case <-timer.C:
		case <-cancel:
		case <-freed:
			return
		}
		close(stop)
	}()
	var once sync.Once
	return stop, func() { once.Do(func() { close(freed) }) }
}

// runBounded runs cmd, its words `argv`, in a process group of its own
// until it ends or `stop` closes, which kills the group. Its output is
// kept, and its standard error is the driver's, which the box keeps for the
// person and never hands a thread. It answers an error for a command that
// did not start.
func (c *Conn) runBounded(cmd *exec.Cmd, argv []string, stop <-chan struct{}) (Ran, error) {
	out := &kept{}
	cmd.Args = argv
	if cmd.Stdout == nil {
		cmd.Stdout = out
	}
	cmd.Stderr = c.ErrOut
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true, Pdeathsig: syscall.SIGKILL}
	// A process of the group that holds the output open after the group is
	// killed (one that left it) holds Wait no longer than this.
	cmd.WaitDelay = closeWait
	if err := cmd.Start(); err != nil {
		fmt.Fprintf(c.ErrOut, "%s: %v\n", c.name, err)
		return Ran{}, err
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case err := <-done:
		// What it left in its group ends with it.
		_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
		return Ran{out.bytes(), status(err)}, nil
	case <-stop:
	}
	_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
	<-done
	return Ran{nil, stopped}, nil
}

// status is a process's exit as Wait answers it, `killed` for one a signal
// ended. ErrWaitDelay follows only an exit of 0 whose output a process that
// left the group held open past WaitDelay, so it reads as that exit.
func status(err error) int {
	if err == nil || errors.Is(err, exec.ErrWaitDelay) {
		return 0
	}
	var exit *exec.ExitError
	if errors.As(err, &exit) && exit.ExitCode() > 0 {
		return exit.ExitCode()
	}
	return killed
}

// kept keeps what is written to it, and nothing once that is past
// outputKept.
type kept struct {
	mu   sync.Mutex
	b    bytes.Buffer
	over bool
}

func (k *kept) Write(p []byte) (int, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.over = k.over || k.b.Len()+len(p) > outputKept; !k.over {
		k.b.Write(p)
	}
	return len(p), nil
}

func (k *kept) bytes() []byte {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.over {
		return nil
	}
	return append([]byte{}, k.b.Bytes()...)
}

// aside is what the driver runs of its program apart from the loop, the
// version read, a status or the updater, while the loop goes on reading the
// wire: `ended` closes once it has ended, the close of `cancel` kills its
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

// stopAside cancels the aside and returns its join so the driver can close
// the harness alongside it. An update still answers as the driver's last
// line.
func (c *Conn) stopAside() func() {
	a := c.aside
	if a == nil {
		return func() {}
	}
	c.aside = nil
	close(a.cancel)
	return func() {
		select {
		case <-a.ended:
			_ = a.then(true)
		case <-c.CloseDue():
		}
	}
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
	p := c.program
	if p == nil || !c.managed {
		title, word := "its program", "PROGRAM"
		if p != nil {
			title, word = p.Title, p.Word
		}
		return NewEvent("refused").Set("id", id).Set("reason",
			fmt.Sprintf("This row's command does not run %s as its installer leaves it, so CYFR does not update it. Edit it to `%s %s`.", title, c.name, word))
	}
	path, stands := find(c.run[0], c.home)
	refuse := func(program, version, reason string) *Event {
		return NewEvent("refused").Set("id", id).Set("reason", p.Title+reason).Set("program", program).SetOptional("version", version)
	}
	if stands == Missing {
		return c.upkeep(id, "installer", "", exec.Command("/bin/sh", "-c", p.Install), cancel)
	}
	if stands == Blocked {
		return refuse(Blocked, "", " is in its folder and cannot be run. "+emptyFirst)
	}
	stop, done := Within(c.versionWait(), cancel)
	defer done()
	before, stands := c.readVersion(stop)
	switch {
	case len(p.Update) == 0:
		return refuse(stands, before, " has no documented way to be updated, so CYFR does not offer it.")
	case before == "":
		return refuse(stands, "", " named no version CYFR reads, so it was not updated. "+tryAgain)
	}
	return c.upkeep(id, "updater", before, exec.Command(path, p.Update...), cancel)
}

// upkeep runs the vendor's installer or updater, `what`, and answers what
// it did from the program it left, never from its exit alone or its words:
// those go to the driver's standard error, which the box keeps. One that
// failed may have replaced the program, so its refusal names the version
// there now.
func (c *Conn) upkeep(id, what, before string, cmd *exec.Cmd, cancel <-chan struct{}) *Event {
	stop, done := Within(c.updateWait(), cancel)
	defer done()
	if refusal := c.fetchBeside(id, stop, cancel); refusal != nil {
		return refusal
	}
	cmd.Env = installEnv(c.home)
	cmd.Dir = c.home
	cmd.Stdout = c.ErrOut
	ran, err := c.runBounded(cmd, cmd.Args, stop)
	reading, read := Within(c.versionWait(), cancel)
	defer read()
	after, program := c.readVersion(reading)
	refuse := func(how string) *Event {
		next := tryAgain
		switch program {
		case Missing:
			next = "Install it again."
		case Blocked:
			next = emptyFirst
		}
		return NewEvent("refused").Set("id", id).Set("reason", fmt.Sprintf("%s's %s %s. %s", c.program.Title, what, how, next)).Set("program", program).SetOptional("version", after)
	}
	switch {
	case err != nil:
		return refuse("did not start")
	case ran.Status == stopped:
		return refuse("took too long, so CYFR stopped it")
	case ran.Status == killed:
		return refuse("was stopped before it finished")
	case ran.Status > 0:
		fmt.Fprintf(c.ErrOut, "%s: the %s ended with %d\n", c.name, what, ran.Status)
		return refuse("did not finish")
	case program == Missing || program == Blocked:
		return refuse("left no program CYFR can run")
	}
	change := Changed
	switch {
	case after == "":
		change = Unknown
	case before == "":
		change = Installed
	case before == after:
		change = Unchanged
	}
	return NewEvent("updated").Set("id", id).Set("change", change).SetOptional("before", before).SetOptional("after", after)
}

// tryAgain is the next step where a program that is there was not updated.
// Its terminal is no way: it runs the program itself, no shell.
const tryAgain = "Try Update again. If it fails again, empty its folder, then install it again."

// emptyFirst is the next step where a program is there and cannot be run: its page
// has the button Empty its folder, which says what goes with it.
const emptyFirst = "Empty its folder, then install it again."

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

// installed is the program's path on the terminal, or the status its run
// ends with: only `update` installs, so one that is not there is said.
func installed(name string, p Program, command []string, home string, errOut io.Writer) (string, int) {
	path, program := find(HomeWord(command[0], home), home)
	switch program {
	case Missing:
		fmt.Fprintf(errOut, "%s: %s is not installed. Install it on the Programs page.\n", name, p.Title)
		return "", 127
	case Blocked:
		fmt.Fprintf(errOut, "%s: %s is in its folder and cannot be run.\n", name, p.Title)
		return "", 126
	}
	return path, 0
}
