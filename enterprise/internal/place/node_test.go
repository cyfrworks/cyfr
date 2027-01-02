// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package place

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log/slog"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/locusdir"
	"github.com/cyfrworks/cyfr/enterprise/internal/places"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

const (
	home  = "abcdefghijklmnop"
	other = "ponmlkjihgfedcba"
	// whom is who a Locus is, as contracts/vectors/locus_homes.json has one.
	whom = `{"loci":{"loc_c56becd6b425f543725007c8c3d3440c":{"tls_key":"c9ESyzLpV0TyUnPEBMv_HP4gHOGtD2edoJwFZSjguy4"}},"v":1}`
	gib  = int64(1) << 30
)

func must(t testing.TB, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

// clock is a node's own, which a test has go on. One that stands goes on by that alone.
type clock struct {
	mu     sync.Mutex
	on     time.Duration
	stands time.Time
	// wall is what the time of day is off by, which nothing is to count by.
	wall time.Duration
}

func (c *clock) now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	now := c.stands
	if now.IsZero() {
		now = time.Now()
	}
	return now.Add(c.on)
}

// stops has it stand, for a test that is of a moment right before something: a machine that has much to do
// would be past that.
func (c *clock) stops() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.stands = time.Now()
}

func (c *clock) goes(on time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.on += on
}

// gauge is what a machine is measured to have.
type gauge struct {
	mu    sync.Mutex
	has   Measured
	fails error
	// asked is called each time, before it is measured.
	asked func()
}

func (g *gauge) Measure() (Measured, error) {
	g.mu.Lock()
	asked := g.asked
	g.mu.Unlock()
	if asked != nil {
		asked()
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.has, g.fails
}

func (g *gauge) is(change func(*Measured)) {
	g.mu.Lock()
	defer g.mu.Unlock()
	change(&g.has)
}

type log struct {
	mu   sync.Mutex
	text bytes.Buffer
}

func (l *log) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.text.Write(p)
}

func (l *log) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.text.String()
}

// node is one of a group: a hosting root with hostd.db, a key and a Locus's folder.
type node struct {
	*testing.T
	*Pool
	name  string
	root  string
	key   *identity.Key
	rows  *store.Store
	locus *locusdir.Locus
	clock *clock
	log   *log
	// gauge is nil for a node that runs no virtual machines.
	gauge    *gauge
	listener net.Listener
	// dials is where it is asked, for as long as it is there, and ending ends the home
	// that asks at the last socket.
	dials  string
	ending func() error
	// wraps has something be done as its rows are written, or is nil.
	wraps func(*store.Store) Rows
}

// buckets are the object storage of each test, which all its nodes share.
var buckets sync.Map

func bucketOf(t *testing.T) *replicatest.Bucket {
	t.Helper()
	is, had := buckets.Load(t)
	if !had {
		is, _ = buckets.LoadOrStore(t, replicatest.New(t))
	}
	return is.(*replicatest.Bucket)
}

// books is the node's part of the storage, as cyfr-hostd has it.
func (n *node) books(says *slog.Logger) *places.Book {
	n.Helper()
	path := filepath.Join(n.root, "bucket.env")
	must(n.T, os.WriteFile(path, []byte(replicatest.KeyFile()), 0o600))
	key, err := replica.ReadKey(path)
	must(n.T, err)
	return &places.Book{Key: n.key, Rows: n.rows, Log: says, Group: &replica.Group{
		Storage: &replica.S3{Bucket: replicatest.Name, Region: replicatest.Region, Endpoint: bucketOf(n.T).URL, Key: key, Client: replica.NewClient(), Now: time.Now},
		Node:    n.key.ID(), Prefix: "group/", Log: says,
	}}
}

// claims has the home be kept in the storage, and be the node's by its claim since that
// opening, offered to another or to none.
func (n *node) claims(home string, opening int64, offered string) {
	n.Helper()
	text, err := json.Marshal(replica.Claim{Home: home, Owner: n.self, OfferedTo: offered, Generation: opening, Runs: []replica.Run{}, Write: "a-write"})
	must(n.T, err)
	bucketOf(n.T).Put("group/homes/"+home+"/claim", text)
	_, err = n.rows.Witness(home, store.Mark{Generation: opening})
	must(n.T, errors.Join(err, n.rows.Replicate(home, true)))
}

// lastOf is the last opening of the home by its claim.
func (n *node) lastOf(home string) int64 {
	n.Helper()
	claim, err := replica.ReadClaim(bucketOf(n.T).Get("group/homes/" + home + "/claim"))
	must(n.T, err)
	return claim.Generation
}

// begins is a new node, which runs virtual machines where it has memory for some.
func begins(t *testing.T, name string, memory int64) *node {
	t.Helper()
	n := &node{T: t, name: name, root: t.TempDir(), clock: new(clock), log: new(log)}
	var err error
	n.key, err = identity.Load(n.root)
	must(t, err)
	if memory > 0 {
		n.gauge = &gauge{has: Measured{KVM: true, Capacity: memory, Available: memory, Processors: 8, DiskFree: 1 << 40}}
	}
	n.locus = &locusdir.Locus{At: name + ".example", Folder: filepath.Join(n.root, "locus")}
	must(t, n.locus.Make())
	must(t, os.WriteFile(filepath.Join(n.root, "locus/public/locus.json"), []byte(whom), 0o444))
	n.opens()
	t.Cleanup(func() { n.ends() })
	return n
}

// opens has the node be there, as cyfr-hostd is once it is started. It looks at others
// and has them be told only as the test says.
func (n *node) opens() {
	n.Helper()
	var err error
	n.rows, err = store.New(filepath.Join(n.root, "hostd.db"))
	must(n.T, err)
	says := slog.New(slog.NewTextHandler(n.log, nil))
	n.locus = &locusdir.Locus{At: n.locus.At, Folder: n.locus.Folder, Log: says}
	n.rows.Unknown = n.locus.Take
	config := Config{Key: n.key, Rows: n.rows, Locus: n.locus, Log: says, Places: true, Host: n.name + ".example", Now: n.clock.now, Book: n.books(says)}
	if n.gauge != nil {
		config.Gauge = n.gauge
	}
	if n.wraps != nil {
		config.Rows = n.wraps(n.rows)
	}
	must(n.T, Hold(n.rows, n.locus))
	n.Pool, err = New(config)
	must(n.T, err)
	if n.gauge == nil {
		return
	}
	at := n.dials
	if at == "" {
		at = "127.0.0.1:0"
	}
	n.listener, err = net.Listen("tcp", at)
	must(n.T, err)
	n.dials = n.listener.Addr().String()
	ctx, ends := context.WithCancel(context.Background())
	listener := n.listener
	n.Pool.ends = func() {
		ends()
		_ = listener.Close()
	}
	n.all.Go(func() { n.serves(ctx, listener) })
}

// ends has the node be gone, with all but what is on its disk.
func (n *node) ends() {
	n.Helper()
	if n.rows == nil {
		return
	}
	if n.Pool.ends != nil {
		n.Pool.ends()
		n.all.Wait()
	}
	must(n.T, n.rows.Close())
	n.rows = nil
}

// trust has each of the two trust the other, and know the way to it if there is one.
func trust(t *testing.T, a, b *node) {
	t.Helper()
	for _, both := range [][2]*node{{a, b}, {b, a}} {
		must(t, both[0].rows.Trust(both[1].self, both[1].key.Public()))
		if both[1].dials != "" {
			must(t, both[0].rows.Dial(both[1].self, both[1].dials))
		}
	}
}

// has makes the home be one of the node's.
func (n *node) has(homes ...string) {
	n.Helper()
	last, err := n.rows.LastUser()
	must(n.T, err)
	for i, id := range homes {
		user := max(last+2, 50_000) + 2*i
		must(n.T, n.rows.Add(store.Home{ID: id, Host: id + ".example", State: store.Closed, UIDCyfrd: user, UIDTeller: user + 1, Folder: "/srv/" + id}))
	}
}

// wasOpen has the home be closed that was open at the node, as every home is that came to it.
func (n *node) wasOpen(home string) {
	n.Helper()
	must(n.T, errors.Join(n.rows.Opened(home, "an-opening"), n.rows.Move(home, store.Closed)))
}

// knows is the credential that the node's Locus knows the home by, or nothing.
func (n *node) knows(home string) string {
	n.Helper()
	text, err := os.ReadFile(filepath.Join(n.locus.Folder, "homes", home+".json"))
	if errors.Is(err, fs.ErrNotExist) {
		return ""
	}
	must(n.T, err)
	var is struct{ Secret string }
	must(n.T, json.Unmarshal(text, &is))
	return is.Secret
}

// keeps has the node's Locus keep a disk of the home.
func (n *node) keeps(home string, disks int) {
	n.Helper()
	at := filepath.Join(n.locus.Folder, "private/kept", home)
	must(n.T, os.RemoveAll(at))
	for i := range disks {
		must(n.T, os.MkdirAll(filepath.Join(at, fmt.Sprintf("disk-%d.img", i)), 0o700))
	}
	n.gauge.is(func(m *Measured) { m.KeptDisks = int64(disks) })
}

// credential is the row of the home at the node, as this one has it.
func (n *node) credential(home string, at *node) (is store.Credential) {
	n.Helper()
	all, err := n.rows.Credentials()
	must(n.T, err)
	for _, one := range all {
		if one.Home == home && one.Node == at.self {
			return one
		}
	}
	return is
}

// asking is a home that asks, as if by its socket.
type asking struct {
	*node
	*opening
}

func (n *node) opened(home string) asking {
	n.Helper()
	at := filepath.Join(n.root, "homes", home)
	must(n.T, os.MkdirAll(at, 0o711))
	o, err := n.begin(home, at)
	must(n.T, err)
	n.wasOpen(home)
	return asking{n, o}
}

// lociOf is who the teller of the home takes for its Loci, or nothing where there is no
// file that says so.
func (n *node) lociOf(home string) string {
	n.Helper()
	text, err := os.ReadFile(filepath.Join(n.root, "homes", home, "loci.json"))
	if errors.Is(err, fs.ErrNotExist) {
		return ""
	}
	must(n.T, err)
	return string(text)
}

func (a asking) place(q question) told {
	a.Helper()
	q.home, q.handle = a.home, "h_1"
	if q.memory == 0 {
		q.memory = gib
	}
	if q.processors == 0 {
		q.processors = 1
	}
	ctx, over := context.WithTimeout(a.Context(), answersWithin)
	defer over()
	if q.releases {
		return a.releases(ctx, a.opening, q)
	}
	return a.places(ctx, a.opening, q)
}

// sees has the node ask each other what it has.
func (n *node) sees() { n.look(n.Context()) }

// is fails unless the answer is that, and at the node where it is one there.
func (a asking) is(what string, got told, is string, at *node) {
	a.Helper()
	want := ""
	if at != nil {
		want = at.self
	}
	if got.Is != is || got.Node != want {
		a.Errorf("%s: it is %s, and not %s at %q; it wrote down\n%s", what, got, is, want, a.log)
	}
	if at != nil && at != a.node && (got.Credential == "" || got.Credential != at.knows(a.home) || got.Identities != whom || got.Address != at.name+".example:4200") {
		a.Errorf("%s: it is told %+v, which the Locus does not know it by", what, got)
	}
}

// pair is a node that has a home, and nodes that run virtual machines, the later the
// more, all of which know each other.
func pair(t *testing.T, count int) (a *node, runs []*node) {
	t.Helper()
	a = begins(t, "a", 0)
	a.has(home, other)
	for i := range count {
		k := begins(t, fmt.Sprintf("k%d", i+1), int64(i+1)*16*gib)
		trust(t, a, k)
		runs = append(runs, k)
	}
	return a, runs
}

// sent is what the node answers to a text, by a connection of the other's.
func (n *node) sent(to *node, text []byte) (is reply, err error) {
	n.Helper()
	ctx, over := context.WithTimeout(n.Context(), asksWithin)
	defer over()
	said, err := n.sends(ctx, to.self, text)
	if err != nil {
		return is, err
	}
	message, err := n.heard(said, to.self, to.key.Public())
	must(n.T, err)
	return is, body(message.Body, &is)
}

// user is whose the homes are: this process's own user, or, where that is root, one that
// has nothing else.
func user() int {
	if is := os.Geteuid(); is != 0 {
		return is
	}
	return 50_000
}

// asksAt is what is answered at the socket to the user who sends that. Root is another
// user for as long as it takes to connect, on a thread that ends with it: Go's own
// poller has another do nothing of it but wait.
func asksAt(socket string, user int, text []byte) (said []byte, err error) {
	over := make(chan struct{})
	go func() {
		defer close(over)
		if user != os.Geteuid() {
			runtime.LockOSThread()
			for _, call := range [][4]uintptr{{unix.SYS_SETGROUPS}, {unix.SYS_SETRESGID, uintptr(user), uintptr(user), uintptr(user)}, {unix.SYS_SETRESUID, uintptr(user), uintptr(user), uintptr(user)}} {
				if _, _, errno := unix.RawSyscall(call[0], call[1], call[2], call[3]); errno != 0 {
					err = errno
					return
				}
			}
		}
		var conn net.Conn
		if conn, err = net.Dial("unix", socket); err != nil {
			return
		}
		defer conn.Close()
		_ = conn.SetDeadline(time.Now().Add(20 * time.Second))
		if _, err = conn.Write(text); err != nil {
			return
		}
		_ = conn.(*net.UnixConn).CloseWrite()
		said, err = io.ReadAll(conn)
	}()
	<-over
	return said, err
}

func lines(text, has string) (count int) {
	for line := range strings.Lines(text) {
		if strings.Contains(line, has) {
			count++
		}
	}
	return count
}

// opensRows is opens, of a node that a test answers for.
func (n *node) opensRows() {
	n.Helper()
	var err error
	n.rows, err = store.New(filepath.Join(n.root, "hostd.db"))
	must(n.T, err)
	n.Pool, err = New(Config{Key: n.key, Rows: n.rows, Locus: n.locus, Log: slog.New(slog.DiscardHandler)})
	must(n.T, err)
}
