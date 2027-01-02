// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package transfer

import (
	"bufio"
	"bytes"
	"cmp"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log/slog"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/fakehome"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/locusdir"
	"github.com/cyfrworks/cyfr/enterprise/internal/places"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
	"github.com/cyfrworks/cyfr/enterprise/internal/witness"
)

// These tests are of nodes as they are, each with a hosting root, its hostd.db,
// its key, and homes and tellers that are processes, of one bucket that all of
// them speak by.

func TestMain(m *testing.M) {
	fakehome.Main()
	os.Exit(m.Run())
}

const host = "home.example"

// side is one of the nodes.
type side struct {
	*testing.T
	*homes.Node
	*Transfers
	root string
	key  *identity.Key
	host homes.Host
	rows *store.Store
	book *places.Book
	// witness is its rollback witness, each time that it starts another.
	witness *witness.Witness
	log     *hosttest.Log
	// change is how it is another than the usual, each time it starts.
	change func(*homes.Config, *homes.Host)
	// others is its Transfers once they are there, by which other nodes are asked for a home.
	others atomic.Pointer[Transfers]
	// wraps has something be done as its rows are written, or is nil.
	wraps func(Rows) Rows
	// knows has something be done as where a home keeps something is written down, or is nil.
	knows func(places.Rows) places.Rows
	// forgets has nothing be known of how far a home was.
	forgets bool
	runs    bool
	// answers is how long it waits for another node's word that it has a home, or as briefly as a test
	// can that has none come.
	answers time.Duration
	// stands is how long a claim has to stand before this node takes the home by it, or as briefly as a test
	// can that waits for that.
	stands time.Duration
	// looked is how often it has begun to look at what the nodes say.
	looked atomic.Int64
	// held has one look of it be late with what it listed, or is nil.
	held atomic.Pointer[heldLook]
	// waits has no transfer go on while hostd.db holds something for a restore, as is so of
	// cyfr-hostd.
	waits bool
	// otherwise has something be another in hostd.db as it is put back from a backup, or is nil.
	otherwise func(hostd *sql.DB) error
}

// group is the storage as a node has it.
func groupOf(t *testing.T, bucket *replicatest.Bucket, node string, log *slog.Logger) *replica.Group {
	t.Helper()
	path := filepath.Join(t.TempDir(), "bucket.env")
	if err := os.WriteFile(path, []byte(replicatest.KeyFile()), 0o600); err != nil {
		t.Fatal(err)
	}
	key, err := replica.ReadKey(path)
	if err != nil {
		t.Fatal(err)
	}
	return &replica.Group{
		Storage: &replica.S3{Bucket: replicatest.Name, Region: replicatest.Region, Endpoint: bucket.URL, Key: key, Client: replica.NewClient(), Now: time.Now},
		Node:    node, Prefix: "group/", Log: log,
	}
}

// looking is the storage of a node, by which it is known how often that has begun to look.
type looking struct {
	replica.Storage
	began *atomic.Int64
	held  *atomic.Pointer[heldLook]
}

// heldLook is a look that has a page of its list, with a message of the kind, and goes on with that once it
// passes.
type heldLook struct {
	kind         string
	came, passes chan struct{}
}

// lists has the node's next look that lists a message of the kind be late: came is closed once it has that,
// and it goes on by passes.
func (s *side) lists(kind string) (came <-chan struct{}, passes func()) {
	one := &heldLook{kind, make(chan struct{}), make(chan struct{})}
	passes = sync.OnceFunc(func() { close(one.passes) })
	s.Cleanup(passes)
	s.held.Store(one)
	return one.came, passes
}

func (l looking) List(ctx context.Context, under, after string) (replica.Is, []replica.Listed, bool) {
	if under != "group/"+replica.Transfers {
		return l.Storage.List(ctx, under, after)
	}
	if after == "" {
		l.began.Add(1)
	}
	is, page, more := l.Storage.List(ctx, under, after)
	one := l.held.Load()
	has := func(listed replica.Listed) bool { return strings.HasSuffix(listed.Key, "/"+one.kind) }
	if one != nil && slices.ContainsFunc(page, has) && l.held.CompareAndSwap(one, nil) {
		close(one.came)
		<-one.passes
	}
	return is, page, more
}

// at is a node of the bucket's with the hosting root, which runs.
func at(t *testing.T, bucket *replicatest.Bucket, root string, change func(*homes.Config, *homes.Host)) *side {
	t.Helper()
	key, err := identity.Load(root)
	if err != nil {
		t.Fatal(err)
	}
	s := &side{T: t, root: root, key: key, log: new(hosttest.Log), change: change}
	program := filepath.Join(root, "fakehome")
	if _, err := os.Stat(program); err != nil {
		program = hosttest.Program(t, root)
	}
	if err := fakehome.Renews(root, renewsEach); err != nil {
		t.Fatal(err)
	}
	log := slog.New(slog.NewJSONHandler(s.log, nil))
	s.host = homes.Host{
		Cyfrd: program, CyfrTeller: program, Directory: "https://accounts.example", OneUser: os.Geteuid() != 0,
		HomeLimits: homes.HomeLimits, TellerLimits: homes.TellerLimits, DrainWithin: homes.DrainWithin,
		Group: groupOf(t, bucket, key.ID(), log), Node: key.ID(),
	}
	group := s.host.Group.(*replica.Group)
	group.Storage = looking{group.Storage, &s.looked, &s.held}
	s.starts()
	t.Cleanup(s.stops)
	return s
}

// standsFor is how long a claim has to stand here before a home is taken by it, and renewsEach how often a
// home that is open writes its own: six times as often, where it is four times in cyfrd. Each of those is
// work for the machine, of which hundreds of cases have some home open.
const (
	standsFor  = 600 * time.Millisecond
	renewsEach = 100 * time.Millisecond
)

func (s *side) starts() {
	s.Helper()
	log := slog.New(slog.NewJSONHandler(s.log, nil))
	rows, err := store.New(filepath.Join(s.root, "hostd.db"))
	if err != nil {
		s.Fatal(err)
	}
	s.witness = &witness.Witness{Rows: rows, Log: log}
	s.host.Witness = s.witness
	s.host.Unplaced = func(home string, do func()) error { return rows.Unplaced(home, s.key.ID(), do) }
	config := homes.Config{
		Root: s.root, Rows: rows, Machine: &s.host, Users: homes.DefaultUsers, Known: homes.Known, MostOpen: 8,
		WakeWithin: homes.WakeWithin, DrainWithin: homes.DrainWithin, Quiet: homes.Quiet, Log: log,
		Has: func(ctx context.Context, home store.Home, had homes.Had) error {
			if asks := s.others.Load(); asks != nil {
				return asks.Has(ctx, home, had)
			}
			return &homes.Unanswered{Node: had.Node, Why: "nobody is heard yet", Final: s.waits}
		},
	}
	if s.change != nil {
		s.change(&config, &s.host)
	}
	if locus, is := s.host.Locus.(*locusdir.Locus); is {
		rows.Unknown = locus.Take
	}
	if s.Node, err = homes.New(s.Context(), config); err != nil {
		s.Fatal(err)
	}
	s.rows = rows
	var written Rows = rows
	if s.wraps != nil {
		written = s.wraps(rows)
	}
	var kept Witness = s.witness
	if s.forgets {
		kept = forgets{}
	}
	s.book = &places.Book{Key: s.key, Group: s.host.Group.(*replica.Group), Rows: rows, Log: log}
	if s.knows != nil {
		s.book.Rows = s.knows(rows)
	}
	moves := Config{Key: s.key, Homes: s.Node, Rows: written, Book: s.book, Witness: kept, Group: s.host.Group.(*replica.Group), Log: log, Listens: 20 * time.Millisecond, Looks: 10 * time.Millisecond, Silent: cmp.Or(s.stands, standsFor), Answers: cmp.Or(s.answers, standsFor)}
	if held, _ := rows.Restoring(); held && s.waits {
		s.Transfers = still(moves)
	} else {
		s.Transfers, err = Start(moves)
	}
	if err != nil {
		s.Fatal(err)
	}
	s.others.Store(s.Transfers)
	s.runs = true
}

// stops ends the node as one that is told to stop does. It may be called twice.
func (s *side) stops() {
	if !s.runs {
		return
	}
	s.runs = false
	s.Transfers.Stop()
	within, done := context.WithTimeout(context.Background(), time.Minute)
	defer done()
	if err := errors.Join(s.Node.Stop(within), s.rows.Close()); err != nil {
		s.Error(err)
	}
}

// givesUp has the operator of the node abandon a transfer.
func (s *side) givesUp(ctx context.Context, id string) error {
	_, err := s.Abandon(ctx, id, true)
	return err
}

// hadBack has the operator of the node abandon a transfer of a home that the other node lacks. That one is
// asked as it is typed. Where it has not answered by when the claim has stood still for long enough, it is
// typed once more.
func (s *side) hadBack(id string) (told string, err error) {
	s.Helper()
	eventually(s.T, "the other is heard", func() bool {
		told, err = s.Abandon(s.Context(), id, false)
		return !errors.As(err, new(*Unmeant))
	}, s)
	return told, err
}

// waitsLong has whoever types something on the node wait for another node's word for as long as one that
// comes may take on a machine that has much to do, now and each time that the node starts.
func (s *side) waitsLong() {
	s.answers = 10 * time.Second
	if s.runs {
		s.Transfers.Answers = s.answers
	}
}

func (s *side) again() {
	s.Helper()
	s.stops()
	s.starts()
}

// trusts has each node trust the other.
func trusts(t *testing.T, a, b *side) {
	t.Helper()
	if err := errors.Join(a.rows.Trust(b.key.ID(), b.key.Public()), b.rows.Trust(a.key.ID(), a.key.Public())); err != nil {
		t.Fatal(err)
	}
}

// two are a node with one home, which is kept in the bucket, and another, each of
// which trusts the other.
func two(t *testing.T) (bucket *replicatest.Bucket, a, b *side, home string) {
	t.Helper()
	bucket, a, b = none(t)
	return bucket, a, b, a.makes(host)
}

// none are the two before there is any home.
func none(t *testing.T) (bucket *replicatest.Bucket, a, b *side) {
	t.Helper()
	bucket = replicatest.New(t)
	a, b = at(t, bucket, hosttest.Root(t, ""), nil), at(t, bucket, hosttest.Root(t, ""), nil)
	trusts(t, a, b)
	return bucket, a, b
}

// makes a home that is kept in the bucket.
func (s *side) makes(host string) string {
	s.Helper()
	id, err := s.Create(s.Context(), host)
	if err == nil {
		err = s.Replicate(s.Context(), id)
	}
	if err != nil {
		s.Fatal(err)
	}
	return id
}

// asks asks the home of that name on this node what it is.
func (s *side) asks(host, path string) (is fakehome.Answer, err error) {
	visit, err := s.Enter(s.Context(), host, netip.IPv6Loopback())
	if err != nil {
		return is, err
	}
	defer visit.Leave()
	request, err := http.NewRequest(http.MethodGet, "http://"+host+path, nil)
	if err != nil {
		return is, err
	}
	if err := request.Write(visit.Conn); err != nil {
		return is, err
	}
	_ = visit.Conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	answer, err := http.ReadResponse(bufio.NewReader(visit.Conn), request)
	if err != nil {
		return is, err
	}
	defer answer.Body.Close()
	return is, json.NewDecoder(answer.Body).Decode(&is)
}

// is is what the home is by its own word, on the node that has it.
func (s *side) is(host string) fakehome.Answer {
	s.Helper()
	is, err := s.asks(host, "/teller")
	if err != nil || is.Teller == nil {
		s.Fatalf("it answers %+v, %v; the node wrote down\n%s", is, err, s.log)
	}
	return is
}

// reduces takes something away in the home on this node, which has its witness know.
func (s *side) reduces() {
	s.Helper()
	// It says nothing where that is done.
	if _, err := s.asks(host, "/reduce"); !errors.Is(err, io.EOF) {
		s.Fatalf("nothing is taken away: %v", err)
	}
}

// refuses fails unless nobody reaches the home on this node.
func (s *side) refuses(when string) {
	s.Helper()
	if is, err := s.asks(host, "/"); err == nil {
		s.Errorf("%s: %s answers as %+v", when, s.root, is)
	}
}

// transfer is the one transfer of the id as this node has it, or none.
func (s *side) transfer(id string) store.Transfer {
	s.Helper()
	all, err := s.rows.Transfers()
	if err != nil {
		s.Fatal(err)
	}
	for _, one := range all {
		if one.ID == id {
			return one
		}
	}
	return store.Transfer{}
}

func (s *side) why(id string) string {
	s.Helper()
	all, err := s.Transfers.List()
	if err != nil {
		s.Fatal(err)
	}
	for _, one := range all {
		if one.ID == id {
			return one.Why
		}
	}
	return ""
}

// eventually waits for what is to be so, and fails the test where it never is.
func eventually(t *testing.T, what string, is func() bool, sides ...*side) {
	t.Helper()
	for until := time.Now().Add(15 * time.Second); !is(); time.Sleep(5 * time.Millisecond) {
		if time.Now().After(until) {
			for _, one := range sides {
				t.Logf("%s wrote down\n%s", one.root, one.log)
			}
			t.Fatalf("never: %s", what)
		}
	}
}

// comes waits until the transfer is in the state on the node.
func (s *side) comes(id string, state store.TransferState) {
	s.Helper()
	eventually(s.T, fmt.Sprintf("the transfer is %s on %s", state, s.root), func() bool { return s.transfer(id).State == state }, s)
}

// gone fails unless there is nothing of the home on the node.
func (s *side) gone(home string) {
	s.Helper()
	all, err := s.rows.Homes()
	if err != nil || slices.ContainsFunc(all, func(row store.Home) bool { return row.ID == home }) {
		s.Errorf("it holds %+v, %v", all, err)
	}
	if _, err := os.Lstat(filepath.Join(s.root, "homes", home)); !errors.Is(err, fs.ErrNotExist) {
		s.Errorf("its folder is there: %v", err)
	}
	if _, err := s.Enter(s.Context(), host, netip.IPv6Loopback()); !errors.Is(err, homes.ErrUnknown) {
		s.Errorf("its name leads somewhere: %v", err)
	}
}

func claimOf(t *testing.T, bucket *replicatest.Bucket, home string) replica.Claim {
	t.Helper()
	claim, err := replica.ReadClaim(bucket.Get("group/homes/" + home + "/claim"))
	if err != nil {
		t.Fatal(err)
	}
	return claim
}

// heard is what a letter says.
func heard(t *testing.T, text []byte) (is said) {
	t.Helper()
	var whole struct {
		Message struct{ Body []byte } `json:"message"`
	}
	if err := errors.Join(json.Unmarshal(text, &whole), json.Unmarshal(whole.Message.Body, &is)); err != nil {
		t.Errorf("%s: %v", text, err)
	}
	return is
}

// letters are the keys of all that the nodes said and that is there still.
func lettersIn(bucket *replicatest.Bucket) []string {
	return slices.DeleteFunc(bucket.Keys(), func(key string) bool { return !strings.HasPrefix(key, "group/transfers/") })
}

// holds has the bucket refuse some of what is asked of it until free is called, in the place of what it refused
// before: that is not let go first, or the nodes could go further in between.
func holds(bucket *replicatest.Bucket, is func(method, key string, text []byte) bool) (free func()) {
	bucket.Breaks(func(r *http.Request) int {
		text, err := io.ReadAll(r.Body)
		if err != nil {
			return http.StatusBadRequest
		}
		r.Body = io.NopCloser(bytes.NewReader(text))
		if is(r.Method, strings.TrimPrefix(r.URL.Path, "/"+replicatest.Name+"/group/"), text) {
			return http.StatusServiceUnavailable
		}
		return 0
	})
	return func() { bucket.Breaks(nil) }
}

// puts is what holds refuses where it is a message of the kind.
func puts(kind string) func(method, key string, _ []byte) bool {
	return func(method, key string, _ []byte) bool {
		return method == http.MethodPut && strings.HasPrefix(key, replica.Transfers) && strings.HasSuffix(key, "/"+kind)
	}
}

// offers is whether it is the claim of a home that is handed over.
func offers(method, key string, text []byte) bool {
	return method == http.MethodPut && strings.HasSuffix(key, "/claim") && bytes.Contains(text, []byte(`"offered_to"`))
}

// owners are whose a home was by each claim there was of it, in their order.
type owners struct {
	mu  sync.Mutex
	all []replica.Claim
	// said is all that was ever written to the bucket of what the nodes say.
	said [][]byte
}

func watches(bucket *replicatest.Bucket) *owners {
	o := new(owners)
	bucket.Sees(func(key string, text []byte) {
		o.mu.Lock()
		defer o.mu.Unlock()
		if strings.HasPrefix(key, "group/"+replica.Transfers) {
			o.said = append(o.said, slices.Clone(text))
		}
		if strings.HasSuffix(key, "/claim") {
			if claim, err := replica.ReadClaim(text); err == nil {
				o.all = append(o.all, claim)
			}
		}
	})
	return o
}

// one fails unless the home was one node's at every moment, and went from a to b
// once: from when b has it nobody else claims it, and each opening is a later one.
func (o *owners) one(t *testing.T, a, b string) {
	t.Helper()
	o.mu.Lock()
	defer o.mu.Unlock()
	went, last := false, int64(0)
	for i, claim := range o.all {
		switch {
		case claim.Owner == b && !went:
			went = true
			if before := o.all[i-1]; before.OfferedTo != b || before.Open || claim.Generation <= before.Generation {
				t.Errorf("%s has it by %+v, after %+v", b, claim, before)
			}
		case went && claim.Owner != b, !went && claim.Owner != a:
			t.Errorf("claim %d is %+v", i, claim)
		case !went && last > 0 && o.all[i-1].OfferedTo != "":
			t.Errorf("claim %d is of whoever handed it over: %+v", i, claim)
		}
		if claim.Generation < last {
			t.Errorf("claim %d is of opening %d, after %d", i, claim.Generation, last)
		}
		last = claim.Generation
	}
	if !went {
		t.Errorf("it is %s's still, by %+v", a, o.all[len(o.all)-1])
	}
}
