// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtimetest

import (
	"encoding/hex"
	"net/http"
	"strconv"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// ServiceKey is a worker service as CYFR knows it: its id and the worker
// key CYFR derives for it, from which its dispatch key (requests and
// reports) and dispatch seal key (an attempt's keys) come.
type ServiceKey struct {
	ID string
	// Hex is the worker key as the service's settings write it.
	Hex    string
	worker macenvelope.Key
	bytes  []byte
}

// NewServiceKey is a fresh worker key for the service id.
func NewServiceKey(t testing.TB, id string) ServiceKey {
	t.Helper()
	b := randomBytes()
	return ServiceKey{ID: id, Hex: hex.EncodeToString(b), worker: key(t, b), bytes: b}
}

// ServiceKeyOf is the service id's worker key written as keyHex, as its
// settings write it.
func ServiceKeyOf(t testing.TB, id, keyHex string) ServiceKey {
	t.Helper()
	b, err := hex.DecodeString(keyHex)
	if err != nil {
		t.Fatal(err)
	}
	return ServiceKey{ID: id, Hex: keyHex, worker: key(t, b), bytes: b}
}

// Dispatch is the key CYFR signs its requests of the service with and
// verifies its reports under.
func (s ServiceKey) Dispatch() macenvelope.Key { return workerauth.DispatchKey(s.worker) }

// Secrets are the worker key and the keys derived from it as text in every
// form a key is written, which nothing the service says may carry.
func (s ServiceKey) Secrets() []string {
	var out []string
	for _, k := range []macenvelope.Key{s.worker, s.Dispatch(), workerauth.DispatchSealKey(s.worker)} {
		b := k.AppendHex(nil)
		raw, _ := hex.DecodeString(string(b))
		out = append(out, textsOf(raw)...)
	}
	return out
}

// attemptKeysLabel is the label CYFR seals an attempt's keys to
// (workerauth.OpenAttemptKeys opens nothing sealed to another).
const attemptKeysLabel = "cyfr-locus/v1/runtime/attempt-keys"

// SealedKeys are a's keys as CYFR seals them for the service s: its
// attempt in base64url, a dot, and its call key then its seal key sealed
// under s's dispatch seal key to that attempt.
func SealedKeys(t testing.TB, s ServiceKey, a Attempt) string {
	t.Helper()
	attempt := map[string]any{}
	for k, v := range a.Keys.Attempt {
		if n, isCount := v.(uint64); isCount {
			v = int(n)
		}
		attempt[k] = v
	}
	named, err := wirejson.Write(attempt)
	if err != nil {
		t.Fatal(err)
	}
	plain := append(append([]byte{}, a.keyBytes[0]...), a.keyBytes[1]...)
	box, err := macenvelope.Seal(workerauth.DispatchSealKey(s.worker), attemptKeysLabel, workerauth.AttemptFields(), a.Keys.Attempt, plain)
	if err != nil {
		t.Fatal(err)
	}
	return macenvelope.EncodeURL(named) + "." + box
}

// SignRequest is the header CYFR signs a request of the service s with:
// its service, the service's boot, ts in Unix milliseconds and nonce, over
// body, under s's dispatch key.
func SignRequest(t testing.TB, s ServiceKey, service, boot string, ts int64, nonce string, body []byte) string {
	t.Helper()
	header, err := workerauth.Request.Header(s.Dispatch(), macenvelope.Message{
		"service": service, "boot": boot, "ts": uint64(ts), "nonce": nonce,
	}, body)
	if err != nil {
		t.Fatal(err)
	}
	return header
}

// Serves makes h the CYFR of the service s: it verifies s's reports
// (runner_exited and report_events, signed with its dispatch key and
// naming no attempt), and answers them plain.
func (h *Host) Serves(s ServiceKey) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.service = &s
}

// isReport is whether op is one of a worker service's own reports.
func isReport(op string) bool { return op == "runner_exited" || op == "report_events" }

// serveReport verifies a report as CYFR does (its header under the
// service's dispatch key within the window, naming the service, its body
// the one it names) and answers it plain from the test's script, true by
// default.
func (h *Host) serveReport(w http.ResponseWriter, req *http.Request, op, header string, body []byte) {
	h.mu.Lock()
	s := h.service
	h.mu.Unlock()
	if s == nil {
		h.refuse(w, op, "unknown_service", http.StatusUnauthorized)
		return
	}
	p, err := workerauth.Report.Parse(header)
	if err != nil {
		h.refuse(w, op, "malformed", http.StatusUnauthorized)
		return
	}
	ts, _ := p.Message["ts"].(uint64)
	if d := int64(ts) - time.Now().UnixMilli(); d < -workerauth.WindowMs || d > workerauth.WindowMs {
		h.refuse(w, op, "outside_window", http.StatusUnauthorized)
		return
	}
	if !workerauth.Report.VerifyHeader(s.Dispatch(), p.Message, p.BodyHash, p.MAC) || workerauth.VerifyBody(p.BodyHash, body) != nil {
		h.refuse(w, op, "bad_mac", http.StatusUnauthorized)
		return
	}
	if p.Message["service"] != s.ID {
		h.refuse(w, op, "malformed", http.StatusUnauthorized)
		return
	}
	decoded, err := wirejson.Read(body)
	var args map[string]any
	if err == nil {
		_, args, err = workerwire.ReadRequestBody([]string{op}, decoded)
	}
	if err != nil {
		h.refuse(w, op, "malformed", http.StatusBadRequest)
		return
	}
	h.record(Request{Op: op, Args: args, Fields: p.Message, Header: header, Body: body})
	h.mu.Lock()
	script := h.scripts[op]
	h.mu.Unlock()
	a := Ok(true)
	if script != nil {
		a = script(args, Call{Fields: p.Message})
	}
	h.writePlain(w, req, a)
}

// writePlain writes a's answer plain, as CYFR answers a report.
func (h *Host) writePlain(w http.ResponseWriter, req *http.Request, a Answer) {
	if a.after > 0 {
		select {
		case <-time.After(a.after):
		case <-req.Context().Done():
			return
		}
	}
	var plain []byte
	switch a.kind {
	case answerHold:
		select {
		case <-a.hold:
		case <-req.Context().Done():
			return
		}
		h.writePlain(w, req, *a.then)
		return
	case answerStatus:
		w.WriteHeader(a.status)
		_, _ = w.Write(a.raw)
		return
	case answerDrop:
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("not an answer"))
		return
	case answerSealed:
		plain = a.raw
	case answerRefused:
		plain, _ = wirejson.Write(workerwire.Error(a.name, a.fields))
	default:
		plain, _ = wirejson.Write(workerwire.Ok(a.value))
	}
	w.Header().Set("content-length", strconv.Itoa(len(plain)))
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(plain)
}
