// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"context"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// What a home asks is answered as worker_api.json and locus_pool.json have
// it, over the home's stream.

// Every start of worker_api.json is answered as it says, and only the one
// accepted runs: the home sees one attach, its own.
func TestEveryStartOfTheVectorsIsAnsweredAsItSaysAndOnlyTheAcceptedOneRuns(t *testing.T) {
	var v struct {
		Starts []struct {
			Name  string `json:"name"`
			Start struct {
				Drop       string         `json:"drop"`
				Input      string         `json:"input"`
				Assignment string         `json:"assignment"`
				Keys       string         `json:"keys"`
				Extra      map[string]any `json:"extra"`
			} `json:"start"`
			Status int    `json:"status"`
			Answer string `json:"answer"`
		} `json:"starts"`
	}
	vector(t, "worker_api.json", &v)
	if len(v.Starts) != 10 {
		t.Fatalf("%d start cases", len(v.Starts))
	}
	r := startService(t, realRunners)
	echo := reagent(t, "echo.wasm")
	oks := 0
	for _, c := range v.Starts {
		change := c.Start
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
		status, answer := r.call("start", args)
		if status != c.Status || answer != c.Answer {
			t.Errorf("%s: answered %d %s; want %d %s", c.Name, status, answer, c.Status, c.Answer)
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

// Every body of worker_api.json that is no request of its callback is refused
// by the name the vectors give, and so is one asked as another callback, one
// past the bound and one of a callback there is not; the stream goes on.
func TestEveryQuestionThatDoesNotReadIsRefusedByItsName(t *testing.T) {
	var v struct {
		RequestBodies []struct {
			Why      string    `json:"why"`
			Body     string    `json:"body"`
			Callback string    `json:"callback"`
			Error    *string   `json:"error"`
			Go       *struct{} `json:"go"`
		} `json:"request_bodies"`
	}
	vector(t, "worker_api.json", &v)
	r := startService(t)
	refused := 0
	for _, c := range v.RequestBodies {
		want := ""
		switch {
		case c.Go != nil:
			// Go's reader refuses it before anything of it is read.
			want = "malformed"
		case c.Error != nil:
			want = *c.Error
		default:
			continue
		}
		refused++
		if status, answer := askOver(t, r.stream, "kill", []byte(c.Body)); status != 400 || answer != `{"v":4,"error":"`+want+`"}` {
			t.Errorf("%s: answered %d %s; want %s", c.Why, status, answer, want)
		}
	}
	if refused < 15 {
		t.Fatalf("%d bodies are refused", refused)
	}
	status := []byte(`{"v":4,"op":"status","args":{}}`)
	for why, c := range map[string]struct {
		op     string
		body   []byte
		status int
		answer string
	}{
		"asked as another callback": {"kill", status, 400, malformedAnswer},
		"a status with an argument": {"status", []byte(`{"v":4,"op":"status","args":{"home":"another"}}`), 400, malformedAnswer},
		"a kill of nothing":         {"kill", []byte(`{"v":4,"op":"kill","args":{}}`), 400, malformedAnswer},
		"past the bound":            {"start", make([]byte, workerwire.MaxBodyBytes+1), 413, malformedAnswer},
		"a callback of the home's":  {"attach", status, 404, notFoundAnswer},
		"nothing there is":          {strings.Repeat("x", 100), nil, 404, notFoundAnswer},
	} {
		if status, answer := askOver(t, r.stream, c.op, c.body); status != c.status || answer != c.answer {
			t.Errorf("%s: answered %d %s; want %d %s", why, status, answer, c.status, c.answer)
		}
	}
	if st := r.status(); st["service"] != testService {
		t.Fatalf("the status after them is %v", st)
	}
	for _, line := range r.log.all() {
		if len(line) > 200 {
			t.Errorf("a refusal is logged by what it said: %s", line)
		}
	}
}

// reportingKeeper answers the keeper's report as answer says, and any other
// ask as the rig's keeper does.
type reportingKeeper struct {
	Keeper
	answer func(protocol.Request) (any, error)
}

func (k *reportingKeeper) Ask(ctx context.Context, req protocol.Request) (any, error) {
	if req.Type == protocol.TypeReport {
		return k.answer(req)
	}
	return k.Keeper.Ask(ctx, req)
}

// A home asks what its runs used of the machine after the rev it names, and
// hears of its own athanors and of the fresh runners, which are nobody's:
// nothing of another home's. It goes on from the rev the keeper says, though
// all of a page was another's.
func TestAHomeHearsWhatItsOwnRunsUsedAlone(t *testing.T) {
	var asked []uint64
	report := protocol.Report{Boot: strings.Repeat("a", 32), Budget: 5, Work: 4, Floor: 3, Used: 2, Wall: "given", Next: 9}
	var refuse error
	r := startService(t, func(o *ServiceOptions) {
		o.Keeper = &reportingKeeper{Keeper: o.Keeper, answer: func(req protocol.Request) (any, error) {
			after, _ := req.After.Rev()
			asked = append(asked, after)
			return protocol.NewReported("r", report), refuse
		}}
	})
	other := runtimetest.Start(t)
	counter := func(rev uint64, athanor string) protocol.Counter {
		return protocol.Counter{Rev: rev, Day: "2026-12-29", Kind: "run", Athanor: athanor, Bytes: rev}
	}
	warm := counter(3, "")
	warm.Kind = "warm"
	report.Counters = []protocol.Counter{counter(1, r.host.ID("ath_a")), counter(2, other.ID("ath_a")), warm, counter(4, r.host.ID("ath_b"))}
	read := func() locuspool.Report {
		t.Helper()
		status, answer := askOver(t, r.stream, "pool", []byte(`{"v":2,"after":7}`))
		o, err := wirejson.Object([]byte(answer))
		if status != 200 || err != nil {
			t.Fatalf("answered %d %s", status, answer)
		}
		read, err := locuspool.ReadReport(o["report"])
		if err != nil {
			t.Fatalf("the answer %s: %v", answer, err)
		}
		return read
	}
	got := read()
	var athanors []string
	for _, c := range got.Counters {
		athanors = append(athanors, c.Athanor)
	}
	equal(t, "whose the counters are", athanors, []string{r.host.ID("ath_a"), "", r.host.ID("ath_b")})
	equal(t, "the rest of the report", []any{got.Budget, got.Work, got.Floor, got.Used, got.Wall, got.Next}, []any{uint64(5), uint64(4), uint64(3), uint64(2), "given", uint64(9)})
	report.Counters = report.Counters[1:2]
	if got := read(); len(got.Counters) != 0 || got.Next != 9 {
		t.Fatalf("a page of another home's reads %+v", got)
	}
	equal(t, "what the keeper was asked after", asked, []uint64{7, 7})
	refuse = &keeperclient.Refusal{Code: protocol.CodeInternal}
	for body, want := range map[string]string{
		`{"v":2,"after":7}`: "503 " + unavailableAnswer, `{"v":1,"after":7}`: `400 {"v":4,"error":"unknown_version"}`,
		`{"v":2}`: "400 " + malformedAnswer, strings.Repeat(" ", locuspool.MaxRequestBytes+1): "413 " + malformedAnswer,
	} {
		if status, answer := askOver(t, r.stream, "pool", []byte(body)); itoa(status)+" "+answer != want {
			t.Errorf("%.40q was answered %d %s; want %s", body, status, answer, want)
		}
	}
}
