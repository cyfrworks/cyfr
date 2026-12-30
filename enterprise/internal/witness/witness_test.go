// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package witness

import (
	"bytes"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"log/slog"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// Numbers are a mark as the contract has it.
type Numbers struct {
	Generation   int64 `json:"generation"`
	AuthorityRev int64 `json:"authority_rev"`
}

func (n *Numbers) mark() *store.Mark {
	if n == nil {
		return nil
	}
	return &store.Mark{Generation: n.Generation, AuthorityRev: n.AuthorityRev}
}

// refusal is what is no question, or no answer.
type refusal struct{ Why, Text string }

// contract is the whole of contracts/vectors/witness_wire.json. What it has and this
// does not is an error.
type contract struct {
	Comment, Version string
	Bounds           struct {
		TextBytes int `json:"text_bytes"`
		WithinMS  int `json:"within_ms"`
	}
	Asks []struct {
		Why string
		Ask struct {
			V, Home, Op string
			*Numbers
		}
		Bytes string
	}
	AsksRefused []refusal `json:"asks_refused"`
	Answers     []struct {
		Why    string
		Answer struct {
			V, Is string
			*Numbers
		}
		Bytes string
	}
	AnswersRefused []refusal `json:"answers_refused"`
	Keeps          []struct {
		Why        string
		Kept       *Numbers
		Told, Then Numbers
	}
	Answered []struct {
		Why, Op    string
		Told, Kept *Numbers
		Takes      bool
	}
}

func wire(t *testing.T) (c contract) {
	t.Helper()
	text, err := os.ReadFile("../../../contracts/vectors/witness_wire.json")
	if err != nil {
		t.Fatal(err)
	}
	read := json.NewDecoder(bytes.NewReader(text))
	read.DisallowUnknownFields()
	if err := read.Decode(&c); err != nil {
		t.Fatal(err)
	}
	return c
}

const (
	home  = "abcdefghijklmnop"
	other = "ponmlkjihgfedcba"
	// prefix is how long what says how long a text is.
	prefix = 4
)

// slow is hostd.db, whose disk takes as long as it is told to, or fails.
type slow struct {
	*store.Store
	mu    sync.Mutex
	fails error
	// holds is waited for before anything is written, and writes counts how often
	// something was.
	holds  chan struct{}
	writes atomic.Int64
}

func (s *slow) Witnessed(home string) (store.Mark, error) {
	s.mu.Lock()
	fails := s.fails
	s.mu.Unlock()
	if fails != nil {
		return store.Mark{}, fails
	}
	return s.Store.Witnessed(home)
}

func (s *slow) Witness(home string, told store.Mark) (store.Mark, error) {
	s.writes.Add(1)
	s.mu.Lock()
	holds := s.holds
	s.mu.Unlock()
	if holds != nil {
		<-holds
	}
	return s.Store.Witness(home, told)
}

// bench is a witness of two homes, each at a socket of its own.
type bench struct {
	*testing.T
	*Witness
	rows *slow
	path string
	log  *bytes.Buffer
	// user is whose homes they are: this process's own user, or, where that is root,
	// one that has nothing else.
	user int
	at   map[string]string
	ends map[string]io.Closer
}

func begins(t *testing.T) *bench {
	t.Helper()
	b := &bench{T: t, path: filepath.Join(t.TempDir(), "hostd.db"), log: new(bytes.Buffer), user: os.Geteuid(), at: map[string]string{}, ends: map[string]io.Closer{}}
	if b.user == 0 {
		b.user = 50_000
	}
	folder, err := os.MkdirTemp("", "witness.")
	if err == nil {
		err = os.Chmod(folder, 0o711)
	}
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(folder) })
	b.opens()
	for i, id := range []string{home, other} {
		row := store.Home{ID: id, Host: id + ".example", State: store.Closed, UIDCyfrd: 50_000 + 2*i, UIDTeller: 50_001 + 2*i, Folder: folder + "/" + id}
		if err := b.rows.Add(row); err != nil {
			t.Fatal(err)
		}
		b.at[id] = filepath.Join(folder, id+".sock")
		b.answers(id)
	}
	t.Cleanup(func() {
		for _, one := range b.ends {
			_ = one.Close()
		}
		if err := b.rows.Close(); err != nil {
			t.Error(err)
		}
	})
	return b
}

func (b *bench) opens() {
	b.Helper()
	rows, err := store.New(b.path)
	if err != nil {
		b.Fatal(err)
	}
	b.rows = &slow{Store: rows}
	b.Witness = &Witness{Rows: b.rows, Log: slog.New(slog.NewTextHandler(b.log, nil))}
}

func (b *bench) answers(id string) {
	b.Helper()
	end, err := b.Answer(id, b.at[id], b.user, b.user)
	if err != nil {
		b.Fatal(err)
	}
	b.ends[id] = end
}

// as does something as the user, on a thread that ends with it.
func as(user int, do func() error) error {
	done := make(chan error)
	go func() {
		if user != os.Geteuid() {
			runtime.LockOSThread() // And never unlocked, so that no other goroutine is that user.
			if _, _, errno := unix.RawSyscall(unix.SYS_SETRESUID, uintptr(user), uintptr(user), uintptr(user)); errno != 0 {
				done <- errno
				return
			}
		}
		done <- do()
	}()
	return <-done
}

// dials is a connection to the home's socket, by a process of the user's.
func (b *bench) dials(id string, user int) (conn net.Conn, err error) {
	err = as(user, func() error {
		fd, err := unix.Socket(unix.AF_UNIX, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
		if err != nil {
			return err
		}
		file := os.NewFile(uintptr(fd), "a home's")
		defer file.Close()
		if err := unix.Connect(fd, &unix.SockaddrUnix{Name: b.at[id]}); err != nil {
			return err
		}
		conn, err = net.FileConn(file)
		return err
	})
	return conn, err
}

// says is what comes back of those bytes, whole, at the home's socket.
func (b *bench) says(id string, sent []byte) []byte {
	b.Helper()
	conn, err := b.dials(id, b.user)
	if err != nil {
		b.Fatal(err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(20 * time.Second))
	if _, err := conn.Write(sent); err != nil && !errors.Is(err, syscall.EPIPE) {
		b.Fatal(err)
	}
	text, err := io.ReadAll(conn)
	if err != nil && !errors.Is(err, syscall.ECONNRESET) {
		b.Fatal(err)
	}
	return text
}

func framed(text string) []byte {
	return append(binary.BigEndian.AppendUint32(nil, uint32(len(text))), text...)
}

func reports(id string, told store.Mark) []byte {
	text, _ := json.Marshal(map[string]any{"v": version, "home": id, "op": "report", "generation": told.Generation, "authority_rev": told.AuthorityRev})
	return framed(string(text))
}

func asks(id string) []byte {
	return framed(`{"home":"` + id + `","op":"read","v":"cyfr-witness/v1"}`)
}

func (b *bench) kept(id string) store.Mark {
	b.Helper()
	is, err := b.rows.Store.Witnessed(id)
	if err != nil {
		b.Fatal(err)
	}
	return is
}

// Every question there is, as cyfrd sends it, and every one that is none.
func TestTheWireIsTheContracts(t *testing.T) {
	c := wire(t)
	if c.Version != version || c.Bounds.TextBytes != mostText || c.Bounds.WithinMS != int(answersWithin.Milliseconds()) {
		t.Errorf("it is %s with %+v", c.Version, c.Bounds)
	}
	for _, one := range c.Asks {
		sent, err := hex.DecodeString(one.Bytes)
		if err != nil {
			t.Fatal(err)
		}
		if long := binary.BigEndian.Uint32(sent); int(long) != len(sent)-prefix {
			t.Fatalf("%s: %d bytes, and it says %d", one.Why, len(sent)-prefix, long)
		}
		is, err := reads(sent[prefix:])
		if err != nil || is.home != one.Ask.Home || (is.told != nil) != (one.Ask.Op == "report") || is.told != nil && *is.told != *one.Ask.mark() {
			t.Errorf("%s: read as %+v, %v", one.Why, is, err)
		}
	}
	for _, one := range c.AsksRefused {
		if is, err := reads([]byte(one.Text)); err == nil {
			t.Errorf("%s: read as %+v", one.Why, is)
		}
	}
	for _, text := range []string{
		`{"home":"abcdefghijklmnop","op":"read","v":["cyfr-witness/v1"]}`, `{"home":"abcdefghijklmnop","op":["read","a"],"v":"cyfr-witness/v1"}`,
		`{"home":{"a":1},"op":"read","v":"cyfr-witness/v1"}`, `{"home":"abcdefghijklmnop","op":"read","v":"cyfr-witness/v1"`, `{"home":"abcdefghijklmnop","op":"read","v":"cyfr-witness/v1",}`,
		`{"HOME":"abcdefghijklmnop","op":"read","v":"cyfr-witness/v1"}`, `{"authority_rev":0,"generation":9223372036854775808,"home":"abcdefghijklmnop","op":"report","v":"cyfr-witness/v1"}`,
	} {
		if is, err := reads([]byte(text)); err == nil {
			t.Errorf("%s: read as %+v", text, is)
		}
	}
	said := map[string]bool{}
	for _, one := range c.Answers {
		var mark store.Mark
		if one.Answer.Numbers != nil {
			mark = *one.Answer.mark()
		}
		if is := hex.EncodeToString(answered(one.Answer.Is, mark)); is != one.Bytes {
			t.Errorf("%s: written as %s", one.Why, is)
		}
		said[one.Answer.Is] = true
	}
	for _, one := range []string{kept, nothing, refused, unknown} {
		if !said[one] {
			t.Errorf("the contract has no answer that is %s", one)
		}
	}
	// What is no answer is what none of these is.
	for _, one := range c.AnswersRefused {
		for is := range said {
			if text := answered(is, store.Mark{Generation: 7, AuthorityRev: 42}); string(text[prefix:]) == one.Text {
				t.Errorf("%s: it is answered", one.Why)
			}
		}
	}
}

// The same at a home's socket: each question is answered by what is on the disk, and
// what is none by nothing, after which the next is answered as any.
func TestAHomeIsAnsweredAtItsSocket(t *testing.T) {
	t.Parallel()
	c, b := wire(t), begins(t)
	if said := b.says(home, asks(home)); !bytes.Equal(said, answered(nothing, store.Mark{})) {
		t.Errorf("nobody told of any opening, and it says %q", said)
	}
	for _, one := range c.Asks {
		sent, _ := hex.DecodeString(one.Bytes)
		want := b.kept(home)
		if told := one.Ask.mark(); one.Ask.Numbers != nil {
			want = store.Mark{Generation: max(want.Generation, told.Generation), AuthorityRev: max(want.AuthorityRev, told.AuthorityRev)}
		}
		says := answered(kept, want)
		if want.Generation == 0 {
			says = answered(nothing, store.Mark{})
		}
		if said := b.says(home, sent); !bytes.Equal(said, says) || b.kept(home) != want {
			t.Errorf("%s: it says %q, and has %+v", one.Why, said, b.kept(home))
		}
	}
	had := b.kept(home)
	for _, one := range c.AsksRefused {
		if said := b.says(home, framed(one.Text)); len(said) != 0 || b.kept(home) != had {
			t.Errorf("%s: it says %q, and has %+v", one.Why, said, b.kept(home))
		}
	}
	// One that is longer than any, whether or not it is there, and one that is as long
	// as one may be.
	long := func(bytes int) string {
		return `{"home":"` + home + `","op":"read","v":"cyfr-witness/v1"` + strings.Repeat(" ", bytes-len(asks(home))+prefix) + "}"
	}
	for what, sent := range map[string][]byte{
		"one byte too many": framed(long(mostText + 1)), "a length alone": {0xff, 0xff, 0xff, 0xff}, "half a length": {0, 0},
	} {
		conn, err := b.dials(home, b.user)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = conn.Write(sent)
		_ = conn.(*net.UnixConn).CloseWrite()
		_ = conn.SetReadDeadline(time.Now().Add(20 * time.Second))
		if said, err := io.ReadAll(conn); len(said) != 0 || errors.Is(err, os.ErrDeadlineExceeded) {
			t.Errorf("%s: it says %q, %v", what, said, err)
		}
		conn.Close()
	}
	if said := b.says(home, framed(long(mostText))); !bytes.Equal(said, answered(kept, had)) {
		t.Errorf("the longest there is: it says %q", said)
	}
	if b.log.Len() != 0 {
		t.Errorf("it wrote down\n%s", b.log)
	}
}

// Of each number the greater is kept, whichever comes when, and is there after
// hostd.db is opened again.
func TestNeitherNumberEverGoesDown(t *testing.T) {
	t.Parallel()
	for _, one := range wire(t).Keeps {
		t.Run(one.Why, func(t *testing.T) {
			t.Parallel()
			b := begins(t)
			if one.Kept != nil {
				if _, err := b.Keep(home, *one.Kept.mark()); err != nil {
					t.Fatal(err)
				}
			}
			then := *one.Then.mark()
			if said := b.says(home, reports(home, *one.Told.mark())); !bytes.Equal(said, answered(kept, then)) {
				t.Errorf("it says %q", said)
			}
			if err := b.rows.Close(); err != nil {
				t.Fatal(err)
			}
			b.ends[home].Close()
			b.ends[other].Close()
			b.opens()
			b.answers(home)
			b.answers(other)
			if said := b.says(home, asks(home)); !bytes.Equal(said, answered(kept, then)) {
				t.Errorf("once it is opened again it says %q", said)
			}
			if is := b.kept(other); is != (store.Mark{}) {
				t.Errorf("another home has %+v", is)
			}
		})
	}
}

// What a home takes for an answer to what it told is what is said here: numbers that
// are no less.
func TestWhatIsSaidIsTakenForAnAnswer(t *testing.T) {
	for _, one := range wire(t).Answered {
		has := store.Mark{}
		if one.Kept != nil {
			has = *one.Kept.mark()
		}
		takes := one.Op == "read" || has.Covers(*one.Told.mark())
		if takes != one.Takes {
			t.Errorf("%s: %v", one.Why, takes)
		}
	}
}

// A home reads and changes nothing of another's, neither at its own socket nor at
// the other's.
func TestAHomeIsToldNothingOfAnother(t *testing.T) {
	t.Parallel()
	b := begins(t)
	if _, err := b.Keep(other, store.Mark{Generation: 3, AuthorityRev: 9}); err != nil {
		t.Fatal(err)
	}
	for _, sent := range [][]byte{asks(other), reports(other, store.Mark{Generation: 8, AuthorityRev: 8}), asks("aaaaaaaaaaaaaaaa")} {
		if said := b.says(home, sent); !bytes.Equal(said, answered(refused, store.Mark{})) {
			t.Errorf("%q is answered with %q", sent, said)
		}
	}
	if is, its := b.kept(home), b.kept(other); is != (store.Mark{}) || its != (store.Mark{Generation: 3, AuthorityRev: 9}) {
		t.Errorf("it has %+v, and the other %+v", is, its)
	}
}

// The socket is the home's user's, who alone connects, and nobody else is answered
// that may: not root, and not the home's own teller. As anybody but root there is
// nobody else to be.
func TestNobodyButTheHomesUserIsAnswered(t *testing.T) {
	t.Parallel()
	b := begins(t)
	about, err := os.Lstat(b.at[home])
	if err != nil {
		t.Fatal(err)
	}
	if is := about.Sys().(*syscall.Stat_t); about.Mode() != fs.ModeSocket|0o600 || int(is.Uid) != b.user || int(is.Gid) != b.user {
		t.Errorf("it is %v, of user %d and group %d", about.Mode(), is.Uid, is.Gid)
	}
	if _, err := b.Answer(home, b.at[home], 0, 0); !errors.Is(err, errRoot) {
		t.Errorf("a home that is root's: %v", err)
	}
	if os.Geteuid() != 0 {
		t.Skip("only root is another user too")
	}
	if _, err := b.dials(home, b.user+1); !errors.Is(err, unix.EACCES) {
		t.Errorf("its teller connects: %v", err)
	}
	// One who could, as whoever opens the folder's modes does.
	if err := os.Chmod(b.at[home], 0o666); err != nil {
		t.Fatal(err)
	}
	for _, user := range []int{0, b.user + 1} {
		conn, err := b.dials(home, user)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = conn.Write(reports(home, store.Mark{Generation: 5, AuthorityRev: 5}))
		_ = conn.SetReadDeadline(time.Now().Add(20 * time.Second))
		if said, err := io.ReadAll(conn); len(said) != 0 || errors.Is(err, os.ErrDeadlineExceeded) {
			t.Errorf("user %d is answered with %q, %v", user, said, err)
		}
		conn.Close()
	}
	if is := b.kept(home); is != (store.Mark{}) {
		t.Errorf("it has %+v", is)
	}
}

// Nothing is said to be kept before it is on the disk. Where that takes longer than a
// home waits, or fails, it is said that it is not known.
func TestWhatIsNotOnTheDiskIsNotSaidToBe(t *testing.T) {
	t.Parallel()
	b := begins(t)
	hold := make(chan struct{})
	release := sync.OnceFunc(func() { close(hold) })
	defer release()
	b.rows.mu.Lock()
	b.rows.holds = hold
	b.rows.mu.Unlock()
	told := store.Mark{Generation: 2, AuthorityRev: 1}
	began := time.Now()
	if said := b.says(home, reports(home, told)); !bytes.Equal(said, answered(unknown, store.Mark{})) {
		t.Errorf("while it is written, it says %q", said)
	}
	if took := time.Since(began); took < answersWithin || took > answersWithin+writesWithin {
		t.Errorf("it is answered after %s", took)
	}
	release()
	if said := b.says(home, reports(home, told)); !bytes.Equal(said, answered(kept, told)) {
		t.Errorf("once it is, it says %q", said)
	}
	// A timed-out report can still finish after a retry succeeds. Drain it before
	// simulating a disk outage so only failed requests reach the new socket.
	if err := b.ends[home].Close(); err != nil {
		t.Fatal(err)
	}
	b.answers(home)
	b.rows.mu.Lock()
	b.rows.fails = errors.New("the disk is gone")
	b.rows.mu.Unlock()
	for range 3 {
		for _, sent := range [][]byte{asks(home), reports(home, store.Mark{Generation: 3})} {
			if said := b.says(home, sent); !bytes.Equal(said, answered(unknown, store.Mark{})) {
				t.Errorf("with no disk, it says %q", said)
			}
		}
	}
	b.ends[home].Close()
	if log := b.log.String(); strings.Count(log, "the disk is gone") != 1 || strings.Contains(log, "generation") {
		t.Errorf("it wrote down\n%s", log)
	}
}

// A home that comes further all the time has that written down no more than so
// often, and is answered in time all the same. One that says the same again has
// nothing written.
func TestAHomeDoesNotKeepTheDiskBusy(t *testing.T) {
	t.Parallel()
	b := begins(t)
	began, last := time.Now(), store.Mark{Generation: 1}
	for ; time.Since(began) < 2500*time.Millisecond; last.AuthorityRev++ {
		if said := b.says(home, reports(home, last)); !bytes.Equal(said, answered(kept, last)) {
			t.Fatalf("it says %q", said)
		}
	}
	took := time.Since(began)
	if wrote := b.rows.writes.Load(); wrote < ahead || wrote > ahead+int64(took/each)+1 {
		t.Errorf("it was written %d times in %s", wrote, took)
	}
	last.AuthorityRev--
	wrote := b.rows.writes.Load()
	for range 50 {
		b.says(home, reports(home, last))
	}
	if now := b.rows.writes.Load(); now != wrote {
		t.Errorf("the same is written %d times", now-wrote)
	}
}

// Whoever waits hears of a home that comes further, and of no other.
func TestWhoWaitsHearsThatAHomeCameFurther(t *testing.T) {
	t.Parallel()
	b := begins(t)
	is, others := b.Rises(home), b.Rises(other)
	b.says(home, reports(home, store.Mark{Generation: 1}))
	select {
	case <-is:
	default:
		t.Error("it is not heard of by the time that it is answered")
	}
	next := b.Rises(home)
	b.says(home, reports(home, store.Mark{Generation: 1}))
	b.says(home, asks(home))
	select {
	case <-next:
		t.Error("the same is news")
	case <-others:
		t.Error("another home came further")
	default:
	}
}

// Whoever is at the socket as it is closed is let go, and it is closed in no longer
// than that takes. Nothing is written down of the home after.
func TestTheSocketClosesWhoeverIsAtIt(t *testing.T) {
	t.Parallel()
	b := begins(t)
	conn, err := b.dials(home, b.user)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	began := time.Now()
	if err := b.ends[home].Close(); err != nil {
		t.Error(err)
	}
	if took := time.Since(began); took > answersWithin/2 {
		t.Errorf("it took %s", took)
	}
	_ = conn.SetReadDeadline(time.Now().Add(time.Second))
	if _, err := conn.Read(make([]byte, 1)); err == nil || errors.Is(err, os.ErrDeadlineExceeded) {
		t.Errorf("it waits still: %v", err)
	}
	if _, err := b.dials(home, b.user); err == nil {
		t.Error("somebody connects")
	}
	// It may be there again at once, at the same place.
	b.answers(home)
	if said := b.says(home, asks(home)); !bytes.Equal(said, answered(nothing, store.Mark{})) {
		t.Errorf("it says %q", said)
	}
}
