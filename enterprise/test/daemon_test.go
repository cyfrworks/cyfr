// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package test is of the daemon as a whole: real processes, folders, sockets
// and hostd.db, and homes that are fake ones and hold it to the contract.
package test

import (
	"bufio"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/control/controltest"
	"github.com/cyfrworks/cyfr/enterprise/internal/fakehome"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

func TestMain(m *testing.M) {
	fakehome.Main()
	os.Exit(m.Run())
}

type node struct {
	*testing.T
	*hosttest.Node
}

func start(t *testing.T, count int, change func(*homes.Config, *homes.Host)) node {
	t.Helper()
	return node{t, hosttest.Start(t, count, change)}
}

// briefly has a home be quiet, wake and drain in a time a test can wait for.
func briefly(quiet time.Duration) func(*homes.Config, *homes.Host) {
	return func(c *homes.Config, _ *homes.Host) { c.Quiet = quiet }
}

// ask is what the home at host answers.
func (n node) ask(host, uri string) (answer fakehome.Answer) {
	n.T.Helper()
	got, text, err := n.Ask(http.MethodGet, host, uri, nil)
	if err != nil {
		n.T.Error(err)
		return answer
	}
	if got.StatusCode != http.StatusOK {
		n.T.Errorf("%s answered %d: %s", host, got.StatusCode, text)
	} else if len(text) > 0 {
		if err := json.Unmarshal(text, &answer); err != nil {
			n.T.Errorf("%s: %v in %s", host, err, text)
		}
	}
	return answer
}

// refused asks a home that is not to be reached, and answers when it may be.
// Any goroutine of a test may.
func (n node) refused(home hosttest.Home) int {
	n.T.Helper()
	got, text, err := n.Ask(http.MethodGet, home.Host, "/", nil)
	if err != nil {
		n.T.Error(err)
		return 0
	}
	after, err := strconv.Atoi(got.Header.Get("Retry-After"))
	if got.StatusCode != http.StatusServiceUnavailable || err != nil {
		n.T.Errorf("%s answered %d, %v: %s", home.Host, got.StatusCode, err, text)
	}
	return after
}

func (n node) plant(home hosttest.Home, fault string) {
	n.T.Helper()
	n.plantIn(home, "home", fault, n.Rows()[home.ID].UIDCyfrd)
}

// plantIn has the program whose folder that is misbehave. The fault is its
// user's to take away, where it is to do so once.
func (n node) plantIn(home hosttest.Home, folder, fault string, uid int) {
	n.T.Helper()
	path := filepath.Join(home.Folder, folder, "fault")
	if err := os.WriteFile(path, []byte(fault), 0o644); err != nil {
		n.T.Fatal(err)
	}
	if os.Geteuid() == 0 {
		if err := os.Chown(path, uid, uid); err != nil {
			n.T.Fatal(err)
		}
	}
}

func (n node) unplant(home hosttest.Home) {
	n.T.Helper()
	if err := os.Remove(filepath.Join(home.Folder, "home", "fault")); err != nil {
		n.T.Fatal(err)
	}
}

// heir is what the home left behind, which this test ends.
func (n node) heir(home hosttest.Home) (pid int) {
	n.T.Helper()
	n.Eventually("it leaves an heir", func() bool {
		text, _ := os.ReadFile(filepath.Join(home.Folder, "home", "heir"))
		pid, _ = strconv.Atoi(string(text))
		return pid > 0
	})
	n.T.Cleanup(func() { _ = syscall.Kill(pid, syscall.SIGKILL) })
	return pid
}

func (n node) close(home hosttest.Home) error {
	n.T.Helper()
	began := time.Now()
	err := n.Close(n.T.Context(), home.ID)
	if took := time.Since(began); took > 10*time.Second {
		n.T.Errorf("%s took %s to close", home.Host, took)
	}
	return err
}

// Every request names another home wherever it is not asked to.
func TestTwentyHomesAreReachedByTheirNamesAlone(t *testing.T) {
	t.Parallel()
	n := start(t, 20, nil)
	var all sync.WaitGroup
	for range 3 {
		for i, home := range n.Homes {
			all.Go(func() {
				other := n.Homes[(i+1)%len(n.Homes)]
				uri := "/" + other.ID + "?host=" + other.Host + ";%zz"
				got, text, err := n.Ask(http.MethodPost, strings.ToUpper(home.Host)+":443", uri, strings.NewReader(other.Host))
				var answer fakehome.Answer
				if err = errors.Join(err, json.Unmarshal(text, &answer)); err != nil {
					t.Errorf("%s: %v in %s", home.Host, err, text)
					return
				}
				if got.StatusCode != http.StatusOK || answer.Home != home.ID || answer.URI != uri || answer.Body != other.Host || answer.Method != http.MethodPost {
					t.Errorf("%s was answered by, or its request changed on the way to, %+v", home.Host, answer)
				}
			})
		}
	}
	all.Wait()
	for _, row := range n.Rows() {
		if row.State != store.Open || row.Activation == "" {
			t.Errorf("%s is written down as %+v", row.Host, row)
		}
	}
	if got, _, err := n.Ask(http.MethodGet, "home-21.example", "/", nil); err != nil || got.StatusCode != http.StatusMisdirectedRequest {
		t.Errorf("a home there is none of: %v, %v", got, err)
	}
}

// What it is handed the fake home itself holds to the contract, and does not
// open where it is another thing: here is the rest of what it may do.
func TestAHomeHasNoMoreThanItIsGiven(t *testing.T) {
	t.Parallel()
	n := start(t, 2, nil)
	home := n.Homes[0]
	answer, row := n.ask(home.Host, "/"), n.Rows()[home.ID]
	if answer.Status["NoNewPrivs"] != "1" {
		t.Error("it may gain a privilege")
	}
	// With no session of whoever started the daemon it has no terminal of
	// theirs, and by its group it is found with all it starts.
	if answer.Session != answer.PID || answer.Group != answer.PID {
		t.Errorf("process %d is of session %d and group %d", answer.PID, answer.Session, answer.Group)
	}
	if answer.Header.Get("X-Forwarded-Proto") != "https" || answer.Header.Get("X-Forwarded-For") != "127.0.0.1" {
		t.Errorf("it is told %v", answer.Header)
	}
	if row.Activation != answer.Activation || answer.Generation != 1 {
		t.Errorf("it is written down as %+v, and is %+v", row, answer)
	}
	if os.Geteuid() != 0 {
		return
	}
	if answer.UID != row.UIDCyfrd || answer.GID != row.UIDCyfrd || len(answer.Groups) > 1 || len(answer.Groups) == 1 && answer.Groups[0] != row.UIDCyfrd {
		t.Errorf("it is user %d, group %d and %v, and is to be %d", answer.UID, answer.GID, answer.Groups, row.UIDCyfrd)
	}
	for _, set := range []string{"CapInh", "CapPrm", "CapEff", "CapAmb"} {
		if strings.Trim(answer.Status[set], "0") != "" {
			t.Errorf("it has %s %s", set, answer.Status[set])
		}
	}
	// None of its users reads what is another's.
	other := n.Rows()[n.Homes[1].ID]
	for _, one := range []struct {
		why  string
		uid  int
		gid  int
		path string
		may  bool
	}{
		{"its own folder", row.UIDCyfrd, row.UIDCyfrd, home.Folder + "/home", true},
		{"its teller's", row.UIDCyfrd, row.UIDCyfrd, home.Folder + "/teller", false},
		{"its teller of it", row.UIDTeller, row.UIDCyfrd, home.Folder + "/home", false},
		{"its teller its own", row.UIDTeller, row.UIDCyfrd, home.Folder + "/teller", true},
		{"its teller where their sockets are", row.UIDTeller, row.UIDCyfrd, home.Folder + "/run", true},
		{"another home of its sockets", other.UIDCyfrd, other.UIDCyfrd, home.Folder + "/run", false},
		{"another home of its folder", other.UIDCyfrd, other.UIDCyfrd, home.Folder + "/home", false},
		{"it of the homes there are", row.UIDCyfrd, row.UIDCyfrd, n.Root + "/homes", false},
		{"it of the node's own", row.UIDCyfrd, row.UIDCyfrd, n.Root + "/hostd.db", false},
	} {
		if may := reads(t, one.uid, one.gid, one.path); may != one.may {
			t.Errorf("%s: %v", one.why, may)
		}
	}
	// Nor does its teller come by the socket its requests do.
	if err := connects(t, row.UIDTeller, row.UIDCyfrd, home.Folder+"/run/http.sock"); !errors.Is(err, unix.EACCES) {
		t.Errorf("its teller connects to it: %v", err)
	}
}

// as does something as another user, on a thread that ends with it.
func as(t *testing.T, uid, gid int, do func() error) error {
	t.Helper()
	done := make(chan error)
	go func() {
		runtime.LockOSThread()
		// The thread's own, which is not what the process's is set by.
		for _, set := range []func() error{
			func() error { return errnoOf(unix.RawSyscall(unix.SYS_SETGROUPS, 0, 0, 0)) },
			func() error {
				return errnoOf(unix.RawSyscall(unix.SYS_SETRESGID, uintptr(gid), uintptr(gid), uintptr(gid)))
			},
			func() error {
				return errnoOf(unix.RawSyscall(unix.SYS_SETRESUID, uintptr(uid), uintptr(uid), uintptr(uid)))
			},
			do,
		} {
			if err := set(); err != nil {
				done <- err
				return
			}
		}
		done <- nil
	}()
	return <-done
}

func errnoOf(_, _ uintptr, errno syscall.Errno) error {
	if errno != 0 {
		return errno
	}
	return nil
}

func reads(t *testing.T, uid, gid int, path string) bool {
	t.Helper()
	return as(t, uid, gid, func() error {
		fd, err := unix.Open(path, unix.O_RDONLY|unix.O_CLOEXEC, 0)
		if err == nil {
			unix.Close(fd)
		}
		return err
	}) == nil
}

func connects(t *testing.T, uid, gid int, path string) error {
	t.Helper()
	return as(t, uid, gid, func() error {
		fd, err := unix.Socket(unix.AF_UNIX, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
		if err != nil {
			return err
		}
		defer unix.Close(fd)
		return unix.Connect(fd, &unix.SockaddrUnix{Name: path})
	})
}

func TestAHomeThatIsQuietIsDrainedAndOpensAgainWhenAskedFor(t *testing.T) {
	t.Parallel()
	n := start(t, 1, briefly(200*time.Millisecond))
	home := n.Homes[0]
	first := n.ask(home.Host, "/")
	// It works, with nobody there.
	n.ask(home.Host, "/work")
	time.Sleep(time.Second)
	if row := n.Rows()[home.ID]; row.State != store.Open {
		t.Errorf("a home at work is %s", row.State)
	}
	due := time.Now().Add(time.Hour).UnixMilli()
	n.ask(home.Host, fmt.Sprintf("/rest?next_wake=%d", due))
	n.Closed(home)
	if !hosttest.Gone(first.PID) {
		t.Error("it is closed, and its process is there")
	}
	want := store.Home{
		ID: home.ID, Host: home.Host, State: store.Closed, Folder: home.Folder,
		NextWake: sql.Null[int64]{V: due, Valid: true}, Activation: first.Activation, Generation: 1,
	}
	row := n.Rows()[home.ID]
	if want.UIDCyfrd, want.UIDTeller = row.UIDCyfrd, row.UIDCyfrd+1; row != want {
		t.Errorf("it is written down as %+v", row)
	}
	if again := n.ask(home.Host, "/"); again.Generation != 2 || again.Activation == first.Activation || again.PID == first.PID {
		t.Errorf("it opened again as %+v", again)
	}
	n.Closed(home)
	if row := n.Rows()[home.ID]; row.Generation != 2 || row.NextWake.Valid {
		t.Errorf("it is written down as %+v", row)
	}
	if log := n.Log.String(); strings.Contains(log, "WARN") || strings.Contains(log, "ERROR") || strings.Contains(log, "next_wake") {
		t.Errorf("it wrote down\n%s", log)
	}
}

func TestWhatWasAskedBeforeADrainIsAnswered(t *testing.T) {
	t.Parallel()
	n := start(t, 1, nil)
	home := n.Homes[0]
	first := n.ask(home.Host, "/")
	held := make(chan fakehome.Answer)
	go func() { held <- n.ask(home.Host, "/hold?ms=500") }()
	time.Sleep(200 * time.Millisecond)
	closed := make(chan error)
	go func() { closed <- n.close(home) }()
	n.Eventually("it drains", func() bool { return n.Rows()[home.ID].State == store.Draining })
	// Asked for meanwhile, it opens again.
	if next := n.ask(home.Host, "/"); next.Generation != 2 {
		t.Errorf("what was asked in the drain was answered by %+v", next)
	}
	if answer := <-held; answer.Activation != first.Activation {
		t.Errorf("what was asked before it was answered by %+v", answer)
	}
	if err := <-closed; err != nil {
		t.Error(err)
	}
}

// socket is a WebSocket to a home, upgraded.
func (n node) socket(host string) (*net.TCPConn, *bufio.Reader, error) {
	return n.socketOf("192.0.2.1", host)
}

// refusal is what a request is answered that is not to be had.
type refusal struct {
	status int
	after  string
}

func (r refusal) Error() string {
	return fmt.Sprintf("it answered %d, to come back after %q", r.status, r.after)
}

// full is what whoever is one too many is answered.
var full = refusal{http.StatusServiceUnavailable, "1"}

// socketOf is socket, of whom the proxy says is that client.
func (n node) socketOf(client, host string) (*net.TCPConn, *bufio.Reader, error) {
	conn, err := net.Dial("tcp", n.Address)
	if err != nil {
		return nil, nil, err
	}
	_ = conn.SetDeadline(time.Now().Add(30 * time.Second))
	_, err = fmt.Fprintf(conn, "GET /sync HTTP/1.1\r\nHost: %s\r\nX-Forwarded-For: %s\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n", host, client)
	if err != nil {
		return nil, nil, errors.Join(err, conn.Close())
	}
	from := bufio.NewReader(conn)
	answer, err := http.ReadResponse(from, nil)
	if err == nil && answer.StatusCode != http.StatusSwitchingProtocols {
		err = refusal{answer.StatusCode, answer.Header.Get("Retry-After")}
	}
	if err != nil {
		return nil, nil, errors.Join(err, conn.Close())
	}
	return conn.(*net.TCPConn), from, nil
}

func TestAWebSocketKeepsAHomeOpenAndEndsWithIt(t *testing.T) {
	t.Parallel()
	n := start(t, 1, briefly(200*time.Millisecond))
	home := n.Homes[0]
	conn, from, err := n.socket(home.Host)
	if err != nil {
		t.Fatal(err)
	}
	time.Sleep(time.Second)
	if _, err := io.WriteString(conn, "hello"); err != nil {
		t.Fatal(err)
	}
	if err := conn.CloseWrite(); err != nil {
		t.Fatal(err)
	}
	// It was open all the while, and is heard to its end.
	if said, err := io.ReadAll(from); err != nil || string(said) != "hello5 bytes" {
		t.Errorf("it said %q, %v", said, err)
	}
	conn.Close()
	n.Closed(home)
	if row := n.Rows()[home.ID]; row.Generation != 1 {
		t.Errorf("it is written down as %+v", row)
	}

	// A home that is closed all the same ends what it is connected to.
	conn, from, err = n.socket(home.Host)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if err := n.close(home); err != nil {
		t.Error(err)
	}
	if _, err := io.ReadAll(from); err != nil && !errors.Is(err, syscall.ECONNRESET) {
		t.Errorf("the client was told %v", err)
	}
	// It stays connected on its side, which is nobody's visit when the home
	// opens again.
	next := n.ask(home.Host, "/")
	if next.Generation != 3 {
		t.Errorf("it opened again as %+v", next)
	}
	n.Closed(home)
	if row := n.Rows()[home.ID]; row.Generation != 3 {
		t.Errorf("it is written down as %+v", row)
	}
	// And it is over for the client before long.
	n.Eventually("the client is let go", func() bool {
		_, err := io.WriteString(conn, "anybody?")
		return err != nil
	})
}

// Whatever this process was started with is no home's: a runner of GitHub's
// leaves a pipe of its own open at 142 for all it starts.
func TestAHomeIsHandedNothingThatWasLeftOpen(t *testing.T) {
	n := start(t, 1, nil)
	var pipe [2]int
	if err := unix.Pipe2(pipe[:], unix.O_CLOEXEC); err != nil {
		t.Fatal(err)
	}
	const left = 142
	if err := unix.Dup3(pipe[1], left, 0); err != nil {
		t.Fatal(err)
	}
	for _, fd := range pipe {
		unix.Close(fd)
	}
	defer unix.Close(left)
	if flags, err := unix.FcntlInt(left, unix.F_GETFD, 0); err != nil || flags&unix.FD_CLOEXEC != 0 {
		t.Fatalf("it is not left open: %d, %v", flags, err)
	}
	n.ask(n.Homes[0].Host, "/")
}

// A description may have four times what a pipe holds. It is written while
// the home reads, and a home that does not is ended as any that does not
// open.
func TestTheLongestDescriptionIsTold(t *testing.T) {
	t.Parallel()
	row := store.Home{ID: "abcdefghijklmnop", Host: "home-01.example"}
	n := start(t, 1, func(c *homes.Config, h *homes.Host) {
		c.WakeWithin = 5 * time.Second
		folder := filepath.Join(c.Root, "homes", row.ID)
		told := control.Hosted(row.ID, row.Host, folder+"/home", folder+"/run/teller.sock", folder+"/run/witness.sock", h.Directory)
		told.Prism = "/"
		text, err := told.Encode()
		if err != nil {
			t.Fatal(err)
		}
		h.Prism = "/" + strings.Repeat("a", control.MaxDescription-len(text))
	})
	home := n.Homes[0]
	n.ask(home.Host, "/")
	if err := n.close(home); err != nil {
		t.Error(err)
	}
	n.plant(home, "unread")
	n.refused(home)
	n.Closed(home)
	if log := n.Log.String(); !strings.Contains(log, "it was not open within 5s, and ended by signal: killed") {
		t.Errorf("it wrote down\n%s", log)
	}
}

// Nor is what a home leaves behind waited for, which has the description's
// pipe and does not read it.
func TestNobodyWaitsToTellAHomeThatIsGone(t *testing.T) {
	n := start(t, 1, func(c *homes.Config, h *homes.Host) {
		c.WakeWithin, h.Prism = time.Second, "/"+strings.Repeat("a", control.MaxDescription/2)
	})
	home := n.Homes[0]
	n.plant(home, "hoard")
	before := runtime.NumGoroutine()
	n.refused(home)
	if hosttest.Gone(n.heir(home)) != n.Grouped {
		t.Error("its heir is not as it is to be where it has, or has not, a group to be found by")
	}
	n.Eventually("no goroutine is left", func() bool { return runtime.NumGoroutine() <= before })
}

// Whoever waits at the socket of a home that serves nobody is let go as the
// home ends, and does not wait for the next.
func TestWhoWaitsAtAHomeThatEndsIsLetGo(t *testing.T) {
	t.Parallel()
	n := start(t, 1, func(c *homes.Config, _ *homes.Host) { c.WakeWithin = 2 * time.Second })
	home := n.Homes[0]
	n.plant(home, "silent")
	// Who woke it is answered after it has ended, by a node that is there
	// until then.
	var asks sync.WaitGroup
	asks.Go(func() { n.refused(home) })
	defer asks.Wait()
	var early net.Conn
	n.Eventually("its socket is there", func() (is bool) {
		var err error
		early, err = net.Dial("unix", filepath.Join(home.Folder, "run", "http.sock"))
		return err == nil
	})
	defer early.Close()
	n.Closed(home)
	_ = early.SetReadDeadline(time.Now().Add(time.Second))
	if _, err := early.Read(make([]byte, 1)); err == nil || errors.Is(err, os.ErrDeadlineExceeded) {
		t.Errorf("it waits still: %v", err)
	}
}

// Every end the contract has, before the home is ready: what is done then is
// the contract's too.
func TestAHomeThatEndsIsDoneWithAsTheContractHasIt(t *testing.T) {
	t.Parallel()
	contract, err := controltest.Read()
	if err != nil {
		t.Fatal(err)
	}
	n := start(t, len(contract.Ends), nil)
	var all sync.WaitGroup
	for i, end := range contract.Ends {
		home := n.Homes[i]
		n.plant(home, "end "+end.Why)
		all.Go(func() {
			after := n.refused(home)
			// None of them was open, and so none has said what it held.
			if row := n.Rows()[home.ID]; row.Generation != 0 || row.NextWake.Valid || row.Reported != ((control.Exit{Code: end.Code}).Then() == control.Report) {
				t.Errorf("%s: it is written down as %+v", end.Why, row)
			}
			then := (control.Exit{Code: end.Code}).Then()
			want := map[control.Then]int{control.Wait: 1, control.BackOff: 1, control.Retry: 1, control.Report: 60}[then]
			if after != want {
				t.Errorf("%s: told to come back after %d s, and not %d", end.Why, after, want)
			}
			// Whoever asks once more is refused too, whatever it does by then. That it
			// was not started sooner for them is seen by when it ended and opened.
			n.refused(home)
			n.unplant(home)
			switch then {
			// Nobody told it to end, so 0 is no better than a fault.
			case control.Wait, control.BackOff:
				n.Eventually(end.Why+": it opens for who asks", func() bool {
					got, _, err := n.Ask(http.MethodGet, home.Host, "/", nil)
					return err == nil && got.StatusCode == http.StatusOK
				})
				n.paced(home)
			case control.Retry:
				// By itself: nobody asks for it any more.
				n.Eventually(end.Why+": it is open", func() bool { return n.Rows()[home.ID].State == store.Open })
				n.paced(home)
			case control.Report:
				time.Sleep(1500 * time.Millisecond)
				if again := n.refused(home); again != 60 {
					t.Errorf("%s: told to come back after %d s", end.Why, again)
				}
				if log := n.Log.String(); !strings.Contains(log, fmt.Sprintf(`"home":%q,"why":"it ended with %d, and said \"fakehome: %s: as it was told\""`, home.ID, end.Code, end.Why)) {
					t.Errorf("%s: the operator is not told", end.Why)
				}
				if err := n.Open(t.Context(), home.ID); err != nil {
					t.Error(err)
				}
			}
		})
	}
	all.Wait()
	for i, end := range contract.Ends {
		if got := n.ask(n.Homes[i].Host, "/"); got.Generation != 1 {
			t.Errorf("%s: it was open before: %+v", end.Why, got)
		}
	}
	// How far each came is written down as it opened, whether or not it said more as it
	// ended: its witness was told before anybody was let in.
	drained, stalled := n.Homes[0], n.Homes[1]
	if err := n.close(drained); err != nil {
		t.Error(err)
	}
	if _, _, err := n.Ask(http.MethodGet, stalled.Host, "/end?why=stalled", nil); err != nil {
		t.Error(err)
	}
	n.Closed(stalled)
	for home, why := range map[hosttest.Home]string{drained: "drained", stalled: "stalled"} {
		if is := n.Rows()[home.ID].Mark; is != (store.Mark{Generation: 1}) {
			t.Errorf("a home that ended for being %s came as far as %+v", why, is)
		}
	}
}

// paced fails unless the home, each time that it had ended without opening, was let
// be for as long as it is to be: a second after the first, and twice as long after
// each other. It ended and opened by the node's own word, however late that is read:
// that it opened is written down a moment after anybody may be let in.
func (n node) paced(home hosttest.Home) {
	n.T.Helper()
	var ended []time.Time
	var opened time.Time
	n.Eventually(home.Host+" is written down as opened", func() bool {
		ended = nil
		for line := range strings.Lines(n.Log.String()) {
			var said struct {
				Time      time.Time
				Msg, Home string
			}
			if json.Unmarshal([]byte(line), &said) != nil || said.Home != home.ID {
				continue
			}
			switch said.Msg {
			case "closed":
				ended = append(ended, said.Time)
			case "opened":
				opened = said.Time
				return true
			}
		}
		return false
	})
	if len(ended) == 0 {
		n.T.Errorf("%s opened, and had not ended before", home.Host)
	}
	wait := time.Second
	for i, end := range ended {
		next := append(ended, opened)[i+1]
		if after := next.Sub(end); after < wait {
			n.T.Errorf("%s was started again before %s, after %s", home.Host, wait, after)
		}
		wait *= 2
	}
}

// What a home is when its files were put back, and the witness's row is not: refused,
// and its operator's to see to, by each of the two numbers and with the teller's
// folder put back beside it. One whose restore is declared comes past both.
func TestAHomeWhoseFilesWerePutBackIsHeldToItsWitness(t *testing.T) {
	t.Parallel()
	n := start(t, 1, nil)
	home := n.Homes[0]
	folders := []string{"home", "teller"}
	put := func(to, from string) {
		t.Helper()
		for _, folder := range folders {
			if err := os.RemoveAll(filepath.Join(to, folder)); err != nil {
				t.Fatal(err)
			}
			if said, err := exec.Command("cp", "-a", filepath.Join(from, folder), filepath.Join(to, folder)).CombinedOutput(); err != nil {
				t.Fatalf("%v: %s", err, said)
			}
		}
	}
	copied := func() string {
		t.Helper()
		if err := n.close(home); err != nil {
			t.Fatal(err)
		}
		at := t.TempDir()
		put(at, home.Folder)
		return at
	}
	refused := func(what, says string) {
		t.Helper()
		before := n.Rows()[home.ID].Mark
		if err := n.Open(t.Context(), home.ID); err == nil || !strings.Contains(err.Error(), "ended with 78") || !strings.Contains(err.Error(), says) {
			t.Errorf("%s: it opens: %v", what, err)
		}
		row := n.Rows()[home.ID]
		if left, _ := os.ReadFile(filepath.Join(home.Folder, "home", "authority")); row.Mark != before || !row.Reported || string(left) == strconv.FormatInt(before.AuthorityRev, 10) {
			t.Errorf("%s: it is %+v, and was %+v, with %s in its file", what, row, before, left)
		}
	}
	n.ask(home.Host, "/")
	n.ask(home.Host, "/reduce")
	first := copied()
	n.ask(home.Host, "/")
	n.ask(home.Host, "/reduce")
	last := copied()
	put(home.Folder, first)
	refused("before the last opening", "of opening 1 with 1 taken away")
	// Of the same opening, before the last that was taken away.
	put(home.Folder, last)
	if err := os.WriteFile(filepath.Join(home.Folder, "home", "authority"), []byte("1"), 0o600); err != nil {
		t.Fatal(err)
	}
	refused("within the last opening", "of opening 2 with 1 taken away")
	// It was put back by its operator, who says so.
	put(home.Folder, first)
	if _, err := n.Bar(t.Context(), home.ID); err != nil {
		t.Fatal(err)
	}
	if declared, _, err := n.Unbar(t.Context(), home.ID); err != nil || len(declared) != 1 {
		t.Fatalf("%v, %v", declared, err)
	}
	if err := n.Open(t.Context(), home.ID); err != nil {
		t.Fatal(err)
	}
	if is, row := n.ask(home.Host, "/"), n.Rows()[home.ID]; is.Generation != 3 || is.Authority != 3 || row.Mark != (store.Mark{Generation: 3, AuthorityRev: 3}) {
		t.Errorf("it is %+v, by %+v", is, row)
	}
	// And what it was before that is as old as it ever was.
	if err := n.close(home); err != nil {
		t.Fatal(err)
	}
	put(home.Folder, last)
	refused("before the restore", "of opening 2 with 2 taken away")
}

// A home whose witness cannot be there does not open, and has nothing left of it. It
// opens once that can be.
func TestAHomeWithoutItsWitnessDoesNotOpen(t *testing.T) {
	t.Parallel()
	n := start(t, 1, nil)
	home := n.Homes[0]
	n.ask(home.Host, "/")
	if err := n.close(home); err != nil {
		t.Fatal(err)
	}
	// Something is at its place that is not taken away for it.
	at := filepath.Join(home.Folder, "run", "witness.sock")
	if err := os.MkdirAll(filepath.Join(at, "theirs"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := n.Open(t.Context(), home.ID); err == nil || !strings.Contains(err.Error(), "its rollback witness") {
		t.Errorf("it opens: %v", err)
	}
	if _, err := os.Lstat(filepath.Join(home.Folder, "run", "http.sock")); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("its socket is there: %v", err)
	}
	if _, err := n.SetupLink(t.Context(), home.ID); err == nil || !strings.Contains(err.Error(), "its rollback witness") {
		t.Errorf("it is asked for a link: %v", err)
	}
	if err := os.RemoveAll(at); err != nil {
		t.Fatal(err)
	}
	if err := n.Open(t.Context(), home.ID); err != nil {
		t.Fatal(err)
	}
	about, err := os.Lstat(at)
	if err != nil {
		t.Fatal(err)
	}
	if is, row := about.Sys().(*syscall.Stat_t), n.Rows()[home.ID]; about.Mode() != os.ModeSocket|0o600 || os.Geteuid() == 0 && int(is.Uid) != row.UIDCyfrd {
		t.Errorf("it is %v, of user %d", about.Mode(), is.Uid)
	}
}

// A home that cannot open costs its node no process for each request.
func TestRequestsForAHomeThatCannotOpenDoNotStartItEachTime(t *testing.T) {
	t.Parallel()
	n := start(t, 1, nil)
	home := n.Homes[0]
	n.plant(home, "end held")
	client := http.Client{Transport: new(http.Transport)}
	defer client.CloseIdleConnections()
	asked := 0
	for until := time.Now().Add(2 * time.Second); time.Now().Before(until); asked++ {
		got, _, err := n.AskBy(&client, http.MethodGet, home.Host, "/", nil)
		if err != nil || got.StatusCode != http.StatusServiceUnavailable || got.Header.Get("Retry-After") == "" {
			t.Fatalf("it answered %v, %v", got, err)
		}
	}
	// As it is asked for, and after 1 s: not again before 3 s.
	if starts := strings.Count(n.Log.String(), `"then":"retry"`); starts != 2 || asked < 100 {
		t.Errorf("it was started %d times for %d requests", starts, asked)
	}
	n.unplant(home)
}

// gated is a machine whose homes' connections are held up, once.
type gated struct {
	homes.Machine
	held, goOn chan struct{}
	once       *sync.Once
}

type gatedProcess struct {
	homes.Process
	*gated
}

func (g *gated) Start(row store.Home, takeover string) (homes.Process, error) {
	p, err := g.Machine.Start(row, takeover)
	if err != nil {
		return nil, err
	}
	return gatedProcess{p, g}, nil
}

func (g gatedProcess) Dial(ctx context.Context) (net.Conn, error) {
	g.once.Do(func() {
		close(g.held)
		<-g.goOn
	})
	return g.Process.Dial(ctx)
}

// Its next opening is at the same socket, and listens before it is open.
func TestARequestThatIsHeldUpDoesNotReachTheHomeBeforeItIsOpen(t *testing.T) {
	t.Parallel()
	g := &gated{held: make(chan struct{}), goOn: make(chan struct{}), once: new(sync.Once)}
	n := start(t, 1, func(c *homes.Config, _ *homes.Host) {
		g.Machine, c.Machine, c.WakeWithin = c.Machine, g, 2*time.Second
	})
	home := n.Homes[0]
	status := make(chan int, 2)
	ask := func() {
		got, _, err := n.Ask(http.MethodGet, home.Host, "/", nil)
		if err != nil {
			t.Error(err)
			status <- 0
			return
		}
		status <- got.StatusCode
	}
	go ask()
	<-g.held
	if err := n.close(home); err != nil {
		t.Error(err)
	}
	// It serves, and says itself that it is not well.
	n.plant(home, "unwell")
	go ask()
	n.Eventually("it wakes", func() bool { return n.Rows()[home.ID].State == store.Waking })
	time.Sleep(500 * time.Millisecond)
	close(g.goOn)
	for range 2 {
		if got := <-status; got != http.StatusServiceUnavailable {
			t.Errorf("answered %d while it was not open", got)
		}
	}
	n.unplant(home)
}

// once is hostd.db as it is where the first end of a home cannot be written.
type once struct {
	homes.Rows
	mu     sync.Mutex
	failed map[string]bool
}

func (o *once) Closed(id string, to store.State, said store.Said) error {
	o.mu.Lock()
	defer o.mu.Unlock()
	if !o.failed[id] {
		o.failed[id] = true
		return errors.New("the disk is full")
	}
	return o.Rows.Closed(id, to, said)
}

// A home that only its operator opens is that for the next node too, whatever
// could be written when it ended and however soon this one stops.
func TestAHomeThatRefusedIsItsOperatorsForTheNextNodeToo(t *testing.T) {
	t.Parallel()
	n := start(t, 2, func(c *homes.Config, _ *homes.Host) { c.Rows = &once{Rows: c.Rows, failed: map[string]bool{}} })
	for i, why := range []string{"claim_lost", "rolled_back"} { // 76 and 78
		n.plant(n.Homes[i], "end "+why)
		n.refused(n.Homes[i])
	}
	n.Halt()

	next := n.Again(nil)
	for _, home := range n.Homes {
		n.unplant(home)
		var refused *homes.Refused
		if _, err := next.Enter(t.Context(), home.Host, netip.IPv6Loopback()); !errors.As(err, &refused) || refused.After != time.Minute {
			t.Errorf("%s: whoever asks is told %v", home.Host, err)
		}
		if err := next.Open(t.Context(), home.ID); err != nil {
			t.Error(err)
		}
	}
}

func TestAHomeThatFaultsTakesNoOtherWithIt(t *testing.T) {
	t.Parallel()
	n := start(t, 3, nil)
	well, killed, faulted := n.Homes[0], n.Homes[1], n.Homes[2]
	was := n.ask(well.Host, "/")
	pid := n.ask(killed.Host, "/").PID
	if pid <= 0 {
		t.Fatal("there is nothing to kill") // 0 would be this test, and all that started it.
	}
	if err := syscall.Kill(pid, syscall.SIGKILL); err != nil {
		t.Fatal(err)
	}
	if got, _, err := n.Ask(http.MethodGet, faulted.Host, "/end?why=stalled", nil); err != nil || got.StatusCode != http.StatusBadGateway {
		t.Errorf("whoever asked it last is told %v, %v", got, err)
	}
	for _, home := range []hosttest.Home{killed, faulted} {
		n.Closed(home)
		if after := n.refused(home); after != 1 {
			t.Errorf("%s: told to come back after %d s", home.Host, after)
		}
	}
	time.Sleep(time.Second)
	for _, home := range []hosttest.Home{killed, faulted} {
		if got := n.ask(home.Host, "/"); got.Generation != 2 {
			t.Errorf("%s opened again as %+v", home.Host, got)
		}
	}
	if is := n.ask(well.Host, "/"); is.PID != was.PID {
		t.Errorf("the one that was well is %+v", is)
	}
}

func TestAHomeThatMisbehavesIsEndedAndLeavesNothing(t *testing.T) {
	t.Parallel()
	for _, one := range []struct {
		fault string
		// opens is whether it is open at first, and why what is written down.
		opens bool
		why   string
	}{
		{"silent", false, "it was not open within 2s, and ended by signal: killed"},
		{"unwell", false, "it was not open within 2s, and ended by signal: killed"},
		{"crash", false, "it ended with 70"},
		{"garbled", false, "a status line that does not read, and ended with 0"},
		{"mute", true, "it closed its status pipe, and went on, and ended with 0"},
		{"deaf", true, "it did not drain within 2s, and ended by signal: killed"},
		{"child", true, ""},
		{"heir", true, "what it left behind holds its status pipe, and ended with 0"},
	} {
		t.Run(one.fault, func(t *testing.T) {
			t.Parallel()
			n := start(t, 1, func(c *homes.Config, _ *homes.Host) { c.WakeWithin, c.DrainWithin = 2*time.Second, 2*time.Second })
			home := n.Homes[0]
			n.plant(home, one.fault)
			got, text, err := n.Ask(http.MethodGet, home.Host, "/", nil)
			if err != nil {
				t.Fatal(err)
			}
			if one.opens && got.StatusCode != http.StatusOK {
				t.Errorf("it answered %d: %s", got.StatusCode, text)
			}
			left := 0
			if one.fault == "child" || one.fault == "heir" {
				left = n.heir(home)
			}
			if one.fault != "mute" {
				_ = n.close(home)
			}
			n.Closed(home)
			found := one.fault == "child" || one.fault == "heir" && n.Grouped
			if log := n.Log.String(); !found && !strings.Contains(log, one.why) || found && strings.Contains(log, "WARN") {
				t.Errorf("it wrote down\n%s", log)
			}
			if found {
				// Killed with the home, and reaped by whoever has it then.
				n.Eventually("what it left behind is gone", func() bool { return hosttest.Gone(left) })
			} else if one.fault == "heir" && hosttest.Gone(left) {
				t.Error("its heir was gone, and held nothing")
			}
			// It is as good as new.
			n.unplant(home)
			if err := n.Open(t.Context(), home.ID); err != nil {
				t.Error(err)
			}
		})
	}
}

// hammers has eight ask the home for as long as do goes on, each a while
// after it was answered, and hands what that was to answered.
func (n node) hammers(home hosttest.Home, pause time.Duration, answered func(int, http.Header), do func()) {
	stop := make(chan struct{})
	var all sync.WaitGroup
	for range 8 {
		all.Go(func() {
			// Its connection to the node is kept: one for each of so many
			// requests would be too many for the machine.
			client := http.Client{Transport: new(http.Transport), Timeout: time.Minute}
			defer client.CloseIdleConnections()
			for {
				select {
				case <-stop:
					return
				default:
				}
				got, _, err := n.AskBy(&client, http.MethodGet, home.Host, "/", nil)
				if err != nil {
					n.T.Error(err)
					return
				}
				answered(got.StatusCode, got.Header)
				time.Sleep(pause)
			}
		})
	}
	do()
	close(stop)
	all.Wait()
}

// Whoever asks is answered by the home, however often it is closed. One that
// is drained for being quiet has nobody on the way to it. One that is closed
// all the same may: whether it did what it was asked is not known then, so
// nobody is told to ask again.
func TestAHomeThatIsClosedAgainAndAgainIsStillReached(t *testing.T) {
	t.Parallel()
	for what, quiet := range map[string]time.Duration{"for being quiet": time.Millisecond, "by its operator": time.Hour} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			n := start(t, 1, briefly(quiet))
			home := n.Homes[0]
			answered := func(code int, _ http.Header) {
				if code != http.StatusOK && (quiet != time.Hour || code != http.StatusBadGateway) {
					t.Errorf("answered %d", code)
				}
			}
			// Where it is to be quiet, there has to be a moment when nobody asks.
			pause := map[time.Duration]time.Duration{time.Millisecond: 10 * time.Millisecond}[quiet]
			n.hammers(home, pause, answered, func() {
				for until := time.Now().Add(5 * time.Second); time.Now().Before(until); time.Sleep(5 * time.Millisecond) {
					if quiet != time.Hour {
						continue
					}
					// It is open once it answers, and closed by nobody else.
					n.ask(home.Host, "/")
					if err := n.close(home); err != nil {
						t.Error(err)
					}
				}
			})
			if quiet == time.Hour {
				_ = n.close(home)
			}
			n.Closed(home)
			if row := n.Rows()[home.ID]; row.Generation < 5 {
				t.Errorf("it was opened %d times in all", row.Generation)
			}
			if log := n.Log.String(); strings.Contains(log, "WARN") {
				t.Errorf("it wrote down\n%s", log)
			}
		})
	}
}

// Closed while it wakes too, it is no fault of the home's, and who waited is
// told to come back in a moment.
func TestAHomeMayBeClosedAtAnyMoment(t *testing.T) {
	t.Parallel()
	n := start(t, 1, nil)
	home := n.Homes[0]
	answered := func(code int, header http.Header) {
		later := code == http.StatusServiceUnavailable && header.Get("Retry-After") == "1"
		if code != http.StatusOK && code != http.StatusBadGateway && !later {
			t.Errorf("answered %d, %v", code, header)
		}
	}
	n.hammers(home, 0, answered, func() {
		for wait := range 60 {
			time.Sleep(time.Duration(wait) * 2 * time.Millisecond)
			if err := n.close(home); err != nil {
				t.Error(err)
			}
		}
	})
	if log := n.Log.String(); strings.Contains(log, "WARN") {
		t.Errorf("it wrote down\n%s", log)
	}
}

// uploads begins a request of the client's to the home, and does not end it. It
// is what comes back, once something does.
func (n node) uploads(client, host string) (conn net.Conn, answered <-chan error) {
	n.T.Helper()
	conn, err := net.Dial("tcp", n.Address)
	if err != nil {
		n.T.Fatal(err)
	}
	n.T.Cleanup(func() { conn.Close() })
	// It is longer than what anybody reads of a request that is refused.
	_, err = fmt.Fprintf(conn, "POST / HTTP/1.1\r\nHost: %s\r\nX-Forwarded-For: %s\r\nContent-Length: %d\r\n\r\nx", host, client, 1<<20)
	if err != nil {
		n.T.Fatal(err)
	}
	said := make(chan error, 1)
	go func() {
		answer, err := http.ReadResponse(bufio.NewReader(conn), nil)
		if err == nil {
			err = refusal{answer.StatusCode, answer.Header.Get("Retry-After")}
		}
		said <- err
	}()
	return conn, said
}

// fills has so many uploads be under way of each client's in turn, until as many
// are refused as are to be, and none of the others comes to an end.
func (n node) fills(host string, many, refused int, client func(int) string) (all []net.Conn) {
	n.T.Helper()
	var said []<-chan error
	for i := range many {
		conn, answered := n.uploads(client(i), host)
		all, said = append(all, conn), append(said, answered)
	}
	over := 0
	looks := func() {
		for _, answered := range said {
			select {
			case err := <-answered:
				if err != full {
					n.T.Fatalf("an upload is over: %v", err)
				}
				over++
			default:
			}
		}
	}
	n.Eventually("whoever is one too many is refused", func() bool { looks(); return over >= refused })
	time.Sleep(100 * time.Millisecond)
	if looks(); over != refused {
		n.T.Errorf("%d of %d are refused", over, many)
	}
	return all
}

func (n node) answers(client, host string) error {
	request, err := http.NewRequest(http.MethodGet, "http://"+n.Address+"/", nil)
	if err != nil {
		return err
	}
	request.Host, request.Close = host, true
	request.Header.Set("X-Forwarded-For", client)
	answer, err := http.DefaultClient.Do(request)
	if err != nil {
		return err
	}
	defer answer.Body.Close()
	if answer.StatusCode != http.StatusOK {
		return refusal{answer.StatusCode, answer.Header.Get("Retry-After")}
	}
	return nil
}

// The home closes any connection past those one peer may have, unanswered.
func TestAHomeIsNeverGivenAConnectionItCloses(t *testing.T) {
	n := start(t, 1, nil)
	home := n.Homes[0]
	const room = control.MaxPeerConnections - 16
	n.ask(home.Host, "/")
	all := n.fills(home.Host, room+50, 50, func(i int) string { return fmt.Sprintf("198.51.100.%d", i%100) })
	if err := n.answers("192.0.2.1", home.Host); err != full {
		t.Errorf("one more: %v", err)
	}
	for _, conn := range all {
		conn.Close()
	}
	n.Eventually("there is room again", func() bool { return n.answers("192.0.2.1", home.Host) == nil })
}

// Whoever begins all the uploads one client may keeps nobody else out of the
// home, nor themselves out of any other.
func TestOneClientLeavesAHomeToEverybodyElse(t *testing.T) {
	n := start(t, 2, nil)
	n.ask(n.Homes[0].Host, "/")
	n.fills(n.Homes[0].Host, 150, 26, func(int) string { return "192.0.2.1" })
	if err := n.answers("192.0.2.1", n.Homes[0].Host); err != full {
		t.Errorf("one more of the client's: %v", err)
	}
	for _, one := range []struct{ client, host string }{
		{"192.0.2.2", n.Homes[0].Host}, {"192.0.2.2", n.Homes[1].Host}, {"192.0.2.1", n.Homes[1].Host},
	} {
		if err := n.answers(one.client, one.host); err != nil {
			t.Errorf("%s at %s: %v", one.client, one.host, err)
		}
	}
}

// An office is at one address, and has the home open before each of its people.
// They may ask it for things still, and so may anybody.
func TestAnOfficeWithAHomeOpenBeforeItMayAskItForThings(t *testing.T) {
	n := start(t, 1, nil)
	home := n.Homes[0]
	const office, sockets = "192.0.2.1", 310
	for i := range sockets {
		conn, _, err := n.socketOf(office, home.Host)
		if err != nil {
			t.Fatalf("the WebSocket %d: %v", i+1, err)
		}
		defer conn.Close()
	}
	if _, _, err := n.socketOf(office, home.Host); !errors.Is(err, full) {
		t.Errorf("one WebSocket more: %v", err)
	}
	for _, client := range []string{office, "192.0.2.2"} {
		if err := n.answers(client, home.Host); err != nil {
			t.Errorf("%s: %v", client, err)
		}
	}
	// Even while the office asks for all that it may.
	n.fills(home.Host, 125, 1, func(int) string { return office })
	if err := n.answers("192.0.2.2", home.Host); err != nil {
		t.Errorf("another client: %v", err)
	}
}

func TestANodeThatStopsLeavesNothing(t *testing.T) {
	fds := func() int {
		open, err := os.ReadDir("/proc/self/fd")
		if err != nil {
			t.Fatal(err)
		}
		return len(open)
	}
	// Go and SQLite open what they keep the first time.
	first := start(t, 1, nil)
	first.ask(first.Homes[0].Host, "/")
	first.Halt()
	routines, open := runtime.NumGoroutine(), fds()

	n := start(t, 5, nil)
	var pids []int
	for _, home := range n.Homes {
		pids = append(pids, n.ask(home.Host, "/").PID)
	}
	n.Halt()
	for _, pid := range pids {
		if !hosttest.Gone(pid) {
			t.Errorf("process %d is there still", pid)
		}
	}
	n.Eventually("no goroutine is left", func() bool { return runtime.NumGoroutine() <= routines })
	n.Eventually("no descriptor is left", func() bool { return fds() <= open })
}
