// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/confirmation"
	"github.com/cyfr/codex/internal/mcp"
	"github.com/cyfr/codex/internal/prompt"
)

// The shared vector's secret and its ref (tests/fixtures/confirmation.json),
// which TestSharedSignal_AnswersTheVectorsRecord holds to the file: a secret
// spelled as the home spells one, cnf_ and 43 base64url characters.
const (
	pendingSecret = "cnf_AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
	pendingRef    = "cnr_RwUmgDNh5ufeCSEze6Mgzs_TKyc4u-HLi4RFA8i9XZ4"
	otherSecret   = "cnf_HyAhIiMkJSYnKCkqKywtLi8wMTIzNDU2Nzg5Ojs8PT4"
)

// signalVector is tests/fixtures/confirmation.json's confirmation_required
// signal, as the home's producers write it byte for byte, and the record's
// secret and ref.
type signalVector struct {
	Ref struct {
		ID  string `json:"id"`
		Ref string `json:"ref"`
	} `json:"ref"`
	Signal struct {
		Value   string `json:"value"`
		Message string `json:"message"`
		MCP     struct {
			Body string `json:"body"`
		} `json:"mcp"`
	} `json:"signal"`
}

var sharedSignal = sync.OnceValues(func() (*signalVector, error) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "tests", "fixtures", "confirmation.json"))
	if err != nil {
		return nil, err
	}
	var v signalVector
	if err := json.Unmarshal(raw, &v); err != nil {
		return nil, err
	}
	if v.Signal.Value == "" || v.Signal.MCP.Body == "" {
		return nil, errors.New("the shared vector carries no signal")
	}
	return &v, nil
})

func loadSignal(t *testing.T) *signalVector {
	t.Helper()
	v, err := sharedSignal()
	if err != nil {
		t.Fatalf("read the shared signal: %v", err)
	}
	return v
}

// value is the vector's {tag, payload}, decoded afresh for each caller.
func (v *signalVector) value(t *testing.T) (string, map[string]any) {
	t.Helper()
	var value struct {
		Tag     string         `json:"tag"`
		Payload map[string]any `json:"payload"`
	}
	if err := json.Unmarshal([]byte(v.Signal.Value), &value); err != nil {
		t.Fatalf("decode the shared signal's value: %v", err)
	}
	return value.Tag, value.Payload
}

// answer is the home's -33505 for a change waiting on the confirmation whose
// secret is id, expiring at expiresAt: the vector's own bytes for its own
// secret and expiry ("" keeps the vector's), and those bytes with the
// payload's id and expiry replaced otherwise. No id is a proxy that stripped
// error.data.
func (v *signalVector) answer(id, expiresAt string) (string, error) {
	if id == v.Ref.ID && expiresAt == "" {
		return v.Signal.MCP.Body, nil
	}
	decoder := json.NewDecoder(strings.NewReader(v.Signal.MCP.Body))
	decoder.UseNumber()
	var body map[string]any
	if err := decoder.Decode(&body); err != nil {
		return "", err
	}
	rpcErr, _ := body["error"].(map[string]any)
	data, _ := rpcErr["data"].(map[string]any)
	payload, _ := data["payload"].(map[string]any)
	if payload == nil {
		return "", fmt.Errorf("the shared signal's error carries no payload: %s", v.Signal.MCP.Body)
	}
	if id == "" {
		delete(rpcErr, "data")
	} else {
		payload["id"] = id
	}
	if expiresAt != "" {
		payload["expires_at"] = expiresAt
	}
	out, err := json.Marshal(body)
	return string(out), err
}

// soon is an expiry five minutes off, which no test's wait reaches.
func soon() string { return time.Now().Add(5 * time.Minute).UTC().Format(time.RFC3339) }

// cliServer stands in for the home: each tools/call is answered with the
// next of its answers (a cnf_ secret answers the shared vector's -33505
// naming it, "error:<code>" a JSON-RPC error of that code, "hang" nothing
// until the request goes, anything else is a result's JSON text), and
// each request's params are kept.
type cliServer struct {
	*httptest.Server
	mu        sync.Mutex
	signal    *signalVector
	expiresAt string
	answers   []string
	requests  []map[string]any
}

// newCLIServer answers each pending confirmation expiring at expiresAt, ""
// for the vector's own expiry.
func newCLIServer(t *testing.T, expiresAt string, answers ...string) *cliServer {
	t.Helper()
	s := &cliServer{
		signal:    loadSignal(t),
		expiresAt: expiresAt,
		answers:   answers,
	}
	s.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		var req struct {
			Params map[string]any `json:"params"`
		}
		if err := json.Unmarshal(raw, &req); err != nil {
			t.Errorf("unreadable request: %v", err)
		}

		s.mu.Lock()
		s.requests = append(s.requests, req.Params)
		answer := `{}`
		if n := len(s.requests); n <= len(s.answers) {
			answer = s.answers[n-1]
		}
		s.mu.Unlock()

		w.Header().Set("Content-Type", "application/json")
		if answer == "hang" {
			<-r.Context().Done()
			return
		}
		if code, ok := strings.CutPrefix(answer, "error:"); ok {
			w.WriteHeader(http.StatusBadRequest)
			io.WriteString(w, `{"jsonrpc":"2.0","id":1,"error":{"code":`+code+`,"message":"answered `+code+`"}}`)
			return
		}
		if strings.HasPrefix(answer, "cnf_") {
			pending, err := s.signal.answer(answer, s.expiresAt)
			if err != nil {
				t.Errorf("the shared signal: %v", err)
			}
			// MCP over HTTP answers -33505 at 400, as it does -33502.
			w.WriteHeader(http.StatusBadRequest)
			io.WriteString(w, pending)
			return
		}
		text, _ := json.Marshal(answer)
		io.WriteString(w, `{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":`+string(text)+`}]}}`)
	}))
	t.Cleanup(s.Close)
	return s
}

// repeats is the confirmation id each request carried in its _meta, "" for
// none.
func (s *cliServer) repeats() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	ids := make([]string, len(s.requests))
	for i, params := range s.requests {
		meta, _ := params["_meta"].(map[string]any)
		ids[i], _ = meta[mcp.ConfirmationIDKey].(string)
	}
	return ids
}

// arguments is what request i asked of its tool.
func (s *cliServer) arguments(i int) map[string]any {
	s.mu.Lock()
	defer s.mu.Unlock()
	args, _ := s.requests[i]["arguments"].(map[string]any)
	return args
}

func sameIDs(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// A terminal stands in for the person: interactive or not, and the lines
// they type, fed through enter.
type terminal struct {
	interactive bool
	lines       chan []byte
}

func (term *terminal) enter() { term.lines <- []byte{} }

// onTerminal makes every client newClient builds in this test wait on term.
func onTerminal(t *testing.T, interactive bool) *terminal {
	t.Helper()
	term := &terminal{interactive: interactive, lines: make(chan []byte, 8)}

	savedTerminal, savedInput := confirmationTerminal, confirmationInput
	confirmationTerminal = func() bool { return term.interactive }
	confirmationInput = func() <-chan []byte { return term.lines }
	t.Cleanup(func() { confirmationTerminal, confirmationInput = savedTerminal, savedInput })
	return term
}

// ---------------------------------------------------------------------------
// The shared vector
// ---------------------------------------------------------------------------

// The signal the vector carries answers its record: the payload names the
// record's secret, whose ref is the record's, and an expiry the CLI reads.
func TestSharedSignal_AnswersTheVectorsRecord(t *testing.T) {
	v := loadSignal(t)
	if v.Ref.ID != pendingSecret || v.Ref.Ref != pendingRef {
		t.Fatalf("the vector's secret and ref are %q and %q", v.Ref.ID, v.Ref.Ref)
	}

	tag, payload := v.value(t)
	if tag != "confirmation_required" {
		t.Errorf("the vector's signal is %q", tag)
	}
	if id, _ := payload["id"].(string); id != pendingSecret || confirmation.Ref(id) != pendingRef {
		t.Errorf("the signal names %q, not the record's secret", payload["id"])
	}
	if _, ok := confirmationExpiry(payload); !ok {
		t.Errorf("the CLI cannot read the expiry the home writes: %v", payload["expires_at"])
	}
	if strings.Contains(v.Signal.Message, pendingSecret) {
		t.Errorf("the signal's sentence names the secret: %s", v.Signal.Message)
	}
}

// ---------------------------------------------------------------------------
// The sentence
// ---------------------------------------------------------------------------

// A command meeting the vector's -33505 ends in an error that names the
// record by its ref, says nothing was changed and sends the person to
// Prism: never success, never the generic failure, and never the secret.
func TestConfirmationRequired_RendersTheRefNeverTheSecret(t *testing.T) {
	srv := newCLIServer(t, "", pendingSecret)
	_, payload := loadSignal(t).value(t)
	operation, _ := payload["operation"].(string)
	expiresAt, _ := time.Parse(time.RFC3339, payload["expires_at"].(string))
	deadline := localTime(expiresAt)

	result, err := mcp.NewClient(srv.URL).CallTool(t.Context(), "vault", map[string]any{"action": "create"})
	if err == nil {
		t.Fatalf("a confirmation_required answer read as success: %v", result)
	}
	if result != nil {
		t.Errorf("expected no result, got %v", result)
	}

	// What a command's RunE returns, and Execute prints before exiting non-zero.
	rendered := handleToolError(err, "Create failed")
	if rendered == nil {
		t.Fatal("handleToolError returned nil: the command would exit as success")
	}
	if errors.Is(rendered, mcp.ErrAuthRequired) {
		t.Errorf("a pending confirmation must not read as an auth problem: %v", rendered)
	}

	text := rendered.Error()
	for _, want := range []string{pendingRef, "nothing was changed", "Prism", operation, "before " + deadline, "asking"} {
		if !strings.Contains(text, want) {
			t.Errorf("rendered output lacks %q:\n%s", want, text)
		}
	}
	if strings.Contains(text, "cnf_") {
		t.Errorf("rendered output shows the secret:\n%s", text)
	}
	if strings.HasPrefix(text, "Create failed") || strings.HasPrefix(text, "Failed") {
		t.Errorf("fell through to the generic failure:\n%s", text)
	}
}

// With error.data stripped the code still names the tag: the rendering
// still says nothing was changed and sends the person to Prism.
func TestConfirmationRequired_WithoutDataStillSendsThePersonToPrism(t *testing.T) {
	stripped, err := loadSignal(t).answer("", "")
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(stripped, `"data"`) {
		t.Fatalf("error.data was not stripped: %s", stripped)
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusBadRequest)
		io.WriteString(w, stripped)
	}))
	defer srv.Close()

	_, err = mcp.NewClient(srv.URL).CallTool(t.Context(), "vault", map[string]any{"action": "create"})
	if err == nil {
		t.Fatal("a confirmation_required answer read as success")
	}

	rendered := handleToolError(err, "Create failed")
	if rendered == nil {
		t.Fatal("handleToolError returned nil: the command would exit as success")
	}

	text := rendered.Error()
	for _, want := range []string{"Confirmation required", "nothing was changed", "Confirm it in Prism or on the box"} {
		if !strings.Contains(text, want) {
			t.Errorf("rendered output lacks %q:\n%s", want, text)
		}
	}
}

// A local time names its zone by its UTC offset, never by an abbreviation:
// the two zones called CST, Taipei's and US Central's, read apart.
func TestLocalTime_NamesTheZoneByOffset(t *testing.T) {
	local := time.Local
	t.Cleanup(func() { time.Local = local })
	instant := time.Date(2026, 12, 7, 16, 22, 59, 0, time.UTC)

	for _, c := range []struct {
		zone *time.Location
		want string
	}{
		{time.FixedZone("CST", 8*3600), "2026-12-08 00:22:59 GMT+8"},
		{time.FixedZone("CST", -6*3600), "2026-12-07 10:22:59 GMT-6"},
		{time.FixedZone("IST", 5*3600+1800), "2026-12-07 21:52:59 GMT+5:30"},
		{time.FixedZone("NDT", -(2*3600 + 1800)), "2026-12-07 13:52:59 GMT-2:30"},
		{time.UTC, "2026-12-07 16:22:59 GMT"},
	} {
		time.Local = c.zone
		if got := localTime(instant); got != c.want {
			t.Errorf("in %v: got %q, want %q", c.zone, got, c.want)
		}
	}
}

// The formatter alone, over the vector's payload: the operation, the ref of
// the payload's id and the expiry, in the terminal's own zone, named.
func TestFormatConsentError_ConfirmationRequired(t *testing.T) {
	local := time.Local
	time.Local = time.FixedZone("ACST", 9*3600+1800)
	t.Cleanup(func() { time.Local = local })

	tag, payload := loadSignal(t).value(t)
	text := formatConsentError(&mcp.ConsentError{Tag: tag, Payload: payload}, nil)

	want := "Confirmation required: vault.create needs a fresh confirmation; nothing was changed.\n" +
		"  Confirm " + pendingRef + " in Prism or on the box before 2026-09-21 23:48:20 GMT+9:30, where this key or client is named as the one asking."
	if text != want {
		t.Errorf("got:\n%s\nwant:\n%s", text, want)
	}
	if confirmation.Ref(pendingSecret) != pendingRef {
		t.Error("the shared vector's ref is not the secret's")
	}
}

// ---------------------------------------------------------------------------
// The wait
// ---------------------------------------------------------------------------

// A wait over a fake terminal: its output and the lines it reads. No
// second Ctrl-C comes, and leaving gives the withdrawal a second.
func newWait(interactive bool, lines chan []byte, now func() time.Time) (*confirmationWait, *bytes.Buffer) {
	out := &bytes.Buffer{}
	return &confirmationWait{
		out:         out,
		interactive: func() bool { return interactive },
		lines:       func() <-chan []byte { return lines },
		now:         now,
		interrupts:  func() (<-chan os.Signal, func()) { return make(chan os.Signal), func() {} },
		bound:       time.Second,
	}, out
}

// pendingAt is the vector's signal as the client reads it, waiting on the
// confirmation whose secret is id and expiring at expiresAt.
func pendingAt(t *testing.T, id string, expiresAt time.Time) *mcp.ConsentError {
	t.Helper()
	v := loadSignal(t)
	tag, payload := v.value(t)
	payload["id"] = id
	payload["expires_at"] = expiresAt.UTC().Format(time.RFC3339Nano)
	return &mcp.ConsentError{Tag: tag, Message: v.Signal.Message, Payload: payload}
}

// Off a terminal the wait ends at once with the signal, which the command
// prints before exiting 1, and says nothing itself.
func TestConfirmationWait_OffATerminalEndsAtOnce(t *testing.T) {
	wait, out := newWait(false, make(chan []byte), time.Now)
	pending := pendingAt(t, pendingSecret, time.Now().Add(time.Minute))

	if err := wait.wait(t.Context(), pending, false); err != pending {
		t.Fatalf("expected the signal itself, got %v", err)
	}
	if out.Len() != 0 {
		t.Errorf("an ended wait printed:\n%s", out)
	}
}

// Past the record's expiry there is nothing left to wait for.
func TestConfirmationWait_PastTheExpiryEndsAtOnce(t *testing.T) {
	wait, out := newWait(true, make(chan []byte), time.Now)
	pending := pendingAt(t, pendingSecret, time.Now().Add(-time.Second))

	if err := wait.wait(t.Context(), pending, false); err != pending {
		t.Fatalf("expected the signal itself, got %v", err)
	}
	if out.Len() != 0 {
		t.Errorf("an ended wait printed:\n%s", out)
	}
}

// On a terminal the wait prints the sentence, naming the ref, and the
// instruction, and an Enter repeats.
func TestConfirmationWait_EnterRepeats(t *testing.T) {
	lines := make(chan []byte)
	wait, out := newWait(true, lines, time.Now)
	pending := pendingAt(t, pendingSecret, time.Now().Add(time.Minute))

	done := make(chan error, 1)
	go func() { done <- wait.wait(t.Context(), pending, false) }()

	lines <- []byte{}
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("an Enter must repeat, got %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the wait did not answer the Enter")
	}

	text := out.String()
	for _, want := range []string{pendingRef, "Prism", "Press Enter once confirmed, Ctrl-C to cancel it"} {
		if !strings.Contains(text, want) {
			t.Errorf("the wait's output lacks %q:\n%s", want, text)
		}
	}
	if strings.Contains(text, "cnf_") {
		t.Errorf("the wait shows the secret:\n%s", text)
	}
}

// A repeat answered with the same id is still waiting: the wait says so, by
// the ref, and waits again.
func TestConfirmationWait_AgainSaysItIsStillWaiting(t *testing.T) {
	lines := make(chan []byte)
	wait, out := newWait(true, lines, time.Now)
	pending := pendingAt(t, pendingSecret, time.Now().Add(time.Minute))

	done := make(chan error, 1)
	go func() { done <- wait.wait(t.Context(), pending, true) }()
	lines <- []byte{}

	if err := <-done; err != nil {
		t.Fatalf("an Enter must repeat, got %v", err)
	}
	text := out.String()
	if !strings.Contains(text, "Not confirmed yet: "+pendingRef+" is still waiting") {
		t.Errorf("the wait does not say it is still waiting:\n%s", text)
	}
	if strings.Contains(text, "cnf_") {
		t.Errorf("the wait shows the secret:\n%s", text)
	}
}

// The wait ends at the record's expiry, with the signal: nothing repeats.
func TestConfirmationWait_EndsAtTheExpiry(t *testing.T) {
	wait, _ := newWait(true, make(chan []byte), time.Now)
	pending := pendingAt(t, pendingSecret, time.Now().Add(100*time.Millisecond))

	start := time.Now()
	if err := wait.wait(t.Context(), pending, false); err != pending {
		t.Fatalf("expected the signal at the expiry, got %v", err)
	}
	if elapsed := time.Since(start); elapsed > 5*time.Second {
		t.Errorf("the wait outlived its expiry by %v", elapsed)
	}
}

// Ctrl-C on an answer it cannot withdraw leaves it: the command exits 130
// with the one line that it may still wait in Prism until its deadline.
func TestConfirmationWait_CtrlCLeavesIt(t *testing.T) {
	wait, _ := newWait(true, make(chan []byte), time.Now)
	ctx, cancel := context.WithCancel(t.Context())
	expiresAt := time.Now().Add(time.Minute)
	pending := pendingAt(t, pendingSecret, expiresAt)

	done := make(chan error, 1)
	go func() { done <- wait.wait(ctx, pending, false) }()
	cancel()

	err := <-done
	if !errors.Is(err, prompt.ErrAborted) {
		t.Fatalf("expected the abort, got %v", err)
	}
	rendered := handleToolError(err)
	if !errors.Is(rendered, prompt.ErrAborted) {
		t.Errorf("the command must exit 130, got %v", rendered)
	}
	want := pendingRef + " could not be cancelled: it may still wait in Prism until " +
		localTime(expiresAt) + ", where you can cancel it; nothing was changed."
	if rendered.Error() != want {
		t.Errorf("the line:\n%s\nwant:\n%s", rendered, want)
	}
}

// signalling is a wait's output that tells when the wait asks for Enter.
type signalling struct {
	mu      sync.Mutex
	text    bytes.Buffer
	waiting chan struct{}
	once    sync.Once
}

func (s *signalling) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	n, err := s.text.Write(p)
	if strings.Contains(s.text.String(), "Press Enter") {
		s.once.Do(func() { close(s.waiting) })
	}
	return n, err
}

// leaveAt runs a change through a client against a server whose second
// answer, to the withdrawal, is answer; the person presses Ctrl-C at the
// wait, and again when second is set. It answers the wait's output, the
// server and the command's error.
func leaveAt(t *testing.T, answer string, bound time.Duration, second bool) (string, *cliServer, error) {
	t.Helper()
	expiresAt := soon()
	srv := newCLIServer(t, expiresAt, pendingSecret, answer)
	out := &signalling{waiting: make(chan struct{})}
	again := make(chan os.Signal, 1)
	client := mcp.NewClient(srv.URL)
	client.Confirm = (&confirmationWait{
		out:         out,
		interactive: func() bool { return true },
		lines:       func() <-chan []byte { return make(chan []byte) },
		now:         time.Now,
		interrupts:  func() (<-chan os.Signal, func()) { return again, func() {} },
		bound:       bound,
	}).wait

	ctx, ctrlC := context.WithCancel(t.Context())
	done := make(chan error, 1)
	go func() {
		_, err := client.CallTool(ctx, "key", map[string]any{"action": "create", "name": "ci"})
		done <- handleToolError(err, "Create failed")
	}()
	<-out.waiting
	ctrlC()
	if second {
		again <- os.Interrupt
	}

	var err error
	select {
	case err = <-done:
	case <-time.After(10 * time.Second):
		t.Fatal("the wait did not leave")
	}
	if !errors.Is(err, prompt.ErrAborted) {
		t.Errorf("leaving must exit 130, got %v", err)
	}
	out.mu.Lock()
	defer out.mu.Unlock()
	return out.text.String(), srv, err
}

// Ctrl-C withdraws the request by the same call, its secret and the
// withdrawal in _meta, and the one line says what the CYFR found: a
// cancel only when it made one.
func TestConfirmationWait_CtrlCWithdrawsTheRequest(t *testing.T) {
	for _, c := range []struct {
		why, answer, want string
	}{
		{"withdrawn now", "error:-33101", "Cancelled " + pendingRef + "; nothing was changed."},
		{"no longer waiting", "error:-32602", pendingRef + " was no longer waiting; nothing was changed."},
		{"refused otherwise", "error:-33103", pendingRef + " could not be cancelled: it may still wait in Prism until "},
	} {
		t.Run(c.why, func(t *testing.T) {
			out, srv, err := leaveAt(t, c.answer, 5*time.Second, false)
			if !strings.HasPrefix(err.Error(), c.want) {
				t.Errorf("the line:\n%s\nwant it to begin:\n%s", err, c.want)
			}
			if !strings.Contains(out, "Ctrl-C to cancel it") {
				t.Errorf("the wait does not say what Ctrl-C does:\n%s", out)
			}
			if got := srv.repeats(); !sameIDs(got, []string{"", pendingSecret}) {
				t.Fatalf("the withdrawal names the one secret, got %q", got)
			}
			srv.mu.Lock()
			meta, _ := srv.requests[1]["_meta"].(map[string]any)
			srv.mu.Unlock()
			if meta[mcp.ConfirmationWithdrawKey] != true {
				t.Errorf("the second request is no withdrawal: %v", meta)
			}
			if strings.Contains(err.Error()+out, "cnf_") {
				t.Errorf("the terminal shows the secret")
			}
		})
	}
}

// A withdrawal that does not answer in time, or a second Ctrl-C, leaves at
// once: the line says the request may still wait in Prism until its
// deadline, and claims no cancel.
func TestConfirmationWait_CtrlCLeavesAWithdrawalThatDoesNotAnswer(t *testing.T) {
	_, _, err := leaveAt(t, "hang", 200*time.Millisecond, false)
	if !strings.HasPrefix(err.Error(), pendingRef+" was not cancelled in time: it may still wait in Prism until ") {
		t.Errorf("a withdrawal past its bound: %s", err)
	}

	start := time.Now()
	_, _, err = leaveAt(t, "hang", time.Minute, true)
	if !strings.HasPrefix(err.Error(), "Left without cancelling "+pendingRef+": it may still wait in Prism until ") {
		t.Errorf("a second Ctrl-C: %s", err)
	}
	if elapsed := time.Since(start); elapsed > 10*time.Second {
		t.Errorf("a second Ctrl-C waited %v", elapsed)
	}
}

// At the end of input no Enter can come: the wait ends with the signal.
func TestConfirmationWait_EndOfInputEndsIt(t *testing.T) {
	lines := make(chan []byte)
	close(lines)
	wait, _ := newWait(true, lines, time.Now)
	pending := pendingAt(t, pendingSecret, time.Now().Add(time.Minute))

	if err := wait.wait(t.Context(), pending, false); err != pending {
		t.Fatalf("expected the signal, got %v", err)
	}
}

// ---------------------------------------------------------------------------
// Every command's tool call
// ---------------------------------------------------------------------------

// Through the client every command builds: on a terminal, a repeat before
// the proof waits again under the same id, and the repeat after it
// completes; the secret rides _meta alone and is never printed.
func TestNewClient_WaitsAndRepeatsOnATerminal(t *testing.T) {
	term := onTerminal(t, true)
	srv := newCLIServer(t, soon(), pendingSecret, pendingSecret, `{"entry":"created"}`)
	flagURL = srv.URL
	t.Cleanup(func() { flagURL = "" })

	var result map[string]any
	var err error
	out := captureStdout(t, func() {
		done := make(chan struct{})
		go func() {
			defer close(done)
			result, err = newClient().CallTool(t.Context(), "vault", map[string]any{"action": "create", "name": "prod"})
		}()
		term.enter()
		term.enter()
		<-done
	})

	if err != nil {
		t.Fatalf("the confirmed repeat failed: %v", err)
	}
	if result["entry"] != "created" {
		t.Errorf("expected the repeat's result, got %v", result)
	}
	if got := srv.repeats(); !sameIDs(got, []string{"", pendingSecret, pendingSecret}) {
		t.Errorf("the first call carries no id and each repeat the one id, got %q", got)
	}
	for i := range 3 {
		if args := srv.arguments(i); args["name"] != "prod" || args["action"] != "create" {
			t.Errorf("request %d asked another change: %v", i, args)
		}
		if strings.Contains(str(srv.arguments(i)), "cnf_") {
			t.Errorf("request %d carried the secret in its arguments", i)
		}
	}

	for _, want := range []string{pendingRef, "Press Enter once confirmed", "still waiting"} {
		if !strings.Contains(out, want) {
			t.Errorf("the output lacks %q:\n%s", want, out)
		}
	}
	if strings.Contains(out, "cnf_") {
		t.Errorf("the output shows the secret:\n%s", out)
	}
}

// A repeat answered with a new id ends the wait with that answer: it is a
// record this wait never showed, and nothing is repeated under it.
func TestNewClient_ANewIdEndsTheWait(t *testing.T) {
	term := onTerminal(t, true)
	srv := newCLIServer(t, soon(), pendingSecret, otherSecret)
	flagURL = srv.URL
	t.Cleanup(func() { flagURL = "" })

	var err error
	out := captureStdout(t, func() {
		done := make(chan struct{})
		go func() {
			defer close(done)
			_, err = newClient().CallTool(t.Context(), "vault", map[string]any{"action": "create"})
		}()
		term.enter()
		<-done
	})

	rendered := handleToolError(err)
	if rendered == nil || !strings.Contains(rendered.Error(), confirmation.Ref(otherSecret)) {
		t.Fatalf("expected the new record's sentence, got %v", rendered)
	}
	if got := srv.repeats(); !sameIDs(got, []string{"", pendingSecret}) {
		t.Errorf("one repeat, then the answer: got %q", got)
	}
	if strings.Contains(out+rendered.Error(), "cnf_") {
		t.Errorf("the output shows a secret:\n%s\n%s", out, rendered)
	}
}

// Off a terminal nothing is repeated: one request, the sentence, an error.
func TestNewClient_OffATerminalRepeatsNothing(t *testing.T) {
	onTerminal(t, false)
	srv := newCLIServer(t, "", pendingSecret)
	flagURL = srv.URL
	t.Cleanup(func() { flagURL = "" })

	var err error
	out := captureStdout(t, func() {
		_, err = newClient().CallTool(t.Context(), "vault", map[string]any{"action": "create"})
	})

	rendered := handleToolError(err)
	if rendered == nil || !strings.Contains(rendered.Error(), pendingRef) {
		t.Fatalf("expected the sentence naming the ref, got %v", rendered)
	}
	if got := srv.repeats(); !sameIDs(got, []string{""}) {
		t.Errorf("nothing is repeated, got %q", got)
	}
	if strings.Contains(out+rendered.Error(), "cnf_") {
		t.Errorf("the output shows the secret:\n%s\n%s", out, rendered)
	}
}

// Each consent_required names its cause and the entry it refuses:
// never granted, revoked, or a release asking for more than the grant.
// Its next step is the address that opens the grant, and, when that
// cannot be read, the page with where its view is chosen.
func TestFormatConsentError_ConsentRequiredNamesItsCause(t *testing.T) {
	const at = "http://cyfr.example:4000/a/@saskia/compendium?ref=r:local.city-greeting&setup=true"
	hints := []struct {
		page func(string) string
		hint string
	}{
		{func(string) string { return at },
			"  Grant it in CYFR: open " + at + " and choose what to grant."},
		{func(string) string { return "" },
			"  Grant it in CYFR: on Compendium (a page of the dev view: Settings, Preferences, Mode), open r:local.city-greeting and choose Grant access."},
	}
	cases := []struct {
		payload map[string]any
		want    string
	}{
		{
			map[string]any{"cause": "no_grant", "ref": "r:local.city-greeting"},
			"r:local.city-greeting has not been granted.\n",
		},
		{
			map[string]any{"cause": "revoked", "ref": "r:local.city-greeting"},
			"Your grant for r:local.city-greeting was revoked.\n",
		},
		{
			map[string]any{"cause": "shape_moved", "ref": "r:local.city-greeting",
				"profile_id": "prof_1", "current_revision": json.Number("2"), "shape_diff": []any{}},
			"r:local.city-greeting asks for more than your grant holds (consent rev 2).\n",
		},
	}
	for _, h := range hints {
		for _, c := range cases {
			refused := &mcp.ConsentError{Tag: "consent_required", Payload: c.payload}
			if got := formatConsentError(refused, h.page); got != c.want+h.hint {
				t.Errorf("%v:\ngot:\n%s\nwant:\n%s", c.payload["cause"], got, c.want+h.hint)
			}
		}
	}
}

// The address opens the newest version's ask as the default grant, so a
// refusal that names a version, and one under a named profile, get the
// page's name with what its Grant access grants, and no address is asked
// for; a reference with no version under no named profile gets it.
func TestFormatConsentError_AnAddressOnlyWhereItOpensThisGrant(t *testing.T) {
	asked := 0
	page := func(ref string) string {
		asked++
		return "http://cyfr.example/a/@me/compendium?ref=" + ref + "&setup=true"
	}
	const on = "on Compendium (a page of the dev view: Settings, Preferences, Mode), "
	for _, c := range []struct {
		name    string
		refused *mcp.ConsentError
		want    string
		asks    int
	}{
		{"pinned", &mcp.ConsentError{Tag: "setup_required",
			Payload: map[string]any{"node_ref": "r:local.shelf:1.0.1", "need": "SHELF_KEY"}},
			"Setup required: r:local.shelf:1.0.1 needs a vault entry for \"SHELF_KEY\".\n" +
				"  On Compendium (a page of the dev view: Settings, Preferences, Mode), Grant access for r:local.shelf grants what its newest version asks, which is this grant only if 1.0.1 is the newest.", 0},
		{"pinned, with build metadata", &mcp.ConsentError{Tag: "setup_required",
			Payload: map[string]any{"node_ref": "r:local.shelf:1.0.1+b.2"}},
			"Setup required: r:local.shelf:1.0.1+b.2 is not ready.\n" +
				"  On Compendium (a page of the dev view: Settings, Preferences, Mode), Grant access for r:local.shelf grants what its newest version asks, which is this grant only if 1.0.1+b.2 is the newest.", 0},
		{"a named profile", &mcp.ConsentError{Tag: "consent_required", Profile: "staging",
			Payload: map[string]any{"cause": "shape_moved", "ref": "r:local.shelf", "current_revision": json.Number("3")}},
			"r:local.shelf asks for more than your grant holds (consent rev 3).\n" +
				"  No page grants a named profile yet: " + on + "Grant access for r:local.shelf makes your default grant, not one for the profile staging.", 0},
		{"the profile named default", &mcp.ConsentError{Tag: "consent_required", Profile: "default",
			Payload: map[string]any{"cause": "no_grant", "ref": "r:local.shelf"}},
			"r:local.shelf has not been granted.\n" +
				"  Grant it in CYFR: open http://cyfr.example/a/@me/compendium?ref=r:local.shelf&setup=true and choose what to grant.", 1},
		{"plain", &mcp.ConsentError{Tag: "setup_required",
			Payload: map[string]any{"node_ref": "r:local.shelf", "need": "SHELF_KEY"}},
			"Setup required: r:local.shelf needs a vault entry for \"SHELF_KEY\".\n" +
				"  Grant it in CYFR: open http://cyfr.example/a/@me/compendium?ref=r:local.shelf&setup=true and choose what to grant.", 1},
	} {
		asked = 0
		if got := formatConsentError(c.refused, page); got != c.want || asked != c.asks {
			t.Errorf("%s (%d addresses asked, want %d):\ngot:\n%s\nwant:\n%s", c.name, asked, c.asks, got, c.want)
		}
	}
}

// grantServer stands in for a CYFR that refuses its first tools/call with
// the JSON-RPC error refusal and answers each later one with the next of
// answers, a result's JSON text; it keeps what each request named.
type grantServer struct {
	*httptest.Server
	mu    sync.Mutex
	calls []map[string]any
}

func newGrantServer(t *testing.T, refusal string, answers ...string) *grantServer {
	t.Helper()
	s := &grantServer{}
	s.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		var req struct {
			Params map[string]any `json:"params"`
		}
		_ = json.Unmarshal(raw, &req)
		s.mu.Lock()
		s.calls = append(s.calls, req.Params)
		n := len(s.calls)
		s.mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		if n == 1 {
			w.WriteHeader(http.StatusBadRequest)
			io.WriteString(w, `{"jsonrpc":"2.0","id":1,"error":`+refusal+`}`)
			return
		}
		answer := `{}`
		if n-2 < len(answers) {
			answer = answers[n-2]
		}
		text, _ := json.Marshal(answer)
		io.WriteString(w, `{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":`+string(text)+`}]}}`)
	}))
	t.Cleanup(s.Close)
	return s
}

// asked is the tool and arguments of each request so far.
func (s *grantServer) asked() []map[string]any {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]map[string]any(nil), s.calls...)
}

const notGranted = `{"code":-33502,"message":"r:local.city-greeting is not granted",` +
	`"data":{"tag":"consent_required","payload":{"cause":"no_grant","ref":"r:local.city-greeting"}}}`

const namedPage = "r:local.city-greeting has not been granted.\n" +
	"  Grant it in CYFR: on Compendium (a page of the dev view: Settings, Preferences, Mode), open r:local.city-greeting and choose Grant access."

// refusedAt is a command's tool call at the CYFR at address, refused.
func refusedAt(t *testing.T, address string) error {
	t.Helper()
	flagURL = address
	t.Cleanup(func() { flagURL = "" })
	_, err := newClient().CallTool(t.Context(), "execution", map[string]any{"action": "run"})
	if err == nil {
		t.Fatal("the call was not refused")
	}
	return err
}

// A refused grant, as a command prints it: the hint's address is the
// grant's page in the caller's athanor at the CYFR the command asked,
// read by one athanor.get; an answer with no route, and a CYFR that
// does not answer, leave the page's name.
func TestARefusedGrantNamesItsPageAtTheCYFRAsked(t *testing.T) {
	srv := newGrantServer(t, notGranted, `{"name":"Saskia","route":"@saskia","status":"active"}`)
	want := "r:local.city-greeting has not been granted.\n" +
		"  Grant it in CYFR: open " + srv.URL + "/a/@saskia/compendium?ref=r:local.city-greeting&setup=true and choose what to grant."
	if got := handleToolError(refusedAt(t, srv.URL)).Error(); got != want {
		t.Errorf("got:\n%s\nwant:\n%s", got, want)
	}
	calls := srv.asked()
	if len(calls) != 2 {
		t.Fatalf("%d requests, want the refused call and one read of the route", len(calls))
	}
	if args, _ := calls[1]["arguments"].(map[string]any); calls[1]["name"] != "athanor" || args["action"] != "get" || len(args) != 1 {
		t.Errorf("the route was asked of %v with %v", calls[1]["name"], args)
	}

	noRoute := newGrantServer(t, notGranted, `{"name":"Saskia"}`)
	if got := handleToolError(refusedAt(t, noRoute.URL)).Error(); got != namedPage {
		t.Errorf("with no route answered, got:\n%s\nwant:\n%s", got, namedPage)
	}
	if n := len(noRoute.asked()); n != 2 {
		t.Errorf("%d requests with no route answered, want 2", n)
	}

	gone := newGrantServer(t, notGranted)
	refused := refusedAt(t, gone.URL)
	gone.Close()
	if got := handleToolError(refused).Error(); got != namedPage {
		t.Errorf("with no CYFR answering, got:\n%s\nwant:\n%s", got, namedPage)
	}
	if n := len(gone.asked()); n != 1 {
		t.Errorf("%d requests reached a CYFR that was gone, want the refused call alone", n)
	}
}

// The route is read at the CYFR that refused, by the client that was
// refused: a command line pointed elsewhere between the refusal and the
// hint sends that CYFR nothing, and the hint names the first.
func TestARefusedGrantsRouteIsReadWhereItWasRefused(t *testing.T) {
	first := newGrantServer(t, notGranted, `{"route":"@saskia"}`)
	second := newGrantServer(t, notGranted, `{"route":"@other"}`)
	refused := refusedAt(t, first.URL)
	flagURL = second.URL

	want := "r:local.city-greeting has not been granted.\n" +
		"  Grant it in CYFR: open " + first.URL + "/a/@saskia/compendium?ref=r:local.city-greeting&setup=true and choose what to grant."
	if got := handleToolError(refused).Error(); got != want {
		t.Errorf("got:\n%s\nwant:\n%s", got, want)
	}
	if a, b := len(first.asked()), len(second.asked()); a != 2 || b != 0 {
		t.Errorf("%d requests at the CYFR that refused and %d at the other, want 2 and 0", a, b)
	}
}

// A command that has ended reads no route: the read is under the refused
// call's own context.
func TestARefusedGrantsRouteIsNotReadOnceTheCommandEnded(t *testing.T) {
	srv := newGrantServer(t, notGranted, `{"route":"@saskia"}`)
	flagURL = srv.URL
	t.Cleanup(func() { flagURL = "" })
	ctx, end := context.WithCancel(t.Context())
	_, refused := newClient().CallTool(ctx, "execution", map[string]any{"action": "run"})
	end()
	if got := handleToolError(refused).Error(); got != namedPage {
		t.Errorf("got:\n%s\nwant:\n%s", got, namedPage)
	}
	if n := len(srv.asked()); n != 1 {
		t.Errorf("%d requests, want the refused call alone", n)
	}
}

// A refusal that names no entry keeps the server's own sentence:
// no route is read and no address is printed.
func TestARefusalThatNamesNoEntryGetsNoAddress(t *testing.T) {
	for _, refusal := range []string{
		`{"code":-33501,"message":"This account is not granted to the reagent"}`,
		`{"code":-33502,"message":"This run has no grant to stand on"}`,
	} {
		srv := newGrantServer(t, refusal, `{"route":"@saskia"}`)
		got := handleToolError(refusedAt(t, srv.URL)).Error()
		var said struct{ Message string }
		_ = json.Unmarshal([]byte(refusal), &said)
		if got != said.Message {
			t.Errorf("got:\n%s\nwant the server's sentence:\n%s", got, said.Message)
		}
		if n := len(srv.asked()); n != 1 {
			t.Errorf("%d requests, want the refused call alone", n)
		}
	}
}

// The address is the CYFR's scheme, host and port alone: user
// information in the address the command line was given is never printed.
func TestARefusedGrantsAddressCarriesNoUserInformation(t *testing.T) {
	srv := newGrantServer(t, notGranted, `{"route":"@saskia"}`)
	host := strings.TrimPrefix(srv.URL, "http://")
	want := "r:local.city-greeting has not been granted.\n" +
		"  Grant it in CYFR: open http://" + host + "/a/@saskia/compendium?ref=r:local.city-greeting&setup=true and choose what to grant."
	if got := handleToolError(refusedAt(t, "http://someone:marker@"+host)).Error(); got != want {
		t.Errorf("got:\n%s\nwant:\n%s", got, want)
	}
}

// cyfr run names its profile selector on the refusal, which the hint reads.
func TestRunNamesItsProfileOnARefusedGrant(t *testing.T) {
	srv := newGrantServer(t, notGranted, `{"route":"@saskia"}`)
	flagURL = srv.URL
	t.Cleanup(func() { flagURL = "" })
	cmd := *runCmd
	cmd.SetContext(t.Context())
	if err := cmd.Flags().Set("profile", "staging"); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = cmd.Flags().Set("profile", "") })
	err := cmd.RunE(&cmd, []string{"r:local.city-greeting", "api#greet"})
	want := "r:local.city-greeting has not been granted.\n" +
		"  No page grants a named profile yet: on Compendium (a page of the dev view: Settings, Preferences, Mode), Grant access for r:local.city-greeting makes your default grant, not one for the profile staging."
	if err == nil || err.Error() != want {
		t.Errorf("got:\n%v\nwant:\n%s", err, want)
	}
	if n := len(srv.asked()); n != 1 {
		t.Errorf("%d requests, want the refused run alone", n)
	}
}

// The help that sends a person to the Compendium says where the page is:
// the everyday view's menu and Search leave it out.
func TestHelpThatNamesTheCompendiumSaysWhereThePageIs(t *testing.T) {
	const where = "Compendium (a page of the dev view: Settings, Preferences, Mode)"
	for name, long := range map[string]string{"register": registerCmd.Long, "profile": profileCmd.Long} {
		if !strings.Contains(strings.Join(strings.Fields(long), " "), where) {
			t.Errorf("cyfr %s --help does not say %q:\n%s", name, where, long)
		}
	}
}
