// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package prompt

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"testing"

	"github.com/cyfr/codex/internal/mcp"
)

// answering is a CYFR that answers every call with answer as its text.
func answering(t *testing.T, answer string) *mcp.Client {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.ReadAll(r.Body)
		text, _ := json.Marshal(answer)
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":`+string(text)+`}]}}`)
	}))
	t.Cleanup(srv.Close)
	return mcp.NewClient(srv.URL)
}

// fullAnswer is the declared full example of tool.action's first entry,
// from the operation contract's vector.
func fullAnswer(t *testing.T, tool, action string) string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "tests", "fixtures", "operation_contract.json"))
	if err != nil {
		t.Fatal(err)
	}
	var vector struct {
		Operations []struct {
			Tool    string                                `json:"tool"`
			Action  string                                `json:"action"`
			Answers map[string]map[string]json.RawMessage `json:"answers"`
		} `json:"operations"`
	}
	if err := json.Unmarshal(raw, &vector); err != nil {
		t.Fatal(err)
	}
	for _, operation := range vector.Operations {
		if operation.Tool == tool && operation.Action == action {
			for _, sizes := range operation.Answers {
				return string(sizes["full"])
			}
		}
	}
	t.Fatalf("the vector declares no answer of %s.%s", tool, action)
	return ""
}

// shaped is answer, the JSON of a declared example, with change made to it.
func shaped(t *testing.T, answer string, change func(map[string]any)) string {
	t.Helper()
	var read map[string]any
	if err := json.Unmarshal([]byte(answer), &read); err != nil {
		t.Fatal(err)
	}
	change(read)
	out, err := json.Marshal(read)
	if err != nil {
		t.Fatal(err)
	}
	return string(out)
}

// field is each item's key in answer's list, in order.
func field(t *testing.T, answer, list, key string) []string {
	t.Helper()
	var read map[string]json.RawMessage
	var items []map[string]any
	if err := json.Unmarshal([]byte(answer), &read); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(read[list], &items); err != nil {
		t.Fatal(err)
	}
	var values []string
	for _, item := range items {
		values = append(values, item[key].(string))
	}
	return values
}

func labels(options []Option, err error) ([]string, error) {
	var values []string
	for _, option := range options {
		values = append(values, option.Value)
	}
	return values, err
}

// Each picker and each read a command makes before it acts reads its
// answer typed: a declared answer gives exactly its options, and one this
// command line cannot read stops the command, naming the operation, with
// no option to act on.
func TestFetch_AnAnswerItCannotReadStopsTheCommand(t *testing.T) {
	ctx := context.Background()
	entries := fullAnswer(t, "entry", "list")
	versioned := shaped(t, entries, func(a map[string]any) {
		a["entries"] = []any{a["entries"].([]any)[0]}
		a["entries"].([]any)[0].(map[string]any)["entry_ref"] = "r:local.x:1.0.0"
	})
	inspected := shaped(t, fullAnswer(t, "entry", "inspect"), func(a map[string]any) {
		a["functions"] = []any{map[string]any{"name": "api#run", "schema": map[string]any{}}, map[string]any{"name": "api#bare"}}
	})
	keys := fullAnswer(t, "key", "list")
	guides := fullAnswer(t, "aqua", "list")
	scrolls := fullAnswer(t, "aqua", "skill_list")
	fetchers := []struct {
		operation, answer string
		want              []string
		fetch             func(*mcp.Client) ([]string, error)
	}{
		{"entry.list", entries, field(t, entries, "entries", "entry_ref"), func(c *mcp.Client) ([]string, error) { return labels(FetchEntries(ctx, c, "")) }},
		{"entry.list", versioned, []string{"1.0.0"}, func(c *mcp.Client) ([]string, error) { return FetchVersions(ctx, c, "r", "local", "x") }},
		{"entry.inspect", inspected, []string{"api#run"}, func(c *mcp.Client) ([]string, error) { return labels(FetchFunctions(ctx, c, "r:local.x:1.0.0")) }},
		{"key.list", keys, field(t, keys, "keys", "name"), func(c *mcp.Client) ([]string, error) { return labels(FetchKeys(ctx, c)) }},
		{"key.list", keys, field(t, keys, "keys", "id"), func(c *mcp.Client) ([]string, error) { return labels(FetchKeyIDs(ctx, c)) }},
		{"aqua.list", guides, field(t, guides, "guides", "name"), func(c *mcp.Client) ([]string, error) { return labels(FetchGuides(ctx, c)) }},
		{"aqua.skill_list", scrolls, field(t, scrolls, "skills", "name"), func(c *mcp.Client) ([]string, error) { return labels(FetchScrolls(ctx, c)) }},
	}
	for _, f := range fetchers {
		if len(f.want) == 0 {
			t.Fatalf("%s's declared answer offers nothing to pick", f.operation)
		}
		if got, err := f.fetch(answering(t, f.answer)); err != nil || !slices.Equal(got, f.want) {
			t.Errorf("%s's declared answer gave %v and %v, want %v", f.operation, got, err, f.want)
		}

		for _, answer := range []string{`{}`, `{"count":0}`} {
			got, err := f.fetch(answering(t, answer))
			want := "CYFR's answer to " + f.operation + " is not the shape this command line reads; nothing was changed"
			if err == nil || err.Error() != want {
				t.Errorf("%s answered %s: %v, want %q", f.operation, answer, err, want)
			}
			if len(got) != 0 {
				t.Errorf("%s answered %s and offered %v", f.operation, answer, got)
			}
		}
	}
}
