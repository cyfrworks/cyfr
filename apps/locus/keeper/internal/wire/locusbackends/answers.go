// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusbackends

import (
	"encoding/base64"
	"fmt"
	"slices"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/attested"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/recipient"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
)

// Every writer here writes an answer as Prima's encode_answer/2,
// encode_session_answer/2 and encode_close_answer/1 write it: its members
// in the order of their names' bytes (wirejson), "version" among them, an
// absent member not written. Each refuses, with a *ReadError, what Prima's
// encoder refuses and where it refuses it, since Prima's encoder reads
// the answer back before it writes it: the first member, in Prima's
// order, that its reader would not read; then an answer past its bound
// (a status answer past MaxStatusAnswerBytes is too_large status_answer,
// refused whole, which Refusal answers status_too_large). Text that is no
// UTF-8, which Jason refuses to write, is refused as
// wirejson.ErrUnwritable.

// ————— control answers —————

// PoolStat is the box's pool as a hello's answer reports it.
type PoolStat struct {
	Size uint64 `json:"size"`
	Free uint64 `json:"free"`
}

// HelloAnswer answers a hello.
type HelloAnswer struct {
	Boot      string    `json:"boot"`
	Pool      PoolStat  `json:"pool"`
	Recipient Recipient `json:"recipient"`
}

// Recipient is who a teller seals this service's environments to: the public key
// it drew as it started, what its Locus is called, and that Locus's signature
// that the key is its own (recipient.SessionStatement).
type Recipient struct {
	PublicKey string `json:"public_key"`
	Service   string `json:"service"`
	Signature string `json:"signature"`
}

// OwnerVersion is an owner at one generation and epoch, as an answer names
// it.
type OwnerVersion struct {
	Athanor string `json:"athanor"`
	Server  string `json:"server"`
	G       uint64 `json:"g"`
	E       uint64 `json:"e"`
}

// ReleasedAnswer answers a reconcile and a release alike: the owner
// versions released.
type ReleasedAnswer struct {
	Released []OwnerVersion `json:"released"`
}

// ProgramSummary is one program as a sync's answer reports it: Status is
// "idle" or "running".
type ProgramSummary struct {
	Name   string `json:"name"`
	Status string `json:"status"`
}

// SyncAnswer answers a sync: Status is the owner's state, "running" or
// "draining".
type SyncAnswer struct {
	Status   string           `json:"status"`
	Programs []ProgramSummary `json:"programs"`
}

// RenewedOwner is an owner a renew renewed, with its state.
type RenewedOwner struct {
	Athanor string `json:"athanor"`
	Server  string `json:"server"`
	E       uint64 `json:"e"`
	State   string `json:"state"`
}

// RenewAnswer answers a renew.
type RenewAnswer struct {
	Renewed []RenewedOwner `json:"renewed"`
	Unknown []OwnerEpoch   `json:"unknown"`
}

// ProgramReport is one program as a status answer reports it. A scratch
// program carries StderrTail and no StderrBytes, a kept one StderrBytes and
// no StderrTail (its stderr may carry the person's own); Error and
// HomeBytes are nil when absent.
type ProgramReport struct {
	Name        string  `json:"name"`
	Status      string  `json:"status"`
	Restarts    uint64  `json:"restarts"`
	Error       *string `json:"error"`
	StderrTail  *string `json:"stderr_tail"`
	StderrBytes *uint64 `json:"stderr_bytes"`
	Home        string  `json:"home"`
	HomeBytes   *uint64 `json:"home_bytes"`
	OverCap     bool    `json:"over_cap"`
	Sessions    uint64  `json:"sessions"`
}

// OwnerReport is one owner as a status answer reports it.
type OwnerReport struct {
	Athanor     string          `json:"athanor"`
	Server      string          `json:"server"`
	G           uint64          `json:"g"`
	E           uint64          `json:"e"`
	State       string          `json:"state"`
	LeaseMsLeft uint64          `json:"lease_ms_left"`
	Programs    []ProgramReport `json:"programs"`
	VM          *VM             `json:"vm"`
}

// VM is what the Locus says of the VM that a person's sessions run in
// (attested.VM), and its signature of that (attested.Statement), in base64url. It
// is nil, and absent, where nothing is said: they run in none, or, in a status, in
// one that sleeps.
type VM struct {
	Incarnation string `json:"disk_incarnation"`
	Checkpoint  uint64 `json:"checkpoint_seq"`
	ID          string `json:"vm_id"`
	Signature   string `json:"signature"`
}

// StatusAnswer answers a status.
type StatusAnswer struct {
	Owners []OwnerReport `json:"owners"`
}

// RetireHomeAnswer answers a retire_home: the kept home is there no more.
type RetireHomeAnswer struct {
	HomeID string `json:"home_id"`
}

// DisksAnswer answers a disks: every disk of the home's people.
type DisksAnswer struct {
	Disks []Disk `json:"disks"`
}

// Disk is one athanor's disk and the ids of the kept homes on it, of which it may
// have none: what its person's programs share stays on it.
type Disk struct {
	Athanor string   `json:"athanor"`
	HomeIDs []string `json:"home_ids"`
}

// RemoveDiskAnswer answers a remove_disk: State is "removed" or
// "removing".
type RemoveDiskAnswer struct {
	Athanor string `json:"athanor"`
	State   string `json:"state"`
}

var diskStates = []string{"removed", "removing"}

// WriteHello writes a hello's answer.
func WriteHello(a HelloAnswer) ([]byte, error) {
	c := &checker{}
	c.wantText(a.Boot, "boot")
	c.wantCount(a.Pool.Size, "pool.size")
	c.wantCount(a.Pool.Free, "pool.free")
	c.wantText(a.Recipient.Service, "recipient.service")
	if !recipient.PublicKey(a.Recipient.PublicKey) {
		c.fail("invalid_field", "recipient.public_key")
	}
	if !recipient.Signature(a.Recipient.Signature) {
		c.fail("invalid_field", "recipient.signature")
	}
	return c.write(map[string]any{
		"boot": a.Boot,
		"pool": map[string]any{"size": a.Pool.Size, "free": a.Pool.Free},
		"recipient": map[string]any{"public_key": a.Recipient.PublicKey, "service": a.Recipient.Service,
			"signature": a.Recipient.Signature},
	}, "answer", MaxControlBytes)
}

// WriteReleased writes a reconcile's or a release's answer.
func WriteReleased(a ReleasedAnswer) ([]byte, error) {
	c := &checker{}
	released := make([]any, len(a.Released))
	for i, o := range a.Released {
		p := at("released", i) + "."
		c.wantText(o.Athanor, p+"athanor")
		c.wantText(o.Server, p+"server")
		c.wantPositive(o.G, p+"g")
		c.wantPositive(o.E, p+"e")
		released[i] = map[string]any{"athanor": o.Athanor, "server": o.Server, "g": o.G, "e": o.E}
	}
	return c.write(map[string]any{"released": released}, "answer", MaxControlBytes)
}

// WriteSync writes a sync's answer.
func WriteSync(a SyncAnswer) ([]byte, error) {
	c := &checker{}
	c.wantOneOf(a.Status, ownerStates, "status")
	if len(a.Programs) > MaxPrograms {
		c.failWhat("too_many", "programs")
	}
	programs := make([]any, len(a.Programs))
	for i, p := range a.Programs {
		path := at("programs", i) + "."
		c.wantProgramName(p.Name, path+"name")
		c.wantOneOf(p.Status, programStatuses, path+"status")
		programs[i] = map[string]any{"name": p.Name, "status": p.Status}
	}
	return c.write(map[string]any{"status": a.Status, "programs": programs}, "answer", MaxControlBytes)
}

// WriteRenew writes a renew's answer.
func WriteRenew(a RenewAnswer) ([]byte, error) {
	c := &checker{}
	renewed := make([]any, len(a.Renewed))
	for i, o := range a.Renewed {
		p := at("renewed", i) + "."
		c.wantText(o.Athanor, p+"athanor")
		c.wantText(o.Server, p+"server")
		c.wantPositive(o.E, p+"e")
		c.wantOneOf(o.State, ownerStates, p+"state")
		renewed[i] = map[string]any{"athanor": o.Athanor, "server": o.Server, "e": o.E, "state": o.State}
	}
	unknown := make([]any, len(a.Unknown))
	for i, o := range a.Unknown {
		p := at("unknown", i) + "."
		c.wantText(o.Athanor, p+"athanor")
		c.wantText(o.Server, p+"server")
		c.wantPositive(o.E, p+"e")
		unknown[i] = map[string]any{"athanor": o.Athanor, "server": o.Server, "e": o.E}
	}
	return c.write(map[string]any{"renewed": renewed, "unknown": unknown}, "answer", MaxControlBytes)
}

// WriteStatus writes a status's answer: at most MaxStatusOwners owners,
// each of at most MaxPrograms programs, and at most MaxStatusAnswerBytes
// as written, refused whole past any of them.
func WriteStatus(a StatusAnswer) ([]byte, error) {
	c := &checker{}
	if len(a.Owners) > MaxStatusOwners {
		c.failWhat("too_many", "owners")
	}
	owners := make([]any, len(a.Owners))
	for i, o := range a.Owners {
		p := at("owners", i) + "."
		c.wantText(o.Athanor, p+"athanor")
		c.wantText(o.Server, p+"server")
		c.wantPositive(o.G, p+"g")
		c.wantPositive(o.E, p+"e")
		c.wantOneOf(o.State, ownerStates, p+"state")
		c.wantCount(o.LeaseMsLeft, p+"lease_ms_left")
		if len(o.Programs) > MaxPrograms {
			c.failWhat("too_many", "programs")
		}
		programs := make([]any, len(o.Programs))
		for j, r := range o.Programs {
			programs[j] = c.programReport(r, at(p+"programs", j)+".")
		}
		owners[i] = map[string]any{
			"athanor": o.Athanor, "server": o.Server, "g": o.G, "e": o.E,
			"state": o.State, "lease_ms_left": o.LeaseMsLeft, "programs": programs,
		}
		c.vm(owners[i].(map[string]any), o.VM, p)
	}
	return c.write(map[string]any{"owners": owners}, "status_answer", MaxStatusAnswerBytes)
}

// programReport is Prima's program_report/2, in its order: the stderr a
// report carries is checked against its home, read just before it.
func (c *checker) programReport(r ProgramReport, p string) map[string]any {
	c.wantProgramName(r.Name, p+"name")
	c.wantOneOf(r.Status, programStatuses, p+"status")
	c.wantCount(r.Restarts, p+"restarts")
	c.wantOneOf(r.Home, homeModes, p+"home")
	switch r.Home {
	case "scratch":
		if r.StderrBytes != nil {
			c.fail("unknown_field", p+"stderr_bytes")
		}
		if r.StderrTail == nil {
			c.fail("invalid_field", p+"stderr_tail")
		}
	case "kept":
		if r.StderrTail != nil {
			c.fail("unknown_field", p+"stderr_tail")
		}
		if r.StderrBytes == nil {
			c.fail("invalid_field", p+"stderr_bytes")
		} else {
			c.wantCount(*r.StderrBytes, p+"stderr_bytes")
		}
	}
	if r.HomeBytes != nil {
		c.wantCount(*r.HomeBytes, p+"home_bytes")
	}
	c.wantCount(r.Sessions, p+"sessions")
	m := map[string]any{
		"name": r.Name, "status": r.Status, "restarts": r.Restarts, "home": r.Home,
		"over_cap": r.OverCap, "sessions": r.Sessions,
	}
	optional(m, "error", r.Error)
	optional(m, "stderr_tail", r.StderrTail)
	optional(m, "stderr_bytes", r.StderrBytes)
	optional(m, "home_bytes", r.HomeBytes)
	return m
}

// WriteRetireHome writes a retire_home's answer.
func WriteRetireHome(a RetireHomeAnswer) ([]byte, error) {
	c := &checker{}
	c.homeID(a.HomeID, "home_id")
	return c.write(map[string]any{"home_id": a.HomeID}, "answer", MaxControlBytes)
}

// WriteDisks writes a disks's answer.
func WriteDisks(a DisksAnswer) ([]byte, error) {
	c := &checker{}
	disks := make([]any, 0, len(a.Disks))
	for i, d := range a.Disks {
		p := at("disks", i) + "."
		c.wantText(d.Athanor, p+"athanor")
		ids := make([]any, 0, len(d.HomeIDs))
		for j, id := range d.HomeIDs {
			c.homeID(id, at(p+"home_ids", j))
			ids = append(ids, id)
		}
		disks = append(disks, map[string]any{"athanor": d.Athanor, "home_ids": ids})
	}
	return c.write(map[string]any{"disks": disks}, "answer", MaxControlBytes)
}

// WriteRemoveDisk writes a remove_disk's answer.
func WriteRemoveDisk(a RemoveDiskAnswer) ([]byte, error) {
	c := &checker{}
	c.wantText(a.Athanor, "athanor")
	c.wantOneOf(a.State, diskStates, "state")
	return c.write(map[string]any{"athanor": a.Athanor, "state": a.State}, "answer", MaxControlBytes)
}

// ————— session answers —————

// OpenAnswer answers an open: the session running for its lifetime, and
// whether it was running before (Resumed), with what the Locus says of the VM it
// runs in. Its Status is running, or ended for one whose process was gone before
// anything was said of its VM: what it wrote is there to read.
type OpenAnswer struct {
	Status  string `json:"status"`
	Session string `json:"session"`
	Resumed bool   `json:"resumed"`
	VM      *VM    `json:"vm"`
}

// SessionStatus answers a send, an input and a resize: Status is
// "running" or "ended", and EndedBy, "" when absent, what ended an ended
// session's process for memory ("cap", "machine" or "either").
type SessionStatus struct {
	Status  string `json:"status"`
	EndedBy string `json:"ended_by"`
}

// Line is one buffered line, by its sequence number.
type Line struct {
	Seq  uint64 `json:"seq"`
	Text string `json:"text"`
}

// RecvAnswer answers a recv. RefusedHosts are the hosts its process asked for
// by name so far and did not reach, empty when absent. ExitCode is nil when absent, and present only
// once Running is false; EndedBy is as SessionStatus's. Then it also says what
// that process wrote of its errors: of a scratch program StderrTail, their end,
// masked, and of a kept one StderrBytes, how many there were, each absent for a
// process that wrote none.
type RecvAnswer struct {
	Lines        []Line                 `json:"lines"`
	Dropped      uint64                 `json:"dropped"`
	RefusedHosts []protocol.RefusedHost `json:"refused_hosts"`
	Running      bool                   `json:"running"`
	ExitCode     *int                   `json:"exit_code"`
	EndedBy      string                 `json:"ended_by"`
	StderrTail   string                 `json:"stderr_tail"`
	StderrBytes  uint64                 `json:"stderr_bytes"`
}

// Chunk is one buffered chunk of a terminal's bytes, by its sequence
// number, written as standard base64.
type Chunk struct {
	Seq   uint64 `json:"seq"`
	Bytes []byte `json:"bytes"`
}

// OutputAnswer answers an output, as RecvAnswer a recv.
type OutputAnswer struct {
	Chunks       []Chunk                `json:"chunks"`
	Dropped      uint64                 `json:"dropped"`
	RefusedHosts []protocol.RefusedHost `json:"refused_hosts"`
	Running      bool                   `json:"running"`
	ExitCode     *int                   `json:"exit_code"`
	EndedBy      string                 `json:"ended_by"`
}

// PacksAnswer answers a packs_hold (State "held" or "missing") and a
// packs_put ("taken" or "held"). Digest names the generation held, and
// only a held answer names one; "" is absent.
type PacksAnswer struct {
	State  string `json:"state"`
	Digest string `json:"digest"`
}

// EndStdinTimeout is the terminal reason when the relay stopped taking input.
const EndStdinTimeout = "stdin_timeout"

var (
	sessionStatuses = []string{"running", "ended"}
	endCauses       = []string{"cap", "machine", "either", EndStdinTimeout}
	holdStates      = []string{"held", "missing"}
	putStates       = []string{"taken", "held"}
)

// WriteOpen writes an open's answer.
func WriteOpen(a OpenAnswer) ([]byte, error) {
	c := &checker{}
	c.wantOneOf(a.Status, sessionStatuses, "status")
	c.sessionID(a.Session)
	m := map[string]any{"status": a.Status, "session": a.Session, "resumed": a.Resumed}
	if a.Status == "ended" && a.VM != nil {
		c.fail("invalid_field", "vm") // it had ended before anything was said of one
	}
	c.vm(m, a.VM, "")
	return c.write(m, "session", MaxSessionBytes)
}

// vm checks v and sets it among m's members, where there is one.
func (c *checker) vm(m map[string]any, v *VM, p string) {
	if v == nil {
		return
	}
	if !attested.Drawn(v.Incarnation) {
		c.fail("invalid_field", p+"vm.disk_incarnation")
	}
	if !attested.Drawn(v.ID) {
		c.fail("invalid_field", p+"vm.vm_id")
	}
	c.wantCount(v.Checkpoint, p+"vm.checkpoint_seq")
	if !recipient.Signature(v.Signature) {
		c.fail("invalid_field", p+"vm.signature")
	}
	m["vm"] = map[string]any{"disk_incarnation": v.Incarnation, "checkpoint_seq": v.Checkpoint, "vm_id": v.ID, "signature": v.Signature}
}

// WriteSessionStatus writes a send's, an input's or a resize's answer.
func WriteSessionStatus(a SessionStatus) ([]byte, error) {
	c := &checker{}
	c.wantOneOf(a.Status, sessionStatuses, "status")
	c.endedBy(a.EndedBy, a.Status == "running")
	m := map[string]any{"status": a.Status}
	optionalText(m, "ended_by", a.EndedBy)
	return c.write(m, "session", MaxSessionBytes)
}

// WriteRecv writes a recv's answer: lines in rising sequence, each within
// MaxLineBytes.
func WriteRecv(a RecvAnswer) ([]byte, error) {
	c := &checker{}
	lines := make([]any, len(a.Lines))
	var last uint64
	for i, l := range a.Lines {
		p := at("lines", i) + "."
		c.wantPositive(l.Seq, p+"seq")
		if l.Seq <= last {
			c.fail("invalid_field", p+"seq")
		}
		if len(l.Text) > MaxLineBytes {
			c.fail("invalid_field", p+"text")
		}
		last = l.Seq
		lines[i] = map[string]any{"seq": l.Seq, "text": l.Text}
	}
	m := map[string]any{"lines": lines}
	c.refusedHosts(m, a.RefusedHosts)
	c.ended(m, a.Dropped, a.Running, a.ExitCode, a.EndedBy)
	if tail := a.StderrTail; tail != "" && (a.Running || len(tail) > StderrEndBytes) {
		c.fail("invalid_field", "stderr_tail")
	}
	optionalText(m, "stderr_tail", a.StderrTail)
	if n := a.StderrBytes; n > 0 {
		if a.Running || a.StderrTail != "" {
			c.fail("invalid_field", "stderr_bytes")
		}
		c.wantCount(n, "stderr_bytes")
		m["stderr_bytes"] = n
	}
	return c.write(m, "session", MaxSessionBytes)
}

// WriteOutput writes an output's answer: chunks in rising sequence, each
// of 1 to MaxChunkBytes.
func WriteOutput(a OutputAnswer) ([]byte, error) {
	c := &checker{}
	chunks := make([]any, len(a.Chunks))
	var last uint64
	for i, ch := range a.Chunks {
		p := at("chunks", i) + "."
		c.wantPositive(ch.Seq, p+"seq")
		if ch.Seq <= last {
			c.fail("invalid_field", p+"seq")
		}
		if len(ch.Bytes) == 0 || len(ch.Bytes) > MaxChunkBytes {
			c.fail("invalid_field", p+"bytes")
		}
		last = ch.Seq
		chunks[i] = map[string]any{"seq": ch.Seq, "bytes": base64.StdEncoding.EncodeToString(ch.Bytes)}
	}
	m := map[string]any{"chunks": chunks}
	c.refusedHosts(m, a.RefusedHosts)
	c.ended(m, a.Dropped, a.Running, a.ExitCode, a.EndedBy)
	return c.write(m, "session", MaxSessionBytes)
}

// refusedHosts checks and sets the hosts a process did not reach: each an exact
// hostname and a reason, no host twice, MaxRefusedHosts at most, and absent for
// none.
func (c *checker) refusedHosts(m map[string]any, hosts []protocol.RefusedHost) {
	if len(hosts) == 0 {
		return
	}
	if len(hosts) > MaxRefusedHosts {
		c.fail("too_many", "refused_hosts")
	}
	said, seen := make([]any, len(hosts)), map[string]bool{}
	for i, h := range hosts {
		if !h.Valid() || seen[h.Host] {
			c.fail("invalid_field", at("refused_hosts", i))
		}
		seen[h.Host] = true
		said[i] = map[string]any{"host": h.Host, "reason": h.Reason}
	}
	m["refused_hosts"] = said
}

// ended checks and sets what a recv's and an output's answers carry after
// their lines or chunks, in Prima's order: dropped, running, an exit
// status only of a session no longer running, then ended_by.
func (c *checker) ended(m map[string]any, dropped uint64, running bool, exitCode *int, endedBy string) {
	c.wantCount(dropped, "dropped")
	if exitCode != nil {
		if running || *exitCode < 0 || *exitCode > 255 {
			c.fail("invalid_field", "exit_code")
		}
		m["exit_code"] = *exitCode
	}
	c.endedBy(endedBy, running)
	m["dropped"] = dropped
	m["running"] = running
	optionalText(m, "ended_by", endedBy)
}

// endedBy is Prima's ended_by/2: a cause, present, only of a session that
// ended.
func (c *checker) endedBy(cause string, running bool) {
	if cause != "" && (running || !slices.Contains(endCauses, cause)) {
		c.fail("invalid_field", "ended_by")
	}
}

// WritePacksHold writes a packs_hold's answer.
func WritePacksHold(a PacksAnswer) ([]byte, error) { return writePacks(a, holdStates) }

// WritePacksPut writes a packs_put's answer.
func WritePacksPut(a PacksAnswer) ([]byte, error) { return writePacks(a, putStates) }

// writePacks is Prima's packs_state/2: held names the generation held,
// and no other state names one.
func writePacks(a PacksAnswer, states []string) ([]byte, error) {
	c := &checker{}
	c.wantOneOf(a.State, states, "state")
	switch {
	case c.err != nil:
	case a.State == "held" && a.Digest == "":
		c.fail("missing_field", "digest")
	case a.State == "held":
		c.digest(a.Digest)
	case a.Digest != "":
		c.fail("unknown_field", "digest")
	}
	m := map[string]any{"state": a.State}
	optionalText(m, "digest", a.Digest)
	return c.write(m, "session", MaxSessionBytes)
}

// ————— the close's answer, refusals and health —————

// WriteClosed writes a close's answer, {"status": "closed"}.
func WriteClosed() []byte {
	return mustWrite(map[string]any{"version": Version, "status": "closed"})
}

// WriteRefusal writes the body a refusal is answered with,
// {"version": 15, "error": code}, at its status (Status). code is one of
// the wire's codes; another is a fault of its caller, which Prima's
// code/1 refuses too.
func WriteRefusal(code string) []byte {
	if _, ok := statuses[code]; !ok {
		panic("locusbackends: " + code + " is no refusal code")
	}
	return mustWrite(map[string]any{"version": Version, "error": code})
}

// WriteCapacity writes a capacity refusal for room, held beside its code
// as Prima.LocusPool.encode_held/1 writes it: a holding's subject absent
// where it has none. It is answered at capacity's status.
func WriteCapacity(held protocol.Held) ([]byte, error) {
	mine := make([]any, len(held.Mine))
	for i, h := range held.Mine {
		holding := map[string]any{"kind": h.Kind, "bytes": h.Bytes}
		optionalText(holding, "subject", h.Subject)
		mine[i] = holding
	}
	b, err := wirejson.Write(map[string]any{
		"version": Version,
		"error":   "capacity",
		"held":    map[string]any{"need": held.Need, "free": held.Free, "mine": mine, "others_bytes": held.Others},
	})
	if err != nil {
		return nil, fmt.Errorf("locusbackends: %w", err)
	}
	return b, nil
}

// WriteHealth writes the health probe's answer, {"version": 15}: the
// service's answer carries nothing else.
func WriteHealth() []byte {
	return mustWrite(map[string]any{"version": Version})
}

// ————— writing —————

// write writes m with its version, once c holds no refusal, bounded by
// max as what.
func (c *checker) write(m map[string]any, what string, max int) ([]byte, error) {
	if c.err != nil {
		return nil, c.err
	}
	m["version"] = Version
	b, err := wirejson.Write(m)
	if err != nil {
		return nil, fmt.Errorf("locusbackends: %w", err)
	}
	if len(b) > max {
		return nil, &ReadError{Kind: "too_large", What: what}
	}
	return b, nil
}

// mustWrite writes a body of the package's own constant text.
func mustWrite(m map[string]any) []byte {
	b, err := wirejson.Write(m)
	if err != nil {
		panic("locusbackends: " + err.Error())
	}
	return b
}

func optional[T any](m map[string]any, name string, v *T) {
	if v != nil {
		m[name] = *v
	}
}

func optionalText(m map[string]any, name, s string) {
	if s != "" {
		m[name] = s
	}
}

func (c *checker) wantText(s, name string) {
	if !macenvelope.Text(s) {
		c.fail("invalid_field", name)
	}
}

func (c *checker) wantPositive(n uint64, name string) {
	if n == 0 || n > macenvelope.MaxInteger {
		c.fail("invalid_field", name)
	}
}

func (c *checker) wantCount(n uint64, name string) {
	if n > macenvelope.MaxInteger {
		c.fail("invalid_field", name)
	}
}

func (c *checker) wantOneOf(s string, roster []string, name string) {
	if !slices.Contains(roster, s) {
		c.fail("invalid_field", name)
	}
}

func (c *checker) wantProgramName(s, name string) {
	if !programName.MatchString(s) {
		c.fail("invalid_field", name)
	}
}
