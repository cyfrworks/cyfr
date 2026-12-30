// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package locusstream is the one stream between a home and the runtime of
// its Locus in Go, cyfr-locus/5: a home's hello and what it comes to, the
// frames either end writes and reads, and what one end holds the other to
// (Ledger). crates/prima's locus/stream.rs is the same wire in Rust, and
// contracts/vectors/locus_stream.json holds the two to one another. Nothing
// here reads a socket or a clock (package stream does).
//
// The home dials, over TLS 1.3 with ALPN. Its first frame is its hello,
// under the home's worker key and for that one connection, whose exported
// bytes are in what its MAC covers. A frame is a length, a kind, the
// exchange it is of (0 for the connection itself) and a payload: a control
// document in its canonical form, or bytes.
package locusstream

import (
	"encoding/binary"
	"encoding/hex"
	"errors"
	"math"
	"regexp"
	"strconv"

	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
)

const (
	// Version is the version a hello names, which ALPN names too.
	Version = 5
	// ALPN is the protocol both ends name as they begin TLS.
	ALPN = "cyfr-locus/5"
	// Exporter is the label both ends draw a connection's own 32 bytes by,
	// with no context.
	Exporter = "EXPORTER-cyfr-locus/5"
	// ExporterBytes is how many bytes are drawn by it.
	ExporterBytes = 32

	helloLabel = "cyfr-locus/v1/runtime/hello"
)

const (
	// HeadBytes are the bytes before every payload: four of the length of
	// all that follows them, one of the kind and four of the exchange.
	HeadBytes = 9
	// counted is what the length counts besides the payload.
	counted = HeadBytes - 4
	// MaxControlBytes and MaxDataBytes are the most a payload of either
	// kind spans.
	MaxControlBytes = 64 * 1024
	MaxDataBytes    = 32 * 1024
	// ExchangeFirst is how many bytes either end may send in one exchange
	// before the other has taken any, ExchangeCredit the most it ever may,
	// and ConnectionCredit the most in all of them. Credit is given back as
	// what came is taken, so that no end holds more than the last that nobody
	// took.
	ExchangeFirst    = 2 * 1024
	ExchangeCredit   = 256 * 1024
	ConnectionCredit = 4 * 1024 * 1024
	// ConnectionOwed is how much of the connection's credit an end keeps back
	// before it gives it all back at once, in a frame.
	ConnectionOwed = ConnectionCredit / 8
	// Spare is what an end may lend exchanges beyond their first: what of the
	// connection's is left once each that may be open, of either end's, has
	// its own.
	Spare = ConnectionCredit - ConnectionOwed - 2*MaxExchanges*ExchangeFirst
	// MaxExchanges is how many exchanges of one end's may be open at once,
	// and ReservedExchanges how many of Locus's are for Reserved alone.
	MaxExchanges      = 512
	ReservedExchanges = 128
	// MaxWelcomed is how many of the attempts it holds a welcome names at
	// the most.
	MaxWelcomed = 512
)

const (
	// PingEveryMs is how often each end says something at the least,
	// SilentForMs how long the home hears nothing before it dials again,
	// and EndsAfterMs how long Locus does before it ends what the home
	// runs: no longer than the home's own lease of its file lasts.
	PingEveryMs = 5_000
	SilentForMs = 10_000
	EndsAfterMs = 15_000
	// GreetedWithinMs is how long a connection may take to be made, and its
	// hello to be answered.
	GreetedWithinMs = 5_000
	// AgainAfterLeastMs and AgainAfterMostMs bound how long the home waits
	// before it dials again.
	AgainAfterLeastMs = 100
	AgainAfterMostMs  = 5_000
)

// reserved are the calls that Locus's last ReservedExchanges are kept for:
// what a run is held by, begins and ends with, which no guest starts.
var reserved = map[string]bool{
	"attach": true, "renew": true, "complete": true, "fail": true, "release_child": true,
	"runner_exited": true, "report_events": true,
}

// Reserved is whether an exchange that asks for op may be one of the
// reserved.
func Reserved(op string) bool { return reserved[op] }

// End is one end of the stream.
type End int

const (
	Home End = iota
	Locus
)

func (e End) other() End { return 1 - e }

// first is the first exchange e opens. Each after it is two on.
func (e End) first() uint32 { return uint32(e) + 1 }

// endOf is whose an exchange of this number is.
func endOf(exchange uint32) End {
	if exchange%2 == 0 {
		return Locus
	}
	return Home
}

// The reasons a stream is over. Whoever meets one closes the connection.
var (
	// ErrLength is a payload longer than one of its kind may be, or none.
	ErrLength      = errors.New("length")
	ErrUnknownKind = errors.New("unknown_kind")
	// ErrMalformed is no document of this wire, or one in another form than
	// its canonical.
	ErrMalformed = errors.New("malformed")
	// ErrOutOfOrder is a frame that has no place here.
	ErrOutOfOrder = errors.New("out_of_order")
	// ErrPastCredit is data past the credit its sender had, or credit past
	// the most there is.
	ErrPastCredit = errors.New("past_credit")
	// ErrPastLength is more bytes than were declared.
	ErrPastLength = errors.New("past_length")
	ErrTooMany    = errors.New("too_many")
)

// Hello is the first frame of a connection, the home's.
type Hello struct {
	V    uint64
	Home string
	// Activation is which opening of the home it is, and Generation which
	// it is in their order.
	Activation string
	Generation uint64
	MAC        string
}

var homeID = regexp.MustCompile(`\A[a-z2-7]{16}\z`)

// HomeID is whether id is a home's.
func HomeID(id string) bool { return homeID.MatchString(id) }

// Sign is the hello of this opening under worker, the worker key of the
// service it is said to, for the connection exporter is of alone.
func Sign(worker macenvelope.Key, home, activation string, generation uint64, exporter [ExporterBytes]byte) (Hello, error) {
	h := Hello{V: Version, Home: home, Activation: activation, Generation: generation}
	mac, err := macenvelope.Tag(worker, helloLabel, helloFields, h.message(exporter))
	h.MAC = mac
	return h, err
}

// IsOf is whether whoever said h has worker, and said it on the connection
// exporter is of.
func (h Hello) IsOf(worker macenvelope.Key, exporter [ExporterBytes]byte) bool {
	return macenvelope.VerifyTag(worker, helloLabel, helloFields, h.message(exporter), h.MAC)
}

var helloFields = []macenvelope.Field{
	{Name: "home", Type: macenvelope.String}, {Name: "activation", Type: macenvelope.String},
	{Name: "generation", Type: macenvelope.Integer}, {Name: "exporter", Type: macenvelope.String},
}

func (h Hello) message(exporter [ExporterBytes]byte) macenvelope.Message {
	return macenvelope.Message{"home": h.Home, "activation": h.Activation, "generation": h.Generation,
		"exporter": hex.EncodeToString(exporter[:])}
}

// Welcome is Locus's answer to a hello it takes.
type Welcome struct {
	Service string
	// Boot is the service's own start, which every assignment names.
	Boot string
	// Attempts are the attempts of this opening it holds, MaxWelcomed of
	// them at the most.
	Attempts []string
}

// Unwelcome is why Locus does not take a hello. It says so and closes the
// connection.
type Unwelcome string

const (
	UnknownVersion Unwelcome = "unknown_version"
	// UnknownHome is a home Locus has not, or no more.
	UnknownHome Unwelcome = "unknown_home"
	BadMAC      Unwelcome = "bad_mac"
	// StaleGeneration is a home of which a later opening was here.
	StaleGeneration Unwelcome = "stale_generation"
	// MemberMismatch is a home of which another opening of the same
	// generation is.
	MemberMismatch Unwelcome = "member_mismatch"
)

func unwelcomes() []Unwelcome {
	return []Unwelcome{UnknownVersion, UnknownHome, BadMAC, StaleGeneration, MemberMismatch}
}

// Opening is which opening of a home a hello is of.
type Opening struct {
	Generation uint64
	Activation string
}

// Fenced is what a hello that verifies comes to.
type Fenced struct {
	// TakesOver is a welcome once everything of the opening before it has
	// ended.
	TakesOver bool
	// Refused is why it is not taken, "" for a welcome: the first of a home,
	// or the same opening once more, whose stream before this one is over.
	Refused Unwelcome
}

// Fence is what a hello of the opening next comes to, where held was
// welcomed before it, nil for none.
func Fence(held *Opening, next Opening) Fenced {
	switch {
	case held == nil:
		return Fenced{}
	case next.Generation < held.Generation:
		return Fenced{Refused: StaleGeneration}
	case next.Generation > held.Generation:
		return Fenced{TakesOver: true}
	case next.Activation == held.Activation:
		return Fenced{}
	}
	return Fenced{Refused: MemberMismatch}
}

// Open is what an exchange asks for.
type Open struct {
	Op string
	// Bytes is how long what is asked is, which follows as data.
	Bytes uint64
	// Header is under which keys of its attempt's a runner's call is made,
	// "" for the service's own and for the home's, which have none.
	Header string
}

// Answer is how an exchange is answered.
type Answer struct {
	Status uint16
	// Bytes is how long the answer is, which follows as data, nil for one
	// that goes on until its end.
	Bytes *uint64
}

// Counted is n as an answer's length.
func Counted(n int) *uint64 {
	c := uint64(n)
	return &c
}

// Control is what a control frame says: exactly one of these.
type Control struct {
	Hello   *Hello
	Welcome *Welcome
	Refused Unwelcome
	Ping    bool
	// Credit is how much more may be sent, in this exchange or in all.
	Credit *uint64
	Open   *Open
	Answer *Answer
	// End is that an answer of no declared length is over.
	End bool
	// Cancel is, by who opened the exchange, that it waits for no answer;
	// by the other, that none is coming, and nobody can say what became of
	// what was asked.
	Cancel bool
}

// Frame is one frame: what a control frame says, or a data frame's bytes.
type Frame struct {
	Exchange uint32
	Says     *Control
	Data     []byte
}

// String is its exchange and what kind it is, and never what it carries.
func (f Frame) String() string {
	if f.Says != nil {
		return "a control frame of exchange " + strconv.FormatUint(uint64(f.Exchange), 10)
	}
	return strconv.Itoa(len(f.Data)) + " bytes of exchange " + strconv.FormatUint(uint64(f.Exchange), 10)
}

const (
	control = 'c'
	data    = 'd'
)

// Head is what the bytes before a payload say.
type Head struct {
	isData   bool
	exchange uint32
	// Bytes is how many bytes of payload follow.
	Bytes int
}

// ReadHead reads a frame's first bytes, or refuses the frame by them alone,
// before any room is made for what follows.
func ReadHead(head [HeadBytes]byte) (Head, error) {
	most := MaxControlBytes
	switch head[4] {
	case control:
	case data:
		most = MaxDataBytes
	default:
		return Head{}, ErrUnknownKind
	}
	n := binary.BigEndian.Uint32(head[:4])
	if n < counted+1 || n > uint32(counted+most) {
		return Head{}, ErrLength
	}
	return Head{isData: head[4] == data, exchange: binary.BigEndian.Uint32(head[5:]), Bytes: int(n) - counted}, nil
}

// ReadFrame is the frame head begins, whose payload is payload, which the
// frame keeps.
func ReadFrame(head Head, payload []byte) (Frame, error) {
	switch {
	case len(payload) != head.Bytes:
		return Frame{}, ErrLength
	case head.isData && head.exchange == 0:
		return Frame{}, ErrOutOfOrder
	case head.isData:
		return Frame{Exchange: head.exchange, Data: payload}, nil
	}
	says, err := decode(payload)
	if err != nil {
		return Frame{}, err
	}
	if !says.isOf(head.exchange) {
		return Frame{}, ErrOutOfOrder
	}
	return Frame{Exchange: head.exchange, Says: &says}, nil
}

// Write is the frame as it crosses.
func (f Frame) Write() ([]byte, error) {
	kind, most, payload := byte(data), MaxDataBytes, f.Data
	if f.Says != nil {
		text, err := f.Says.encode()
		if err != nil {
			return nil, err
		}
		kind, most, payload = control, MaxControlBytes, text
	}
	if len(payload) < 1 || len(payload) > most {
		return nil, ErrLength
	}
	out := make([]byte, HeadBytes, HeadBytes+len(payload))
	binary.BigEndian.PutUint32(out, uint32(counted+len(payload)))
	out[4] = kind
	binary.BigEndian.PutUint32(out[5:], f.Exchange)
	return append(out, payload...), nil
}

// isOf is whether it is said of the connection, of an exchange, or of
// either, as exchange is.
func (c Control) isOf(exchange uint32) bool {
	switch {
	case c.Credit != nil:
		return true
	case c.Hello != nil, c.Welcome != nil, c.Refused != "", c.Ping:
		return exchange == 0
	}
	return exchange != 0
}

// encode is c in its canonical form (RFC 8785): each object's members by
// name, and nothing between them.
func (c Control) encode() ([]byte, error) {
	var name string
	var value any = map[string]any{}
	switch {
	case c.Hello != nil:
		name = "hello"
		value = map[string]any{"v": c.Hello.V, "home": c.Hello.Home, "activation": c.Hello.Activation,
			"generation": c.Hello.Generation, "mac": c.Hello.MAC}
	case c.Welcome != nil:
		name = "welcome"
		attempts := c.Welcome.Attempts
		if attempts == nil {
			attempts = []string{}
		}
		value = map[string]any{"service": c.Welcome.Service, "boot": c.Welcome.Boot, "attempts": attempts}
	case c.Refused != "":
		name, value = "refused", map[string]any{"why": string(c.Refused)}
	case c.Ping:
		name = "ping"
	case c.Credit != nil:
		name, value = "credit", map[string]any{"bytes": *c.Credit}
	case c.Open != nil:
		o := map[string]any{"op": c.Open.Op, "bytes": c.Open.Bytes}
		if c.Open.Header != "" {
			o["header"] = c.Open.Header
		}
		name, value = "open", o
	case c.Answer != nil:
		a := map[string]any{"status": uint64(c.Answer.Status)}
		if c.Answer.Bytes != nil {
			a["bytes"] = *c.Answer.Bytes
		}
		name, value = "answer", a
	case c.End:
		name = "end"
	case c.Cancel:
		name = "cancel"
	default:
		return nil, ErrMalformed
	}
	out, err := wirejson.Canonical(map[string]any{name: value})
	if err != nil {
		return nil, ErrMalformed
	}
	return out, nil
}

// maxValues is the most values a control document has, a welcome's attempts among them.
const maxValues = 2 * MaxWelcomed

// decode reads a control document, which is canonical or no document of
// this wire: a member twice, one more, one left out, another order or a
// space between are each refused.
func decode(payload []byte) (Control, error) {
	v, err := wirejson.ReadWithin(payload, maxValues)
	o, isObject := v.(map[string]any)
	if err != nil || !isObject || len(o) != 1 {
		return Control{}, ErrMalformed
	}
	var c Control
	for name, value := range o {
		members, isObject := value.(map[string]any)
		if !isObject {
			return Control{}, ErrMalformed
		}
		r := reader{members: members}
		switch name {
		case "hello":
			c.Hello = &Hello{V: r.whole("v"), Home: r.text("home"), Activation: r.text("activation"),
				Generation: r.whole("generation"), MAC: r.text("mac")}
			r.bad = r.bad || !HomeID(c.Hello.Home)
		case "welcome":
			c.Welcome = &Welcome{Service: r.text("service"), Boot: r.text("boot"), Attempts: r.texts("attempts")}
		case "refused":
			c.Refused = Unwelcome(r.text("why"))
			known := false
			for _, why := range unwelcomes() {
				known = known || why == c.Refused
			}
			r.bad = r.bad || !known
		case "ping":
			c.Ping = true
		case "credit":
			n := r.whole("bytes")
			c.Credit = &n
		case "open":
			c.Open = &Open{Op: r.text("op"), Bytes: r.whole("bytes")}
			if _, has := members["header"]; has {
				c.Open.Header = r.text("header")
				r.bad = r.bad || c.Open.Header == ""
			}
		case "answer":
			c.Answer = &Answer{}
			if status := r.whole("status"); status > math.MaxUint16 {
				r.bad = true
			} else {
				c.Answer.Status = uint16(status)
			}
			if _, has := members["bytes"]; has {
				n := r.whole("bytes")
				c.Answer.Bytes = &n
			}
		case "end":
			c.End = true
		case "cancel":
			c.Cancel = true
		default:
			return Control{}, ErrMalformed
		}
		if r.bad || r.read != len(members) {
			return Control{}, ErrMalformed
		}
	}
	if again, err := c.encode(); err != nil || string(again) != string(payload) {
		return Control{}, ErrMalformed
	}
	return c, nil
}

// reader reads an object's members, each once, and bad is that one was not
// there or of another kind.
type reader struct {
	members map[string]any
	read    int
	bad     bool
}

func (r *reader) text(name string) string {
	s, ok := r.members[name].(string)
	r.read, r.bad = r.read+1, r.bad || !ok
	return s
}

func (r *reader) whole(name string) uint64 {
	n, ok := wirejson.Uint(r.members[name], wirejson.MaxSafeInteger)
	r.read, r.bad = r.read+1, r.bad || !ok
	return n
}

func (r *reader) texts(name string) []string {
	list, ok := r.members[name].([]any)
	r.read, r.bad = r.read+1, r.bad || !ok
	out := make([]string, 0, len(list))
	for _, item := range list {
		s, isText := item.(string)
		r.bad = r.bad || !isText
		out = append(out, s)
	}
	return out
}
