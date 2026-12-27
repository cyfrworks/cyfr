// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package prompt

import (
	"context"
	"errors"
	"fmt"

	"github.com/cyfr/codex/internal/mcp"
	"github.com/cyfr/codex/internal/ops"
)

// FetchWebhooks reads webhook list and answers an option for each webhook,
// to pick the one a command acts on. A list this command line cannot read
// is an error, so the command stops before it acts on anything.
func FetchWebhooks(ctx context.Context, client *mcp.Client) ([]Option, error) {
	result, err := client.CallTool(ctx, ops.Webhook, ops.WebhookListArgs{})
	if err != nil {
		return nil, err
	}

	var listed ops.WebhookListAnswer
	if err := ops.ReadAnswer(result, &listed); err != nil {
		return nil, errors.New("CYFR's answer to webhook.list is not the shape this command line reads; nothing was changed.")
	}

	opts := make([]Option, 0, len(listed.Webhooks))
	for _, hook := range listed.Webhooks {
		if hook.Name == "" {
			continue
		}
		opts = append(opts, Option{
			Value: hook.Name,
			Label: fmt.Sprintf("%s → %s", hook.Name, hook.TargetRef),
		})
	}
	return opts, nil
}
