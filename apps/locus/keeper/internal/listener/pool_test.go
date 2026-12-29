// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package listener

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/homekeys"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

// poolCase is one of locus_pool.json's listener cases.
type poolCase struct {
	Why           string  `json:"why"`
	Header        string  `json:"header"`
	HeaderText    string  `json:"header_text"`
	Body          string  `json:"body"`
	ContentLength *int    `json:"content_length"`
	Keeper        string  `json:"keeper"`
	Answer        *string `json:"answer"`
	Refusal       *string `json:"refusal"`
	Closed        bool    `json:"closed"`
}

// The homes the cases are of: one that is known here, one that is not, and one
// nobody can say of.
const (
	knownHome   = "abcdefghijklmnop"
	unknownHome = "qrstuvwxyz234567"
	unsaidHome  = "aaaaaaaaaaaaaaaa"
)

// poolHeader is a pool header of home's, of the envelope labelled prefix, under
// key.
func poolHeader(t *testing.T, prefix, home string, key macenvelope.Key, ts int64, body []byte) string {
	t.Helper()
	e := macenvelope.Envelope{Prefix: prefix, Kind: "pool",
		Fields: []macenvelope.Field{{Name: "home", Type: macenvelope.String}, {Name: "ts", Type: macenvelope.Integer}}}
	h, err := e.Header(key, macenvelope.Message{"home": home, "ts": uint64(ts)}, body)
	if err != nil {
		t.Fatal(err)
	}
	return h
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

// Every listener case of locus_pool.json is served by the pool route as it
// says, for each service that serves it in Go: the report answered, or the
// refusal the vector names handed to the service, whether its answer
// closes the connection, and the keeper asked only for a request that
// reads, for its home's report after the rev it names. Each service then
// answers the refusal in its own words, which its listener's tests hold.
func TestEveryPoolListenerCaseIsServedAsItSaysForEachService(t *testing.T) {
	var v struct {
		Wire struct {
			KeyHex   string     `json:"key_hex"`
			Answer   string     `json:"answer"`
			Listener []poolCase `json:"listener"`
		} `json:"wire"`
	}
	data, err := os.ReadFile(wiretest.Fixture(t, "locus_pool.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, &v); err != nil {
		t.Fatal(err)
	}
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
	held, _ := macenvelope.DecodeRoot(v.Wire.KeyHex)
	for _, service := range []string{"builds", "backends"} {
		other := map[string]string{"backends": "builds", "builds": "backends"}[service]
		poolKey := locuspool.HeldPoolKey(service, held)
		keyOf := func(_ context.Context, home string) (macenvelope.Key, error) {
			switch home {
			case knownHome:
				return poolKey, nil
			case unknownHome:
				return macenvelope.Key{}, homekeys.ErrUnknown
			}
			return macenvelope.Key{}, keeperclient.ErrChannelLost
		}
		prefix := macenvelope.Label(service) + "/pool"
		for _, c := range v.Wire.Listener {
			asked := make(chan protocol.Request, 4)
			ask := func(_ context.Context, req protocol.Request) (any, error) {
				asked <- req
				switch c.Keeper {
				case "answers":
					return protocol.NewReported(req.ID, protocolReport(report)), nil
				case "refuses":
					return nil, &keeperclient.Refusal{Code: "bad_request"}
				}
				return nil, keeperclient.ErrChannelLost
			}
			addr := serve(t, func(w http.ResponseWriter, r *http.Request) {
				p := ServePool(w, r, time.Now(), PoolOptions{Service: service, Key: keyOf, Ask: ask})
				if p == nil {
					return
				}
				w.Header().Set("Content-Length", fmt.Sprint(len(p.String())))
				w.WriteHeader(http.StatusTeapot)
				_, _ = w.Write([]byte(p.String()))
				p.After(w, r)
			})
			now := time.Now().UnixMilli()
			body := []byte(c.Body)
			var header string
			switch c.Header {
			case "signed":
				header = poolHeader(t, prefix, knownHome, poolKey, now, body)
			case "text":
				header = c.HeaderText
			case "late":
				header = poolHeader(t, prefix, knownHome, poolKey, now-locuspool.WindowMs-1000, body)
			case "unknown_home":
				header = poolHeader(t, prefix, unknownHome, poolKey, now, body)
			case "unsaid_home":
				header = poolHeader(t, prefix, unsaidHome, poolKey, now, body)
			case "other_service":
				header = poolHeader(t, macenvelope.Label(other)+"/pool", knownHome, poolKey, now, body)
			case "given_key":
				header = poolHeader(t, prefix, knownHome, held, now, body)
			case "other_body":
				header = poolHeader(t, prefix, knownHome, poolKey, now, []byte(`{"v":2,"after":1}`))
			case "none":
			default:
				t.Fatalf("%s: a header %q", c.Why, c.Header)
			}
			var request strings.Builder
			fmt.Fprintf(&request, "POST %s HTTP/1.1\r\nHost: l\r\n", locuspool.Route)
			if header != "" {
				fmt.Fprintf(&request, "%s: %s\r\n", macenvelope.AuthHeader, header)
			}
			if c.ContentLength != nil {
				fmt.Fprintf(&request, "Content-Length: %d\r\n\r\n%s", *c.ContentLength, body)
			} else {
				fmt.Fprintf(&request, "Transfer-Encoding: chunked\r\n\r\n%x\r\n%s\r\n0\r\n\r\n", len(body), body)
			}
			a, err := raw(t, addr, request.String())
			switch {
			case err != nil:
				t.Errorf("%s, %s: %v", service, c.Why, err)
			case c.Refusal == nil && (a.status != 200 || c.Answer == nil || a.body != *c.Answer || a.close):
				t.Errorf("%s, %s: answered %+v; want the report", service, c.Why, a)
			case c.Refusal != nil && (a.status != http.StatusTeapot || a.body != *c.Refusal || a.close != c.Closed):
				t.Errorf("%s, %s: refused %+v; want %q (closes %v)", service, c.Why, a, *c.Refusal, c.Closed)
			}
			// A keeper that cannot say what a home is known by is not asked for
			// its report.
			reads := c.Refusal == nil || *c.Refusal == "unavailable" && !c.Closed
			select {
			case req := <-asked:
				if rev, _ := req.After.Rev(); !reads || req.Type != protocol.TypeReport || req.HomeID != knownHome || rev != 41 {
					t.Errorf("%s, %s: the keeper was asked %+v", service, c.Why, req)
				}
			default:
				if reads {
					t.Errorf("%s, %s: the keeper was not asked", service, c.Why)
				}
			}
		}
	}
}
