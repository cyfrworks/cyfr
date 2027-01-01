// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Command cyfr-dial is the part of the CYFR app that reaches a CYFR by its
// link: the app starts one for each such CYFR, and speaks with it over its
// standard input and output alone (internal/dial, Carry). It takes no
// argument, keeps nothing on the disk, and says on its standard error only why
// it ended. It exits 0 once its input has ended, 2 where what it was told
// leads nowhere, and 1 where it fails.
package main

import (
	"errors"
	"fmt"
	"io"
	"os"

	"github.com/cyfr/codex/internal/dial"
	"github.com/cyfr/codex/internal/link"
)

func main() { os.Exit(run(os.Args[1:], os.Getenv, os.Stdin, os.Stdout, os.Stderr)) }

func run(args []string, getenv func(string) string, in io.ReadCloser, out io.WriteCloser, stderr io.Writer) int {
	if len(args) > 0 {
		fmt.Fprintln(stderr, "cyfr-dial takes no argument: the CYFR app starts it")
		return 2
	}
	if err := link.Unprinted(getenv); err != nil {
		fmt.Fprintf(stderr, "cyfr-dial: %v\n", err)
		return 2
	}
	dial.TellNoLocalAddress()
	switch err := dial.Carry(in, out); {
	case err == nil:
		return 0
	case errors.Is(err, dial.ErrRefused):
		fmt.Fprintf(stderr, "cyfr-dial: %v\n", err)
		return 2
	default:
		fmt.Fprintf(stderr, "cyfr-dial: %v\n", err)
		return 1
	}
}
