// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"slices"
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
	Long:    "Search the entries installed here, those that come with CYFR and those on the registry by keyword, and list the matching references.\n\n" + ops.Glossary["reference"],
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
		var found ops.EntrySearchAnswer
		if err := ops.ReadAnswer(result, &found); err != nil {
			return errors.New("CYFR's answer to entry.search is not the shape this command line reads.")
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}
		if len(found.Entries) == 0 && len(found.Offered) == 0 {
			fmt.Println("Nothing found.")
		}

		// Server handles deduplication and version merging. A row the
		// registry listed carries the registry's own values, read as text.
		rows := make([]map[string]string, 0, len(found.Entries))
		for _, entry := range found.Entries {
			localVersion := ""
			if v, ok := entry.LocalVersion.Get(); ok && v != nil {
				localVersion = *v
			}
			remoteLatest := rawText(entry.RemoteLatest)
			updateAvailable, _ := entry.UpdateAvailable.Get()

			// The row's own version, "(remote)" when it is not held. The
			// update a registry offers is said on the rows it is between:
			// local_version is the newest held of the entry, whichever
			// version a row is.
			versionDisplay := rawText(entry.Version)
			if versionDisplay == "" {
				versionDisplay = remoteLatest
			}
			held := slices.Contains(entry.HeldVersions, versionDisplay)
			switch {
			case updateAvailable && (versionDisplay == localVersion || versionDisplay == remoteLatest):
				versionDisplay = localVersion + " → " + remoteLatest
			case versionDisplay != "" && !held && remoteLatest != "":
				versionDisplay += " (remote)"
			}

			reference, _ := entry.EntryRef.Get()
			rows = append(rows, map[string]string{
				"REFERENCE":   reference,
				"KIND":        ref.KindWord(rawText(entry.Kind)),
				"VERSION":     versionDisplay,
				"DESCRIPTION": rawText(entry.Description),
			})
		}

		if len(rows) > 0 {
			output.Table([]string{"REFERENCE", "KIND", "VERSION", "DESCRIPTION"}, rows)
			fmt.Fprintf(cmd.ErrOrStderr(), "\n%d result(s)\n", len(rows))
		}

		// Show all available versions per entry when --versions flag is set
		if flagVersions {
			fmt.Println()
			for _, entry := range found.Entries {
				remoteVersions, _ := entry.RemoteVersions.Get()
				if len(remoteVersions) > 1 {
					label, _ := entry.EntryRef.Get()
					if p := ref.ParseRef(label); p.HasVersion {
						label = strings.TrimSuffix(label, ":"+p.Version)
					}
					fmt.Printf("  %s versions: ", label)
					for i, v := range remoteVersions {
						if i > 0 {
							fmt.Print(", ")
						}
						fmt.Print(rawText(ops.Value(v)))
					}
					fmt.Println()
				}
			}
		}

		offered := make([]map[string]string, 0, len(found.Offered))
		for _, entry := range found.Offered {
			offered = append(offered, offeredRow(entry.EntryRef, string(entry.Kind), entry.Description, entry.Held))
		}
		printOffered(offered)

		// The registry's half: its failure is the answer's note; an answer
		// with no note and no drawn row of the registry's is a registry that
		// listed nothing. An embeddable search never asks it.
		if note, _ := found.Note.Get(); note != "" {
			fmt.Fprintf(os.Stderr, "\nWarning: %s\n", note)
		} else if !embeddable && !anyFromRegistry(found.Entries) {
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
		var entry ops.EntryInspectAnswer
		readErr := ops.ReadAnswer(result, &entry)
		if flagJSON {
			output.JSON(result)
		} else {
			output.KeyValue(result)
		}
		if readErr != nil {
			return errors.New("CYFR's answer to entry.inspect is not the shape this command line reads; it is shown above as given.")
		}
		printResolutionFeedback(entry, originalInput)
		if !flagJSON {
			printInspectDependencies(entry)
			if readme, _ := entry.Readme.Get(); readme != nil && *readme != "" {
				fmt.Println("\n--- README ---")
				fmt.Println(*readme)
			}
		}
		return nil
	},
}

var pullCmd = &cobra.Command{
	Use:     "pull <reference>",
	Short:   "Fetch an entry from the registry",
	GroupID: "entries",
	Long:    "Fetch an entry from the registry, or from what comes with CYFR, and install it here, with the dependencies its manifest requires. Leave the version out to fetch the newest: CYFR resolves it, and the reference it pulled is printed.",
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
		var pulled ops.EntryPullAnswer
		if !answered("entry.pull", result, &pulled) {
			return nil
		}
		if flagJSON {
			output.JSON(result)
		} else {
			printPullReceipt(pulled)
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
		var created ops.EntryCreateAnswer
		if !answered("entry.create", result, &created) {
			return nil
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}
		fmt.Printf("Created %s\n", created.Reference)
		printMade(created.Files, created.NextSteps)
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
		var forked ops.EntryForkAnswer
		if !answered("entry.fork", result, &forked) {
			return nil
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}
		fmt.Printf("Forked %s → %s\n", forked.ForkedFrom, forked.Reference)
		printMade(forked.Files, forked.NextSteps)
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
		var listed ops.EntryDiscoverAnswer
		if err := ops.ReadAnswer(result, &listed); err != nil {
			return errors.New("CYFR's answer to entry.discover is not the shape this command line reads.")
		}
		if !flagJSON && len(listed.Entries) == 0 {
			fmt.Printf("%s lists nothing under %s.\n", listed.Registry, args[0])
			return nil
		}
		return renderResult(result)
	},
}

// anyFromRegistry is whether a drawn search row is the registry's: one
// this athanor holds no version of, one naming the registry's latest, or
// one the registry answered versions of (a list holding only null among
// them: a versionless row of its).
func anyFromRegistry(entries []ops.EntrySearchAnswerEntriesItem) bool {
	for _, entry := range entries {
		local, _ := entry.LocalVersion.Get()
		remote, _ := entry.RemoteVersions.Get()
		if local == nil || *local == "" || rawText(entry.RemoteLatest) != "" || len(remote) > 0 {
			return true
		}
	}
	return false
}

// rawText is the text of a value the registry gave as its own, or "" when
// it gave none or no string.
func rawText(field ops.Field[json.RawMessage]) string {
	raw, ok := field.Get()
	if !ok {
		return ""
	}
	var text string
	if json.Unmarshal(raw, &text) != nil {
		return ""
	}
	return text
}

// printMade prints the files a new or forked entry was made with and the
// steps to take next.
func printMade(files, steps []string) {
	for _, file := range files {
		fmt.Printf("  %s\n", file)
	}
	if len(steps) > 0 {
		fmt.Println("\nNext steps:")
		for i, step := range steps {
			fmt.Printf("  %d. %s\n", i+1, step)
		}
	}
}

// printPullReceipt prints what a pull pulled, as CYFR answers it: the
// reference it landed (resolved by CYFR when none was named), the
// dependencies pulled with it, and as warnings those that could not be
// pulled, the optional ones missing and CYFR's note.
func printPullReceipt(pulled ops.EntryPullAnswer) {
	fmt.Printf("Pulled %s.\n", pulled.EntryRef)
	if refs, _ := pulled.PulledDependencies.Get(); len(refs) > 0 {
		fmt.Printf("Pulled %d %s: %s\n", len(refs), pluralize("dependency", len(refs)), strings.Join(refs, ", "))
	}
	if refs, _ := pulled.FailedPulls.Get(); len(refs) > 0 {
		fmt.Printf("Warning: %d %s could not be pulled: %s\n", len(refs), pluralize("dependency", len(refs)), strings.Join(refs, ", "))
	}
	if refs, _ := pulled.OptionalMissing.Get(); len(refs) > 0 {
		fmt.Printf("Warning: %d optional %s not available: %s\n", len(refs), pluralize("dependency", len(refs)), strings.Join(refs, ", "))
	}
	if note, _ := pulled.Warning.Get(); note != "" {
		fmt.Printf("Warning: %s\n", note)
	}
}

// printInspectDependencies displays an entry's dependencies: the resolved
// tree when the answer carries one, otherwise the manifest's own list.
func printInspectDependencies(entry ops.EntryInspectAnswer) {
	if tree, ok := entry.Dependencies.Get(); ok {
		fmt.Println("\nDependency Tree:")
		for _, node := range tree {
			printDepNode(node.DependencyRef, node.Optional, node.Cycle, "  ")
			printDepTree(node.Children, "    ")
		}

		if allSat, ok := entry.AllSatisfied.Get(); ok {
			if allSat {
				fmt.Println("\nAll required dependencies satisfied.")
			} else {
				fmt.Println("\nMissing required dependencies:")
				missing, _ := entry.Missing.Get()
				for _, m := range missing {
					fmt.Printf("  - %s\n", m)
				}
			}
		}

		if refs, _ := entry.OptionalMissing.Get(); len(refs) > 0 {
			fmt.Fprintf(os.Stderr, "\nOptional dependencies not available: %s\n", strings.Join(refs, ", "))
		}

		if hasDyn, _ := entry.HasDynamic.Get(); hasDyn {
			fmt.Println("\nThis reagent discovers additional dependencies at runtime.")
		}

		return
	}

	// The manifest is the entry's own document, read as it is written.
	var manifest struct {
		Dependencies struct {
			Static []struct {
				Ref      any  `json:"ref"`
				Optional bool `json:"optional"`
				Reason   any  `json:"reason"`
			} `json:"static"`
			Dynamic struct {
				Description string `json:"description"`
			} `json:"dynamic"`
		} `json:"dependencies"`
	}
	if json.Unmarshal(entry.Manifest, &manifest) != nil {
		return
	}

	if static := manifest.Dependencies.Static; len(static) > 0 {
		fmt.Println("\nDependencies:")
		for _, d := range static {
			marker := ""
			if d.Optional {
				marker = " (optional)"
			}
			line := fmt.Sprintf("  - %v%s", d.Ref, marker)
			if d.Reason != nil && d.Reason != "" {
				line += fmt.Sprintf(" — %v", d.Reason)
			}
			fmt.Println(line)
		}
	}

	if desc := manifest.Dependencies.Dynamic.Description; desc != "" {
		fmt.Printf("\nDynamic: %s\n", desc)
	}
}

// printDepNode prints one node of the dependency tree.
func printDepNode(ref any, optional, cycle bool, indent string) {
	marker := ""
	if optional {
		marker = " (optional)"
	}
	if cycle {
		marker += " (cycle)"
	}
	fmt.Printf("%s- %v%s\n", indent, ref, marker)
}

// printDepTree prints the tree below its first level, which the
// declaration leaves as JSON: a recursive tree has no finite record.
func printDepTree(nodes []json.RawMessage, indent string) {
	for _, raw := range nodes {
		var node struct {
			DependencyRef any               `json:"dependency_ref"`
			Optional      bool              `json:"optional"`
			Cycle         bool              `json:"cycle"`
			Children      []json.RawMessage `json:"children"`
		}
		if json.Unmarshal(raw, &node) != nil {
			continue
		}
		printDepNode(node.DependencyRef, node.Optional, node.Cycle, indent)
		printDepTree(node.Children, indent+"  ")
	}
}

// printResolutionFeedback says on stderr which version CYFR resolved a
// version-less reference to: the answer names what was asked
// (resolved_from) beside the entry it read (entry_ref).
func printResolutionFeedback(entry ops.EntryInspectAnswer, originalInput string) {
	if from, _ := entry.ResolvedFrom.Get(); from != "" && entry.EntryRef != "" {
		fmt.Fprintf(os.Stderr, "Resolved %s -> %s\n", originalInput, entry.EntryRef)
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
// resolve or refuse (cyfr run, cyfr pull, cyfr fork).
func checkedRef(s string) (string, error) {
	s = strings.TrimSpace(s)
	if err := ref.Validate(ref.ParseRef(s)); err != nil {
		return "", err
	}
	return s, nil
}

// resolveRef checks a reference a person typed and, at a terminal, fills
// an omitted version with the newest one this athanor holds, for the
// commands that act on an installed entry (inspect, build, remove).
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
