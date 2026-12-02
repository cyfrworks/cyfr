// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// The listener's order, statuses and connections, over HTTP, as
// worker_api.json's listener and starts cases say.

// listenerCase is one request of worker_api.json's listener section.
type listenerCase struct {
	Name       string          `json:"name"`
	Why        string          `json:"why"`
	HTTP       bool            `json:"http"`
	Method     string          `json:"method"`
	Path       string          `json:"path"`
	Header     string          `json:"header"`
	HeaderText string          `json:"header_text"`
	TsOffsetMs int64           `json:"ts_offset_ms"`
	Service    string          `json:"service"`
	Body       listenerBody    `json:"body"`
	BeforeBody bool            `json:"before_body"`
	Closes     bool            `json:"closes"`
	Status     int             `json:"status"`
	Answer     *string         `json:"answer"`
	Reading    string          `json:"reading"`
	Requests   []listenerCase  `json:"requests"`
	Start      json.RawMessage `json:"start"`
}

type listenerBody struct {
	JSON json.RawMessage `json:"json"`
	Text *string         `json:"text"`
	Size *int            `json:"size"`
}

// bytesOf are the body's bytes: its JSON written, its text, or size bytes.
func (b listenerBody) bytesOf(t *testing.T) []byte {
	switch {
	case b.JSON != nil:
		v, err := wirejson.Read(b.JSON)
		if err != nil {
			t.Fatal(err)
		}
		out, err := wirejson.Write(v)
		if err != nil {
			t.Fatal(err)
		}
		return out
	case b.Text != nil:
		return []byte(*b.Text)
	case b.Size != nil:
		return []byte(strings.Repeat("x", *b.Size))
	}
	return nil
}

// conn is a raw connection to the listener.
type conn struct {
	t *testing.T
	c net.Conn
	r *bufio.Reader
}

func (r *serviceRig) dial() *conn {
	r.t.Helper()
	c, err := net.Dial("tcp4", strings.TrimPrefix(r.url, "http://"))
	if err != nil {
		r.t.Fatal(err)
	}
	r.t.Cleanup(func() { _ = c.Close() })
	return &conn{t: r.t, c: c, r: bufio.NewReader(c)}
}

// send writes a request's head with headers, its length body's, then
// body unless held back; a body past what a socket buffers is written while
// the answer is read.
func (c *conn) send(method, path string, headers []string, body []byte, withBody bool) {
	c.t.Helper()
	var head strings.Builder
	fmt.Fprintf(&head, "%s %s HTTP/1.1\r\nHost: worker\r\nContent-Type: application/json\r\nContent-Length: %d\r\n", method, path, len(body))
	for _, h := range headers {
		fmt.Fprintf(&head, "%s: %s\r\n", workerwire.AuthHeader, h)
	}
	head.WriteString("\r\n")
	if _, err := c.c.Write([]byte(head.String())); err != nil {
		c.t.Fatal(err)
	}
	if withBody {
		go func() { _, _ = c.c.Write(body) }()
	}
}

// read reads one answer within d.
func (c *conn) read(d time.Duration) (answered, error) {
	_ = c.c.SetReadDeadline(time.Now().Add(d))
	resp, err := http.ReadResponse(c.r, nil)
	if err != nil {
		return answered{}, err
	}
	b, err := io.ReadAll(resp.Body)
	resp.Body.Close()
	return answered{status: resp.StatusCode, header: resp.Header, close: resp.Close, body: string(b)}, err
}

// closed is whether the listener closes the connection within 5 s, with
// nothing more on it.
func (c *conn) closed() bool {
	_ = c.c.SetReadDeadline(time.Now().Add(5 * time.Second))
	n, err := c.r.Read(make([]byte, 1))
	var ne net.Error
	return n == 0 && err != nil && !(errors.As(err, &ne) && ne.Timeout())
}

// headerFor is how c's request is signed for body.
func (r *serviceRig) headerFor(t *testing.T, c listenerCase, body []byte) []string {
	service := testService
	if c.Service != "" {
		service = c.Service
	}
	signed := func(key runtimetest.ServiceKey, over []byte) string {
		nonce := "n_" + strconv.FormatInt(r.nonces.Add(1), 10) + "_" + c.Name
		return runtimetest.SignRequest(t, key, service, testBoot, time.Now().UnixMilli()+c.TsOffsetMs, nonce, over)
	}
	switch c.Header {
	case "none":
		return nil
	case "signed", "replay", "replay_answered":
		return []string{signed(r.key, body)}
	case "twice":
		h := signed(r.key, body)
		return []string{h, h}
	case "v2":
		return []string{"v2 " + strings.TrimPrefix(signed(r.key, body), "v1 ")}
	case "text":
		return []string{c.HeaderText}
	case "other_key":
		return []string{signed(runtimetest.NewServiceKey(t, "wrk_other"), body)}
	case "other_body":
		return []string{signed(r.key, []byte(`{"args":{"execution_id":"exec_x"},"op":"kill","v":4}`))}
	}
	t.Fatalf("%s: no header %q", c.Name, c.Header)
	return nil
}

// play makes c's request on k and checks its answer; open says the
// connection is to be kept answering.
func (r *serviceRig) play(t *testing.T, k *conn, c listenerCase) {
	t.Helper()
	method := c.Method
	if method == "" {
		method = http.MethodPost
	}
	body := c.Body.bytesOf(t)
	headers := r.headerFor(t, c, body)
	switch c.Header {
	case "replay":
		// The same header first with another body on this connection,
		// refused bad_mac and kept, its nonce spent.
		k.send(method, c.Path, headers, []byte(`{"args":{},"op":"status","v":4,"x":1}`), true)
		if a, err := k.read(10 * time.Second); err != nil || a.status != 401 || a.body != `{"v":4,"error":"bad_mac"}` {
			t.Fatalf("%s: the first presentation was answered %+v, %v", c.Name, a, err)
		}
	case "replay_answered":
		// The nonce spent by a request answered on another connection.
		other := r.dial()
		other.send(method, c.Path, headers, body, true)
		if a, err := other.read(10 * time.Second); err != nil || a.status != 200 {
			t.Fatalf("%s: the first presentation was answered %+v, %v", c.Name, a, err)
		}
	}
	wait := 10 * time.Second
	if c.BeforeBody {
		wait = 2 * time.Second
	}
	k.send(method, c.Path, headers, body, !c.BeforeBody)
	a, err := k.read(wait)
	if err != nil {
		t.Fatalf("%s: no answer within %v: %v", c.Name, wait, err)
	}
	if c.Reading == "ok" {
		var o struct {
			V  int            `json:"v"`
			Ok map[string]any `json:"ok"`
		}
		if a.status != c.Status || json.Unmarshal([]byte(a.body), &o) != nil || o.V != workerwire.Version || o.Ok["service"] != testService {
			t.Fatalf("%s: answered %d %s", c.Name, a.status, a.body)
		}
	} else if c.Answer == nil || a.status != c.Status || a.body != *c.Answer {
		t.Fatalf("%s: answered %d %s; want %d %s", c.Name, a.status, a.body, c.Status, answerText(c.Answer))
	}
	if a.close != c.Closes {
		t.Fatalf("%s: the answer says the connection closes: %v", c.Name, a.close)
	}
	if c.Closes {
		if !k.closed() {
			t.Fatalf("%s: the connection stayed open", c.Name)
		}
		return
	}
	// A connection kept answers a status next.
	status := listenerCase{Name: c.Name + "_next", Header: "signed", Path: "/worker/v1/status",
		Body: listenerBody{JSON: json.RawMessage(`{"v":4,"op":"status","args":{}}`)}}
	next := status.Body.bytesOf(t)
	k.send(http.MethodPost, status.Path, r.headerFor(t, status, next), next, true)
	if a, err := k.read(10 * time.Second); err != nil || a.status != 200 {
		t.Fatalf("%s: the kept connection answered %+v, %v", c.Name, a, err)
	}
}

// Every listener case of worker_api.json is answered as it says: its
// status and bytes, and whether its connection closes; a refusal made
// before the body is answered before a byte of it is sent.
func TestEveryListenerCaseOfTheVectorsIsAnsweredAsItSays(t *testing.T) {
	var cases []listenerCase
	vector(t, "worker_api.json", &struct {
		Listener *[]listenerCase `json:"listener"`
	}{&cases})
	if len(cases) < 32 {
		t.Fatalf("%d listener cases", len(cases))
	}
	r := startService(t)
	for _, c := range cases {
		if !c.HTTP {
			t.Fatalf("%s is no HTTP case", c.Name)
		}
		t.Run(c.Name, func(t *testing.T) {
			k := r.dial()
			if c.Requests == nil {
				r.play(t, k, c)
				return
			}
			for i, req := range c.Requests {
				req.Name = c.Name + "_" + strconv.Itoa(i)
				req.Closes = i == len(c.Requests)-1 && c.Closes
				r.play(t, k, req)
			}
		})
	}
}

// answerText is a case's answer as its text, or none.
func answerText(answer *string) string {
	if answer == nil {
		return "none"
	}
	return *answer
}

// Every start of worker_api.json, posted at its path under its header, is
// answered as it says, and only the one accepted runs: the host sees one
// attach, its own.
func TestEveryStartOfTheVectorsIsAnsweredAsItSaysAndOnlyTheAcceptedOneRuns(t *testing.T) {
	var cases []listenerCase
	vector(t, "worker_api.json", &struct {
		Starts *[]listenerCase `json:"starts"`
	}{&cases})
	if len(cases) != 10 {
		t.Fatalf("%d start cases", len(cases))
	}
	r := startService(t, realRunners)
	echo := reagent(t, "echo.wasm")
	oks := 0
	for _, c := range cases {
		var change struct {
			Drop       string         `json:"drop"`
			Input      string         `json:"input"`
			Assignment string         `json:"assignment"`
			Keys       string         `json:"keys"`
			Extra      map[string]any `json:"extra"`
		}
		if err := json.Unmarshal(c.Start, &change); err != nil {
			t.Fatal(err)
		}
		a := r.attempt(echo, func(o *runtimetest.AttemptOptions) {
			switch {
			case change.Assignment == "other_boot":
				o.Boot = "boot_other"
			case change.Assignment == "other_service":
				o.Service = "wrk_other"
			case change.Input == "array":
				o.Input = []byte(`[1]`)
			}
		})
		args := r.startArgs(a)
		switch {
		case change.Drop != "":
			delete(args, change.Drop)
		case change.Input == "number":
			args["input"] = 1
		case change.Input == "other":
			args["input"] = `{"function":"compute","args":{"input":"other"}}`
		case change.Assignment == "unread":
			args["assignment"] = "not a token"
		case change.Keys == "other_attempt":
			args["sealed_keys"] = runtimetest.SealedKeys(t, r.key, r.attempt(echo))
		case change.Keys == "garbled":
			args["sealed_keys"] = args["sealed_keys"].(string)[:20] + "garbled"
		case change.Extra != nil:
			for k, v := range change.Extra {
				if f, isNumber := v.(float64); isNumber {
					v = int(f)
				}
				args[k] = v
			}
		}
		// A start is posted at the row's path, under the header it names:
		// every start's is the service's own signature.
		if c.Header != "signed" {
			t.Fatalf("%s's header is %q", c.Name, c.Header)
		}
		body, err := wirejson.Write(workerwire.RequestBody("start", args))
		if err != nil {
			t.Fatal(err)
		}
		status, answer := r.post(c.Path, r.sign(body), body)
		if c.Answer == nil || status != c.Status || answer != *c.Answer {
			t.Errorf("%s: answered %d %s; want %d %s", c.Name, status, answer, c.Status, answerText(c.Answer))
		}
		if answer == okAnswer {
			oks++
		}
	}
	r.waitUntil("the accepted start's run", func() bool { return len(r.host.Requests("complete")) == 1 })
	if attaches := len(r.host.Requests("attach")); attaches != oks || oks != 1 {
		t.Fatalf("%d attaches for %d starts answered ok", attaches, oks)
	}
}

// The listener speaks HTTP/1.1 alone: an h2c preface is closed unanswered,
// no SETTINGS frame written, and HTTP/1.1 is served beside it.
func TestAnH2cPrefaceIsClosedUnansweredAndHTTP11IsServed(t *testing.T) {
	r := startService(t)
	k := r.dial()
	if _, err := k.c.Write([]byte("GET / HTTP/1.1\r\nHost: worker\r\nConnection: close\r\n\r\n")); err != nil {
		t.Fatal(err)
	}
	if a, err := k.read(5 * time.Second); err != nil || a.status != 404 || a.body != notFoundAnswer {
		t.Fatalf("HTTP/1.1 was answered %+v, %v", a, err)
	}
	h2 := r.dial()
	if _, err := h2.c.Write(append([]byte("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"), 0, 0, 0, 4, 0, 0, 0, 0, 0)); err != nil {
		t.Fatal(err)
	}
	_ = h2.c.SetReadDeadline(time.Now().Add(5 * time.Second))
	n, err := h2.r.Read(make([]byte, 64))
	var ne net.Error
	if n != 0 || err == nil || errors.As(err, &ne) && ne.Timeout() {
		t.Fatalf("the h2c preface was answered %d bytes, %v", n, err)
	}
}

// A client still sending a body past the bound when it is refused reads
// the refusal, not a reset: the listener reads the bound, refuses 413, and
// drops what follows before it closes.
func TestABodyPastTheBoundIsRefusedAndTheRestDroppedSoItsClientReadsTheRefusal(t *testing.T) {
	r := startService(t)
	body := []byte(strings.Repeat("x", 2*workerwire.MaxBodyBytes))
	k := r.dial()
	var head strings.Builder
	fmt.Fprintf(&head, "POST /worker/v1/status HTTP/1.1\r\nHost: worker\r\nContent-Length: %d\r\n%s: %s\r\n\r\n", len(body), workerwire.AuthHeader, r.sign(body))
	if _, err := k.c.Write([]byte(head.String())); err != nil {
		t.Fatal(err)
	}
	if _, err := k.c.Write(body[:workerwire.MaxBodyBytes]); err != nil {
		t.Fatal(err)
	}
	time.Sleep(300 * time.Millisecond) // sleep-ok: nothing answers a body still within the bound
	// The rest, as a client that writes its whole body before it reads its
	// answer writes it: in pieces, over longer than net/http holds a
	// connection open on its own once it has answered.
	rest := body[workerwire.MaxBodyBytes:]
	for len(rest) > 0 {
		n := min(64<<10, len(rest))
		if _, err := k.c.Write(rest[:n]); err != nil {
			t.Fatalf("the rest of the body was not taken: %v", err)
		}
		rest = rest[n:]
		time.Sleep(100 * time.Millisecond) // sleep-ok: a client writing its body slowly, past net/http's own linger
	}
	a, err := k.read(10 * time.Second)
	if err != nil || a.status != 413 || a.body != malformedAnswer || !a.close {
		t.Fatalf("the body past the bound was answered %+v, %v", a, err)
	}
	// A clean close, the rest read and dropped, never a reset.
	_ = k.c.SetReadDeadline(time.Now().Add(10 * time.Second))
	if n, err := k.r.Read(make([]byte, 1)); n != 0 || err != io.EOF {
		t.Fatalf("the connection ended %d bytes, %v; want a clean close", n, err)
	}
}

// A body that cannot be read (a chunk that does not parse) is refused
// malformed, closing the connection.
func TestABodyThatCannotBeReadIsMalformed(t *testing.T) {
	r := startService(t)
	k := r.dial()
	header := r.sign([]byte(`{"args":{},"op":"status","v":4}`))
	req := "POST /worker/v1/status HTTP/1.1\r\nHost: worker\r\nTransfer-Encoding: chunked\r\n" +
		workerwire.AuthHeader + ": " + header + "\r\n\r\nnot a chunk\r\n"
	if _, err := k.c.Write([]byte(req)); err != nil {
		t.Fatal(err)
	}
	a, err := k.read(10 * time.Second)
	if err != nil || a.status != 400 || a.body != malformedAnswer {
		t.Fatalf("answered %+v, %v", a, err)
	}
}

// A header naming another service is refused malformed and keeps no nonce:
// its nonce signed for this service is answered.
func TestAHeaderForAnotherServiceKeepsNoNonce(t *testing.T) {
	r := startService(t)
	body := []byte(`{"args":{},"op":"status","v":4}`)
	now := time.Now().UnixMilli()
	other := runtimetest.SignRequest(t, r.key, "wrk_other", testBoot, now, "n_shared", body)
	if status, answer := r.post("/worker/v1/status", other, body); status != 401 || answer != malformedAnswer {
		t.Fatalf("another service's header was answered %d %s", status, answer)
	}
	ours := runtimetest.SignRequest(t, r.key, testService, testBoot, now, "n_shared", body)
	if status, _ := r.post("/worker/v1/status", ours, body); status != 200 {
		t.Fatalf("the nonce signed for this service was answered %d", status)
	}
}

// The image's own health probe (apps/locus/health.sh), an unsigned status
// with no body, is refused 401 malformed and leaves no line in the log, nor
// does a request on no route; a header that was sent and does not verify
// is logged, as is a verified header sent again, refused replayed.
func TestARequestWithNoHeaderOrNoRouteIsNotLoggedAndASentHeadersRefusalIs(t *testing.T) {
	r := startService(t)
	if status, answer := r.post("/worker/v1/status", "", nil); status != 401 || answer != malformedAnswer {
		t.Fatalf("the health probe's request was answered %d %s", status, answer)
	}
	if status, answer := r.post("/worker/v1/nothing", "", nil); status != 404 || answer != notFoundAnswer {
		t.Fatalf("a request on no route was answered %d %s", status, answer)
	}
	if n := r.log.count("refused"); n != 0 {
		t.Fatalf("a request with no header or on no route was logged: %v", r.log.all())
	}
	body := []byte(`{"args":{},"op":"status","v":4}`)
	other := runtimetest.SignRequest(t, runtimetest.NewServiceKey(t, testService), testService, testBoot, time.Now().UnixMilli(), "n_other", body)
	if status, _ := r.post("/worker/v1/status", other, body); status != 401 {
		t.Fatalf("a header under another key was answered %d", status)
	}
	header := r.sign(body)
	if status, _ := r.post("/worker/v1/status", header, body); status != 200 {
		t.Fatalf("the signed status was answered %d", status)
	}
	if status, _ := r.post("/worker/v1/status", header, body); status != 401 {
		t.Fatalf("the replayed status was answered %d", status)
	}
	want := []string{`warning: POST "/worker/v1/status" refused: bad_mac`, `warning: POST "/worker/v1/status" refused: replayed`}
	var got []string
	for _, line := range r.log.all() {
		if strings.Contains(line, "refused") {
			got = append(got, line)
		}
	}
	if fmt.Sprint(got) != fmt.Sprint(want) {
		t.Fatalf("the refusals logged were %q, want %q", got, want)
	}
}
