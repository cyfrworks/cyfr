// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"fmt"
	"os"

	"github.com/cyfr/codex/internal/access"
	"github.com/spf13/cobra"
)

func init() {
	internalCmd.AddCommand(dockerRunCmd, setupProjectCmd, folderHoldsCYFRCmd)
	rootCmd.AddCommand(internalCmd)
}

// internalCmd holds the commands cyfr and its install script run of it,
// and no person runs.
var internalCmd = &cobra.Command{
	Use:    "internal",
	Short:  "Commands cyfr runs of itself",
	Hidden: true,
}

// dockerRunCmd is the watchdog the access engine starts each docker call
// through (access.WatchdogMain): it holds the lock's descriptor it
// inherited and ends the call at its deadline. Its arguments are the
// engine's, passed through unparsed, and its exit status is the call's, so
// it ends the process itself rather than answer Execute.
var dockerRunCmd = &cobra.Command{
	Use:                "docker-run",
	Short:              "Run one docker call to its deadline, holding the stack's lock",
	Hidden:             true,
	DisableFlagParsing: true,
	Run: func(cmd *cobra.Command, args []string) {
		os.Exit(access.WatchdogMain(args, os.Stdin, os.Stdout, os.Stderr))
	},
}

// folderHoldsCYFRCmd answers the install script whether CYFR's folder
// holds a CYFR, so the script runs the first run only where none is: it
// prints yes or no (folderHolds), and refuses as every command does a
// folder setting it refuses and a folder it cannot look at.
var folderHoldsCYFRCmd = &cobra.Command{
	Use:    "folder-holds-cyfr",
	Short:  "Print whether CYFR's folder holds a CYFR: yes or no",
	Hidden: true,
	Args:   cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		dir, err := cyfrFolder()
		if err != nil {
			return err
		}
		state, err := folderHolds(dir)
		if err != nil {
			return err
		}
		answer := "no"
		if state == folderSetUp {
			answer = "yes"
		}
		_, err = fmt.Fprintln(cmd.OutOrStdout(), answer)
		return err
	},
}
