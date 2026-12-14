// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/cyfr/codex/internal/ops"
	"os"
	"strconv"
	"time"

	"github.com/cyfr/codex/internal/output"
	"github.com/cyfr/codex/internal/prompt"
	"github.com/spf13/cobra"
)

func init() {
	rootCmd.AddCommand(webhookCmd)
	webhookCmd.AddCommand(webhookGetCmd)
	webhookCmd.AddCommand(webhookListCmd)
	webhookCmd.AddCommand(webhookUpdateCmd)
	webhookCmd.AddCommand(webhookRevokeCmd)
	webhookCmd.AddCommand(webhookRotateCmd)

	webhookUpdateCmd.Flags().String("target", "", "The reagent a delivery calls, by its reference")
	webhookUpdateCmd.Flags().String("function", "", "The reagent's function a delivery calls (api#on-push)")
	webhookUpdateCmd.Flags().String("signature-header", "", "New signature header")
	webhookUpdateCmd.Flags().String("rate-limit", "", "New rate limit")
	webhookUpdateCmd.Flags().String("description", "", "New description")
	webhookUpdateCmd.Flags().String("args", "", "The function's arguments every delivery passes (a JSON object)")
	webhookUpdateCmd.Flags().String("args-file", "", "A JSON file holding those arguments")
}

var webhookCmd = &cobra.Command{
	Use:     "webhook",
	Short:   "Manage inbound webhooks",
	GroupID: "security",
	Long: `Manage inbound webhook receivers.

Each webhook is a stable URL at /hooks/<slug> that verifies an HMAC-SHA256
signature against a stored secret, answers as soon as it accepts the
delivery, and then calls one function of a reagent: the answer does not say
how the run ends. The webhook can carry arguments every delivery passes
(args_template, a JSON object by parameter name); a function with a
parameter named webhook receives the delivery there: its headers, body and
metadata.`,
}

var webhookGetCmd = &cobra.Command{
	Use:     "get <name>",
	Short:   "Get webhook info",
	Long:    "Show a webhook: the reagent and function it calls, the headers it reads (signature, and the timestamp and idempotency headers when set), and the arguments every delivery passes. The HMAC secret is never returned.",
	Example: "  cyfr webhook get github-push",
	Args:    cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.Webhook, ops.WebhookGetArgs{Name: args[0]})
		if err != nil {
			return handleToolError(err)
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}
		var hook ops.WebhookGetAnswer
		if err := ops.ReadAnswer(result, &hook); err != nil {
			return errors.New("CYFR's answer to webhook.get is not the shape this command line reads.")
		}
		renderWebhookDetail(hook)
		return nil
	},
}

var webhookListCmd = &cobra.Command{
	Use:     "list",
	Short:   "List all webhooks",
	Long:    "List all webhooks with their names, the reagent each calls, and URLs. HMAC secrets are never shown.",
	Example: "  cyfr webhook list",
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.Webhook, ops.WebhookListArgs{})
		if err != nil {
			return handleToolError(err)
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}
		var listed ops.WebhookListAnswer
		if err := ops.ReadAnswer(result, &listed); err != nil {
			return errors.New("CYFR's answer to webhook.list is not the shape this command line reads.")
		}
		renderWebhookList(listed.Webhooks)
		return nil
	},
}

var webhookUpdateCmd = &cobra.Command{
	Use:   "update <name>",
	Short: "Update a webhook (no secret rotation)",
	Long: `Update mutable fields on a webhook: the reagent and function it calls, the
arguments every delivery passes, signature header, description, or rate limit.
The HMAC secret is unchanged — use 'cyfr webhook rotate' to replace it.`,
	Example: `  cyfr webhook update github-push --target r:local.new-handler --function api#on-push
  cyfr webhook update slack-alerts --args '{"channel":"on-call"}'`,
	Args: cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		name := args[0]

		toolArgs := ops.WebhookUpdateArgs{Name: name}

		if target, _ := cmd.Flags().GetString("target"); cmd.Flags().Changed("target") {
			toolArgs.TargetRef = ops.Value(target)
		}
		if function, _ := cmd.Flags().GetString("function"); cmd.Flags().Changed("function") {
			toolArgs.Function = ops.Value(function)
		}
		if sigHeader, _ := cmd.Flags().GetString("signature-header"); cmd.Flags().Changed("signature-header") {
			toolArgs.SignatureHeader = ops.Value(sigHeader)
		}
		if rateLimit, _ := cmd.Flags().GetString("rate-limit"); cmd.Flags().Changed("rate-limit") {
			toolArgs.RateLimit = ops.Value(rateLimit)
		}
		if description, _ := cmd.Flags().GetString("description"); cmd.Flags().Changed("description") {
			toolArgs.Description = ops.Value(description)
		}

		argsJSON, _ := cmd.Flags().GetString("args")
		argsFile, _ := cmd.Flags().GetString("args-file")
		if argsJSON != "" || argsFile != "" {
			parsed, err := parseArgsTemplate(argsJSON, argsFile)
			if err != nil {
				return fmt.Errorf("Invalid args_template: %w", err)
			}
			toolArgs.ArgsTemplate = ops.Value(parsed)
		}

		// Reject no-op updates client-side (server will too, but a clearer message helps).
		if toolArgs.TargetRef.IsZero() && toolArgs.Function.IsZero() && toolArgs.SignatureHeader.IsZero() && toolArgs.RateLimit.IsZero() && toolArgs.Description.IsZero() && toolArgs.ArgsTemplate.IsZero() {
			return errors.New("No fields to update. Pass at least one of --target, --function, --signature-header, --rate-limit, --description, --args, or --args-file.")
		}

		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.Webhook, toolArgs)
		if err != nil {
			return handleToolError(err)
		}
		if flagJSON {
			output.JSON(result)
		} else {
			fmt.Printf("Webhook '%s' updated.\n", name)
			output.KeyValue(result)
		}
		return nil
	},
}

var webhookRevokeCmd = &cobra.Command{
	Use:     "revoke [name]",
	Short:   "Revoke a webhook for good",
	Long:    "Revoke a webhook for good: its URL stops accepting POSTs now, whichever secret signs them, so revoking ends an old secret before the time a rotation leaves it is up. It is no longer listed, and a revoked webhook is never turned on again: create a new one, under another name, since the revoked one keeps its name and its audit trail. Run without arguments for interactive selection.",
	Example: "  cyfr webhook revoke github-push",
	Args:    cobra.RangeArgs(0, 1),
	RunE: func(cmd *cobra.Command, args []string) error {
		// The ask is the catalog's, for every command alike (destroyAsk):
		// this command asks nothing of its own.
		name, err := selectWebhookName(cmd.Context(), args, "Select a webhook to revoke", "")
		if err != nil || name == "" {
			return err
		}

		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.Webhook, ops.WebhookRevokeArgs{Name: name})
		if err != nil {
			return handleToolError(err)
		}
		return renderResult(result)
	},
}

var webhookRotateCmd = &cobra.Command{
	Use:     "rotate [name]",
	Short:   "Rotate the HMAC secret for a webhook",
	Long:    "Generate a new HMAC secret. The old secret keeps working for a while after a rotation, so the sender's configuration can move to the new one; the answer says until when. 'cyfr webhook revoke' ends the webhook now. Run without arguments for interactive selection.",
	Example: "  cyfr webhook rotate github-push",
	Args:    cobra.RangeArgs(0, 1),
	RunE: func(cmd *cobra.Command, args []string) error {
		name, err := selectWebhookName(cmd.Context(), args, "Select a webhook to rotate", "Rotate webhook '%s'? The old secret keeps working for a while; the answer says until when.")
		if err != nil || name == "" {
			return err
		}

		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.Webhook, ops.WebhookRotateArgs{Name: name})
		if err != nil {
			return handleToolError(err)
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}
		// The rotation is done and its secret is shown this once: an answer
		// this command line cannot read is printed whole, secret included.
		var rotated ops.WebhookRotateAnswer
		if answered("webhook.rotate", result, &rotated) {
			renderWebhookRotated(rotated)
		}
		return nil
	},
}

// ============================================================================
// Helpers
// ============================================================================

// parseArgsTemplate reads a webhook's arguments, inline (--args) or from a
// file (--args-file), as a JSON object read strictly (jsonObject). It never
// names webhook, the parameter a delivery fills. Answers nil when neither
// is given.
func parseArgsTemplate(inline, file string) (map[string]any, error) {
	var raw []byte

	switch {
	case inline != "" && file != "":
		return nil, fmt.Errorf("--args and --args-file are mutually exclusive")
	case inline != "":
		raw = []byte(inline)
	case file != "":
		bytes, err := os.ReadFile(file)
		if err != nil {
			return nil, fmt.Errorf("reading %s: %w", file, err)
		}
		raw = bytes
	default:
		return nil, nil
	}

	obj, err := jsonObject(string(raw))
	if err != nil {
		return nil, err
	}
	if _, exists := obj["webhook"]; exists {
		return nil, fmt.Errorf("webhook is the parameter a delivery fills, never a template's")
	}
	return obj, nil
}

// selectWebhookName resolves the webhook a command acts on — see pickTarget
// for the argument/picker/confirm contract (a declined confirm returns ""
// with a nil error; callers stop there).
func selectWebhookName(ctx context.Context, args []string, promptTitle, confirmTemplate string) (string, error) {
	return pickTarget(ctx, args, selector{
		Title:   promptTitle,
		Confirm: confirmTemplate,
		Empty:   "No webhooks found. Make one on CYFR's Webhooks page.",
		Usage:   "Usage: provide <name> or run interactively",
		Fetch: func(ctx context.Context) ([]prompt.Option, error) {
			return prompt.FetchWebhooks(ctx, newClient())
		},
	})
}

// renderWebhookRotated prints the answer of a successful rotation: the
// webhook, its new secret and until when the old one still signs.
func renderWebhookRotated(rotated ops.WebhookRotateAnswer) {
	fmt.Printf("Webhook '%s' rotated.\n\n", rotated.Name)
	renderWebhookEndpoint(rotated.Url, rotated.Slug)
	renderWebhookSecret(rotated.Secret, "New secret")
	if until, err := time.Parse(time.RFC3339Nano, rotated.PreviousExpiresAt); err == nil {
		fmt.Printf("  The old secret keeps working until %s, %s from now. To end it now, revoke the webhook: cyfr webhook revoke %s\n",
			until.UTC().Format("2006-01-02 15:04:05 UTC"), hoursAndMinutes(until.Sub(webhookNow())), rotated.Name)
	}
}

// webhookNow is the clock a rotation's span is read against; tests stand
// in for it.
var webhookNow = time.Now

// hoursAndMinutes is d to the nearest minute, in hours and minutes.
func hoursAndMinutes(d time.Duration) string {
	minutes := int(d.Round(time.Minute) / time.Minute)
	if minutes < 0 {
		minutes = 0
	}
	unit := func(n int, one string) string {
		if n == 1 {
			return "1 " + one
		}
		return strconv.Itoa(n) + " " + one + "s"
	}
	switch h, m := minutes/60, minutes%60; {
	case h == 0:
		return unit(m, "minute")
	case m == 0:
		return unit(h, "hour")
	default:
		return unit(h, "hour") + " " + unit(m, "minute")
	}
}

// renderWebhookDetail prints a single webhook's fields for `webhook get`.
func renderWebhookDetail(hook ops.WebhookGetAnswer) {
	fmt.Printf("Webhook: %s\n\n", hook.Name)
	renderWebhookEndpoint(hook.Url, hook.Slug)
	line := func(label, value string) {
		if value != "" {
			fmt.Printf("  %-17s %s\n", label+":", value)
		}
	}
	text := func(value *string) string {
		if value == nil {
			return ""
		}
		return *value
	}
	line("Target", hook.TargetRef)
	line("Function", hook.Function)
	line("Signature header", hook.SignatureHeader)
	line("Timestamp header", text(hook.TimestampHeader))
	line("Idempotency key", text(hook.IdempotencyKeyHeader))
	line("Rate limit", text(hook.RateLimit))
	line("Description", text(hook.Description))
	line("Created", text(hook.CreatedAt))
	line("Rotated", text(hook.RotatedAt))
	if len(hook.ArgsTemplate) > 0 {
		raw, _ := json.MarshalIndent(hook.ArgsTemplate, "    ", "  ")
		fmt.Printf("  Arguments:\n    %s\n", string(raw))
	}
}

// renderWebhookList prints a table of webhooks for `webhook list`.
func renderWebhookList(hooks []ops.WebhookListAnswerWebhooksItem) {
	if len(hooks) == 0 {
		fmt.Println("No webhooks. Make one on CYFR's Webhooks page.")
		return
	}

	headers := []string{"NAME", "TARGET", "FUNCTION", "URL", "CREATED"}
	rows := make([]map[string]string, 0, len(hooks))
	for _, hook := range hooks {
		url, created := "", ""
		if hook.Url != nil {
			url = *hook.Url
		}
		if hook.CreatedAt != nil {
			created = *hook.CreatedAt
		}
		rows = append(rows, map[string]string{
			"NAME":     hook.Name,
			"TARGET":   hook.TargetRef,
			"FUNCTION": hook.Function,
			"URL":      url,
			"CREATED":  created,
		})
	}
	output.Table(headers, rows)
}

// renderWebhookEndpoint prints the webhook's URL, which the server answers
// absolute, at its shared address, or its path when it answers none.
func renderWebhookEndpoint(url *string, slug string) {
	if url != nil && *url != "" {
		fmt.Printf("  URL:    %s\n", *url)
		return
	}
	if slug != "" {
		fmt.Printf("  Path:   /hooks/%s\n", slug)
	}
}

func renderWebhookSecret(secret, label string) {
	if secret == "" {
		return
	}
	fmt.Printf("\n  %s: %s\n\n", label, secret)
	fmt.Println("  Copy this secret now. It will not be shown again.")
}
