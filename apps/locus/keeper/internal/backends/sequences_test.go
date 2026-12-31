// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"bufio"
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	stdlog "log"
	"net"
	"net/http"
	"reflect"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/protocol"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/recipient"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

// The service run from outside: the vector's listener, control_sequences
// and session_sequences cases, step by step, each against a role of its
// own on a scripted keeper and a scripted clock, over real connections;
// and fence_rejected's sequences, each refused at the message it names.

type vectors struct {
	KeyHex  string            `json:"key_hex"`
	Sync    json.RawMessage   `json:"sync"`
	Listen  []json.RawMessage `json:"listener"`
	Control []json.RawMessage `json:"control_sequences"`
	Session []json.RawMessage `json:"session_sequences"`
	Fences  []json.RawMessage `json:"fence_rejected"`
	// Reads is the key pair every case's service has.
	Reads struct {
		Boot       string `json:"boot"`
		Service    string `json:"service"`
		PrivateHex string `json:"private_key_hex"`
		Public     string `json:"public_key"`
		Statement  string `json:"statement"`
		Signature  string `json:"signature"`
	} `json:"recipient"`
}

// reads is the vectors' key pair as the service holds its own.
func (v vectors) reads(t *testing.T) Reader {
	t.Helper()
	raw, err := hex.DecodeString(v.Reads.PrivateHex)
	if err != nil {
		t.Fatal(err)
	}
	own, err := recipient.OwnOf(raw)
	if err != nil || own.Public() != v.Reads.Public {
		t.Fatalf("the vectors' key pair is %q, %v", own.Public(), err)
	}
	return Reader{Own: own, Service: v.Reads.Service, Signature: v.Reads.Signature}
}

type seqCase struct {
	Name      string                     `json:"name"`
	Why       string                     `json:"why"`
	Given     given                      `json:"given"`
	Steps     []step                     `json:"steps"`
	KeeperSaw map[string]json.RawMessage `json:"keeper_saw"`
}

type given struct {
	Boot        string          `json:"boot"`
	SessionIDs  []string        `json:"session_ids"`
	Keyless     bool            `json:"keyless"`
	NoncesHeld  int             `json:"nonces_held"`
	AnswerRoom  *int64          `json:"answer_room"`
	Keeper      keeperGiven     `json:"keeper"`
	Pool        json.RawMessage `json:"pool"`
	Room        *protocol.Held  `json:"room"`
	StderrBytes int             `json:"stderr_bytes"`
}

type step struct {
	ID       string          `json:"id"`
	Route    string          `json:"route"`
	Method   string          `json:"method"`
	Path     string          `json:"path"`
	Now      int64           `json:"now"`
	Headers  [][2]string     `json:"headers"`
	Header   string          `json:"header"` // a fence message's auth header
	Body     json.RawMessage `json:"body"`
	Declared *int            `json:"declared"`
	Chunked  bool            `json:"chunked"`
	Status   int             `json:"status"`
	Answer   *string         `json:"answer"`
	Closes   bool            `json:"closes"`
	AnswerOf string          `json:"answer_of"`
	ReadBody *bool           `json:"read_body"`
	Hold     bool            `json:"hold"`

	AdvanceMs     *int64                     `json:"advance_ms"`
	Process       *process                   `json:"process"`
	KeeperAnswers string                     `json:"keeper_answers"`
	AnswerRoom    *int64                     `json:"answer_room"`
	Awaiting      string                     `json:"awaiting"`
	KeeperSaw     map[string]json.RawMessage `json:"keeper_saw"`
}

type process struct {
	Session string          `json:"session"`
	Stdout  json.RawMessage `json:"stdout"`
	Stderr  json.RawMessage `json:"stderr"`
	Exited  *struct {
		Code   *int    `json:"code"`
		Signal *string `json:"signal"`
		Memory *string `json:"memory"`
	} `json:"exited"`
	Released bool   `json:"released"`
	Relay    string `json:"relay"`
}

func loadVectors(t *testing.T) vectors {
	t.Helper()
	var v vectors
	wiretest.Load(t, "locus_backends.json", &v)
	return v
}

func decodeCases(t *testing.T, raws []json.RawMessage) []seqCase {
	t.Helper()
	cases := make([]seqCase, len(raws))
	for i, raw := range raws {
		if err := json.Unmarshal(raw, &cases[i]); err != nil {
			t.Fatalf("case %d: %v", i, err)
		}
	}
	return cases
}

func (v vectors) boot(t *testing.T) string {
	var s struct {
		Fields struct{ Boot string } `json:"fields"`
	}
	if err := json.Unmarshal(v.Sync, &s); err != nil || s.Fields.Boot == "" {
		t.Fatalf("the vector's sync names no boot: %v", err)
	}
	return s.Fields.Boot
}

func TestEveryListenerCase(t *testing.T) {
	runSections(t, func(v vectors) []json.RawMessage { return v.Listen })
}
func TestEveryControlSequence(t *testing.T) {
	runSections(t, func(v vectors) []json.RawMessage { return v.Control })
}
func TestEverySessionSequence(t *testing.T) {
	runSections(t, func(v vectors) []json.RawMessage { return v.Session })
}

func runSections(t *testing.T, section func(vectors) []json.RawMessage) {
	v := loadVectors(t)
	cases := decodeCases(t, section(v))
	if len(cases) == 0 {
		t.Fatal("no cases")
	}
	for _, c := range cases {
		t.Run(c.Name, func(t *testing.T) {
			r := newRig(t, v, c.Given)
			if c.Given.NoncesHeld > 0 {
				r.holdNonces(t, c.Steps, c.Given.NoncesHeld)
			}
			for i, st := range c.Steps {
				r.step(t, i, st)
			}
			if c.KeeperSaw != nil {
				r.saw(t, -1, c.KeeperSaw)
			}
		})
	}
}

// ————— a role of its own —————

type rig struct {
	t       *testing.T
	v       vectors
	boot    string
	clock   *testClock
	keeper  *scriptKeeper
	asked   *frontKeeper // what the service asks: keeper, or what a test puts before it
	homes   *testHomes
	svc     *Service
	count   *count.Count
	room    *count.Grant
	addr    string
	reading chan struct{} // a request's body began to be read

	mu      sync.Mutex
	pending map[string]*pendingRequest
	byAddr  map[string]*pendingRequest // a step's request by its connection's address
	parks   atomic.Int64               // requests that began to wait
}

type pendingRequest struct {
	done  chan struct{}
	res   result
	parks atomic.Int64 // its own waits begun
}

// parkKey carries a step's request in its context, so a wait the table
// tells is counted to the request that waits.
type parkKey struct{}

type result struct {
	status int
	body   string
	closes bool
	boot   string
	err    error
}

func newRig(t *testing.T, v vectors, g given) *rig {
	t.Helper()
	boot := g.Boot
	if boot == "" {
		boot = v.boot(t)
	}
	r := &rig{t: t, v: v, boot: boot, clock: newTestClock(1789305250000), pending: map[string]*pendingRequest{},
		byAddr: map[string]*pendingRequest{}, reading: make(chan struct{}, 16)}
	r.keeper = newScriptKeeper(t, g.Keeper, g.Pool, g.Room, g.StderrBytes)
	r.asked = &frontKeeper{r.keeper}
	r.homes = newTestHomes()
	if !g.Keyless { // a service holding no key of the home is one that does not know it
		r.homes.knows(vectorHome, v.KeyHex)
	}
	ids := append([]string{}, g.SessionIDs...)
	var idMu sync.Mutex
	r.count = count.Shared(int64(*locusroles.Backends.Memory.Answering), int64(*locusroles.Backends.Memory.AnsweringShare))
	ctx, cancel := context.WithCancel(context.Background())
	r.svc = New(ctx, Options{Keys: r.homes.keys(), Boot: boot, Reads: v.reads(t), Keeper: r.asked, Clock: r.clock, Count: r.count,
		Unread: *locusroles.Backends.Memory.Unread, Log: testLog{t},
		SessionID: func() string {
			idMu.Lock()
			defer idMu.Unlock()
			if len(ids) == 0 {
				if len(g.SessionIDs) > 0 {
					t.Errorf("the service minted more sessions than the case names")
				}
				return randomSessionID()
			}
			id := ids[0]
			ids = ids[1:]
			return id
		},
		parked: func(ctx context.Context) {
			r.parks.Add(1)
			if p, ok := ctx.Value(parkKey{}).(*pendingRequest); ok {
				p.parks.Add(1)
			}
		}})
	if g.AnswerRoom != nil {
		r.setRoom(*g.AnswerRoom)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	r.addr = ln.Addr().String()
	srv := listener.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		req.Body = &signalBody{ReadCloser: req.Body, reading: r.reading}
		r.mu.Lock()
		p := r.byAddr[req.RemoteAddr]
		r.mu.Unlock()
		if p != nil {
			req = req.WithContext(context.WithValue(req.Context(), parkKey{}, p))
		}
		r.svc.ServeHTTP(w, req)
	}), stdlog.New(io.Discard, "", 0))
	go func() { _ = srv.Serve(listener.Accepting(ln)) }()
	t.Cleanup(func() {
		_ = srv.Close()
		cancel()
		r.svc.mu.Lock()
		defer r.svc.mu.Unlock()
		for _, d := range r.svc.doors {
			if d.part != nil {
				d.part.t.running.Wait()
			}
		}
	})
	return r
}

// signalBody tells the rig when a request's body is first read: its
// header passed every check made before the body.
type signalBody struct {
	io.ReadCloser
	reading chan struct{}
	once    sync.Once
}

func (b *signalBody) Read(p []byte) (int, error) {
	b.once.Do(func() {
		select {
		case b.reading <- struct{}{}:
		default:
		}
	})
	return b.ReadCloser.Read(p)
}

type testLog struct{ t *testing.T }

func (l testLog) Info(format string, args ...any)  {}
func (l testLog) Warn(format string, args ...any)  { l.t.Logf("warn: "+format, args...) }
func (l testLog) Error(format string, args ...any) { l.t.Logf("error: "+format, args...) }

// setRoom leaves the answering count room bytes: the rig holds the rest.
func (r *rig) setRoom(room int64) {
	if r.room != nil {
		r.room.Return()
		r.room = nil
	}
	bound := int64(*locusroles.Backends.Memory.Answering)
	if room < bound {
		g, ok := r.count.Ask(context.Background(), bound-room)
		if !ok {
			r.t.Fatal("the rig could not hold the answering count")
		}
		r.room = g
	}
}

// ————— steps —————

func (r *rig) step(t *testing.T, i int, st step) {
	t.Helper()
	where := fmt.Sprintf("step %d", i)
	switch {
	case st.AdvanceMs != nil:
		r.clock.Advance(ms(*st.AdvanceMs))
	case st.Process != nil:
		r.process(t, where, *st.Process)
	case st.KeeperAnswers != "":
		kind := map[string]string{"place": "places", "spawn": "spawns"}[st.KeeperAnswers]
		if kind == "" {
			kind = st.KeeperAnswers
		}
		r.keeper.answerHeld(kind, *st.Answer)
	case st.AnswerRoom != nil:
		r.setRoom(*st.AnswerRoom)
	case st.KeeperSaw != nil:
		r.saw(t, i, st.KeeperSaw)
	case st.Awaiting != "":
		p := r.pendingOf(t, where, st.Awaiting)
		select {
		case <-p.done:
			t.Fatalf("%s: %s was answered %d %s before it was due", where, st.Awaiting, p.res.status, p.res.body)
		case <-time.After(200 * time.Millisecond): // sleep-ok: every bound of the role runs on the scripted clock, so an answer due to no step comes within microseconds of the step that wrongly caused it
		}
	case st.AnswerOf != "":
		p := r.pendingOf(t, where, st.AnswerOf)
		select {
		case <-p.done:
		case <-time.After(10 * time.Second):
			t.Fatalf("%s: %s was not answered", where, st.AnswerOf)
		}
		r.expect(t, where+" ("+st.AnswerOf+")", st, p.res)
	case st.ID != "":
		p := &pendingRequest{done: make(chan struct{})}
		r.mu.Lock()
		r.pending[st.ID] = p
		r.mu.Unlock()
		r.setNow(st)
		go func() {
			p.res = r.send(st, nil, p)
			close(p.done)
		}()
		// The next step goes once this request waits, all it did applied,
		// or once it was answered.
		for deadline := time.Now().Add(10 * time.Second); p.parks.Load() == 0; {
			select {
			case <-p.done:
				return
			case <-time.After(200 * time.Microsecond): // sleep-ok: a bounded poll for the request's wait
			}
			if time.Now().After(deadline) {
				t.Fatalf("%s: %s neither waited nor was answered", where, st.ID)
			}
		}
	default:
		r.setNow(st)
		r.expect(t, where, st, r.send(st, nil, nil))
	}
}

func (r *rig) setNow(st step) {
	if st.Now > 0 {
		r.clock.Set(time.UnixMilli(st.Now))
	}
}

func (r *rig) pendingOf(t *testing.T, where, id string) *pendingRequest {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.pending[id]
	if p == nil {
		t.Fatalf("%s: no request %s was sent", where, id)
	}
	return p
}

func (r *rig) expect(t *testing.T, where string, st step, res result) {
	t.Helper()
	if res.err != nil {
		t.Fatalf("%s: %v", where, res.err)
	}
	if res.status != st.Status || st.Answer != nil && res.body != *st.Answer || res.closes != st.Closes {
		t.Fatalf("%s: answered %d %s (closes %v), want %d %s (closes %v)", where, res.status, res.body, res.closes,
			st.Status, deref(st.Answer), st.Closes)
	}
	if res.boot != r.boot {
		t.Fatalf("%s: answered under boot %q", where, res.boot)
	}
}

func deref(s *string) string {
	if s == nil {
		return "(any)"
	}
	return *s
}

// process pushes what the keeper reports of a session's spawn.
func (r *rig) process(t *testing.T, where string, p process) {
	r.keeper.mu.Lock()
	sp := r.keeper.spawns[p.Session]
	r.keeper.mu.Unlock()
	if sp == nil {
		t.Fatalf("%s: the keeper made no spawn for %s", where, p.Session)
	}
	var events []keeperclient.Event
	if p.Stdout != nil {
		events = append(events, keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamStdout, Data: bodyBytes(t, p.Stdout)})
	}
	if p.Stderr != nil {
		events = append(events, keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamStderr, Data: bodyBytes(t, p.Stderr)})
	}
	switch p.Relay {
	case "lost":
		events = append(events, keeperclient.Event{Kind: keeperclient.EventRelayFault})
	case "not_attached":
		events = append(events, keeperclient.Event{Kind: keeperclient.EventRelayFault, Code: NotAttached})
	}
	if e := p.Exited; e != nil {
		events = append(events, keeperclient.Event{Kind: keeperclient.EventExited, SpawnID: sp.spawnID,
			Exit: protocol.Exited{Code: e.Code, Signal: e.Signal, Memory: e.Memory}})
	}
	if p.Released {
		sp.released()
		events = append(events, keeperclient.Event{Kind: keeperclient.EventReleased, SpawnID: sp.spawnID})
	}
	sp.push(t, events...)
}

// saw waits, within a bound, until the keeper's account is as named.
func (r *rig) saw(t *testing.T, i int, want map[string]json.RawMessage) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for {
		got := r.keeper.saw()
		diff := ""
		for name, raw := range want {
			var w any
			_ = json.Unmarshal(raw, &w)
			g, _ := json.Marshal(got[name])
			var gv any
			_ = json.Unmarshal(g, &gv)
			if !reflect.DeepEqual(w, gv) {
				diff += fmt.Sprintf(" %s: %s, want %s;", name, g, raw)
			}
		}
		if diff == "" {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("keeper_saw at step %d:%s", i, diff)
		}
		time.Sleep(time.Millisecond) // sleep-ok: polls the keeper's account for the role's last asks, bounded
	}
}

// bodyBytes is a body given as text, or as {repeat, bytes}.
func bodyBytes(t *testing.T, raw json.RawMessage) []byte {
	if len(raw) == 0 || string(raw) == "null" {
		return nil
	}
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return []byte(s)
	}
	var rep struct {
		Repeat string `json:"repeat"`
		Bytes  int    `json:"bytes"`
	}
	if err := json.Unmarshal(raw, &rep); err != nil {
		t.Fatalf("a body of neither form: %s", raw)
	}
	return bytes.Repeat([]byte(rep.Repeat), rep.Bytes)
}

// ————— a request on a connection of its own —————

var routePaths = map[string]string{"health": lb.HealthRoute, "control": lb.ControlRoute, "session": lb.SessionRoute,
	"close": lb.CloseRoute}

// send sends st on a connection of its own and reads its answer. A held
// request (held not nil) has its head sent, then waits for held before
// its body is. A step's request p has the waits it begins counted to it.
func (r *rig) send(st step, held <-chan struct{}, p *pendingRequest) result {
	conn, err := net.Dial("tcp", r.addr)
	if err != nil {
		return result{err: err}
	}
	defer conn.Close()
	if p != nil {
		addr := conn.LocalAddr().String()
		r.mu.Lock()
		r.byAddr[addr] = p
		r.mu.Unlock()
		defer func() {
			r.mu.Lock()
			delete(r.byAddr, addr)
			r.mu.Unlock()
		}()
	}
	_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
	method, path := "POST", routePaths[st.Route]
	if st.Method != "" {
		method = st.Method
	}
	if st.Path != "" {
		path = st.Path
	}
	body := bodyBytes(r.t, st.Body)
	var head bytes.Buffer
	fmt.Fprintf(&head, "%s %s HTTP/1.1\r\nHost: %s\r\n", method, path, r.addr)
	headers := st.Headers
	if st.Header != "" {
		headers = [][2]string{{macenvelope.AuthHeader, st.Header}}
	}
	for _, h := range headers {
		fmt.Fprintf(&head, "%s: %s\r\n", h[0], h[1])
	}
	switch {
	case st.Chunked:
		head.WriteString("Transfer-Encoding: chunked\r\n\r\n")
	case st.Declared != nil:
		fmt.Fprintf(&head, "Content-Length: %d\r\n\r\n", *st.Declared)
	default:
		fmt.Fprintf(&head, "Content-Length: %d\r\n\r\n", len(body))
	}
	if _, err := conn.Write(head.Bytes()); err != nil {
		return result{err: err}
	}
	writeBody := func() {
		if st.Chunked {
			for len(body) > 0 {
				n := min(len(body), 64<<10)
				if _, err := fmt.Fprintf(conn, "%x\r\n%s\r\n", n, body[:n]); err != nil {
					return
				}
				body = body[n:]
			}
			_, _ = io.WriteString(conn, "0\r\n\r\n")
			return
		}
		if st.Declared == nil || *st.Declared == len(body) {
			_, _ = conn.Write(body)
		}
	}
	if held != nil {
		<-held
	}
	go writeBody()
	resp, err := http.ReadResponse(bufio.NewReader(conn), &http.Request{Method: method})
	if err != nil {
		return result{err: err}
	}
	answer, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	return result{status: resp.StatusCode, body: string(answer), closes: resp.Close, boot: resp.Header.Get(lb.BootHeader)}
}

// ————— fence_rejected —————

type fenceCase struct {
	Name     string `json:"name"`
	Refusal  string `json:"refusal"`
	Given    given  `json:"given"`
	Sequence []step `json:"sequence"`
}

// Every fence_rejected sequence, against a fresh role at the vectors'
// boot: each message answered at its status until the refused one, the
// held message if one is held (its head sent first, its body once every
// later message is answered), else the last; that one refused with its
// code, its body unread where read_body is false.
func TestEveryFenceSequence(t *testing.T) {
	v := loadVectors(t)
	for _, raw := range v.Fences {
		var c fenceCase
		if err := json.Unmarshal(raw, &c); err != nil {
			t.Fatal(err)
		}
		t.Run(c.Name, func(t *testing.T) {
			r := newRig(t, v, c.Given)
			if c.Given.NoncesHeld > 0 {
				r.holdNonces(t, c.Sequence, c.Given.NoncesHeld)
			}
			r.fence(t, c)
		})
	}
}

func (r *rig) fence(t *testing.T, c fenceCase) {
	refused := len(c.Sequence) - 1
	for i, m := range c.Sequence {
		if m.Hold {
			refused = i
		}
	}
	var heldDone chan result
	release := make(chan struct{})
	for i, m := range c.Sequence {
		if m.AdvanceMs != nil {
			r.clock.Advance(ms(*m.AdvanceMs))
			continue
		}
		r.setNow(m)
		if m.Hold {
			for len(r.reading) > 0 {
				<-r.reading
			}
			heldDone = make(chan result, 1)
			go func(m step) { heldDone <- r.send(m, release, nil) }(m)
			select {
			case <-r.reading:
			case <-time.After(10 * time.Second):
				t.Fatalf("message %d's body was never read", i)
			}
			continue
		}
		r.keeper.heard(t)
		res := r.send(m, nil, nil)
		if i == refused {
			r.refusedAs(t, i, c, m, res)
			return
		}
		if res.err != nil || res.status != m.Status {
			t.Fatalf("message %d: answered %d %s (%v), want %d", i, res.status, res.body, res.err, m.Status)
		}
	}
	if heldDone != nil {
		close(release)
		r.refusedAs(t, refused, c, c.Sequence[refused], <-heldDone)
	}
}

func (r *rig) refusedAs(t *testing.T, i int, c fenceCase, m step, res result) {
	t.Helper()
	status, _ := lb.Status(c.Refusal)
	var answer struct {
		Error string `json:"error"`
	}
	_ = json.Unmarshal([]byte(res.body), &answer)
	unread := m.ReadBody != nil && !*m.ReadBody
	if res.err != nil || res.status != status || answer.Error != c.Refusal || res.closes != unread {
		t.Fatalf("message %d: answered %d %s (closes %v, %v), want %s at %d (closes %v)", i, res.status, res.body,
			res.closes, res.err, c.Refusal, status, unread)
	}
}

// holdNonces fills the nonces of the owner version the case's first
// session message or close names with n live ones, as given.nonces_held.
func (r *rig) holdNonces(t *testing.T, steps []step, n int) {
	for _, st := range steps {
		header := st.Header
		for _, h := range st.Headers {
			if strings.EqualFold(h[0], macenvelope.AuthHeader) {
				header = h[1]
			}
		}
		if header == "" || st.Route != "session" && st.Route != "close" {
			continue
		}
		root, _ := macenvelope.DecodeRoot(r.v.KeyHex)
		inv, _, reason := lb.NewKeys(root).VerifyInvoke(header, st.Now)
		if reason != "" {
			continue
		}
		p := r.part(t, inv.Home)
		for i := 0; i < n; i++ {
			held := lb.Invoke{Owner: inv.Owner, Nonce: "held-" + strconv.Itoa(i), Ts: uint64(st.Now) + 3_600_000}
			if code := claim(p.nonces, held, st.Now); code != "" {
				t.Fatalf("the rig could not hold nonce %d: %s", i, code)
			}
		}
		return
	}
	t.Fatal("no session message names the owner whose nonces are held")
}

// claim claims inv's nonce at now as an admitted request does, its header
// taken as judged.
func claim(n *nonces, inv lb.Invoke, now int64) string {
	_, _, code := n.admit(now, func(int64) (lb.Invoke, string) { return inv, "" })
	return code
}
