// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"encoding/json"
	"io"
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
	// Title is the package as a person reads it, and Name as its registry
	// does.
	Title, Name string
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
// place whole, so a fetch that fails leaves the one there. No script of the
// package runs, and neither its optional packages nor its peers are taken.
// Its words are the pin's folder, the place and npm.
const besideFetch = `set -e
new="$2.new"
rm -rf "$new"
mkdir -p "$new"
cp "$1/package.json" "$1/package-lock.json" "$new/"
cd "$new"
$3 ci --omit=optional --omit=peer --ignore-scripts --no-audit --no-fund
rm -rf "$2"
mv "$new" "$2"
`

// npm is the image's own, in the image's own Node: never one the person
// installed, whose folder is first on PATH.
var npm = "/usr/local/bin/node /usr/local/bin/npm"

func (b *Beside) fetch(home string, errOut io.Writer) *exec.Cmd {
	cmd := exec.Command("/bin/sh", "-c", besideFetch, "sh", b.Pin, filepath.Join(home, b.Dir), npm)
	cmd.Env, cmd.Dir, cmd.Stdout = installEnv(home), home, errOut
	return cmd
}
