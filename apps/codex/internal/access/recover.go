// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"errors"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
)

// resume is Resume, and with owing ResumeOwing.
func (e *Engine) resume(ctx context.Context, owing bool) ([]Receipt, error) {
	if err := e.requireLock(); err != nil {
		return nil, err
	}
	ctx = context.WithoutCancel(ctx)
	j, err := e.readJournal()
	if err != nil {
		return nil, err
	}
	e.sweepStrays(j)
	if _, err := e.readEnv(); err != nil && j == nil {
		// Nothing to stop: a .env compose would misread is refused
		// before any docker call.
		return nil, err
	}
	var out []Receipt
	if j != nil && !(owing && j.Op == holdOp) {
		if err := e.take(ctx, true); err != nil {
			return nil, err
		}
		rc, done, err := e.recoverOp(ctx, j)
		if done || rc.Code != "" {
			out = append(out, rc)
		}
		if err != nil && rc.Code == "" {
			return out, err
		}
	}
	j, _ = e.readJournal()
	if err := e.reapJoins(ctx, j); err != nil {
		return out, err
	}
	e.prune()
	return out, nil
}

// recoverOp finishes the journal's operation. done is false while it is
// still unfinished: uncertain, or a join still waiting.
func (e *Engine) recoverOp(ctx context.Context, j *journal) (Receipt, bool, error) {
	// A receipt already durable means the operation completed: only its
	// journal and files remain to remove, and no effect is replayed.
	if r, ok, err := e.readReceipt(j.RequestID); err == nil && ok && r.RequestDigest == j.RequestDigest {
		if err := e.dropFiles(j.Files, true); err != nil {
			return r, true, err
		}
		return r, true, e.removeDurable(e.path(journalFile))
	}
	switch j.Op {
	case "switch":
		rc, err := e.recoverSwitch(ctx, j)
		return rc, rc.State == "completed", err
	case "join", "cancel":
		return e.recoverJoin(ctx, j)
	case holdOp:
		rc, err := e.recoverHold(ctx, j)
		return rc, rc.State == "completed", err
	}
	return Receipt{}, false, nil
}

// recoverHold pays the start a command that died holding the stack owed:
// .env's head starts as Start starts it, and the hold's receipt says how
// that went, a failed start's reason redacted in its payload.
func (e *Engine) recoverHold(ctx context.Context, j *journal) (Receipt, error) {
	r := Receipt{RequestID: j.RequestID, RequestDigest: j.RequestDigest, Op: j.Op, Cause: j.Cause, State: "completed", Outcome: "failed"}
	h, err := e.envHead()
	var ref *Refusal
	switch {
	case errors.As(err, &ref):
		r.Code, r.Payload = ref.Code, ref.Payload
		return e.finishAnswer(j, r)
	case err != nil:
		return Receipt{}, err
	}
	defer e.dropFiles(nil, false)
	switch s := e.startHead(ctx, ctx, h, nil, true, HealthDeadline); {
	case s.ok:
		r.Outcome, r.FinalHead = "ok", &h
	case s.local != nil:
		r.Outcome, r.FinalHead, r.Code, r.Payload = "started_local", &h, s.local.Code, s.local.Payload
	case s.refused != nil:
		r.Code, r.Payload = s.refused.Code, s.refused.Payload
	default:
		r.Payload = map[string]string{"reason": e.redactor().text(s.why)}
	}
	return e.finishAnswer(j, r)
}

// recoverSwitch converges an unfinished switch through stopped: every
// branch first stops and verifies cyfr and both heads' access services,
// then compares .env with the journal's two heads. The old head: the
// commit did not happen, so the old head starts again if it was running
// (not_applied). The new head: the switch rolls forward from its start.
// Neither, .env having been edited meanwhile: what .env holds starts if
// it validates and the stack was running, and the switch failed
// (access_env_edited, saying which).
func (e *Engine) recoverSwitch(ctx context.Context, j *journal) (Receipt, error) {
	services := slices.Clone(j.Services)
	for _, name := range j.Files {
		content, err := os.ReadFile(filepath.Join(e.dir, filepath.FromSlash(name)))
		if err != nil {
			continue
		}
		c, err := parseConfig(content)
		if err != nil {
			continue
		}
		for _, h := range []*Head{j.OldHead, j.NewHead} {
			if h != nil && strings.Contains(name, strings.TrimPrefix(h.Digest(), "sha256:")) {
				services = union(services, accessServices(c, *h))
			}
		}
	}
	// With a COMPOSE_* setting in .env no compose call is made: the
	// journal's services and its kept files name what to stop.
	if names, err := e.everyAccessService(ctx); err == nil {
		services = union(services, names)
	}
	j.Services = union(services, []string{CyfrService})
	if s := e.stopAndVerify(ctx, j.Services); !s.ok {
		return e.uncertain(j, s)
	}
	st, err := e.readState()
	var ref *Refusal
	if errors.As(err, &ref) && ref.Code == "compose_env_refused" {
		// Stopped and verified without compose, which would read the
		// setting; the switch stays unfinished until .env reads.
		return Receipt{}, ref
	}
	// The keys the switch writes, as .env holds them now.
	keys := slices.Sorted(maps.Keys(j.NewKeys))
	held := (&dotenv{}).heldKeys(keys)
	if err == nil {
		held = st.heldKeys(keys)
	}
	// A .env that holds no coherent head is the person's edit, kept as
	// it is: only one still incoherent with the head keys it held when
	// the switch began, incoherent then too, is .env unchanged. One that
	// was incoherent then and holds a head now was corrected meanwhile,
	// whatever its head keys, and is resolved afresh as an edit.
	switch {
	case err == nil && j.OldHead == nil && st.headErr != nil && maps.Equal(held, j.OldKeys):
		return e.recoverOld(ctx, j)
	case err != nil || st.headErr != nil:
	case maps.Equal(held, j.NewKeys) && (j.Reopen || !maps.Equal(held, j.OldKeys)):
		if err := e.setPhase(j, "committed"); err != nil {
			return e.outcomeUnknown(j, err)
		}
		return e.startTarget(ctx, j)
	case j.OldHead != nil && maps.Equal(held, j.OldKeys):
		return e.recoverOld(ctx, j)
	}
	// .env was edited meanwhile: the switch failed, and the home is
	// started as .env now says, when it can be.
	edited := func(then string, final *Head) Receipt {
		payload := map[string]string{"then": then}
		if then != "incoherent" {
			payload["env"] = st.words()
		}
		return e.completed(j, "failed", Refuse("access_env_edited", payload), final)
	}
	switch {
	case err != nil || st.headErr != nil:
		return e.finishAnswer(j, edited("incoherent", nil))
	case !j.Running:
		return e.finishAnswer(j, edited("not_running", &st.head))
	}
	s := e.startHead(ctx, ctx, st.head, j, false, HealthDeadline)
	switch {
	case s.ok:
		return e.finishAnswer(j, edited("started", &st.head))
	case s.local != nil:
		return e.finishAnswer(j, e.completed(j, "started_local", s.local, &st.head))
	}
	if s := e.stopAndVerify(ctx, j.Services); !s.ok {
		return e.uncertain(j, s)
	}
	return e.finishAnswer(j, edited("failed", nil))
}

// recoverOld finishes a switch whose commit did not happen, or whose
// rollback had put .env back: the old head starts again if the stack was
// running. A rollback's receipt says why the new head did not start.
func (e *Engine) recoverOld(ctx context.Context, j *journal) (Receipt, error) {
	notApplied := e.completed(j, "not_applied", nil, j.OldHead)
	if j.Reason != "" && j.OldHead != nil {
		notApplied = e.completed(j, "rolled_back", Refuse("access_rolled_back", map[string]string{
			"new": wordsText(e.describe(*j.NewHead)), "old": wordsText(e.describe(*j.OldHead)), "reason": j.Reason,
		}), j.OldHead)
	}
	if !j.Running || j.OldHead == nil {
		return e.finishAnswer(j, notApplied)
	}
	s := e.startHead(ctx, ctx, *j.OldHead, j, false, HealthDeadline)
	switch {
	case s.ok:
		return e.finishAnswer(j, notApplied)
	case s.local != nil && j.Reason != "":
		return e.finishAnswer(j, e.completed(j, "rolled_back", e.rolledBackLocal(j, j.Reason, s.local), j.OldHead))
	case s.local != nil:
		return e.finishAnswer(j, e.completed(j, "started_local", s.local, j.OldHead))
	}
	if s := e.stopAndVerify(ctx, j.Services); !s.ok {
		return e.uncertain(j, s)
	}
	return e.finishAnswer(j, e.failed(j, map[string]string{"new": wordsText(e.describe(*j.NewHead)), "env": wordsText(e.describe(*j.OldHead))}))
}
