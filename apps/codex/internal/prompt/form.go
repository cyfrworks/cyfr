// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package prompt

import (
	"context"

	"charm.land/huh/v2"
	"github.com/cyfr/codex/internal/ops"
)

// KeyCreateForm holds the collected values for key creation.
type KeyCreateForm struct {
	Name        string
	Scopes      []string
	Tools       string
	IPAllowlist string
}

// permissionOptions are the permissions a key may hold, each by what it
// lets the key do, in Sanctum's reading order (ops.KeyPermissions).
func permissionOptions() []huh.Option[string] {
	options := make([]huh.Option[string], 0, len(ops.KeyPermissions))
	for _, p := range ops.KeyPermissions {
		options = append(options, huh.NewOption(p[1], p[0]))
	}
	return options
}

// RunKeyCreateForm presents a multi-field form for creating an API key.
func RunKeyCreateForm(ctx context.Context) (*KeyCreateForm, error) {
	f := &KeyCreateForm{}

	err := run(ctx, newForm(
		huh.NewGroup(
			huh.NewInput().
				Title("Key name").
				Placeholder("my-service").
				Value(&f.Name).
				Validate(huh.ValidateNotEmpty()),

			huh.NewMultiSelect[string]().
				Title("What it may do").
				Description("Leave empty to run tools and read their runs").
				Options(permissionOptions()...).
				Value(&f.Scopes),

			huh.NewInput().
				Title("Only these tools").
				Description("Comma-separated, each without a version; leave empty for any tool").
				Placeholder("r:local.my-tool").
				Value(&f.Tools),

			huh.NewInput().
				Title("IP allowlist").
				Description("Comma-separated CIDRs, leave empty for none").
				Placeholder("10.0.0.0/8,192.168.1.0/24").
				Value(&f.IPAllowlist),
		),
	))
	if err != nil {
		return nil, err
	}
	return f, nil
}
