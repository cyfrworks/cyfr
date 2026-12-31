// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build ignore

// Writes sources_gen.go from the repository's wit/ and the Cargo.toml
// template (sourcesgen): `go generate` in this folder runs it.
package main

import (
	"fmt"
	"os"

	"github.com/cyfr/locus/keeper/internal/builds/sourcesgen"
)

func main() {
	text, err := sourcesgen.Render(os.DirFS(sourcesgen.Wit))
	if err == nil {
		err = os.WriteFile("sources_gen.go", []byte(text), 0o644)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "sources_gen.go is as it was: "+err.Error())
		os.Exit(1)
	}
}
