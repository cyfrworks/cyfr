// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package mcp

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"sync/atomic"
	"time"

	"github.com/cyfr/codex/internal/refusal"
	"github.com/cyfr/codex/internal/version"
)

const protocolVersion = "2026-07-28"

// ErrAuthRequired is returned when the caller presented no usable credential.
var ErrAuthRequired = fmt.Errorf("authentication required")

// UnreachableError is a request that reached no CYFR at Address: nothing
// answered there, so nothing was done.
type UnreachableError struct {
	Address string
	Err     error
}

func (e *UnreachableError) Error() string {
	return "CYFR could not be reached at " + e.Address + " (" + e.Cause() + ")"
}

// Cause is why nothing answered, in the transport's own words without the
// request it was for: a refused connection, a name that does not resolve,
// a certificate refused, a timeout.
func (e *UnreachableError) Cause() string {
	var request *url.Error
	if errors.As(e.Err, &request) {
		return request.Err.Error()
	}
	return e.Err.Error()
}

func (e *UnreachableError) Unwrap() error { return e.Err }

// ConfirmationIDKey is the request metadata key a tools/call repeats a
// sensitive change under. Its value is the secret id the
// confirmation_required signal answered: it rides `params._meta`, which no
// call log row records, and never the tool's arguments.
const ConfirmationIDKey = "cyfr/confirmationId"

// ConfirmationWithdrawKey is the request metadata key that, true beside
// ConfirmationIDKey, makes a tools/call withdraw the request that secret
// names rather than repeat it: the asker leaving its wait.
const ConfirmationWithdrawKey = "cyfr/confirmationWithdraw"

// RefusalClassKey is the result metadata key a CYFR's tool error carries
// its refusal's class under (Prima.MCP.Protocol's meta_refusal_class_key).
const RefusalClassKey = "cyfr/refusalClass"

// ExecutionIDKey is the result metadata key a CYFR's tool error carries the
// id of the run that broke under (Prima.MCP.Protocol's
// meta_execution_id_key).
const ExecutionIDKey = "cyfr/executionId"

// The JSON-RPC codes a withdrawal is answered with: the cancelled refusal
// when the request was withdrawn now, and the confirmation not found when
// nothing of this caller's was waiting under its secret.
const (
	codeConflict      = -33101
	codeInvalidParams = -32602
)

// Withdrawal is what withdrawing a pending confirmation found.
type Withdrawal int

const (
	// Withdrawn is a request that waited and was cancelled now.
	Withdrawn Withdrawal = iota + 1
	// NotWaiting is a request that no longer waited: ended, expired or
	// gone, so no cancel was made.
	NotWaiting
)

// ConfirmFunc is asked, each time a tool call is answered
// confirmation_required, whether to repeat the call. `pending` is that
// answer; `again` is true when it answered a repeat with the same id, so the
// confirmation is still waiting. Returning nil repeats the same call once
// under the pending id; returning an error ends the wait, and the call
// answers that error.
type ConfirmFunc func(ctx context.Context, pending *ConfirmationError, again bool) error

// DestroyFunc stands around every tool call, named and with its encoded
// arguments, the very ones call sends: it runs call, or answers an error
// and runs nothing. call is the whole exchange, a confirmation's wait and
// repeat included. shown is the value a person reads for the argument
// that names what goes, "" for that argument's own value
// (CallToolShowing).
type DestroyFunc func(ctx context.Context, name string, args json.RawMessage, shown string, call func() (map[string]any, error)) (map[string]any, error)

// Client is a JSON-RPC 2.0 MCP client over HTTP.
type Client struct {
	BaseURL string
	// APIKey is the key every request presents as its bearer, "" for none.
	APIKey string

	// Confirm, when set, is how a tool call answered confirmation_required
	// waits for the person and repeats. Every tool call goes through it, so
	// no command repeats a change itself. Nil answers the signal as an error.
	Confirm ConfirmFunc

	// Destroy, when set, stands around every tool call, so a call of an
	// operation that declares what it destroys is asked about the same way
	// whichever command makes it. Nil runs every call.
	Destroy DestroyFunc

	// Refused, when set, answers every request, and none is sent: BaseURL
	// is known to serve no CYFR.
	Refused error

	httpClient *http.Client
	nextID     atomic.Int64
}

// NewClient creates a new MCP client for the given base URL.
func NewClient(baseURL string) *Client {
	return &Client{
		BaseURL: baseURL,
		httpClient: &http.Client{
			// A hung server must never hang the CLI (or a script driving it)
			// indefinitely. The bound covers the whole exchange including a
			// progress stream; the server brutal-kills a tool call at five
			// minutes, so ten leaves room for the stream to drain. Per-call
			// deadlines travel in the request context.
			Timeout: 10 * time.Minute,
			// Never follow an HTTPS->HTTP downgrade (it would leak the API key
			// over plaintext), and cap redirect chains so a misbehaving
			// or hostile server can't bounce us indefinitely.
			CheckRedirect: func(req *http.Request, via []*http.Request) error {
				if len(via) > 0 && via[0].URL.Scheme == "https" && req.URL.Scheme != "https" {
					return fmt.Errorf("refusing to follow HTTPS->%s redirect to %s", req.URL.Scheme, req.URL.Host)
				}
				if len(via) >= 5 {
					return fmt.Errorf("stopped after 5 redirects")
				}
				return nil
			},
		},
	}
}

// setCredential attaches the caller's API key to a request.
//
// The key travels in Authorization on every request rather than in a
// protocol session header: the server resolves it per request, so a revoked
// key stops working immediately and there is no server-side session state to
// establish, carry or expire.
func (c *Client) setCredential(req *http.Request) {
	if c.APIKey != "" {
		req.Header.Set("Authorization", "Bearer "+c.APIKey)
	}
}

// routingHeaders mirrors body fields into the headers the protocol requires, so
// an intermediary can route and authorize without parsing the body. The server
// refuses a header that disagrees with the body, so they are derived from it
// rather than tracked separately.
func routingHeaders(req *http.Request, method string, params any) {
	req.Header.Set("Mcp-Method", method)

	if name, ok := namedSubject(method, params); ok {
		req.Header.Set("Mcp-Name", encodeHeaderValue(name))
	}
}

// namedSubject is the value Mcp-Name must carry, and false when the method
// names no subject. An empty subject is still one: the server requires the
// header for it, encoded. These are Prima.MCP.Protocol.named_subject/1's
// methods, tests/fixtures/mcp_wire.json's named_subject cases.
func namedSubject(method string, params any) (string, bool) {
	m, ok := params.(map[string]any)
	if !ok {
		return "", false
	}

	switch method {
	case "tools/call", "prompts/get":
		name, ok := m["name"].(string)
		return name, ok
	case "resources/read":
		uri, ok := m["uri"].(string)
		return uri, ok
	}
	return "", false
}

// encodeHeaderValue applies the specification's Base64 sentinel when a value
// cannot travel as a plain header: outside visible ASCII, padded with
// whitespace, or already looking like the sentinel.
func encodeHeaderValue(v string) string {
	safe := v != "" &&
		v == strings.TrimSpace(v) &&
		!strings.HasPrefix(v, "=?base64?")

	if safe {
		for _, r := range v {
			if r < 0x20 || r > 0x7E {
				safe = false
				break
			}
		}
	}

	if safe {
		return v
	}
	return "=?base64?" + base64.StdEncoding.EncodeToString([]byte(v)) + "?="
}

// withMeta attaches the per-request metadata the protocol requires.
//
// There is no handshake, so every request declares its own protocol version,
// client identity and capabilities. Params may be a struct or a map, so it is
// round-tripped through JSON to get a map to add `_meta` to, its numbers kept
// as written (UseNumber), so an integer past 2^53 is sent exactly. A repeat of a
// sensitive change also carries the confirmation's secret id under
// ConfirmationIDKey; every other request carries none.
func withMeta(params any, progressToken, confirmationID string, withdraw bool) map[string]any {
	m := map[string]any{}
	if params != nil {
		if b, err := json.Marshal(params); err == nil {
			dec := json.NewDecoder(bytes.NewReader(b))
			dec.UseNumber()
			_ = dec.Decode(&m)
		}
	}
	meta := map[string]any{
		"io.modelcontextprotocol/protocolVersion": protocolVersion,
		"io.modelcontextprotocol/clientInfo": map[string]any{
			"name": "cyfr",
			// Announce the build version injected through ldflags.
			"version": version.Version,
		},
		"io.modelcontextprotocol/clientCapabilities": map[string]any{},
	}
	// Opting in is what makes the server answer with a stream instead of a
	// single object, so it is only sent when the caller can consume one.
	if progressToken != "" {
		meta["progressToken"] = progressToken
	}
	if confirmationID != "" {
		meta[ConfirmationIDKey] = confirmationID
		if withdraw {
			meta[ConfirmationWithdrawKey] = true
		}
	}
	m["_meta"] = meta
	return m
}

// CallTool invokes an MCP tool and returns the raw result.
func (c *Client) CallTool(ctx context.Context, name string, args any) (map[string]any, error) {
	return c.CallToolWithProgress(ctx, name, args, nil)
}

// CallToolWithProgress invokes a tool and reports progress as it arrives.
//
// Progress travels on this request's own response stream. There is no separate
// stream to open and no id to correlate by hand: passing a handler is what opts
// in, and every notification on the stream belongs to this call.
//
// A call answered confirmation_required waits on c.Confirm and repeats under
// the signal's id (repeatConfirmed), so every command meets a fresh
// confirmation the same way.
func (c *Client) CallToolWithProgress(ctx context.Context, name string, args any, onProgress ProgressFunc) (map[string]any, error) {
	return c.call(ctx, name, args, "", onProgress)
}

// CallToolShowing invokes a tool with args, as CallTool does, while
// c.Destroy shows the person shown for the argument that names what goes:
// the name they gave, where args carry the id read for it, so a thing made
// since under the name is left. It is one call: what is asked about is
// what is sent, but for the value a person reads.
func (c *Client) CallToolShowing(ctx context.Context, name string, args any, shown string) (map[string]any, error) {
	return c.call(ctx, name, args, shown, nil)
}

func (c *Client) call(ctx context.Context, name string, args any, shown string, onProgress ProgressFunc) (map[string]any, error) {
	encoded, err := encodeArguments(args)
	if err != nil {
		return nil, err
	}

	call := func() (map[string]any, error) {
		result, err := c.callTool(ctx, name, encoded, onProgress, "")
		return c.repeatConfirmed(ctx, name, encoded, onProgress, result, err)
	}
	if c.Destroy == nil {
		return call()
	}
	return c.Destroy(ctx, name, encoded, shown, call)
}

// repeatConfirmed waits for the person and repeats a call answered
// confirmation_required, under the id the answer carries, held here in memory
// alone. Each repeat is the same call, once per time c.Confirm answers nil. A
// repeat answered with the same id is still waiting (the home answers a repeat
// before the proof so, and opens nothing), so c.Confirm is asked again; any
// other answer, a new id included, ends the wait as that answer.
func (c *Client) repeatConfirmed(ctx context.Context, name string, encoded json.RawMessage, onProgress ProgressFunc, result map[string]any, err error) (map[string]any, error) {
	if c.Confirm == nil {
		return result, err
	}

	pending, id := pendingConfirmation(err)
	if pending == nil {
		return result, err
	}

	again := false
	for {
		pending.withdraw = c.withdrawer(name, encoded, id)
		if waitErr := c.Confirm(ctx, pending, again); waitErr != nil {
			return nil, waitErr
		}

		result, err = c.callTool(ctx, name, encoded, onProgress, id)

		next, nextID := pendingConfirmation(err)
		if next == nil || nextID != id {
			return result, err
		}
		pending, again = next, true
	}
}

// withdrawer withdraws the request the secret id names, as the same call
// with ConfirmationWithdrawKey beside it: the server runs no change, and
// answers what it found (Withdrawal) as an error by its code.
func (c *Client) withdrawer(name string, encoded json.RawMessage, id string) func(context.Context) (Withdrawal, error) {
	return func(ctx context.Context) (Withdrawal, error) {
		req := JSONRPCRequest{
			JSONRPC: "2.0",
			ID:      int(c.nextID.Add(1)),
			Method:  "tools/call",
			Params:  ToolCallParams{Name: name, Arguments: encoded},
		}
		resp, err := c.doRequestOnce(ctx, req, "", id, true, nil)
		if err == nil && resp.Error != nil {
			err = rpcError(resp.Error)
		}
		var answered *JSONRPCError
		if errors.As(err, &answered) {
			switch answered.Code {
			case codeConflict:
				return Withdrawn, nil
			case codeInvalidParams:
				return NotWaiting, nil
			}
		}
		if err == nil {
			err = errors.New("the withdrawal was answered as a success")
		}
		return 0, err
	}
}

// pendingConfirmation is the confirmation_required answer err carries and
// its secret id, or nil when err is another answer or names no id to repeat
// under (a proxy stripped error.data).
func pendingConfirmation(err error) (*ConfirmationError, string) {
	var ce *ConfirmationError
	if !errors.As(err, &ce) || ce.Tag != "confirmation_required" {
		return nil, ""
	}
	id, _ := ce.Payload["id"].(string)
	if id == "" {
		return nil, ""
	}
	return ce, id
}

// decodeExact reads an answer with every number kept as written
// (json.Number), so an integer past 2^53 and a reagent's s64 or u64 result
// reach the person exactly, as the JSON form says (tests/fixtures/
// json_form.json). A reader takes a number from an answer as a json.Number.
func decodeExact(data []byte, v any) error {
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.UseNumber()
	if err := dec.Decode(v); err != nil {
		return err
	}
	if _, err := dec.Token(); err != io.EOF {
		return errors.New("text follows the JSON value")
	}
	return nil
}

// encodeArguments is a tool's arguments as the JSON object tools/call sends.
func encodeArguments(args any) (json.RawMessage, error) {
	if args == nil {
		args = map[string]any{}
	}
	if values, ok := args.(map[string]any); ok && values == nil {
		args = map[string]any{}
	}
	encoded, err := json.Marshal(args)
	if err != nil {
		return nil, fmt.Errorf("encode tool arguments: %w", err)
	}
	if len(encoded) == 0 || encoded[0] != '{' {
		return nil, fmt.Errorf("tool arguments must be a JSON object")
	}
	return json.RawMessage(encoded), nil
}

// callTool sends one tools/call and reads its answer. confirmationID is the
// pending confirmation a repeat names, or "" for a first call.
func (c *Client) callTool(ctx context.Context, name string, encoded json.RawMessage, onProgress ProgressFunc, confirmationID string) (map[string]any, error) {
	req := JSONRPCRequest{
		JSONRPC: "2.0",
		ID:      int(c.nextID.Add(1)),
		Method:  "tools/call",
		Params: ToolCallParams{
			Name:      name,
			Arguments: encoded,
		},
	}

	progressToken := ""
	if onProgress != nil {
		progressToken = fmt.Sprintf("prog-%d", req.ID)
	}

	resp, err := c.doRequestOnce(ctx, req, progressToken, confirmationID, false, onProgress)
	if err != nil {
		return nil, err
	}

	if resp.Error != nil {
		return nil, rpcError(resp.Error)
	}

	// Parse the result - it contains content blocks
	resultBytes, err := json.Marshal(resp.Result)
	if err != nil {
		return nil, fmt.Errorf("marshal result: %w", err)
	}

	var raw map[string]any
	if err := decodeExact(resultBytes, &raw); err != nil {
		return nil, fmt.Errorf("unmarshal result: %w", err)
	}

	// A failed result is read before the rest of it, so no shape of its
	// content or _meta passes it off as a success. Only a result without
	// isError, or with it false, succeeded; one that is not a boolean, null
	// among them, is no answer to read either way.
	if flag, present := raw["isError"]; present {
		failed, ok := flag.(bool)
		switch {
		case !ok:
			return nil, errors.New("unmarshal result: isError is not a boolean")
		case failed:
			return nil, toolRefusal(raw)
		}
	}

	var toolResult ToolCallResult
	if err := decodeExact(resultBytes, &toolResult); err != nil {
		return raw, nil
	}

	// MCP 2025-11-25: prefer structuredContent when available
	if toolResult.StructuredContent != nil {
		if m, ok := toolResult.StructuredContent.(map[string]any); ok {
			return m, nil
		}
	}

	// Fall back to parsing text content as JSON
	if len(toolResult.Content) > 0 && toolResult.Content[0].Type == "text" {
		var result map[string]any
		if err := decodeExact([]byte(toolResult.Content[0].Text), &result); err != nil {
			return map[string]any{"text": toolResult.Content[0].Text}, nil
		}
		return result, nil
	}

	return map[string]any{}, nil
}

// toolRefusal is a failed tool result as the tool's refusal: the class
// its _meta names under RefusalClassKey, "" when it names none as a
// string, its first content block's text as the sentence, and the id of the
// run that broke where _meta names one under ExecutionIDKey.
func toolRefusal(result map[string]any) *refusal.Error {
	meta, _ := result["_meta"].(map[string]any)
	class, _ := meta[RefusalClassKey].(string)
	executionID, _ := meta[ExecutionIDKey].(string)
	message := "tool returned error"
	if blocks, _ := result["content"].([]any); len(blocks) > 0 {
		block, _ := blocks[0].(map[string]any)
		if text, ok := block["text"].(string); ok {
			message = text
		}
	}
	return &refusal.Error{Class: class, Message: message, ExecutionID: executionID}
}

// ConfirmationError is the typed refusal by the code consentTagByCode
// names, confirmation_required. Its error.data contains {"tag": ...,
// "payload": {...}}. Commands recover it with errors.As and print its
// sentence. It is never a success: the change waits for the person's fresh
// confirmation. Its payload's id is this request's secret, which repeats
// the change (Client.Confirm) and is never shown; the person reads the
// record by its ref.
type ConfirmationError struct {
	Tag     string
	Message string
	Payload map[string]any

	// withdraw withdraws a pending confirmation's request, set on the
	// answer a wait is asked about (Client.Confirm).
	withdraw func(context.Context) (Withdrawal, error)
}

// Withdraw withdraws the request a pending confirmation waits on, by the
// secret and the credential that asked: a wait the person leaves. It
// answers what the CYFR found, or the error that kept it from answering,
// when the request may still wait. Only a confirmation_required answer a
// wait was asked about can be withdrawn.
func (e *ConfirmationError) Withdraw(ctx context.Context) (Withdrawal, error) {
	if e.withdraw == nil {
		return 0, errors.New("this answer names no request to withdraw")
	}
	return e.withdraw(ctx)
}

func (e *ConfirmationError) Error() string { return e.Message }

var consentTagByCode = map[int]string{
	-33505: "confirmation_required",
}

func confirmationError(e *JSONRPCError) *ConfirmationError {
	data, _ := e.Data.(map[string]any)
	tag, _ := data["tag"].(string)
	payload, _ := data["payload"].(map[string]any)
	if tag == "" {
		// The code names the tag even when a proxy stripped error.data.
		tag = consentTagByCode[e.Code]
	}
	return &ConfirmationError{Tag: tag, Message: e.Message, Payload: payload}
}

// rpcError preserves typed error identity for JSON-RPC errors regardless of
// HTTP status. One whose data names its refusal's class under
// RefusalClassKey is a refusal.Error carrying that class, the JSON-RPC
// error, or ErrAuthRequired for -33001, reachable inside it.
func rpcError(e *JSONRPCError) error {
	var err error = e
	switch _, consent := consentTagByCode[e.Code]; {
	case e.Code == -33001:
		err = fmt.Errorf("%w: %s", ErrAuthRequired, e.Message)
	case consent:
		return confirmationError(e)
	}
	if class, ok := protocolRefusalClass(e); ok {
		return &refusal.Error{Class: class, Message: e.Message, Err: err}
	}
	return err
}

// protocolRefusalClass is the class a JSON-RPC error's data names under
// RefusalClassKey, CYFR's own key for it, as a string; ok is false when
// its data names none there.
func protocolRefusalClass(e *JSONRPCError) (string, bool) {
	data, _ := e.Data.(map[string]any)
	class, ok := data[RefusalClassKey].(string)
	return class, ok
}

// ProgressFunc receives the params of a notifications/progress sent while a
// request was being served.
type ProgressFunc func(params map[string]any)

// newRequestID mints the correlation id sent as X-Request-Id.
func newRequestID() string {
	var b [8]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "cli-unknown"
	}
	return "cli-" + hex.EncodeToString(b[:])
}

// withRequestID appends the correlation id to an error while preserving its
// chain (errors.Is on ErrAuthRequired must keep working).
func withRequestID(err error, requestID string) error {
	if err == nil || requestID == "" {
		return err
	}
	return fmt.Errorf("%w (request id %s)", err, requestID)
}

func (c *Client) doRequestOnce(ctx context.Context, req JSONRPCRequest, progressToken, confirmationID string, withdraw bool, onProgress ProgressFunc) (*JSONRPCResponse, error) {
	if c.Refused != nil {
		return nil, c.Refused
	}
	req.Params = withMeta(req.Params, progressToken, confirmationID, withdraw)

	body, err := json.Marshal(req)
	if err != nil {
		return nil, fmt.Errorf("marshal request: %w", err)
	}

	httpReq, err := http.NewRequestWithContext(ctx, "POST", c.BaseURL+"/mcp", bytes.NewReader(body))
	if err != nil {
		return nil, fmt.Errorf("create request: %w", err)
	}

	httpReq.Header.Set("Content-Type", "application/json")
	httpReq.Header.Set("Accept", "application/json, text/event-stream")
	httpReq.Header.Set("MCP-Protocol-Version", protocolVersion)
	// The server mints its own id and echoes it in the response header; ours
	// only labels a failure that never reached it. Correlation comes from
	// preferring the echoed id below.
	requestID := newRequestID()
	httpReq.Header.Set("X-Request-Id", requestID)
	routingHeaders(httpReq, req.Method, req.Params)
	c.setCredential(httpReq)

	httpResp, err := c.httpClient.Do(httpReq)
	if err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, &UnreachableError{Address: c.BaseURL, Err: err}
	}
	defer httpResp.Body.Close()

	// Prefer the id the server actually filed under, when it echoes one.
	// Headers arrive before the body, so this holds for streams too.
	if serverID := httpResp.Header.Get("X-Request-Id"); serverID != "" {
		requestID = serverID
	}

	if httpResp.StatusCode != http.StatusOK {
		respBody, err := io.ReadAll(httpResp.Body)
		if err != nil {
			return nil, fmt.Errorf("read response: %w", err)
		}

		// HTTP 404 with -32601 denotes an unimplemented method.
		var errResp JSONRPCResponse
		if decodeExact(respBody, &errResp) == nil && errResp.Error != nil {
			return nil, withRequestID(rpcError(errResp.Error), requestID)
		}
		return nil, fmt.Errorf("HTTP %d (request id %s): %s", httpResp.StatusCode, requestID, string(respBody))
	}

	// Progress responses use SSE; ordinary responses use JSON.
	// Read SSE incrementally to display progress while the request runs
	// and avoid buffering the entire stream.
	if strings.HasPrefix(httpResp.Header.Get("Content-Type"), "text/event-stream") {
		return streamResponse(httpResp.Body, onProgress)
	}

	respBody, err := io.ReadAll(httpResp.Body)
	if err != nil {
		return nil, fmt.Errorf("read response: %w", err)
	}

	var resp JSONRPCResponse
	if err := decodeExact(respBody, &resp); err != nil {
		return nil, fmt.Errorf("unmarshal response: %w", err)
	}

	return &resp, nil
}

// streamResponse walks the SSE frames of a response stream as they arrive,
// handing each notification to onProgress and returning the response that
// terminates the stream.
func streamResponse(body io.Reader, onProgress ProgressFunc) (*JSONRPCResponse, error) {
	var last *JSONRPCResponse

	scanner := bufio.NewScanner(body)
	// A response frame carries the whole result as one data: line — size the
	// scanner for large tool results rather than the 64 KB default.
	scanner.Buffer(make([]byte, 0, 64*1024), 16*1024*1024)

	var payload []byte
	flush := func() {
		if len(payload) == 0 {
			return
		}
		handleFrame(payload, onProgress, &last)
		payload = nil
	}

	for scanner.Scan() {
		line := scanner.Text()
		if line == "" {
			// Blank line terminates the frame.
			flush()
			continue
		}
		if data, ok := strings.CutPrefix(line, "data: "); ok {
			payload = append(payload, data...)
		}
	}
	if err := scanner.Err(); err != nil {
		return nil, fmt.Errorf("read response stream: %w", err)
	}
	flush()

	if last == nil {
		return nil, fmt.Errorf("response stream ended without a response")
	}
	return last, nil
}

func handleFrame(payload []byte, onProgress ProgressFunc, last **JSONRPCResponse) {
	// A notification has a method and no id; the response has an id.
	var probe struct {
		Method string `json:"method"`
		ID     any    `json:"id"`
	}
	if json.Unmarshal(payload, &probe) != nil {
		return
	}

	if probe.ID == nil && probe.Method != "" {
		if onProgress != nil && probe.Method == "notifications/progress" {
			var notif struct {
				Params map[string]any `json:"params"`
			}
			if json.Unmarshal(payload, &notif) == nil {
				onProgress(notif.Params)
			}
		}
		return
	}

	var resp JSONRPCResponse
	if decodeExact(payload, &resp) == nil {
		*last = &resp
	}
}
