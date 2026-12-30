// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"slices"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/drivers/keyrelay"
)

// Fatal ends the driver with a status: the protocol was broken (2), or the
// harness ended or could not run (its status, or 1). Its reason goes to
// the driver's standard error, never to the wire, since it may carry a
// system's words, a path or the program's own; the wire is told only its
// Why, in an `ending` event, which the holder words for the person. Only
// Fail makes one, and it takes a Why, so no end goes unworded.
type Fatal interface {
	error
	ending() *ending
}

type ending struct {
	status int
	why    Why
	reason string
}

func (e *ending) Error() string   { return e.reason }
func (e *ending) ending() *ending { return e }

// Fail ends the driver with `status`, the holder told `why` and the
// driver's standard error `reason` ("" for none: one said there already).
func Fail(status int, why Why, reason string) Fatal {
	if why.code == "" {
		panic("brainwire: an end with no Why")
	}
	return &ending{status, why, reason}
}

// Why is what a driver's end says the person reads, as the wire's
// `ending` names it: one of the Whys below and no other, since only this
// package makes one. Each is the driver's own finding, never the
// program's words.
type Why struct{ code string }

var (
	// WhyUnanswered: the program did not answer its start, or CYFR's
	// tools did not reach it, within the driver's bound.
	WhyUnanswered = Why{"unanswered"}
	// WhyUncertain: the program did not give the session the start names
	// and did not say it is gone, so nothing ran and the session stays.
	WhyUncertain = Why{"uncertain"}
	// WhyAsked: the program asked the person something in a turn. The wire
	// carries no question, and no driver answers one for the person: the
	// native turn was stopped and nothing was answered.
	WhyAsked = Why{"asked"}
	// WhyServersUnlisted: the program did not list its MCP servers, so no
	// name for CYFR's could be chosen beside the person's own.
	WhyServersUnlisted = Why{"servers_unlisted"}
	// WhyRefused: the program refused to start its server or a session.
	WhyRefused = Why{"refused"}
	// WhyOutdated: the program's version is older than the first the
	// driver drives.
	WhyOutdated = Why{"outdated"}
	// WhyUnsupported: the program named no version the driver reads, another
	// protocol, or lacks what the driver needs to go on with a session.
	WhyUnsupported = Why{"unsupported"}
	// WhyEnded: the program's process ended, or no longer took its input.
	WhyEnded = Why{"ended"}
	// WhyUnrunnable: the program could not be run, or the driver could not
	// make what it runs in.
	WhyUnrunnable = Why{"unrunnable"}
	// WhyUnreadable: the program answered in a way the driver cannot use:
	// a line past its bound, or a start that names no session it can.
	WhyUnreadable = Why{"unreadable"}
	// WhyUnfit: the program does not take the model, effort or access the
	// work chose for it.
	WhyUnfit = Why{"unfit"}
	// WhyTooManyTools: the start's tools are past what the program takes
	// whole, as its driver measures them.
	WhyTooManyTools = Why{"too_many_tools"}
	// WhySignedIn: the program has a sign-in of its own, which it uses before
	// a provider's key, so nothing ran.
	WhySignedIn = Why{"signed_in"}
	// WhyBroken: the driver and its holder did not read each other: a
	// command the wire does not read or does not allow, or an output that
	// could not be written.
	WhyBroken = Why{"broken"}
)

// Whys are the codes an `ending` may name, in the wire's order.
var Whys = []Why{WhyUnanswered, WhyUncertain, WhyAsked, WhyServersUnlisted, WhyRefused, WhyOutdated, WhyUnsupported,
	WhyEnded, WhyUnrunnable, WhyUnreadable, WhyUnfit, WhyTooManyTools, WhySignedIn, WhyBroken}

func whyCodes() []string {
	codes := make([]string, len(Whys))
	for i, w := range Whys {
		codes[i] = w.code
	}
	return codes
}

// Conn is a driver's side of the wire: the holder's events go out on it.
type Conn struct {
	name string
	// writing is held for each line written to out, and keysOver, set under it,
	// says that nothing more of a request of the program's is (keys.go).
	writing  sync.Mutex
	keysOver bool
	out      io.Writer
	ErrOut   io.Writer
	// relay is where the program asks the providers it was given a key for.
	relay atomic.Pointer[keyrelay.Relay]
	// Env is set for each process of the program Spawn starts, over the
	// driver's own of the same names.
	Env []string
	// Boot is this driver process's, fresh for each.
	Boot string
	// UpdateWait bounds the program's updater, UpdateWait when zero, and
	// VersionWait its naming of its version, VersionWait when zero; so does
	// StatusWait (status.go) a status.
	UpdateWait, VersionWait, StatusWait time.Duration

	// The program the row's command runs (Runs), and what the driver read
	// of it: none for a driver bound to no program, which reads nothing.
	program     *Program
	managed     bool
	run         []string
	home        string
	checkedOnce bool
	version     string
	stands      string
	refusal     *checked
	aside       *aside
	closeOnce   sync.Once
	closing     chan struct{}
	closeDue    chan struct{}
	closeBy     time.Time

	// The message whose text streams (Stream), as its event without the
	// text; when its last line was written; its text that waits, and when
	// that is due.
	streaming *Event
	streamed  time.Time
	waiting   string
	due       <-chan time.Time

	rest rest
}

// NewConn writes the wire's events to out, for the driver `name`.
func NewConn(name string, out, errOut io.Writer) *Conn {
	return &Conn{name: name, out: out, ErrOut: errOut, Boot: RandomHex(16), rest: rest{asked: map[string]bool{}},
		closing: make(chan struct{}), closeDue: make(chan struct{})}
}

// BeginClose starts the driver's one shutdown budget. A signal or EOF can
// start it while the driver is still waiting for a harness to stop.
func (c *Conn) BeginClose() time.Time {
	c.closeOnce.Do(func() {
		c.closeBy = time.Now().Add(closeBudget)
		time.AfterFunc(time.Until(c.closeBy), func() { close(c.closeDue) })
		if out, ok := c.out.(interface{ SetWriteDeadline(time.Time) error }); ok {
			_ = out.SetWriteDeadline(c.closeBy)
		}
		close(c.closing)
	})
	return c.closeBy
}

// CloseDeadline is zero until shutdown begins.
func (c *Conn) CloseDeadline() time.Time {
	select {
	case <-c.closing:
		return c.closeBy
	default:
		return time.Time{}
	}
}

// CloseDue closes when the driver's common shutdown budget expires.
func (c *Conn) CloseDue() <-chan struct{} { return c.closeDue }

// Emit writes one event, once it reads as the wire's, after the streamed
// text that waits: a native one as of the work the program has (rest.go). Why
// something was not done or failed is held to its bound here, whoever says it.
func (c *Conn) Emit(e *Event) error {
	if written, err := c.of(e); err != nil || !written {
		return err
	}
	if err := c.flush(); err != nil {
		return err
	}
	e.hold()
	line, err := EncodeEvent(e)
	if err != nil {
		return Fail(1, WhyBroken, err.Error())
	}
	return c.write(line)
}

func (c *Conn) write(line []byte) error {
	c.writing.Lock()
	defer c.writing.Unlock()
	if _, err := c.out.Write(append(line, '\n')); err != nil {
		return Fail(1, WhyBroken, "its output: "+err.Error())
	}
	return nil
}

// TextCutNote ends a text cut to fit one line of the wire.
const TextCutNote = "…[CYFR cut this text to fit one line of the wire.]"

// EmitText writes an event carrying text as its member `name`, after the
// streamed text that waits, cut to fit one line when it would not, with a
// note saying so.
func (c *Conn) EmitText(e *Event, name, text string) error {
	if written, err := c.of(e); err != nil || !written {
		return err
	}
	if err := c.flush(); err != nil {
		return err
	}
	return c.writeText(e, name, text)
}

func (c *Conn) writeText(e *Event, name, text string) error {
	with := func(text string) *Event {
		return &Event{members: append(slices.Clip(e.members), member{name, text})}
	}
	if line, err := EncodeEvent(with(text)); err == nil && len(line) <= MaxLineBytes {
		return c.write(line)
	}
	room := MaxLineBytes/2 - len(TextCutNote)
	cut := []rune(text)
	for len(string(cut)) > room {
		cut = cut[:len(cut)*3/4]
	}
	line, err := EncodeEvent(with(string(cut) + TextCutNote))
	if err != nil {
		return Fail(1, WhyBroken, err.Error())
	}
	return c.write(line)
}

const (
	// gatherWait is how long a message's streamed text waits for more of it,
	// from its last line on, where nothing else is to be written: each line
	// costs its readers the same however short it is, and a person sees no
	// step this small.
	gatherWait = 50 * time.Millisecond
	// gatherMax bounds the text that waits: a byte takes at most six in its
	// line, so no text is cut that would not be alone.
	gatherMax = MaxLineBytes / 8
)

// Stream writes a piece of a message's text, `e` its `text` event without
// the `delta`: at once when it is the message's first or gatherWait has
// passed since the last, and otherwise with what follows it until then
// (Serve). Another message's piece and any other event write what waits
// first, so the wire's order is the driver's.
func (c *Conn) Stream(e *Event, delta string) error {
	if written, err := c.of(e); err != nil || !written {
		return err
	}
	same := c.streaming != nil && slices.Equal(c.streaming.members, e.members)
	if !same || len(c.waiting)+len(delta) > gatherMax {
		if err := c.flush(); err != nil {
			return err
		}
	}
	if !same {
		c.streaming, c.streamed = e, time.Time{}
	}
	c.waiting += delta
	left := gatherWait - time.Since(c.streamed)
	if left <= 0 {
		return c.flush()
	}
	if c.due == nil {
		c.due = time.After(left)
	}
	return nil
}

// flush writes the streamed text that waits, if any.
func (c *Conn) flush() error {
	if c.waiting == "" {
		return nil
	}
	delta := c.waiting
	c.waiting, c.due, c.streamed = "", nil, time.Now()
	return c.writeText(c.streaming, "delta", delta)
}

// Refuse answers the command `id`: it was not written, for `reason`.
func (c *Conn) Refuse(id, reason string) error {
	return c.Emit(NewEvent("refused").Set("id", id).Set("reason", reason))
}

// refuseStanding refuses the command `id` for `reason`, saying how the
// program stands and the version it named, "" for none.
func (c *Conn) refuseStanding(id, reason, program, version string) error {
	return c.Emit(NewEvent("refused").Set("id", id).Set("reason", reason).Set("program", program).SetOptional("version", version))
}

// RefuseSignedOut refuses the command `id` for `reason`, saying that the
// harness's own account answer was signed out.
func (c *Conn) RefuseSignedOut(id, reason string) error {
	return c.Emit(NewEvent("refused").Set("id", id).Set("reason", reason).Set("account", SignedOut))
}

// RefuseAs refuses the command `id` for `reason` as one that is no plain
// refusal, `why` one of Unsupported, Uncertain and Skipped.
func (c *Conn) RefuseAs(id, why, reason string) error {
	return c.Emit(NewEvent("refused").Set("id", id).Set("reason", reason).Set("why", why))
}

// Accept answers the command `id`: the harness took it.
func (c *Conn) Accept(id string) error { return c.Emit(NewEvent("accepted").Set("id", id)) }

// Later answers the post `id`: it was not written, since the harness takes
// a message only between its native turns, and it is still the holder's,
// which writes it again once the native turn's `idle` has come.
func (c *Conn) Later(id string) error { return c.Emit(NewEvent("later").Set("id", id)) }

// Driver is one harness's side of a driver: Serve hands it each command
// the wire read and each line of its harness's.
type Driver interface {
	// Command handles one command, `t` with its members as read.
	Command(t string, members map[string]json.RawMessage) error
	// Process is the harness process running now, or nil.
	Process() *Process
	// Line handles one line of the running process's output; nil is one
	// past its bound.
	Line(line []byte) error
	// Begins says whether a line begins something of the program's own, a
	// turn, words, a tool or a question: asked of each line while the program
	// waits for a work, it changes nothing.
	Begins(line []byte) bool
	// Quiet says that nothing of the program's is under way in its work: no
	// turn whose end it tells, no tool, no question and no call of CYFR's.
	// Over ends such a work, one the program began by itself, with an `idle`.
	Quiet() bool
	Over() error
	// Ended handles the running process's end.
	Ended() error
	// Close closes the harness, if one runs.
	Close()
	// Deadline is when an answer the driver waits on from its harness is
	// overdue, or nil when it waits on none; Expired handles its passing.
	Deadline() <-chan time.Time
	Expired() error
	// Inbox carries what the driver's own goroutines hand the loop (a
	// harness's call of CYFR's tools through its socket, cmd/cyfr-acp),
	// each run in the loop as a command is, or nil for none.
	Inbox() <-chan func() error
}

// Serve speaks the wire on in and c's output until in ends, the harness
// ends, or stop, each time closing the harness first, and answers the
// status the driver ends with. Its first line is `hello`.
func Serve(c *Conn, d Driver, in io.Reader, stop <-chan os.Signal) int {
	if err := c.Emit(NewEvent("hello").Set("v", Version).Set("driver", c.name).Set("boot", c.Boot)); err != nil {
		return 1
	}
	defer c.closeKeys()
	commands := make(chan []byte)
	finished := make(chan struct{})
	defer close(finished)
	go c.commands(in, commands)
	go func() {
		select {
		case <-stop:
			c.BeginClose()
		case <-finished:
		}
	}()
	closeDriver := func() {
		c.BeginClose()
		wait := c.stopAside()
		d.Close()
		wait()
	}
	for {
		var lines chan []byte
		var exited chan struct{}
		if p := d.Process(); p != nil {
			lines, exited = p.Lines, p.Done
			// While something of the program's own is held, nothing after it is
			// read.
			if len(c.rest.held) > 0 {
				lines = nil
			}
		}
		var asideEnded chan struct{}
		if c.aside != nil {
			asideEnded = c.aside.ended
		}
		var err error
		select {
		case line, ok := <-commands:
			if !ok {
				_ = c.flush()
				closeDriver()
				return 0
			}
			c.rest.heard = time.Now()
			err = c.command(d, line)
		case <-asideEnded:
			err = c.asideEnded()
		case <-c.due:
			err = c.flush()
		case <-c.rest.look:
			err = c.looked()
		case <-c.quiet(d):
			err = d.Over()
		case line := <-lines:
			c.rest.heard = time.Now()
			if does := func() error { return d.Line(line) }; c.rest.waiting && d.Begins(line) {
				err = c.Begun(does)
			} else {
				err = does()
			}
		case <-exited:
			err = d.Ended()
		case <-d.Deadline():
			err = d.Expired()
		case handed := <-d.Inbox():
			c.rest.heard = time.Now()
			err = handed()
		case <-c.closing:
			_ = c.flush()
			closeDriver()
			return 0
		}
		if err == nil {
			err = c.goOn()
		}
		var fatal Fatal
		if errors.As(err, &fatal) {
			end := fatal.ending()
			if end.reason != "" {
				fmt.Fprintf(c.ErrOut, "%s: %s\n", c.name, end.reason)
			}
			// The holder reads the end's Why before the process ends, and
			// before its harness is closed.
			c.BeginClose()
			wait := c.stopAside()
			wait()
			c.closeKeys()
			_ = c.Emit(NewEvent("ending").Set("why", end.why.code))
			d.Close()
			return end.status
		}
	}
}

// Usage ends a driver run with no harness it can drive, saying how it is
// run: on a terminal that alone, and off one as every end, `unrunnable`.
func Usage(name, usage string) int {
	if isTerminal(int(os.Stdin.Fd())) {
		fmt.Fprintln(os.Stderr, usage)
		return 2
	}
	return Unserved(NewConn(name, os.Stdout, os.Stderr), Fail(2, WhyUnrunnable, usage))
}

// Unserved ends a driver that cannot serve the wire at all, as Serve ends
// one: its hello, then its ending, its reason on standard error alone.
func Unserved(c *Conn, end Fatal) int {
	e := end.ending()
	if e.reason != "" {
		fmt.Fprintf(c.ErrOut, "%s: %s\n", c.name, e.reason)
	}
	if err := c.Emit(NewEvent("hello").Set("v", Version).Set("driver", c.name).Set("boot", c.Boot)); err == nil {
		_ = c.Emit(NewEvent("ending").Set("why", e.why.code))
	}
	return e.status
}

// command reads one command and hands it to the driver, but for what
// brainwire answers for every driver, `update` and `status`, and,
// before the driver first runs its program for
// anything else, the program's version held to its floor,
// which ends a start (`outdated` or `unsupported`) and refuses any other.
func (c *Conn) command(d Driver, line []byte) error {
	if line == nil {
		return Fail(2, WhyBroken, "a command past the wire's bound")
	}
	t, members, err := ReadLine(line, Commands)
	if err != nil {
		return Fail(2, WhyBroken, fmt.Sprintf("a command the wire does not read (%v)", err))
	}
	if c.aside != nil {
		return Fail(2, WhyBroken, "a command before the last was answered")
	}
	switch t {
	case "start", "models", "status":
		if err := c.takeKeys(members); err != nil {
			return err
		}
	}
	switch t {
	case "update":
		c.startUpdate(Str(members, "id"))
		return nil
	case "status":
		return c.startStatus(Str(members, "id"))
	case "start":
		c.rest = rest{asked: map[string]bool{}}
		_ = json.Unmarshal(members["gen"], &c.rest.gen)
	}
	if c.program != nil && !c.checkedOnce {
		c.checkedOnce = true
		c.runAside(c.check, func(stopped bool) error {
			if stopped {
				return nil
			}
			return c.checked(d, t, members)
		})
		return nil
	}
	return c.checked(d, t, members)
}

// checked hands the driver a command once the program's version has been
// held to its floor: a version below it, or none read, ends a start and
// refuses any other command with the floor's words.
func (c *Conn) checked(d Driver, t string, members map[string]json.RawMessage) error {
	if refusal := c.refusal; refusal != nil {
		if t == "start" {
			return Fail(1, refusal.why, refusal.words)
		}
		return c.refuseStanding(Str(members, "id"), refusal.words, refusal.program, refusal.version)
	}
	// A driver says itself what a forget of a program not there leaves.
	if t == "models" {
		switch p := c.program; c.stands {
		case Missing:
			return c.refuseStanding(Str(members, "id"), p.Title+" is not installed.", Missing, "")
		case Blocked:
			return c.refuseStanding(Str(members, "id"), p.Title+" is in its folder and cannot be run.", Blocked, "")
		}
	}
	id := Str(members, "id")
	switch t {
	case "work":
		c.given(Str(members, "work"))
	case "post":
		c.rest.asked[id] = true
	}
	err := d.Command(t, members)
	// One it took is of the work the program has, or had last.
	if t == "post" && c.rest.waiting && c.rest.asked[id] {
		c.given(c.rest.work)
	}
	return err
}

// Main runs a driver as its command: `args` is the harness's own command,
// its first word read in the row's folder when it begins with `~/`
// (HomeWord). On a terminal it runs that command in its place, so the
// person signs in to the harness on the same row, or says that the program
// is not there; otherwise it serves the wire on standard input and output
// until either ends, a hangup or a TERM. Only `update` installs.
func Main(name string, program Program, args []string, newDriver func(command []string, c *Conn, home string) Driver) int {
	if len(args) == 0 {
		return Usage(name, fmt.Sprintf("usage: %s HARNESS [ARG]...", name))
	}
	home, err := os.UserHomeDir()
	if isTerminal(int(os.Stdin.Fd())) {
		if err != nil {
			fmt.Fprintf(os.Stderr, "%s: no home: %v\n", name, err)
			return 1
		}
		return runOnTerminal(name, program, args, home)
	}
	if err != nil {
		return Unserved(NewConn(name, os.Stdout, os.Stderr), Fail(1, WhyUnrunnable, "no home: "+err.Error()))
	}
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, unix.SIGTERM, unix.SIGHUP)
	c := NewConn(name, os.Stdout, os.Stderr)
	command := c.Runs(program, args, home)
	return Serve(c, newDriver(command, c, home), os.Stdin, stop)
}

func isTerminal(fd int) bool {
	_, err := unix.IoctlGetTermios(fd, unix.TCGETS)
	return err == nil
}

// runOnTerminal replaces the driver with the harness's command, its words
// as given, so the terminal is the harness's; with SignInWord last, its
// login in its place (Program.SignIn).
func runOnTerminal(name string, program Program, command []string, home string) int {
	command = program.loginOf(command)
	path, st := installed(name, program, command, home, os.Stderr)
	if st != 0 {
		return st
	}
	err := syscall.Exec(path, append([]string{HomeWord(command[0], home)}, command[1:]...), os.Environ())
	fmt.Fprintf(os.Stderr, "%s: %v\n", name, err)
	if errors.Is(err, syscall.ENOENT) {
		return 127
	}
	return 126
}
