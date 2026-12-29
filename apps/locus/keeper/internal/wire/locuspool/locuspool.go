// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package locuspool is Prima.LocusPool's pool wire in Go, as the Go
// services serve it: the route each service answers its role's report on,
// CYFR's signed request, the report the role's keeper gives, and the
// answer written for CYFR. Prima's module is the one definition, and
// contracts/vectors/locus_pool.json's wire holds this package to it.
//
// A request is POST Route, its body {"v": 2, "after": rev} within
// MaxRequestBytes, signed in macenvelope.AuthHeader as Prima.MacEnvelope
// signs: the prefix cyfr-locus/v1/SERVICE/pool, the kind pool, the fields home,
// whose request it is, and ts within WindowMs of the listener's clock, and the
// body's hash, under that home's pool key at the service, derived over the same
// label from the key the service holds of the home (HeldPoolKey). The report is
// of that home alone. No nonce is kept: the call reads only. The
// answer is {"v": 2, "report": report}, plain.
package locuspool

import (
	"errors"
	"math"
	"regexp"
	"time"

	"github.com/cyfr/locus/keeper/internal/wire/locusstream"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
)

const (
	// Version is the pool wire's version, every body's and answer's v.
	Version = 2
	// Route is the pool wire's one route, on each service.
	Route = "/locus/v1/pool"
	// MaxRequestBytes is the most bytes a request body may be.
	MaxRequestBytes = 1024
	// ReportCounters is the most counters one report carries.
	ReportCounters = 256
	// WindowMs is how far a header's ts may be from the listener's clock,
	// either side; at WindowMs it verifies.
	WindowMs = 30_000
)

var (
	// ErrOutsideWindow is a header whose ts is past WindowMs from the
	// clock.
	ErrOutsideWindow = macenvelope.ErrOutsideWindow
	// ErrBadMAC is a header whose MAC is not the service's pool key's, or
	// a body that is not the one its header hashed.
	ErrBadMAC = macenvelope.ErrBadMAC
	// ErrUnknownHome is a header of a home that is not known here.
	ErrUnknownHome = errors.New("unknown_home")
	// ErrVersion is a request body at another version, or at none: read
	// before anything else of it.
	ErrVersion = errors.New("version")
	// ErrMalformed is a request body, a report or a counter that does
	// not read, or a report no answer may carry.
	ErrMalformed = errors.New("malformed")
	// ErrDeclared is a body whose declared length is past MaxRequestBytes,
	// refused before any of it is read.
	ErrDeclared = errors.New("declared")
	// ErrRead is a body that ran past MaxRequestBytes as it was read.
	ErrRead = errors.New("read")
)

// envelope is service's pool envelope.
func envelope(service string) macenvelope.Envelope {
	return macenvelope.Envelope{
		Prefix: macenvelope.Label(service) + "/pool",
		Kind:   "pool",
		Fields: []macenvelope.Field{{Name: "home", Type: macenvelope.String}, {Name: "ts", Type: macenvelope.Integer}},
	}
}

// HeldPoolKey is a home's pool key at service, derived over its pool label from
// the key the service holds of the home: at builds its request key (as
// Prima.LocusPool.pool_key/2 derives it).
func HeldPoolKey(service string, held macenvelope.Key) macenvelope.Key {
	return macenvelope.Derive(held, envelope(service).Prefix)
}

// HomeOf is the home a request's header says it is of, which nothing vouches
// for before VerifyHeader does with that home's key, and VerifyHeader's error of
// a header that is no such request's whatever the key.
func HomeOf(service, header string, now int64) (string, error) {
	p, err := envelope(service).ReadAt(header, now, WindowMs)
	if err != nil {
		return "", err
	}
	home := p.Message["home"].(string)
	if !locusstream.HomeID(home) {
		return "", macenvelope.ErrMalformed
	}
	return home, nil
}

// VerifyHeader is the body hash a request's header names, once the header
// is a v1 header of service's pool envelope, its ts within WindowMs of now
// (Unix ms) and its MAC that of poolKey; otherwise the first of
// macenvelope.ErrUnknownVersion, macenvelope.ErrMalformed,
// ErrOutsideWindow and ErrBadMAC. The zero Key verifies nothing.
func VerifyHeader(service string, poolKey macenvelope.Key, header string, now int64) (string, error) {
	p, err := envelope(service).VerifyAt(poolKey, header, now, WindowMs)
	if err != nil {
		return "", err
	}
	return p.BodyHash, nil
}

// AthanorID is whether id is an athanor's id as every Locus wire gives
// it: 1 to 256 bytes of printable ASCII without spaces
// (Prima.RunnerControl.athanor_id_pattern/0). It is the one Go definition
// the wires read; the pattern stays this package's.
func AthanorID(id string) bool { return athanor.MatchString(id) }

// VerifyBody is nil when body is the one a verified header hashed, and
// ErrBadMAC otherwise.
func VerifyBody(bodyHash string, body []byte) error {
	if !macenvelope.VerifyBody(bodyHash, body) {
		return ErrBadMAC
	}
	return nil
}

// ReadRequestBody is the rev a request's body asks after: an object of
// exactly v and after, after a whole number from 0 to 2^53 − 1. An object
// at another version, or at none, is ErrVersion before anything else is
// read; anything else, an object whose v is 1 among it, is ErrMalformed.
func ReadRequestBody(body []byte) (uint64, error) {
	v, err := wirejson.Read(body)
	if err != nil {
		return 0, ErrMalformed
	}
	o, ok := v.(map[string]any)
	if !ok {
		return 0, ErrMalformed
	}
	if version, isInteger := wirejson.Uint(o["v"], Version); !isInteger || version != Version {
		return 0, ErrVersion
	}
	rev, isRev := wirejson.Uint(o["after"], wirejson.MaxSafeInteger)
	if len(o) != 2 || !isRev {
		return 0, ErrMalformed
	}
	return rev, nil
}

// Counter is one counter of a report: its rev, its UTC day, its kind,
// its athanor and subject where it has them, and its numbers.
type Counter struct {
	Rev, Bytes, MibMs, MeasuredMs, CPUMs, PeakBytes, Cap, Machine, Either uint64
	// Day is the counter's UTC day, YYYY-MM-DD.
	Day string
	// Kind is one of kinds.
	Kind string
	// Athanor and Subject are none when empty.
	Athanor, Subject string
}

// Report is a role's report: its keeper's boot, its budget, work, floor
// and use, its wall (one of walls), up to ReportCounters counters in
// ascending rev, and the rev the next page follows, when more follow (0
// for none). It mirrors the keeper's own reported reply, which this
// package does not import: a wire package imports no keeper part.
type Report struct {
	Boot                      string
	Budget, Work, Floor, Used uint64
	Wall                      string
	Counters                  []Counter
	Next                      uint64
}

var (
	boot = regexp.MustCompile(`\A[0-9a-f]{32}\z`)
	// athanor is an athanor id's grammar on every Locus wire, 1 to 256 bytes
	// of printable ASCII without spaces (Prima.RunnerControl.athanor_id_pattern/0).
	athanor = regexp.MustCompile(`\A[\x21-\x7e]{1,256}\z`)
	// subject is the keeper's id grammar (Prima.KeeperProtocol.id?/1).
	subject = regexp.MustCompile(`\A[A-Za-z0-9._:-]{1,64}\z`)
	// kinds are a counter's kinds (Prima.LocusPool.counter_kinds/0), held
	// to locus_pool.json's counter_kinds: a place's, and an athanor's
	// computer, its person's VM.
	kinds   = map[string]bool{"warm": true, "run": true, "build": true, "program": true, "terminal": true, "computer": true}
	numbers = []string{"rev", "bytes", "mib_ms", "measured_ms", "cpu_ms", "peak_bytes", "cap", "machine", "either"}
	members = []string{"boot", "budget", "work", "floor", "used", "wall", "counters"}
	// walls are a report's wall values (Prima.LocusPool.t:wall/0): the
	// keeper gives each person a VM of their own, or spaces for want of
	// room, or for want of anything else the wall needs.
	walls = map[string]bool{"given": true, "no_room": true, "lacking": true}
)

// whole is a JSON number that is a whole number from 0, read as wide as
// it comes: valid holds its bound.
func whole(v any) (uint64, bool) { return wirejson.Uint(v, math.MaxUint64) }

// valid is ErrMalformed for a report no answer may carry, as
// Prima.LocusPool.read_report/1 refuses one, and nil otherwise: boot 32
// lowercase hexadecimal digits; wall one of walls; every number at most
// 2^53 − 1; at most ReportCounters counters in ascending rev, each rev
// from 1, its day a date, its kind one of kinds, its athanor and
// subject, where it has them, of their grammars, and a computer's with no
// subject. ReadReport and Answer both go through it.
func valid(r Report) error {
	safe := func(ns ...uint64) bool {
		for _, n := range ns {
			if n > wirejson.MaxSafeInteger {
				return false
			}
		}
		return true
	}
	if !boot.MatchString(r.Boot) || !walls[r.Wall] || !safe(r.Budget, r.Work, r.Floor, r.Used, r.Next) || len(r.Counters) > ReportCounters {
		return ErrMalformed
	}
	for i, c := range r.Counters {
		if c.Rev < 1 || (i > 0 && c.Rev <= r.Counters[i-1].Rev) ||
			!safe(c.Rev, c.Bytes, c.MibMs, c.MeasuredMs, c.CPUMs, c.PeakBytes, c.Cap, c.Machine, c.Either) ||
			!isDay(c.Day) || !kinds[c.Kind] || (c.Kind == "computer" && c.Subject != "") ||
			(c.Athanor != "" && !AthanorID(c.Athanor)) || (c.Subject != "" && !subject.MatchString(c.Subject)) {
			return ErrMalformed
		}
	}
	return nil
}

// ReadReport reads a report from its wire form strictly
// (Prima.LocusPool.read_report/1): exactly its members, next only where
// more follow and from 1; every number a whole number; each counter
// exactly its members, an athanor and a subject only where it has them,
// neither empty; none null; then valid.
func ReadReport(v any) (Report, error) {
	o, ok := v.(map[string]any)
	if !ok {
		return Report{}, ErrMalformed
	}
	want := len(members)
	if _, more := o["next"]; more {
		want++
	}
	if len(o) != want {
		return Report{}, ErrMalformed
	}
	var r Report
	var okBoot, okBudget, okWork, okFloor, okUsed, okWall bool
	r.Boot, okBoot = o["boot"].(string)
	r.Wall, okWall = o["wall"].(string)
	r.Budget, okBudget = whole(o["budget"])
	r.Work, okWork = whole(o["work"])
	r.Floor, okFloor = whole(o["floor"])
	r.Used, okUsed = whole(o["used"])
	if !(okBoot && okBudget && okWork && okFloor && okUsed && okWall) {
		return Report{}, ErrMalformed
	}
	if next, more := o["next"]; more {
		n, isRev := whole(next)
		if !isRev || n < 1 {
			return Report{}, ErrMalformed
		}
		r.Next = n
	}
	counters, isList := o["counters"].([]any)
	if !isList || len(counters) > ReportCounters {
		return Report{}, ErrMalformed
	}
	for _, item := range counters {
		c, err := readCounter(item)
		if err != nil {
			return Report{}, ErrMalformed
		}
		r.Counters = append(r.Counters, c)
	}
	if err := valid(r); err != nil {
		return Report{}, err
	}
	return r, nil
}

func readCounter(v any) (Counter, error) {
	o, ok := v.(map[string]any)
	if !ok {
		return Counter{}, ErrMalformed
	}
	want := len(numbers) + 2
	for _, optional := range []string{"athanor", "subject"} {
		if _, has := o[optional]; has {
			want++
		}
	}
	if len(o) != want {
		return Counter{}, ErrMalformed
	}
	read := map[string]uint64{}
	for _, n := range numbers {
		value, isWhole := whole(o[n])
		if !isWhole {
			return Counter{}, ErrMalformed
		}
		read[n] = value
	}
	c := Counter{Rev: read["rev"], Bytes: read["bytes"], MibMs: read["mib_ms"], MeasuredMs: read["measured_ms"],
		CPUMs: read["cpu_ms"], PeakBytes: read["peak_bytes"], Cap: read["cap"], Machine: read["machine"], Either: read["either"]}
	var okDay, okKind bool
	c.Day, okDay = o["day"].(string)
	c.Kind, okKind = o["kind"].(string)
	if !okDay || !okKind {
		return Counter{}, ErrMalformed
	}
	for name, field := range map[string]*string{"athanor": &c.Athanor, "subject": &c.Subject} {
		value, has := o[name]
		if !has {
			continue
		}
		// An empty one is no grammar's; valid takes empty for none.
		text, isText := value.(string)
		if !isText || text == "" {
			return Counter{}, ErrMalformed
		}
		*field = text
	}
	return c, nil
}

// isDay is whether text is a date as Date.from_iso8601/1 reads ten
// characters: YYYY-MM-DD, a day of its month.
func isDay(text string) bool {
	if len(text) != 10 {
		return false
	}
	d, err := time.Parse("2006-01-02", text)
	return err == nil && d.Format("2006-01-02") == text
}

// Answer is the answer carrying r (Prima.LocusPool.answer/1): v, then the
// report, its members by name, next only where more follow, each counter's
// athanor and subject only where it has them. A report valid refuses is
// ErrMalformed: no answer carries one Prima would not read.
func Answer(r Report) ([]byte, error) {
	if err := valid(r); err != nil {
		return nil, err
	}
	counters := make([]any, len(r.Counters))
	for i, c := range r.Counters {
		m := map[string]any{
			"rev": c.Rev, "bytes": c.Bytes, "mib_ms": c.MibMs, "measured_ms": c.MeasuredMs, "cpu_ms": c.CPUMs,
			"peak_bytes": c.PeakBytes, "cap": c.Cap, "machine": c.Machine, "either": c.Either,
			"day": c.Day, "kind": c.Kind,
		}
		if c.Athanor != "" {
			m["athanor"] = c.Athanor
		}
		if c.Subject != "" {
			m["subject"] = c.Subject
		}
		counters[i] = m
	}
	report := map[string]any{
		"boot": r.Boot, "budget": r.Budget, "work": r.Work, "floor": r.Floor, "used": r.Used, "wall": r.Wall,
		"counters": counters,
	}
	if r.Next != 0 {
		report["next"] = r.Next
	}
	return wirejson.Write(wirejson.Ordered{{Name: "v", Value: Version}, {Name: "report", Value: report}})
}

// Refusal is why the pool route refused a request: a
// header, Unauthorized, and its reason; a body past MaxRequestBytes,
// TooLarge, and ErrDeclared or ErrRead; a body that does not read,
// BadBody, and ErrVersion or ErrMalformed; a keeper that does not answer,
// Unavailable. Its string is the vector's refusal: the stage, and its
// reason after a space.
type Refusal struct {
	Stage  Stage
	Reason error
}

// String is the refusal as the vectors name it, "unauthorized bad_mac" or
// "unavailable".
func (r Refusal) String() string {
	stage := stageNames[r.Stage]
	if r.Reason == nil {
		return stage
	}
	return stage + " " + r.Reason.Error()
}

// Stage is where a pool request was refused.
type Stage int

var stageNames = map[Stage]string{Unauthorized: "unauthorized", TooLarge: "too_large", BadBody: "bad_body", Unavailable: "unavailable"}

const (
	_ Stage = iota
	// Unauthorized is the header's refusal, or the body's against its hash.
	Unauthorized
	// TooLarge is a body past MaxRequestBytes.
	TooLarge
	// BadBody is a body that does not read as a request.
	BadBody
	// Unavailable is a keeper that does not answer, or refuses.
	Unavailable
)

// Status is the HTTP status and error a worker service answers a pool
// refusal with, in its WorkerWire words: a header's refusal 401 and its
// reason, a body past the bound 413 malformed, a body at another version
// 400 unknown_version and any other 400 malformed, a keeper's 503
// unavailable. A Refusal no route made has none (ok false).
func (r Refusal) Status() (status int, code string, ok bool) {
	switch r.Stage {
	case Unauthorized:
		for _, e := range []error{macenvelope.ErrUnknownVersion, macenvelope.ErrMalformed, ErrOutsideWindow, ErrUnknownHome, ErrBadMAC} {
			if errors.Is(r.Reason, e) {
				return 401, e.Error(), true
			}
		}
	case TooLarge:
		return 413, "malformed", true
	case BadBody:
		switch {
		case errors.Is(r.Reason, ErrVersion):
			return 400, "unknown_version", true
		case errors.Is(r.Reason, ErrMalformed):
			return 400, "malformed", true
		}
	case Unavailable:
		return 503, "unavailable", true
	}
	return 0, "", false
}
