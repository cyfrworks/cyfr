// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// cyfr-hostd runs many homes on one machine: each its own process, user and
// folders, woken by a request for its hostname and drained when it is quiet.
//
//	cyfr-hostd serve --directory URL [...]   serves the homes: serve --help
//	cyfr-hostd home ...                      has something done with one
//	cyfr-hostd node ...                      or with all of them: --help
//
// It serves its homes' names by one of two modes. Behind a proxy it listens
// over plain HTTP, at an address of this machine alone, for the operator's
// proxy there, which has the certificates and forwards each request with its
// Host as it came. Or it ends TLS itself, with a certificate for each home
// that a CA makes, or with the operator's own.
//
// It runs as root, since every home has two users of its own, whose numbers
// are of the given range, and in a cgroup (v2) that is its own to share out
// among them, where the next one finds what this one left. By systemd that
// is Delegate=yes, DelegateSubgroup=daemon and KillMode=process: the homes
// are to end by themselves, and not with it.
//
// serve exits 0 once told to stop (SIGTERM, SIGINT, `cyfr-hostd node stop`)
// and every home has closed, and its Locus with it, 1 when it could not serve
// or one of them did not end well, and 64 on usage. A command exits 0 when it
// is done, 1 when it is not, and 64 on usage.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"log/slog"
	"net"
	"os"
	"os/signal"
	"syscall"

	"github.com/cyfrworks/cyfr/enterprise/internal/operator"
)

func main() {
	// What Go's libraries write by themselves may have in it what a request
	// or an answer had. What is to be known here is said by this program.
	log.SetOutput(io.Discard)
	os.Exit(run(os.Args[1:], false))
}

// run is main. Whoever runs a test need not be root, and then every home is
// of theirs.
func run(args []string, oneUser bool) int {
	told, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	if len(args) > 0 && args[0] == "serve" {
		return serves(told, args[1:], oneUser)
	}
	command, root, err := operator.Read(args)
	if errors.Is(err, flag.ErrHelp) {
		fmt.Print(operator.Usage)
		return operator.Done
	}
	var answer operator.Answer
	if err != nil {
		answer = operator.Misuse(err)
	} else {
		answer = commands(told, root, command, oneUser)
	}
	fmt.Print(answer.Out)
	fmt.Fprint(os.Stderr, answer.Err)
	return answer.Exit
}

func serves(told context.Context, args []string, oneUser bool) int {
	o, err := read(args, os.Stderr)
	if errors.Is(err, flag.ErrHelp) {
		return operator.Done
	}
	if err != nil {
		return operator.Misused // It is said by now.
	}
	o.host.OneUser = oneUser
	says := slog.New(slog.NewJSONHandler(os.Stderr, nil))
	if os.Geteuid() != 0 && !oneUser {
		says.Error("it runs as root: every home has two users of its own")
		return operator.NotDone
	}
	err = serve(told, o, says, func(at net.Addr) { says.Info("serving", "at", at.String()) })
	if err != nil {
		says.Error("stopped", "why", err.Error())
		return operator.NotDone
	}
	return operator.Done
}
