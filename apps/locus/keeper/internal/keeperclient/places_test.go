// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package keeperclient

import (
	"context"
	"errors"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

// Places, asks and tokens against a peer keeper.

// placeAsync asks for the place id and answers it on the channel returned.
func placeAsync(c *Client, ctx context.Context, id string) <-chan placeAnswer {
	answered := make(chan placeAnswer, 1)
	go func() {
		p, err := c.Place(ctx, protocol.Request{ID: id, Kind: protocol.KindWarm})
		answered <- placeAnswer{p, err}
	}()
	return answered
}

// lateAnswerReachesNoOne has the keeper answer id placed late, and holds
// that the answer reached no one: once a later reply's answer arrives,
// the reader has passed the late one, and nothing of id is followed.
func lateAnswerReachesNoOne(t *testing.T, c *Client, p *peer, id string) {
	t.Helper()
	p.reply(t, protocol.NewPlaced(id, 1<<20))
	got := make(chan error, 1)
	go func() {
		_, err := c.Ask(context.Background(), protocol.Request{Type: protocol.TypePool, Pool: "runner"})
		got <- err
	}()
	req := p.request(t)
	p.reply(t, protocol.NewPoolReply(req.ID, "runner", 1, 1, 0))
	if err := <-got; err != nil {
		t.Fatal(err)
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.asks[id] != nil || c.places[id] != nil {
		t.Fatalf("the client follows %s after its late answer", id)
	}
}

type placeAnswer struct {
	p   *Place
	err error
}

func placed(t *testing.T, c *Client, p *peer, id string) *Place {
	t.Helper()
	answered := placeAsync(c, context.Background(), id)
	if req := p.request(t); req.Type != protocol.TypePlace || req.ID != id {
		t.Fatalf("sent %+v", req)
	}
	p.reply(t, protocol.NewPlaced(id, 7<<20))
	a := <-answered
	if a.err != nil || a.p.MemoryBytes != 7<<20 {
		t.Fatalf("placed answered %+v %v", a.p, a.err)
	}
	return a.p
}

// A place refused for room is the keeper's no_memory, carrying what held
// the pool.
func TestAPlaceRefusedForRoomCarriesWhatHeldThePool(t *testing.T) {
	c, p, _ := newPeer(t)
	answered := placeAsync(c, context.Background(), "pl-1")
	p.request(t)
	held := protocol.Held{Need: 800 << 20, Free: 256 << 20, Mine: []protocol.Holding{{Kind: protocol.KindRun, Bytes: 144 << 20}}, Others: 1 << 30}
	p.reply(t, protocol.NewNoMemory("pl-1", held))
	var refusal *Refusal
	if err := (<-answered).err; !errors.As(err, &refusal) || refusal.Code != protocol.CodeNoMemory || refusal.Held == nil ||
		refusal.Held.Need != held.Need || refusal.Held.Free != held.Free || refusal.Held.Others != held.Others || len(refusal.Held.Mine) != 1 {
		t.Fatalf("a place refused for room: %v %+v", err, refusal)
	}
}

// A place of an id the client follows, a place's or a request's, is refused
// unasked.
func TestAPlaceOfAnIDTheClientFollowsIsRefusedUnasked(t *testing.T) {
	c, p, _ := newPeer(t)
	placed(t, c, p, "pl-1")
	// Bounded, so a client that asks instead of refusing fails here and
	// does not wait out the test binary's own limit.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if _, err := c.Place(ctx, protocol.Request{ID: "pl-1", Kind: protocol.KindWarm}); !errors.Is(err, ErrInFlight) {
		t.Fatalf("a place of an id followed: %v", err)
	}
	_ = p.conn.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
	if line, err := p.lines.ReadBytes('\n'); err == nil {
		t.Fatalf("sent %s", line)
	}
}

// Drop sends the keeper's drop of a place no spawn named, and sends nothing
// for one a spawn named, which the spawn's release frees.
func TestDropFreesAPlaceNoSpawnNamedAndLeavesOneASpawnNamed(t *testing.T) {
	c, p, _ := newPeer(t)
	placed(t, c, p, "pl-2")
	c.Drop("pl-2")
	if req := p.request(t); req.Type != protocol.TypeDrop || req.Place != "pl-2" {
		t.Fatalf("drop sent %+v", req)
	}
	placed(t, c, p, "pl-1")
	attachedSpawn(t, c, p)
	c.Drop("pl-1")
	_ = p.conn.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
	if line, err := p.lines.ReadBytes('\n'); err == nil {
		t.Fatalf("a drop of a place a spawn named was sent: %s", line)
	}
}

// A place whose caller stopped waiting before it was answered is dropped,
// and the keeper's late answer reaches no one.
func TestAPlaceWhoseCallerStoppedWaitingIsDropped(t *testing.T) {
	c, p, _ := newPeer(t)
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	answered := placeAsync(c, ctx, "pl-3")
	if req := p.request(t); req.Type != protocol.TypePlace || req.ID != "pl-3" {
		t.Fatalf("sent %+v", req)
	}
	if err := (<-answered).err; !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("a place whose caller stopped waiting: %v", err)
	}
	if req := p.request(t); req.Type != protocol.TypeDrop || req.Place != "pl-3" {
		t.Fatalf("after the caller stopped waiting, sent %+v", req)
	}
	lateAnswerReachesNoOne(t, c, p, "pl-3")
}

// A drop of a place still waiting for the keeper answers it dropped, and the
// keeper's late `placed` is taken by no one.
func TestADropWhileAPlaceWaitsAnswersItDropped(t *testing.T) {
	c, p, _ := newPeer(t)
	answered := placeAsync(c, context.Background(), "pl-9")
	p.request(t)
	c.Drop("pl-9")
	if req := p.request(t); req.Type != protocol.TypeDrop || req.Place != "pl-9" {
		t.Fatalf("sent %+v", req)
	}
	select {
	case a := <-answered:
		if !errors.Is(a.err, ErrDropped) {
			t.Fatalf("the waiting place was answered %+v %v at its drop", a.p, a.err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the waiting place was not answered at its drop")
	}
	lateAnswerReachesNoOne(t, c, p, "pl-9")
}

// A give_way reaches the place's own GiveWay while no spawn has named it,
// then the spawn that named it, and is logged for a place the client does
// not follow.
func TestAGiveWayReachesWhoeverFollowsItsPlace(t *testing.T) {
	c, p, log := newPeer(t)
	pl := placed(t, c, p, "pl-1")
	p.reply(t, protocol.NewGiveWay("pl-1"))
	select {
	case <-pl.GiveWay():
	case <-time.After(5 * time.Second):
		t.Fatal("a give_way of a place no spawn named reached no one")
	}
	sp, _ := attachedSpawn(t, c, p)
	p.reply(t, protocol.NewGiveWay("pl-1"))
	if e := next(t, sp); e.Kind != EventGiveWay {
		t.Fatalf("the spawn that named the place heard %+v", e)
	}
	select {
	case <-pl.GiveWay():
		t.Fatal("the place's own GiveWay heard a give_way after a spawn named it")
	case <-time.After(200 * time.Millisecond): // sleep-ok: the give_way reached the spawn; the place's channel stays empty
	}
	p.reply(t, protocol.NewGiveWay("pl-unknown"))
	for deadline := time.Now().Add(5 * time.Second); !strings.Contains(log.String(), "does not follow"); {
		if time.Now().After(deadline) {
			t.Fatalf("the log: %s", log)
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded poll for the reader's log line
	}
}

// A second spawn naming a place a spawn holds, which the keeper refuses,
// leaves the place's give_way to the first.
func TestASecondSpawnNamingAPlaceLeavesItsGiveWayToTheFirst(t *testing.T) {
	c, p, _ := newPeer(t)
	placed(t, c, p, "pl-1")
	sp, _ := attachedSpawn(t, c, p)
	second, err := c.Spawn(protocol.Request{Place: "pl-1", Pool: "runner", Argv: []string{"/bin/runner"}, Control: true})
	if err != nil {
		t.Fatal(err)
	}
	req := p.request(t)
	p.reply(t, protocol.NewError(req.ID, "", protocol.CodeBadRequest))
	if e := next(t, second); e.Kind != EventRefused {
		t.Fatalf("heard %+v", e)
	}
	p.reply(t, protocol.NewGiveWay("pl-1"))
	if e := next(t, sp); e.Kind != EventGiveWay {
		t.Fatalf("heard %+v", e)
	}
}

// An ask whose caller has stopped waiting before it is written is not
// written, and one unanswered by its instant is answered so, its late
// answer reaching no one.
func TestAnAskPastItsInstantIsNotSentAndAnUnansweredOneIsForgotten(t *testing.T) {
	c, p, _ := newPeer(t)
	gone, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := c.Ask(gone, protocol.Request{Type: protocol.TypeAssign, Place: "pl-1", Kind: protocol.KindRun}); !errors.Is(err, context.Canceled) {
		t.Fatalf("an assign past its instant: %v", err)
	}
	ctx, stop := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer stop()
	if _, err := c.Ask(ctx, protocol.Request{Type: protocol.TypeAssign, Place: "pl-1", Kind: protocol.KindRun}); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("an assign unanswered: %v", err)
	}
	req := p.request(t)
	if req.Type != protocol.TypeAssign {
		t.Fatalf("the first request the keeper read is %+v", req)
	}
	p.reply(t, protocol.NewAssigned(req.ID))
	got := make(chan error, 1)
	go func() {
		_, err := c.Ask(context.Background(), protocol.Request{Type: protocol.TypeMeasure, Place: "pl-1"})
		got <- err
	}()
	if again := p.request(t); again.Type != protocol.TypeMeasure || again.ID == req.ID {
		t.Fatalf("sent %+v after %s", again, req.ID)
	}
}

// A measure is answered with the keeper's reading, whose the place is and
// its age, and a report with the role's page of counters.
func TestAMeasureAndAReportAreAnswered(t *testing.T) {
	c, p, _ := newPeer(t)
	type asked struct {
		reply any
		err   error
	}
	got := make(chan asked, 1)
	go func() {
		r, err := c.Ask(context.Background(), protocol.Request{Type: protocol.TypeMeasure, Place: "pl-1"})
		got <- asked{r, err}
	}()
	req := p.request(t)
	whose := protocol.Whose{Kind: protocol.KindProgram, Athanor: "ath_a", Subject: "mcp_b"}
	p.reply(t, protocol.NewMeasured(req.ID, whose, protocol.Reading{Bytes: 256 << 20, Lesser: true}, 412))
	a := <-got
	m, ok := a.reply.(protocol.Measured)
	if a.err != nil || !ok || m.Whose != whose || m.Bytes != 256<<20 || !m.Lesser || m.AgeMs != 412 {
		t.Fatalf("the measure answered %#v %v", a.reply, a.err)
	}
	go func() {
		r, err := c.Ask(context.Background(), protocol.Request{Type: protocol.TypeReport, After: protocol.AfterRev(6)})
		got <- asked{r, err}
	}()
	req = p.request(t)
	if rev, isRev := req.After.Rev(); !isRev || rev != 6 {
		t.Fatalf("the report sent %+v", req)
	}
	report := protocol.Report{Boot: strings.Repeat("5f", 16), Budget: 1 << 30, Work: 1 << 29, Wall: protocol.WallGiven,
		Counters: []protocol.Counter{{Rev: 7, Day: "2026-11-27", Kind: protocol.KindRun, Bytes: 1 << 20}}}
	p.reply(t, protocol.NewReported(req.ID, report))
	a = <-got
	r, ok := a.reply.(protocol.Reported)
	if a.err != nil || !ok || r.Report.Boot != report.Boot || len(r.Report.Counters) != 1 || r.Report.Counters[0].Rev != 7 {
		t.Fatalf("the report answered %#v %v", a.reply, a.err)
	}
}

// A connection presenting a token the client does not follow is closed.
func TestAConnectionPresentingAnUnknownTokenIsClosed(t *testing.T) {
	c, _, _ := newPeer(t)
	relay, err := net.Dial("unix", c.attach)
	if err != nil {
		t.Fatal(err)
	}
	defer relay.Close()
	if err := frame.Write(relay, frame.StreamAttach, []byte(strings.Repeat("ab", 32))); err != nil {
		t.Fatal(err)
	}
	_ = relay.SetReadDeadline(time.Now().Add(5 * time.Second))
	if n, err := relay.Read(make([]byte, 1)); n != 0 || err == nil || errors.Is(err, context.DeadlineExceeded) || strings.Contains(err.Error(), "timeout") {
		t.Fatalf("a connection presenting an unknown token: read %d %v", n, err)
	}
}

// A disk's removal is asked as every ask is, and answered by its `disk`
// reply; one whose caller stopped waiting reaches no one when it comes.
func TestADiskRemovalIsAnsweredByItsDiskReply(t *testing.T) {
	c, p, _ := newPeer(t)
	type answered struct {
		reply any
		err   error
	}
	got := make(chan answered, 1)
	ask := func(ctx context.Context) {
		go func() {
			reply, err := c.Ask(ctx, protocol.Request{Type: protocol.TypeDiskRemove, Athanor: "ath_1"})
			got <- answered{reply, err}
		}()
	}
	ask(context.Background())
	req := p.request(t)
	if req.Type != protocol.TypeDiskRemove || req.Athanor != "ath_1" || req.ID == "" {
		t.Fatalf("sent %+v", req)
	}
	p.reply(t, protocol.NewDiskReply(req.ID, protocol.DiskRemoving))
	select {
	case a := <-got:
		if a.err != nil || a.reply != protocol.NewDiskReply(req.ID, protocol.DiskRemoving) {
			t.Fatalf("answered %+v %v", a.reply, a.err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the removal's disk reply reached no one")
	}

	ctx, cancel := context.WithCancel(context.Background())
	ask(ctx)
	late := p.request(t)
	cancel()
	if a := <-got; !errors.Is(a.err, context.Canceled) {
		t.Fatalf("a removal whose caller left answered %v", a.err)
	}
	p.reply(t, protocol.NewDiskReply(late.ID, protocol.DiskRemoved))
	// A pool read answered after it: the reader has passed the late reply.
	go func() {
		reply, err := c.Ask(context.Background(), protocol.Request{Type: protocol.TypePool, Pool: "backends"})
		got <- answered{reply, err}
	}()
	pool := p.request(t)
	p.reply(t, protocol.NewPoolReply(pool.ID, "backends", 1, 1, 0))
	if a := <-got; a.err != nil {
		t.Fatal(a.err)
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.asks[late.ID] != nil {
		t.Fatalf("the client follows %s after its late answer", late.ID)
	}
}

// A host refused to a spawn reaches whoever follows it, by its name.
func TestARefusedHostReachesItsSpawn(t *testing.T) {
	c, p, _ := newPeer(t)
	placed(t, c, p, "pl-1")
	sp, _ := attachedSpawn(t, c, p)
	p.reply(t, protocol.NewHostRefused(sp.SpawnID(), protocol.RefusedHost{Host: "raw.githubusercontent.com", Reason: protocol.ReasonNotNamed}))
	if e := next(t, sp); e.Kind != EventHostRefused || e.Refused.Host != "raw.githubusercontent.com" {
		t.Fatalf("the spawn heard %+v", e)
	}
}
