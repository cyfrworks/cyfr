// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Command cyfr-link is the link service: it holds the server's tunnel on
// a tailcat relay, admits the installations the endpoint answers yes for,
// and proxies their requests to the endpoint's tunnel listener, a Unix
// socket, naming each request's peer (internal/link).
//
// It reads CYFR_LINK_KEY, CYFR_LINK_SECRET, CYFR_LINK_SOCKET, CYFR_PORT and,
// where the operator has a relay of their own, CYFR_LINK_RELAY from its
// environment. On such a relay it asks nobody for another. Else it keeps the
// relay region it runs on in its own file, link.RegionFile: the first start
// chooses the region and writes it there, and every later one runs on it. The
// relay map it was last given is beside it, for a start that is given none. It
// prints nothing to standard output; what it says goes to standard error and
// never carries the tunnel key, the control secret or the link. It exits 2 when
// the environment or the region file is refused, 1 when it cannot start or
// stops serving by itself, and 0 on SIGINT or SIGTERM.
//
// `cyfr-link region` starts nothing: it prints the region of Tailscale's that it
// would run on, link.RegionMarker and the region as JSON, nothing after the
// marker where it keeps none. So `cyfr` tells the link that a CYFR has once it
// goes back from a relay of its operator's own.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"os/signal"
	"slices"
	"syscall"
	"time"

	"github.com/cyfr/codex/internal/link"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if slices.Equal(os.Args[1:], []string{link.RegionWord}) {
		os.Exit(region(ctx, link.RegionFile, os.Stdout, os.Stderr))
	}
	os.Exit(run(ctx, os.Getenv, link.RegionFile, os.Stderr))
}

// startWithin bounds choosing the relay region and joining it.
const startWithin = time.Minute

// region is `cyfr-link region`.
func region(ctx context.Context, regionFile string, out, stderr io.Writer) int {
	logs := log.New(stderr, "cyfr-link: ", log.LstdFlags)
	ctx, cancel := context.WithTimeout(ctx, startWithin)
	defer cancel()
	kept, err := link.KeptRegion(ctx, regionFile, logs.Printf)
	text := []byte(nil)
	if err == nil && kept != nil {
		text, err = json.Marshal(kept)
	}
	if err != nil {
		logs.Print(err)
		return 1
	}
	fmt.Fprintf(out, "%s%s\n", link.RegionMarker, text)
	return 0
}

func run(ctx context.Context, getenv func(string) string, regionFile string, stderr io.Writer) int {
	logs := log.New(stderr, "cyfr-link: ", log.LstdFlags)
	cfg, err := link.ConfigFromEnv(getenv)
	if err != nil {
		logs.Printf(link.SaysNotStarted+"%v", err)
		return 2
	}
	cfg.RegionFile = regionFile
	cfg.Logf = logs.Printf
	startCtx, cancel := context.WithTimeout(ctx, startWithin)
	svc, err := link.Start(startCtx, cfg)
	cancel()
	var refused link.RegionRefusal
	switch {
	case errors.As(err, &refused):
		logs.Printf(link.SaysNotStarted+"%v", err)
		return 2
	case err != nil:
		logs.Printf(link.SaysNotStarted+"%v", err)
		return 1
	}
	defer svc.Close()
	select {
	case <-ctx.Done():
		return 0
	case err := <-svc.Failed():
		logs.Print(err)
		return 1
	}
}
