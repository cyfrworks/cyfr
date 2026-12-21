// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"encoding/json"
	"fmt"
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

// stands says whether the package is in the folder `home` at its floor.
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
	return version != "" && !below(version, b.Floor)
}

// besideFetch fetches the package into a folder of its own and puts it in
// place whole, so a fetch that fails leaves the one there and nothing of its
// own (fetchBeside). npm takes it from the address the lock names and from no
// other: the person's npm settings, which may name another registry or hold a
// token, are not read (two files that are not there stand for them). What npm
// keeps for itself is kept in that folder and goes with it. It asks twice and
// then fails, where npm alone waits minutes. No script of the package runs,
// and neither its optional packages nor its peers are taken. Its words are
// the pin's folder, the place and npm.
const besideFetch = `set -e
new="$2.new"
rm -rf "$new"
mkdir -p "$new"
cp "$1/package.json" "$1/package-lock.json" "$new/"
cd "$new"
$3 ci --omit=optional --omit=peer --ignore-scripts --no-audit --no-fund --no-update-notifier \
  --userconfig="$new/no-user" --globalconfig="$new/no-global" --registry=https://registry.npmjs.org/ --replace-registry-host=never \
  --cache="$new/.npm" --fetch-retries=1 --fetch-retry-mintimeout=1000 --fetch-retry-maxtimeout=2000
rm -rf "$new/.npm" "$2"
mv "$new" "$2"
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
	cmd := exec.Command("/bin/sh", "-c", besideFetch, "sh", b.Pin, filepath.Join(c.home, b.Dir), npm)
	cmd.Env, cmd.Dir, cmd.Stdout = installEnv(c.home), c.home, c.ErrOut
	ran, err := c.runBounded(cmd, cmd.Args, stop)
	if err == nil && ran.Status == 0 {
		return nil
	}
	// Whether it failed or was killed, nothing of it is left.
	_ = os.RemoveAll(filepath.Join(c.home, b.Dir) + ".new")
	fmt.Fprintf(c.ErrOut, "%s: the fetch of %s ended with %d\n", c.name, b.Name, ran.Status)
	reading, read := within(c.versionWait(), cancel)
	defer read()
	version, program := c.readVersion(reading)
	said := c.program.Title + " couldn't finish updating. Try Update again."
	if program == Missing {
		said = c.program.Title + " couldn't finish installing. Try Install again."
	}
	return NewEvent("refused").Set("id", id).Set("reason", said).Set("program", program).SetOptional("version", version)
}
