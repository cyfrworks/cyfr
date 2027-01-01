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
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/toolsock"
)

// The test binary is also two stand-ins when CYFR_FAKE_CLAUDE is set.
//
// Run as `claude`, it names a version, FAKE_VERSION's or the driver's floor.
//
// Run as the bridge (sdk/bridge.mjs), it does one job as the bridge does,
// answering in the shapes the bridge hands on from the SDK 0.3.353 with
// Claude Code 2.1.353 (the real bridge and SDK run in the image's proof,
// tests/locus-backends-image/brain_claude_code.py). It keeps every line it
// is written in `$HOME/jobs`, and its environment in `$HOME/env`. FAKE_REPLY is its one answer to a listing
// or a removal in place of its own, or `silence`, `end` or `killed`.
//
// A question of `ask …` (questions) waits for its answer, which it says
// whole; FAKE_ANSWERED=gone says it no longer waited when answered.
//
// A start is opened with the servers FAKE_SERVERS names (`none` lists none)
// and the posts `$HOME/posts` keeps, by uuid, as its history; a resume of a
// session `$HOME/sessions` lacks is gone, and FAKE_START answers `unopened`
// or `silence` instead, or, with `deaf`, reads nothing. A bind lists the tools of the driver's socket as
// cyfr-stub does, FAKE_BOUND changing what it says of the server. A post's
// last words are its turn.
const fakeEnv = "CYFR_FAKE_CLAUDE"

const stderrCanary = "FAKE-STDERR-CANARY Claude Code writes this to its stderr"

func fakeClaude() int {
	if len(os.Args) > 1 && os.Args[1] == bridgePath {
		return fakeBridge()
	}
	if os.Args[len(os.Args)-1] == "--version" {
		fmt.Printf("%s (Claude Code)\n", cmp.Or(os.Getenv("FAKE_VERSION"), "2.1.318"))
		return 0
	}
	fmt.Fprintln(os.Stderr, "fake-claude: run as nothing the driver runs")
	return 2
}

type object = map[string]any

func keep(name string, line []byte) {
	home, _ := os.UserHomeDir()
	f, err := os.OpenFile(filepath.Join(home, name), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		panic(err)
	}
	defer f.Close()
	_, _ = f.Write(append(line, '\n'))
}

func kept(name string) []string {
	home, _ := os.UserHomeDir()
	b, _ := os.ReadFile(filepath.Join(home, name))
	return strings.Fields(string(b))
}

type fake struct {
	mu     sync.Mutex
	socket string
	server string
	// total is the running total its results carry, as the SDK's do.
	total map[string][4]int
	turns int
	work  chan [2]string
	// answers are the questions waiting for the driver's answer, by id, and
	// stopped is closed by an interrupt.
	answers map[string]chan json.RawMessage
	stopped chan struct{}
}

// questions are what a post's words have the stand-in ask, each as the bridge
// hands the SDK's on: a tool's permission with its context, AskUserQuestion,
// or an MCP server's form.
var questions = map[string]object{
	"ask permission": {"via": "tool", "tool": "Bash", "input": object{"command": "touch new.txt", "description": "Make a file"}, "context": object{
		"displayName": "Bash", "description": "Make a file", "toolUseID": "toolu_asking", "requestId": "r1",
		"suggestions": []any{
			object{"type": "addRules", "rules": []any{object{"toolName": "Bash", "ruleContent": "touch new.txt"}}, "behavior": "allow", "destination": "localSettings"},
			object{"type": "setMode", "mode": "acceptEdits", "destination": "session"},
		}}},
	"ask outside": {"via": "tool", "tool": "Write", "input": object{"file_path": "/tmp/x/y.txt", "content": "x"}, "context": object{
		"displayName": "Write", "description": "/tmp/x/y.txt", "decisionReason": "Path is outside allowed working directories",
		"suggestions": []any{object{"type": "setMode", "mode": "acceptEdits", "destination": "session"}, object{"type": "addDirectories", "directories": []any{"/tmp/x"}, "destination": "session"}}}},
	"ask suppressed": {"via": "tool", "tool": "Bash", "input": object{"command": "rm -r x"}, "context": object{"displayName": "Bash", "suppressAlwaysAllowRule": true,
		"suggestions": []any{object{"type": "addRules", "rules": []any{object{"toolName": "Bash"}}, "behavior": "allow", "destination": "localSettings"}}}},
	"ask questions": {"via": "tool", "tool": "AskUserQuestion", "input": object{"questions": []any{
		object{"question": "Which colour?", "header": "Colour", "multiSelect": false, "options": []any{object{"label": "Red", "description": "warm"}, object{"label": "Blue", "description": "cool"}}},
		object{"question": "Which sizes?", "header": "Sizes", "multiSelect": true, "options": []any{object{"label": "S", "description": "small"}, object{"label": "L", "description": "large"}}},
	}}, "context": object{"displayName": "AskUserQuestion", "requiresUserInteraction": true}},
	"ask form": {"via": "elicitation", "request": object{"serverName": "s", "message": "Tell me about you", "mode": "form", "requestedSchema": json.RawMessage(
		`{"type":"object","properties":{"name":{"type":"string","title":"Name"},"key":{"type":"string","format":"password","description":"Yours"},"count":{"type":"integer"},"ok":{"type":"boolean"},` +
			`"pick":{"type":"string","enum":["a","b"],"enumNames":["A","B"]},"one":{"type":"string","oneOf":[{"const":"c","title":"C"}]},"many":{"type":"array","items":{"type":"string","enum":["x","y"]}}},"required":["name"]}`)}},
	"ask by address": {"via": "elicitation", "request": object{"serverName": "s", "message": "Sign in there", "mode": "url", "url": "https://example.invalid/"}},
	"ask nested":     {"via": "elicitation", "request": object{"serverName": "s", "message": "More", "mode": "form", "requestedSchema": object{"type": "object", "properties": object{"deep": object{"type": "object"}}}}},
	"ask bounded": {"via": "elicitation", "request": object{"serverName": "s", "message": "Within bounds", "mode": "form", "requestedSchema": json.RawMessage(
		`{"type":"object","properties":{"count":{"type":"integer","minimum":1,"maximum":3},"share":{"type":"number","minimum":0.5,"maximum":2.5},` +
			`"name":{"type":"string","minLength":2,"maxLength":40},"mail":{"type":"string","format":"email"},"site":{"type":"string","format":"uri"},` +
			`"day":{"type":"string","format":"date"},"at":{"type":"string","format":"date-time"},` +
			`"sizes":{"type":"array","items":{"type":"string","enum":["s","l"]},"minItems":1,"maxItems":2}}}`)}},
	"ask patterned": {"via": "elicitation", "request": object{"serverName": "s", "message": "Code", "mode": "form", "requestedSchema": object{"type": "object",
		"properties": object{"code": object{"type": "string", "pattern": "^[A-Z]+$"}}}}},
	"ask stepped": {"via": "elicitation", "request": object{"serverName": "s", "message": "Step", "mode": "form", "requestedSchema": object{"type": "object",
		"properties": object{"n": object{"type": "integer", "multipleOf": 2}}}}},
	"ask above": {"via": "elicitation", "request": object{"serverName": "s", "message": "Above", "mode": "form", "requestedSchema": object{"type": "object",
		"properties": object{"n": object{"type": "number", "exclusiveMinimum": 0}}}}},
	"ask host": {"via": "elicitation", "request": object{"serverName": "s", "message": "Host", "mode": "form", "requestedSchema": object{"type": "object",
		"properties": object{"h": object{"type": "string", "format": "hostname"}}}}},
	"ask half picks": {"via": "elicitation", "request": object{"serverName": "s", "message": "Picks", "mode": "form", "requestedSchema": object{"type": "object",
		"properties": object{"p": object{"type": "array", "items": object{"type": "string", "enum": []any{"a"}}, "maxItems": 1.5}}}}},
	"ask modes": {"via": "tool", "tool": "Bash", "input": object{"command": "touch new.txt"}, "context": object{"displayName": "Bash", "suggestions": []any{
		object{"type": "setMode", "mode": "acceptEdits", "destination": "localSettings"},
		object{"type": "addDirectories", "directories": []any{"/tmp/test"}, "destination": "localSettings"},
		object{"type": "addRules", "rules": []any{object{"toolName": "Bash"}}, "behavior": "deny", "destination": "localSettings"},
	}}},
	"ask at length": {"via": "tool", "tool": "Bash", "input": object{"command": "true"}, "context": object{"displayName": "Bash", "description": strings.Repeat("words ", 2000)}},
}

// ask hands on a question and waits for its answer, or for an interrupt;
// `withdraw` has the program stop waiting by itself first. The turn says the
// answer it was given, whole.
func (f *fake) ask(uuids []string, q object, withdraw bool) {
	f.mu.Lock()
	id := fmt.Sprintf("q%d", len(f.answers)+f.turns+1)
	answer := make(chan json.RawMessage, 1)
	f.answers[id] = answer
	f.mu.Unlock()
	asked := object{"t": "question", "id": id}
	for k, v := range q {
		asked[k] = v
	}
	f.write(asked)
	if withdraw {
		f.mu.Lock()
		delete(f.answers, id)
		f.mu.Unlock()
		f.write(object{"t": "withdrawn", "id": id})
		f.reply(uuids, "it settled itself")
		return
	}
	select {
	case given := <-answer:
		f.reply(uuids, "given "+string(given))
	case <-f.stopped:
		f.result(uuids, object{"subtype": "error_during_execution", "is_error": true, "terminal_reason": "aborted_tools", "stop_reason": nil})
	}
}

func (f *fake) write(v object) {
	line, _ := json.Marshal(v)
	f.mu.Lock()
	defer f.mu.Unlock()
	_, _ = os.Stdout.Write(append(line, '\n'))
}

func (f *fake) message(m object) { f.write(object{"t": "message", "message": m}) }

// untilClosed reads nothing and ends once its input is closed. A signal ends a
// wait too, and Go's runtime sends its own process some: it waits again.
func untilClosed() {
	for {
		if _, err := unix.Poll([]unix.PollFd{{Fd: int32(os.Stdin.Fd())}}, 60_000); err != unix.EINTR {
			return
		}
	}
}

func fakeBridge() int {
	in := bufio.NewReaderSize(os.Stdin, 1<<20)
	read := func() object {
		line, _ := in.ReadBytes('\n')
		if len(line) == 0 {
			return nil
		}
		keep("jobs", line[:len(line)-1])
		var o object
		_ = json.Unmarshal(line, &o)
		return o
	}
	f := &fake{total: map[string][4]int{}, work: make(chan [2]string, 16), answers: map[string]chan json.RawMessage{}, stopped: make(chan struct{})}
	fmt.Fprintln(os.Stderr, stderrCanary)
	keep("env", []byte(strings.Join(os.Environ(), "\n")))
	if os.Getenv("FAKE_START") == "deaf" {
		untilClosed()
		return 0
	}
	work := read()
	models := []any{
		object{"value": "default", "resolvedModel": "claude-fake-opus-1", "displayName": "Default", "supportedEffortLevels": []string{"low", "high"}},
		object{"value": "fake-opus", "resolvedModel": "claude-fake-opus-1", "displayName": "Fake Opus", "supportedEffortLevels": []string{"low", "medium", "high", "max"}},
		object{"value": "fake-haiku", "displayName": "Fake Haiku"},
	}
	if work["op"] != "start" {
		switch reply := os.Getenv("FAKE_REPLY"); {
		case reply == "silence":
		case reply == "end":
			return 1
		case reply == "killed":
			_ = syscall.Kill(os.Getpid(), syscall.SIGKILL)
		case reply != "":
			_, _ = os.Stdout.WriteString(reply + "\n")
		case work["op"] == "models":
			f.write(object{"t": "models", "models": models})
		case work["op"] == "forget":
			f.write(object{"t": "forgot"})
		}
		read()
		return 0
	}

	session := fmt.Sprint(work["session"])
	switch {
	case os.Getenv("FAKE_START") == "silence":
		read()
		return 0
	case os.Getenv("FAKE_START") != "":
		f.write(object{"t": os.Getenv("FAKE_START"), "words": "FOLDER-CANARY"})
		return 0
	case work["resume"] == true && !slices.Contains(kept("sessions"), session):
		f.write(object{"t": "gone"})
		return 0
	}
	keep("sessions", []byte(session))
	held := []string{}
	for _, uuid := range work["pending"].([]any) {
		if slices.Contains(kept("posts"), uuid.(string)) {
			held = append(held, uuid.(string))
		}
	}
	servers := strings.Fields(os.Getenv("FAKE_SERVERS"))
	opened := object{"t": "opened", "models": models, "held": held, "servers": append([]string{}, servers...)}
	if os.Getenv("FAKE_SERVERS") == "none" {
		delete(opened, "servers")
	}
	f.write(opened)
	go func() {
		for w := range f.work {
			f.turn(w[0], w[1])
		}
	}()
	for {
		command := read()
		switch command["op"] {
		case nil:
			return 0
		case "bind":
			f.bind(command)
		case "answer":
			id := command["id"].(string)
			f.mu.Lock()
			answer, waiting := f.answers[id]
			delete(f.answers, id)
			f.mu.Unlock()
			if os.Getenv("FAKE_ANSWERED") == "withdrawn first" {
				// Claude Code stopped waiting as the answer came.
				f.write(object{"t": "withdrawn", "id": id})
				f.write(object{"t": "answered", "id": id, "gone": true})
				continue
			}
			result, _ := json.Marshal(command["result"])
			f.write(object{"t": "answered", "id": id, "gone": !waiting || os.Getenv("FAKE_ANSWERED") == "gone"})
			if waiting {
				answer <- result
			}
		case "interrupt":
			close(f.stopped)
		case "post":
			uuid := command["uuid"].(string)
			keep("posts", []byte(uuid))
			content := command["content"].([]any)
			words := fmt.Sprint(content[len(content)-1].(object)["text"])
			if words == "die now" {
				return 3
			}
			f.work <- [2]string{uuid, words}
		}
	}
}

func (f *fake) bind(command object) {
	args := command["args"].([]any)
	f.server, f.socket = command["name"].(string), args[1].(string)
	var listing toolsock.Listing
	if os.Getenv("FAKE_BOUND") != "unread" {
		if err := toolsock.Ask(f.socket, toolsock.Request{Op: "list"}, &listing); err != nil {
			panic(err)
		}
	}
	names := []string{}
	for _, t := range listing.Tools {
		names = append(names, t.Name)
	}
	bound := []any{object{"name": f.server, "source": "dynamic", "status": "connected", "tools": names}}
	switch os.Getenv("FAKE_BOUND") {
	case "failed":
		bound = []any{object{"name": f.server, "source": "dynamic", "status": "failed"}}
	case "another's":
		bound = []any{object{"name": f.server, "source": "user", "status": "connected", "tools": names}}
	case "twice":
		bound = append(bound, bound[0])
	case "more tools":
		bound = []any{object{"name": f.server, "source": "dynamic", "status": "connected", "tools": append(names, "more")}}
	case "unread":
		bound = []any{object{"name": f.server, "source": "dynamic", "status": "connected", "tools": []string{"files"}}}
	case "silence":
		return
	case "refused":
		f.write(object{"t": "bound", "words": "the server was refused"})
		return
	}
	f.write(object{"t": "bound", "bound": bound})
}

// usageEntry is a ModelUsage of the four counts, the members the driver does
// not count among them.
func usageEntry(c [4]int) object {
	return object{"inputTokens": c[0], "outputTokens": c[1], "cacheReadInputTokens": c[2], "cacheCreationInputTokens": c[3],
		"thinkingTokens": 1, "cacheCreationEphemeral5mInputTokens": c[3], "webSearchRequests": 0, "costUSD": 0.01}
}

func (f *fake) spend(model string, c [4]int) {
	t := f.total[model]
	for i := range t {
		t[i] += c[i]
	}
	f.total[model] = t
}

// result writes a turn's result, `but` its members in the place of a
// success's.
func (f *fake) result(uuids []string, but object) {
	f.turns++
	usage := object{}
	for model, c := range f.total {
		usage[model] = usageEntry(c)
	}
	r := object{"type": "result", "subtype": "success", "is_error": false, "num_turns": 1, "uuid": fmt.Sprintf("result-uuid-%d", f.turns),
		"user_message_uuids": uuids, "stop_reason": "end_turn", "terminal_reason": "completed", "api_error_status": nil, "modelUsage": usage,
		"usage": object{"input_tokens": 12, "output_tokens": 3, "cache_read_input_tokens": 5, "cache_creation_input_tokens": 2}}
	for name, value := range but {
		r[name] = value
	}
	f.message(r)
}

// say streams a message and says it whole.
func (f *fake) say(text string) {
	id := fmt.Sprintf("msg_fake_%d", f.turns+1)
	f.message(object{"type": "stream_event", "parent_tool_use_id": nil, "event": object{"type": "message_start", "message": object{"id": id}}})
	half := len(text) / 2
	for _, piece := range []string{text[:half], text[half:]} {
		f.message(object{"type": "stream_event", "parent_tool_use_id": nil, "event": object{"type": "content_block_delta", "delta": object{"type": "text_delta", "text": piece}}})
	}
	f.assistant(nil, id, object{"type": "text", "text": text})
}

// reply says a message and ends the turn, a side request of another model's
// counted beside its own.
func (f *fake) reply(uuids []string, text string) {
	f.say(text)
	f.spend("fake-opus", [4]int{12, 3, 5, 2})
	f.spend("fake-haiku", [4]int{1173, 40, 0, 0})
	f.result(uuids, nil)
}

func (f *fake) assistant(parent any, id string, blocks ...any) {
	f.message(object{"type": "assistant", "parent_tool_use_id": parent, "message": object{"id": id, "content": blocks}})
}

func use(id, name string, input any) object {
	return object{"type": "tool_use", "id": id, "name": name, "input": input}
}

// fromAnother is where a message of another session came from.
var fromAnother = object{"kind": "peer", "from": "uds:/tmp/cc-socks/7.sock", "name": "reviewer"}

// given says a message to the session as the bridge does.
func (f *fake) given(origin object) {
	f.message(object{"type": "user", "isReplay": true, "origin": origin})
}

// call calls a tool of CYFR's for the use `id`, and answers once it is answered.
func (f *fake) call(id string) chan string {
	answered := make(chan string, 1)
	go func() {
		var got toolsock.Result
		_ = toolsock.Ask(f.socket, toolsock.Request{Op: "call", Name: "files", Use: id}, &got)
		answered <- got.Text
	}()
	return answered
}

// calls says the use `id` of a tool of CYFR's and calls it, as Claude Code does.
func (f *fake) calls(id string) string {
	f.assistant(nil, "msg_call", use(id, "mcp__"+f.server+"__files", object{}))
	return <-f.call(id)
}

func (f *fake) ran(parent any, id, content string) {
	f.message(object{"type": "user", "parent_tool_use_id": parent, "message": object{"role": "user", "content": []any{
		object{"type": "tool_result", "tool_use_id": id, "content": content}}}})
}

func (f *fake) init(uuids []string, servers ...any) {
	f.message(object{"type": "system", "subtype": "init", "model": "fake-opus", "tools": []any{"Bash"}, "user_message_uuids": uuids,
		"mcp_servers": append([]any{object{"name": f.server, "status": "connected", "source": "dynamic"}}, servers...)})
}

func (f *fake) turn(uuid, words string) {
	uuids := []string{uuid}
	if words == "arrived" {
		var late object
		_ = json.Unmarshal([]byte(os.Getenv("FAKE_LATE_SERVER")), &late)
		f.init(uuids, late)
		f.assistant(nil, "msg_late", object{"type": "text", "text": "said after the server came"})
		return
	}
	var first chan string
	if words == "called first" {
		first = f.call("toolu_first")
	}
	f.init(uuids)
	failed := func(kind string, status any, stop string) {
		said := "API Error: HARNESS-WORDS"
		f.message(object{"type": "assistant", "parent_tool_use_id": nil, "error": kind, "message": object{"id": "msg_err", "content": []any{
			object{"type": "text", "text": said}}}})
		f.result(uuids, object{"is_error": true, "api_error_status": status, "terminal_reason": "api_error", "stop_reason": stop, "result": said})
	}
	switch words {
	case "hello":
		f.reply(uuids, "Hello from the stand-in")
	case "read":
		input := json.RawMessage(`{"action":"read","path":"notes.txt","count":12345678901234567890}`)
		f.assistant(nil, "msg_tool", use("toolu_read", "mcp__"+f.server+"__files", input))
		var got toolsock.Result
		if err := toolsock.Ask(f.socket, toolsock.Request{Op: "call", Name: "files", Arguments: input, Use: "toolu_read"}, &got); err != nil {
			panic(err)
		}
		f.ran(nil, "toolu_read", got.Text)
		f.reply(uuids, fmt.Sprintf("The tool said (error %v): %s", got.IsError, got.Text))
	case "own":
		f.assistant(nil, "msg_own", use("toolu_own", "Bash", object{"command": "cat secret-of-the-folder"}))
		f.ran(nil, "toolu_own", "FOLDER-CANARY")
		f.reply(uuids, "ran it")
	case "unended":
		f.assistant(nil, "msg_own", use("toolu_own", "Bash", object{"command": "sleep 9"}))
		f.reply(uuids, "ended with the call unanswered")
	case "theirs":
		for _, name := range strings.Fields(os.Getenv("FAKE_SERVERS")) {
			f.assistant(nil, "msg_"+name, use("toolu_"+name, "mcp__"+name+"__theirs", object{}))
			f.ran(nil, "toolu_"+name, "their server ran")
		}
		f.reply(uuids, "their servers ran")
	case "ask permission", "ask outside", "ask suppressed", "ask questions", "ask form", "ask by address", "ask nested", "ask at length", "ask bounded", "ask modes", "ask patterned", "ask stepped", "ask above", "ask host", "ask half picks":
		if words == "ask permission" {
			f.assistant(nil, "msg_asking", use("toolu_asking", "Bash", object{"command": "touch new.txt"}))
		}
		f.ask(uuids, questions[words], false)
	case "ask and settle":
		f.ask(uuids, questions["ask permission"], true)
	case "stopped":
		f.result(uuids, object{"subtype": "error_during_execution", "is_error": true, "terminal_reason": "aborted_streaming", "stop_reason": nil})
	case "too many turns":
		f.result(uuids, object{"subtype": "error_max_turns", "is_error": true, "terminal_reason": "max_turns"})
	case "rate":
		failed("rate_limit", 429, "stop_sequence")
	case "limited":
		f.message(object{"type": "rate_limit_event", "rate_limit_info": object{"status": "rejected", "rateLimitType": "five_hour", "resetsAt": 1795518975}})
		failed("rate_limit", 429, "stop_sequence")
	case "limited after":
		f.reply(uuids, "ok")
		f.message(object{"type": "rate_limit_event", "rate_limit_info": object{"status": "rejected", "rateLimitType": "five_hour", "resetsAt": 1795518975}})
	case "warned":
		f.message(object{"type": "rate_limit_event", "rate_limit_info": object{"status": "allowed_warning", "rateLimitType": "five_hour", "resetsAt": 1795518975}})
		failed("rate_limit", 429, "stop_sequence")
	case "overloaded":
		failed("server_error", 529, "stop_sequence")
	case "timed out":
		failed("server_error", 504, "stop_sequence")
	case "refusing":
		failed("invalid_request", nil, "refusal")
	case "refused history":
		failed("unknown", 400, "stop_sequence")
	case "failing":
		f.result(uuids, object{"subtype": "error_during_execution", "is_error": true, "errors": []string{"HARNESS-WORDS"}, "stop_reason": nil, "terminal_reason": nil})
	case "uncounted":
		f.say("no usage")
		f.result(uuids, object{"modelUsage": nil})
	case "partial":
		f.spend("fake-opus", [4]int{12, 3, 5, 2})
		f.result(uuids, object{"modelUsage": object{"fake-opus": usageEntry(f.total["fake-opus"]),
			"fake-haiku": object{"inputTokens": 7, "outputTokens": -1, "cacheReadInputTokens": 0, "cacheCreationInputTokens": 0}}})
	case "cleared":
		f.total = map[string][4]int{}
		f.reply(uuids, "began anew")
	case "leaves a command":
		leave()
		f.reply(uuids, "left it")
	case "starts a helper late":
		f.reply(uuids, "ok")
		stirred()
		help()
		_ = os.WriteFile(filepath.Join(os.Getenv("HOME"), "helped"), nil, 0o600)
	case "leaves a task":
		tasks := func(tasks ...any) {
			f.message(object{"type": "system", "subtype": "background_tasks_changed", "tasks": append([]any{object{"task_id": "a0", "ambient": true, "description": "a helper"}}, tasks...)})
		}
		tasks(object{"task_id": "a1", "ambient": false, "description": "watch the build"})
		f.write(object{"t": "timers", "timers": []any{object{"prompt": "look again"}}})
		f.reply(uuids, "left it")
		stirred()
		f.assistant("toolu_task", "msg_child", object{"type": "text", "text": "CHILD-WORDS"})
		tasks()
		f.write(object{"t": "timers", "timers": []any{}})
	case "stirs a turn", "stirs a call", "stirs a question", "stirs a message":
		f.reply(uuids, "ok")
		stirred()
		if words == "stirs a question" {
			f.ask(nil, questions["ask modes"], false)
			return
		}
		f.init(nil)
		switch words {
		case "stirs a turn":
			f.reply(nil, "by itself")
		case "stirs a message":
			f.given(fromAnother)
			f.calls("toolu_told")
			f.say("I am")
			f.result(nil, object{"origin": fromAnother})
		case "stirs a call":
			f.reply(nil, "answered "+f.calls("toolu_stirred"))
		}
	case "called first":
		f.assistant(nil, "msg_call", use("toolu_first", "mcp__"+f.server+"__files", object{}))
		<-first
		f.reply(uuids, "ok")
	case "is told midway":
		f.given(nil)
		f.assistant(nil, "msg_own", use("toolu_own", "Bash", object{"command": "sleep 1"}))
		f.ran(nil, "toolu_own", "done")
		f.given(fromAnother)
		f.calls("toolu_after")
		f.reply(uuids, "both")
	case "is told by its own":
		f.given(object{"kind": "task-notification"})
		f.given(object{"kind": "peer", "senderTaskId": "a1"})
		f.calls("toolu_after")
		f.reply(uuids, "on its own")
	case "is overtaken":
		// What another session wrote is read after the call that follows from it.
		called := f.call("toolu_early")
		time.Sleep(50 * time.Millisecond) // sleep-ok: the call is there first
		f.given(fromAnother)
		f.assistant(nil, "msg_call", use("toolu_early", "mcp__"+f.server+"__files", object{}))
		<-called
		f.reply(uuids, "after it")
	case "calls unread":
		<-f.call("toolu_never")
		<-f.call("")
		f.reply(uuids, "called")
	case "is noticed":
		f.reply(uuids, "ok")
		stirred()
		f.message(object{"type": "system", "subtype": "session_state_changed", "state": "idle"})
		f.message(object{"type": "system", "subtype": "background_tasks_changed", "tasks": []any{object{"task_id": "a1", "ambient": true}}})
		f.message(object{"type": "rate_limit_event", "rate_limit_info": object{"status": "allowed"}})
	case "big":
		f.reply(uuids, strings.Repeat("x", 2<<20))
	case "together":
		next := <-f.work
		f.assistant(nil, "msg_both", object{"type": "text", "text": "both answered"})
		f.result([]string{uuid, next[0]}, object{"user_message_uuid": uuid})
	case "activity":
		child := "toolu_task"
		delta := func(parent any, kind, field, text string) {
			f.message(object{"type": "stream_event", "parent_tool_use_id": parent, "event": object{"type": "content_block_delta", "delta": object{"type": kind, field: text}}})
		}
		delta(nil, "thinking_delta", "thinking", "THINK-ONE")
		delta(nil, "signature_delta", "signature", "fakesig")
		f.assistant(nil, "msg_act", object{"type": "thinking", "thinking": "THINK-ONE", "signature": "fakesig"},
			use("toolu_a", "Bash", object{"command": "echo A"}), use("toolu_b", "Bash", object{"command": "echo B"}),
			use("toolu_edit", "Edit", object{"file_path": "big.txt", "old_string": "", "new_string": strings.Repeat("€", 1000)}),
			use("toolu_grep", "Grep", object{"pattern": strings.Repeat("€", 1000)}))
		for _, id := range []string{"toolu_b", "toolu_a", "toolu_edit", "toolu_grep"} {
			f.ran(nil, id, "OUTPUT-CANARY")
		}
		f.assistant(nil, "msg_task", use(child, "Task", object{"description": "read a note", "prompt": "CHILD-PROMPT"}))
		delta(child, "text_delta", "text", "CHILD-WORDS")
		f.assistant(child, "msg_child", object{"type": "text", "text": "CHILD-WORDS"}, use("toolu_child", "Bash", object{"command": "echo CHILD-RAN"}))
		f.ran(child, "toolu_child", "CHILD-RESULT")
		f.ran(nil, child, "CHILD-RESULT")
		f.reply(uuids, "The member said its own words.")
	case "around":
		f.assistant(nil, "msg_around", object{"type": "text", "text": "before the call, "},
			use("toolu_around", "mcp__"+f.server+"__files", object{}), object{"type": "text", "text": "after it"})
		f.result(uuids, nil)
	case "noise":
		f.message(object{"type": "command_lifecycle", "state": "started"})
		f.message(object{"type": "stream_event", "parent_tool_use_id": nil, "event": "not an event"})
		f.write(object{"t": "message", "message": "not a message"})
		f.write(object{"t": "something new"})
		f.reply(uuids, "still here")
	default:
		f.reply(uuids, "ok")
	}
}

// stirred waits for a test to say, by `$HOME/stir`, that the program does
// something by itself.
func stirred() {
	for {
		if _, err := os.Stat(filepath.Join(os.Getenv("HOME"), "stir")); err == nil {
			return
		}
		time.Sleep(5 * time.Millisecond) // sleep-ok: a poll of the test's word
	}
}

// leave runs a command that leaves another running and ends.
func leave() {
	if err := exec.Command("/bin/sh", "-c", "sleep 30 >/dev/null 2>&1 &").Run(); err != nil {
		panic(err)
	}
}

// help starts a helper of the program's own, late, as a slow tool server is.
func help() {
	if err := exec.Command("/bin/sleep", "31").Start(); err != nil {
		panic(err)
	}
}
