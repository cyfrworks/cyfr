// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/network"
	"github.com/cyfr/locus/keeper/internal/wire/pinned"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
)

// A pinned fetch goes to the address CYFR pins, the rate taken by the
// service first and CYFR asked again as it leaves; the answer reaches the
// runner its head, then its body, then its end.
func TestAPinnedFetchGoesToThePinnedAddressTheRateTakenFirst(t *testing.T) {
	r := newFetchRig(t)
	up := serveUpstream(t, reached)
	pin := r.pin(up.url("/hello"), "fetch", "")
	got := r.read(r.fetch(pin, "GET", "/hello", nil, nil), true)
	if got.status != 200 || string(got.body) != "reached /hello" || got.end != "" {
		t.Fatalf("the fetch brought %d %q, ended %q", got.status, got.body, got.end)
	}
	if !hasHeader(got.headers, "x-upstream", "yes") {
		t.Fatalf("the head's headers %v", got.headers)
	}
	var order []string
	for _, req := range r.host.Requests("") {
		order = append(order, req.Op)
	}
	if strings.Join(order, " ") != "egress_pin take_rate egress_pin" {
		t.Fatalf("CYFR saw %v", order)
	}
	if n := len(up.requests()); n != 1 {
		t.Fatalf("the upstream saw %d requests", n)
	}
	waitFor(t, func() bool { return r.count.Held() == 0 })
}

func hasHeader(headers [][2]string, name, value string) bool {
	for _, h := range headers {
		if h[0] == name && h[1] == value {
			return true
		}
	}
	return false
}

// The upstream sees exactly one Host, the pin's host and port; a runner
// sending the guest's own Host, or a header that frames, routes or
// overrides the request, has its fetch ended invalid_request before the
// rate, nothing connected.
func TestTheUpstreamSeesOneHostThePinsAndAFramingHeaderEndsTheFetch(t *testing.T) {
	r := newFetchRig(t)
	up := serveUpstream(t, reached)
	pin := r.pin(up.url("/hello"), "fetch", "")
	got := r.read(r.fetch(pin, "GET", "/hello", [][2]string{{"host", "admin.internal"}, {"x-forwarded-host", "admin.internal"}}, nil), true)
	if got.end != "invalid_request" || len(up.requests()) != 0 || len(r.host.Requests("take_rate")) != 0 {
		t.Fatalf("a fetch naming the guest's Host ended %q, the upstream saw %d", got.end, len(up.requests()))
	}
	pin = r.pin(up.url("/hello"), "fetch", "")
	got = r.read(r.fetch(pin, "POST", "/hello?x=1", [][2]string{{"x-trace", "t"}}, []byte("the body")), true)
	if got.end != "" {
		t.Fatalf("ended %q", got.end)
	}
	seen := up.requests()[0]
	want := "api.test:" + strconv.Itoa(up.port)
	if seen.host != want || seen.header.Get("x-trace") != "t" || string(seen.body) != "the body" ||
		seen.path != "/hello?x=1" || seen.method != "POST" || seen.header.Get("User-Agent") != "" {
		t.Fatalf("the upstream saw %+v", seen)
	}
}

// A stream's fetch naming a header that frames, routes or overrides the
// request, in either case, ends invalid_request as a fetch's does: before
// the rate is taken, and with nothing connected.
func TestAStreamNamingAFramingOrOverrideHeaderEndsInvalidRequestBeforeTheRate(t *testing.T) {
	r := newFetchRig(t)
	up := serveUpstream(t, reached)
	for _, name := range append(network.FramingHeaders(), network.OverrideHeaders()...) {
		for _, spelled := range []string{name, strings.ToUpper(name)} {
			pin := r.pin(up.url("/x"), "stream", "")
			headers := [][2]string{{"accept", "*/*"}, {spelled, "admin.internal"}}
			if got := r.read(r.fetch(pin, "GET", "/x", headers, nil), true); got.end != "invalid_request" {
				t.Fatalf("a stream naming %q ended %q", spelled, got.end)
			}
		}
	}
	if len(up.requests()) != 0 || len(r.host.Requests("take_rate")) != 0 {
		t.Fatalf("the upstream saw %d requests, CYFR %d takes", len(up.requests()), len(r.host.Requests("take_rate")))
	}
}

// A pin serves one fetch: one CYFR never granted, or one a fetch named
// already, refused or not, closes the channel, and connects nowhere.
func TestAPinServesOneFetch(t *testing.T) {
	r := newFetchRig(t)
	up := serveUpstream(t, reached)
	r.fetch("pin_never", "GET", "/", nil, nil)
	if f := r.until("the close", isClose); f.Reason != "unknown_pin" {
		t.Fatalf("closed for %q", f.Reason)
	}
	r = newFetchRig(t)
	pin := r.pin(up.url("/hello"), "fetch", "")
	if got := r.read(r.fetch(pin, "DELETE", "/hello", [][2]string{{"host", "x"}}, nil), true); got.end != "invalid_request" {
		t.Fatalf("ended %q", got.end)
	}
	r.fetch(pin, "GET", "/hello", nil, nil)
	if f := r.until("the close", isClose); f.Reason != "unknown_pin" {
		t.Fatalf("a spent pin closed for %q", f.Reason)
	}
	if len(up.requests()) != 0 {
		t.Fatal("a fetch connected")
	}
}

// A pin past its expiry is refused before the rate, and nothing is asked or
// connected.
func TestAPinPastItsExpiryIsRefusedBeforeTheRate(t *testing.T) {
	r := newFetchRig(t)
	r.host.Pins(map[string]string{"api.test": "127.0.0.1"}, -time.Second)
	up := serveUpstream(t, reached)
	pin := r.pin(up.url("/"), "fetch", "")
	if got := r.read(r.fetch(pin, "GET", "/", nil, nil), true); got.end != "pin_expired" {
		t.Fatalf("ended %q", got.end)
	}
	if len(r.host.Requests("take_rate")) != 0 || len(up.requests()) != 0 {
		t.Fatal("an expired pin was charged or connected")
	}
}

// CYFR decides the send itself, after the rate: a refusal, an answer
// naming another target, or a lost one ends the fetch, and the connection
// goes only to the address of the relay's own answer.
func TestCYFRDecidesTheSendAndTheConnectionGoesToItsAnswer(t *testing.T) {
	up := serveUpstream(t, reached)
	for _, c := range []struct {
		name   string
		answer runtimetest.Answer
		want   string
	}{
		{"denied", runtimetest.Refuse("denied", nil), "pin_denied"},
		{"unavailable", runtimetest.Refuse("unavailable", nil), "pin_unavailable"},
		{"lost", runtimetest.Drop(), "pin_lost"},
		{"elsewhere", runtimetest.Ok(map[string]any{"id": "pin_x", "ip": "127.0.0.1", "family": 4, "scheme": "http",
			"port": up.port, "host": "other.test", "expires_at": uint64(time.Now().Add(time.Minute).UnixMilli()),
			"ask_no": 1}), "pin_elsewhere"},
	} {
		t.Run(c.name, func(t *testing.T) {
			r := newFetchRig(t)
			pin := r.pin(up.url("/"), "fetch", "")
			r.host.Answer("egress_pin", c.answer)
			if got := r.read(r.fetch(pin, "GET", "/", nil, nil), true); got.end != c.want {
				t.Fatalf("ended %q", got.end)
			}
		})
	}
	if len(up.requests()) != 0 {
		t.Fatal("a fetch CYFR did not decide connected")
	}
	// The runner's pin names an address no one listens on; the relay's own
	// answer names the upstream's.
	r := newFetchRig(t)
	r.host.Pins(map[string]string{"api.test": "127.0.0.2"}, time.Minute)
	pin := r.pin(up.url("/own"), "fetch", "")
	r.host.Pins(map[string]string{"api.test": "127.0.0.1"}, time.Minute)
	if got := r.read(r.fetch(pin, "GET", "/own", nil, nil), true); got.end != "" || string(got.body) != "reached /own" {
		t.Fatalf("ended %q with %q", got.end, got.body)
	}
}

// A redirect's hop is asked again as the runner asked it, from the pin it
// came from, under the hop's own number, as its recheck.
func TestARedirectsHopIsAskedAgainAsTheRunnerAskedIt(t *testing.T) {
	r := newFetchRig(t)
	up := serveUpstream(t, reached)
	origin := r.pin(up.url("/start"), "fetch", "")
	hop := r.pin(up.url("/moved"), "redirect", origin)
	if got := r.read(r.fetch(hop, "GET", "/moved", nil, nil), true); string(got.body) != "reached /moved" {
		t.Fatalf("the hop brought %q, ended %q", got.body, got.end)
	}
	pins := r.host.Requests("egress_pin")
	want := map[string]any{"url": up.url("/moved"), "purpose": "redirect", "from": origin, "ask_no": wirejson.Number("2")}
	recheck := map[string]any{"url": up.url("/moved"), "purpose": "redirect", "from": origin, "ask_no": wirejson.Number("2"),
		"recheck": true}
	if len(pins) != 3 || !sameArgs(pins[1].Args, want) || !sameArgs(pins[2].Args, recheck) {
		t.Fatalf("CYFR was asked %v", pins)
	}
}

func sameArgs(got, want map[string]any) bool {
	if len(got) != len(want) {
		return false
	}
	for k, v := range want {
		if got[k] != v {
			return false
		}
	}
	return true
}

// egressPinVector is one egress_pin of host_api.json: the body CYFR opens
// and the answer it writes.
type egressPinVector struct {
	Name   string `json:"name"`
	Body   string `json:"body"`
	Answer string `json:"answer"`
}

// Every egress_pin of the vectors' egress_pin_cases and egress_policy_cases
// crosses the service's own ask of a pin, the recheck of the row's request
// under its number, as its body with recheck true, byte for byte as CYFR
// opens it, and its answer reads as the row's pin or as the pin refusal it
// names, each asked once. Each row is asked here directly; a fetch asks only
// once CYFR has granted the runner's own egress_pin, which the relay posts
// as the runner sealed it, and the attempt's edge admits the pin
// (TestTheEdgeAndLimitsAreCheckedAgainOutsideTheRunner).
func TestEveryEgressPinOfTheVectorsCrossesTheServicesOwnAskAsItsBodyAndReadsAsItsAnswer(t *testing.T) {
	var v struct {
		Pins   []egressPinVector `json:"egress_pin_cases"`
		Policy []egressPinVector `json:"egress_policy_cases"`
	}
	vector(t, "host_api.json", &v)
	names := func(cases []egressPinVector) string {
		var out []string
		for _, c := range cases {
			out = append(out, c.Name)
		}
		return strings.Join(out, " ")
	}
	if got := names(v.Pins); got != "fetch stream redirect denied metadata resolution redirect_credentials" {
		t.Fatalf("egress_pin_cases are %s", got)
	}
	if got := names(v.Policy); got != "fetch outside_domains redirect_other_port redirect_default_port "+
		"redirect_other_host fetch_ipv6 redirect_ipv6_spelling" {
		t.Fatalf("egress_policy_cases are %s", got)
	}
	host, b, s := ownAsker(t)
	for i, c := range append(v.Pins, v.Policy...) {
		var body struct {
			Args struct {
				URL     string `json:"url"`
				Purpose string `json:"purpose"`
				From    string `json:"from"`
				AskNo   uint64 `json:"ask_no"`
			} `json:"args"`
		}
		var answer struct {
			Ok *struct {
				ID        string `json:"id"`
				IP        string `json:"ip"`
				Family    int    `json:"family"`
				Scheme    string `json:"scheme"`
				Port      int    `json:"port"`
				Host      string `json:"host"`
				ExpiresAt uint64 `json:"expires_at"`
				AskNo     uint64 `json:"ask_no"`
			} `json:"ok"`
			Error string `json:"error"`
		}
		if json.Unmarshal([]byte(c.Body), &body) != nil || json.Unmarshal([]byte(c.Answer), &answer) != nil {
			t.Fatalf("%s does not read", c.Name)
		}
		host.Answer("egress_pin", runtimetest.Sealed([]byte(c.Answer)))
		u := body.Args.URL
		pin, code := s.decided(context.Background(), b, pinnedRequest{url: u, uri: network.ParseURI(u),
			purpose: body.Args.Purpose, from: body.Args.From, pin: pinned.Pin{AskNo: body.Args.AskNo}})
		asked := host.Requests("egress_pin")
		if len(asked) != i+1 {
			t.Fatalf("%s: CYFR was asked %d times; want %d", c.Name, len(asked), i+1)
		}
		// The request's members sort recheck between purpose and url.
		if got, want := string(asked[i].Plain), strings.Replace(c.Body, `,"url":`, `,"recheck":true,"url":`, 1); got != want {
			t.Fatalf("%s: CYFR opened %s; want %s", c.Name, got, want)
		}
		switch {
		case answer.Ok != nil:
			want := pinned.Pin{ID: answer.Ok.ID, IP: answer.Ok.IP, Family: answer.Ok.Family, Scheme: answer.Ok.Scheme,
				Port: answer.Ok.Port, Host: answer.Ok.Host, ExpiresAt: answer.Ok.ExpiresAt, AskNo: answer.Ok.AskNo}
			if code != "" || pin != want {
				t.Errorf("%s: read %+v, refused %q; want %+v", c.Name, pin, code, want)
			}
		case answer.Error == "":
			t.Fatalf("%s's answer is neither a pin nor a refusal", c.Name)
		case code != "pin_"+answer.Error:
			t.Errorf("%s: refused %q, read %+v; want pin_%s", c.Name, code, pin, answer.Error)
		}
	}
}

// ownAsker is a service's relay state that asks CYFR for an attempt of its
// own, on a host of its own: the attempt's binding and the state.
func ownAsker(t *testing.T) (*runtimetest.Host, *bound, *relayState) {
	t.Helper()
	host := runtimetest.Start(t)
	a := host.Attempt(runtimetest.AttemptOptions{Service: testService, Boot: testBoot, Reagent: []byte("reagent")})
	b, ok := boundOf(a.Assignment, a.Keys, host.URL)
	if !ok {
		t.Fatal("the attempt's keys do not name its attempt")
	}
	s := &relayState{p: RelayParams{Runner: relayRunner, Log: &testLog{},
		Options: RelayOptions{Host: NewHostClient(), Count: count.New(int64(locusroles.Runtime.Memory.Answering))}}}
	return host, b, s
}

// guardedCase is one call of host_api.json's guarded_cases: the body CYFR
// opens and the answer it writes.
type guardedCase struct {
	Name   string `json:"name"`
	Body   string `json:"body"`
	Answer string `json:"answer"`
}

// The service's recheck of a pinned request is the vectors' recheck, byte
// for byte as CYFR opens it: the request under the number of the pin the
// service holds, and recheck true. Its answer reads as the pin, under that
// number; the same recheck answered spent, once the number is spent, ends
// the fetch pin_spent.
func TestTheRecheckNamesThePinsNumberAndItsSpentAnswerEndsPinSpent(t *testing.T) {
	var v struct {
		Guarded struct {
			Pin []guardedCase `json:"pin"`
		} `json:"guarded_cases"`
	}
	vector(t, "host_api.json", &v)
	rows := map[string]guardedCase{}
	for _, c := range v.Guarded.Pin {
		rows[c.Name] = c
	}
	recheck, spent := rows["recheck"], rows["recheck_spent"]
	var body struct {
		Args struct {
			URL     string `json:"url"`
			Purpose string `json:"purpose"`
			AskNo   uint64 `json:"ask_no"`
		} `json:"args"`
	}
	if recheck.Body == "" || spent.Body != recheck.Body || json.Unmarshal([]byte(recheck.Body), &body) != nil {
		t.Fatalf("guarded_cases' recheck rows: %+v, %+v", recheck, spent)
	}
	host, b, s := ownAsker(t)
	u := body.Args.URL
	req := pinnedRequest{url: u, uri: network.ParseURI(u), purpose: body.Args.Purpose, pin: pinned.Pin{AskNo: body.Args.AskNo}}

	host.Answer("egress_pin", runtimetest.Sealed([]byte(recheck.Answer)))
	if pin, code := s.decided(context.Background(), b, req); code != "" || pin.AskNo != body.Args.AskNo {
		t.Fatalf("the recheck read %+v, refused %q", pin, code)
	}
	host.Answer("egress_pin", runtimetest.Sealed([]byte(spent.Answer)))
	if pin, code := s.decided(context.Background(), b, req); code != "pin_spent" {
		t.Fatalf("the spent recheck read %+v, refused %q", pin, code)
	}
	asked := host.Requests("egress_pin")
	if len(asked) != 2 || string(asked[0].Plain) != recheck.Body || string(asked[1].Plain) != spent.Body {
		t.Fatalf("CYFR opened %v", asked)
	}
}

// pinnedURL is one case of host_api.json's pinned_urls: a guest's URL, the
// target the runner's frame names for it, the pin CYFR answers for it and
// the URL the service sends the request as.
type pinnedURL struct {
	Why    string `json:"why"`
	URL    string `json:"url"`
	Target string `json:"target"`
	Pin    struct {
		Scheme string `json:"scheme"`
		Host   string `json:"host"`
		Port   int    `json:"port"`
	} `json:"pin"`
	Form string `json:"form"`
}

// The service sends a pinned request as the URL the vectors' pinned_urls
// write of the pin it holds and the runner's frame, and asks its recheck
// with that URL, under the pin's number: the URL CYFR bound the number to,
// however the guest spelled its own. A pin naming that URL's origin is the
// request's.
func TestARecheckAsksWithTheURLTheServiceSends(t *testing.T) {
	var v struct {
		PinnedURLs []pinnedURL `json:"pinned_urls"`
	}
	vector(t, "host_api.json", &v)
	if len(v.PinnedURLs) < 15 {
		t.Fatalf("%d pinned URLs", len(v.PinnedURLs))
	}
	host, b, s := ownAsker(t)
	expires := uint64(time.Now().Add(time.Minute).UnixMilli())
	for i, c := range v.PinnedURLs {
		number := uint64(i + 1)
		ip, family := "203.0.113.10", 4
		if strings.HasPrefix(c.Pin.Host, "[") {
			ip, family = unbracket(c.Pin.Host), 6
		}
		pin := pinned.Pin{ID: "pin_V" + strconv.Itoa(i), IP: ip, Family: family, Scheme: c.Pin.Scheme,
			Port: c.Pin.Port, Host: c.Pin.Host, ExpiresAt: expires, AskNo: number}
		req, _ := pinnedAdmitted(b, heldPin{pin: pin, purpose: "fetch"},
			runnerwire.Frame{Method: "GET", Path: c.Target, Headers: [][2]string{}})
		if req.url != c.Form {
			t.Errorf("%s: %s is sent as %s; want %s", c.Why, c.URL, req.url, c.Form)
		}
		answer := map[string]any{"v": 4, "ok": map[string]any{"id": pin.ID, "ip": ip, "family": family,
			"scheme": pin.Scheme, "port": pin.Port, "host": pin.Host, "expires_at": expires, "ask_no": number}}
		plain, err := wirejson.Write(answer)
		if err != nil {
			t.Fatal(err)
		}
		host.Answer("egress_pin", runtimetest.Sealed(plain))
		if got, code := s.decided(context.Background(), b, req); code != "" || got.AskNo != number {
			t.Errorf("%s: the recheck read %+v, refused %q", c.Why, got, code)
		}
	}
	asked := host.Requests("egress_pin")
	if len(asked) != len(v.PinnedURLs) {
		t.Fatalf("CYFR was asked %d rechecks", len(asked))
	}
	for i, c := range v.PinnedURLs {
		want := map[string]any{"url": c.Form, "purpose": "fetch",
			"ask_no": wirejson.Number(strconv.Itoa(i + 1)), "recheck": true}
		if !sameArgs(asked[i].Args, want) {
			t.Errorf("%s: the recheck asked %v; want %v", c.Why, asked[i].Args, want)
		}
	}
}

// A recheck whose answer was lost is asked once more under the same number,
// as egress_pin's class says, and answered spent, its number spent by the
// first: the fetch ends pin_spent and reaches no upstream, and the relay
// stays open, the runner's next fetch carried whole.
func TestALostRecheckAnsweredSpentEndsTheFetchAndLeavesTheRelayOpen(t *testing.T) {
	up := serveUpstream(t, reached)
	r := newFetchRig(t)
	pin := r.pin(up.url("/spent"), "fetch", "")
	var asks atomic.Int32
	r.host.Script("egress_pin", func(args map[string]any, _ runtimetest.Call) runtimetest.Answer {
		if asks.Add(1) == 1 {
			return runtimetest.Drop()
		}
		return runtimetest.Refuse("spent", map[string]any{"ask_no": args["ask_no"]})
	})
	if got := r.read(r.fetch(pin, "GET", "/spent", nil, nil), true); got.end != "pin_spent" {
		t.Fatalf("ended %q", got.end)
	}
	asked := r.host.Requests("egress_pin")
	want := map[string]any{"url": up.url("/spent"), "purpose": "fetch", "ask_no": wirejson.Number("1"), "recheck": true}
	if len(asked) != 3 || !sameArgs(asked[1].Args, want) || !sameArgs(asked[2].Args, want) {
		t.Fatalf("CYFR was asked %v", asked)
	}
	if len(up.requests()) != 0 {
		t.Fatal("a fetch whose number was spent connected")
	}

	r.host.Script("egress_pin", nil)
	next := r.pin(up.url("/next"), "fetch", "")
	if got := r.read(r.fetch(next, "GET", "/next", nil, nil), true); got.end != "" || string(got.body) != "reached /next" {
		t.Fatalf("the next fetch ended %q with %q", got.end, got.body)
	}
	waitFor(t, func() bool { return r.count.Held() == 0 })
}

// An attached fetch's number reaches CYFR in the request the service posts,
// as its frame carried it, each fetch's its own.
func TestAnAttachedFetchPostsItsFramesNumber(t *testing.T) {
	r := newFetchRig(t)
	var numbers []uint64
	for _, name := range []string{"call_a", "call_b"} {
		r.host.Answer("attached_fetch", runtimetest.Frames([]byte("hsealed-head"), []byte("esealed-end")))
		re := r.attached(name, "GET", "https://api.test/x", nil, nil)
		numbers = append(numbers, r.asks)
		if got := r.read(re, true); got.end != "" {
			t.Fatalf("%s ended %q", name, got.end)
		}
	}
	posted := r.host.Requests("attached_fetch")
	if len(posted) != 2 || numbers[0] == numbers[1] {
		t.Fatalf("CYFR saw %v under %v", posted, numbers)
	}
	for i, p := range posted {
		if n, ok := wirejson.Uint(p.Args["ask_no"], wirejson.MaxSafeInteger); !ok || n != numbers[i] {
			t.Fatalf("the attached fetch under %d posted ask_no %v", numbers[i], p.Args["ask_no"])
		}
	}
}

// A rate CYFR refuses ends the fetch before any connection.
func TestARefusedRateEndsTheFetchBeforeAnyConnection(t *testing.T) {
	r := newFetchRig(t)
	up := serveUpstream(t, reached)
	r.host.Answer("take_rate", runtimetest.Refuse("guest_error", map[string]any{"type": "rate_limited", "message": "no"}))
	pin := r.pin(up.url("/"), "fetch", "")
	if got := r.read(r.fetch(pin, "GET", "/", nil, nil), true); got.end != "rate_limited" || len(up.requests()) != 0 {
		t.Fatalf("ended %q, the upstream saw %d", got.end, len(up.requests()))
	}
}

// The attempt's edge and limits are checked again, outside the runner.
func TestTheEdgeAndLimitsAreCheckedAgainOutsideTheRunner(t *testing.T) {
	up := serveUpstream(t, reached)
	for _, c := range []struct {
		name    string
		egress  map[string]any
		limits  map[string]any
		method  string
		headers [][2]string
		want    string
	}{
		{"method", map[string]any{"domains": []any{"api.test"}, "methods": []any{"POST"}, "schemes": []any{"http"}}, nil, "GET", nil, "method_blocked"},
		{"scheme", map[string]any{"domains": []any{"api.test"}, "methods": []any{"GET"}, "schemes": []any{"https"}}, nil, "GET", nil, "scheme_blocked"},
		{"domain", map[string]any{"domains": []any{"other.test"}, "methods": []any{"GET"}, "schemes": []any{"http"}}, nil, "GET", nil, "domain_blocked"},
		{"size", openEgress, map[string]any{"max_request_size": 64}, "GET", [][2]string{{"x-pad", strings.Repeat("a", 64)}}, "request_too_large"},
	} {
		t.Run(c.name, func(t *testing.T) {
			r := newFetchRig(t, func(o *runtimetest.AttemptOptions) { o.Egress, o.Limits = c.egress, c.limits })
			pin := r.pin(up.url("/"), "fetch", "")
			if got := r.read(r.fetch(pin, c.method, "/", c.headers, nil), true); got.end != c.want {
				t.Fatalf("ended %q", got.end)
			}
		})
	}
	if len(up.requests()) != 0 {
		t.Fatal("a fetch outside the edge connected")
	}
}

// An answer past the attempt's max_response_size ends the fetch, a
// fetch's and a stream's alike.
func TestAnAnswerPastMaxResponseSizeEndsTheFetch(t *testing.T) {
	up := serveUpstream(t, func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(bytes.Repeat([]byte("a"), 4096)) })
	for _, purpose := range []string{"fetch", "stream"} {
		r := newFetchRig(t, func(o *runtimetest.AttemptOptions) { o.Limits = map[string]any{"max_response_size": 1000} })
		pin := r.pin(up.url("/"), purpose, "")
		if got := r.read(r.fetch(pin, "GET", "/", nil, nil), true); got.end != "response_too_large" {
			t.Fatalf("a %s ended %q", purpose, got.end)
		}
	}
}

// A stream outlives its pin: it is read on past the pin's expiry to its
// end; the pin decides the connect, not the reads after it.
func TestAStreamOutlivesItsPin(t *testing.T) {
	r := newFetchRig(t)
	r.host.Pins(map[string]string{"api.test": "127.0.0.1"}, 400*time.Millisecond)
	up := serveUpstream(t, func(w http.ResponseWriter, _ *http.Request) {
		for i := range 4 {
			_, _ = io.WriteString(w, strconv.Itoa(i))
			w.(http.Flusher).Flush()
			time.Sleep(250 * time.Millisecond) // sleep-ok: the upstream's own pace, past the pin's expiry
		}
	})
	pin := r.pin(up.url("/"), "stream", "")
	if got := r.read(r.fetch(pin, "GET", "/", nil, nil), true); got.end != "" || string(got.body) != "0123" {
		t.Fatalf("the stream ended %q with %q", got.end, got.body)
	}
}

// A pin CYFR grants for a metadata address ends the fetch
// private_ip_blocked after the rate and CYFR's decision, and connects
// nowhere.
func TestAMetadataAddressIsRefusedWhateverPinNamesIt(t *testing.T) {
	for _, ip := range []string{"169.254.169.254", "fe80::1%lo"} {
		r := newFetchRig(t)
		r.host.Pins(map[string]string{"api.test": ip}, time.Minute)
		pin := r.pin("http://api.test/latest", "fetch", "")
		if got := r.read(r.fetch(pin, "GET", "/latest", nil, nil), true); got.end != "private_ip_blocked" {
			t.Fatalf("a pin to %s ended %q", ip, got.end)
		}
		if len(r.host.Requests("take_rate")) != 1 || len(r.host.Requests("egress_pin")) != 2 {
			t.Fatalf("the refusal of %s came before the rate or the decision", ip)
		}
	}
}

// A body past one credit window completes as the runner grants credit, each
// chunk within the credit and the chunk bound; a runner that grants none
// holds the service at its credit until the deadline, which ends the fetch
// timeout and closes the upstream.
func TestAFetchIsCarriedUnderTheRunnersCredit(t *testing.T) {
	size := runnerwire.InitialCredit + 3*runnerwire.ChunkBytes + 17
	big := bytes.Repeat([]byte("b"), size)
	up := serveUpstream(t, func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(big) })
	r := newFetchRig(t, func(o *runtimetest.AttemptOptions) { o.Limits = map[string]any{"max_response_size": 4 * size} })
	pin := r.pin(up.url("/big"), "fetch", "")
	got := r.read(r.fetch(pin, "GET", "/big", nil, nil), true)
	if got.end != "" || !bytes.Equal(got.body, big) {
		t.Fatalf("ended %q with %d bytes of %d", got.end, len(got.body), size)
	}
	for _, n := range got.chunks {
		if n > runnerwire.ChunkBytes {
			t.Fatalf("a chunk of %d bytes", n)
		}
	}
	waitFor(t, func() bool { return r.count.Held() == 0 })

	// A credit that is no whole chunk bounds the next chunk to it.
	r = newFetchRig(t, func(o *runtimetest.AttemptOptions) { o.Limits = map[string]any{"max_response_size": 4 * size} })
	pin = r.pin(up.url("/big"), "fetch", "")
	re := r.fetch(pin, "GET", "/big", nil, nil)
	isChunk := func(f runnerwire.Frame) bool {
		return f.Re == re && f.Kind == runnerwire.KindFetchChunk && len(f.Body) > 0
	}
	for sent := 0; sent < runnerwire.InitialCredit; {
		sent += len(r.until("a chunk of the first window", isChunk).Body)
	}
	r.credit(re, 1000)
	if f := r.until("the chunk the credit allows", isChunk); len(f.Body) != 1000 {
		t.Fatalf("a credit of 1000 bytes was answered with a chunk of %d", len(f.Body))
	}
	r.credit(re, runnerwire.InitialCredit)
	if got := r.read(re, true); got.end != "" || len(got.body) != size-runnerwire.InitialCredit-1000 {
		t.Fatalf("ended %q with %d more bytes", got.end, len(got.body))
	}
	waitFor(t, func() bool { return r.count.Held() == 0 })

	closed := make(chan struct{})
	stuck := serveUpstream(t, func(w http.ResponseWriter, req *http.Request) {
		_, _ = w.Write(big)
		<-req.Context().Done()
		close(closed)
	})
	r = newFetchRig(t, func(o *runtimetest.AttemptOptions) {
		o.Limits = map[string]any{"max_response_size": 4 * size}
		o.Timeout = 2 * time.Second
	})
	pin = r.pin(stuck.url("/big"), "fetch", "")
	got = r.read(r.fetch(pin, "GET", "/big", nil, nil), false)
	if got.end != "timeout" || len(got.body) != runnerwire.InitialCredit {
		t.Fatalf("a runner granting nothing got %d bytes, ended %q", len(got.body), got.end)
	}
	select {
	case <-closed:
	case <-time.After(10 * time.Second):
		t.Fatal("the upstream was not closed at the deadline")
	}
	waitFor(t, func() bool { return r.count.Held() == 0 })
}

// A peer that never speaks ends the fetch at the node's timeout: over https
// connect_timeout, its handshake part of the connect, and over http
// timeout, long before the attempt's deadline.
func TestAPeerThatNeverSpeaksEndsAtTheNodesTimeout(t *testing.T) {
	for _, c := range []struct{ scheme, want string }{{"https", "connect_timeout"}, {"http", "timeout"}} {
		port := peer(t, func(c net.Conn) { time.Sleep(10 * time.Second) }) // sleep-ok: a peer that never speaks
		r := newFetchRig(t, func(o *runtimetest.AttemptOptions) {
			o.Limits = map[string]any{"timeout": "1s"}
			o.Timeout = time.Minute
		})
		pin := r.pin(c.scheme+"://api.test:"+strconv.Itoa(port)+"/", "fetch", "")
		started := time.Now()
		got := r.read(r.fetch(pin, "GET", "/", nil, nil), true)
		if got.end != c.want || time.Since(started) < time.Second || time.Since(started) > 20*time.Second {
			t.Fatalf("over %s ended %q after %v", c.scheme, got.end, time.Since(started))
		}
	}
}

// A transport's failure is given the name a guest's words carry: a
// connection refused econnrefused; any close or reset, at once, after the
// request or within the answer, closed; a malformed answer, a head past its
// bound or a TLS failure http_error.
func TestATransportFailureIsNamedAsTheElixirServiceNamesIt(t *testing.T) {
	// A port bound and never listened on refuses every connection, and no
	// other socket of the host can take it while the test holds it: a
	// listener closed to free a port could be bound again by another test
	// before the dial, which then reaches that test's server.
	refused := func() int {
		fd, err := syscall.Socket(syscall.AF_INET, syscall.SOCK_STREAM, 0)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = syscall.Close(fd) })
		if err := syscall.Bind(fd, &syscall.SockaddrInet4{Addr: [4]byte{127, 0, 0, 1}}); err != nil {
			t.Fatal(err)
		}
		sa, err := syscall.Getsockname(fd)
		if err != nil {
			t.Fatal(err)
		}
		return sa.(*syscall.SockaddrInet4).Port
	}
	readRequest := func(c net.Conn) { _, _ = bufio.NewReader(c).ReadString('\n') }
	reset := func(c net.Conn) { _ = c.(*net.TCPConn).SetLinger(0) }
	tlsUpstream := httptest.NewTLSServer(http.HandlerFunc(reached))
	t.Cleanup(tlsUpstream.Close)
	tlsPort := tlsUpstream.Listener.Addr().(*net.TCPAddr).Port
	for _, c := range []struct {
		name, scheme string
		port         int
		want         string
	}{
		{"refused", "http", refused(), "econnrefused"},
		{"closed at once", "http", peer(t, func(net.Conn) {}), "closed"},
		{"reset at once", "http", peer(t, reset), "closed"},
		{"closed after the request", "http", peer(t, readRequest), "closed"},
		{"reset after the request", "http", peer(t, func(c net.Conn) { readRequest(c); reset(c) }), "closed"},
		{"closed within the body", "http", peer(t, func(c net.Conn) {
			readRequest(c)
			_, _ = io.WriteString(c, "HTTP/1.1 200 OK\r\ncontent-length: 100\r\n\r\nabc")
			time.Sleep(200 * time.Millisecond) // sleep-ok: the body's first bytes read before the close
		}), "closed"},
		{"garbage", "http", peer(t, func(c net.Conn) {
			readRequest(c)
			_, _ = io.WriteString(c, "hello there\r\n\r\n")
			time.Sleep(time.Second) // sleep-ok: the answer read before the close
		}), "http_error"},
		{"a head past its bound", "http", peer(t, func(c net.Conn) {
			readRequest(c)
			_, _ = io.WriteString(c, "HTTP/1.1 200 OK\r\n"+strings.Repeat("x-pad: "+strings.Repeat("a", 8000)+"\r\n", 64)+"content-length: 0\r\n\r\n")
			time.Sleep(time.Second) // sleep-ok: the head read before the close
		}), "http_error"},
		{"closed at once over https", "https", peer(t, func(net.Conn) {}), "closed"},
		{"plain to https", "https", peer(t, func(c net.Conn) {
			readRequest(c)
			_, _ = io.WriteString(c, "HTTP/1.1 400 Bad Request\r\ncontent-length: 0\r\n\r\n")
			time.Sleep(time.Second) // sleep-ok: the answer read before the close
		}), "http_error"},
		{"a certificate no root signs", "https", tlsPort, "http_error"},
	} {
		t.Run(c.name, func(t *testing.T) {
			r := newFetchRig(t)
			pin := r.pin(c.scheme+"://api.test:"+strconv.Itoa(c.port)+"/", "fetch", "")
			if got := r.read(r.fetch(pin, "GET", "/", nil, nil), true); got.end != c.want {
				t.Fatalf("ended %q; the Elixir service names it %q", got.end, c.want)
			}
		})
	}
}

// An attached fetch is posted by the service as the host call
// attached_fetch, its frames relayed unopened, each whole under the
// runner's credit; CYFR's refusal is relayed as its attached_refusal and
// the fetch ends refused; any other status is lost; and the edge is
// checked again before any call.
func TestAnAttachedFetchIsPostedAndItsAnswerRelayedUnopened(t *testing.T) {
	r := newFetchRig(t)
	frames := [][]byte{[]byte("hsealed-head"), []byte("csealed-chunk"), []byte("esealed-end")}
	r.host.Answer("attached_fetch", runtimetest.Frames(frames...))
	got := r.read(r.attached("call_1", "GET", "https://api.test/x", [][2]string{{"accept", "*/*"}}, nil), true)
	if got.end != "" || len(got.frames) != 3 || !bytes.Equal(got.frames[1], frames[1]) {
		t.Fatalf("ended %q with %q", got.end, got.frames)
	}
	posted := r.host.Requests("attached_fetch")
	if len(posted) != 1 || posted[0].Args["call_id"] != callIDOf("call_1") || posted[0].Args["connection"] != "api_key" ||
		posted[0].Args["url"] != "https://api.test/x" {
		t.Fatalf("CYFR saw %v", posted)
	}
	if len(r.host.Requests("take_rate")) != 0 {
		t.Fatal("the service took a rate CYFR takes itself")
	}

	r.host.Answer("attached_fetch", runtimetest.Sealed([]byte(`{"v":4,"error":"destination_mismatch"}`)))
	got = r.read(r.attached("call_2", "GET", "https://api.test/x", nil, nil), true)
	if got.end != "refused" || got.refusal == nil || got.refusal.Header == "" || len(got.refusal.Body) == 0 {
		t.Fatalf("a refusal ended %q with %+v", got.end, got.refusal)
	}

	r.host.Answer("attached_fetch", runtimetest.Status(503, []byte(`{"v":4,"error":"unavailable"}`)))
	if got = r.read(r.attached("call_3", "GET", "https://api.test/x", nil, nil), true); got.end != "lost" {
		t.Fatalf("a 503 ended %q", got.end)
	}

	before := len(r.host.Requests("attached_fetch"))
	if got = r.read(r.attached("call_4", "GET", "https://elsewhere.example/x", nil, nil), true); got.end != "domain_blocked" ||
		len(r.host.Requests("attached_fetch")) != before {
		t.Fatalf("an attached fetch outside the edge ended %q", got.end)
	}
}

// An attached fetch is checked again outside the runner as a pinned one
// is: a method, a scheme or a request size outside the attempt's edge and
// limits ends it method_blocked, scheme_blocked or request_too_large before
// any call, and nothing reaches CYFR's attached_fetch or the upstream.
func TestAnAttachedFetchOutsideTheEdgeOrLimitsIsRefusedBeforeAnyCall(t *testing.T) {
	up := serveUpstream(t, reached)
	for _, c := range []struct {
		name   string
		egress map[string]any
		limits map[string]any
		method string
		body   []byte
		want   string
	}{
		{"method", map[string]any{"domains": []any{"api.test"}, "methods": []any{"GET"}, "schemes": []any{"http"}}, nil, "POST", nil, "method_blocked"},
		{"scheme", map[string]any{"domains": []any{"api.test"}, "methods": []any{"GET"}, "schemes": []any{"https"}}, nil, "GET", nil, "scheme_blocked"},
		{"size", openEgress, map[string]any{"max_request_size": 64}, "GET", bytes.Repeat([]byte("a"), 100), "request_too_large"},
	} {
		t.Run(c.name, func(t *testing.T) {
			r := newFetchRig(t, func(o *runtimetest.AttemptOptions) { o.Egress, o.Limits = c.egress, c.limits })
			if got := r.read(r.attached("call_"+c.name, c.method, up.url("/x"), nil, c.body), true); got.end != c.want {
				t.Fatalf("ended %q", got.end)
			}
			if got := r.host.Requests(""); len(got) != 0 {
				t.Fatalf("CYFR saw %v", got)
			}
		})
	}
	if len(up.requests()) != 0 {
		t.Fatal("an attached fetch outside the edge reached the upstream")
	}
}

// An attached fetch's call that reached no CYFR ends uncertain, as one
// whose answer never came does: no code tells a runner it was not sent.
func TestAnAttachedFetchThatReachedNoCYFREndsUncertain(t *testing.T) {
	r := newFetchRig(t)
	r.host.Close()
	if got := r.read(r.attached("call_1", "GET", "https://api.test/x", nil, nil), true); got.end != "uncertain" {
		t.Fatalf("ended %q", got.end)
	}
}

// A transport failure after an attached fetch's status, the connection to
// CYFR cut inside its frames, ends the fetch http_error: the frame read
// before the cut is relayed, and nothing reads the cut as the answer's end.
func TestAnAttachedFetchWhoseConnectionToCYFRIsCutAfterItsStatusEndsHTTPError(t *testing.T) {
	frame := []byte("cabcde")
	chunk := append([]byte{0, 0, 0, byte(len(frame))}, frame...)
	cyfr := rawCYFR(t, "HTTP/1.1 200 OK\r\ncontent-type: "+hostapi.FramesContentType+"\r\ntransfer-encoding: chunked\r\n\r\n"+
		strconv.FormatInt(int64(len(chunk)), 16)+"\r\n"+string(chunk)+"\r\n", nil)
	r := relayAt(t, runtimetest.Start(t), count.New(int64(locusroles.Runtime.Memory.Answering)), cyfr,
		func(o *runtimetest.AttemptOptions) { o.Egress, o.NoHostURL = openEgress, true })
	got := r.read(r.attached("call_cut", "GET", "https://api.test/x", nil, nil), true)
	if got.end != "http_error" || len(got.frames) != 1 || !bytes.Equal(got.frames[0], frame) {
		t.Fatalf("ended %q with %q", got.end, got.frames)
	}
}

// An attached fetch's frames are carried under the runner's credit: a
// runner granting nothing holds the service at its credit until the
// deadline; the chunks' bodies are bounded by max_response_size.
func TestAnAttachedFetchIsCarriedUnderTheRunnersCredit(t *testing.T) {
	piece := bytes.Repeat([]byte("z"), 32_000)
	var frames [][]byte
	for range runnerwire.InitialCredit/len(piece) + 10 {
		frames = append(frames, append([]byte("c"), piece...))
	}
	r := newFetchRig(t, func(o *runtimetest.AttemptOptions) {
		o.Limits = map[string]any{"max_response_size": 100 * len(piece)}
		o.Timeout = 2 * time.Second
	})
	r.host.Answer("attached_fetch", runtimetest.Frames(frames...))
	got := r.read(r.attached("call_1", "GET", "https://api.test/x", nil, nil), false)
	if got.end != "timeout" || len(got.frames) == 0 || len(got.frames) == len(frames) {
		t.Fatalf("a runner granting nothing got %d frames, ended %q", len(got.frames), got.end)
	}
	r = newFetchRig(t, func(o *runtimetest.AttemptOptions) { o.Limits = map[string]any{"max_response_size": 3 * len(piece)} })
	r.host.Answer("attached_fetch", runtimetest.Frames(frames[:5]...))
	if got = r.read(r.attached("call_2", "GET", "https://api.test/x", nil, nil), true); got.end != "response_too_large" {
		t.Fatalf("ended %q", got.end)
	}
}

// Past max_fetches open, the next fetch closes the channel.
func TestAFetchPastMaxFetchesClosesTheChannel(t *testing.T) {
	r := newFetchRig(t)
	hold := make(chan struct{})
	t.Cleanup(func() { close(hold) })
	r.host.Answer("attached_fetch", runtimetest.Hold(hold, runtimetest.Frames()))
	for i := range runnerwire.MaxFetches {
		r.attached("call_"+strconv.Itoa(i), "GET", "https://api.test/x", nil, nil)
	}
	waitFor(t, func() bool { return len(r.host.Requests("attached_fetch")) == runnerwire.MaxFetches })
	r.attached("call_past", "GET", "https://api.test/x", nil, nil)
	if f := r.until("the close", isClose); f.Reason != "too_many_fetches" {
		t.Fatalf("closed for %q", f.Reason)
	}
}

// An authority whose resources name no egress grants no fetch: its every
// list is empty, and an empty list denies.
func TestAnEdgeThatGrantsNothingDeniesEveryFetch(t *testing.T) {
	r := newRelayRig(t)
	r.host.Pins(map[string]string{"api.test": "127.0.0.1"}, time.Minute)
	up := serveUpstream(t, reached)
	pin := r.pin(up.url("/"), "fetch", "")
	if got := r.read(r.fetch(pin, "GET", "/", nil, nil), true); got.end != "method_blocked" || len(up.requests()) != 0 {
		t.Fatalf("ended %q", got.end)
	}
}

// A pin names a URL only by its own scheme, host and effective port: a
// hostname in any case, an IP literal bracketed or not.
func TestAPinNamesAURLByItsOwnSchemeHostAndPort(t *testing.T) {
	pin := func(scheme, host string, port int) pinned.Pin {
		return pinned.Pin{Scheme: scheme, Host: host, Port: port}
	}
	for _, c := range []struct {
		pin  pinned.Pin
		url  string
		want bool
	}{
		{pin("https", "api.test", 443), "https://API.test/x", true},
		{pin("https", "api.test", 443), "https://api.test:443/x", true},
		{pin("http", "api.test", 80), "https://api.test/x", false},
		{pin("https", "api.test", 8443), "https://api.test/x", false},
		{pin("https", "other.test", 443), "https://api.test/x", false},
		{pin("http", "[::1]", 8080), "http://[::1]:8080/", true},
		{pin("http", "::1", 8080), "http://[::1]:8080/", true},
	} {
		if got := names(c.pin, network.ParseURI(c.url)); got != c.want {
			t.Errorf("%+v names %s: %v", c.pin, c.url, got)
		}
	}
}

// An IPv6 pin connects to its literal, the Host its own host's.
func TestAnIPv6PinConnectsToItsLiteral(t *testing.T) {
	ln, err := net.Listen("tcp", "[::1]:0")
	if err != nil {
		t.Skipf("this machine has no IPv6 loopback: %v", err)
	}
	var host string
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		host = req.Host
		_, _ = io.WriteString(w, "six")
	})}
	go func() { _ = srv.Serve(ln) }()
	t.Cleanup(func() { _ = srv.Close() })
	port := ln.Addr().(*net.TCPAddr).Port
	r := newFetchRig(t)
	r.host.Pins(map[string]string{"api.test": "::1"}, time.Minute)
	pin := r.pin("http://api.test:"+strconv.Itoa(port)+"/", "fetch", "")
	if got := r.read(r.fetch(pin, "GET", "/", nil, nil), true); got.end != "" || string(got.body) != "six" ||
		host != "api.test:"+strconv.Itoa(port) {
		t.Fatalf("ended %q with %q, the Host %q", got.end, got.body, host)
	}
}

// The service's own calls are asked again as their class says: an
// egress_pin whose answer was lost once more, then pin_lost; a take_rate,
// never asked again, rate_limited at once.
func TestTheServicesOwnCallsAreAskedAgainAsTheirClassSays(t *testing.T) {
	up := serveUpstream(t, reached)
	r := newFetchRig(t)
	pin := r.pin(up.url("/"), "fetch", "")
	r.host.Answer("egress_pin", runtimetest.Drop())
	if got := r.read(r.fetch(pin, "GET", "/", nil, nil), true); got.end != "pin_lost" || len(r.host.Requests("egress_pin")) != 3 {
		t.Fatalf("ended %q after %d asks", got.end, len(r.host.Requests("egress_pin")))
	}
	r = newFetchRig(t)
	pin = r.pin(up.url("/"), "fetch", "")
	r.host.Answer("take_rate", runtimetest.Drop())
	if got := r.read(r.fetch(pin, "GET", "/", nil, nil), true); got.end != "rate_limited" || len(r.host.Requests("take_rate")) != 1 {
		t.Fatalf("ended %q after %d takes", got.end, len(r.host.Requests("take_rate")))
	}
	if !r.log.has("take_rate's answer was lost; its effect is uncertain") {
		t.Fatalf("the log: %v", r.log.all())
	}
}

// An own call whose answer was lost is asked again under a fresh header
// and the same body: CYFR verifies each ask as a call of its own, under a
// nonce it has not seen, and reads the same request from both.
func TestAnOwnCallAskedAgainAfterALostAnswerGoesUnderAFreshHeaderWithTheSameBody(t *testing.T) {
	up := serveUpstream(t, reached)
	r := newFetchRig(t)
	pin := r.pin(up.url("/again"), "fetch", "")
	var asks atomic.Int32
	r.host.Script("egress_pin", func(map[string]any, runtimetest.Call) runtimetest.Answer {
		if asks.Add(1) == 1 {
			return runtimetest.Drop()
		}
		return runtimetest.Ok(map[string]any{"id": "pin_again", "ip": "127.0.0.1", "family": 4, "scheme": "http",
			"port": up.port, "host": "api.test", "expires_at": uint64(time.Now().Add(time.Minute).UnixMilli()), "ask_no": 1})
	})
	if got := r.read(r.fetch(pin, "GET", "/again", nil, nil), true); got.end != "" || string(got.body) != "reached /again" {
		t.Fatalf("ended %q with %q", got.end, got.body)
	}
	asked := r.host.Requests("egress_pin")
	if len(asked) != 3 {
		t.Fatalf("CYFR was asked %v", asked)
	}
	first, again := asked[1], asked[2]
	if !sameArgs(again.Args, first.Args) || !sameArgs(first.Args, map[string]any{"url": up.url("/again"), "purpose": "fetch",
		"ask_no": wirejson.Number("1"), "recheck": true}) {
		t.Fatalf("asked %v, then %v", first.Args, again.Args)
	}
	if first.Fields["nonce"] == again.Fields["nonce"] {
		t.Fatalf("asked again under the nonce %v", first.Fields["nonce"])
	}
	for name, v := range first.Fields {
		if name != "nonce" && name != "ts" && !sameField(v, again.Fields[name]) {
			t.Fatalf("asked again naming %s %v, not %v", name, again.Fields[name], v)
		}
	}
}

// A take_rate that reached no CYFR was never sent: its fetch ends
// rate_limited, and nothing says its effect is uncertain.
func TestATakeRateNeverSentIsNotUncertain(t *testing.T) {
	up := serveUpstream(t, reached)
	r := newFetchRig(t)
	pin := r.pin(up.url("/"), "fetch", "")
	r.host.Close()
	if got := r.read(r.fetch(pin, "GET", "/", nil, nil), true); got.end != "rate_limited" {
		t.Fatalf("ended %q", got.end)
	}
	if r.log.has("uncertain") {
		t.Fatalf("a call never sent was said uncertain: %v", r.log.all())
	}
}

// A header name with a space or a colon is refused by the relay's codec
// before the relay reads the fetch: the channel closes, and nothing reaches
// the upstream or CYFR.
func TestAHeaderNameWithASpaceOrAColonClosesTheChannel(t *testing.T) {
	up := serveUpstream(t, reached)
	for _, name := range []string{"x bad", "x:bad"} {
		r := newFetchRig(t)
		pin := r.pin(up.url("/"), "fetch", "")
		before := len(r.host.Requests(""))
		body := `{"v":1,"attempt":"` + r.attempt.Assignment.Attempt + `","seq":` + strconv.FormatUint(r.end.sent, 10) +
			`,"kind":"fetch","pin":"` + pin + `","method":"GET","path":"/","headers":[["` + name + `","v"]],"body":""}`
		r.relay.deliver(append([]byte{0, 0, 0, byte(len(body))}, body...))
		if f := r.until("the close", isClose); f.Reason != "malformed" {
			t.Fatalf("a header %q closed for %q", name, f.Reason)
		}
		if len(r.host.Requests("")) != before {
			t.Fatal("a refused fetch reached CYFR")
		}
	}
	if len(up.requests()) != 0 {
		t.Fatal("a refused fetch reached the upstream")
	}
}
