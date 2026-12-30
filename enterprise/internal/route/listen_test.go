// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package route

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
)

// accepts is a listener on this machine that is bounded so, and each
// connection it lets in.
func accepts(t *testing.T, most, ofAClient int, direct bool) (*bounded, <-chan net.Conn) {
	t.Helper()
	on, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	b, came := bounds(on, most, ofAClient, direct), make(chan net.Conn)
	ended := make(chan struct{})
	go func() {
		defer close(ended)
		for {
			conn, err := b.Accept()
			if err != nil {
				return
			}
			came <- conn
		}
	}()
	t.Cleanup(func() {
		b.Close()
		select {
		case <-ended:
		case <-time.After(5 * time.Second):
			t.Error("whoever waits for a connection waits still")
		}
	})
	return b, came
}

// dials connects to it from the address.
func dials(t *testing.T, to net.Listener, from string) net.Conn {
	t.Helper()
	dialer := net.Dialer{LocalAddr: &net.TCPAddr{IP: net.ParseIP(from)}}
	conn, err := dialer.DialContext(t.Context(), "tcp", to.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
	return conn
}

func in(t *testing.T, came <-chan net.Conn) net.Conn {
	t.Helper()
	select {
	case conn := <-came:
		return conn
	case <-time.After(5 * time.Second):
		t.Fatal("nobody is let in")
		return nil
	}
}

func TestOneClientHasAPartOfAListenersConnections(t *testing.T) {
	b, came := accepts(t, 10, 2, true)
	dials(t, b, "127.0.0.1")
	first := in(t, came)
	dials(t, b, "127.0.0.1")
	defer in(t, came).Close()
	if _, err := dials(t, b, "127.0.0.1").Read(make([]byte, 1)); err == nil || errors.Is(err, net.ErrClosed) {
		t.Errorf("a third is not closed: %v", err)
	}
	dials(t, b, "127.0.0.2")
	defer in(t, came).Close()
	// However often it is closed, it gives back one place.
	_, _ = first.Close(), first.Close()
	dials(t, b, "127.0.0.1")
	defer in(t, came).Close()
	if _, err := dials(t, b, "127.0.0.1").Read(make([]byte, 1)); err == nil {
		t.Error("a third is let in")
	}
}

func TestAListenerHasSoManyConnectionsAndNoMore(t *testing.T) {
	b, came := accepts(t, 2, 1, false)
	dials(t, b, "127.0.0.1")
	first := in(t, came)
	dials(t, b, "127.0.0.1")
	defer in(t, came).Close()
	dials(t, b, "127.0.0.1")
	select {
	case <-came:
		t.Fatal("a third is let in")
	case <-time.After(50 * time.Millisecond):
	}
	first.Close()
	defer in(t, came).Close()
}

// inside is a listener for a proxy, and the home behind it: one that answers
// each request as answer has it, or refuses it.
type inside struct {
	*testing.T
	*bounded

	mu sync.Mutex
	// seats are all that there were at it.
	seats   []*seat
	answer  func(net.Conn, *bufio.Reader)
	refused error
	// left is how many of its visits are over, and turnedAway how many it had
	// none for.
	left, turnedAway atomic.Int64
}

func (i *inside) Accept() (net.Conn, error) {
	conn, err := i.bounded.Accept()
	if err == nil {
		i.mu.Lock()
		defer i.mu.Unlock()
		i.seats = append(i.seats, conn.(*seat))
	}
	return conn, err
}

func (i *inside) Enter(context.Context, string, netip.Addr) (homes.Visit, error) {
	i.mu.Lock()
	defer i.mu.Unlock()
	if i.refused != nil {
		i.turnedAway.Add(1)
		return homes.Visit{Home: "abcdefghijklmnop"}, i.refused
	}
	ours, theirs := net.Pipe()
	answer := i.answer
	go func() {
		defer theirs.Close()
		answer(theirs, bufio.NewReader(theirs))
	}()
	return homes.Visit{
		Home: "abcdefghijklmnop", Conn: ours, Upgrade: func() error { return nil },
		Leave: func() { _ = ours.Close(); i.left.Add(1) },
	}, nil
}

// is has the home do another thing from now on.
func (i *inside) is(answer func(net.Conn, *bufio.Reader), refused error) {
	i.mu.Lock()
	defer i.mu.Unlock()
	i.answer, i.refused = answer, refused
}

// within is a listener that has so many connections, gives one client so many,
// and what is left of a request so long.
func within(t *testing.T, most, ofAClient int, left time.Duration) *inside {
	t.Helper()
	i := &inside{T: t}
	log := slog.New(slog.DiscardHandler)
	server := NewServer(i, log, nil, new(Seen))
	server.Handler = newRouter(i, log, lingers, left, new(Seen))
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	i.bounded = bounds(listener, most, ofAClient, false)
	served := make(chan struct{})
	go func() {
		_ = server.Serve(i)
		close(served)
	}()
	t.Cleanup(func() {
		server.Close()
		<-served
	})
	return i
}

// eventually waits for what is to be so.
func (i *inside) eventually(what string, is func() bool) {
	i.Helper()
	for deadline := time.Now().Add(10 * time.Second); !is(); time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			i.Fatalf("never: %s", what)
		}
	}
}

// has waits until the client has so many connections.
func (i *inside) has(client string, many int) {
	i.Helper()
	count := func() (has int) {
		i.mu.Lock()
		defer i.mu.Unlock()
		for _, s := range i.seats {
			s.mu.Lock()
			if s.taken && s.client == netip.MustParseAddr(client) {
				has++
			}
			s.mu.Unlock()
		}
		return has
	}
	i.eventually(fmt.Sprintf("%s has %d connections", client, many), func() bool { return count() == many })
}

// asker is a connection of the proxy's.
type asker struct {
	*inside
	net.Conn
	from *bufio.Reader
}

// connects is a connection, by which a request of the client's comes. more says
// that it is one whose body is yet to come.
func (i *inside) connects(client string, more bool) *asker {
	i.Helper()
	conn := dials(i.T, i, "127.0.0.1")
	_ = conn.SetDeadline(time.Now().Add(20 * time.Second))
	a := &asker{i, conn, bufio.NewReader(conn)}
	a.asks(client, more)
	return a
}

func (a *asker) asks(client string, more bool) {
	a.Helper()
	request := "GET / HTTP/1.1\r\nHost: " + host + "\r\nX-Forwarded-For: " + client + "\r\n\r\n"
	if more {
		request = "POST / HTTP/1.1\r\nHost: " + host + "\r\nX-Forwarded-For: " + client + "\r\nContent-Length: 3\r\n\r\na"
	}
	a.says(request)
}

func (a *asker) says(text string) {
	a.Helper()
	if _, err := io.WriteString(a.Conn, text); err != nil {
		a.Fatal(err)
	}
}

// answered reads an answer, all of it.
func (a *asker) answered(status int) string {
	a.Helper()
	answer, err := http.ReadResponse(a.from, nil)
	if err != nil {
		a.Fatal(err)
	}
	text, err := io.ReadAll(answer.Body)
	if err != nil || answer.StatusCode != status {
		a.Fatalf("it is answered %d, %d bytes, %v", answer.StatusCode, len(text), err)
	}
	if after := answer.Header.Get("Retry-After"); status == http.StatusServiceUnavailable && after != "1" {
		a.Errorf("it is told to come back after %q", after)
	}
	return string(text)
}

// ends reads until the connection is over, before its own deadline.
func (a *asker) ends() {
	a.Helper()
	if _, err := io.Copy(io.Discard, a.from); errors.Is(err, os.ErrDeadlineExceeded) {
		a.Error("its connection does not end")
	}
}

const (
	crowds    = "192.0.2.1"
	elsewhere = "192.0.2.2"
)

func fine(conn net.Conn, from *bufio.Reader) {
	head(from)
	_, _ = io.WriteString(conn, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
}

// What is refused has its place until what is left of it has come, or its time
// is over. It is its client's until then, who has no more places by being
// refused than by being answered.
func TestWhatIsRefusedIsItsClientsUntilItIsOver(t *testing.T) {
	const left = 3 * time.Second
	i := within(t, 3, 2, left)
	i.is(nil, &homes.Refused{Why: "it is full", After: time.Second})
	began := time.Now()
	first, second := i.connects(crowds, true), i.connects(crowds, true)
	i.eventually("both are refused", func() bool { return i.turnedAway.Load() == 2 })
	i.has(crowds, 2)
	// The home would have it, and it is one too many. Nothing more of it is
	// waited for.
	i.is(fine, nil)
	third := i.connects(crowds, true)
	third.answered(http.StatusServiceUnavailable)
	third.ends()
	i.connects(elsewhere, false).answered(http.StatusOK)
	if took := time.Since(began); took >= left {
		t.Errorf("others are served after %s", took)
	}
	i.has(crowds, 2)
	for _, one := range []*asker{first, second} {
		one.answered(http.StatusServiceUnavailable)
		one.ends()
	}
	i.has(crowds, 0)
	i.connects(crowds, false).answered(http.StatusOK)
}

// A proxy has one connection be one client's and then another's.
func TestAProxysConnectionIsWhoeversRequestItHas(t *testing.T) {
	i := within(t, 3, 1, time.Second)
	i.is(fine, nil)
	kept := i.connects(crowds, false)
	kept.answered(http.StatusOK)
	// It is there still, and nobody's.
	i.has(crowds, 0)
	i.connects(crowds, false).answered(http.StatusOK)
	held := make(chan struct{})
	i.is(func(conn net.Conn, from *bufio.Reader) {
		<-held
		fine(conn, from)
	}, nil)
	kept.asks(elsewhere, false)
	i.has(elsewhere, 1)
	i.connects(elsewhere, false).answered(http.StatusServiceUnavailable)
	close(held)
	kept.answered(http.StatusOK)
}

// A WebSocket is no request of its client's any more once it is open.
func TestAWebSocketIsNoRequestOfItsClients(t *testing.T) {
	_, address, _ := serves(t, func(conn net.Conn, from *bufio.Reader) {
		if strings.Contains(head(from), "Upgrade: websocket\r\n") {
			_, _ = io.WriteString(conn, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
			_, _ = io.Copy(io.Discard, from)
			return
		}
		_, _ = io.WriteString(conn, "HTTP/1.1 204 No Content\r\n\r\n")
	}, 1)
	for range 3 {
		conn, err := net.Dial("tcp", address)
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
		if _, err := io.WriteString(conn, upgrade); err != nil {
			t.Fatal(err)
		}
		if said := head(bufio.NewReader(conn)); !strings.HasPrefix(said, "HTTP/1.1 101 ") {
			t.Fatalf("it was answered %s", said)
		}
	}
	if answer := says(t, address, "GET / HTTP/1.1\r\nHost: "+host+"\r\nConnection: close\r\n\r\n"); !strings.HasPrefix(answer, "HTTP/1.1 204 ") {
		t.Errorf("it was answered %s", answer)
	}
}

// opens is a connection by which the client asks for a WebSocket of the home.
func (i *inside) opens(client string, home int) *asker {
	i.Helper()
	conn := dials(i.T, i, "127.0.0.1")
	a := &asker{i, conn, bufio.NewReader(conn)}
	a.says(fmt.Sprintf("GET /sync HTTP/1.1\r\nHost: home-%02d.example\r\nX-Forwarded-For: %s\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n", home, client))
	return a
}

// isOpen is whether the home has opened it.
func (a *asker) isOpen() bool { return strings.HasPrefix(head(a.from), "HTTP/1.1 101 ") }

// Whoever has all the WebSockets one client may, over many homes, keeps nobody else
// from any home; and those of all clients together leave room for what is asked.
func TestTheWebSocketsOfAllHomesLeaveRoomForOthers(t *testing.T) {
	const most = 16
	all, each := socketsOf(most)
	i := within(t, most, 1, time.Second)
	i.is(func(conn net.Conn, from *bufio.Reader) {
		if strings.Contains(head(from), "Upgrade: websocket\r\n") {
			_, _ = io.WriteString(conn, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
			_, _ = io.Copy(io.Discard, from)
			return
		}
		_, _ = io.WriteString(conn, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
	}, nil)
	refused := func(client string, home int) {
		t.Helper()
		over := i.opens(client, home)
		over.answered(http.StatusServiceUnavailable)
		over.Conn.Close()
		i.has(client, 0)
	}
	asks := func(client string) {
		t.Helper()
		one := i.connects(client, false)
		one.answered(http.StatusOK)
		one.Conn.Close()
		i.has(client, 0)
	}
	var open []*asker
	opens := func(client string) {
		t.Helper()
		a := i.opens(client, len(open))
		if !a.isOpen() {
			t.Fatalf("%s has no WebSocket of home %d", client, len(open))
		}
		open = append(open, a)
	}
	for range each {
		opens(crowds)
	}
	refused(crowds, len(open))
	asks(crowds)
	opens(elsewhere)
	asks(elsewhere)
	for nth := 0; len(open) < all; nth++ {
		opens(fmt.Sprintf("198.51.100.%d", nth))
	}
	const last = "203.0.113.1"
	refused(last, len(open))
	for _, client := range []string{crowds, elsewhere, last} {
		asks(client)
	}
	// One that is closed was its client's, and one of all.
	open[0].Conn.Close()
	i.eventually("there is a place for one more of the client's", func() bool {
		a := i.opens(crowds, 0)
		if a.isOpen() {
			return true
		}
		a.Conn.Close()
		return false
	})
	refused(crowds, 1)
	refused(last, len(open))
}

func TestAHomeThatTakesNoWebSocketMoreIsAskedAgainLater(t *testing.T) {
	home, address, _ := serves(t, func(conn net.Conn, from *bufio.Reader) {
		head(from)
		_, _ = io.WriteString(conn, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
	})
	home.full = &homes.Refused{Why: "it is full", After: time.Second}
	answer := says(t, address, "GET / HTTP/1.1\r\nHost: "+host+"\r\nConnection: Upgrade, close\r\nUpgrade: websocket\r\n\r\n")
	if !strings.HasPrefix(answer, "HTTP/1.1 503 ") || !strings.Contains(answer, "\r\nRetry-After: 1\r\n") {
		t.Errorf("it was answered %s", answer)
	}
}

// A home that has read enough answers before all of the request is there. The
// client has the answer at once and whole. What is left may take so long and no
// longer, and the visit is over with it.
func TestWhatIsLeftOnceAHomeAnswersMayTakeSoLong(t *testing.T) {
	const left = 2 * time.Second
	i := within(t, 3, 1, left)
	i.is(func(conn net.Conn, from *bufio.Reader) {
		head(from)
		_, _ = io.WriteString(conn, "HTTP/1.1 429 Too Many Requests\r\nContent-Length: 1000000\r\n\r\n"+strings.Repeat("x", 1_000_000))
		_, _ = io.Copy(io.Discard, from)
	}, nil)
	began := time.Now()
	one := i.connects(crowds, true)
	if text := one.answered(http.StatusTooManyRequests); len(text) != 1_000_000 || time.Since(began) >= left {
		t.Errorf("it is answered %d bytes after %s", len(text), time.Since(began))
	}
	one.ends()
	i.has(crowds, 0)
	// So has one of a home that is gone, which has taken all that there was of it:
	// nothing that is sent to it fails.
	i.is(func(_ net.Conn, from *bufio.Reader) {
		head(from)
		_, _ = from.ReadByte()
	}, nil)
	began = time.Now()
	one = i.connects(crowds, true)
	one.answered(http.StatusBadGateway)
	one.ends()
	i.has(crowds, 0)
	if took := time.Since(began); took > 3*left {
		t.Errorf("a home that is gone is waited for %s", took)
	}
	if over := i.left.Load(); over != 2 {
		t.Errorf("%d places at the home are given back", over)
	}
}

// It is of what is left of a request alone: neither one that takes its time
// before it is answered nor an answer that does is cut off.
func TestARequestAndItsAnswerTakeAsLongAsTheyDo(t *testing.T) {
	const left = 200 * time.Millisecond
	i := within(t, 3, 1, left)
	i.is(func(conn net.Conn, from *bufio.Reader) {
		head(from)
		text := make([]byte, 3)
		_, _ = io.ReadFull(from, text)
		time.Sleep(3 * left)
		_, _ = io.WriteString(conn, "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\n"+string(text))
		time.Sleep(3 * left)
		_, _ = conn.Write(text)
	}, nil)
	one := i.connects(crowds, true)
	time.Sleep(3 * left)
	one.says("bc")
	if text := one.answered(http.StatusOK); text != "abcabc" {
		t.Errorf("it is answered %q", text)
	}
	// What is left comes once the answer has begun, and is the home's all the same.
	begun := make(chan struct{})
	i.is(func(conn net.Conn, from *bufio.Reader) {
		head(from)
		_, _ = io.WriteString(conn, "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nabc")
		close(begun)
		text := make([]byte, 3)
		_, _ = io.ReadFull(from, text)
		time.Sleep(5 * left)
		_, _ = conn.Write(text)
	}, nil)
	one.asks(crowds, true)
	<-begun
	one.says("bc")
	if text := one.answered(http.StatusOK); text != "abcabc" {
		t.Errorf("it is answered %q", text)
	}
}
