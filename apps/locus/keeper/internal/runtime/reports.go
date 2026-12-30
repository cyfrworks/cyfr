// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerapi"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// reported is what one of the service's reports came to.
type reported int

const (
	// reportedOK: CYFR answered true.
	reportedOK reported = iota + 1
	// reportedKept: nothing of it was emitted, so it may go again: the home
	// had no stream, or it answered a batch that it takes none now
	// (unavailable).
	reportedKept
	// reportedNot: anything else; never sent again.
	reportedNot
)

// report makes one of the service's own reports to o's home, callback's body,
// as hostapi.Report says: each try within its window and ctx, its answer
// asked of the answering count as its reading begins, twice what it
// declares, and held until it is read. It carries no header: the stream is
// the home's, and what it reports is of the opening the stream is of. It
// answers what it came to, and why not where it did not come to true: no
// answer carries a key or a body.
func (o *Opening) report(ctx context.Context, callback string, body []byte, answering *count.Count, log Logger) (reported, string) {
	unsent := true
	var grants []*count.Grant
	defer func() {
		for _, g := range grants {
			g.Return()
		}
	}()
	try := func() (macenvelope.Message, hostapi.Sent) {
		if len(body) > hostapi.MaxBodyBytes {
			// Refused before the home reads it: too large, never sent.
			return nil, hostapi.Sent{Arrived: true, Status: 413}
		}
		cctx, cancel := context.WithTimeout(ctx, callWindow)
		defer cancel()
		posted := o.Post(cctx, callback, "", body, func(n int64) bool {
			g, ok := answering.AskOf(cctx, o.Home, 2*n)
			grants = append(grants, g)
			return ok
		})
		unsent = unsent && posted.Unsent
		if posted.Status == 0 {
			return nil, hostapi.Sent{}
		}
		return nil, hostapi.Sent{Arrived: true, Status: posted.Status, Body: posted.Body}
	}
	r, err := hostapi.Report(callback, try)
	switch {
	case err != nil:
		return reportedNot, err.Error()
	case r.OtherVersion:
		log.Warn("%s was refused: the home speaks another version of the wire", callback)
		return reportedNot, "lost"
	case r.Outcome == hostapi.TooLarge:
		log.Warn("%s was refused: its body is past the home's bound", callback)
		return reportedNot, "too_large"
	case r.Outcome == hostapi.Answered && r.Reading.Kind == "ok" && r.Reading.Value == true:
		return reportedOK, ""
	case r.Outcome == hostapi.Answered && r.Reading.Kind == "refused" && r.Reading.Name == "unavailable" && callback == "report_events":
		return reportedKept, "the home takes none now"
	case r.Outcome == hostapi.Answered && r.Reading.Kind == "refused":
		return reportedNot, r.Reading.Name
	case r.Outcome == hostapi.Answered:
		return reportedNot, "lost"
	case unsent:
		return reportedKept, "the home had no stream"
	case r.Outcome == hostapi.Uncertain:
		return reportedNot, "uncertain: its answer was lost, and it may have arrived"
	}
	return reportedNot, "lost"
}

// runnerExited reports that runner ended holding attempts
// (Prima.HostAPI.runner_exited/2), each of o's: with the code of the
// keeper's refusal of it where CYFR has words for one (workerapi.Reported),
// and the memory limit that ended it, if one did.
func (o *Opening) runnerExited(ctx context.Context, runner string, attempts []string, refusal string, memory *string, answering *count.Count, log Logger) (reported, string) {
	body, err := exitBody(o.Of.Activation, runner, attempts, refusal, memory)
	if err != nil {
		return reportedNot, "malformed"
	}
	return o.report(ctx, "runner_exited", body, answering, log)
}

// exitBody is a runner_exited report's body.
func exitBody(member, runner string, attempts []string, refusal string, memory *string) ([]byte, error) {
	named := make([]any, len(attempts))
	for i, a := range attempts {
		named[i] = a
	}
	args := map[string]any{"member": member, "runner": runner, "attempts": named}
	if workerapi.Reported(refusal) {
		args["refusal"] = refusal
	}
	if memory != nil {
		args["memory"] = *memory
	}
	return wirejson.Write(workerwire.RequestBody("runner_exited", args))
}

// reportEvents reports one batch of the operator events of o's runners, at
// most hostapi.MaxReportEvents (Prima.HostAPI.report_events_args/1): each
// record an event's name, measurements and metadata.
func (o *Opening) reportEvents(ctx context.Context, events []runnerwire.Event, answering *count.Count, log Logger) (reported, string) {
	body, err := eventsBody(events)
	if err != nil {
		return reportedNot, "malformed"
	}
	return o.report(ctx, "report_events", body, answering, log)
}

// eventsBody is a report_events batch's body.
func eventsBody(events []runnerwire.Event) ([]byte, error) {
	records := make([]any, len(events))
	for i, e := range events {
		measurements := map[string]any{}
		for k, v := range e.Measurements {
			measurements[k] = v
		}
		metadata := map[string]any{}
		for k, v := range e.Metadata {
			metadata[k] = v
		}
		records[i] = map[string]any{"name": e.Name, "measurements": measurements, "metadata": metadata}
	}
	return wirejson.Write(workerwire.RequestBody("report_events", map[string]any{"events": records}))
}
