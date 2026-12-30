// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package role

import (
	"context"
	"crypto/ed25519"
	"fmt"
	"io"
	"net/http"
	"net/netip"
	"path/filepath"
	"strings"
	"time"

	"github.com/cyfr/locus/keeper/internal/certified"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
	"github.com/cyfr/locus/keeper/internal/wire/locusbackends"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
)

// answersWithin is how long a role has to answer its check.
const answersWithin = 5 * time.Second

// checks are how each role is asked at an address whether it is there, by the
// keys its homes know this Locus by.
var checks = map[string]func(address string, loci map[string]ed25519.PublicKey) error{
	"runtime": connects,
	"builds": func(address string, loci map[string]ed25519.PublicKey) error {
		return isHealthy("builds", address+builderprotocol.HealthRoute, builderprotocol.Version, loci)
	},
	"backends": func(address string, loci map[string]ed25519.PublicKey) error {
		return isHealthy("backends", address+locusbackends.HealthRoute, locusbackends.Version, loci)
	},
}

// CheckMain is `cyfr-locus role-check runtime|builds|backends <address>:<port>`: 0 where
// that role there takes the connection its homes make, by what they know this
// Locus by, and 1 with why where it does not. It names no home, so it is nobody's:
// the runtime is said no hello, and any other is asked for its health.
func CheckMain(args []string, stderr io.Writer) int {
	return check(args, filepath.Dir(locusroles.Runtime.Homes), stderr)
}

func check(args []string, folder string, stderr io.Writer) int {
	usage := func(why string) int {
		fmt.Fprintln(stderr, why)
		return ExitUsage
	}
	if len(args) != 2 || checks[args[0]] == nil {
		return usage("usage: cyfr-locus role-check runtime|builds|backends <address>:<port>")
	}
	at, err := netip.ParseAddrPort(args[1])
	if err != nil {
		return usage(fmt.Sprintf("%q is no address and port", args[1]))
	}
	homes := locushomes.Folder(folder)
	loci, err := homes.Loci()
	if err != nil {
		err = fmt.Errorf("%s: %w", homes.Public(), err)
	} else {
		err = checks[args[0]](at.String(), loci)
	}
	if err != nil {
		fmt.Fprintf(stderr, "the role %s at %s does not answer its homes: %v\n", args[0], at, err)
		return 1
	}
	return 0
}

func connects(address string, loci map[string]ed25519.PublicKey) error {
	conn, err := stream.Connect(context.Background(), address, loci)
	if err != nil {
		return err
	}
	return conn.Close()
}

// isHealthy is why the role does not answer the health operation, which it
// answers anybody, of version of its wire at the address and path at.
func isHealthy(role, at string, version int, loci map[string]ed25519.PublicKey) error {
	config, err := certified.Dials(role, loci)
	if err != nil {
		return err
	}
	client := http.Client{Transport: &http.Transport{TLSClientConfig: config, DisableKeepAlives: true}, Timeout: answersWithin}
	answer, err := client.Post("https://"+at, "application/json", strings.NewReader(fmt.Sprintf(`{"version":%d}`, version)))
	if err != nil {
		return err
	}
	defer answer.Body.Close()
	if answer.StatusCode != http.StatusOK {
		return fmt.Errorf("it is answered %s", answer.Status)
	}
	return nil
}
