// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"encoding/json"
	"testing"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
)

// The service's own reports: their bytes as host_api.json's report vectors
// have them, and how each crosses to a home.

// Each report of the vectors is the bytes the service writes of its members.
func TestEveryReportOfTheVectorsIsTheBytesTheServiceWrites(t *testing.T) {
	type report struct {
		Body string `json:"body"`
	}
	var v struct {
		Report struct {
			report
			Memory   report   `json:"memory"`
			Refusals []report `json:"refusals"`
		} `json:"report"`
		Events report `json:"events_report"`
	}
	vector(t, "host_api.json", &v)
	for _, c := range append(v.Report.Refusals, v.Report.report, v.Report.Memory) {
		var body struct {
			Args struct {
				Attempts []string `json:"attempts"`
				Member   string   `json:"member"`
				Runner   string   `json:"runner"`
				Memory   *string  `json:"memory"`
				Refusal  string   `json:"refusal"`
			} `json:"args"`
		}
		if err := json.Unmarshal([]byte(c.Body), &body); err != nil {
			t.Fatal(err)
		}
		got, err := exitBody(body.Args.Member, body.Args.Runner, body.Args.Attempts, body.Args.Refusal, body.Args.Memory)
		if err != nil || string(got) != c.Body {
			t.Fatalf("the exit report's body is %s, %v; want %s", got, err, c.Body)
		}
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
	// The batch carries one event of each the roster names.
	if len(events) != len(runnerwire.Roster()) {
		t.Fatalf("the batch carries %d events", len(events))
	}
	got, err := eventsBody(events)
	if err != nil || string(got) != v.Events.Body {
		t.Fatalf("the batch's body is %s, %v; want %s", got, err, v.Events.Body)
	}
}

func exited(o *Opening, refusal string, memory *string) (reported, string) {
	return o.runnerExited(context.Background(), "runner_1", []string{o.Home + "/att_1"}, refusal, memory,
		count.New(int64(locusroles.Runtime.Memory.Answering)), &testLog{})
}

// A runner's exit is reported to the opening that started it, naming it; one
// the home refuses is lost, asked once more as its class allows.
func TestAnExitReportGoesToTheOpeningThatStartedTheRunner(t *testing.T) {
	host := runtimetest.Start(t)
	o := openingOf(t, host)
	if outcome, why := exited(o, "", nil); outcome != reportedOK {
		t.Fatalf("the report came to %d (%s)", outcome, why)
	}
	seen := host.Requests("runner_exited")
	if len(seen) != 1 {
		t.Fatalf("the home saw %v", seen)
	}
	equal(t, "the report's args", seen[0].Args, map[string]any{"member": host.Member, "runner": "runner_1", "attempts": []any{host.ID("att_1")}})
	host.Answer("runner_exited", runtimetest.Status(503, nil))
	if outcome, _ := exited(o, "", nil); outcome != reportedNot {
		t.Fatalf("a report that was refused came to %d", outcome)
	}
	if n := len(host.Requests("runner_exited")); n != 3 {
		t.Fatalf("a refused report was made %d times", n-1)
	}
}

// A report of a runner the keeper refused carries its refusal's code where
// CYFR has words for it; one ended for memory carries the limit.
func TestAnExitReportCarriesTheRefusalsCodeAndTheMemoryLimit(t *testing.T) {
	host := runtimetest.Start(t)
	o := openingOf(t, host)
	exited(o, "capacity", nil)
	exited(o, "uid_busy", nil)
	for _, m := range []string{"cap", "machine", "either"} {
		exited(o, "", &m)
	}
	seen := host.Requests("runner_exited")
	if len(seen) != 5 {
		t.Fatalf("the home saw %d", len(seen))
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

// A report of an opening that is over is sent to nobody: kept, never
// answered lost.
func TestAReportNobodyIsThereForIsUnsent(t *testing.T) {
	o := unreached(t, runtimetest.Start(t))
	o.close()
	if outcome, why := exited(o, "", nil); outcome != reportedKept || why != "the home had no stream" {
		t.Fatalf("the report came to %d (%s)", outcome, why)
	}
}
