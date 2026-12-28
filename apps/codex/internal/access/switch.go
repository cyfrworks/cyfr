// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"cmp"
	"context"
	"errors"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/release"
)

// AccountsUnchanged closes the list of what changes with the address.
const AccountsUnchanged = "Accounts and their passkeys do not change: they live at the account service, not at CYFR's address."

// addressChanges is what changes when an address CYFR is reached at
// changes, its browser address (a preview's AddressChanges) or its private
// address (AddressChanges), shown before the change is made.
var addressChanges = []string{
	"Every browser and CYFR app signed in at the address that goes signs in again, with the same passkey, and a device connected there introduces itself at the new one with the same key. Sign-ins at an address CYFR keeps stay.",
	"Where you gave out the old address, update it: the redirect address in OAuth apps you registered (vault credentials), the URL your webhook senders call, CLI contexts and MCP clients.",
	"Every device that saved the old address needs the new one.",
}

// AddressChanges is what changes when an address CYFR is reached at
// changes, as a preview of a change of its browser address lists it.
func AddressChanges() []string { return slices.Clone(addressChanges) }

// envState is .env as an operation reads it: the head it holds, or the
// boot refusal that says why it holds none, the tunnel key that names its
// private address, or the boot's refusal of the one it holds, and what a
// new head keeps of it. On a hosting machine (hosting, CYFR_ENTERPRISE=on)
// the machine has no private address of its own, each hosted CYFR having
// its own, so no tunnel key is read; hostingErr refuses a setting that is
// neither on nor unset.
type envState struct {
	env        *dotenv
	head       Head
	headErr    error
	link       link.Public
	linkErr    *Refusal
	cur        Current
	curErr     *Refusal
	hosting    bool
	hostingErr error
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
	st.hosting, st.hostingErr = release.Enterprise(values)
	st.cur.Enterprise = st.hosting
	st.head, st.headErr = headOf(values)
	if !st.hosting {
		st.link, st.linkErr = linkOf(values[link.PublicVar])
	}
	if st.headErr == nil && st.head.Browser == BrowserProxy {
		st.cur.Publish = st.head.Publish
	}
	trust, err := proxyTrust(func(key string) string { return strings.TrimSpace(values[key]) })
	st.cur.Trusted, st.cur.TrustErr = trust.Kind != "", err
	// A switch of the browser address keeps the link as .env holds it.
	st.cur.Link = strings.TrimSpace(values["CYFR_LINK"]) == LinkOn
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

// headOf is the head a .env's own read holds, as a release would boot it:
// whether this is a hosting machine (CYFR_ENTERPRISE, release.Enterprise),
// its access settings, then on an ordinary machine the browser address
// its CYFR's description requires and the tunnel key that names its
// private address, whose refusals come after any of theirs. A hosting
// machine's head is its access settings alone.
func headOf(values map[string]string) (Head, error) {
	if err := checkSettings(values); err != nil {
		return Head{}, err
	}
	hosting, err := release.Enterprise(values)
	if err != nil {
		return Head{}, err
	}
	b, err := ResolveBoot(BootInput{File: values, Process: values, Release: true})
	if err != nil {
		return Head{}, err
	}
	if hosting {
		return b.Head, nil
	}
	if b.Head.Browser == BrowserProxy && b.Head.PublicURL == "" {
		// Proxy with no browser address is a hosting machine's: the
		// ordinary release's description refuses it with this sentence
		// (Cyfr.RuntimeConfig.instance_description/0).
		return Head{}, refuse("access_domain_host_invalid", map[string]string{"browser": BrowserProxy, "host": b.Head.Host})
	}
	if _, err := linkOf(values[link.PublicVar]); err != nil {
		return Head{}, err
	}
	return b.Head, nil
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

// describe is head h's words on the server .env's tunnel key names, which
// name no private address when .env holds no key that reads, nor on a
// hosting machine, which has none of its own.
func (st envState) describe(h Head) Words {
	private := ""
	if !st.hosting && st.linkErr == nil {
		private = privateAddress(st.link, h.Port)
	}
	w := Describe(h, private)
	if h.Browser == BrowserDomain && st.env != nil {
		w = w.on(st.env.values())
	}
	return w
}

// shared is the address a server with head h gives out (Head.shared):
// on a hosting machine its browser address alone, "" with none.
func (st envState) shared(h Head) string {
	if st.hosting {
		return h.PublicURL
	}
	return h.shared(st.link)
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
	if address := cmp.Or(w.Shared(), w.Hosted); address != "" {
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
	st, err := e.readState()
	if err != nil {
		return Preview{}, err
	}
	// A change of the link alone keeps the machine that serves the head.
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
				return Preview{}, Refuse("access_unchanged", map[string]string{"address": st.shared(st.head)})
			}
			p.Reopen = true
			return p, nil
		}
	}
	if st.headErr != nil || st.shared(st.head) != st.shared(d.Head) {
		p.AddressChanges = slices.Clone(addressChanges)
	}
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
	return "none stated"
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
// this home has now (machine). A .env without the tunnel key that names
// its private address boots on no head.
func (e *Engine) derive(ctx context.Context, st envState, t Target, joinID string) (Derivation, error) {
	if st.hostingErr != nil {
		return Derivation{}, st.hostingErr
	}
	if st.curErr != nil {
		return Derivation{}, st.curErr
	}
	if st.linkErr != nil {
		return Derivation{}, st.linkErr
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
		"proxy_hops": r.Target.Hops, "proxy_cidrs": r.Target.CIDRs,
		"join_id": r.JoinID, "old_digest": r.OldDigest, "new_digest": r.NewDigest,
	})
}

func (e *Engine) doSwitch(ctx context.Context, r SwitchRequest) (Receipt, error) {
	if err := e.requireLock(); err != nil {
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
	st, err := e.readState()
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
		return refuse(Refuse("access_unchanged", map[string]string{"address": st.shared(st.head)}))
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
		Running: cyfrRunning(cs), Services: []string{cyfrService}, Reopen: reopen,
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
// that failed, but for a reopen, which only ever reopened Serve.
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
	case s.identityMismatch() || j.Reopen && s.local != nil:
		return e.finishAnswer(j, e.completed(j, "started_local", s.local, j.NewHead))
	}
	why := s.why
	if s.local != nil {
		why = s.local.Message()
	}
	return e.rollback(ctx, j, why, s.content)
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
	oldWords := wordsText(e.describe(*j.OldHead))
	s := e.startHead(ctx, ctx, *j.OldHead, j, false, HealthDeadline)
	switch {
	case s.ok:
		return e.finishAnswer(j, e.completed(j, "rolled_back", Refuse("access_rolled_back", map[string]string{"new": newWords, "old": oldWords, "reason": why}), j.OldHead))
	case s.local != nil:
		return e.finishAnswer(j, e.completed(j, "rolled_back", e.rolledBackLocal(j, why, s.local), j.OldHead))
	}
	if s := e.stopAndVerify(ctx, j.Services); !s.ok {
		return e.uncertain(j, s)
	}
	return e.finishAnswer(j, e.failed(j, map[string]string{"new": newWords, "env": oldWords}))
}

// rolledBackLocal is access_rolled_back for a rollback whose old head
// answers on this machine only: the change that failed, its reason, and
// why the old head serves no further.
func (e *Engine) rolledBackLocal(j *journal, why string, local *Refusal) *Refusal {
	return Refuse("access_rolled_back", map[string]string{
		"new": wordsText(e.describe(*j.NewHead)), "old": wordsText(e.describe(*j.OldHead)), "reason": why, "local": local.Code,
	})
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
