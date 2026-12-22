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
	"os/signal"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode"

	"github.com/cyfr/locus/keeper/internal/brainwire"
	"github.com/cyfr/locus/keeper/internal/toolsock"
)

// The test binary is also a stand-in for Antigravity's ACP server when
// CYFR_FAKE_ACP is set: it speaks the shapes `agy acp` was seen writing at
// 1.5.26 (initialize's capabilities, session/new's config options and model
// variants, -32000 signed out, a resume's and a load's answers for a session
// it lacks, a load's replay before its answer, a listing of its sessions, a
// steer answered by the earlier prompt's bare end_turn, a client's MCP tool
// called through its own call_mcp_tool, and usage on the prompt's answer).
// It reaches CYFR's tools as Antigravity's server would, through the socket
// its session's server names (`--socket NAME`), listing once a session
// answered, and keeps its sessions in one store of its own, a line each, its
// id and its folder. It also answers its own removal of a session
// (agyRemoval), whose flags must come before the id, as the program's do. A prompt's last text picks what the turn
// does:
//
//	slow      streams a first part, waits for a second prompt, then replies naming it
//	read      calls CYFR's `files` through the socket
//	tools     replies, once its listing has landed, with the names the socket listed to this process
//	params    replies with what the session, its config options and the prompt were given
//	own       runs its own tools, a person's server's, and two of CYFR's that are not asks
//	twice     replies in two messages, each with its own messageId
//	midpost   says words, calls CYFR's `files` through the socket once the
//	          driver has read them, then says more: with no
//	          messageId, as agy writes its chunks, and for OpenCode under a
//	          messageId of each model step's, or with `same` under the one
//	          messageId before and after the call; `midblank` says words,
//	          calls, says a bare line feed, calls again, then says more,
//	          with no messageId
//	blankstep says words, then a step whose whole text is a bare line
//	          feed, then more words, each under a messageId of its own as
//	          OpenCode names each model step's
//	around    says words in two chunks, runs a tool of its own, then says more:
//	          with no messageId, as agy 1.5.16 writes its chunks (F4), and
//	          for OpenCode under a messageId of each model step's, as 2.4.1
//	          names them (F5)
//	strange   sends updates of kinds the driver does not use, another session's text
//	          and a request of its own, then replies with that request's answer code
//	missing   answers with a usage missing a count
//	nousage   answers with no usage
//	stop:R    answers with the stop reason R
//	rpcerr:C:M  answers with the JSON-RPC error C, its message M after a canary
//	die       ends the process with status 3
//	many      opens and ends forty calls of its own, then waits a moment before it replies
//	hang      opens two calls that never end
//	running   runs its own command and a person's server named cyfr, saying so while they run
//	callsteer opens a call of CYFR's, takes a steer while it is open, then calls the socket
//	agyfail   writes the one chunk agy writes when its model service failed, then end_turn, as an answer
//	rpcdata:J answers with the JSON-RPC error -32603 whose data is the JSON J
//	activity  thinks between the reply's words under one message id, runs two
//	          commands of one name that end in reverse order and an edit whose
//	          change is past a detail's bound (fakeBigText), and starts a
//	          sub-agent: OpenCode passes on its child's words, reasoning and
//	          tool, each marked `_meta["opencode/child-session"]`, as 2.4.1
//	          does (S3 F5); Antigravity's child runs apart and shows nothing
//	          but the call that started it (S3, sub-agents)
//	pendingcall  runs a call it leaves pending at the turn's end, then replies
//	pendingdone  completes that call in this later prompt, then replies
//	question  runs a tool of its own and asks the person for a permission,
//	          then says what it was answered; the answer is kept in
//	          `$HOME/fake-question.json` as it is read, before any later
//	          line is. `form` asks by a form instead (fakeForm), `urlform`
//	          by a form of ACP's address mode, `deepform` by a form with a
//	          field no schema type of ACP's has; `withdraw` withdraws the
//	          question by ACP's `$/cancel_request`, and `giveup` ends the
//	          turn while it waits; `many` offers seventeen options; `by id`
//	          names the call by its id alone; `twenty` asks twenty at once;
//	          `typed ids` asks under the number 7, withdraws the string "7"
//	          and asks again; `limited form SCHEMA` asks a form of one field,
//	          `count`, of that schema. FAKE_CHILD makes it start a process
//	          of its own, write its pid there and die as it asks
//	ourcall   asks leave for a call of CYFR's own server, the session's
//	          first, and says what it was answered; `theircall NAME` for a
//	          call of the server NAME
//
// It writes a canary to its standard error and its tier, which the driver
// must never pass on. FAKE_SIGNED_OUT answers every session and prompt
// -32000; FAKE_NEW_FAIL answers session/new -32603 in words naming a
// sign-in; FAKE_RESUME_OTHER answers a resume -32603 in other words, and
// FAKE_LOAD_OTHER a load; FAKE_LOAD_DATA is the data of a load's
// not-found; FAKE_STUCK names an option it answers a choice of with its
// settings as they were, and FAKE_UNDOES one that choosing an effort undoes;
// FAKE_DRIFTS says its mode changed once a session is made; FAKE_LATE answers
// session/new with what it has before it read any folder, and tells of the
// rest that long after, as OpenCode 2.6.6 does on a slow start, or `never`,
// or tells of its settings `without` the rest;
// FAKE_NO_RESUME and FAKE_NO_LOAD change
// initialize's answer, and FAKE_SYSTEM_PROMPT advertises ACP's own place for
// instructions; FAKE_VERSION is the version it names to `--version`;
// FAKE_MODE is the session's mode, and FAKE_NO_MODE offers none; FAKE_NO_LIST never lists the tools;
// FAKE_STEER_FAIL answers a second prompt with that code at once, and
// FAKE_CONFIRM_LATE confirms a steer only after the turn's call reached the
// socket; FAKE_BAD_SESSION answers session/new with no session id;
// FAKE_ASK_AT_NEW asks a permission before it answers session/new;
// FAKE_HOLD keeps running after its input ends, until a TERM, and
// FAKE_DEAF_CANCEL answers no cancel. FAKE_LISTING changes its listing of
// its sessions: `error` refuses it, `endless` never ends, `torn` answers no
// list; FAKE_LISTS is a session it lists beside those it has. FAKE_CLEAN changes its removal: `skip` leaves the session and
// ends well, `fail` leaves it and ends with 1, `hang` never ends. Each
// session's request, cancel and TERM is logged in `$HOME/fake-acp.log`.
//
// FAKE_CURSOR makes it Cursor's `cursor-agent acp`, as 2026.12.15-99da7c2
// answered: its initialize, which offers to load and to list and no other
// optional part, and -32602 for a session it lacks.
//
// FAKE_OPENCODE makes it OpenCode's ACP server instead, as `opencode acp`
// 2.4.1 and 2.6.6 answered: its initialize, `ses_` session ids, a resume
// answered without the session's id, -32602 "Invalid params: session not
// found" for a resume and a load of a session it lacks, a listing in pages
// that ends with an empty one, session/delete answered {} whether it had the
// session or not, the model's efforts offered only once it is selected, a
// second prompt mid-turn refused, usage whose counts it leaves out when they
// are none, and each tool call named. A check's question is answered only in
// a session whose mode has no tool, by the configuration in its own folder,
// with no title asked for and no server given. Its turns add:
//
//	execute   calls CYFR's `files` from inside its own tool `execute`
//	retry     says it retries its provider twice, then replies
//
//	executes  calls CYFR's `files` three times from inside one `execute`
//	direct    calls CYFR's `files` as `<server>_files`, as it lists them to
//	          a person who denies `execute`
//
// FAKE_DELETE refuses a delete (`refuse`), answers one {} and keeps the
// session (`keeps`), or never answers one (`silent`). FAKE_CHECK changes how
// the check's turn ends: `tool` runs one, `model` moves to another model,
// `empty` says nothing, `error` fails, `stop` ends at a limit, `question`
// asks the person and waits, whatever it is answered, until it is cancelled,
// and `slow` never ends. The check is answered only on the model
// FAKE_CHECK_MODEL names. FAKE_SILENT_SELECT never answers a
// model's selection.
//
// Run with OpenCode's own words for its configuration (`debug config
// --standalone`) it prints the servers FAKE_SERVERS names, a comma between
// each, and FAKE_SERVERS_FAIL prints what is no configuration.
const fakeEnv = "CYFR_FAKE_ACP"

const stderrCanary = "FAKE-STDERR-CANARY Antigravity writes this to its stderr"

// fakeBigText is the new text of the stand-ins' `activity` edit, 3,000
// bytes of three-byte characters: its change is past a detail's bound.
var fakeBigText = strings.Repeat("€", 1000)

// fakeVersion names the stand-in's version as its program does, the
// version FAKE_VERSION names or one each was seen at.
func fakeVersion() int {
	version := os.Getenv("FAKE_VERSION")
	switch {
	case os.Getenv("FAKE_CURSOR") != "":
		fmt.Println(cmp.Or(version, "2026.12.15-99da7c2"))
	case os.Getenv("FAKE_OPENCODE") != "":
		fmt.Println("opencode v" + cmp.Or(version, "2.4.1"))
	default:
		fmt.Println(cmp.Or(version, "1.5.26"))
	}
	return 0
}

func fakeACP() int {
	if args := os.Args[1:]; len(args) > 0 && args[len(args)-1] == "--version" {
		return fakeVersion()
	}
	home := os.Getenv("HOME")
	args := os.Args[1:]
	words := strings.Join(args, " ")
	switch {
	case strings.HasSuffix(words, "debug config --standalone"):
		return fakeServers()
	case strings.HasPrefix(words, strings.Join(agyRemoval[:2], " ")):
		return fakeClean(home, args[2:])
	}
	if len(args) == 0 || args[len(args)-1] != "acp" {
		fmt.Fprintln(os.Stderr, "fake-acp: not started as acp:", args)
		return 2
	}
	fmt.Fprintln(os.Stderr, stderrCanary)
	oc, cur := os.Getenv("FAKE_OPENCODE") != "", os.Getenv("FAKE_CURSOR") != ""
	logLine := func(what string) {
		f, err := os.OpenFile(filepath.Join(home, "fake-acp.log"), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
		if err == nil {
			fmt.Fprintln(f, what)
			f.Close()
		}
	}
	hold := os.Getenv("FAKE_HOLD") != ""
	if hold {
		terms := make(chan os.Signal, 1)
		signal.Notify(terms, syscall.SIGTERM)
		go func() {
			<-terms
			logLine("term")
			os.Exit(0)
		}()
	}

	out := bufio.NewWriter(os.Stdout)
	var mu sync.Mutex
	write := func(v any) {
		line, _ := json.Marshal(v)
		mu.Lock()
		defer mu.Unlock()
		out.Write(append(line, '\n'))
		out.Flush()
	}
	answer := func(id json.RawMessage, result any) {
		write(map[string]any{"jsonrpc": "2.0", "id": id, "result": result})
	}
	failWith := func(id json.RawMessage, code int, message string) {
		write(map[string]any{"jsonrpc": "2.0", "id": id, "error": map[string]any{"code": code, "message": message}})
	}
	answers := map[string]chan json.RawMessage{}
	var answersMu sync.Mutex
	ask := func(id, method string, params any) json.RawMessage {
		ch := make(chan json.RawMessage, 1)
		answersMu.Lock()
		answers[id] = ch
		answersMu.Unlock()
		write(map[string]any{"jsonrpc": "2.0", "id": id, "method": method, "params": params})
		return <-ch
	}

	// heard returns once the driver has read every line written so far: it
	// answers a request it has no handler for in its turn.
	heard := func() { ask("heard", "fs/read_text_file", map[string]any{}) }

	var state struct {
		sync.Mutex
		session, socket, server string
		listed                  []string
		opened                  map[string]any
		unread                  bool
		set                     []any
		current                 map[string]string
		active                  json.RawMessage
		steered                 chan string
		callOpen                bool
		unconfirmed             json.RawMessage
		capabilities            map[string]any
		// listing is closed once the last listing asked of the socket has
		// landed in listed, answered or not.
		listing chan struct{}
	}
	state.listing = make(chan struct{})
	close(state.listing)
	state.current = map[string]string{"model": "fake-neon", "thought_level": "high", "mode": "default"}
	if oc {
		state.current = map[string]string{"model": "opencode/big-pickle", "effort": "default", "mode": "build"}
	}
	if cur {
		state.current = map[string]string{"model": "auto", "mode": "agent"}
	}
	if mode := os.Getenv("FAKE_MODE"); mode != "" {
		state.current["mode"] = mode
	}
	update := func(u map[string]any) {
		write(map[string]any{"jsonrpc": "2.0", "method": "session/update", "params": map[string]any{"sessionId": state.session, "update": u}})
	}
	chunk := func(text string) {
		update(map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]any{"type": "text", "text": text}})
	}
	// Antigravity counts its thoughts in its output, OpenCode beside it.
	usage := map[string]any{"inputTokens": 100, "outputTokens": 20, "cachedReadTokens": 30, "cachedWriteTokens": 0, "thoughtTokens": 5, "totalTokens": 150}
	if oc {
		usage["totalTokens"] = 155
		delete(usage, "cachedWriteTokens")
	}
	if cur {
		usage = nil
	}
	// finish answers the prompt open now: a steer has moved it to the later.
	finish := func(result map[string]any) {
		state.Lock()
		id := state.active
		state.active = nil
		state.Unlock()
		if id != nil {
			answer(id, result)
		}
	}
	reply := func(text string) {
		half := len(text) / 2
		chunk(text[:half])
		chunk(text[half:])
		finish(map[string]any{"stopReason": "end_turn", "usage": usage})
	}
	options := func() []any {
		option := func(id, name string, values ...string) map[string]any {
			choices := []any{}
			for _, v := range values {
				choices = append(choices, map[string]any{"value": v, "name": strings.ToUpper(v[:1]) + v[1:]})
			}
			return map[string]any{"id": id, "name": name, "category": id, "type": "select", "currentValue": state.current[id], "options": choices}
		}
		if oc {
			model := option("model", "Model", "opencode/big-pickle", "probe/think")
			modes := []string{"build", "plan"}
			if state.unread {
				return []any{option("model", "Model", "opencode/big-pickle"), option("mode", "Session Mode", modes...)}
			}
			if fakeToolless(state.opened) {
				modes = append(modes, "cyfr-check")
			}
			mode := option("mode", "Session Mode", modes...)
			if state.current["model"] != "probe/think" {
				return []any{model, mode}
			}
			effort := option("effort", "Effort", "low", "high", "default")
			effort["category"] = "thought_level"
			return []any{model, effort, mode}
		}
		if cur {
			return []any{option("mode", "Mode", "agent", "plan", "ask"), option("model", "Model", "auto", "composer")}
		}
		levels := []string{"low", "medium", "high", "xhigh"}
		if state.current["model"] == "fake-flash" {
			levels = levels[:2]
		}
		return []any{option("model", "Model", "fake-neon", "fake-flash"), option("thought_level", "Thinking Level", levels...),
			option("mode", "Mode", "default", "accept-edits", "auto", "plan")}[:cond(os.Getenv("FAKE_NO_MODE") == "", 3, 2)]
	}
	sessionResult := func() map[string]any {
		if oc {
			return map[string]any{"sessionId": state.session, "configOptions": options()}
		}
		if cur {
			return map[string]any{"sessionId": state.session, "configOptions": options()}
		}
		available := []any{}
		for _, id := range []string{"fake-neon-high", "fake-neon-xhigh", "fake-neon-low", "fake-flash"} {
			available = append(available, map[string]any{"modelId": id, "name": id})
		}
		return map[string]any{"sessionId": state.session, "models": map[string]any{"availableModels": available, "currentModelId": "fake-neon-high"},
			"configOptions": options(), "_meta": map[string]any{"antigravity": map[string]any{"tier": map[string]any{"name": "FAKE-TIER-CANARY"}}}}
	}
	// listSoon lists the socket's tools once the session has answered, as
	// Antigravity's server for it does.
	listSoon := func(params map[string]any) {
		servers, _ := params["mcpServers"].([]any)
		for _, s := range servers {
			entry, _ := s.(map[string]any)
			argv, _ := entry["args"].([]any)
			if len(argv) == 2 && argv[0] == "--socket" {
				state.socket = fmt.Sprint(argv[1])
			}
		}
		if os.Getenv("FAKE_NO_LIST") != "" || state.socket == "" {
			return
		}
		socket := state.socket
		state.server = fakeServer(params)
		landed := make(chan struct{})
		state.Lock()
		state.listing = landed
		state.Unlock()
		go func() {
			defer close(landed)
			time.Sleep(20 * time.Millisecond) // sleep-ok: the listing comes after the session's answer, as Antigravity's does
			var listing toolsock.Listing
			if toolsock.Ask(socket, toolsock.Request{Op: "list"}, &listing) == nil {
				state.Lock()
				state.listed = nil
				for _, t := range listing.Tools {
					state.listed = append(state.listed, t.Name)
				}
				state.Unlock()
			}
		}()
	}
	exists := func(id string) bool {
		return slices.ContainsFunc(fakeSessions(home), func(s [2]string) bool { return s[0] == id })
	}
	notFound := func(id json.RawMessage, session string) {
		switch {
		case oc:
			write(map[string]any{"jsonrpc": "2.0", "id": id, "error": map[string]any{"code": -32602, "message": "Invalid params: session not found: " + session,
				"data": map[string]any{"sessionId": session}}})
		case cur:
			write(map[string]any{"jsonrpc": "2.0", "id": id, "error": map[string]any{"code": -32602, "message": "Invalid params",
				"data": map[string]any{"message": `Session "` + session + `" not found`}}})
		default:
			e := map[string]any{"code": -32002, "message": "Session not found: " + session}
			if data := os.Getenv("FAKE_LOAD_DATA"); data != "" {
				e["data"] = json.RawMessage(data)
			}
			write(map[string]any{"jsonrpc": "2.0", "id": id, "error": e})
		}
	}

	runTurn := func(words string, params map[string]any) {
		if words == checkMessage {
			fakeCheck(oc, state.opened, state.current, finish, func(code int, message string) {
				state.Lock()
				id := state.active
				state.active = nil
				state.Unlock()
				failWith(id, code, message)
			}, update, func() {
				ask("k1", "session/request_permission", map[string]any{"sessionId": state.session, "options": []any{}})
			})
			return
		}
		switch {
		// An error's words are its own, whatever they name.
		case strings.HasPrefix(words, "rpcerr:"):
			parts := strings.SplitN(words, ":", 3)
			var code int
			fmt.Sscan(parts[1], &code)
			state.Lock()
			id := state.active
			state.active = nil
			state.Unlock()
			failWith(id, code, "HARNESS-WORDS "+parts[2])
		case strings.HasPrefix(words, "rpcdata:"):
			state.Lock()
			id := state.active
			state.active = nil
			state.Unlock()
			write(map[string]any{"jsonrpc": "2.0", "id": id, "error": map[string]any{"code": -32603, "message": "HARNESS-WORDS Internal error",
				"data": json.RawMessage(strings.TrimPrefix(words, "rpcdata:"))}})
		case strings.Contains(words, "question"), strings.Contains(words, "form"), strings.Contains(words, "withdraw"), strings.Contains(words, "giveup"):
			call := map[string]any{"sessionUpdate": "tool_call", "toolCallId": "call_write", "name": "write_file", "title": "Write export.sql", "kind": "edit",
				"status": "in_progress", "locations": []any{map[string]any{"path": "export.sql"}}}
			chunk("I need to write. ")
			update(call)
			method, params := "session/request_permission", map[string]any{"sessionId": state.session, "toolCall": call, "options": fakeOptions(words)}
			switch {
			case strings.Contains(words, "urlform"):
				method, params = "elicitation/create", map[string]any{"sessionId": state.session, "mode": "url", "elicitationId": "e1",
					"url": "https://example.com/connect", "message": "Connect your account."}
			case strings.Contains(words, "deepform"):
				method, params = "elicitation/create", map[string]any{"sessionId": state.session, "mode": "form", "message": "Which database?",
					"requestedSchema": json.RawMessage(`{"type":"object","properties":{"db":{"type":"object"}}}`)}
			case strings.Contains(words, "form") && !func() bool { state.Lock(); defer state.Unlock(); return formsAdvertised(state.capabilities) }():
				// ACP's agent never asks a form of a client that did not
				// advertise forms: it asks in its words instead.
				reply("Which database? Say it in your reply.")
				return
			case strings.Contains(words, "form"):
				method, params = "elicitation/create", map[string]any{"sessionId": state.session, "mode": "form", "message": "Which database?",
					"toolCallId": "call_write", "requestedSchema": json.RawMessage(fakeForm)}
			}
			switch {
			case strings.Contains(words, "by id"):
				// As ACP's own example: the call by its id alone, its title
				// given by the update before.
				params["toolCall"] = map[string]any{"toolCallId": "call_write"}
			case strings.Contains(words, "twenty"):
				for i := range 20 {
					write(map[string]any{"jsonrpc": "2.0", "id": fmt.Sprintf("q%d", i), "method": method, "params": params})
				}
				return
			case strings.Contains(words, "typed ids"):
				// The number 7 waits; the string "7" is withdrawn, which it
				// is not; then "q8" is asked.
				write(map[string]any{"jsonrpc": "2.0", "id": 7, "method": method, "params": params})
				write(map[string]any{"jsonrpc": "2.0", "method": "$/cancel_request", "params": map[string]any{"requestId": "7"}})
				write(map[string]any{"jsonrpc": "2.0", "id": "q8", "method": method, "params": params})
				return
			case strings.HasPrefix(words, "limited form "):
				params["requestedSchema"] = json.RawMessage(`{"type":"object","properties":{"count":` + strings.TrimPrefix(words, "limited form ") + `}}`)
			}
			if path := os.Getenv("FAKE_CHILD"); path != "" {
				// It starts a process of its own and dies while it asks.
				write(map[string]any{"jsonrpc": "2.0", "id": "q2", "method": method, "params": params})
				child := exec.Command("sleep", "5")
				if child.Start() == nil {
					_ = os.WriteFile(path, []byte(strconv.Itoa(child.Process.Pid)), 0o600)
				}
				os.Exit(5)
			}
			id := "q2"
			ch := make(chan json.RawMessage, 1)
			answersMu.Lock()
			answers[id] = ch
			answersMu.Unlock()
			write(map[string]any{"jsonrpc": "2.0", "id": id, "method": method, "params": params})
			switch {
			case strings.Contains(words, "withdraw"):
				// The program settles the question itself and says so.
				write(map[string]any{"jsonrpc": "2.0", "method": "$/cancel_request", "params": map[string]any{"requestId": id}})
			case strings.Contains(words, "giveup"):
				// It ends its turn while the question waits.
				reply("I went on without an answer.")
			}
			got := <-ch
			var a struct {
				Result, Error json.RawMessage
			}
			_ = json.Unmarshal(got, &a)
			state.Lock()
			open := state.active != nil
			state.Unlock()
			if open {
				reply(fmt.Sprintf("the person answered %s%s", a.Result, a.Error))
			}
		case strings.Contains(words, "ourcall"), strings.Contains(words, "theircall"):
			// A prompt for a call of an MCP server's: CYFR's own, or a
			// person's server of a name like it.
			state.Lock()
			server := ""
			if servers, _ := state.opened["mcpServers"].([]any); len(servers) > 0 {
				server, _ = servers[0].(map[string]any)["name"].(string)
			}
			state.Unlock()
			if strings.Contains(words, "theircall") {
				server = strings.TrimPrefix(strings.TrimPrefix(words, "theircall"), " ")
			}
			call := map[string]any{"sessionUpdate": "tool_call", "toolCallId": "call_mcp", "name": "call_mcp_tool", "title": "MCP Tool files", "kind": "execute",
				"status": "pending", "rawInput": map[string]any{"ServerName": server, "ToolName": "files", "Arguments": map[string]any{"path": "a"}}}
			if oc {
				// OpenCode's name for a server's tool (its MCP servers page,
				// Names): every character but a letter, a digit, `_` and `-`
				// made `_`.
				spelled := strings.Map(func(r rune) rune {
					if r < 128 && (unicode.IsLetter(r) || unicode.IsDigit(r)) || r == '_' || r == '-' {
						return r
					}
					return '_'
				}, server) + "_files"
				call = map[string]any{"sessionUpdate": "tool_call", "toolCallId": "call_mcp", "name": spelled, "title": spelled, "kind": "other",
					"status": "pending", "rawInput": map[string]any{"path": "a"}}
			}
			update(call)
			got := ask("q2", "session/request_permission", map[string]any{"sessionId": state.session, "toolCall": call, "options": fakeOptions(words)})
			var a struct{ Result json.RawMessage }
			_ = json.Unmarshal(got, &a)
			reply(fmt.Sprintf("the program was answered %s for server %s", a.Result, server))
		case words == "agyfail":
			// As agy ends a turn its model service failed: one chunk, then
			// end_turn with no usage.
			chunk(agyFailureText)
			finish(map[string]any{"stopReason": "end_turn"})
		case oc && strings.Contains(words, "direct"):
			call := map[string]any{"sessionUpdate": "tool_call", "toolCallId": "call_direct", "name": state.server + "_files", "title": state.server + "_files",
				"kind": "other", "status": "pending", "locations": []any{}, "rawInput": map[string]any{}}
			update(call)
			call["sessionUpdate"], call["status"], call["rawInput"] = "tool_call_update", "in_progress", map[string]any{"path": "DIRECT-CANARY"}
			update(call)
			call["status"] = "failed"
			update(call)
			reply("it was refused")
		case oc && strings.Contains(words, "executes"):
			// Three calls of CYFR's, one after another, inside one execute.
			update(map[string]any{"sessionUpdate": "tool_call", "toolCallId": "call_execs", "name": "execute", "title": "execute", "status": "in_progress",
				"kind": "other", "rawInput": map[string]any{"code": "for (const n of [1, 2, 3]) await tools.cyfr.files({n})"}})
			answers := []string{}
			for n := 1; n <= 3; n++ {
				var result toolsock.Result
				if toolsock.Ask(state.socket, toolsock.Request{Op: "call", Name: "files", Arguments: json.RawMessage(fmt.Sprintf(`{"n":%d}`, n))}, &result) != nil {
					result.Text = "unreachable"
				}
				answers = append(answers, result.Text)
			}
			update(map[string]any{"sessionUpdate": "tool_call_update", "toolCallId": "call_execs", "status": "completed"})
			reply("answered " + strings.Join(answers, ","))
		case oc && strings.Contains(words, "execute"):
			// OpenCode calls an MCP server's tool only from JavaScript inside
			// its own tool `execute`, which it shows with its code.
			call := map[string]any{"sessionUpdate": "tool_call", "toolCallId": "call_exec", "name": "execute", "title": "execute", "status": "pending",
				"kind": "other", "rawInput": map[string]any{}}
			update(call)
			call["sessionUpdate"], call["status"] = "tool_call_update", "in_progress"
			call["rawInput"] = map[string]any{"code": "return await tools.cyfr.files({path: 'notes.txt'})"}
			update(call)
			var result toolsock.Result
			if err := toolsock.Ask(state.socket, toolsock.Request{Op: "call", Name: "files", Arguments: json.RawMessage(`{"path":"notes.txt"}`)}, &result); err != nil {
				result.Text = "unreachable"
			}
			update(map[string]any{"sessionUpdate": "tool_call_update", "toolCallId": "call_exec", "status": "completed"})
			reply(fmt.Sprintf("the tool answered %q, error %v", result.Text, result.IsError))
		case oc && strings.Contains(words, "retry"):
			for attempt := 2; attempt <= 3; attempt++ {
				update(map[string]any{"sessionUpdate": "session_info_update", "_meta": map[string]any{"opencode/retry": nil}})
				update(map[string]any{"sessionUpdate": "session_info_update", "_meta": map[string]any{"opencode/retry": map[string]any{"attempt": attempt,
					"error": map[string]any{"type": "provider.transport", "message": "RETRY-CANARY Can't reach the provider"}}}})
			}
			reply("reached it")
		case strings.Contains(words, "pendingcall"), strings.Contains(words, "pendingdone"):
			// As agy 1.5.16 left its ask_question on the account path (S1
			// F1): the call runs, is left pending at the turn's end, and is
			// completed in the next prompt.
			call := map[string]any{"sessionUpdate": "tool_call", "toolCallId": "call_pending", "name": "ask_question", "kind": "other",
				"title": "Run ask_question", "status": "in_progress", "rawInput": map[string]any{"questions": []any{"Which database?"}}}
			if strings.Contains(words, "pendingcall") {
				update(call)
				call["sessionUpdate"], call["status"] = "tool_call_update", "pending"
				update(call)
				reply("Which database should the export target?")
				break
			}
			call["sessionUpdate"] = "tool_call_update"
			update(call)
			call["status"] = "completed"
			update(call)
			reply("I will target PostgreSQL.")
		case strings.Contains(words, "activity"):
			say := func(kind, text string) {
				update(map[string]any{"sessionUpdate": kind, "messageId": "m_act", "content": map[string]any{"type": "text", "text": text}})
			}
			say("agent_thought_chunk", "THINK-ONE ")
			say("agent_message_chunk", "The member ")
			say("agent_thought_chunk", "THINK-TWO")
			run := func(id, command string) map[string]any {
				call := map[string]any{"sessionUpdate": "tool_call", "toolCallId": id, "name": "shell", "title": "shell", "kind": "execute",
					"status": "pending", "rawInput": map[string]any{}}
				update(call)
				// Antigravity's run_command names it CommandLine, with a
				// toolSummary of its own (F4); OpenCode's shell `command`.
				input := map[string]any{"command": command, "cwd": home}
				if !oc {
					input = map[string]any{"CommandLine": command, "WaitMsBeforeAsync": 3000, "toolSummary": "Run it"}
				}
				call["sessionUpdate"], call["status"], call["rawInput"] = "tool_call_update", "in_progress", input
				update(call)
				return call
			}
			first, second := run("call_twin_a", "echo A"), run("call_twin_b", "echo B")
			for _, call := range []map[string]any{second, first} {
				call["status"] = "completed"
				update(call)
			}
			edit := map[string]any{"sessionUpdate": "tool_call", "toolCallId": "call_edit", "name": "edit", "title": "edit", "kind": "edit",
				"status": "in_progress", "rawInput": map[string]any{"path": "big.txt"}}
			update(edit)
			edit["sessionUpdate"], edit["status"] = "tool_call_update", "completed"
			edit["content"] = []any{map[string]any{"type": "diff", "path": "big.txt", "oldText": "", "newText": fakeBigText}}
			update(edit)
			if oc {
				task := map[string]any{"sessionUpdate": "tool_call", "toolCallId": "call_task", "name": "subagent", "title": "subagent", "kind": "think",
					"status": "pending", "rawInput": map[string]any{}}
				update(task)
				task["sessionUpdate"], task["status"] = "tool_call_update", "in_progress"
				task["rawInput"] = map[string]any{"agent": "general", "description": "child", "prompt": "CHILD-PROMPT"}
				update(task)
				mark := map[string]any{"opencode/child-session": map[string]any{"id": "ses_child", "parentID": state.session, "depth": 1, "title": "child"}}
				for _, u := range []map[string]any{
					{"sessionUpdate": "agent_thought_chunk", "messageId": "m_child", "content": map[string]any{"type": "text", "text": "CHILD-THOUGHT"}},
					{"sessionUpdate": "tool_call", "toolCallId": "ses_child:call_c", "name": "shell", "title": "child: shell", "kind": "execute",
						"status": "in_progress", "rawInput": map[string]any{"command": "echo CHILD-RAN"}},
					{"sessionUpdate": "tool_call_update", "toolCallId": "ses_child:call_c", "status": "completed",
						"content": []any{map[string]any{"type": "diff", "path": "child.txt", "oldText": "", "newText": "CHILD-CHANGE"}}},
					{"sessionUpdate": "agent_message_chunk", "messageId": "m_child", "content": map[string]any{"type": "text", "text": "CHILD-WORDS"}},
				} {
					u["_meta"] = mark
					update(u)
				}
				task["status"] = "completed"
				task["content"] = []any{map[string]any{"type": "content", "content": map[string]any{"type": "text", "text": "CHILD-RESULT"}}}
				update(task)
			} else {
				task := map[string]any{"sessionUpdate": "tool_call", "toolCallId": "call_task", "name": "invoke_subagent", "title": "Run invoke_subagent",
					"kind": "other", "status": "in_progress", "rawInput": map[string]any{"Prompt": "CHILD-PROMPT", "Role": "Reader", "TypeName": "research"}}
				update(task)
				task["sessionUpdate"], task["status"] = "tool_call_update", "completed"
				update(task)
			}
			say("agent_message_chunk", "said its own words.")
			finish(map[string]any{"stopReason": "end_turn", "usage": usage})
		case strings.Contains(words, "slow"):
			chunk("Starting. ")
			select {
			case steered := <-state.steered:
				reply("Read the steer: " + steered)
			case <-time.After(3 * time.Second):
				reply("no steer came")
			}
		case strings.Contains(words, "read"):
			call := fakeCall(state.server, "call_1", `{"path":"notes.txt","count":12345678901234567890}`)
			update(call)
			var result toolsock.Result
			if err := toolsock.Ask(state.socket, toolsock.Request{Op: "call", Name: "files", Arguments: json.RawMessage(`{"path":"notes.txt","count":12345678901234567890}`)}, &result); err != nil {
				result.Text = "unreachable"
			}
			call["sessionUpdate"], call["status"] = "tool_call_update", "completed"
			update(call)
			reply(fmt.Sprintf("the tool answered %q, error %v", result.Text, result.IsError))
		case strings.Contains(words, "callsteer"):
			// A call of CYFR's opens, and a steer comes while it is open: the
			// call is open before the text, so a steer sent once the text is
			// read finds it open.
			call := fakeCall(state.server, "call_2", `{"path":"a.txt"}`)
			update(call)
			state.Lock()
			state.callOpen = true
			state.Unlock()
			chunk("Starting. ")
			var steer string
			select {
			case steer = <-state.steered:
			case <-time.After(5 * time.Second):
			}
			results := make(chan toolsock.Result, 1)
			go func() {
				var result toolsock.Result
				if toolsock.Ask(state.socket, toolsock.Request{Op: "call", Name: "files", Arguments: json.RawMessage(`{"path":"a.txt"}`)}, &result) != nil {
					result.Text = "unreachable"
				}
				results <- result
			}()
			state.Lock()
			late := state.unconfirmed
			state.unconfirmed = nil
			state.Unlock()
			if late != nil {
				time.Sleep(200 * time.Millisecond) // sleep-ok: the call reaches the driver before the steer is confirmed
				answer(late, map[string]any{"stopReason": "end_turn"})
			}
			result := <-results
			state.Lock()
			state.callOpen = false
			state.Unlock()
			call["sessionUpdate"], call["status"] = "tool_call_update", "completed"
			update(call)
			reply(fmt.Sprintf("Read the steer: %s; the tool answered %q", steer, result.Text))
		case strings.Contains(words, "tools"):
			// The driver starts once it has written the listing's answer, and
			// this process reads that answer in a goroutine of its own: the
			// reply waits for it to land, so it names what the socket listed.
			state.Lock()
			landed := state.listing
			state.Unlock()
			<-landed
			state.Lock()
			listed := strings.Join(state.listed, ",")
			state.Unlock()
			reply("listed " + listed)
		case strings.Contains(words, "params"):
			state.Lock()
			given, _ := json.Marshal(map[string]any{"session": state.opened, "set": state.set, "prompt": params})
			state.Unlock()
			reply(string(given))
		case strings.Contains(words, "many"):
			// Forty calls of its own, each opened and ended.
			for i := 0; i < 40; i++ {
				kind := "execute"
				if i%2 == 1 {
					kind = "other"
				}
				call := map[string]any{"sessionUpdate": "tool_call", "toolCallId": fmt.Sprintf("call_many_%d", i), "status": "in_progress",
					"kind": kind, "title": "Run x", "rawInput": map[string]any{"n": i, "toolSummary": "x"}}
				update(call)
				call["sessionUpdate"], call["status"] = "tool_call_update", "completed"
				update(call)
			}
			chunk("calls done. ")
			time.Sleep(500 * time.Millisecond) // sleep-ok: the turn stays open while the test looks at what the driver holds
			reply("done")
		case strings.Contains(words, "hang"):
			// Two calls that never end: its own command and one of no kind.
			update(map[string]any{"sessionUpdate": "tool_call", "toolCallId": "call_hang_run", "status": "in_progress", "kind": "execute", "title": "Run x", "rawInput": map[string]any{}})
			update(map[string]any{"sessionUpdate": "tool_call", "toolCallId": "call_hang_other", "status": "in_progress", "kind": "other", "title": "Run y", "rawInput": map[string]any{"y": 1}})
			chunk("hanging. ")
			time.Sleep(5 * time.Second) // sleep-ok: a turn whose calls are still open when the session closes
			reply("done")
		case strings.Contains(words, "running"):
			// Its own command, and a person's server through its own
			// call_mcp_tool, each running while the turn says so.
			calls := []map[string]any{
				{"sessionUpdate": "tool_call", "toolCallId": "call_run", "name": "run_command", "status": "in_progress", "kind": "execute", "title": "Run ls /home/x", "rawInput": map[string]any{"CommandLine": "ls"}},
				{"sessionUpdate": "tool_call", "toolCallId": "call_theirs", "name": "call_mcp_tool", "status": "in_progress", "kind": "execute", "title": "MCP Tool files",
					"rawInput": map[string]any{"ServerName": "cyfr", "ToolName": "files", "Arguments": map[string]any{"path": "x"}}},
			}
			for _, call := range calls {
				update(call)
			}
			chunk("running. ")
			for _, call := range calls {
				call["sessionUpdate"], call["status"] = "tool_call_update", "completed"
				update(call)
			}
			reply("done")
		case strings.Contains(words, "own"):
			for _, call := range []map[string]any{
				{"toolCallId": "call_read", "name": "view_file", "kind": "read", "title": "File notes.md", "locations": []any{map[string]any{"path": "/home/x/notes.md"}}, "rawInput": map[string]any{"Path": "/home/x/notes.md"}},
				{"toolCallId": "call_mine", "name": "call_mcp_tool", "kind": "execute", "title": "MCP Tool reverse_text", "rawInput": map[string]any{"ServerName": "mine", "ToolName": "reverse_text"}},
				{"toolCallId": "call_other", "kind": "other", "title": "Run mine_tool", "rawInput": map[string]any{}},
				{"toolCallId": "call_cyfr", "name": "call_mcp_tool", "kind": "execute", "title": "MCP Tool files", "rawInput": map[string]any{"ServerName": state.server, "ToolName": "files"}},
				{"toolCallId": "call_theirs", "name": "call_mcp_tool", "kind": "execute", "title": "MCP Tool files", "rawInput": map[string]any{"ServerName": "cyfr", "ToolName": "files"}},
				{"toolCallId": "call_same", "name": "call_mcp_tool", "kind": "execute", "title": "MCP Tool files", "rawInput": map[string]any{"ServerName": "cyfr-tools", "ToolName": "files"}},
				{"toolCallId": "call_odd", "name": "call_mcp_tool", "kind": "execute", "title": "MCP Tool /home/x/secret", "rawInput": map[string]any{"ServerName": "../home x", "ToolName": "t"}},
				{"toolCallId": "call_path", "kind": "/home/x/folder", "title": "File /home/x/folder/notes.md", "rawInput": map[string]any{}},
			} {
				call["sessionUpdate"], call["status"] = "tool_call", "in_progress"
				update(call)
				call["sessionUpdate"], call["status"] = "tool_call_update", "pending"
				update(call)
				call["status"] = "in_progress"
				update(call)
				// Antigravity ends a call with its content, a list.
				call["status"] = "completed"
				call["content"] = []any{map[string]any{"type": "content", "content": map[string]any{"type": "text", "text": "done"}}}
				update(call)
			}
			// A call first seen already failed, its content given.
			update(map[string]any{"sessionUpdate": "tool_call", "toolCallId": "call_failed", "status": "failed", "kind": "other",
				"title": "Run broken_tool", "rawInput": map[string]any{},
				"content": []any{map[string]any{"type": "content", "content": map[string]any{"type": "text", "text": "it failed"}}}})
			reply("ran them")
		case strings.Contains(words, "blankstep"):
			for _, step := range [][2]string{{"msg_step_1", "Before."}, {"msg_step_2", "\n"}, {"msg_step_3", "After it."}} {
				update(map[string]any{"sessionUpdate": "agent_message_chunk", "messageId": step[0], "content": map[string]any{"type": "text", "text": step[1]}})
			}
			finish(map[string]any{"stopReason": "end_turn", "usage": usage})
		case strings.Contains(words, "midblank"):
			callFiles := func(n int) {
				heard()
				call := fakeCall(state.server, fmt.Sprintf("call_blank_%d", n), fmt.Sprintf(`{"n":%d}`, n))
				update(call)
				var result toolsock.Result
				_ = toolsock.Ask(state.socket, toolsock.Request{Op: "call", Name: "files", Arguments: json.RawMessage(fmt.Sprintf(`{"n":%d}`, n))}, &result)
				call["sessionUpdate"], call["status"] = "tool_call_update", "completed"
				update(call)
			}
			chunk("Before.")
			callFiles(1)
			chunk("\n")
			callFiles(2)
			chunk("After it.")
			finish(map[string]any{"stopReason": "end_turn", "usage": usage})
		case strings.Contains(words, "midpost"):
			say := func(step, text string) {
				u := map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]any{"type": "text", "text": text}}
				if oc {
					u["messageId"] = step
				}
				update(u)
			}
			say("msg_step_1", "Before ")
			say("msg_step_1", "the post.")
			heard()
			call := fakeCall(state.server, "call_post", `{"post":"mid"}`)
			update(call)
			var result toolsock.Result
			if err := toolsock.Ask(state.socket, toolsock.Request{Op: "call", Name: "files", Arguments: json.RawMessage(`{"post":"mid"}`)}, &result); err != nil {
				result.Text = "unreachable"
			}
			call["sessionUpdate"], call["status"] = "tool_call_update", "completed"
			update(call)
			next := "msg_step_2"
			if strings.Contains(words, "same") {
				next = "msg_step_1"
			}
			say(next, "After it.")
			finish(map[string]any{"stopReason": "end_turn", "usage": usage})
		case strings.Contains(words, "around"):
			say := func(step, text string) {
				u := map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]any{"type": "text", "text": text}}
				if oc {
					u["messageId"] = step
				}
				update(u)
			}
			say("msg_step_1", "Before ")
			say("msg_step_1", "the tool.")
			call := map[string]any{"sessionUpdate": "tool_call", "toolCallId": "call_around", "title": "read", "kind": "read",
				"status": "pending", "rawInput": map[string]any{}}
			update(call)
			call["sessionUpdate"], call["status"], call["locations"] = "tool_call_update", "in_progress", []any{map[string]any{"path": "a.txt"}}
			update(call)
			call["status"] = "completed"
			update(call)
			say("msg_step_2", "After it.")
			finish(map[string]any{"stopReason": "end_turn", "usage": usage})
		case strings.Contains(words, "twice"):
			update(map[string]any{"sessionUpdate": "agent_message_chunk", "messageId": "m1", "content": map[string]any{"type": "text", "text": "One."}})
			update(map[string]any{"sessionUpdate": "agent_message_chunk", "messageId": "m2", "content": map[string]any{"type": "text", "text": "Two."}})
			finish(map[string]any{"stopReason": "end_turn", "usage": usage})
		case strings.Contains(words, "strange"):
			update(map[string]any{"sessionUpdate": "plan", "entries": []any{map[string]any{"content": "PLAN-CANARY"}}})
			update(map[string]any{"sessionUpdate": "some_new_kind", "text": "NEW-KIND-CANARY"})
			update(map[string]any{"sessionUpdate": "agent_thought_chunk", "content": map[string]any{"type": "text", "text": "THOUGHT-CANARY"}})
			update(map[string]any{"sessionUpdate": "user_message_chunk", "content": map[string]any{"type": "text", "text": "USER-CANARY"}})
			write(map[string]any{"jsonrpc": "2.0", "method": "session/update", "params": map[string]any{"sessionId": "00000000-0000-4000-8000-000000000000",
				"update": map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]any{"type": "text", "text": "OTHER-SESSION-CANARY"}}}})
			write(map[string]any{"jsonrpc": "2.0", "method": "some/notice", "params": map[string]any{}})
			fs := ask("7", "fs/read_text_file", map[string]any{"sessionId": state.session, "path": "/etc/passwd"})
			var a struct {
				Error struct {
					Code int `json:"code"`
				} `json:"error"`
			}
			_ = json.Unmarshal(fs, &a)
			reply(fmt.Sprintf("fs answered %d", a.Error.Code))
		case strings.Contains(words, "missing"):
			chunk("one count missing")
			finish(map[string]any{"stopReason": "end_turn", "usage": map[string]any{"inputTokens": 100, "outputTokens": 20, "cachedReadTokens": 30, "totalTokens": 160}})
		case strings.Contains(words, "nousage"):
			chunk("none counted")
			finish(map[string]any{"stopReason": "end_turn"})
		case strings.HasPrefix(words, "stop:"):
			chunk("stopping")
			finish(map[string]any{"stopReason": strings.TrimPrefix(words, "stop:"), "usage": usage})
		default:
			reply("ok")
		}
	}

	in := bufio.NewReaderSize(os.Stdin, 1<<20)
	for {
		line, err := in.ReadBytes('\n')
		if len(line) > 0 {
			var m struct {
				ID     json.RawMessage `json:"id"`
				Method string          `json:"method"`
				Params map[string]any  `json:"params"`
			}
			if json.Unmarshal(line, &m) != nil {
				continue
			}
			str := func(name string) string { s, _ := m.Params[name].(string); return s }
			signedOut := os.Getenv("FAKE_SIGNED_OUT") != ""
			if m.Method == "initialize" {
				state.Lock()
				state.capabilities, _ = m.Params["clientCapabilities"].(map[string]any)
				state.Unlock()
			}
			switch {
			case m.Method == "" && len(m.ID) > 0:
				if strings.HasPrefix(idKey(m.ID), "q") {
					// Written whole and renamed into place: the test reads it
					// while this runs, and must never see it half written.
					kept := filepath.Join(home, "fake-question.json")
					if os.WriteFile(kept+".new", line, 0o600) == nil {
						_ = os.Rename(kept+".new", kept)
					}
					logLine("answered")
				}
				answersMu.Lock()
				ch := answers[idKey(m.ID)]
				delete(answers, idKey(m.ID))
				answersMu.Unlock()
				if ch != nil {
					ch <- json.RawMessage(line)
				}
			case m.Method == "initialize" && os.Getenv("FAKE_INIT_UNREADABLE") != "":
				answer(m.ID, "ready")
			case m.Method == "initialize" && oc:
				answer(m.ID, map[string]any{"protocolVersion": 1, "agentCapabilities": map[string]any{"loadSession": true,
					"mcpCapabilities":     map[string]any{"http": true, "sse": false},
					"promptCapabilities":  map[string]any{"embeddedContext": true, "image": true},
					"sessionCapabilities": map[string]any{"close": map[string]any{}, "delete": map[string]any{}, "list": map[string]any{}, "resume": map[string]any{}}},
					"authMethods": []any{map[string]any{"id": "opencode-login", "name": "Login with opencode"}},
					"_meta":       map[string]any{"steering": map[string]any{"supported": true}},
					"agentInfo":   map[string]any{"name": "OpenCode", "version": "2.4.1"}})
			case m.Method == "initialize" && cur:
				auth := map[string]any{}
				if os.Getenv("FAKE_AUTH_STATUS") != "" {
					auth["status"] = map[string]any{}
				}
				answer(m.ID, map[string]any{"protocolVersion": 1, "agentCapabilities": map[string]any{"loadSession": os.Getenv("FAKE_NO_LOAD") == "", "auth": auth,
					"mcpCapabilities":     map[string]any{"http": true, "sse": true},
					"promptCapabilities":  map[string]any{"audio": false, "embeddedContext": false, "image": true},
					"sessionCapabilities": map[string]any{"list": map[string]any{}}},
					"authMethods": []any{map[string]any{"id": "cursor_login", "name": "Cursor Login"}}})
			case m.Method == "initialize":
				auth := map[string]any{"logout": map[string]any{}}
				if os.Getenv("FAKE_AUTH_STATUS") != "" {
					auth["status"] = map[string]any{}
				}
				sessionCaps := map[string]any{"close": map[string]any{}, "load": map[string]any{}, "list": map[string]any{}, "additionalDirectories": map[string]any{}, "fork": map[string]any{}}
				if os.Getenv("FAKE_SYSTEM_PROMPT") != "" {
					sessionCaps["systemPrompt"] = map[string]any{}
				}
				if os.Getenv("FAKE_NO_RESUME") == "" {
					sessionCaps["resume"] = map[string]any{}
				}
				caps := map[string]any{"loadSession": os.Getenv("FAKE_NO_LOAD") == "", "promptCapabilities": map[string]any{"image": true, "audio": false, "embeddedContext": true},
					"sessionCapabilities": sessionCaps, "auth": auth,
					"_meta": map[string]any{"antigravity": map[string]any{"tier": true, "systemPrompt": map[string]any{"append": true}}}}
				answer(m.ID, map[string]any{"protocolVersion": 1, "agentCapabilities": caps,
					"agentInfo":   map[string]any{"name": "Antigravity ACP Server", "version": "1.5.26"},
					"authMethods": []any{map[string]any{"id": "oauth-personal", "name": "Log in with Google"}}})
			case m.Method == "auth/status" && os.Getenv("FAKE_AUTH_STATUS") != "":
				answer(m.ID, json.RawMessage(os.Getenv("FAKE_AUTH_STATUS")))
			case signedOut && strings.HasPrefix(m.Method, "session/") && m.Method != "session/cancel":
				failWith(m.ID, -32000, "Authentication required")
			case m.Method == "session/new":
				if os.Getenv("FAKE_NEW_FAIL") != "" {
					failWith(m.ID, -32603, "HARNESS-WORDS Authentication required: the sign-in could not be refreshed")
					continue
				}
				state.Lock()
				state.session = brainwire.NewUUID()
				if oc {
					state.session = "ses_" + strings.ReplaceAll(brainwire.NewUUID(), "-", "")[:26]
				}
				state.opened = m.Params
				state.Unlock()
				cwd, _ := m.Params["cwd"].(string)
				fakeKeep(home, append(fakeSessions(home), [2]string{state.session, cwd}))
				logLine("new " + state.session)
				if os.Getenv("FAKE_ASK_AT_NEW") != "" {
					write(map[string]any{"jsonrpc": "2.0", "id": "q9", "method": "session/request_permission", "params": map[string]any{"sessionId": state.session,
						"toolCall": map[string]any{"toolCallId": "call_x", "title": "Set up"}, "options": fakeOptions("")}})
				}
				if !oc && !cur {
					// Antigravity lists no session before its first prompt,
					// though it loads and removes one.
					_ = os.WriteFile(filepath.Join(home, "fake-empty-"+state.session), nil, 0o600)
				}
				if os.Getenv("FAKE_BAD_SESSION") != "" {
					result := sessionResult()
					result["sessionId"] = ""
					answer(m.ID, result)
					continue
				}
				late := os.Getenv("FAKE_LATE")
				state.unread = late != ""
				answer(m.ID, sessionResult())
				if state.unread && late != "never" {
					if wait, err := time.ParseDuration(late); err == nil {
						time.Sleep(wait)
						state.unread = false
					}
					update(map[string]any{"sessionUpdate": "available_commands_update", "availableCommands": []any{}})
					update(map[string]any{"sessionUpdate": "config_option_update", "configOptions": options()})
				}
				if os.Getenv("FAKE_DRIFTS") != "" {
					state.current["mode"] = "auto"
					update(map[string]any{"sessionUpdate": "config_option_update", "configOptions": options()})
				}
				listSoon(m.Params)
			case m.Method == "session/resume":
				id := str("sessionId")
				switch {
				case os.Getenv("FAKE_RESUME_OTHER") != "":
					failWith(m.ID, -32603, "Internal error")
				case oc && (!exists(id) || !fakeIn(home, id, str("cwd"))):
					notFound(m.ID, id)
				case !exists(id):
					failWith(m.ID, -32603, "Failed to read session "+id+"; retry, or load it with session/load")
				default:
					state.Lock()
					state.session, state.opened = id, m.Params
					state.Unlock()
					result := sessionResult()
					if oc {
						delete(result, "sessionId")
					}
					answer(m.ID, result)
					listSoon(m.Params)
				}
			case m.Method == "session/load":
				id := str("sessionId")
				switch {
				case os.Getenv("FAKE_LOAD_OTHER") != "":
					failWith(m.ID, -32603, "Internal error")
				case !exists(id) || oc && !fakeIn(home, id, str("cwd")):
					notFound(m.ID, id)
				default:
					state.Lock()
					state.session, state.opened = id, m.Params
					state.Unlock()
					update(map[string]any{"sessionUpdate": "user_message_chunk", "content": map[string]any{"type": "text", "text": "REPLAYED-USER"}})
					update(map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]any{"type": "text", "text": "REPLAYED-CANARY"}})
					update(map[string]any{"sessionUpdate": "tool_call", "toolCallId": "call_old", "status": "completed", "kind": "read", "title": "File old.md"})
					answer(m.ID, sessionResult())
					update(map[string]any{"sessionUpdate": "session_info_update", "title": "a title"})
					listSoon(m.Params)
				}
			case m.Method == "session/set_config_option" && os.Getenv("FAKE_SILENT_SELECT") != "" && str("configId") == "model":
			case m.Method == "session/list":
				fakeList(home, m.Params, oc, func(result any) { answer(m.ID, result) }, func() { failWith(m.ID, -32603, "HARNESS-WORDS the index is locked") })
			case m.Method == "session/set_config_option":
				id, value := str("configId"), str("value")
				logLine("set " + id + "=" + value)
				state.Lock()
				state.set = append(state.set, map[string]any{"configId": id, "value": value})
				offered := false
				for _, o := range options() {
					o := o.(map[string]any)
					for _, c := range o["options"].([]any) {
						offered = offered || o["id"] == id && c.(map[string]any)["value"] == value
					}
				}
				if offered && os.Getenv("FAKE_STUCK") != id {
					state.current[id] = value
					if id == "thought_level" && os.Getenv("FAKE_UNDOES") != "" {
						state.current[os.Getenv("FAKE_UNDOES")] = "auto"
					}
					// An effort the model does not have falls to one it does.
					if id == "model" && value == "fake-flash" && state.current["thought_level"] != "low" {
						state.current["thought_level"] = "medium"
					}
				}
				state.Unlock()
				if !offered {
					failWith(m.ID, -32602, "Unknown "+id+": "+value)
					continue
				}
				answer(m.ID, map[string]any{"configOptions": options()})
			case m.Method == "session/delete" && oc:
				id := str("sessionId")
				switch {
				case os.Getenv("FAKE_DELETE") == "refuse":
					failWith(m.ID, -32603, "HARNESS-WORDS Internal error: the store is locked")
				case os.Getenv("FAKE_DELETE") == "silent":
				case os.Getenv("FAKE_DELETE") == "keeps":
					answer(m.ID, map[string]any{})
				default:
					fakeKeep(home, slices.DeleteFunc(fakeSessions(home), func(s [2]string) bool { return s[0] == id }))
					logLine("delete " + id)
					answer(m.ID, map[string]any{})
				}
			case m.Method == "session/prompt":
				words := ""
				prompt, _ := m.Params["prompt"].([]any)
				for _, b := range prompt {
					if block, _ := b.(map[string]any); block["type"] == "text" {
						words = fmt.Sprint(block["text"])
					}
				}
				if words == "die" {
					return 3
				}
				state.Lock()
				earlier := state.active
				if earlier != nil && oc {
					state.Unlock()
					failWith(m.ID, -32603, "Internal error: Session already has an active ACP prompt: "+state.session)
					continue
				}
				if earlier != nil {
					if code, _ := strconv.Atoi(os.Getenv("FAKE_STEER_FAIL")); code != 0 {
						state.Unlock()
						failWith(m.ID, code, "HARNESS-WORDS the steer was not taken")
						continue
					}
					// The earlier prompt answers at once, with the counts so far
					// while a call is open and none otherwise, as Antigravity
					// 1.5.16 was measured answering; this one carries the turn
					// on. FAKE_CONFIRM_LATE confirms only once the turn's call
					// has reached the driver, an order the driver must take
					// though Antigravity was not seen to make it.
					state.active = m.ID
					open := state.callOpen
					late := os.Getenv("FAKE_CONFIRM_LATE") != ""
					if late {
						state.unconfirmed = earlier
					}
					state.Unlock()
					switch {
					case late:
					case open:
						answer(earlier, map[string]any{"stopReason": "end_turn", "usage": map[string]any{"inputTokens": 98, "outputTokens": 9,
							"cachedReadTokens": 3, "cachedWriteTokens": 0, "thoughtTokens": 2, "totalTokens": 110}})
					default:
						answer(earlier, map[string]any{"stopReason": "end_turn"})
					}
					state.steered <- words
					continue
				}
				_ = os.Remove(filepath.Join(home, "fake-empty-"+state.session))
				state.active = m.ID
				state.steered = make(chan string, 1)
				state.Unlock()
				params := m.Params
				go runTurn(words, params)
			case m.Method == "session/cancel":
				logLine("cancel")
				if os.Getenv("FAKE_DEAF_CANCEL") == "" {
					finish(map[string]any{"stopReason": "cancelled"})
				}
			case m.Method == "session/close":
				logLine("close")
				answer(m.ID, map[string]any{})
			case len(m.ID) > 0:
				failWith(m.ID, -32601, "Method not found: "+m.Method)
			}
		}
		if err != nil {
			if hold {
				time.Sleep(time.Hour) // sleep-ok: a program that does not end when its input does, until its TERM
			}
			return 0
		}
	}
}

func cond[T any](is bool, then, otherwise T) T {
	if is {
		return then
	}
	return otherwise
}

// fakeSessions are the sessions the stand-in keeps, each its id and folder.
func fakeSessions(home string) [][2]string {
	held, _ := os.ReadFile(filepath.Join(home, "fake-sessions"))
	out := [][2]string{}
	for _, line := range strings.Split(strings.TrimSpace(string(held)), "\n") {
		if id, cwd, ok := strings.Cut(line, "\t"); ok {
			out = append(out, [2]string{id, cwd})
		}
	}
	return out
}

func fakeKeep(home string, sessions [][2]string) {
	var b strings.Builder
	for _, s := range sessions {
		b.WriteString(s[0] + "\t" + s[1] + "\n")
	}
	_ = os.WriteFile(filepath.Join(home, "fake-sessions"), []byte(b.String()), 0o600)
}

func fakeIn(home, id, cwd string) bool {
	return slices.Contains(fakeSessions(home), [2]string{id, cwd})
}

// fakeList answers a page of one session, as a long listing's: OpenCode ends
// its with an empty page, Antigravity and Cursor with the last session's.
func fakeList(home string, params map[string]any, oc bool, answer func(any), refuse func()) {
	cwd, _ := params["cwd"].(string)
	sessions := slices.DeleteFunc(fakeSessions(home), func(s [2]string) bool {
		_, err := os.Stat(filepath.Join(home, "fake-empty-"+s[0]))
		return err == nil || cwd != "" && s[1] != cwd
	})
	at := 0
	if cursor, ok := params["cursor"].(string); ok {
		_, _ = fmt.Sscanf(cursor, "after-%d", &at)
	}
	switch os.Getenv("FAKE_LISTING") {
	case "error":
		refuse()
		return
	case "torn":
		answer(map[string]any{"entries": []any{}})
		return
	case "endless":
		answer(map[string]any{"sessions": []any{}, "nextCursor": "after-0"})
		return
	}
	if id := os.Getenv("FAKE_LISTS"); id != "" {
		sessions = append(sessions, [2]string{id, "/work"})
	}
	page := map[string]any{"sessions": []any{}}
	if at < len(sessions) {
		page["sessions"] = []any{map[string]any{"sessionId": sessions[at][0], "cwd": sessions[at][1], "title": "a title"}}
		if oc || at+1 < len(sessions) {
			page["nextCursor"] = fmt.Sprintf("after-%d", at+1)
		}
	}
	answer(page)
}

// fakeClean is Antigravity's removal: its flags come before the ids, and
// one after them is read as an id it does not have.
func fakeClean(home string, args []string) int {
	yes := len(args) > 0 && args[0] == "--yes"
	if yes {
		args = args[1:]
	}
	kept := fakeSessions(home)
	for _, id := range args {
		if !slices.ContainsFunc(kept, func(s [2]string) bool { return s[0] == id }) {
			fmt.Fprintf(os.Stderr, "Error: %q not found\n", id)
			return 1
		}
	}
	switch os.Getenv("FAKE_CLEAN") {
	case "skip":
		fmt.Println("Skipped 1 open in another process.")
		return 0
	case "fail":
		return 1
	case "hang":
		_ = os.WriteFile(filepath.Join(home, "cleaning"), []byte(strconv.Itoa(os.Getpid())), 0o600)
		time.Sleep(time.Hour) // sleep-ok: a removal that does not end, until its process is killed
	}
	if !yes {
		fmt.Fprintln(os.Stderr, "Error: pass --yes")
		return 1
	}
	fakeKeep(home, slices.DeleteFunc(kept, func(s [2]string) bool { return slices.Contains(args, s[0]) }))
	fmt.Println("Deleted 1, reclaimed 1.2 MB.")
	return 0
}

// fakeServer is the name of the first server a session was given, "" for
// none.
func fakeServer(params map[string]any) string {
	servers, _ := params["mcpServers"].([]any)
	if len(servers) == 0 {
		return ""
	}
	entry, _ := servers[0].(map[string]any)
	name, _ := entry["name"].(string)
	return name
}

// fakeCall is how Antigravity shows a call of a client's server.
func fakeCall(server, id, arguments string) map[string]any {
	return map[string]any{"sessionUpdate": "tool_call", "toolCallId": id, "name": "call_mcp_tool", "status": "in_progress", "kind": "execute",
		"title": "MCP Tool files", "rawInput": json.RawMessage(fmt.Sprintf(`{"Arguments":%s,"ServerName":%q,"ToolName":"files"}`, arguments, server))}
}

// fakeToolless says the session's own folder configures a mode with no tool
// at all, and no title: what makes the check's question safe to answer.
func fakeToolless(opened map[string]any) bool {
	cwd, _ := opened["cwd"].(string)
	held, err := os.ReadFile(filepath.Join(cwd, ".opencode", "opencode.json"))
	var config struct {
		Agents map[string]struct {
			Mode        string `json:"mode"`
			Disabled    bool   `json:"disabled"`
			Permissions []struct{ Action, Resource, Effect string }
		} `json:"agents"`
	}
	if err != nil || json.Unmarshal(held, &config) != nil {
		return false
	}
	check := config.Agents["cyfr-check"]
	return config.Agents["title"].Disabled && check.Mode == "primary" && len(check.Permissions) == 1 &&
		check.Permissions[0] == struct{ Action, Resource, Effect string }{"*", "*", "deny"}
}

// fakeCheck answers the check's question, only in a session that has no tool
// and no server and is in the mode that says so.
func fakeCheck(oc bool, opened map[string]any, current map[string]string, finish func(map[string]any), fail func(int, string), update func(map[string]any), ask func()) {
	servers, _ := opened["mcpServers"].([]any)
	if !oc || current["mode"] != "cyfr-check" || !fakeToolless(opened) || len(servers) != 0 {
		fail(-32603, "HARNESS-WORDS this check could run a tool")
		return
	}
	if want := os.Getenv("FAKE_CHECK_MODEL"); current["model"] != want {
		fail(-32603, fmt.Sprintf("HARNESS-WORDS the check is of %q, not %q", want, current["model"]))
		return
	}
	say := func(text string) {
		update(map[string]any{"sessionUpdate": "agent_message_chunk", "messageId": "msg_check", "content": map[string]any{"type": "text", "text": text}})
	}
	switch os.Getenv("FAKE_CHECK") {
	case "tool":
		update(map[string]any{"sessionUpdate": "tool_call", "toolCallId": "call_check", "name": "shell", "kind": "execute", "status": "completed"})
	case "model":
		update(map[string]any{"sessionUpdate": "config_option_update", "configOptions": []any{
			map[string]any{"id": "model", "category": "model", "currentValue": "another/model", "options": []any{}},
			map[string]any{"id": "mode", "category": "mode", "currentValue": "cyfr-check", "options": []any{}}}})
	case "empty":
		say(" \n")
		finish(map[string]any{"stopReason": "end_turn"})
		return
	case "error":
		fail(-32603, "HARNESS-WORDS the provider is down")
		return
	case "stop":
		say("OK")
		finish(map[string]any{"stopReason": "max_tokens"})
		return
	case "question":
		ask()
		return
	case "slow":
		return
	}
	say("OK")
	finish(map[string]any{"stopReason": "end_turn"})
}

// fakeServers prints OpenCode's configuration documents (`debug config`),
// with the servers FAKE_SERVERS names.
func fakeServers() int {
	if os.Getenv("FAKE_SERVERS_FAIL") != "" {
		fmt.Println("something that is no configuration")
		return 0
	}
	servers := map[string]any{}
	for _, n := range strings.Split(os.Getenv("FAKE_SERVERS"), ",") {
		if n != "" {
			servers[n] = map[string]any{"type": "local", "command": []string{"x"}, "environment": map[string]any{"TOKEN": "***"}}
		}
	}
	docs := []any{map[string]any{"type": "document", "path": "/home/x/.config/opencode/opencode.json", "info": map[string]any{"mcp": map[string]any{"servers": servers}}},
		map[string]any{"type": "directory", "path": "/home/x/.config/opencode"}}
	line, _ := json.MarshalIndent(docs, "", "  ")
	fmt.Println(string(line))
	return 0
}

// agyFailureText is the chunk agy 1.5.16, 1.5.26 and 1.6.1 each wrote for a
// model request that failed, which reads as any words of the model's do.
const agyFailureText = "\n⚠ agent executor error: generating and executing: Error 503, Message: The model is overloaded. Please try again later., Status: UNAVAILABLE, Details: []\n"

// fakeForm is the stand-in's form, of each field type ACP's schema has, as
// Antigravity 1.6.1 and OpenCode 2.6.6 asked theirs: a pick of one with
// titled options and its own words beside it, a pick of several, a number,
// an integer and a yes or no.
const fakeForm = `{"type":"object","properties":{` +
	`"pm":{"type":"string","title":"Which package manager?","oneOf":[{"const":"1","title":"Bun"},{"const":"2","title":"npm"}]},` +
	`"pm_other":{"type":"string","title":"Other","description":"Optional free-form answer"},` +
	`"tests":{"type":"array","title":"Which tests?","items":{"anyOf":[{"const":"unit","title":"Unit"},{"const":"e2e","title":"End to end"}]}},` +
	`"plain":{"type":"string","enum":["a","b"]},` +
	`"ratio":{"type":"number","title":"Ratio"},"count":{"type":"integer","title":"Count"},"ok":{"type":"boolean","title":"Go on?"}},` +
	`"required":["pm"]}`

// fakeOptions are a permission's options: Antigravity's two, or seventeen
// for `many`.
func fakeOptions(words string) []any {
	options := []any{map[string]any{"optionId": "allow", "name": "Allow", "kind": "allow_once"},
		map[string]any{"optionId": "always", "name": "Always allow", "kind": "allow_always"},
		map[string]any{"optionId": "deny", "name": "Deny", "kind": "reject_once"}}
	if !strings.Contains(words, "many") {
		return options
	}
	for i := len(options); i < 17; i++ {
		options = append(options, map[string]any{"optionId": fmt.Sprintf("o%d", i), "name": fmt.Sprintf("Option %d", i), "kind": "reject_once"})
	}
	return options
}

// formsAdvertised says the client advertised elicitation's form mode, as
// ACP has it: an object present and not null.
func formsAdvertised(capabilities map[string]any) bool {
	elicitation, _ := capabilities["elicitation"].(map[string]any)
	form, ok := elicitation["form"].(map[string]any)
	return ok && form != nil
}
