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
	"strconv"
	"strings"

	"github.com/cyfr/codex/internal/link"
)

// AccountsUnchanged closes the list of what changes with the address.
const AccountsUnchanged = "Accounts and their passkeys stay as they are."

// addressChanges is what changes as the browser address of old becomes that of
// next, as a preview lists it before the change is made: nothing where old had
// none, since CYFR keeps its address on this computer. Of an old that .env did not
// say it is what follows if its address changes.
func addressChanges(old, next Head) []string {
	switch {
	case old.Browser != "" && !old.dropsAddress(next):
		return nil
	case next.PublicURL != "":
		return slices.Clone(otherAddress)
	case next.Link():
		return append(slices.Clone(noAddress), "The CYFR app stays as it is: it uses the private link.")
	}
	return append(slices.Clone(noAddress), LinkStaysOff)
}

// LinkStaysOff is said where CYFR is left to the CYFR app alone while its private
// link is off.
const LinkStaysOff = "CYFR's private link is off, so the CYFR app reaches CYFR only on this computer. `cyfr access link on` turns it on."

// noAddress is what changes where CYFR no longer has an address for a browser on
// another device, and otherAddress where it has another.
var noAddress = []string{
	"Browsers on other devices will no longer reach CYFR. Every browser signed in at the old address (including on this computer) will be signed out permanently once CYFR starts without it. A browser on this computer stays signed in at `localhost`.",
	"Anything using the old address will no longer reach CYFR: OAuth apps you registered with it, your webhook senders, and MCP clients.",
}

var otherAddress = []string{
	"Browsers that signed in at the old address are signed out for good once CYFR starts without it. At the new one, people sign in with the same passkey.",
	"Wherever you gave out the old address, change it: the redirect address of OAuth apps you registered, the address your webhook senders call, and MCP clients.",
	"Every device that saved the old address needs the new one.",
}

// envState is .env as an operation reads it: the head it holds, or the
// boot refusal that says why it holds none, and what a new head keeps of it.
type envState struct {
	env     *dotenv
	head    Head
	headErr error
	cur     Current
	curErr  *Refusal
}

func (e *Engine) readState() (envState, error) {
	env, err := e.readEnv()
	if err != nil {
		return envState{}, err
	}
	st := envState{env: env}
	values := map[string]string{}
	if env != nil {
		values = env.values()
	}
	e.mu.Lock()
	retired := e.updateRetirements
	e.mu.Unlock()
	st.head, st.headErr = headOf(values, env.singleAssignments(retired)...)
	if st.headErr == nil {
		st.cur.Head = st.head
		if st.head.Browser == BrowserProxy {
			st.cur.Publish = st.head.Publish
		}
	}
	st.cur.Trusted, st.cur.TrustErr = proxyTrust(func(key string) string { return strings.TrimSpace(values[key]) })
	// A switch of the browser address keeps the link as .env holds it.
	st.cur.Link = strings.TrimSpace(values["CYFR_LINK"])
	switch port := strings.TrimSpace(values["CYFR_PORT"]); {
	case st.headErr == nil:
		st.cur.Port = st.head.Port
	case port == "":
		st.cur.Port = 4000
	default:
		if n, err := strconv.Atoi(port); err == nil && digits.MatchString(port) && n >= 1 && n <= 65535 {
			st.cur.Port = n
		} else {
			st.curErr = settingInvalid("CYFR_PORT", port)
		}
	}
	return st, nil
}

// readChangeState lets an access change repair an incoherent head while
// refusing unknown setting names.
func (e *Engine) readChangeState() (envState, error) {
	st, err := e.readState()
	if err == nil && st.env != nil {
		err = unknownSettings(st.env.values(), nil)
	}
	return st, err
}

// headOf is the head a .env's own read holds, as a start would take it: no
// setting that nothing reads (checkSettings), then its access settings.
func headOf(values map[string]string, retired ...string) (Head, error) {
	if err := checkSettings(values, retired); err != nil {
		return Head{}, err
	}
	return ReadHead(values)
}

func (e *Engine) envHead() (Head, error) {
	st, err := e.readState()
	if err != nil {
		return Head{}, err
	}
	return st.head, st.headErr
}

// digest is .env's head's digest, "" when it holds none.
func (st envState) digest() string {
	if st.headErr != nil {
		return ""
	}
	return st.head.Digest()
}

// words is how .env's head reads, or the refusal that says it holds
// none.
func (st envState) words() string {
	if st.headErr != nil {
		var r *Refusal
		if errors.As(st.headErr, &r) {
			return r.Message()
		}
		return st.headErr.Error()
	}
	return wordsText(st.describe(st.head))
}

// describe is head h's words on this server.
func (st envState) describe(h Head) Words {
	w := Describe(h, privateAddress(h.Port))
	if h.Browser == BrowserDomain && st.env != nil {
		w = w.on(st.env.values())
	}
	if h.Link() && st.env != nil {
		// What is no relay is not said: it may be a key on the wrong line.
		if relay, ok := link.ParseRelay(strings.TrimSpace(st.env.values()[link.RelayVar])); ok {
			w.Relay = relay.Name()
		}
	}
	return w
}

// describe is head h's words on this server, from the tunnel key .env
// holds now: no switch changes the key, so a journal's heads read on it
// too.
func (e *Engine) describe(h Head) Words {
	st, err := e.readState()
	if err != nil {
		return Describe(h, "")
	}
	return st.describe(h)
}

// heldKeys are .env's values now for each of keys, "" for each it does
// not assign.
func (st envState) heldKeys(keys []string) map[string]string {
	if st.env == nil {
		return (&dotenv{}).heldKeys(keys)
	}
	return st.env.heldKeys(keys)
}

// wordsText is a head's words in one line, as a refusal names it: who
// reaches CYFR, at the address it gives out, and a certificate email
// when one is given.
func wordsText(w Words) string {
	text := w.Who
	if address := w.Shared(); address != "" {
		text += ", at " + address
	}
	if w.CertificateEmail != "" {
		text += ", certificate email " + w.CertificateEmail
	}
	return text
}

// tailnetActive reports whether .env's head is tailnet and its machine is
// served: Serve open, which only a validated start writes, and the
// tailscale service running.
func (e *Engine) tailnetActive(ctx context.Context, st envState) bool {
	if st.headErr != nil || st.head.Browser != BrowserTailnet || !e.serveIsOpen() {
		return false
	}
	cs, err := e.observe(ctx)
	return err == nil && slices.ContainsFunc(cs, func(c Container) bool { return c.Service == serveService && running(c.State) })
}

func (e *Engine) preview(ctx context.Context, t Target, joinID string) (Preview, error) {
	st, err := e.readChangeState()
	if err != nil {
		return Preview{}, err
	}
	// A change of the link beside it keeps the machine that serves the head.
	if t.Browser == BrowserTailnet && joinID == "" && t.Link == "" && e.tailnetActive(ctx, st) {
		return Preview{}, Refuse("tailnet_active", map[string]string{"name": st.head.Host})
	}
	d, err := e.derive(ctx, st, t, joinID)
	if err != nil {
		return Preview{}, err
	}
	p := Preview{New: d.Head, NewDigest: d.Head.Digest(), NewWords: st.describe(d.Head), OldDigest: st.digest()}
	switch held := st.heldKeys(trustKeys); {
	case d.changesTrust(held):
		p.Trust = [2]string{trustWords(held), trustWords(d.Trust)}
	case d.Head.Browser == BrowserProxy:
		// Nothing kept from an earlier kind without being shown: a proxy
		// takes the trust .env states, whoever wrote it.
		p.TrustHeld = trustWords(held)
	}
	if st.headErr == nil {
		p.Old, p.OldWords = st.head, st.describe(st.head)
		if p.OldDigest == p.NewDigest && p.Trust == [2]string{} {
			if !e.reopens(ctx, st) {
				return Preview{}, Refuse("access_unchanged", map[string]string{"address": st.head.shared()})
			}
			p.Reopen = true
			return p, nil
		}
	}
	p.AddressChanges = addressChanges(st.head, d.Head)
	return p, nil
}

// trustWords is the trust in a proxy's forwarded headers keys state, as a
// preview shows it before → after.
func trustWords(keys map[string]string) string {
	switch hops := keys["CYFR_TRUSTED_PROXY_HOPS"]; {
	case keys["CYFR_TRUSTED_PROXY_CIDRS"] != "":
		return keys["CYFR_TRUSTED_PROXY_CIDRS"]
	case hops == "1":
		return "1 proxy"
	case hops != "":
		return hops + " proxies"
	}
	return "not set"
}

// closedTailnet reports whether .env's head is tailnet with Serve closed:
// a start found its machine not ready to serve, or the home is stopped.
func (e *Engine) closedTailnet(st envState) bool {
	return st.headErr == nil && st.head.Browser == BrowserTailnet && !e.serveIsOpen()
}

// reopens reports whether a switch to .env's own head is a reopen: a
// tailnet server whose Serve is closed while its cyfr runs. A stopped one
// is unchanged: its next start validates the machine and opens Serve.
func (e *Engine) reopens(ctx context.Context, st envState) bool {
	if !e.closedTailnet(st) {
		return false
	}
	cs, err := e.observe(ctx)
	return err == nil && cyfrRunning(cs)
}

// servesHead reports whether Serve's configuration is the one the
// flattened configuration content names, forwarding to its proxy port,
// and cyfr runs.
func (e *Engine) servesHead(ctx context.Context, content []byte) bool {
	c, err := parseConfig(content)
	if err != nil || !equalBytes(e.servePath(), []byte(servedBy(c))) {
		return false
	}
	cs, err := e.observe(ctx)
	return err == nil && cyfrRunning(cs)
}

// derive is the head t makes from .env's settings and, for tailnet, the
// machine: the one join joinID froze, or with no join id the machine
// this home has now (machine). A change of the link alone asks no machine, and
// needs the head that .env holds.
func (e *Engine) derive(ctx context.Context, st envState, t Target, joinID string) (Derivation, error) {
	if st.curErr != nil {
		return Derivation{}, st.curErr
	}
	if t.isLinkAlone() {
		if st.headErr != nil {
			return Derivation{}, st.headErr
		}
		return Derive(t, st.cur, nil)
	}
	var join *Join
	switch {
	case t.Browser != BrowserTailnet:
	case joinID != "":
		rec, err := e.readJoin()
		if err != nil {
			return Derivation{}, err
		}
		if rec != nil && rec.JoinID == joinID {
			if ref := rec.refusal(); ref != nil && rec.State != "https_off" {
				return Derivation{}, ref
			}
			join = &Join{Name: rec.Name, NodeID: rec.NodeID}
		} else if join = e.joinReceiptFor(joinID); join == nil {
			return Derivation{}, Refuse("tailnet_join_not_current", nil)
		}
	default:
		var err error
		if join, err = e.machine(ctx); err != nil {
			return Derivation{}, err
		}
	}
	d, err := Derive(t, st.cur, join)
	if err == nil && d.Head.Browser == BrowserNone {
		// With no proxy in front of CYFR there is none to trust, and the next
		// one is trusted as it is stated then.
		d.Trust = map[string]string{}
		for _, key := range trustKeys {
			d.Trust[key] = ""
		}
	}
	return d, err
}

// machine is this home's tailnet machine, nil when it has none: the one
// the running tailscale service reports, which is the state volume's
// own, else the machine the latest completed join froze (HTTPS off
// included: the start checks HTTPS before Serve opens). A running
// service whose state holds no login has none.
func (e *Engine) machine(ctx context.Context) (*Join, error) {
	cs, err := e.observe(ctx)
	if err != nil {
		return nil, err
	}
	for _, c := range cs {
		if c.Service != serveService || !running(c.State) {
			continue
		}
		if s, ok := e.statusOnce(ctx, []string{"exec", c.Name, "tailscale", "status", "--json"}); ok {
			if s.BackendState != "Running" {
				return nil, nil
			}
			return &Join{Name: s.name(), NodeID: s.id()}, nil
		}
	}
	rec, err := e.readJoin()
	if err != nil || rec == nil || rec.State != "joined" && rec.State != "https_off" {
		return nil, err
	}
	return &Join{Name: rec.Name, NodeID: rec.NodeID}, nil
}

// switchDigest is a switch's canonical request, which its journal and
// receipt carry, so recovery takes a receipt for the journal's request
// alone.
func switchDigest(r SwitchRequest) string {
	return requestDigest(map[string]any{
		"op": "switch", "browser": r.Target.Browser, "domain": r.Target.Domain, "acme_email": r.Target.ACMEEmail, "publish": r.Target.Publish,
		"proxy_hops": r.Target.Hops,
		"join_id":    r.JoinID, "old_digest": r.OldDigest, "new_digest": r.NewDigest,
	})
}

func (e *Engine) doSwitch(ctx context.Context, r SwitchRequest) (Receipt, error) {
	if err := e.take(ctx, true); err != nil {
		return Receipt{}, err
	}
	if _, err := e.readEnv(); err != nil {
		return Receipt{}, err
	}
	if err := checkRequestID(r.ID); err != nil {
		return Receipt{}, err
	}
	digest := switchDigest(r)
	if rc, blocked, err := e.blocked(r.ID, digest, "switch"); blocked || err != nil {
		return rc, err
	}
	refuse := func(err error) (Receipt, error) {
		var ref *Refusal
		if errors.As(err, &ref) {
			return e.reject(r.ID, digest, "switch", ref)
		}
		return Receipt{}, err
	}
	st, err := e.readChangeState()
	if err != nil {
		return refuse(err)
	}
	if r.Target.Browser == BrowserTailnet {
		if ref, err := e.nameChanged(ctx, r.JoinID); err != nil || ref != nil {
			if err != nil {
				return Receipt{}, err
			}
			return refuse(ref)
		}
	}
	d, err := e.derive(ctx, st, r.Target, r.JoinID)
	if err != nil {
		return refuse(err)
	}
	if st.digest() != r.OldDigest || d.Head.Digest() != r.NewDigest {
		return refuse(Refuse("access_stale", map[string]string{"words": st.words()}))
	}
	newKeys := d.keys()
	held := st.heldKeys(slices.Sorted(maps.Keys(newKeys)))
	reopen := st.headErr == nil && st.head.Digest() == d.Head.Digest() && !d.changesTrust(held)
	switch {
	case reopen && !e.closedTailnet(st):
		return refuse(Refuse("access_unchanged", map[string]string{"address": st.head.shared()}))
	case reopen && !e.reopens(ctx, st):
		// The preview was a reopen of a running home, which has stopped
		// since: nothing would open Serve.
		return refuse(Refuse("access_stale", map[string]string{"words": st.words()}))
	}
	cs, err := e.observe(ctx)
	var js []joinContainer
	if err == nil {
		js, err = e.observeJoins(ctx)
	}
	if err != nil {
		return refuse(Refuse("docker_unavailable", map[string]string{"reason": err.Error()}))
	}
	if reopen && !cyfrRunning(cs) {
		// The home stopped since the check above: a reopen it accepted
		// would record a stopped stack and open nothing.
		return refuse(Refuse("access_stale", map[string]string{"words": st.words()}))
	}

	j := &journal{
		Op: "switch", RequestID: r.ID, RequestDigest: digest,
		NewHead: &d.Head, OldKeys: held, NewKeys: newKeys,
		Running: cyfrRunning(cs), Services: []string{CyfrService}, Reopen: reopen,
	}
	if st.headErr == nil {
		j.OldHead = &st.head
	}
	if anyRunning(cs, js) {
		// The access services, named from the kinds' profiles: a
		// stopped stack needs none, and makes no compose call.
		if _, err := e.checkProvenance(); err != nil {
			return Receipt{}, err
		}
		// Every kind's services, so one an incoherent old head
		// cannot name, or a leftover no head selects, is stopped too.
		names, err := e.everyAccessService(ctx)
		if err != nil {
			return refuse(Refuse("docker_unavailable", map[string]string{"reason": err.Error()}))
		}
		j.Services = union(j.Services, names)
	}
	if err := e.setPhase(j, "accepted"); err != nil {
		return e.outcomeUnknown(j, err)
	}
	return e.runSwitch(context.WithoutCancel(ctx), j)
}

// runSwitch carries an accepted switch through: stop and verify, commit
// .env, start what was running.
func (e *Engine) runSwitch(ctx context.Context, j *journal) (Receipt, error) {
	if j.Reopen {
		// .env holds the head already: only the start path runs.
		if err := e.setPhase(j, "committed"); err != nil {
			return e.outcomeUnknown(j, err)
		}
		return e.startTarget(ctx, j)
	}
	if s := e.stopAndVerify(ctx, j.Services); !s.ok {
		return e.uncertain(j, s)
	}
	if err := e.setPhase(j, "stopped"); err != nil {
		return e.outcomeUnknown(j, err)
	}
	if err := e.writeEnvKeys(j.NewKeys); err != nil {
		return e.outcomeUnknown(j, err)
	}
	e.reached("env:commit")
	if err := e.setPhase(j, "committed"); err != nil {
		return e.outcomeUnknown(j, err)
	}
	return e.startTarget(ctx, j)
}

// startTarget starts the committed head if the stack was running, and
// rolls back when it cannot. A machine that is another than the head's
// leaves the head committed and cyfr running with Serve closed
// (started_local); one that has not joined, or has HTTPS off, is a start
// that failed, but for a change that leaves the address as it was: a reopen,
// which only ever reopened Serve, and one of the link alone.
func (e *Engine) startTarget(ctx context.Context, j *journal) (Receipt, error) {
	done := Receipt{RequestID: j.RequestID, RequestDigest: j.RequestDigest, Op: j.Op, State: "completed", Outcome: "ok", FinalHead: j.NewHead}
	if !j.Running {
		return e.finishAnswer(j, done)
	}
	s := e.startHead(ctx, ctx, *j.NewHead, j, false, HealthDeadline)
	switch {
	case s.ok && j.Reopen && !e.servesHead(ctx, s.content):
		// A reopen is done only while the home runs with Serve as the
		// head names it. One that stopped, or whose Serve changed, once
		// Serve opened has Serve closed again and nothing more started.
		if err := e.closeServe(); err != nil {
			return e.outcomeUnknown(j, err)
		}
		return e.finishAnswer(j, e.completed(j, "not_applied", Refuse("access_stale", map[string]string{"words": wordsText(e.describe(*j.NewHead))}), j.NewHead))
	case s.ok:
		return e.finishAnswer(j, done)
	case s.identityMismatch() || s.local != nil && (j.Reopen || j.keepsAddress()):
		return e.finishAnswer(j, e.completed(j, "started_local", s.local, j.NewHead))
	}
	why := s.why
	if s.local != nil {
		why = s.local.Message()
	}
	return e.rollback(ctx, j, why, s.content)
}

// keepsAddress is whether the switch j leaves CYFR at the browser address it
// had, on the machine it had it on.
func (j *journal) keepsAddress() bool {
	return j.OldHead != nil && j.OldHead.Browser == j.NewHead.Browser && j.OldHead.PublicURL == j.NewHead.PublicURL && j.OldHead.NodeID == j.NewHead.NodeID
}

// rollback stops and verifies everything the target started, its proxy
// and cyfr included; only then does .env get the old head back, and the
// old head start. A stop that cannot be verified starts nothing and
// leaves the journal unfinished.
func (e *Engine) rollback(ctx context.Context, j *journal, why string, content []byte) (Receipt, error) {
	j.Reason = why
	if content != nil {
		if c, err := parseConfig(content); err == nil {
			j.Services = union(j.Services, accessServices(c, *j.NewHead))
		}
	}
	if err := e.setPhase(j, "rolling_back"); err != nil {
		return e.outcomeUnknown(j, err)
	}
	if s := e.stopAndVerify(ctx, j.Services); !s.ok {
		return e.uncertain(j, s)
	}
	if err := e.writeEnvKeys(j.OldKeys); err != nil {
		return e.outcomeUnknown(j, err)
	}
	e.reached("env:rollback")
	if err := e.setPhase(j, "restored"); err != nil {
		return e.outcomeUnknown(j, err)
	}
	newWords := wordsText(e.describe(*j.NewHead))
	if j.OldHead == nil {
		st, _ := e.readState()
		return e.finishAnswer(j, e.failed(j, map[string]string{"new": newWords, "env": st.words()}))
	}
	s := e.startHead(ctx, ctx, *j.OldHead, j, false, HealthDeadline)
	switch {
	case s.ok:
		return e.finishAnswer(j, e.completed(j, "rolled_back", e.rolledBack(j, why, nil), j.OldHead))
	case s.local != nil:
		return e.finishAnswer(j, e.completed(j, "rolled_back", e.rolledBack(j, why, s.local), j.OldHead))
	}
	if s := e.stopAndVerify(ctx, j.Services); !s.ok {
		return e.uncertain(j, s)
	}
	return e.finishAnswer(j, e.failed(j, map[string]string{"new": newWords, "env": wordsText(e.describe(*j.OldHead))}))
}

// rolledBack is access_rolled_back: the change that failed for the reason why,
// and the head that runs again. local is why that one answers on this machine
// only, if it does. Where the change dropped an address CYFR may have started
// without it before it failed, and whoever signed in there is signed out then.
func (e *Engine) rolledBack(j *journal, why string, local *Refusal) *Refusal {
	payload := map[string]string{"new": wordsText(e.describe(*j.NewHead)), "old": wordsText(e.describe(*j.OldHead)), "reason": why}
	if local != nil {
		payload["local"] = local.Code
	}
	if j.OldHead.dropsAddress(*j.NewHead) {
		payload["sign_ins"] = "may_be_over"
	}
	return Refuse("access_rolled_back", payload)
}

func (e *Engine) completed(j *journal, outcome string, ref *Refusal, final *Head) Receipt {
	r := Receipt{RequestID: j.RequestID, RequestDigest: j.RequestDigest, Op: j.Op, State: "completed", Outcome: outcome, FinalHead: final}
	if ref != nil {
		r.Code, r.Payload = ref.Code, ref.Payload
	}
	return r
}

// failed is a switch that ended with nothing running: access_failed.
func (e *Engine) failed(j *journal, payload map[string]string) Receipt {
	return e.completed(j, "failed", Refuse("access_failed", payload), nil)
}

func (e *Engine) finishAnswer(j *journal, r Receipt) (Receipt, error) {
	r, err := e.finish(j, r)
	if err != nil {
		return e.outcomeUnknown(j, err)
	}
	return answer(r)
}

// uncertain leaves the operation unfinished in phase uncertain, with what
// its stop and verify saw: nothing more is started, and Resume retries.
func (e *Engine) uncertain(j *journal, s stopped) (Receipt, error) {
	j.Observed, j.Why = s.observed, s.why
	if err := e.setPhase(j, "uncertain"); err != nil {
		return e.outcomeUnknown(j, err)
	}
	return answer(j.receipt())
}

// outcomeUnknown answers an operation that lost track of itself after
// its acceptance: its journal stands as far as it was written, and
// Resume finishes it.
func (e *Engine) outcomeUnknown(j *journal, err error) (Receipt, error) {
	r := j.receipt()
	if r.Code == "" {
		r.Code, r.Payload = "access_outcome_unknown", map[string]string{"reason": err.Error()}
	}
	return answer(r)
}

// blocked answers a mutating method while the journal holds another
// operation: an uncertain one with its receipt, a waiting join with
// access_busy naming it, anything else as unfinished.
func (e *Engine) blocked(id, digest, op string) (Receipt, bool, error) {
	j, err := e.readJournal()
	if err != nil || j == nil {
		return Receipt{}, false, err
	}
	switch {
	case j.Phase == "uncertain":
		rc, err := answer(j.receipt())
		return rc, true, err
	case j.Op == "join" && j.Join != nil && j.Join.State == "waiting":
		rc, err := e.reject(id, digest, op, joinBusy(j.Join.JoinID, j.Join.Deadline))
		return rc, true, err
	}
	rc, err := answer(Receipt{RequestID: id, RequestDigest: digest, Op: op, State: "rejected", Code: "access_outcome_unknown",
		Payload: map[string]string{"reason": "the " + j.Op + " " + j.RequestID + " is unfinished"}})
	return rc, true, err
}

// writeEnvKeys writes .env with the head keys want names, every other
// line as it was.
func (e *Engine) writeEnvKeys(want map[string]string) error {
	path := e.envPath()
	if target, err := filepath.EvalSymlinks(path); err == nil {
		path = target
	}
	data, err := os.ReadFile(path)
	if err != nil && !os.IsNotExist(err) {
		return err
	}
	edited, err := editHeadKeys(data, want)
	if err != nil {
		return err
	}
	return e.writeDurable(path, edited, e.envMode())
}

// nameChanged refuses a tailnet switch whose machine is no longer the
// one its join froze: a newer join, or the running tailscale service,
// now names another.
func (e *Engine) nameChanged(ctx context.Context, joinID string) (*Refusal, error) {
	if joinID == "" {
		return nil, nil
	}
	cur, err := e.readJoin()
	if err != nil {
		return nil, err
	}
	frozen := e.frozenJoin(joinID, cur)
	if frozen == nil {
		return nil, nil
	}
	now := frozen
	if cur != nil && cur.JoinID != joinID && cur.Name != "" {
		now = &Join{Name: cur.Name, NodeID: cur.NodeID}
	}
	if cs, err := e.observe(ctx); err == nil {
		if name, ok := containerOf(cs, serveService); ok && slices.ContainsFunc(cs, func(c Container) bool { return c.Name == name && running(c.State) }) {
			if s, ok := e.statusOnce(ctx, []string{"exec", name, "tailscale", "status", "--json"}); ok && s.BackendState == "Running" {
				now = &Join{Name: s.name(), NodeID: s.id()}
			}
		}
	}
	if *now == *frozen {
		return nil, nil
	}
	withID := now.Name == frozen.Name
	return Refuse("tailnet_name_changed", map[string]string{"frozen": identity(frozen.Name, frozen.NodeID, withID), "now": identity(now.Name, now.NodeID, withID)}), nil
}

func union(a, b []string) []string {
	out := slices.Concat(a, b)
	slices.Sort(out)
	return slices.Compact(out)
}
