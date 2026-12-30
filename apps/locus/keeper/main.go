// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

// Command cyfr-locus starts a process for each of its roles, where the homes it
// runs for have their folder, and processes under uids on each one's behalf, every
// one in a space of its own (a user, pid, IPC, mount, cgroup and network namespace
// each).
//
//	cyfr-locus serve --role <name>:<uid>:<port>:<pool>[:private][:kept|:floor] [--role …] --pool <name>:<first>-<last>:<relay|routed> [--pool …] --home-root <dir> [--kept-homes <dir>:<first>-<last>] [--homes <role>:<dir>] --guard <socket> [--resolver <ipv4>:<port>] [--self-role <name> …] [-- <command> [args…]]
//	cyfr-locus guard-control
//	cyfr-locus guard-check
//	cyfr-locus role-check runtime|builds|backends <address>:<port>
//	cyfr-locus guest-check --kept-root <dir> [--kernel-reporting] [--beside] [-- <command> [args…]]
//	cyfr-locus image-digest
//	cyfr-locus wall
//	cyfr-locus role runtime|builds|backends
//	cyfr-locus builds-sources [PATH]
//
// `serve` is the only subcommand an operator runs; `guard-control` is an
// island's egress guard, which installs its rules and serves the keeper its
// control, and `guard-check` that guard's health probe (package guard).
// `role-check` is the health probe of a role: it makes the connection a home
// makes, by what the homes know this Locus by, and asks what anybody may
// (package role).
// `serve` needs exactly the
// capabilities SETUID, SETGID and KILL and refuses to start with any other,
// as does `guest-check`, which boots one person's machine as the keeper
// does, has the machine's keeper make and end one space, and reports
// (package vm). `image-digest` prints the image's identity, which its build
// writes last (package vm). `wall` prints the running keeper's wall decision
// (given, no_room or lacking) in one word (package serve). `role` is a role's process, which serve
// starts in its space with its channel on fd 3 for each --self-role
// (package role). `builds-sources` prints the files the builds role gives
// a build whose sources carry none, which the image's Cargo seed reads
// (package builds).
// Every role and spawn is held in a cgroup group of its own, every spawn
// under one memory bound for all of Locus's work (LOCUS_CORE_RESERVE_BYTES,
// LOCUS_SERVICE_BYTES), each role's at its LOCUS_<NAME>_CPU_LIMIT, each
// spawn's at its memory bound. The keeper makes them only where its cgroup is the root of
// a cgroup namespace mounted writable (Docker's `writable-cgroups=true`
// security option, which adds no capability), and refuses its boot
// anywhere else (package cgroup).
// `stage`, `relay`, `retire` and `home` are helpers that read their
// instructions from a pipe on fd 3. A stage starts in its space with the
// keeper's ids until its namespace is mapped; retirement helpers start as
// their pooled uid, home helpers as their person's disk's uid, and relays
// start as their spawn's role's uid, in that role's group.
package main

import (
	"fmt"
	"os"

	"github.com/cyfr/locus/keeper/guard"
	"github.com/cyfr/locus/keeper/internal/builds"
	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/relay"
	"github.com/cyfr/locus/keeper/internal/retire"
	"github.com/cyfr/locus/keeper/internal/role"
	"github.com/cyfr/locus/keeper/internal/serve"
	"github.com/cyfr/locus/keeper/internal/stage"
	"github.com/cyfr/locus/keeper/internal/vm"
)

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: "+serve.Usage)
		os.Exit(serve.ExitUsage)
	}
	switch os.Args[1] {
	case "serve":
		os.Exit(serve.Main(os.Args[2:]))
	case "stage":
		os.Exit(stage.Main())
	case "relay":
		os.Exit(relay.Main())
	case "retire":
		os.Exit(retire.Main())
	case "home":
		os.Exit(home.HelperMain())
	case "guard-control":
		os.Exit(guard.Main(os.Args[2:]))
	case "guard-check":
		os.Exit(guard.CheckMain(os.Args[2:]))
	case "role-check":
		os.Exit(role.CheckMain(os.Args[2:], os.Stderr))
	case "guest-check":
		os.Exit(vm.CheckMain(os.Args[2:]))
	case "image-digest":
		os.Exit(vm.DigestMain(os.Args[2:]))
	case "wall":
		os.Exit(serve.WallMain(os.Args[2:], os.Stdout, os.Stderr))
	case "role":
		os.Exit(role.Main(os.Args[2:]))
	case "builds-sources":
		os.Exit(builds.SourcesMain(os.Args[2:], os.Stdout, os.Stderr))
	default:
		fmt.Fprintln(os.Stderr, "usage: "+serve.Usage)
		os.Exit(serve.ExitUsage)
	}
}
