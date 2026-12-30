// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusbackends

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"math/rand"
	"reflect"
	"slices"
	"sort"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

// The function sections: a session's buffer, the keeper's refusals as
// backends codes, an open's spawn and an opened environment.

type functionVectors struct {
	Buffer         []json.RawMessage `json:"buffer"`
	KeeperRefusals struct {
		Spawn []struct {
			KeeperCode string `json:"keeper_code"`
			Code       string `json:"code"`
			Held       bool   `json:"held"`
		} `json:"spawn"`
		Place []struct {
			KeeperCode string `json:"keeper_code"`
			Code       string `json:"code"`
			Held       bool   `json:"held"`
		} `json:"place"`
	} `json:"keeper_refusals"`
	Spawns []struct {
		Name    string            `json:"name"`
		Athanor string            `json:"athanor"`
		Place   string            `json:"place"`
		Program json.RawMessage   `json:"program"`
		Open    json.RawMessage   `json:"open"`
		Env     map[string]string `json:"env"`
		Request json.RawMessage   `json:"request"`
	} `json:"spawns"`
	Environments []struct {
		Name      string            `json:"name"`
		Programs  []json.RawMessage `json:"programs"`
		Plaintext string            `json:"plaintext"`
		OK        bool              `json:"ok"`
		Secrets   []string          `json:"secrets" wire:"optional"`
	} `json:"environments"`
}

func loadFunctions(t *testing.T) functionVectors {
	t.Helper()
	var v functionVectors
	wiretest.Load(t, "locus_backends.json", &v)
	return v
}

// text is a written value of the function sections: text, {base64} for
// bytes JSON cannot carry, or {repeat, bytes, then?, text?, last?} for a
// character that many times between a text and its ends.
func text(t *testing.T, raw json.RawMessage) []byte {
	t.Helper()
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return []byte(s)
	}
	var m struct {
		Base64     *string         `json:"base64"`
		RepeatByte *byte           `json:"repeat_byte"`
		Repeat     string          `json:"repeat"`
		Bytes      int             `json:"bytes"`
		Text       string          `json:"text"`
		Then       json.RawMessage `json:"then"`
		Last       string          `json:"last"`
	}
	if err := json.Unmarshal(raw, &m); err != nil {
		t.Fatalf("%s: %v", raw, err)
	}
	if m.Base64 != nil {
		b, err := base64.StdEncoding.DecodeString(*m.Base64)
		if err != nil {
			t.Fatal(err)
		}
		return b
	}
	out := []byte(m.Text + strings.Repeat(m.Repeat, m.Bytes))
	if m.RepeatByte != nil {
		out = append([]byte(m.Text), bytes.Repeat([]byte{*m.RepeatByte}, m.Bytes)...)
	}
	if m.Then != nil {
		out = append(out, text(t, m.Then)...)
	}
	return append(out, m.Last...)
}

type bufferCase struct {
	Name     string            `json:"name"`
	Kind     string            `json:"kind"`
	Mode     string            `json:"mode"`
	Secrets  []string          `json:"secrets"`
	Writes   []json.RawMessage `json:"writes"`
	Flush    bool              `json:"flush"`
	End      bool              `json:"end"`
	Expect   json.RawMessage   `json:"expect"`
	Takes    []json.RawMessage `json:"takes"`
	Bound    uint64            `json:"bound"`
	LinesIn  []string          `json:"lines"`
	StderrIn string            `json:"stderr"`
	DropTo   uint64            `json:"drop_to"`
	PassedBy string            `json:"passed_by"`
	Holdings []struct {
		Holder string `json:"holder"`
		Bytes  uint64 `json:"bytes"`
	} `json:"holdings"`
}

func bufferCases(t *testing.T, kind string) []bufferCase {
	t.Helper()
	var out []bufferCase
	for _, raw := range loadFunctions(t).Buffer {
		var c bufferCase
		if err := json.Unmarshal(raw, &c); err != nil {
			t.Fatal(err)
		}
		if c.Kind == kind {
			out = append(out, c)
		}
	}
	if len(out) == 0 {
		t.Fatalf("no %s cases", kind)
	}
	return out
}

type entryWant struct {
	Seq   uint64          `json:"seq"`
	Text  json.RawMessage `json:"text"`
	Bytes json.RawMessage `json:"bytes"`
}

func (e entryWant) data(t *testing.T) []byte {
	if e.Text != nil {
		return text(t, e.Text)
	}
	return text(t, e.Bytes)
}

// A run session's stdout is framed into lines and buffered as the buffer
// section says: split, its carriage returns dropped, made text, masked,
// killed past its bound with the lines before it kept, and bounded by
// lines and by bytes, the oldest dropped.
func TestASessionsLinesAreFramedAndBufferedAsTheVectorsSay(t *testing.T) {
	for _, c := range bufferCases(t, "lines") {
		f := NewLines(c.Secrets)
		b := NewBuffer(false)
		killed := false
		for _, w := range c.Writes {
			lines, k := f.Write(text(t, w))
			for _, l := range lines {
				b.Append([]byte(l))
			}
			killed = killed || k
		}
		if c.Flush {
			l, ok, k := f.Flush()
			if ok {
				b.Append([]byte(l))
			}
			killed = killed || k
		}
		// Every line the framer buffers is one an answer carries.
		all, _, _ := b.Take(0, 1<<62)
		answered := RecvAnswer{Running: true}
		for _, e := range all {
			answered.Lines = append(answered.Lines, Line{Seq: e.Seq, Text: string(e.Data)})
		}
		if len(all) > 0 && len(all) < 64 {
			if _, err := WriteRecv(answered); err != nil {
				t.Errorf("%s: a buffered line is no answer's: %v", c.Name, err)
			}
		}
		var want struct {
			Lines    []entryWant `json:"lines"`
			Killed   bool        `json:"killed"`
			Count    int         `json:"count"`
			FirstSeq uint64      `json:"first_seq"`
			Dropped  uint64      `json:"dropped"`
			Held     uint64      `json:"held"`
		}
		_ = json.Unmarshal(c.Expect, &want)
		if killed != want.Killed {
			t.Errorf("%s: killed %t", c.Name, killed)
		}
		if want.Lines != nil || want.Count == 0 {
			got, _, _ := b.Take(0, 1<<62)
			if len(got) != len(want.Lines) {
				t.Errorf("%s: %d lines, the vectors %d", c.Name, len(got), len(want.Lines))
				continue
			}
			for i, w := range want.Lines {
				if got[i].Seq != w.Seq || string(got[i].Data) != string(w.data(t)) {
					t.Errorf("%s: line %d is %d %q", c.Name, i, got[i].Seq, trimmed(got[i].Data))
				}
			}
			continue
		}
		if b.Count() != want.Count || b.FirstSeq() != want.FirstSeq || b.Dropped() != want.Dropped || b.Held() != want.Held {
			t.Errorf("%s: %d lines from %d, %d dropped, %d held", c.Name, b.Count(), b.FirstSeq(), b.Dropped(), b.Held())
		}
	}
}

func trimmed(b []byte) string {
	if len(b) > 40 {
		return string(b[:40]) + "…"
	}
	return string(b)
}

// A terminal's bytes are masked as a stream and buffered in chunks of at
// most their bound.
func TestATerminalsBytesAreMaskedAndChunkedAsTheVectorsSay(t *testing.T) {
	for _, c := range bufferCases(t, "chunks") {
		m := NewMasker(c.Secrets)
		b := NewBuffer(true)
		for _, w := range c.Writes {
			b.Append(m.Chunk(text(t, w)))
		}
		if c.End {
			b.Append(m.End())
		}
		var want struct {
			Chunks []entryWant `json:"chunks"`
		}
		_ = json.Unmarshal(c.Expect, &want)
		got, _, _ := b.Take(0, 1<<62)
		if len(got) != len(want.Chunks) {
			t.Errorf("%s: %d chunks, the vectors %d", c.Name, len(got), len(want.Chunks))
			continue
		}
		for i, w := range want.Chunks {
			if got[i].Seq != w.Seq || string(got[i].Data) != string(w.data(t)) {
				t.Errorf("%s: chunk %d is %d %q", c.Name, i, got[i].Seq, trimmed(got[i].Data))
			}
		}
	}
}

// An answer costs and takes what the vectors say: the first past its
// after whatever it costs, then what fits; the same after answers the
// same; dropped counts what went between after and the first.
func TestAnAnswerCostsAndTakesWhatTheVectorsSay(t *testing.T) {
	for _, c := range bufferCases(t, "take") {
		b := NewBuffer(c.Mode == "terminal")
		if c.Mode == "terminal" {
			for _, w := range c.Writes {
				b.Append(text(t, w))
			}
		} else {
			f := NewLines(c.Secrets)
			for _, w := range c.Writes {
				lines, _ := f.Write(text(t, w))
				for _, l := range lines {
					b.Append([]byte(l))
				}
			}
		}
		for i, raw := range c.Takes {
			var want struct {
				After   uint64      `json:"after"`
				Bound   uint64      `json:"bound"`
				Cost    uint64      `json:"cost"`
				Lines   []entryWant `json:"lines"`
				Chunks  []entryWant `json:"chunks"`
				Dropped uint64      `json:"dropped"`
			}
			_ = json.Unmarshal(raw, &want)
			got, cost, dropped := b.Take(want.After, want.Bound)
			if cost != want.Cost {
				t.Errorf("%s take %d: cost %d, the vectors %d", c.Name, i, cost, want.Cost)
			}
			entries := append(want.Lines, want.Chunks...)
			if dropped != want.Dropped || len(got) != len(entries) {
				t.Errorf("%s take %d: %d entries, %d dropped", c.Name, i, len(got), dropped)
				continue
			}
			for j, w := range entries {
				if got[j].Seq != w.Seq || string(got[j].Data) != string(w.data(t)) {
					t.Errorf("%s take %d: entry %d is %d %q", c.Name, i, j, got[j].Seq, trimmed(got[j].Data))
				}
			}
		}
	}
}

// A scratch program's stderr tail is masked whole, then cut and made
// text, and every byte is counted.
func TestAStderrTailIsMaskedWholeThenCut(t *testing.T) {
	for _, c := range bufferCases(t, "tail") {
		b := NewBuffer(false)
		for _, w := range c.Writes {
			// A write {drop_stderr} is the unread bound dropping the kept
			// stderr whole.
			if strings.Contains(string(w), `"drop_stderr"`) {
				b.DropTo(0)
				continue
			}
			b.Stderr(text(t, w))
		}
		var want struct {
			Tail  json.RawMessage `json:"stderr_tail"`
			Bytes uint64          `json:"stderr_bytes"`
			Kept  uint64          `json:"kept_bytes"`
		}
		_ = json.Unmarshal(c.Expect, &want)
		if got := b.StderrSnapshot().Tail(Masked(c.Secrets)); got != string(text(t, want.Tail)) || b.StderrBytes() != want.Bytes || b.StderrKept() != want.Kept {
			t.Errorf("%s: tail %q, %d bytes written, %d kept", c.Name, trimmed([]byte(got)), b.StderrBytes(), b.StderrKept())
		}
	}
}

// Past the unread bound the holder holding most drops its holding less
// the excess.
func TestPastTheUnreadBoundTheHolderHoldingMostDrops(t *testing.T) {
	for _, c := range bufferCases(t, "over") {
		holdings := make([]Holding, len(c.Holdings))
		for i, h := range c.Holdings {
			holdings[i] = Holding{Holder: h.Holder, Bytes: h.Bytes}
		}
		var want *struct {
			Holder string `json:"holder"`
			To     uint64 `json:"to"`
		}
		_ = json.Unmarshal(c.Expect, &want)
		holder, to, ok := Over(holdings, c.Bound, c.PassedBy)
		if ok != (want != nil) || want != nil && (holder != want.Holder || to != want.To) {
			t.Errorf("%s: %q to %d (%t)", c.Name, holder, to, ok)
		}
	}
}

// DropTo drops the oldest first, counted, and the stderr kept last, whole.
func TestDropToDropsTheOldestThenTheStderrKeptWhole(t *testing.T) {
	b := NewBuffer(false)
	for _, l := range []string{"aaaa", "bbbb"} {
		b.Append([]byte(l))
	}
	b.Stderr([]byte("0123456789"))
	if b.Held() != 2*(4+LineChargeBytes)+10 {
		t.Fatalf("held %d", b.Held())
	}
	b.DropTo(4 + LineChargeBytes + 10)
	if b.Count() != 1 || b.FirstSeq() != 2 || b.Dropped() != 1 {
		t.Fatalf("after one drop: %d from %d, %d dropped", b.Count(), b.FirstSeq(), b.Dropped())
	}
	b.DropTo(4)
	if b.Count() != 0 || b.Held() != 0 || b.StderrSnapshot().Tail(nil) != "" || b.StderrBytes() != 10 {
		t.Fatalf("after the drop: %d held, tail %q", b.Held(), b.StderrSnapshot().Tail(nil))
	}
}

// Each keeper code refusing a spawn or a place answers the backends code
// the vectors name, and the vectors name every code of the keeper's.
func TestAKeepersRefusalIsTheBackendsCodeTheVectorsName(t *testing.T) {
	v := loadFunctions(t).KeeperRefusals
	every := []string{protocol.CodeBadRequest, protocol.CodeUnknownPool, protocol.CodeCapacity, protocol.CodeExecFailed,
		protocol.CodeUnknownSpawn, protocol.CodeNotRunning, protocol.CodeInternal, protocol.CodeMemoryUnavailable,
		protocol.CodeUnmeasured, protocol.CodeHomeOverCap, protocol.CodeUIDBusy, protocol.CodeHomeAbsent,
		protocol.CodeUnavailable, protocol.CodeHostsUnresolved, protocol.CodeGuardUnavailable, protocol.CodePacksRefused,
		protocol.CodePacksBusy, protocol.CodeNoMemory}
	var spawn, place []string
	for _, r := range v.Spawn {
		spawn = append(spawn, r.KeeperCode)
		if got := SpawnRefusal(r.KeeperCode); got != r.Code || r.Held != (r.KeeperCode == protocol.CodeNoMemory) {
			t.Errorf("a spawn refused %s answers %s, the vectors %s", r.KeeperCode, got, r.Code)
		}
		if _, ok := Status(r.Code); !ok {
			t.Errorf("%s is no backends code", r.Code)
		}
	}
	for _, r := range v.Place {
		place = append(place, r.KeeperCode)
		if got := PlaceRefusal(r.KeeperCode); got != r.Code || r.Held != (r.KeeperCode == protocol.CodeNoMemory) {
			t.Errorf("a place refused %s answers %s, the vectors %s", r.KeeperCode, got, r.Code)
		}
	}
	sort.Strings(every)
	for _, got := range [][]string{spawn, place} {
		got = slices.Clone(got)
		sort.Strings(got)
		if !slices.Equal(got, every) {
			t.Errorf("the vectors name %v, the keeper's codes are %v", got, every)
		}
	}
}

// An open's spawn is the request the vectors give, which the keeper's own
// reader takes with its id and attach added.
func TestAnOpensSpawnIsTheKeepersRequestTheVectorsGive(t *testing.T) {
	for _, c := range loadFunctions(t).Spawns {
		var p struct {
			Name         string   `json:"name"`
			Command      string   `json:"command"`
			EnvNames     []string `json:"env_names"`
			Home         string   `json:"home"`
			HomeMaxBytes *uint64  `json:"home_max_bytes"`
			Hosts        []string `json:"hosts"`
			Packs        bool     `json:"packs"`
			Shared       bool     `json:"shared"`
		}
		var o struct {
			Program  string   `json:"program"`
			HomeID   string   `json:"home_id"`
			Key      string   `json:"key"`
			Mode     string   `json:"mode"`
			Lifetime string   `json:"lifetime"`
			Argv     []string `json:"argv"`
			Rows     uint64   `json:"rows"`
			Cols     uint64   `json:"cols"`
			Packs    string   `json:"packs"`
			Apart    bool     `json:"apart"`
		}
		_ = json.Unmarshal(c.Program, &p)
		_ = json.Unmarshal(c.Open, &o)
		req := Spawn(Program{Name: p.Name, Command: p.Command, EnvNames: p.EnvNames, Home: p.Home, HomeMaxBytes: p.HomeMaxBytes, Hosts: p.Hosts, Packs: p.Packs, Shared: p.Shared},
			&Open{Program: o.Program, HomeID: o.HomeID, Key: o.Key, Mode: o.Mode, Lifetime: o.Lifetime, Argv: o.Argv, Rows: o.Rows, Cols: o.Cols, Packs: o.Packs, Apart: o.Apart},
			c.Env, c.Place, c.Athanor)
		got, err := json.Marshal(req)
		if err != nil {
			t.Fatal(err)
		}
		// The version and type are the keeper client's to write, as its id
		// and attach are.
		var gotV map[string]any
		var wantV any
		_ = json.Unmarshal(got, &gotV)
		delete(gotV, "v")
		delete(gotV, "type")
		_ = json.Unmarshal(c.Request, &wantV)
		if !reflect.DeepEqual(any(gotV), wantV) {
			t.Errorf("%s: the spawn is\n%s\nthe vectors\n%s", c.Name, got, c.Request)
		}
		req.V, req.Type, req.ID = protocol.Version, protocol.TypeSpawn, "1"
		req.Attach = &protocol.Attach{Path: "/run/locus/attach.sock", Token: strings.Repeat("ab", 32)}
		line, err := json.Marshal(req)
		if err != nil {
			t.Fatal(err)
		}
		if _, rerr := protocol.ParseRequest(line); rerr != nil {
			t.Errorf("%s: the keeper refuses the spawn: %s", c.Name, rerr.Detail)
		}
	}
}

// An opened environment reads only when it names exactly the sync's
// programs and their variables, and its secrets are every credential.
func TestAnOpenedEnvironmentReadsAsTheVectorsSay(t *testing.T) {
	for _, c := range loadFunctions(t).Environments {
		var programs []Program
		for _, raw := range c.Programs {
			var p struct {
				Name     string   `json:"name"`
				EnvNames []string `json:"env_names"`
			}
			_ = json.Unmarshal(raw, &p)
			programs = append(programs, Program{Name: p.Name, EnvNames: p.EnvNames})
		}
		env, ok := ReadEnvironment([]byte(c.Plaintext), programs)
		if ok != c.OK {
			t.Errorf("%s: read %t", c.Name, ok)
			continue
		}
		if ok {
			want := slices.Clone(c.Secrets)
			sort.Strings(want)
			if got := Secrets(env); !slices.Equal(got, want) {
				t.Errorf("%s: secrets %v", c.Name, got)
			}
		}
	}
}

// Text that is no UTF-8 is replaced by maximal subpart, as Elixir's
// String.replace_invalid/1 replaces it.
func TestValidTextReplacesEachMaximalSubpart(t *testing.T) {
	for in, want := range map[string]string{
		"b\x81\xffc\xe2\x82d\xf0\x9f\x98": "b��c�d�",
		"\xed\xa0\x80":                    "���",
		"\xf4\x90\x80\x80":                "����",
		"\xc0\xaf":                        "��",
		"\xe2\x82\xac ok":                 "€ ok",
		"\xf0\x9f\x98":                    "�",
	} {
		if got := ValidText([]byte(in)); got != want {
			t.Errorf("ValidText(%q) is %q, not %q", in, got, want)
		}
	}
}

// Past the unread bound a holder with no entries left drops the stderr it
// keeps whole: cut to its last bytes, a status's tail would begin within a
// credential the cut split, which masking the cut part no longer finds.
func TestTheUnreadBoundDropsTheKeptStderrWholeNeverItsEnd(t *testing.T) {
	secret := "sk-canary-0123456789abcdef"
	b := NewBuffer(false)
	b.Stderr([]byte("error: token " + secret + " was refused\n"))
	if tail := b.StderrSnapshot().Tail(Masked([]string{secret})); strings.Contains(tail, "0123456789abcdef") {
		t.Fatalf("before the drop the tail shows it: %q", tail)
	}
	b.DropTo(b.Held() - 23)
	if tail := b.StderrSnapshot().Tail(Masked([]string{secret})); tail != "" || b.StderrKept() != 0 || b.Held() != 0 {
		t.Errorf("after the unread bound's drop the tail is %q, %d bytes kept", tail, b.StderrKept())
	}
	if b.StderrBytes() == 0 {
		t.Error("the bytes written are forgotten with the bytes kept")
	}
}

// An error names a member by its path, or a variable by its name, the
// names a body chose among them, and never a member's value.
func TestAnErrorNamesAMemberAndNeverAValue(t *testing.T) {
	for body, named := range map[string]string{
		`{"version":14,"type":"homes","whatever-the-sender-wrote":1}`: "whatever-the-sender-wrote",
		`{"version":14,"type":"sync","owner":{"athanor":"a","server":"s"},"e":1,"lease_ms":1,"idle_ms":1,"programs":[{"name":"p","command":"c","env_names":["LOCUS_WHATEVER"],"home":"scratch"}],"sealed":{"enc":"AA","ciphertext":"AA"}}`: "LOCUS_WHATEVER",
	} {
		if _, err := ReadControl([]byte(body)); err == nil || !strings.Contains(err.Error(), named) {
			t.Errorf("the error of a body naming %s is %v", named, err)
		}
	}
	for body, value := range map[string]string{
		`{"version":14,"type":"sync","owner":{"athanor":"a","server":"s"},"e":1,"lease_ms":1,"idle_ms":1,"programs":[{"name":"p","command":"run vault:secret-value-xyz","env_names":[],"home":"scratch"}],"sealed":{"enc":"AA","ciphertext":"AA"}}`: "secret-value-xyz",
		`{"version":14,"type":"remove_disk","athanor":"ath with VALUEXYZ"}`:                   "VALUEXYZ",
		`{"version":14,"type":"home","op":"reset","athanor":"a","home_id":"bad id VALUEXYZ"}`: "VALUEXYZ",
		`{"version":14,"type":"renew","lease_ms":"VALUEXYZ","owners":[]}`:                     "VALUEXYZ",
	} {
		if _, err := ReadControl([]byte(body)); err == nil || strings.Contains(err.Error(), value) {
			t.Errorf("the error of a body holding %s is %v", value, err)
		}
	}
}

// Past the unread bound a buffer drops its oldest entries, then the stderr
// it keeps whole, as the drop cases say.
func TestPastTheUnreadBoundABufferDropsAsTheVectorsSay(t *testing.T) {
	for _, c := range bufferCases(t, "drop") {
		b := NewBuffer(false)
		for _, l := range c.LinesIn {
			b.Append([]byte(l))
		}
		b.Stderr([]byte(c.StderrIn))
		b.DropTo(c.DropTo)
		var want struct {
			Count   int    `json:"count"`
			Dropped uint64 `json:"dropped"`
			Held    uint64 `json:"held"`
			Kept    uint64 `json:"kept_bytes"`
			Tail    string `json:"stderr_tail"`
		}
		_ = json.Unmarshal(c.Expect, &want)
		if b.Count() != want.Count || b.Dropped() != want.Dropped || b.Held() != want.Held || b.StderrKept() != want.Kept || b.StderrSnapshot().Tail(Masked(c.Secrets)) != want.Tail {
			t.Errorf("%s: %d entries, %d dropped, %d held, %d kept, tail %q", c.Name, b.Count(), b.Dropped(), b.Held(), b.StderrKept(), b.StderrSnapshot().Tail(Masked(c.Secrets)))
		}
	}
}

// What the process writes after its kept stderr was dropped is kept from
// the drop's instant, which can fall within a credential being written:
// the tail leaves out the masked front of a stream it did not keep whole.
func TestATailKeptFromADropShowsNoCredentialsEnd(t *testing.T) {
	secret := "sk-canary-0123456789abcdef"
	b := NewBuffer(false)
	b.Stderr([]byte("error: token sk-canary-01"))
	b.DropTo(b.Held() - 1)
	b.Stderr([]byte("23456789abcdef was refused\n"))
	if tail := b.StderrSnapshot().Tail(Masked([]string{secret})); strings.Contains(tail, "23456789abcdef") {
		t.Errorf("the tail after a drop is %q", tail)
	}
}

// A kept window's front can begin within a credential, and masking the
// window shortens it so its cut reaches back past the slack: the tail
// leaves out the masked front, so none of that credential shows.
func TestATailWhoseWindowBeginsWithinACredentialShowsNoneOfIt(t *testing.T) {
	secret := "sk-" + strings.Repeat("0123456789", 10)
	rest := strings.Repeat("\nAuthorization: Bearer "+secret, 50)
	front := secret[30:]
	b := NewBuffer(false)
	b.Stderr([]byte("token " + secret[:30]))
	b.Stderr([]byte(front + rest + strings.Repeat("z", StderrTailBytes+StderrTailSlackBytes-len(front)-len(rest))))
	if tail := b.StderrSnapshot().Tail(Masked([]string{"Bearer " + secret})); strings.Contains(tail, secret[30:60]) {
		t.Errorf("the tail begins %q", tail[:80])
	}
	whole := NewBuffer(false)
	whole.Stderr([]byte("short and whole"))
	if got := whole.StderrSnapshot().Tail(nil); got != "short and whole" {
		t.Errorf("a short stream kept whole shows %q", got)
	}
}

// credentialOf is n bytes of a credential's alphabet, the same for a seed.
func credentialOf(n int, seed int64) string {
	r := rand.New(rand.NewSource(seed))
	const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
	b := make([]byte, n)
	for i := range b {
		b[i] = alphabet[r.Intn(len(alphabet))]
	}
	return string(b)
}

// partGrownTail is the tail of a stream cut one byte into a 9,000-byte
// value that holds an 8-byte value of the same owner at each of at: the
// part kept grows by two bytes for each as masked.
func partGrownTail(seed int64, at []int) (string, string) {
	short := "us-east1"
	long := credentialOf(9_000, seed)
	for _, i := range at {
		long = long[:i] + short + long[i+len(short):]
	}
	log := long[1:] + "\n"
	b := NewBuffer(false)
	b.Stderr([]byte("t" + long[:1]))
	b.Stderr([]byte(log + strings.Repeat("z", StderrTailBytes+StderrTailSlackBytes-len(log))))
	return b.StderrSnapshot().Tail(Masked([]string{long, short})), long
}

// A value masked inside a part of a credential lengthens it as masked, so
// the tail leaves out enough for the longest value's part grown by ten
// over eight: none of it shows, once or a hundred times over.
func TestATailWhosePartGrowsByAValueMaskedInsideItShowsNoneOfIt(t *testing.T) {
	tail, long := partGrownTail(2, []int{4_000})
	if strings.Contains(tail, long[len(long)-1:]+"\n") {
		t.Errorf("the tail begins %q: the long value's last byte", tail[:4])
	}
}

func TestATailWhosePartGrowsByAHundredValuesShowsNoneOfIt(t *testing.T) {
	at := make([]int, 100)
	for i := range at {
		at[i] = 100 + i*20
	}
	tail, long := partGrownTail(3, at)
	if shown := strings.Index(tail, "\n"); shown > 0 && strings.HasSuffix(long, tail[:shown]) {
		t.Errorf("the tail begins with the long value's last %d bytes", shown)
	}
}
