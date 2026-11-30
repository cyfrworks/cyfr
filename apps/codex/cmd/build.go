// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"encoding/json"
	"fmt"
	"github.com/cyfr/codex/internal/ops"
	"os"

	"github.com/cyfr/codex/internal/output"
	"github.com/spf13/cobra"
)

func init() {
	rootCmd.AddCommand(buildCmd)
	buildCmd.AddCommand(buildCompileCmd)
	buildCmd.AddCommand(buildToolchainsCmd)
	buildCmd.AddCommand(buildValidateCmd)

	buildCompileCmd.Flags().Bool("resolve", false, "Rust: resolve the crates afresh and keep the new Cargo.lock (after a dependency changes)")
}

var buildCmd = &cobra.Command{
	Use:     "build",
	Short:   "Build reagents and tinctures",
	GroupID: "entries",
	Long:    "Compile reagents and tinctures, validate a WebAssembly binary, and list the build toolchains.",
}

var buildCompileCmd = &cobra.Command{
	Use:   "compile <reference>",
	Short: "Compile a reagent or tincture",
	Long: `Compile a scaffolded reagent's or tincture's source, save the output,
and register it. It must already exist (use 'cyfr new' to scaffold).

A reagent compiles Rust to WebAssembly with plain Cargo, into reagent.wasm
and its WIT. A tincture with a Vite or React scaffold compiles via npm + Vite
to static HTML/JS/CSS.

A reagent's first build resolves its crates and keeps the Cargo.lock it
wrote; every later build is locked to it, so a dependency the lock does not
cover is refused. After changing dependencies, compile with --resolve to
resolve afresh and keep the new lock.`,
	Example: `  cyfr build compile r:local.my-api:0.1.0
  cyfr build compile t:local.my-dashboard:0.1.0
  cyfr build compile --resolve r:local.my-api:0.1.0`,
	Args: cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		normalized, err := resolveRef(cmd.Context(), client, args[0])
		if err != nil {
			return err
		}
		buildID := randomHex(8)

		fmt.Fprintf(os.Stderr, "Compiling %s...\n", normalized)

		callArgs := ops.BuildCompileArgs{Reference: normalized,
			BuildId: ops.Value(buildID)}
		if resolve, _ := cmd.Flags().GetBool("resolve"); cmd.Flags().Changed("resolve") {
			callArgs.Resolve = ops.Value(resolve)
		}

		result, err := client.CallToolWithProgress(cmd.Context(), ops.Build, callArgs, progressPrinter())
		if err != nil {
			return handleToolError(err, "Compile failed")
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}

		status := strVal(result, "status")
		digest := strVal(result, "digest")
		size := result["size"]

		fmt.Printf("Status: %s\n", status)
		fmt.Printf("Reference: %s\n", normalized)
		fmt.Printf("Digest: %s\n", digest)
		if s, ok := size.(json.Number); ok {
			fmt.Printf("Size: %s bytes\n", s)
		}
		if note := registrationNote(strVal(result, "registration"), normalized); note != "" {
			fmt.Println(note)
		}
		return nil
	},
}

var buildToolchainsCmd = &cobra.Command{
	Use:   "toolchains",
	Short: "List available build toolchains",
	Long:  "Show which compilation toolchains are installed and available.",
	Args:  cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.Build, ops.BuildToolchainsArgs{})
		if err != nil {
			return handleToolError(err, "Toolchains query failed")
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}

		toolchains, ok := result["toolchains"].(map[string]any)
		if !ok {
			fmt.Println("No toolchain information available.")
			return nil
		}

		for name, info := range toolchains {
			tc, ok := info.(map[string]any)
			if !ok {
				continue
			}
			available := "no"
			if a, ok := tc["available"].(bool); ok && a {
				available = "yes"
			}
			desc := ""
			if d, ok := tc["description"].(string); ok {
				desc = d
			}
			fmt.Printf("%-10s available=%s  %s\n", name, available, desc)
		}
		return nil
	},
}

var buildValidateCmd = &cobra.Command{
	Use:   "validate <base64>",
	Short: "Validate a WASM binary",
	Long:  "Validate a base64-encoded WASM binary and show its metadata.",
	Args:  cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.Build, ops.BuildValidateArgs{WasmBase64: args[0]})
		if err != nil {
			return handleToolError(err, "Validate failed")
		}
		return renderResult(result)
	},
}

// registrationNote is the line a compile prints while the server still
// registers what it built, naming the command that shows the entry
// once it is registered; none once registration is done.
func registrationNote(registration, ref string) string {
	if registration == "" || registration == "done" {
		return ""
	}
	return fmt.Sprintf("Registration: %s (the server registers the artifact in the background; check 'cyfr inspect %s')", registration, ref)
}
