// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bufio"
	"context"
	"fmt"
	"io"
	stdlog "log"
	"net"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// The runtime role's report on the pool wire, at its listener over HTTP, as
// locus_pool.json's listener cases say.

// answered is one answer read off a connection.
type answered struct {
	status int
	header http.Header
	close  bool // the answer said the connection closes
	body   string
}

// reportKeeper answers the runtime role's report asks as the test says.
type reportKeeper struct {
	answer func(protocol.Request) (any, error)
	asked  chan protocol.Request
}

func (k *reportKeeper) Place(context.Context, protocol.Request) (Placed, error) {
	return Placed{}, &keeperclient.Refusal{Code: protocol.CodeUnavailable}
}

func (k *reportKeeper) Ask(_ context.Context, req protocol.Request) (any, error) {
	k.asked <- req
	return k.answer(req)
}

func (k *reportKeeper) Spawn(protocol.Request) (Spawn, error) {
	return nil, &keeperclient.Refusal{Code: protocol.CodeUnavailable}
}

func (k *reportKeeper) Drop(string) {}

// bareListener is a listener of a service whose keeper is k and whose
// worker key is keyHex, with no pool: what the pool route and the routes
// that reach no runner need.
func bareListener(t *testing.T, keyHex string, k Keeper) (string, *testLog) {
	t.Helper()
	c, err := NewCredentials(testService, keyHex, "http://127.0.0.1:9")
	if err != nil {
		t.Fatal(err)
	}
	log := &testLog{}
	s := &Service{o: ServiceOptions{Credentials: c, Boot: testBoot, Keeper: k, Log: log,
		Nonces: nonceTable{}}, ctx: context.Background()}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := listener.NewServer(s.Handler(), stdlog.New(io.Discard, "", 0))
	go func() { _ = srv.Serve(ln) }()
	t.Cleanup(func() { _ = srv.Close() })
	return ln.Addr().String(), log
}

// nonceTable is a table that has seen no nonce.
type nonceTable struct{}

func (nonceTable) Fresh(string, int64) bool { return true }

// poolEnvelope is the runtime's pool envelope, as Prima.LocusPool signs it.
func poolHeader(t *testing.T, prefix string, key macenvelope.Key, ts int64, body []byte) string {
	t.Helper()
	e := macenvelope.Envelope{Prefix: prefix, Kind: "pool", Fields: []macenvelope.Field{{Name: "ts", Type: macenvelope.Integer}}}
	h, err := e.Header(key, macenvelope.Message{"ts": uint64(ts)}, body)
	if err != nil {
		t.Fatal(err)
	}
	return h
}

// Every listener case of locus_pool.json is answered as it says through
// the runtime's listener: its status, its bytes, and whether the
// connection closes; the keeper is asked only for a request that reads,
// after the rev it names.
func TestEveryPoolListenerCaseIsAnsweredAsItSays(t *testing.T) {
	var v struct {
		Wire struct {
			KeyHex   string `json:"key_hex"`
			Answer   string `json:"answer"`
			Listener []struct {
				Why           string  `json:"why"`
				HTTP          bool    `json:"http"`
				Header        string  `json:"header"`
				HeaderText    string  `json:"header_text"`
				Body          string  `json:"body"`
				ContentLength *int    `json:"content_length"`
				Keeper        string  `json:"keeper"`
				Status        int     `json:"status"`
				Error         *string `json:"error"`
				Answer        *string `json:"answer"`
				Refusal       *string `json:"refusal"`
				Unread        *int    `json:"unread"`
				Closed        bool    `json:"closed"`
			} `json:"listener"`
		} `json:"wire"`
	}
	vector(t, "locus_pool.json", &v)
	if len(v.Wire.Listener) < 15 {
		t.Fatalf("%d cases", len(v.Wire.Listener))
	}
	decoded, err := wirejson.Read([]byte(v.Wire.Answer))
	if err != nil {
		t.Fatal(err)
	}
	report, err := locuspool.ReadReport(decoded.(map[string]any)["report"])
	if err != nil {
		t.Fatal(err)
	}
	worker, _ := macenvelope.DecodeRoot(v.Wire.KeyHex)
	poolKey := locuspool.HeldPoolKey("runtime", worker)
	prefix := macenvelope.Label("runtime") + "/pool"
	for _, c := range v.Wire.Listener {
		k := &reportKeeper{asked: make(chan protocol.Request, 4)}
		switch c.Keeper {
		case "answers":
			k.answer = func(req protocol.Request) (any, error) {
				return protocol.NewReported(req.ID, protocolReport(report)), nil
			}
		case "refuses":
			k.answer = func(protocol.Request) (any, error) { return nil, &keeperclient.Refusal{Code: "bad_request"} }
		case "gone":
			k.answer = func(protocol.Request) (any, error) { return nil, keeperclient.ErrChannelLost }
		}
		addr, _ := bareListener(t, v.Wire.KeyHex, k)
		now := time.Now().UnixMilli()
		body := []byte(c.Body)
		var header string
		switch c.Header {
		case "signed":
			header = poolHeader(t, prefix, poolKey, now, body)
		case "text":
			header = c.HeaderText
		case "late":
			header = poolHeader(t, prefix, poolKey, now-locuspool.WindowMs-1000, body)
		case "other_service":
			header = poolHeader(t, macenvelope.Label("builds")+"/pool", locuspool.HeldPoolKey("runtime", worker), now, body)
		case "given_key":
			header = poolHeader(t, prefix, worker, now, body)
		case "other_body":
			header = poolHeader(t, prefix, poolKey, now, []byte(`{"v":2,"after":1}`))
		}
		a := postPool(t, addr, header, body, c.ContentLength)
		want := ""
		if c.Answer != nil {
			want = *c.Answer
		} else {
			want = `{"v":4,"error":"` + *c.Error + `"}`
		}
		if a.status != c.Status || a.body != want || a.close != c.Closed {
			t.Errorf("%s: answered %d %s (closes %v); want %d %s (closes %v)", c.Why, a.status, a.body, a.close, c.Status, want, c.Closed)
		}
		select {
		case req := <-k.asked:
			if rev, _ := req.After.Rev(); c.Status != 200 && c.Status != 503 || req.Type != protocol.TypeReport || rev != 41 {
				t.Errorf("%s: the keeper was asked %+v", c.Why, req)
			}
		default:
			if c.Status == 200 || c.Status == 503 {
				t.Errorf("%s: the keeper was not asked", c.Why)
			}
		}
	}
}

// postTo posts an unsigned empty body to path, and reads its answer.
func postTo(t *testing.T, addr, path string) answered {
	t.Helper()
	c, err := net.Dial("tcp4", addr)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if _, err := fmt.Fprintf(c, "POST %s HTTP/1.1\r\nHost: worker\r\nContent-Length: 0\r\n\r\n", path); err != nil {
		t.Fatal(err)
	}
	_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
	resp, err := http.ReadResponse(bufio.NewReader(c), nil)
	if err != nil {
		t.Fatal(err)
	}
	b, _ := io.ReadAll(resp.Body)
	return answered{status: resp.StatusCode, close: resp.Close, body: string(b)}
}

// postPool posts body to the pool route with header, its length declared
// where length is given and chunked otherwise, and reads its answer.
func postPool(t *testing.T, addr, header string, body []byte, length *int) answered {
	t.Helper()
	c, err := net.Dial("tcp4", addr)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	var head strings.Builder
	fmt.Fprintf(&head, "POST %s HTTP/1.1\r\nHost: worker\r\n", locuspool.Route)
	if header != "" {
		fmt.Fprintf(&head, "%s: %s\r\n", workerwire.AuthHeader, header)
	}
	if length != nil {
		fmt.Fprintf(&head, "Content-Length: %d\r\n\r\n", *length)
		head.Write(body)
	} else {
		fmt.Fprintf(&head, "Transfer-Encoding: chunked\r\n\r\n%x\r\n%s\r\n0\r\n\r\n", len(body), body)
	}
	go func() { _, _ = c.Write([]byte(head.String())) }()
	_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
	resp, err := http.ReadResponse(bufio.NewReader(c), nil)
	if err != nil {
		t.Fatal(err)
	}
	b, _ := io.ReadAll(resp.Body)
	return answered{status: resp.StatusCode, close: resp.Close, body: string(b)}
}

// protocolReport is a pool wire report as the keeper's reported reply
// carries it.
func protocolReport(r locuspool.Report) protocol.Report {
	out := protocol.Report{Boot: r.Boot, Budget: r.Budget, Work: r.Work, Floor: r.Floor, Used: r.Used, Wall: r.Wall, Next: r.Next}
	for _, c := range r.Counters {
		out.Counters = append(out.Counters, protocol.Counter{Rev: c.Rev, Day: c.Day, Athanor: c.Athanor, Kind: c.Kind,
			Subject: c.Subject, Bytes: c.Bytes, MiBMs: c.MibMs, MeasuredMs: c.MeasuredMs, CPUMs: c.CPUMs, PeakBytes: c.PeakBytes,
			Cap: c.Cap, Machine: c.Machine, Either: c.Either})
	}
	return out
}
