// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strings"

	"github.com/cyfr/codex/internal/mcp"
	"github.com/cyfr/codex/internal/ops"
	"github.com/cyfr/codex/internal/output"
	"github.com/cyfr/codex/internal/prompt"
	"github.com/cyfr/codex/internal/ref"
	"github.com/spf13/cobra"
)

func init() {
	searchCmd.Flags().BoolVarP(&flagVersions, "versions", "v", false, "Show all available versions")
	searchCmd.Flags().String("kind", "", "Search one kind: r for reagents, t for tinctures")
	searchCmd.Flags().Bool("embeddable", false, "Search only this athanor's reagents another reagent may embed as a library")
	rootCmd.AddCommand(searchCmd)
	inspectCmd.Flags().Bool("readme", false, "Include README.md content in output")
	rootCmd.AddCommand(inspectCmd)
	rootCmd.AddCommand(pullCmd)
	rootCmd.AddCommand(registryCmd)
	registryCmd.AddCommand(registryDiscoverCmd)
	newCmd.Flags().String("version", "0.1.0", "The new entry's version (semver)")
	newCmd.Flags().String("template", "", "Scaffold template (tincture only: vanilla, vite or react)")
	rootCmd.AddCommand(newCmd)
	forkCmd.Flags().String("name", "", "The fork's name (defaults to the original's)")
	forkCmd.Flags().String("version", "", "The fork's version (defaults to the original's)")
	rootCmd.AddCommand(forkCmd)
}

var searchCmd = &cobra.Command{
	Use:     "search <query>",
	Short:   "Search the Compendium and the registry",
	GroupID: "entries",
	Long:    "Search the entries installed here and on the registry by keyword, and list the matching references.\n\n" + ops.Glossary["reference"],
	Example: `  cyfr search sentiment
  cyfr search weather --kind t
  cyfr search indicators --embeddable
  cyfr search supabase --versions
  cyfr search "http client" --json`,
	Args: cobra.MinimumNArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		query := strings.Join(args, " ")
		searchArgs := ops.EntrySearchArgs{Query: ops.Value(query)}
		if kind, _ := cmd.Flags().GetString("kind"); kind != "" {
			searchArgs.Kind = ops.Value(kind)
		}
		embeddable, _ := cmd.Flags().GetBool("embeddable")
		if embeddable {
			searchArgs.Embeddable = ops.Value(true)
		}
		result, err := client.CallTool(cmd.Context(), ops.Entry, searchArgs)
		if err != nil {
			return handleToolError(err, "Search failed")
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}

		entries, _ := result["entries"].([]any)
		if len(entries) == 0 {
			fmt.Println("Nothing found.")
		}

		// Server handles deduplication and version merging.
		type searchRow struct {
			reference   string
			kind        string
			description string
			version     string
		}

		var rows []searchRow

		for _, c := range entries {
			entry, ok := c.(map[string]any)
			if !ok {
				continue
			}

			// Build version display from server-provided fields. A row
			// the local half did not return still names the versions the
			// person holds (held_versions, newest first).
			localVersion := strVal(entry, "local_version")
			if held, _ := entry["held_versions"].([]any); localVersion == "" && len(held) > 0 {
				localVersion, _ = held[0].(string)
			}
			remoteLatest := strVal(entry, "remote_latest")
			updateAvailable := false
			if ua, ok := entry["update_available"].(bool); ok {
				updateAvailable = ua
			}

			versionDisplay := ""
			switch {
			case updateAvailable && localVersion != "" && remoteLatest != "":
				versionDisplay = localVersion + " → " + remoteLatest
			case localVersion != "":
				versionDisplay = localVersion
			case remoteLatest != "":
				versionDisplay = remoteLatest + " (remote)"
			default:
				versionDisplay = strVal(entry, "version")
			}

			rows = append(rows, searchRow{
				reference:   strVal(entry, "entry_ref"),
				kind:        ref.KindWord(strVal(entry, "kind")),
				description: strVal(entry, "description"),
				version:     versionDisplay,
			})
		}

		if len(rows) > 0 {
			headers := []string{"REFERENCE", "KIND", "VERSION", "DESCRIPTION"}
			tableRows := make([]map[string]string, 0, len(rows))
			for _, r := range rows {
				tableRows = append(tableRows, map[string]string{
					"REFERENCE":   r.reference,
					"KIND":        r.kind,
					"VERSION":     r.version,
					"DESCRIPTION": r.description,
				})
			}
			output.Table(headers, tableRows)
			fmt.Fprintf(cmd.ErrOrStderr(), "\n%d result(s)\n", len(rows))
		}

		// Show all available versions per entry when --versions flag is set
		if flagVersions {
			fmt.Println()
			for _, c := range entries {
				entry, ok := c.(map[string]any)
				if !ok {
					continue
				}
				remoteVersions, _ := entry["remote_versions"].([]any)
				if len(remoteVersions) > 1 {
					label := strVal(entry, "entry_ref")
					if p := ref.ParseRef(label); p.HasVersion {
						label = strings.TrimSuffix(label, ":"+p.Version)
					}
					fmt.Printf("  %s versions: ", label)
					for i, v := range remoteVersions {
						if i > 0 {
							fmt.Print(", ")
						}
						fmt.Print(v)
					}
					fmt.Println()
				}
			}
		}

		// The registry's half: its failure is the answer's note; an answer
		// with no note and no drawn row of the registry's is a registry that
		// listed nothing. An embeddable search never asks it.
		if note, ok := result["note"].(string); ok && note != "" {
			fmt.Fprintf(os.Stderr, "\nWarning: %s\n", note)
		} else if !embeddable && !anyFromRegistry(entries) {
			fmt.Printf("The registry lists nothing matching %q.\n", query)
		}
		return nil
	},
}

var inspectCmd = &cobra.Command{
	Use:     "inspect [reference]",
	Short:   "Show an entry's details [interactive]",
	GroupID: "entries",
	Long:    "Show an entry's manifest, what it declares it needs and reaches, its dependencies and, for a reagent, its functions with their schemas. Run without arguments for interactive selection.",
	Example: `  cyfr inspect r:local.http:2.0.4
  cyfr inspect t:local.weather-lookup`,
	Args: cobra.RangeArgs(0, 1),
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		var originalInput string
		if len(args) >= 1 {
			originalInput = args[0]
		}
		normalized, err := pickTarget(cmd.Context(), args, selector{
			Title: "Select an entry to inspect",
			Empty: "Nothing is installed. Pull an entry first.",
			Usage: "Usage: cyfr inspect <reference>",
			Fetch: func(ctx context.Context) ([]prompt.Option, error) {
				return prompt.FetchEntries(ctx, client, "")
			},
			Normalize: func(ctx context.Context, arg string) (string, error) {
				return resolveRef(ctx, client, arg)
			},
		})
		if err != nil {
			return err
		}

		callArgs := ops.EntryInspectArgs{Reference: normalized}
		if includeReadme, _ := cmd.Flags().GetBool("readme"); cmd.Flags().Changed("readme") {
			callArgs.IncludeReadme = ops.Value(includeReadme)
		}
		result, err := client.CallTool(cmd.Context(), ops.Entry, callArgs)
		if err != nil {
			return handleToolError(err, "Inspect failed")
		}
		printResolutionFeedback(result, originalInput)
		if flagJSON {
			output.JSON(result)
		} else {
			output.KeyValue(result)
			printInspectDependencies(result)
			if readme, ok := result["readme"].(string); ok && readme != "" {
				fmt.Println("\n--- README ---")
				fmt.Println(readme)
			}
		}
		return nil
	},
}

var pullCmd = &cobra.Command{
	Use:     "pull <reference>",
	Short:   "Fetch an entry from the registry",
	GroupID: "entries",
	Long:    "Fetch an entry from the registry and install it here, with the dependencies its manifest requires. Leave the version out to fetch the newest: CYFR resolves it, and the reference it pulled is printed.",
	Example: `  cyfr pull r:acme.weather
  cyfr pull r:acme.sentiment:1.0.0`,
	Args: cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		normalized, err := checkedRef(args[0])
		if err != nil {
			return err
		}
		progressID := randomHex(8)

		result, err := client.CallToolWithProgress(cmd.Context(), ops.Entry, ops.EntryPullArgs{Reference: normalized,
			ProgressId: ops.Value(progressID)}, progressPrinter())
		if err != nil {
			return handleToolError(err, "Pull failed")
		}
		if flagJSON {
			output.JSON(result)
		} else {
			printPullReceipt(result)
		}
		return nil
	},
}

var newCmd = &cobra.Command{
	Use:     "new reagent|tincture <name>",
	Short:   "Scaffold a new reagent or tincture",
	GroupID: "entries",
	Long: `Create a new reagent or tincture under your athanor's entries, at r:local.<name>
or t:local.<name>.

A reagent gets a Cargo crate with its WIT and starter Rust source, exporting
api#greet. A tincture gets HTML/JS/CSS. Use --template vite for a Vite project,
or --template react for a React + TypeScript + Vite project; both ship the
lockfile their build installs from.`,
	Example: `  cyfr new reagent my-api
  cyfr new reagent my-api --version 0.2.0
  cyfr new tincture my-dashboard
  cyfr new tincture my-game --template vite
  cyfr new tincture my-chart --template react`,
	Args: cobra.ExactArgs(2),
	RunE: func(cmd *cobra.Command, args []string) error {
		kind, err := newKind(args[0])
		if err != nil {
			return err
		}
		name := args[1]
		version, _ := cmd.Flags().GetString("version")
		template, _ := cmd.Flags().GetString("template")

		toolArgs := ops.EntryCreateArgs{Kind: kind,
			Name:    name,
			Version: ops.Value(version)}
		if template != "" {
			toolArgs.Template = ops.Value(template)
		}

		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.Entry, toolArgs)
		if err != nil {
			return handleToolError(err, "Scaffold failed")
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}

		reference := strVal(result, "reference")
		fmt.Printf("Created %s\n", reference)

		if files, ok := result["files"].([]any); ok {
			for _, f := range files {
				if s, ok := f.(string); ok {
					fmt.Printf("  %s\n", s)
				}
			}
		}

		if steps, ok := result["next_steps"].([]any); ok && len(steps) > 0 {
			fmt.Println("\nNext steps:")
			for i, s := range steps {
				if str, ok := s.(string); ok {
					fmt.Printf("  %d. %s\n", i+1, str)
				}
			}
		}
		return nil
	},
}

var forkCmd = &cobra.Command{
	Use:     "fork <reference>",
	Short:   "Copy an entry into your local namespace",
	GroupID: "entries",
	Long: `Copy a published reagent or tincture into your local namespace to change it.

Copies its source, manifest and built files. The entry must carry its source
(src/): pull it with its source first.`,
	Example: `  cyfr fork r:acme.sentiment:1.0.0 --name my-sentiment
  cyfr fork t:acme.stock-dashboard:1.0.0
  cyfr fork r:acme.my-tool:1.0.0 --version 0.1.0`,
	Args: cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		// A reference with no version is sent as typed, and CYFR refuses
		// it: a fork copies the version it names.
		normalized, err := checkedRef(args[0])
		if err != nil {
			return err
		}

		toolArgs := ops.EntryForkArgs{Reference: normalized}
		if name, _ := cmd.Flags().GetString("name"); name != "" {
			toolArgs.Name = ops.Value(name)
		}
		if version, _ := cmd.Flags().GetString("version"); version != "" {
			toolArgs.Version = ops.Value(version)
		}

		result, err := client.CallTool(cmd.Context(), ops.Entry, toolArgs)
		if err != nil {
			return handleToolError(err, "Fork failed")
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}

		reference := strVal(result, "reference")
		forkedFrom := strVal(result, "forked_from")
		fmt.Printf("Forked %s → %s\n", forkedFrom, reference)

		if files, ok := result["files"].([]any); ok {
			for _, f := range files {
				if s, ok := f.(string); ok {
					fmt.Printf("  %s\n", s)
				}
			}
		}

		if steps, ok := result["next_steps"].([]any); ok && len(steps) > 0 {
			fmt.Println("\nNext steps:")
			for i, s := range steps {
				if str, ok := s.(string); ok {
					fmt.Printf("  %d. %s\n", i+1, str)
				}
			}
		}
		return nil
	},
}

var registryCmd = &cobra.Command{
	Use:     "registry",
	Short:   "OCI registry operations",
	GroupID: "admin",
	Long:    "Read what the registry, cyfr.run, holds for you: your identity, namespaces, tokens and members, and a publisher's entries.",
}

var registryDiscoverCmd = &cobra.Command{
	Use:     "discover <namespace>",
	Short:   "List a publisher's entries on the registry",
	Long:    "List the entries a publisher's namespace holds on the registry, newest first.",
	Example: `  cyfr registry discover alice`,
	Args: func(cmd *cobra.Command, args []string) error {
		if len(args) != 1 {
			return errors.New("Name one publisher's namespace: cyfr registry discover <namespace>")
		}
		return nil
	},
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.Entry, ops.EntryDiscoverArgs{Namespace: ops.Value(args[0])})
		if err != nil {
			return handleToolError(err, "Discover failed")
		}
		if entries, _ := result["entries"].([]any); !flagJSON && len(entries) == 0 {
			fmt.Printf("%s lists nothing under %s.\n", str(result["registry"]), args[0])
			return nil
		}
		return renderResult(result)
	},
}

// anyFromRegistry is whether a drawn search row is the registry's: one
// this athanor holds no version of, or one naming the registry's latest.
func anyFromRegistry(entries []any) bool {
	for _, e := range entries {
		if entry, ok := e.(map[string]any); ok &&
			(strVal(entry, "local_version") == "" || strVal(entry, "remote_latest") != "") {
			return true
		}
	}
	return false
}

// printPullReceipt prints what a pull pulled, as CYFR answers it: the
// reference it landed (resolved by CYFR when none was named), the
// dependencies pulled with it, and as warnings those that could not be
// pulled, the optional ones missing and CYFR's note.
func printPullReceipt(result map[string]any) {
	fmt.Printf("Pulled %s.\n", strVal(result, "entry_ref"))
	if refs := strList(result["pulled_dependencies"]); len(refs) > 0 {
		fmt.Printf("Pulled %d %s: %s\n", len(refs), pluralize("dependency", len(refs)), strings.Join(refs, ", "))
	}
	if refs := strList(result["failed_pulls"]); len(refs) > 0 {
		fmt.Printf("Warning: %d %s could not be pulled: %s\n", len(refs), pluralize("dependency", len(refs)), strings.Join(refs, ", "))
	}
	if refs := strList(result["optional_missing"]); len(refs) > 0 {
		fmt.Printf("Warning: %d optional %s not available: %s\n", len(refs), pluralize("dependency", len(refs)), strings.Join(refs, ", "))
	}
	if note := strVal(result, "warning"); note != "" {
		fmt.Printf("Warning: %s\n", note)
	}
}

// strList is the strings of a list in an answer.
func strList(value any) []string {
	items, _ := value.([]any)
	refs := make([]string, 0, len(items))
	for _, item := range items {
		if s, ok := item.(string); ok {
			refs = append(refs, s)
		}
	}
	return refs
}

// printInspectDependencies displays an entry's dependencies.
// Uses resolved inspect fields when available, otherwise the raw manifest.
func printInspectDependencies(result map[string]any) {
	// Check for resolved dependency fields (enriched inspect response)
	if deps, ok := result["dependencies"]; ok {
		fmt.Println("\nDependency Tree:")
		if tree, ok := deps.([]any); ok {
			printDepTree(tree, "  ")
		}

		if allSat, ok := result["all_satisfied"].(bool); ok {
			if allSat {
				fmt.Println("\nAll required dependencies satisfied.")
			} else {
				fmt.Println("\nMissing required dependencies:")
				if missing, ok := result["missing"].([]any); ok {
					for _, m := range missing {
						if s, ok := m.(string); ok {
							fmt.Printf("  - %s\n", s)
						}
					}
				}
			}
		}

		if optMissing, ok := result["optional_missing"].([]any); ok && len(optMissing) > 0 {
			refs := make([]string, 0, len(optMissing))
			for _, p := range optMissing {
				if s, ok := p.(string); ok {
					refs = append(refs, s)
				}
			}
			if len(refs) > 0 {
				fmt.Fprintf(os.Stderr, "\nOptional dependencies not available: %s\n", strings.Join(refs, ", "))
			}
		}

		if hasDyn, ok := result["has_dynamic"].(bool); ok && hasDyn {
			fmt.Println("\nThis reagent discovers additional dependencies at runtime.")
		}

		return
	}

	// Fallback: display from raw manifest
	manifest, ok := result["manifest"]
	if !ok {
		return
	}
	mMap, ok := manifest.(map[string]any)
	if !ok {
		return
	}
	deps, ok := mMap["dependencies"]
	if !ok {
		return
	}
	dMap, ok := deps.(map[string]any)
	if !ok {
		return
	}

	if static, ok := dMap["static"].([]any); ok && len(static) > 0 {
		fmt.Println("\nDependencies:")
		for _, dep := range static {
			if d, ok := dep.(map[string]any); ok {
				ref := d["ref"]
				optional := d["optional"]
				reason := d["reason"]
				marker := ""
				if opt, ok := optional.(bool); ok && opt {
					marker = " (optional)"
				}
				line := fmt.Sprintf("  - %v%s", ref, marker)
				if reason != nil && reason != "" {
					line += fmt.Sprintf(" — %v", reason)
				}
				fmt.Println(line)
			}
		}
	}

	if dynamic, ok := dMap["dynamic"].(map[string]any); ok {
		if desc, ok := dynamic["description"].(string); ok {
			fmt.Printf("\nDynamic: %s\n", desc)
		}
	}
}

// printDepTree recursively prints a dependency tree with indentation.
func printDepTree(nodes []any, indent string) {
	for _, node := range nodes {
		if n, ok := node.(map[string]any); ok {
			ref := n["dependency_ref"]
			marker := ""
			if opt, _ := n["optional"].(bool); opt {
				marker = " (optional)"
			}
			if cycle, ok := n["cycle"].(bool); ok && cycle {
				marker += " (cycle)"
			}
			fmt.Printf("%s- %v%s\n", indent, ref, marker)
			if children, ok := n["children"].([]any); ok && len(children) > 0 {
				printDepTree(children, indent+"  ")
			}
		}
	}
}

// printResolutionFeedback prints a message to stderr when the server auto-resolved
// a version-less ref to a specific version.
func printResolutionFeedback(result map[string]any, originalInput string) {
	if resolvedFrom, ok := result["resolved_from"].(string); ok && resolvedFrom != "" {
		if resolvedTo, ok := result["resolved_to"].(string); ok && resolvedTo != "" {
			fmt.Fprintf(os.Stderr, "Resolved %s -> %s\n", originalInput, resolvedTo)
		}
	}
}

func pluralize(word string, count int) string {
	if count == 1 {
		return word
	}
	if strings.HasSuffix(word, "y") {
		return word[:len(word)-1] + "ies"
	}
	return word + "s"
}

// newKind is the letter of the kind cyfr new makes, named by its word:
// reagent (r) or tincture (t).
func newKind(word string) (string, error) {
	switch word {
	case "reagent":
		return "r", nil
	case "tincture":
		return "t", nil
	}
	return "", fmt.Errorf("cyfr new makes a reagent or a tincture, not %q: cyfr new reagent <name> or cyfr new tincture <name>", word)
}

// checkedRef checks a reference a person typed: one that is not
// kind:namespace.name[:version] is refused here, before anything is asked
// of CYFR. It fills in nothing: an omitted version is the owner's to
// resolve or refuse (cyfr pull, cyfr fork).
func checkedRef(s string) (string, error) {
	s = strings.TrimSpace(s)
	if err := ref.Validate(ref.ParseRef(s)); err != nil {
		return "", err
	}
	return s, nil
}

// resolveRef checks a reference a person typed and, at a terminal, fills
// an omitted version with the newest one this athanor holds, for the
// commands that act on an installed entry (inspect, run, build, remove).
// Explicit versions pass through unchanged, as does a reference with no
// version in a script or with none held, for the server to resolve.
func resolveRef(ctx context.Context, client *mcp.Client, s string) (string, error) {
	s, err := checkedRef(s)
	if err != nil {
		return "", err
	}
	parsed := ref.ParseRef(s)
	if parsed.HasVersion || !prompt.IsInteractive(flagNoInteractive) {
		return s, nil
	}

	versions, err := prompt.FetchVersions(ctx, client, parsed.Kind, parsed.Namespace, parsed.Name)
	if err != nil {
		return "", fmt.Errorf("Failed to fetch versions: %w", err)
	}

	if len(versions) == 0 {
		return s, nil
	}
	// The newest held (versions are sorted descending).
	return parsed.WithVersion(versions[0]), nil
}
