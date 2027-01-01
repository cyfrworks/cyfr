// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"bufio"
	"bytes"
	"cmp"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/toolsock"
)

// The test binary is also a stand-in for Codex's app-server when
// CYFR_FAKE_CODEX is set: it speaks the JSON-RPC shapes Codex 0.167.0's and
// 0.179.0's app-servers were driven to write, its errors word for word,
// keeps each thread's rollout
// in `$CODEX_HOME/sessions/2026/11/18/rollout-<time>-<thread>.jsonl` with
// each user message Codex records as an `item_completed` naming its
// `client_id`, and a shell snapshot per thread, and turns a user message's
// last text into a turn:
//
//	hello     replies naming the thread's policy, tools, model, effort and instructions
//	slow      streams a first part, waits for a steer, then replies naming what it read
//	read      calls CYFR's `files` and replies with the answer and whether it ran
//	own       runs its own command, its output a canary, then replies
//	activity  reasons in a summary of two deltas, runs two commands that end in
//	          reverse order and a patch whose diff is past a detail's bound
//	          (fakeBigText), and calls a sub-agent whose thread speaks,
//	          reasons and runs a command of its own, then replies
//	throttled fails on a rate limit, naming no reset
//	fail      fails on a 401, its error in the harness's own words
//	stopped   is interrupted, by none of the driver's asking
//	late      replies, then runs a turn of its own that no post started
//	counts    sends a total missing a count, one with none, a reroute, then a whole one
//	early     calls CYFR's `files` before its item is written, then writes it
//	withdrawn calls CYFR's `files` and ends the call before it is answered, then the turn
//	asks K    asks the person the question of kind K (questionOf), as Codex
//	          sends it, and replies with the answer it was given; one of
//	          kind "withdrawn" is withdrawn by Codex once a steer comes, and
//	          every answer is kept, as received, in `$HOME/answered`; a
//	          steer naming "stopped" ends its turn interrupted instead
//	unasked   sends the requests that ask the person nothing, then replies with the answers' codes
//	stranger  has a sub-agent's thread call CYFR's tool, then replies with the answer
//	child     a sub-agent's thread starts a turn and counts its usage, then it replies
//	agent     calls a sub-agent, with no line of the sub-agent's own, then replies
//	activated the same, as newer models' threads say it
//	none      sends usage with no total, then replies
//	missing   sends a total missing a count, then replies
//	big       replies with 2 MiB of text
//	echo      replies with the whole input the turn was given
//	pair      calls CYFR's `files` twice at once and replies with each answer
//	twice     replies in two messages
//	params    replies with what the thread was started or resumed with and the turn's start
//	history   replies with the items injected into the thread so far, by every process, as JSON
//	noise     writes a line that is no JSON and one cut short, then replies
//	die       ends the process with status 3
//	roots     replies with the extra skill roots it was given and every method it was asked, in order, as JSON
//
// It refuses to start without `app-server` last, answers nothing before
// `initialize`, nor to a client that opts into the experimental API, writes
// a canary to its standard error, which the driver must never pass on, and
// keeps a sign-in, `auth.json`, while FAKE_SIGNED_OUT is unset;
// FAKE_ACCOUNT, when set, is its account's answer, or "fail". Each method
// asked is kept in `$HOME/asked`. A resume sends the thread's last total
// again unless FAKE_NO_REPEAT is set, and fails inside Codex while
// FAKE_RESUME_FAIL is set. A thread's rollout is a file any part of whose
// path may be past reading, and the thread is then listed and refused as
// Codex does (listed, FAKE_LIST_FAIL refusing the page after the first). An
// injection (`thread/inject_items`) is kept in the thread's rollout, and
// refused while FAKE_INJECT_FAIL is set or a turn runs. A steer is refused
// as Codex refuses one it did not take (-32600) while FAKE_STEER_REFUSE is
// set, and with an error of another code (-32603) while FAKE_STEER_UNKNOWN
// is; so is a turn's start, by FAKE_TURN_REFUSE and FAKE_TURN_UNKNOWN, and
// a removal, by FAKE_DELETE_REFUSE and FAKE_DELETE_FAIL, while
// FAKE_DELETE_DIES ends the process in one. `skills/extraRoots/set` keeps
// its roots for the process, and is refused while FAKE_ROOTS_REFUSE is set.
//
// It never answers the method FAKE_SILENT_ON names, and waits FAKE_SLOW
// before it reads each line. Once it has answered config/read it
// reads nothing more with FAKE_DEAF: `still` does nothing else, `shut` closes
// its input, and `asking` goes on writing requests of its own. With `full` it
// answers initialize and reads nothing more, its input already as full as the
// refusal of one request of its own makes it, and ends once that is closed.
//
// The person's own MCP servers are FAKE_SERVERS' names, and a thread takes
// one server more, of its own configuration, whose tools it lists on the
// socket the stub would; with FAKE_BINDING it says something else of it.
const fakeEnv = "CYFR_FAKE_CODEX"

const stderrCanary = "FAKE-STDERR-CANARY Codex writes this to its stderr"

// untilClosed reads nothing and ends once its input is closed. A signal ends a
// wait too, and Go's runtime sends its own process some: it waits again.
func untilClosed() {
	for {
		if _, err := unix.Poll([]unix.PollFd{{Fd: int32(os.Stdin.Fd())}}, 60_000); err != unix.EINTR {
			return
		}
	}
}

func fakeCodex() int {
	args := os.Args[1:]
	if len(args) > 0 && args[len(args)-1] == "--version" {
		// It names its version as the program does, the one FAKE_VERSION
		// names or the driver's floor.
		fmt.Printf("codex-cli %s\n", cmp.Or(os.Getenv("FAKE_VERSION"), "0.167.0"))
		return 0
	}
	if len(args) == 0 || args[len(args)-1] != appServer {
		fmt.Fprintln(os.Stderr, "fake-codex: not started as app-server:", args)
		return 2
	}
	fmt.Fprintln(os.Stderr, stderrCanary)
	home := codexHome(os.Getenv("HOME"))
	sessions := filepath.Join(home, "sessions", "2026", "11", "18")
	snapshots := filepath.Join(home, "shell_snapshots")
	_ = os.MkdirAll(sessions, 0o700)
	_ = os.MkdirAll(snapshots, 0o700)
	auth := filepath.Join(home, "auth.json")
	if os.Getenv("FAKE_SIGNED_OUT") == "" {
		if _, err := os.Stat(auth); err != nil {
			_ = os.WriteFile(auth, []byte(`{"FAKE-SIGNIN-CANARY":"the sign-in Codex keeps"}`), 0o600)
		}
	}

	out := bufio.NewWriter(os.Stdout)
	var mu sync.Mutex
	raw := func(line []byte) {
		mu.Lock()
		defer mu.Unlock()
		out.Write(append(line, '\n'))
		out.Flush()
	}
	write := func(v any) {
		line, _ := json.Marshal(v)
		raw(line)
	}
	notify := func(method string, params map[string]any) { write(map[string]any{"method": method, "params": params}) }
	answers := map[string]chan json.RawMessage{}
	var answersMu sync.Mutex
	asked := 0
	// call writes a request of the fake's and answers where its answer
	// arrives; ask waits for it.
	call := func(method string, params map[string]any) chan json.RawMessage {
		answersMu.Lock()
		asked++
		id := asked
		ch := make(chan json.RawMessage, 1)
		answers[fmt.Sprint(id)] = ch
		answersMu.Unlock()
		write(map[string]any{"method": method, "id": id, "params": params})
		return ch
	}
	ask := func(method string, params map[string]any) json.RawMessage { return <-call(method, params) }

	// What the process was asked, in order, and the extra skill roots it
	// keeps for its life.
	var methods []string
	var roots []any
	var methodsMu sync.Mutex

	var thread struct {
		sync.Mutex
		id, model, instructions, policy, sandbox string
		server, socket                           string
		tools                                    []string
		rollout                                  *os.File
		active                                   string
		steered                                  chan string
		total                                    map[string]int
		opened                                   map[string]any
	}
	// find is the path of a thread's rollout, as a scan of the folder finds
	// it: a part it cannot read hides what is under it.
	find := func(root, id string) string {
		found := ""
		_ = filepath.WalkDir(filepath.Join(home, root), func(path string, _ fs.DirEntry, err error) error {
			if err == nil && strings.HasSuffix(path, "-"+id+".jsonl") {
				found = path
			}
			return nil
		})
		return found
	}
	rolloutOf := func(id string) string { return find("sessions", id) }
	// threadOf is what a rollout says of its thread, and its turns' user
	// messages.
	threadOf := func(path string) (meta map[string]any, turns [][]any) {
		last := any(nil)
		held, _ := os.ReadFile(path)
		for _, line := range strings.Split(string(held), "\n") {
			var entry struct {
				Type    string         `json:"type"`
				Payload map[string]any `json:"payload"`
			}
			if json.Unmarshal([]byte(line), &entry) != nil {
				continue
			}
			if entry.Type == "session_meta" {
				meta = entry.Payload
			}
			if item, _ := entry.Payload["item"].(map[string]any); item["type"] == "UserMessage" {
				if len(turns) == 0 || entry.Payload["turn_id"] != last {
					turns, last = append(turns, nil), entry.Payload["turn_id"]
				}
				turns[len(turns)-1] = append(turns[len(turns)-1], map[string]any{"type": "userMessage", "id": "um", "clientId": item["client_id"], "content": []any{}})
			}
		}
		return meta, turns
	}
	// listed are the threads under `root` that have a message, or Codex's
	// words for a folder it cannot read whole.
	listed := func(root string) ([]any, string) {
		threads := []any{}
		err := filepath.WalkDir(filepath.Join(home, root), func(path string, _ fs.DirEntry, err error) error {
			if err != nil {
				if os.IsNotExist(err) {
					return nil
				}
				return err
			}
			if meta, turns := threadOf(path); strings.HasSuffix(path, ".jsonl") && len(turns) > 0 {
				threads = append(threads, map[string]any{"id": meta["id"], "source": "vscode", "originator": meta["originator"], "preview": "hello"})
			}
			return nil
		})
		if err != nil {
			return nil, "failed to list threads: thread-store internal error: failed to list threads: Permission denied (os error 13)"
		}
		return threads, ""
	}
	record := func(v any) {
		line, _ := json.Marshal(v)
		thread.rollout.Write(append(line, '\n'))
	}
	turns := 0
	userMessage := func(turn, uuid, text string) {
		item := map[string]any{"type": "userMessage", "id": fmt.Sprintf("um_%d", time.Now().UnixNano()), "clientId": uuid,
			"content": []any{map[string]any{"type": "text", "text": text}}}
		base := map[string]any{"threadId": thread.id, "turnId": turn, "item": item}
		notify("item/started", base)
		record(map[string]any{"type": "event_msg", "payload": map[string]any{"type": "item_completed", "turn_id": turn,
			"item": map[string]any{"type": "UserMessage", "client_id": uuid}}})
		notify("item/completed", base)
	}
	usage := func(turn string, input, output int) {
		for k, v := range map[string]int{"inputTokens": input, "outputTokens": output, "cachedInputTokens": 3, "cacheWriteInputTokens": 1} {
			thread.total[k] += v
		}
		total := map[string]any{"totalTokens": 0, "reasoningOutputTokens": 0}
		for k, v := range thread.total {
			total[k] = v
		}
		notify("thread/tokenUsage/updated", map[string]any{"threadId": thread.id, "turnId": turn,
			"tokenUsage": map[string]any{"total": total, "last": map[string]any{"inputTokens": input, "outputTokens": output}}})
	}
	// fakeBigText is the diff of the `activity` patch: 3,000 bytes of
	// three-byte characters, past a detail's bound.
	fakeBigText := strings.Repeat("€", 1000)
	say := func(turn, message, text string) {
		notify("item/started", map[string]any{"threadId": thread.id, "turnId": turn, "item": map[string]any{"type": "agentMessage", "id": message, "text": ""}})
		half := len(text) / 2
		for _, piece := range []string{text[:half], text[half:]} {
			notify("item/agentMessage/delta", map[string]any{"threadId": thread.id, "turnId": turn, "itemId": message, "delta": piece})
		}
		notify("item/completed", map[string]any{"threadId": thread.id, "turnId": turn, "item": map[string]any{"type": "agentMessage", "id": message, "text": text}})
	}
	reply := func(turn, text string) {
		say(turn, fmt.Sprintf("msg_%s_%d", turn, len(text)), text)
		usage(turn, 10, len(text)%97)
	}
	// complete ends a turn once: one interrupted has ended.
	ended := map[string]bool{}
	complete := func(turn, status string, errorInfo any) {
		thread.Lock()
		over := ended[turn]
		ended[turn] = true
		if thread.active == turn {
			thread.active = ""
		}
		thread.Unlock()
		if over {
			return
		}
		t := map[string]any{"id": turn, "items": []any{}, "status": status, "error": nil}
		if errorInfo != nil {
			t["error"] = errorInfo
		}
		notify("turn/completed", map[string]any{"threadId": thread.id, "turn": t})
	}
	// tool calls CYFR's `files` in the thread `in` as Codex runs an MCP
	// tool: its item, the call over the server's socket, and its item's end.
	mcpItem := func(phase, in, turn, call string, arguments any, status string) {
		notify("item/"+phase, map[string]any{"threadId": in, "turnId": turn, "item": map[string]any{"type": "mcpToolCall", "id": call,
			"server": thread.server, "tool": "files", "status": status, "arguments": arguments, "result": nil, "error": nil}})
	}
	over := func(arguments string) string {
		var result toolsock.Result
		if err := toolsock.Ask(thread.socket, toolsock.Request{Op: "call", Name: "files", Arguments: json.RawMessage(arguments)}, &result); err != nil {
			return "no answer: " + err.Error()
		}
		return fmt.Sprintf("%q, success %v", result.Text, !result.IsError)
	}
	tool := func(in, turn, call, arguments string) string {
		mcpItem("started", in, turn, call, json.RawMessage(arguments), "inProgress")
		answered := over(arguments)
		mcpItem("completed", in, turn, call, json.RawMessage(arguments), "completed")
		return answered
	}
	// runTurn runs a turn of `words`, `params` its `turn/start`'s.
	runTurn := func(turn, words string, params map[string]any) {
		switch {
		case strings.Contains(words, "leaves a command"):
			leave()
			reply(turn, "left it")
		case words == "leaves its own":
			child := func(phase, status string) {
				notify("turn/"+phase, map[string]any{"threadId": fakeChildThread, "turn": map[string]any{"id": "turn_child", "items": []any{}, "status": status}})
			}
			command := func(phase string) {
				notify("item/"+phase, map[string]any{"threadId": thread.id, "turnId": turn, "item": map[string]any{"type": "commandExecution", "id": "exec_1",
					"command": "make watch", "commandActions": []any{}, "status": "inProgress"}})
			}
			child("started", "inProgress")
			command("started")
			reply(turn, "left it")
			complete(turn, "completed", nil)
			stirred()
			child("completed", "completed")
			command("completed")
			return
		case words == "starts a helper late":
			reply(turn, "ok")
			complete(turn, "completed", nil)
			stirred()
			help()
			_ = os.WriteFile(filepath.Join(os.Getenv("HOME"), "helped"), nil, 0o600)
			return
		case strings.HasPrefix(words, "stirs "):
			reply(turn, "ok")
			complete(turn, "completed", nil)
			stirred()
			if words != "stirs a notice" {
				notify("turn/started", map[string]any{"threadId": thread.id, "turn": map[string]any{"id": "turn_itself", "items": []any{}, "status": "inProgress"}})
			}
			switch words {
			case "stirs a turn":
				reply("turn_itself", "by itself")
				complete("turn_itself", "completed", nil)
			case "stirs a call":
				reply("turn_itself", "answered "+tool(thread.id, "turn_itself", "call_x", `{}`))
				complete("turn_itself", "completed", nil)
			case "stirs a notice":
				notify("thread/status/changed", map[string]any{"threadId": thread.id, "status": map[string]any{"type": "idle"}})
				notify("account/rateLimits/updated", map[string]any{"rateLimits": map[string]any{}})
			}
			return
		case strings.HasPrefix(words, "asks "):
			kind := strings.TrimPrefix(words, "asks ")
			if pid := os.Getenv("FAKE_CHILD_PID"); pid != "" {
				// It starts a program of its own, in its own group, and dies.
				child := exec.Command("/bin/sleep", "30")
				_ = child.Start()
				_ = os.WriteFile(pid, []byte(fmt.Sprint(child.Process.Pid)), 0o600)
				os.Exit(5)
			}
			if kind == "late form" {
				// A form once its turn is over, tied to no turn.
				complete(turn, "completed", nil)
				time.Sleep(100 * time.Millisecond) // sleep-ok: the turn's end is read before the form, the order under test
				method, params := questionOf("unbound form", thread.id, turn)
				ask(method, params)
				return
			}
			if kind == "file" {
				patch := map[string]any{"type": "fileChange", "id": "patch_q", "status": "inProgress",
					"changes": []any{map[string]any{"path": "notes.md", "kind": map[string]any{"type": "add"}, "diff": "x\n"}}}
				notify("item/started", map[string]any{"threadId": thread.id, "turnId": turn, "item": patch})
			}
			method, params := questionOf(kind, thread.id, turn)
			answersMu.Lock()
			id := asked + 1
			answersMu.Unlock()
			waiting := call(method, params)
			if kind == "withdrawn" {
				// Withdrawn at the first steer, the turn going on to the
				// second.
				<-thread.steered
				answersMu.Lock()
				delete(answers, fmt.Sprint(id))
				answersMu.Unlock()
				notify("serverRequest/resolved", map[string]any{"requestId": id})
				<-thread.steered
				reply(turn, "withdrawn")
				break
			}
			var answer struct {
				Result json.RawMessage `json:"result"`
			}
			select {
			case got := <-waiting:
				_ = json.Unmarshal(got, &answer)
			case steer := <-thread.steered:
				// Codex ends the turn itself, the question with it, and
				// says nothing of the request.
				if strings.Contains(steer, "stopped") {
					complete(turn, "interrupted", nil)
					return
				}
			}
			reply(turn, "answered "+string(answer.Result))
		case strings.Contains(words, "hello"):
			reply(turn, fmt.Sprintf("Hello from the fake Codex: policy %s/%s, tools %s, model %s, effort %v, instructions %q",
				thread.policy, thread.sandbox, strings.Join(thread.tools, ","), thread.model, params["effort"], thread.instructions))
		case strings.Contains(words, "slow"):
			notify("item/agentMessage/delta", map[string]any{"threadId": thread.id, "turnId": turn, "itemId": "msg_cut", "delta": "Starting"})
			select {
			case steered := <-thread.steered:
				reply(turn, "Read the steer: "+steered)
			case <-time.After(5 * time.Second):
				reply(turn, "no steer came")
			}
		case strings.Contains(words, "activity"):
			notify("item/started", map[string]any{"threadId": thread.id, "turnId": turn, "item": map[string]any{"type": "reasoning", "id": "rs_act", "summary": []any{}}})
			for _, delta := range []string{"THINK-ONE ", "THINK-TWO"} {
				notify("item/reasoning/summaryTextDelta", map[string]any{"threadId": thread.id, "turnId": turn, "itemId": "rs_act", "delta": delta, "summaryIndex": 0})
			}
			notify("item/completed", map[string]any{"threadId": thread.id, "turnId": turn, "item": map[string]any{"type": "reasoning", "id": "rs_act",
				"summary": []any{"THINK-ONE THINK-TWO"}}})
			first := map[string]any{"type": "commandExecution", "id": "cmd_a", "command": "echo A", "status": "inProgress"}
			second := map[string]any{"type": "commandExecution", "id": "cmd_b", "command": "echo B", "status": "inProgress"}
			for _, command := range []map[string]any{first, second} {
				notify("item/started", map[string]any{"threadId": thread.id, "turnId": turn, "item": command})
			}
			for _, command := range []map[string]any{second, first} {
				command["status"], command["aggregatedOutput"] = "completed", "OUTPUT-CANARY"
				notify("item/completed", map[string]any{"threadId": thread.id, "turnId": turn, "item": command})
			}
			patch := map[string]any{"type": "fileChange", "id": "patch_1", "status": "inProgress",
				"changes": []any{map[string]any{"path": "big.md", "kind": map[string]any{"type": "add"}, "diff": fakeBigText}}}
			notify("item/started", map[string]any{"threadId": thread.id, "turnId": turn, "item": patch})
			patch["status"] = "completed"
			notify("item/completed", map[string]any{"threadId": thread.id, "turnId": turn, "item": patch})
			collab := map[string]any{"type": "collabAgentToolCall", "id": "collab_act", "tool": "spawnAgent", "status": "inProgress"}
			notify("item/started", map[string]any{"threadId": thread.id, "turnId": turn, "item": collab})
			child, childTurn := fakeChildThread, "turn_child_act"
			notify("item/reasoning/summaryTextDelta", map[string]any{"threadId": child, "turnId": childTurn, "itemId": "rs_child", "delta": "CHILD-THOUGHT"})
			ran := map[string]any{"type": "commandExecution", "id": "cmd_child", "command": "echo CHILD-RAN", "status": "inProgress"}
			notify("item/started", map[string]any{"threadId": child, "turnId": childTurn, "item": ran})
			ran["status"] = "completed"
			notify("item/completed", map[string]any{"threadId": child, "turnId": childTurn, "item": ran})
			notify("item/agentMessage/delta", map[string]any{"threadId": child, "turnId": childTurn, "itemId": "msg_child", "delta": "CHILD-WORDS"})
			notify("item/completed", map[string]any{"threadId": child, "turnId": childTurn, "item": map[string]any{"type": "agentMessage", "id": "msg_child", "text": "CHILD-WORDS"}})
			collab["status"] = "completed"
			notify("item/completed", map[string]any{"threadId": thread.id, "turnId": turn, "item": collab})
			reply(turn, "The member said its own words.")
		case strings.Contains(words, "read"):
			// Its item spaces and orders the arguments its own way.
			mcpItem("started", thread.id, turn, "call_read", json.RawMessage(`{"count":12345678901234567890,"path":"notes.txt","action":"read"}`), "inProgress")
			reply(turn, "The tool answered "+over(`{"action": "read", "path": "notes.txt", "count": 12345678901234567890}`))
		case strings.Contains(words, "early"):
			answered := make(chan string, 1)
			go func() { answered <- over(`{"path":"first.txt"}`) }()
			time.Sleep(100 * time.Millisecond) // sleep-ok: the call is given time to come before its item, the order under test
			mcpItem("started", thread.id, turn, "call_early", map[string]any{"path": "first.txt"}, "inProgress")
			reply(turn, "The tool answered "+<-answered)
		case strings.Contains(words, "withdrawn"):
			mcpItem("started", thread.id, turn, "call_gone", nil, "inProgress")
			answered := make(chan string, 1)
			go func() { answered <- over(`{}`) }()
			select {
			case <-thread.steered:
			case <-time.After(5 * time.Second):
			}
			mcpItem("completed", thread.id, turn, "call_gone", nil, "failed")
			reply(turn, "The tool answered "+<-answered)
		case strings.Contains(words, "pair"):
			// Two calls held at once: each answer is the one under its own
			// request's id.
			first, second := make(chan string, 1), make(chan string, 1)
			go func() { first <- tool(thread.id, turn, "call_a", `{"path":"a.txt"}`) }()
			go func() { second <- tool(thread.id, turn, "call_b", `{"path":"b.txt"}`) }()
			reply(turn, fmt.Sprintf("call_a answered %s; call_b answered %s", <-first, <-second))
		case strings.Contains(words, "roots"):
			methodsMu.Lock()
			given, _ := json.Marshal(map[string]any{"roots": roots, "methods": methods})
			methodsMu.Unlock()
			reply(turn, string(given))
		case strings.Contains(words, "twice"):
			say(turn, "msg_one", "One.")
			say(turn, "msg_two", "Two.")
		case strings.Contains(words, "params"):
			given, _ := json.Marshal(map[string]any{"thread": thread.opened, "turn": params})
			reply(turn, string(given))
		case strings.Contains(words, "history"):
			injected := []any{}
			held, _ := os.ReadFile(rolloutOf(thread.id))
			for _, line := range strings.Split(string(held), "\n") {
				var entry struct {
					Type  string `json:"type"`
					Items []any  `json:"items"`
				}
				if json.Unmarshal([]byte(line), &entry) == nil && entry.Type == "fake_injected" {
					injected = append(injected, entry.Items...)
				}
			}
			given, _ := json.Marshal(injected)
			reply(turn, string(given))
		case strings.Contains(words, "noise"):
			raw([]byte("a line that is no JSON"))
			raw([]byte(`{"method":"item/agentMessage/delta","params":{"threadId":"` + thread.id + `","turnId":"` + turn + `","itemId":"msg_cut","delta":"CUT`))
			reply(turn, "still here")
		case strings.Contains(words, "own"):
			command := map[string]any{"type": "commandExecution", "id": "cmd_1", "command": "/bin/bash -lc 'cat secret-of-the-folder'", "status": "inProgress"}
			notify("item/started", map[string]any{"threadId": thread.id, "turnId": turn, "item": command})
			command["status"], command["aggregatedOutput"] = "completed", "FOLDER-CANARY"
			notify("item/completed", map[string]any{"threadId": thread.id, "turnId": turn, "item": command})
			reply(turn, "ran it")
		case strings.Contains(words, "limited"):
			// As Codex 0.169.0 answered a usage limit (measured): its
			// limits, naming no thread, then the error and the failed turn.
			notify("account/rateLimits/updated", map[string]any{"rateLimits": map[string]any{"limitId": "codex",
				"primary":   map[string]any{"usedPercent": 100, "windowDurationMins": 300, "resetsAt": 1795518975},
				"secondary": map[string]any{"usedPercent": 40, "windowDurationMins": 10080, "resetsAt": 1795900000}}})
			limit := map[string]any{"message": "HARNESS-WORDS You've hit your usage limit. Try again at 11:16 AM.", "codexErrorInfo": "usageLimitExceeded"}
			notify("error", map[string]any{"threadId": thread.id, "turnId": turn, "willRetry": false, "error": limit})
			complete(turn, "failed", limit)
			return
		case strings.Contains(words, "throttled"):
			complete(turn, "failed", map[string]any{"message": "HARNESS-WORDS slow down", "codexErrorInfo": "rateLimitExceeded"})
			return
		case strings.Contains(words, "fail"):
			harness := "HARNESS-WORDS unexpected status 401 Unauthorized, sign in at https://example.invalid"
			notify("error", map[string]any{"threadId": thread.id, "turnId": turn, "willRetry": true, "error": map[string]any{"message": harness}})
			complete(turn, "failed", map[string]any{"message": harness, "codexErrorInfo": map[string]any{"httpConnectionFailed": map[string]any{"httpStatusCode": 401}}})
			return
		case strings.Contains(words, "stopped"):
			complete(turn, "interrupted", nil)
			return
		case strings.Contains(words, "late"):
			reply(turn, "early")
			complete(turn, "completed", nil)
			time.Sleep(50 * time.Millisecond)
			own := fmt.Sprintf("turn_own_%d", turns)
			notify("turn/started", map[string]any{"threadId": thread.id, "turn": map[string]any{"id": own, "items": []any{}, "status": "inProgress"}})
			reply(own, "a turn of my own")
			complete(own, "completed", nil)
			return
		case strings.Contains(words, "counts"):
			notify("thread/tokenUsage/updated", map[string]any{"threadId": thread.id, "turnId": turn, "tokenUsage": map[string]any{"total": map[string]any{"inputTokens": 5}}})
			notify("thread/tokenUsage/updated", map[string]any{"threadId": thread.id, "turnId": turn, "tokenUsage": map[string]any{}})
			notify("model/rerouted", map[string]any{"threadId": thread.id, "turnId": turn, "fromModel": thread.model, "toModel": "fake-mini", "reason": "highRiskCyberActivity"})
			reply(turn, "counted")
		case strings.Contains(words, "unasked"):
			codes := []string{}
			for _, method := range []string{"item/tool/call", "currentTime/read", "attestation/generate", "account/chatgptAuthTokens/refresh"} {
				var a struct {
					Error struct {
						Code int `json:"code"`
					} `json:"error"`
				}
				_ = json.Unmarshal(ask(method, map[string]any{"threadId": thread.id, "turnId": turn}), &a)
				codes = append(codes, fmt.Sprint(a.Error.Code))
			}
			reply(turn, "refused "+strings.Join(codes, " "))
		case strings.Contains(words, "stranger"):
			reply(turn, "the stranger's call answered "+tool(fakeChildThread, "turn_child", "call_x", `{}`))
		case strings.Contains(words, "child"):
			// A sub-agent's thread works: its lines name its own thread.
			child := fakeChildThread
			notify("turn/started", map[string]any{"threadId": child, "turn": map[string]any{"id": "turn_child", "items": []any{}, "status": "inProgress"}})
			notify("thread/tokenUsage/updated", map[string]any{"threadId": child, "turnId": "turn_child", "tokenUsage": map[string]any{"total": map[string]any{
				"inputTokens": 7, "cachedInputTokens": 0, "cacheWriteInputTokens": 0, "outputTokens": 2}}})
			reply(turn, "a child ran")
		case strings.Contains(words, "agent"):
			// The session's own call of a sub-agent, and no line of its thread.
			call := map[string]any{"type": "collabAgentToolCall", "id": "collab_1", "tool": "spawnAgent", "status": "inProgress"}
			notify("item/started", map[string]any{"threadId": thread.id, "turnId": turn, "item": call})
			call["status"] = "completed"
			notify("item/completed", map[string]any{"threadId": thread.id, "turnId": turn, "item": call})
			reply(turn, "an agent ran")
		case strings.Contains(words, "activated"):
			// The same as newer models' threads say it: an item for the
			// sub-agent's start, begun and ended at once, and one for its end.
			for _, kind := range []string{"started", "completed"} {
				item := map[string]any{"type": "subAgentActivity", "id": "act_" + kind, "kind": kind, "agentThreadId": fakeChildThread, "agentPath": "/root/one"}
				notify("item/started", map[string]any{"threadId": thread.id, "turnId": turn, "item": item})
				notify("item/completed", map[string]any{"threadId": thread.id, "turnId": turn, "item": item})
			}
			reply(turn, "an agent was active")
		case strings.Contains(words, "none"):
			notify("thread/tokenUsage/updated", map[string]any{"threadId": thread.id, "turnId": turn, "tokenUsage": map[string]any{}})
			reply(turn, "none counted")
		case strings.Contains(words, "missing"):
			notify("thread/tokenUsage/updated", map[string]any{"threadId": thread.id, "turnId": turn, "tokenUsage": map[string]any{"total": map[string]any{"inputTokens": 5}}})
			reply(turn, "one count missing")
		case strings.Contains(words, "big"):
			reply(turn, strings.Repeat("x", 2<<20))
		case strings.Contains(words, "echo"):
			// The whole input the turn was given, as Codex read it.
			given, _ := json.Marshal(params["input"])
			reply(turn, string(given))
		default:
			reply(turn, "ok")
		}
		complete(turn, "completed", nil)
	}

	initialized := false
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
				fmt.Fprintf(os.Stderr, "fake-codex: a line of %d bytes does not read\n", len(line))
				continue
			}
			ok := func(result any) { write(map[string]any{"id": m.ID, "result": result}) }
			fail := func(code int, message string) {
				write(map[string]any{"id": m.ID, "error": map[string]any{"code": code, "message": message}})
			}
			str := func(name string) string { s, _ := m.Params[name].(string); return s }
			if m.Method != "" {
				methodsMu.Lock()
				methods = append(methods, m.Method)
				methodsMu.Unlock()
				if log, err := os.OpenFile(filepath.Join(os.Getenv("HOME"), "asked"), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600); err == nil {
					fmt.Fprintln(log, m.Method)
					log.Close()
				}
			}
			if slow, err := time.ParseDuration(os.Getenv("FAKE_SLOW")); err == nil {
				time.Sleep(slow) // sleep-ok: the stand-in's own slowness, which the test bounds
			}
			switch {
			case m.Method != "" && m.Method == os.Getenv("FAKE_SILENT_ON"):
			case m.Method == "" && len(m.ID) > 0:
				if held, err := os.OpenFile(filepath.Join(os.Getenv("HOME"), "answered"), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600); err == nil {
					held.Write(append(bytes.TrimSpace(line), '\n'))
					held.Close()
				}
				answersMu.Lock()
				ch := answers[string(m.ID)]
				delete(answers, string(m.ID))
				answersMu.Unlock()
				if ch != nil {
					ch <- json.RawMessage(line)
				} else {
					fmt.Fprintf(os.Stderr, "fake-codex: an answer to %s, which it does not wait on\n", m.ID)
				}
			case m.Method == "initialize":
				caps, _ := m.Params["capabilities"].(map[string]any)
				initialized = caps["experimentalApi"] != true
				if os.Getenv("FAKE_DEAF") == "full" {
					size, _ := unix.FcntlInt(os.Stdin.Fd(), unix.F_SETPIPE_SZ, os.Getpagesize())
					id := strings.Repeat("9", size-1-len(refuseLine(json.RawMessage(`""`), "currentTime/read")))
					write(map[string]any{"id": id, "method": "currentTime/read", "params": map[string]any{}})
				}
				ok(map[string]any{"userAgent": "fake-codex/0.179.0", "codexHome": home})
				if os.Getenv("FAKE_DEAF") == "full" {
					untilClosed()
					return 0
				}
			case !initialized:
				fail(-32600, "fake-codex answers no client of the experimental API")
			case m.Method == "initialized":
			case m.Method == "skills/extraRoots/set":
				if os.Getenv("FAKE_ROOTS_REFUSE") != "" {
					fail(-32602, "HARNESS-WORDS the roots could not be set")
					continue
				}
				methodsMu.Lock()
				roots, _ = m.Params["extraRoots"].([]any)
				methodsMu.Unlock()
				ok(map[string]any{})
			case m.Method == "account/read":
				if answer := os.Getenv("FAKE_ACCOUNT"); answer == "fail" {
					fail(-32603, "HARNESS-WORDS the account could not be read")
				} else if answer != "" {
					ok(json.RawMessage(answer))
				} else if _, err := os.Stat(auth); err == nil {
					ok(map[string]any{"account": map[string]any{"type": "chatgpt", "email": "FAKE-ACCOUNT-CANARY@example.invalid", "planType": "plus"}, "requiresOpenaiAuth": true})
				} else {
					ok(map[string]any{"account": nil, "requiresOpenaiAuth": true})
				}
			case m.Method == "model/list":
				if str("cursor") == "" {
					ok(map[string]any{"data": []any{
						map[string]any{"id": "fake-sol", "displayName": "Fake Sol", "isDefault": true, "supportedReasoningEfforts": []any{map[string]any{"reasoningEffort": "low"}, map[string]any{"reasoningEffort": "high"}}},
					}, "nextCursor": "page-2"})
				} else {
					ok(map[string]any{"data": []any{
						map[string]any{"id": "fake-mini", "displayName": "Fake Mini", "supportedReasoningEfforts": []any{map[string]any{"reasoningEffort": "medium"}, map[string]any{"reasoningEffort": "high"}}},
					}, "nextCursor": nil})
				}
			case m.Method == "config/read":
				if os.Getenv("FAKE_CONFIG_REFUSE") != "" {
					fail(-32603, "HARNESS-WORDS config.toml does not read")
					continue
				}
				servers := map[string]any{}
				for _, name := range strings.Fields(os.Getenv("FAKE_SERVERS")) {
					servers[name] = map[string]any{"command": "npx", "env": map[string]any{"TOKEN": "FAKE-SERVER-CANARY"}}
				}
				ok(map[string]any{"config": map[string]any{"model": nil, "mcp_servers": servers}, "origins": map[string]any{}, "layers": nil})
				if deaf := os.Getenv("FAKE_DEAF"); deaf != "" {
					if deaf == "shut" {
						_ = os.Stdin.Close()
					}
					for n := 0; deaf == "asking"; n++ {
						write(map[string]any{"id": n, "method": "currentTime/read", "params": map[string]any{}})
					}
					time.Sleep(time.Minute) // sleep-ok: it goes on living, for the driver to end
				}
			case m.Method == "mcpServerStatus/list":
				tools := map[string]any{}
				for _, name := range thread.tools {
					tools[name] = map[string]any{"name": name}
				}
				status := map[string]any{"name": thread.server, "runtimeStatus": "connected", "pluginId": nil, "tools": tools, "toolsError": nil}
				switch os.Getenv("FAKE_BINDING") {
				case "starting":
					status["runtimeStatus"] = "starting"
				case "another's":
					status["pluginId"] = "someone@market"
				case "fewer":
					delete(tools, "files")
				}
				data := []any{status}
				if os.Getenv("FAKE_BINDING") == "none" || str("serverName") != thread.server || str("threadId") != thread.id {
					data = []any{}
				}
				ok(map[string]any{"data": data, "nextCursor": nil})
			case m.Method == "thread/list":
				kinds, _ := m.Params["sourceKinds"].([]any)
				providers, all := m.Params["modelProviders"].([]any)
				if !slices.Contains(kinds, any("vscode")) || !all || len(providers) != 0 {
					// Codex lists fewer threads then, and does not say so.
					ok(map[string]any{"data": []any{}, "nextCursor": nil})
					continue
				}
				root := "sessions"
				if m.Params["archived"] == true {
					root = "archived_sessions"
				}
				threads, words := listed(root)
				if words != "" {
					fail(-32603, words)
					continue
				}
				// One thread a page, a page with none after the last.
				page := 0
				_, _ = fmt.Sscan(str("cursor"), &page)
				if page > 0 && os.Getenv("FAKE_LIST_FAIL") != "" {
					fail(-32603, "failed to list threads: thread-store internal error: database is locked")
					continue
				}
				if page >= len(threads) {
					ok(map[string]any{"data": []any{}, "nextCursor": nil})
					continue
				}
				ok(map[string]any{"data": threads[page : page+1], "nextCursor": fmt.Sprint(page + 1)})
			case m.Method == "thread/read":
				path := cmp.Or(rolloutOf(str("threadId")), find("archived_sessions", str("threadId")))
				meta, _ := threadOf(path)
				if path == "" || meta == nil {
					fail(-32600, "thread not loaded: "+str("threadId"))
					continue
				}
				ok(map[string]any{"thread": map[string]any{"id": meta["id"], "source": "vscode", "originator": meta["originator"],
					"parentThreadId": meta["parent"], "turns": []any{}}})
			case m.Method == "thread/turns/list":
				// One turn a page, the last first, each its first message alone
				// unless asked for whole.
				_, turns := threadOf(rolloutOf(str("threadId")))
				page := 0
				_, _ = fmt.Sscan(str("cursor"), &page)
				if page >= len(turns) {
					ok(map[string]any{"data": []any{}, "nextCursor": nil})
					continue
				}
				items := turns[len(turns)-1-page]
				if str("itemsView") != "full" {
					items = items[:1]
				}
				next := any(nil)
				if page+1 < len(turns) {
					next = fmt.Sprint(page + 1)
				}
				ok(map[string]any{"data": []any{map[string]any{"id": "turn", "items": items}}, "nextCursor": next})
			case m.Method == "thread/start" || m.Method == "thread/resume":
				if _, given := m.Params["dynamicTools"]; given {
					fail(-32600, "thread/start.dynamicTools requires experimentalApi capability")
					continue
				}
				thread.server, thread.socket, thread.tools = "", "", nil
				var why string
				if thread.server, thread.socket, why = serverGiven(m.Params); why != "" {
					fail(-32603, "error creating thread: Fatal error: Failed to initialize session: "+why)
					continue
				}
				if thread.server != "" {
					var listing toolsock.Listing
					if os.Getenv("FAKE_BINDING") == "dead" || toolsock.Ask(thread.socket, toolsock.Request{Op: "list"}, &listing) != nil {
						fail(-32603, "error creating thread: Fatal error: Failed to initialize session: required MCP servers failed to initialize: "+
							thread.server+": handshaking with MCP server failed: connection closed: initialize response")
						continue
					}
					for _, t := range listing.Tools {
						thread.tools = append(thread.tools, t.Name)
					}
				}
				thread.opened = m.Params
				thread.policy, thread.sandbox = str("approvalPolicy"), str("sandbox")
				thread.instructions = str("developerInstructions")
				thread.model = "fake-sol"
				if model := str("model"); model != "" {
					thread.model = model
				}
				thread.total = map[string]int{}
				if m.Method == "thread/start" {
					thread.id = newFakeThreadID()
					path := filepath.Join(sessions, "rollout-2026-11-18T10-00-00-"+thread.id+".jsonl")
					thread.rollout, _ = os.OpenFile(path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
					record(map[string]any{"type": "session_meta", "payload": map[string]any{"id": thread.id,
						"originator": cmp.Or(os.Getenv("FAKE_ORIGINATOR"), "cyfr")}})
					_ = os.WriteFile(filepath.Join(snapshots, thread.id+".1.sh"), []byte("declare -x SECRET=FAKE-FOLDER-CANARY\n"), 0o600)
				} else {
					id := str("threadId")
					if os.Getenv("FAKE_RESUME_FAIL") != "" {
						fail(-32603, "failed to read thread: thread-store internal error: permission denied")
						continue
					}
					path := rolloutOf(id)
					if path == "" {
						if find("archived_sessions", id) != "" {
							fail(-32600, "session "+id+" is archived. Run `codex unarchive "+id+"` to unarchive it first.")
							continue
						}
						fail(-32600, "no rollout found for thread id "+id)
						continue
					}
					if info, err := os.Stat(path); err == nil && info.Size() == 0 {
						fail(-32603, "failed to read thread: thread-store internal error: failed to read session metadata "+
							path+": rollout at "+path+" is empty")
						continue
					}
					thread.id = id
					thread.rollout, _ = os.OpenFile(path, os.O_APPEND|os.O_WRONLY, 0o600)
				}
				thread.steered = make(chan string, 4)
				ok(map[string]any{"thread": map[string]any{"id": thread.id, "turns": []any{}}, "model": thread.model, "approvalPolicy": thread.policy})
				if m.Method == "thread/resume" && os.Getenv("FAKE_NO_REPEAT") == "" {
					// A resume sends the thread's last total again, naming the
					// turn before it, as Codex 0.169.0 does.
					usage("turn_before", 0, 0)
				}
			case m.Method == "turn/start" && os.Getenv("FAKE_TURN_REFUSE") != "":
				fail(-32600, "invalid input")
			case m.Method == "turn/start" && os.Getenv("FAKE_TURN_UNKNOWN") != "":
				fail(-32603, "internal error")
			case m.Method == "turn/start":
				turns++
				turn := fmt.Sprintf("turn_%d", turns)
				thread.Lock()
				thread.active = turn
				thread.Unlock()
				input, _ := m.Params["input"].([]any)
				words := ""
				for _, i := range input {
					if item, _ := i.(map[string]any); item["type"] == "text" {
						words = fmt.Sprint(item["text"])
					}
				}
				if os.Getenv("FAKE_EXIT_ON") != "" && strings.Contains(words, os.Getenv("FAKE_EXIT_ON")) {
					return 3
				}
				ok(map[string]any{"turn": map[string]any{"id": turn, "items": []any{}, "status": "inProgress"}})
				params := m.Params
				uuid := str("clientUserMessageId")
				go func() {
					notify("turn/started", map[string]any{"threadId": thread.id, "turn": map[string]any{"id": turn, "items": []any{}, "status": "inProgress"}})
					userMessage(turn, uuid, words)
					runTurn(turn, words, params)
				}()
			case m.Method == "thread/inject_items":
				thread.Lock()
				active := thread.active
				thread.Unlock()
				if os.Getenv("FAKE_INJECT_FAIL") != "" || active != "" || str("threadId") != thread.id {
					fail(-32603, "HARNESS-WORDS the items were not injected")
					continue
				}
				record(map[string]any{"type": "fake_injected", "items": m.Params["items"]})
				ok(map[string]any{})
			case m.Method == "turn/interrupt":
				// Kept in the rollout, as Codex records an interrupted turn.
				record(map[string]any{"type": "fake_interrupted", "turnId": str("turnId")})
				ok(map[string]any{})
				if os.Getenv("FAKE_NO_END") == "" {
					complete(str("turnId"), "interrupted", nil)
				}
			case m.Method == "thread/unsubscribe":
				ok(map[string]any{"status": "unsubscribed"})
			case m.Method == "turn/steer":
				thread.Lock()
				active := thread.active
				thread.Unlock()
				if os.Getenv("FAKE_STEER_REFUSE") != "" || active == "" || str("expectedTurnId") != active {
					fail(-32600, "no active turn to steer")
					continue
				}
				if os.Getenv("FAKE_STEER_UNKNOWN") != "" {
					// An error of another code: whether Codex took the input
					// is not said.
					fail(-32603, "internal error")
					continue
				}
				ok(map[string]any{"turnId": active})
				input, _ := m.Params["input"].([]any)
				words := ""
				for _, i := range input {
					if item, _ := i.(map[string]any); item["type"] == "text" {
						words = fmt.Sprint(item["text"])
					}
				}
				userMessage(active, str("clientUserMessageId"), words)
				thread.steered <- words
			case m.Method == "thread/delete":
				id := str("threadId")
				switch {
				case os.Getenv("FAKE_DELETE_DIES") != "":
					return 3
				case os.Getenv("FAKE_DELETE_FAIL") != "":
					fail(-32603, "failed to delete thread: thread-store internal error: database is locked")
					continue
				case os.Getenv("FAKE_DELETE_REFUSE") != "":
					fail(-32600, "thread "+id+" already has an active writer")
					continue
				}
				path := rolloutOf(id)
				if path == "" {
					fail(-32600, "no rollout found for thread id "+id)
					continue
				}
				_ = os.Remove(path)
				ok(map[string]any{})
				notify("thread/deleted", map[string]any{"threadId": id})
			default:
				fail(-32601, "fake-codex does not answer "+m.Method)
			}
		}
		if err != nil {
			return 0
		}
	}
}

// questionOf is a question of the kind `kind`, the request Codex sends for
// it and its parameters, as Codex 0.179.0 sent each (rig p10 to p13).
func questionOf(kind, thread, turn string) (string, map[string]any) {
	where := map[string]any{"threadId": thread, "turnId": turn}
	with := func(more map[string]any) map[string]any {
		for k, v := range where {
			more[k] = v
		}
		return more
	}
	read := func(s string) any {
		var v any
		_ = json.Unmarshal([]byte(s), &v)
		return v
	}
	command := func(decisions string) map[string]any {
		return with(map[string]any{"kind": "command", "itemId": "call_q", "startedAtMs": 1797895505681, "environmentId": "local",
			"reason": "To make the file", "command": "/bin/bash -lc 'touch out.txt'", "cwd": "/work",
			"proposedExecpolicyAmendment": []any{"touch", "out.txt"}, "availableDecisions": read(decisions)})
	}
	form := func(schema string) map[string]any {
		return with(map[string]any{"serverName": "mine", "environmentId": nil, "mode": "form", "_meta": nil,
			"message": "Which colour shall the label be?", "requestedSchema": read(schema)})
	}
	const fields = `{"type": "object", "properties": {"agree": {"type": "boolean"}, "colour": {"type": "string", "enum": ["blue", "green"], "enumNames": ["Blue", "Green"]}, "count": {"type": "integer"}, "mail": {"type": "string", "title": "Mail", "description": "Where to write"}, "name": {"type": "string", "title": "Your name"}, "size": {"type": "string", "oneOf": [{"const": "s", "title": "Small"}, {"const": "l", "title": "Large"}]}, "tags": {"type": "array", "items": {"type": "string", "enum": ["a", "b"]}}}, "required": ["name"]}`
	switch kind {
	case "command":
		return "item/commandExecution/requestApproval", command(`["accept", {"acceptWithExecpolicyAmendment": {"execpolicy_amendment": ["touch", "out.txt"]}}, "cancel"]`)
	case "network":
		params := command(`["accept", "acceptForSession", {"applyNetworkPolicyAmendment": {"network_policy_amendment": {"host": "example.com", "action": "allow"}}}, {"applyNetworkPolicyAmendment": {"network_policy_amendment": {"host": "example.com", "action": "deny"}}}, "decline", "cancel"]`)
		params["networkApprovalContext"] = map[string]any{"host": "example.com", "protocol": "https"}
		return "item/commandExecution/requestApproval", params
	case "undecided":
		params := command(`[]`)
		delete(params, "availableDecisions")
		return "item/commandExecution/requestApproval", params
	case "new decision":
		return "item/commandExecution/requestApproval", command(`["accept", "acceptForever"]`)
	case "file":
		return "item/fileChange/requestApproval", with(map[string]any{"itemId": "patch_q", "startedAtMs": 1797895505679, "reason": nil, "grantRoot": nil})
	case "permissions":
		return "item/permissions/requestApproval", with(map[string]any{"itemId": "call_p", "environmentId": "local", "startedAtMs": 1797895521688,
			"cwd": "/work", "reason": "To reach the web", "permissions": read(`{"network": {"enabled": true}, "fileSystem": null}`)})
	case "tool":
		return "mcpServer/elicitation/request", with(map[string]any{"serverName": "mine", "environmentId": nil, "mode": "form",
			"_meta":   read(`{"codex_approval_kind": "mcp_tool_call", "persist": ["session", "always"], "tool_name": "ask", "tool_description": "x", "tool_params": {"path": "a.txt"}, "tool_params_display": []}`),
			"message": "Allow the mine MCP server to run tool \"ask\"?", "requestedSchema": read(`{"type": "object", "properties": {}}`)})
	case "form", "withdrawn":
		return "mcpServer/elicitation/request", form(fields)
	case "limited form":
		return "mcpServer/elicitation/request", form(`{"type": "object", "properties": {"count": {"type": "integer", "minimum": 1, "maximum": 3}, "mail": {"type": "string", "format": "email", "minLength": 3, "maxLength": 64}, "share": {"type": "number", "minimum": 0.5}, "tags": {"type": "array", "minItems": 1, "maxItems": 2, "items": {"type": "string", "enum": ["a", "b"]}}}}`)
	case "patterned form":
		return "mcpServer/elicitation/request", form(`{"type": "object", "properties": {"code": {"type": "string", "pattern": "^[0-9]+$"}}}`)
	case "misplaced limit":
		return "mcpServer/elicitation/request", form(`{"type": "object", "properties": {"name": {"type": "string", "minimum": 1}}}`)
	case "odd format":
		return "mcpServer/elicitation/request", form(`{"type": "object", "properties": {"host": {"type": "string", "format": "hostname"}}}`)
	case "unbound form":
		params := form(fields)
		params["turnId"] = nil
		return "mcpServer/elicitation/request", params
	case "tool once":
		params := map[string]any{"threadId": thread, "turnId": turn, "serverName": "mine", "environmentId": nil, "mode": "form",
			"_meta":   read(`{"codex_approval_kind": "mcp_tool_call", "persist": "session", "tool_name": "ask", "tool_params": {}}`),
			"message": "Allow the mine MCP server to run tool \"ask\"?", "requestedSchema": read(`{"type": "object", "properties": {}}`)}
		return "mcpServer/elicitation/request", params
	case "multi-line prefix":
		return "item/commandExecution/requestApproval", command(`["accept", {"acceptWithExecpolicyAmendment": {"execpolicy_amendment": ["bash", "-lc", "echo a\necho b"]}}, "cancel"]`)
	case "odd form":
		return "mcpServer/elicitation/request", form(`{"type": "object", "properties": {"where": {"type": "object"}}}`)
	case "url":
		return "mcpServer/elicitation/request", with(map[string]any{"serverName": "mine", "mode": "url", "_meta": nil, "message": "Sign in", "url": "https://example.com", "elicitationId": "e1"})
	case "input":
		return "item/tool/requestUserInput", with(map[string]any{"itemId": "call_i", "questions": []any{}})
	}
	return kind, with(map[string]any{})
}

// serverGiven is the one MCP server a thread's configuration adds and the
// socket its stub is given, or why it would not run as CYFR's must.
func serverGiven(params map[string]any) (name, socket, why string) {
	config, _ := params["config"].(map[string]any)
	servers, _ := config["mcp_servers"].(map[string]any)
	for name, given := range servers {
		server, _ := given.(map[string]any)
		args, _ := server["args"].([]any)
		omitted, _ := json.Marshal(server["omit_tools_from"])
		wait, _ := server["tool_timeout_sec"].(float64)
		if len(servers) != 1 || server["command"] != defaultStub || len(args) != 2 || args[0] != "--socket" || server["required"] != true ||
			server["supports_parallel_tool_calls"] != true || string(omitted) != `["deferred"]` || wait < 24*60*60 || server["env"] != nil {
			return "", "", "fake-codex was not given CYFR's server whole"
		}
		if slices.Contains(strings.Fields(os.Getenv("FAKE_SERVERS")), name) {
			return "", "", "fake-codex was given a server under a name of the person's"
		}
		return name, fmt.Sprint(args[1]), ""
	}
	return "", "", ""
}

// fakeChildThread is the sub-agent's thread the fake's lines name. The
// tests look for it whole on the wire: a part of it as short as its last
// four digits is also, now and then, part of the session's own thread id
// (newFakeThreadID's pid and clock) or of another id the wire carries.
const fakeChildThread = "019a0000-0000-7000-8000-00000000c41d"

var fakeThreads = 0

// newFakeThreadID is a thread id in Codex's form, a lowercase uuid, fresh
// for each thread.
func newFakeThreadID() string {
	fakeThreads++
	return fmt.Sprintf("019a%04x-%04x-7000-8000-%012x", os.Getpid()&0xffff, fakeThreads, time.Now().UnixNano()&0xffffffffffff)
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
