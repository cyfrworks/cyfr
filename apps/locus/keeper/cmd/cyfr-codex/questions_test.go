// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// asking starts a session whose turn asks the question of kind `kind`, and
// answers the question as the driver carried it.
func asking(t *testing.T, kind string) (*wireSession, map[string]any) {
	t.Helper()
	s := startDriver(t)
	startFresh(s, map[string]any{})
	work(s, "stp_work", "trn_1")
	postText(s, "stp_post", "trn_1", "asks "+kind)
	got := s.until("question")
	return s, got[len(got)-1]
}

// answered is what Codex was answered, each answer as it came.
func answered(home string) []string {
	held, _ := os.ReadFile(filepath.Join(home, "answered"))
	return strings.Fields(strings.ReplaceAll(string(held), " ", ""))
}

// replied sends a reply to the question and reads its answer.
func replied(s *wireSession, question map[string]any, outcome string, more map[string]any) map[string]any {
	s.t.Helper()
	reply := map[string]any{"t": "reply", "id": "rpl_" + outcome, "question": question["question"], "outcome": outcome}
	for k, v := range more {
		reply[k] = v
	}
	s.send(reply)
	return s.next()
}

func options(question map[string]any) [][3]any {
	var out [][3]any
	for _, o := range question["options"].([]any) {
		o := o.(map[string]any)
		out = append(out, [3]any{o["id"], o["label"], o["is"]})
	}
	return out
}

// Each of Codex's questions reaches the person with Codex's own words and
// exactly the choices it offers, in its order, each what its decision is
// documented to do; the choice the person makes is Codex's answer to its
// own request, once, written as Codex documents it.
func TestEachOfCodexsQuestionsIsCarriedWithItsOwnChoices(t *testing.T) {
	for _, c := range []struct {
		kind, text string
		about      any
		decline    bool
		options    [][3]any
		choose     string
		answer     string
	}{
		{"command", "Would you like to run the following command?\nTo make the file",
			map[string]any{"name": "commandExecution", "kind": "run", "detail": "/bin/bash -lc 'touch out.txt'"}, false,
			[][3]any{{"0", "Yes, proceed", "allow_once"}, {"1", "Yes, and don't ask again for commands that start with `touch out.txt`", "allow_always"},
				{"2", "No, and tell Codex what to do differently", "reject_once"}},
			"1", `{"decision":{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":["touch","out.txt"]}}}`},
		{"network", "Do you want to approve network access to \"example.com\"?\nTo make the file",
			map[string]any{"name": "commandExecution", "kind": "run", "detail": "/bin/bash -lc 'touch out.txt'"}, false,
			[][3]any{{"0", "Yes, just this once", "allow_once"}, {"1", labelHostForNow, "allow_always"},
				{"2", "Yes, and allow this host in the future", "allow_always"}, {"3", "No, and block this host in the future", "reject_always"},
				{"4", "No, continue without running it", "reject_once"}, {"5", "No, and tell Codex what to do differently", "reject_once"}},
			"3", `{"decision":{"applyNetworkPolicyAmendment":{"network_policy_amendment":{"action":"deny","host":"example.com"}}}}`},
		{"file", "Would you like to make the following edits?",
			map[string]any{"name": "fileChange", "kind": "edit", "detail": "notes.md"}, false,
			[][3]any{{"0", "Yes, proceed", "allow_once"}, {"1", "Yes, and don't ask again for these files", "allow_always"},
				{"2", "Deny and continue", "reject_once"}, {"3", "No, and tell Codex what to do differently", "reject_once"}},
			"2", `{"decision":"decline"}`},
		{"tool once", "Allow the mine MCP server to run tool \"ask\"?",
			map[string]any{"name": "mcpToolCall", "kind": "other"}, true,
			[][3]any{{"0", "Allow", "allow_once"}, {"1", "Allow for this session", "allow_always"}, {"2", "Cancel", "reject_once"}},
			"1", `{"_meta":{"persist":"session"},"action":"accept","content":{}}`},
		{"multi-line prefix", "Would you like to run the following command?\nTo make the file",
			map[string]any{"name": "commandExecution", "kind": "run", "detail": "/bin/bash -lc 'touch out.txt'"}, false,
			[][3]any{{"0", "Yes, proceed", "allow_once"}, {"1", "No, and tell Codex what to do differently", "reject_once"}},
			"0", `{"decision":"accept"}`},
		{"permissions", "Would you like to grant these permissions?\nTo reach the web\nnetwork: {\"enabled\":true}", nil, false,
			[][3]any{{"0", "Yes, grant these permissions for this turn", "allow_once"}, {"1", "Yes, grant for this turn with strict auto review", "allow_once"},
				{"2", "Yes, grant these permissions for this session", "allow_always"}, {"3", "No, continue without permissions", "reject_once"}},
			"2", `{"permissions":{"network":{"enabled":true}},"scope":"session"}`},
		{"tool", "Allow the mine MCP server to run tool \"ask\"?",
			map[string]any{"name": "mcpToolCall", "kind": "other", "detail": `{"path":"a.txt"}`}, true,
			[][3]any{{"0", "Allow", "allow_once"}, {"1", "Allow for this session", "allow_always"}, {"2", "Allow and don't ask me again", "allow_always"},
				{"3", "Cancel", "reject_once"}},
			"2", `{"_meta":{"persist":"always"},"action":"accept","content":{}}`},
	} {
		t.Run(c.kind, func(t *testing.T) {
			s, q := asking(t, c.kind)
			if q["kind"] != "permission" || q["text"] != c.text || q["decline"] != c.decline || !reflect.DeepEqual(q["about"], c.about) ||
				q["work"] != "trn_1" || q["gen"] != float64(3) {
				t.Fatalf("the question in Codex's words: %v", q)
			}
			if got := options(q); !reflect.DeepEqual(got, c.options) {
				t.Fatalf("exactly Codex's choices, in its order: %v", got)
			}
			if len(answered(s.home)) != 0 {
				t.Fatal("nothing is answered while the question waits")
			}
			if e := replied(s, q, "chosen", map[string]any{"choice": c.choose}); e["t"] != "accepted" {
				t.Fatalf("the reply is taken: %v", e)
			}
			if said := saidOf(s.until("idle")); said != "answered "+c.answer {
				t.Fatalf("Codex is given the choice as it documents it: %s", said)
			}
			if got := answered(s.home); len(got) != 1 {
				t.Fatalf("once: %v", got)
			}
		})
	}
}

// A server's form is a form, a field for each of its properties in the
// order Codex gives them, each of its type; the person's values reach
// Codex as the form's content, and nowhere else.
func TestAFormReachesThePersonAndItsValuesReachCodexAlone(t *testing.T) {
	s, q := asking(t, "form")
	want := map[string]any{"fields": []any{
		map[string]any{"name": "agree", "title": "agree", "type": "boolean"},
		map[string]any{"name": "colour", "title": "colour", "type": "enum", "options": []any{
			map[string]any{"value": "blue", "label": "Blue"}, map[string]any{"value": "green", "label": "Green"}}},
		map[string]any{"name": "count", "title": "count", "type": "integer"},
		map[string]any{"name": "mail", "title": "Mail", "description": "Where to write", "type": "string"},
		map[string]any{"name": "name", "title": "Your name", "type": "string", "required": true},
		map[string]any{"name": "size", "title": "size", "type": "enum", "options": []any{
			map[string]any{"value": "s", "label": "Small"}, map[string]any{"value": "l", "label": "Large"}}},
		map[string]any{"name": "tags", "title": "tags", "type": "enums", "options": []any{
			map[string]any{"value": "a", "label": "a"}, map[string]any{"value": "b", "label": "b"}}},
	}}
	if q["kind"] != "form" || q["text"] != "Which colour shall the label be?" || q["decline"] != true || !reflect.DeepEqual(q["form"], want) {
		t.Fatalf("the form as Codex gives it: %v", q)
	}
	values := map[string]any{"name": "FORM-VALUE-CANARY", "colour": "green", "tags": []any{"a"}, "agree": true, "count": 3}
	if e := replied(s, q, "submitted", map[string]any{"form": values}); e["t"] != "accepted" {
		t.Fatalf("the form is taken: %v", e)
	}
	said := saidOf(s.until("idle"))
	var answer struct {
		Action  string         `json:"action"`
		Content map[string]any `json:"content"`
	}
	if err := json.Unmarshal([]byte(strings.TrimPrefix(said, "answered ")), &answer); err != nil || answer.Action != "accept" ||
		!reflect.DeepEqual(answer.Content, map[string]any{"name": "FORM-VALUE-CANARY", "colour": "green", "tags": []any{"a"}, "agree": true, "count": float64(3)}) {
		t.Fatalf("Codex is given the values as filled: %s", said)
	}
	s.end()
	if strings.Contains(s.stderr.String(), "FORM-VALUE-CANARY") {
		t.Fatal("no value is logged")
	}
}

// A decline is the program's own: an MCP form's and approval's decline,
// where Codex documents one, and no other question's.
func TestADeclineIsCodexsOwnWhereItDocumentsOne(t *testing.T) {
	for kind, answer := range map[string]string{"form": `{"_meta":null,"action":"decline","content":null}`, "tool": `{"_meta":null,"action":"decline","content":null}`} {
		s, q := asking(t, kind)
		if e := replied(s, q, "declined", nil); e["t"] != "accepted" {
			t.Fatalf("%s: the decline is taken: %v", kind, e)
		}
		if said := saidOf(s.until("idle")); said != "answered "+answer {
			t.Fatalf("%s: Codex is given its own decline: %s", kind, said)
		}
	}
	s, q := asking(t, "file")
	if e := replied(s, q, "declined", nil); e["t"] != "refused" {
		t.Fatalf("a question Codex documents no decline for takes none: %v", e)
	}
	if len(answered(s.home)) != 0 {
		t.Fatal("and nothing is written to Codex")
	}
}

// A reply that is no answer the question takes, or to a question no longer
// waited on, is refused, and nothing reaches Codex; a question is answered
// once.
func TestAReplyIsTakenOnceAndOnlyAsTheQuestionTakesIt(t *testing.T) {
	s, q := asking(t, "command")
	for _, bad := range []map[string]any{
		{"t": "reply", "id": "rpl_1", "question": q["question"], "outcome": "chosen", "choice": "3"},
		{"t": "reply", "id": "rpl_2", "question": q["question"], "outcome": "chosen", "choice": "01"},
		{"t": "reply", "id": "rpl_3", "question": q["question"], "outcome": "submitted", "form": map[string]any{"a": "b"}},
		{"t": "reply", "id": "rpl_4", "question": "question-9", "outcome": "chosen", "choice": "0"},
	} {
		s.send(bad)
		if e := s.expect("refused"); e["id"] != bad["id"] {
			t.Fatalf("%v is refused: %v", bad, e)
		}
	}
	if len(answered(s.home)) != 0 {
		t.Fatal("nothing reached Codex")
	}
	if e := replied(s, q, "chosen", map[string]any{"choice": "0"}); e["t"] != "accepted" {
		t.Fatalf("an answer it takes is taken: %v", e)
	}
	// Codex goes on with the turn once it has its answer: a second reply is
	// read once that turn is over, so nothing of it comes between.
	s.until("idle")
	if e := replied(s, q, "chosen", map[string]any{"choice": "0"}); e["t"] != "refused" {
		t.Fatalf("once: %v", e)
	}
	if got := answered(s.home); len(got) != 1 {
		t.Fatalf("Codex was answered once: %v", got)
	}
}

// A question Codex withdraws, or settles itself, is unasked as it does,
// with its turn going on, and a reply to it reaches nothing.
func TestAQuestionCodexWithdrawsIsUnasked(t *testing.T) {
	s, q := asking(t, "withdrawn")
	postText(s, "stp_steer", "trn_1", "now")
	if e := s.expect("unasked"); e["question"] != q["question"] || e["work"] != "trn_1" {
		t.Fatalf("the question is unasked as Codex withdraws it: %v", e)
	}
	postText(s, "stp_on", "trn_1", "go on")
	if got := s.until("idle"); len(ofType(got, "unasked")) != 0 {
		t.Fatalf("once: %v", got)
	}
	if e := replied(s, q, "submitted", map[string]any{"form": map[string]any{"name": "x"}}); e["t"] != "refused" || len(answered(s.home)) != 0 {
		t.Fatalf("and a reply to it reaches nothing: %v", e)
	}
}

// A question ends with its work: a close stops the turn Codex's way and
// answers nothing, and a turn that ends by itself unasks its questions
// before its idle.
func TestAQuestionEndsWithItsWork(t *testing.T) {
	s, _ := asking(t, "command")
	s.end()
	all := asked(s.home)
	if after := all[slices.Index(all, "turn/start")+1:]; !reflect.DeepEqual(after, []string{"turn/interrupt", "thread/unsubscribe"}) ||
		len(answered(s.home)) != 0 {
		t.Fatalf("the turn is interrupted and the question answered by nothing: %v %v", after, answered(s.home))
	}
	s, q := asking(t, "tool")
	postText(s, "stp_stop", "trn_1", "stopped")
	got := s.until("idle")
	if n := slices.IndexFunc(got, func(e map[string]any) bool { return e["t"] == "unasked" }); n < 0 || got[n]["question"] != q["question"] {
		t.Fatalf("a question of a turn that ends is unasked before its idle: %v", got)
	}
}

// What the wire cannot carry ends the driver `asked`, answered by nobody:
// Codex's experimental question, a form by address, a form of a field no
// program documents or one with a member Codex does not document, a limit
// beside a type the wire takes none of or a format it does not name, a form
// tied to no work, an approval with no offered choices or one this driver
// has no words for, and a request it does not know.
func TestWhatTheWireCannotCarryEndsAsked(t *testing.T) {
	for _, kind := range []string{"input", "url", "odd form", "patterned form", "misplaced limit", "odd format", "late form", "undecided", "new decision", "item/aNewKind/ask"} {
		t.Run(kind, func(t *testing.T) {
			s := startDriver(t)
			startFresh(s, map[string]any{})
			work(s, "stp_work", "trn_1")
			postText(s, "stp_post", "trn_1", "asks "+kind)
			got := s.until("ending")
			if got[len(got)-1]["why"] != "asked" || len(ofType(got, "question")) != 0 {
				t.Fatalf("the driver ends asked: %v", got)
			}
			if status := s.exit(); status != 1 || len(answered(s.home)) != 0 {
				t.Fatalf("answering nothing: %d %v", status, answered(s.home))
			}
		})
	}
}

// CYFR's own server is the one Codex allows by its documented setting for
// that server alone, and no other server is given a setting.
func TestCodexAllowsCyfrsServerAloneBeforeAnyCall(t *testing.T) {
	t.Setenv("FAKE_SERVERS", "mine")
	s := startDriver(t)
	startFresh(s, map[string]any{})
	work(s, "stp_work", "trn_1")
	servers := sent(s, "stp_post", "trn_1")["thread"].(map[string]any)["config"].(map[string]any)["mcp_servers"].(map[string]any)
	if len(servers) != 1 || fmt.Sprint(servers["cyfr"].(map[string]any)["default_tools_approval_mode"]) != "approve" {
		t.Fatalf("CYFR's server alone, allowed: %v", servers)
	}
}

// A lasting rule's prefix reads as Codex's own approval screen writes the
// prefix it would save: a shell's script as it is, any other command's
// words quoted as the shlex crate 1.3.0 quotes them (its own test pairs),
// so two different rules never read alike. One that spans lines Codex
// does not offer; one this driver cannot render the same is not carried.
func TestALastingRulesPrefixReadsAsCodexWouldSaveIt(t *testing.T) {
	for word, quoted := range map[string]string{
		"": "''", "foobar": "foobar", "foo bar": "'foo bar'", `"foo bar'"`: `"\"foo bar'\""`, "'foo bar'": `"'foo bar'"`,
		`"`: `'"'`, `"'`: `"\"'"`, "hello!world": "'hello!world'", "'hello!world": `"'hello"'!world'`, "'hello!": `"'hello"'!'`,
		"hello ^ world": "'hello ''^ world'", "hello^": "hello'^'", "!world'": `'!world'"'"`, "{a, b}": "'{a, b}'", "\n": "'\n'",
		"^": "'^'", "foo^bar": "foo'^bar'", "\nx^": "'\nx''^'", "\n^x": "'\n''^x'", "\n ^x": "'\n ''^x'", "{a,b}": "'{a,b}'",
		"a,b": "'a,b'", "a..b": "a..b", "'$": `"'"'$'`, `"^`: `'"''^'`, "a'b$c": `"a'b"'$c'`, "naïve": "'naïve'",
	} {
		word, quoted = strings.ReplaceAll(word, "\\n", "\n"), strings.ReplaceAll(quoted, "\\n", "\n")
		if got := shellQuote(word); got != quoted {
			t.Errorf("%q is quoted %s, not %s", word, quoted, got)
		}
	}
	for _, c := range []struct {
		command []string
		words   string
		err     error
	}{
		{[]string{"cat", "two words"}, "cat 'two words'", nil},
		{[]string{"cat", "two", "words"}, "cat two words", nil},
		{[]string{"bash", "-lc", "echo hi && ls"}, "echo hi && ls", nil},
		{[]string{"/bin/zsh", "-c", "make test"}, "make test", nil},
		{[]string{"/usr/bin/sh.exe", "-lc", "x"}, "x", nil},
		{[]string{"bash", "-x", "y"}, "bash -x y", nil},
		{[]string{"bash", "-lc", "echo a\necho b"}, "", errUnoffered},
		{[]string{"printf", "a\nb"}, "", errUnoffered},
		{[]string{"pwsh", "-Command", "Get-Item"}, "", brainwire.ErrNotCarried},
		{[]string{"echo", "a\x00b"}, "", brainwire.ErrNotCarried},
	} {
		if words, err := commandWords(c.command); words != c.words || !errors.Is(err, c.err) {
			t.Errorf("%q reads %q (%v), not %q (%v)", c.command, words, err, c.words, c.err)
		}
	}
}

// A form's reply is refused, with nothing written and the question still
// open, where it names a field the form did not ask or gives one a null.
func TestAFormsReplyIsOfItsOwnFieldsAlone(t *testing.T) {
	s, q := asking(t, "form")
	for _, bad := range []map[string]any{{"name": "A", "unasked": 1}, {"name": nil}, {"name": "A", "colour": nil}} {
		if e := replied(s, q, "submitted", map[string]any{"form": bad}); e["t"] != "refused" {
			t.Fatalf("%v is refused: %v", bad, e)
		}
	}
	if len(answered(s.home)) != 0 {
		t.Fatal("nothing reached Codex")
	}
	if e := replied(s, q, "submitted", map[string]any{"form": map[string]any{"name": "A"}}); e["t"] != "accepted" {
		t.Fatalf("the question is still open for a reply that fits: %v", e)
	}
	s.until("idle")
}

// A form Codex ties to no turn during the session's turn is that turn's.
func TestAFormOfNoTurnDuringATurnIsThatTurns(t *testing.T) {
	_, q := asking(t, "unbound form")
	if q["work"] != "trn_1" {
		t.Fatalf("the form is the turn under way's: %v", q)
	}
}

// When Codex dies, the driver ends what it started with it before it lets
// go: no process of its group outlives the driver.
func TestWhatCodexStartedDiesWithIt(t *testing.T) {
	pidFile := filepath.Join(t.TempDir(), "child")
	t.Setenv("FAKE_CHILD_PID", pidFile)
	s := startDriver(t)
	startFresh(s, map[string]any{})
	work(s, "stp_work", "trn_1")
	s.send(map[string]any{"t": "post", "id": "stp_post", "work": "trn_1", "content": []any{map[string]any{"type": "text", "text": "asks form"}}})
	if status := s.exit(); status != 5 {
		t.Fatalf("the driver ends with Codex's status: %d", status)
	}
	held, err := os.ReadFile(pidFile)
	if err != nil {
		t.Fatal(err)
	}
	pid, _ := strconv.Atoi(string(held))
	// The kill is sent before the driver returns; it lands within moments,
	// and the child it ends is gone or a zombie. One the driver let go of
	// sleeps its thirty seconds.
	for deadline := time.Now().Add(5 * time.Second); ; {
		stat, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
		if err != nil || strings.Fields(string(stat))[2] == "Z" {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("Codex's child outlived the driver: %s", stat)
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded wait for a kill already sent to land
	}
}

// Each limit Codex's form schema documents for a field reaches the person
// as the wire's own member, beside its type: a number's least and most, a
// text's length and format, a multi-pick's count.
func TestAFormCarriesEachLimitItsProgramDocuments(t *testing.T) {
	_, q := asking(t, "limited form")
	want := []any{
		map[string]any{"name": "count", "title": "count", "type": "integer", "minimum": float64(1), "maximum": float64(3)},
		map[string]any{"name": "mail", "title": "mail", "type": "string", "format": "email", "min_length": float64(3), "max_length": float64(64)},
		map[string]any{"name": "share", "title": "share", "type": "number", "minimum": 0.5},
		map[string]any{"name": "tags", "title": "tags", "type": "enums", "min_items": float64(1), "max_items": float64(2), "options": []any{
			map[string]any{"value": "a", "label": "a"}, map[string]any{"value": "b", "label": "b"}}},
	}
	if got := q["form"].(map[string]any)["fields"]; !reflect.DeepEqual(got, want) {
		t.Fatalf("each limit as its own member: %v", got)
	}
}
