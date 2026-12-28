// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

// Command cyfr-browser drives Aqua's browser: Chromium, drawn on a screen of
// its own, with its profile in a kept home. It is the command of a `driven` program row,
// which the backends service runs on a pseudo-terminal under the home's
// uid; its one host, Opus.Browser, speaks framed messages to it over that
// terminal's bytes, and it speaks the Chrome DevTools Protocol to Chrome
// over Chrome's debugging pipe, which never leaves the box. No debugging
// port is ever opened.
//
//	cyfr-browser [--chrome PATH] [--net-log PATH] [--chunk BYTES] [--keep-ms MS]
//
// It starts the image's screen (screen.go) and on it the image's Chromium,
// Debian's, by its absolute path (Dockerfile.locus), and fetches nothing;
// --chrome starts the Chrome at PATH instead. --net-log has Chrome log its network to PATH, which only
// tests pass.
//
// The framing and its messages are defined in
// contracts/vectors/browser_frames.json (its "comment"). The driver puts its
// terminal in raw mode, so frames pass both ways byte for byte, and writes
// nothing to its output but frames. It says `hello` once Chrome answers,
// or `hello` with an error and exits 1 when the screen or Chrome cannot
// start.
//
// Each `req` runs once, in a goroutine of its own. Its response text,
// `{"ok": …}` or `{"error": {"code", "message"}}`, with what a page's box
// says beside them when one refused it (box.go), goes out as `res`
// chunks through the one send slot (slot.go), which the host acknowledges
// chunk by chunk and may ask to send again. A `req` of op `screen` brings
// its window to the front and connects the person to the screen, whose
// bytes pass both ways beside the responses and which takes the size they
// see it at (viewer.go). A `req` of op
// `page` is a put, which runs once the `part`s that follow it have brought
// its files; the window's page is answered from them, and the calls it
// makes go up as `call`s, each fulfilled by the host's `answer` or ended by
// the driver's `callend`, and the host's `event`s of a call's run reach the
// document that made it before its answer (page.go). Whenever a window opens
// or closes, and when the host asks, `windows` says which stand, and `tabs`
// the addresses of a window's tabs whenever they change (tabs.go). Chrome or
// its screen ending ends the driver with 1; the host's `end`, before which
// the tabs are told a last time, its input ending, a hangup or a TERM
// closes Chrome, which then writes its profile, and its screen, and ends
// it with 0. Either way the profile is left without what Chrome makes or
// fetches again (copies.go).
package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

const (
	defaultChunk  = 49152
	defaultKeepMS = 120000
	// chromium is the image's Chromium, which its managed policy
	// (screen/policy.json) holds to what a person may do in it.
	chromium = "/usr/lib/chromium/chromium"
	// profileDir is the folder of the home that is Chrome's profile.
	profileDir = "chrome"
	// startWait bounds the screen's start and Chrome's first answer, each.
	startWait = 30 * time.Second
	// closeWait bounds Chrome's own shutdown before it is killed.
	closeWait = 5 * time.Second
)

var errChromeExited = errors.New("Chrome or its screen exited")

func main() {
	os.Exit(run(os.Args[1:]))
}

func run(args []string) int {
	flags := flag.NewFlagSet("cyfr-browser", flag.ContinueOnError)
	chrome := flags.String("chrome", chromium, "Chrome's binary")
	chunk := flags.Int("chunk", defaultChunk, "bytes of response text one res frame carries")
	keepMS := flags.Int64("keep-ms", defaultKeepMS, "milliseconds an unacknowledged response is kept")
	netLog := flags.String("net-log", "", "a file Chrome logs its network to")
	personFlag := flags.String("person", "", "the person's language and time zone, a JSON object of locale and time_zone")
	if err := flags.Parse(args); err != nil {
		return 2
	}
	who, err := readPerson(*personFlag)
	if flags.NArg() != 0 || *chunk < 1 || *chunk > maxChunk || *keepMS < 1 || *chrome == "" || err != nil {
		fmt.Fprintf(os.Stderr, "usage: cyfr-browser [--chrome PATH] [--net-log PATH] [--chunk 1-%d] [--keep-ms MS] "+
			"[--person '{\"locale\":TAG,\"time_zone\":ZONE}']\n", maxChunk)
		return 2
	}
	// The end is taken before anything is announced: a TERM that comes
	// while Chrome starts, or just after the hello, is held until the
	// serve loop takes it, and Chrome is then closed and the bye said.
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, unix.SIGTERM, unix.SIGHUP)
	defer signal.Stop(stop)
	if err := makeRaw(int(os.Stdin.Fd())); err != nil {
		fmt.Fprintln(os.Stderr, "cyfr-browser: its terminal:", err)
		return 1
	}
	s := newSlot(os.Stdout, *chunk, time.Duration(*keepMS)*time.Millisecond)
	hello := helloMessage{T: "hello", V: 1, Chunk: *chunk, KeepMS: *keepMS}
	b := newBrowser()
	b.person = who
	home, err := browserHome()
	if err != nil {
		hello.Error = "The browser could not start: " + err.Error() + "."
		_ = s.write(hello)
		return 1
	}
	removeLeftovers(home, os.Stderr)
	var logging []string
	if *netLog != "" {
		logging = []string{"--log-net-log=" + *netLog, "--net-log-capture-mode=Default"}
	}
	starting, cancel := context.WithTimeout(context.Background(), startWait)
	drawn, err := startScreen(starting)
	cancel()
	var running *chromeProcess
	if err == nil {
		b.screen = drawn
		running, err = startChrome(*chrome, home, drawn.name, b, logging)
	}
	if err != nil {
		if drawn != nil {
			drawn.close()
		}
		hello.Error = "The browser could not start: " + err.Error() + "."
		_ = s.write(hello)
		return 1
	}
	if err := s.write(hello); err != nil {
		running.close()
		drawn.close()
		return 1
	}
	ended := make(chan struct{})
	go func() {
		select {
		case <-running.exited:
		case <-drawn.ended:
		}
		close(ended)
	}()
	err = serve(os.Stdin, s, b, ended, stop)
	// Chrome is gone before the driver says bye, so whatever it writes as
	// it closes, the profile and a network log, is written by then.
	running.close()
	drawn.close()
	removeCopies(filepath.Join(home, profileDir), os.Stderr)
	_ = s.write(byeMessage{T: "bye"})
	if err != nil {
		if !errors.Is(err, errChromeExited) {
			fmt.Fprintln(os.Stderr, "cyfr-browser:", err)
		}
		return 1
	}
	return 0
}

// byeMessage is the driver's last message, once its Chrome has exited.
type byeMessage struct {
	T string `json:"t"`
}

// makeRaw sets the terminal on fd as cfmakeraw(3) does: no echo, no line
// editing, no signals, no flow control and no translation either way.
func makeRaw(fd int) error {
	t, err := unix.IoctlGetTermios(fd, unix.TCGETS)
	if err != nil {
		return err
	}
	t.Iflag &^= unix.IGNBRK | unix.BRKINT | unix.PARMRK | unix.ISTRIP | unix.INLCR | unix.IGNCR | unix.ICRNL | unix.IXON
	t.Oflag &^= unix.OPOST
	t.Lflag &^= unix.ECHO | unix.ECHONL | unix.ICANON | unix.ISIG | unix.IEXTEN
	t.Cflag &^= unix.CSIZE | unix.PARENB
	t.Cflag |= unix.CS8
	t.Cc[unix.VMIN], t.Cc[unix.VTIME] = 1, 0
	return unix.IoctlSetTermios(fd, unix.TCSETS, t)
}

// chromeProcess is the running Chrome and its pipe.
type chromeProcess struct {
	*process
	c *cdp
}

// quiet is how Chrome is started so that it reaches nothing by itself,
// beside what its managed policy says (screen/policy.json): no window of
// its own at start, so neither the pages of the profile's last session nor
// its startup pages load until a request asks for a window; and none of the
// traffic a browser makes on its own: update and component checks, sync,
// the time service, field trials, domain reliability, phishing models,
// metrics and pings, the cast and translate services, the server checks of
// autofill, optimization hints, the new tab's feed and lens, the AI Mode
// eligibility check (AimEnabled), which no narrower switch stops, the
// preconnect to the default search engine that every new window makes
// (PreconnectToSearch), and the list of on-device models, whose component
// is asked for at start whatever the component switches say, unless the
// list is given as a file: an empty one. Nor does it ask Google which
// accounts the profile is signed in to there, which no policy or switch
// stops: its own accounts server is the reserved origin, which answers it
// nothing, and a page's sign-in to Google is a page's like any other.
// Measured with Chrome's own network
// log over a start with nothing asked, over a session of put pages and
// with a person at its screen (tests/locus-backends-image/browser.py), it
// makes no request. Nor does Chrome ever ask a resolver for the reserved
// origin's name: what a page asks of it that no interception pauses, a
// socket, a preconnect or a shared worker's request, fails at once inside
// Chrome.
var quiet = []string{
	"--no-startup-window", "--no-first-run", "--no-default-browser-check", "--hide-crash-restore-bubble",
	"--disable-background-networking", "--disable-component-update", "--disable-sync",
	"--disable-domain-reliability", "--disable-client-side-phishing-detection", "--disable-default-apps",
	"--disable-component-extensions-with-background-pages", "--no-pings", "--metrics-recording-only",
	"--disable-breakpad", "--no-service-autorun", "--disable-search-engine-choice-screen",
	"--optimization-guide-manifest-override=/dev/null", "--gaia-url=https://" + reservedHost,
	"--disable-features=Translate,OptimizationHints,OptimizationHintsFetching,OptimizationGuideModelDownloading," +
		"OptimizationTargetPrediction,MediaRouter,DialMediaRouteProvider,AutofillServerCommunication," +
		"CertificateTransparencyComponentUpdater,NetworkTimeServiceQuerying,InterestFeedContentSuggestions," +
		"LensOverlay,AimEnabled,PreconnectToSearch",
	"--host-resolver-rules=MAP " + reservedHost + " ~NOTFOUND",
}

// browserHome is the folder the browser keeps its profile in, $HOME, which
// must name a folder by an absolute path: under any other, nothing is
// removed and Chrome is not started.
func browserHome() (string, error) {
	home := os.Getenv("HOME")
	if !filepath.IsAbs(home) {
		return "", errors.New("HOME names no folder")
	}
	if info, err := os.Stat(home); err != nil || !info.IsDir() {
		return "", errors.New("HOME names no folder")
	}
	return home, nil
}

// startChrome starts Chrome on the display named display and on its
// debugging pipe, with its profile in home's chrome folder, reaching
// nothing by itself (quiet), waits for its first answer, and gives b its
// pipe; logging is added to its flags.
func startChrome(path, home, display string, b *browser, logging []string) (*chromeProcess, error) {
	profile := filepath.Join(home, profileDir)
	// The host runs one session per person, so a singleton entry in the
	// profile is a dead Chrome's, and Chrome refuses the profile while it
	// stands.
	for _, name := range []string{"SingletonLock", "SingletonSocket", "SingletonCookie"} {
		if err := os.Remove(filepath.Join(profile, name)); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return nil, err
		}
	}
	if err := chromeTemp(home); err != nil {
		return nil, err
	}
	// Chrome's own sandbox cannot start under the backends service's
	// options (no new privileges, and a seccomp profile that denies making
	// a namespace), so Chrome runs without it, held by its space, the
	// egress guard, the read-only root and its memory bound.
	// The debugging pipe makes Chrome tell its pages navigator.webdriver is
	// true; AutomationControlled, the one feature behind it, is turned off
	// so it reads false as a person's browser does. Nothing else a page
	// reads changes with it.
	args := append([]string{"--no-sandbox", "--remote-debugging-pipe", "--disable-dev-shm-usage",
		"--password-store=basic", "--disable-blink-features=AutomationControlled", "--user-data-dir=" + profile}, quiet...)
	args = append(args, b.person.switches()...)
	// The person's zone is Chrome's process's TZ, and only Chrome's: the
	// driver's own environment, which a row of the browser never sets, holds
	// none (person.go).
	env := append(without(without(without(os.Environ(), "DBUS_SESSION_BUS_ADDRESS"), "TMPDIR"), "TZ"),
		"DBUS_SESSION_BUS_ADDRESS=disabled:", "TMPDIR="+chromeTmp, "DISPLAY="+display)
	env = append(env, b.person.env()...)
	p, err := launch(path, home, append(args, logging...), env, b.onTarget)
	if err != nil {
		return nil, err
	}
	b.c = p.c
	ctx, cancel := context.WithTimeout(context.Background(), startWait)
	defer cancel()
	if err := ready(ctx, p); err != nil {
		return nil, err
	}
	if err := p.c.call(ctx, "", "Target.setAutoAttach", browserTargets, nil); err != nil {
		p.kill()
		return nil, fmt.Errorf("Chrome refused to show the windows pages open (%v)", err)
	}
	return p, nil
}

// launch starts Chrome at path with args and env in home, its pipe's
// target events to onTarget.
func launch(path, home string, args, env []string, onTarget func(string, json.RawMessage)) (*chromeProcess, error) {
	commandsIn, commandsOut, err := os.Pipe()
	if err != nil {
		return nil, err
	}
	answersIn, answersOut, err := os.Pipe()
	if err != nil {
		commandsIn.Close()
		commandsOut.Close()
		return nil, err
	}
	cmd := exec.Command(path, args...)
	// Chrome runs in its home with its temporary folder named relative to
	// it (chromeTemp), so the socket that locks its profile has a short path
	// whatever the home's.
	cmd.Dir = home
	cmd.Env = env
	// Chrome reads its commands on fd 3 and writes its answers on fd 4. Its
	// standard streams are the null device, so nothing it prints reaches
	// the terminal.
	cmd.ExtraFiles = []*os.File{commandsIn, answersOut}
	started, err := start(cmd)
	commandsIn.Close()
	answersOut.Close()
	if err != nil {
		commandsOut.Close()
		answersIn.Close()
		return nil, err
	}
	go func() {
		<-started.exited
		commandsOut.Close()
	}()
	return &chromeProcess{process: started, c: newCDP(commandsOut, answersIn, onTarget)}, nil
}

// ready waits for p's Chrome's first answer, its version, has it report
// its targets' ends, and closes any page target it finds, which no window
// uses: with no startup window there is none. A Chrome that does not get
// there is killed, and the error says why.
func ready(ctx context.Context, p *chromeProcess) error {
	err := readied(ctx, p.c)
	if err != nil {
		p.kill()
		var refused *cdpError
		switch {
		case errors.Is(err, context.DeadlineExceeded):
			return fmt.Errorf("Chrome did not answer within %d seconds", int(startWait.Seconds()))
		case errors.As(err, &refused):
			return fmt.Errorf("Chrome refused %s", refused.Message)
		default:
			return fmt.Errorf("Chrome ended (%s)", p.cmd.ProcessState)
		}
	}
	return nil
}

func readied(ctx context.Context, c *cdp) error {
	if err := c.call(ctx, "", "Browser.getVersion", nil, nil); err != nil {
		return err
	}
	if err := c.call(ctx, "", "Target.setDiscoverTargets", map[string]any{"discover": true}, nil); err != nil {
		return err
	}
	var targets struct {
		TargetInfos []struct {
			TargetID string `json:"targetId"`
			Type     string `json:"type"`
		} `json:"targetInfos"`
	}
	if err := c.call(ctx, "", "Target.getTargets", nil, &targets); err != nil {
		return err
	}
	for _, t := range targets.TargetInfos {
		if t.Type == "page" {
			if err := c.call(ctx, "", "Target.closeTarget", map[string]any{"targetId": t.TargetID}, nil); err != nil {
				return err
			}
		}
	}
	return nil
}

// chromeTmp is Chrome's temporary folder, relative to the home it runs in.
// Chrome locks its profile with a socket in a folder it makes there, and a
// socket's path holds at most 107 bytes: a kept home's absolute path with
// a row's id leaves too little for Chrome's own names
// (/var/lib/locus/kept/mcp_<uuid>/tmp/org.chromium.Chromium.XXXXXX/SingletonSocket
// is 109), and Chrome aborts. Named relative to the home, the path it
// binds is short however long the home's.
const chromeTmp = "tmp"

// chromeTemp makes Chrome's temporary folder in home, a real folder of
// the home's and never one it links to, and removes the lock folders a
// dead Chrome left there: the host runs one session per person, so none is
// a live Chrome's. Only a real folder of that name is removed, never a file
// or a link.
func chromeTemp(home string) error {
	dir := filepath.Join(home, chromeTmp)
	if err := os.Mkdir(dir, 0o700); err != nil && !errors.Is(err, fs.ErrExist) {
		return err
	}
	if info, err := os.Lstat(dir); err != nil || !info.IsDir() {
		return fmt.Errorf("the home's %s is not a folder of its own", chromeTmp)
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		name := entry.Name()
		if !entry.IsDir() || !strings.HasPrefix(name, "org.chromium.Chromium.") {
			continue
		}
		if err := os.RemoveAll(filepath.Join(dir, name)); err != nil {
			return err
		}
	}
	return nil
}

func without(env []string, name string) []string {
	kept := env[:0:0]
	for _, entry := range env {
		if !strings.HasPrefix(entry, name+"=") {
			kept = append(kept, entry)
		}
	}
	return kept
}

// close asks Chrome to close, which writes its profile, and kills its
// process group when it has not within closeWait.
func (p *chromeProcess) close() {
	select {
	case <-p.exited:
		return
	default:
	}
	ctx, cancel := context.WithTimeout(context.Background(), closeWait)
	defer cancel()
	_ = p.c.call(ctx, "", "Browser.close", nil, nil)
	select {
	case <-p.exited:
	case <-ctx.Done():
		p.kill()
	}
}

// event is what the serve loop acts on: a host message, a request's
// response made ready, what became of a person's connection to the screen
// (viewer.go), or the end of the host's input. A part's bytes are its text; an answer's status and body
// are its own; an event's token is its ev and its event's JSON its text.
type event struct {
	kind   string
	id     int64
	seq    int64
	req    request
	win    string
	text   []byte
	failed bool
	conn   net.Conn
	err    error
	view   size
	status int
	body   string
	ev     string
}

// serve answers the host until its input ends (nil), Chrome exits
// (errChromeExited), a stop signal arrives (nil) or the output fails.
func serve(in io.Reader, s *slot, b *browser, exited <-chan struct{}, stop <-chan os.Signal) error {
	events := make(chan event, 64)
	looking, enough := context.WithCancel(context.Background())
	defer enough()
	vs := &viewers{b: b, s: s, ctx: looking, events: events}
	defer vs.stop()
	runRequest := func(r request) {
		go func() { events <- event{kind: "ready", id: r.ID, win: r.Win, text: b.do(r)} }()
	}
	ps := newPuts(s, runRequest)
	cl := newCalls(b, s)
	go readFrames(in, events)
	go b.looks(looking)
	if screen, ok := b.screen.(*screen); ok {
		go b.placeWindows(looking, screen)
	}
	told, tabs := windowsMessage{T: "windows", Names: []string{}}, map[string]tabsMessage{}
	var afterView []event
	// tell says which windows stand when that differs from what the host was
	// last told, before a response that comes after the change; and before it,
	// of each window closed on purpose, that it holds no tab (tabs.go). The
	// person is shown the screen while their thread is one of them.
	tell := func(force bool) error {
		now := b.stand()
		vs.keep(now.Names)
		var ended *viewer
		if vs.closing != nil {
			select {
			case <-vs.closedView():
				ended, vs.closing = vs.closing, nil
			default:
				// Defer only the disappearing view's notification.
				name := vs.closing.win
				if slices.Contains(told.Names, name) && !slices.Contains(now.Names, name) {
					now.Names = append(now.Names, name)
					slices.Sort(now.Names)
				}
			}
		}
		for _, name := range told.Names {
			if slices.Contains(now.Names, name) {
				continue
			}
			delete(tabs, name)
			if !b.wentAway(name) {
				if err := s.write(tabsMessage{T: "tabs", Win: name, Tabs: []openTab{}}); err != nil {
					return err
				}
			}
		}
		if force || !slices.Equal(now.Names, told.Names) {
			told = now
			if err := s.write(now); err != nil {
				return err
			}
		}
		if ended != nil {
			if err := s.write(screenendMessage{T: "screenend", ID: ended.id}); err != nil {
				return err
			}
			for _, e := range afterView {
				if err := s.ready(e.id, e.text); err != nil {
					return err
				}
			}
			afterView = nil
		}
		return nil
	}
	// tellTabs says the tabs of each window the host was told stands, when
	// they are not what it was last told: before what stands now is looked at,
	// since a window put away goes as soon as its tabs are taken here, and
	// after, of those that opened since.
	tellTabs := func(now []tabsMessage) error {
		differ := func() error {
			for _, m := range now {
				if last, ok := tabs[m.Win]; ok && last.same(m) || !slices.Contains(told.Names, m.Win) {
					continue
				}
				tabs[m.Win] = m
				if err := s.write(m); err != nil {
					return err
				}
			}
			return nil
		}
		if err := differ(); err != nil {
			return err
		}
		if err := tell(false); err != nil {
			return err
		}
		return differ()
	}
	tick := time.NewTicker(min(max(s.keep/4, 10*time.Millisecond), time.Second))
	defer tick.Stop()
	for {
		var err error
		select {
		case <-exited:
			return errChromeExited
		case <-stop:
			return nil
		case <-tick.C:
			if err = s.expire(); err == nil {
				err = ps.expire()
			}
		case pe := <-b.pages:
			err = cl.take(pe)
		case <-vs.closedView():
			err = tell(false)
		case <-b.moved:
			err = tell(false)
		case now := <-b.tabs:
			err = tellTabs(now)
		case e := <-events:
			switch e.kind {
			case "end":
				return nil
			case "req":
				var run bool
				if run, err = s.take(e.req.ID); run && e.req.Op == "screen" {
					err = vs.open(e.req)
				} else if run && (e.req.Op == "page" || e.req.Op == "restore" && e.req.Of > 0) {
					err = ps.start(e.req)
				} else if run {
					runRequest(e.req)
				}
			case "ready":
				if err = tell(false); err != nil {
					break
				}
				// Answers for the disappearing window follow its notices.
				if vs.closing != nil && vs.closing.win == e.win {
					afterView = append(afterView, e)
				} else {
					err = s.ready(e.id, e.text)
				}
			case "which":
				clear(tabs)
				b.changed()
				err = tell(true)
			case "finish":
				go func() {
					ctx, cancel := context.WithTimeout(context.Background(), lastLook)
					defer cancel()
					_ = b.tell(ctx, "")
					events <- event{kind: "end"}
				}()
			case "part":
				err = ps.part(e.id, e.seq, e.text, e.failed)
			case "answer":
				cl.answer(e.id, e.status, e.body)
			case "event":
				cl.event(e.id, e.ev, e.text)
			case "ack":
				err = s.ack(e.id, int(e.seq))
			case "again":
				err = s.again(e.id, int(e.seq))
			case "opened":
				if err = tell(false); err == nil {
					err = vs.opened(e)
				}
				if err == nil {
					err = tell(false)
				}
				vs.rest()
			case "drawn", "written", "closed", "screen", "screenack", "screensize", "screenend":
				if err = tell(false); err == nil {
					err = vs.take(e)
				}
				vs.rest()
			}
		}
		if err != nil {
			return err
		}
	}
}

// readFrames turns the host's frames into events; a body that is no
// message of the host's is passed over.
func readFrames(in io.Reader, events chan<- event) {
	r := reader{max: maxToDriver}
	buf := make([]byte, 64<<10)
	for {
		n, err := in.Read(buf)
		for _, body := range r.feed(buf[:n]) {
			if e, ok := parse(body); ok {
				events <- e
			}
		}
		if err != nil {
			events <- event{kind: "end"}
			return
		}
	}
}

func parse(body []byte) (event, bool) {
	var m struct {
		T      string          `json:"t"`
		ID     *int64          `json:"id"`
		Seq    *int64          `json:"seq"`
		Win    string          `json:"win"`
		Op     string          `json:"op"`
		Args   json.RawMessage `json:"args"`
		Of     int64           `json:"of"`
		Bytes  *string         `json:"bytes"`
		Part   *string         `json:"part"`
		Width  int             `json:"width"`
		Height int             `json:"height"`
		Status *int            `json:"status"`
		Body   *string         `json:"body"`
		Ev     *string         `json:"ev"`
		Event  json.RawMessage `json:"event"`
	}
	if json.Unmarshal(body, &m) != nil {
		return event{}, false
	}
	switch m.T {
	case "which":
		return event{kind: "which"}, true
	case "end":
		return event{kind: "finish"}, true
	}
	if m.ID == nil {
		return event{}, false
	}
	switch m.T {
	case "req":
		return event{kind: "req", req: request{ID: *m.ID, Win: m.Win, Op: m.Op, Args: m.Args, Of: m.Of}}, true
	case "part":
		if m.Seq == nil || m.Part == nil {
			return event{}, false
		}
		data, err := base64.StdEncoding.DecodeString(*m.Part)
		return event{kind: "part", id: *m.ID, seq: *m.Seq, text: data, failed: err != nil}, true
	case "answer":
		if m.Status == nil || m.Body == nil {
			return event{}, false
		}
		return event{kind: "answer", id: *m.ID, status: *m.Status, body: *m.Body}, true
	case "event":
		if m.Ev == nil || len(m.Event) == 0 || m.Event[0] != '{' {
			return event{}, false
		}
		return event{kind: "event", id: *m.ID, ev: *m.Ev, text: m.Event}, true
	case "screen":
		if m.Seq == nil || m.Bytes == nil {
			return event{}, false
		}
		data, err := base64.StdEncoding.DecodeString(*m.Bytes)
		return event{kind: "screen", id: *m.ID, seq: *m.Seq, text: data, failed: err != nil}, true
	case "ack", "again", "screenack":
		if m.Seq == nil {
			return event{}, false
		}
		return event{kind: m.T, id: *m.ID, seq: *m.Seq}, true
	case "screensize":
		return event{kind: "screensize", id: *m.ID, view: size{m.Width, m.Height}}, m.Width > 0 && m.Height > 0
	case "screenend":
		return event{kind: "screenend", id: *m.ID}, true
	}
	return event{}, false
}
