// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Command cyfr-link is the link service: it holds the server's tunnel on
// a tailcat relay, admits the installations the endpoint answers yes for,
// and proxies their requests to the endpoint's tunnel listener, a Unix
// socket, naming each request's peer (internal/link).
//
// It reads CYFR_LINK_KEY, CYFR_LINK_SECRET, CYFR_LINK_SOCKET, CYFR_PORT
// and CYFR_LINK_REGION from its environment. Once serving it prints one
// line to standard output, CYFR_LINK_REGION=<number>, the relay region it
// runs on, which is the one to keep; everything else it says goes to
// standard error, and neither ever carries the tunnel key, the control
// secret or the link. It exits 2 when the environment is refused, 1 when
// it cannot start or stops serving by itself, and 0 on SIGINT or SIGTERM.
package main

import (
	"context"
	"fmt"
	"io"
	"log"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/cyfr/codex/internal/link"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	os.Exit(run(ctx, os.Getenv, os.Stdout, os.Stderr))
}

// startWithin bounds choosing the relay region and joining it.
const startWithin = time.Minute

func run(ctx context.Context, getenv func(string) string, stdout, stderr io.Writer) int {
	logs := log.New(stderr, "cyfr-link: ", log.LstdFlags)
	cfg, err := link.ConfigFromEnv(getenv)
	if err != nil {
		logs.Print(err)
		return 2
	}
	cfg.Logf = logs.Printf
	startCtx, cancel := context.WithTimeout(ctx, startWithin)
	svc, err := link.Start(startCtx, cfg)
	cancel()
	if err != nil {
		logs.Printf("cannot start: %v", err)
		return 1
	}
	defer svc.Close()
	fmt.Fprintf(stdout, "%s=%d\n", link.RegionVar, svc.Region())
	select {
	case <-ctx.Done():
		return 0
	case err := <-svc.Failed():
		logs.Print(err)
		return 1
	}
}
