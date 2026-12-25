// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

// The two programs of the stand-in home, built once.
var cyfrd, teller string

func TestMain(m *testing.M) {
	folder, err := os.MkdirTemp("", "hostd-test")
	if err != nil {
		panic(err)
	}
	cyfrd, teller = filepath.Join(folder, "cyfrd"), filepath.Join(folder, "cyfr-teller")
	built, err := exec.Command("go", "build", "-o", cyfrd, "./fakehome").CombinedOutput()
	if err != nil {
		panic(string(built))
	}
	if err := os.Link(cyfrd, teller); err != nil {
		panic(err)
	}
	code := m.Run()
	os.RemoveAll(folder)
	os.Exit(code)
}

// said is what a stand-in home answers a request with.
type said struct {
	HomeID     string      `json:"home_id"`
	Activation string      `json:"activation"`
	Generation uint64      `json:"generation"`
	Host       string      `json:"host"`
	URI        string      `json:"uri"`
	Header     http.Header `json:"header"`
	Body       string      `json:"body"`
}

type bench struct {
	*testing.T
	node *Node
	url  string
}

// node is one of so many homes, all closed, that this test asks as a
// browser would. Its homes run as this test's own user: what two users are
// kept from is proved where there are two (run-hosting-bench.sh).
func node(t *testing.T, homes int, change ...func(*Programs)) bench {
	t.Helper()
	// Shorter than a test's own folder, for the sockets' paths.
	root, err := os.MkdirTemp("", "h")
	if err != nil {
		t.Fatal(err)
	}
	programs := &Programs{
		Cyfrd: cyfrd, Teller: teller, Directory: "https://accounts.cyfr.test",
		WakeWithin: 15 * time.Second, DrainWithin: 15 * time.Second, Log: os.Stderr,
	}
	for _, change := range change {
		change(programs)
	}
	own := Users{Cyfrd: uint32(os.Geteuid()), Teller: uint32(os.Geteuid()), Group: uint32(os.Getegid())}
	var all []*Home
	for i := range homes {
		home, err := NewHome(root, fmt.Sprintf("home-%02d.cyfr.test", i+1), own, programs)
		if err != nil {
			t.Fatal(err)
		}
		all = append(all, home)
	}
	made := NewNode(all)
	public := httptest.NewServer(made)
	t.Cleanup(func() {
		_ = made.Stop()
		public.Close()
		os.RemoveAll(root)
	})
	return bench{t, made, public.URL}
}

func (b bench) request(method, host, uri, body string, header http.Header) (*http.Response, string) {
	b.Helper()
	request, err := http.NewRequest(method, b.url+uri, strings.NewReader(body))
	if err != nil {
		b.Fatal(err)
	}
	request.Host = host
	for name, values := range header {
		request.Header[name] = values
	}
	answer, err := http.DefaultClient.Do(request)
	if err != nil {
		b.Error(err)
		return &http.Response{Header: http.Header{}}, ""
	}
	defer answer.Body.Close()
	text, err := io.ReadAll(answer.Body)
	if err != nil {
		b.Error(err)
	}
	return answer, string(text)
}

// ask is what the home at host answers.
func (b bench) ask(host, uri string) said {
	b.Helper()
	answer, text := b.request("GET", host, uri, "", nil)
	var s said
	if answer.StatusCode != http.StatusOK {
		b.Errorf("%s answered %d: %s", host, answer.StatusCode, text)
	} else if err := json.Unmarshal([]byte(text), &s); err != nil {
		b.Errorf("%s: %v in %s", host, err, text)
	}
	return s
}

func (b bench) close(home *Home) {
	b.Helper()
	if err := home.Close(b.Context()); err != nil {
		b.Fatal(err)
	}
}

func (b bench) plant(folder, name, text string) {
	b.Helper()
	if err := os.WriteFile(filepath.Join(folder, name), []byte(text), 0o600); err != nil {
		b.Fatal(err)
	}
}

func eventually(t *testing.T, what string, is func() bool) {
	t.Helper()
	for deadline := time.Now().Add(15 * time.Second); !is(); time.Sleep(2 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("never: %s", what)
		}
	}
}

// gone holds a home that is closed to having left nothing running.
func (b bench) gone(home *Home, pids ...int) {
	b.Helper()
	status := home.Status()
	if status.State != Closed || status.Cyfrd != 0 || status.Teller != 0 {
		b.Errorf("%s is not closed: %+v", home.Host, status)
	}
	for _, pid := range pids {
		if pid == 0 {
			b.Error("a process that was never seen")
		} else if err := syscall.Kill(pid, 0); !errors.Is(err, syscall.ESRCH) {
			b.Errorf("process %d of %s is still there: %v", pid, home.Host, err)
		}
	}
}

func TestTwentyHomesAreReachedByHostnameAlone(t *testing.T) {
	t.Parallel()
	b := node(t, 20)
	var all sync.WaitGroup
	for round := range 5 {
		for i, home := range b.node.homes {
			all.Go(func() {
				// Every one names another home wherever it is not asked to.
				other := b.node.homes[(i+1)%20]
				uri := fmt.Sprintf("/%s?host=%s&round=%d;%%zz", other.ID, other.Host, round)
				answer, text := b.request("POST", home.Host, uri, other.Host, http.Header{
					"Cookie": {"home=" + other.ID}, "X-Forwarded-Host": {other.Host}, "X-Forwarded-For": {"9.9.9.9"},
					"X-Forwarded-Port": {"1"}, "Forwarded": {"host=" + other.Host}, "X-Own": {"kept"},
				})
				var s said
				if err := json.Unmarshal([]byte(text), &s); answer.StatusCode != http.StatusOK || err != nil {
					t.Errorf("%s answered %d: %s", home.Host, answer.StatusCode, text)
					return
				}
				if s.HomeID != home.ID || s.Host != home.Host || s.URI != uri || s.Body != other.Host || s.Header.Get("Cookie") != "home="+other.ID || s.Header.Get("X-Own") != "kept" {
					t.Errorf("%s was answered by, or its request changed on the way to, %+v", home.Host, s)
				}
				forwarded := map[string]string{}
				for name := range s.Header {
					if strings.Contains(name, "Forwarded") {
						forwarded[name] = s.Header.Get(name)
					}
				}
				if len(forwarded) != 2 || forwarded["X-Forwarded-Host"] != home.Host || forwarded["X-Forwarded-Proto"] != "http" {
					t.Errorf("%s was told %v of its proxy", home.Host, forwarded)
				}
			})
		}
	}
	all.Wait()
	if s := b.ask("HOME-07.cyfr.test:80", "/"); s.HomeID != b.node.homes[6].ID {
		t.Errorf("a name in capitals and with a port reached %s", s.HomeID)
	}
}

func TestANameThatIsNoHomesIsRefused(t *testing.T) {
	t.Parallel()
	b := node(t, 1)
	for _, host := range []string{"home-02.cyfr.test", "cyfr.test", "x.home-01.cyfr.test", "home-01.cyfr.test.x", "127.0.0.1"} {
		if answer, _ := b.request("GET", host, "/", "", nil); answer.StatusCode != http.StatusMisdirectedRequest {
			t.Errorf("%s answered %d", host, answer.StatusCode)
		}
	}
	b.gone(b.node.homes[0])
}

func TestAClosedHomeOpensOnceForAllWhoAskAtOnce(t *testing.T) {
	t.Parallel()
	b := node(t, 1)
	home := b.node.homes[0]
	b.gone(home)
	answers := make(chan said, 32)
	for range cap(answers) {
		go func() { answers <- b.ask(home.Host, "/") }()
	}
	for range cap(answers) {
		if s := <-answers; s.Generation != 1 || s.HomeID != home.ID {
			t.Errorf("it opened more than once: %+v", s)
		}
	}
}

func TestADrainAnswersWhatWasAskedAndLeavesNothing(t *testing.T) {
	t.Parallel()
	b := node(t, 1)
	home := b.node.homes[0]
	first := b.ask(home.Host, "/")
	open := home.Status()
	if open.State != Open || open.Activation != first.Activation {
		t.Fatalf("it is not open: %+v", open)
	}

	held := make(chan said)
	go func() { held <- b.ask(home.Host, "/hold") }()
	time.Sleep(100 * time.Millisecond)
	closed := make(chan error)
	go func() { closed <- home.Close(t.Context()) }()
	eventually(t, "it drains", func() bool { return home.stateNow() != Open })
	// Asked for while it drains, it opens again once it has.
	next := b.ask(home.Host, "/")
	if s := <-held; s.Activation != first.Activation {
		t.Errorf("what was asked before the drain was answered by %+v", s)
	}
	if err := <-closed; err != nil {
		t.Error(err)
	}
	if next.Generation != 2 || next.Activation == first.Activation {
		t.Errorf("what was asked in the drain was answered by %+v", next)
	}

	again := home.Status()
	b.close(home)
	b.gone(home, open.Cyfrd, open.Teller, again.Cyfrd, again.Teller)
	if status := home.Status(); status.Generation != 2 || status.LastExit == nil || *status.LastExit != 0 {
		t.Errorf("it did not say how it ended: %+v", status)
	}
}

func TestAHomeWhoseStatusPipeLosesItsReaderEnds(t *testing.T) {
	t.Parallel()
	b := node(t, 1)
	home := b.node.homes[0]
	cyfrd, status, err := home.startCyfrd()
	if err != nil {
		t.Fatal(err)
	}
	stop, stopped := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(stopped)
		home.keepTeller(&opening{}, stop)
	}()
	line, err := bufio.NewReader(status).ReadString('\n')
	if err != nil || !strings.Contains(line, `"ready"`) {
		t.Fatalf("it said %q, %v", line, err)
	}
	status.Close()
	select {
	case <-cyfrd.ended:
	case <-time.After(15 * time.Second):
		cyfrd.kill()
		t.Fatal("it runs on with no reader")
	}
	if cyfrd.code != 0 {
		t.Errorf("it exited %d", cyfrd.code)
	}
	close(stop)
	<-stopped
}

// Hostd closes its own end over a line that is no status, and by the same
// rule the home ends.
func TestAHomeThatSaysNoStatusIsEnded(t *testing.T) {
	t.Parallel()
	b := node(t, 1)
	home := b.node.homes[0]
	b.plant(home.folder(), "fault", "garbled")
	b.refused(home)
	if status := home.Status(); *status.LastExit != 0 {
		t.Errorf("it was not left to drain: %+v", status)
	}
}

// A home that closes its status pipe and stays can no longer be told apart
// from one that is well: it is drained.
func TestAHomeThatClosesItsStatusPipeIsDrained(t *testing.T) {
	t.Parallel()
	b := node(t, 1)
	home := b.node.homes[0]
	b.plant(home.folder(), "fault", "mute")
	conn, err := home.Dial(t.Context())
	if err != nil && !errors.As(err, new(wakeError)) {
		t.Fatal(err)
	}
	if err == nil {
		conn.Close()
	}
	eventually(t, "it is closed", func() bool { return home.stateNow() == Closed })
	b.gone(home)
	if status := home.Status(); *status.LastExit != 0 {
		t.Errorf("it was not left to drain: %+v", status)
	}
}

// What a home leaves behind may hold its status pipe open for good. The home
// is closed all the same, its teller with it, and is said not to have ended
// cleanly.
func TestAHomeThatLeavesItsStatusPipeToAnotherIsClosed(t *testing.T) {
	t.Parallel()
	b := node(t, 1)
	home := b.node.homes[0]
	b.plant(home.folder(), "fault", "heir")
	b.ask(home.Host, "/")
	open := home.Status()
	heir := b.heir(home)
	within, done := context.WithTimeout(t.Context(), 10*time.Second)
	defer done()
	if err := home.Close(within); err == nil || within.Err() != nil {
		t.Errorf("it closed with %v", err)
	}
	b.gone(home, open.Cyfrd, open.Teller)
	if syscall.Kill(heir, 0) != nil {
		t.Error("its heir was gone, and held nothing")
	}
	// What it said last was in the pipe, and was read.
	if status := home.Status(); status.Generation != 1 || *status.LastExit != 0 {
		t.Errorf("it did not say how it ended: %+v", status)
	}
}

// heir is the pid of what the home left behind, once it has, which this test
// ends.
func (b bench) heir(home *Home) (pid int) {
	b.Helper()
	eventually(b.T, "it leaves an heir", func() bool {
		text, _ := os.ReadFile(filepath.Join(home.folder(), "heir"))
		pid, _ = strconv.Atoi(string(text))
		return pid > 0
	})
	b.Cleanup(func() { _ = syscall.Kill(pid, syscall.SIGKILL) })
	return pid
}

func TestCloseSaysWhatEndedTheWakeItWaitedFor(t *testing.T) {
	t.Parallel()
	b := node(t, 1)
	home := b.node.homes[0]
	b.plant(home.folder(), "fault", "orphan")
	opened := make(chan error, 1)
	go func() { opened <- home.Open(t.Context()) }()
	heir := b.heir(home)
	// Its pipe is held, so its end is a while in coming.
	if state := home.stateNow(); state != Waking {
		t.Fatalf("it is %s", state)
	}
	within, done := context.WithTimeout(t.Context(), 10*time.Second)
	defer done()
	closed := home.Close(within)
	for who, err := range map[string]error{"Open": <-opened, "Close": closed} {
		if err == nil || !strings.Contains(err.Error(), "holds its status pipe") {
			t.Errorf("%s came to %v", who, err)
		}
	}
	b.gone(home)
	if syscall.Kill(heir, 0) != nil {
		t.Error("its heir was gone, and held nothing")
	}
	if err := home.Close(t.Context()); err != nil {
		t.Errorf("closed already, it closed with %v", err)
	}
}

// The same for a home that was ready, and had ended by the time Close looked.
func TestCloseSaysWhatEndedAHomeThatWasReadyAMomentAgo(t *testing.T) {
	t.Parallel()
	b := node(t, 1)
	home := b.node.homes[0]
	past := &opening{ready: make(chan struct{}), drain: make(chan struct{}), closed: make(chan struct{})}
	home.state, home.opening = Waking, past
	closed := make(chan error)
	go func() { closed <- home.Close(t.Context()) }()
	time.Sleep(50 * time.Millisecond) // It waits for that opening by now.
	home.mu.Lock()
	past.why = errors.New("it fell")
	home.state, home.opening = Closed, nil
	home.mu.Unlock()
	close(past.ready)
	if err := <-closed; err == nil || err.Error() != "it fell" {
		t.Errorf("it closed with %v", err)
	}
}

// Whoever waited for a home to be ready may find it drained and closed by
// the time they look: it is opened again for them.
func TestAWakeThatADrainOvertookOpensTheHomeAgain(t *testing.T) {
	t.Parallel()
	b := node(t, 1)
	home := b.node.homes[0]
	past := &opening{ready: make(chan struct{}), drain: make(chan struct{}), closed: make(chan struct{})}
	home.state, home.opening = Waking, past
	dialed := make(chan error)
	go func() {
		conn, err := home.Dial(t.Context())
		if err == nil {
			conn.Close()
		}
		dialed <- err
	}()
	time.Sleep(50 * time.Millisecond) // It waits for that opening by now.
	home.mu.Lock()
	home.state, home.opening = Closed, nil
	home.mu.Unlock()
	close(past.closed)
	if err := <-dialed; err != nil {
		t.Error(err)
	}
	if status := home.Status(); status.State != Open {
		t.Errorf("it is %s", status.State)
	}
}

func TestAHomeThatIsClosedAgainAndAgainIsStillReached(t *testing.T) {
	t.Parallel()
	b := node(t, 1)
	home := b.node.homes[0]
	var all sync.WaitGroup
	closed := make(chan struct{})
	for range 8 {
		all.Go(func() {
			for {
				select {
				case <-closed:
					return
				default:
				}
				conn, err := home.Dial(t.Context())
				if err != nil {
					t.Error(err)
					return
				}
				conn.Close()
			}
		})
	}
	for range 30 {
		if err := home.Close(t.Context()); err != nil {
			t.Error(err)
		}
		time.Sleep(2 * time.Millisecond)
	}
	close(closed)
	all.Wait()
	if status := home.Status(); status.Generation < 10 {
		t.Errorf("it was opened %d times in all", status.Generation)
	}
}

// refused asks a home that cannot open.
func (b bench) refused(home *Home) {
	b.Helper()
	answer, _ := b.request("GET", home.Host, "/", "", nil)
	if answer.StatusCode != http.StatusServiceUnavailable || answer.Header.Get("Retry-After") == "" {
		b.Errorf("%s answered %d", home.Host, answer.StatusCode)
	}
	eventually(b.T, "it is closed", func() bool { return home.stateNow() == Closed })
	b.gone(home)
}

func TestAHomeThatDoesNotOpenIsRefusedAndLeftClosed(t *testing.T) {
	t.Parallel()
	b := node(t, 2, func(p *Programs) { p.WakeWithin = 500 * time.Millisecond })
	silent, crash := b.node.homes[0], b.node.homes[1]
	b.plant(silent.folder(), "fault", "silent")
	b.refused(silent)
	b.plant(crash.folder(), "fault", "crash")
	b.refused(crash)
	if status := crash.Status(); *status.LastExit != 70 {
		t.Errorf("it exited %d", *status.LastExit)
	}
	// Once it can, it opens for the next request.
	if err := os.Remove(filepath.Join(crash.folder(), "fault")); err != nil {
		t.Fatal(err)
	}
	b.ask(crash.Host, "/")
}

func TestAHomeThatDoesNotDrainIsKilledAndSaidToBe(t *testing.T) {
	t.Parallel()
	b := node(t, 1, func(p *Programs) { p.DrainWithin = 300 * time.Millisecond })
	home := b.node.homes[0]
	b.plant(home.folder(), "fault", "deaf")
	b.ask(home.Host, "/")
	open := home.Status()
	if err := home.Close(t.Context()); err == nil {
		t.Error("it is said to have drained")
	}
	b.gone(home, open.Cyfrd, open.Teller)
}

func TestAHomeThatDiesIsClosedAndOpensAgain(t *testing.T) {
	t.Parallel()
	b := node(t, 1)
	home := b.node.homes[0]
	b.ask(home.Host, "/")
	open := home.Status()
	// Zero would name this test's own process group.
	if open.Cyfrd == 0 {
		t.Fatalf("it is not open: %+v", open)
	}
	if err := syscall.Kill(open.Cyfrd, syscall.SIGKILL); err != nil {
		t.Fatal(err)
	}
	eventually(t, "it is closed", func() bool { return home.stateNow() == Closed })
	b.gone(home, open.Cyfrd, open.Teller)
	// The socket it left is in nobody's way.
	if s := b.ask(home.Host, "/"); s.Generation != 2 {
		t.Errorf("it did not open again: %+v", s)
	}
}

func TestATellerThatWasIdleIsStartedAgain(t *testing.T) {
	t.Parallel()
	b := node(t, 1)
	home := b.node.homes[0]
	b.plant(home.tellerFolder(), "idle", "")
	b.ask(home.Host, "/")
	eventually(t, "a teller runs", func() bool { return home.Status().Teller != 0 })
	if _, err := os.Stat(filepath.Join(home.tellerFolder(), "idle")); err == nil {
		t.Error("no teller ended idle")
	}
	b.close(home)
	b.gone(home)
}

func TestAnUpgradedConnectionPassesBothWaysAndEndsWithItsHome(t *testing.T) {
	t.Parallel()
	b := node(t, 1)
	home := b.node.homes[0]
	conn, err := net.Dial("tcp", strings.TrimPrefix(b.url, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	fmt.Fprintf(conn, "GET /sync HTTP/1.1\r\nHost: %s\r\nConnection: Upgrade\r\nUpgrade: echo\r\n\r\n", home.Host)
	from := bufio.NewReader(conn)
	answer, err := http.ReadResponse(from, nil)
	if err != nil || answer.StatusCode != http.StatusSwitchingProtocols {
		t.Fatalf("%v, %v", answer, err)
	}
	for _, word := range []string{"one\n", "two\n"} {
		fmt.Fprint(conn, word)
		if heard, err := from.ReadString('\n'); heard != word {
			t.Fatalf("%q came back for %q: %v", heard, word, err)
		}
	}
	b.close(home)
	if _, err := from.ReadString('\n'); err == nil {
		t.Error("it outlived its home")
	}
}

func TestTheOperatorsDoorIsTheAdminSocketAlone(t *testing.T) {
	t.Parallel()
	b := node(t, 3)
	path := filepath.Join(filepath.Dir(filepath.Dir(b.node.homes[0].Place)), "admin.sock")
	listener, err := listenAdmin(path)
	if err != nil {
		t.Fatal(err)
	}
	server := &http.Server{Handler: b.node.Admin()}
	go func() { _ = server.Serve(listener) }()
	t.Cleanup(func() { server.Close() })
	if at, err := os.Stat(path); err != nil || at.Mode().Perm() != 0o600 {
		t.Errorf("the socket is %v, %v", at.Mode(), err)
	}
	operator := &http.Client{Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return new(net.Dialer).DialContext(ctx, "unix", path)
	}}}
	do := func(method, uri string, want int) (status NodeStatus) {
		t.Helper()
		request, _ := http.NewRequest(method, "http://hostd"+uri, nil)
		answer, err := operator.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		defer answer.Body.Close()
		if answer.StatusCode != want {
			t.Fatalf("%s %s answered %d", method, uri, answer.StatusCode)
		}
		if want == http.StatusOK {
			if err := json.NewDecoder(answer.Body).Decode(&status); err != nil {
				t.Fatal(err)
			}
		}
		return status
	}
	states := func(status NodeStatus) (all string) {
		for _, home := range status.Homes {
			all += string(home.State) + " "
			if (home.State == Open) != (home.Cyfrd != 0 && home.Teller != 0) {
				t.Errorf("%s has the processes %d and %d", home.State, home.Cyfrd, home.Teller)
			}
		}
		return all
	}
	for _, step := range []struct{ method, uri, states string }{
		{"GET", "/_admin/status", "closed closed closed "},
		{"POST", "/_admin/open/" + b.node.homes[1].ID, "closed open closed "},
		{"POST", "/_admin/open-all", "open open open "},
		{"POST", "/_admin/close/" + b.node.homes[0].ID, "closed open open "},
		{"POST", "/_admin/close-all", "closed closed closed "},
	} {
		if got := states(do(step.method, step.uri, http.StatusOK)); got != step.states {
			t.Errorf("after %s they are %s, not %s", step.uri, got, step.states)
		}
	}
	do("POST", "/_admin/close/none", http.StatusNotFound)
	do("GET", "/_admin/close-all", http.StatusMethodNotAllowed)
	// To whoever asks from outside it is a path like any other.
	if s := b.ask(b.node.homes[0].Host, "/_admin/status"); s.URI != "/_admin/status" {
		t.Errorf("it was answered by %+v", s)
	}
}

func TestAStoppedNodeOpensNothing(t *testing.T) {
	t.Parallel()
	b := node(t, 2)
	b.ask(b.node.homes[0].Host, "/")
	if err := b.node.Stop(); err != nil {
		t.Error(err)
	}
	for _, home := range b.node.homes {
		b.refused(home)
	}
}

func TestTheDescriptionIsTheHandOffsWordForWord(t *testing.T) {
	t.Parallel()
	home := &Home{ID: "abcdefghijklmnop", Host: "home-01.cyfr.test", Place: "/r/homes/abcdefghijklmnop",
		programs: &Programs{Directory: "https://accounts.cyfr.test", Prism: "/prism"}}
	pipe, err := home.description().pipe()
	if err != nil {
		t.Fatal(err)
	}
	text, err := io.ReadAll(pipe)
	if err != nil {
		t.Fatal(err)
	}
	want := `{"version":1,"home_id":"abcdefghijklmnop","folder":"/r/homes/abcdefghijklmnop/home",` +
		`"teller":"/r/homes/abcdefghijklmnop/run/teller.sock","directory":"https://accounts.cyfr.test","prism":"/prism",` +
		`"status_fd":5,"listeners":{"home":{"socket":"/r/homes/abcdefghijklmnop/run/http.sock","hosts":["home-01.cyfr.test"]}}}`
	if string(text) != want {
		t.Errorf("it is\n%s\nand not\n%s", text, want)
	}
	home.programs.Prism = ""
	if text, _ := json.Marshal(home.description()); strings.Contains(string(text), "prism") {
		t.Errorf("a home of no Prism is told of one: %s", text)
	}
}
