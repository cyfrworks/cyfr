// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"bytes"
	"fmt"
	"io"
	"net/url"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"sync"
	"syscall"
	"time"
)

// The ways a program's login goes on once it has named its sign-in page
// (SignIn.Way, the wire's `ways`).
const (
	// WayLinkCode: the person opens the link and pastes back the code the
	// vendor's page then shows, which the login reads on its input.
	WayLinkCode = "link_code"
	// WayDeviceCode: the login also names a code, which the person enters
	// on the vendor's page; the login learns of the sign-in itself.
	WayDeviceCode = "device_code"
	// WayLink: the person opens the link and signs in there; the login
	// learns of it itself.
	WayLink = "link"
)

// SignIn is a program's own login as its driver runs it with no terminal:
// Words follow the row's command to start it, Env joins the driver's
// environment for the login alone, Way says how it goes on once it has
// named its sign-in page, and Hosts are the hosts that page may be on,
// each exact. A login that names a page anywhere else is ended and its
// page never shown.
type SignIn struct {
	Words []string
	Env   []string
	Way   string
	Hosts []string
}

// CheckMessage is the one short message a check sends its program.
const CheckMessage = "Reply with the single word OK."

const (
	// LinkWait bounds a login's naming of its page (the vector's
	// link_wait_ms).
	LinkWait = time.Minute
	// SignInWait bounds a login's whole life, from its start (the vector's
	// sign_in_wait_ms): the fifteen minutes the longest-lived vendor code
	// lasts (OpenAI Codex's).
	SignInWait = 15 * time.Minute
	// CodeWait bounds a login's end after a pasted code (the vector's
	// code_wait_ms).
	CodeWait = time.Minute
	// CheckWait bounds a check's one message (the vector's check_wait_ms).
	CheckWait = 2 * time.Minute
	// maxLoginLine bounds one line of a login's output: past it, nothing
	// more of the output is read.
	maxLoginLine = 64 << 10
)

// deviceCode is a code a login names for the person to enter on its page:
// groups of capitals and digits joined by hyphens (OpenAI's `XXXX-XXXXX`),
// of at most maxDeviceCode bytes, so a code never reads as a sentence.
var deviceCode = regexp.MustCompile(`^[A-Z0-9]{3,}(?:-[A-Z0-9]{3,})+$`)

// maxDeviceCode is the longest code CYFR shows: the longest a vendor's
// login was seen to name (OpenAI Codex's, ten bytes), with room.
const maxDeviceCode = 16

// login is a program's login running beside the loop, between the `sign_in`
// that started it and the `code` that ends it, for at most its life. Its
// page and, for a device code, its code are read as it names them; until
// then its lines that name neither are kept (`said`, their last outputKept
// bytes) for a refusal of a login that named no page to carry after the
// driver's kind. Nothing after its page is kept: a refusal is recorded,
// and what a login says after its page can repeat its page, its code or
// the code the person pasted, which pass through and are logged nowhere.
// A page the driver judged is never answered, so its refusal carries none
// of the login's words. Nothing of it outlives the driver.
type login struct {
	way    string
	hosts  []string
	cmd    *exec.Cmd
	stdin  io.WriteCloser
	done   chan struct{}
	named  chan struct{}
	life   *time.Timer
	status int

	mu      sync.Mutex
	link    string
	code    string
	refusal string
	isNamed bool
	expired bool
	said    tail
}

// startLogin starts `argv`, the row's command and its program's login
// words, in the row's folder with the login's environment, in a process
// group of its own, its output and standard error read together, its input
// held for a pasted code. Its end is its process's: a process that left
// its group and holds its output open holds that end no longer than
// closeWait, as an update's (runBounded).
func (c *Conn) startLogin(argv []string, s SignIn) (*login, error) {
	path, err := exec.LookPath(argv[0])
	if err != nil {
		return nil, err
	}
	cmd := exec.Command(path, argv[1:]...)
	cmd.Args = argv
	cmd.Dir = c.home
	if len(s.Env) > 0 {
		cmd.Env = append(os.Environ(), s.Env...)
	}
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true, Pdeathsig: syscall.SIGKILL}
	cmd.WaitDelay = closeWait
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	l := &login{way: s.Way, hosts: s.Hosts, cmd: cmd, stdin: stdin, done: make(chan struct{}), named: make(chan struct{})}
	out := &loginOutput{l: l}
	cmd.Stdout, cmd.Stderr = out, out
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	go func() {
		err := cmd.Wait()
		out.end()
		l.mu.Lock()
		l.status = status(err)
		l.mu.Unlock()
		close(l.done)
	}()
	l.life = time.AfterFunc(c.signInWait(), func() {
		l.mu.Lock()
		l.expired = true
		l.mu.Unlock()
		l.kill()
	})
	return l, nil
}

func (l *login) kill() { _ = syscall.Kill(-l.cmd.Process.Pid, syscall.SIGKILL) }

// loginOutput is a login's output as exec copies it: each line is taken
// as it ends, and a last one with none at the login's end (`end`); a line
// past maxLoginLine ends the reading, the rest of the output discarded.
type loginOutput struct {
	l    *login
	line []byte
	over bool
}

func (o *loginOutput) Write(p []byte) (int, error) {
	n := len(p)
	for !o.over && len(p) > 0 {
		i := bytes.IndexByte(p, '\n')
		if i < 0 {
			o.line = append(o.line, p...)
			o.over = len(o.line) > maxLoginLine
			break
		}
		o.line = append(o.line, p[:i]...)
		p = p[i+1:]
		o.end()
	}
	return n, nil
}

// end takes the line read so far, unless it is past the bound.
func (o *loginOutput) end() {
	if o.over = o.over || len(o.line) > maxLoginLine; !o.over && len(o.line) > 0 {
		o.l.take(string(o.line))
	}
	o.line = o.line[:0]
}

// take reads one line until the page is named: its first address, which
// must be an https address on one of the hosts, and for a device code the
// code. A line before the page that holds no address and no code is kept
// as what the login said (`said`); every line after it is passed over.
func (l *login) take(line string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.isNamed {
		return
	}
	// A line with an address anywhere in it, read as the page or not, or
	// with a code, is none of what the login said.
	carried := strings.Contains(line, "://")
	for _, word := range strings.Fields(line) {
		if strings.HasPrefix(word, "http://") || strings.HasPrefix(word, "https://") {
			if l.link == "" {
				l.judge(strings.TrimRight(word, ".,;:)>\"'"))
			}
			continue
		}
		if l.way == WayDeviceCode && l.code == "" && deviceCode.MatchString(word) {
			carried = true
			if len(word) > maxDeviceCode {
				l.refusal = "named a device code longer than CYFR shows"
			} else {
				l.code = word
			}
		}
	}
	if l.refusal != "" || l.link != "" && (l.way != WayDeviceCode || l.code != "") {
		l.isNamed = true
		close(l.named)
		return
	}
	if !carried {
		_, _ = l.said.Write([]byte(line + "\n"))
	}
}

// judge takes the login's first address as its page, or its refusal: an
// address that is not https, carries a user, is on none of the hosts or
// is past the wire's bound.
func (l *login) judge(address string) {
	u, err := url.Parse(address)
	switch {
	case err != nil || u.Scheme != "https" || u.User != nil || u.Hostname() == "":
		l.refusal = "named a sign-in page that is no https address CYFR shows"
	case !hostIn(u.Hostname(), l.hosts):
		l.refusal = "named a sign-in page on a host other than " + strings.Join(l.hosts, ", ")
	case !IsLink(address):
		l.refusal = "named a sign-in page longer than CYFR shows"
	default:
		l.link = address
	}
}

func hostIn(host string, hosts []string) bool {
	for _, h := range hosts {
		if strings.EqualFold(host, h) {
			return true
		}
	}
	return false
}

// endLogin ends a login still running, its whole group, and waits for its
// end: a new sign-in, a code answered, or the driver's end.
func (c *Conn) endLogin() {
	l := c.login
	if l == nil {
		return
	}
	c.login = nil
	l.life.Stop()
	l.kill()
	<-l.done
}

// signInFor is why the row's program cannot be signed in here: no program,
// none declared, or none installed; "" when it can.
func (c *Conn) signInFor() string {
	p := c.program
	switch {
	case p == nil:
		return "This row's command runs no program CYFR signs in."
	case p.SignIn.Way == "":
		return fmt.Sprintf("%s signs in only on its own terminal; open it on the Programs page.", p.Title)
	}
	if _, err := exec.LookPath(c.run[0]); err != nil {
		return fmt.Sprintf("%s is not installed in this row's folder yet; install it first.", p.Title)
	}
	return ""
}

// startSignIn answers `sign_in` (the wire's comment): the program's login
// started, ending any earlier one, and answered `signing_in` once it has
// named its page, and its code for a device code, or `refused`. The login
// goes on beside the loop for a `code`.
func (c *Conn) startSignIn(id string) error {
	c.endLogin()
	if why := c.signInFor(); why != "" {
		return c.Refuse(id, why)
	}
	p := c.program
	l, err := c.startLogin(append(append([]string{}, c.run...), p.SignIn.Words...), p.SignIn)
	if err != nil {
		fmt.Fprintf(c.ErrOut, "%s: the login did not start: %v\n", c.name, err)
		return c.Refuse(id, fmt.Sprintf("%s's sign-in did not start.", p.Title))
	}
	c.login = l
	var answer *Event
	var named bool
	c.runAside(func(cancel <-chan struct{}) { answer, named = c.named(id, l, cancel) }, func(stopped bool) error {
		if stopped {
			return nil
		}
		if !named {
			c.endLogin()
		}
		return c.Emit(answer)
	})
	return nil
}

// named waits for the login to name its page, at most LinkWait, and
// answers it, saying whether it did, or why not.
func (c *Conn) named(id string, l *login, cancel <-chan struct{}) (*Event, bool) {
	p := c.program
	timer := time.NewTimer(c.linkWait())
	defer timer.Stop()
	select {
	case <-l.named:
	case <-l.done:
	case <-timer.C:
	case <-cancel:
		return nil, false
	}
	l.mu.Lock()
	isNamed, link, code, refusal := l.isNamed, l.link, l.code, l.refusal
	l.mu.Unlock()
	refuse := func(reason string) (*Event, bool) {
		return NewEvent("refused").Set("id", id).Set("reason", reason), false
	}
	switch {
	// A page the driver judged is never answered: its refusal carries
	// nothing the login said.
	case refusal != "":
		return refuse(fmt.Sprintf("%s %s, so CYFR ended its sign-in.", p.Title, refusal))
	case isNamed:
		return NewEvent("signing_in").Set("id", id).Set("way", l.way).Set("link", link).SetOptional("code", code), true
	}
	said := l.said.bytes()
	select {
	case <-l.done:
		return refuse(Reason(p.Title+"'s sign-in ended before it named its page; sign in again", said))
	default:
		return refuse(Reason(fmt.Sprintf("%s's sign-in named no page within %s", p.Title, span(c.linkWait())), said))
	}
}

// startCode answers `code` (the wire's comment): the pasted code written
// to the login, for a login that takes one, and the login's end awaited,
// answered `accepted` when it ended well, or `refused`. Whichever way, the
// login is over after it.
func (c *Conn) startCode(id string, code string, given bool) error {
	l := c.login
	title := "this row's program"
	if c.program != nil {
		title = c.program.Title
	}
	switch {
	case l == nil:
		return c.Refuse(id, fmt.Sprintf("No sign-in of %s is under way here; sign in again.", title))
	case l.way == WayLinkCode && !given:
		return c.Refuse(id, fmt.Sprintf("%s's sign-in takes the code its page shows; paste it.", title))
	case l.way != WayLinkCode && given:
		return c.Refuse(id, fmt.Sprintf("%s's sign-in takes no code here; finish it on its page.", title))
	}
	bound := c.signInWait()
	if given {
		// A login that has ended takes nothing; its end answers.
		_, _ = l.stdin.Write([]byte(code + "\n"))
		bound = c.codeWait()
	}
	var answer *Event
	c.runAside(func(cancel <-chan struct{}) { answer = c.ended(id, title, l, given, bound, cancel) }, func(stopped bool) error {
		c.endLogin()
		if stopped {
			return nil
		}
		return c.Emit(answer)
	})
	return nil
}

// ended waits for the login's end, at most `bound` and never past its
// life, and answers it: a refusal in the driver's own sentence, for a code
// the login did not take (`given`), a login not finished in time, or one
// that ended without signing in. None of the login's words follow, since
// what it says after its page can repeat the code (login).
func (c *Conn) ended(id, title string, l *login, given bool, bound time.Duration, cancel <-chan struct{}) *Event {
	timer := time.NewTimer(bound)
	defer timer.Stop()
	stopped := false
	select {
	case <-l.done:
	case <-timer.C:
		stopped = true
		l.kill()
		<-l.done
	case <-cancel:
		return nil
	}
	l.mu.Lock()
	st, expired := l.status, l.expired
	l.mu.Unlock()
	if st == 0 && !stopped && !expired {
		return NewEvent("accepted").Set("id", id)
	}
	refuse := func(reason string) *Event { return NewEvent("refused").Set("id", id).Set("reason", reason) }
	switch {
	case stopped || expired:
		return refuse(title + "'s sign-in was not finished in time; sign in again.")
	case given:
		return refuse(title + " did not take that code; sign in again for a new one.")
	}
	return refuse(title + "'s sign-in ended before it signed in; sign in again.")
}

// startCheck answers `check` (the wire's comment): the program sent one
// short message by its own words, answered `ready` once it answered and
// ended well, or `refused`, the driver's kind with the program's last
// words, its output's and standard error's.
func (c *Conn) startCheck(id string) error {
	p := c.program
	if p == nil || len(p.Check) == 0 {
		return c.Refuse(id, "This row's command runs no program CYFR checks.")
	}
	path, err := exec.LookPath(c.run[0])
	if err != nil {
		return c.Refuse(id, fmt.Sprintf("%s is not installed in this row's folder yet; install it first.", p.Title))
	}
	argv := append(append([]string{}, c.run...), p.Check...)
	var answer *Event
	c.runAside(func(cancel <-chan struct{}) {
		cmd := exec.Command(path, argv[1:]...)
		cmd.Args = argv
		cmd.Dir = c.home
		out, st, err := runBounded(cmd, c.checkWait(), cancel)
		refuse := func(kind string) { answer = NewEvent("refused").Set("id", id).Set("reason", Reason(kind, out)) }
		switch {
		case err != nil:
			refuse(p.Title + " did not start for CYFR's check")
		case st == 0:
			answer = NewEvent("ready").Set("id", id)
		case st < 0:
			refuse(fmt.Sprintf("%s did not answer CYFR's check within %s", p.Title, span(c.checkWait())))
		default:
			refuse(p.Title + " did not answer CYFR's check")
		}
	}, func(stopped bool) error {
		if stopped {
			return nil
		}
		return c.Emit(answer)
	})
	return nil
}

// span says a bound as a person reads it.
func span(d time.Duration) string {
	switch {
	case d == time.Minute:
		return "a minute"
	case d >= time.Minute && d%time.Minute == 0:
		return fmt.Sprintf("%d minutes", d/time.Minute)
	}
	return d.String()
}

func (c *Conn) linkWait() time.Duration   { return orDefault(c.LinkWait, LinkWait) }
func (c *Conn) signInWait() time.Duration { return orDefault(c.SignInWait, SignInWait) }
func (c *Conn) codeWait() time.Duration   { return orDefault(c.CodeWait, CodeWait) }
func (c *Conn) checkWait() time.Duration  { return orDefault(c.CheckWait, CheckWait) }

func orDefault(d, otherwise time.Duration) time.Duration {
	if d > 0 {
		return d
	}
	return otherwise
}
