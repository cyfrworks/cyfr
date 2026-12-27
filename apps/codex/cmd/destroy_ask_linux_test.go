// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"context"
	"fmt"
	"io"
	"os"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// openTerminal opens a real terminal for the test: ptmx is the person's
// side of it, pts a program's.
func openTerminal(t *testing.T) (ptmx, pts *os.File) {
	t.Helper()
	ptmx, err := os.OpenFile("/dev/ptmx", os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		t.Fatalf("opening a pseudo-terminal: %v", err)
	}
	fd := int(ptmx.Fd())
	if err := unix.IoctlSetPointerInt(fd, unix.TIOCSPTLCK, 0); err != nil {
		t.Fatalf("unlocking the pseudo-terminal: %v", err)
	}
	n, err := unix.IoctlGetInt(fd, unix.TIOCGPTN)
	if err != nil {
		t.Fatalf("naming the pseudo-terminal: %v", err)
	}
	pts, err = os.OpenFile(fmt.Sprintf("/dev/pts/%d", n), os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		t.Fatalf("opening the terminal's side: %v", err)
	}
	t.Cleanup(func() {
		pts.Close()
		ptmx.Close()
	})
	return ptmx, pts
}

// onPseudoTerminal makes standard input and output a real terminal for
// the test, what the command writes to it read and dropped.
func onPseudoTerminal(t *testing.T) {
	t.Helper()
	ptmx, pts := openTerminal(t)
	go func() { _, _ = io.Copy(io.Discard, ptmx) }()
	stdin, stdout := os.Stdin, os.Stdout
	os.Stdin, os.Stdout = pts, pts
	t.Cleanup(func() { os.Stdin, os.Stdout = stdin, stdout })
}

// The one rule: asked when standard input is a terminal and nothing said
// otherwise. Output piped elsewhere is still asked; --no-interactive,
// CYFR_NO_INTERACTIVE and input piped in are a script's word, unasked.
func TestDestroyAsk_AskedWhenStandardInputIsATerminal(t *testing.T) {
	for _, c := range []struct {
		mode  string
		asked bool
	}{
		{"terminal", true},
		{"piped-output", true},
		{"flag", false},
		{"environment", false},
		{"piped-input", false},
	} {
		t.Run(c.mode, func(t *testing.T) {
			destroying(t)
			t.Setenv("HOME", t.TempDir())
			t.Setenv("CYFR_TOKEN", "cyfr-test-session")
			t.Setenv("CYFR_NO_INTERACTIVE", "")
			srv := newCLIServer(t, "", `{"destroyed":"ledger"}`)
			onPseudoTerminal(t)

			saved := confirmationInput
			t.Cleanup(func() { confirmationInput = saved })
			typed := make(chan []byte, 1)
			typed <- []byte("wrong")
			confirmationInput = func() <-chan []byte { return typed }

			args := []string{"call", "vault", `{"action":"delete","name":"ledger"}`, "--url", srv.URL}
			switch c.mode {
			case "flag":
				args = append(args, "--no-interactive")
			case "environment":
				t.Setenv("CYFR_NO_INTERACTIVE", "1")
			case "piped-output", "piped-input":
				r, w, err := os.Pipe()
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { r.Close(); w.Close() })
				if c.mode == "piped-output" {
					os.Stdout = w
				} else {
					os.Stdin = r
				}
			}

			ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
			defer cancel()
			t.Cleanup(func() {
				flagJSON, flagURL, flagContext, flagNoInteractive, flagToken = false, "", "", false, ""
				rootCmd.SetArgs(nil)
			})
			rootCmd.SetContext(nil)
			callCmd.SetContext(nil)
			rootCmd.SetArgs(args)
			err := Execute(ctx)

			if c.asked && (srv.count() != 0 || err == nil) {
				t.Errorf("asked, a wrong name: %d calls, err=%v", srv.count(), err)
			}
			if !c.asked && (srv.count() != 1 || err != nil) {
				t.Errorf("unasked: %d calls, err=%v", srv.count(), err)
			}
		})
	}
}
