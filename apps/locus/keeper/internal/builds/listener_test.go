// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	stdlog "log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

// The builds service's listener over HTTP, as locus_builds.json's
// listener, invalid_requests, invalid_health_requests, request,
// health_request and auth_rejected sections say, the backends vectors'
// headers, and locus_pool.json's listener cases in the builds wire's
// words.

// listenerRequest is one request of a listener case.
type listenerRequest struct {
	Method        string  `json:"method"`
	Path          string  `json:"path"`
	Header        string  `json:"header"`
	HeaderText    string  `json:"header_text"`
	TsOffsetMs    int64   `json:"ts_offset_ms"`
	BeforeBody    bool    `json:"before_body"`
	Closes        bool    `json:"closes"`
	ContentLength *int    `json:"content_length"`
	Chunked       bool    `json:"chunked"`
	Tamper        *string `json:"tamper"`
	Status        int     `json:"status"`
	Answer        *string `json:"answer"`
	Body          struct {
		Text *string `json:"text"`
		Size *int    `json:"size"`
	} `json:"body"`
}

// buildsVectors are the sections of locus_builds.json the listener's
// tests read.
type buildsVectors struct {
	KeyHex                string `json:"key_hex"`
	BackendsRequestKeyHex string `json:"backends_request_key_hex"`
	Request               struct {
		Ts     int64  `json:"ts"`
		Header string `json:"header"`
		Body   string `json:"body"`
	} `json:"request"`
	HealthRequest struct {
		Body     string   `json:"body"`
		AlsoRead []string `json:"also_read"`
	} `json:"health_request"`
	Lines struct {
		Refusals []struct {
			Class  string `json:"class"`
			Reason any    `json:"reason"`
			Body   string `json:"body"`
		} `json:"refusals"`
		Health struct {
			Toolchains map[string]struct {
				Command     string `json:"command"`
				Description string `json:"description"`
			} `json:"toolchains"`
		} `json:"health"`
	} `json:"lines"`
	InvalidRequests []struct {
		Name          string              `json:"name"`
		Body          *string             `json:"body"`
		Synthesize    *wiretest.Synthesis `json:"synthesize"`
		DeclaredBytes *int64              `json:"declared_bytes"`
		Status        int                 `json:"status"`
		Answer        *string             `json:"answer"`
		Unknown       []string            `json:"unknown"`
	} `json:"invalid_requests"`
	InvalidHealthRequests []struct {
		Name   string `json:"name"`
		Body   string `json:"body"`
		Status int    `json:"status"`
		Answer string `json:"answer"`
	} `json:"invalid_health_requests"`
	AuthRejected []struct {
		Name    string `json:"name"`
		Header  string `json:"header"`
		Body    string `json:"body"`
		Refusal string `json:"refusal"`
		Now     int64  `json:"now"`
	} `json:"auth_rejected"`
	Listener []struct {
		Name     string            `json:"name"`
		Requests []listenerRequest `json:"requests"`
	} `json:"listener"`
}

func loadBuilds(t *testing.T) buildsVectors {
	t.Helper()
	var v buildsVectors
	vectorOf(t, "locus_builds.json", &v)
	return v
}

// vectorOf decodes the members of file's sections v names, leaving the
// rest to the readers that hold each section whole.
func vectorOf(t *testing.T, file string, v any) {
	t.Helper()
	data, err := os.ReadFile(wiretest.Fixture(t, file))
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, v); err != nil {
		t.Fatalf("%s: %v", file, err)
	}
}

// vectorService is a builds service whose clock reads clock, its key the
// vectors', and no toolchain on its PATH, as the vector's listener cases
// say.
func vectorService(t *testing.T, v buildsVectors, clock *atomic.Int64) *serviceRig {
	t.Helper()
	return startService(t, func(o *ServiceOptions) {
		o.Now = func() time.Time { return time.UnixMilli(clock.Load()) }
		t.Setenv("PATH", t.TempDir())
	}, nil)
}

// signed is body's header, of home under key, at ts, with nonce.
func signed(t *testing.T, home string, key macenvelope.Key, ts int64, nonce string, body []byte) string {
	t.Helper()
	e := macenvelope.Envelope{Prefix: builderprotocol.Label, Kind: "request",
		Fields: []macenvelope.Field{{Name: "home", Type: macenvelope.String}, {Name: "ts", Type: macenvelope.Integer}, {Name: "nonce", Type: macenvelope.String}}}
	h, err := e.Header(key, macenvelope.Message{"home": home, "ts": uint64(ts), "nonce": nonce}, body)
	if err != nil {
		t.Fatal(err)
	}
	return h
}

// conn is one connection to the service, what it sends written in order
// by one writer of its own, its answers read in order.
type conn struct {
	t      *testing.T
	c      net.Conn
	br     *bufio.Reader
	writes chan []byte
}

func dial(t *testing.T, addr string) *conn {
	t.Helper()
	c, err := net.Dial("tcp4", addr)
	if err != nil {
		t.Fatal(err)
	}
	cn := &conn{t: t, c: c, br: bufio.NewReader(c), writes: make(chan []byte, 16)}
	go func() {
		for b := range cn.writes {
			_, _ = c.Write(b)
		}
	}()
	t.Cleanup(func() {
		close(cn.writes)
		_ = c.Close()
	})
	return cn
}

// send writes b after what was sent before it, on the connection's writer,
// so a large body never waits on the service's reading of it.
func (c *conn) send(b []byte) { c.writes <- b }

// answer reads the connection's next answer: its status, its body, and
// whether it said the connection closes.
func (c *conn) answer() (int, string, bool) {
	c.t.Helper()
	_ = c.c.SetReadDeadline(time.Now().Add(bounded))
	resp, err := http.ReadResponse(c.br, nil)
	if err != nil {
		c.t.Fatalf("no answer: %v", err)
	}
	b, _ := io.ReadAll(resp.Body)
	return resp.StatusCode, string(b), resp.Close
}

// closed is whether the service closed the connection, nothing more on it.
func (c *conn) closed() bool {
	_ = c.c.SetReadDeadline(time.Now().Add(bounded))
	n, err := c.br.Read(make([]byte, 1))
	return n == 0 && err == io.EOF
}

// post sends one request on a connection of its own and reads its answer.
func post(t *testing.T, addr, path string, body []byte, headers ...string) (int, string) {
	t.Helper()
	c := dial(t, addr)
	var head strings.Builder
	fmt.Fprintf(&head, "POST %s HTTP/1.1\r\nHost: b\r\n", path)
	for _, h := range headers {
		fmt.Fprintf(&head, "%s: %s\r\n", macenvelope.AuthHeader, h)
	}
	fmt.Fprintf(&head, "Content-Length: %d\r\n\r\n", len(body))
	c.send(append([]byte(head.String()), body...))
	status, answer, _ := c.answer()
	return status, answer
}

// Every case of the vectors' listener section is answered as it says, on
// one connection a case: each request sent as it says, answered with its
// status and its line, and the connection closed or kept as it says, a
// health request answered on it where it stays.
func TestEveryListenerCaseOfTheVectorsIsAnsweredAsItSays(t *testing.T) {
	v := loadBuilds(t)
	if len(v.Listener) < 30 {
		t.Fatalf("%d listener cases", len(v.Listener))
	}
	_, key := vectorKeys(t)
	backends, ok := macenvelope.DecodeRoot(v.BackendsRequestKeyHex)
	if !ok {
		t.Fatal("the backends request key")
	}
	for i, lc := range v.Listener {
		t.Run(lc.Name, func(t *testing.T) {
			var clock atomic.Int64
			clock.Store(v.Request.Ts)
			r := vectorService(t, v, &clock)
			c := dial(t, r.addr)
			nonce := fmt.Sprintf("n_case_%d", i)
			for j, req := range lc.Requests {
				var body []byte
				if req.Body.Text != nil {
					body = []byte(*req.Body.Text)
				} else {
					body = []byte(strings.Repeat("x", *req.Body.Size))
				}
				sign := func(k macenvelope.Key) string {
					return signed(t, vectorHome, k, v.Request.Ts+req.TsOffsetMs, nonce, body)
				}
				var headers []string
				switch req.Header {
				case "signed":
					headers = []string{sign(key)}
				case "twice":
					headers = []string{sign(key), sign(key)}
				case "text":
					headers = []string{req.HeaderText}
				case "v2":
					headers = []string{"v2 " + strings.TrimPrefix(sign(key), "v1 ")}
				case "other_key":
					headers = []string{sign(backends)}
				}
				sent := body
				if req.Tamper != nil {
					sent = append(append([]byte(nil), body...), *req.Tamper...)
				}
				var head strings.Builder
				fmt.Fprintf(&head, "%s %s HTTP/1.1\r\nHost: b\r\n", req.Method, req.Path)
				for _, h := range headers {
					fmt.Fprintf(&head, "%s: %s\r\n", macenvelope.AuthHeader, h)
				}
				switch {
				case req.ContentLength != nil:
					fmt.Fprintf(&head, "Content-Length: %d\r\n\r\n", *req.ContentLength)
				case req.Chunked:
					head.WriteString("Transfer-Encoding: chunked\r\n\r\n")
					sent = []byte(fmt.Sprintf("%x\r\n%s\r\n0\r\n\r\n", len(sent), sent))
				default:
					fmt.Fprintf(&head, "Content-Length: %d\r\n\r\n", len(sent))
				}
				if req.BeforeBody || req.ContentLength != nil {
					c.send([]byte(head.String()))
				} else {
					c.send(append([]byte(head.String()), sent...))
				}
				status, answer, closes := c.answer()
				switch {
				case status != req.Status:
					t.Fatalf("request %d: answered %d %s, want %d", j, status, answer, req.Status)
				case req.Answer == nil && typeOf(t, strings.TrimSuffix(answer, "\n")) != "health":
					t.Fatalf("request %d: answered %s, want a health line", j, answer)
				case req.Answer != nil && answer != *req.Answer+"\n":
					t.Fatalf("request %d: answered %s, want %s", j, answer, *req.Answer)
				case closes != req.Closes:
					t.Fatalf("request %d: the answer says it closes %v, want %v", j, closes, req.Closes)
				}
				if req.Closes {
					if !c.closed() {
						t.Fatalf("request %d: the connection was kept", j)
					}
					return
				}
				if req.BeforeBody {
					c.send(sent)
				}
			}
			// The keeper is asked only by a request that reads within its
			// budget, its place then dropped for want of a toolchain.
			placing := 0
			for _, req := range lc.Requests {
				if req.Status == 503 {
					placing++
				}
			}
			if places, drops := r.k.dropped(t, placing); len(places) != placing || len(drops) != placing {
				t.Fatalf("the keeper was asked %d places and %d drops, want %d", len(places), len(drops), placing)
			}
			health := []byte(`{"version":4}`)
			c.send([]byte(fmt.Sprintf("POST %s HTTP/1.1\r\nHost: b\r\nContent-Length: %d\r\n\r\n%s", builderprotocol.HealthRoute, len(health), health)))
			if status, answer, _ := c.answer(); status != 200 {
				t.Fatalf("the health request after the case was answered %d %s", status, answer)
			}
		})
	}
}

// The vectors' request, under its own header, is answered the vectors'
// line where no toolchain is installed, its place made and dropped; the
// same request again is replayed.
func TestTheVectorsRequestIsAnsweredItsLineThenReplayed(t *testing.T) {
	v := loadBuilds(t)
	var clock atomic.Int64
	clock.Store(v.Request.Ts)
	r := vectorService(t, v, &clock)
	want := map[string]string{}
	for _, l := range v.Lines.Refusals {
		if l.Class == "unavailable" || l.Reason == "replayed" {
			want[l.Class] = l.Body
		}
	}
	if status, answer := post(t, r.addr, builderprotocol.BuildRoute, []byte(v.Request.Body), v.Request.Header); status != 503 || answer != want["unavailable"]+"\n" {
		t.Fatalf("the request was answered %d %s", status, answer)
	}
	if status, answer := post(t, r.addr, builderprotocol.BuildRoute, []byte(v.Request.Body), v.Request.Header); status != 401 || answer != want["unauthorized"]+"\n" {
		t.Fatalf("the request again was answered %d %s", status, answer)
	}
	if places, drops := r.k.dropped(t, 1); len(places) != 1 || len(drops) != 1 || drops[0] != places[0].ID {
		t.Fatalf("placed %v, dropped %v", places, drops)
	}
}

// Every invalid body is answered with the vectors' refusal, its line byte
// for byte, or, past the members whose order is fixed, naming one of the
// unknown members.
func TestEveryInvalidBodyIsAnsweredWithTheVectorsLine(t *testing.T) {
	v := loadBuilds(t)
	var clock atomic.Int64
	clock.Store(v.Request.Ts)
	r := vectorService(t, v, &clock)
	if len(v.InvalidRequests) < 70 {
		t.Fatalf("%d invalid requests", len(v.InvalidRequests))
	}
	for i, c := range v.InvalidRequests {
		var status int
		var answer string
		switch {
		case c.DeclaredBytes != nil:
			// A declared length past the bound, none of the body sent.
			cn := dial(t, r.addr)
			cn.send([]byte(fmt.Sprintf("POST %s HTTP/1.1\r\nHost: b\r\n%s: %s\r\nContent-Length: %d\r\n\r\n",
				builderprotocol.BuildRoute, macenvelope.AuthHeader, signed(t, r.home, r.key, v.Request.Ts, fmt.Sprintf("n_invalid_%d", i), nil), *c.DeclaredBytes)))
			status, answer, _ = cn.answer()
		default:
			var body []byte
			if c.Body != nil {
				body = []byte(*c.Body)
			} else {
				body = []byte(c.Synthesize.Text(t))
			}
			status, answer = post(t, r.addr, builderprotocol.BuildRoute, body, signed(t, r.home, r.key, v.Request.Ts, fmt.Sprintf("n_invalid_%d", i), body))
		}
		switch {
		case status != c.Status:
			t.Errorf("%s: answered %d %s, want %d", c.Name, status, answer, c.Status)
		case c.Answer != nil && answer != *c.Answer+"\n":
			t.Errorf("%s: answered %s, want %s", c.Name, answer, *c.Answer)
		case c.Answer == nil:
			named := false
			for _, field := range c.Unknown {
				named = named || answer == refusalBytes(t, builderprotocol.Malformed(field+" is not a field of this message"))+"\n"
			}
			if !named {
				t.Errorf("%s: answered %s, naming none of %v", c.Name, answer, c.Unknown)
			}
		}
	}
}

// Every invalid health body is answered with the vectors' refusal, byte
// for byte; the health body, and the bodies read as it, are answered
// without a key with a line of the vectors' shape.
func TestHealthIsAnsweredWithoutAKeyAndEveryInvalidHealthBodyRefused(t *testing.T) {
	v := loadBuilds(t)
	var clock atomic.Int64
	clock.Store(v.Request.Ts)
	r := vectorService(t, v, &clock)
	for _, c := range v.InvalidHealthRequests {
		if status, answer := post(t, r.addr, builderprotocol.HealthRoute, []byte(c.Body)); status != c.Status || answer != c.Answer+"\n" {
			t.Errorf("%s: answered %d %s, want %d %s", c.Name, status, answer, c.Status, c.Answer)
		}
	}
	for _, body := range append([]string{v.HealthRequest.Body}, v.HealthRequest.AlsoRead...) {
		status, answer := post(t, r.addr, builderprotocol.HealthRoute, []byte(body))
		var health struct {
			Type       string `json:"type"`
			Toolchains map[string]struct {
				Available   bool   `json:"available"`
				Command     string `json:"command"`
				Description string `json:"description"`
			} `json:"toolchains"`
		}
		if err := json.Unmarshal([]byte(answer), &health); err != nil || status != 200 || health.Type != "health" ||
			len(health.Toolchains) != len(v.Lines.Health.Toolchains) {
			t.Fatalf("%s: answered %d %s", body, status, answer)
		}
		for language, want := range v.Lines.Health.Toolchains {
			got := health.Toolchains[language]
			if got.Command != want.Command || got.Description != want.Description || got.Available {
				t.Errorf("%s: %+v, want %+v, unavailable", language, got, want)
			}
		}
	}
}

func TestHealthReportsToolchainsFromServiceStartup(t *testing.T) {
	marker := filepath.Join(t.TempDir(), "probes")
	libdir := t.TempDir()
	r := startService(t, func(_ *ServiceOptions) {
		t.Setenv("PROBE_MARKER", marker)
		stubs(t, "echo probed >> \"$PROBE_MARKER\"\n"+rustcAnswering(libdir), "cargo", "rustc", "node", "npm")
	}, nil)
	if got, err := os.ReadFile(marker); err != nil || string(got) != "probed\n" {
		t.Fatalf("startup probe wrote %q, err %v", got, err)
	}
	if err := os.Remove(libdir); err != nil {
		t.Fatal(err)
	}

	body := fmt.Appendf(nil, `{"version":%d}`, builderprotocol.Version)
	for range 2 {
		status, answer := post(t, r.addr, builderprotocol.HealthRoute, body)
		var health struct {
			Toolchains map[string]struct {
				Available bool `json:"available"`
			} `json:"toolchains"`
		}
		if err := json.Unmarshal([]byte(answer), &health); err != nil || status != http.StatusOK ||
			!health.Toolchains["rust"].Available || !health.Toolchains["javascript"].Available {
			t.Fatalf("health answered %d %s, want both startup toolchains available", status, answer)
		}
	}
	if got, err := os.ReadFile(marker); err != nil || string(got) != "probed\n" {
		t.Fatalf("health requests reran the startup probe: %q, err %v", got, err)
	}
}

// Every header the vectors reject is refused unauthorized with its reason
// at its instant, the backends key's and label's among them; and a
// backends control or invoke header at the build route is malformed.
func TestEveryRejectedHeaderAndEveryBackendsHeaderIsRefused(t *testing.T) {
	v := loadBuilds(t)
	var clock atomic.Int64
	r := vectorService(t, v, &clock)
	crossed := 0
	for _, c := range v.AuthRejected {
		clock.Store(c.Now)
		if strings.HasPrefix(c.Name, "backends") {
			crossed++
		}
		if c.Name == "another_home" {
			// Known here too, by a key of its own.
			r.k.set(func() { r.k.homes["qrstuvwxyz234567"], _ = macenvelope.KeyFromBytes(bytes.Repeat([]byte{9}, 32)) })
		}
		status, answer := post(t, r.addr, builderprotocol.BuildRoute, []byte(c.Body), c.Header)
		if status != 401 || answer != refusalBytes(t, builderprotocol.Unauthorized(c.Refusal))+"\n" {
			t.Errorf("%s: answered %d %s, want unauthorized %s", c.Name, status, answer, c.Refusal)
		}
	}
	if crossed != 3 {
		t.Fatalf("%d headers signed under the backends key or label", crossed)
	}
	var b struct {
		Status struct {
			Ts     int64  `json:"ts"`
			Header string `json:"header"`
			Body   string `json:"body"`
		} `json:"status"`
		Open struct {
			Fields struct {
				Ts int64 `json:"ts"`
			} `json:"fields"`
			Header string `json:"header"`
			Body   string `json:"body"`
		} `json:"open"`
	}
	vectorOf(t, "locus_backends.json", &b)
	for _, c := range []struct {
		ts           int64
		header, body string
	}{{b.Status.Ts, b.Status.Header, b.Status.Body}, {b.Open.Fields.Ts, b.Open.Header, b.Open.Body}} {
		clock.Store(c.ts)
		if status, answer := post(t, r.addr, builderprotocol.BuildRoute, []byte(c.body), c.header); status != 401 ||
			answer != refusalBytes(t, builderprotocol.Unauthorized("malformed"))+"\n" {
			t.Errorf("a backends header %.30s: answered %d %s", c.header, status, answer)
		}
	}
}

// Every pool listener case of locus_pool.json is answered at the builds
// route in the builds wire's words, the keeper asked for its home's report after
// its rev, the connection closed or kept as the case says; and no log line
// carries the home's secret, its request key, any service's pool key of it or a
// header's MAC.
func TestEveryPoolCaseIsAnsweredInTheBuildsWiresWords(t *testing.T) {
	var v struct {
		Wire struct {
			Answer   string                     `json:"answer"`
			Services map[string]json.RawMessage `json:"services"`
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
	vectorOf(t, "locus_pool.json", &v)
	decoded, err := wirejson.Read([]byte(v.Wire.Answer))
	if err != nil {
		t.Fatal(err)
	}
	report, err := locuspool.ReadReport(decoded.(map[string]any)["report"])
	if err != nil {
		t.Fatal(err)
	}
	words := map[string]builderprotocol.Refusal{
		"too_large declared": builderprotocol.Malformed("the request runs past 1024 bytes"),
		"too_large read":     builderprotocol.Malformed("the request runs past 1024 bytes"),
		"bad_body version":   builderprotocol.Malformed("the request is of another version of the pool wire"),
		"bad_body malformed": builderprotocol.Malformed("the request does not read"),
		"unavailable":        builderprotocol.Unavailable("the keeper did not answer"),
	}
	r := startService(t, nil, nil)
	const unknown, unsaid = "qrstuvwxyz234567", "aaaaaaaaaaaaaaaa"
	r.k.mute[unsaid] = true
	poolKey := locuspool.HeldPoolKey(builderprotocol.Service, r.key)
	prefix := macenvelope.Label(builderprotocol.Service) + "/pool"
	var macs []string
	for _, c := range v.Wire.Listener {
		asked := make(chan protocol.Request, 4)
		r.k.mu.Lock()
		r.k.ask = func(req protocol.Request) (any, error) {
			asked <- req
			switch c.Keeper {
			case "answers":
				return protocol.NewReported(req.ID, protocolReport(report)), nil
			case "refuses":
				return nil, &keeperclient.Refusal{Code: "bad_request"}
			}
			return nil, keeperclient.ErrChannelLost
		}
		r.k.mu.Unlock()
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
			header = sign(prefix, r.home, poolKey, now, body)
		case "unknown_home":
			header = sign(prefix, unknown, poolKey, now, body)
		case "unsaid_home":
			header = sign(prefix, unsaid, poolKey, now, body)
		case "text":
			header = c.HeaderText
		case "late":
			header = sign(prefix, r.home, poolKey, now-locuspool.WindowMs-1000, body)
		case "other_service":
			header = sign(macenvelope.Label("runtime")+"/pool", r.home, poolKey, now, body)
		case "given_key":
			header = sign(prefix, r.home, r.key, now, body)
		case "other_body":
			header = sign(prefix, r.home, poolKey, now, []byte(`{"v":2,"after":1}`))
		case "none":
		default:
			t.Fatalf("%s: a header %q", c.Why, c.Header)
		}
		if _, mac, ok := strings.Cut(header, "mac="); ok && mac != "" {
			macs = append(macs, mac)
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
		cn := dial(t, r.addr)
		cn.send([]byte(head.String()))
		status, answer, closes := cn.answer()
		var want string
		var wantStatus int
		switch {
		case c.Refusal == nil:
			want, wantStatus = *c.Answer, 200
		case strings.HasPrefix(*c.Refusal, "unauthorized "):
			refusal := builderprotocol.Unauthorized(strings.TrimPrefix(*c.Refusal, "unauthorized "))
			want, wantStatus = refusalBytes(t, refusal)+"\n", refusal.Status()
		default:
			want, wantStatus = refusalBytes(t, words[*c.Refusal])+"\n", words[*c.Refusal].Status()
		}
		if status != wantStatus || answer != want || closes != c.Closed {
			t.Errorf("%s: answered %d %s (closes %v); want %d %s (closes %v)", c.Why, status, answer, closes, wantStatus, want, c.Closed)
		}
		// A keeper that cannot say what a home is known by is not asked for its
		// report.
		reads := c.Refusal == nil || *c.Refusal == "unavailable" && !c.Closed
		select {
		case req := <-asked:
			if rev, _ := req.After.Rev(); !reads || req.Type != protocol.TypeReport || req.HomeID != r.home || rev != 41 {
				t.Errorf("%s: the keeper was asked %+v", c.Why, req)
			}
		default:
			if reads {
				t.Errorf("%s: the keeper was not asked", c.Why)
			}
		}
	}
	log := strings.Join(r.log.all(), "\n")
	if !strings.Contains(log, "a pool request refused: unauthorized") {
		t.Fatalf("the refusals were not logged: %q", log)
	}
	secrets := macs
	secret, _ := vectorKeys(t)
	for _, key := range []macenvelope.Key{secret, r.key} {
		secrets = append(secrets, spellings(t, key)...)
		for service := range v.Wire.Services {
			secrets = append(secrets, spellings(t, locuspool.HeldPoolKey(service, key))...)
		}
	}
	if len(v.Wire.Services) != 2 || len(macs) == 0 {
		t.Fatalf("%d services, %d MACs", len(v.Wire.Services), len(macs))
	}
	for _, secret := range append(secrets, "mac=") {
		if strings.Contains(log, secret) {
			t.Errorf("a log line carries a key or a MAC: %s in %q", secret, log)
		}
	}
}

// spellings are key's bytes as a log line could carry them: hexadecimal
// in either case, and base64, standard and URL-safe unpadded.
func spellings(t *testing.T, key macenvelope.Key) []string {
	t.Helper()
	b, err := hex.DecodeString(string(key.AppendHex(nil)))
	if err != nil || len(b) != 32 {
		t.Fatalf("a key of %d bytes: %v", len(b), err)
	}
	return []string{hex.EncodeToString(b), strings.ToUpper(hex.EncodeToString(b)),
		base64.StdEncoding.EncodeToString(b), base64.RawURLEncoding.EncodeToString(b)}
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

// A nonce is kept once its header verifies, and a request presented again
// with it is replayed whatever became of the first: refused at prepare, at
// the slot, its client gone mid-stream, or answered whole (answers-1.md
// item 5; the vectors' b7 and b7b hold its timeout at arrival and its
// refusal at the body).
func TestANonceIsReplayedWhateverBecameOfItsFirstRequest(t *testing.T) {
	replayed := refusalBytes(t, builderprotocol.Unauthorized("replayed")) + "\n"
	again := func(r *serviceRig, body []byte, header string) {
		t.Helper()
		if status, answer := post(t, r.addr, builderprotocol.BuildRoute, body, header); status != 401 || answer != replayed {
			t.Errorf("presented again: %d %s", status, answer)
		}
	}
	t.Run("refused at prepare", func(t *testing.T) {
		r := startService(t, nil, nil)
		body := buildBody("ath_a", "rust", "reagent", time.Minute, "lib.rs", "x")
		header := r.header(body, "n_prepare")
		if status, _ := post(t, r.addr, builderprotocol.BuildRoute, body, header); status != 400 {
			t.Fatalf("answered %d", status)
		}
		again(r, body, header)
	})
	t.Run("refused at the slot", func(t *testing.T) {
		r := startService(t, func(o *ServiceOptions) { o.Cap = 1 }, nil)
		_, sp := r.running("ath_a", time.Minute)
		sp.events <- attached()
		body := rustBody("ath_b", time.Minute)
		header := r.header(body, "n_slot")
		if status, _ := post(t, r.addr, builderprotocol.BuildRoute, body, header); status != 429 {
			t.Fatalf("answered %d", status)
		}
		again(r, body, header)
	})
	t.Run("its client gone mid-stream", func(t *testing.T) {
		r := startService(t, nil, nil)
		body := rustBody("ath_a", time.Minute)
		header := r.header(body, "n_gone")
		c := r.post(body, header)
		sp := r.k.spawned(t)
		_ = c.c.Close()
		waitFor(t, "the release", func() bool { return len(sp.releasedWith()) > 0 })
		again(r, body, header)
		sp.events <- released()
	})
	t.Run("answered whole", func(t *testing.T) {
		r := startService(t, nil, nil)
		body := rustBody("ath_a", time.Minute)
		header := r.header(body, "n_whole")
		c := r.post(body, header)
		sp := r.k.spawned(t)
		sp.events <- attached()
		fed := feedOutput(sp, outputOf(t, 10), exitedWith(0), released())
		lines := c.rest()
		<-fed
		if typeOf(t, lines[len(lines)-1]) != "result" {
			t.Fatalf("answered %q", lines)
		}
		again(r, body, header)
	})
}

// A request refused before its body, declaring the most a request may
// be, is answered to a client that writes its whole body before it reads,
// and its connection then serves the next request: the body is read off,
// as refuseBeforeBody reads it, where a connection closed on the
// unread body resets the client's write and the answer with it. The
// sockets are small, as a network's may be, so the body cannot wait in
// them.
func TestARefusalBeforeTheBodyIsReadByAClientThatWritesItsWholeBodyFirst(t *testing.T) {
	sized := func(option int) func(string, string, syscall.RawConn) error {
		return func(_, _ string, c syscall.RawConn) error {
			return c.Control(func(fd uintptr) { _ = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, option, 128<<10) })
		}
	}
	r := startService(t, nil, nil)
	ln, err := (&net.ListenConfig{Control: sized(syscall.SO_RCVBUF)}).Listen(context.Background(), "tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := listener.NewServer(r.s.Handler(), stdlog.New(io.Discard, "", 0))
	go func() { _ = srv.Serve(listener.Accepting(ln)) }()
	t.Cleanup(func() { _ = srv.Close() })
	c, err := (&net.Dialer{Control: sized(syscall.SO_SNDBUF)}).Dial("tcp4", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(bounded))
	other, _ := macenvelope.KeyFromBytes(bytes.Repeat([]byte{1}, 32))
	body := bytes.Repeat([]byte("x"), builderprotocol.MaxRequestBytes)
	if _, err := fmt.Fprintf(c, "POST %s HTTP/1.1\r\nHost: b\r\n%s: %s\r\nContent-Length: %d\r\n\r\n%s", builderprotocol.BuildRoute,
		macenvelope.AuthHeader, signed(t, vectorHome, other, r.s.o.Now().UnixMilli(), "n_whole", body), len(body), body); err != nil {
		t.Fatalf("the body's write failed: %v", err)
	}
	br := bufio.NewReader(c)
	resp, err := http.ReadResponse(br, nil)
	if err != nil {
		t.Fatalf("no answer: %v", err)
	}
	b, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != 401 || string(b) != refusalBytes(t, builderprotocol.Unauthorized("bad_mac"))+"\n" || resp.Close {
		t.Fatalf("answered %d %s (closes %v)", resp.StatusCode, b, resp.Close)
	}
	health := fmt.Sprintf(`{"version":%d}`, builderprotocol.Version)
	if _, err := fmt.Fprintf(c, "POST %s HTTP/1.1\r\nHost: b\r\nContent-Length: %d\r\n\r\n%s", builderprotocol.HealthRoute, len(health), health); err != nil {
		t.Fatalf("the next request's write failed: %v", err)
	}
	if resp, err = http.ReadResponse(br, nil); err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("the next request was answered %v, %v", resp, err)
	}
}

// A connection kept after a refusal before the body answers its next
// request whole, as a fresh connection would: a health request names the
// Rust toolchain its stub answers for, and a valid build is answered its
// stream to its terminal line. Each round is a connection of its own; the
// drain's end of the read once raced net/http's background read and
// cancelled the next request in about one round in ten under the race
// detector, which keeper-ci runs. 200 rounds take well under a second,
// and stop at 10 s on a loaded host.
func TestAConnectionKeptAfterARefusalBeforeTheBodyAnswersItsNextRequestWhole(t *testing.T) {
	const rounds = 200
	other, _ := macenvelope.KeyFromBytes(bytes.Repeat([]byte{1}, 32))
	refused := func(t *testing.T, r *serviceRig, i int) *conn {
		t.Helper()
		c := dial(t, r.addr)
		body := rustBody("ath_a", time.Minute)
		c.send([]byte(fmt.Sprintf("POST %s HTTP/1.1\r\nHost: b\r\n%s: %s\r\nContent-Length: %d\r\n\r\n%s", builderprotocol.BuildRoute,
			macenvelope.AuthHeader, signed(t, vectorHome, other, r.s.o.Now().UnixMilli(), fmt.Sprintf("n_refused_%d", i), body), len(body), body)))
		if status, answer, closes := c.answer(); status != 401 || closes {
			t.Fatalf("round %d: the refusal answered %d %s, closes %v", i, status, answer, closes)
		}
		return c
	}
	each := func(t *testing.T, round func(i int)) {
		t.Helper()
		start := time.Now()
		i := 0
		for ; i < rounds && time.Since(start) < 10*time.Second; i++ {
			round(i)
		}
		t.Logf("%d rounds in %v", i, time.Since(start).Round(time.Millisecond))
	}
	t.Run("health", func(t *testing.T) {
		r := startService(t, nil, nil)
		health := fmt.Sprintf(`{"version":%d}`, builderprotocol.Version)
		each(t, func(i int) {
			c := refused(t, r, i)
			defer c.c.Close()
			c.send([]byte(fmt.Sprintf("POST %s HTTP/1.1\r\nHost: b\r\nContent-Length: %d\r\n\r\n%s", builderprotocol.HealthRoute, len(health), health)))
			status, answer, _ := c.answer()
			var h struct {
				Toolchains map[string]struct {
					Available bool `json:"available"`
				} `json:"toolchains"`
			}
			if status != 200 || json.Unmarshal([]byte(answer), &h) != nil || !h.Toolchains["rust"].Available {
				t.Fatalf("round %d: health answered %d %s", i, status, answer)
			}
		})
	})
	t.Run("a build", func(t *testing.T) {
		r := startService(t, nil, nil)
		done := make(chan struct{})
		t.Cleanup(func() { close(done) })
		go func() {
			for {
				select {
				case sp := <-r.k.spawns:
					sp.events <- attached()
					sp.events <- exitedWith(1)
					sp.events <- released()
				case <-done:
					return
				}
			}
		}()
		failed := refusalBytes(t, builderprotocol.FailedStatus(1))
		each(t, func(i int) {
			c := refused(t, r, i)
			defer c.c.Close()
			body := rustBody("ath_b", time.Minute)
			c.send([]byte(fmt.Sprintf("POST %s HTTP/1.1\r\nHost: b\r\n%s: %s\r\nContent-Length: %d\r\n\r\n%s", builderprotocol.BuildRoute,
				macenvelope.AuthHeader, r.header(body, fmt.Sprintf("n_next_%d", i)), len(body), body)))
			status, answer, _ := c.answer()
			lines := strings.Split(strings.TrimSuffix(answer, "\n"), "\n")
			if status != 200 || lines[len(lines)-1] != failed {
				t.Fatalf("round %d: the build answered %d %q", i, status, answer)
			}
		})
	})
}

// A header that did not verify keeps no nonce: the same nonce under a
// header that verifies is read, and its request answered as it is.
func TestAHeaderThatDidNotVerifyKeepsNoNonce(t *testing.T) {
	r := startService(t, nil, nil)
	other, _ := macenvelope.KeyFromBytes(bytes.Repeat([]byte{1}, 32))
	body := buildBody("ath_a", "rust", "reagent", -time.Second, "src/lib.rs", "x")
	ts := r.s.o.Now().UnixMilli()
	passed := refusalBytes(t, builderprotocol.Timeout(0)) + "\n"
	for _, c := range []struct{ nonce, reason, header string }{
		{"n_unverified", "bad_mac", signed(t, vectorHome, other, ts, "n_unverified", body)},
		{"n_outside", "outside_window", signed(t, r.home, r.key, ts-builderprotocol.WindowMs-1, "n_outside", body)},
	} {
		if status, answer := post(t, r.addr, builderprotocol.BuildRoute, body, c.header); status != 401 ||
			answer != refusalBytes(t, builderprotocol.Unauthorized(c.reason))+"\n" {
			t.Errorf("%s: answered %d %s", c.reason, status, answer)
		}
		if status, answer := post(t, r.addr, builderprotocol.BuildRoute, body, signed(t, r.home, r.key, ts, c.nonce, body)); status != 504 || answer != passed {
			t.Errorf("%s, then verified: answered %d %s", c.reason, status, answer)
		}
	}
	if places, _ := r.k.asked(); len(places) != 0 {
		t.Fatalf("placed %v", places)
	}
}

// A refused request's log line names its operation and its class, and
// nothing the request carried: no athanor, nonce, path or body
// (plan 17.1, stated difference S4).
func TestARefusedRequestsLogLineNamesItsClassAndNothingItCarried(t *testing.T) {
	r := startService(t, nil, nil)
	body := rustBody("ath_carried", time.Minute)
	_, _ = post(t, r.addr, builderprotocol.BuildRoute, body, r.header(body, "n_carried")+"x")
	_, _ = post(t, r.addr, "/locus/v1/carried?x=carried", body)
	_, _ = post(t, r.addr, builderprotocol.HealthRoute, []byte(`{"version":4,"carried":1}`))
	want := []string{"warn a build request refused: unauthorized", "warn a request on no route refused: malformed",
		"warn a health request refused: malformed"}
	got := r.log.all()
	if strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("logged %q, want %q", got, want)
	}
}

// The slots are one cap for every athanor's builds, taken or refused at
// once and given back by their holders.
func TestTheSlotsAreOneCapTakenOrRefusedAtOnce(t *testing.T) {
	s := slots{cap: 2}
	if !s.take() || !s.take() || s.take() || s.taken() != 2 {
		t.Fatal("two slots of a cap of two")
	}
	s.give()
	if !s.take() || s.taken() != 2 {
		t.Fatal("a slot given back is taken again")
	}
}

// The listener speaks HTTP/1.1 alone: an h2c preface is closed unanswered.
func TestAnH2cPrefaceIsClosedUnanswered(t *testing.T) {
	r := startService(t, nil, nil)
	c := dial(t, r.addr)
	c.send(append([]byte("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"), 0, 0, 0, 4, 0, 0, 0, 0, 0))
	if !c.closed() {
		t.Fatal("the h2c preface was answered")
	}
}
