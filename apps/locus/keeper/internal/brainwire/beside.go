// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
)

// Beside is an npm package of a program's vendor that the driver needs and
// that CYFR does not carry: an install and an update of the program fetch
// it, as they fetch the program, into the row's own folder, and nothing
// else does. A program with none there, or one below Floor, stands as one
// below its own floor does: `outdated`, until it is updated.
type Beside struct {
	// Name is the package as its registry names it, which no person is told.
	Name string
	// Pin is the image's folder of the package.json and package-lock.json
	// that name the version fetched and its hash, which npm holds the bytes
	// to, whatever registry the person's own npm is set to.
	Pin string
	// Dir is where it is put, under the row's folder.
	Dir   string
	Floor [3]int
}

// Path is the file `name` of the package in the folder `home`.
func (b *Beside) Path(home, name string) string {
	return filepath.Join(home, b.Dir, "node_modules", b.Name, name)
}

// wholeFile names what a fetch put in the package's place: the size of each
// file of it, by its path, as npm held it to the pin's hash.
const wholeFile = "whole.json"

// stands says whether the package is in the folder `home` at its floor, every
// file of it that its fetch put there.
func (b *Beside) stands(home string) bool {
	if b == nil {
		return true
	}
	raw, err := os.ReadFile(b.Path(home, "package.json"))
	var named struct {
		Name    string `json:"name"`
		Version string `json:"version"`
	}
	if err != nil || json.Unmarshal(raw, &named) != nil || named.Name != b.Name {
		return false
	}
	version := readVersionLine("%s", []byte(named.Version))
	if version == "" || below(version, b.Floor) {
		return false
	}
	at := filepath.Join(home, b.Dir)
	raw, err = os.ReadFile(filepath.Join(at, wholeFile))
	var whole map[string]int64
	if err != nil || json.Unmarshal(raw, &whole) != nil || len(whole) == 0 {
		return false
	}
	for path, size := range whole {
		if info, err := os.Lstat(filepath.Join(at, "node_modules", path)); err != nil || !info.Mode().IsRegular() || info.Size() != size {
			return false
		}
	}
	return true
}

// Seal writes what the package at `at` holds, once npm has put all of it
// there, for `stands` to hold a copy to.
func (b *Beside) Seal(at string) error {
	whole := map[string]int64{}
	modules := filepath.Join(at, "node_modules")
	err := filepath.WalkDir(filepath.Join(modules, b.Name), func(path string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		info, err := d.Info()
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(modules, path)
		whole[rel] = info.Size()
		return err
	})
	if err != nil {
		return err
	}
	raw, err := json.Marshal(whole)
	if err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(at, wholeFile), raw, 0o600)
}

// besideFetch fetches the package into a folder of its own, `$2`. npm takes
// it from the address the lock names and from no
// other: the person's npm settings, which may name another registry or hold a
// token, are not read (two files that are not there stand for them). What npm
// keeps for itself is kept in that folder and goes with it. It asks twice and
// then fails, where npm alone waits minutes. No script of the package runs,
// and neither its optional packages nor its peers are taken. Its words are
// the pin's folder, the new folder and npm.
const besideFetch = `set -e
mkdir -p "$2"
cp "$1/package.json" "$1/package-lock.json" "$2/"
cd "$2"
$3 ci --omit=optional --omit=peer --ignore-scripts --no-audit --no-fund --no-update-notifier \
  --userconfig="$2/no-user" --globalconfig="$2/no-global" --registry=https://registry.npmjs.org/ --replace-registry-host=never \
  --cache="$2/.npm" --fetch-retries=1 --fetch-retry-mintimeout=1000 --fetch-retry-maxtimeout=2000
rm -rf "$2/.npm"
`

// npm is the image's own, in the image's own Node: never one the person
// installed, whose folder is first on PATH.
var npm = "/usr/local/bin/node /usr/local/bin/npm"

// fetchBeside fetches what the driver needs beside the program, before the
// program itself is installed or updated, and answers the refusal of a fetch
// that failed: the copy there before stands, and the program is left as it is.
// The person is told which button to press again and no package's name.
func (c *Conn) fetchBeside(id string, stop, cancel <-chan struct{}) *Event {
	b := c.program.Beside
	if b == nil {
		return nil
	}
	place := filepath.Join(c.home, b.Dir)
	fresh, old := place+".new", place+".old"
	// What a fetch or a move that was killed left: the copy it had set aside
	// goes back where none stands in its place.
	if _, err := os.Lstat(place); errors.Is(err, fs.ErrNotExist) {
		_ = os.Rename(old, place)
	}
	_, _ = os.RemoveAll(fresh), os.RemoveAll(old)
	cmd := exec.Command("/bin/sh", "-c", besideFetch, "sh", b.Pin, fresh, npm)
	cmd.Env, cmd.Dir, cmd.Stdout = installEnv(c.home), c.home, c.ErrOut
	ran, err := c.runBounded(cmd, cmd.Args, stop)
	if err == nil && ran.Status != 0 {
		err = fmt.Errorf("it ended with %d", ran.Status)
	}
	if err == nil {
		err = b.Seal(fresh)
	}
	if err == nil {
		err = moveIn(fresh, place, old)
	}
	if err == nil {
		return nil
	}
	_ = os.RemoveAll(fresh)
	fmt.Fprintf(c.ErrOut, "%s: the fetch of %s: %v\n", c.name, b.Name, err)
	reading, read := within(c.versionWait(), cancel)
	defer read()
	version, program := c.readVersion(reading)
	said := c.program.Title + " couldn't finish updating. Try Update again."
	if program == Missing {
		said = c.program.Title + " couldn't finish installing. Try Install again."
	}
	return NewEvent("refused").Set("id", id).Set("reason", said).Set("program", program).SetOptional("version", version)
}

// moveIn puts the whole copy `fresh` in `place`, each step one rename: the copy
// there before goes aside whole and is removed only once the new one stands.
// Stopped between the two there is none, which reads as needing an update.
func moveIn(fresh, place, old string) error {
	if err := os.Rename(place, old); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	if err := os.Rename(fresh, place); err != nil {
		_ = os.Rename(old, place)
		return err
	}
	_ = os.RemoveAll(old)
	return nil
}
