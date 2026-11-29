// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
)

// The service's own reports (host_client_test's service half): their
// bytes as host_api.json's report vectors have them, and how each crosses
// to CYFR's stand-in.

type reportVector struct {
	Fields map[string]any `json:"fields"`
	Body   string         `json:"body"`
	Header string         `json:"header"`
	Answer string         `json:"answer"`
}

// Each report of the vectors is the bytes the service writes: its body from
// its members, its header under the dispatch key the vectors' root
// derives, over the vectors' fields.
func TestEveryReportOfTheVectorsIsTheBytesTheServiceWrites(t *testing.T) {
	var v struct {
		Keys   map[string]string `json:"keys"`
		Report struct {
			reportVector
			Memory reportVector `json:"memory"`
		} `json:"report"`
		Events reportVector `json:"events_report"`
	}
	vector(t, "host_api.json", &v)
	dispatch, ok := macenvelope.DecodeRoot(v.Keys["dispatch_hex"])
	if !ok {
		t.Fatal("the vectors' dispatch key does not read")
	}
	for _, c := range []reportVector{v.Report.reportVector, v.Report.Memory} {
		var body struct {
			Args struct {
				Attempts []string `json:"attempts"`
				Member   string   `json:"member"`
				Runner   string   `json:"runner"`
				Memory   *string  `json:"memory"`
			} `json:"args"`
		}
		if err := json.Unmarshal([]byte(c.Body), &body); err != nil {
			t.Fatal(err)
		}
		got, err := exitBody(body.Args.Member, body.Args.Runner, body.Args.Attempts, "", body.Args.Memory)
		if err != nil || string(got) != c.Body {
			t.Fatalf("the exit report's body is %s, %v; want %s", got, err, c.Body)
		}
		header(t, dispatch, c)
	}
	var batch struct {
		Args struct {
			Events []struct {
				Name         string            `json:"name"`
				Measurements map[string]uint64 `json:"measurements"`
				Metadata     json.RawMessage   `json:"metadata"`
			} `json:"events"`
		} `json:"args"`
	}
	if err := json.Unmarshal([]byte(v.Events.Body), &batch); err != nil {
		t.Fatal(err)
	}
	var events []runnerwire.Event
	for _, e := range batch.Args.Events {
		metadata, err := wirejson.Object(e.Metadata)
		if err != nil {
			t.Fatal(err)
		}
		for k, val := range metadata {
			if n, isNumber := val.(wirejson.Number); isNumber {
				metadata[k], _ = wirejson.Uint(n, wirejson.MaxSafeInteger)
			}
		}
		events = append(events, runnerwire.Event{Name: e.Name, Measurements: e.Measurements, Metadata: metadata})
	}
	if len(events) != 9 {
		t.Fatalf("the batch carries %d events", len(events))
	}
	got, err := eventsBody(events)
	if err != nil || string(got) != v.Events.Body {
		t.Fatalf("the batch's body is %s, %v; want %s", got, err, v.Events.Body)
	}
	header(t, dispatch, v.Events)
}

func header(t *testing.T, dispatch macenvelope.Key, c reportVector) {
	t.Helper()
	fields := macenvelope.Message{"service": c.Fields["service"], "boot": c.Fields["boot"],
		"ts": uint64(c.Fields["ts"].(float64)), "nonce": c.Fields["nonce"]}
	got, err := workerauth.ReportHeader(dispatch, fields, []byte(c.Body))
	if err != nil || got != c.Header {
		t.Fatalf("the report's header is %s, %v; want %s", got, err, c.Header)
	}
}

// reportsHost is CYFR's stand-in serving a service's reports, and the
// service's credentials there.
func reportsHost(t *testing.T) (*runtimetest.Host, Credentials) {
	t.Helper()
	host := runtimetest.Start(t)
	key := runtimetest.NewServiceKey(t, testService)
	host.Serves(key)
	c, err := NewCredentials(testService, key.Hex, host.URL)
	if err != nil {
		t.Fatal(err)
	}
	return host, c
}

func exited(t *testing.T, c Credentials, hostURL string, refusal string, memory *string) (reported, string) {
	return NewHostClient().runnerExited(context.Background(), c, testBoot, at{member: "cyfr@m#boot_m", hostURL: hostURL},
		"runner_1", []string{"att_1"}, refusal, memory, NewCount(int64(locusroles.Runtime.Memory.Answering)), &testLog{})
}

// A runner's exit is reported signed with the service's dispatch key, under
// its service and boot, to the member its assignment names at that
// member's address; a report under another key is refused and lost, asked
// once more as its class allows.
func TestAnExitReportIsSignedWithTheDispatchKeyAndPostedToItsMember(t *testing.T) {
	host, c := reportsHost(t)
	if outcome, why := exited(t, c, host.URL, "", nil); outcome != reportedOK {
		t.Fatalf("the report came to %d (%s)", outcome, why)
	}
	seen := host.Requests("runner_exited")
	if len(seen) != 1 {
		t.Fatalf("the host saw %v", seen)
	}
	equal(t, "the report's args", seen[0].Args, map[string]any{"member": "cyfr@m#boot_m", "runner": "runner_1", "attempts": []any{"att_1"}})
	if seen[0].Fields["service"] != testService || seen[0].Fields["boot"] != testBoot || !strings.HasPrefix(seen[0].Header, "v1 kind=report ") {
		t.Fatalf("the report was signed %v: %s", seen[0].Fields, seen[0].Header)
	}
	stranger := runtimetest.NewServiceKey(t, testService)
	other, err := NewCredentials(testService, stranger.Hex, host.URL)
	if err != nil {
		t.Fatal(err)
	}
	if outcome, _ := exited(t, other, host.URL, "", nil); outcome != reportedNot {
		t.Fatalf("a report under another key came to %d", outcome)
	}
	refused := 0
	for _, r := range host.Requests("runner_exited") {
		if r.Refused == "bad_mac" {
			refused++
		}
	}
	if refused != 2 {
		t.Fatalf("the host refused %d tries", refused)
	}
}

// A report of a runner the keeper refused carries its refusal's code where
// CYFR has words for it; one ended for memory carries the limit.
func TestAnExitReportCarriesTheRefusalsCodeAndTheMemoryLimit(t *testing.T) {
	host, c := reportsHost(t)
	exited(t, c, host.URL, "capacity", nil)
	exited(t, c, host.URL, "uid_busy", nil)
	for _, m := range []string{"cap", "machine", "either"} {
		exited(t, c, host.URL, "", &m)
	}
	seen := host.Requests("runner_exited")
	if len(seen) != 5 {
		t.Fatalf("the host saw %d", len(seen))
	}
	if seen[0].Args["refusal"] != "capacity" {
		t.Fatalf("the first report: %v", seen[0].Args)
	}
	if _, has := seen[1].Args["refusal"]; has {
		t.Fatalf("a code CYFR has no words for was carried: %v", seen[1].Args)
	}
	for i, m := range []string{"cap", "machine", "either"} {
		if seen[2+i].Args["memory"] != m {
			t.Fatalf("report %d: %v", 2+i, seen[2+i].Args)
		}
	}
}

// A report to an address nothing listens at reaches no connection: kept,
// never answered lost.
func TestAReportNothingListensForIsUnsent(t *testing.T) {
	_, c := reportsHost(t)
	if outcome, why := exited(t, c, "http://127.0.0.1:9", "", nil); outcome != reportedKept || why != "no connection to CYFR was made" {
		t.Fatalf("the report came to %d (%s)", outcome, why)
	}
}

// An IPv6 literal is accepted as the host's address and never dialed: the
// client dials CYFR over IPv4 alone, so every call to it is unsent, as the
// Elixir service's are lost there (a stated difference).
func TestAnIPv6LiteralHostAddressIsNeverDialed(t *testing.T) {
	ln, err := net.Listen("tcp6", "[::1]:0")
	if err != nil {
		t.Skipf("no IPv6 loopback here: %v", err)
	}
	defer ln.Close()
	dialed := make(chan struct{}, 1)
	go func() {
		if conn, err := ln.Accept(); err == nil {
			conn.Close()
			dialed <- struct{}{}
		}
	}()
	key := runtimetest.NewServiceKey(t, testService)
	url := "http://" + ln.Addr().String()
	c, err := NewCredentials(testService, key.Hex, url)
	if err != nil {
		t.Fatalf("the address %s is refused: %v", url, err)
	}
	if outcome, why := exited(t, c, c.HostURL, "", nil); outcome != reportedKept || why != "no connection to CYFR was made" {
		t.Fatalf("the report came to %d (%s)", outcome, why)
	}
	select {
	case <-dialed:
		t.Fatal("the IPv6 address was dialed")
	case <-time.After(100 * time.Millisecond): // sleep-ok: no dial comes after the call's end
	}
}

// The configured address is kept without its trailing slash, so a report
// to it reaches the route itself.
func TestTheConfiguredAddressIsKeptWithoutItsTrailingSlash(t *testing.T) {
	host, _ := reportsHost(t)
	key := runtimetest.NewServiceKey(t, testService)
	host.Serves(key)
	c, err := NewCredentials(testService, key.Hex, host.URL+"/")
	if err != nil || c.HostURL != host.URL {
		t.Fatalf("the address is kept as %q, %v", c.HostURL, err)
	}
	if outcome, why := exited(t, c, c.HostURL, "", nil); outcome != reportedOK {
		t.Fatalf("the report came to %d (%s)", outcome, why)
	}
}

// A service id, a worker key or an address the service cannot be given is
// refused, and no format of the credentials shows a key.
func TestCredentialsReadTheirSettingsAndShowNoKey(t *testing.T) {
	key := runtimetest.NewServiceKey(t, testService)
	for why, c := range map[string][3]string{
		"a short key":         {testService, key.Hex[:62], "http://h:1"},
		"an address and path": {testService, key.Hex, "http://h:1/p"},
		"no service":          {"", key.Hex, "http://h:1"},
	} {
		if _, err := NewCredentials(c[0], c[1], c[2]); err == nil {
			t.Errorf("%s was taken", why)
		}
	}
	c, err := NewCredentials(testService, key.Hex, "http://h:1")
	if err != nil {
		t.Fatal(err)
	}
	for _, shown := range []string{c.String(), fmtAll(c)} {
		for _, secret := range key.Secrets() {
			if strings.Contains(shown, secret) {
				t.Fatalf("the credentials show a key: %s", shown)
			}
		}
	}
}

// fmtAll is c under every verb a log line may use.
func fmtAll(c Credentials) string {
	return fmt.Sprintf("%v %+v %#v %s %q %x", c, c, c, c, c, c)
}
