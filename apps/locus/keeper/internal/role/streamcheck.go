// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package role

import (
	"context"
	"fmt"
	"io"
	"net/netip"
	"os"
	"path/filepath"

	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
)

// StreamCheckMain is `cyfr-locus stream-check <address>:<port>`: 0 where the
// runtime there completes the connection its homes make, under the key they
// know this Locus by, and 1 with why where it does not. It says no hello, so
// it is nobody's.
func StreamCheckMain(args []string, stderr io.Writer) int {
	return streamCheck(args, filepath.Dir(*locusroles.Runtime.Homes), stderr)
}

func streamCheck(args []string, folder string, stderr io.Writer) int {
	if len(args) != 1 {
		fmt.Fprintln(stderr, "usage: cyfr-locus stream-check <address>:<port>")
		return ExitUsage
	}
	at, err := netip.ParseAddrPort(args[0])
	if err != nil {
		fmt.Fprintf(stderr, "%q is no address and port\n", args[0])
		return ExitUsage
	}
	if err := connects(at.String(), locushomes.Folder(folder)); err != nil {
		fmt.Fprintf(stderr, "the runtime at %s does not answer its homes: %v\n", at, err)
		return 1
	}
	return 0
}

func connects(address string, folder locushomes.Folder) error {
	text, err := os.ReadFile(folder.Public())
	if err != nil {
		return err
	}
	loci, err := locushomes.ReadPublic(text)
	if err != nil {
		return fmt.Errorf("%s: %w", folder.Public(), err)
	}
	conn, err := stream.Connect(context.Background(), address, loci)
	if err != nil {
		return err
	}
	return conn.Close()
}
