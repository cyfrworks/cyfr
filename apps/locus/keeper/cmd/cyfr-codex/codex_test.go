// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"reflect"
	"testing"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// A failed turn's error is typed by its `codexErrorInfo`, a variant by
// name or one carrying an HTTP status, and its kind is the driver's one
// line, whatever Codex's words were.
func TestATurnsErrorIsTypedByItsInfoInTheDriversWords(t *testing.T) {
	sentences := map[string]string{
		"authentication":  "The account or key OpenAI Codex used was refused; check its sign-in on the program's terminal, or a key in its settings",
		"usage_limited":   "OpenAI Codex reported a usage limit used up",
		"rate_limited":    "OpenAI Codex reported a rate limit",
		"timed_out":       "OpenAI Codex's provider did not answer in time",
		"overloaded":      "OpenAI Codex reported its provider overloaded",
		"invalid_request": "OpenAI Codex refused the request as invalid, or its context is full",
		"unknown_model":   "OpenAI Codex does not know the model asked for",
		"provider_error":  "OpenAI Codex reported an error of its provider",
	}
	info := func(info string) string {
		return `{"message":"HARNESS-WORDS unexpected status, sign in at https://example.invalid","codexErrorInfo":` + info + `}`
	}
	status := func(code int) string {
		return info(fmt.Sprintf(`{"responseStreamConnectionFailed":{"httpStatusCode":%d}}`, code))
	}
	for _, c := range []struct{ error, kind string }{
		{info(`"unauthorized"`), "authentication"},
		{status(401), "authentication"},
		{status(403), "authentication"},
		{info(`"usageLimitExceeded"`), "usage_limited"},
		{info(`"sessionBudgetExceeded"`), "usage_limited"},
		{info(`"apiKeySpendLimitExceeded"`), "usage_limited"},
		{info(`"projectSpendLimitExceeded"`), "usage_limited"},
		{info(`"organizationSpendLimitExceeded"`), "usage_limited"},
		{info(`"gatewaySpendLimitExceeded"`), "usage_limited"},
		{status(408), "timed_out"},
		{status(504), "timed_out"},
		{info(`"rateLimitExceeded"`), "rate_limited"},
		{status(429), "rate_limited"},
		{info(`"serverOverloaded"`), "overloaded"},
		{status(503), "overloaded"},
		{status(529), "overloaded"},
		{info(`"badRequest"`), "invalid_request"},
		{info(`"contextWindowExceeded"`), "invalid_request"},
		{info(`"modelNotFound"`), "unknown_model"},
		{info(`"internalServerError"`), "provider_error"},
		{status(500), "provider_error"},
		{info(`null`), "provider_error"},
		{`{"message":"HARNESS-WORDS"}`, "provider_error"},
		{`null`, "provider_error"},
		{``, "provider_error"},
	} {
		kind := errorKind(json.RawMessage(c.error))
		if kind != c.kind || errorSentence(kind) != sentences[c.kind] {
			t.Fatalf("%s is %s, said %q: %s, said %q", c.error, c.kind, sentences[c.kind], kind, errorSentence(kind))
		}
	}
}

// CYFR's system prompt, starting a thread or resuming one, reaches Codex as
// one line, whatever lines it holds, and reads back as it was.
func TestTextOfManyLinesReachesCodexAsOneLine(t *testing.T) {
	text := "first line\nsecond line\r\nthird"
	server := map[string]any{"cyfr": map[string]any{"command": "stub"}}
	thread := "019a0000-0000-7000-8000-00000000aaaa"
	for _, c := range []struct {
		line []byte
		want map[string]any
	}{
		{threadStart("cyfr-thread-1", text, server, brainwire.Config{}, accessChoices[0].Native, nil), map[string]any{"id": "cyfr-thread-1", "method": "thread/start", "params": map[string]any{
			"approvalPolicy": "never", "sandbox": "danger-full-access", "config": map[string]any{"mcp_servers": server}, "developerInstructions": text}}},
		{threadResume("cyfr-thread-1", thread, text, nil, brainwire.Config{}, accessChoices[0].Native, nil), map[string]any{"id": "cyfr-thread-1", "method": "thread/resume", "params": map[string]any{
			"threadId": thread, "approvalPolicy": "never", "sandbox": "danger-full-access", "excludeTurns": true, "developerInstructions": text}}},
	} {
		var got map[string]any
		if bytes.ContainsAny(c.line, "\r\n") || json.Unmarshal(c.line, &got) != nil || !reflect.DeepEqual(got, c.want) {
			t.Fatalf("text of many lines is one line to Codex, read back as it was: %s", c.line)
		}
	}
}
