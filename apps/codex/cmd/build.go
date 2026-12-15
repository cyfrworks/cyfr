// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"errors"
	"fmt"
	"os"
	"strings"

	"github.com/cyfr/codex/internal/ops"
	"github.com/cyfr/codex/internal/output"
	"github.com/cyfr/codex/internal/refusal"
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
  cyfr build compile t:local.my-chart:0.1.0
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

		printed := map[string]bool{}
		show := progressPrinter()
		result, err := client.CallToolWithProgress(cmd.Context(), ops.Build, callArgs, func(params map[string]any) {
			show(params)
			printed[str(params["phase"])+": "+str(params["message"])] = true
		})
		if err != nil {
			return handleToolError(afterLog(err, printed), "Compile failed")
		}
		var built ops.BuildCompileAnswer
		if !answered("build.compile", result, &built) {
			return nil
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}
		fmt.Printf("Status: %s\n", built.Status)
		fmt.Printf("Reference: %s\n", normalized)
		if digest, ok := built.Digest.Get(); ok {
			fmt.Printf("Digest: %s\n", digest)
		}
		if size, ok := built.Size.Get(); ok {
			fmt.Printf("Size: %d bytes\n", size)
		}
		if registration, ok := built.Registration.Get(); ok {
			fmt.Printf("Registration: %s\n", registration)
		}
		return nil
	},
}

// afterLog is a failed build's refusal as it is said after the log: the
// refusal's sentence is followed by the build's whole log, "phase: message"
// a line, which printed holds as the progress showed it. Any line the
// progress did not show is printed first, so the sentence alone ends the
// output. Under --json, and when no log line follows the sentence, the
// refusal is returned as it came.
func afterLog(err error, printed map[string]bool) error {
	refused := (*refusal.Error)(nil)
	if flagJSON || !errors.As(err, &refused) {
		return err
	}
	first, rest, _ := strings.Cut(refused.Message, "\n")
	for at := range first {
		logged, ok := strings.CutPrefix(first[at:], ": ")
		if !ok || !printed[logged] {
			continue
		}
		for line := range strings.Lines(rest) {
			if line = strings.TrimSuffix(line, "\n"); !printed[line] {
				fmt.Fprintln(os.Stderr, line)
			}
		}
		return &refusal.Error{Class: refused.Class, Message: first[:at]}
	}
	return err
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
		var answer ops.BuildToolchainsAnswer
		if err := ops.ReadAnswer(result, &answer); err != nil {
			return errors.New("CYFR's answer to build.toolchains is not the shape this command line reads.")
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}
		tc := answer.Toolchains
		printToolchain("rust", tc.Rust.Available, tc.Rust.Description)
		printToolchain("javascript", tc.Javascript.Available, tc.Javascript.Description)
		return nil
	},
}

var buildValidateCmd = &cobra.Command{
	Use:   "validate <base64>",
	Short: "Validate a WASM binary",
	Long:  "Validate a base64-encoded WASM binary and show its metadata. Exits 1 when the binary is not valid.",
	Args:  cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.Build, ops.BuildValidateArgs{WasmBase64: args[0]})
		if err != nil {
			return handleToolError(err, "Validate failed")
		}
		_ = renderResult(result)
		var checked ops.BuildValidateAnswer
		if err := ops.ReadAnswer(result, &checked); err != nil {
			return errors.New("CYFR's answer to build.validate is not the shape this command line reads; it is shown above as given.")
		}
		// The answer is the exit status too, for a script that reads it.
		if !checked.Valid {
			why, _ := checked.Message.Get()
			if why == "" {
				why, _ = checked.Reason.Get()
			}
			// The server's own refusal says what the binary is.
			return errors.New(why)
		}
		return nil
	},
}

// printToolchain prints one toolchain line: whether it is available and
// what it is.
func printToolchain(name string, available bool, description *string) {
	said := "no"
	if available {
		said = "yes"
	}
	desc := ""
	if description != nil {
		desc = *description
	}
	fmt.Printf("%-10s available=%s  %s\n", name, said, desc)
}
