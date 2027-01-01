// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// fetch writes a file of a published release, once it is that release's:
//
//	go run ./internal/release/fetch VERSION ASSET FILE
//
// ASSET is a file that the release's checksums.txt names, which is signed by the
// release workflow for the tag VERSION, as `cyfr` itself takes a release's. Or it
// says whether FILE, which is here, is signed so, by what lies beside it:
//
//	go run ./internal/release/fetch --signed VERSION FILE
//
// It is for the repository's own scripts (scripts/ci/last-schema.sh,
// scripts/release/publish.py), and no part of `cyfr`. Exit 0 written, or signed,
// 1 not, 64 usage.
package main

import (
	"context"
	"fmt"
	"os"

	"github.com/cyfr/codex/internal/release"
)

func main() {
	if len(os.Args) != 4 {
		fmt.Fprintln(os.Stderr, "usage: fetch VERSION ASSET FILE | fetch --signed VERSION FILE")
		os.Exit(64)
	}
	does := func() error { return release.WriteAsset(context.Background(), os.Args[1], os.Args[2], os.Args[3]) }
	if os.Args[1] == "--signed" {
		does = func() error { return release.VerifyFile(context.Background(), os.Args[2], os.Args[3]) }
	}
	if err := does(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
