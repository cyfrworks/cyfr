// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Command cyfr-stub is the MCP stdio server through which a harness that
// CYFR drives sees CYFR's tools. It runs nothing itself: CYFR runs every
// call through its gate, and the stub answers what CYFR answered.
//
//	cyfr-stub --socket <name>
//
// The tools are the brain driver's, asked of its socket, the Unix socket at
// the path <name> (production passes the toolsock package's Name). Each
// `tools/list` asks the socket for its list, the wire's own tools, and
// answers them in MCP's form; a `tools/call` passes the call's
// name and arguments whole to the socket, and answers its result as text
// content, with `isError` when the result is an error. The socket answers a
// call once CYFR has, with no clock, so each call is answered in its own
// goroutine and calls overlap. A socket the stub cannot reach is answered
// as an error naming that CYFR's tools are not reachable.
//
// The stub speaks newline-delimited JSON-RPC 2.0 on standard
// input and output, writes nothing else to its output, and exits when its
// input closes and every call it holds is answered.
package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"sync"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// maxLineBytes bounds one message from the harness: a call's whole input,
// and room beyond.
const maxLineBytes = 16 << 20

// unreachable answers a request in socket mode when the driver's socket
// cannot be reached: the words the model reads.
const unreachable = "CYFR's tools are not reachable from this session right now, so CYFR has no answer to this request."

// tool is one tool as `tools/list` answers it, in MCP's form.
type tool struct {
	Name        string          `json:"name"`
	Description string          `json:"description,omitempty"`
	InputSchema json.RawMessage `json:"inputSchema"`
}

// listed is a tool in the brain wire's own form as `tools/list` answers
// it: the stub is the one place a tool takes MCP's form.
func listed(t brainwire.Tool) tool {
	return tool{Name: t.Name, Description: t.Description, InputSchema: t.Parameters}
}

func main() {
	if len(os.Args) != 3 || os.Args[1] != "--socket" || os.Args[2] == "" {
		fmt.Fprintln(os.Stderr, "cyfr-stub: usage: cyfr-stub --socket NAME")
		os.Exit(2)
	}
	if err := serve(os.Stdin, os.Stdout, socket(os.Args[2])); err != nil {
		fmt.Fprintln(os.Stderr, "cyfr-stub:", err)
		os.Exit(1)
	}
}

// request is one JSON-RPC message from the harness: a request when it has
// an id, a notification otherwise.
type request struct {
	ID     json.RawMessage `json:"id"`
	Method string          `json:"method"`
	Params json.RawMessage `json:"params"`
}

type rpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

type response struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Result  any             `json:"result,omitempty"`
	Error   *rpcError       `json:"error,omitempty"`
}

type content struct {
	Type string `json:"type"`
	Text string `json:"text"`
}

type callResult struct {
	Content []content `json:"content"`
	IsError bool      `json:"isError,omitempty"`
}

// serve answers the harness's messages from in on out from the driver's
// socket until in closes and every call in flight is answered.
func serve(in io.Reader, out io.Writer, src socket) error {
	scanner := bufio.NewScanner(in)
	scanner.Buffer(make([]byte, 64<<10), maxLineBytes)
	writer := &replies{w: bufio.NewWriter(out)}
	var calls sync.WaitGroup
	for scanner.Scan() {
		line := scanner.Bytes()
		if len(line) == 0 {
			continue
		}
		var req request
		if err := json.Unmarshal(line, &req); err != nil {
			if err := writer.write(response{JSONRPC: "2.0", ID: json.RawMessage("null"), Error: &rpcError{Code: -32700, Message: "parse error"}}); err != nil {
				return err
			}
			continue
		}
		if len(req.ID) == 0 || string(req.ID) == "null" {
			continue
		}
		// req's members are copies, not views of the scanner's buffer,
		// so a call's goroutine may outlive this line.
		if req.Method == "tools/call" {
			calls.Add(1)
			go func() {
				defer calls.Done()
				_ = writer.write(respond(req, src))
			}()
			continue
		}
		if err := writer.write(respond(req, src)); err != nil {
			return err
		}
	}
	if err := scanner.Err(); err != nil {
		if errors.Is(err, bufio.ErrTooLong) {
			return fmt.Errorf("a message past %d bytes", maxLineBytes)
		}
		return err
	}
	calls.Wait()
	return writer.failed()
}

// replies writes one response a line, one at a time, keeping the first
// error: every later write fails with it.
type replies struct {
	mu  sync.Mutex
	w   *bufio.Writer
	err error
}

func (r *replies) write(reply response) error {
	encoded, err := json.Marshal(reply)
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.err != nil {
		return r.err
	}
	if err == nil {
		_, err = r.w.Write(append(encoded, '\n'))
	}
	if err == nil {
		err = r.w.Flush()
	}
	r.err = err
	return err
}

func (r *replies) failed() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.err
}

// respond is the response to one request.
func respond(req request, src socket) response {
	reply := response{JSONRPC: "2.0", ID: req.ID}
	switch req.Method {
	case "initialize":
		reply.Result = initialized(req.Params)
	case "ping":
		reply.Result = struct{}{}
	case "tools/list":
		reply.Result, reply.Error = src.list()
	case "tools/call":
		result, err := src.call(req.Params)
		if err != nil {
			reply.Error = err
		} else {
			reply.Result = result
		}
	default:
		reply.Error = &rpcError{Code: -32601, Message: "method not found"}
	}
	return reply
}

// initialized answers `initialize` in the protocol version the harness
// asked for: the stub uses nothing any version changed.
func initialized(params json.RawMessage) any {
	var asked struct {
		ProtocolVersion string `json:"protocolVersion"`
	}
	_ = json.Unmarshal(params, &asked)
	version := asked.ProtocolVersion
	if version == "" {
		version = "2025-06-18"
	}
	return map[string]any{
		"protocolVersion": version,
		"capabilities":    map[string]any{"tools": map[string]any{}},
		"serverInfo":      map[string]any{"name": "cyfr", "version": "1"},
	}
}
