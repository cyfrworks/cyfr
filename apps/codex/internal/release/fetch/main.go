// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// fetch writes a file of a published release, once it is that release's:
//
//	go run ./internal/release/fetch VERSION ASSET FILE
//
// ASSET is a file that the release's checksums.txt names, which is signed by the
// release workflow for the tag VERSION, as `cyfr` itself takes a release's. Or it
// says whether FILE, which is here, is signed so by a run at COMMIT, by what lies
// beside it:
//
//	go run ./internal/release/fetch --signed VERSION COMMIT FILE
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
	var err error
	switch args := os.Args[1:]; {
	case len(args) == 4 && args[0] == "--signed":
		err = release.VerifyFile(context.Background(), args[1], args[2], args[3])
	case len(args) == 3 && args[0] != "--signed":
		err = release.WriteAsset(context.Background(), args[0], args[1], args[2])
	default:
		fmt.Fprintln(os.Stderr, "usage: fetch VERSION ASSET FILE | fetch --signed VERSION COMMIT FILE")
		os.Exit(64)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
