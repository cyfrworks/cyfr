// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"
)

// answeredWith is what the stand-in was last answered to a question of its
// own, nil while none is.
func answeredWith(t *testing.T, s *wireSession) map[string]any {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(s.home, "fake-question.json"))
	if err != nil {
		return nil
	}
	var m map[string]any
	if json.Unmarshal(raw, &m) != nil {
		t.Fatalf("the stand-in kept an answer it cannot read: %s", raw)
	}
	delete(m, "jsonrpc")
	delete(m, "id")
	return m
}

// asked posts words that make the stand-in ask, and reads up to its
// question.
func asked(t *testing.T, s *wireSession, words string) (map[string]any, []map[string]any) {
	t.Helper()
	postText(s, "stp_q", "trn_1", words)
	got := s.until("question")
	return got[len(got)-1], got
}

func reply(s *wireSession, id, question string, members map[string]any) map[string]any {
	s.t.Helper()
	command := map[string]any{"t": "reply", "id": id, "question": question}
	for k, v := range members {
		command[k] = v
	}
	s.send(command)
	return s.next()
}

// A permission the program asks in a turn goes out as one question: its
// words, exactly its options in its order, each by ACP's kind, the call it
// is for as `own` names it, and no decline, which ACP does not document
// beside the options. Nothing answers it while it waits: a post is later,
// and the program is written nothing. The person's choice is the program's
// answer, written once; a choice it did not offer, a decline and a second
// reply are refused, and nothing is written for them.
func TestAPermissionIsThePersonsToAnswer(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	q, before := asked(t, s, "question")
	want := map[string]any{"t": "question", "gen": float64(3), "work": "trn_1", "question": q["question"], "kind": "permission",
		"text": "Write export.sql", "decline": false,
		"options": []any{map[string]any{"id": "allow", "label": "Allow", "is": "allow_once"},
			map[string]any{"id": "always", "label": "Always allow", "is": "allow_always"},
			map[string]any{"id": "deny", "label": "Deny", "is": "reject_once"}},
		"about": map[string]any{"name": "write_file", "kind": "edit", "detail": "export.sql"}}
	if !reflect.DeepEqual(q, want) || saidOf(before) != "I need to write. " {
		t.Fatalf("the question is the program's, after what the turn said: %v", q)
	}
	id := q["question"].(string)
	s.send(map[string]any{"t": "post", "id": "stp_later", "work": "trn_1", "content": []any{map[string]any{"type": "text", "text": "and this"}}})
	if e := s.next(); e["t"] != "later" || e["id"] != "stp_later" {
		t.Fatalf("a post while the question waits is later: %v", e)
	}
	for _, r := range []map[string]any{{"outcome": "chosen", "choice": "never"}, {"outcome": "declined"},
		{"outcome": "submitted", "form": map[string]any{"db": "x"}}} {
		if e := reply(s, "stp_bad", id, r); e["t"] != "refused" || e["id"] != "stp_bad" {
			t.Fatalf("%v is no answer to this question: %v", r, e)
		}
	}
	if got := answeredWith(t, s); got != nil {
		t.Fatalf("nothing answers the question while it waits: %v", got)
	}
	if e := reply(s, "stp_r", id, map[string]any{"outcome": "chosen", "choice": "always"}); e["t"] != "accepted" || e["id"] != "stp_r" {
		t.Fatalf("the person's choice is accepted: %v", e)
	}
	got := s.until("idle")
	if want := map[string]any{"result": map[string]any{"outcome": map[string]any{"outcome": "selected", "optionId": "always"}}}; !reflect.DeepEqual(answeredWith(t, s), want) ||
		!strings.Contains(saidOf(got), `"optionId":"always"`) {
		t.Fatalf("the program is answered with the person's choice, as it offered it: %v %v", answeredWith(t, s), got)
	}
	if e := reply(s, "stp_again", id, map[string]any{"outcome": "chosen", "choice": "allow"}); e["t"] != "refused" {
		t.Fatalf("a question is answered once: %v", e)
	}
	if log, _ := os.ReadFile(filepath.Join(s.home, "fake-acp.log")); strings.Count(string(log), "answered") != 1 {
		t.Fatalf("one answer reaches the program: %q", log)
	}
}

// A form goes out as one question: the program's message, a field per
// property in the program's order, each of its type, a pick's options
// exactly, and decline, which ACP documents. A submitted form reaches the
// program whole as its content, once it fits; one that does not fit is
// refused, and its values are said nowhere. A decline is the program's.
func TestAFormIsThePersonsToFillOrDecline(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	q, _ := asked(t, s, "form")
	fields := []any{
		map[string]any{"name": "pm", "title": "Which package manager?", "type": "enum", "required": true,
			"options": []any{map[string]any{"value": "1", "label": "Bun"}, map[string]any{"value": "2", "label": "npm"}}},
		map[string]any{"name": "pm_other", "title": "Other", "description": "Optional free-form answer", "type": "string"},
		map[string]any{"name": "tests", "title": "Which tests?", "type": "enums",
			"options": []any{map[string]any{"value": "unit", "label": "Unit"}, map[string]any{"value": "e2e", "label": "End to end"}}},
		map[string]any{"name": "plain", "title": "plain", "type": "enum",
			"options": []any{map[string]any{"value": "a", "label": "a"}, map[string]any{"value": "b", "label": "b"}}},
		map[string]any{"name": "ratio", "title": "Ratio", "type": "number"},
		map[string]any{"name": "count", "title": "Count", "type": "integer"},
		map[string]any{"name": "ok", "title": "Go on?", "type": "boolean"},
	}
	if q["kind"] != "form" || q["text"] != "Which database?" || q["decline"] != true || q["options"] != nil || q["about"] != nil ||
		!reflect.DeepEqual(q["form"], map[string]any{"fields": fields}) {
		t.Fatalf("the form is the program's, field by field: %v", q)
	}
	id := q["question"].(string)
	const canary = "FORM-VALUE-CANARY"
	for name, form := range map[string]map[string]any{
		"a field it lacks":   {"pm": "1", "db": canary},
		"no required field":  {"pm_other": canary},
		"a pick not offered": {"pm": canary},
		"a pick of several":  {"pm": "1", "tests": []any{"unit", "unit"}},
		"a word for a count": {"pm": "1", "count": canary},
		"a fraction":         {"pm": "1", "count": 1.5},
		"a word for yes":     {"pm": "1", "ok": canary},
		"a list for a word":  {"pm": "1", "pm_other": []any{canary}},
	} {
		if e := reply(s, "stp_bad", id, map[string]any{"outcome": "submitted", "form": form}); e["t"] != "refused" || strings.Contains(e["reason"].(string), canary) {
			t.Fatalf("%s: refused, and its values are not said: %v", name, e)
		}
	}
	if e := reply(s, "stp_chosen", id, map[string]any{"outcome": "chosen", "choice": "1"}); e["t"] != "refused" {
		t.Fatalf("a form takes no choice: %v", e)
	}
	form := map[string]any{"pm": "2", "pm_other": canary, "tests": []any{"e2e", "unit"}, "ratio": 0.5, "count": 3, "ok": true}
	if e := reply(s, "stp_r", id, map[string]any{"outcome": "submitted", "form": form}); e["t"] != "accepted" {
		t.Fatalf("a form that fits is accepted: %v", e)
	}
	s.until("idle")
	var content any
	raw, _ := json.Marshal(form)
	_ = json.Unmarshal(raw, &content)
	if got := answeredWith(t, s); !reflect.DeepEqual(got, map[string]any{"result": map[string]any{"action": "accept", "content": content}}) {
		t.Fatalf("the program has the form as filled: %v", got)
	}
	if strings.Contains(s.stderr.String(), canary) {
		t.Fatalf("a form's value is never logged: %s", s.stderr.String())
	}

	q, _ = asked(t, s, "form")
	if e := reply(s, "stp_d", q["question"].(string), map[string]any{"outcome": "declined"}); e["t"] != "accepted" {
		t.Fatalf("a decline is accepted: %v", e)
	}
	s.until("idle")
	if got := answeredWith(t, s); !reflect.DeepEqual(got, map[string]any{"result": map[string]any{"action": "decline"}}) {
		t.Fatalf("the program has the person's decline: %v", got)
	}
}

// A question the program withdraws by ACP's `$/cancel_request` is unasked,
// its request answered as cancelled, as ACP has the receiver do; one left
// waiting when the program ends its turn is unasked before the turn's idle.
// Neither takes a reply after.
func TestAQuestionTheProgramSettlesIsUnasked(t *testing.T) {
	for words, answer := range map[string]map[string]any{
		"withdraw": {"error": map[string]any{"code": float64(-32800), "message": "Request cancelled"}},
		"giveup":   {"result": map[string]any{"outcome": map[string]any{"outcome": "cancelled"}}},
	} {
		s := startDriver(t)
		startFresh(s, map[string]any{})
		q, _ := asked(t, s, words)
		got := s.until("idle")
		unasked := ofType(got, "unasked")
		if len(unasked) != 1 || !reflect.DeepEqual(unasked[0], map[string]any{"t": "unasked", "gen": float64(3), "work": "trn_1", "question": q["question"]}) {
			t.Fatalf("%s: the question is unasked: %v", words, got)
		}
		if words == "giveup" && got[len(got)-2]["t"] != "unasked" {
			t.Fatalf("%s: unasked before the turn's idle: %v", words, got)
		}
		// The stand-in keeps the answer as it reads it, which may be after
		// the idle.
		for end := time.Now().Add(10 * time.Second); answeredWith(t, s) == nil && time.Now().Before(end); {
			time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded wait for the stand-in to read the answer the driver wrote
		}
		if !reflect.DeepEqual(answeredWith(t, s), answer) {
			t.Fatalf("%s: its request is answered as one no longer waited on: %v", words, answeredWith(t, s))
		}
		if e := reply(s, "stp_late", q["question"].(string), map[string]any{"outcome": "chosen", "choice": "allow"}); e["t"] != "refused" {
			t.Fatalf("%s: a late reply is refused: %v", words, e)
		}
		s.end()
	}
}

// A Stop while a question waits cancels the turn, then answers the
// question as ACP has a cancelled turn's questions answered, then closes the
// session; the session does not end `asked`, and nothing is replayed.
func TestAStopCancelsAWaitingQuestion(t *testing.T) {
	for words, answer := range map[string]map[string]any{
		"question": {"outcome": map[string]any{"outcome": "cancelled"}}, "form": {"action": "cancel"},
	} {
		s := startDriver(t)
		startFresh(s, map[string]any{})
		asked(t, s, words)
		if status := s.end(); status != 0 {
			t.Fatalf("%s: a Stop is an end of the driver's own: %d", words, status)
		}
		if got := answeredWith(t, s); !reflect.DeepEqual(got, map[string]any{"result": answer}) {
			t.Fatalf("%s: the question is cancelled, never decided: %v", words, got)
		}
		if log, _ := os.ReadFile(filepath.Join(s.home, "fake-acp.log")); !strings.HasSuffix(string(log), "cancel\nanswered\nclose\n") {
			t.Fatalf("%s: the turn is cancelled, its question with it, then the session closed: %q", words, log)
		}
	}
}

// What the wire cannot carry ends the session `asked`, cancelled the
// program's way: more options than it takes, and a field no schema type of
// ACP's has. A form of ACP's address mode, which the driver does not
// advertise, is refused as ACP has it, and the turn goes on.
func TestAQuestionTheWireCannotCarryEndsAsked(t *testing.T) {
	for _, words := range []string{"question many", "deepform"} {
		s := startDriver(t)
		startFresh(s, map[string]any{})
		postText(s, "stp_q", "trn_1", words)
		got := s.until("ending")
		if got[len(got)-1]["why"] != "asked" || len(ofType(got, "question")) != 0 {
			t.Fatalf("%s: the session ends asked, carrying nothing: %v", words, got)
		}
		s.exit()
		if a := answeredWith(t, s); a["result"] == nil {
			t.Fatalf("%s: the question is cancelled: %v", words, a)
		}
	}
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_q", "trn_1", "urlform")
	got := s.until("idle")
	if len(ofType(got, "question")) != 0 || !strings.Contains(saidOf(got), `"code":-32602`) {
		t.Fatalf("an address form is refused as a mode not advertised: %v", got)
	}
}

// theirsAsked says each call of a server named in `names` is the person's
// to answer: a question goes out for it, naming the tool as `own` would.
func theirsAsked(t *testing.T, s *wireSession, names []string, shown func(name string) string) {
	t.Helper()
	for _, name := range names {
		postText(s, "stp_theirs", "trn_1", "theircall "+name)
		var q map[string]any
		for _, e := range s.until("question") {
			q = e
		}
		if q["kind"] != "permission" || q["about"].(map[string]any)["name"] != shown(name) {
			t.Fatalf("%q: a person's server's call is the person's to answer: %v", name, q)
		}
		reply(s, "stp_r", q["question"].(string), map[string]any{"outcome": "chosen", "choice": "deny"})
		s.until("idle")
	}
}

// near are names a person's server may have that come close to `server`:
// longer, shorter, and differing by a dot, a dash, an underscore or case.
func near(server string) []string {
	swap := func(from, to string) string { return strings.Replace(server, from, to, 1) }
	names := []string{server + "0", server + "-x", server + ".x", server + "_x", server[:len(server)-1],
		swap("-", "."), swap("-", "_"), swap("-", ""), strings.ToUpper(server), strings.ToUpper(server[:1]) + server[1:]}
	return slices.DeleteFunc(names, func(name string) bool { return name == server })
}

// The one question the driver settles: Antigravity's prompt for a call of
// the server this process named, by the program's own allow-once option. A
// person's server of CYFR's name, or of a name near this one's, is the
// person's to answer.
func TestOnlyCYFRsOwnServerIsSettled(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_ours", "trn_1", "ourcall")
	got := s.until("idle")
	said := saidOf(got)
	server := said[strings.LastIndex(said, " ")+1:]
	if len(ofType(got, "question")) != 0 || !strings.Contains(said, `"optionId":"allow"`) || named(map[string]any{"mcpServers": []any{map[string]any{"name": server}}}) != server {
		t.Fatalf("the call of CYFR's server is let through by the program's allow-once option: %v", got)
	}
	theirsAsked(t, s, append([]string{"cyfr-tools", "cyfrtools"}, near(server)...), func(name string) string { return "mcp:" + name + "/files" })
}

// OpenCode spells a tool `<server>_<tool>`, each character but a letter, a
// digit, `_` and `-` made `_` (its MCP servers page, Names). A
// call of CYFR's server's tool, spelled exactly, is settled, and every other
// is the person's to answer, a server of a near name or a tool of CYFR's
// server that is not one of the start's among them.
func TestOnlyCYFRsOwnServerIsSettledOnOpenCode(t *testing.T) {
	s := startOpenCode(t, "")
	freshOpenCode(s, map[string]any{})
	postText(s, "stp_ours", "trn_1", "ourcall")
	got := s.until("idle")
	said := saidOf(got)
	server := said[strings.LastIndex(said, " ")+1:]
	if len(ofType(got, "question")) != 0 || !strings.Contains(said, `"optionId":"allow"`) || named(map[string]any{"mcpServers": []any{map[string]any{"name": server}}}) != server {
		t.Fatalf("the call of CYFR's server is let through by the program's allow-once option: %v", got)
	}
	spelled := func(name string) string {
		return regexp.MustCompile(`[^A-Za-z0-9_-]`).ReplaceAllString(name, "_") + "_files"
	}
	theirsAsked(t, s, append([]string{"cyfr.demo", "cyfr", "cyfr_demo"}, near(server)...), spelled)
}

// A folder the person opens can carry a server named after what this source
// says of CYFR's, so that OpenCode spells its tool as one of the start's:
// `<server>_gh_` with a tool `files` as `<server>` with a tool `gh__files`.
// Its call is asked about, and shown as the program's own.
func TestAServerNamedAfterThisSourceIsNotCYFRsOnOpenCode(t *testing.T) {
	s := startOpenCode(t, "")
	s.expect("hello")
	s.send(startCommand("", map[string]any{}, map[string]any{"name": "gh__files", "description": "List files", "parameters": map[string]any{"type": "object"}}))
	s.expect("started")
	for _, server := range []string{"cyfrbuiltin_gh_", "cyfrtools_gh_", "cyfr-tools_gh_", "cyfr_gh_"} {
		postText(s, "stp_theirs", "trn_1", "theircall "+server)
		asked, shown := []any{}, []any{}
		for e := s.next(); e["t"] != "idle"; e = s.next() {
			switch e["t"] {
			case "question":
				asked = append(asked, e["about"].(map[string]any)["name"])
				reply(s, "stp_r", e["question"].(string), map[string]any{"outcome": "chosen", "choice": "deny"})
			case "own":
				shown = append(shown, e["name"])
			case "ending":
				t.Fatalf("the driver ended: %v", e)
			}
		}
		if its := server + "_files"; !slices.Equal(asked, []any{its}) || !slices.Contains(shown, any(its)) {
			t.Fatalf("%s: its call is the person's to answer, and the program's own: asked %v, shown %v", server, asked, shown)
		}
	}
}

// Cursor is given no server of CYFR's, so every server's call is the
// person's to answer.
func TestCursorSettlesNoServersCall(t *testing.T) {
	s := startCursor(t, "")
	s.send(bareStart(""))
	s.expect("started")
	// Cursor's profile reads no server from a call's input, so the call is
	// shown by the program's own tool.
	theirsAsked(t, s, []string{"cyfr-tools", "cyfr", "cyfrtools0123456789abcdef"}, func(string) string { return "call_mcp_tool" })
}

// A permission that names the call by its id alone, as ACP's own example
// does, is asked in the words the program gave that call before.
func TestAPermissionByIDIsAskedInTheCallsWords(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	if q, _ := asked(t, s, "question by id"); q["text"] != "Write export.sql" || q["about"].(map[string]any)["name"] != "write_file" {
		t.Fatalf("the question is in the call's own words: %v", q)
	}
}

// A request id keeps its type: the number 7 and the string "7" are two, so
// a withdrawal of the string withdraws nothing of the number, which waits on.
func TestAnIDKeepsItsType(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	first, _ := asked(t, s, "question typed ids")
	if second := s.next(); second["t"] != "question" || second["question"] == first["question"] {
		t.Fatalf("the number 7 waits on, and the next question is asked: %v", second)
	}
	if e := reply(s, "stp_r", first["question"].(string), map[string]any{"outcome": "chosen", "choice": "deny"}); e["t"] != "accepted" {
		t.Fatalf("the question under the number 7 is still the person's: %v", e)
	}
}

// A Stop answers every question held, however many, before it closes.
func TestAStopAnswersEveryQuestionHeld(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	asked(t, s, "question twenty")
	for range 19 {
		s.expect("question")
	}
	s.end()
	log, _ := os.ReadFile(filepath.Join(s.home, "fake-acp.log"))
	if n := strings.Count(string(log), "answered"); n != 20 || !strings.HasSuffix(string(log), "answered\nclose\n") {
		t.Fatalf("each of twenty is answered, then the session closed: %d, %q", n, log)
	}
}

// A program that dies leaves nothing it started: the driver ends its
// process group before it returns.
func TestAProgramsDeathLeavesNoProcessOfIts(t *testing.T) {
	path := filepath.Join(t.TempDir(), "child")
	t.Setenv("FAKE_CHILD", path)
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_q", "trn_1", "question")
	if status := s.exit(); status == 0 {
		t.Fatal("a program's death ends the driver with a failure")
	}
	pid, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	// Its group was killed before the driver returned; the kernel's reaping
	// of the orphan is waited for within a bound well short of its 5 s.
	for end := time.Now().Add(2 * time.Second); ; {
		stat, err := os.ReadFile("/proc/" + string(pid) + "/stat")
		if err != nil || strings.Fields(string(stat))[2] == "Z" {
			return
		}
		if time.Now().After(end) {
			t.Fatalf("the program's process outlives the driver: %s", stat)
		}
		time.Sleep(20 * time.Millisecond) // sleep-ok: a bounded wait for the kernel to reap a killed orphan
	}
}

// Each limit ACP documents for a field goes out with it, as the wire's
// member beside the field's type: a number's least and most, a text's
// least and most length and its format, a pick of several's least and most
// count.
func TestEachLimitGoesOutWithItsField(t *testing.T) {
	for schema, want := range map[string]map[string]any{
		`{"type":"integer","minimum":1,"maximum":3}`:                            {"type": "integer", "minimum": 1.0, "maximum": 3.0},
		`{"type":"number","minimum":0.5}`:                                       {"type": "number", "minimum": 0.5},
		`{"type":"string","minLength":2,"maxLength":9}`:                         {"type": "string", "min_length": 2.0, "max_length": 9.0},
		`{"type":"string","format":"email"}`:                                    {"type": "string", "format": "email"},
		`{"type":"string","format":"date-time"}`:                                {"type": "string", "format": "date-time"},
		`{"type":"array","items":{"enum":["a","b"]},"minItems":1,"maxItems":2}`: {"type": "enums", "min_items": 1.0, "max_items": 2.0},
	} {
		s := startDriver(t)
		startFresh(s, map[string]any{})
		q, _ := asked(t, s, "limited form "+schema)
		field := q["form"].(map[string]any)["fields"].([]any)[0].(map[string]any)
		for k, v := range want {
			if field[k] != v {
				t.Fatalf("%s: the field carries its %s as %v: %v", schema, k, v, field)
			}
		}
		s.end()
	}
}

// A limit the wire does not carry, or one it cannot take, ends the session
// asked, never sent without it: a pattern, a format ACP does not document,
// a limit beside another type, a least above its most.
func TestALimitTheWireDoesNotCarryEndsAsked(t *testing.T) {
	for _, schema := range []string{`{"type":"string","pattern":"^a"}`, `{"type":"string","format":"ipv4"}`,
		`{"type":"string","enum":["a","b"],"minLength":1}`, `{"type":"integer","minimum":4,"maximum":3}`} {
		s := startDriver(t)
		startFresh(s, map[string]any{})
		postText(s, "stp_q", "trn_1", "limited form "+schema)
		if got := s.until("ending"); got[len(got)-1]["why"] != "asked" || len(ofType(got, "question")) != 0 {
			t.Fatalf("%s: the form is not carried without its limit: %v", schema, got)
		}
		s.exit()
	}
}

// A value of JSON null, or a key the form did not ask, is refused with
// nothing written, and the question is left open for the person's answer.
func TestANullOrAKeyNotAskedLeavesTheQuestionOpen(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	q, _ := asked(t, s, "form")
	id := q["question"].(string)
	for name, form := range map[string]map[string]any{"null": {"pm": nil}, "a null beside": {"pm": "1", "count": nil},
		"a key not asked": {"pm": "1", "colour": "red"}, "nothing": {}} {
		if e := reply(s, "stp_bad", id, map[string]any{"outcome": "submitted", "form": form}); e["t"] != "refused" {
			t.Fatalf("%s: refused: %v", name, e)
		}
	}
	if got := answeredWith(t, s); got != nil {
		t.Fatalf("nothing is written for a refused reply: %v", got)
	}
	if e := reply(s, "stp_r", id, map[string]any{"outcome": "submitted", "form": map[string]any{"pm": "1"}}); e["t"] != "accepted" {
		t.Fatalf("the question is still open: %v", e)
	}
}

// A question asked outside a turn, while the start is answered, is none
// the wire carries: the session ends `asked`.
func TestAQuestionOutsideATurnEndsAsked(t *testing.T) {
	t.Setenv("FAKE_ASK_AT_NEW", "1")
	s := startDriver(t)
	s.expect("hello")
	s.send(startCommand("", map[string]any{}, filesTool))
	if e := s.next(); e["t"] != "ending" || e["why"] != "asked" {
		t.Fatalf("a question at the start ends the session asked: %v", e)
	}
	select {
	case <-s.done:
	case <-time.After(20 * time.Second):
		t.Fatal("the driver did not end")
	}
}
