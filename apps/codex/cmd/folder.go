// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/scaffold"
	"github.com/spf13/cobra"
	"github.com/spf13/pflag"
)

// folderVar is the setting that names CYFR's folder.
const folderVar = "CYFR_FOLDER"

// cyfrFolder is where CYFR's folder is, the one answer to it: the path
// CYFR_FOLDER names, which must be absolute, else cyfr under the account's
// own folder. A machine runs one CYFR, and every command that acts on it
// acts on this folder, whichever directory it is started in.
func cyfrFolder() (string, error) {
	if dir := os.Getenv(folderVar); dir != "" {
		if !filepath.IsAbs(dir) {
			return "", fmt.Errorf("%s is %q, which is not a full path, so nothing was changed: name CYFR's folder from the root of the disk, or unset %s for the folder cyfr in your account's own folder", folderVar, dir, folderVar)
		}
		return filepath.Clean(dir), nil
	}
	return ownCYFRFolder()
}

// ownCYFRFolder is CYFR's folder where CYFR_FOLDER names none: cyfr under
// the account's own folder.
func ownCYFRFolder() (string, error) {
	own, err := os.UserHomeDir()
	if err != nil {
		return "", fmt.Errorf("cyfr cannot tell your account's own folder (%v), so nothing was changed. Set %s to CYFR's folder", err, folderVar)
	}
	return filepath.Join(own, "cyfr"), nil
}

// folderHolding is what CYFR's folder holds: no CYFR, a first run not
// finished, or a CYFR set up.
type folderHolding int

const (
	folderNone folderHolding = iota
	folderUnfinished
	folderSetUp
)

// folderHolds is what CYFR's folder dir holds, the one answer every
// command reads. A CYFR is set up where the folder holds its compose file
// and a .env that says how CYFR is reached (CYFR_BROWSER), which the first
// run writes before it starts CYFR. A folder that is not, and holds the
// files a first run lays down first, the compose file and the keeper's
// profile beside it, which only CYFR's release lays down
// (scaffold.KeeperProfile), is a first run not finished:
// cyfr up finishes it, cyfr down and cyfr uninstall act on it, and every
// other command refuses it (folderRefusal). Any other folder holds none,
// one that does not exist among them; one that cannot be looked at is
// refused, naming it and why, so no command acts anywhere else. A .env
// that does not read is the command's own to refuse, as it refuses one.
func folderHolds(dir string) (folderHolding, error) {
	info, err := os.Stat(dir)
	switch {
	case errors.Is(err, fs.ErrNotExist):
		return folderNone, nil
	case err != nil:
		return folderNone, folderUnusable(dir, err)
	case !info.IsDir():
		return folderNone, folderUnusable(dir, errors.New("it is a file, not a folder"))
	}
	if !access.HasComposeFile(dir) {
		return folderNone, nil
	}
	unfinished := folderNone
	if fileExists(filepath.Join(dir, scaffold.KeeperProfile)) {
		unfinished = folderUnfinished
	}
	env := filepath.Join(dir, ".env")
	switch _, err := os.Stat(env); {
	case errors.Is(err, fs.ErrNotExist):
		return unfinished, nil
	case err != nil:
		return folderNone, folderUnusable(dir, err)
	}
	if values, err := access.ReadEnvValues(env); err != nil || strings.TrimSpace(values["CYFR_BROWSER"]) != "" {
		return folderSetUp, nil
	}
	return unfinished, nil
}

// folderHoldsCYFR is whether CYFR's folder holds a CYFR set up, false
// where it cannot be named or looked at.
func folderHoldsCYFR() bool {
	dir, err := cyfrFolder()
	if err != nil {
		return false
	}
	state, err := folderHolds(dir)
	return err == nil && state == folderSetUp
}

// enterCYFR is folderHoldsCYFR for a command that goes on where there is none
// (folderMay, cyfr update), and the folder is the working directory from then on where
// there is one: it may have been set up since the command began.
func enterCYFR() (bool, error) {
	if !folderHoldsCYFR() {
		return false, nil
	}
	dir, err := cyfrFolder()
	if err == nil {
		err = enter(dir)
	}
	return err == nil, err
}

// folderUnusable is the refusal of a CYFR's folder dir that cannot be
// looked at or entered, for why.
func folderUnusable(dir string, why error) error {
	return fmt.Errorf("cyfr cannot use CYFR's folder %s (%v), so nothing was changed", dir, why)
}

// folderRefusal is the one refusal of a command that needs a CYFR set up,
// for what CYFR's folder dir holds instead: none, or a first run not
// finished (setupNotFinished).
func folderRefusal(dir string, state folderHolding) error {
	if state == folderUnfinished {
		return errors.New(setupNotFinished(dir))
	}
	return noCYFR(dir)
}

// noCYFR is the refusal where CYFR's folder dir holds no CYFR. It says
// what it looked at, the folder, and no more: a CYFR set up under another
// CYFR_FOLDER may run on this computer, and cyfr up is where it is named
// (oneCYFR).
func noCYFR(dir string) error {
	return fmt.Errorf("No CYFR is set up in the folder %s: run 'cyfr up' to set one up", dir)
}

// setupNotFinished is the one name of a first run not finished in CYFR's
// folder dir, and what finishes it.
func setupNotFinished(dir string) string {
	return "CYFR's setup in " + dir + " is not finished: run 'cyfr up' to finish it"
}

// folderAnnotation marks a command that acts on CYFR's folder, and each
// command under it, with how: folderNeeded refuses where the folder holds
// no CYFR set up (folderRefusal); folderStops is cyfr down's, which acts on
// a first run not finished too, so what it started can be stopped; folderOff
// is cyfr uninstall's, which takes that off too, and goes on without entering
// the folder where it holds nothing (holdsNothing); folderFirst is cyfr up, whose first run sets CYFR up
// where it holds none, entering the folder where it exists and leaving its
// making to the first run's first write (initProject); folderMay goes on
// where it holds none, without entering it (cyfr update, which then
// updates the program alone, folderHoldsCYFR); folderRestores is cyfr
// restore's, which puts a CYFR into a folder that holds none too
// (restoresInto).
const (
	folderAnnotation = "cyfr.folder"
	folderNeeded     = "needs"
	folderStops      = "stops"
	folderOff        = "off"
	folderFirst      = "first"
	folderMay        = "may"
	folderRestores   = "restores"
)

// pathFlag marks a flag whose value is a path, and pathArgsAnnotation a
// command whose every argument is one: a relative one names what it named
// in the directory the person typed it in (enterFolder). A command whose
// arguments are snapshots (snapshotArgs) takes one by its name in backups/
// too (snapshotNamed).
const (
	pathFlag           = "cyfr.path"
	pathArgsAnnotation = "cyfr.path-args"
	snapshotArgs       = "snapshots"
)

// folderMode is how c, or the nearest command above it that says,
// acts on CYFR's folder; "" for a command that does not.
func folderMode(c *cobra.Command) string {
	for ; c != nil; c = c.Parent() {
		if mode := c.Annotations[folderAnnotation]; mode != "" {
			return mode
		}
	}
	return ""
}

// restoresInto is whether a restore goes on in the folder dir, which holds state
// and no CYFR set up: a first run not finished, a folder with nothing of a stack
// in it, and one that a restore cut short left so. What a person keeps for
// another stack there is theirs.
func restoresInto(dir string, state folderHolding) bool {
	if state == folderUnfinished {
		return true
	}
	env := filepath.Join(dir, ".env")
	_, barred := restoreBarred(env)
	return !access.HasComposeFile(dir) && (barred || !fileExists(env))
}

// enterFolder is the root's first step for a command that acts on CYFR's
// folder (folderAnnotation), so it never acts on the directory it was
// started in: each relative path the person gave is made absolute against
// that directory (pathFlag, pathArgsAnnotation), args rewritten in place,
// the slice cobra hands the command too; then the folder becomes the
// working directory, every relative name the command reads (.env, the
// compose file, backups/) in it, and PWD names it as the folder is named. A run
// through the docker group (withDockerGroup) starts there with the paths
// already absolute, and comes here again to the same folder.
func enterFolder(c *cobra.Command, args []string) error {
	mode := folderMode(c)
	if mode == "" {
		return nil
	}
	// Cobra checks the flag groups after the root's first step; a command
	// line refused is refused before the folder is looked for, as its
	// arguments are (Args).
	if err := c.ValidateFlagGroups(); err != nil {
		return err
	}
	dir, err := cyfrFolder()
	if err != nil {
		return err
	}
	if err := absolutePaths(c, args); err != nil {
		return err
	}
	state, err := folderHolds(dir)
	if err != nil {
		return err
	}
	switch _, statErr := os.Stat(dir); {
	case state == folderSetUp:
	case mode == folderFirst && statErr != nil:
		return nil
	case mode == folderFirst:
	case (mode == folderStops || mode == folderOff) && state == folderUnfinished:
	case mode == folderOff && !access.HasComposeFile(dir):
		return nil
	case mode == folderMay:
		return nil
	case mode == folderRestores && statErr == nil && restoresInto(dir, state):
	default:
		return folderRefusal(dir, state)
	}
	return enter(dir)
}

// enter makes CYFR's folder dir the working directory, every relative
// name a command reads in it, and PWD names it as the folder is named.
func enter(dir string) error {
	if err := os.Chdir(dir); err != nil {
		return folderUnusable(dir, err)
	}
	return os.Setenv("PWD", dir)
}

// absolutePaths makes each relative path c was given absolute against the
// working directory: a flag marked pathFlag, and every argument where c
// carries pathArgsAnnotation.
func absolutePaths(c *cobra.Command, args []string) error {
	var err error
	abs := func(p string) string {
		if p == "" || filepath.IsAbs(p) || err != nil {
			return p
		}
		var full string
		if full, err = filepath.Abs(p); err != nil {
			err = fmt.Errorf("cyfr cannot tell the directory it was started in (%v), so nothing was changed", err)
			return p
		}
		return full
	}
	c.Flags().VisitAll(func(f *pflag.Flag) {
		if f.Changed && f.Annotations[pathFlag] != nil {
			if p := abs(f.Value.String()); p != f.Value.String() && err == nil {
				err = f.Value.Set(p)
			}
		}
	})
	if kind := c.Annotations[pathArgsAnnotation]; kind != "" {
		for i := range args {
			if kind == snapshotArgs {
				args[i] = snapshotNamed(args[i])
			}
			args[i] = abs(args[i])
		}
	}
	return err
}
