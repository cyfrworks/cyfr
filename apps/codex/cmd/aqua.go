// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"context"
	"errors"
	"fmt"
	"strings"

	"github.com/cyfr/codex/internal/ops"
	"github.com/cyfr/codex/internal/output"
	"github.com/cyfr/codex/internal/prompt"
	"github.com/spf13/cobra"
)

func init() {

	rootCmd.AddCommand(aquaCmd)
	aquaCmd.AddCommand(aquaListCmd)
	aquaCmd.AddCommand(aquaGetCmd)
	aquaCmd.AddCommand(aquaStatusCmd)
	aquaCmd.AddCommand(aquaSkillsCmd)
	aquaSkillsCmd.AddCommand(aquaSkillsListCmd)
	aquaSkillsCmd.AddCommand(aquaSkillsGetCmd)
}

var aquaCmd = &cobra.Command{
	Use:     "aqua",
	Short:   "The athanor's Aqua — its soul, rules, crew and scrolls",
	GroupID: "admin",
	Long: `The athanor has one assistant, Aqua. This command manages what it is made of:

  the soul      aqua.md — who Aqua is (name "aqua"); edited, never created or deleted
  the rules     aqua/rules.md — the athanor's rules, read by Aqua and every crew member
                before each turn; edited in Files, never deleted
  the crew      who Aqua hands jobs to, each on a brain of its own — aqua/crew/<name>.md
  the scrolls   how a job is done, for Aqua and its crew — kept in packs, aqua/scrolls/<pack>/
  the guides    the read-only documentation guides

"list" shows all of it but the rules; "get" reads the soul, a crew member or a guide;
"skills" reads the scrolls; "status" says which files are shipped, edited or yours.
Aqua's page in CYFR restores the shipped set.

You ask Aqua itself on CYFR's screen: no command speaks to it.`,
}

var aquaListCmd = &cobra.Command{
	Use:   "list",
	Short: "List the soul, crew, guides and scrolls",
	Long:  "List the soul, its crew and the guides, then the scrolls Aqua has learned; the rules file is edited in Files and not listed here.",
	Example: `  cyfr aqua list
  cyfr aqua list --json`,
	Args: cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.Aqua, ops.AquaListArgs{})
		if err != nil {
			return handleToolError(err)
		}
		scrolls, scrollsErr := client.CallTool(cmd.Context(), ops.Aqua, ops.AquaSkillListArgs{})

		var roster ops.AquaListAnswer
		if err := ops.ReadAnswer(result, &roster); err != nil {
			return unreadAquaAnswer("aqua.list")
		}
		var index *ops.AquaSkillListAnswer
		if scrollsErr == nil {
			index = &ops.AquaSkillListAnswer{}
			if err := ops.ReadAnswer(scrolls, index); err != nil {
				return unreadAquaAnswer("aqua.skill_list")
			}
		}
		if flagJSON {
			output.JSON(withScrolls(result, scrolls, scrollsErr))
			return nil
		}
		renderAquaList(roster, index, scrollsErr)
		return nil
	},
}

var aquaGetCmd = &cobra.Command{
	Use:   "get [name]",
	Short: "Display the soul, a crew member or a guide",
	Long:  "Retrieve and display the soul (name aqua), one of its crew, or a guide by name. Run without arguments for interactive selection. Scrolls are read with `cyfr aqua skills get`.",
	Example: `  cyfr aqua get aqua
  cyfr aqua get reagent-guide
  cyfr aqua get tincture-guide --json`,
	Args: cobra.RangeArgs(0, 1),
	RunE: func(cmd *cobra.Command, args []string) error {
		name, err := pickTarget(cmd.Context(), args, selector{
			Title: "Select the soul, a crew member or a guide",
			Empty: "Nothing to show.",
			Usage: "Usage: cyfr aqua get <name>",
			Fetch: func(ctx context.Context) ([]prompt.Option, error) {
				return prompt.FetchGuides(ctx, newClient())
			},
		})
		if err != nil || name == "" {
			return err
		}

		client := newClient()
		result, err := client.CallTool(cmd.Context(), ops.Aqua, ops.AquaGetArgs{Name: name})
		if err != nil {
			return handleToolError(err)
		}
		var agent ops.AquaGetAnswer
		if err := ops.ReadAnswer(result, &agent); err != nil || !agentComplete(agent) {
			return unreadAquaAnswer("aqua.get")
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}
		renderAquaAgent(agent)
		return nil
	},
}

var aquaStatusCmd = &cobra.Command{
	Use:   "status",
	Short: "Which files are shipped, edited or yours",
	Long: `Show every file in the athanor's aqua tree and where it comes from:

  bundled   as it comes with CYFR
  edited    a shipped file the athanor changed
  yours     a crew member the athanor made

Aqua's page in CYFR restores the shipped set.`,
	Example: `  cyfr aqua status
  cyfr aqua status --json`,
	Args: cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		result, err := newClient().CallTool(cmd.Context(), ops.Aqua, ops.AquaStatusArgs{})
		if err != nil {
			return handleToolError(err)
		}
		var status ops.AquaStatusAnswer
		if err := ops.ReadAnswer(result, &status); err != nil {
			return unreadAquaAnswer("aqua.status")
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}
		renderAquaStatus(status)
		return nil
	},
}

var aquaSkillsCmd = &cobra.Command{
	Use:   "skills",
	Short: "The scrolls Aqua has learned",
	Long: "Read the scrolls — the procedures the athanor's Aqua keeps in packs, each named by its pack and its name (mine:release-notes). " +
		"Run bare (or with list) for the index, get for one scroll's body.",
	Example: `  cyfr aqua skills
  cyfr aqua skills get mine:release-notes`,
	Args: cobra.NoArgs,
	RunE: runAquaSkillsList,
}

var aquaSkillsListCmd = &cobra.Command{
	Use:   "list",
	Short: "List the scrolls",
	Example: `  cyfr aqua skills list
  cyfr aqua skills list --json`,
	Args: cobra.NoArgs,
	RunE: runAquaSkillsList,
}

func runAquaSkillsList(cmd *cobra.Command, args []string) error {
	result, err := newClient().CallTool(cmd.Context(), ops.Aqua, ops.AquaSkillListArgs{})
	if err != nil {
		return handleToolError(err)
	}
	var index ops.AquaSkillListAnswer
	if err := ops.ReadAnswer(result, &index); err != nil {
		return unreadAquaAnswer("aqua.skill_list")
	}
	if flagJSON {
		output.JSON(result)
		return nil
	}
	renderScrollList(index)
	return nil
}

var aquaSkillsGetCmd = &cobra.Command{
	Use:   "get [name]",
	Short: "Display a scroll",
	Long:  "Retrieve and display one scroll by its full name, its pack and its name — its description, then its body. Run without arguments for interactive selection.",
	Example: `  cyfr aqua skills get mine:release-notes
  cyfr aqua skills get mine:release-notes --json`,
	Args: cobra.RangeArgs(0, 1),
	RunE: func(cmd *cobra.Command, args []string) error {
		name, err := pickTarget(cmd.Context(), args, selector{
			Title: "Select a scroll",
			Empty: "No scrolls yet.",
			Usage: "Usage: cyfr aqua skills get <name>",
			Fetch: func(ctx context.Context) ([]prompt.Option, error) {
				return prompt.FetchScrolls(ctx, newClient())
			},
		})
		if err != nil || name == "" {
			return err
		}

		result, err := newClient().CallTool(cmd.Context(), ops.Aqua, ops.AquaSkillGetArgs{Name: name})
		if err != nil {
			return handleToolError(err)
		}
		var scroll ops.AquaSkillGetAnswer
		if err := ops.ReadAnswer(result, &scroll); err != nil || !scrollComplete(scroll) {
			return unreadAquaAnswer("aqua.skill_get")
		}
		if flagJSON {
			output.JSON(result)
			return nil
		}
		renderScroll(scroll)
		return nil
	},
}

// agentComplete says whether get's answer holds what its own entry
// requires beyond the fields every entry shares: a guide's text, a crew
// member's file, the soul's file with its prompt and its digest.
func agentComplete(agent ops.AquaGetAnswer) bool {
	_, content := agent.Content.Get()
	_, title := agent.Title.Get()
	_, digest := agent.ContentDigest.Get()
	switch agent.Type {
	case "doc":
		return content
	case "crew":
		return title
	default:
		return title && content && digest
	}
}

// scrollComplete says whether skill_get's answer, asked with no path, is a
// whole scroll: its body, files and digest.
func scrollComplete(scroll ops.AquaSkillGetAnswer) bool {
	_, content := scroll.Content.Get()
	_, resources := scroll.Resources.Get()
	_, digest := scroll.ContentDigest.Get()
	return scroll.Format == "markdown" && content && resources && digest
}

// unreadAquaAnswer is the error of a read whose answer this command line
// cannot read as its declaration says, under --json too: nothing is
// printed from it.
func unreadAquaAnswer(operation string) error {
	return errors.New("CYFR's answer to " + operation + " is not the shape this command line reads.")
}

// withScrolls folds the second call of a listing into the first so one
// listing goes out under --json: the scrolls ride the soul/crew/guides
// result under their own wire key — or, when that call failed, its error
// does, so the soul, crew and guides still show and the JSON says what
// is missing.
func withScrolls(result, scrolls map[string]any, err error) map[string]any {
	if err != nil {
		result["skills_error"] = err.Error()
		return result
	}
	result["skills"] = scrolls["skills"]
	return result
}

// --- rendering ---

// aquaRow is one named entry of a listing: its name, title and line.
type aquaRow struct{ name, title, description string }

// renderAquaList prints the soul, the crew and the guides — the roster's
// guides, soul first — in sections, then the scrolls (or the one line
// saying why there are none to show). One name column across every
// section, so the eye reads it as one listing.
func renderAquaList(roster ops.AquaListAnswer, index *ops.AquaSkillListAnswer, scrollsErr error) {
	width := 0
	for _, g := range roster.Guides {
		width = max(width, len(g.Name))
	}
	if index != nil {
		for _, s := range index.Skills {
			width = max(width, len(s.Name))
		}
	}

	sections := []struct {
		heading string
		kind    ops.AquaListAnswerGuidesItemType
	}{
		{"Soul", "soul"},
		{"Crew", "crew"},
		{"Guides", "doc"},
	}
	for _, s := range sections {
		fmt.Println(s.heading)
		n := 0
		for _, g := range roster.Guides {
			if g.Type != s.kind {
				continue
			}
			printAquaRow(width, aquaRow{g.Name, g.Title, g.Description})
			n++
		}
		if n == 0 {
			fmt.Println("  none")
		}
	}

	if scrollsErr != nil {
		fmt.Printf("Scrolls: unavailable (%s)\n", scrollsErr.Error())
		return
	}
	fmt.Println("Scrolls")
	if index == nil || len(index.Skills) == 0 {
		fmt.Println("  none yet")
		return
	}
	for _, s := range index.Skills {
		printAquaRow(width, aquaRow{s.Name, s.Title, s.Description})
	}
}

// renderAquaAgent prints what get answered: the soul's prompt or a
// guide's text, or, for a crew member, which has no prompt, its line,
// what not to hand it, its brain and model, whether it is off and what it
// may use.
func renderAquaAgent(agent ops.AquaGetAnswer) {
	if content, ok := agent.Content.Get(); ok {
		fmt.Println(content)
		return
	}
	title, _ := agent.Title.Get()
	description, _ := agent.Description.Get()
	printAquaRow(len(agent.Name), aquaRow{agent.Name, title, description})
	if avoid, _ := agent.Avoid.Get(); avoid != "" {
		fmt.Printf("  Avoid: %s\n", avoid)
	}
	if program, _ := agent.Program.Get(); program != nil {
		fmt.Printf("  Program: %s\n", *program)
	}
	if brain, _ := agent.BrainRef.Get(); brain != nil {
		fmt.Printf("  Reagent: %s\n", *brain)
	}
	if model, _ := agent.Model.Get(); model != nil {
		fmt.Printf("  Model: %s\n", *model)
	}
	if off, _ := agent.Disabled.Get(); off {
		fmt.Println("  Off: set aside")
	}
	if tools, _ := agent.Tools.Get(); len(tools) > 0 {
		fmt.Printf("  May use: %s\n", strings.Join(tools, ", "))
	}
}

// printAquaRow prints one named entry: the name, then its title and
// description joined by a dash — the title left out when it only repeats
// the name (a scroll's usually does).
func printAquaRow(width int, row aquaRow) {
	var about string
	switch {
	case row.title != "" && row.title != row.name && row.description != "":
		about = row.title + " — " + row.description
	case row.title != "" && row.title != row.name:
		about = row.title
	default:
		about = row.description
	}
	fmt.Printf("  %-*s  %s\n", width, row.name, about)
}

// aquaStateLabel puts the wire provenance into the words the CLI uses:
// bundled stays, bundled_modified is "edited", user is "yours".
func aquaStateLabel(state string) string {
	switch state {
	case "bundled_modified":
		return "edited"
	case "user":
		return "yours"
	}
	return state
}

// renderAquaStatus prints one line per file with where it comes from.
func renderAquaStatus(status ops.AquaStatusAnswer) {
	if len(status.Files) == 0 {
		fmt.Println("No files.")
		return
	}
	rows := make([]map[string]string, 0, len(status.Files))
	for _, f := range status.Files {
		rows = append(rows, map[string]string{
			"PATH":  f.Path,
			"STATE": aquaStateLabel(string(f.State)),
		})
	}
	output.Table([]string{"PATH", "STATE"}, rows)
}

// renderScrollList prints the scroll index: name and the one line each
// scroll shows.
func renderScrollList(index ops.AquaSkillListAnswer) {
	if len(index.Skills) == 0 {
		fmt.Println("No scrolls in the packs switched on — keep packs on the Aqua page's Scrolls.")
		return
	}
	rows := make([]map[string]string, 0, len(index.Skills))
	for _, s := range index.Skills {
		rows = append(rows, map[string]string{
			"NAME":        s.Name,
			"DESCRIPTION": s.Description,
		})
	}
	output.Table([]string{"NAME", "DESCRIPTION"}, rows)
}

// renderScroll prints one scroll: its name and description, the files
// that ride beside its SKILL.md when there are any, then the body.
func renderScroll(scroll ops.AquaSkillGetAnswer) {
	if description, _ := scroll.Description.Get(); description != "" {
		fmt.Printf("%s — %s\n", scroll.Name, description)
	} else {
		fmt.Println(scroll.Name)
	}
	if resources, _ := scroll.Resources.Get(); len(resources) > 0 {
		fmt.Printf("Resources: %s\n", strings.Join(resources, ", "))
	}
	fmt.Println()
	content, _ := scroll.Content.Get()
	fmt.Println(content)
}
