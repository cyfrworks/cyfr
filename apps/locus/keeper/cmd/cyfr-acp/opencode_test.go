// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// OpenCode's profile against the stand-in speaking as `opencode acp` does
// (fake_test.go, FAKE_OPENCODE).

func startOpenCode(t *testing.T, home string) *wireSession {
	t.Helper()
	if home == "" {
		home = t.TempDir()
	}
	t.Setenv("HOME", home)
	t.Setenv(fakeEnv, "1")
	t.Setenv("FAKE_OPENCODE", "1")
	return startDriverWith(t, opencode, home)
}

// freshOpenCode reads the driver's hello and starts a new session with
// CYFR's files tool.
func freshOpenCode(s *wireSession, config map[string]any) string {
	s.t.Helper()
	if e := s.expect("hello"); e["driver"] != "cyfr-opencode" {
		s.t.Fatalf("hello names OpenCode's driver: %v", e)
	}
	s.send(startCommand("", config, filesTool))
	started := s.expect("started")
	if _, named := started["account"]; started["fresh"] != true || named {
		s.t.Fatalf("a fresh start answers a new session, naming no account: %v", started)
	}
	return started["session"].(string)
}

func openCodeStore(home string) string {
	held, _ := os.ReadFile(filepath.Join(home, "fake-sessions"))
	return string(held)
}

// A session of OpenCode's is named on the wire by its own id and goes on in a
// second process whose resume answer does not name it. Its answer for one it
// lacks is an invalid parameter's, which says nothing by itself: the session
// is gone once every page of OpenCode's own listing lacks it, and uncertain
// where it is listed, as one of another folder is.
func TestOpenCodeSaysASessionIsGoneByItsWholeListing(t *testing.T) {
	s := startOpenCode(t, "")
	session := freshOpenCode(s, map[string]any{})
	if !strings.HasPrefix(session, "ses_") || brainwire.IsUUID(session) {
		t.Fatalf("the session is OpenCode's own id: %q", session)
	}
	s.end()

	r := startOpenCode(t, s.home)
	if e := resumed(r, session, filesTool); e["t"] != "started" || e["session"] != session || e["fresh"] != false {
		t.Fatalf("the session goes on in a second process: %v", e)
	}
	r.end()

	elsewhere := "ses_" + strings.Repeat("e", 26)
	fakeKeep(s.home, append(fakeSessions(s.home), [2]string{"ses_" + strings.Repeat("b", 26), "/a"}, [2]string{elsewhere, "/another/folder"}))
	g := startOpenCode(t, s.home)
	if e := resumed(g, "ses_"+strings.Repeat("a", 26), filesTool); e["t"] != "gone" {
		t.Fatalf("a session no page lists is gone: %v", e)
	}
	g.end()
	u := startOpenCode(t, s.home)
	if e := resumed(u, elsewhere, filesTool); e["t"] != "ending" || e["why"] != "uncertain" {
		t.Fatalf("a session of another folder is not gone: %v", e)
	}
}

// OpenCode runs one prompt at a time, so a post mid-turn is `later` at once
// and nothing of it is written.
func TestAPostMidTurnIsLaterAndWritesNothing(t *testing.T) {
	s := startOpenCode(t, "")
	freshOpenCode(s, map[string]any{})
	postText(s, "stp_first", "trn_1", "slow")
	s.expect("text")
	s.send(map[string]any{"t": "post", "id": "stp_second", "work": "trn_1", "content": []any{map[string]any{"type": "text", "text": "the steer"}}})
	if e := s.expect("later"); e["id"] != "stp_second" {
		t.Fatalf("a post mid-turn is later: %v", e)
	}
	got := s.until("idle")
	if saidOf(got) != "Starting. no steer came" || fmt.Sprint(got[len(got)-1]["answered"]) != "[stp_first]" {
		t.Fatalf("nothing of the later post was written: %v", got)
	}
	postText(s, "stp_second", "trn_1", "hello")
	if got := s.until("idle"); fmt.Sprint(got[len(got)-1]["answered"]) != "[stp_second]" {
		t.Fatalf("written again after the idle, it is the next prompt: %v", got)
	}
}

// A forget is OpenCode's own delete, proved by its listing: the session
// leaves it and another stays, and one already absent is forgotten. A delete
// refused is a plain refusal once the session is shown still there; one that
// answered well and kept it, or never answered, or whose listing does not
// read, is uncertain.
func TestOpenCodesForgetIsItsDeleteProvedByItsListing(t *testing.T) {
	s := startOpenCode(t, "")
	first := freshOpenCode(s, map[string]any{})
	s.end()
	o := startOpenCode(t, s.home)
	second := freshOpenCode(o, map[string]any{})
	o.end()
	forget := func(session string) map[string]any {
		f := startOpenCode(t, s.home)
		// Only the delete never answered waits its bound out.
		if os.Getenv("FAKE_DELETE") == "silent" {
			f.d.answerWait = 3 * time.Second
		}
		f.expect("hello")
		f.send(map[string]any{"t": "forget", "id": "obx_1", "session": session})
		e := f.next()
		f.end()
		return e
	}
	for _, c := range []struct {
		env, value string
		why        any
	}{{"FAKE_DELETE", "refuse", nil}, {"FAKE_DELETE", "keeps", "uncertain"}, {"FAKE_DELETE", "silent", "uncertain"}} {
		t.Setenv(c.env, c.value)
		if e := forget(first); e["t"] != "refused" || e["why"] != c.why || strings.Contains(fmt.Sprint(e), "HARNESS-WORDS") || !strings.Contains(openCodeStore(s.home), first) {
			t.Fatalf("%s: a forget not proved is refused in the driver's words: %v", c.value, e)
		}
		t.Setenv(c.env, "")
	}
	// A listing that lacks the session does not make a failed delete one.
	t.Setenv("FAKE_DELETE", "refuse")
	if e := forget("ses_" + strings.Repeat("a", 26)); e["t"] != "refused" || e["why"] != "uncertain" {
		t.Fatalf("a delete that failed removed nothing, whatever is listed: %v", e)
	}
	t.Setenv("FAKE_DELETE", "")
	for range 2 {
		if e := forget(first); e["t"] != "forgot" || e["id"] != "obx_1" || e["session"] != first {
			t.Fatalf("the session is forgotten, and again once absent: %v", e)
		}
	}
	if store := openCodeStore(s.home); strings.Contains(store, first) || !strings.Contains(store, second) {
		t.Fatalf("the forgotten session left the program's store and another stayed: %q", store)
	}
	t.Setenv("FAKE_LISTING", "error")
	if e := forget(second); e["t"] != "refused" || e["why"] != "uncertain" {
		t.Fatalf("a removal no listing shows is uncertain: %v", e)
	}
}

// A prompt's usage sums its output with its thoughts and is partial. A count
// OpenCode leaves out is none only because those it gives make its total: a
// total they do not make names no count.
func TestOpenCodeUsageSumsItsThoughtsAndIsPartial(t *testing.T) {
	s := startOpenCode(t, "")
	freshOpenCode(s, map[string]any{})
	postText(s, "stp_1", "trn_1", "hello")
	usages := ofType(s.until("idle"), "usage")
	want := []any{map[string]any{"model": "opencode/big-pickle",
		"counts": map[string]any{"input_tokens": float64(100), "output_tokens": float64(25), "cache_read_tokens": float64(30), "cache_write_tokens": float64(0)}}}
	if len(usages) != 1 || usages[0]["accounting"] != "partial" || !reflect.DeepEqual(usages[0]["models"], want) {
		t.Fatalf("the prompt's counts, output with thoughts, partial: %v", usages)
	}
	for raw, read := range map[string]bool{
		`{"inputTokens":60,"outputTokens":20,"totalTokens":130,"thoughtTokens":10,"cachedReadTokens":40}`: true,
		`{"inputTokens":20,"outputTokens":9,"totalTokens":29}`:                                            true,
		`{"inputTokens":20,"outputTokens":9,"totalTokens":40}`:                                            false,
		`{"inputTokens":20,"outputTokens":9}`:                                                             false,
		`{"inputTokens":60,"outputTokens":30,"totalTokens":90,"thoughtTokens":10,"cachedReadTokens":40}`:  false,
		`{"inputTokens":-1,"outputTokens":9,"totalTokens":8}`:                                             false,
	} {
		if accounting, models := promptUsage(json.RawMessage(raw), "m", opencode); accounting != "partial" || (len(models) == 1) != read {
			t.Errorf("%s: %s %v", raw, accounting, models)
		}
	}
}

// A failed prompt is typed by its error's `data`, as OpenCode documents it,
// and by nothing it says: its spent free allowance is a usage limit used up,
// and the same words with no data are the provider's error.
func TestOpenCodesFailureIsTypedByItsData(t *testing.T) {
	s := startOpenCode(t, "")
	freshOpenCode(s, map[string]any{})
	for i, c := range []struct{ words, kind, message string }{
		{`rpcdata:{"service":"session","errorName":"provider.free-limit","status":429}`, "usage_limited", "OpenCode reported that a usage limit is used up: HARNESS-WORDS Internal error"},
		{`rpcdata:{"errorName":"provider.rate-limit","status":429}`, "rate_limited", "OpenCode reported a rate limit: HARNESS-WORDS Internal error"},
		{`rpcdata:{"errorName":"provider.timeout"}`, "timed_out", "OpenCode reported that its provider did not answer in time: HARNESS-WORDS Internal error"},
		{`rpcdata:{"errorName":"provider.internal","status":503}`, "overloaded", "OpenCode reported its model service overloaded: HARNESS-WORDS Internal error"},
		{`rpcdata:{"errorName":"provider.new"}`, "provider_error", "OpenCode reported an error of its provider: HARNESS-WORDS Internal error"},
		{"rpcerr:-32603:FreeUsageLimitError: Free usage limit reached", "provider_error", "OpenCode reported an error of its provider: HARNESS-WORDS FreeUsageLimitError: Free usage limit reached"},
	} {
		postText(s, fmt.Sprintf("stp_%d", i), "trn_1", c.words)
		errs := ofType(s.until("idle"), "error")
		if len(errs) != 1 || errs[0]["type"] != c.kind || errs[0]["message"] != c.message {
			t.Fatalf("%s: error %q, %q: %v", c.words, c.kind, c.message, errs)
		}
	}
}

// OpenCode's error at its free cap gives how long until the limit lifts
// (`data.retryAfterMs`, as 2.5.1 answered a prompt at the cap): the error
// says when, after the driver's kind and before OpenCode's own words.
func TestOpenCodeSpentAllowanceSaysWhenItLifts(t *testing.T) {
	var wire bytes.Buffer
	d := testDriver(t, opencode, &wire)
	p := &prompt{id: 4}
	d.turn = &nativeTurn{work: "trn_1", posts: []string{}, open: []*prompt{p}}
	d.prompts["4"] = p
	const said = "Internal error: Free usage limit reached. Connect a provider or subscribe to OpenCode Go to keep going, or switch models."
	before := time.Now().Unix()
	if err := d.Line([]byte(`{"jsonrpc":"2.0","id":4,"error":{"code":-32603,"message":"` + said + `","data":{"service":"session","errorName":"provider.free-limit","status":429,"retryAfterMs":8485000}}}`)); err != nil {
		t.Fatal(err)
	}
	after := time.Now().Unix()
	var errs []map[string]any
	for _, line := range strings.Split(strings.TrimSpace(wire.String()), "\n") {
		var e map[string]any
		if json.Unmarshal([]byte(line), &e) == nil && e["t"] == "error" {
			errs = append(errs, e)
		}
	}
	lifts := func(at int64) string {
		return "OpenCode reported that a usage limit is used up; " + brainwire.UntilWords(at) + ": " + said
	}
	if len(errs) != 1 || errs[0]["type"] != "usage_limited" || errs[0]["message"] != lifts(before+8485) && errs[0]["message"] != lifts(after+8486) {
		t.Fatalf("the limit, when it lifts and OpenCode's words: %s", wire.String())
	}
}

// OpenCode's marks are OpenCode's alone: a frame marked as a sub-agent's
// is dropped, and its error's data types an error, for OpenCode; for Cursor
// and Antigravity neither means anything.
func TestOnlyOpenCodeReadsItsOwnMarks(t *testing.T) {
	for _, p := range []*profile{cursor, antigravity, opencode} {
		t.Run(p.name, func(t *testing.T) {
			var wire bytes.Buffer
			d := testDriver(t, p, &wire)
			d.turn = &nativeTurn{work: "trn_1"}
			sessionUpdate(t, d, `{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"ordinary description"},"_meta":{"opencode/child-session":{"id":"child"}}}`)
			if (wire.Len() == 0) != (p == opencode) {
				t.Fatalf("a frame marked as OpenCode's sub-agent's is dropped by OpenCode's driver alone: %s", wire.String())
			}
			if kind, _ := failed(p, &rpcError{Code: -32603, Data: json.RawMessage(`{"errorName":"provider.free-limit"}`)}, time.Now()); (kind == "usage_limited") != (p == opencode) {
				t.Fatalf("OpenCode's error data is OpenCode's alone: %s", kind)
			}
		})
	}
}

// Each model is listed with the efforts OpenCode offers once it is
// selected, read in a disposable session of the driver's own, also while a
// session runs, whose model the listing leaves; that session is deleted and
// shown gone before the listing answers, and one that is not is no listing.
// OpenCode starts a session on the model it last ran, so a listing names no
// default.
func TestOpenCodeEffortsAreReadBySelectingEachModel(t *testing.T) {
	s := startOpenCode(t, "")
	s.expect("hello")
	s.send(map[string]any{"t": "models", "id": "mdl_1"})
	listing := s.expect("models")
	want := []any{map[string]any{"id": "opencode/big-pickle", "name": "Opencode/big-pickle", "efforts": []any{}},
		map[string]any{"id": "probe/think", "name": "Probe/think", "efforts": []any{"low", "high"}}}
	if !reflect.DeepEqual(listing["models"], want) {
		t.Fatalf("each model with the efforts its selection offers: %v", listing)
	}
	if _, named := listing["default"]; named {
		t.Fatalf("a listing of OpenCode's names no default: %v", listing)
	}
	if store := strings.TrimSpace(openCodeStore(s.home)); store != "" {
		t.Fatalf("the listing session is deleted: %q", store)
	}
	s.send(startCommand("", map[string]any{"model": "probe/think", "effort": "high"}, filesTool))
	s.expect("started")
	s.send(map[string]any{"t": "models", "id": "mdl_2"})
	if again := s.expect("models"); !reflect.DeepEqual(again["models"], want) {
		t.Fatalf("a running session lists the same: %v", again)
	}
	given := sessionGiven(s, "stp_params")
	if fmt.Sprint(given["set"]) != "[map[configId:model value:probe/think] map[configId:effort value:high]]" {
		t.Fatalf("the running session's model and effort are the start's alone: %v", given["set"])
	}
	s.end()
	t.Setenv("FAKE_DELETE", "keeps")
	k := startOpenCode(t, s.home)
	k.expect("hello")
	k.send(map[string]any{"t": "models", "id": "mdl_3"})
	if e := k.expect("refused"); e["id"] != "mdl_3" || e["why"] != "uncertain" {
		t.Fatalf("a listing whose session stays says so: %v", e)
	}
}

// A call of CYFR's from inside OpenCode's own `execute` is an ask whose
// answer is the call's result, and `execute` itself is shown as the
// program's own tool, by its name.
func TestOpenCodeCallsInsideItsExecuteAreAsks(t *testing.T) {
	s := startOpenCode(t, "")
	freshOpenCode(s, map[string]any{})
	postText(s, "stp_1", "trn_1", "execute")
	// The program's line announcing execute and its stub's call reach the
	// driver by two ways, the program's output and the tool socket, so
	// either may come first; nothing CYFR shows or keeps rests on their
	// order (Aqua.Harness.Program tells a batch's asks before its own
	// tools, and keeps nothing of these). Both are awaited.
	var ask map[string]any
	var before []map[string]any
	for ask == nil || len(ofType(before, "own")) == 0 {
		e := s.next()
		before = append(before, e)
		if e["t"] == "ask" {
			ask = e
		}
	}
	if own := ofType(before, "own"); len(own) != 1 || own[0]["name"] != "execute" || own[0]["phase"] != "start" {
		t.Fatalf("execute is shown running while CYFR's call in it is held: %v", before)
	}
	if ask["name"] != "files" {
		t.Fatalf("CYFR's call is an ask: %v", ask)
	}
	s.send(map[string]any{"t": "answer", "id": "ans_1", "ask": ask["ask"], "content": "the notes", "is_error": false})
	got := s.until("idle")
	if saidOf(got) != `the tool answered "the notes", error false` {
		t.Fatalf("the answer is the call's result: %v", got)
	}
	if own := ofType(got, "own"); len(own) != 1 || own[0]["name"] != "execute" || own[0]["phase"] != "end" {
		t.Fatalf("execute ends as the program's own: %v", got)
	}
}

// OpenCode names each model step's message: its words before its own tool
// and after it are its two messages, under its two ids, with no break added.
func TestOpenCodesWordsAroundItsToolAreItsTwoMessages(t *testing.T) {
	s := startOpenCode(t, "")
	freshOpenCode(s, map[string]any{})
	postText(s, "stp_around", "trn_1", "around")
	saidHolds(t, s.until("idle"), []string{"Before the tool.", "After it."})
}

// OpenCode's words before a call of CYFR's are said before the call,
// whether its words after the call come under the next model step's id or
// under the same one.
func TestOpenCodesWordsBeforeACallOfCYFRsAreSaidBeforeIt(t *testing.T) {
	for _, words := range []string{"midpost", "midpost same"} {
		t.Run(words, func(t *testing.T) {
			s := startOpenCode(t, "")
			freshOpenCode(s, map[string]any{})
			postText(s, "stp_mid", "trn_1", words)
			saidBeforeAsk(t, s)
		})
	}
}

// A step of OpenCode's whose whole text is blank is said of nothing: it
// streamed, and no empty line of Aqua's is stored; the steps around it are
// said as they were.
func TestOpenCodesBlankStepIsNotSaid(t *testing.T) {
	s := startOpenCode(t, "")
	freshOpenCode(s, map[string]any{})
	postText(s, "stp_blank", "trn_1", "blankstep")
	got := s.until("idle")
	saidHolds(t, got, []string{"Before.", "After it."})
	streamed := ""
	for _, e := range ofType(got, "text") {
		if e["message"] == "msg_step_2" {
			streamed += e["delta"].(string)
		}
	}
	if streamed != "\n" {
		t.Fatalf("the blank step streamed as it was written: %q", streamed)
	}
}

// A sub-agent's frames, each marked as its child session's, are none of the
// turn's: its words, reasoning and tool emit nothing, and the call that
// started it starts and ends (#1237, S3 F5).
func TestOpenCodesActivityIsItsCallsAndOwnWords(t *testing.T) {
	s := startOpenCode(t, "")
	freshOpenCode(s, map[string]any{})
	postText(s, "stp_act", "trn_1", "activity")
	activityHolds(t, s, [2]string{"call_twin_a", "call_twin_b"}, "call_task", "The member said its own words.")
}

// OpenCode's notices that it retries its provider are not work: nothing of
// them reaches the wire, so CYFR's silence clock runs through them.
func TestOpenCodeRetryNoticesAreNotWork(t *testing.T) {
	s := startOpenCode(t, "")
	freshOpenCode(s, map[string]any{})
	postText(s, "stp_1", "trn_1", "retry")
	got := s.until("idle")
	for _, e := range got {
		switch e["t"] {
		case "text", "said", "usage", "idle":
		default:
			t.Fatalf("a retry notice wrote an event: %v", e)
		}
	}
	if strings.Contains(s.output(), "RETRY-CANARY") || saidOf(got) != "reached it" {
		t.Fatalf("nothing of a retry notice reaches the wire: %v", got)
	}
}

// CYFR's server takes no name of a server of the person's own, as OpenCode's
// own configuration names them: `cyfr`, or else the first of `cyfr-2`,
// `cyfr-3`… that none takes, a name another begins with as a tool prefix
// (`cyfr_x`) among them; a program that does not print it starts nothing.
func TestTheRelayTakesNoNameOfThePersonsServers(t *testing.T) {
	for listed, want := range map[string]string{"": "cyfr", "cyfr,mine": "cyfr-2", "cyfr,cyfr-2": "cyfr-3", "mine,cyfr_x": "cyfr-2"} {
		t.Run(listed, func(t *testing.T) {
			t.Setenv("FAKE_SERVERS", listed)
			s := startOpenCode(t, "")
			freshOpenCode(s, map[string]any{})
			servers := sessionGiven(s, "stp_params")["session"].(map[string]any)["mcpServers"].([]any)
			if len(servers) != 1 || servers[0].(map[string]any)["name"] != want {
				t.Fatalf("CYFR's server is named %s beside %q: %v", want, listed, servers)
			}
		})
	}
	t.Setenv("FAKE_SERVERS_FAIL", "1")
	s := startOpenCode(t, "")
	s.expect("hello")
	s.send(startCommand("", map[string]any{}, filesTool))
	if status := s.exit(); status == 0 || !strings.Contains(s.stderr.String(), "did not list its MCP servers") || s.why() != "servers_unlisted" {
		t.Fatalf("a start with the person's servers unknown ends, saying why: %d %s", status, s.stderr.String())
	}
}

// Each request of a listing has a bound of its own: a selection the
// program never answers ends the efforts' reading, and still leaves the
// listing session deleted.
func TestAListingBoundsEachRequest(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv(fakeEnv, "1")
	t.Setenv("FAKE_OPENCODE", "1")
	t.Setenv("FAKE_SILENT_SELECT", "1")
	s := startDriverWith(t, opencode, home, func(d *driver) { d.answerWait = 500 * time.Millisecond })
	s.expect("hello")
	s.send(map[string]any{"t": "models", "id": "mdl_1"})
	listing := s.expect("models")
	if fmt.Sprint(listing["models"]) != "[map[efforts:[] id:opencode/big-pickle name:Opencode/big-pickle] map[efforts:[] id:probe/think name:Probe/think]]" {
		t.Fatalf("the models are listed, their efforts unread: %v", listing)
	}
	if store := strings.TrimSpace(openCodeStore(home)); store != "" {
		t.Fatalf("the listing session is deleted though a selection was never answered: %q", store)
	}
}

// OpenCode's instructions are a text block of their own for its model alone,
// outside the person's message, at the head of a process's first prompt and
// of no other; a prompt that failed hands them again, and so does the next
// process.
func TestOpenCodesInstructionsAreTheAssistantsOwnBlock(t *testing.T) {
	leads := func(given map[string]any) bool {
		t.Helper()
		blocks := given["prompt"].(map[string]any)["prompt"].([]any)
		first := blocks[0].(map[string]any)
		if len(blocks) == 1 {
			return false
		}
		if len(blocks) != 2 || !strings.HasSuffix(first["text"].(string), "\nbe brief") ||
			!reflect.DeepEqual(first["annotations"], map[string]any{"audience": []any{"assistant"}}) || blocks[1].(map[string]any)["annotations"] != nil {
			t.Fatalf("the instructions are the assistant's own block, and the person's words are not: %v", blocks)
		}
		return true
	}
	s := startOpenCode(t, "")
	session := freshOpenCode(s, map[string]any{})
	postText(s, "stp_fails", "trn_1", "rpcerr:-32603:Internal error")
	s.until("idle")
	if !leads(sessionGiven(s, "stp_1")) || leads(sessionGiven(s, "stp_2")) {
		t.Fatal("a failed prompt's instructions lead the next, and then no other")
	}
	s.end()
	r := startOpenCode(t, s.home)
	resumed(r, session, filesTool)
	if !leads(sessionGiven(r, "stp_3")) {
		t.Fatal("a resume hands them again")
	}
}

// OpenCode's check: one question in a disposable session in a folder of its
// own, on the model asked, in a mode with no tool (the stand-in answers no
// other, and none on another model than the one asked), the session shown
// gone before the answer. A turn that ran a tool, moved to another model,
// said nothing, failed, ended at a limit, asked the person or never ended
// did not pass; nor does a model it does not have, or a session whose
// removal is not shown. Settings it tells of late are awaited as long as the
// check has time, past which it did not answer in time; one missing from
// those it told of is not offered, said well before the check's time ends.
func TestOpenCodesCheckIsOneAnswerWithNoToolAndNothingKept(t *testing.T) {
	for _, c := range []struct {
		name, env, value, model string
		answer                  string
		why                     any
		reason                  string
	}{
		{"the default", "", "", "", "ready", nil, ""},
		{"a model", "", "", "probe/think", "ready", nil, ""},
		{"its folder read late", "FAKE_LATE", "2s", "probe/think", "ready", nil, ""},
		{"its folder never read", "FAKE_LATE", "never", "probe/think", "refused", nil, "OpenCode did not answer CYFR's check: it did not answer in time."},
		{"its settings without the mode", "FAKE_LATE", "without", "", "refused", nil, "OpenCode does not offer the mode of CYFR's check, so it was not sent."},
		{"a model it lacks", "", "", "probe/none", "refused", nil, "OpenCode does not offer the model of CYFR's check, so it was not sent."},
		{"a tool ran", "FAKE_CHECK", "tool", "", "refused", nil, ""},
		{"another model", "FAKE_CHECK", "model", "", "refused", nil, ""},
		{"nothing said", "FAKE_CHECK", "empty", "", "refused", nil, ""},
		{"a failure", "FAKE_CHECK", "error", "", "refused", nil, ""},
		{"a limit", "FAKE_CHECK", "stop", "", "refused", nil, ""},
		{"a question", "FAKE_CHECK", "question", "", "refused", nil, ""},
		{"no answer", "FAKE_CHECK", "slow", "", "refused", nil, ""},
		{"kept", "FAKE_DELETE", "keeps", "", "refused", "uncertain", ""},
		{"removal refused", "FAKE_DELETE", "refuse", "", "refused", "uncertain", ""},
		{"listing unread", "FAKE_LISTING", "error", "", "refused", "uncertain", ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			if c.env != "" {
				t.Setenv(c.env, c.value)
			}
			t.Setenv("TMPDIR", t.TempDir())
			s := startOpenCode(t, "")
			if c.value == "slow" || c.value == "never" {
				s.d.checkWait = 3 * time.Second
			}
			s.expect("hello")
			command := map[string]any{"t": "check", "id": "chk_1"}
			t.Setenv("FAKE_CHECK_MODEL", "opencode/big-pickle")
			if c.model != "" {
				command["model"] = c.model
				t.Setenv("FAKE_CHECK_MODEL", c.model)
			}
			began := time.Now()
			s.send(command)
			if e := s.next(); e["t"] != c.answer || e["id"] != "chk_1" || e["why"] != c.why || e["account"] != nil {
				t.Fatalf("%s: %v, not %s %v", c.name, e, c.answer, c.why)
			} else if c.reason != "" && e["reason"] != c.reason {
				t.Fatalf("%s: the person reads %v, not %q", c.name, e["reason"], c.reason)
			}
			if kept := fakeSessions(s.home); c.why == nil && len(kept) != 0 {
				t.Fatalf("no session is left: %v", kept)
			}
			log, _ := os.ReadFile(filepath.Join(s.home, "fake-acp.log"))
			if stopped := c.value == "question" || c.value == "slow"; stopped != strings.Contains(string(log), "\ncancel\ndelete ") {
				t.Fatalf("a prompt that did not end is cancelled before its session is removed: %q", log)
			}
			if c.value == "question" && time.Since(began) > 15*time.Second {
				t.Fatalf("a question ends the check at once: %s", time.Since(began))
			}
			if strings.Contains(string(log), "set model=probe/none") {
				t.Fatalf("a model it lacks is never asked for: %q", log)
			}
			if left, _ := os.ReadDir(os.Getenv("TMPDIR")); len(left) != 0 {
				t.Fatalf("no folder is left: %v", left)
			}
		})
	}
}

// OpenCode may answer a session before it has read the folder's own models:
// a crew member's model it tells of after is started on, and listed.
func TestOpenCodesModelToldAfterItsSessionIsStartedOnAndListed(t *testing.T) {
	t.Setenv("FAKE_LATE", "0s")
	s := startOpenCode(t, "")
	freshOpenCode(s, map[string]any{"model": "probe/think", "effort": "high"})
	s.end()
	l := startOpenCode(t, "")
	l.expect("hello")
	l.send(map[string]any{"t": "models", "id": "mdl_1"})
	if models := l.expect("models")["models"].([]any); len(models) != 2 || fmt.Sprint(models[1].(map[string]any)["efforts"]) != "[low high]" {
		t.Fatalf("the listing has the model told of after: %v", models)
	}
}

// The stand-in answers the check in no session that could run a tool: a
// driver that left out its folder's configuration, its mode or gave a server
// would be refused, which is what makes the check above one.
func TestTheStandInsCheckNeedsEachOption(t *testing.T) {
	whole := opencode.checks.files[".opencode/opencode.json"]
	for name, files := range map[string]map[string]string{
		"no configuration": {},
		"tools allowed":    {".opencode/opencode.json": strings.Replace(whole, "deny", "allow", 1)},
		"a title asked":    {".opencode/opencode.json": strings.Replace(whole, `"disabled": true`, `"disabled": false`, 1)},
	} {
		t.Run(name, func(t *testing.T) {
			p := *opencode
			p.checks = &checking{mode: "cyfr-check", files: files}
			s := startOpenCode(t, "")
			s.end()
			c := startDriverWith(t, &p, s.home, func(d *driver) { d.checkWait = 3 * time.Second })
			t.Setenv("FAKE_CHECK_MODEL", "opencode/big-pickle")
			c.expect("hello")
			c.send(map[string]any{"t": "check", "id": "chk_1"})
			c.expect("refused")
		})
	}
}

// A person who denies OpenCode's `execute` has CYFR's tools listed by its
// server's name: such a call is CYFR's, so it is no own row and nothing of
// it is shown.
func TestOpenCodesDirectCallOfCYFRsIsNoOwnRow(t *testing.T) {
	t.Setenv("FAKE_SERVERS", "cyfr")
	s := startOpenCode(t, "")
	freshOpenCode(s, map[string]any{})
	postText(s, "stp_1", "trn_1", "direct")
	if got := s.until("idle"); len(ofType(got, "own")) != 0 || strings.Contains(s.output(), "DIRECT-CANARY") {
		t.Fatalf("CYFR's call is no own row: %v", got)
	}
}

// CYFR's calls inside one `execute` are asked one after another, each
// answered before the next.
func TestOpenCodeAsksEachCallOfAnExecute(t *testing.T) {
	s := startOpenCode(t, "")
	freshOpenCode(s, map[string]any{})
	postText(s, "stp_1", "trn_1", "executes")
	for n := range 3 {
		got := s.until("ask")
		s.send(map[string]any{"t": "answer", "id": fmt.Sprintf("ans_%d", n), "ask": got[len(got)-1]["ask"], "content": fmt.Sprint(n), "is_error": false})
		s.expect("accepted")
	}
	if said := saidOf(s.until("idle")); said != "answered 0,1,2" {
		t.Fatalf("each call has its own answer: %q", said)
	}
}

// A provider's refusal of the credential OpenCode holds for it says so, and
// says to connect that provider again.
func TestOpenCodeProvidersRefusalNamesItsReconnection(t *testing.T) {
	s := startOpenCode(t, "")
	freshOpenCode(s, map[string]any{})
	postText(s, "stp_1", "trn_1", "rpcerr:-32000:Authentication required: provider authentication required")
	errs := ofType(s.until("idle"), "error")
	if len(errs) != 1 || errs[0]["type"] != "authentication" ||
		errs[0]["message"] != "OpenCode's provider refused the credential OpenCode holds for it; connect that provider again with Sign in on the Programs page: HARNESS-WORDS Authentication required: provider authentication required" {
		t.Fatalf("the provider's refusal and its fix: %v", errs)
	}
}
