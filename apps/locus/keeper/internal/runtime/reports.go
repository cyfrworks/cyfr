// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"errors"

	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerapi"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

const exitReport = "runner_exited"

// runnerExited reports to o's home that runner ended holding attempts, each
// of o's: with the code of the keeper's refusal of it where CYFR has words for
// one (workerapi.Reported), and the memory limit that ended it, if one did. It
// is asked as hostapi.Report says, each try within its window and ctx, and
// carries no header: the stream is the home's, and what it reports is of the
// opening the stream is of. It answers nil once the home took it, and else why
// not: no answer carries a key or a body.
func (o *Opening) runnerExited(ctx context.Context, runner string, attempts []string, refusal string, memory *string, log Logger) error {
	body, err := exitBody(o.Of.Activation, runner, attempts, refusal, memory)
	if err != nil {
		return errors.New("malformed")
	}
	unsent := true
	try := func() (macenvelope.Message, hostapi.Sent) {
		if len(body) > hostapi.MaxBodyBytes {
			// Refused before the home reads it: too large, never sent.
			return nil, hostapi.Sent{Arrived: true, Status: 413}
		}
		cctx, cancel := context.WithTimeout(ctx, callWindow)
		defer cancel()
		posted := o.Post(cctx, exitReport, "", body)
		unsent = unsent && posted.Unsent
		if posted.Status == 0 {
			return nil, hostapi.Sent{}
		}
		return nil, hostapi.Sent{Arrived: true, Status: posted.Status, Body: posted.Body}
	}
	r, err := hostapi.Report(exitReport, try)
	switch {
	case err != nil:
		return err
	case r.OtherVersion:
		log.Warn("%s was refused: the home speaks another version of the wire", exitReport)
		return errors.New("lost")
	case r.Outcome == hostapi.TooLarge:
		log.Warn("%s was refused: its body is past the home's bound", exitReport)
		return errors.New("too_large")
	case r.Outcome == hostapi.Answered && r.Reading.Kind == "ok" && r.Reading.Value == true:
		return nil
	case r.Outcome == hostapi.Answered && r.Reading.Kind == "refused":
		return errors.New(r.Reading.Name)
	case r.Outcome != hostapi.Answered && unsent:
		return errors.New("the home had no stream")
	}
	return errors.New("lost")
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
	return wirejson.Write(workerwire.RequestBody(exitReport, args))
}
