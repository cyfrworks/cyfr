// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"bytes"
	"os/exec"
	"reflect"
	"strconv"
	"strings"
	"testing"
	"unicode/utf16"
)

// A tool's result longer than Claude Code takes from one call is cut to
// fit with a note inside the bound saying how much was left out, counted
// in UTF-16 code units as the harness counts; one within it is whole.
func TestAResultPastWhatClaudeCodeTakesIsCutWithANoteWithinIt(t *testing.T) {
	whole := strings.Repeat("x", maxResultChars)
	if bounded(whole) != whole {
		t.Fatal("a result within the bound reaches the harness whole")
	}
	for _, content := range []string{strings.Repeat("x", maxResultChars+1), strings.Repeat("😀", maxResultChars)} {
		cut := bounded(content)
		units := len(utf16.Encode([]rune(cut)))
		kept := strings.SplitN(cut, "\n…[CYFR cut", 2)[0]
		left := len(utf16.Encode([]rune(content))) - len(utf16.Encode([]rune(kept)))
		note := "\n…[CYFR cut this result at 50000 characters, what Claude Code takes from one call; " +
			strconv.Itoa(left) + " more were not shown. Ask for a narrower part.]"
		if units > maxResultChars || !strings.HasPrefix(content, kept) || cut != kept+note {
			t.Fatalf("a result past the bound is its start and a note within the bound naming what was left out: %d units, %.80q", units, cut[len(kept):])
		}
	}
}

// Every error the harness types an account's sign-in or standing with is
// the wire's `authentication`, said in the driver's words: the account or
// key the program used was refused, never which, since a refused key in
// its environment types the same as a sign-in that is gone.
func TestAnAccountsErrorIsTypedAuthenticationInTheDriversWords(t *testing.T) {
	for _, harness := range []string{"authentication_failed", "oauth_org_not_allowed", "account_on_hold",
		"verification_required", "cloud_credential_error"} {
		if kind := errorKind(harness); kind != "authentication" {
			t.Fatalf("%s is an account's error: %s", harness, kind)
		}
	}
	if kind := errorKind("billing_error"); kind != "usage_limited" {
		t.Fatalf("a credit used up is a usage limit: %s", kind)
	}
	if errorSentence("authentication") != "The account or key Claude Code used was refused; check its sign-in on the program's terminal, or a key in its settings" {
		t.Fatalf("an account's error is said in the driver's words: %q", errorSentence("authentication"))
	}
}

// What starts the bridge is the image's own, each by its absolute path, so no
// `node`, package or stub that a person's project or PATH holds is run in
// its place.
func TestTheBridgeIsStartedByTheImagesOwnPaths(t *testing.T) {
	was := nodePath
	nodePath = imageNode
	t.Cleanup(func() { nodePath = was })
	want := []string{"/usr/local/bin/node", "/opt/cyfr/lib/claude-code/bridge.mjs",
		"/work/.local/share/cyfr/claude-code/node_modules/@anthropic-ai/claude-agent-sdk/sdk.mjs",
		"/work/.local/share/cyfr/claude-code/compiled"}
	if got := bridgeArgv("/work"); !reflect.DeepEqual(got, want) || stubBinary != "/opt/cyfr/bin/cyfr-stub" {
		t.Fatalf("the bridge is started as %q, its stub %q", got, stubBinary)
	}
}

func TestTheBridgeUsesTheDriversDeadlineWhileStopping(t *testing.T) {
	node, err := exec.LookPath("node")
	if err != nil || exec.Command(node, "-e", "require('node:module').enableCompileCache()").Run() != nil {
		t.Skip("the bridge's Node runtime is unavailable")
	}
	if out, err := exec.Command(node, "--test", "bridge.test.mjs").CombinedOutput(); err != nil {
		t.Fatalf("the bridge's shutdown tests: %v\n%s", err, out)
	}
}

// A job is one line to the bridge, whatever lines its texts hold.
func TestTextOfManyLinesIsOneJob(t *testing.T) {
	line := job(map[string]any{"op": "start", "system": "first line\nsecond line\r\nthird"})
	if bytes.ContainsAny(line, "\r\n") || !strings.Contains(string(line), `first line\nsecond line\r\nthird`) {
		t.Fatalf("text of many lines is one line: %s", line)
	}
}

// CYFR's server takes `cyfr` unless a server of the person's own takes it:
// one whose tools' prefix, its name as Claude Code writes it there (a
// character outside letters, digits, `_` and `-` as `_`) between `mcp__`
// and `__`, begins with `mcp__cyfr__`; then the first of `cyfr-2`,
// `cyfr-3`… that none takes. A name that only begins with `cyfr` and `_`
// cannot spell one of CYFR's tools, and takes nothing.
func TestCYFRsServerTakesANameNoServerOfThePersonsShadows(t *testing.T) {
	for _, c := range []struct {
		listed []string
		want   string
	}{
		{nil, "cyfr"},
		{[]string{"github", "plugin:cyfr:tools", "cyfr-", "cyfrx", "my-cyfr", "cyfr.tools", "cyfr_x", "cyfr-_"}, "cyfr"},
		{[]string{"cyfr"}, "cyfr-2"},
		{[]string{"cyfr_"}, "cyfr-2"},
		{[]string{"cyfr__extra"}, "cyfr-2"},
		{[]string{"cyfr."}, "cyfr-2"},
		{[]string{"cyfr:_x"}, "cyfr-2"},
		{[]string{"cyfr", "cyfr-2", "cyfr-3__x"}, "cyfr-4"},
		{[]string{"cyfr", "cyfr-20"}, "cyfr-2"},
	} {
		if got := serverFor(c.listed); got != c.want {
			t.Fatalf("beside %q CYFR's server is %q, not %q", c.listed, c.want, got)
		}
	}
}
