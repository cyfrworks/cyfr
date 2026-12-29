// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package workerwire is Prima.WorkerWire in Go: the bodies of the worker
// protocol, which cross a home's stream (package locusstream), what a home
// asks and what is asked of it alike. A request body is {"v": 5, "op": <callback>,
// "args": {...}}, written in that order (RequestBody) and read whatever
// the order (ReadRequestBody); an answer is {"v": 5, "ok": value} or
// {"v": 5, "error": <name>, ...} (Ok, Error, ReadAnswer). Prima's module is
// the one definition and contracts/vectors/worker_api.json holds this
// package to it.
package workerwire

import (
	"errors"
	"sort"
	"strings"

	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerapi"
)

const (
	// Version is the wire's version, every body's and answer's v.
	Version = 5
	// MaxBodyBytes is the most bytes a request body spans
	// (Prima.HostAPI.max_body_bytes/0), whichever end asks.
	MaxBodyBytes = 1 << 20
)

var (
	ErrUnknownVersion = errors.New("unknown_version")
	ErrMalformed      = errors.New("malformed")
)

// memoryEnds are the memory limits a report names
// (Prima.HostAPI.memory_ends/0).
var memoryEnds = []string{"cap", "either", "machine"}

// MaxReportAttempts is the most attempts one runner_exited report names:
// as many as fit MaxBodyBytes when every identifier it carries is the
// longest the protocol allows with every byte of it escaped, and its
// memory the longest it may carry.
var MaxReportAttempts = func() int {
	worst := strings.Repeat(`"`, macenvelope.MaxText)
	entry, _ := wirejson.Write(worst)
	longest := ""
	for _, m := range memoryEnds {
		if len(m) > len(longest) {
			longest = m
		}
	}
	empty, _ := wirejson.Write(RequestBody("runner_exited", map[string]any{
		"attempts": []any{}, "member": worst, "memory": longest, "runner": worst,
	}))
	return (MaxBodyBytes - len(empty) + 1) / (len(entry) + 1)
}()

// RequestBody is the request body for callback with args: v, then op,
// then args, in that order as it is written.
func RequestBody(callback string, args any) wirejson.Ordered {
	return wirejson.Ordered{{Name: "v", Value: Version}, {Name: "op", Value: callback}, {Name: "args", Value: args}}
}

// ReadRequestBody is the callback and args a decoded body carries, read as
// a callback of callbacks. The version is read first: an object whose v is
// absent or not the integer Version is ErrUnknownVersion. A body that is
// not an object, has a member besides v, op and args, names no callback of
// callbacks, or whose args is not an object is ErrMalformed.
func ReadRequestBody(callbacks []string, body any) (string, map[string]any, error) {
	o, ok := body.(map[string]any)
	if !ok {
		return "", nil, ErrMalformed
	}
	if !isVersion(o["v"]) {
		return "", nil, ErrUnknownVersion
	}
	op, isText := o["op"].(string)
	args, isObject := o["args"].(map[string]any)
	if len(o) != 3 || !isText || !isObject {
		return "", nil, ErrMalformed
	}
	for _, c := range callbacks {
		if c == op {
			return op, args, nil
		}
	}
	return "", nil, ErrMalformed
}

func isVersion(v any) bool {
	n, ok := wirejson.Uint(v, Version)
	return ok && n == Version
}

// Ok is the answer carrying value: v, then ok.
func Ok(value any) wirejson.Ordered {
	return wirejson.Ordered{{Name: "v", Value: Version}, {Name: "ok", Value: value}}
}

// Error is the answer refusing with name and fields beside it: v, then
// error, then the fields by name; a field named v or error is the answer's
// own, never the caller's.
func Error(name string, fields map[string]any) wirejson.Ordered {
	names := make([]string, 0, len(fields))
	for n := range fields {
		if n != "v" && n != "error" {
			names = append(names, n)
		}
	}
	sort.Strings(names)
	out := wirejson.Ordered{{Name: "v", Value: Version}, {Name: "error", Value: name}}
	for _, n := range names {
		out = append(out, wirejson.Member{Name: n, Value: fields[n]})
	}
	return out
}

// StartRefusal is the answer a start refused for r is given at 503
// (Prima.WorkerAPI's start/3): no_memory with the keeper's held alone for
// a refusal for room that keeps it, and unavailable with the refusal's
// reason and message (Refusal.Fields) for any other, which CYFR reads as
// Prima.WorkerAPI.read_refusal/1 does.
func StartRefusal(r workerapi.Refusal) wirejson.Ordered {
	if r.Reason == "no_memory" && r.Held != nil {
		return Error("no_memory", map[string]any{"held": r.Held})
	}
	return Error("unavailable", r.Fields())
}

// Reading is what an answer says.
type Reading int

const (
	// Lost is no answer at this version, as a client counts an answer
	// that never arrived.
	Lost Reading = iota
	Answered
	Refused
)

// ReadAnswer reads a decoded answer: {"v": 5, "ok": value} and nothing
// else is Answered with value; {"v": 5, "error": name, ...} with a string
// name and no ok is Refused with name and its other members; anything
// else is Lost.
func ReadAnswer(answer any) (r Reading, value any, name string, fields map[string]any) {
	o, ok := answer.(map[string]any)
	if !ok || !isVersion(o["v"]) {
		return Lost, nil, "", nil
	}
	if v, has := o["ok"]; has {
		if len(o) == 2 {
			return Answered, v, "", nil
		}
		return Lost, nil, "", nil
	}
	n, isText := o["error"].(string)
	if !isText {
		return Lost, nil, "", nil
	}
	fields = make(map[string]any, len(o)-2)
	for k, v := range o {
		if k != "v" && k != "error" {
			fields[k] = v
		}
	}
	return Refused, nil, n, fields
}
