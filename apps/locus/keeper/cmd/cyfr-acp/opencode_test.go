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

// OpenCode's profile against the stand-in speaking as `opencode acp` 2.4.1
// does (fake_test.go, FAKE_OPENCODE).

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
	held, _ := os.ReadFile(filepath.Join(home, ".local", "share", "opencode", "fake.db"))
	return string(held)
}

// A session id of OpenCode's own form is taken and named on the wire, and
// goes on in a second process whose resume answer does not name it; an id
// of another form is gone without the program being asked, and one the
// program lacks is gone on its load's not-found answer alone.
func TestOpenCodeSessionsAreOfItsOwnForm(t *testing.T) {
	s := startOpenCode(t, "")
	session := freshOpenCode(s, map[string]any{})
	if !strings.HasPrefix(session, "ses_") || brainwire.IsUUID(session) {
		t.Fatalf("the session is OpenCode's own id: %q", session)
	}
	postText(s, "stp_1", "trn_1", "hello")
	s.until("idle")
	s.end()

	r := startOpenCode(t, s.home)
	if e := resumed(r, session, filesTool); e["t"] != "started" || e["session"] != session || e["fresh"] != false {
		t.Fatalf("the session goes on in a second process: %v", e)
	}
	r.end()

	g := startOpenCode(t, s.home)
	if e := resumed(g, brainwire.NewUUID(), filesTool); e["t"] != "gone" {
		t.Fatalf("a UUID is no session of OpenCode's: %v", e)
	}
	g.end()
	l := startOpenCode(t, s.home)
	if e := resumed(l, "ses_"+strings.Repeat("a", 26), filesTool); e["t"] != "gone" {
		t.Fatalf("a session the program lacks is gone: %v", e)
	}
}

// A post mid-turn is OpenCode's steer request: taken, it is accepted and
// the turn's idle names it; while no turn runs it is later; refused, it is
// refused; and a turn answered before its steer ends once the steer is.
func TestOpenCodeSteerIsItsOwnRequest(t *testing.T) {
	steerOf := func(t *testing.T, env string) []map[string]any {
		if env != "" {
			t.Setenv(env, "1")
		}
		s := startOpenCode(t, "")
		freshOpenCode(s, map[string]any{})
		postText(s, "stp_first", "trn_1", "slow")
		if e := s.expect("text"); e["delta"] != "Starting. " {
			t.Fatalf("the turn's first part streams: %v", e)
		}
		s.send(map[string]any{"t": "post", "id": "stp_second", "work": "trn_1", "content": []any{map[string]any{"type": "text", "text": "the steer"}}})
		return s.until("idle")
	}
	t.Run("taken", func(t *testing.T) {
		got := steerOf(t, "")
		if len(ofType(got, "accepted")) != 1 || saidOf(got) != "Starting. Read the steer: the steer" ||
			fmt.Sprint(got[len(got)-1]["answered"]) != "[stp_first stp_second]" {
			t.Fatalf("the steer is accepted into the turn its idle names: %v", got)
		}
	})
	t.Run("answered after the turn", func(t *testing.T) {
		got := steerOf(t, "FAKE_CONFIRM_LATE")
		accepted := -1
		for i, e := range got {
			if e["t"] == "accepted" && e["id"] == "stp_second" {
				accepted = i
			}
		}
		if accepted < 0 || accepted > len(got)-2 || fmt.Sprint(got[len(got)-1]["answered"]) != "[stp_first stp_second]" {
			t.Fatalf("the turn ends once its steer is answered, naming it: %v", got)
		}
	})
	t.Run("no turn", func(t *testing.T) {
		got := steerOf(t, "FAKE_STEER_NO_TURN")
		if later := ofType(got, "later"); len(later) != 1 || later[0]["id"] != "stp_second" ||
			fmt.Sprint(got[len(got)-1]["answered"]) != "[stp_first]" {
			t.Fatalf("a steer the program takes no turn for is later: %v", got)
		}
	})
	t.Run("refused", func(t *testing.T) {
		got := steerOf(t, "FAKE_STEER_FAIL")
		if refused := ofType(got, "refused"); len(refused) != 1 || refused[0]["id"] != "stp_second" ||
			fmt.Sprint(got[len(got)-1]["answered"]) != "[stp_first]" || strings.Contains(fmt.Sprint(refused), "HARNESS-WORDS") {
			t.Fatalf("a refused steer is refused in the driver's words: %v", got)
		}
	})
}

// A forget is OpenCode's own delete, proved by its load's not-found answer:
// the session leaves the program's store and another stays; a delete the
// program refuses, or one after which it still has the session, is a forget
// that failed.
func TestOpenCodeForgetIsItsDeleteProvedByItsLoad(t *testing.T) {
	s := startOpenCode(t, "")
	first := freshOpenCode(s, map[string]any{})
	postText(s, "stp_1", "trn_1", "hello")
	s.until("idle")
	s.end()
	o := startOpenCode(t, s.home)
	second := freshOpenCode(o, map[string]any{})
	o.send(map[string]any{"t": "forget", "id": "obx_uuid", "session": brainwire.NewUUID()})
	if e := o.expect("refused"); e["id"] != "obx_uuid" {
		t.Fatalf("a UUID names no session of OpenCode's: %v", e)
	}
	o.end()

	for _, env := range []string{"FAKE_DELETE_FAIL", "FAKE_DELETE_KEEPS"} {
		t.Setenv(env, "1")
		f := startOpenCode(t, s.home)
		f.expect("hello")
		f.send(map[string]any{"t": "forget", "id": "obx_fail", "session": first})
		if e := f.expect("refused"); e["id"] != "obx_fail" || strings.Contains(fmt.Sprint(e), "HARNESS-WORDS") || !strings.Contains(openCodeStore(s.home), first) {
			t.Fatalf("%s: a forget the program did not prove is refused in the driver's words: %v", env, e)
		}
		f.end()
		os.Unsetenv(env)
	}

	f := startOpenCode(t, s.home)
	f.expect("hello")
	f.send(map[string]any{"t": "forget", "id": "obx_1", "session": first})
	if e := f.expect("forgot"); e["id"] != "obx_1" || e["session"] != first {
		t.Fatalf("the forget is answered: %v", e)
	}
	if store := openCodeStore(s.home); strings.Contains(store, first) || !strings.Contains(store, second) {
		t.Fatalf("the forgotten session left the program's store and another stayed: %q", store)
	}
	if _, err := os.Lstat(instructionsFile(s.home, first)); !brainwire.Absent(err) {
		t.Fatalf("the driver's own record of the session went with it: %v", err)
	}
}

// A prompt's usage sums its output with its thoughts, names no cache
// writes as 0, and is partial.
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
}

// OpenCode's spent free allowance, as its error names it, is a limit's;
// another error that only mentions a usage limit is the provider's.
func TestOpenCodeSpentAllowanceIsALimit(t *testing.T) {
	cases := []struct{ words, kind string }{
		{"rpcerr:-32603:FreeUsageLimitError: Free usage limit reached", "rate_limited"},
		{"rpcerr:-32603:Could not read usage limit settings", "provider_error"},
	}
	for _, c := range cases {
		s := startOpenCode(t, "")
		freshOpenCode(s, map[string]any{})
		postText(s, "stp_1", "trn_1", c.words)
		errs := ofType(s.until("idle"), "error")
		if len(errs) != 1 || errs[0]["type"] != c.kind {
			t.Fatalf("%s: error %q: %v", c.words, c.kind, errs)
		}
	}
}

// OpenCode's own words at its spent free allowance reach the person after
// the driver's one line, as OpenCode 2.5.1 answered a prompt at the cap.
func TestOpenCodeSpentAllowanceSaysItsOwnWords(t *testing.T) {
	s := startOpenCode(t, "")
	freshOpenCode(s, map[string]any{})
	postText(s, "stp_1", "trn_1", "rpcerr:-32603:Internal error: Free usage limit reached. Connect a provider or subscribe to OpenCode Go to keep going, or switch models.")
	errs := ofType(s.until("idle"), "error")
	if len(errs) != 1 || errs[0]["type"] != "rate_limited" ||
		errs[0]["message"] != "OpenCode reported a usage or rate limit: HARNESS-WORDS Internal error: Free usage limit reached. Connect a provider or subscribe to OpenCode Go to keep going, or switch models." {
		t.Fatalf("the limit in OpenCode's own words: %v", errs)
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
		return "OpenCode reported a usage or rate limit; " + brainwire.UntilWords(at) + ": " + said
	}
	if len(errs) != 1 || errs[0]["type"] != "rate_limited" || errs[0]["message"] != lifts(before+8485) && errs[0]["message"] != lifts(after+8486) {
		t.Fatalf("the limit, when it lifts and OpenCode's words: %s", wire.String())
	}
}

// OpenCode's marks are OpenCode's alone: a frame marked as a sub-agent's
// is dropped and its free-limit words type an error a limit's for
// OpenCode, and for Cursor and Antigravity neither means anything.
func TestOnlyOpenCodeReadsItsOwnMarks(t *testing.T) {
	for _, p := range []*profile{cursor, antigravity, opencode} {
		t.Run(p.name, func(t *testing.T) {
			var wire bytes.Buffer
			d := testDriver(t, p, &wire)
			d.turn = &nativeTurn{work: "trn_1"}
			sessionUpdate(t, d, `{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"ordinary description"},"_meta":{"opencode/child-session":{"id":"child"}}}`)
			if (d.output == 0) != (p == opencode) {
				t.Fatalf("a frame marked as OpenCode's sub-agent's is dropped by OpenCode's driver alone: output %d", d.output)
			}
			if kind := errorKind(p, &rpcError{Code: -32603, Message: "Free usage limit reached"}); (kind == "rate_limited") != (p == opencode) {
				t.Fatalf("OpenCode's free-limit words are a limit's for OpenCode alone: %s", kind)
			}
		})
	}
}

// Each model is listed with the efforts OpenCode offers once it is
// selected, read in a listing session of the driver's own, also while a
// session runs, whose model the listing leaves; the listing session is
// deleted from the program's store. OpenCode answers a session unsigned
// and starts it on the model it last ran, so a listing names neither an
// account nor a default.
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
	if _, named := listing["account"]; named {
		t.Fatalf("a listing of OpenCode's names no account: %v", listing)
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

// CYFR's server takes no name of a server of the person's own, as the
// program itself lists them: `cyfr`, or else the first of `cyfr-2`,
// `cyfr-3`… that no listed server takes, a name another begins with as a
// tool prefix (`cyfr_x`) among them; a program that does not list them
// starts nothing.
func TestTheRelayTakesNoNameOfThePersonsServers(t *testing.T) {
	for _, p := range []*profile{opencode, antigravity} {
		for listed, want := range map[string]string{"": "cyfr", "cyfr,mine": "cyfr-2", "cyfr,cyfr-2": "cyfr-3", "mine,cyfr_x": "cyfr-2"} {
			t.Run(p.title+"/"+listed, func(t *testing.T) {
				home := t.TempDir()
				t.Setenv("HOME", home)
				t.Setenv("GEMINI_HOME", "")
				t.Setenv(fakeEnv, "1")
				if p == opencode {
					t.Setenv("FAKE_OPENCODE", "1")
				}
				t.Setenv("FAKE_SERVERS", listed)
				s := startDriverWith(t, p, home)
				s.expect("hello")
				s.send(startCommand("", map[string]any{}, filesTool))
				s.expect("started")
				servers := sessionGiven(s, "stp_params")["session"].(map[string]any)["mcpServers"].([]any)
				if len(servers) != 1 || servers[0].(map[string]any)["name"] != want {
					t.Fatalf("CYFR's server is named %s beside %q: %v", want, listed, servers)
				}
			})
		}
		t.Run(p.title+"/unlisted", func(t *testing.T) {
			home := t.TempDir()
			t.Setenv("HOME", home)
			t.Setenv("GEMINI_HOME", "")
			t.Setenv(fakeEnv, "1")
			if p == opencode {
				t.Setenv("FAKE_OPENCODE", "1")
			}
			t.Setenv("FAKE_SERVERS_FAIL", "1")
			s := startDriverWith(t, p, home)
			s.expect("hello")
			s.send(startCommand("", map[string]any{}, filesTool))
			if status := s.exit(); status == 0 || !strings.Contains(s.stderr.String(), "did not list its MCP servers") ||
				s.why() != "servers_unlisted" {
				t.Fatalf("a start with the person's servers unknown ends, saying why: %d %s", status, s.stderr.String())
			}
		})
	}
}

// Each request of a listing has a bound of its own: a selection the
// program never answers ends the efforts' reading, and a close it never
// answers still leaves the listing session deleted.
func TestAListingBoundsEachRequest(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv(fakeEnv, "1")
	t.Setenv("FAKE_OPENCODE", "1")
	t.Setenv("FAKE_SILENT_SELECT", "1")
	t.Setenv("FAKE_SILENT_CLOSE", "1")
	s := startDriverWith(t, opencode, home, func(d *driver) { d.answerWait = 500 * time.Millisecond })
	s.expect("hello")
	s.send(map[string]any{"t": "models", "id": "mdl_1"})
	listing := s.expect("models")
	if fmt.Sprint(listing["models"]) != "[map[efforts:[] id:opencode/big-pickle name:Opencode/big-pickle] map[efforts:[] id:probe/think name:Probe/think]]" {
		t.Fatalf("the models are listed, their efforts unread: %v", listing)
	}
	if store := strings.TrimSpace(openCodeStore(home)); store != "" {
		t.Fatalf("the listing session is deleted though its close was never answered: %q", store)
	}
}

// The record that a session has its instructions is written once the
// program answered the prompt that carried them: a program that ended
// before it did is handed them again in the session's next prompt.
func TestInstructionsAreRecordedOnceTheProgramTookThem(t *testing.T) {
	s := startOpenCode(t, "")
	session := freshOpenCode(s, map[string]any{})
	s.send(map[string]any{"t": "post", "id": "stp_die", "work": "trn_1", "content": []any{map[string]any{"type": "text", "text": "die"}}})
	s.expect("accepted")
	s.exit()
	r := startOpenCode(t, s.home)
	if e := resumed(r, session, filesTool); e["t"] != "started" {
		t.Fatalf("the session goes on: %v", e)
	}
	blocks := sessionGiven(r, "stp_params")["prompt"].(map[string]any)["prompt"].([]any)
	if len(blocks) != 2 || blocks[0].(map[string]any)["text"] != replacingWords+"be brief" {
		t.Fatalf("the instructions the program never took lead the next prompt: %v", blocks)
	}
	again := sessionGiven(r, "stp_params_2")["prompt"].(map[string]any)["prompt"].([]any)
	if len(again) != 1 {
		t.Fatalf("taken, they lead no later prompt: %v", again)
	}
}

// A forget is confirmed only by the not-found of the session asked about,
// and only an id of OpenCode's own form, `ses_` and 26 letters and digits,
// names one.
func TestOpenCodeForgetNeedsItsOwnSessionsNotFound(t *testing.T) {
	t.Setenv("FAKE_DELETE_KEEPS", "1")
	t.Setenv("FAKE_NOTFOUND_OTHER", "1")
	s := startOpenCode(t, "")
	s.expect("hello")
	for _, id := range []string{"ses_" + strings.Repeat("a", 26), "ses_" + strings.Repeat("a", 25), "ses_" + strings.Repeat("a", 27), "ses_" + strings.Repeat("a", 25) + "-"} {
		s.send(map[string]any{"t": "forget", "id": "obx_1", "session": id})
		if e := s.expect("refused"); e["id"] != "obx_1" {
			t.Fatalf("%s: no forget without its own not-found, nor of an id of another form: %v", id, e)
		}
	}
}

// Nothing of CYFR's calls is kept to match where the program never shows
// one in a form the driver can match: after each answer, none is held.
func TestOpenCodeHoldsNothingOfItsCallsAfterEach(t *testing.T) {
	s := startOpenCode(t, "")
	freshOpenCode(s, map[string]any{})
	postText(s, "stp_1", "trn_1", "executes")
	for n := 0; n < 3; n++ {
		got := s.until("ask")
		s.send(map[string]any{"t": "answer", "id": fmt.Sprintf("ans_%d", n), "ask": got[len(got)-1]["ask"], "content": "x", "is_error": false})
		s.expect("accepted")
		if sizes := inLoop(s, held); sizes[1] != 0 || sizes[2] != 0 {
			t.Fatalf("call %d: nothing of an answered call is held: %v", n+1, sizes)
		}
	}
	s.until("idle")
}

// A provider's refusal of the credential OpenCode holds for it says so, and
// says to connect that provider again on the program's terminal.
func TestOpenCodeProvidersRefusalNamesItsReconnection(t *testing.T) {
	s := startOpenCode(t, "")
	freshOpenCode(s, map[string]any{})
	postText(s, "stp_1", "trn_1", "rpcerr:-32000:Authentication required: provider authentication required")
	errs := ofType(s.until("idle"), "error")
	if len(errs) != 1 || errs[0]["type"] != "authentication" ||
		errs[0]["message"] != "OpenCode's provider refused the credential OpenCode holds for it; connect that provider again in OpenCode, on the program's terminal opened with the words `auth login`: HARNESS-WORDS Authentication required: provider authentication required" {
		t.Fatalf("the provider's refusal and its fix: %v", errs)
	}
}
