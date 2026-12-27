// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/ops"
	"github.com/cyfr/codex/internal/output"
	"github.com/spf13/cobra"
	"github.com/spf13/pflag"
)

// TestAquaCommandTree pins the surface: the parent reaches every server
// action a reader or a member needs, and the scrolls nest the way the
// CLI's other sub-resources do (`skills list` / `skills get`).
func TestAquaCommandTree(t *testing.T) {
	want := map[string][]string{
		"aqua":        {"list", "get", "status", "skills"},
		"aqua skills": {"list", "get"},
	}
	for path, names := range want {
		parent := findCommand(t, path)
		for _, name := range names {
			if sub, _, err := parent.Find([]string{name}); err != nil || sub == parent {
				t.Errorf("%q has no %q subcommand", path, name)
			}
		}
	}

	if !findCommand(t, "aqua skills").Runnable() {
		t.Errorf("a bare `cyfr aqua skills` should list the scrolls")
	}
}

// TestAquaHelpVocabulary keeps the help in the athanor's words — the soul,
// its crew, the scrolls, the guides — across every string cobra prints. A
// banned word is matched as a word: "reagent" holds "agent" and is CYFR's.
func TestAquaHelpVocabulary(t *testing.T) {
	banned := []string{"agent", "orchestrator", "sub-agent"}
	asWord := func(lower, word string) bool {
		return regexp.MustCompile(`(^|[^a-z])` + regexp.QuoteMeta(word) + `($|[^a-z])`).MatchString(lower)
	}
	var walk func(c *cobra.Command)
	walk = func(c *cobra.Command) {
		texts := []string{c.Use, c.Short, c.Long, c.Example}
		c.Flags().VisitAll(func(f *pflag.Flag) { texts = append(texts, f.Usage) })
		for _, text := range texts {
			lower := strings.ToLower(text)
			for _, word := range banned {
				if asWord(lower, word) {
					t.Errorf("%q help says %q: %q", c.CommandPath(), word, text)
				}
			}
		}
		for _, sub := range c.Commands() {
			walk(sub)
		}
	}
	walk(findCommand(t, "aqua"))

	long := findCommand(t, "aqua").Long
	for _, word := range []string{"soul", "crew", "scrolls", "guides"} {
		if !strings.Contains(long, word) {
			t.Errorf("aqua's Long should name the %s it manages, got:\n%s", word, long)
		}
	}
}

// TestAquaGetExamplesNameWhatShips holds the help's `cyfr aqua get`
// examples to names the command can retrieve on a shipped tree: the soul or
// a guide. The seed ships no crew member (seed/aqua has no crew), so an
// example naming one would answer nothing on a new athanor. A skill is read
// with `cyfr aqua skills get`, never `get`.
func TestAquaGetExamplesNameWhatShips(t *testing.T) {
	if _, err := os.Stat(filepath.Join("..", "..", "..", "seed", "aqua", "crew")); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("the seed ships a crew directory (%v); no crew member ships", err)
	}
	names := map[string]bool{"aqua": true, "reagent-guide": true, "tincture-guide": true, "integration-guide": true}

	examples := 0
	for _, line := range strings.Split(findCommand(t, "aqua get").Example, "\n") {
		fields := strings.Fields(line)
		if len(fields) < 4 || fields[0] != "cyfr" || fields[1] != "aqua" || fields[2] != "get" {
			continue
		}
		examples++
		if !names[fields[3]] {
			t.Errorf("`cyfr aqua get` example names %q, which a shipped tree cannot answer: %q", fields[3], line)
		}
	}
	if examples == 0 {
		t.Fatal("found no `cyfr aqua get` example to check")
	}
}

// The roster and the index as the command reads them, typed.
func roster(guides ...ops.AquaListAnswerGuidesItem) ops.AquaListAnswer {
	return ops.AquaListAnswer{Guides: guides, Count: ops.Int(len(guides))}
}

func guide(name, title string, kind ops.AquaListAnswerGuidesItemType, description string) ops.AquaListAnswerGuidesItem {
	return ops.AquaListAnswerGuidesItem{Name: name, Title: title, Type: kind, Description: description}
}

func TestRenderAquaList(t *testing.T) {
	listed := roster(
		guide("aqua", "Aqua", "soul", "The athanor's assistant"),
		guide("explorer", "Explorer", "crew", "Researches the web"),
		guide("reagent-guide", "Reagent Guide", "doc", "Building reagents"),
	)
	index := &ops.AquaSkillListAnswer{Skills: []ops.AquaSkillListAnswerSkillsItem{
		{Name: "release-notes", Title: "release-notes", Description: "How to write release notes"},
	}}

	out := captureStdout(t, func() { renderAquaList(listed, index, nil) })

	// Sections in the server's order, each entry under its own heading.
	ordered := []string{
		"Soul", "aqua ", "Aqua — The athanor's assistant",
		"Crew", "explorer", "Explorer — Researches the web",
		"Guides", "reagent-guide", "Reagent Guide — Building reagents",
		"Scrolls", "release-notes", "How to write release notes",
	}
	last := -1
	for _, want := range ordered {
		idx := strings.Index(out, want)
		if idx < 0 {
			t.Fatalf("expected %q in output, got:\n%s", want, out)
		}
		if idx < last {
			t.Errorf("%q appears out of order in:\n%s", want, out)
		}
		last = idx
	}
	// A scroll's title only repeats its name — not worth a column.
	if strings.Contains(out, "release-notes — How") {
		t.Errorf("a title equal to the name should be left out, got:\n%s", out)
	}
}

// A crew member has no prompt: get shows its line and what to avoid, never
// an empty prompt; the soul's prompt prints as it is.
func TestRenderAquaAgent(t *testing.T) {
	member := ops.AquaGetAnswer{
		Name: "explorer", Title: ops.Value("Explorer"), Type: "crew",
		Description: ops.Value("Deep web research"), Avoid: ops.Value("Changing files"),
	}
	if out := captureStdout(t, func() { renderAquaAgent(member) }); out !=
		"  explorer  Explorer — Deep web research\n  Avoid: Changing files\n" {
		t.Errorf("a crew member should print its line and what to avoid, got:\n%q", out)
	}

	soul := ops.AquaGetAnswer{Name: "aqua", Type: "soul", Content: ops.Value("# Aqua\n\nYou are Aqua.")}
	if out := captureStdout(t, func() { renderAquaAgent(soul) }); out != "# Aqua\n\nYou are Aqua.\n" {
		t.Errorf("the soul should print its prompt, got:\n%q", out)
	}
}

// A crew member's read shows what its declared answer carries: its line,
// what to avoid, its program or reagent, its model, whether it is off and
// what it may use.
func TestRenderAquaAgent_CrewShowsItsBrainAndTools(t *testing.T) {
	program, model := "codex-cli", "gpt-5"
	member := ops.AquaGetAnswer{
		Name: "helper", Title: ops.Value("Helper"), Type: "crew",
		Description: ops.Value("Writes"), Avoid: ops.Value(""),
		Program: ops.Value(&program), Model: ops.Value(&model),
		Disabled: ops.Value(true), Tools: ops.Value([]string{"notes.keep", "thread.post"}),
	}
	out := captureStdout(t, func() { renderAquaAgent(member) })
	for _, want := range []string{"helper  Helper — Writes", "Program: codex-cli", "Model: gpt-5", "Off: set aside", "May use: notes.keep, thread.post"} {
		if !strings.Contains(out, want) {
			t.Errorf("expected %q in output, got:\n%s", want, out)
		}
	}
}

func TestRenderAquaList_NoScrolls(t *testing.T) {
	listed := roster(guide("aqua", "Aqua", "soul", "The athanor's assistant"))

	out := captureStdout(t, func() { renderAquaList(listed, &ops.AquaSkillListAnswer{}, nil) })

	for _, want := range []string{"Scrolls\n  none yet", "Crew\n  none"} {
		if !strings.Contains(out, want) {
			t.Errorf("expected %q in output, got:\n%s", want, out)
		}
	}
}

// TestRenderAquaList_ScrollsUnavailable: when the scroll index could not
// be fetched the first three sections still print, and the scrolls say
// why they are missing instead of the whole listing failing.
func TestRenderAquaList_ScrollsUnavailable(t *testing.T) {
	listed := roster(
		guide("aqua", "Aqua", "soul", "The athanor's assistant"),
		guide("explorer", "Explorer", "crew", "Researches the web"),
	)

	out := captureStdout(t, func() { renderAquaList(listed, nil, errors.New("connection reset")) })

	for _, want := range []string{"Soul", "aqua ", "Crew", "explorer", "Guides\n  none", "Scrolls: unavailable (connection reset)"} {
		if !strings.Contains(out, want) {
			t.Errorf("expected %q in output, got:\n%s", want, out)
		}
	}
	for _, stray := range []string{"Scrolls\n", "none yet"} {
		if strings.Contains(out, stray) {
			t.Errorf("an unavailable index should print no scroll section, got:\n%s", out)
		}
	}
}

// TestWithScrolls pins the fold: the scrolls ride the listing under their
// wire key, and a failed second call leaves the listing intact with the
// error in the scrolls' place.
func TestWithScrolls(t *testing.T) {
	listing := func() map[string]any {
		return map[string]any{"guides": []any{map[string]any{"name": "aqua", "type": "soul"}}}
	}

	merged := withScrolls(listing(), map[string]any{"skills": []any{map[string]any{"name": "triage"}}, "count": float64(1)}, nil)
	if _, ok := merged["skills_error"]; ok {
		t.Errorf("a successful fetch should carry no skills_error, got %v", merged)
	}
	if got, _ := merged["skills"].([]any); len(got) != 1 || str(got[0].(map[string]any)["name"]) != "triage" {
		t.Errorf("expected the scrolls under skills, got %v", merged["skills"])
	}

	failed := withScrolls(listing(), nil, errors.New("boom"))
	if _, ok := failed["skills"]; ok {
		t.Errorf("a failed fetch should carry no skills key, got %v", failed)
	}
	if guides, _ := failed["guides"].([]any); str(failed["skills_error"]) != "boom" || len(guides) != 1 {
		t.Errorf("expected the listing kept with skills_error, got %v", failed)
	}
}

// TestAquaList_JSONCarriesSkillsError: under --json a failed scroll fetch
// short-circuits to the merged result as JSON — the listing with a
// skills_error field and no skills — rather than an error exit.
func TestAquaList_JSONCarriesSkillsError(t *testing.T) {
	result := withScrolls(
		map[string]any{"guides": []any{map[string]any{"name": "aqua", "type": "soul"}}},
		nil, errors.New("boom"))

	out := captureStdout(t, func() { output.JSON(result) })

	var decoded map[string]any
	if err := json.Unmarshal([]byte(out), &decoded); err != nil {
		t.Fatalf("expected JSON, got %v:\n%s", err, out)
	}
	if decoded["skills_error"] != "boom" {
		t.Errorf("expected skills_error %q, got %v", "boom", decoded["skills_error"])
	}
	if _, ok := decoded["skills"]; ok {
		t.Errorf("expected no skills key, got %v", decoded["skills"])
	}
	if guides, _ := decoded["guides"].([]any); len(guides) != 1 {
		t.Errorf("expected the guides kept, got %v", decoded["guides"])
	}
	if strings.Contains(out, "Soul") {
		t.Errorf("--json should print no rendered sections, got:\n%s", out)
	}
}

func TestRenderAquaStatus(t *testing.T) {
	status := ops.AquaStatusAnswer{
		Files: []ops.AquaStatusAnswerFilesItem{
			{Path: "aqua/aqua.md", State: "bundled_modified"},
			{Path: "aqua/crew/explorer.md", State: "bundled"},
			{Path: "aqua/skills/release-notes", State: "user"},
		},
		Count: 3,
	}

	out := captureStdout(t, func() { renderAquaStatus(status) })

	for _, want := range []string{"PATH", "STATE", "aqua/aqua.md", "edited", "aqua/crew/explorer.md", "bundled", "aqua/skills/release-notes", "yours"} {
		if !strings.Contains(out, want) {
			t.Errorf("expected %q in output, got:\n%s", want, out)
		}
	}
	for _, wire := range []string{"bundled_modified", "user"} {
		if strings.Contains(out, wire) {
			t.Errorf("wire state %q should be rendered in the CLI's words, got:\n%s", wire, out)
		}
	}
}

func TestRenderAquaStatus_Empty(t *testing.T) {
	out := captureStdout(t, func() { renderAquaStatus(ops.AquaStatusAnswer{}) })
	if !strings.Contains(out, "No files.") {
		t.Errorf("expected empty-state message, got:\n%s", out)
	}
}

func TestRenderScrollList(t *testing.T) {
	index := ops.AquaSkillListAnswer{
		Skills: []ops.AquaSkillListAnswerSkillsItem{
			{Name: "release-notes", Description: "How to write release notes"},
			{Name: "triage", Description: "How to triage a report"},
		},
		Count: 2,
	}

	out := captureStdout(t, func() { renderScrollList(index) })

	for _, want := range []string{"NAME", "DESCRIPTION", "release-notes", "How to write release notes", "triage"} {
		if !strings.Contains(out, want) {
			t.Errorf("expected %q in output, got:\n%s", want, out)
		}
	}
}

func TestRenderScrollList_Empty(t *testing.T) {
	out := captureStdout(t, func() { renderScrollList(ops.AquaSkillListAnswer{}) })
	if !strings.Contains(out, "No scrolls in the packs switched on") {
		t.Errorf("expected empty-state message, got:\n%s", out)
	}
}

func TestRenderScroll(t *testing.T) {
	scroll := ops.AquaSkillGetAnswer{
		Name:        "release-notes",
		Description: ops.Value("How to write release notes"),
		Format:      "markdown",
		Content:     ops.Value("# Release notes\n\nLead with what changed for the reader."),
		Resources:   ops.Value([]string{"template.md", "examples/good.md"}),
	}

	out := captureStdout(t, func() { renderScroll(scroll) })

	for _, want := range []string{
		"release-notes — How to write release notes",
		"Resources: template.md, examples/good.md",
		"\n\n# Release notes\n\nLead with what changed for the reader.",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("expected %q in output, got:\n%s", want, out)
		}
	}
}

func TestRenderScroll_NoDescriptionNoResources(t *testing.T) {
	scroll := ops.AquaSkillGetAnswer{Name: "bare", Content: ops.Value("body"), Resources: ops.Value([]string{})}

	out := captureStdout(t, func() { renderScroll(scroll) })

	if !strings.HasPrefix(out, "bare\n\nbody\n") {
		t.Errorf("expected the bare name, a blank line and the body, got:\n%q", out)
	}
	if strings.Contains(out, "Resources") {
		t.Errorf("no resources should print no line, got:\n%s", out)
	}
}

// Each read of cyfr aqua prints what its declaration's least answer
// carries, without an error: the command reads only what the answer must
// hold.
func TestAquaCommands_ReadTheirLeastAnswers(t *testing.T) {
	for _, c := range []struct {
		argv    []string
		answers []string
	}{
		{[]string{"aqua", "list"}, []string{
			contractAnswer(t, "aqua.list", "roster", "least", nil),
			contractAnswer(t, "aqua.skill_list", "index", "least", nil),
		}},
		{[]string{"aqua", "get", "aqua"}, []string{contractAnswer(t, "aqua.get", "soul", "least", nil)}},
		{[]string{"aqua", "get", "explorer"}, []string{contractAnswer(t, "aqua.get", "crew", "least", nil)}},
		{[]string{"aqua", "get", "reagent-guide"}, []string{contractAnswer(t, "aqua.get", "guide", "least", nil)}},
		{[]string{"aqua", "status"}, []string{contractAnswer(t, "aqua.status", "status", "least", nil)}},
		{[]string{"aqua", "skills"}, []string{contractAnswer(t, "aqua.skill_list", "index", "least", nil)}},
		{[]string{"aqua", "skills", "get", "mine:ivy"}, []string{contractAnswer(t, "aqua.skill_get", "scroll", "least", nil)}},
	} {
		srv := newCLIServer(t, "", c.answers...)
		if out, err := runCLI(t, srv, c.argv...); err != nil {
			t.Errorf("%v on its least answer: %v\n%s", c.argv, err, out)
		}
	}
}

// A read cyfr aqua cannot hold as its declaration says is the command's
// error, never a listing or a scroll printed blank.
func TestAquaCommands_AnAnswerTheyCannotReadIsAnError(t *testing.T) {
	for _, c := range []struct {
		argv    []string
		answers []string
	}{
		// A roster with no guides, a soul's read with no name, files with no
		// state, an index with no packs, and a scroll with no name.
		{[]string{"aqua", "list"}, []string{`{"count":0,"refused":[]}`, `{"skills":[],"count":0,"packs":[]}`}},
		{[]string{"aqua", "get", "aqua"}, []string{`{"format":"markdown","type":"soul","content":"You are Aqua."}`}},
		{[]string{"aqua", "status"}, []string{`{"files":[{"path":"aqua/aqua.md"}],"count":1}`}},
		{[]string{"aqua", "skills"}, []string{`{"skills":[],"count":0}`}},
		{[]string{"aqua", "skills", "get", "mine:ivy"}, []string{`{"format":"markdown","content":"Climb walls."}`}},
	} {
		srv := newCLIServer(t, "", c.answers...)
		out, err := runCLI(t, srv, c.argv...)
		if err == nil || !strings.Contains(err.Error(), "is not the shape this command line reads") {
			t.Errorf("%v read an answer it cannot hold: err = %v\n%s", c.argv, err, out)
		}
	}
}

// A read without what its own entry requires is unreadable whatever its
// shape shares with another entry's: a soul, a guide or a scroll with no
// body is the command's error, under --json too, never a page printed short.
func TestAquaCommands_AReadWithoutItsEntrysFieldsIsAnError(t *testing.T) {
	without := func(operation, entry string, set map[string]any, drop ...string) string {
		var answer map[string]any
		if err := json.Unmarshal([]byte(contractAnswer(t, operation, entry, "least", set)), &answer); err != nil {
			t.Fatal(err)
		}
		for _, field := range drop {
			delete(answer, field)
		}
		raw, _ := json.Marshal(answer)
		return string(raw)
	}
	for _, c := range []struct {
		argv   []string
		answer string
	}{
		{[]string{"aqua", "get", "aqua"}, without("aqua.get", "soul", nil, "content")},
		{[]string{"aqua", "get", "aqua"}, without("aqua.get", "soul", nil, "content_digest")},
		{[]string{"aqua", "get", "reagent-guide"}, without("aqua.get", "guide", nil, "content")},
		{[]string{"aqua", "skills", "get", "mine:ivy"}, without("aqua.skill_get", "scroll", nil, "content")},
		{[]string{"aqua", "skills", "get", "mine:ivy"}, without("aqua.skill_get", "scroll", nil, "resources")},
	} {
		for _, mode := range [][]string{nil, {"--json"}} {
			argv := append(append([]string{}, c.argv...), mode...)
			out, err := runCLI(t, newCLIServer(t, "", c.answer), argv...)
			if err == nil || !strings.Contains(err.Error(), "is not the shape this command line reads") {
				t.Errorf("%v read %s: err = %v\n%s", argv, c.answer, err, out)
			}
		}
	}
}

// Under --json a read is held to its declaration as without it: an answer
// a command cannot read is its error, and nothing of it is printed.
func TestAquaCommands_UnderJSONAnAnswerTheyCannotReadIsAnError(t *testing.T) {
	for _, argv := range [][]string{
		{"aqua", "list", "--json"},
		{"aqua", "get", "aqua", "--json"},
		{"aqua", "status", "--json"},
		{"aqua", "skills", "--json"},
		{"aqua", "skills", "get", "mine:ivy", "--json"},
	} {
		srv := newCLIServer(t, "", `{"unexpected":"kept"}`, `{"skills":[]}`)
		out, err := runCLI(t, srv, argv...)
		if err == nil || strings.Contains(out, "kept") {
			t.Errorf("%v printed an answer it cannot read: err = %v\n%s", argv, err, out)
		}
	}
}

// findCommand resolves a space-separated path under the root, failing the
// test when cobra lands anywhere else.
func findCommand(t *testing.T, path string) *cobra.Command {
	t.Helper()
	c, _, err := rootCmd.Find(strings.Fields(path))
	if err != nil || c.CommandPath() != "cyfr "+path {
		t.Fatalf("no command at %q (got %v, %v)", path, c, err)
	}
	return c
}
