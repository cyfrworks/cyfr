// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"bufio"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// What one home may take of the room the builds role has for what homes say,
// over real sockets, and what is left of it when the home is known no more.

// begins is a build request of the home's that declares a body of size and sends
// some of it.
func (r *serviceRig) begins(size int, some string) net.Conn {
	r.t.Helper()
	header := r.header([]byte("a body nobody reads"), fmt.Sprintf("n_%d", time.Now().UnixNano()))
	c, err := net.Dial("tcp4", r.addr)
	if err != nil {
		r.t.Fatal(err)
	}
	r.t.Cleanup(func() { _ = c.Close() })
	fmt.Fprintf(c, "POST %s HTTP/1.1\r\nHost: b\r\n%s: %s\r\nContent-Length: %d\r\n\r\n%s", builderprotocol.BuildRoute, macenvelope.AuthHeader, header, size, some)
	return c
}

// builtWhole has the home build something to its result.
func (r *serviceRig) builtWhole(while string) {
	r.t.Helper()
	began := time.Now()
	c, sp := r.running("ath_a", time.Minute)
	sp.events <- attached()
	r.finishes(c, sp)
	if took := time.Since(began); took > listener.BodyTimeout/2 {
		r.t.Fatalf("while %s, another home's build took %v", while, took)
	}
}

// A body that comes slowly is read no longer than its home is known: the read
// ends, its connection with it, unanswered, and its room is given back, where its
// own time had long to go; another home's build goes on.
func TestABodyUnderWayEndsWithItsHome(t *testing.T) {
	a, b, _ := twoHomes(t)
	cb, spB := b.running("ath_a", time.Minute)
	spB.events <- attached()
	before := a.s.o.Bodies.Held()
	c := a.begins(100_000, "some of it")
	waitFor(t, "the body's room", func() bool { return a.s.o.Bodies.Held() == before+100_000+listener.RequestBytes })
	trickles := make(chan struct{})
	go func() {
		defer close(trickles)
		for {
			if _, err := io.WriteString(c, "x"); err != nil {
				return
			}
			time.Sleep(5 * time.Millisecond) // sleep-ok: a sender trickling its body
		}
	}()
	began := time.Now()
	a.k.set(func() { delete(a.k.homes, a.home) })
	waitFor(t, "the end of the read", func() bool { return a.s.o.Bodies.Held() == before })
	if took := time.Since(began); took > listener.BodyTimeout/2 {
		t.Fatalf("the body was read for %v after its home was known no more", took)
	}
	<-trickles
	_ = c.SetReadDeadline(time.Now().Add(bounded))
	if answer, _ := io.ReadAll(c); len(answer) != 0 {
		t.Fatalf("a request whose home was known no more was answered %q", answer)
	}
	b.finishes(cb, spB)
	waitFor(t, "the room of the build that is over", func() bool { return a.s.o.Bodies.Held() == 0 })
}

// A home whose bodies never come has its share of the role's room and no more,
// and another home builds meanwhile; what it has ends with it.
func TestAHomeWhoseBodiesNeverComeStopsNoOtherHomesBuild(t *testing.T) {
	a, b, _ := twoHomes(t)
	share := int64(*locusroles.Builds.Memory.BodiesShare)
	for range share/builderprotocol.MaxRequestBytes + 4 {
		a.begins(builderprotocol.MaxRequestBytes, "")
	}
	waitFor(t, "the home's share taken", func() bool { return a.s.o.Bodies.Held() > share-builderprotocol.MaxRequestBytes-listener.RequestBytes })
	time.Sleep(100 * time.Millisecond) // sleep-ok: time for the others to take what they could
	if held := a.s.o.Bodies.Held(); held > share {
		t.Fatalf("what a home says holds %d, past its share of %d", held, share)
	}
	b.builtWhole("another home's bodies do not come")
	a.k.set(func() { delete(a.k.homes, a.home) })
	began := time.Now()
	waitFor(t, "the end of what never came", func() bool { return a.s.o.Bodies.Held() == 0 })
	if took := time.Since(began); took > listener.BodyTimeout/2 {
		t.Fatalf("it ended %v after its home was known no more", took)
	}
	b.builtWhole("a home's bodies have ended")
}

// A build has its body's room until it is over, since it has its sources; one
// refused before it begins has none.
func TestABuildHasItsBodysRoomUntilItIsOver(t *testing.T) {
	r := startService(t, nil, nil)
	body := rustBody("ath_a", time.Minute)
	c := r.build(body)
	sp := r.k.spawned(t)
	sp.events <- attached()
	if held := r.s.o.Bodies.Held(); held != listener.RequestBytes+int64(len(body)) {
		t.Fatalf("a build that runs has %d for a body of %d", held, len(body))
	}
	r.finishes(c, sp)
	waitFor(t, "the room of the build that is over", func() bool { return r.s.o.Bodies.Held() == 0 })
	// A build whose client left is over once the keeper says so, not before.
	left, sp := r.running("ath_a", time.Minute)
	_ = left.c.Close()
	waitFor(t, "the release", func() bool { return len(sp.releasedWith()) > 0 })
	time.Sleep(50 * time.Millisecond) // sleep-ok: time for the request to end, whose caller has left
	if held := r.s.o.Bodies.Held(); held != listener.RequestBytes+int64(len(body)) {
		t.Fatalf("a build that is not over, whose client left, has %d for a body of %d", held, len(body))
	}
	sp.events <- released()
	waitFor(t, "the room of the build that was released", func() bool { return r.s.o.Bodies.Held() == 0 })
	for _, refused := range [][]byte{[]byte("{}"), rustBody("ath_a", -time.Minute)} {
		if resp, err := r.attempt(refused, r.header(refused, fmt.Sprint("n_", len(refused)))); err != nil || resp.StatusCode == http.StatusOK {
			t.Fatalf("%.40s: answered %v, %v", refused, resp, err)
		}
		waitFor(t, "the room of the build that was refused", func() bool { return r.s.o.Bodies.Held() == 0 })
	}
}

// A request there is no room for is refused unavailable before its body, and one
// that would hold more than a home may once it is read malformed; every request
// the wire allows by its length has room in a home's share.
func TestARequestWithNoRoomForItsBodyIsRefused(t *testing.T) {
	if share := *locusroles.Builds.Memory.BodiesShare; share < builderprotocol.MaxRequestBytes+listener.RequestBytes {
		t.Fatalf("a home's share is %d, and a request may be %d", share, builderprotocol.MaxRequestBytes)
	}
	r := startService(t, func(o *ServiceOptions) { o.Bodies = count.Shared(1<<20, 64<<10) }, nil)
	c := r.begins(64<<10, "")
	_ = c.SetReadDeadline(time.Now().Add(bounded))
	resp, err := http.ReadResponse(bufio.NewReader(c), nil)
	if err != nil {
		t.Fatal(err)
	}
	line, _ := io.ReadAll(resp.Body)
	if want := builderprotocol.Unavailable("the builder has no room for the request"); resp.StatusCode != want.Status() || string(line) != refusalBytes(t, want)+"\n" {
		t.Fatalf("a request with no room for its body was answered %d %s", resp.StatusCode, line)
	}
	dense := []byte("[" + strings.Repeat("0,", 1000) + "0]")
	status, answer := post(t, r.addr, builderprotocol.BuildRoute, dense, r.header(dense, "n_dense"))
	if want := builderprotocol.Malformed("the request holds more values than are read"); status != want.Status() || answer != refusalBytes(t, want)+"\n" {
		t.Fatalf("a request of too many values was answered %d %s", status, answer)
	}
	if held := r.s.o.Bodies.Held(); held != 0 {
		t.Fatalf("%d are held for requests that were refused", held)
	}
}
