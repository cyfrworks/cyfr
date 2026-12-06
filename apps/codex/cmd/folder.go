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
	own, err := os.UserHomeDir()
	if err != nil {
		return "", fmt.Errorf("cyfr cannot tell your account's own folder (%v), so nothing was changed. Set %s to CYFR's folder", err, folderVar)
	}
	return filepath.Join(own, "cyfr"), nil
}

// folderHolds is whether CYFR's folder dir holds a CYFR, the one answer
// every command reads: its compose file and a .env that says how CYFR is
// reached (CYFR_BROWSER), which the first run writes once that is
// answered, or at once where nothing is asked. A folder with less is a
// first run not finished, which cyfr up goes on from and every other
// command refuses (noCYFR). A folder that does not exist holds none; one
// that cannot be looked at is refused, naming it and why, so no command
// acts anywhere else. A .env that does not read is the command's own to
// refuse, as it refuses one.
func folderHolds(dir string) (bool, error) {
	info, err := os.Stat(dir)
	switch {
	case errors.Is(err, fs.ErrNotExist):
		return false, nil
	case err != nil:
		return false, folderUnusable(dir, err)
	case !info.IsDir():
		return false, folderUnusable(dir, errors.New("it is a file, not a folder"))
	}
	if !access.HasComposeFile(dir) {
		return false, nil
	}
	env := filepath.Join(dir, ".env")
	switch _, err := os.Stat(env); {
	case errors.Is(err, fs.ErrNotExist):
		return false, nil
	case err != nil:
		return false, folderUnusable(dir, err)
	}
	values, err := access.ReadEnvValues(env)
	return err != nil || strings.TrimSpace(values["CYFR_BROWSER"]) != "", nil
}

// folderHoldsCYFR is folderHolds of CYFR's folder, false where it cannot
// be named or looked at.
func folderHoldsCYFR() bool {
	dir, err := cyfrFolder()
	if err != nil {
		return false
	}
	held, err := folderHolds(dir)
	return err == nil && held
}

// folderUnusable is the refusal of a CYFR's folder dir that cannot be
// looked at or entered, for why.
func folderUnusable(dir string, why error) error {
	return fmt.Errorf("cyfr cannot use CYFR's folder %s (%v), so nothing was changed", dir, why)
}

// noCYFR is the one refusal of every command that needs a CYFR where the
// folder holds none.
func noCYFR(dir string) error {
	return fmt.Errorf("No CYFR is set up on this computer (its folder %s holds none): run 'cyfr up' to set one up", dir)
}

// folderAnnotation marks a command that acts on CYFR's folder, and each
// command under it, with how: folderNeeded refuses where the folder holds
// no CYFR (noCYFR); folderFirst is cyfr up, whose first run sets CYFR up
// where it holds none, entering the folder where it exists and leaving its
// making to the first run's first write (initProject); folderMay goes on
// where it holds none, without entering it (cyfr update, which then
// updates the program alone, folderHoldsCYFR).
const (
	folderAnnotation = "cyfr.folder"
	folderNeeded     = "needs"
	folderFirst      = "first"
	folderMay        = "may"
)

// pathFlag marks a flag whose value is a path, and pathArgsAnnotation a
// command whose every argument is one: a relative one names what it named
// in the directory the person typed it in (enterFolder).
const (
	pathFlag           = "cyfr.path"
	pathArgsAnnotation = "cyfr.path-args"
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

// enterFolder is the root's first step for a command that acts on CYFR's
// folder (folderAnnotation), so it never acts on the directory it was
// started in: each relative path the person gave is made absolute against
// that directory (pathFlag, pathArgsAnnotation), args rewritten in place,
// the slice cobra hands the command too; then the folder becomes the
// working directory, every relative name the command reads (.env, the
// compose file, backups/) in it, and PWD names it as the folder is named,
// so the compose project keeps the folder's name through a link. A run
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
	held, err := folderHolds(dir)
	if err != nil {
		return err
	}
	switch _, statErr := os.Stat(dir); {
	case held:
	case mode == folderFirst && statErr != nil:
		return nil
	case mode == folderFirst:
	case mode == folderMay:
		return nil
	default:
		return noCYFR(dir)
	}
	return enter(dir)
}

// enter makes CYFR's folder dir the working directory, every relative
// name a command reads in it, and PWD names it as the folder is named, so
// the compose project keeps the folder's name through a link.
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
	if c.Annotations[pathArgsAnnotation] != "" {
		for i := range args {
			args[i] = abs(args[i])
		}
	}
	return err
}
