// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package locusbackends is the backends service's side of
// Prima.LocusBackends, the wire between CYFR's programs controller and the
// backends role: the keys and the header's check, the sealed environment
// opened, every control, session and close body read and every answer
// written, the refusals with their statuses, lifetimes, masking, and the
// pure rules a session is held to (its buffer, its stderr tail, its spawn
// and the keeper's refusals of it). Prima's module is the one definition;
// contracts/vectors/locus_backends.json holds this package to it. Signing a
// message and reading an answer are CYFR's: neither is here.
//
// The service key is held for the role's life, as Keys, and never shown:
// an owner's key is derived from it where a session message's or a
// close's header is verified, from the fields that header names. A header
// verifies before anything else is asked of it, so it must verify for an
// owner version the role does not hold: a close of a version replaced,
// released or lapsed, and the unknown_owner and stale_epoch refusals
// answered after the header. So the root cannot be dropped once the role
// has booted; the control and seal keys are derived from it once.
//
// A body is read as Prima reads it (wirejson): its bound first, then the
// version before the type, then exactly the type's members, then each
// member. A refusal is a code alone. An error names a member by its path,
// or a variable by its name, the names a body chose among them, and never
// a member's value. Lines, Buffer and Masker hold a session's output or an
// owner's credentials, and print as their names alone, as Keys does.
//
// A line is bounded as written and as answered (Lines), so no line a
// program writes reaches an answer writer's refusal: the writers' own
// bounds stay, the check of that invariant.
package locusbackends

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"regexp"
	"strings"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

const (
	// Version is the protocol every body and answer carries.
	Version = 10
	// Service is the service's name within the MAC domain.
	Service = "backends"
	// Label is the label every key derives over and every signature's
	// prefix.
	Label = macenvelope.Domain + "/" + Service
	// BootHeader carries the service's boot on every answer.
	BootHeader = "x-cyfr-boot"
	// WindowMs is how far a header's ts may be from the verifier's clock,
	// either side; at WindowMs it verifies.
	WindowMs = 30_000

	HealthRoute  = "/locus/v1/backends/health"
	ControlRoute = "/locus/v1/backends/control"
	SessionRoute = "/locus/v1/backends/session"
	CloseRoute   = "/locus/v1/backends/close"

	MaxControlBytes      = 1_048_576
	MaxLineBytes         = 1_048_576
	MaxChunkBytes        = 65_536
	MaxPtySize           = protocol.MaxPtySize
	MaxBufferBytes       = 8_388_608
	MaxBufferLines       = 65_536
	LineChargeBytes      = 32
	MaxSessionBytes      = 16_777_216
	MaxRecvWaitMs        = 30_000
	CloseWaitMs          = 17_000
	StopGraceMs          = 2_000
	RemoveDiskWaitMs     = 180_000
	MaxStatusOwners      = 64
	MaxStatusAnswerBytes = MaxControlBytes
	MaxPackPartBytes     = protocol.MaxPackPartBytes
	MaxPackSeq           = protocol.MaxPackSeq
	MaxPrograms          = 16
	MaxSessions          = 16
	MaxArgv              = 64
	MaxKeyBytes          = 128
	MaxCommandBytes      = 4_096
	MaxNonces            = 8_192
	NonceWindowMs        = WindowMs
	StderrTailBytes      = 65_536
	StderrTailSlackBytes = 4_096
	CrashWindowMs        = 600_000
	MaxCrashes           = 5
	MaxLeaseMs           = 60_000
	MaxIdleMs            = 86_400_000
	MaxEnvNames          = protocol.MaxEnv - 1
	TerminalType         = "xterm-256color"
	// MaxHealthBytes is the most bytes a health body is read in.
	MaxHealthBytes = 4096
	minMaskedBytes = 8
	maskMarker     = "[REDACTED]"
)

// RestartBackoffMs is the wait before a key's next process after its n-th
// crash within CrashWindowMs, n from 1; past its end, its last.
var RestartBackoffMs = []int{1_000, 2_000, 4_000, 8_000, 16_000}

// LiteralEnvNames are the variables whose value is a literal, not a
// credential: they alone are not masked.
var LiteralEnvNames = []string{"NODE_ENV", "LOG_LEVEL", "TZ", "LANG", "LC_ALL", "NO_COLOR", "DEBUG"}

// statuses are the HTTP status each refusal code is answered at.
var statuses = map[string]int{
	"unauthorized":      401,
	"stale_boot":        409,
	"stale_control":     409,
	"stale_epoch":       409,
	"conflict":          409,
	"lapsed":            409,
	"epoch_ahead":       409,
	"unknown_owner":     409,
	"unknown_program":   409,
	"unknown_session":   409,
	"lifetime_over":     409,
	"program_failed":    409,
	"home_over_cap":     409,
	"hosts_unresolved":  409,
	"packs_refused":     409,
	"packs_busy":        409,
	"replay":            409,
	"capacity":          409,
	"status_too_large":  409,
	"version":           409,
	"bad_request":       400,
	"too_many_owners":   400,
	"too_large":         413,
	"unavailable":       503,
	"guard_unavailable": 503,
	"nonce_cache_full":  503,
	"internal":          500,
}

// Status is the HTTP status code is answered at, and whether code is a
// refusal of this wire.
func Status(code string) (int, bool) {
	s, ok := statuses[code]
	return s, ok
}

// ————— keys —————

// Owner is one owner version: an athanor's server row at a generation and
// an epoch, the fields an owner's key and its sealed environment are
// bound to.
type Owner struct {
	Athanor, Server   string
	Generation, Epoch uint64
}

var ownerFields = []macenvelope.Field{
	{Name: "athanor", Type: macenvelope.String},
	{Name: "server", Type: macenvelope.String},
	{Name: "generation", Type: macenvelope.Integer},
	{Name: "epoch", Type: macenvelope.Integer},
}

var sealFields = append(append([]macenvelope.Field{}, ownerFields...), macenvelope.Field{Name: "boot", Type: macenvelope.String})

func (o Owner) message() macenvelope.Message {
	return macenvelope.Message{"athanor": o.Athanor, "server": o.Server, "generation": o.Generation, "epoch": o.Epoch}
}

// Keys are the service's keys: the root it is configured with, held for
// the role's life (the package comment says why), and the control and
// seal keys derived from it once. Every format of Keys shows none of them,
// and JSON refuses to write one.
type Keys struct {
	root, control, seal macenvelope.Key
}

// NewKeys are the keys of the service key root; the zero Key derives none.
func NewKeys(root macenvelope.Key) Keys {
	return Keys{root: root, control: macenvelope.Derive(root, Label+"/control"), seal: macenvelope.Derive(root, Label+"/seal")}
}

// Control is the key control messages are signed with.
func (k Keys) Control() macenvelope.Key { return k.control }

// Seal is the key a sync's environment is sealed with.
func (k Keys) Seal() macenvelope.Key { return k.seal }

// PoolKey is the key the pool route's requests are signed with for this
// service (locuspool.HeldPoolKey of the service key).
func (k Keys) PoolKey() macenvelope.Key { return locuspool.HeldPoolKey(Service, k.root) }

// Zero is whether k holds no key.
func (k Keys) Zero() bool { return k.root.Zero() }

// Owner is the key one owner version signs its session messages and its
// closes with, or the InvalidField of an owner whose field holds no value
// of its type.
func (k Keys) Owner(o Owner) (macenvelope.Key, error) {
	return macenvelope.DeriveFields(k.root, Label+"/owner", ownerFields, o.message())
}

func (Keys) String() string             { return "Keys(..)" }
func (Keys) GoString() string           { return "Keys(..)" }
func (Keys) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, "Keys(..)") }
func (Keys) MarshalJSON() ([]byte, error) {
	return nil, fmt.Errorf("locusbackends: keys are not written")
}

// ————— the header —————

var (
	invokeEnvelope = macenvelope.Envelope{Prefix: Label, Kind: "invoke", Fields: append(append([]macenvelope.Field{},
		ownerFields[0], ownerFields[1],
		macenvelope.Field{Name: "generation", Type: macenvelope.Integer, Header: "gen"},
		ownerFields[3]),
		macenvelope.Field{Name: "boot", Type: macenvelope.String},
		macenvelope.Field{Name: "ts", Type: macenvelope.Integer},
		macenvelope.Field{Name: "nonce", Type: macenvelope.String})}
	controlEnvelope = macenvelope.Envelope{Prefix: Label, Kind: "control", Fields: []macenvelope.Field{
		{Name: "generation", Type: macenvelope.Integer, Header: "gen"},
		{Name: "seq", Type: macenvelope.Integer},
		{Name: "cyfr_boot", Type: macenvelope.String},
		{Name: "boot", Type: macenvelope.String},
		{Name: "ts", Type: macenvelope.Integer},
	}}
)

// Invoke is a verified session message's or close's header: its owner
// version, the service boot it names, its instant and its nonce.
type Invoke struct {
	Owner
	Boot  string
	Ts    uint64
	Nonce string
}

// Control is a verified control message's header.
type Control struct {
	Generation, Seq uint64
	CyfrBoot, Boot  string
	Ts              uint64
}

// The reasons a header is refused, in the order Prima checks them: a
// version token other than v1, a header that does not parse (or names an
// owner no key derives for), a ts further than WindowMs from now, and a
// MAC that is not the key's.
const (
	UnknownVersion = "unknown_version"
	Malformed      = "malformed"
	OutsideWindow  = "outside_window"
	BadMAC         = "bad_mac"
)

func reason(err error) string {
	switch err {
	case macenvelope.ErrUnknownVersion:
		return UnknownVersion
	case macenvelope.ErrOutsideWindow:
		return OutsideWindow
	case macenvelope.ErrBadMAC:
		return BadMAC
	default:
		return Malformed
	}
}

// VerifyControl verifies a control message's x-cyfr-auth header under the
// control key at now (Unix ms), before the body is read: its fields and
// the body hash it names, or the reason it is refused. Keys holding no
// key verify nothing.
func (k Keys) VerifyControl(header string, now int64) (Control, string, string) {
	p, err := controlEnvelope.VerifyAt(k.control, header, now, WindowMs)
	if err != nil {
		return Control{}, "", reason(err)
	}
	m := p.Message
	return Control{Generation: m["generation"].(uint64), Seq: m["seq"].(uint64), CyfrBoot: m["cyfr_boot"].(string), Boot: m["boot"].(string), Ts: m["ts"].(uint64)}, p.BodyHash, ""
}

// VerifyInvoke verifies a session message's or a close's header under the
// key of the owner version it names, derived here, at now: its fields and
// the body hash it names, or the reason it is refused.
func (k Keys) VerifyInvoke(header string, now int64) (Invoke, string, string) {
	p, err := invokeEnvelope.Parse(header)
	if err != nil {
		return Invoke{}, "", reason(err)
	}
	m := p.Message
	if d := int64(m["ts"].(uint64)) - now; d < -WindowMs || d > WindowMs {
		return Invoke{}, "", OutsideWindow
	}
	o := Owner{Athanor: m["athanor"].(string), Server: m["server"].(string), Generation: m["generation"].(uint64), Epoch: m["epoch"].(uint64)}
	// A parsed header's fields are valid field values, so its owner
	// derives; one that would not is malformed, as Prima's.
	key, err := k.Owner(o)
	if err != nil {
		return Invoke{}, "", Malformed
	}
	if !invokeEnvelope.VerifyHeader(key, m, p.BodyHash, p.MAC) {
		return Invoke{}, "", BadMAC
	}
	return Invoke{Owner: o, Boot: m["boot"].(string), Ts: m["ts"].(uint64), Nonce: m["nonce"].(string)}, p.BodyHash, ""
}

// VerifyBody is whether body is the one a verified header named; another
// is refused unauthorized, as a header's bad_mac.
func VerifyBody(bodyHash string, body []byte) bool {
	return macenvelope.VerifyBody(bodyHash, body)
}

// ————— the seal —————

// Open opens a sync's sealed environment for its owner version and the
// service's boot, or refuses one sealed to any other.
func (k Keys) Open(o Owner, boot, sealed string) ([]byte, error) {
	m := o.message()
	m["boot"] = boot
	return macenvelope.Open(k.seal, Label+"/seal", sealFields, m, sealed)
}

// ————— lifetimes and ids —————

var (
	lifetimeText = regexp.MustCompile(`^lt_[0-9a-f]{32}_[0-9a-f]{32}$`)
	sessionText  = regexp.MustCompile(`^ss_[0-9a-f]{32}$`)
)

// Lifetime is whether text reads as a lifetime's.
func Lifetime(text string) bool { return lifetimeText.MatchString(text) }

// LifetimeOf is whether lifetime was minted for the service's boot: its
// tag is the first 32 hexadecimal digits of the SHA-256 of that boot.
func LifetimeOf(lifetime, boot string) bool {
	sum := sha256.Sum256([]byte(boot))
	return strings.HasPrefix(lifetime, "lt_"+hex.EncodeToString(sum[:])[:32]+"_")
}

// SessionID is whether text reads as a session's id.
func SessionID(text string) bool { return sessionText.MatchString(text) }
