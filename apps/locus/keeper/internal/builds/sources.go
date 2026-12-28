// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"fmt"
	"io"
)

//go:generate go run sources_write.go

// exitUsage is builds-sources' exit for an argument it does not take, the
// keeper's usage exit (serve.ExitUsage); exitWrite its exit when what it
// prints could not be written, which the image's Cargo seed trusts.
const (
	exitUsage = 64
	exitWrite = 74
)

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
// error. A write that fails is said on stderr and exits exitWrite; a reader
// that has gone ends the command by SIGPIPE, as it ends any command, and
// its caller sees that failure.
func SourcesMain(args []string, stdout, stderr io.Writer) int {
	files := given()
	written := func(err error) int {
		if err != nil {
			fmt.Fprintln(stderr, "cyfr-locus builds-sources: "+err.Error())
			return exitWrite
		}
		return 0
	}
	switch len(args) {
	case 0:
		for _, s := range files {
			if _, err := fmt.Fprintln(stdout, s.Path); err != nil {
				return written(err)
			}
		}
		return 0
	case 1:
		for _, s := range files {
			if s.Path == args[0] {
				_, err := io.WriteString(stdout, s.Text)
				return written(err)
			}
		}
	}
	fmt.Fprintln(stderr, "usage: cyfr-locus builds-sources [PATH], PATH one of the paths it prints with none")
	return exitUsage
}
