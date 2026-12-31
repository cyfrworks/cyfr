// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusstream

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"math/rand/v2"
	"reflect"
	"slices"
	"testing"

	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

const vectors = "locus_stream.json"

func unhex(t testing.TB, text string) []byte {
	t.Helper()
	b, err := hex.DecodeString(text)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestTheStreamsFiguresAreTheVectors(t *testing.T) {
	var v struct {
		Version       uint64            `json:"version"`
		ALPN          string            `json:"alpn"`
		ExporterLabel string            `json:"exporter_label"`
		Label         string            `json:"label"`
		Bounds        map[string]uint64 `json:"bounds"`
		TimersMs      map[string]uint64 `json:"timers_ms"`
		LocusAsks     []string          `json:"locus_asks"`
		Reserved      []string          `json:"reserved"`
	}
	wiretest.Load(t, vectors, &v)
	if v.Version != Version || v.ALPN != ALPN || v.ExporterLabel != Exporter || v.Label != helloLabel {
		t.Errorf("%d %s %s %s", v.Version, v.ALPN, v.ExporterLabel, v.Label)
	}
	bounds := map[string]uint64{
		"head_bytes": HeadBytes, "max_control_bytes": MaxControlBytes, "max_data_bytes": MaxDataBytes,
		"exchange_first": ExchangeFirst, "exchange_credit": ExchangeCredit, "connection_credit": ConnectionCredit,
		"max_exchanges": MaxExchanges, "reserved_exchanges": ReservedExchanges, "max_welcomed": MaxWelcomed,
	}
	if !reflect.DeepEqual(v.Bounds, bounds) {
		t.Errorf("the bounds are %v, not %v", bounds, v.Bounds)
	}
	timers := map[string]uint64{
		"ping_every": PingEveryMs, "silent_for": SilentForMs, "ends_after": EndsAfterMs, "greeted_within": GreetedWithinMs,
		"again_after_least": AgainAfterLeastMs, "again_after_most": AgainAfterMostMs,
	}
	if !reflect.DeepEqual(v.TimersMs, timers) {
		t.Errorf("the timers are %v, not %v", timers, v.TimersMs)
	}
	var asks []string
	for op := range hostapi.Retries() {
		asks = append(asks, op)
	}
	slices.Sort(asks)
	slices.Sort(v.LocusAsks)
	if !slices.Equal(asks, v.LocusAsks) {
		t.Errorf("Locus asks a home for %v, not %v", asks, v.LocusAsks)
	}
	kept := 0
	for _, op := range asks {
		if Reserved(op) != slices.Contains(v.Reserved, op) {
			t.Errorf("%s reserved: %v", op, Reserved(op))
		}
		if Reserved(op) {
			kept++
		}
	}
	if kept != len(v.Reserved) || kept != len(reserved) {
		t.Errorf("%d of %v are reserved", kept, v.Reserved)
	}
}

type said struct {
	Why         string `json:"why"`
	Home        string `json:"home"`
	Activation  string `json:"activation"`
	Generation  uint64 `json:"generation"`
	ExporterHex string `json:"exporter_hex"`
	MAC         string `json:"mac"`
}

func (s said) read(t testing.TB) (Hello, [ExporterBytes]byte) {
	return Hello{V: Version, Home: s.Home, Activation: s.Activation, Generation: s.Generation, MAC: s.MAC},
		[ExporterBytes]byte(unhex(t, s.ExporterHex))
}

func TestAHelloIsUnderTheHomesKeyForItsConnectionAlone(t *testing.T) {
	var v struct {
		WorkerHex string `json:"worker_hex"`
		Hello     struct {
			said
			Signed string `json:"signed"`
		} `json:"hello"`
		Unverified []said `json:"hellos_unverified"`
	}
	wiretest.Load(t, vectors, &v)
	worker, ok := macenvelope.KeyFromBytes(unhex(t, v.WorkerHex))
	if !ok {
		t.Fatal("no worker key")
	}
	want, exporter := v.Hello.read(t)
	h, err := Sign(worker, want.Home, want.Activation, want.Generation, exporter)
	if err != nil || h != want {
		t.Errorf("signed %+v (%v), not %+v", h, err, want)
	}
	if !want.IsOf(worker, exporter) || want.IsOf(macenvelope.Key{}, exporter) {
		t.Error("the hello is of its key and of no other")
	}
	if len(v.Unverified) < 8 {
		t.Fatalf("%d hellos that do not verify", len(v.Unverified))
	}
	for _, c := range v.Unverified {
		if h, exporter := c.read(t); h.IsOf(worker, exporter) {
			t.Errorf("%s verifies", c.Why)
		}
	}
}

func TestWhatAHelloComesTo(t *testing.T) {
	type opening struct {
		Generation uint64 `json:"generation"`
		Activation string `json:"activation"`
	}
	var v struct {
		Fences []struct {
			Why     string   `json:"why"`
			Held    *opening `json:"held" wire:"null"`
			Hello   opening  `json:"hello"`
			ComesTo string   `json:"comes_to"`
		} `json:"fences"`
	}
	wiretest.Load(t, vectors, &v)
	met := map[string]bool{}
	for _, c := range v.Fences {
		var held *Opening
		if c.Held != nil {
			held = &Opening{Generation: c.Held.Generation, Activation: c.Held.Activation}
		}
		f := Fence(held, Opening{Generation: c.Hello.Generation, Activation: c.Hello.Activation})
		got := "welcome"
		switch {
		case f.Refused != "":
			got = string(f.Refused)
		case f.TakesOver:
			got = "takes_over"
		}
		met[got] = true
		if got != c.ComesTo {
			t.Errorf("%s comes to %s, not %s", c.Why, got, c.ComesTo)
		}
	}
	if len(met) != 4 {
		t.Errorf("the fences come to %v", met)
	}
}

// controlOf is the document a vector gives, through encoding/json's own
// spelling of it, which is canonical for these.
func controlOf(t testing.TB, raw json.RawMessage) *Control {
	t.Helper()
	value, err := wirejson.Read(raw)
	if err != nil {
		t.Fatal(err)
	}
	text, err := wirejson.Canonical(value)
	if err != nil {
		t.Fatal(err)
	}
	c, err := decode(text)
	if err != nil {
		t.Fatalf("%s: %v", raw, err)
	}
	return &c
}

func readWhole(b []byte) (Frame, error) {
	head, err := ReadHead([HeadBytes]byte(b))
	if err != nil {
		return Frame{}, err
	}
	return ReadFrame(head, b[HeadBytes:])
}

func TestEachFrameCrossesByteForByte(t *testing.T) {
	var v struct {
		Frames []struct {
			Why      string          `json:"why"`
			From     string          `json:"from"`
			Exchange uint32          `json:"exchange"`
			Control  json.RawMessage `json:"control" wire:"optional"`
			DataHex  *string         `json:"data_hex"`
			FrameHex string          `json:"frame_hex"`
		} `json:"frames"`
		Refused []struct {
			Why      string `json:"why"`
			FrameHex string `json:"frame_hex"`
			Error    string `json:"error"`
		} `json:"frames_refused"`
	}
	wiretest.Load(t, vectors, &v)
	refusals := map[Unwelcome]bool{}
	for _, c := range v.Frames {
		f := Frame{Exchange: c.Exchange}
		if c.DataHex != nil {
			f.Data = unhex(t, *c.DataHex)
		} else {
			f.Says = controlOf(t, c.Control)
			if f.Says.Refused != "" {
				refusals[f.Says.Refused] = true
			}
		}
		written, err := f.Write()
		if err != nil || hex.EncodeToString(written) != c.FrameHex {
			t.Errorf("%s is written %x (%v), not %s", c.Why, written, err, c.FrameHex)
		}
		if read, err := readWhole(unhex(t, c.FrameHex)); err != nil || !reflect.DeepEqual(read, f) {
			t.Errorf("%s reads as %+v (%v)", c.Why, read, err)
		}
	}
	for _, why := range unwelcomes() {
		if !refusals[why] {
			t.Errorf("no vector refuses a hello as %s", why)
		}
	}
	if len(refusals) != len(unwelcomes()) || len(v.Refused) < 25 {
		t.Errorf("%d refusals of a hello, %d refused frames", len(refusals), len(v.Refused))
	}
	for _, c := range v.Refused {
		if _, err := readWhole(unhex(t, c.FrameHex)); err == nil || err.Error() != c.Error {
			t.Errorf("%s: %v, not %s", c.Why, err, c.Error)
		}
	}
}

func endNamed(t testing.TB, name string) End {
	switch name {
	case "home":
		return Home
	case "locus":
		return Locus
	}
	t.Fatalf("no end: %s", name)
	return 0
}

func TestEachStreamIsHeldToByBothEnds(t *testing.T) {
	type row struct {
		From      string          `json:"from"`
		Exchange  uint32          `json:"exchange" wire:"optional"`
		Control   json.RawMessage `json:"control" wire:"optional"`
		DataBytes *int            `json:"data_bytes"`
		Times     *int            `json:"times"`
		Opens     *int            `json:"opens"`
		First     *uint32         `json:"first"`
		Op        *string         `json:"op"`
	}
	var v struct {
		Streams []struct {
			Name    string    `json:"name"`
			Why     string    `json:"why"`
			Frames  []row     `json:"frames"`
			Refused *string   `json:"refused" wire:"null"`
			Open    *[]uint32 `json:"open" wire:"null"`
		} `json:"streams"`
	}
	wiretest.Load(t, vectors, &v)
	type sent struct {
		by End
		f  Frame
	}
	refused := 0
	for _, c := range v.Streams {
		var all []sent
		for _, r := range c.Frames {
			by := endNamed(t, r.From)
			switch {
			case r.Opens != nil:
				for i := range *r.Opens {
					all = append(all, sent{by, Frame{Exchange: *r.First + 2*uint32(i), Says: &Control{Open: &Open{Op: *r.Op}}}})
				}
			case r.DataBytes != nil:
				times := 1
				if r.Times != nil {
					times = *r.Times
				}
				for range times {
					all = append(all, sent{by, Frame{Exchange: r.Exchange, Data: make([]byte, *r.DataBytes)}})
				}
			default:
				all = append(all, sent{by, Frame{Exchange: r.Exchange, Says: controlOf(t, r.Control)}})
			}
		}
		ends := [2]*Ledger{NewLedger(Home), NewLedger(Locus)}
		for i, s := range all {
			_, took := ends[s.by.other()].Takes(s.f)
			sends := ends[s.by].Sends(s.f)
			want := ""
			if c.Refused != nil && i == len(all)-1 {
				want = *c.Refused
				refused++
			}
			for what, err := range map[string]error{"as it is taken": took, "as it is sent": sends} {
				if got := name(err); got != want {
					t.Errorf("%s: frame %d %s: %q, not %q", c.Name, i, what, got, want)
				}
			}
		}
		if c.Open == nil {
			continue
		}
		for _, l := range ends {
			if open := l.Open(); !slices.Equal(open, *c.Open) {
				t.Errorf("%s leaves %v open, not %v", c.Name, open, *c.Open)
			}
			if l.Count(Home)+l.Count(Locus) != len(*c.Open) {
				t.Errorf("%s counts %d and %d", c.Name, l.Count(Home), l.Count(Locus))
			}
		}
	}
	if refused < 18 {
		t.Errorf("%d streams are refused", refused)
	}
}

func name(err error) string {
	if err == nil {
		return ""
	}
	return err.Error()
}

// Any bytes are a frame, which is written again as they were, or are
// refused by one of the reasons.
func FuzzFrame(f *testing.F) {
	hello, _ := Frame{Says: &Control{Hello: &Hello{V: 5, Home: "abcdefghijklmnop", Activation: "a", Generation: 1, MAC: "m"}}}.Write()
	f.Add(hello)
	f.Add([]byte{0, 0, 0, 6, 'd', 0, 0, 0, 1, 'x'})
	f.Add([]byte("\x00\x00\x00\x14c\x00\x00\x00\x00{\"credit\":{\"bytes\":1}}"))
	reasons := []error{ErrLength, ErrUnknownKind, ErrMalformed, ErrOutOfOrder}
	f.Fuzz(func(t *testing.T, b []byte) {
		if len(b) < HeadBytes {
			return
		}
		read, err := readWhole(b)
		if err != nil {
			if !slices.ContainsFunc(reasons, func(r error) bool { return errors.Is(err, r) }) {
				t.Fatalf("refused as %v", err)
			}
			return
		}
		if again, err := read.Write(); err != nil || string(again) != string(b) {
			t.Fatalf("%x reads, and is written %x (%v)", b, again, err)
		}
	})
}

// Two ends that send whatever their own ledger lets them, in any order and
// however late each frame arrives, are never refused by one another, and
// neither ever has more on its way than the credit it was given.
func TestWhatOneLedgerLetsGoTheOtherTakes(t *testing.T) {
	for seed := range uint64(60) {
		r := rand.New(rand.NewPCG(seed, 1))
		ends := [2]*Ledger{NewLedger(Home), NewLedger(Locus)}
		// What each end sent that has not arrived, and what each has still to
		// give back of what it took: in all, and by exchange.
		var way [2][]Frame
		var owed [2]uint64
		owes := [2]map[uint32]uint64{{}, {}}
		send := func(by End, f Frame) {
			if err := ends[by].Sends(f); err != nil {
				t.Fatalf("seed %d: %v may not send %v: %v", seed, by, f, err)
			}
			way[by] = append(way[by], f)
		}
		for range 4000 {
			by := End(r.IntN(2))
			l := ends[by]
			open := l.Open()
			pick := uint32(0)
			if len(open) > 0 {
				pick = open[r.IntN(len(open))]
			}
			switch r.IntN(8) {
			case 0:
				if l.Count(by) < 20 {
					n, _ := l.Next()
					send(by, Frame{Exchange: n, Says: &Control{Open: &Open{Op: "renew", Bytes: uint64(r.IntN(600_000))}}})
				}
			case 1, 2, 3:
				it := l.open[pick]
				if it == nil {
					break
				}
				left := it.asked
				if endOf(pick) != by {
					switch {
					case !it.answered:
						left = 0
					case it.left != nil:
						left = *it.left
					default:
						left = MaxDataBytes
					}
				}
				if n := min(left, l.MaySend(pick), uint64(1+r.IntN(MaxDataBytes))); n > 0 {
					send(by, Frame{Exchange: pick, Data: make([]byte, n)})
				}
			case 4:
				if it := l.open[pick]; it != nil && endOf(pick) != by && !it.answered {
					a := &Answer{Status: 200}
					if r.IntN(3) > 0 {
						a.Bytes = Counted(r.IntN(600_000))
					}
					send(by, Frame{Exchange: pick, Says: &Control{Answer: a}})
				} else if it != nil && endOf(pick) != by && it.left == nil {
					send(by, Frame{Exchange: pick, Says: &Control{End: true}})
				} else if it != nil && r.IntN(6) == 0 {
					send(by, Frame{Exchange: pick, Says: &Control{Cancel: true}})
				}
			case 5:
				if n := owed[by]; n > 0 {
					send(by, Frame{Says: &Control{Credit: &n}})
					owed[by] = 0
				}
				if n := owes[by][pick]; n > 0 && l.IsOpen(pick) {
					send(by, Frame{Exchange: pick, Says: &Control{Credit: &n}})
					delete(owes[by], pick)
				}
			default:
				from := by.other()
				if len(way[from]) == 0 {
					break
				}
				f := way[from][0]
				way[from] = way[from][1:]
				if _, err := l.Takes(f); err != nil {
					t.Fatalf("seed %d: %v refuses %v: %v", seed, by, f, err)
				}
				owed[by] += uint64(len(f.Data))
				if len(f.Data) > 0 && l.IsOpen(f.Exchange) {
					owes[by][f.Exchange] += uint64(len(f.Data))
				}
			}
			for _, from := range []End{Home, Locus} {
				sum := owed[from.other()]
				for _, f := range way[from] {
					sum += uint64(len(f.Data))
				}
				if sum > ConnectionCredit {
					t.Fatalf("seed %d: %v has %d bytes on their way", seed, from, sum)
				}
			}
		}
	}
}

// The last numbers there are: an end that has opened its last has none
// after it, and no number is passed round to the first again.
func TestAnEndRunsOutOfNumbers(t *testing.T) {
	for own, last := range map[End]uint32{Home: ^uint32(0), Locus: ^uint32(0) - 1} {
		l := NewLedger(own)
		if n, ok := l.Next(); !ok || n != own.first() {
			t.Errorf("%v opens %d first", own, n)
		}
		open := func(n uint32) error { return l.Sends(Frame{Exchange: n, Says: &Control{Open: &Open{Op: "x"}}}) }
		if err := open(last - 2); err != nil {
			t.Fatal(err)
		}
		if n, ok := l.Next(); !ok || n != last {
			t.Errorf("%v opens %d after %d", own, n, last-2)
		}
		if err := open(last); err != nil {
			t.Fatal(err)
		}
		if n, ok := l.Next(); ok {
			t.Errorf("%v opens %d after its last", own, n)
		}
	}
}
