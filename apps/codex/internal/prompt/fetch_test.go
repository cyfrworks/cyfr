// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package prompt

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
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

// Each picker and each read a command makes before it acts reads its
// answer typed: a declared answer gives its options, and one this command
// line cannot read stops the command, naming the operation, with no
// option to act on.
func TestFetch_AnAnswerItCannotReadStopsTheCommand(t *testing.T) {
	ctx := context.Background()
	fetchers := []struct {
		operation string
		fetch     func(*mcp.Client) (int, error)
	}{
		{"entry.list", func(c *mcp.Client) (int, error) { o, err := FetchEntries(ctx, c, ""); return len(o), err }},
		{"entry.list", func(c *mcp.Client) (int, error) {
			o, err := FetchVersions(ctx, c, "r", "local", "x")
			return len(o) + 1, err
		}},
		{"entry.inspect", func(c *mcp.Client) (int, error) {
			o, err := FetchFunctions(ctx, c, "r:local.x:1.0.0")
			return len(o) + 1, err
		}},
		{"key.list", func(c *mcp.Client) (int, error) { o, err := FetchKeys(ctx, c); return len(o), err }},
		{"key.list", func(c *mcp.Client) (int, error) { o, err := FetchKeyIDs(ctx, c); return len(o), err }},
		{"aqua.list", func(c *mcp.Client) (int, error) { o, err := FetchGuides(ctx, c); return len(o), err }},
		{"aqua.skill_list", func(c *mcp.Client) (int, error) { o, err := FetchScrolls(ctx, c); return len(o), err }},
	}
	for _, f := range fetchers {
		tool, action, _ := strings.Cut(f.operation, ".")

		if n, err := f.fetch(answering(t, fullAnswer(t, tool, action))); err != nil || n == 0 {
			t.Errorf("%s's declared answer gave %d options and %v", f.operation, n, err)
		}

		for _, answer := range []string{`{}`, `{"count":0}`} {
			n, err := f.fetch(answering(t, answer))
			want := "CYFR's answer to " + f.operation + " is not the shape this command line reads; nothing was changed"
			if err == nil || err.Error() != want {
				t.Errorf("%s answered %s: %v, want %q", f.operation, answer, err, want)
			}
			if n > 1 {
				t.Errorf("%s answered %s and offered %d options", f.operation, answer, n)
			}
		}
	}
}
