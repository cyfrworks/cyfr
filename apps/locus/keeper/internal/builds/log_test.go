// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"unicode/utf8"

	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

// logVector is the vector's log section and its counted section, which
// the builder's log and its grant are held to.
type logVector struct {
	Log struct {
		Cases []struct {
			Name  string `json:"name"`
			Lines []struct {
				Stage   string          `json:"stage"`
				Message json.RawMessage `json:"message"`
			} `json:"lines"`
			Admitted       []string `json:"admitted" wire:"optional"`
			AdmittedSHA256 string   `json:"admitted_sha256" wire:"optional"`
			AdmittedLines  int      `json:"admitted_lines"`
			Charged        int      `json:"charged"`
		} `json:"cases"`
		CutMessage   string          `json:"cut_message"`
		PieceBytes   int             `json:"piece_bytes"`
		ReserveBytes int             `json:"reserve_bytes"`
		Sentences    json.RawMessage `json:"sentences"`
	} `json:"log"`
	Counted map[string]int `json:"counted"`
}

func loadLogVector(t *testing.T) logVector {
	t.Helper()
	var all struct {
		Log     json.RawMessage `json:"log"`
		Counted json.RawMessage `json:"counted"`
	}
	wiretest.Load(t, "locus_builds.json", &all)
	var v logVector
	wiretest.Value(t, all.Log, &v.Log)
	wiretest.Value(t, all.Counted, &v.Counted)
	return v
}

// The log's bounds are the vector's (diagnostics_test.exs:189).
func TestTheLogsBoundsAreTheVectors(t *testing.T) {
	v := loadLogVector(t)
	if pieceBytes != v.Log.PieceBytes || reserveBytes != v.Log.ReserveBytes || cutMessage != v.Log.CutMessage {
		t.Fatalf("pieces of %d, a reserve of %d, cut %q; the vector's %d, %d, %q",
			pieceBytes, reserveBytes, cutMessage, v.Log.PieceBytes, v.Log.ReserveBytes, v.Log.CutMessage)
	}
}

// Every case's lines are admitted to one budget as the vector says: the
// lines, their charge as their encoded bytes with their newlines, the
// cut and the reserve (diagnostics_test.exs:199).
func TestEveryLogCaseIsAdmittedAsTheVectorSays(t *testing.T) {
	v := loadLogVector(t)
	for _, c := range v.Log.Cases {
		var b budget
		var admitted []string
		for _, l := range c.Lines {
			for _, line := range b.admit(l.Stage, wiretest.Text(t, l.Message)) {
				admitted = append(admitted, string(line))
			}
		}
		charged := 0
		for _, line := range admitted {
			charged += len(line) + 1
		}
		if len(admitted) != c.AdmittedLines || charged != c.Charged || b.admitted != c.Charged {
			t.Errorf("%s: %d lines charged %d (budget %d); the vector's %d charged %d",
				c.Name, len(admitted), charged, b.admitted, c.AdmittedLines, c.Charged)
		}
		switch {
		case c.Admitted != nil:
			if strings.Join(admitted, "\n") != strings.Join(c.Admitted, "\n") || len(admitted) != len(c.Admitted) {
				t.Errorf("%s: admitted %q; the vector's %q", c.Name, admitted, c.Admitted)
			}
		case wiretest.SHA256(strings.Join(admitted, "\n")) != c.AdmittedSHA256:
			t.Errorf("%s: the admitted lines are not the vector's", c.Name)
		}
	}
}

// A line is its stage and its message, and an empty message is no line
// (diagnostics_test.exs:44).
func TestALineIsItsStageAndMessageAndAnEmptyMessageIsNone(t *testing.T) {
	var b budget
	lines := b.admit(stageOutput, "Compiling vector v0.1.0")
	want, _ := builderprotocol.EncodeProgress(stageOutput, "Compiling vector v0.1.0")
	if len(lines) != 1 || string(lines[0]) != string(want) {
		t.Fatalf("%q, want %q", lines, want)
	}
	if lines := b.admit(stageOutput, ""); lines != nil {
		t.Fatalf("an empty message made %q", lines)
	}
}

// Bytes that are not UTF-8 are replaced, so the line encodes
// (diagnostics_test.exs:54).
func TestBytesThatAreNoUTF8AreReplaced(t *testing.T) {
	var b budget
	lines := b.admit(stageOutput, "ok \xff\xfe still")
	var p struct {
		Message string `json:"message"`
	}
	if len(lines) != 1 || json.Unmarshal(lines[0], &p) != nil || p.Message != "ok �� still" {
		t.Fatalf("%q", lines)
	}
}

// A line longer than the wire's bound goes out in pieces cut between
// characters, each within the bound with its stage (diagnostics_test.exs:62).
func TestALongLineGoesOutInPiecesCutBetweenCharacters(t *testing.T) {
	var b budget
	message := strings.Repeat("é", 65_536)
	lines := b.admit(stageOutput, message)
	if len(lines) != 3 {
		t.Fatalf("%d pieces, want 3", len(lines))
	}
	var joined strings.Builder
	for _, line := range lines {
		var p struct {
			Message string `json:"message"`
		}
		if err := json.Unmarshal(line, &p); err != nil {
			t.Fatal(err)
		}
		if !utf8.ValidString(p.Message) || len(stageOutput+": "+p.Message) > builderprotocol.MaxLineBytes {
			t.Fatalf("a piece of %d bytes", len(p.Message))
		}
		joined.WriteString(p.Message)
	}
	if joined.String() != message {
		t.Fatal("the pieces do not rejoin to the line")
	}
}

// A build's log stops at its budget behind one line saying so, and stays
// stopped; the builder's own lines still come from the reserve, and the
// whole stays within the log's bound (diagnostics_test.exs:77).
func TestABuildsLogStopsAtItsBudgetBehindOneLineAndStaysStopped(t *testing.T) {
	var b budget
	var all [][]byte
	for range 3000 {
		all = append(all, b.admit(stageOutput, strings.Repeat("x", 1024))...)
	}
	cut := 0
	for _, line := range all {
		if strings.Contains(string(line), "is not kept") {
			cut++
		}
	}
	last := string(all[len(all)-1])
	if cut != 1 || !strings.Contains(last, "the build's log passed") {
		t.Fatalf("%d cut lines, the last %q", cut, last)
	}
	if lines := b.admit(stageOutput, "short"); lines != nil {
		t.Fatalf("a short line after the cut: %q", lines)
	}
	if lines := b.admit("compiling", "the build produced more than 500 files"); len(lines) != 1 {
		t.Fatalf("the builder's line after the cut: %q", lines)
	}
	if b.admitted > builderprotocol.MaxLogBytes {
		t.Fatalf("%d bytes admitted, past the log's %d", b.admitted, builderprotocol.MaxLogBytes)
	}
}

// A line is charged at its encoded size, escapes and multi-byte characters
// included, and a one-byte message costs its whole envelope
// (diagnostics_test.exs:103, :125).
func TestALineIsChargedAtItsEncodedSize(t *testing.T) {
	var b budget
	message := "a\"\\\x01é"
	b.admit(stageOutput, message)
	escaped, _ := json.Marshal(message)
	empty, _ := builderprotocol.EncodeProgress(stageOutput, "")
	if want := len(empty) + 1 + len(escaped) - 2; b.admitted != want {
		t.Fatalf("charged %d, want %d", b.admitted, want)
	}
	var one budget
	one.admit(stageOutput, "a")
	if one.admitted <= 50 {
		t.Fatalf("a one-byte message charged %d", one.admitted)
	}
	kept := 0
	var share budget
	for len(share.admit(stageOutput, "a")) == 1 && !share.cut {
		kept++
	}
	if kept != outputShare/one.admitted {
		t.Fatalf("%d one-byte lines kept, want %d", kept, outputShare/one.admitted)
	}
}

// A budget spent at the encoded bound admits nothing further, not even the
// cut line (diagnostics_test.exs:140).
func TestABudgetSpentAtTheBoundAdmitsNothingFurther(t *testing.T) {
	var b budget
	for {
		lines := b.admit("compiling", strings.Repeat("y", 1000))
		if len(lines) == 0 {
			break
		}
	}
	// What is left is less than one more such line: fill it exactly.
	for room := builderprotocol.MaxLogBytes - b.admitted; room > 0; room = builderprotocol.MaxLogBytes - b.admitted {
		empty, _ := builderprotocol.EncodeProgress("compiling", "")
		n := room - len(empty) - 1
		if n < 1 {
			break
		}
		if len(b.admit("compiling", strings.Repeat("y", n))) != 1 {
			t.Fatalf("a line of exactly the room left was not admitted")
		}
	}
	if lines := b.admit("compiling", "z"); lines != nil {
		t.Fatalf("past the bound: %q", lines)
	}
	if lines := b.admit(stageOutput, "z"); lines != nil {
		t.Fatalf("a build's line past the bound: %q", lines)
	}
}

// Every sentence is cut as the vector says (diagnostics_test.exs:226),
// held by builderprotocol.Sentence, which the builder answers its
// refusals with.
func TestEverySentenceOfTheLogIsTheVectors(t *testing.T) {
	v := loadLogVector(t)
	var cases []struct {
		Name           string          `json:"name"`
		Text           json.RawMessage `json:"text"`
		Sentence       *string         `json:"sentence"`
		SentenceBytes  *int            `json:"sentence_bytes"`
		SentenceSHA256 *string         `json:"sentence_sha256"`
	}
	wiretest.Value(t, v.Log.Sentences, &cases)
	for _, c := range cases {
		got := builderprotocol.Sentence(wiretest.Text(t, c.Text))
		if c.Sentence != nil && got != *c.Sentence ||
			c.SentenceBytes != nil && (len(got) != *c.SentenceBytes || wiretest.SHA256(got) != *c.SentenceSHA256) {
			t.Errorf("%s: %d bytes", c.Name, len(got))
		}
	}
}

// A log arrives as lines: whole ones as they form, the last one at the
// end, a long one whole once it passes the bound, an empty one never
// (executor_test.exs:62).
func TestALogArrivesAsLines(t *testing.T) {
	var l logLines
	var got []string
	emit := func(line string) error { got = append(got, line); return nil }
	for _, chunk := range []string{"first\nsec", "ond\n\nthi"} {
		if err := l.add([]byte(chunk), emit); err != nil {
			t.Fatal(err)
		}
	}
	if strings.Join(got, "|") != "first|second" {
		t.Fatalf("%q", got)
	}
	got = nil
	if err := l.add([]byte(strings.Repeat("x", 70_000)), emit); err != nil {
		t.Fatal(err)
	}
	if len(got) != 1 || got[0] != "thi"+strings.Repeat("x", 70_000) {
		t.Fatalf("a long unended line: %d lines", len(got))
	}
	got = nil
	if err := l.add([]byte("rd"), emit); err != nil || len(got) != 0 {
		t.Fatalf("%q, %v", got, err)
	}
	if err := l.finish(emit); err != nil || strings.Join(got, "|") != "rd" {
		t.Fatalf("finish: %q, %v", got, err)
	}
	got = nil
	if err := l.finish(emit); err != nil || got != nil {
		t.Fatalf("a second finish: %q", got)
	}
}

// A log taker's refusal stops the lines after it, and is answered
// (executor_test.exs:80).
func TestALogTakersRefusalStopsTheLinesAfterIt(t *testing.T) {
	var l logLines
	stop := errors.New("stop")
	var got []string
	err := l.add([]byte("one\nstop\nthree\n"), func(line string) error {
		if line == "stop" {
			return stop
		}
		got = append(got, line)
		return nil
	})
	if !errors.Is(err, stop) || strings.Join(got, "|") != "one" {
		t.Fatalf("%q, %v", got, err)
	}
}
