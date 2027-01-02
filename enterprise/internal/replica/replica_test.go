// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package replica_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"testing/synctest"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homesock"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
)

const (
	home, other = "abcdefghijklmnop", "ponmlkjihgfedcba"
	node        = "0123456789abcdef0123456789abcdef"
)

// question and answer are cases of the vector: what is said, and as which
// bytes.
type said struct {
	Why, Head, Body, Bytes string
}

type vector struct {
	Comment string
	Bounds  struct {
		HeadBytes   int   `json:"head_bytes"`
		KeyBytes    int   `json:"key_bytes"`
		ListBytes   int   `json:"list_bytes"`
		SmallMS     int64 `json:"small_ms"`
		BodyMS      int64 `json:"body_ms"`
		BodyMSOfMiB int64 `json:"body_ms_each_mib"`
	}
	Holds struct {
		StopsMS int64 `json:"stops_ms"`
		LeaseMS int64 `json:"lease_ms"`
	}
	Asks        []said
	AsksRefused []said `json:"asks_refused"`
	Answers     []said
	Keys        []struct {
		Key string
		Is  bool
	}
	Storage []struct {
		Why, Op string
		Status  int
		Is      replica.Is
	}
	Claims        []struct{ Why, Text string }
	ClaimsRefused []struct{ Why, Text string } `json:"claims_refused"`
	Rights        json.RawMessage
	// A home alone reads these, and what is relayed of them is not read.
	Segments        json.RawMessage
	SegmentsRefused json.RawMessage `json:"segments_refused"`
	Pieces          json.RawMessage
}

func read(t *testing.T) (v vector) {
	t.Helper()
	text, err := os.ReadFile("../../../contracts/vectors/replica_wire.json")
	if err != nil {
		t.Fatal(err)
	}
	from := json.NewDecoder(bytes.NewReader(text))
	from.DisallowUnknownFields()
	if err := from.Decode(&v); err != nil {
		t.Fatal(err)
	}
	return v
}

func storageOf(b *replicatest.Bucket, t *testing.T) *replica.S3 {
	t.Helper()
	path := filepath.Join(t.TempDir(), "key")
	if err := os.WriteFile(path, []byte(replicatest.KeyFile()), 0o600); err != nil {
		t.Fatal(err)
	}
	key, err := replica.ReadKey(path)
	if err != nil {
		t.Fatal(err)
	}
	return &replica.S3{Bucket: replicatest.Name, Region: replicatest.Region, Endpoint: b.URL, Key: key, Client: replica.NewClient(), Now: time.Now}
}

func groupOf(b *replicatest.Bucket, t *testing.T) *replica.Group {
	return &replica.Group{Storage: storageOf(b, t), Node: node, Prefix: "group/", Log: slog.New(slog.DiscardHandler)}
}

// relays is the socket of a home, relayed for the test.
func relays(t *testing.T, group *replica.Group, of string) string {
	t.Helper()
	// A socket's path is short, and a test's folder may not be.
	folder, err := os.MkdirTemp("", "relay.")
	if err != nil {
		t.Fatal(err)
	}
	socket := filepath.Join(folder, "replica.sock")
	relay, err := group.Relay(of, socket, os.Geteuid(), os.Getegid())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := errors.Join(relay.Close(), os.RemoveAll(folder)); err != nil {
			t.Error(err)
		}
	})
	return socket
}

// asks says the bytes at the socket, and is the answer's head and body, or how
// it ended without one.
func asks(t *testing.T, socket string, bytes []byte) (head, body string, err error) {
	t.Helper()
	conn, err := net.Dial("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(20 * time.Second))
	if _, err := conn.Write(bytes); err != nil {
		return "", "", err
	}
	text, size, err := homesock.Read(conn, 4096)
	if err != nil {
		return "", "", err
	}
	whole, err := io.ReadAll(conn)
	if err == nil && int64(len(whole)) != size {
		err = fmt.Errorf("a body of %d bytes and not %d", len(whole), size)
	}
	return string(text), string(whole), err
}

func framed(head, body string) []byte {
	var out bytes.Buffer
	_ = homesock.Write(&out, []byte(head), strings.NewReader(body), int64(len(body)))
	return out.Bytes()
}

// What every question comes to, one after another, of a storage that is as the
// ones before left it.
func TestAHomeIsAnsweredAsTheVectorHasIt(t *testing.T) {
	v := read(t)
	bucket := replicatest.New(t)
	socket := relays(t, groupOf(bucket, t), home)
	bytesOf := func(one said) []byte {
		t.Helper()
		text, err := hex.DecodeString(one.Bytes)
		if err != nil || !bytes.Equal(text, framed(one.Head, one.Body)) {
			t.Fatalf("%s: its bytes are not what it says: %v", one.Why, err)
		}
		return text
	}
	for _, one := range v.Answers {
		bytesOf(one)
	}
	etag := func(text string) string { return bucket.Put("elsewhere", []byte(text)) }
	want := map[string][2]string{
		"the claim is asked for":               {`{"is":"missing"}`},
		"the first claim there is":             {`{"is":"done","version":"` + strings.ReplaceAll(etag("{}"), `"`, `\"`) + `"}`},
		"the claim, in the place of a version": {`{"is":"unmet"}`},
		"a segment, once":                      {`{"is":"done","version":"` + strings.ReplaceAll(etag("a segment"), `"`, `\"`) + `"}`},
		"a blob, whatever is there":            {`{"is":"done","version":"` + strings.ReplaceAll(etag("a blob"), `"`, `\"`) + `"}`},
		"nothing at all":                       {`{"is":"done","version":"` + strings.ReplaceAll(etag(""), `"`, `\"`) + `"}`},
		"a piece of a copy goes":               {`{"is":"done"}`},
		"the segments there are":               {`{"is":"done"}`, `{"keys":[{"key":"log/0000000000000003/000000000000002a","age_s":0}],"more":false}`},
		"those after one":                      {`{"is":"done"}`, `{"keys":[],"more":false}`},
	}
	for _, one := range v.Asks {
		head, body, err := asks(t, socket, bytesOf(one))
		wanted, there := want[one.Why]
		if err != nil || !there || head != wanted[0] || body != wanted[1] {
			t.Errorf("%s: %s, %s, %v", one.Why, head, body, err)
		}
	}
	if len(v.Asks) != len(want) {
		t.Errorf("the vector has %d questions", len(v.Asks))
	}
	// Each is under what is the home's own, and nothing is anywhere else.
	for _, key := range bucket.Keys() {
		if key != "elsewhere" && !strings.HasPrefix(key, "group/homes/"+home+"/") {
			t.Errorf("there is a %s", key)
		}
	}
	before := bucket.Keys()
	for _, one := range v.AsksRefused {
		if head, body, err := asks(t, socket, framed(one.Head, one.Body)); err == nil {
			t.Errorf("%s: it is answered %s, %s", one.Why, head, body)
		}
	}
	long := `{"key":"claim","op":"get"}` + strings.Repeat(" ", v.Bounds.HeadBytes)
	if _, _, err := asks(t, socket, framed(long[:v.Bounds.HeadBytes], "")); err != nil {
		t.Errorf("a head as long as one may be: %v", err)
	}
	if _, _, err := asks(t, socket, framed(long[:v.Bounds.HeadBytes+1], "")); err == nil {
		t.Error("a longer one is answered")
	}
	for _, one := range v.Keys {
		text, _ := json.Marshal(map[string]string{"op": "get", "key": one.Key})
		if _, _, err := asks(t, socket, framed(string(text), "")); (err == nil) != one.Is {
			t.Errorf("%q is a key: %v", one.Key, !one.Is)
		}
	}
	if after := bucket.Keys(); !slices.Equal(before, after) {
		t.Errorf("there is %q after, and there was %q", after, before)
	}
}

// A home reaches what is its own and nothing else, whatever it says, and
// another reaches nothing of it: each at its own socket, which another user is
// not answered at.
func TestAHomeReachesNothingOfAnothers(t *testing.T) {
	bucket := replicatest.New(t)
	group := groupOf(bucket, t)
	bucket.Put("group/homes/"+other+"/claim", []byte("another's"))
	socket := relays(t, group, home)
	for _, key := range []string{"claim", "log/../../" + other + "/claim", "../" + other + "/claim", "/group/homes/" + other + "/claim", "log/%2e%2e/%2e%2e/" + other + "/claim"} {
		for _, op := range []string{"get", "delete"} {
			head, body, _ := asks(t, socket, framed(fmt.Sprintf(`{"key":%q,"op":%q}`, key, op), ""))
			if strings.Contains(head+body, "another's") {
				t.Errorf("%s %s: %s", op, key, body)
			}
		}
	}
	if head, body, err := asks(t, socket, framed(`{"op":"list","under":"log/"}`, "")); err != nil || body != `{"keys":[],"more":false}` {
		t.Errorf("a list: %s, %s, %v", head, body, err)
	}
	if text := bucket.Get("group/homes/" + other + "/claim"); string(text) != "another's" {
		t.Errorf("it is %q", text)
	}
	if about, err := os.Stat(socket); err != nil || about.Mode().Perm() != 0o600 {
		t.Errorf("the socket is %v, %v", about.Mode(), err)
	}
}

// Whoever is at the other end is asked of the kernel each time, whatever the
// socket's mode lets in.
func TestAnotherUserIsNotAnswered(t *testing.T) {
	path := filepath.Join(t.TempDir(), "s")
	var answered atomic.Int32
	open := func(user int) *homesock.Socket {
		// Not root, this user cannot give it away: so the one it is for is said
		// to be another, and it is this user's.
		socket, err := homesock.Open(path, user, os.Getegid(), 1, func(_ context.Context, conn net.Conn) {
			answered.Add(1)
			_, _ = io.WriteString(conn, "hello")
		})
		if err != nil {
			t.Fatal(err)
		}
		return socket
	}
	hears := func() string {
		conn, err := net.Dial("unix", path)
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
		text, _ := io.ReadAll(conn)
		return string(text)
	}
	own := open(os.Geteuid())
	if heard := hears(); heard != "hello" {
		t.Errorf("its own user hears %q", heard)
	}
	if err := own.Close(); err != nil {
		t.Error(err)
	}
	if os.Geteuid() == 0 {
		// Root reaches every socket there is, and is no home.
		theirs := open(12345)
		defer theirs.Close()
		if heard := hears(); heard != "" || answered.Load() != 1 {
			t.Errorf("another hears %q", heard)
		}
	} else if _, err := homesock.Open(path, os.Geteuid()+1, os.Getegid(), 1, nil); err == nil {
		t.Error("it is given to another user by one who may not")
	}
}

func TestWhatAStatusSays(t *testing.T) {
	v := read(t)
	bucket := replicatest.New(t)
	storage := storageOf(bucket, t)
	for _, one := range v.Storage {
		bucket.Put("log/1", []byte("text"))
		bucket.Breaks(func(*http.Request) int { return one.Status })
		if one.Status == http.StatusOK {
			bucket.Breaks(nil)
		}
		var is replica.Is
		switch one.Op {
		case "get":
			var body io.ReadCloser
			if is, _, body, _ = storage.Get(t.Context(), "log/1"); body != nil {
				body.Close()
			}
		case "put":
			is, _ = storage.Put(t.Context(), "log/1", body("text"), replica.If{})
		case "delete":
			is = storage.Delete(t.Context(), "log/1")
		}
		if is != one.Is {
			t.Errorf("%s: %d is %s and not %s", one.Why, one.Status, is, one.Is)
		}
	}
	bucket.Breaks(nil)
	// A body that is not what it is said to be is not taken, and nor is a
	// request that another key signs.
	wrong := body("text")
	wrong.Reader = strings.NewReader("tixt")
	if is, _ := storage.Put(t.Context(), "log/2", wrong, replica.If{}); is != replica.Refused {
		t.Errorf("another body: %s", is)
	}
	storage.Region = "eu-test-2"
	if is, _ := storage.Put(t.Context(), "log/2", body("text"), replica.If{}); is != replica.Refused {
		t.Errorf("another region's key: %s", is)
	}
	if text := bucket.Get("log/2"); text != nil {
		t.Errorf("there is %q", text)
	}
	storage.Endpoint = "http://127.0.0.1:1"
	if is, _ := storage.Put(t.Context(), "log/2", body("text"), replica.If{}); is != replica.Unknown {
		t.Errorf("nobody there: %s", is)
	}
}

func body(text string) replica.Body {
	of := sha256.Sum256([]byte(text))
	return replica.Body{Reader: strings.NewReader(text), Size: int64(len(text)), Digest: hex.EncodeToString(of[:])}
}

// A storage that takes a write whatever has to be so for it is found out, and
// no home is relayed to it: two nodes would have one home by it.
func TestAStorageThatHoldsNoWriteToItsConditionIsRefused(t *testing.T) {
	for _, ignores := range []string{"", "If-Match", "If-None-Match", replicatest.AnyVersion} {
		bucket := replicatest.New(t)
		bucket.Ignores(ignores)
		group := groupOf(bucket, t)
		err := group.Ready(t.Context())
		if ignores == "" && err != nil || ignores != "" && !errors.Is(err, replica.ErrUnheld) {
			t.Errorf("one that ignores %q: %v", ignores, err)
		}
		// Nothing of it stays.
		if keys := bucket.Keys(); len(keys) != 0 {
			t.Errorf("one that ignores %q has %q", ignores, keys)
		}
		if ignores == "" {
			continue
		}
		bucket.Ignores("") // Which is not asked again.
		head, _, err := asks(t, relays(t, group, home), framed(`{"key":"claim","op":"get"}`, ""))
		if head != `{"is":"refused"}` || err != nil {
			t.Errorf("a home hears %s, %v", head, err)
		}
	}
	// One that did not answer is asked until it does.
	bucket := replicatest.New(t)
	group := groupOf(bucket, t)
	socket := relays(t, group, home)
	bucket.Breaks(func(*http.Request) int { return http.StatusServiceUnavailable })
	if err := group.Ready(t.Context()); !errors.Is(err, replica.ErrSilent) {
		t.Errorf("one that is down: %v", err)
	}
	if head, _, err := asks(t, socket, framed(`{"key":"claim","op":"get"}`, "")); head != `{"is":"unknown"}` || err != nil {
		t.Errorf("a home hears %s, %v", head, err)
	}
	bucket.Breaks(nil)
	if head, _, err := asks(t, socket, framed(`{"key":"claim","op":"get"}`, "")); head != `{"is":"missing"}` || err != nil {
		t.Errorf("a home hears %s, %v", head, err)
	}
	bucket.Breaks(func(*http.Request) int { return http.StatusForbidden })
	if err := groupOf(bucket, t).Ready(t.Context()); err == nil || errors.Is(err, replica.ErrSilent) || errors.Is(err, replica.ErrUnheld) {
		t.Errorf("one that knows no such key: %v", err)
	}
}

// Of many who write the same key at once in the place of one version one is
// the next.
func TestOfManyWritesAtOnceOneIsTheNext(t *testing.T) {
	bucket := replicatest.New(t)
	group := groupOf(bucket, t)
	if err := group.Ready(t.Context()); err != nil {
		t.Fatal(err)
	}
	sockets := []string{relays(t, group, home), relays(t, groupOf(bucket, t), home)}
	version := `"absent"`
	for round := range 5 {
		var all sync.WaitGroup
		var won atomic.Int32
		var next atomic.Value
		for i := range 8 {
			all.Go(func() {
				text := fmt.Sprintf("%d by %d", round, i)
				of := sha256.Sum256([]byte(text))
				when := version
				if round > 0 {
					when = `{"is":` + version + `}`
				}
				head, _, err := asks(t, sockets[i%2], framed(fmt.Sprintf(`{"if":%s,"key":"claim","op":"put","sha256":"%x"}`, when, of), text))
				var answer struct{ Is, Version string }
				if err := errors.Join(err, json.Unmarshal([]byte(head), &answer)); err != nil {
					t.Error(err)
				}
				if answer.Is == "done" {
					won.Add(1)
					quoted, _ := json.Marshal(answer.Version)
					next.Store(string(quoted))
				} else if answer.Is != "unmet" {
					t.Errorf("one is %s", head)
				}
			})
		}
		all.Wait()
		if won.Load() != 1 {
			t.Fatalf("%d of them are the next", won.Load())
		}
		version = next.Load().(string)
	}
}

// The storage may answer before it has read what it is sent, and reads no more
// of it. The home is answered once it has said all of it, and nobody else reads
// from it by then.
func TestAnAnswerMayComeBeforeAllOfTheBodyIsRead(t *testing.T) {
	bucket := replicatest.New(t)
	group := groupOf(bucket, t)
	if err := group.Ready(t.Context()); err != nil {
		t.Fatal(err)
	}
	socket := relays(t, group, home)
	bucket.Breaks(func(*http.Request) int { return http.StatusPreconditionFailed })
	text := strings.Repeat("0123456789abcdef", 1<<18) // 4 MiB
	of := sha256.Sum256([]byte(text))
	put := fmt.Sprintf(`{"if":"absent","key":"log/a","op":"put","sha256":"%x"}`, of)
	for range 20 {
		if head, _, err := asks(t, socket, framed(put, text)); err != nil || head != `{"is":"unmet"}` {
			t.Fatalf("%s, %v", head, err)
		}
	}
	// And whoever asked has it read no more once they are answered.
	var ended atomic.Bool
	body := body(text)
	body.Reader = io.MultiReader(strings.NewReader(text), reader(func([]byte) (int, error) {
		if ended.Load() {
			t.Error("it is read on")
		}
		return 0, io.EOF
	}))
	if is, _ := storageOf(bucket, t).Put(t.Context(), "log/a", body, replica.If{}); is != replica.Unmet {
		t.Errorf("it is %s", is)
	}
	ended.Store(true)
}

// The same of a storage that is spoken to by HTTP/2: whoever sends the body
// there reads on for a while after it was answered, also once it is closed.
func TestNobodyReadsTheBodyOnceItIsAnswered(t *testing.T) {
	bucket := replicatest.New(t)
	server := httptest.NewUnstartedServer(bucket)
	server.EnableHTTP2 = true
	server.StartTLS()
	t.Cleanup(server.Close)
	bucket.Breaks(func(r *http.Request) int {
		if r.ProtoMajor != 2 {
			t.Errorf("it is asked by %s", r.Proto)
		}
		return http.StatusPreconditionFailed
	})
	storage := storageOf(bucket, t)
	storage.Endpoint, storage.Client = server.URL, server.Client()
	text := strings.Repeat("0123456789abcdef", 1<<18) // 4 MiB
	for range 20 {
		var reading, ended atomic.Bool
		body := body(text)
		from := body.Reader
		body.Reader = reader(func(into []byte) (int, error) {
			if reading.Swap(true) || ended.Load() {
				t.Error("two read it at once, or one does after it was answered")
			}
			defer reading.Store(false)
			time.Sleep(time.Millisecond)
			return from.Read(into)
		})
		is, _ := storage.Put(t.Context(), "log/a", body, replica.If{Absent: true})
		if ended.Store(true); is != replica.Unmet || reading.Load() {
			t.Fatalf("it is %s, and read on: %v", is, reading.Load())
		}
	}
	// And as a home asks, which is read to its end then by whoever answers it.
	group := groupOf(bucket, t)
	bucket.Breaks(nil)
	if err := group.Ready(t.Context()); err != nil {
		t.Fatal(err)
	}
	bucket.Breaks(func(*http.Request) int { return http.StatusPreconditionFailed })
	group.Storage = storage
	socket := relays(t, group, home)
	of := sha256.Sum256([]byte(text))
	put := fmt.Sprintf(`{"if":"absent","key":"log/a","op":"put","sha256":"%x"}`, of)
	for range 20 {
		if head, _, err := asks(t, socket, framed(put, text)); err != nil || head != `{"is":"unmet"}` {
			t.Fatalf("%s, %v", head, err)
		}
	}
}

type reader func([]byte) (int, error)

func (r reader) Read(into []byte) (int, error) { return r(into) }

// stalled is a storage that never answers, but for what is asked of its answers
// by now: each is waited for as long as whoever asked says.
type stalled struct {
	replica.Storage
	puts    replica.Is
	deletes atomic.Int32
}

func (s *stalled) Put(context.Context, string, replica.Body, replica.If) (replica.Is, string) {
	return s.puts, ""
}

func (s *stalled) Delete(ctx context.Context, _ string) replica.Is {
	s.deletes.Add(1)
	<-ctx.Done()
	return replica.Unknown
}

// What was tried is cleaned up after, for a while and no longer. What was refused left
// nothing.
func TestAStorageThatStallsIsNotWaitedForForEver(t *testing.T) {
	for puts, deletes := range map[replica.Is]int32{replica.Unknown: 1, replica.Refused: 0} {
		synctest.Test(t, func(t *testing.T) {
			storage := &stalled{puts: puts}
			group := &replica.Group{Storage: storage, Node: node, Log: slog.New(slog.DiscardHandler)}
			began := time.Now()
			if err := group.Ready(t.Context()); err == nil {
				t.Error("it is ready")
			}
			if took := time.Since(began); took > 10*time.Second || storage.deletes.Load() != deletes {
				t.Errorf("%s: it took %s, and %d deletions", puts, took, storage.deletes.Load())
			}
		})
	}
}

// mute is a storage that takes what it is asked and answers nothing, until it is to.
type mute struct {
	replica.Storage
	speaks atomic.Bool
	// puts are the writes that it was asked for, and waits those that wait still.
	puts, waits atomic.Int32
}

func (m *mute) Put(ctx context.Context, key string, body replica.Body, when replica.If) (replica.Is, string) {
	m.puts.Add(1)
	if m.speaks.Load() {
		return m.Storage.Put(ctx, key, body, when)
	}
	m.waits.Add(1)
	defer m.waits.Add(-1)
	<-ctx.Done()
	return replica.Unknown, ""
}

func (m *mute) Delete(ctx context.Context, key string) replica.Is {
	if m.speaks.Load() {
		return m.Storage.Delete(ctx, key)
	}
	<-ctx.Done()
	return replica.Unknown
}

// Whoever waits for a storage that is silent waits as long as they have themselves, and
// for nobody else: it is asked once for all of them, for as long as one is there.
func TestManyWaitForASilentStorageEachAsLongAsItHas(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		storage := new(mute)
		group := &replica.Group{Storage: storage, Node: node, Log: slog.New(slog.DiscardHandler)}
		began := time.Now()
		var all sync.WaitGroup
		for _, has := range []time.Duration{3 * time.Second, time.Second, 2 * time.Second, 0, time.Second} {
			all.Go(func() {
				ctx, done := context.WithTimeout(t.Context(), has)
				defer done()
				if err := group.Ready(ctx); !errors.Is(err, replica.ErrSilent) || !errors.Is(err, context.DeadlineExceeded) {
					t.Errorf("whoever has %s is answered %v", has, err)
				}
				if took := time.Since(began); took != has {
					t.Errorf("whoever has %s waits %s", has, took)
				}
			})
		}
		time.Sleep(2500 * time.Millisecond)
		if asked, waits := storage.puts.Load(), storage.waits.Load(); asked != 1 || waits != 1 {
			t.Errorf("it was asked %d times, and is still %d times", asked, waits)
		}
		all.Wait()
		synctest.Wait()
		if waits := storage.waits.Load(); waits != 0 {
			t.Error("it is asked for nobody")
		}
		// Whoever is gone already has nothing asked.
		gone, done := context.WithCancel(t.Context())
		done()
		asked := storage.puts.Load()
		if err := group.Ready(gone); !errors.Is(err, context.Canceled) || time.Since(began) != 3*time.Second {
			t.Errorf("it is answered %v after %s", err, time.Since(began))
		}
		synctest.Wait()
		if storage.puts.Load() != asked {
			t.Error("it is asked for one that is gone")
		}
		// Nobody waits longer than one that was given up takes to clean up, and one of its own.
		began = time.Now()
		if err := group.Ready(t.Context()); !errors.Is(err, replica.ErrSilent) || time.Since(began) > 20*time.Second {
			t.Errorf("it is answered %v after %s", err, time.Since(began))
		}
	})
}

// unheldOnce is a storage that takes whatever it is sent, whatever is to be so for it, as it is
// tried first, and holds every condition from then on. What was tried first is not cleaned up
// after before it is told to.
type unheldOnce struct {
	replica.Storage
	tries  atomic.Int32
	cleans chan struct{}
}

func (u *unheldOnce) Put(_ context.Context, key string, body replica.Body, _ replica.If) (replica.Is, string) {
	switch text, _ := io.ReadAll(body); {
	case string(text) == "first":
		u.tries.Add(1)
		return replica.Done, "v1"
	case string(text) == "second":
		return replica.Done, "v2"
	case u.tries.Load() == 1:
		return replica.Done, "wrong"
	case strings.HasSuffix(key, "-gone"):
		return replica.Missing, ""
	}
	return replica.Unmet, ""
}

func (u *unheldOnce) Get(context.Context, string) (replica.Is, string, io.ReadCloser, int64) {
	return replica.Done, "v2", io.NopCloser(strings.NewReader("second")), 6
}

func (u *unheldOnce) Delete(ctx context.Context, _ string) replica.Is {
	select {
	case <-u.cleans:
		return replica.Done
	case <-ctx.Done():
		return replica.Unknown
	}
}

// That a storage holds no condition is so for whoever asks from then on, though everybody
// who waited had gone before it was said: nobody is let to it by another trial meanwhile.
func TestThatNoConditionIsHeldIsSaidThoughWhoeverAskedHasGone(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		storage := &unheldOnce{cleans: make(chan struct{})}
		group := &replica.Group{Storage: storage, Node: node, Log: slog.New(slog.DiscardHandler)}
		asks := func(ctx context.Context) <-chan error {
			said := make(chan error, 1)
			go func() { said <- group.Ready(ctx) }()
			synctest.Wait()
			return said
		}
		ctx, goes := context.WithCancel(t.Context())
		first := asks(ctx)
		goes()
		if err := <-first; !errors.Is(err, context.Canceled) {
			t.Fatalf("whoever goes is answered %v", err)
		}
		next, after := asks(t.Context()), asks(t.Context())
		select {
		case err := <-next:
			t.Fatalf("it is answered %v before it is known", err)
		default:
		}
		close(storage.cleans)
		for _, said := range []<-chan error{next, after, asks(t.Context())} {
			if err := <-said; !errors.Is(err, replica.ErrUnheld) {
				t.Errorf("it is answered %v", err)
			}
		}
		if tries := storage.tries.Load(); tries != 1 {
			t.Errorf("it is tried %d times", tries)
		}
	})
}

// Whoever asks as a trial ends that was given up is answered by one that is not.
func TestWhoeverAsksAfterATrialWasGivenUpHasItsOwn(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		holds := &unheldOnce{cleans: make(chan struct{})}
		holds.tries.Store(1) // It holds every condition.
		close(holds.cleans)
		storage := &mute{Storage: holds}
		group := &replica.Group{Storage: storage, Node: node, Log: slog.New(slog.DiscardHandler)}
		ctx, done := context.WithTimeout(t.Context(), time.Second)
		defer done()
		if err := group.Ready(ctx); !errors.Is(err, replica.ErrSilent) {
			t.Errorf("a silent one is answered as %v", err)
		}
		began := time.Now()
		said := make(chan error, 1)
		go func() { said <- group.Ready(t.Context()) }()
		synctest.Wait()
		storage.speaks.Store(true)
		if err := <-said; err != nil || time.Since(began) > 5*time.Second {
			t.Errorf("it is answered %v after %s", err, time.Since(began))
		}
	})
}

// A home closes at once while the storage is silent, however many others ask for theirs
// there, and each is answered once it speaks.
func TestAHomeClosesWhileTheStorageIsSilent(t *testing.T) {
	storage := &mute{Storage: storageOf(replicatest.New(t), t)}
	group := &replica.Group{Storage: storage, Node: node, Prefix: "group/", Log: slog.New(slog.DiscardHandler)}
	stays := relays(t, group, other)
	folder, err := os.MkdirTemp("", "relay.")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(folder)
	socket := filepath.Join(folder, "replica.sock")
	relay, err := group.Relay(home, socket, os.Geteuid(), os.Getegid())
	if err != nil {
		t.Fatal(err)
	}
	for _, at := range []string{stays, socket, stays, socket} {
		conn, err := net.Dial("unix", at)
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		if _, err := conn.Write(framed(`{"key":"claim","op":"get"}`, "")); err != nil {
			t.Fatal(err)
		}
	}
	for deadline := time.Now().Add(5 * time.Second); storage.waits.Load() == 0; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("it is never asked")
		}
	}
	began := time.Now()
	if err := relay.Close(); err != nil || time.Since(began) > 2*time.Second {
		t.Errorf("it closes after %s, %v", time.Since(began), err)
	}
	storage.speaks.Store(true)
	for deadline := time.Now().Add(20 * time.Second); ; {
		head, _, err := asks(t, stays, framed(`{"key":"claim","op":"get"}`, ""))
		if err != nil || time.Now().After(deadline) {
			t.Fatalf("the other home hears %s, %v", head, err)
		}
		if head == `{"is":"missing"}` {
			break
		}
	}
}

// cut is a storage of which what is read breaks off, once.
type cut struct {
	*replica.S3
	broke atomic.Bool
}

func (c *cut) Get(ctx context.Context, key string) (replica.Is, string, io.ReadCloser, int64) {
	is, version, body, size := c.S3.Get(ctx, key)
	if is == replica.Done && !c.broke.Swap(true) {
		body = struct {
			io.Reader
			io.Closer
		}{io.MultiReader(io.LimitReader(body, 3), reader(func([]byte) (int, error) { return 0, io.ErrUnexpectedEOF })), body}
	}
	return is, version, body, size
}

// An answer that breaks off says nothing of the storage: it is asked again, and is no
// reason to serve nobody.
func TestAnAnswerThatBreaksOffDoesNotSayThatNoConditionIsHeld(t *testing.T) {
	storage := &cut{S3: storageOf(replicatest.New(t), t)}
	group := &replica.Group{Storage: storage, Node: node, Prefix: "group/", Log: slog.New(slog.DiscardHandler)}
	if err := group.Ready(t.Context()); !errors.Is(err, replica.ErrSilent) || errors.Is(err, replica.ErrUnheld) {
		t.Errorf("it is answered %v", err)
	}
	if err := group.Ready(t.Context()); err != nil {
		t.Errorf("the next time it is answered %v", err)
	}
}

// goesNowhere lists the same page again and again, and says that there is more.
type goesNowhere struct {
	*replica.S3
	page []replica.Listed
}

func (s goesNowhere) List(context.Context, string, string) (replica.Is, []replica.Listed, bool) {
	return replica.Done, slices.Clone(s.page), true
}

// A list that says that it goes on and does not is not asked for again for ever.
func TestAListThatDoesNotGoOnEndsIt(t *testing.T) {
	bucket := replicatest.New(t)
	claim := `{"generation":1,"home":"` + home + `","open":false,"owner":"` + node + `","retired":false,"runs":[],"write":"0"}`
	bucket.Put("group/homes/"+home+"/claim", []byte(claim))
	for _, page := range [][]replica.Listed{nil, {{Key: "group/homes/" + home + "/log/1"}}} {
		group := groupOf(bucket, t)
		group.Storage = goesNowhere{storageOf(bucket, t), page}
		if err := group.Forget(t.Context(), home); !errors.Is(err, replica.ErrSilent) || !strings.Contains(err.Error(), "does not go on") {
			t.Errorf("%v: it is over with %v", page, err)
		}
	}
	if bucket.Get("group/homes/"+home+"/claim") == nil {
		t.Error("its claim is gone before what it is of")
	}
}

// No head is longer than anybody reads, and no body shorter than nothing.
func TestWhatIsNoFrameIsNotWritten(t *testing.T) {
	var out bytes.Buffer
	for _, one := range []struct {
		head int
		body int64
		is   bool
	}{{64 << 10, 0, true}, {64<<10 + 1, 0, false}, {1, -1, false}} {
		out.Reset()
		err := homesock.Write(&out, make([]byte, one.head), strings.NewReader(""), one.body)
		if (err == nil) != one.is || !one.is && (!errors.Is(err, homesock.ErrFrame) || out.Len() != 0) {
			t.Errorf("%+v: %v, and %d bytes", one, err, out.Len())
		}
	}
}

// What is long goes through without being kept, and comes back as it was.
func TestALongBodyIsRelayedAsItComes(t *testing.T) {
	bucket := replicatest.New(t)
	socket := relays(t, groupOf(bucket, t), home)
	claim := strings.Repeat("a", 64<<10+1)
	digest := sha256.Sum256([]byte(claim))
	putClaim := fmt.Sprintf(`{"if":"absent","key":"claim","op":"put","sha256":"%x"}`, digest)
	if _, _, err := asks(t, socket, framed(putClaim, claim)); err == nil || len(bucket.Keys()) != 0 {
		t.Fatal("a claim longer than readers accept was relayed")
	}
	text := strings.Repeat("0123456789abcdef", 1<<19) // 8 MiB
	of := sha256.Sum256([]byte(text))
	key := "log/0000000000000001/0000000000000001"
	put := fmt.Sprintf(`{"if":"absent","key":%q,"op":"put","sha256":"%x"}`, key, of)
	if head, _, err := asks(t, socket, framed(put, text)); err != nil || !strings.HasPrefix(head, `{"is":"done"`) {
		t.Fatalf("%s, %v", head, err)
	}
	if head, _, err := asks(t, socket, framed(put, text)); err != nil || head != `{"is":"unmet"}` {
		t.Errorf("once more: %s, %v", head, err)
	}
	if _, came, err := asks(t, socket, framed(fmt.Sprintf(`{"key":%q,"op":"get"}`, key), "")); err != nil || came != text {
		t.Errorf("%d bytes came back, %v", len(came), err)
	}
	// One that is cut short is nothing that is there.
	short := framed(strings.Replace(put, "0000000000000001\"", "0000000000000002\"", 1), text)
	conn, err := net.Dial("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = conn.Write(short[:len(short)/2])
	conn.Close()
	time.Sleep(100 * time.Millisecond)
	if keys := bucket.Keys(); len(keys) != 1 {
		t.Errorf("there is %q", keys)
	}
}

// A node takes a home over once the one that had it has stopped for sure, by either's clock.
func TestAHomeIsTakenOverLaterThanItStops(t *testing.T) {
	if stops := time.Duration(read(t).Holds.StopsMS) * time.Millisecond; stops <= 0 || replica.SilentFor < stops+5*time.Second {
		t.Errorf("a claim has to stand for %s, and its home stops after %s", replica.SilentFor, stops)
	}
}

func TestAClaimIsWhatTheVectorHasForOne(t *testing.T) {
	v := read(t)
	for _, one := range v.Claims {
		if _, err := replica.ReadClaim([]byte(one.Text)); err != nil {
			t.Errorf("%s: %v", one.Why, err)
		}
		// In any other form it is not one that a home wrote.
		if _, err := replica.ReadClaim([]byte(strings.Replace(one.Text, `"home"`, `"Home"`, 1))); err == nil {
			t.Errorf("%s: with a member of another name", one.Why)
		}
	}
	for _, one := range v.ClaimsRefused {
		if _, err := replica.ReadClaim([]byte(one.Text)); err == nil {
			t.Errorf("%s: it is read", one.Why)
		}
	}
}

// A home that is removed is written down as that before anything of it goes,
// and all of it goes, the claim last. What is another node's stays.
func TestWhatARemovedHomeHadIsForgotten(t *testing.T) {
	v := read(t)
	var text string
	for _, one := range v.Claims {
		if strings.HasPrefix(one.Why, "one with a copy") {
			text = one.Text
		}
	}
	ours := strings.Replace(text, `"owner":"node-a"`, `"owner":"`+node+`"`, 1)
	own := "group/homes/" + home + "/"
	fill := func(b *replicatest.Bucket, claim string) {
		b.Put(own+"claim", []byte(claim))
		for i := range 10 {
			for _, family := range []string{"log/", "base/", "blobs/"} {
				b.Put(fmt.Sprintf("%s%s%d", own, family, i), []byte("text"))
			}
		}
		b.Put("group/homes/"+other+"/claim", []byte("another's"))
	}
	bucket := replicatest.New(t)
	fill(bucket, ours)
	group := groupOf(bucket, t)
	// It ends in the middle of it: what is there is a home nobody opens.
	deleted := 0
	bucket.Breaks(func(r *http.Request) int {
		if r.Method == http.MethodDelete && strings.Contains(r.URL.Path, "/homes/") {
			if deleted++; deleted > 5 {
				return http.StatusServiceUnavailable
			}
		}
		return 0
	})
	if err := group.Forget(t.Context(), home); !errors.Is(err, replica.ErrSilent) {
		t.Errorf("it is over with %v", err)
	}
	claim, _, err := group.Claim(t.Context(), home)
	if err != nil || !claim.Retired || claim.Open {
		t.Errorf("its claim is %+v, %v", claim, err)
	}
	bucket.Breaks(nil)
	if err := group.Forget(t.Context(), home); err != nil {
		t.Error(err)
	}
	if keys := bucket.Keys(); !slices.Equal(keys, []string{"group/homes/" + other + "/claim"}) {
		t.Errorf("there is %q", keys)
	}
	if err := group.Forget(t.Context(), home); err != nil {
		t.Errorf("again: %v", err)
	}
	// One that is another node's by now, and one that was handed over.
	for _, theirs := range []string{text, strings.Replace(ours, `"open":true,`, `"offered_to":"node-b","open":true,`, 1)} {
		bucket := replicatest.New(t)
		fill(bucket, theirs)
		before := bucket.Keys()
		if err := groupOf(bucket, t).Forget(t.Context(), home); err != nil || !slices.Equal(bucket.Keys(), before) || string(bucket.Get(own+"claim")) != theirs {
			t.Errorf("%s: %v, there is %q", theirs, err, bucket.Keys())
		}
	}
}

func TestAKeysFileIsThisUsersAlone(t *testing.T) {
	folder := t.TempDir()
	path := filepath.Join(folder, "key")
	for why, one := range map[string]struct {
		text string
		mode os.FileMode
	}{
		"others may read it": {replicatest.KeyFile(), 0o644}, "its group may": {replicatest.KeyFile(), 0o640},
		"half": {"AWS_ACCESS_KEY_ID=secret-id\n", 0o600}, "twice": {replicatest.KeyFile() + "AWS_ACCESS_KEY_ID=secret-id\n", 0o600},
		"long": {replicatest.KeyFile() + strings.Repeat("#\n", 16<<10), 0o600}, "nothing": {"", 0o600}, "more": {replicatest.KeyFile() + "AWS_SESSION_TOKEN=secret-token\n", 0o600}, "an empty half": {"AWS_ACCESS_KEY_ID=\nAWS_SECRET_ACCESS_KEY=secret-key\n", 0o600},
	} {
		_ = os.Remove(path)
		if err := errors.Join(os.WriteFile(path, []byte(one.text), 0o600), os.Chmod(path, one.mode)); err != nil {
			t.Fatal(err)
		}
		if key, err := replica.ReadKey(path); err == nil || strings.Contains(err.Error(), "secret-") {
			t.Errorf("%s: %v, %v", why, key, err)
		}
	}
	// Nobody is waited for who would write to a pipe that is in its place.
	_ = os.Remove(path)
	if err := syscall.Mkfifo(path, 0o600); err != nil {
		t.Fatal(err)
	}
	if key, err := replica.ReadKey(path); err == nil {
		t.Errorf("a pipe: %v", key)
	}
	if _, err := replica.ReadKey(filepath.Join(folder, "none")); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("none: %v", err)
	}
	_ = os.Remove(path)
	if err := os.WriteFile(path, []byte(replicatest.KeyFile()), 0o400); err != nil {
		t.Fatal(err)
	}
	key, err := replica.ReadKey(path)
	if err != nil || key.ID != replicatest.KeyID {
		t.Fatal(err)
	}
	if said := fmt.Sprintf("%v %+v %#v %s %q", key, key, key, key, key); strings.Contains(said, replicatest.Secret) {
		t.Errorf("it prints as %s", said)
	}
}
