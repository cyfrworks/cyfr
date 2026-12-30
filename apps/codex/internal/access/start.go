// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"slices"
	"strings"
	"time"
)

// started is the outcome of a start: ok; or why it failed; or, with
// cyfr running and healthy and Serve closed, the refusal of a tailnet
// machine that cannot serve the head: local.
type started struct {
	ok      bool
	why     string
	local   *Refusal
	content []byte
	// refused is the stack check's refusal, made before anything was
	// written or started.
	refused *Refusal
	// unwaited is a start whose wait for CYFR's health was stopped, with
	// everything started.
	unwaited bool
}

// identityMismatch reports whether a local start found another machine
// than the head's, rather than one that has not joined or has HTTPS off.
func (s started) identityMismatch() bool {
	return s.local != nil && s.local.Code == "tailnet_node_mismatch"
}

// startHead is the start path, every start's: h materialized afresh and
// its stack checked; Serve closed; cyfr started (with every
// other service of h's selection when full, alone otherwise), then h's
// access services; CYFR's health awaited within health and for as long as
// wait goes on; then, in tailnet, the running machine validated against h
// before Serve opens.
func (e *Engine) startHead(ctx, wait context.Context, h Head, j *journal, full bool, health time.Duration) started {
	e.reached("start:" + h.Browser)
	content, err := e.materialize(ctx, h, j)
	if err != nil {
		if r, ok := err.(*Refusal); ok {
			return started{why: r.Message(), refused: r}
		}
		return started{why: err.Error()}
	}
	c, err := parseConfig(content)
	if err != nil {
		return started{why: err.Error(), content: content}
	}
	if held, err := e.heldBy(ctx, e.dir, c.Networks, false); err != nil {
		return started{why: err.Error(), content: content}
	} else if held != "" {
		return started{why: held, content: content}
	}
	if err := e.closeServe(); err != nil {
		return started{why: err.Error(), content: content}
	}
	if why := e.removeUnselected(ctx, c, h); why != "" {
		return started{why: why, content: content}
	}
	if why := e.placeHome(ctx, h, c); why != "" {
		return started{why: why, content: content}
	}
	first := []string{"up", "-d", "--no-deps", CyfrService}
	if full {
		first = append([]string{"up", "-d"}, otherServices(c, h)...)
	}
	if why := e.compose(ctx, h, StartDeadline, first...); why != "" {
		// The start's own failure is said already: a Docker that cannot be
		// asked adds nothing to it.
		if held, _ := e.heldBy(ctx, e.dir, c.Networks, false); held != "" {
			why = held
		}
		return started{why: why, content: content}
	}
	if services := accessServices(c, h); len(services) > 0 {
		if why := e.compose(ctx, h, StartDeadline, append([]string{"up", "-d", "--no-deps"}, services...)...); why != "" {
			return started{why: why, content: content}
		}
	}
	if why := e.waitHealthy(wait, health); why != "" {
		return started{why: why, content: content, unwaited: wait.Err() != nil}
	}
	if h.Browser == BrowserTailnet {
		ref, err := e.validateNode(ctx, h)
		if err != nil {
			return started{why: err.Error(), content: content}
		}
		if ref != nil {
			if rec, _ := e.readJoin(); ref.Code == "tailnet_not_joined" && rec != nil && (rec.State == "joined" || rec.State == "https_off") {
				// The state holds no machine: the join record names
				// one that is gone, and must not be offered again. An
				// attempt in progress is never this record.
				e.removeDurable(e.path(joinFile))
			}
			return started{local: ref, content: content}
		}
		if err := e.openServe(c); err != nil {
			return started{why: err.Error(), content: content}
		}
	}
	return started{ok: true, content: content}
}

// removeUnselected stops and removes, verified, every access service h does
// not select, a proxy another head left: h's home is reached only as h says,
// and compose is given no container of a service that h's configuration does
// not have, which it would name an orphan.
func (e *Engine) removeUnselected(ctx context.Context, c config, h Head) string {
	every, err := e.everyAccessService(ctx)
	if err != nil {
		return err.Error()
	}
	selected := accessServices(c, h)
	unselected := slices.DeleteFunc(every, func(s string) bool { return slices.Contains(selected, s) })
	cs, err := e.observe(ctx)
	if err != nil {
		return err.Error()
	}
	if !slices.ContainsFunc(cs, func(c Container) bool { return slices.Contains(unselected, c.Service) }) {
		return ""
	}
	if s := e.stopAndVerify(ctx, unselected); !s.ok {
		return "an access service the browser address does not select is still running (" + observedText(s.observed) + "): " + s.why
	}
	return ""
}

// compose runs a compose command of h on its materialized file,
// answering why it failed, or "".
func (e *Engine) compose(ctx context.Context, h Head, deadline time.Duration, args ...string) string {
	res, err := e.docker.Run(ctx, Call{Args: e.composeArgs(h, args...), Deadline: deadline})
	if err != nil {
		return e.callFailed("docker compose "+strings.Join(args[:min(len(args), 2)], " "), err, res.Stderr)
	}
	return ""
}
