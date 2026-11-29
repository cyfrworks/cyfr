// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Command link-proof is the link proof's own program (run.sh), run in
// containers of the app image on the compose project's link network:
//
//	link-proof relay --out DIR --names MAP,RELAY --region N --next M
//	    tailcat.dev as the link service meets it, and the relay its map
//	    names (relay.go)
//	link-proof hold --link FILE --host HOST
//	    the installations of the CYFR application the proof connects
//	    through the link, held across the proof's steps (hold.go)
//	link-proof ask OP [NAME=VALUE...]
//	    one step of the running hold, its lines printed; exit 1 when the
//	    step fails
//	link-proof dial PATH
//	    opens the Unix socket PATH: exit 0 once it opens, 3 when it is
//	    refused for permission, 1 for any other failure
//
// Its tailcat and tailscale.com are the versions apps/codex/go.mod pins,
// which run.sh holds before it builds.
package main

import (
	"errors"
	"fmt"
	"net"
	"os"
	"syscall"
)

func main() {
	if len(os.Args) < 2 {
		usage()
	}
	var err error
	switch os.Args[1] {
	case "relay":
		err = relay(os.Args[2:])
	case "hold":
		err = hold(os.Args[2:])
	case "ask":
		err = ask(os.Args[2:])
	case "dial":
		err = dial(os.Args[2:])
	default:
		usage()
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "link-proof:", err)
		os.Exit(1)
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, "usage: link-proof relay|hold|ask|dial ...")
	os.Exit(2)
}

// dial opens the Unix socket at its one argument and closes it again.
func dial(args []string) error {
	if len(args) != 1 {
		usage()
	}
	c, err := net.Dial("unix", args[0])
	if err == nil {
		c.Close()
		fmt.Println("opened")
		return nil
	}
	if errors.Is(err, syscall.EACCES) {
		fmt.Println("refused: permission denied")
		os.Exit(3)
	}
	return err
}
