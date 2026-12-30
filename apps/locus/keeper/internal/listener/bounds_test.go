// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package listener

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	stdlog "log"
	"net"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
)

// What a client leaves undone, over real sockets: an answer it does not take and
// a body it does not send end in their own time, or with the context they are
// given, and what was held for them is given back.

// soon is far within every time of the listener's own, on a loaded host.
const soon = 8 * time.Second

// stalled is a client of addr that sends request and reads nothing.
func stalled(t *testing.T, addr, request string) net.Conn {
	t.Helper()
	c, err := net.Dial("tcp4", addr)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = c.Close() })
	_ = c.(*net.TCPConn).SetReadBuffer(4096)
	if _, err := io.WriteString(c, request); err != nil {
		t.Fatal(err)
	}
	return c
}

// gone fails unless c's server's end of it is gone, with all it had to send:
// closed alone, it would stand there for as long as c reads nothing.
func gone(t *testing.T, c net.Conn) {
	t.Helper()
	// The table is the whole machine's: a connection is known by both its ends.
	port := func(at net.Addr) string { return fmt.Sprintf(":%04X", at.(*net.TCPAddr).Port) }
	its, servers := port(c.LocalAddr()), port(c.RemoteAddr())
	for deadline := time.Now().Add(soon); ; {
		table, err := os.ReadFile("/proc/net/tcp")
		if err != nil {
			t.Fatal(err)
		}
		left := ""
		for _, line := range strings.Split(string(table), "\n") {
			// sl, local address, remote address, state, what is queued to send and read
			if f := strings.Fields(line); len(f) > 4 && strings.HasSuffix(f[1], servers) && strings.HasSuffix(f[2], its) {
				left = line
			}
		}
		if left == "" {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("the server's end of the connection is left as %s", left)
		}
		time.Sleep(time.Millisecond) // sleep-ok: a bounded poll of the kernel's own table
	}
}

// more is more than the sockets of a connection hold between them.
var more = bytes.Repeat([]byte("x"), 32<<20)

const get = "GET / HTTP/1.1\r\nHost: l\r\n\r\n"

// An answer its client does not take ends once AnswerTimeout has passed, and its
// connection closes.
func TestAnAnswerNobodyTakesEndsInItsOwnTime(t *testing.T) {
	t.Parallel()
	took := make(chan time.Duration, 1)
	addr := serve(t, func(w http.ResponseWriter, r *http.Request) {
		began := time.Now()
		if err := Answer(context.Background(), w, http.StatusOK, "text/plain", more); err == nil {
			t.Error("an answer nobody took was taken")
		}
		took <- time.Since(began)
	})
	c := stalled(t, addr, get)
	select {
	case d := <-took:
		if d < AnswerTimeout-time.Second || d > AnswerTimeout+5*time.Second {
			t.Fatalf("it ended after %v", d)
		}
	case <-time.After(AnswerTimeout + soon):
		t.Fatal("it did not end")
	}
	gone(t, c)
}

// The end of its context ends an answer under way at once, and one that begins
// after it is not begun; the connection closes.
func TestAnAnswerEndsWithItsContext(t *testing.T) {
	ctx, end := context.WithCancel(context.Background())
	defer end()
	began, over := make(chan struct{}, 1), make(chan error, 1)
	addr := serve(t, func(w http.ResponseWriter, r *http.Request) {
		began <- struct{}{}
		over <- Answer(ctx, w, http.StatusOK, "text/plain", more)
	})
	c := stalled(t, addr, get)
	<-began
	select {
	case err := <-over:
		t.Fatalf("the answer ended by itself: %v", err)
	case <-time.After(200 * time.Millisecond): // sleep-ok: the sockets fill in far less
	}
	end()
	for _, what := range []string{"under way", "that begins after it"} {
		select {
		case err := <-over:
			if err == nil {
				t.Fatalf("an answer %s was taken", what)
			}
		case <-time.After(soon):
			t.Fatalf("an answer %s went on", what)
		}
		gone(t, c)
		c = stalled(t, addr, get)
	}
}

// So does one over TLS, which would say to its client that it closes and wait for
// that to be taken.
func TestAnAnswerOverTLSEndsWithItsContext(t *testing.T) {
	ctx, end := context.WithCancel(context.Background())
	defer end()
	began, over := make(chan struct{}, 1), make(chan error, 1)
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	folder := locushomes.Folder(t.TempDir())
	id, err := folder.Identity()
	if err != nil {
		t.Fatal(err)
	}
	config, err := stream.ServerTLS(id)
	if err != nil {
		t.Fatal(err)
	}
	config.NextProtos = nil
	srv := NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		began <- struct{}{}
		over <- Answer(ctx, w, http.StatusOK, "text/plain", more)
	}), stdlog.New(io.Discard, "", 0))
	go func() { _ = srv.ServeTLS(ln, config) }()
	t.Cleanup(func() { _ = srv.Close() })
	c := stalled(t, ln.Addr().String(), "")
	loci, err := folder.Loci()
	if err != nil {
		t.Fatal(err)
	}
	conn := tls.Client(c, &tls.Config{InsecureSkipVerify: true, VerifyConnection: func(s tls.ConnectionState) error {
		if !loci[id.Name].Equal(s.PeerCertificates[0].PublicKey) {
			return errors.New("it is another's")
		}
		return nil
	}})
	if _, err := io.WriteString(conn, get); err != nil {
		t.Fatal(err)
	}
	<-began
	select {
	case err := <-over:
		t.Fatalf("the answer ended by itself: %v", err)
	case <-time.After(200 * time.Millisecond): // sleep-ok: the sockets fill in far less
	}
	ended := time.Now()
	end()
	select {
	case err := <-over:
		if err == nil {
			t.Fatal("it was taken")
		}
	case <-time.After(soon):
		t.Fatal("it went on")
	}
	// TLS waits five seconds for whoever does not take its last word.
	if d := time.Since(ended); d > 3*time.Second {
		t.Fatalf("it went on for %v", d)
	}
	gone(t, c)
}

// No time an answer had is left on its connection: the next request is answered
// however long after it is asked, by the handler and by net/http itself.
func TestNoAnswersTimeIsLeftForTheNextRequest(t *testing.T) {
	t.Parallel()
	const late = AnswerTimeout + time.Second
	addr := serve(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/late" {
			time.Sleep(late) // sleep-ok: an answer that is due past the time of the one before it
		}
		_ = Answer(context.Background(), w, http.StatusOK, "text/plain", []byte("ok"))
	})
	for _, c := range []struct {
		what, request string
		idle          time.Duration
		status        int
	}{
		{"an answer due late", "GET /late HTTP/1.1\r\nHost: l\r\n\r\n", 0, http.StatusOK},
		{"net/http's own refusal of a request made late", "GET / HTTP/1.1\r\n\r\n", late, http.StatusBadRequest},
	} {
		t.Run(c.what, func(t *testing.T) {
			t.Parallel()
			conn, err := net.Dial("tcp4", addr)
			if err != nil {
				t.Fatal(err)
			}
			defer conn.Close()
			in := bufio.NewReader(conn)
			for i, asked := range []struct {
				request string
				status  int
			}{{get, http.StatusOK}, {c.request, c.status}} {
				if i == 1 {
					time.Sleep(c.idle) // sleep-ok: past the time of the answer before
				}
				if _, err := io.WriteString(conn, asked.request); err != nil {
					t.Fatal(err)
				}
				_ = conn.SetReadDeadline(time.Now().Add(late + soon))
				resp, err := http.ReadResponse(in, nil)
				if err != nil || resp.StatusCode != asked.status {
					t.Fatalf("%q was answered %v, %v", asked.request, resp, err)
				}
				_, _ = io.ReadAll(resp.Body)
			}
		})
	}
}

// taking serves TakeBody with room for the home "h" within max and ctx: what it
// answered comes on the channel, each body's room given back once told is.
func taking(t *testing.T, ctx context.Context, room *count.Count, max int) (addr string, took chan taken) {
	took = make(chan taken, 8)
	return serve(t, func(w http.ResponseWriter, r *http.Request) {
		began := time.Now()
		body, held, err := TakeBody(ctx, w, r, room, "h", max)
		done := make(chan struct{})
		took <- taken{body, held, err, time.Since(began), done}
		<-done
		w.Header().Set("Connection", "close")
		_ = Answer(context.Background(), w, http.StatusOK, "text/plain", nil)
	}), took
}

type taken struct {
	body []byte
	held *Held
	err  error
	in   time.Duration
	done chan struct{}
}

func (tk taken) ends() { tk.held.Return(); close(tk.done) }

func post(framing string) string { return "POST / HTTP/1.1\r\nHost: l\r\n" + framing }

func next(t *testing.T, took <-chan taken, within time.Duration) taken {
	t.Helper()
	select {
	case tk := <-took:
		return tk
	case <-time.After(within):
		t.Fatalf("no body was taken or refused within %v", within)
		return taken{}
	}
}

// A body has its declared length of its home's room and RequestBytes beside it
// before any of it came, or its bound where it declares none, and what its many
// values hold once it is read; one that is refused has none left, whatever it is
// refused for.
func TestABodyHasRoomForWhatItHoldsBeforeItIsRead(t *testing.T) {
	const max = 64 << 10
	room := count.Shared(1<<20, 1<<19)
	addr, took := taking(t, context.Background(), room, max)

	c := stalled(t, addr, post("Content-Length: 1000\r\n\r\n"))
	deadline := time.Now().Add(soon)
	for room.Held() != RequestBytes+1000 {
		if time.Now().After(deadline) {
			t.Fatalf("a body that has not come has %d", room.Held())
		}
		time.Sleep(time.Millisecond) // sleep-ok: a bounded poll of the count
	}
	if _, err := io.WriteString(c, strings.Repeat("x", 1000)); err != nil {
		t.Fatal(err)
	}
	tk := next(t, took, soon)
	if tk.err != nil || len(tk.body) != 1000 || room.Held() != RequestBytes+1000 {
		t.Fatalf("a body of 1000 was taken as %d, %v, with %d held", len(tk.body), tk.err, room.Held())
	}
	over := tk.held.Keep()
	tk.ends()
	tk.held.Return()
	if room.Held() != RequestBytes+1000 {
		t.Fatalf("once its request was over a body somebody keeps has %d", room.Held())
	}
	over()
	over()
	if room.Held() != 0 {
		t.Fatalf("given back, a body has %d", room.Held())
	}

	dense := "[" + strings.Repeat("0,", 999) + "0]"
	for _, c := range []struct {
		why, framing string
		held         int64
		err          error
	}{
		{"a chunked body has its bound", "Transfer-Encoding: chunked\r\n\r\n2\r\nxy\r\n0\r\n\r\n", RequestBytes + max, nil},
		{"a body of many values has room for each", fmt.Sprintf("Content-Length: %d\r\n\r\n%s", len(dense), dense), int64(len(dense)) + 1001*ValueBytes, nil},
		{"a declared length past the bound", fmt.Sprintf("Content-Length: %d\r\n\r\n", max+1), 0, ErrDeclared},
		{"a chunked body past the bound", fmt.Sprintf("Transfer-Encoding: chunked\r\n\r\n%x\r\n%s\r\n0\r\n\r\n", max+1, strings.Repeat("x", max+1)), 0, ErrOver},
		{"a body of more values than a home may hold", fmt.Sprintf("Content-Length: %d\r\n\r\n%s", 10_000, strings.Repeat("[", 10_000)), 0, ErrHeavy},
		{"a chunk that does not parse", "Transfer-Encoding: chunked\r\n\r\nnot a chunk\r\n", 0, errAny},
	} {
		stalled(t, addr, post(c.framing))
		tk := next(t, took, soon)
		if got := room.Held(); got != c.held || !errors.Is(tk.err, c.err) && (c.err != errAny || tk.err == nil) {
			t.Errorf("%s: %v, with %d held; want %v, %d", c.why, tk.err, got, c.err, c.held)
		}
		tk.ends()
		if room.Held() != 0 {
			t.Fatalf("%s: %d are held once it is given back", c.why, room.Held())
		}
	}
}

var errAny = errors.New("any error")

// A value is counted where one may begin, outside the strings: what a line of
// text holds is one.
func TestTheValuesOfABodyAreCountedOutsideItsStrings(t *testing.T) {
	for body, want := range map[string]int64{
		`1`: 1, `[]`: 2, `[1,2,3]`: 4, `{"a":1,"b":[{}]}`: 7, `{"lines":["{\"a\":[1,2,3]}","\\",","]}`: 6, ``: 1,
	} {
		if got := values([]byte(body)); got != want {
			t.Errorf("%s has %d values, not %d", body, got, want)
		}
	}
}

// A body that does not come ends in its own time, one that waits for room to come
// no later, which it is told; and both at once with their context.
func TestABodyThatDoesNotComeGivesItsRoomBack(t *testing.T) {
	t.Parallel()
	for _, c := range []struct {
		what   string
		within func(end context.CancelFunc) (least, most time.Duration)
	}{
		{"its time", func(context.CancelFunc) (time.Duration, time.Duration) {
			return BodyTimeout - time.Second, BodyTimeout + 5*time.Second
		}},
		{"its context", func(end context.CancelFunc) (time.Duration, time.Duration) {
			time.AfterFunc(200*time.Millisecond, end)
			return 0, soon
		}},
	} {
		t.Run(c.what, func(t *testing.T) {
			t.Parallel()
			ctx, end := context.WithCancel(context.Background())
			defer end()
			room := count.Shared(1<<20, 40<<10)
			addr, took := taking(t, ctx, room, 32<<10)
			stalled(t, addr, post("Content-Length: 20000\r\n\r\nsome of it"))
			for deadline := time.Now().Add(soon); room.Held() == 0; {
				if time.Now().After(deadline) {
					t.Fatal("the first body was given no room")
				}
				time.Sleep(time.Millisecond) // sleep-ok: a bounded poll of the count
			}
			time.Sleep(50 * time.Millisecond) // sleep-ok: the second's time ends after the first's, whose room it does not then have time to use
			stalled(t, addr, post("Content-Length: 20000\r\n\r\n"))
			least, most := c.within(end)
			for range 2 {
				tk := next(t, took, most+soon)
				if tk.err == nil || tk.in < least || tk.in > most {
					t.Errorf("a body that did not come ended after %v: %v", tk.in, tk.err)
				}
				tk.ends()
			}
			if room.Held() != 0 {
				t.Fatalf("%d are held for bodies that never came", room.Held())
			}
		})
	}
	// One that a home has no room for in all its time is told so, and one it can
	// never have is at once.
	room := count.Shared(1<<20, 20<<10)
	addr, took := taking(t, context.Background(), room, 32<<10)
	stalled(t, addr, post("Content-Length: 20000\r\n\r\n"))
	tk := next(t, took, soon)
	if !errors.Is(tk.err, ErrNoRoom) || tk.in > time.Second || room.Held() != 0 {
		t.Errorf("a body past its home's share: %v after %v, with %d held", tk.err, tk.in, room.Held())
	}
	tk.ends()
}
