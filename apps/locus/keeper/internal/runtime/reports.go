// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"errors"
	"fmt"
	"io"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerapi"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// Credentials are the worker service's own: its id; the keys derived from
// its worker key, the dispatch key its reports are signed and CYFR's
// requests verified with, the dispatch seal key the attempts' keys are
// sealed to, and the pool key the pool route is signed with; and where CYFR
// is, the configured address as workerwire.BaseURL gives it, which a report
// naming no member's address and the event batches are posted to. No format
// shows a key.
type Credentials struct {
	ServiceID    string
	Dispatch     macenvelope.Key
	DispatchSeal macenvelope.Key
	Pool         macenvelope.Key
	HostURL      string
}

// ErrCredentials is a service id, a worker key or a host address the
// service cannot be given.
var ErrCredentials = errors.New("runtime: the service's credentials do not read")

// NewCredentials are the credentials of serviceID holding the worker key
// written as keyHex (64 hexadecimal digits) and reaching CYFR at hostURL,
// which is kept as workerwire.HostURL gives it, without a trailing slash.
func NewCredentials(serviceID, keyHex, hostURL string) (Credentials, error) {
	worker, ok := macenvelope.DecodeRoot(keyHex)
	base, isBase := workerwire.HostURL(hostURL)
	if !ok || !isBase || !macenvelope.Text(serviceID) {
		return Credentials{}, ErrCredentials
	}
	return Credentials{
		ServiceID: serviceID, HostURL: base,
		Dispatch: workerauth.DispatchKey(worker), DispatchSeal: workerauth.DispatchSealKey(worker),
		Pool: locuspool.HeldPoolKey("runtime", worker),
	}, nil
}

// String is the service id and the address: no key.
func (c Credentials) String() string {
	return "credentials of " + c.ServiceID + " for " + c.HostURL
}

// Format is String under every verb.
func (c Credentials) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, c.String()) }

// reported is what one of the service's reports came to.
type reported int

const (
	// reportedOK: CYFR answered true.
	reportedOK reported = iota + 1
	// reportedKept: nothing of it was emitted, so it may go again: no
	// connection to CYFR was made, or the member that answered a batch
	// does not hold the control plane (unavailable).
	reportedKept
	// reportedNot: anything else; never sent again.
	reportedNot
)

// report posts one of the service's own reports, callback's body, signed
// with its dispatch key under its service and boot and posted to hostURL,
// as hostapi.Report says: each try signed afresh, each within its window
// and ctx, its answer asked of the answering count as its reading begins,
// twice what it declares, and held until it is read. It answers what it came to, and why
// not where it did not come to true: no answer carries a key or a body.
func (h *HostClient) report(ctx context.Context, c Credentials, boot, hostURL, callback string, body []byte, answering *count.Count, log Logger) (reported, string) {
	unsent := true
	var grants []*count.Grant
	defer func() {
		for _, g := range grants {
			g.Return()
		}
	}()
	try := func() (macenvelope.Message, hostapi.Sent) {
		fields := macenvelope.Message{"service": c.ServiceID, "boot": boot, "ts": uint64(time.Now().UnixMilli()), "nonce": nonce()}
		if len(body) > hostapi.MaxBodyBytes {
			// Refused before the host reads it: too large, never sent.
			return fields, hostapi.Sent{Arrived: true, Status: 413}
		}
		header, err := workerauth.ReportHeader(c.Dispatch, fields, body)
		if err != nil {
			return fields, hostapi.Sent{}
		}
		cctx, cancel := context.WithTimeout(ctx, callWindow)
		defer cancel()
		posted := h.Post(cctx, hostURL, callback, header, body, func(n int64) bool {
			g, ok := answering.Ask(cctx, 2*n)
			grants = append(grants, g)
			return ok
		})
		unsent = unsent && posted.Unsent
		if posted.Status == 0 {
			return fields, hostapi.Sent{}
		}
		return fields, hostapi.Sent{Arrived: true, Status: posted.Status, Body: posted.Body}
	}
	r, err := hostapi.Report(callback, try)
	switch {
	case err != nil:
		return reportedNot, err.Error()
	case r.OtherVersion:
		log.Warn("%s was refused: the host speaks another version of the wire", callback)
		return reportedNot, "lost"
	case r.Outcome == hostapi.TooLarge:
		log.Warn("%s was refused: its body is past the host's bound", callback)
		return reportedNot, "too_large"
	case r.Outcome == hostapi.Answered && r.Reading.Kind == "ok" && r.Reading.Value == true:
		return reportedOK, ""
	case r.Outcome == hostapi.Answered && r.Reading.Kind == "refused" && r.Reading.Name == "unavailable" && callback == "report_events":
		return reportedKept, "the member that answered does not hold the control plane"
	case r.Outcome == hostapi.Answered && r.Reading.Kind == "refused":
		return reportedNot, r.Reading.Name
	case r.Outcome == hostapi.Answered:
		return reportedNot, "lost"
	case unsent:
		return reportedKept, "no connection to CYFR was made"
	case r.Outcome == hostapi.Uncertain:
		return reportedNot, "uncertain: its answer was lost, and it may have arrived"
	}
	return reportedNot, "lost"
}

// runnerExited reports that runner ended holding attempts, to the member
// at names, at its address (Prima.HostAPI.runner_exited/2): with the
// code of the keeper's refusal of it where CYFR has words for one
// (workerapi.Reported), and the memory limit that ended it, if one did.
func (h *HostClient) runnerExited(ctx context.Context, c Credentials, boot string, at at, runner string, attempts []string, refusal string, memory *string, answering *count.Count, log Logger) (reported, string) {
	body, err := exitBody(at.member, runner, attempts, refusal, memory)
	if err != nil {
		return reportedNot, "malformed"
	}
	return h.report(ctx, c, boot, at.hostURL, "runner_exited", body, answering, log)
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

// reportEvents posts one batch of the runners' operator events, at most
// hostapi.MaxReportEvents, to the configured address, naming no member
// (Prima.HostAPI.report_events_args/1): each record an event's name,
// measurements and metadata.
func (h *HostClient) reportEvents(ctx context.Context, c Credentials, boot string, events []runnerwire.Event, answering *count.Count, log Logger) (reported, string) {
	body, err := eventsBody(events)
	if err != nil {
		return reportedNot, "malformed"
	}
	return h.report(ctx, c, boot, c.HostURL, "report_events", body, answering, log)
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

// at is the member an assignment was issued by and the address its host
// calls and its runner's report go to: the assignment's own, or the
// configured address where it names none.
type at struct{ member, hostURL string }
