// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package hosttest is a whole node for a test: hostd.db, folders and
// processes as they are on a hosting machine, homes that are fake ones, and a
// listener before it all. As root it gives every home its own users; as
// anybody else every home is of the one user there is.
package hosttest

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log/slog"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/cgroup"
	"github.com/cyfrworks/cyfr/enterprise/internal/control/controltest"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/route"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
	"github.com/cyfrworks/cyfr/enterprise/internal/witness"
)

// Home is one home of a node's.
type Home struct{ ID, Host, Folder string }

// Node is a node that serves.
type Node struct {
	testing.TB
	*homes.Node
	Root  string
	Homes []Home
	// Address is where it listens.
	Address string
	// Log is what it wrote down.
	Log *Log
	// Grouped is whether its homes are in groups of the kernel's.
	Grouped bool

	rows   *store.Store
	server *http.Server
	config homes.Config
}

// Log keeps what is written to it.
type Log struct {
	mu   sync.Mutex
	text []byte
}

func (l *Log) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.text = append(l.text, p...)
	return len(p), nil
}

func (l *Log) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return string(l.text)
}

// Groups is a tree of groups for the homes of this test and of any other, or
// nil where none is this process's to have.
func Groups(t testing.TB) *cgroup.Tree {
	t.Helper()
	if os.Geteuid() != 0 {
		return nil
	}
	own, err := cgroup.Own()
	if err != nil {
		t.Log("no process has a group of its own: ", err)
		return nil
	}
	// In a container the one it has is all there is. On a machine it is
	// somebody else's too, and the homes have another.
	base := ""
	if own != "/" && filepath.Base(own) != "daemon" {
		base = "/cyfr-hosttest"
		if err := os.Mkdir("/sys/fs/cgroup"+base, 0o755); err != nil && !errors.Is(err, fs.ErrExist) {
			t.Log("no process has a group of its own: ", err)
			return nil
		}
	}
	groups, err := cgroup.Open(base)
	if err != nil {
		t.Log("no process has a group of its own: ", err)
		return nil
	}
	return groups
}

// Program is this test's own program, which is the fake home and its teller,
// at a path that every user may start it from.
func Program(t testing.TB, root string) string {
	t.Helper()
	own, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	if os.Geteuid() != 0 {
		return own
	}
	from, err := os.Open(own)
	if err != nil {
		t.Fatal(err)
	}
	defer from.Close()
	path := filepath.Join(root, "fakehome")
	to, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_EXCL, 0o755)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := io.Copy(to, from); errors.Join(err, to.Close()) != nil {
		t.Fatal(err)
	}
	// With what it reads, which may be in a folder that is another user's.
	contract, err := os.ReadFile(controltest.Path())
	if err != nil {
		t.Fatal(err)
	}
	beside := filepath.Join(root, controltest.Name)
	if err := errors.Join(os.WriteFile(beside, contract, 0o600), os.Chmod(beside, 0o644)); err != nil {
		t.Fatal(err)
	}
	return path
}

// Root is a hosting root in the folder in, or where the system has what is
// temporary, that is gone after the test.
func Root(t testing.TB, in string) string {
	t.Helper()
	root, err := os.MkdirTemp(in, "hostd.")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := os.RemoveAll(root); err != nil {
			t.Error(err)
		}
	})
	if err := os.Chmod(root, 0o711); err != nil {
		t.Fatal(err)
	}
	return root
}

// Start starts a node of so many new homes, changed as change has it, which
// may be nil. It is stopped with the test.
func Start(t testing.TB, count int, change func(*homes.Config, *homes.Host)) *Node {
	t.Helper()
	return StartIn(t, "", count, change)
}

// StartIn is Start, with the hosting root in the folder in.
func StartIn(t testing.TB, in string, count int, change func(*homes.Config, *homes.Host)) *Node {
	t.Helper()
	n := &Node{TB: t, Root: Root(t, in), Log: new(Log)}
	rows, err := store.New(filepath.Join(n.Root, "hostd.db"))
	if err != nil {
		t.Fatal(err)
	}
	n.rows = rows
	log := slog.New(slog.NewJSONHandler(n.Log, nil))
	program := Program(t, n.Root)
	host := &homes.Host{
		Cyfrd: program, CyfrTeller: program, Directory: "https://accounts.example", OneUser: os.Geteuid() != 0, Witness: &witness.Witness{Rows: rows, Log: log},
		Groups: Groups(t), HomeLimits: homes.HomeLimits, TellerLimits: homes.TellerLimits, DrainWithin: homes.DrainWithin,
	}
	config := homes.Config{
		Root: n.Root, Rows: rows, Machine: host, Users: homes.DefaultUsers, Known: homes.Known,
		MostOpen: max(count, 1), WakeWithin: homes.WakeWithin, DrainWithin: homes.DrainWithin, Quiet: homes.Quiet, Log: log,
	}
	if change != nil {
		change(&config, host)
	}
	n.config, n.Grouped = config, host.Groups != nil
	if n.Node, err = homes.New(t.Context(), config); err != nil {
		t.Fatal(err)
	}
	for i := range count {
		host := fmt.Sprintf("home-%02d.example", i+1)
		id, err := n.Create(t.Context(), host)
		if err != nil {
			t.Fatal(err)
		}
		n.Homes = append(n.Homes, Home{id, host, filepath.Join(n.Root, "homes", id)})
	}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	n.Address = listener.Addr().String()
	n.server = route.NewServer(n.Node, log, nil, new(route.Seen))
	go func() { _ = route.Serve(n.server, listener) }()
	t.Cleanup(n.Halt)
	return n
}

// Halt stops the node as a hosting machine that stops does, and fails the
// test where anything of it is left. It may be called twice.
func (n *Node) Halt() {
	n.Helper()
	within, done := context.WithTimeout(context.Background(), time.Minute)
	defer done()
	if err := errors.Join(n.Stop(within), n.server.Close(), n.rows.Close()); err != nil {
		n.Error(err)
	}
	for _, home := range n.Homes {
		if left, _ := filepath.Glob(filepath.Join(home.Folder, "run", "*")); len(left) != 0 {
			n.Errorf("%s left %v", home.Host, left)
		}
	}
}

// Again is another node of the same root and homes, after this one was
// halted.
func (n *Node) Again(change func(*homes.Config)) *homes.Node {
	n.Helper()
	rows, err := store.New(filepath.Join(n.Root, "hostd.db"))
	if err != nil {
		n.Fatal(err)
	}
	config := n.config
	config.Rows = rows
	if host, is := config.Machine.(*homes.Host); is {
		// The witness writes where the homes are written down.
		next := *host
		next.Witness = &witness.Witness{Rows: rows, Log: config.Log}
		config.Machine = &next
	}
	if change != nil {
		change(&config)
	}
	next, err := homes.New(n.Context(), config)
	if err != nil {
		n.Fatal(err)
	}
	n.Cleanup(func() {
		if err := errors.Join(next.Stop(context.Background()), rows.Close()); err != nil {
			n.Error(err)
		}
	})
	return next
}

// Rows are the homes as hostd.db has them.
func (n *Node) Rows() map[string]store.Home {
	n.Helper()
	all, err := n.rows.Homes()
	if err != nil {
		n.Fatal(err)
	}
	rows := map[string]store.Home{}
	for _, row := range all {
		rows[row.ID] = row
	}
	return rows
}

// Eventually waits for what is to be so, and fails the test where it is not
// within a while.
func (n *Node) Eventually(what string, is func() bool) {
	n.Helper()
	for deadline := time.Now().Add(20 * time.Second); !is(); time.Sleep(2 * time.Millisecond) {
		if time.Now().After(deadline) {
			n.Fatalf("never: %s; it wrote down\n%s", what, n.Log)
		}
	}
}

// Closed waits for the home to be closed.
func (n *Node) Closed(home Home) {
	n.Helper()
	n.Eventually(home.Host+" is closed", func() bool { return n.Rows()[home.ID].State == store.Closed })
}

// Running is the process of the home's that is in the group of the program,
// or 0. It is found where homes have groups.
func Running(id, program string) (pid int) {
	all, _ := filepath.Glob("/proc/[0-9]*/cgroup")
	for _, path := range all {
		if text, err := os.ReadFile(path); err == nil && strings.HasSuffix(strings.TrimSpace(string(text)), "/homes/"+id+"/"+program) {
			pid, _ = strconv.Atoi(filepath.Base(filepath.Dir(path)))
		}
	}
	return pid
}

// Real has the homes be of the real programs, in the folder that
// CYFR_PROGRAMS names, and is whether it names one.
func Real(h *homes.Host) bool {
	folder := os.Getenv("CYFR_PROGRAMS")
	if folder != "" {
		h.Cyfrd, h.CyfrTeller = filepath.Join(folder, "cyfrd"), filepath.Join(folder, "cyfr-teller")
	}
	return folder != ""
}

// Gone is whether there is no process of that number.
func Gone(pid int) bool { return errors.Is(syscall.Kill(pid, 0), syscall.ESRCH) }

// Ask asks the home at host, by a connection of its own.
func (n *Node) Ask(method, host, uri string, body io.Reader) (*http.Response, []byte, error) {
	return n.AskBy(&http.Client{Transport: &http.Transport{DisableKeepAlives: true}, Timeout: time.Minute}, method, host, uri, body)
}

// AskBy is Ask, by a connection that client keeps.
func (n *Node) AskBy(client *http.Client, method, host, uri string, body io.Reader) (*http.Response, []byte, error) {
	request, err := http.NewRequest(method, "http://"+n.Address+uri, body)
	if err != nil {
		return nil, nil, err
	}
	request.Host = host
	answer, err := client.Do(request)
	if err != nil {
		return nil, nil, err
	}
	defer answer.Body.Close()
	text, err := io.ReadAll(answer.Body)
	return answer, text, err
}

// Times asks the home at host by a connection of its own, and is how long
// that took from the first byte of the request to the first of the answer.
func (n *Node) Times(host, uri string) (took time.Duration, answer *http.Response, body []byte, err error) {
	conn, err := net.Dial("tcp", n.Address)
	if err != nil {
		return 0, nil, nil, err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(time.Minute))
	began := time.Now()
	if _, err := fmt.Fprintf(conn, "GET %s HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n", uri, host); err != nil {
		return 0, nil, nil, err
	}
	from := bufio.NewReader(conn)
	if _, err := from.Peek(1); err != nil {
		return 0, nil, nil, err
	}
	took = time.Since(began)
	if answer, err = http.ReadResponse(from, nil); err != nil {
		return took, nil, nil, err
	}
	defer answer.Body.Close()
	body, err = io.ReadAll(answer.Body)
	return took, answer, body, err
}
