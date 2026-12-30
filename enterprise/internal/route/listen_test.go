// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package route

import (
	"bufio"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/http"
	"testing"
	"testing/synctest"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
)

// accepts is a listener on this machine that is bounded so, and each
// connection it lets in.
func accepts(t *testing.T, most int, clients *homes.Clients) (*bounded, <-chan net.Conn) {
	t.Helper()
	on, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	b, came := bounds(on, most, clients), make(chan net.Conn)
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
	b, came := accepts(t, 10, homes.NewClients(2))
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
	b, came := accepts(t, 2, nil)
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

// one is a listener with one connection.
type one struct{ conns chan net.Conn }

func (o one) Accept() (net.Conn, error) {
	conn, is := <-o.conns
	if !is {
		return nil, net.ErrClosed
	}
	return conn, nil
}
func (o one) Close() error   { return nil }
func (o one) Addr() net.Addr { return &net.UnixAddr{} }

// Whoever is refused and goes on sending, a byte now and then or none at all,
// has no connection by that.
func TestARequestThatIsRefusedDoesNotKeepItsConnection(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		home := &raw{T: t, err: &homes.Refused{Why: "it is full", After: time.Second}}
		server := NewServer(home, slog.New(slog.DiscardHandler), nil, new(Seen))
		ours, theirs := net.Pipe()
		on := one{make(chan net.Conn, 1)}
		on.conns <- theirs
		go func() { _ = Serve(server, on) }()
		began := time.Now()
		if _, err := io.WriteString(ours, "POST / HTTP/1.1\r\nHost: "+host+"\r\nContent-Length: 1000\r\n\r\nx"); err != nil {
			t.Fatal(err)
		}
		_ = ours.SetReadDeadline(began.Add(time.Hour))
		from := bufio.NewReader(ours)
		answer, err := http.ReadResponse(from, nil)
		if err != nil || answer.StatusCode != http.StatusServiceUnavailable {
			t.Fatalf("it was answered %v, %v", answer, err)
		}
		_, _ = io.Copy(io.Discard, answer.Body)
		if _, err := from.ReadByte(); !errors.Is(err, io.EOF) || time.Since(began) > 2*leftWithin {
			t.Errorf("after %s its connection ended with %v", time.Since(began), err)
		}
		close(on.conns)
		_ = server.Close()
	})
}
