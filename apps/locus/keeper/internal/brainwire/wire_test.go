// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package brainwire

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"testing"
	"unicode/utf8"

	"github.com/cyfr/locus/keeper/internal/wire/locusbackends"
)

type wireVectors struct {
	Version       int                 `json:"version"`
	MaxLineBytes  int                 `json:"max_line_bytes"`
	MaxLineValues int                 `json:"max_line_values"`
	MaxIDBytes    int                 `json:"max_id_bytes"`
	MaxList       int                 `json:"max_list"`
	MaxDetail     int                 `json:"max_detail_bytes"`
	MaxQuestion   int                 `json:"max_question_bytes"`
	MaxOptions    int                 `json:"max_options"`
	QuestionKinds []string            `json:"question_kinds"`
	OptionKinds   []string            `json:"option_kinds"`
	FieldTypes    []string            `json:"field_types"`
	Formats       []string            `json:"formats"`
	Outcomes      []string            `json:"outcomes"`
	VersionWait   int64               `json:"version_wait_ms"`
	UpdateWait    int64               `json:"update_wait_ms"`
	SignInWord    string              `json:"sign_in_word"`
	Config        map[string]string   `json:"config"`
	Counts        []string            `json:"counts"`
	Accountings   []string            `json:"accountings"`
	Stops         []string            `json:"stops"`
	Phases        []string            `json:"phases"`
	Accounts      []string            `json:"accounts"`
	Programs      []string            `json:"programs"`
	Changes       []string            `json:"changes"`
	Offers        []string            `json:"offers"`
	StatusWait    int64               `json:"status_wait_ms"`
	ModelsWait    int64               `json:"models_wait_ms"`
	ErrorTypes    []string            `json:"error_types"`
	Blocks        []json.RawMessage   `json:"blocks"`
	MediaTypes    map[string][]string `json:"media_types"`
	Native        []string            `json:"native"`
	Endings       []string            `json:"endings"`
	Refusals      []string            `json:"refusals"`
	Providers     []string            `json:"providers"`
	Methods       []string            `json:"methods"`
	Unsents       []string            `json:"unsents"`
	MaxPath       int                 `json:"max_path_bytes"`
	MaxHeaders    int                 `json:"max_headers"`
	MaxHeadersAll int                 `json:"max_headers_bytes"`
	MaxData       int                 `json:"max_data_bytes"`
	MaxRequest    int                 `json:"max_request_bytes"`
	MaxRequests   int                 `json:"max_requests"`
	Kinds         []string            `json:"kinds"`
	Tools         struct {
		MaxToolsBytes int `json:"max_tools_bytes"`
		Cases         []struct {
			Name        string         `json:"name"`
			Tool        map[string]any `json:"tool"`
			Description []any          `json:"description"`
			Pad         int            `json:"pad"`
			ToolsBytes  int            `json:"tools_bytes"`
		} `json:"cases"`
		Lists []struct {
			Name       string `json:"name"`
			Pads       []int  `json:"pads"`
			ToolsBytes int    `json:"tools_bytes"`
			Fits       bool   `json:"fits"`
		} `json:"lists"`
	} `json:"tools"`
	Commands map[string]vector `json:"commands"`
	Events   map[string]vector `json:"events"`
	UUID     struct {
		Prefix string `json:"prefix"`
		Cases  []struct {
			ID   string `json:"id"`
			UUID string `json:"uuid"`
		} `json:"cases"`
	} `json:"uuid"`
	Read []struct {
		Name   string         `json:"name"`
		From   string         `json:"from"`
		Line   string         `json:"line"`
		Masked bool           `json:"masked"`
		Reads  map[string]any `json:"reads"`
	} `json:"read"`
	Refuse []struct {
		Name      string `json:"name"`
		From      string `json:"from"`
		Line      string `json:"line"`
		LineBytes int    `json:"line_bytes"`
		Reason    string `json:"reason"`
	} `json:"refuse"`
	Asks []struct {
		Name   string `json:"name"`
		Values int    `json:"values"`
		Depth  int    `json:"depth"`
		Reads  bool   `json:"reads"`
	} `json:"asks"`
	ReasonCut struct {
		Examples []struct {
			Kind   string `json:"kind"`
			Words  string `json:"words"`
			Bound  int    `json:"bound"`
			Reason string `json:"reason"`
		} `json:"examples"`
	} `json:"reason_cut"`
	ProgramVersion struct {
		Pattern  string   `json:"pattern"`
		MaxBytes int      `json:"max_bytes"`
		Valid    []string `json:"valid"`
		Invalid  []string `json:"invalid"`
	} `json:"program_version"`
}

type vector struct {
	Fields   []string          `json:"fields"`
	Optional []string          `json:"optional"`
	Types    map[string]string `json:"types"`
	Example  json.RawMessage   `json:"example"`
}

func loadWireVectors(t *testing.T) wireVectors {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "..", "contracts", "vectors", "brain_wire.json"))
	if err != nil {
		t.Fatal(err)
	}
	var v wireVectors
	if err := json.Unmarshal(data, &v); err != nil {
		t.Fatal(err)
	}
	return v
}

var typeNames = map[fieldType]string{
	tID: "id", tString: "string", tDetail: "detail", tCount: "count", tBoolean: "boolean", tObject: "object", tIDs: "ids",
	tStrings: "strings", tContent: "content", tTools: "tools", tConfig: "config", tCounts: "counts",
	tModels: "models", tChoices: "choices", tModelCounts: "model_counts", tPhase: "phase", tErrorType: "error_type",
	tAccounting: "accounting", tStop: "stop", tAccount: "account", tSignedOut: "signed_out", tRefusal: "refusal", tProgram: "program", tChange: "change", tOffers: "offers", tWhy: "why", tKind: "kind",
	tPlan: "plan", tText: "text", tQuestionKind: "question_kind", tOptions: "options", tAbout: "about", tForm: "form", tOutcome: "outcome",
	tKeys: "keys", tProvider: "provider", tMethod: "method", tPath: "path", tHeaders: "headers", tData: "data", tStatus: "status", tUnsent: "unsent",
}

func specOf(s Spec) vector {
	types := map[string]string{}
	for name, ft := range s.types {
		types[name] = typeNames[ft]
	}
	optional := s.optional
	if optional == nil {
		optional = []string{}
	}
	return vector{Fields: s.fields, Optional: optional, Types: types}
}

// askOf is an ask of so many values, or as deep.
func askOf(values, depth int) *Event {
	much := "[" + strings.Repeat("[", depth-3) + strings.Repeat("]", depth-3) + "]"
	if values > 0 {
		// The line, its five members and the arguments' one.
		much = "[" + strings.TrimSuffix(strings.Repeat("0,", values-7), ",") + "]"
	}
	return NewEvent("ask").Set("gen", 1).Set("ask", "a").Set("name", "run_start").Set("arguments", json.RawMessage(`{"a":`+much+`}`))
}

func TestAnAskIsWrittenWithAsMuchAsCYFRReadsOfOne(t *testing.T) {
	v := loadWireVectors(t)
	if len(v.Asks) == 0 {
		t.Fatal("no asks")
	}
	for _, c := range v.Asks {
		_, err := EncodeEvent(askOf(c.Values, max(c.Depth, 3)))
		if c.Reads && err != nil || !c.Reads && !errors.Is(err, ErrTooLarge) {
			t.Errorf("%s: %v", c.Name, err)
		}
	}
}

// Why a command was not done can end in anything the system or a program
// says. It is written within its bound, its kind kept.
func TestWhateverARefusalSaysIsWrittenWithinItsBound(t *testing.T) {
	for _, c := range []struct{ said, begins, ends string }{
		{"It did not start: no such file.", "It did not start: no such file.", ""},
		{"It did not start: " + strings.Repeat("x", 1<<20), "It did not start: xxx", cutMark},
		{"It did not start: " + strings.Repeat("a line\n", 1<<16) + "quota exhausted", "It did not start: " + cutMark + "\n", "quota exhausted"},
		{strings.Repeat("é", 1<<20), "éé", cutMark},
		{strings.Repeat("\xffa", MaxDetailBytes), "\uFFFDa\uFFFDa", cutMark},
		// A terminal's code is no words, wherever the cut would fall and
		// whatever is in it.
		{strings.Repeat("x", MaxDetailBytes-5) + "\x1b]0;A\x07 and more", "xxx", "x a" + cutMark},
		{strings.Repeat("x", MaxDetailBytes-5) + "\x1b[31m and more", "xxx", "x a" + cutMark},
		{"\x1b]0;a: b\x07" + strings.Repeat("x", MaxDetailBytes+1), "xxx", "x" + cutMark},
	} {
		var out bytes.Buffer
		if err := NewConn("test", &out, io.Discard).Refuse("r", c.said); err != nil {
			t.Fatalf("%.40q is not written: %v", c.said, err)
		}
		_, members, err := ReadLine(bytes.TrimSuffix(out.Bytes(), []byte("\n")), Events)
		if err != nil {
			t.Fatal(err)
		}
		if got := Str(members, "reason"); len(got) > MaxDetailBytes || !strings.HasPrefix(got, c.begins) || !strings.HasSuffix(got, c.ends) {
			t.Errorf("%.40q is written as %.80q, %d bytes", c.said, got, len(got))
		}
	}
}

// A program can be given a credential, and what it says is masked before its
// holder reads it. What was within its bound as it was written is so still by
// the holder's count, which takes each mask as one byte.
func TestWhatIsMaskedOnItsWayIsWithinItsBoundStill(t *testing.T) {
	for _, secret := range []string{"demo1234", "demo-demo-demo-1234"} {
		words := strings.Repeat(secret+" ", 8)
		words += strings.Repeat("x", MaxDetailBytes-len("It failed: ")-len(words))
		sentence := Reason("It failed", []byte(words))
		if len(sentence) != MaxDetailBytes {
			t.Fatalf("%d bytes", len(sentence))
		}
		var out bytes.Buffer
		c := NewConn("test", &out, io.Discard)
		failed := NewEvent("error").Set("type", "provider_error").Set("message", sentence)
		text := sentence + strings.Repeat("x", MaxQuestionBytes-MaxDetailBytes)
		asked := NewEvent("question").Set("question", "q").Set("kind", "choice").Set("text", text).Set("decline", true).
			Set("options", []map[string]string{{"id": "a", "label": "Yes", "is": "allow_once"}})
		if err := errors.Join(c.Refuse("r", sentence), c.Emit(failed), c.Emit(asked)); err != nil {
			t.Fatal(err)
		}
		lines, killed := locusbackends.NewLines([]string{secret}).Write(out.Bytes())
		if killed || len(lines) != 3 {
			t.Fatalf("%d lines, killed %v", len(lines), killed)
		}
		for _, line := range lines {
			if strings.Contains(line, secret) || strings.Count(line, "[REDACTED]") != 8 {
				t.Errorf("%.80q is not masked", line)
			}
			counted := strings.ReplaceAll(line, "[REDACTED]", "*")
			if _, _, err := ReadLine([]byte(counted), Events); err != nil {
				t.Errorf("%.80q: %v", line, err)
			}
		}
	}
}

func sorted(s []string) []string {
	out := append([]string{}, s...)
	sort.Strings(out)
	return out
}

func TestTheWiresBoundsAndVocabulariesAreTheVectors(t *testing.T) {
	v := loadWireVectors(t)
	if v.Version != Version || v.MaxLineBytes != MaxLineBytes || v.MaxLineValues != MaxLineValues || v.MaxIDBytes != MaxIDBytes || v.MaxList != MaxList ||
		v.MaxDetail != MaxDetailBytes || v.VersionWait != VersionWait.Milliseconds() || v.UpdateWait != UpdateWait.Milliseconds() {
		t.Fatalf("the vectors' version and bounds are %d, %d, %d, %d, %d, %d, %d", v.Version, v.MaxLineBytes, v.MaxIDBytes, v.MaxList, v.MaxDetail, v.VersionWait, v.UpdateWait)
	}
	if v.StatusWait != StatusWait.Milliseconds() || v.ModelsWait != ModelsWait.Milliseconds() || v.SignInWord != SignInWord {
		t.Fatalf("the bounds of a status and a listing and a sign-in's word are the vectors': %d, %d, %q", v.StatusWait, v.ModelsWait, v.SignInWord)
	}
	config := map[string]string{}
	for name, ft := range configTypes {
		config[name] = typeNames[ft]
	}
	if !reflect.DeepEqual(config, v.Config) || !reflect.DeepEqual(CountNames, v.Counts) ||
		!reflect.DeepEqual(accountings, v.Accountings) || !reflect.DeepEqual(stops, v.Stops) ||
		!reflect.DeepEqual(phases, v.Phases) || !reflect.DeepEqual(accounts, v.Accounts) ||
		!reflect.DeepEqual(programs, v.Programs) || !reflect.DeepEqual(changes, v.Changes) || !reflect.DeepEqual(offers, v.Offers) || !reflect.DeepEqual(errorTypes, v.ErrorTypes) ||
		!reflect.DeepEqual(mediaTypes, v.MediaTypes) || !reflect.DeepEqual(nativeEvents, v.Native) ||
		!reflect.DeepEqual(whyCodes(), v.Endings) || !reflect.DeepEqual(refusals, v.Refusals) || !reflect.DeepEqual(kinds, v.Kinds) {
		t.Fatal("the configuration, counts, accountings, stops, phases, accounts, error types, media types, native events, endings and kinds are the vectors'")
	}
	if v.MaxQuestion != MaxQuestionBytes || v.MaxOptions != MaxOptions || !reflect.DeepEqual(questionKinds, v.QuestionKinds) ||
		!reflect.DeepEqual(optionKinds, v.OptionKinds) || !reflect.DeepEqual(fieldTypes, v.FieldTypes) || !reflect.DeepEqual(formats, v.Formats) || !reflect.DeepEqual(outcomes, v.Outcomes) {
		t.Fatal("a question's bounds, kinds, option kinds, field types and a reply's outcomes are the vectors'")
	}
	if !reflect.DeepEqual(Providers, v.Providers) || !reflect.DeepEqual(Methods, v.Methods) || !reflect.DeepEqual(unsents, v.Unsents) ||
		v.MaxPath != MaxPathBytes || v.MaxHeaders != MaxHeaders || v.MaxHeadersAll != MaxHeadersBytes || v.MaxData != MaxDataBytes ||
		v.MaxRequest != MaxRequestBytes || v.MaxRequests != MaxRequests {
		t.Fatal("the providers, the methods and the ends of a request and its bounds are the vectors'")
	}
	if v.UUID.Prefix != uuidPrefix {
		t.Fatalf("the uuid's prefix is the vectors': %q", v.UUID.Prefix)
	}
	for _, c := range v.UUID.Cases {
		if got := PostUUID(c.ID); got != c.UUID {
			t.Fatalf("the uuid of %q is %s, the vectors say %s", c.ID, got, c.UUID)
		}
	}
	for _, block := range v.Blocks {
		if !BlockOK(block) {
			t.Fatalf("every block the vectors show reads: %s", block)
		}
	}
}

func TestEveryMessageIsTheVectorsAndItsExampleReads(t *testing.T) {
	v := loadWireVectors(t)
	for direction, pair := range map[string]struct {
		ours   map[string]Spec
		theirs map[string]vector
	}{"commands": {Commands, v.Commands}, "events": {Events, v.Events}} {
		if len(pair.ours) != len(pair.theirs) {
			t.Fatalf("the %s are the vectors' %d", direction, len(pair.theirs))
		}
		for name, s := range pair.ours {
			want, ok := pair.theirs[name]
			if !ok {
				t.Fatalf("the vectors name no %s %s", direction, name)
			}
			got := specOf(s)
			if !reflect.DeepEqual(got.Fields, want.Fields) || !reflect.DeepEqual(sorted(got.Optional), sorted(want.Optional)) || !reflect.DeepEqual(got.Types, want.Types) {
				t.Fatalf("%s %s is %v, the vectors' %v", direction, name, got, want)
			}
			if _, _, err := ReadLine(want.Example, pair.ours); err != nil {
				t.Fatalf("the example of %s %s reads (%v): %s", direction, name, err, want.Example)
			}
		}
	}
}

func TestTheVectorsLinesReadAsTheySay(t *testing.T) {
	v := loadWireVectors(t)
	of := map[string]map[string]Spec{"holder": Commands, "driver": Events}
	for _, c := range v.Read {
		if c.Masked {
			// Its holder's to read. A driver holds what it writes to every byte.
			if _, _, err := ReadLine([]byte(c.Line), of[c.From]); !errors.Is(err, ErrUnreadable) {
				t.Fatalf("%s is no line of a driver's: %v", c.Name, err)
			}
			continue
		}
		_, members, err := ReadLine([]byte(c.Line), of[c.From])
		if err != nil {
			t.Fatalf("%s: %v", c.Name, err)
		}
		got := map[string]any{}
		for name, raw := range members {
			var value any
			_ = json.Unmarshal(raw, &value)
			got[name] = value
		}
		if !reflect.DeepEqual(got, c.Reads) {
			t.Fatalf("%s reads as %v, the vectors say %v", c.Name, got, c.Reads)
		}
	}
	reasons := map[string]error{"unreadable": ErrUnreadable, "unknown": ErrUnknown, "too_large": ErrTooLarge}
	for _, c := range v.Refuse {
		line := []byte(c.Line)
		if c.LineBytes > 0 {
			prefix := `{"t":"said","gen":0,"message":"m","text":"`
			line = []byte(prefix + strings.Repeat("x", c.LineBytes-len(prefix)-2) + `"}`)
			if len(line) != c.LineBytes {
				t.Fatalf("%s is %d bytes", c.Name, len(line))
			}
		}
		if _, _, err := ReadLine(line, of[c.From]); !errors.Is(err, reasons[c.Reason]) {
			t.Fatalf("%s is refused %s: %v", c.Name, c.Reason, err)
		}
	}
}

func TestEveryEventTheDriverWritesReadsAsTheWires(t *testing.T) {
	// encodeEvent holds an event to the wire before it is written: one it
	// does not read is never written.
	if _, err := EncodeEvent(NewEvent("own").Set("gen", 0).Set("name", "Bash").Set("phase", "running")); err == nil {
		t.Fatal("an event the wire does not read is not encoded")
	}
	line, err := EncodeEvent(NewEvent("accepted").Set("id", "p<1>&"))
	if err != nil || string(line) != `{"t":"accepted","id":"p<1>&"}` {
		t.Fatalf("an event is written in its members' order, unescaped: %s %v", line, err)
	}
}

// builtTool is a vector's tool: its description, when the vector names
// [text, times], that text so many times, and pad letters y as its
// parameters' description.
func builtTool(t *testing.T, tool map[string]any, description []any, pad int) map[string]any {
	t.Helper()
	raw, _ := json.Marshal(tool)
	built := map[string]any{}
	if err := json.Unmarshal(raw, &built); err != nil {
		t.Fatal(err)
	}
	if len(description) == 2 {
		built["description"] = strings.Repeat(description[0].(string), int(description[1].(float64)))
	}
	if pad > 0 {
		built["parameters"].(map[string]any)["description"] = strings.Repeat("y", pad)
	}
	return built
}

func TestEachToolAndListTakesTheBytesTheVectorsSay(t *testing.T) {
	v := loadWireVectors(t)
	if v.Tools.MaxToolsBytes != MaxToolsBytes {
		t.Fatalf("a start's tools are bounded as the vectors say: %d", v.Tools.MaxToolsBytes)
	}
	read := func(name string, built map[string]any) Tool {
		raw, _ := Marshal(built)
		var tool Tool
		if err := json.Unmarshal(raw, &tool); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		return tool
	}
	for _, c := range v.Tools.Cases {
		tool := read(c.Name, builtTool(t, c.Tool, c.Description, c.Pad))
		if got, err := ToolsBytes([]Tool{tool}); err != nil || got != c.ToolsBytes {
			t.Fatalf("%s takes %d bytes in a list, the vectors say %d (%v)", c.Name, got, c.ToolsBytes, err)
		}
	}
	for _, l := range v.Tools.Lists {
		tools := make([]Tool, 0, len(l.Pads))
		for _, pad := range l.Pads {
			tools = append(tools, read(l.Name, builtTool(t, map[string]any{"name": "t", "description": "", "parameters": map[string]any{}}, nil, pad)))
		}
		if got, err := ToolsBytes(tools); err != nil || got != l.ToolsBytes || (got <= MaxToolsBytes) != l.Fits {
			t.Fatalf("%s take %d bytes, the vectors say %d, fitting %v (%v)", l.Name, got, l.ToolsBytes, l.Fits, err)
		}
	}
}

func TestADetailIsCutBetweenCharactersToItsBound(t *testing.T) {
	short := "ls -l notes"
	if Detail(short) != short {
		t.Fatalf("a detail within its bound is the text: %q", Detail(short))
	}
	// 2047 bytes of x and a character of three: the bound falls inside it.
	text := strings.Repeat("x", MaxDetailBytes-1) + "€" + "tail"
	got := Detail(text)
	if got != strings.Repeat("x", MaxDetailBytes-1) || !utf8.ValidString(got) {
		t.Fatalf("a detail past its bound is cut before the character the bound falls in: %d bytes", len(got))
	}
	at := strings.Repeat("é", MaxDetailBytes/2)
	if Detail(at) != at || Detail(at+"x") != at {
		t.Fatal("a detail of two-byte characters at its bound is whole, and one byte past it is cut back to it")
	}
	if !utf8.ValidString(Detail("a\xffb")) {
		t.Fatal("a detail is UTF-8")
	}
	line, err := EncodeEvent(NewEvent("own").Set("gen", 0).Set("call", "c").Set("name", "edit").Set("kind", KindEdit).Set("phase", "end").Set("detail", Detail(text+text)))
	if err != nil || len(line) == 0 {
		t.Fatalf("a cut detail reads: %v", err)
	}
}

func TestACallIsTheHarnesssIdOrOneDerivedFromIt(t *testing.T) {
	cursor := "call-0734ac1a-0\nfc_ee1556ff_0"
	if CallID(cursor) != cursor {
		t.Fatal("an id the wire takes, a newline in it, is carried as written")
	}
	long := strings.Repeat("a", MaxIDBytes+1)
	if got := CallID(long); !IsID(got) || got != CallID(long) || got == CallID(long+"b") {
		t.Fatalf("an id past the wire's bound is carried as one derived from it, the same for the same id: %q", got)
	}
}

// A reason is the driver's kind and the program's own words after it, the
// whole at most the detail bound: whole lines go from the start, a mark of
// the cut on its own line where they stood, and the program's last lines,
// where it says why it stopped, are kept; a program that said nothing
// leaves the kind alone, ended.
func TestAReasonIsTheKindAndTheProgramsLastWordsWithinTheBound(t *testing.T) {
	if got := Reason("Stand-in did not answer CYFR's listing", []byte("  \n")); got != "Stand-in did not answer CYFR's listing." {
		t.Fatalf("no words, the kind alone: %q", got)
	}
	if got := Reason("Stand-in did not answer CYFR's listing", []byte("starting\nquota exhausted\n")); got != "Stand-in did not answer CYFR's listing: starting\nquota exhausted" {
		t.Fatalf("the kind, then the words: %q", got)
	}
	words := strings.Repeat("é é\n", MaxDetailBytes) + "Resets at 12:35 AM"
	long := Reason("Stand-in reported a limit", []byte(words))
	if len(long) > MaxDetailBytes || len(long) < MaxDetailBytes-len("é é\n") || !utf8.ValidString(long) ||
		!strings.HasPrefix(long, "Stand-in reported a limit: …\né é\n") || !strings.HasSuffix(long, "\né é\nResets at 12:35 AM") {
		t.Fatalf("whole lines cut from the start to the bound, the mark in it, the last lines kept: %d %q", len(long), long[len(long)-40:])
	}
	// One line alone past the bound keeps its start, its end lost.
	long = Reason("Stand-in reported a limit", []byte(strings.Repeat("é", MaxDetailBytes)+" Resets at 12:35 AM"))
	if len(long) > MaxDetailBytes || !utf8.ValidString(long) || !strings.HasPrefix(long, "Stand-in reported a limit: éé") || !strings.HasSuffix(long, "é…") {
		t.Fatalf("one line past the bound is kept from its start, the mark at its end: %d %q", len(long), long[len(long)-40:])
	}
}

// Each of the vector's examples of the cut is what Reason's rule makes
// within the example's bound.
func TestAReasonIsCutAsTheVectorsExamplesSay(t *testing.T) {
	examples := loadWireVectors(t).ReasonCut.Examples
	if len(examples) == 0 {
		t.Fatal("the vector holds examples of the cut")
	}
	for _, e := range examples {
		if got := reasonWithin(e.Kind, []byte(e.Words), e.Bound); got != e.Reason || len(got) > e.Bound {
			t.Errorf("%q within %d is %q, not %q", e.Words, e.Bound, got, e.Reason)
		}
	}
}

// A credential the bound reaches keeps its head, which is what the holder
// knows it by: the driver cannot mask it.
func TestAReasonKeepsACredentialWholeOrLeavesItOut(t *testing.T) {
	const kind = "Stand-in reported a limit"
	secret := "whsec_" + strings.Repeat("A", 32)
	words := secret + " " + strings.Repeat("x", MaxDetailBytes-len(kind)-2-1-32)
	got := Reason(kind, []byte(words))
	if strings.Contains(got, strings.Repeat("A", 8)) && !strings.Contains(got, secret) {
		t.Fatalf("the credential lost its head: %d bytes, %.61s", len(got), got)
	}
	if len(got) > MaxDetailBytes || !utf8.ValidString(got) || got != kind+": "+words[:MaxDetailBytes-len(kind)-2-len(cutMark)]+cutMark {
		t.Fatalf("its one line is kept from its start within the bound: %d bytes, %.61s", len(got), got)
	}
}

// No cut takes a credential's head and leaves its value: each carrier the
// holder masks by its head, a line long enough that the bound falls just
// past the head, keeps its head before its value or loses both.
func TestACutNeverKeepsACredentialsValueWithoutItsHead(t *testing.T) {
	const kind = "Stand-in did not answer CYFR's listing"
	for _, carrier := range []string{"Cookie: ", "Set-Cookie: ", "Authorization: ", "Proxy-Authorization: ", "Bearer "} {
		value := "SAMPLE-ONLY-123"
		if strings.Contains(carrier, "Cookie") {
			value = "session=" + value
		}
		padding := MaxDetailBytes - len(kind) - 2 - len(cutMark) - len(value) - 1
		got := Reason(kind, []byte(carrier+value+" "+strings.Repeat("x", padding)))
		if len(got) > MaxDetailBytes || strings.Contains(got, "SAMPLE-ONLY") && !strings.Contains(got, carrier+value) {
			t.Errorf("%q: the value without its head: %d bytes, %.79s", carrier, len(got), got)
		}
	}
}

// A reason holds the program's words as plain text: a terminal's control
// sequences, its colours and a window title among them, and every control
// character but a newline and a tab are taken out before the bound.
func TestAReasonIsPlainText(t *testing.T) {
	got := Reason("Stand-in failed", []byte("\x1b[1;31mquota\x1b[0m exhausted\r\n\x07line\ttwo\x1b]0;title\x07 three\x1b]2;t\x1b\\ four\x1b(B\x7f\u009b\u0085"))
	if got != "Stand-in failed: quota exhausted\nline\ttwo three four" {
		t.Fatalf("plain text, its newline and tab kept: %q", got)
	}
	coloured := strings.Repeat("\x1b[31mx\x1b[0m ", MaxDetailBytes)
	if got := Reason("Stand-in failed", []byte(coloured)); len(got) > MaxDetailBytes || strings.Contains(got, "\x1b") || strings.Count(got, "x") < MaxDetailBytes/3 {
		t.Fatalf("the bound holds the plain words: %d %q", len(got), got[:40])
	}
}

func TestADetailSaysWhatARunDoesOrDid(t *testing.T) {
	if got := InputDetail(json.RawMessage(`{"CommandLine":"ls -l","Path":"/w","toolSummary":"List"}`), "CommandLine", "Path"); got != "ls -l" {
		t.Fatalf("an input naming a command where the program puts one is its command: %q", got)
	}
	if got := InputDetail(json.RawMessage(`{"Path":"/w/a.txt","Target":"x"}`), "CommandLine", "Path"); got != "/w/a.txt" {
		t.Fatalf("else it is what the run acts on: %q", got)
	}
	if got := InputDetail(json.RawMessage(`{ "pattern": "x" }`), "CommandLine", "Path"); got != `{"pattern":"x"}` {
		t.Fatalf("any other input is its compact JSON: %q", got)
	}
	if InputDetail(json.RawMessage(`{}`), "command", "") != "" || InputDetail(nil, "command", "") != "" || InputDetail(json.RawMessage(`"x"`), "command", "") != "" {
		t.Fatal("an empty input, or none, is no detail")
	}
	got := ChangeDetail([]Change{{"/w/a.txt", "alpha\nbeta\ngamma\n", "alpha\nBETA\ngamma\n"}, {"/w/new.txt", "", "hello\n"}})
	if got != "/w/a.txt\n-beta\n+BETA\n/w/new.txt\n+hello" {
		t.Fatalf("a change is its path and the lines that differ: %q", got)
	}
	if got := ChangeDetail([]Change{{"/w/n.txt", "", "x"}}); got != "/w/n.txt\n+x" {
		t.Fatalf("a new file's change is its lines, all new: %q", got)
	}
	if got := ChangeDetail([]Change{{"/w/big.txt", "", strings.Repeat("€", MaxDetailBytes)}}); len(got) > MaxDetailBytes || !utf8.ValidString(got) {
		t.Fatalf("a change past the bound is cut between characters: %d bytes", len(got))
	}
}
