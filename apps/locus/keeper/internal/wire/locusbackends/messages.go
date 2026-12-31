// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusbackends

import (
	"github.com/cyfr/locus/keeper/internal/wire/recipient"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/attested"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
)

// ReadError is why a body does not read, or why an answer is not written:
// Prima's read_error. Kind is its tag: not_json, version, unknown_type,
// unknown_field, missing_field, invalid_field, too_large, too_many,
// out_of_range, duplicate, vault_reference or reserved_env_name. Name is
// the member it names, by its path (programs[1].command), and for
// reserved_env_name the variable, as Prima's tuple carries them. What is
// what a too_large measured (control, session, answer, status_answer,
// command, line, chunk, part) or a too_many counted (owners, programs,
// argv). The version or type a body presented, and the sizes, values and
// bounds Prima's tuple carries for describe/1's sentences, are not kept:
// this wire answers a code alone (Refusal).
type ReadError struct {
	Kind string
	Name string
	What string
}

func (e *ReadError) Error() string {
	switch {
	case e.Name != "":
		return "locusbackends: " + e.Kind + " " + e.Name
	case e.What != "":
		return "locusbackends: " + e.Kind + " " + e.What
	}
	return "locusbackends: " + e.Kind
}

// Refusal is the code a body that does not read is answered with
// (Prima's refusal_for/1): version for a body at another version or none,
// too_large for a control or session body past its bound, status_too_large
// for a status answer past its, too_many_owners for a status naming more
// than MaxStatusOwners, and bad_request for anything else.
func (e *ReadError) Refusal() string {
	switch {
	case e.Kind == "version":
		return "version"
	case e.Kind == "too_large" && (e.What == "control" || e.What == "session"):
		return "too_large"
	case e.Kind == "too_large" && e.What == "status_answer":
		return "status_too_large"
	case e.Kind == "too_many" && e.What == "owners":
		return "too_many_owners"
	}
	return "bad_request"
}

// ————— what a message names —————

// OwnerRef is an owner as a message names it.
type OwnerRef struct {
	Athanor string `json:"athanor"`
	Server  string `json:"server"`
}

// OwnerEpoch is an owner at one epoch, as a message or a renew's answer
// names it.
type OwnerEpoch struct {
	Athanor string `json:"athanor"`
	Server  string `json:"server"`
	E       uint64 `json:"e"`
}

// Program is one program a sync defines. HomeMaxBytes is nil when absent
// (the homes volume is the only bound), and Hosts nil when absent (public
// hosts); Home is "scratch" or "kept", and Shared a kept one's alone: its
// sessions share their person's network and temporary files.
type Program struct {
	Name         string
	Command      string
	EnvNames     []string
	Home         string
	HomeMaxBytes *uint64
	Hosts        []string
	Packs        bool
	Shared       bool
}

// ControlMessage is a control message read: a *Hello, *Reconcile, *Sync,
// *Renew, *Release, *StatusMessage, *Home, *Homes or *RemoveDisk.
type ControlMessage interface {
	// Type is the message's type as its body names it.
	Type() string
	control()
}

// Hello names CYFR's generation and boot.
type Hello struct {
	G        uint64
	CyfrBoot string
}

// Reconcile names the owner versions CYFR keeps.
type Reconcile struct{ Keep []OwnerEpoch }

// Sync defines one owner's programs. AthanorMemoryBytes is 0 when absent:
// no ceiling but the pool's. Its environment is Sealed, by the home's teller to
// this start of the service, or, where nobody's secret is in it, Environment, a
// JSON object of texts as it was written: one of the two, and the other nil.
type Sync struct {
	Owner              OwnerRef
	AthanorMemoryBytes uint64
	E                  uint64
	LeaseMs, IdleMs    uint64
	Programs           []Program
	Sealed             *recipient.Sealed
	Environment        []byte
}

// Renew renews the leases of owner versions.
type Renew struct {
	LeaseMs uint64
	Owners  []OwnerEpoch
}

// Release releases owner versions.
type Release struct{ Owners []OwnerEpoch }

// StatusMessage asks for the state of owners. Nonce is what the home drew for it,
// which what is said of a VM in its answer is signed with.
type StatusMessage struct {
	Owners []OwnerRef
	Nonce  string
}

// Home resets or retires one kept home: Op is "reset" or "retire".
// AthanorMemoryBytes is as Sync's.
type Home struct {
	Op, Athanor, HomeID string
	AthanorMemoryBytes  uint64
}

// Homes asks for every kept home's id.
type Homes struct{}

// RemoveDisk removes an athanor's disk.
type RemoveDisk struct{ Athanor string }

func (*Hello) Type() string         { return "hello" }
func (*Reconcile) Type() string     { return "reconcile" }
func (*Sync) Type() string          { return "sync" }
func (*Renew) Type() string         { return "renew" }
func (*Release) Type() string       { return "release" }
func (*StatusMessage) Type() string { return "status" }
func (*Home) Type() string          { return "home" }
func (*Homes) Type() string         { return "homes" }
func (*RemoveDisk) Type() string    { return "remove_disk" }

func (*Hello) control()         {}
func (*Reconcile) control()     {}
func (*Sync) control()          {}
func (*Renew) control()         {}
func (*Release) control()       {}
func (*StatusMessage) control() {}
func (*Home) control()          {}
func (*Homes) control()         {}
func (*RemoveDisk) control()    {}

// SessionMessage is a session message read: an *Open, *Send, *Recv,
// *Input, *Output, *Resize, *PacksHold or *PacksPut.
type SessionMessage interface {
	// Type is the message's type as its body names it.
	Type() string
	session()
}

// Open opens a session for a lifetime. HomeID and Packs are "" when
// absent; Mode is "run" or "terminal"; Rows and Cols are 0 when absent,
// as they are in mode run, and both present in mode terminal. Apart, of a
// kept program without packs, has the session see its folder and nothing else
// of its person's, nor any variable of its owner's environment.
type Open struct {
	Owner                                OwnerRef
	E                                    uint64
	Program, HomeID, Key, Mode, Lifetime string
	Argv                                 []string
	Rows, Cols                           uint64
	Packs                                string
	Apart                                bool
	Nonce                                string
}

// Send writes lines to a run session; Rests says its program waits for its
// next work after them (Prima's text, "A program that waits"), false where
// absent.
type Send struct {
	Owner   OwnerRef
	E       uint64
	Session string
	Lines   []string
	Rests   bool
}

// Recv reads a run session's lines after After.
type Recv struct {
	Owner            OwnerRef
	E                uint64
	Session          string
	After, MaxWaitMs uint64
}

// Input writes Bytes, decoded, to a terminal session.
type Input struct {
	Owner   OwnerRef
	E       uint64
	Session string
	Bytes   []byte
}

// Output reads a terminal session's chunks after After.
type Output struct {
	Owner            OwnerRef
	E                uint64
	Session          string
	After, MaxWaitMs uint64
}

// Resize sets a terminal session's size.
type Resize struct {
	Owner      OwnerRef
	E          uint64
	Session    string
	Rows, Cols uint64
}

// PacksHold asks whether the keeper holds the packs Digest names, for a
// lifetime. HomeID is "" when absent.
type PacksHold struct {
	Owner                                OwnerRef
	E                                    uint64
	Program, HomeID, Key, Mode, Lifetime string
	Digest                               string
}

// PacksPut carries one part of a packs stream, Part decoded. HomeID is
// "" when absent.
type PacksPut struct {
	Owner                                OwnerRef
	E                                    uint64
	Program, HomeID, Key, Mode, Lifetime string
	Digest                               string
	Seq                                  uint64
	Last                                 bool
	Part                                 []byte
}

func (*Open) Type() string      { return "open" }
func (*Send) Type() string      { return "send" }
func (*Recv) Type() string      { return "recv" }
func (*Input) Type() string     { return "input" }
func (*Output) Type() string    { return "output" }
func (*Resize) Type() string    { return "resize" }
func (*PacksHold) Type() string { return "packs_hold" }
func (*PacksPut) Type() string  { return "packs_put" }

func (*Open) session()      {}
func (*Send) session()      {}
func (*Recv) session()      {}
func (*Input) session()     {}
func (*Output) session()    {}
func (*Resize) session()    {}
func (*PacksHold) session() {}
func (*PacksPut) session()  {}

// Close ends the lifetime it names. HomeID is "" when absent.
type Close struct {
	Owner                                OwnerRef
	E                                    uint64
	Program, HomeID, Key, Mode, Lifetime string
}

// ————— the shapes —————

var (
	controlTypes = []string{"hello", "reconcile", "sync", "renew", "release", "status", "home", "homes", "remove_disk"}
	sessionTypes = []string{"open", "send", "recv", "input", "output", "resize", "packs_hold", "packs_put"}

	controlFields = map[string][]string{
		"hello":       {"version", "type", "g", "cyfr_boot"},
		"reconcile":   {"version", "type", "keep"},
		"sync":        {"version", "type", "owner", "e", "lease_ms", "idle_ms", "programs"},
		"renew":       {"version", "type", "lease_ms", "owners"},
		"release":     {"version", "type", "owners"},
		"status":      {"version", "type", "owners", "nonce"},
		"home":        {"version", "type", "op", "athanor", "home_id"},
		"homes":       {"version", "type"},
		"remove_disk": {"version", "type", "athanor"},
	}
	controlOptional = map[string][]string{"sync": {"athanor_memory_bytes", "environment", "sealed"}, "home": {"athanor_memory_bytes"}}

	sessionFields = map[string][]string{
		"open":       {"version", "type", "owner", "e", "program", "key", "mode", "lifetime", "argv", "nonce"},
		"send":       {"version", "type", "owner", "e", "session", "lines"},
		"recv":       {"version", "type", "owner", "e", "session", "after", "max_wait_ms"},
		"input":      {"version", "type", "owner", "e", "session", "bytes"},
		"output":     {"version", "type", "owner", "e", "session", "after", "max_wait_ms"},
		"resize":     {"version", "type", "owner", "e", "session", "rows", "cols"},
		"packs_hold": {"version", "type", "owner", "e", "program", "key", "mode", "lifetime", "digest"},
		"packs_put":  {"version", "type", "owner", "e", "program", "key", "mode", "lifetime", "digest", "seq", "last", "part"},
	}
	sessionOptional = map[string][]string{
		"open":       {"home_id", "rows", "cols", "packs", "apart"},
		"packs_hold": {"home_id"},
		"packs_put":  {"home_id"},
		"send":       {"rests"},
	}

	closeFields     = []string{"version", "owner", "e", "program", "key", "mode", "lifetime"}
	closeOptional   = []string{"home_id"}
	programFields   = []string{"name", "command", "env_names", "home"}
	programOptional = []string{"home_max_bytes", "hosts", "packs", "shared"}

	ownerStates     = []string{"running", "draining"}
	programStatuses = []string{"idle", "running", "failed"}
	homeModes       = []string{"scratch", "kept"}
	modes           = []string{"run", "terminal"}
	homeOps         = []string{"reset", "retire"}

	programName = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,31}$`)
	homeIDText  = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$`)
	keyText     = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._:@-]*$`)
	envNameText = regexp.MustCompile(`^[A-Z_][A-Z0-9_]{0,63}$`)
	digestText  = regexp.MustCompile(`^sha256:[0-9a-f]{64}$`)

	versionNumber = wirejson.Number(strconv.Itoa(Version))
)

// vaultPrefix is Prima.VaultRef.prefix/0.
const vaultPrefix = "vault:"

// ————— the readers —————

// ReadControl reads a control message's body strictly, as Prima's
// read_control/1: its size, then its version before its type, then
// exactly the type's members, then each member in Prima's order.
func ReadControl(body []byte) (ControlMessage, *ReadError) {
	if len(body) > MaxControlBytes {
		return nil, &ReadError{Kind: "too_large", What: "control"}
	}
	wire, err := readObject(body)
	if err != nil {
		return nil, err
	}
	c := &checker{}
	typ := c.head(wire, controlTypes)
	c.exact(wire, controlFields[typ], controlOptional[typ], "")
	if c.err != nil {
		return nil, c.err
	}
	var m ControlMessage
	switch typ {
	case "hello":
		g := c.positive(wire, "g", "")
		m = &Hello{G: g, CyfrBoot: c.text(wire, "cyfr_boot", "")}
	case "reconcile":
		m = &Reconcile{Keep: c.ownerEpochs(wire, "keep")}
	case "sync":
		s := &Sync{Owner: c.owner(wire["owner"], "owner"), AthanorMemoryBytes: c.athanorMemory(wire)}
		s.E = c.positive(wire, "e", "")
		s.LeaseMs = c.period(wire, "lease_ms", MaxLeaseMs)
		s.IdleMs = c.period(wire, "idle_ms", MaxIdleMs)
		s.Programs = c.programs(wire["programs"])
		c.environment(wire, s)
		m = s
	case "renew":
		lease := c.period(wire, "lease_ms", MaxLeaseMs)
		m = &Renew{LeaseMs: lease, Owners: c.ownerEpochs(wire, "owners")}
	case "release":
		m = &Release{Owners: c.ownerEpochs(wire, "owners")}
	case "status":
		m = &StatusMessage{Owners: c.ownerRefs(wire, "owners", MaxStatusOwners), Nonce: c.nonce(wire)}
	case "home":
		op := c.roster(wire, "op", homeOps, "")
		athanor := c.text(wire, "athanor", "")
		m = &Home{Op: op, Athanor: athanor, HomeID: c.homeID(wire["home_id"], "home_id"), AthanorMemoryBytes: c.athanorMemory(wire)}
	case "homes":
		m = &Homes{}
	case "remove_disk":
		m = &RemoveDisk{Athanor: c.text(wire, "athanor", "")}
	}
	if c.err != nil {
		return nil, c.err
	}
	return m, nil
}

// athanorMemory is a message's ceiling of its athanor, 0 where it names none.
func (c *checker) athanorMemory(wire map[string]any) uint64 {
	v, present := wire["athanor_memory_bytes"]
	if !present {
		return 0
	}
	return c.positiveValue(v, "athanor_memory_bytes")
}

// ReadSession reads a session message's body strictly, as Prima's
// read_session/1: its size, its version before its type, exactly the
// type's members, the owner and epoch, then each member of the type.
func ReadSession(body []byte) (SessionMessage, *ReadError) {
	if len(body) > MaxSessionBytes {
		return nil, &ReadError{Kind: "too_large", What: "session"}
	}
	wire, err := readObject(body)
	if err != nil {
		return nil, err
	}
	c := &checker{}
	typ := c.head(wire, sessionTypes)
	c.exact(wire, sessionFields[typ], sessionOptional[typ], "")
	owner := c.owner(wire["owner"], "owner")
	e := c.positive(wire, "e", "")
	if c.err != nil {
		return nil, c.err
	}
	var m SessionMessage
	switch typ {
	case "open":
		n := c.named(wire)
		argv := c.argv(wire["argv"])
		rows, cols := c.openSize(wire, n.mode)
		var packs string
		if v, present := wire["packs"]; present {
			packs = c.digest(v)
		}
		// What a session is not it does not say.
		apart, isApart := wire["apart"]
		if isApart && (apart != true || n.homeID == "" || packs != "") {
			c.fail("invalid_field", "apart")
		}
		m = &Open{Owner: owner, E: e, Program: n.program, HomeID: n.homeID, Key: n.key, Mode: n.mode,
			Lifetime: n.lifetime, Argv: argv, Rows: rows, Cols: cols, Packs: packs, Apart: isApart, Nonce: c.nonce(wire)}
	case "packs_hold":
		n := c.named(wire)
		m = &PacksHold{Owner: owner, E: e, Program: n.program, HomeID: n.homeID, Key: n.key, Mode: n.mode,
			Lifetime: n.lifetime, Digest: c.digest(wire["digest"])}
	case "packs_put":
		n := c.named(wire)
		digest := c.digest(wire["digest"])
		seq := c.count(wire, "seq", "")
		if seq > MaxPackSeq {
			c.fail("out_of_range", "seq")
		}
		last := c.boolean(wire, "last", "")
		m = &PacksPut{Owner: owner, E: e, Program: n.program, HomeID: n.homeID, Key: n.key, Mode: n.mode,
			Lifetime: n.lifetime, Digest: digest, Seq: seq, Last: last, Part: c.part(wire["part"])}
	case "send":
		session := c.sessionID(wire["session"])
		lines := c.lines(wire["lines"])
		_, rests := wire["rests"]
		m = &Send{Owner: owner, E: e, Session: session, Lines: lines, Rests: rests && c.boolean(wire, "rests", "")}
	case "recv":
		session := c.sessionID(wire["session"])
		after := c.count(wire, "after", "")
		m = &Recv{Owner: owner, E: e, Session: session, After: after, MaxWaitMs: c.wait(wire["max_wait_ms"])}
	case "input":
		session := c.sessionID(wire["session"])
		m = &Input{Owner: owner, E: e, Session: session, Bytes: c.inputBytes(wire["bytes"])}
	case "output":
		session := c.sessionID(wire["session"])
		after := c.count(wire, "after", "")
		m = &Output{Owner: owner, E: e, Session: session, After: after, MaxWaitMs: c.wait(wire["max_wait_ms"])}
	case "resize":
		session := c.sessionID(wire["session"])
		rows := c.size(wire, "rows")
		m = &Resize{Owner: owner, E: e, Session: session, Rows: rows, Cols: c.size(wire, "cols")}
	}
	if c.err != nil {
		return nil, c.err
	}
	return m, nil
}

// ReadClose reads a close's body strictly, as Prima's read_close/1: its
// size (a control body's bound), its version, exactly its members (it has
// no type), the owner and epoch, then the lifetime it names.
func ReadClose(body []byte) (Close, *ReadError) {
	if len(body) > MaxControlBytes {
		return Close{}, &ReadError{Kind: "too_large", What: "control"}
	}
	wire, err := readObject(body)
	if err != nil {
		return Close{}, err
	}
	c := &checker{}
	c.version(wire)
	c.exact(wire, closeFields, closeOptional, "")
	owner := c.owner(wire["owner"], "owner")
	e := c.positive(wire, "e", "")
	n := c.named(wire)
	if c.err != nil {
		return Close{}, c.err
	}
	return Close{Owner: owner, E: e, Program: n.program, HomeID: n.homeID, Key: n.key, Mode: n.mode, Lifetime: n.lifetime}, nil
}

// ReadHealth reads a health probe's body strictly, as Prima's
// read_health/1: exactly {"version": 14}. Its size is its caller's bound.
func ReadHealth(body []byte) *ReadError {
	wire, err := readObject(body)
	if err != nil {
		return err
	}
	c := &checker{}
	c.version(wire)
	c.exact(wire, []string{"version"}, nil, "")
	return c.err
}

// readObject is Prima's object/1. A document nested deeper than
// wirejson.MaxDepth is not_json.
func readObject(body []byte) (map[string]any, *ReadError) {
	wire, err := wirejson.Object(body)
	if err != nil {
		return nil, &ReadError{Kind: "not_json"}
	}
	return wire, nil
}

// ————— the checks —————

// checker holds the first refusal of a read or a write. Each check after
// it changes nothing, so a run of checks in Prima's order refuses what
// Prima's `with` chain refuses: its first failing step.
type checker struct{ err *ReadError }

func (c *checker) fail(kind, name string) {
	if c.err == nil {
		c.err = &ReadError{Kind: kind, Name: name}
	}
}

func (c *checker) failWhat(kind, what string) {
	if c.err == nil {
		c.err = &ReadError{Kind: kind, What: what}
	}
}

func at(name string, index int) string { return name + "[" + strconv.Itoa(index) + "]" }

// version is Prima's current_version/1: the integer 11, nothing else.
func (c *checker) version(wire map[string]any) {
	if wire["version"] != any(versionNumber) {
		c.fail("version", "")
	}
}

// head is a message's version, then its type among types (Prima's
// typed/2): absent, missing_field type; of no type, unknown_type.
func (c *checker) head(wire map[string]any, types []string) string {
	c.version(wire)
	if c.err != nil {
		return ""
	}
	v, present := wire["type"]
	if !present {
		c.fail("missing_field", "type")
		return ""
	}
	s, ok := v.(string)
	if !ok || !slices.Contains(types, s) {
		c.fail("unknown_type", "")
		return ""
	}
	return s
}

// exact is Prima's exact/4: a member neither named nor optional is
// refused first, the least by its bytes, then the first of names absent.
func (c *checker) exact(wire map[string]any, names, optional []string, at string) {
	if c.err != nil {
		return
	}
	extra, found := "", false
	for name := range wire {
		if !slices.Contains(names, name) && !slices.Contains(optional, name) && (!found || name < extra) {
			extra, found = name, true
		}
	}
	if found {
		c.fail("unknown_field", at+extra)
		return
	}
	for _, name := range names {
		if _, present := wire[name]; !present {
			c.fail("missing_field", at+name)
			return
		}
	}
}

// object is v as an object, or invalid_field name.
func (c *checker) object(v any, name string) map[string]any {
	m, ok := v.(map[string]any)
	if !ok {
		c.fail("invalid_field", name)
	}
	return m
}

// integer reads v as an integer of any size: its value when it is not
// negative and fits a uint64, past for one past uint64's, negative for
// one below zero ("-0" is zero, as Jason reads it).
func integer(v any) (n uint64, past, negative, ok bool) {
	num, isNum := v.(wirejson.Number)
	if !isNum || num == "" || !num.Integer() {
		return 0, false, false, false
	}
	if num[0] == '-' {
		return 0, false, num != "-0", true
	}
	n, err := strconv.ParseUint(string(num), 10, 64)
	if err != nil {
		return 0, true, false, true
	}
	return n, false, false, true
}

// text is signed field text (Prima's field_text/3, the rule a header
// holds an owner's names to).
func (c *checker) text(wire map[string]any, name, at string) string {
	s, ok := wire[name].(string)
	if !ok || !macenvelope.Text(s) {
		c.fail("invalid_field", at+name)
		return ""
	}
	return s
}

// positive is Prima's positive/3: an integer from 1 to 2^53 − 1.
func (c *checker) positive(wire map[string]any, name, at string) uint64 {
	return c.positiveValue(wire[name], at+name)
}

func (c *checker) positiveValue(v any, name string) uint64 {
	n, ok := wirejson.Uint(v, macenvelope.MaxInteger)
	if !ok || n == 0 {
		c.fail("invalid_field", name)
		return 0
	}
	return n
}

// count is Prima's count/3: an integer from 0 to 2^53 − 1.
func (c *checker) count(wire map[string]any, name, at string) uint64 {
	n, ok := wirejson.Uint(wire[name], macenvelope.MaxInteger)
	if !ok {
		c.fail("invalid_field", at+name)
	}
	return n
}

// period is Prima's period/3: an integer past max is out_of_range, before
// one under 1 is invalid.
func (c *checker) period(wire map[string]any, name string, max uint64) uint64 {
	n, past, negative, ok := integer(wire[name])
	switch {
	case ok && (past || n > max):
		c.fail("out_of_range", name)
	case ok && !negative && n >= 1:
		return n
	default:
		c.fail("invalid_field", name)
	}
	return 0
}

// wait is Prima's wait/1: max_wait_ms past MaxRecvWaitMs is out_of_range,
// before one under 0 is invalid.
func (c *checker) wait(v any) uint64 {
	n, past, negative, ok := integer(v)
	switch {
	case ok && (past || n > MaxRecvWaitMs):
		c.fail("out_of_range", "max_wait_ms")
	case ok && !negative:
		return n
	default:
		c.fail("invalid_field", "max_wait_ms")
	}
	return 0
}

// size is a terminal's rows or cols: an integer from 1 to MaxPtySize.
func (c *checker) size(wire map[string]any, name string) uint64 {
	n, past, negative, ok := integer(wire[name])
	if !ok || past || negative || n < 1 || n > MaxPtySize {
		c.fail("invalid_field", name)
		return 0
	}
	return n
}

func (c *checker) boolean(wire map[string]any, name, at string) bool {
	b, ok := wire[name].(bool)
	if !ok {
		c.fail("invalid_field", at+name)
	}
	return b
}

// roster is Prima's roster/4: text that is one of the roster.
func (c *checker) roster(wire map[string]any, name string, roster []string, at string) string {
	s, ok := wire[name].(string)
	if !ok || !slices.Contains(roster, s) {
		c.fail("invalid_field", at+name)
		return ""
	}
	return s
}

// homeID is a kept home's id (Prima's home_id?/1), or invalid_field name.
func (c *checker) homeID(v any, name string) string {
	s, ok := v.(string)
	if !ok || !homeIDText.MatchString(s) {
		c.fail("invalid_field", name)
		return ""
	}
	return s
}

// owner is Prima's owner/3 for an owner of no further members: exactly
// athanor and server, each signed field text.
func (c *checker) owner(v any, at string) OwnerRef {
	ref, _ := c.ownerWith(v, at, nil)
	return ref
}

// ownerWith is Prima's owner/3: exactly athanor, server and the members
// extra names, the first two read here and the object answered for the
// caller to read extra's, in their order.
func (c *checker) ownerWith(v any, at string, extra []string) (OwnerRef, map[string]any) {
	if c.err != nil {
		return OwnerRef{}, nil
	}
	m := c.object(v, at)
	c.exact(m, append([]string{"athanor", "server"}, extra...), nil, at+".")
	athanor := c.text(m, "athanor", at+".")
	return OwnerRef{Athanor: athanor, Server: c.text(m, "server", at+".")}, m
}

// ownerEpochs is Prima's owners/4 of owners at an epoch, a list of no
// bound but its body's.
func (c *checker) ownerEpochs(wire map[string]any, name string) []OwnerEpoch {
	list, ok := wire[name].([]any)
	if !ok {
		c.fail("invalid_field", name)
	}
	out := make([]OwnerEpoch, 0, len(list))
	for i, entry := range list {
		if c.err != nil {
			return nil
		}
		ref, m := c.ownerWith(entry, at(name, i), []string{"e"})
		out = append(out, OwnerEpoch{Athanor: ref.Athanor, Server: ref.Server, E: c.positive(m, "e", at(name, i)+".")})
	}
	return out
}

// ownerRefs is Prima's owners/4 of owners alone: a list past max is
// refused before any entry is read.
func (c *checker) ownerRefs(wire map[string]any, name string, max int) []OwnerRef {
	list, ok := wire[name].([]any)
	switch {
	case !ok:
		c.fail("invalid_field", name)
	case len(list) > max:
		c.failWhat("too_many", "owners")
	}
	out := make([]OwnerRef, 0, len(list))
	for i, entry := range list {
		if c.err != nil {
			return nil
		}
		out = append(out, c.owner(entry, at(name, i)))
	}
	return out
}

// programs is Prima's programs/1: 1 to MaxPrograms, counted first, then
// each definition in order, a name given twice refused once its program
// has read.
func (c *checker) programs(v any) []Program {
	if c.err != nil {
		return nil
	}
	list, ok := v.([]any)
	if !ok || len(list) == 0 {
		c.fail("invalid_field", "programs")
		return nil
	}
	if len(list) > MaxPrograms {
		c.failWhat("too_many", "programs")
		return nil
	}
	seen := make(map[string]bool, len(list))
	out := make([]Program, 0, len(list))
	for i, entry := range list {
		p := c.program(entry, at("programs", i))
		if c.err != nil {
			return nil
		}
		if seen[p.Name] {
			c.fail("duplicate", at("programs", i)+".name")
			return nil
		}
		seen[p.Name] = true
		out = append(out, p)
	}
	return out
}

// program is Prima's program/2.
func (c *checker) program(v any, at string) Program {
	m := c.object(v, at)
	p := at + "."
	c.exact(m, programFields, programOptional, p)
	if c.err != nil {
		return Program{}
	}
	out := Program{Name: c.programName(m["name"], p+"name")}
	out.Command = c.command(m["command"], p+"command")
	out.EnvNames = c.envNames(m["env_names"], p+"env_names")
	out.Home = c.roster(m, "home", homeModes, p)
	if v, present := m["home_max_bytes"]; present {
		out.HomeMaxBytes = c.homeMaxBytes(v, out.Home, p+"home_max_bytes")
	}
	if v, present := m["hosts"]; present {
		out.Hosts = c.hosts(v, p+"hosts")
	}
	// A program that loads packs says so, and one that loads none
	// carries no member: present, it is true.
	if v, present := m["packs"]; present {
		if v != true {
			c.fail("invalid_field", p+"packs")
		}
		out.Packs = true
	}
	// So does one whose sessions share, which keeps its home.
	if v, present := m["shared"]; present {
		if v != true || out.Home != "kept" {
			c.fail("invalid_field", p+"shared")
		}
		out.Shared = true
	}
	return out
}

func (c *checker) programName(v any, name string) string {
	s, ok := v.(string)
	if !ok || !programName.MatchString(s) {
		c.fail("invalid_field", name)
		return ""
	}
	return s
}

// command is Prima's command/2 over check_command/1, in its order: text
// that trims to nothing (Unicode's whitespace, as String.trim/1 and
// strings.TrimSpace both read it), then past MaxCommandBytes, then a NUL,
// then vault: in any case. No character but A to Z lowers to one of
// "vault:", so strings.ToLower finds what String.downcase/1 finds.
func (c *checker) command(v any, name string) string {
	s, ok := v.(string)
	switch {
	case !ok:
		c.fail("invalid_field", name)
	case strings.TrimSpace(s) == "":
		c.fail("invalid_field", name)
	case len(s) > MaxCommandBytes:
		c.failWhat("too_large", "command")
	case strings.Contains(s, "\x00"):
		c.fail("invalid_field", name)
	case strings.Contains(strings.ToLower(s), vaultPrefix):
		c.fail("vault_reference", name)
	default:
		return s
	}
	return ""
}

// envNames is Prima's env_names/2: each an uppercase name of the backends
// pattern, none twice, none reserved. The pattern is narrower than the
// keeper's, so a name that passes it fails the keeper's check only as
// reserved.
func (c *checker) envNames(v any, name string) []string {
	list, ok := v.([]any)
	if !ok {
		c.fail("invalid_field", name)
		return nil
	}
	seen := make(map[string]bool, len(list))
	out := make([]string, 0, len(list))
	for i, entry := range list {
		path := at(name, i)
		s, ok := entry.(string)
		switch {
		case !ok || !envNameText.MatchString(s):
			c.fail("invalid_field", path)
		case seen[s]:
			c.fail("duplicate", path)
		case protocol.ValidateEnvName(s) != nil:
			c.fail("reserved_env_name", s)
		}
		if c.err != nil {
			return nil
		}
		seen[s] = true
		out = append(out, s)
	}
	return out
}

// homeMaxBytes is a disk bound, a kept home's alone: 1 to the keeper's
// largest.
func (c *checker) homeMaxBytes(v any, home, name string) *uint64 {
	n, past, negative, ok := integer(v)
	if home != "kept" || !ok || past || negative || n < 1 || n > protocol.MaxHomeBytes {
		c.fail("invalid_field", name)
		return nil
	}
	return &n
}

// hosts is the keeper's rule for a spawn's hosts
// (Prima.KeeperProtocol.valid_hosts?/1): 1 to protocol.MaxHosts distinct
// exact hostnames.
func (c *checker) hosts(v any, name string) []string {
	list, ok := v.([]any)
	if !ok || len(list) == 0 || len(list) > protocol.MaxHosts {
		c.fail("invalid_field", name)
		return nil
	}
	seen := make(map[string]bool, len(list))
	out := make([]string, 0, len(list))
	for _, entry := range list {
		s, ok := entry.(string)
		if !ok || !protocol.ValidHost(s) || seen[s] {
			c.fail("invalid_field", name)
			return nil
		}
		seen[s] = true
		out = append(out, s)
	}
	return out
}

// environment reads a sync's environment into s: sealed, or its texts as they
// are, exactly one of the two.
func (c *checker) environment(wire map[string]any, s *Sync) {
	sealed, isSealed := wire["sealed"]
	texts, isPlain := wire["environment"]
	switch {
	case isSealed && isPlain:
		c.fail("unknown_field", "environment")
	case isSealed:
		s.Sealed = c.sealed(sealed)
	case isPlain:
		s.Environment = c.texts(texts)
	default:
		c.fail("missing_field", "sealed")
	}
}

// sealed is an environment as it is sealed: HPKE's enc and ciphertext, each
// unpadded base64url and never empty.
func (c *checker) sealed(v any) *recipient.Sealed {
	wire := c.object(v, "sealed")
	c.exact(wire, []string{"enc", "ciphertext"}, nil, "sealed.")
	part := func(name string) string {
		s, _ := wire[name].(string)
		if _, ok := macenvelope.DecodeURL(s); !ok || s == "" {
			c.fail("invalid_field", "sealed."+name)
		}
		return s
	}
	return &recipient.Sealed{Enc: part("enc"), Ciphertext: part("ciphertext")}
}

// texts is an environment as it is: each program by its name with an object of
// its variables, every one of them a text. Whose variables they are is held to
// the programs by ReadEnvironment, as an opened one's are.
func (c *checker) texts(v any) []byte {
	for _, block := range c.object(v, "environment") {
		for _, value := range c.object(block, "environment") {
			if _, isText := value.(string); !isText {
				c.fail("invalid_field", "environment")
			}
		}
	}
	if c.err != nil {
		return nil
	}
	written, err := wirejson.Canonical(v)
	if err != nil {
		c.fail("invalid_field", "environment")
	}
	return written
}

// named is what an open, a packs message and a close name alike: one
// lifetime of one key (Prima's named_lifetime/1).
type named struct{ program, homeID, key, mode, lifetime string }

func (c *checker) named(wire map[string]any) named {
	var n named
	n.program = c.programName(wire["program"], "program")
	if v, present := wire["home_id"]; present {
		n.homeID = c.homeID(v, "home_id")
	}
	n.key = c.key(wire["key"])
	n.mode = c.roster(wire, "mode", modes, "")
	if s, ok := wire["lifetime"].(string); ok && Lifetime(s) {
		n.lifetime = s
	} else {
		c.fail("invalid_field", "lifetime")
	}
	return n
}

func (c *checker) key(v any) string {
	s, ok := v.(string)
	if !ok || len(s) > MaxKeyBytes || !keyText.MatchString(s) {
		c.fail("invalid_field", "key")
		return ""
	}
	return s
}

func (c *checker) sessionID(v any) string {
	s, ok := v.(string)
	if !ok || !SessionID(s) {
		c.fail("invalid_field", "session")
		return ""
	}
	return s
}

// openSize is Prima's open_size/2: a terminal open names rows and cols, a
// run open neither.
func (c *checker) openSize(wire map[string]any, mode string) (rows, cols uint64) {
	if c.err != nil {
		return 0, 0
	}
	switch mode {
	case "run":
		for _, name := range []string{"rows", "cols"} {
			if _, present := wire[name]; present {
				c.fail("unknown_field", name)
				return 0, 0
			}
		}
	case "terminal":
		for _, name := range []string{"rows", "cols"} {
			if _, present := wire[name]; !present {
				c.fail("missing_field", name)
				return 0, 0
			}
		}
		rows = c.size(wire, "rows")
		cols = c.size(wire, "cols")
	}
	return rows, cols
}

// digest is a set digest: sha256: and 64 lowercase hex digits. Whatever
// member holds it (an open's packs among them), Prima's digest/1 names it
// digest.
func (c *checker) digest(v any) string {
	s, ok := v.(string)
	if !ok || !digestText.MatchString(s) {
		c.fail("invalid_field", "digest")
		return ""
	}
	return s
}

// nonce is what a home drew for the message that wire is, which what is said of a
// VM in its answer is signed with.
func (c *checker) nonce(wire map[string]any) string {
	s, ok := wire["nonce"].(string)
	if !ok || !attested.Drawn(s) {
		c.fail("invalid_field", "nonce")
		return ""
	}
	return s
}

// part is a put's part: standard base64 of at most MaxPackPartBytes, none
// for a last part that carries nothing more.
func (c *checker) part(v any) []byte {
	s, ok := v.(string)
	if !ok {
		c.fail("invalid_field", "part")
		return nil
	}
	b, ok := macenvelope.DecodeStd(s)
	switch {
	case !ok:
		c.fail("invalid_field", "part")
	case len(b) > MaxPackPartBytes:
		c.failWhat("too_large", "part")
	default:
		return b
	}
	return nil
}

// inputBytes is a terminal's input: standard base64 of 1 to
// MaxChunkBytes.
func (c *checker) inputBytes(v any) []byte {
	s, ok := v.(string)
	if !ok {
		c.fail("invalid_field", "bytes")
		return nil
	}
	b, ok := macenvelope.DecodeStd(s)
	switch {
	case !ok || len(b) == 0:
		c.fail("invalid_field", "bytes")
	case len(b) > MaxChunkBytes:
		c.failWhat("too_large", "chunk")
	default:
		return b
	}
	return nil
}

// argv is Prima's argv/1: at most MaxArgv, counted first, each text of at
// most MaxCommandBytes with no NUL.
func (c *checker) argv(v any) []string {
	list, ok := v.([]any)
	switch {
	case !ok:
		c.fail("invalid_field", "argv")
		return nil
	case len(list) > MaxArgv:
		c.failWhat("too_many", "argv")
		return nil
	}
	out := make([]string, 0, len(list))
	for i, entry := range list {
		s, ok := entry.(string)
		if !ok || len(s) > MaxCommandBytes || strings.Contains(s, "\x00") {
			c.fail("invalid_field", at("argv", i))
			return nil
		}
		out = append(out, s)
	}
	return out
}

// lines is Prima's lines/1: each text with no newline or NUL, then within
// MaxLineBytes.
func (c *checker) lines(v any) []string {
	list, ok := v.([]any)
	if !ok {
		c.fail("invalid_field", "lines")
		return nil
	}
	out := make([]string, 0, len(list))
	for i, entry := range list {
		s, ok := entry.(string)
		switch {
		case !ok || strings.ContainsAny(s, "\n\x00"):
			c.fail("invalid_field", at("lines", i))
		case len(s) > MaxLineBytes:
			c.failWhat("too_large", "line")
		}
		if c.err != nil {
			return nil
		}
		out = append(out, s)
	}
	return out
}
