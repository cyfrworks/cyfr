// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"bufio"
	"cmp"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/brainwire"
	"github.com/cyfr/locus/keeper/internal/toolsock"
)

// fakeGrok is the stand-in as Grok Build (FAKE_GROK), in the shapes
// `grok agent --no-leader stdio` was recorded writing at 2.0.25: a session's
// model and effort as config options and its mode as none; -32000 signed out;
// a resume and a load of a session it lacks answered -32603 with FS_NOT_FOUND
// and no session named; a listing that lacks a session never prompted; a
// client's MCP tool called through its own `use_tool`, after a permission; each
// update of the turn's marked with its `promptId`, and none of a sub-agent's or
// of a finished background command; and usage in the answer's `_meta`, its
// input the whole prompt's. A prompt's last text picks what the turn does:
//
//	params      replies with what the session, the prompt and its process were given
//	files       calls CYFR's `files` through its session's server
//	theirs      calls a tool of the person's server `github`
//	calls:K     calls the MCP tool `K`, `OURS` in it the name of CYFR's server
//	unmetered   replies, its model service having given no usage
//	usage:J     replies with the usage J, "" for none
//	remove       asks leave to run a command; refused, it ends the turn cancelled
//	sub-agent   starts one that says words, runs a command and calls CYFR's `files`
//	background  leaves `make watch` running; stirred, it ends it and works on
//	slow        streams, then waits for the turn's cancel
//	fails:E     answers with the JSON-RPC error E
//
// FAKE_SIGNED_OUT refuses each session; FAKE_HELD says another of its processes
// holds each; FAKE_CLEAN is its removal's, as Antigravity's stand-in has it.
func fakeGrok() int {
	home, args := os.Getenv("HOME"), os.Args[1:]
	switch words := strings.Join(args, " "); {
	case words == "agent --no-leader stdio":
	case strings.HasPrefix(words, "sessions delete ") && len(args) == 3:
		if os.Getenv("FAKE_CLEAN") == "skip" {
			fmt.Println("Error: session is open in another grok process")
			return 1
		}
		if wait, err := time.ParseDuration(os.Getenv("FAKE_CLEAN_TAKES")); err == nil {
			_ = os.WriteFile(filepath.Join(home, "fake-removal-started"), nil, 0o600)
			time.Sleep(wait) // sleep-ok: the test closes while native removal is running
		}
		fakeKeep(home, slices.DeleteFunc(fakeSessions(home), func(s [2]string) bool { return s[0] == args[2] }))
		fmt.Println("Deleted session " + args[2])
		return 0
	default:
		fmt.Fprintln(os.Stderr, "fake-grok: not started as Grok Build is:", words)
		return 2
	}
	fmt.Fprintln(os.Stderr, stderrCanary)

	var mu sync.Mutex
	write := func(v any) {
		line, _ := json.Marshal(v)
		mu.Lock()
		defer mu.Unlock()
		_, _ = os.Stdout.Write(append(line, '\n'))
	}
	answer := func(id json.RawMessage, result any) {
		write(map[string]any{"jsonrpc": "2.0", "id": id, "result": result})
	}
	fail := func(id json.RawMessage, e string) {
		write(map[string]any{"jsonrpc": "2.0", "id": id, "error": json.RawMessage(e)})
	}
	var session, server, socket string
	var given map[string]any
	model, effort := "grok-4.7", "high"
	options := func() []any {
		option := func(id, category, current string, values ...string) any {
			choices := []any{}
			for _, v := range values {
				choices = append(choices, map[string]any{"value": v, "name": v})
			}
			return map[string]any{"id": id, "name": id, "category": category, "type": "select", "currentValue": current, "options": choices}
		}
		out := []any{option("model", "model", model, "grok-4.7", "grok-plain")}
		if model == "grok-4.7" {
			out = append(out, option("reasoning_effort", "thought_level", effort, "high", "low"))
		}
		return out
	}
	begun := func(id json.RawMessage, params map[string]any, named bool) {
		given, server, socket = params, fakeServer(params), ""
		if server != "" {
			argv := params["mcpServers"].([]any)[0].(map[string]any)["args"].([]any)
			socket = fmt.Sprint(argv[len(argv)-1])
		}
		result := map[string]any{"modes": map[string]any{"currentModeId": "default", "availableModes": []any{map[string]any{"id": "default", "name": "Agent"}}},
			"configOptions": options()}
		if named {
			result["sessionId"] = session
		}
		answer(id, result)
		if socket != "" {
			var listing toolsock.Listing
			go func(name string) { _ = toolsock.Ask(name, toolsock.Request{Op: "list"}, &listing) }(socket)
		}
	}

	var asked, replies = 0, make(chan string, 1)
	cancelled := make(chan struct{}, 1)
	turn := func(id json.RawMessage, words string, params map[string]any) {
		prompt := brainwire.NewUUID()
		update := func(marked bool, u map[string]any) {
			n := map[string]any{"sessionId": session, "update": u}
			if marked {
				n["_meta"] = map[string]any{"promptId": prompt, "turnStartMs": 1798094811055}
			}
			write(map[string]any{"jsonrpc": "2.0", "method": "session/update", "params": n})
		}
		says := func(marked bool, text string) {
			update(marked, map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]any{"type": "text", "text": text}})
		}
		usage := map[string]any{"inputTokens": 2000, "outputTokens": 100, "totalTokens": 2100, "cachedReadTokens": 1200, "cacheCreationTokens": 50,
			"reasoningTokens": 40, "modelCalls": 2, "numTurns": 1, "modelUsage": map[string]any{model: map[string]any{"inputTokens": 2000}}}
		over := func(stop string) {
			meta := map[string]any{"sessionId": session, "promptId": prompt, "modelId": model, "usage": usage}
			if usage[""] != nil {
				delete(meta, "usage")
			}
			write(map[string]any{"jsonrpc": "2.0", "method": "_x.ai/session_notification", "params": map[string]any{"sessionId": session,
				"update": map[string]any{"sessionUpdate": "turn_completed", "prompt_id": prompt, "stop_reason": stop}}})
			answer(id, map[string]any{"stopReason": stop, "_meta": meta})
		}
		// calls shows a call as Grok does, asks leave for it, and says whether it
		// was given it.
		calls := func(marked bool, call, title, kind, asks string, input map[string]any) bool {
			update(marked, map[string]any{"sessionUpdate": "tool_call", "toolCallId": call, "title": cond(kind == "execute", "run_terminal_command", "use_tool"), "rawInput": input})
			update(marked, map[string]any{"sessionUpdate": "tool_call_update", "toolCallId": call, "title": title, "kind": kind, "rawInput": input, "locations": []any{}})
			asked++
			write(map[string]any{"jsonrpc": "2.0", "id": asked, "method": "session/request_permission", "params": map[string]any{"sessionId": session,
				"toolCall": map[string]any{"toolCallId": call, "kind": kind, "title": title, "rawInput": input},
				"options": []any{map[string]any{"optionId": "always-allow", "name": asks, "kind": "allow_always"},
					map[string]any{"optionId": "allow-once", "name": "Yes, proceed", "kind": "allow_once"},
					map[string]any{"optionId": "reject-once", "name": "No, and tell Grok what to do differently", "kind": "reject_once"}}}})
			return <-replies == "allow-once"
		}
		ends := func(marked bool, call, status string, output map[string]any) {
			update(marked, map[string]any{"sessionUpdate": "tool_call_update", "toolCallId": call, "status": status, "rawOutput": output})
		}
		mcp := func(marked bool, call, on, tool string) string {
			key := on + "__" + tool
			if !calls(marked, call, key, "other", "always allow", map[string]any{"variant": "MCPTool", "tool_name": key, "tool_input": map[string]any{"path": call}}) {
				return "refused"
			}
			said := "the person's"
			if on == server {
				var result toolsock.Result
				if err := toolsock.Ask(socket, toolsock.Request{Op: "call", Name: tool, Arguments: json.RawMessage(`{"path":"` + call + `"}`)}, &result); err != nil {
					said = err.Error()
				} else {
					said = result.Text
				}
			}
			ends(marked, call, "completed", map[string]any{"type": "MCP", "output": said})
			return said
		}
		switch {
		case words == "params":
			text, _ := json.Marshal(map[string]any{"session": given, "prompt": params["prompt"], "asks": os.Getenv("GROK_ASK_USER_QUESTION")})
			says(true, string(text))
		case words == "files":
			says(true, "It said: "+mcp(true, "call_1", server, "files"))
		case words == "theirs":
			says(true, mcp(true, "call_1", "github", "search"))
		case strings.HasPrefix(words, "calls:"):
			key := strings.ReplaceAll(strings.TrimPrefix(words, "calls:"), "OURS", server)
			calls(true, "call_1", key, "other", "always allow", map[string]any{"variant": "MCPTool", "tool_name": key, "tool_input": map[string]any{}})
			ends(true, "call_1", "completed", map[string]any{"type": "MCP"})
		case words == "unmetered":
			usage = map[string]any{"inputTokens": 0, "outputTokens": 0, "totalTokens": 0, "cachedReadTokens": 0, "cacheCreationTokens": 0,
				"reasoningTokens": 0, "modelCalls": 0, "numTurns": 0}
			says(true, "Hello.")
		case strings.HasPrefix(words, "usage:"):
			usage = map[string]any{"": "none"}
			_ = json.Unmarshal([]byte(strings.TrimPrefix(words, "usage:")), &usage)
			says(true, "Hello.")
		case words == "remove":
			if !calls(true, "call_1", "Execute `rm x`", "execute", "Yes, and don't ask again for bash commands", map[string]any{"variant": "Bash", "command": "rm x"}) {
				ends(true, "call_1", "failed", nil)
				over("cancelled")
				return
			}
			ends(true, "call_1", "in_progress", nil)
			ends(true, "call_1", "completed", map[string]any{"type": "Bash", "exit_code": 0})
			says(true, "Touched.")
		case words == "sub-agent":
			update(true, map[string]any{"sessionUpdate": "tool_call", "toolCallId": "call_task", "title": "spawn_subagent", "rawInput": map[string]any{"description": "Look about"}})
			update(false, map[string]any{"sessionUpdate": "user_message_chunk", "content": map[string]any{"type": "text", "text": "Look."}, "_meta": map[string]any{"taskCallId": "call_task"}})
			calls(false, "call_c", "Execute `make`", "execute", "Yes", map[string]any{"command": "make"})
			ends(false, "call_c", "in_progress", nil)
			ends(false, "call_c", "completed", nil)
			said := mcp(false, "call_d", server, "files")
			says(false, "CHILD SAYS")
			ends(true, "call_task", "completed", map[string]any{"type": "SubagentCompleted", "output": "CHILD SAYS"})
			says(true, "It looked: "+said)
		case words == "background":
			child := exec.Command("/bin/sleep", "33")
			if err := child.Start(); err != nil {
				panic(err)
			}
			input := map[string]any{"variant": "Bash", "command": "make watch", "is_background": true}
			update(true, map[string]any{"sessionUpdate": "tool_call", "toolCallId": "call_bg", "title": "run_terminal_command", "rawInput": input})
			update(true, map[string]any{"sessionUpdate": "tool_call_update", "toolCallId": "call_bg", "kind": "execute", "status": "completed", "rawInput": input,
				"title": "[bg] make watch (815117)", "rawOutput": map[string]any{"type": "BackgroundTaskStarted", "task_id": "call_bg", "status": "running", "pid": child.Process.Pid}})
			says(true, "It runs.")
			over("end_turn")
			stirred()
			_ = child.Process.Kill()
			_ = child.Wait()
			ends(false, "call_bg", "", map[string]any{"type": "Bash", "exit_code": 0})
			prompt = "task-completed-call_bg#" + brainwire.NewUUID()
			update(true, map[string]any{"sessionUpdate": "user_message_chunk", "content": map[string]any{"type": "text", "text": "<system-reminder>done</system-reminder>"}})
			says(true, "It ended.")
			return
		case words == "slow":
			says(true, "Starting.")
			<-cancelled
			over("cancelled")
			return
		case strings.HasPrefix(words, "fails:"):
			fail(id, strings.TrimPrefix(words, "fails:"))
			return
		default:
			says(true, "Hello.")
		}
		over("end_turn")
	}

	missing := func(id json.RawMessage) {
		fail(id, `{"code":-32603,"message":"Path not found.","data":{"detail":"No such file or directory (os error 2)","code":"FS_NOT_FOUND"}}`)
	}
	in := bufio.NewReader(os.Stdin)
	for {
		line, err := in.ReadBytes('\n')
		var m rpc
		if json.Unmarshal(line, &m) == nil {
			var params map[string]any
			_ = json.Unmarshal(m.Params, &params)
			switch m.Method {
			case "":
				var said struct {
					Outcome struct {
						Option string `json:"optionId"`
					} `json:"outcome"`
				}
				_ = json.Unmarshal(m.Result, &said)
				replies <- said.Outcome.Option
			case "initialize":
				answer(m.ID, json.RawMessage(`{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"promptCapabilities":{"image":true,"audio":false,"embeddedContext":true},`+
					`"mcpCapabilities":{"http":true,"sse":true},"sessionCapabilities":{"list":{},"resume":{},"close":{}},"auth":{}},`+
					`"authMethods":[{"id":"grok.com","name":"Grok Build","description":"Sign in with Grok Build"}],"_meta":{"agentVersion":"2.0.25","defaultAuthMethodId":null}}`))
			case "session/new":
				if os.Getenv("FAKE_SIGNED_OUT") != "" {
					fail(m.ID, `{"code":-32000,"message":"Authentication required"}`)
					break
				}
				session = brainwire.NewUUID()
				cwd, _ := params["cwd"].(string)
				fakeKeep(home, append(fakeSessions(home), [2]string{session, cwd}))
				_ = os.WriteFile(filepath.Join(home, "fake-empty-"+session), nil, 0o600)
				begun(m.ID, params, true)
			case "session/resume", "session/load":
				id, _ := params["sessionId"].(string)
				if os.Getenv("FAKE_HELD") != "" {
					fail(m.ID, `{"code":-32600,"message":"The session is open in another process.","data":{"code":"held_by_other_process"}}`)
					break
				}
				if !slices.ContainsFunc(fakeSessions(home), func(s [2]string) bool { return s[0] == id }) {
					missing(m.ID)
					break
				}
				session = id
				begun(m.ID, params, false)
			case "session/list":
				fakeList(home, params, false, func(v any) { answer(m.ID, v) }, func() { missing(m.ID) })
			case "session/set_config_option":
				if value, _ := params["value"].(string); params["configId"] == "model" {
					model = value
				} else {
					effort = value
				}
				answer(m.ID, map[string]any{"configOptions": options()})
			case "session/prompt":
				_ = os.Remove(filepath.Join(home, "fake-empty-"+session))
				blocks, _ := params["prompt"].([]any)
				last, _ := blocks[len(blocks)-1].(map[string]any)
				words, _ := last["text"].(string)
				go turn(m.ID, words, params)
			case "session/cancel":
				cancelled <- struct{}{}
			case "session/close":
				answer(m.ID, map[string]any{})
			}
		}
		if err != nil {
			return 0
		}
	}
}

func startGrok(t *testing.T, home string) *wireSession {
	t.Helper()
	if home == "" {
		home = t.TempDir()
	}
	t.Setenv("HOME", home)
	t.Setenv(fakeEnv, "1")
	t.Setenv("FAKE_GROK", "1")
	return startDriverWith(t, grok, home)
}

// A new session's instructions are its rules, which it keeps; a session gone
// on with is handed the start's own at the head of its first prompt, once.
// Its tool that asks by a request nothing documents is off.
func TestGroksInstructionsAreASessionsRulesAndLeadALaterStart(t *testing.T) {
	s := startGrok(t, "")
	session := startFresh(s, map[string]any{})
	given := sessionGiven(s, "stp_1")
	if meta := given["session"].(map[string]any)["_meta"]; !reflect.DeepEqual(meta, map[string]any{"rules": "be brief"}) || len(given["prompt"].([]any)) != 1 {
		t.Fatalf("a new session is given them as its rules, and its prompt none: %v", given)
	}
	if given["asks"] != "0" {
		t.Fatalf("Grok's own question tool is off: %v", given["asks"])
	}
	s.end()

	r := startGrok(t, s.home)
	if e := resumed(r, session, filesTool); e["t"] != "started" || e["session"] != session || e["fresh"] != false {
		t.Fatalf("the session goes on in a second process: %v", e)
	}
	given = sessionGiven(r, "stp_2")
	blocks := given["prompt"].([]any)
	if len(blocks) != 2 || given["session"].(map[string]any)["_meta"] != nil {
		t.Fatalf("the instructions lead the prompt, and are no rules: %v", given)
	}
	if text, _ := blocks[0].(map[string]any)["text"].(string); !strings.HasPrefix(text, "Your current instructions") || !strings.HasSuffix(text, "\nbe brief") {
		t.Fatalf("they are the start's own, in place of any before: %v", blocks[0])
	}
	if again := sessionGiven(r, "stp_3"); len(again["prompt"].([]any)) != 1 {
		t.Fatalf("they are handed once: %v", again)
	}
}

// A call of CYFR's tools, which Grok makes through a tool of its own after a
// permission, is an ask and nothing else: no question to the person, no own
// row. One of the person's server is the person's to allow, and an own row
// under that server's name.
func TestGroksCallOfCYFRsIsAnAskAndThePersonsServersAQuestion(t *testing.T) {
	s := startGrok(t, "")
	startFresh(s, map[string]any{})
	postText(s, "stp_1", "trn_1", "files")
	ask := s.expect("ask")
	if ask["name"] != "files" {
		t.Fatalf("it is an ask by its tool: %v", ask)
	}
	s.send(map[string]any{"t": "answer", "id": "ans_1", "ask": ask["ask"], "content": "three lines", "is_error": false})
	s.expect("accepted")
	got := s.until("idle")
	if saidOf(got) != "It said: three lines" || len(ofType(got, "own")) != 0 {
		t.Fatalf("its answer reaches Grok, and it is no row of Grok's own: %v", got)
	}

	q, _ := asked(t, s, "theirs")
	if about := q["about"].(map[string]any); about["name"] != "mcp:github/search" {
		t.Fatalf("the person is asked of their server's tool: %v", q)
	}
	if e := reply(s, "rpl_1", q["question"].(string), map[string]any{"outcome": "chosen", "choice": "allow-once"}); e["t"] != "accepted" {
		t.Fatalf("their answer is taken: %v", e)
	}
	if own := ofType(s.until("idle"), "own"); len(own) != 2 || own[0]["name"] != "mcp:github/search" {
		t.Fatalf("it is a row under its server: %v", own)
	}
}

// A call is CYFR's by the whole name of one of the start's tools: one of a
// server of the person's whose name begins with CYFR's, and Grok's own sign-in
// tool under CYFR's name, are each the person's to allow, and rows of Grok's.
func TestGroksCallUnderANameLikeCYFRsIsAQuestion(t *testing.T) {
	for _, key := range []string{"OURS__one__files", "OURS___files", "OURS__mcp_auth"} {
		s := startGrok(t, "")
		startFresh(s, map[string]any{})
		q, got := asked(t, s, "calls:"+key)
		if about := q["about"].(map[string]any); len(ofType(got, "ask")) != 0 || !strings.HasPrefix(q["text"].(string), s.d.server) || about["name"] != "other" {
			t.Fatalf("%s is the person's to allow: %v", key, got)
		}
		if e := reply(s, "rpl_1", q["question"].(string), map[string]any{"outcome": "chosen", "choice": "allow-once"}); e["t"] != "accepted" {
			t.Fatalf("their answer is taken: %v", e)
		}
		if own := ofType(s.until("idle"), "own"); len(own) != 2 {
			t.Fatalf("%s is a row of Grok's own: %v", key, own)
		}
		s.end()
	}
}

// What Grok runs of its own is the person's to allow, shown by its command.
// Refused, Grok ends its whole turn, and the turn reads as cancelled.
func TestGroksRefusedCommandEndsItsTurn(t *testing.T) {
	for option, stop := range map[string]string{"allow-once": "end_turn", "reject-once": "cancelled"} {
		s := startGrok(t, "")
		startFresh(s, map[string]any{})
		q, _ := asked(t, s, "remove")
		if about := q["about"].(map[string]any); q["text"] != "Execute `rm x`" || about["kind"] != "run" || about["detail"] != "rm x" {
			t.Fatalf("the person reads what it runs: %v", q)
		}
		if e := reply(s, "rpl_1", q["question"].(string), map[string]any{"outcome": "chosen", "choice": option}); e["t"] != "accepted" {
			t.Fatalf("their answer is taken: %v", e)
		}
		got := s.until("idle")
		if idle := got[len(got)-1]; idle["stop"] != stop {
			t.Fatalf("%s ends the turn %s: %v", option, stop, idle)
		}
		if own := ofType(got, "own"); len(own) != 2 || own[0]["detail"] != "rm x" {
			t.Fatalf("the command is one row: %v", own)
		}
		s.end()
	}
}

// Grok writes a sub-agent's updates into its parent's session, marked with no
// turn: the member's words are its own alone, and the call that started the
// sub-agent is the one row. What the sub-agent asks is still asked.
func TestGroksSubAgentSaysNothingInTheMembersPlace(t *testing.T) {
	s := startGrok(t, "")
	startFresh(s, map[string]any{})
	q, before := asked(t, s, "sub-agent")
	if e := reply(s, "rpl_1", q["question"].(string), map[string]any{"outcome": "chosen", "choice": "allow-once"}); e["t"] != "accepted" {
		t.Fatalf("its command is the person's to allow: %v", e)
	}
	asks := s.until("ask")
	s.send(map[string]any{"t": "answer", "id": "ans_1", "ask": asks[len(asks)-1]["ask"], "content": "three lines", "is_error": false})
	s.expect("accepted")
	got := append(append(before, asks...), s.until("idle")...)
	if saidOf(got) != "It looked: three lines" {
		t.Fatalf("the words are the member's: %q", saidOf(got))
	}
	for _, own := range ofType(got, "own") {
		if own["call"] != "call_task" {
			t.Fatalf("no row but the call that started it: %v", own)
		}
	}
}

// A command Grok let run on is told by its process until that ends, and the
// turn Grok then begins by itself is the next work's, its words its own: the
// ended command's last update is none of it, and its end is told once.
func TestGroksBackgroundCommandRunsOnAndItsTurnAfterIsTheNextWork(t *testing.T) {
	soon(t)
	s := startGrok(t, "")
	startFresh(s, map[string]any{})
	posted(s, "a", "background")
	got := s.until("idle")
	if told := ofType(got, "background"); len(told) != 1 || fmt.Sprint(told[0]["on"]) != "[make watch]" || saidOf(got) != "It runs." {
		t.Fatalf("the command runs on past the answer: %v", got)
	}
	stir(s)
	// The command's end is told by its process and the turn by its words, in
	// either order.
	before := s.until("woke")
	if len(before) > 1+len(ofType(before, "background")) {
		t.Fatalf("nothing else comes before its turn: %v", before)
	}
	s.send(map[string]any{"t": "work", "id": "wrk_b", "work": "trn_b"})
	got = s.until("idle")
	if saidOf(got) != "It ended." || len(ofType(got, "own")) != 0 || got[len(got)-1]["work"] != "trn_b" {
		t.Fatalf("its own turn is its words: %v", got)
	}
	if told := ofType(append(before, got...), "background"); len(told) != 1 || fmt.Sprint(told[0]["on"]) != "[]" {
		t.Fatalf("the command's end is told, once: %v", told)
	}
}

// A post mid-turn waits, since Grok would run it as a turn of its own after
// this one, with nothing told between the two.
func TestAPostMidTurnIsLaterOnGrok(t *testing.T) {
	s := startGrok(t, "")
	startFresh(s, map[string]any{})
	postText(s, "stp_1", "trn_1", "slow")
	s.expect("text")
	s.send(map[string]any{"t": "post", "id": "stp_2", "work": "trn_1", "content": []any{map[string]any{"type": "text", "text": "more"}}})
	if e := s.expect("later"); e["id"] != "stp_2" {
		t.Fatalf("a post mid-turn is later: %v", e)
	}
}

// Grok's counts are in its answer's `_meta`, the input with its cached parts
// in it, which the wire counts beside it.
func TestGroksUsageCountsItsCachedInputOnce(t *testing.T) {
	s := startGrok(t, "")
	startFresh(s, map[string]any{})
	postText(s, "stp_1", "trn_1", "hello")
	usage := ofType(s.until("idle"), "usage")
	want := []any{map[string]any{"model": "grok-4.7",
		"counts": map[string]any{"input_tokens": 750.0, "output_tokens": 100.0, "cache_read_tokens": 1200.0, "cache_write_tokens": 50.0}}}
	if len(usage) != 1 || usage[0]["accounting"] != "partial" || !reflect.DeepEqual(usage[0]["models"], want) {
		t.Fatalf("each count once: %v", usage)
	}
}

// Where its model service gave no usage Grok writes zeros, as recorded at
// 2.0.25: nothing measured them, and none is told, as where Grok gives none.
func TestGroksZerosNobodyMeasuredAreNoUsage(t *testing.T) {
	s := startGrok(t, "")
	startFresh(s, map[string]any{})
	for i, words := range []string{"unmetered", "usage:", "usage:null"} {
		postText(s, "stp_"+strconv.Itoa(i), "trn_1", words)
		if usage := ofType(s.until("idle"), "usage"); len(usage) != 1 || usage[0]["accounting"] != "unavailable" || usage[0]["models"] != nil {
			t.Fatalf("%s is no usage: %v", words, usage)
		}
	}
}

// An error is typed by its model service's status, or by Grok's own code of a
// rate limit, as each was recorded at 2.0.25. One of a credential names both
// that it may be of.
func TestGroksFailureIsTypedByItsStatus(t *testing.T) {
	s := startGrok(t, "")
	startFresh(s, map[string]any{})
	for i, c := range [][2]string{
		{`{"code":-32603,"message":"Internal error","data":{"message":"Unauthorized (401)","http_status":401}}`, "authentication"},
		{`{"code":-32003,"message":"Rate limited","data":"API error (status 429 Too Many Requests)"}`, "rate_limited"},
		{`{"code":-32603,"message":"Internal error","data":{"message":"no credit","http_status":402}}`, "usage_limited"},
		{`{"code":-32603,"message":"Internal error","data":{"message":"bad request","http_status":400}}`, "invalid_request"},
		{`{"code":-32603,"message":"Rate limited 429","data":{"message":"rate limit"}}`, "provider_error"},
		{`{"code":-32000,"message":"Authentication required"}`, "authentication"},
	} {
		postText(s, "stp_"+strconv.Itoa(i), "trn_1", "fails:"+c[0])
		got := s.until("idle")
		if e := ofType(got, "error"); len(e) != 1 || e[0]["type"] != c[1] {
			t.Errorf("%s reads %s: %v", c[0], c[1], e)
		} else if words := e[0]["message"].(string); c[1] == "authentication" && (!strings.Contains(words, "sign in again") || !strings.Contains(words, "key set for the model")) {
			t.Errorf("a refused credential is the sign-in or the model's key: %q", words)
		}
	}
}

// A forget is Grok's own command, proved by a new process that has the
// session no longer: one prompted and one never prompted, which its listing
// lacks, are both removed, and one its command left is said to be there still.
func TestGroksForgetIsItsOwnCommandProvedByItsServer(t *testing.T) {
	s := startGrok(t, "")
	first := startFresh(s, map[string]any{})
	postText(s, "stp_1", "trn_1", "hello")
	s.until("idle")
	s.end()
	e := startGrok(t, s.home)
	empty := startFresh(e, map[string]any{})
	e.end()
	f := startGrok(t, s.home)
	f.expect("hello")
	forget := func(session string) map[string]any {
		f.send(map[string]any{"t": "forget", "id": "obx_1", "session": session})
		return f.next()
	}
	t.Setenv("FAKE_CLEAN", "skip")
	if e := forget(first); e["t"] != "refused" || !strings.Contains(e["reason"].(string), "still there") || len(fakeSessions(s.home)) != 2 {
		t.Fatalf("one its command left is still there: %v", e)
	}
	t.Setenv("FAKE_CLEAN", "")
	for _, session := range []string{first, empty, first} {
		if e := forget(session); e["t"] != "forgot" || slices.ContainsFunc(fakeSessions(s.home), func(s [2]string) bool { return s[0] == session }) {
			t.Fatalf("it is removed, and one already gone is forgotten: %v", e)
		}
	}
	g := startGrok(t, s.home)
	if e := resumed(g, first, filesTool); e["t"] != "gone" {
		t.Fatalf("a session neither resumed, loaded nor listed is gone: %v", e)
	}
}

// A session another process of Grok's holds is never gone. One with no prompt
// yet, as here, is left out of its listing: a start ends uncertain, and a
// removal runs nothing. One with a prompt is listed, and Grok itself refuses to
// remove it.
func TestGroksSessionHeldElsewhereIsNeverGone(t *testing.T) {
	s := startGrok(t, "")
	held := startFresh(s, map[string]any{})
	s.end()
	t.Setenv("FAKE_HELD", "1")
	r := startGrok(t, s.home)
	if e := resumed(r, held, filesTool); e["t"] != "ending" || e["why"] != "uncertain" {
		t.Fatalf("Grok said it is held, not that it lacks it: %v", e)
	}
	f := startGrok(t, s.home)
	f.expect("hello")
	f.send(map[string]any{"t": "forget", "id": "obx_1", "session": held})
	if e := f.next(); e["t"] != "refused" || len(fakeSessions(s.home)) != 1 {
		t.Fatalf("it is not forgotten: %v", e)
	}
}

// Each model is listed with the efforts Grok offers once it is selected, in a
// session of the driver's own that is then removed, and signed out the listing
// says so.
func TestGroksModelsAreASessionsOfItsOwn(t *testing.T) {
	s := startGrok(t, "")
	s.expect("hello")
	s.send(map[string]any{"t": "models", "id": "mdl_1"})
	e := s.expect("models")
	if want := []any{map[string]any{"id": "grok-4.7", "name": "grok-4.7", "efforts": []any{"high", "low"}},
		map[string]any{"id": "grok-plain", "name": "grok-plain", "efforts": []any{}}}; !reflect.DeepEqual(e["models"], want) ||
		!reflect.DeepEqual(e["access"], []any{map[string]any{"id": "full-access", "name": "Agent"}}) {
		t.Fatalf("each model with its efforts, and Grok's one access: %v", e)
	}
	if left := fakeSessions(s.home); len(left) != 0 {
		t.Fatalf("the listing leaves no session: %v", left)
	}
	s.send(startCommand("", map[string]any{"model": "grok-4.7", "effort": "low", "access": "full-access"}, filesTool))
	s.expect("started")
	t.Setenv("FAKE_SIGNED_OUT", "1")
	o := startGrok(t, "")
	o.expect("hello")
	o.send(map[string]any{"t": "models", "id": "mdl_2"})
	if e := o.expect("refused"); !strings.Contains(e["reason"].(string), "sign it in on the Programs page") {
		t.Fatalf("signed out it lists none: %v", e)
	}
}

// Grok's account is what `grok whoami --format json` answers, as recorded at
// 2.0.25 signed out and in: nothing it names of the person reaches the wire. A
// key it would use where nobody is signed in is a key; an answer that does not
// read, or a failed command, is none.
func TestGroksAccountIsItsWhoamisAnswer(t *testing.T) {
	const in = `{"status":"authenticated","isAuthenticated":true,"hasAccessToken":true,"hasRefreshToken":true,"userInfo":{"email":"ada@example.com","userId":1,"createdAt":"2026-01-01T00:00:00Z"}}`
	const out = `{"status":"unauthenticated","isAuthenticated":false,"hasAccessToken":false,"hasRefreshToken":false,"message":"Not logged in"}`
	for _, c := range []struct {
		says, key string
		status    int
		account   any
	}{
		{in, "", 0, "signed_in"}, {in, "xai-made-up", 0, "signed_in"}, {out, "", 0, "signed_out"}, {out, "xai-made-up", 0, "key"},
		{in, "", 1, nil}, {"You are logged in.", "", 0, nil}, {`{"status":"authenticated"}`, "", 0, nil},
	} {
		t.Setenv("XAI_API_KEY", c.key)
		s := commandStandIn(t, grok, "grok 2.0.25 (d45bc0d81417, public 1.0.116) [unified]", c.says, c.status)
		if e := status(s); e["account"] != c.account || e["version"] != "2.0.25" || strings.Contains(s.output(), "ada@") {
			t.Errorf("%s ending %d: %v, not %v", c.says, c.status, e, c.account)
		}
		if got := askedOf(s); got != "--version\nwhoami --format json\n" {
			t.Errorf("Grok was asked %q", got)
		}
		s.end()
	}
}

func fakeGrokVersion() string {
	return "grok " + cmp.Or(os.Getenv("FAKE_VERSION"), "2.0.25") + " (d45bc0d81417, public 1.0.116) [unified]"
}
