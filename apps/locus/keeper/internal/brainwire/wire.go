// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package brainwire is the brain wire, version 21, a driver's side, for
// every brain driver (cmd/cyfr-claude-code, cmd/cyfr-codex, cmd/cyfr-acp):
// contracts/vectors/brain_wire.json defines it (its "comment") and binds this
// package and the holder (Opus.Brain.Wire) to the same lines. Commands come
// from the holder on standard input, events go to it on standard output,
// one JSON object per line, each read strictly. Beside the wire it holds
// what every driver does the same way: a line reader with its bound, the
// harness's process, the loop that serves the wire (serve.go), the
// terminal on which a driver runs its harness, what a program that waits
// for its next work leaves running and begins by itself (rest.go), the program's version,
// floor, install and update (program.go), how it stands (status.go), its
// sign-in (signin.go), and the providers' keys it has no more of than a way to
// ask with them (keys.go).
package brainwire

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/cyfr/locus/keeper/internal/drivers/keyrelay"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
)

const (
	Version      = 21
	MaxLineBytes = 1 << 20
	// MaxLineValues is the most values of a line, however few bytes they are
	// written in. A line nests as deep as any document of the wires
	// (wirejson.MaxDepth).
	MaxLineValues = 1 << 18
	MaxIDBytes    = 256
	MaxList       = 1000
	// MaxDetailBytes bounds an own tool's detail (Detail).
	MaxDetailBytes = 2048
	// MaxQuestionBytes bounds the words of a program's question, its
	// options' and its fields' (the vector's `text`).
	MaxQuestionBytes = 8192
	// MaxOptions bounds a question's options, a form's fields and a field's
	// options.
	MaxOptions = 16
	// What a request made with a provider's key is held to (keys.go): the bytes
	// of its path, how many headers either way and their bytes together, the
	// bytes of one piece of a body and of a request's whole, and how many go on
	// at once.
	MaxPathBytes    = 4096
	MaxHeaders      = 64
	MaxHeadersBytes = 16384
	MaxDataBytes    = 65536
	MaxRequestBytes = 32 << 20
	MaxRequests     = 8
	// What a `status` says of the account, as the program's own account
	// answer does (the vector's `accounts`): an account signed in, a key or
	// another provider's credential set up, no sign-in, none asked for, and
	// no way to say. A `started` and a `refused` may say SignedOut alone.
	SignedIn  = "signed_in"
	KeySet    = "key"
	SignedOut = "signed_out"
	NotNeeded = "not_needed"
	Unknown   = "unknown"
	// How the row's program stands (the vector's `programs`), Unknown among
	// them: one that runs and names no version the driver reads.
	Missing   = "missing"
	Blocked   = "blocked"
	Outdated  = "outdated"
	Available = "available"
	// What an update did (the vector's `changes`), Unknown among them.
	Installed = "installed"
	Changed   = "changed"
	Unchanged = "unchanged"
	// What a `refused` that is no plain refusal says (the vector's
	// `refusals`): the program has no documented way to do it at the version
	// installed; it may have been done, so nobody asks it again; and its own
	// documented removal passed over the session, as it will again.
	Unsupported = "unsupported"
	Uncertain   = "uncertain"
	Skipped     = "skipped"
	// uuidPrefix starts what a post's uuid is derived from.
	uuidPrefix = "cyfr-brain-post\x00"
	// MaxToolsBytes bounds a start's tools as the line writes them
	// (ToolsBytes): three quarters of a line, the rest for what a line
	// carries beside them, a start's instructions first. What one program
	// takes beyond it is its driver's declaration (package drivers).
	MaxToolsBytes = 786432
)

var (
	ErrUnreadable = errors.New("unreadable")
	ErrUnknown    = errors.New("unknown")
	ErrTooLarge   = errors.New("too_large")
)

type fieldType int

const (
	tID fieldType = iota
	tString
	tDetail
	tCount
	tBoolean
	tObject
	tIDs
	tStrings
	tContent
	tTools
	tConfig
	tCounts
	tModels
	tChoices
	tModelCounts
	tPhase
	tErrorType
	tAccounting
	tStop
	tAccount
	tSignedOut
	tProgram
	tChange
	tOffers
	tWhy
	tRefusal
	tKind
	tPlan
	tText
	tQuestionKind
	tOptions
	tAbout
	tForm
	tOutcome
	tFrom
	tKeys
	tProvider
	tMethod
	tPath
	tHeaders
	tData
	tStatus
	tUnsent
)

// Spec is one message: the members it always carries, those it may, and
// the type of each.
type Spec struct {
	fields   []string
	optional []string
	types    map[string]fieldType
}

var configTypes = map[string]fieldType{
	"model":  tString,
	"effort": tString,
	"access": tString,
}

// CountNames are the four counts of a model's usage, in the wire's order.
var CountNames = []string{"input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens"}
var accountings = []string{"complete", "partial", "unavailable"}
var stops = []string{"end_turn", "limit", "cancelled", "error"}
var phases = []string{"start", "end"}
var accounts = []string{SignedIn, KeySet, SignedOut, NotNeeded, Unknown}
var programs = []string{Missing, Blocked, Outdated, Available, Unknown}
var changes = []string{Installed, Changed, Unchanged, Unknown}
var offers = []string{"install", "update"}
var errorTypes = []string{"invalid_request", "authentication", "rate_limited", "usage_limited", "overloaded", "timed_out", "provider_error", "unknown_model"}
var refusals = []string{Unsupported, Uncertain, Skipped}

// Providers are whose key a program may ask with, Methods what it may ask
// with one, and unsents why a request came to nothing (the vector's).
var Providers = []string{"anthropic", "openai", "xai"}
var Methods = []string{"GET", "POST"}
var unsents = []string{keyrelay.Refused, keyrelay.Unfit, keyrelay.Busy, keyrelay.Unreached, keyrelay.Broken}

var mediaTypes = map[string][]string{
	"image":    {"image/jpeg", "image/png", "image/gif", "image/webp"},
	"document": {"application/pdf"},
}
var nativeEvents = []string{"text", "said", "own", "ask", "question", "unasked", "usage", "idle", "error"}

// Kinds are what an own tool's run does (`own.kind`), as its driver reads
// the program's own tool: a tool it does not know is KindOther.
const (
	KindRead   = "read"
	KindEdit   = "edit"
	KindRun    = "run"
	KindSearch = "search"
	KindFetch  = "fetch"
	KindOther  = "other"
)

var kinds = []string{KindRead, KindEdit, KindRun, KindSearch, KindFetch, KindOther}

// What a program's question is (the vector's `question_kinds`): leave to
// run a tool of its own, a pick among its options, or fields to fill.
const (
	QuestionPermission = "permission"
	QuestionChoice     = "choice"
	QuestionForm       = "form"
)

var questionKinds = []string{QuestionPermission, QuestionChoice, QuestionForm}

// What an option of a question is, as the program says it (the vector's
// `option_kinds`).
const (
	AllowOnce    = "allow_once"
	AllowAlways  = "allow_always"
	RejectOnce   = "reject_once"
	RejectAlways = "reject_always"
	OptionOther  = "other"
)

var optionKinds = []string{AllowOnce, AllowAlways, RejectOnce, RejectAlways, OptionOther}

// The types of a form's field (the vector's `field_types`): `enum` takes
// one of its options, `enums` several.
var fieldTypes = []string{"string", "number", "integer", "boolean", "enum", "enums"}

// The formats a string field may name (the vector's `formats`), as the
// programs document them.
var formats = []string{"email", "uri", "date", "date-time"}

// What a reply does (the vector's `outcomes`).
const (
	Chosen    = "chosen"
	Submitted = "submitted"
	Declined  = "declined"
)

var outcomes = []string{Chosen, Submitted, Declined}

// Commands are the messages the holder writes.
var Commands = map[string]Spec{
	"start": {[]string{"t", "gen", "config"}, []string{"session", "system", "pending", "tools", "keys"},
		map[string]fieldType{"gen": tCount, "config": tConfig, "session": tID, "system": tString, "pending": tIDs, "tools": tTools, "keys": tKeys}},
	"work": {[]string{"t", "id", "work"}, nil, map[string]fieldType{"id": tID, "work": tID}},
	"post": {[]string{"t", "id", "work", "content"}, []string{"context"},
		map[string]fieldType{"id": tID, "work": tID, "content": tContent, "context": tContent}},
	"answer": {[]string{"t", "id", "ask", "content", "is_error"}, nil,
		map[string]fieldType{"id": tID, "ask": tID, "content": tString, "is_error": tBoolean}},
	"models": {[]string{"t", "id"}, []string{"keys"}, map[string]fieldType{"id": tID, "keys": tKeys}},
	"forget": {[]string{"t", "id", "session"}, nil, map[string]fieldType{"id": tID, "session": tID}},
	"update": {[]string{"t", "id"}, nil, map[string]fieldType{"id": tID}},
	"status": {[]string{"t", "id"}, []string{"keys"}, map[string]fieldType{"id": tID, "keys": tKeys}},
	"reply": {[]string{"t", "id", "question", "outcome"}, []string{"choice", "form"},
		map[string]fieldType{"id": tID, "question": tID, "outcome": tOutcome, "choice": tID, "form": tObject}},
	"more": {[]string{"t", "id", "bytes"}, nil, map[string]fieldType{"id": tID, "bytes": tCount}},
	"response": {[]string{"t", "id", "status", "headers"}, nil,
		map[string]fieldType{"id": tID, "status": tStatus, "headers": tHeaders}},
	"body": {[]string{"t", "id", "data"}, nil, map[string]fieldType{"id": tID, "data": tData}},
	"over": {[]string{"t", "id"}, []string{"why"}, map[string]fieldType{"id": tID, "why": tUnsent}},
}

// Events are the messages a driver writes.
var Events = map[string]Spec{
	"hello": {[]string{"t", "v", "driver", "boot"}, nil,
		map[string]fieldType{"v": tCount, "driver": tID, "boot": tID}},
	"started": {[]string{"t", "session", "fresh", "held"}, []string{"account", "version"},
		map[string]fieldType{"session": tID, "fresh": tBoolean, "held": tIDs, "account": tSignedOut, "version": tID}},
	"gone":     {[]string{"t"}, nil, map[string]fieldType{}},
	"accepted": {[]string{"t", "id"}, nil, map[string]fieldType{"id": tID}},
	"later":    {[]string{"t", "id"}, nil, map[string]fieldType{"id": tID}},
	"refused": {[]string{"t", "id", "reason"}, []string{"why", "account", "program", "version"},
		map[string]fieldType{"id": tID, "reason": tDetail, "why": tRefusal, "account": tSignedOut, "program": tProgram, "version": tID}},
	"text": {[]string{"t", "gen", "message", "delta"}, []string{"work"},
		map[string]fieldType{"gen": tCount, "work": tID, "message": tID, "delta": tString}},
	"said": {[]string{"t", "gen", "message", "text"}, []string{"work"},
		map[string]fieldType{"gen": tCount, "work": tID, "message": tID, "text": tString}},
	"own": {[]string{"t", "gen", "call", "name", "kind", "phase"}, []string{"work", "detail"},
		map[string]fieldType{"gen": tCount, "work": tID, "call": tID, "name": tString, "kind": tKind, "phase": tPhase, "detail": tDetail}},
	"ask": {[]string{"t", "gen", "ask", "name", "arguments"}, []string{"work"},
		map[string]fieldType{"gen": tCount, "work": tID, "ask": tID, "name": tString, "arguments": tObject}},
	"question": {[]string{"t", "gen", "question", "kind", "decline"}, []string{"work", "text", "options", "form", "about"},
		map[string]fieldType{"gen": tCount, "work": tID, "question": tID, "kind": tQuestionKind, "text": tText, "decline": tBoolean,
			"options": tOptions, "form": tForm, "about": tAbout}},
	"unasked": {[]string{"t", "gen", "question"}, []string{"work"},
		map[string]fieldType{"gen": tCount, "work": tID, "question": tID}},
	"usage": {[]string{"t", "gen", "accounting"}, []string{"work", "result", "total", "models"},
		map[string]fieldType{"gen": tCount, "work": tID, "result": tID, "total": tID, "accounting": tAccounting, "models": tModelCounts}},
	"idle": {[]string{"t", "gen", "answered", "stop"}, []string{"work", "from"},
		map[string]fieldType{"gen": tCount, "work": tID, "answered": tIDs, "stop": tStop, "from": tFrom}},
	"error": {[]string{"t", "gen", "type", "message"}, []string{"work"},
		map[string]fieldType{"gen": tCount, "work": tID, "type": tErrorType, "message": tDetail}},
	"models": {[]string{"t", "id", "models", "access"}, []string{"default"},
		map[string]fieldType{"id": tID, "models": tModels, "access": tChoices, "default": tID}},
	"status": {[]string{"t", "id", "program", "offers"}, []string{"version", "account", "plan", "connections"},
		map[string]fieldType{"id": tID, "program": tProgram, "offers": tOffers, "version": tID, "account": tAccount, "plan": tPlan, "connections": tIDs}},
	"forgot": {[]string{"t", "id", "session"}, nil, map[string]fieldType{"id": tID, "session": tID}},
	"updated": {[]string{"t", "id", "change"}, []string{"before", "after"},
		map[string]fieldType{"id": tID, "change": tChange, "before": tID, "after": tID}},
	"woke":       {[]string{"t"}, nil, map[string]fieldType{}},
	"background": {[]string{"t", "on"}, nil, map[string]fieldType{"on": tIDs}},
	"ending":     {[]string{"t", "why"}, nil, map[string]fieldType{"why": tWhy}},
	"request": {[]string{"t", "id", "provider", "method", "path", "headers", "bytes"}, nil,
		map[string]fieldType{"id": tID, "provider": tProvider, "method": tMethod, "path": tPath, "headers": tHeaders, "bytes": tCount}},
	"more":    {[]string{"t", "id", "bytes"}, nil, map[string]fieldType{"id": tID, "bytes": tCount}},
	"body":    {[]string{"t", "id", "data"}, nil, map[string]fieldType{"id": tID, "data": tData}},
	"dropped": {[]string{"t", "id"}, nil, map[string]fieldType{"id": tID}},
}

// ReadLine reads one line as a message of `messages`: its members raw,
// once it holds exactly its message's members, each of its type.
func ReadLine(line []byte, messages map[string]Spec) (string, map[string]json.RawMessage, error) {
	if len(line) > MaxLineBytes {
		return "", nil, ErrTooLarge
	}
	if depth, values := wirejson.Measure(line); depth > wirejson.MaxDepth || values > MaxLineValues {
		return "", nil, ErrTooLarge
	}
	if !utf8.Valid(line) {
		return "", nil, ErrUnreadable
	}
	var members map[string]json.RawMessage
	if err := StrictUnmarshal(line, &members); err != nil || members == nil {
		return "", nil, ErrUnreadable
	}
	var t string
	if raw, ok := members["t"]; !ok || json.Unmarshal(raw, &t) != nil {
		return "", nil, ErrUnreadable
	}
	s, ok := messages[t]
	if !ok {
		return t, nil, ErrUnknown
	}
	if !messageOK(t, members, s) {
		return t, nil, ErrUnreadable
	}
	return t, members, nil
}

// StrictUnmarshal decodes one JSON value and nothing after it: the line
// must end, white space apart, where the value does. Whatever follows it,
// a stray `]` or `}` that does not read as a value included, refuses the
// line.
func StrictUnmarshal(data []byte, v any) error {
	decoder := json.NewDecoder(bytes.NewReader(data))
	if err := decoder.Decode(v); err != nil {
		return err
	}
	var rest json.RawMessage
	if err := decoder.Decode(&rest); err != io.EOF {
		return ErrUnreadable
	}
	return nil
}

// UntilWords say when a limit lifts by a reset the program gave as a
// field, `resets` its Unix time in seconds: "it lifts at 11:16 UTC on 24
// November 2026". The person's time zone is not the box's to know, so the
// time is UTC. A driver asks it only of a reset the program named.
func UntilWords(resets int64) string {
	return "it lifts at " + time.Unix(resets, 0).UTC().Format("15:04 UTC on 2 January 2006")
}

// Reason is the text of a refusal or a turn's error: the driver's one-line
// `kind`, then the program's own words, its output's last lines, after a
// colon; the kind alone, ended, when the program said nothing. The words
// are plain text (plain) and the whole, cutMark included, is at most
// MaxDetailBytes bytes. Text that is not UTF-8 reads with each stray byte
// as U+FFFD.
func Reason(kind string, words []byte) string {
	return reasonWithin(kind, words, MaxDetailBytes)
}

// reasonWithin is Reason held to `bound` bytes. The driver cannot mask a
// credential and the holder knows one by its head, so no cut takes a head
// and leaves its value. Words past the bound lose whole units from their
// start, where a program says least about why it stopped: a unit is a line
// with its continuations, each line after it that begins with a space or a
// tab or is blank (a folded header's value among them). cutMark then stands
// on a line of its own where the units stood. When the one last unit alone
// is past the bound, it keeps its start and loses its end, cut between two
// characters, cutMark at the end: a value cut at its tail still follows its
// head. The wire's vector holds examples (its "reason_cut").
func reasonWithin(kind string, words []byte, bound int) string {
	text := strings.TrimSpace(plain(strings.ToValidUTF8(string(words), "\uFFFD")))
	if text == "" {
		return kind + "."
	}
	lead := kind + ": "
	room := bound - len(lead)
	if len(text) <= room {
		return lead + text
	}
	last := 0
	for i := 1; i < len(text); i++ {
		if text[i-1] != '\n' || text[i] == ' ' || text[i] == '\t' || text[i] == '\n' {
			continue
		}
		if len(text)-i <= room-len(cutMark)-1 {
			return lead + cutMark + "\n" + text[i:]
		}
		last = i
	}
	if last > 0 {
		lead, room = lead+cutMark+"\n", room-len(cutMark)-1
	}
	text = text[last:]
	cut := max(room-len(cutMark), 0)
	for cut > 0 && !utf8.RuneStart(text[cut]) {
		cut--
	}
	return lead + text[:cut] + cutMark
}

// held is a whole `sentence` of a driver's as plain text within
// MaxDetailBytes, however it was put together: past them it is cut as Reason
// cuts one, its kind kept, and one of no kind loses its end.
func held(sentence string) string {
	sentence = plain(strings.ToValidUTF8(sentence, "\uFFFD"))
	if len(sentence) <= MaxDetailBytes {
		return sentence
	}
	if kind, words, ok := strings.Cut(sentence, ": "); ok && len(kind) < MaxDetailBytes/2 {
		return Reason(kind, []byte(words))
	}
	return cutAt(sentence, MaxDetailBytes-len(cutMark)) + cutMark
}

// maskMarker stands where whoever carries a line masked a credential in it.
const maskMarker = "[REDACTED]"

// cutMark stands in a reason for the words a cut left out.
const cutMark = "…"

// plain is a program's words with a terminal's control sequences taken
// out, a CSI (ESC [, its parameters, its final byte), an OSC (ESC ], to a
// BEL or ESC \) and any other escape (ESC, its intermediates, its final
// byte), and every control character but a newline and a tab (C0, DEL,
// C1), so no reader of a reason has to.
func plain(text string) string {
	var b strings.Builder
	for i := 0; i < len(text); {
		r, size := utf8.DecodeRuneInString(text[i:])
		switch {
		case r == 0x1b:
			size = escape(text[i:])
		case r == '\n' || r == '\t':
			b.WriteRune(r)
		case r < 0x20 || r >= 0x7f && r <= 0x9f:
		default:
			b.WriteString(text[i : i+size])
		}
		i += size
	}
	return b.String()
}

// escape is the length of the terminal sequence `s` starts with, its ESC
// first: an unended one runs to the end of `s`.
func escape(s string) int {
	j := 1
	switch {
	case len(s) > 1 && s[1] == '[':
		for j = 2; j < len(s) && s[j] >= 0x20 && s[j] <= 0x3f; j++ {
		}
		if j < len(s) && s[j] >= 0x40 && s[j] <= 0x7e {
			j++
		}
	case len(s) > 1 && s[1] == ']':
		for j = 2; j < len(s); j++ {
			if s[j] == 0x07 {
				return j + 1
			}
			if s[j] == 0x1b && j+1 < len(s) && s[j+1] == '\\' {
				return j + 2
			}
		}
	default:
		for ; j < len(s) && s[j] >= 0x20 && s[j] <= 0x2f; j++ {
		}
		if j < len(s) && s[j] >= 0x30 && s[j] <= 0x7e {
			j++
		}
	}
	return j
}

// Str is a member a read message holds as a string, or "".
func Str(members map[string]json.RawMessage, name string) string {
	var s string
	_ = json.Unmarshal(members[name], &s)
	return s
}

func messageOK(t string, members map[string]json.RawMessage, s Spec) bool {
	for _, field := range s.fields {
		if _, ok := members[field]; !ok {
			return false
		}
	}
	for name, raw := range members {
		if name == "t" {
			continue
		}
		ft, ok := s.types[name]
		if !ok || !ofType(ft, raw) {
			return false
		}
	}
	if t == "usage" {
		_, result := members["result"]
		_, total := members["total"]
		_, models := members["models"]
		return result != total && models != OneOf(members["accounting"], []string{"unavailable"})
	}
	switch t {
	case "question":
		return questionOK(members)
	case "reply":
		return replyOK(members)
	case "status":
		return statusOK(members)
	case "refused":
		return refusedOK(members)
	case "updated":
		return updatedOK(members)
	}
	return true
}

// questionOK says whether a question's members stand together: words and
// options beside a permission or a choice, a form beside a form alone, its
// words only where the program gives some beyond its fields, and what it
// is about beside a permission alone.
func questionOK(members map[string]json.RawMessage) bool {
	has := func(name string) bool { _, ok := members[name]; return ok }
	switch Str(members, "kind") {
	case QuestionPermission:
		return has("text") && has("options") && !has("form")
	case QuestionChoice:
		return has("text") && has("options") && !has("form") && !has("about")
	case QuestionForm:
		return has("form") && !has("options") && !has("about")
	}
	return false
}

// replyOK says whether a reply's members stand together: a choice beside
// chosen, a form beside submitted, and neither beside declined.
func replyOK(members map[string]json.RawMessage) bool {
	_, choice := members["choice"]
	_, form := members["form"]
	switch Str(members, "outcome") {
	case Chosen:
		return choice && !form
	case Submitted:
		return form && !choice
	case Declined:
		return !choice && !form
	}
	return false
}

// statusOK says whether a status's members stand together as the wire
// says: a version exactly beside a program that named one, an account
// beside an available one alone, a plan beside an account and connections
// beside a key.
func statusOK(members map[string]json.RawMessage) bool {
	program, account := Str(members, "program"), Str(members, "account")
	has := func(name string) bool { _, ok := members[name]; return ok }
	return namedOK(members) &&
		(!has("account") || program == Available) &&
		(!has("plan") || account == SignedIn) &&
		(!has("connections") || account == KeySet)
}

// refusedOK says whether a refusal's members stand together: a version as
// namedOK has it, and a why beside no account and no program.
func refusedOK(members map[string]json.RawMessage) bool {
	has := func(name string) bool { _, ok := members[name]; return ok }
	return namedOK(members) && !(has("why") && (has("account") || has("program")))
}

// namedOK says whether an event names a version exactly beside a program
// that named one.
func namedOK(members map[string]json.RawMessage) bool {
	program := Str(members, "program")
	_, named := members["version"]
	return named == (program == Outdated || program == Available)
}

// updatedOK says whether an update's versions are the ones its change
// says.
func updatedOK(members map[string]json.RawMessage) bool {
	before, after := Str(members, "before"), Str(members, "after")
	switch Str(members, "change") {
	case Installed:
		return before == "" && after != ""
	case Unchanged:
		return before != "" && before == after
	case Changed:
		return before != "" && after != "" && before != after
	}
	return after == ""
}

// written is how long s was at the least as its driver wrote it. A credential
// in it is masked on its way to the holder, which makes a short one longer.
func written(s string) int {
	return len(s) - strings.Count(s, maskMarker)*(len(maskMarker)-1)
}

func ofType(ft fieldType, raw json.RawMessage) bool {
	switch ft {
	case tID:
		var s string
		return json.Unmarshal(raw, &s) == nil && IsID(s) && isString(raw)
	case tString:
		var s string
		return isString(raw) && json.Unmarshal(raw, &s) == nil
	case tDetail:
		var s string
		return isString(raw) && json.Unmarshal(raw, &s) == nil && written(s) <= MaxDetailBytes
	case tCount:
		return IsCount(raw)
	case tBoolean:
		var b bool
		return (string(raw) == "true" || string(raw) == "false") && json.Unmarshal(raw, &b) == nil
	case tObject:
		var m map[string]json.RawMessage
		return json.Unmarshal(raw, &m) == nil && m != nil
	case tIDs:
		return listOf(raw, func(r json.RawMessage) bool { return ofType(tID, r) })
	case tStrings:
		return listOf(raw, func(r json.RawMessage) bool { return ofType(tString, r) })
	case tContent:
		return listOf(raw, BlockOK)
	case tTools:
		return listOf(raw, toolOK)
	case tModels:
		return listOf(raw, modelOK)
	case tChoices:
		return listOf(raw, idNameOK)
	case tModelCounts:
		return listOf(raw, modelCountsOK)
	case tConfig:
		var m map[string]json.RawMessage
		if json.Unmarshal(raw, &m) != nil || m == nil {
			return false
		}
		for name, value := range m {
			ct, ok := configTypes[name]
			if !ok || !ofType(ct, value) {
				return false
			}
		}
		return true
	case tCounts:
		var m map[string]json.RawMessage
		if json.Unmarshal(raw, &m) != nil || len(m) != len(CountNames) {
			return false
		}
		for _, name := range CountNames {
			value, ok := m[name]
			if !ok || !IsCount(value) {
				return false
			}
		}
		return true
	case tPhase:
		return OneOf(raw, phases)
	case tErrorType:
		return OneOf(raw, errorTypes)
	case tAccounting:
		return OneOf(raw, accountings)
	case tStop:
		return OneOf(raw, stops)
	case tAccount:
		return OneOf(raw, accounts)
	case tSignedOut:
		return OneOf(raw, []string{SignedOut})
	case tProgram:
		return OneOf(raw, programs)
	case tChange:
		return OneOf(raw, changes)
	case tOffers:
		return eachOnce(raw, offers)
	case tWhy:
		return OneOf(raw, whyCodes())
	case tRefusal:
		return OneOf(raw, refusals)
	case tKind:
		return OneOf(raw, kinds)
	case tText:
		var s string
		return isString(raw) && json.Unmarshal(raw, &s) == nil && written(s) <= MaxQuestionBytes
	case tQuestionKind:
		return OneOf(raw, questionKinds)
	case tOutcome:
		return OneOf(raw, outcomes)
	case tOptions:
		return boundedList(raw, MaxOptions, "id", optionOK)
	case tAbout:
		return aboutOK(raw)
	case tFrom:
		m, ok := objectOf(raw, "name", "text")
		return ok && ofType(tID, m["name"]) && isString(m["text"])
	case tForm:
		m, ok := objectOf(raw, "fields")
		return ok && boundedList(m["fields"], MaxOptions, "name", fieldOK)
	case tPlan:
		var s string
		return isString(raw) && json.Unmarshal(raw, &s) == nil && IsPlan(s)
	case tKeys:
		return eachOnce(raw, Providers)
	case tProvider:
		return OneOf(raw, Providers)
	case tMethod:
		return OneOf(raw, Methods)
	case tUnsent:
		return OneOf(raw, unsents)
	case tPath:
		var s string
		return isString(raw) && json.Unmarshal(raw, &s) == nil && isPath(s)
	case tHeaders:
		return headersOK(raw)
	case tData:
		var s string
		if !isString(raw) || json.Unmarshal(raw, &s) != nil {
			return false
		}
		data, err := base64.StdEncoding.Strict().DecodeString(s)
		return err == nil && len(data) > 0 && len(data) <= MaxDataBytes && !strings.ContainsAny(s, "\r\n")
	case tStatus:
		var n uint64
		return IsCount(raw) && json.Unmarshal(raw, &n) == nil && n >= 200 && n <= 599
	}
	return false
}

// eachOnce is a list of some of `allowed`, none of them twice.
func eachOnce(raw json.RawMessage, allowed []string) bool {
	seen := map[string]bool{}
	return listOf(raw, func(r json.RawMessage) bool {
		again := seen[string(r)]
		seen[string(r)] = true
		return !again && OneOf(r, allowed)
	})
}

// isPath is a path and its query past a provider's base address: printable
// ASCII from its first `/`, with no fragment and nothing a reader of URLs
// takes for a `/`.
func isPath(s string) bool {
	if len(s) == 0 || len(s) > MaxPathBytes || s[0] != '/' {
		return false
	}
	return strings.IndexFunc(s, func(r rune) bool { return r <= ' ' || r > '~' || r == '#' || r == '\\' }) < 0
}

// headersOK is a request's headers or a response's: each a name in lowercase
// and a value of one line, together within their bounds.
func headersOK(raw json.RawMessage) bool {
	var headers []keyrelay.Header
	if !listOf(raw, func(r json.RawMessage) bool {
		m, ok := objectOf(r, "name", "value")
		return ok && isString(m["name"]) && isString(m["value"])
	}) || json.Unmarshal(raw, &headers) != nil {
		return false
	}
	return HeadersFit(headers)
}

// HeadersFit says whether the wire carries `headers`.
func HeadersFit(headers []keyrelay.Header) bool {
	size := 0
	for _, h := range headers {
		size += len(h.Name) + len(h.Value)
		name := func(r rune) bool { return !(r >= 'a' && r <= 'z' || r >= '0' && r <= '9' || r == '-' || r == '_') }
		value := func(r rune) bool { return r != '\t' && (r < ' ' || r > '~') }
		if h.Name == "" || len(h.Name) > 128 || strings.IndexFunc(h.Name, name) >= 0 || strings.IndexFunc(h.Value, value) >= 0 {
			return false
		}
	}
	return len(headers) <= MaxHeaders && size <= MaxHeadersBytes
}

// IsPlan is a plan word the wire carries: 1 to 32 bytes of letters,
// digits, spaces, `_` and `-`, so an email or an address never passes as
// one.
func IsPlan(s string) bool {
	if s == "" || len(s) > 32 {
		return false
	}
	for _, r := range s {
		if !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || r == ' ' || r == '_' || r == '-') {
			return false
		}
	}
	return true
}

// IsID is an id the wire takes: a non-empty string of at most
// MaxIDBytes bytes.
func IsID(s string) bool { return s != "" && len(s) <= MaxIDBytes }

// CallID is an own tool's `call` for the harness's id of that run: the id
// as written when the wire takes it, a newline in it included, or else one
// derived from it, the same for the same id.
func CallID(native string) string {
	if IsID(native) {
		return native
	}
	sum := sha256.Sum256([]byte(native))
	return "call-" + hex.EncodeToString(sum[:16])
}

// Detail is what an own tool's `detail` carries of text: the text, cut
// between two characters to at most MaxDetailBytes bytes. Text that is
// not UTF-8 reads with each stray byte as U+FFFD first.
func Detail(text string) string {
	return cutAt(strings.ToValidUTF8(text, "\uFFFD"), MaxDetailBytes)
}

// cutAt is text, cut between two characters to at most `bound` bytes.
func cutAt(text string, bound int) string {
	if len(text) <= bound {
		return text
	}
	cut := bound
	for cut > 0 && !utf8.RuneStart(text[cut]) {
		cut--
	}
	return text[:cut]
}

// InputDetail is a tool's detail from its input, what the run does: its
// command, the string at the member `command` names where the program
// puts one, else what it acts on, the string at `subject` (a path), or
// else the input as compact JSON; none for an input that is no object or
// an empty one. A driver asks it only of a call whose frames say what tool
// it is.
func InputDetail(input json.RawMessage, command, subject string) string {
	var m map[string]json.RawMessage
	if json.Unmarshal(input, &m) != nil || len(m) == 0 {
		return ""
	}
	for _, key := range []string{command, subject} {
		var s string
		if key != "" && json.Unmarshal(m[key], &s) == nil && s != "" {
			return Detail(s)
		}
	}
	var b bytes.Buffer
	if json.Compact(&b, input) != nil {
		return ""
	}
	return Detail(b.String())
}

// Change is one file's change as a harness shows it: its path and its text
// before and after.
type Change struct{ Path, Old, New string }

// ChangeDetail is a tool's detail from the changes it made, what the run
// did: each change's path, then its lines that differ, the old with `-`
// and the new with `+`, the lines both texts open and close with left out.
func ChangeDetail(changes []Change) string {
	var b strings.Builder
	for i, c := range changes {
		if i > 0 {
			b.WriteByte('\n')
		}
		b.WriteString(c.Path)
		old, now := textLines(c.Old), textLines(c.New)
		for len(old) > 0 && len(now) > 0 && old[0] == now[0] {
			old, now = old[1:], now[1:]
		}
		for len(old) > 0 && len(now) > 0 && old[len(old)-1] == now[len(now)-1] {
			old, now = old[:len(old)-1], now[:len(now)-1]
		}
		for _, line := range old {
			b.WriteString("\n-" + line)
		}
		for _, line := range now {
			b.WriteString("\n+" + line)
		}
		if b.Len() > MaxDetailBytes {
			break
		}
	}
	return Detail(b.String())
}

// textLines are a text's lines, a last newline ending the last of them.
func textLines(text string) []string {
	if text == "" {
		return nil
	}
	return strings.Split(strings.TrimSuffix(text, "\n"), "\n")
}

func isString(raw json.RawMessage) bool { return len(raw) > 0 && raw[0] == '"' }

// isNumber says whether a member is a JSON number: neither null nor any
// other kind of value.
func isNumber(raw json.RawMessage) bool {
	raw = bytes.TrimSpace(raw)
	return len(raw) > 0 && (raw[0] == '-' || (raw[0] >= '0' && raw[0] <= '9'))
}

// IsCount is a whole number from 0, written as JSON writes one.
func IsCount(raw json.RawMessage) bool {
	if len(raw) == 0 || len(raw) > 20 {
		return false
	}
	for i, c := range raw {
		if c < '0' || c > '9' || (i == 0 && c == '0' && len(raw) > 1) {
			return false
		}
	}
	var n uint64
	return json.Unmarshal(raw, &n) == nil
}

// OneOf is a JSON string that is one of `allowed`.
func OneOf(raw json.RawMessage, allowed []string) bool {
	var s string
	if !isString(raw) || json.Unmarshal(raw, &s) != nil {
		return false
	}
	for _, a := range allowed {
		if s == a {
			return true
		}
	}
	return false
}

func listOf(raw json.RawMessage, entryOK func(json.RawMessage) bool) bool {
	if len(raw) == 0 || raw[0] != '[' {
		return false
	}
	var entries []json.RawMessage
	if json.Unmarshal(raw, &entries) != nil || len(entries) > MaxList {
		return false
	}
	for _, entry := range entries {
		if !entryOK(entry) {
			return false
		}
	}
	return true
}

func objectOf(raw json.RawMessage, keys ...string) (map[string]json.RawMessage, bool) {
	var m map[string]json.RawMessage
	if json.Unmarshal(raw, &m) != nil || m == nil || len(m) != len(keys) {
		return nil, false
	}
	for _, key := range keys {
		if _, ok := m[key]; !ok {
			return nil, false
		}
	}
	return m, true
}

// BlockOK is one content block the wire takes: text, or an image or a
// document of a media type it names.
func BlockOK(raw json.RawMessage) bool {
	if m, ok := objectOf(raw, "type", "text"); ok {
		return OneOf(m["type"], []string{"text"}) && ofType(tString, m["text"])
	}
	m, ok := objectOf(raw, "type", "media_type", "data")
	if !ok {
		return false
	}
	var kind string
	if json.Unmarshal(m["type"], &kind) != nil {
		return false
	}
	allowed, known := mediaTypes[kind]
	return known && OneOf(m["media_type"], allowed) && ofType(tString, m["data"])
}

func toolOK(raw json.RawMessage) bool {
	m, ok := objectOf(raw, "name", "description", "parameters")
	if !ok {
		return false
	}
	var name string
	return ofType(tString, m["name"]) && json.Unmarshal(m["name"], &name) == nil &&
		len(name) >= 1 && len(name) <= 128 && ofType(tString, m["description"]) && ofType(tObject, m["parameters"])
}

// ToolsBytes is what tools take of a line, in the list a start carries
// them in: at most MaxToolsBytes.
func ToolsBytes(tools []Tool) (int, error) {
	list, err := Marshal(tools)
	return len(list), err
}

// boundedList says whether raw is a list of 1 to most entries, each
// entryOK, whose member `key` names each once.
func boundedList(raw json.RawMessage, most int, key string, entryOK func(json.RawMessage) bool) bool {
	var entries []map[string]json.RawMessage
	if len(raw) == 0 || raw[0] != '[' || json.Unmarshal(raw, &entries) != nil || len(entries) == 0 || len(entries) > most {
		return false
	}
	seen := map[string]bool{}
	for _, entry := range entries {
		raw, _ := json.Marshal(entry)
		name := Str(entry, key)
		if entry == nil || !entryOK(raw) || seen[name] {
			return false
		}
		seen[name] = true
	}
	return true
}

// optionOK is one option of a question: the program's id and words for it
// and what it is.
func optionOK(raw json.RawMessage) bool {
	m, ok := objectOf(raw, "id", "label", "is")
	return ok && ofType(tID, m["id"]) && ofType(tText, m["label"]) && OneOf(m["is"], optionKinds)
}

// aboutOK is the program's own tool a permission is for, as `own` names
// one.
func aboutOK(raw json.RawMessage) bool {
	m, ok := objectOf(raw, "name", "kind", "detail")
	if !ok {
		m, ok = objectOf(raw, "name", "kind")
	}
	_, detail := m["detail"]
	return ok && ofType(tString, m["name"]) && ofType(tKind, m["kind"]) && (!detail || ofType(tDetail, m["detail"]))
}

// fieldOK is one field of a form: its name, the words it shows, its type,
// and what may stand beside that type, its limits among them.
func fieldOK(raw json.RawMessage) bool {
	var m map[string]json.RawMessage
	if json.Unmarshal(raw, &m) != nil || m == nil {
		return false
	}
	known := map[string]fieldType{"name": tID, "title": tText, "type": tString, "description": tText, "required": tBoolean,
		"secret": tBoolean, "other": tBoolean, "min_length": tCount, "max_length": tCount, "min_items": tCount, "max_items": tCount}
	for name, value := range m {
		if name == "options" || name == "minimum" || name == "maximum" || name == "format" {
			continue
		}
		ft, ok := known[name]
		if !ok || !ofType(ft, value) {
			return false
		}
	}
	if _, ok := m["name"]; !ok {
		return false
	}
	if _, ok := m["title"]; !ok || !OneOf(m["type"], fieldTypes) {
		return false
	}
	pick := OneOf(m["type"], []string{"enum", "enums"})
	_, options := m["options"]
	_, secret := m["secret"]
	_, other := m["other"]
	if options != pick || (secret && Str(m, "type") != "string") || (other && !pick) || !limitsOK(m) {
		return false
	}
	return !options || boundedList(m["options"], MaxOptions, "value", func(raw json.RawMessage) bool {
		o, ok := objectOf(raw, "value", "label")
		return ok && ofType(tText, o["value"]) && ofType(tText, o["label"])
	})
}

// limitsOK says whether a field's limits stand beside its type alone, each
// least at most its most: a number's beside a number or an integer, a
// length and a format beside a string, a count of picks beside an enums.
func limitsOK(m map[string]json.RawMessage) bool {
	typ := Str(m, "type")
	beside := map[string]bool{
		"minimum": typ == "number" || typ == "integer", "maximum": typ == "number" || typ == "integer",
		"min_length": typ == "string", "max_length": typ == "string", "format": typ == "string",
		"min_items": typ == "enums", "max_items": typ == "enums",
	}
	for name, ok := range beside {
		if _, has := m[name]; has && !ok {
			return false
		}
	}
	if f, has := m["format"]; has && !OneOf(f, formats) {
		return false
	}
	least, most := map[string]float64{}, map[string]float64{}
	for _, pair := range [][2]string{{"minimum", "maximum"}, {"min_length", "max_length"}, {"min_items", "max_items"}} {
		for i, name := range pair {
			raw, has := m[name]
			if !has {
				continue
			}
			var n float64
			if !isNumber(raw) || json.Unmarshal(raw, &n) != nil {
				return false
			}
			if i == 0 {
				least[pair[0]] = n
			} else {
				most[pair[0]] = n
			}
		}
		l, hasL := least[pair[0]]
		h, hasH := most[pair[0]]
		if hasL && hasH && l > h {
			return false
		}
	}
	return true
}

func idNameOK(raw json.RawMessage) bool {
	m, ok := objectOf(raw, "id", "name")
	return ok && ofType(tID, m["id"]) && ofType(tString, m["name"])
}

func modelOK(raw json.RawMessage) bool {
	m, ok := objectOf(raw, "id", "name", "efforts")
	return ok && ofType(tID, m["id"]) && ofType(tString, m["name"]) && ofType(tStrings, m["efforts"])
}

func modelCountsOK(raw json.RawMessage) bool {
	m, ok := objectOf(raw, "model", "counts")
	return ok && ofType(tID, m["model"]) && ofType(tCounts, m["counts"])
}

// Block is one content block of a read command.
type Block struct {
	Type      string `json:"type"`
	Text      string `json:"text"`
	MediaType string `json:"media_type"`
	Data      string `json:"data"`
}

// Tool is one of CYFR's tools a read command names.
type Tool struct {
	Name        string          `json:"name"`
	Description string          `json:"description"`
	Parameters  json.RawMessage `json:"parameters"`
}

// Config is a start's configuration: absent members are the harness's
// defaults, and an absent Access the driver's first listed choice.
type Config struct {
	Model  string  `json:"model"`
	Effort string  `json:"effort"`
	Access *string `json:"access"`
}

// Model is one model a driver lists: its id, the name a person reads and
// the efforts that model takes.
type Model struct {
	ID      string   `json:"id"`
	Name    string   `json:"name"`
	Efforts []string `json:"efforts"`
}

// AppendModel is `models` with a harness's model added, its efforts each
// once in the harness's order, as far as the wire takes them: a model with
// no id the wire takes, or one past the list's bound, is left out.
func AppendModel(models []Model, id, name string, efforts []string) []Model {
	if !IsID(id) || len(models) >= MaxList {
		return models
	}
	m := Model{ID: id, Name: name, Efforts: []string{}}
	seen := map[string]bool{}
	for _, effort := range efforts {
		if effort != "" && !seen[effort] && len(m.Efforts) < MaxList {
			seen[effort] = true
			m.Efforts = append(m.Efforts, effort)
		}
	}
	return append(models, m)
}

// Choice is one access choice a driver lists: the id a start's
// config.access names, and the words a person reads.
type Choice struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

// Access is one access choice of a driver's, with the native settings N
// it starts and resumes its harness with. A `models` answer lists it as
// its Choice alone.
type Access[N any] struct {
	Choice
	Native N `json:"-"`
}

// Choose is the access of `listed` a start's config names: the first
// when it names none, and false when it names one not listed.
func Choose[N any](listed []Access[N], access *string) (Access[N], bool) {
	if access == nil {
		return listed[0], true
	}
	for _, a := range listed {
		if a.ID == *access {
			return a, true
		}
	}
	return Access[N]{}, false
}

// ModelCounts are one model's counts in a `usage` event.
type ModelCounts struct {
	Model  string            `json:"model"`
	Counts map[string]uint64 `json:"counts"`
}

// Event is one event as a driver writes it: its members in order, `t`
// first.
type Event struct {
	members []member
}

type member struct {
	name  string
	value any
}

// NewEvent is an event of type t with no other member yet.
func NewEvent(t string) *Event { return &Event{members: []member{{"t", t}}} }

// Set sets a member.
func (e *Event) Set(name string, value any) *Event {
	e.members = append(e.members, member{name, value})
	return e
}

// SetOptional sets an optional member when it has a value.
func (e *Event) SetOptional(name, value string) *Event {
	if value != "" {
		e.Set(name, value)
	}
	return e
}

// get is a member's value, nil for one not set.
func (e *Event) get(name string) any {
	for _, m := range e.members {
		if m.name == name {
			return m.value
		}
	}
	return nil
}

// explains names the member of an event that says why something was not done
// or failed, whose words come from many places.
var explains = map[string]string{"refused": "reason", "error": "message"}

// hold holds what the event explains to its bound.
func (e *Event) hold() {
	t, _ := e.get("t").(string)
	for i, m := range e.members {
		if said, ok := m.value.(string); ok && m.name == explains[t] {
			e.members[i].value = held(said)
		}
	}
}

func (e *Event) MarshalJSON() ([]byte, error) {
	var b bytes.Buffer
	b.WriteByte('{')
	for i, m := range e.members {
		if i > 0 {
			b.WriteByte(',')
		}
		name, _ := json.Marshal(m.name)
		value, err := Marshal(m.value)
		if err != nil {
			return nil, err
		}
		b.Write(name)
		b.WriteByte(':')
		b.Write(value)
	}
	b.WriteByte('}')
	return b.Bytes(), nil
}

// Marshal writes JSON as the wire reads it: without HTML escaping, so a
// line's text is the text.
func Marshal(v any) ([]byte, error) {
	var b bytes.Buffer
	encoder := json.NewEncoder(&b)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(v); err != nil {
		return nil, err
	}
	return bytes.TrimRight(b.Bytes(), "\n"), nil
}

// EncodeEvent is the line an event is written as, once it reads as an
// event of the wire.
func EncodeEvent(e *Event) ([]byte, error) {
	line, err := Marshal(e)
	if err != nil {
		return nil, err
	}
	if _, _, err := ReadLine(line, Events); err != nil {
		return nil, fmt.Errorf("an event the wire does not read: %w", err)
	}
	return line, nil
}

// PostUUID is the uuid a post's input to the harness carries, derived
// from the post's id (the vector file's `uuid`).
func PostUUID(id string) string {
	sum := sha256.Sum256([]byte(uuidPrefix + id))
	return uuidForm(sum[:16])
}

// NewUUID is a random uuid, version 4.
func NewUUID() string {
	b := make([]byte, 16)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return uuidForm(b)
}

func uuidForm(b []byte) string {
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	h := hex.EncodeToString(b)
	return h[0:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:32]
}

// RandomHex is n random bytes in hex: a driver process's boot.
func RandomHex(n int) string {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return hex.EncodeToString(b)
}

// IsUUID is a uuid in lowercase 8-4-4-4-12 form, as both harnesses name
// their sessions.
func IsUUID(s string) bool {
	if len(s) != 36 {
		return false
	}
	for i, c := range s {
		switch i {
		case 8, 13, 18, 23:
			if c != '-' {
				return false
			}
		default:
			if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
				return false
			}
		}
	}
	return true
}
