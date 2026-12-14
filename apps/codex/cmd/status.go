// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"errors"
	"fmt"
	"github.com/cyfr/codex/internal/ops"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"strings"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/output"
	"github.com/cyfr/codex/internal/release"
	"github.com/cyfr/codex/internal/version"
	"github.com/spf13/cobra"
)

func init() {
	statusCmd.Flags().String("scope", "all", "Check specific service: aqua, arca, compendium (with the registry), opus, sanctum")
	rootCmd.AddCommand(statusCmd)
	rootCmd.AddCommand(notifyCmd)
}

var statusCmd = &cobra.Command{
	Use:     "status",
	Short:   "Check system health",
	GroupID: "identity",
	Long:    "Query the health of each CYFR service. Use --scope to check a single service instead of all of them.",
	Example: `  cyfr status
  cyfr status --scope sanctum
  cyfr status --json`,
	RunE: func(cmd *cobra.Command, args []string) error {
		scope, _ := cmd.Flags().GetString("scope")

		client := newClient()
		if err := noCYFRHere(client.BaseURL); err != nil {
			return err
		}
		result, err := client.CallTool(cmd.Context(), ops.System, ops.SystemStatusArgs{Scope: ops.Value(scope)})
		if err != nil {
			return handleToolError(err)
		}
		// Read in both output modes: --json changes how a readable answer
		// is printed, never whether it is read.
		var status ops.SystemStatusAnswer
		unread := ops.ReadAnswer(result, &status)
		if flagJSON {
			if unread != nil {
				return errors.New("CYFR's answer to system.status is not the shape this command line reads.")
			}
			result["cli_version"] = version.Version
			result["cli_commit"] = version.Commit
			result["cli_date"] = version.Date
			output.JSON(result)
		} else {
			fmt.Printf("cyfr v%s (commit: %s, built: %s)\n\n", version.Version, version.Commit, version.Date)
			output.KeyValue(statusRows("", result))

			if unread != nil {
				return errors.New("CYFR's answer to system.status is not the shape this command line reads; it is shown above as given.")
			}
			// Hint if registry is not reachable
			if regStatus, ok := status.Services["registry"]; ok && regStatus != "ok" {
				fmt.Fprintf(os.Stderr, "\nRegistry is %s: check this server's connection to it.\n", regStatus)
			}

			if n := updateNotice(); n != "" {
				fmt.Println("\n" + n)
			}
		}
		return nil
	},
}

// statusRows is the status answer as one row per value: a nested map's
// values under its key joined by a dot (services.arca), so the renderer
// prints no JSON block.
func statusRows(prefix string, values map[string]any) map[string]any {
	rows := make(map[string]any, len(values))
	for k, v := range values {
		if nested, ok := v.(map[string]any); ok && len(nested) > 0 {
			for nk, nv := range statusRows(prefix+k+".", nested) {
				rows[nk] = nv
			}
			continue
		}
		rows[prefix+k] = v
	}
	return rows
}

// noCYFRHere refuses a call to this computer's own loopback where CYFR's
// folder is a hosting machine's, the one whose .env sets CYFR_ENTERPRISE=on
// (release.Enterprise, as cyfr update and cyfr access read it): the machine
// serves each CYFR at its own address, through the proxy, and none of its
// own at the loopback, which answers every request not found.
func noCYFRHere(address string) error {
	u, err := url.Parse(address)
	if err != nil {
		return nil
	}
	host := strings.ToLower(u.Hostname())
	if ip := net.ParseIP(host); host != "localhost" && (ip == nil || !ip.IsLoopback()) {
		return nil
	}
	if !hostingFolder() {
		return nil
	}
	return errors.New("A hosting machine has no CYFR of its own: name one with --url https://<its address>.")
}

// hostingFolder is whether CYFR's folder is a hosting machine's: its .env
// sets CYFR_ENTERPRISE=on (release.Enterprise, as cyfr update and cyfr
// access read it).
func hostingFolder() bool {
	dir, err := cyfrFolder()
	if err != nil {
		return false
	}
	values, err := access.ReadEnvValues(filepath.Join(dir, ".env"))
	if err != nil {
		return false
	}
	hosting, _ := release.Enterprise(values)
	return hosting
}

// hostingAnnotation marks a command that changes or prints how this
// machine's own CYFR is reached or shown, which a hosting machine has none
// of: the root's first step refuses it there (refuseOnHosting), before it
// asks, writes or starts anything.
const hostingAnnotation = "cyfr.hosting-refused"

// refuseOnHosting refuses c where CYFR's folder is a hosting machine's
// and c is a command it has no use for (hostingAnnotation): each CYFR it
// holds is reached at the address its proxy serves.
func refuseOnHosting(c *cobra.Command) error {
	if c.Annotations[hostingAnnotation] == "" || !hostingFolder() {
		return nil
	}
	return fmt.Errorf("A hosting machine has no CYFR of its own for %s to act on: each CYFR it holds is reached at the address its proxy serves.", c.CommandPath())
}

var notifyCmd = &cobra.Command{
	Use:     "notify <event> <target>",
	Short:   "Send a webhook notification",
	GroupID: "admin",
	Long: `Has CYFR POST one JSON body to the target URL, to tell an outside system
such as Slack or PagerDuty that something happened. The body is
{"event": <event>, "payload": {}, "source": "cyfr", "user_id": <your
person's id>, "timestamp": <now, ISO 8601>}, so the target learns your
person's id. The target must be a public address: CYFR refuses a private
one, follows no redirect and reads only the answer's status. It needs the
admin permission.`,
	Example: `  cyfr notify deployment.complete https://hooks.slack.com/T0/B0/xxx
  cyfr notify audit.export https://example.com/webhook`,
	Args: cobra.ExactArgs(2),
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.System, ops.SystemNotifyArgs{Event: args[0],
			Target: args[1]})
		if err != nil {
			return handleToolError(err)
		}
		return renderResult(result)
	},
}
