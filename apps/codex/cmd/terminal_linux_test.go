// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package cmd

import (
	"fmt"
	"io"
	"os"
	"syscall"
	"testing"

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

// onATerminal gives the command a terminal of its own, a pseudo-terminal
// on stdin and stdout, until t ends: a version-less reference is then
// looked up before the run, as a person at a terminal has it looked up.
func onATerminal(t *testing.T) {
	t.Helper()
	t.Setenv("CYFR_NO_INTERACTIVE", "")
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
	pts, err := os.OpenFile(fmt.Sprintf("/dev/pts/%d", n), os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		t.Fatalf("opening the terminal's side: %v", err)
	}
	// What the command writes to the terminal is read and dropped, so a
	// full buffer never holds it.
	go func() { _, _ = io.Copy(io.Discard, ptmx) }()

	stdin, stdout := os.Stdin, os.Stdout
	os.Stdin, os.Stdout = pts, pts
	t.Cleanup(func() {
		os.Stdin, os.Stdout = stdin, stdout
		pts.Close()
		ptmx.Close()
	})
}
