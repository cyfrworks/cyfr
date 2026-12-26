// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package operator

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

const (
	one, two = "abcdefghijklmnop", "qrstuvwxyz234567"
	database = "/var/lib/cyfr-hostd/hostd.db"
	secret   = "https://home.example/setup#secret"
)

// node is a node of two homes, of which each command does what the tests'
// fixture has it do: the second refuses all that is asked of it.
type node struct {
	did chan string
	// waits has every close wait until whoever asked is gone.
	waits bool
}

var errDamaged = errors.New("its files are damaged\nand it cannot be opened")

func (n *node) do(what, id string) error {
	if n.did != nil {
		n.did <- what
	}
	if id == two {
		return errDamaged
	}
	return nil
}

func (n *node) Create(_ context.Context, host string) (string, error) {
	switch host {
	case "taken.example":
		return "", errors.New("taken.example: another home has its name")
	case "damaged.example":
		return two, nil
	}
	return one, n.do("create "+host, one)
}

func (n *node) SetupLink(_ context.Context, id string) (string, error) {
	return secret, n.do("setup-link", id)
}
func (n *node) Open(_ context.Context, id string) error { return n.do("open", id) }
func (n *node) Close(ctx context.Context, id string) error {
	if n.waits {
		<-ctx.Done()
	}
	return n.do("close", id)
}
func (n *node) Remove(_ context.Context, id string) error { return n.do("remove", id) }
func (n *node) Stop(context.Context) error                { return n.do("stop", one) }

func (n *node) List() ([]homes.Listed, error) {
	due := int64(1798761600000)
	return []homes.Listed{
		{ID: one, Host: "home.example", State: store.Open, NextWake: &due, Bytes: 5 << 30},
		{ID: two, Host: "refuses.example", State: store.Closed, Reported: true, Bytes: 4096},
	}, nil
}

func (n *node) Bar(_ context.Context, ids ...string) error {
	return n.do("bar", strings.Join(ids, " "))
}

func (n *node) Unbar(_ context.Context, ids ...string) ([]homes.Declared, []string, error) {
	declared := []homes.Declared{{Home: one, Restore: "rst_one"}}
	if len(ids) == 0 {
		return declared, []string{two}, nil
	}
	return declared, nil, n.do("unbar", ids[len(ids)-1])
}

func (n *node) Parts(context.Context) ([]homes.Part, error) {
	return []homes.Part{
		{ID: one, Host: "home.example", Home: "/srv/homes/one/home", Teller: "/srv/homes/one/teller", Kept: "/srv/volumes/one"},
		{ID: two, Host: "refuses.example", Home: "/srv/homes/two/home", Teller: "/srv/homes/two/teller"},
	}, nil
}

// pinned is a case of testdata/commands.json: what is typed after
// `cyfr-hostd`, and what comes of it.
type pinned struct {
	Why    string   `json:"why"`
	Args   []string `json:"args"`
	Exit   int      `json:"exit"`
	Stdout string   `json:"stdout"`
	Stderr string   `json:"stderr"`
}

// types is what the program does with what is typed, but for the homes.
func types(args []string, does func(Command) (Answer, error)) Answer {
	c, _, err := Read(args)
	if errors.Is(err, flag.ErrHelp) {
		return Answer{Out: Usage}
	}
	if err != nil {
		return Misuse(err)
	}
	answer, err := does(c)
	if err != nil {
		return Refusal(err)
	}
	return answer
}

func TestEveryCommandIsAsItIsPinned(t *testing.T) {
	text, err := os.ReadFile("testdata/commands.json")
	if err != nil {
		t.Fatal(err)
	}
	var file struct {
		Comment string   `json:"comment"`
		Cases   []pinned `json:"cases"`
	}
	from := json.NewDecoder(strings.NewReader(string(text)))
	from.DisallowUnknownFields()
	if err := from.Decode(&file); err != nil {
		t.Fatal(err)
	}
	// Each by the node itself, and each by its socket.
	path := filepath.Join(t.TempDir(), "hostd.sock")
	listener, err := Listen(path)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	service := &Service{Node: &node{}, Database: database, Log: slog.New(slog.DiscardHandler), Stopped: func() {}}
	go service.Serve(listener)
	ways := map[string]func(Command) (Answer, error){
		"itself": func(c Command) (Answer, error) { return Run(t.Context(), &node{}, database, c), nil },
		"asked": func(c Command) (Answer, error) {
			if c.Do == "node stop" { // Which waits for the end of a process.
				return Run(t.Context(), &node{}, database, c), nil
			}
			return Ask(t.Context(), path, c)
		},
	}
	done := map[string]bool{}
	for i, one := range file.Cases {
		for by, does := range ways {
			got := types(one.Args, func(c Command) (Answer, error) {
				done[c.Do] = true
				return does(c)
			})
			if os.Getenv("CYFR_PIN") != "" {
				file.Cases[i].Exit, file.Cases[i].Stdout, file.Cases[i].Stderr = got.Exit, got.Out, got.Err
			} else if got != (Answer{one.Stdout, one.Stderr, one.Exit}) {
				t.Errorf("%s, by %s: %q\nis answered %+v\nand not      %+v", one.Why, by, one.Args, got, one)
			}
		}
	}
	for command := range commands {
		if !done[command] {
			t.Errorf("nothing pins `%s`", command)
		}
	}
	if os.Getenv("CYFR_PIN") != "" {
		var out strings.Builder
		into := json.NewEncoder(&out)
		into.SetEscapeHTML(false)
		into.SetIndent("", "  ")
		if err := errors.Join(into.Encode(file), os.WriteFile("testdata/commands.json", []byte(out.String()), 0o644)); err != nil {
			t.Fatal(err)
		}
	}
}

func TestTheRootIsNamedOrTheUsualOne(t *testing.T) {
	for want, args := range map[string][]string{
		DefaultRoot:  {"home", "list"},
		"/srv/cyfr":  {"home", "list", "--root", "/srv/cyfr/", "--json"},
		"/srv/other": {"home", "open", "--root=/srv/other", one},
		"/srv/after": {"home", "open", one, "--root", "/srv/after"},
	} {
		if _, root, err := Read(args); err != nil || root != want {
			t.Errorf("%q: %s, %v", args, root, err)
		}
	}
}

// Whoever serves writes down the command, and never what it was answered.
func TestALinkIsToldToWhoAskedAlone(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.sock")
	listener, err := Listen(path)
	if err != nil {
		t.Fatal(err)
	}
	about, err := os.Stat(path)
	if err != nil || about.Mode() != os.ModeSocket|0o600 {
		t.Errorf("its socket has mode %v, %v", about.Mode(), err)
	}
	var log strings.Builder
	service := &Service{Node: &node{}, Log: slog.New(slog.NewJSONHandler(&log, nil))}
	served := make(chan struct{})
	go func() {
		service.Serve(listener)
		close(served)
	}()
	answer, err := Ask(t.Context(), path, Command{Do: "home setup-link", Homes: []string{one}})
	if err != nil || !strings.Contains(answer.Out, secret) {
		t.Errorf("%+v, %v", answer, err)
	}
	if text := log.String(); strings.Contains(text, "setup#") || !strings.Contains(text, `"do":"home setup-link"`) || !strings.Contains(text, one) {
		t.Errorf("it wrote down %s", text)
	}
	// What is no command is let go, and nothing is done.
	conn, err := net.Dial("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := io.WriteString(conn, "GET / HTTP/1.1\r\n\r\n"); err != nil {
		t.Error(err)
	}
	if said, _ := io.ReadAll(conn); len(said) != 0 {
		t.Errorf("it answered %q", said)
	}
	conn.Close()
	listener.Close()
	<-served
	if _, err := Ask(t.Context(), path, Command{Do: "home list"}); !errors.Is(err, ErrNobody) {
		t.Errorf("with nobody there: %v", err)
	}
	// One that was killed has left its socket.
	if listener, err = Listen(path); err != nil {
		t.Fatal(err)
	}
	listener.(*net.UnixListener).SetUnlinkOnClose(false)
	listener.Close()
	if _, err := Ask(t.Context(), path, Command{Do: "home list"}); !errors.Is(err, ErrNobody) {
		t.Errorf("with nobody there any more: %v", err)
	}
}

// What is sent is held to what may be typed, whoever has sent it: a command
// that is none is an answer, and not the end of every home.
func TestWhatIsNoCommandIsRefused(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.sock")
	listener, err := Listen(path)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	did := make(chan string, 100)
	go (&Service{Node: &node{did: did}, Log: slog.New(slog.DiscardHandler)}).Serve(listener)
	for _, c := range []Command{
		{}, {Do: "home"}, {Do: "home open"}, {Do: "home close", Homes: []string{one, two}}, {Do: "home remove", Homes: []string{"../.."}},
		{Do: "home setup-link", Homes: []string{""}}, {Do: "home create"}, {Do: "node stop", Homes: []string{one}},
		{Do: "node bar", Homes: []string{one, "x"}}, {Do: "home list", Host: "home.example"},
		{Do: "node stop", JSON: true}, {Do: "home open", Homes: []string{one}, JSON: true}, {Do: "home create", Host: "home.example", JSON: true},
	} {
		if answer, err := Ask(t.Context(), path, c); err != nil || answer.Exit != NotDone || !strings.HasPrefix(answer.Err, "cyfr-hostd: ") || answer.Out != "" {
			t.Errorf("%+v is answered %+v, %v", c, answer, err)
		}
	}
	if len(did) != 0 {
		t.Errorf("it did %s", <-did)
	}
}

// The socket's mode has nobody else connect. Where it is let slip, whoever
// connects is told nothing.
func TestAnotherUserIsToldNothing(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("it takes root to be another user")
	}
	folder, err := os.MkdirTemp("", "hostd.")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(folder)
	path := filepath.Join(folder, "hostd.sock")
	listener, err := Listen(path)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	did := make(chan string, 1)
	go (&Service{Node: &node{did: did}, Log: slog.New(slog.DiscardHandler)}).Serve(listener)
	asks := func() string {
		cmd := exec.Command("/proc/self/exe", "-test.run", "^$")
		cmd.Env = []string{"ASKS=" + path}
		cmd.SysProcAttr = &syscall.SysProcAttr{Credential: &syscall.Credential{Uid: 50_001, Gid: 50_001}}
		said, _ := cmd.CombinedOutput()
		return string(said)
	}
	if err := os.Chmod(folder, 0o755); err != nil {
		t.Fatal(err)
	}
	if said := asks(); !strings.Contains(said, "permission denied") {
		t.Errorf("it is told %s", said)
	}
	if err := os.Chmod(path, 0o666); err != nil {
		t.Fatal(err)
	}
	if said := asks(); !strings.Contains(said, "ended before it answered") || len(did) != 0 {
		t.Errorf("it is told %s", said)
	}
}

// TestMain is another user's who asks, where that is what it is started for.
func TestMain(m *testing.M) {
	if path := os.Getenv("ASKS"); path != "" {
		answer, err := Ask(context.Background(), path, Command{Do: "home setup-link", Homes: []string{one}})
		fmt.Println(answer, err)
		os.Exit(0)
	}
	os.Exit(m.Run())
}

// Whoever asks and is gone waits for nothing, and nor does the node.
func TestWhoeverIsGoneIsNotWaitedFor(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.sock")
	listener, err := Listen(path)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	did := make(chan string, 1)
	go (&Service{Node: &node{did: did, waits: true}, Log: slog.New(slog.DiscardHandler)}).Serve(listener)
	within, done := context.WithTimeout(t.Context(), 50*time.Millisecond)
	defer done()
	if _, err := Ask(within, path, Command{Do: "home close", Homes: []string{one}}); !errors.Is(err, context.DeadlineExceeded) {
		t.Errorf("it answered %v", err)
	}
	select {
	case <-did:
	case <-time.After(5 * time.Second):
		t.Error("it is waited for still")
	}
}

// Whoever has the node stop is answered, and told by the end of the process
// that it is gone.
func TestWhoStopsTheNodeWaitsForItsEnd(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.sock")
	listener, err := Listen(path)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	stopped := make(chan struct{})
	service := &Service{Node: &node{}, Log: slog.New(slog.DiscardHandler), Stopped: func() { close(stopped) }}
	go service.Serve(listener)
	answered := make(chan Answer)
	go func() {
		answer, err := Ask(t.Context(), path, Command{Do: "node stop"})
		if err != nil {
			t.Error(err)
		}
		answered <- answer
	}()
	<-stopped
	select {
	case <-answered:
		t.Error("it is told that the process has ended")
	case <-time.After(50 * time.Millisecond):
	}
	service.mu.Lock()
	service.until[0].Close() // As the end of the process does.
	service.mu.Unlock()
	if answer := <-answered; answer.Exit != Done {
		t.Errorf("%+v", answer)
	}
}
