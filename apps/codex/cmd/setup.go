// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"

	"github.com/spf13/cobra"
)

func init() {
	rootCmd.AddCommand(setupCmd)
}

var setupCmd = &cobra.Command{
	Use:     "setup",
	Short:   "Set up CYFR in its folder from the CYFR app",
	GroupID: "server",
	Long: `Open the CYFR app, whose Or set up CYFR on this computer sets CYFR up in its folder: Set up and start does there what 'cyfr up' does at a terminal on a computer with no CYFR, asking nothing. On macOS, where nothing is at /usr/local/bin/cyfr and no cyfr answers in a new terminal, it first links the app's own cyfr there through macOS's administrator dialog, so cyfr works in Terminal; cancelled, the setup goes on and says how to link it. A CYFR app already open is shown as it is.

cyfr setup needs the CYFR app installed: on Linux the cyfr-desktop package (/opt/cyfr/CYFR), on macOS CYFR.app in /Applications, on Windows the CYFR installer's install for this account. It refuses without it, and on a Linux machine with neither DISPLAY nor WAYLAND_DISPLAY set, which has no display for the app.

Exit status 1: the app was not started, the message saying why.`,
	Args: cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		return runSetup(cmd.OutOrStdout())
	},
}

// installedApp is where the CYFR app is installed on this system
// (installedAppPath, one per system). A test stands in for it.
var installedApp = installedAppPath

// errNoApp and errNoDisplay are cyfr setup's refusals.
var (
	errNoApp     = errors.New("cyfr setup opens the CYFR app, which is not installed here. Run cyfr up at a terminal.")
	errNoDisplay = errors.New("This machine has no display for the CYFR app. Run cyfr up here instead.")
)

// runSetup is `cyfr setup`: the installed app started, without waiting
// for it. The app, not this process, sets CYFR up, in CYFR's folder; a
// second app shows the first instead.
func runSetup(out io.Writer) error {
	app, err := installedApp()
	if err != nil {
		return fmt.Errorf("cyfr setup cannot tell where the CYFR app is installed (%v). Run cyfr up at a terminal", err)
	}
	if info, err := os.Stat(app); err != nil || info.IsDir() {
		return errNoApp
	}
	if !hasDisplay() {
		return errNoDisplay
	}
	opened := exec.Command(app)
	if err := opened.Start(); err != nil {
		return fmt.Errorf("cyfr setup could not open the CYFR app (%v). Run cyfr up at a terminal", err)
	}
	fmt.Fprintln(out, "Opening the CYFR app.")
	return nil
}
