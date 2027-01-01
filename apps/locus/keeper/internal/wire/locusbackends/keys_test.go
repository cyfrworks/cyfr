// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusbackends

import (
	"encoding/hex"
	"encoding/json"
	"fmt"
	"reflect"
	"strconv"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

// The keys, the header, lifetimes and masking, as the vectors
// give them.

// signedSections are the vectors' signed messages, each read whole.
type signedSections struct {
	Hello        json.RawMessage `json:"hello"`
	Reconcile    json.RawMessage `json:"reconcile"`
	Sync         json.RawMessage `json:"sync"`
	Renew        json.RawMessage `json:"renew"`
	Release      json.RawMessage `json:"release"`
	Status       json.RawMessage `json:"status"`
	Home         json.RawMessage `json:"home"`
	Homes        json.RawMessage `json:"homes"`
	RemoveDisk   json.RawMessage `json:"remove_disk"`
	Open         json.RawMessage `json:"open"`
	OpenTerminal json.RawMessage `json:"open_terminal"`
	OpenApart    json.RawMessage `json:"open_apart"`
	OpenPacks    json.RawMessage `json:"open_packs"`
	Send         json.RawMessage `json:"send"`
	Recv         json.RawMessage `json:"recv"`
	Input        json.RawMessage `json:"input"`
	Output       json.RawMessage `json:"output"`
	Resize       json.RawMessage `json:"resize"`
	PacksHold    json.RawMessage `json:"packs_hold"`
	PacksPut     json.RawMessage `json:"packs_put"`
	Close        json.RawMessage `json:"close"`
}

type keyVectors struct {
	Version       int                        `json:"version"`
	Domain        string                     `json:"domain"`
	Service       string                     `json:"service"`
	Label         string                     `json:"label"`
	AuthHeader    string                     `json:"auth_header"`
	BootHeader    string                     `json:"boot_header"`
	WindowMs      int64                      `json:"window_ms"`
	Routes        map[string]string          `json:"routes"`
	Bounds        map[string]json.RawMessage `json:"bounds"`
	TerminalType  string                     `json:"terminal_type"`
	LiteralEnv    []string                   `json:"literal_env_names"`
	KeyHex        string                     `json:"key_hex"`
	ControlKeyHex string                     `json:"control_key_hex"`
	OwnerKeyHex   string                     `json:"owner_key_hex"`
	BuildsKeyHex  string                     `json:"builds_key_hex"`
	Owner         struct {
		Athanor    string `json:"athanor"`
		Server     string `json:"server"`
		Generation uint64 `json:"generation"`
		Epoch      uint64 `json:"epoch"`
	} `json:"owner"`
	Lifetime struct {
		Boot      string `json:"boot"`
		RandomHex string `json:"random_hex"`
		Text      string `json:"text"`
	} `json:"lifetime"`
	HeaderParse struct {
		Accepted []struct {
			Kind     string          `json:"kind"`
			Header   string          `json:"header"`
			Fields   json.RawMessage `json:"fields"`
			BodyHash string          `json:"body_hash"`
			MAC      string          `json:"mac"`
		} `json:"accepted"`
		Malformed      []kindHeader `json:"malformed"`
		UnknownVersion []kindHeader `json:"unknown_version"`
	} `json:"header_parse"`
	AuthRejected []struct {
		Name    string `json:"name"`
		Kind    string `json:"kind"`
		Header  string `json:"header"`
		Body    string `json:"body"`
		Now     int64  `json:"now"`
		Refusal string `json:"refusal"`
	} `json:"auth_rejected"`
	Masking struct {
		Input   json.RawMessage `json:"input"`
		Output  json.RawMessage `json:"output"`
		Secrets []string        `json:"secrets"`
	} `json:"masking"`
	MaskingStream struct {
		Chunks   []string `json:"chunks"`
		Released []string `json:"released"`
		End      string   `json:"end"`
		Secrets  []string `json:"secrets"`
	} `json:"masking_stream"`
}

// kindHeader is a header of a kind, null for a request carrying none.
type kindHeader struct {
	Kind   string  `json:"kind"`
	Header *string `json:"header" wire:"required,null"`
}

func (h kindHeader) text() string {
	if h.Header == nil {
		return ""
	}
	return *h.Header
}

func loadKeys(t *testing.T) keyVectors {
	t.Helper()
	var v keyVectors
	wiretest.Load(t, "locus_backends.json", &v)
	return v
}

// signedOf is each signed message's section by its name.
func signedOf(t *testing.T) map[string]json.RawMessage {
	t.Helper()
	var s signedSections
	wiretest.Load(t, "locus_backends.json", &s)
	return map[string]json.RawMessage{
		"hello": s.Hello, "reconcile": s.Reconcile, "sync": s.Sync, "renew": s.Renew, "release": s.Release,
		"status": s.Status, "home": s.Home, "homes": s.Homes, "remove_disk": s.RemoveDisk, "open": s.Open,
		"open_terminal": s.OpenTerminal, "open_apart": s.OpenApart, "open_packs": s.OpenPacks, "send": s.Send, "recv": s.Recv,
		"input": s.Input, "output": s.Output, "resize": s.Resize, "packs_hold": s.PacksHold,
		"packs_put": s.PacksPut, "close": s.Close,
	}
}

func rootKey(t *testing.T, text string) macenvelope.Key {
	t.Helper()
	k, ok := macenvelope.DecodeRoot(text)
	if !ok {
		t.Fatalf("%q is no key", text)
	}
	return k
}

func hexOf(k macenvelope.Key) string { return string(k.AppendHex(nil)) }

// The protocol's data and bounds are the vectors'.
func TestTheProtocolsDataAndBoundsAreTheVectors(t *testing.T) {
	v := loadKeys(t)
	if v.Version != Version || v.Domain != macenvelope.Domain || v.Service != Service || v.Label != Label ||
		v.AuthHeader != macenvelope.AuthHeader || v.BootHeader != BootHeader || v.WindowMs != WindowMs || v.TerminalType != TerminalType {
		t.Fatalf("the protocol's data are not the vectors': %+v", v)
	}
	routes := map[string]string{"health": HealthRoute, "control": ControlRoute, "session": SessionRoute, "close": CloseRoute}
	if !reflect.DeepEqual(v.Routes, routes) {
		t.Fatalf("routes %v, the vectors %v", routes, v.Routes)
	}
	if !reflect.DeepEqual(v.LiteralEnv, LiteralEnvNames) {
		t.Fatalf("literal names %v, the vectors %v", LiteralEnvNames, v.LiteralEnv)
	}
	backoff := make([]any, len(RestartBackoffMs))
	for i, ms := range RestartBackoffMs {
		backoff[i] = float64(ms)
	}
	bounds := map[string]any{
		"max_control_bytes": MaxControlBytes, "max_line_bytes": MaxLineBytes, "max_chunk_bytes": MaxChunkBytes,
		"max_pty_size": MaxPtySize, "max_buffer_bytes": MaxBufferBytes, "max_buffer_lines": MaxBufferLines,
		"line_charge_bytes": LineChargeBytes, "max_session_bytes": MaxSessionBytes, "max_recv_wait_ms": MaxRecvWaitMs,
		"close_wait_ms": CloseWaitMs, "stop_grace_ms": StopGraceMs, "remove_disk_wait_ms": RemoveDiskWaitMs, "max_status_owners": MaxStatusOwners,
		"max_status_answer_bytes": MaxStatusAnswerBytes, "max_pack_part_bytes": MaxPackPartBytes, "max_programs": MaxPrograms,
		"max_sessions": MaxSessions, "max_argv": MaxArgv, "max_refused_hosts": MaxRefusedHosts, "max_key_bytes": MaxKeyBytes, "max_command_bytes": MaxCommandBytes,
		"max_nonces": MaxNonces, "nonce_window_ms": NonceWindowMs, "stderr_tail_bytes": StderrTailBytes, "stderr_end_bytes": StderrEndBytes,
		"stderr_tail_slack_bytes": StderrTailSlackBytes, "crash_window_ms": CrashWindowMs, "max_crashes": MaxCrashes,
		"max_lease_ms": MaxLeaseMs, "max_idle_ms": MaxIdleMs,
	}
	for name, want := range bounds {
		bounds[name] = float64(want.(int))
	}
	bounds["restart_backoff_ms"] = backoff
	read := map[string]any{}
	for name, raw := range v.Bounds {
		var value any
		_ = json.Unmarshal(raw, &value)
		read[name] = value
	}
	if !reflect.DeepEqual(read, bounds) {
		t.Fatalf("the bounds are\n%v\nthe vectors\n%v", bounds, read)
	}
}

// The control and owner keys derive over the label from what the role is
// given of the home, and no format of the keys shows one.
func TestTheKeysDeriveFromWhatTheRoleIsGivenAndShowNone(t *testing.T) {
	v := loadKeys(t)
	k := NewKeys(rootKey(t, v.KeyHex))
	if hexOf(k.Control()) != v.ControlKeyHex {
		t.Fatal("the control key is not the vectors'")
	}
	o := Owner{v.Owner.Athanor, v.Owner.Server, v.Owner.Generation, v.Owner.Epoch}
	owner, err := k.Owner(o)
	if err != nil || hexOf(owner) != v.OwnerKeyHex {
		t.Fatalf("the owner key is not the vectors': %v", err)
	}
	if _, err := k.Owner(Owner{Athanor: "ath with space", Server: o.Server, Generation: 1, Epoch: 1}); err == nil {
		t.Fatal("an owner of no field text derived a key")
	}
	for _, verb := range []string{"%v", "%+v", "%#v", "%s"} {
		shown := fmt.Sprintf(verb, k)
		for _, h := range []string{v.KeyHex, v.ControlKeyHex} {
			if strings.Contains(shown, h[:16]) {
				t.Fatalf("%s shows a key: %s", verb, shown)
			}
		}
	}
	if b, err := json.Marshal(k); err == nil {
		t.Fatalf("JSON writes the keys as %s", b)
	}
	if !NewKeys(macenvelope.Key{}).Zero() || k.Zero() {
		t.Fatal("Zero does not say whether keys are held")
	}
}

// Every signed message of the vectors verifies, header first, under its
// kind's key at its own instant, naming its body's hash; and neither
// kind verifies as the other nor under the builds key.
func TestEverySignedMessageVerifiesHeaderFirstUnderItsKindsKey(t *testing.T) {
	v := loadKeys(t)
	sections := signedOf(t)
	k := NewKeys(rootKey(t, v.KeyHex))
	builds := NewKeys(rootKey(t, v.BuildsKeyHex))
	control := []string{"hello", "reconcile", "sync", "renew", "release", "status", "home", "homes", "remove_disk"}
	invoke := []string{"open", "open_terminal", "open_apart", "open_packs", "send", "recv", "input", "output", "resize", "packs_hold", "packs_put", "close"}
	for _, name := range append(append([]string{}, control...), invoke...) {
		var c struct {
			Body   string          `json:"body"`
			Header string          `json:"header"`
			Fields json.RawMessage `json:"fields"`
		}
		if err := json.Unmarshal(sections[name], &c); err != nil {
			t.Fatal(err)
		}
		var f struct {
			Home string `json:"home"`
			Ts   int64  `json:"ts"`
		}
		_ = json.Unmarshal(c.Fields, &f)
		isControl := contains(control, name)
		var hash, refused, home, says string
		if isControl {
			var verified Control
			verified, hash, refused = k.VerifyControl(c.Header, f.Ts)
			home = verified.Home
			says, _ = HomeOfControl(c.Header, f.Ts)
			if _, _, other := k.VerifyInvoke(c.Header, f.Ts); other == "" {
				t.Errorf("%s verified as an invoke", name)
			}
			if _, _, b := builds.VerifyControl(c.Header, f.Ts); b != BadMAC {
				t.Errorf("%s under the builds key: %q", name, b)
			}
		} else {
			var verified Invoke
			verified, hash, refused = k.VerifyInvoke(c.Header, f.Ts)
			home = verified.Home
			says, _ = HomeOfInvoke(c.Header, f.Ts)
			if _, _, other := k.VerifyControl(c.Header, f.Ts); other == "" {
				t.Errorf("%s verified as a control message", name)
			}
			if _, _, b := builds.VerifyInvoke(c.Header, f.Ts); b != BadMAC {
				t.Errorf("%s under the builds key: %q", name, b)
			}
		}
		if refused != "" || !VerifyBody(hash, []byte(c.Body)) || VerifyBody(hash, []byte(c.Body+" ")) {
			t.Errorf("%s: refused %q, or its body is not the one hashed", name, refused)
		}
		if f.Home == "" || home != f.Home || says != f.Home {
			t.Errorf("%s verifies as %q's and says it is %q's; the vectors %q's", name, home, says, f.Home)
		}
	}
}

func contains(list []string, s string) bool {
	for _, e := range list {
		if e == s {
			return true
		}
	}
	return false
}

// Every accepted header parses to its fields and body hash, every
// malformed one is refused as malformed, every one at another version
// token as unknown_version, before its MAC is checked.
func TestEveryHeaderParsesOrIsRefusedAsItsKind(t *testing.T) {
	v := loadKeys(t)
	k := NewKeys(rootKey(t, v.KeyHex))
	verify := func(kind, header string, now int64) (string, string) {
		if kind == "control" {
			_, hash, r := k.VerifyControl(header, now)
			return hash, r
		}
		_, hash, r := k.VerifyInvoke(header, now)
		return hash, r
	}
	for _, c := range v.HeaderParse.Accepted {
		var f struct {
			Ts int64 `json:"ts"`
		}
		_ = json.Unmarshal(c.Fields, &f)
		hash, r := verify(c.Kind, c.Header, f.Ts)
		if r != "" && r != BadMAC || r == "" && hash != c.BodyHash {
			t.Errorf("an accepted %s header: %q %s", c.Kind, r, c.Header)
		}
	}
	for _, c := range v.HeaderParse.Malformed {
		if _, r := verify(c.Kind, c.text(), 0); r != Malformed {
			t.Errorf("a malformed %s header refused %q: %s", c.Kind, r, c.text())
		}
	}
	if len(v.HeaderParse.UnknownVersion) == 0 {
		t.Fatal("no unknown_version vectors")
	}
	for _, c := range v.HeaderParse.UnknownVersion {
		if _, r := verify(c.Kind, c.text(), 0); r != UnknownVersion {
			t.Errorf("a %s header at another version refused %q", c.Kind, r)
		}
	}
}

// Every rejected header is refused at its instant with its reason, one
// step and header first alike.
func TestEveryRejectedHeaderIsRefusedAtItsInstant(t *testing.T) {
	v := loadKeys(t)
	k := NewKeys(rootKey(t, v.KeyHex))
	if len(v.AuthRejected) < 20 {
		t.Fatalf("only %d rejected headers", len(v.AuthRejected))
	}
	for _, c := range v.AuthRejected {
		var hash, r, home, early string
		if c.Kind == "control" {
			_, hash, r = k.VerifyControl(c.Header, c.Now)
			home, early = HomeOfControl(c.Header, c.Now)
		} else {
			_, hash, r = k.VerifyInvoke(c.Header, c.Now)
			home, early = HomeOfInvoke(c.Header, c.Now)
		}
		// Whose it is, is read of a header that is of its kind, and of no
		// other: what refuses it whatever the keys refuses it there too.
		if want := map[bool]string{true: "", false: c.Refusal}[c.Refusal == BadMAC]; early != want || (home == "") != (want != "") {
			t.Errorf("%s: it says it is of %q, %q; %q is due", c.Name, home, early, want)
		}
		if r == "" && !VerifyBody(hash, []byte(c.Body)) {
			r = BadMAC
		}
		if r != c.Refusal {
			t.Errorf("%s: refused %q, the vectors %q", c.Name, r, c.Refusal)
		}
	}
}

// A lifetime carries its boot's tag and is of that boot alone; a session
// id is ss_ and 32 hexadecimal digits.
func TestALifetimeIsOfItsBootAlone(t *testing.T) {
	v := loadKeys(t)
	if !Lifetime(v.Lifetime.Text) || !LifetimeOf(v.Lifetime.Text, v.Lifetime.Boot) || LifetimeOf(v.Lifetime.Text, v.Lifetime.Boot+"x") {
		t.Fatal("the lifetime is not of its boot alone")
	}
	if !strings.HasSuffix(v.Lifetime.Text, "_"+v.Lifetime.RandomHex) {
		t.Fatal("the lifetime does not end in its random digits")
	}
	for text, want := range map[string]bool{"ss_0123456789abcdef0123456789abcdef": true, "ss_0123456789ABCDEF0123456789abcdef": false, "ss_01": false, "lt_" + strings.Repeat("0", 32): false} {
		if SessionID(text) != want {
			t.Errorf("SessionID(%q) is %t", text, !want)
		}
	}
	if Lifetime("lt_" + strings.Repeat("0", 32)) {
		t.Error("a lifetime of no random digits reads")
	}
}

// The masking rule turns the input into the output, and a terminal's
// output is masked as a stream.
func TestMaskingIsTheVectors(t *testing.T) {
	v := loadKeys(t)
	values := Masked(v.Masking.Secrets)
	var in, out any
	_ = json.Unmarshal(v.Masking.Input, &in)
	_ = json.Unmarshal(v.Masking.Output, &out)
	if got := maskTree(fromJSON(in), values); !reflect.DeepEqual(got, fromJSON(out)) {
		t.Fatalf("masked as %v, the vectors %v", got, out)
	}
	m := NewMasker(v.MaskingStream.Secrets)
	for i, c := range v.MaskingStream.Chunks {
		if got := string(m.Chunk([]byte(c))); got != v.MaskingStream.Released[i] {
			t.Errorf("chunk %d released %q, the vectors %q", i, got, v.MaskingStream.Released[i])
		}
	}
	if got := string(m.End()); got != v.MaskingStream.End {
		t.Errorf("the end released %q, the vectors %q", got, v.MaskingStream.End)
	}
	if shown := fmt.Sprint(m); strings.Contains(shown, "sk-") {
		t.Errorf("a masker shows %s", shown)
	}
}

// fromJSON is an encoding/json value as wirejson reads it: its numbers as
// they are written.
func fromJSON(v any) any {
	switch t := v.(type) {
	case []any:
		for i := range t {
			t[i] = fromJSON(t[i])
		}
	case map[string]any:
		for k := range t {
			t[k] = fromJSON(t[k])
		}
	}
	return v
}

// A credential split anywhere across two writes never passes the masker.
func TestACredentialSplitAnywhereNeverPasses(t *testing.T) {
	secret := "ghp_0123456789abcdefghij"
	text := "before " + secret + " after, and Bearer " + secret + "\r\n"
	for cut := 0; cut <= len(text); cut++ {
		for _, cut2 := range []int{cut, (cut + len(text)) / 2} {
			m := NewMasker([]string{"Bearer " + secret})
			out := string(m.Chunk([]byte(text[:cut]))) + string(m.Chunk([]byte(text[cut:cut2]))) + string(m.Chunk([]byte(text[cut2:]))) + string(m.End())
			if out != "before [REDACTED] after, and [REDACTED]\r\n" {
				t.Fatalf("cut at %d, %d: %q", cut, cut2, out)
			}
		}
	}
	if got := hex.EncodeToString(NewMasker(nil).Chunk([]byte("sk-"))); got != hex.EncodeToString([]byte("sk-")) {
		t.Fatal("a masker of nothing held bytes")
	}
}

// Values that overlap are one mask wherever the output is cut, and no piece of
// one stands beside it.
func TestTerminalMaskingCoversValuesThatOverlap(t *testing.T) {
	const text = "x abcdefghijklmnopqr done"
	for cut := 0; cut <= len(text); cut++ {
		m := NewMasker([]string{"abcdefghij", "cdefghijklmn", "mnopqrst", "klmnopqr"})
		got := string(m.Chunk([]byte(text[:cut]))) + string(m.Chunk([]byte(text[cut:]))) + string(m.End())
		if want := "x " + maskMarker + " done"; got != want {
			t.Fatalf("cut at %d released %q, want %q", cut, got, want)
		}
	}
}

// What only began a value that overlaps a masked one is released once it is
// none, and masked where the output ends before that.
func TestTerminalMaskingHoldsWhatCouldStillOverlap(t *testing.T) {
	m := NewMasker([]string{"abcdefghij", "cdefghijklmn"})
	if got := string(m.Chunk([]byte("abcdefghij"))); got != maskMarker {
		t.Fatalf("first write released %q, want %q", got, maskMarker)
	}
	if got := m.End(); len(got) != 0 {
		t.Fatalf("with nothing held the end released %q", got)
	}
	if got := m.Chunk([]byte("kl")); len(got) != 0 {
		t.Fatalf("second write released %q", got)
	}
	if got := string(m.End()); got != maskMarker {
		t.Fatalf("the end released %q, want %q", got, maskMarker)
	}
	if got := string(m.Chunk([]byte("!"))); got != "kl!" {
		t.Fatalf("third write released %q", got)
	}
}

// Where values run into each other up to the output's last byte, the mask
// that is out covers what is held: the end adds no second one, which would
// say that something more was there.
func TestTerminalMaskingEndsInNoSecondMaskUnderOne(t *testing.T) {
	m := NewMasker([]string{"aaaaaaaa", "aaaaaaaab"})
	if got := string(m.Chunk([]byte("aaaaaaaaa"))); got != maskMarker {
		t.Fatalf("the write released %q, want %q", got, maskMarker)
	}
	if got := m.End(); len(got) != 0 {
		t.Fatalf("under the mask the end released %q", got)
	}
	// A byte behind what the mask covers begins a value anew, and is masked.
	if got := m.Chunk([]byte("ba")); len(got) != 0 {
		t.Fatalf("the second write released %q", got)
	}
	if got := string(m.End()); got != maskMarker {
		t.Fatalf("the end released %q, want %q", got, maskMarker)
	}
}

// maskedByTheRule is what the rule says is released of text, worked out from
// its first byte: every byte is masked that a value covers, values that
// overlap are one mask, and while the output goes on nothing is released from
// where a value could still begin.
func maskedByTheRule(values []string, text string, over bool) string {
	open := len(text)
	for at := 0; at < len(text) && !over && open == len(text); at++ {
		for _, value := range values {
			if len(value) > len(text)-at && strings.HasPrefix(value, text[at:]) {
				open = at
			}
		}
	}
	var out strings.Builder
	until := 0
	for at := 0; at < open; at++ {
		longest := 0
		for _, value := range values {
			if strings.HasPrefix(text[at:], value) {
				longest = max(longest, len(value))
			}
		}
		if longest > 0 {
			if at >= until {
				out.WriteString(maskMarker)
			}
			until = max(until, at+longest)
		}
		if at >= until {
			out.WriteByte(text[at])
		}
	}
	return out.String()
}

// Every two values of one to three runs of eight of one letter, in every
// output of up to four such runs, ended after each of its bytes: one that
// holds the other, that begins where the other ends, that runs into itself
// or is there twice. What is released is what the rule says so far, and the
// end is one mask where the rule would release more of an output that is
// over, and nothing where the mask that is out covers all that came.
func TestTerminalMaskingReleasesWhatTheRuleSaysOfEverySmallOutput(t *testing.T) {
	runs := func(longest int) []string {
		all, last := []string{""}, []string{""}
		for range longest {
			var longer []string
			for _, text := range last {
				for _, letter := range "ab" {
					longer = append(longer, text+strings.Repeat(string(letter), minMaskedBytes))
				}
			}
			all, last = append(all, longer...), longer
		}
		return all
	}
	values, texts := runs(3)[1:], runs(4)
	for _, first := range values {
		for _, second := range values {
			secrets := []string{first, second}
			rule := Masked(secrets)
			for _, text := range texts {
				m := NewMasker(secrets)
				released := ""
				for at := range len(text) {
					released += string(m.Chunk([]byte{text[at]}))
					soFar, over := maskedByTheRule(rule, text[:at+1], false), maskedByTheRule(rule, text[:at+1], true)
					if released != soFar {
						t.Fatalf("%q and %q: of %q were released %q, the rule says %q", first, second, text[:at+1], released, soFar)
					}
					want := ""
					if len(over) > len(soFar) {
						want = maskMarker
					}
					if end := string(m.End()); end != want {
						t.Fatalf("%q and %q: %q ended in %q, the rule says %q", first, second, text[:at+1], end, want)
					}
				}
			}
		}
	}
}

func TestTerminalMaskingWaitsForALongerMatchAtTheSameStart(t *testing.T) {
	m := NewMasker([]string{"abcdefgh", "abcdefghijk"})
	if got := m.Chunk([]byte("abcdefghij")); len(got) != 0 {
		t.Fatalf("first write released %q", got)
	}
	if got := string(m.Chunk([]byte("k done"))); got != maskMarker+" done" {
		t.Fatalf("second write released %q, want %q", got, maskMarker+" done")
	}
}

func TestTerminalMaskingExtendsAHeldPrefixWithoutRebuildingIt(t *testing.T) {
	const length = 32 << 10
	value := strings.Repeat("a", length-1) + "b"
	m := NewMasker([]string{value})
	if got := string(m.Chunk([]byte(value))); got != maskMarker {
		t.Fatalf("first complete value released %q", got)
	}
	const held = 31 << 10
	if got := m.Chunk([]byte(value[:held])); len(got) != 0 {
		t.Fatalf("the unfinished value released %d bytes", len(got))
	}
	one := []byte("a")
	pieces := 0
	if allocs := testing.AllocsPerRun(16, func() {
		if got := m.Chunk(one); len(got) != 0 {
			t.Fatalf("the unfinished value released %d bytes", len(got))
		}
		pieces++
	}); allocs != 0 {
		t.Fatalf("one byte extending a held prefix allocated %g times", allocs)
	}
	if got := string(m.Chunk([]byte(value[held+pieces:]))); got != maskMarker {
		t.Fatalf("completing the value released %q", got)
	}
}

func TestTerminalMaskingBoundsByteComparisons(t *testing.T) {
	const longest = 32 << 10
	longValues := make([]string, 30)
	common := strings.Repeat("a", longest-2)
	for i := range longValues {
		longValues[i] = common + strconv.Itoa(10+i)
	}

	counted := func(values []string, comparisons *int) *Masker {
		m := NewMasker(values)
		for i := range m.matches {
			m.matches[i].comparisons = comparisons
		}
		return m
	}

	t.Run("many replacements in one write", func(t *testing.T) {
		short := strings.Repeat("a", minMaskedBytes)
		values := append(append([]string(nil), longValues...), short)
		piece := strings.Repeat(strings.Repeat("a", 4*len(short))+"!", 128)
		compared := 0
		m := counted(values, &compared)
		want := strings.Repeat(maskMarker+"!", 128)
		if got := string(m.Chunk([]byte(piece))); got != want {
			t.Fatalf("the write released %d bytes, want %d", len(got), len(want))
		}
		// Count both matching and failure-table comparisons. A fresh
		// pass over the suffix after every replacement cannot fit.
		bound := 6 * len(values) * len(piece)
		if compared == 0 || compared > bound {
			t.Fatalf("the write compared %d bytes, budget %d", compared, bound)
		}
	})

	t.Run("one byte after a long held prefix", func(t *testing.T) {
		compared := 0
		m := counted(longValues, &compared)
		if got := m.Chunk([]byte(common[:31<<10])); len(got) != 0 {
			t.Fatalf("the unfinished value released %d bytes", len(got))
		}
		before := compared
		if got := m.Chunk([]byte("a")); len(got) != 0 {
			t.Fatalf("the unfinished value released %d bytes", len(got))
		}
		// Each candidate can compare the new byte and learn one more
		// failure-table entry. None visits the held bytes again.
		if work, bound := compared-before, 3*len(longValues); work == 0 || work > bound {
			t.Fatalf("one byte used %d comparisons, budget %d", work, bound)
		}
	})
}

// maskTree is a JSON value with every string in it masked, an object's
// member names among them, as Prima's mask/2 masks a term: the masking
// vector's input is a tree, which no service of this package masks.
func maskTree(v any, values []string) any {
	switch t := v.(type) {
	case string:
		return Mask(t, values)
	case []any:
		out := make([]any, len(t))
		for i, e := range t {
			out[i] = maskTree(e, values)
		}
		return out
	case map[string]any:
		out := make(map[string]any, len(t))
		for name, e := range t {
			out[Mask(name, values)] = maskTree(e, values)
		}
		return out
	}
	return v
}

// Values are masked longest first by their bytes, those of equal length in
// the order given: a value that holds another and a combining mark is
// masked whole.
func TestMaskingTakesTheLongestValueFirstByItsBytes(t *testing.T) {
	var v struct {
		MaskingOrder []struct {
			Name    string   `json:"name"`
			Secrets []string `json:"secrets"`
			Input   string   `json:"input"`
			Output  string   `json:"output"`
		} `json:"masking_order"`
	}
	wiretest.Load(t, "locus_backends.json", &v)
	if len(v.MaskingOrder) == 0 {
		t.Fatal("no masking_order cases")
	}
	for _, c := range v.MaskingOrder {
		if got := Mask(c.Input, Masked(c.Secrets)); got != c.Output {
			t.Errorf("%s: masked as %q, the vectors %q", c.Name, got, c.Output)
		}
	}
}

// Output and masking types hold a session's output or an owner's
// credentials, and print none of it under any verb.
func TestNoHolderOfCredentialsPrintsThem(t *testing.T) {
	secret := "sk-canary-0123456789"
	lines := NewLines([]string{secret})
	lines.Write([]byte("partial " + secret))
	buffer := NewBuffer(false)
	buffer.Append([]byte(secret))
	buffer.Stderr([]byte(secret))
	for _, v := range []any{NewMasker([]string{secret}), lines, buffer, *buffer, buffer.StderrSnapshot()} {
		for _, verb := range []string{"%v", "%+v", "%#v", "%s", "%q", "%x", "%T"} {
			shown := fmt.Sprintf(verb, v)
			if strings.Contains(shown, secret) || strings.Contains(shown, "sk-canary") || strings.Contains(shown, hex.EncodeToString([]byte("sk-canary"))) || strings.Contains(shown, "0x73, 0x6b, 0x2d") {
				t.Errorf("%T under %s shows %s", v, verb, shown)
			}
		}
	}
}
