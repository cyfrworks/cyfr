// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package prompt

import (
	"context"
	"encoding/json"
	"fmt"
	"sort"
	"strings"

	"github.com/cyfr/codex/internal/mcp"
	"github.com/cyfr/codex/internal/ops"
	"github.com/cyfr/codex/internal/ref"
)

// unreadable is a picker's error for an answer of operation, as
// tool.action, that this command line cannot read: the command stops
// before it acts on anything.
func unreadable(operation string) error {
	return fmt.Errorf("CYFR's answer to %s is not the shape this command line reads; nothing was changed", operation)
}

// FetchEntries lists the installed entries of kind (r or t, "" for
// both) as options for selection, each option's value its reference
// (r:local.http:2.0.4). It asks the local list, which is fast, never the
// search, which may reach the registry.
func FetchEntries(ctx context.Context, client *mcp.Client, kind string) ([]Option, error) {
	listed, err := listEntries(ctx, client, kind, "fetch entries")
	if err != nil {
		return nil, err
	}
	opts := make([]Option, 0, len(listed.Entries))
	for _, entry := range listed.Entries {
		opts = append(opts, Option{Label: entry.EntryRef, Value: entry.EntryRef})
	}
	return opts, nil
}

// listEntries reads entry.list's answer for kind (r or t, "" for both).
func listEntries(ctx context.Context, client *mcp.Client, kind, what string) (ops.EntryListAnswer, error) {
	var listed ops.EntryListAnswer
	args := ops.EntryListArgs{}
	if kind != "" {
		args.Kind = ops.Value(kind)
	}
	result, err := client.CallTool(ctx, ops.Entry, args)
	if err != nil {
		return listed, fmt.Errorf("%s: %w", what, err)
	}
	if err := ops.ReadAnswer(result, &listed); err != nil {
		return listed, unreadable("entry.list")
	}
	return listed, nil
}

// FetchFunctions lists the functions of the reagent reference that a JSON
// call reaches (each with a schema, as entry.inspect answers them), as
// options whose value is the function's name. The functions document is
// the reagent's own, kept as given: a function it does not name, or names
// with no schema, is not offered.
func FetchFunctions(ctx context.Context, client *mcp.Client, reference string) ([]Option, error) {
	result, err := client.CallTool(ctx, ops.Entry, ops.EntryInspectArgs{Reference: reference})
	if err != nil {
		return nil, fmt.Errorf("fetch functions: %w", err)
	}
	var inspected ops.EntryInspectAnswer
	if err := ops.ReadAnswer(result, &inspected); err != nil {
		return nil, unreadable("entry.inspect")
	}
	var functions []any
	_ = json.Unmarshal(inspected.Functions, &functions)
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
	listed, err := listEntries(ctx, client, kind, "fetch versions")
	if err != nil {
		return nil, err
	}
	var versions []string
	for _, entry := range listed.Entries {
		held := ref.ParseRef(entry.EntryRef)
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
	keys, err := listKeys(ctx, client)
	if err != nil {
		return nil, err
	}
	opts := make([]Option, 0, len(keys))
	for _, key := range keys {
		opts = append(opts, Option{Label: key.Name, Value: key.Name})
	}
	return opts, nil
}

// FetchKeyIDs calls key list and returns each key as an option labelled
// with its name, whose value is the key's id: a revoke names its key.
func FetchKeyIDs(ctx context.Context, client *mcp.Client) ([]Option, error) {
	keys, err := listKeys(ctx, client)
	if err != nil {
		return nil, err
	}
	opts := make([]Option, 0, len(keys))
	for _, key := range keys {
		opts = append(opts, Option{Label: key.Name, Value: key.Id})
	}
	return opts, nil
}

// listKeys reads key.list's answer.
func listKeys(ctx context.Context, client *mcp.Client) ([]ops.KeyListAnswerKeysItem, error) {
	result, err := client.CallTool(ctx, ops.Key, ops.KeyListArgs{})
	if err != nil {
		return nil, fmt.Errorf("fetch keys: %w", err)
	}
	var listed ops.KeyListAnswer
	if err := ops.ReadAnswer(result, &listed); err != nil {
		return nil, unreadable("key.list")
	}
	return listed.Keys, nil
}

// FetchGuides calls aqua list and returns options for selection.
func FetchGuides(ctx context.Context, client *mcp.Client) ([]Option, error) {
	result, err := client.CallTool(ctx, ops.Aqua, ops.AquaListArgs{})
	if err != nil {
		return nil, fmt.Errorf("fetch guides: %w", err)
	}
	var listed ops.AquaListAnswer
	if err := ops.ReadAnswer(result, &listed); err != nil {
		return nil, unreadable("aqua.list")
	}
	opts := make([]Option, 0, len(listed.Guides))
	for _, guide := range listed.Guides {
		opts = append(opts, Option{Label: guide.Name, Value: guide.Name})
	}
	return opts, nil
}

// FetchScrolls calls aqua skill_list and returns the scrolls as options
// for selection.
func FetchScrolls(ctx context.Context, client *mcp.Client) ([]Option, error) {
	result, err := client.CallTool(ctx, ops.Aqua, ops.AquaSkillListArgs{})
	if err != nil {
		return nil, fmt.Errorf("fetch scrolls: %w", err)
	}
	var listed ops.AquaSkillListAnswer
	if err := ops.ReadAnswer(result, &listed); err != nil {
		return nil, unreadable("aqua.skill_list")
	}
	opts := make([]Option, 0, len(listed.Skills))
	for _, scroll := range listed.Skills {
		opts = append(opts, Option{Label: scroll.Name, Value: scroll.Name})
	}
	return opts, nil
}
