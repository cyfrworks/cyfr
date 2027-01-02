// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package protocol

import (
	"errors"
	"github.com/cyfr/locus/keeper/internal/wire/attested"
	"github.com/cyfr/locus/keeper/internal/wire/recipient"
	"math"
	"regexp"
	"slices"
	"strconv"

	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
)

// A reply is read as Prima's reader reads it (Prima.KeeperProtocol's
// decode_reply/1): one JSON object of at most MaxLineBytes, read as Jason
// reads one (package wirejson: a member given twice is its first, member
// names are matched exactly, text is UTF-8), of this version and a reply's
// type, carrying exactly its type's members, each of its kind. Its kinds
// and members are Prima's @replies, and keeper_protocol.json's
// invalid_replies are lines both readers refuse.

// A reply member's kind of value.
type valueKind int

const (
	kID valueKind = iota
	kSpawnID
	kCount
	kInteger
	kCode
	kSignal
	kMemoryEnd
	kUsedBytes
	kMeasuredBytes
	kAthanor
	kKind
	kBool
	kTrue
	kDisks
	kPacksState
	kDiskState
	kPool
	kReport
	kHeld
	kLocusName
	kSecret
	kSignature
	kCertificate
	kAttestedVM
	kHost
	kHostReason
)

// replyMember is one member of a reply: its name, its kind, whether null
// stands for none, and whether it may be absent.
type replyMember struct {
	name     string
	kind     valueKind
	nullable bool
	optional bool
}

// replyMembers are every reply type's members, as Prima's @replies has
// them.
var replyMembers = map[string][]replyMember{
	TypePlaced:   {{name: "id", kind: kID}, {name: "memory_bytes", kind: kUsedBytes}},
	TypeAssigned: {{name: "id", kind: kID}},
	TypeSpawned:  {{name: "id", kind: kID}, {name: "spawn_id", kind: kSpawnID}, {name: "uid", kind: kCount}, {name: "pid", kind: kCount}},
	TypeError: {{name: "id", kind: kID, nullable: true, optional: true}, {name: "spawn_id", kind: kSpawnID, nullable: true, optional: true},
		{name: "code", kind: kCode}, {name: "held", kind: kHeld, optional: true}},
	TypeGiveWay:     {{name: "place", kind: kID}},
	TypeHostRefused: {{name: "spawn_id", kind: kSpawnID}, {name: "host", kind: kHost}, {name: "reason", kind: kHostReason}},
	TypeExited:      {{name: "spawn_id", kind: kSpawnID}, {name: "code", kind: kInteger, nullable: true}, {name: "signal", kind: kSignal, nullable: true}, {name: "memory", kind: kMemoryEnd, nullable: true}, {name: "retired", kind: kBool}},
	TypeReleased:    {{name: "spawn_id", kind: kSpawnID}},
	TypeMeasured: {{name: "id", kind: kID}, {name: "kind", kind: kKind}, {name: "athanor", kind: kAthanor, optional: true}, {name: "subject", kind: kID, optional: true},
		{name: "bytes", kind: kUsedBytes}, {name: "lesser", kind: kBool}, {name: "cpu_us", kind: kMeasuredBytes}, {name: "age_ms", kind: kMeasuredBytes}},
	TypePool:         {{name: "id", kind: kID}, {name: "pool", kind: kPool}, {name: "size", kind: kCount}, {name: "free", kind: kCount}, {name: "quarantined", kind: kCount}},
	TypeHomeMade:     {{name: "id", kind: kID}, {name: "uid", kind: kCount}},
	TypeHomeMeasured: {{name: "id", kind: kID}, {name: "bytes", kind: kMeasuredBytes}},
	TypeHomeRetired:  {{name: "id", kind: kID}},
	TypeDisks:        {{name: "id", kind: kID}, {name: "disks", kind: kDisks}, {name: "more", kind: kTrue, optional: true}},
	TypePacks:        {{name: "id", kind: kID}, {name: "state", kind: kPacksState}},
	TypeDisk:         {{name: "id", kind: kID}, {name: "state", kind: kDiskState}},
	TypeReported:     {{name: "id", kind: kID}, {name: "report", kind: kReport}},
	TypeIdentified:   {{name: "id", kind: kID}, {name: "name", kind: kLocusName}, {name: "tls_seed", kind: kSecret}},
	TypeHomeKeyed:    {{name: "id", kind: kID}, {name: "key", kind: kSecret}},
	TypeVouched:      {{name: "id", kind: kID}, {name: "name", kind: kLocusName}, {name: "signature", kind: kSignature}},
	TypeCertified:    {{name: "id", kind: kID}, {name: "certificate", kind: kCertificate}},
	TypeAttested:     {{name: "id", kind: kID}, {name: "vm", kind: kAttestedVM, optional: true}},
}

const (
	// maxCount bounds a reply's uids, pids and pool counts.
	maxCount = math.MaxUint32
	// maxCertificate bounds a certificate's bytes.
	maxCertificate = 1024
	// maxMeasuredBytes bounds a reading's bytes: the largest integer JSON
	// carries exactly.
	maxMeasuredBytes = wirejson.MaxSafeInteger
)

var (
	codePattern   = regexp.MustCompile(`^[a-z][a-z0-9_]{0,63}$`)
	signalPattern = regexp.MustCompile(`^[\x20-\x7E]{1,64}$`)
	memoryEnds    = []string{MemoryCap, MemoryMachine, MemoryEither}
	packsStates   = []string{PacksHeld, PacksMissing, PacksTaken}
	diskStates    = []string{DiskRemoved, DiskRemoving}
	hostReasons   = []string{ReasonNotNamed, ReasonNoIPv4}
	// locusNamePattern is the name a Locus is known by to its homes.
	locusNamePattern = regexp.MustCompile(`^loc_[a-z0-9_-]{1,64}$`)
)

// errReply is any line that is no reply: its refusal names no value.
var errReply = errors.New("not a reply of this protocol")

// ParseReply reads one line the keeper sent a client into the reply its
// type names, as a value: Spawned, ErrorReply, Placed, Assigned, GiveWay,
// HostRefused, Exited, Measured, Released, PoolReply, HomeMade, HomeMeasured,
// HomeRetired, Disks, Reported, PacksReply, DiskReply, Identified, HomeKeyed,
// Vouched, Certified or Attested. Every line Prima's reader
// refuses is refused, and the error names neither the line nor a value of
// it: a reading not made (a measure without its bytes, or of none) is an
// error, never a zero; an `exited` carries exactly one of a code and a
// signal; an `error` carries `held` exactly when it refuses a place for
// room.
func ParseReply(line []byte) (any, error) {
	if len(line) > MaxLineBytes {
		return nil, errReply
	}
	o, err := wirejson.Object(line)
	if err != nil {
		return nil, errReply
	}
	if v, ok := wirejson.Uint(o["v"], Version); !ok || v != Version {
		return nil, errReply
	}
	typ, _ := o["type"].(string)
	members, known := replyMembers[typ]
	if !known {
		return nil, errReply
	}
	for name := range o {
		if name != "v" && name != "type" && !slices.ContainsFunc(members, func(m replyMember) bool { return m.name == name }) {
			return nil, errReply
		}
	}
	read := map[string]any{}
	for _, m := range members {
		value, present := o[m.name]
		switch {
		case !present && m.optional:
			continue
		case !present:
			return nil, errReply
		case value == nil && m.nullable:
			continue
		}
		v, ok := readValue(m.kind, value)
		if !ok {
			return nil, errReply
		}
		read[m.name] = v
	}
	return reply(typ, read)
}

// readValue reads one member's value of kind, as Prima's read/3 does.
func readValue(kind valueKind, v any) (any, bool) {
	text, isText := v.(string)
	switch kind {
	case kID:
		return text, isText && idPattern.MatchString(text)
	case kAthanor:
		return text, isText && athanorPattern.MatchString(text)
	case kLocusName:
		return text, isText && locusNamePattern.MatchString(text)
	case kSecret:
		return text, isText && tokenPattern.MatchString(text)
	case kSignature:
		return text, isText && recipient.Signature(text)
	case kCertificate:
		raw, ok := macenvelope.DecodeURL(text)
		return text, isText && ok && len(raw) >= 1 && len(raw) <= maxCertificate
	case kPool:
		return text, isText && poolPattern.MatchString(text)
	case kSpawnID:
		return text, isText && spawnIDPattern.MatchString(text)
	case kCode:
		return text, isText && codePattern.MatchString(text)
	case kSignal:
		return text, isText && signalPattern.MatchString(text)
	case kMemoryEnd:
		return text, isText && slices.Contains(memoryEnds, text)
	case kPacksState:
		return text, isText && slices.Contains(packsStates, text)
	case kDiskState:
		return text, isText && slices.Contains(diskStates, text)
	case kKind:
		return text, isText && slices.Contains(kinds, text)
	case kBool:
		b, ok := v.(bool)
		return b, ok
	case kTrue:
		return true, v == true
	case kInteger:
		n, isNumber := v.(wirejson.Number)
		if !isNumber || !n.Integer() {
			return nil, false
		}
		i, err := strconv.Atoi(string(n))
		return i, err == nil
	case kCount:
		n, ok := wirejson.Uint(v, maxCount)
		if !ok || n > math.MaxInt {
			return nil, false
		}
		return int(n), true
	case kMeasuredBytes:
		n, ok := wirejson.Uint(v, maxMeasuredBytes)
		return n, ok
	case kUsedBytes:
		// A spawn that is held uses memory, so none is no reading.
		n, ok := wirejson.Uint(v, maxMeasuredBytes)
		return n, ok && n > 0
	case kDisks:
		return readDisks(v)
	case kReport:
		r, err := locuspool.ReadReport(v)
		return r, err == nil
	case kHeld:
		return readHeld(v)
	case kAttestedVM:
		return readAttested(v)
	case kHost:
		host, isText := v.(string)
		return host, isText && ValidHost(host)
	case kHostReason:
		reason, isText := v.(string)
		return reason, isText && slices.Contains(hostReasons, reason)
	}
	return nil, false
}

// readAttested reads what an `attested` says of a VM: exactly its four members.
func readAttested(v any) (*AttestedVM, bool) {
	o, isObject := v.(map[string]any)
	incarnation, isText := o["disk_incarnation"].(string)
	checkpoint, isCount := wirejson.Uint(o["checkpoint_seq"], maxMeasuredBytes)
	id, isName := o["vm_id"].(string)
	signature, isSignature := o["signature"].(string)
	if !isObject || len(o) != 4 || !isText || !attested.Drawn(incarnation) || !isCount || !isName || !attested.Drawn(id) || !isSignature || !recipient.Signature(signature) {
		return nil, false
	}
	return &AttestedVM{Incarnation: incarnation, Checkpoint: checkpoint, ID: id, Signature: signature}, true
}

// readDisks reads a page's disks as the entries they are of, which ascend, each
// disk given once.
func readDisks(v any) ([]DiskEntry, bool) {
	list, isList := v.([]any)
	entries := []DiskEntry{}
	for _, item := range list {
		o, _ := item.(map[string]any)
		ids, hasIDs := o["homes"].([]any)
		if len(o) != 2 || !hasIDs {
			return nil, false
		}
		of, ok := readDiskEntry(map[string]any{"athanor": o["athanor"]})
		if n := len(entries); !ok || n > 0 && entries[n-1].Athanor >= of.Athanor {
			return nil, false
		}
		if len(ids) == 0 {
			entries = append(entries, of)
		}
		for i, id := range ids {
			e, ok := readDiskEntry(map[string]any{"athanor": o["athanor"], "home": id})
			if !ok || i > 0 && entries[len(entries)-1].Home >= e.Home {
				return nil, false
			}
			entries = append(entries, e)
		}
	}
	return entries, isList
}

// readHeld reads a `held` as Prima.LocusPool.read_held/1 does: exactly
// need, free, mine and others_bytes, each holding of mine exactly its kind
// and bytes and, where it has one, a subject, and the whole Valid.
func readHeld(v any) (*Held, bool) {
	o, isObject := v.(map[string]any)
	if !isObject || len(o) != 4 {
		return nil, false
	}
	var h Held
	var ok [3]bool
	h.Need, ok[0] = wirejson.Uint(o["need"], math.MaxUint64)
	h.Free, ok[1] = wirejson.Uint(o["free"], math.MaxUint64)
	h.Others, ok[2] = wirejson.Uint(o["others_bytes"], math.MaxUint64)
	mine, isList := o["mine"].([]any)
	if !ok[0] || !ok[1] || !ok[2] || !isList {
		return nil, false
	}
	h.Mine = []Holding{}
	for _, item := range mine {
		m, isObject := item.(map[string]any)
		if !isObject {
			return nil, false
		}
		kind, isKind := m["kind"].(string)
		bytes, isBytes := wirejson.Uint(m["bytes"], math.MaxUint64)
		subject, hasSubject := m["subject"]
		want := 2
		if hasSubject {
			want = 3
		}
		if !isKind || !isBytes || len(m) != want {
			return nil, false
		}
		holding := Holding{Kind: kind, Bytes: bytes}
		if hasSubject {
			// A subject given is never empty: an empty one is no id, where
			// a Holding's empty Subject is none given.
			text, isText := subject.(string)
			if !isText || text == "" {
				return nil, false
			}
			holding.Subject = text
		}
		h.Mine = append(h.Mine, holding)
	}
	return &h, h.Valid()
}

// Valid is whether h is a held Prima.LocusPool.read_held/1 reads, the one
// rule of a held every reader and writer of one holds it to: each count of
// bytes within a reading's bound (maxMeasuredBytes), each holding's kind
// one of counterKinds, and its subject, where it has one, of the id
// grammar; a computer's holding has none.
func (h Held) Valid() bool {
	if h.Need > maxMeasuredBytes || h.Free > maxMeasuredBytes || h.Others > maxMeasuredBytes {
		return false
	}
	for _, m := range h.Mine {
		if !slices.Contains(counterKinds, m.Kind) || m.Bytes > maxMeasuredBytes ||
			(m.Subject != "" && (m.Kind == KindComputer || !idPattern.MatchString(m.Subject))) {
			return false
		}
	}
	return true
}

// Wire is h as the keeper writes it and Prima.LocusPool.encode_held/1
// writes it: need, free, mine and others_bytes, a holding's subject only
// where it has one.
func (h Held) Wire() map[string]any {
	mine := make([]any, len(h.Mine))
	for i, m := range h.Mine {
		holding := map[string]any{"kind": m.Kind, "bytes": m.Bytes}
		if m.Subject != "" {
			holding["subject"] = m.Subject
		}
		mine[i] = holding
	}
	return map[string]any{"need": h.Need, "free": h.Free, "mine": mine, "others_bytes": h.Others}
}

// reply builds the reply of typ from its read members, refusing what
// Prima's reply/2 refuses of a whole reply.
func reply(typ string, read map[string]any) (any, error) {
	text := func(name string) string { s, _ := read[name].(string); return s }
	count := func(name string) int { n, _ := read[name].(int); return n }
	bytes := func(name string) uint64 { n, _ := read[name].(uint64); return n }
	switch typ {
	case TypePlaced:
		return NewPlaced(text("id"), bytes("memory_bytes")), nil
	case TypeAssigned:
		return NewAssigned(text("id")), nil
	case TypeSpawned:
		return NewSpawned(text("id"), text("spawn_id"), count("uid"), count("pid")), nil
	case TypeError:
		held, _ := read["held"].(*Held)
		code := text("code")
		_, named := read["id"]
		switch {
		case code == CodeNoMemory && (held == nil || !named):
			return nil, errReply
		case code != CodeNoMemory && held != nil:
			return nil, errReply
		}
		r := NewError(text("id"), text("spawn_id"), code)
		r.Held = held
		return r, nil
	case TypeGiveWay:
		return NewGiveWay(text("place")), nil
	case TypeHostRefused:
		return NewHostRefused(text("spawn_id"), RefusedHost{Host: text("host"), Reason: text("reason")}), nil
	case TypeExited:
		code, hasCode := read["code"].(int)
		signal, hasSignal := read["signal"].(string)
		if hasCode == hasSignal {
			return nil, errReply
		}
		var codeOf *int
		var signalOf, memory *string
		if hasCode {
			codeOf = &code
		} else {
			signalOf = &signal
		}
		if m, ok := read["memory"].(string); ok {
			memory = &m
		}
		r := NewExited(text("spawn_id"), codeOf, signalOf, memory)
		r.Retired, _ = read["retired"].(bool)
		return r, nil
	case TypeReleased:
		return NewReleased(text("spawn_id")), nil
	case TypeMeasured:
		lesser, _ := read["lesser"].(bool)
		whose := Whose{Kind: text("kind"), Athanor: text("athanor"), Subject: text("subject")}
		return NewMeasured(text("id"), whose, Reading{Bytes: bytes("bytes"), Lesser: lesser, CPUUs: bytes("cpu_us")}, bytes("age_ms")), nil
	case TypePool:
		return NewPoolReply(text("id"), text("pool"), count("size"), count("free"), count("quarantined")), nil
	case TypeHomeMade:
		return NewHomeMade(text("id"), count("uid")), nil
	case TypeHomeMeasured:
		return NewHomeMeasured(text("id"), bytes("bytes")), nil
	case TypeHomeRetired:
		return NewHomeRetired(text("id")), nil
	case TypeDisks:
		entries, _ := read["disks"].([]DiskEntry)
		more, _ := read["more"].(bool)
		if more && len(entries) == 0 {
			return nil, errReply
		}
		return NewDisks(text("id"), entries, more), nil
	case TypePacks:
		return NewPacksReply(text("id"), text("state")), nil
	case TypeDisk:
		return NewDiskReply(text("id"), text("state")), nil
	case TypeIdentified:
		return NewIdentified(text("id"), text("name"), text("tls_seed")), nil
	case TypeHomeKeyed:
		return NewHomeKeyed(text("id"), text("key")), nil
	case TypeVouched:
		return NewVouched(text("id"), text("name"), text("signature")), nil
	case TypeCertified:
		certificate, _ := macenvelope.DecodeURL(text("certificate"))
		return NewCertified(text("id"), certificate), nil
	case TypeAttested:
		vm, _ := read["vm"].(*AttestedVM)
		return NewAttested(text("id"), vm), nil
	case TypeReported:
		r, _ := read["report"].(locuspool.Report)
		return NewReported(text("id"), reportOf(r)), nil
	}
	return nil, errReply
}

// reportOf is a pool report as the keeper's reported reply carries it.
func reportOf(r locuspool.Report) Report {
	out := Report{Boot: r.Boot, Budget: r.Budget, Work: r.Work, Floor: r.Floor, Used: r.Used, Wall: r.Wall, Next: r.Next, Counters: []Counter{}}
	for _, c := range r.Counters {
		out.Counters = append(out.Counters, Counter{Rev: c.Rev, Day: c.Day, Athanor: c.Athanor, Kind: c.Kind, Subject: c.Subject,
			Bytes: c.Bytes, MiBMs: c.MibMs, MeasuredMs: c.MeasuredMs, CPUMs: c.CPUMs, PeakBytes: c.PeakBytes, Cap: c.Cap, Machine: c.Machine, Either: c.Either})
	}
	return out
}
