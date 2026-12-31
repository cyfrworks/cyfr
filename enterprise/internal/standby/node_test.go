// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package standby

import (
	"bufio"
	"bytes"
	"context"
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
	"github.com/cyfrworks/cyfr/enterprise/internal/transfer"
	witnesses "github.com/cyfrworks/cyfr/enterprise/internal/witness"
)

// These tests are of nodes as they are, each with a hosting root, its hostd.db,
// its key, and homes and tellers that are processes, of one bucket that all of
// them speak by. What passes at once is the time that a claim stands for.

func TestMain(m *testing.M) {
	fakehome.Main()
	os.Exit(m.Run())
}

const host = "home.example"

// clock is this machine's, and as far ahead as a test has it be. One that is held
// goes on by what a test says alone.
type clock struct {
	mu    sync.Mutex
	ahead time.Duration
	held  time.Time
}

func (c *clock) now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	now := c.held
	if now.IsZero() {
		now = time.Now()
	}
	return now.Add(c.ahead)
}

func (c *clock) holds() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.held = time.Now()
}

func (c *clock) passes(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.ahead += d
}

// side is one of the nodes.
type side struct {
	*testing.T
	*homes.Node
	*Standbys
	root string
	key  *identity.Key
	host homes.Host
	rows *store.Store
	book *places.Book
	// witness is its rollback witness, each time that it starts another.
	witness *witnesses.Witness
	log     *hosttest.Log
	time    *clock
	// change is how it is another than the usual, each time it starts.
	change func(*homes.Config, *Config)
	// wraps has something be done as its homes are asked, or is nil.
	wraps func(Homes) Homes
	runs  bool
	// answers is how long another node's word is waited for that it has a home, or as long as ever.
	answers time.Duration
	// silent is how long a claim has to stand before a home is taken by it, or as long as ever.
	silent time.Duration
	// mute has the node's transfers not go on.
	mute      bool
	others    atomic.Pointer[transfer.Transfers]
	transfers *transfer.Transfers
	// rests has no standby go on while hostd.db holds something for a restore, as is so of
	// cyfr-hostd.
	rests bool
}

// at is a node of the bucket's with a hosting root of its own, which runs.
func at(t *testing.T, bucket *replicatest.Bucket) *side {
	t.Helper()
	root := hosttest.Root(t, "")
	key, err := identity.Load(root)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "bucket.env")
	if err := os.WriteFile(path, []byte(replicatest.KeyFile()), 0o600); err != nil {
		t.Fatal(err)
	}
	its, err := replica.ReadKey(path)
	if err != nil {
		t.Fatal(err)
	}
	s := &side{T: t, root: root, key: key, log: new(hosttest.Log), time: new(clock)}
	program := hosttest.Program(t, root)
	s.host = homes.Host{
		Cyfrd: program, CyfrTeller: program, Directory: "https://accounts.example", OneUser: os.Geteuid() != 0,
		HomeLimits: homes.HomeLimits, TellerLimits: homes.TellerLimits, DrainWithin: homes.DrainWithin, Node: key.ID(),
		Group: &replica.Group{
			Storage: &replica.S3{Bucket: replicatest.Name, Region: replicatest.Region, Endpoint: bucket.URL, Key: its, Client: replica.NewClient(), Now: time.Now},
			Node:    key.ID(), Prefix: "group/", Log: slog.New(slog.NewJSONHandler(s.log, nil)),
		},
	}
	s.starts()
	t.Cleanup(s.stops)
	return s
}

func (s *side) starts() {
	s.Helper()
	log := slog.New(slog.NewJSONHandler(s.log, nil))
	rows, err := store.New(filepath.Join(s.root, "hostd.db"))
	if err != nil {
		s.Fatal(err)
	}
	s.witness = &witnesses.Witness{Rows: rows, Log: log}
	s.host.Witness = s.witness
	s.host.Unplaced = func(home string, do func()) error { return rows.Unplaced(home, s.key.ID(), do) }
	config := homes.Config{
		Root: s.root, Rows: rows, Machine: &s.host, Users: homes.DefaultUsers, Known: homes.Known, MostOpen: 8,
		WakeWithin: homes.WakeWithin, DrainWithin: homes.DrainWithin, Quiet: homes.Quiet, Log: log,
		Has: func(ctx context.Context, home store.Home, had homes.Had) error {
			if asks := s.others.Load(); asks != nil {
				return asks.Has(ctx, home, had)
			}
			return &homes.Unanswered{Node: had.Node, Why: "nobody is heard yet", Final: s.rests}
		},
	}
	s.book = &places.Book{Key: s.key, Group: s.host.Group.(*replica.Group), Rows: rows, Log: log}
	stands := Config{Key: s.key, Rows: rows, Book: s.book, Witness: s.witness, Group: s.host.Group.(*replica.Group), Log: log, Looks: 10 * time.Millisecond, Now: s.time.now, Answers: s.answers}
	if s.change != nil {
		s.change(&config, &stands)
	}
	if locus, is := s.host.Locus.(*locusdir.Locus); is {
		rows.Unknown = locus.Take
	}
	if s.Node, err = homes.New(s.Context(), config); err != nil {
		s.Fatal(err)
	}
	s.rows, stands.Homes = rows, s.Node
	if s.wraps != nil {
		stands.Homes = s.wraps(s.Node)
	}
	if held, _ := rows.Restoring(); held && s.rests {
		s.Standbys = still(stands)
	} else if s.Standbys, err = Start(stands); err != nil {
		s.Fatal(err)
	} else if !s.mute {
		s.transfers, err = transfer.Start(transfer.Config{Key: s.key, Homes: s.Node, Rows: rows, Book: s.book, Witness: s.witness, Group: s.host.Group.(*replica.Group), Log: log, Listens: 20 * time.Millisecond, Looks: 10 * time.Millisecond, Silent: s.silent})
		if err != nil {
			s.Fatal(err)
		}
		s.others.Store(s.transfers)
	}
	s.runs = true
}

// stops ends the node as one that is told to stop does. It may be called twice.
func (s *side) stops() {
	if !s.runs {
		return
	}
	s.runs = false
	s.Standbys.Stop()
	if s.transfers != nil {
		s.transfers.Stop()
		s.others.Store(nil)
		s.transfers = nil
	}
	within, done := context.WithTimeout(context.Background(), time.Minute)
	defer done()
	if err := errors.Join(s.Node.Stop(within), s.rows.Close()); err != nil {
		s.Error(err)
	}
}

// clear has nobody stand by for the home any more, whatever becomes of what is here of it.
func (s *side) clear(home string) error {
	_, err := s.Standbys.Clear(s.Context(), home)
	return err
}

func (s *side) again() {
	s.Helper()
	s.stops()
	s.starts()
}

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
	bucket = replicatest.New(t)
	a, b = at(t, bucket), at(t, bucket)
	trusts(t, a, b)
	return bucket, a, b, a.makes(host)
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

// pair is two, where the second stands by for the first's home and has all it is
// to have.
func pair(t *testing.T) (bucket *replicatest.Bucket, a, b *side, home string) {
	t.Helper()
	bucket, a, b, home = two(t)
	if err := a.Appoint(t.Context(), home, b.key.ID()); err != nil {
		t.Fatal(err)
	}
	keeps(t, a, b, home)
	return bucket, a, b, home
}

// sides are a pair, as one thing.
type sides struct {
	bucket *replicatest.Bucket
	a, b   *side
	home   string
}

// keeps waits until the node that stands by has what the home's teller keeps, and
// waits for the next of it by a key, which it makes once it has the last.
func keeps(t *testing.T, a, b *side, home string) {
	t.Helper()
	eventually(t, "it has what the teller keeps", func() bool {
		is, its := a.stand(home), b.stand(home)
		return is.State == store.StandbyNamed && its.State == store.StandbyStanding && its.Current() && its.KID != "" && its.Holds.Generation > 0 &&
			is.Current() && is.Holds == its.Holds && is.Covers == its.Covers && a.keyring(home) == b.keyring(home)
	}, a, b)
}

// hearsOf waits until the node that stands by has all that the home's teller keeps
// since that opening, and waits for the next of it. It is so of one look at its row: of two, the one may be from
// before it heard of the opening, and the other from after.
func hearsOf(t *testing.T, a, b *side, home string, generation int64) {
	t.Helper()
	eventually(t, "it has what the teller keeps since the opening", func() bool {
		row := b.stand(home)
		return row.Current() && row.Holds.Generation == generation && row.Covers == generation && row.KID != ""
	}, a, b)
}

// keyring is what the secret of the home's teller on this node is known by.
func (s *side) keyring(home string) string {
	return fakehome.Keyring(filepath.Join(s.root, "homes", home, "teller"))
}

// stand is the home's last standby as this node has it, or none.
func (s *side) stand(home string) (last store.Stand) {
	s.Helper()
	all, err := s.rows.Standbys()
	if err != nil {
		s.Fatal(err)
	}
	for _, one := range all {
		if one.Home == home {
			last = one
		}
	}
	return last
}

func (s *side) listed(home string) (last Listed) {
	s.Helper()
	all, err := s.Standbys.List()
	if err != nil {
		s.Fatal(err)
	}
	for _, one := range all {
		if one.Home == home {
			last = one
		}
	}
	return last
}

// state is the state that the home is in on this node, or empty where it is not.
func (s *side) state(home string) store.State {
	s.Helper()
	all, err := s.rows.Homes()
	if err != nil {
		s.Fatal(err)
	}
	for _, one := range all {
		if one.ID == home {
			return one.State
		}
	}
	return ""
}

// asks asks the home on this node what it is.
func (s *side) asks() (is fakehome.Answer, err error) {
	visit, err := s.Enter(s.Context(), host, netip.IPv6Loopback())
	if err != nil {
		return is, err
	}
	defer visit.Leave()
	request, err := http.NewRequest(http.MethodGet, "http://"+host+"/teller", nil)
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
func (s *side) is() fakehome.Answer {
	s.Helper()
	is, err := s.asks()
	if err != nil || is.Teller == nil {
		s.Fatalf("it answers %+v, %v; the node wrote down\n%s", is, err, s.log)
	}
	return is
}

// eventually waits for what is to be so, and fails the test where it never is.
func eventually(t *testing.T, what string, is func() bool, sides ...*side) {
	t.Helper()
	for until := time.Now().Add(15 * time.Second); !is(); time.Sleep(5 * time.Millisecond) {
		if time.Now().After(until) {
			for _, one := range sides {
				all, _ := one.Standbys.List()
				t.Logf("%s has %+v, and wrote down\n%s", one.root, all, one.log)
			}
			t.Fatalf("never: %s", what)
		}
	}
}

// gone fails unless there is nothing of the home on the node.
func (s *side) gone(home string) {
	s.Helper()
	if state := s.state(home); state != "" {
		s.Errorf("it is %s", state)
	}
	if _, err := os.Lstat(filepath.Join(s.root, "homes", home)); !errors.Is(err, fs.ErrNotExist) {
		s.Errorf("its folder is there: %v", err)
	}
	if _, err := s.Enter(s.Context(), host, netip.IPv6Loopback()); !errors.Is(err, homes.ErrUnknown) {
		s.Errorf("its name leads somewhere: %v", err)
	}
}

func claimKey(home string) string { return "group/homes/" + home + "/claim" }

func claimOf(t *testing.T, bucket *replicatest.Bucket, home string) replica.Claim {
	t.Helper()
	claim, err := replica.ReadClaim(bucket.Get(claimKey(home)))
	if err != nil {
		t.Fatal(err)
	}
	return claim
}

// heard is what a letter that is in the bucket, or was, says.
func heard(t *testing.T, text []byte) (is said) {
	t.Helper()
	var whole struct {
		Message struct{ Body []byte } `json:"message"`
	}
	if err := errors.Join(json.Unmarshal(text, &whole), json.Unmarshal(whole.Message.Body, &is)); err != nil {
		t.Fatalf("%s: %v", text, err)
	}
	return is
}

// changes has the home's claim be another, whoever wrote it.
func changes(t *testing.T, bucket *replicatest.Bucket, home string, change func(*replica.Claim)) {
	t.Helper()
	claim := claimOf(t, bucket, home)
	change(&claim)
	claim.Write += "0"
	text, err := json.Marshal(claim)
	if err != nil {
		t.Fatal(err)
	}
	bucket.Put(claimKey(home), text)
}

const saidAt = "group/" + replica.Standbys

// lettersIn are the keys of all that the nodes said and that is there still.
func lettersIn(bucket *replicatest.Bucket) []string {
	return slices.DeleteFunc(bucket.Keys(), func(key string) bool { return !strings.HasPrefix(key, saidAt) })
}

// holds has the bucket refuse some of what is asked of it until free is called.
func holds(bucket *replicatest.Bucket, is func(method, key string, text []byte) bool) (free func()) {
	bucket.Breaks(func(r *http.Request) int {
		text, _ := io.ReadAll(r.Body)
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
		return method == http.MethodPut && strings.HasPrefix(key, replica.Standbys) && strings.HasSuffix(key, "/"+kind)
	}
}

// tries has the node take the home over, and fails unless it does not, by a reason
// that has all of says, and leaves all as it was.
func (s *side) tries(bucket *replicatest.Bucket, home, what string, says ...string) {
	s.Helper()
	before := bucket.Get(claimKey(home))
	err := s.Standbys.TakeOver(s.Context(), home)
	for _, one := range says {
		if err == nil || !strings.Contains(err.Error(), one) {
			s.Errorf("%s: it is taken over with %v, and not for %q", what, err, one)
		}
	}
	if state := s.state(home); state != store.Standby || !bytes.Equal(bucket.Get(claimKey(home)), before) {
		s.Errorf("%s: it is %s, by %s", what, state, bucket.Get(claimKey(home)))
	}
}

// stands waits until the node has seen the home's claim stand for a while, and has
// so much more of that pass at once.
func (s *side) stands(bucket *replicatest.Bucket, home string, d time.Duration) {
	s.Helper()
	sees := func() (version string) {
		s.Standbys.mu.Lock()
		defer s.Standbys.mu.Unlock()
		for _, t := range s.under {
			if t.Home == home && t.watch.Stood() > 0 {
				version = t.watch.Version()
			}
		}
		return version
	}
	eventually(s.T, "it has seen the claim stand", func() bool {
		_, version, err := s.host.Group.(*replica.Group).Claim(s.Context(), home)
		return err == nil && sees() == version
	}, s)
	s.time.passes(d)
}

// only is the one standby that is under way on the node.
func (s *side) only() (is *under) {
	s.Standbys.mu.Lock()
	defer s.Standbys.mu.Unlock()
	for _, is = range s.under {
	}
	return is
}

func plants(t *testing.T, path, text string) {
	t.Helper()
	if err := errors.Join(os.WriteFile(path, []byte(text), 0o644), os.Chmod(path, 0o644)); err != nil {
		t.Fatal(fmt.Errorf("planting %s: %w", path, err))
	}
}
