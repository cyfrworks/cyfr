// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// fetch writes a file of a published release, once it is that release's:
//
//	go run ./internal/release/fetch VERSION ASSET FILE
//
// ASSET is the release's checksums.txt, signed by the release workflow for the
// tag VERSION, or a file which that names, as `cyfr` itself takes a release's. It
// is for the repository's own scripts (scripts/ci/last-schema.sh and
// published-checksums.sh), and no part of `cyfr`. Exit 0 written, 1 not, 64 usage.
package main

import (
	"context"
	"fmt"
	"os"

	"github.com/cyfr/codex/internal/release"
)

func main() {
	if len(os.Args) != 4 {
		fmt.Fprintln(os.Stderr, "usage: fetch VERSION ASSET FILE")
		os.Exit(64)
	}
	if err := release.WriteAsset(context.Background(), os.Args[1], os.Args[2], os.Args[3]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
