// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"fmt"
	"io"
)

// exitUsage is builds-sources' exit for an argument it does not take, the
// keeper's usage exit (serve.ExitUsage).
const exitUsage = 64

// given are the files the builds role gives a build whose sources carry
// none of them, each at its path in the build's crate: the Cargo.toml a
// reagent builds with (Template) and the WIT of cyfr:host it compiles
// against (wit), as this binary was made with them.
func given() []Source {
	return append([]Source{{Path: "Cargo.toml", Text: Template}}, wit...)
}

// SourcesMain is `cyfr-locus builds-sources [PATH]`: with no argument it
// prints the path of each file the role gives a build whose sources carry
// none, one a line; with one of those paths, that file's bytes. It prints
// only what the role gives every build, so it shows nothing an operator
// could not read in any build's own crate. The image's Cargo seed and the
// builder image's smoke read the files here. Any other argument is a usage
// error.
func SourcesMain(args []string, stdout, stderr io.Writer) int {
	files := given()
	switch len(args) {
	case 0:
		for _, s := range files {
			fmt.Fprintln(stdout, s.Path)
		}
		return 0
	case 1:
		for _, s := range files {
			if s.Path == args[0] {
				_, _ = io.WriteString(stdout, s.Text)
				return 0
			}
		}
	}
	fmt.Fprintln(stderr, "usage: cyfr-locus builds-sources [PATH], PATH one of the paths it prints with none")
	return exitUsage
}
