// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"bufio"
	"context"
	"encoding/json"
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
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/protocol"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

// reportKeeper answers the pool route's report as a case says.
type reportKeeper struct {
	Keeper
	answer func(protocol.Request) (any, error)
	asked  chan protocol.Request
}

func (k reportKeeper) Ask(ctx context.Context, req protocol.Request) (any, error) {
	k.asked <- req
	return k.answer(req)
}

// Every pool listener case of locus_pool.json is answered at the backends
// route in this wire's codes (a header refused unauthorized, a body past
// its bound too_large, one that does not read bad_request, a keeper that
// does not answer unavailable), the keeper asked for its home's report after its
// rev only for a request that reads, the connection closed or kept as the case says; and
// the service's pool key is the vector's.
func TestEveryPoolCaseIsAnsweredInTheBackendsWiresCodes(t *testing.T) {
	var v struct {
		Wire struct {
			Answer   string `json:"answer"`
			KeyHex   string `json:"key_hex"`
			Services map[string]struct {
				PoolKeyHex string `json:"pool_key_hex"`
			} `json:"services"`
			Listener []struct {
				Why           string  `json:"why"`
				Header        string  `json:"header"`
				HeaderText    string  `json:"header_text"`
				Body          string  `json:"body"`
				ContentLength *int    `json:"content_length"`
				Keeper        string  `json:"keeper"`
				Answer        *string `json:"answer"`
				Refusal       *string `json:"refusal"`
				Closed        bool    `json:"closed"`
			} `json:"listener"`
		} `json:"wire"`
	}
	data, err := os.ReadFile(wiretest.Fixture(t, "locus_pool.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, &v); err != nil {
		t.Fatal(err)
	}
	root, ok := macenvelope.DecodeRoot(v.Wire.KeyHex)
	if !ok {
		t.Fatal("no key")
	}
	keys := lb.NewKeys(root)
	if want, _ := macenvelope.DecodeRoot(v.Wire.Services["backends"].PoolKeyHex); !want.Equal(keys.PoolKey()) {
		t.Fatal("the service's pool key is not the vector's backends pool key")
	}
	decoded, err := wirejson.Read([]byte(v.Wire.Answer))
	if err != nil {
		t.Fatal(err)
	}
	report, err := locuspool.ReadReport(decoded.(map[string]any)["report"])
	if err != nil {
		t.Fatal(err)
	}
	k := reportKeeper{asked: make(chan protocol.Request, 4)}
	var keeperSays string
	k.answer = func(req protocol.Request) (any, error) {
		switch keeperSays {
		case "answers":
			return protocol.NewReported(req.ID, reportOf(report)), nil
		case "refuses":
			return nil, &keeperclient.Refusal{Code: "bad_request"}
		}
		return nil, keeperclient.ErrChannelLost
	}
	const unknown, unsaid = "qrstuvwxyz234567", "aaaaaaaaaaaaaaaa"
	homes := newTestHomes()
	homes.knows(vectorHome, v.Wire.KeyHex)
	homes.mute[unsaid] = true
	svc := New(context.Background(), Options{Keys: homes.keys(), Boot: "bb_pool", Keeper: k, Count: count.New(int64(*locusroles.Backends.Memory.Answering)),
		Unread: *locusroles.Backends.Memory.Unread, Log: testLog{t}})
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := listener.NewServer(svc, stdlog.New(io.Discard, "", 0))
	go func() { _ = srv.Serve(listener.Accepting(ln)) }()
	t.Cleanup(func() { _ = srv.Close() })
	prefix := lb.Label + "/pool"
	codes := map[string]string{"too_large declared": "too_large", "too_large read": "too_large",
		"bad_body version": "bad_request", "bad_body malformed": "bad_request", "unavailable": "unavailable"}
	for _, c := range v.Wire.Listener {
		keeperSays = c.Keeper
		now := time.Now().UnixMilli()
		body := []byte(c.Body)
		sign := func(prefix, home string, key macenvelope.Key, ts int64, body []byte) string {
			e := macenvelope.Envelope{Prefix: prefix, Kind: "pool",
				Fields: []macenvelope.Field{{Name: "home", Type: macenvelope.String}, {Name: "ts", Type: macenvelope.Integer}}}
			h, err := e.Header(key, macenvelope.Message{"home": home, "ts": uint64(ts)}, body)
			if err != nil {
				t.Fatal(err)
			}
			return h
		}
		var header string
		switch c.Header {
		case "signed":
			header = sign(prefix, vectorHome, keys.PoolKey(), now, body)
		case "unknown_home":
			header = sign(prefix, unknown, keys.PoolKey(), now, body)
		case "unsaid_home":
			header = sign(prefix, unsaid, keys.PoolKey(), now, body)
		case "text":
			header = c.HeaderText
		case "late":
			header = sign(prefix, vectorHome, keys.PoolKey(), now-locuspool.WindowMs-1000, body)
		case "other_service":
			header = sign(macenvelope.Label("runtime")+"/pool", vectorHome, keys.PoolKey(), now, body)
		case "given_key":
			header = sign(prefix, vectorHome, root, now, body)
		case "other_body":
			header = sign(prefix, vectorHome, keys.PoolKey(), now, []byte(`{"v":2,"after":1}`))
		case "none":
		default:
			t.Fatalf("%s: a header %q", c.Why, c.Header)
		}
		var head strings.Builder
		fmt.Fprintf(&head, "POST %s HTTP/1.1\r\nHost: b\r\n", locuspool.Route)
		if header != "" {
			fmt.Fprintf(&head, "%s: %s\r\n", macenvelope.AuthHeader, header)
		}
		if c.ContentLength != nil {
			fmt.Fprintf(&head, "Content-Length: %d\r\n\r\n%s", *c.ContentLength, body)
		} else {
			fmt.Fprintf(&head, "Transfer-Encoding: chunked\r\n\r\n%x\r\n%s\r\n0\r\n\r\n", len(body), body)
		}
		conn, err := net.Dial("tcp", ln.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
		go func() { _, _ = io.WriteString(conn, head.String()) }()
		resp, err := http.ReadResponse(bufio.NewReader(conn), &http.Request{Method: "POST"})
		if err != nil {
			t.Fatalf("%s: %v", c.Why, err)
		}
		answer, _ := io.ReadAll(resp.Body)
		conn.Close()
		want, wantStatus := "", 200
		switch {
		case c.Refusal == nil:
			want = *c.Answer
		case strings.HasPrefix(*c.Refusal, "unauthorized"):
			want = string(lb.WriteRefusal("unauthorized"))
			wantStatus, _ = lb.Status("unauthorized")
		default:
			want = string(lb.WriteRefusal(codes[*c.Refusal]))
			wantStatus, _ = lb.Status(codes[*c.Refusal])
		}
		if resp.StatusCode != wantStatus || string(answer) != want || resp.Close != c.Closed || resp.Header.Get(lb.BootHeader) != "bb_pool" {
			t.Errorf("%s: answered %d %s (closes %v); want %d %s (closes %v)", c.Why, resp.StatusCode, answer, resp.Close, wantStatus, want, c.Closed)
		}
		// A keeper that cannot say what a home is known by is not asked for its
		// report.
		reads := c.Refusal == nil || *c.Refusal == "unavailable" && !c.Closed
		select {
		case req := <-k.asked:
			if rev, _ := req.After.Rev(); !reads || req.Type != protocol.TypeReport || req.HomeID != vectorHome || rev != 41 {
				t.Errorf("%s: the keeper was asked %+v", c.Why, req)
			}
		default:
			if reads {
				t.Errorf("%s: the keeper was not asked", c.Why)
			}
		}
	}
}

func reportOf(r locuspool.Report) protocol.Report {
	out := protocol.Report{Boot: r.Boot, Budget: r.Budget, Work: r.Work, Floor: r.Floor, Used: r.Used, Wall: r.Wall, Next: r.Next}
	for _, c := range r.Counters {
		out.Counters = append(out.Counters, protocol.Counter{Rev: c.Rev, Day: c.Day, Athanor: c.Athanor, Kind: c.Kind,
			Subject: c.Subject, Bytes: c.Bytes, MiBMs: c.MibMs, MeasuredMs: c.MeasuredMs, CPUMs: c.CPUMs, PeakBytes: c.PeakBytes, Cap: c.Cap,
			Machine: c.Machine, Either: c.Either})
	}
	return out
}
