// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package prompt

import (
	"context"
	"fmt"
	"sort"
	"strings"

	"github.com/cyfr/codex/internal/mcp"
	"github.com/cyfr/codex/internal/ops"
	"github.com/cyfr/codex/internal/ref"
)

// FetchEntries lists the installed entries of kind (r or t, "" for
// both) as options for selection, each option's value its reference
// (r:local.http:2.0.4). It asks the local list, which is fast, never the
// search, which may reach the registry.
func FetchEntries(ctx context.Context, client *mcp.Client, kind string) ([]Option, error) {
	args := ops.EntryListArgs{}
	if kind != "" {
		args.Kind = ops.Value(kind)
	}
	result, err := client.CallTool(ctx, ops.Entry, args)
	if err != nil {
		return nil, fmt.Errorf("fetch entries: %w", err)
	}
	return extractEntries(result)
}

// extractEntries builds options from a list answer's entries, each by its
// entry_ref.
func extractEntries(result map[string]any) ([]Option, error) {
	raw, ok := result["entries"]
	if !ok {
		return nil, nil
	}
	items, ok := raw.([]any)
	if !ok {
		return nil, fmt.Errorf("unexpected type for entries: expected array")
	}

	var opts []Option
	for _, item := range items {
		m, ok := item.(map[string]any)
		if !ok {
			continue
		}
		ref, _ := m["entry_ref"].(string)
		if ref == "" {
			continue
		}
		opts = append(opts, Option{Label: ref, Value: ref})
	}
	return opts, nil
}

// FetchFunctions lists the functions of the reagent reference that a JSON
// call reaches (each with a schema, as entry.inspect answers them), as
// options whose value is the function's name.
func FetchFunctions(ctx context.Context, client *mcp.Client, reference string) ([]Option, error) {
	result, err := client.CallTool(ctx, ops.Entry, ops.EntryInspectArgs{Reference: reference})
	if err != nil {
		return nil, fmt.Errorf("fetch functions: %w", err)
	}
	functions, _ := result["functions"].([]any)
	var opts []Option
	for _, item := range functions {
		f, ok := item.(map[string]any)
		if !ok || f["schema"] == nil {
			continue
		}
		name, _ := f["name"].(string)
		if name == "" {
			continue
		}
		label := name
		if docs, _ := f["docs"].(string); docs != "" {
			label += " — " + strings.SplitN(docs, "\n", 2)[0]
		}
		opts = append(opts, Option{Label: label, Value: name})
	}
	return opts, nil
}

// FetchVersions lists the versions of the entry kind:namespace.name this
// athanor holds, newest first. It asks the local list, never the search,
// which may reach the registry: a command that names an installed entry
// needs a version it holds.
func FetchVersions(ctx context.Context, client *mcp.Client, kind, namespace, name string) ([]string, error) {
	result, err := client.CallTool(ctx, ops.Entry, ops.EntryListArgs{Kind: ops.Value(kind)})
	if err != nil {
		return nil, fmt.Errorf("fetch versions: %w", err)
	}

	items, _ := result["entries"].([]any)
	var versions []string
	for _, item := range items {
		m, ok := item.(map[string]any)
		if !ok {
			continue
		}
		entryRef, _ := m["entry_ref"].(string)
		held := ref.ParseRef(entryRef)
		if held.Name != name || held.Namespace != namespace || !held.HasVersion {
			continue
		}
		versions = append(versions, held.Version)
	}
	sort.Slice(versions, func(i, j int) bool {
		return ref.CompareVersions(versions[i], versions[j]) > 0
	})
	return versions, nil
}

// FetchKeys calls key list and returns options for selection.
func FetchKeys(ctx context.Context, client *mcp.Client) ([]Option, error) {
	result, err := client.CallTool(ctx, ops.Key, ops.KeyListArgs{})
	if err != nil {
		return nil, fmt.Errorf("fetch keys: %w", err)
	}
	return extractOptions(result, "keys", "name", "name")
}

// FetchKeyIDs calls key list and returns each key as an option labelled
// with its name, whose value is the key's id: a revoke names its key.
func FetchKeyIDs(ctx context.Context, client *mcp.Client) ([]Option, error) {
	result, err := client.CallTool(ctx, ops.Key, ops.KeyListArgs{})
	if err != nil {
		return nil, fmt.Errorf("fetch keys: %w", err)
	}
	return extractOptions(result, "keys", "name", "id")
}

// FetchGuides calls aqua list and returns options for selection.
func FetchGuides(ctx context.Context, client *mcp.Client) ([]Option, error) {
	result, err := client.CallTool(ctx, ops.Aqua, ops.AquaListArgs{})
	if err != nil {
		return nil, fmt.Errorf("fetch guides: %w", err)
	}
	return extractOptions(result, "guides", "name", "name")
}

// FetchScrolls calls aqua skill_list and returns the scrolls as options
// for selection.
func FetchScrolls(ctx context.Context, client *mcp.Client) ([]Option, error) {
	result, err := client.CallTool(ctx, ops.Aqua, ops.AquaSkillListArgs{})
	if err != nil {
		return nil, fmt.Errorf("fetch scrolls: %w", err)
	}
	return extractOptions(result, "skills", "name", "name")
}

// extractOptions pulls an array from an MCP response map and builds Option slices.
// It looks for result[listKey] as a []any of map[string]any, then extracts
// labelKey and valueKey from each entry.
func extractOptions(result map[string]any, listKey, labelKey, valueKey string) ([]Option, error) {
	items, ok := result[listKey].([]any)
	if !ok {
		return nil, fmt.Errorf("unexpected type for %q: expected array", listKey)
	}

	var opts []Option
	for _, item := range items {
		v, ok := item.(map[string]any)
		if !ok {
			return nil, fmt.Errorf("unexpected entry for %q: expected object", listKey)
		}
		label := fmt.Sprintf("%v", v[labelKey])
		value := fmt.Sprintf("%v", v[valueKey])
		if label == "<nil>" || value == "<nil>" {
			continue
		}
		opts = append(opts, Option{Label: label, Value: value})
	}
	return opts, nil
}
