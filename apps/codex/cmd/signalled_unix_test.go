// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix

package cmd

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

// send sends this process s, as a terminal sends a Ctrl-C to each process before it.
func send(t *testing.T, s syscall.Signal) {
	t.Helper()
	if err := syscall.Kill(os.Getpid(), s); err != nil {
		t.Fatal(err)
	}
}

// A Ctrl-C that is an answer does not end the command, and the next one does; what
// stops the command from outside, or as its terminal closes, is never one.
func TestACtrlCThatIsAnAnswerDoesNotEndTheCommand(t *testing.T) {
	for name, ends := range map[string]syscall.Signal{"another Ctrl-C": syscall.SIGINT, "a stop": syscall.SIGTERM, "the terminal closed": syscall.SIGHUP} {
		t.Run(name, func(t *testing.T) {
			ctx, stop := signalled()
			defer stop()
			pressed := make(chan struct{})
			done := untilCtrlC(func() { close(pressed) })
			defer done()
			if ends == syscall.SIGINT {
				send(t, syscall.SIGINT)
				select {
				case <-pressed:
				case <-time.After(10 * time.Second):
					t.Fatal("the Ctrl-C was not taken")
				}
				if ctx.Err() != nil {
					t.Fatal("the Ctrl-C that was taken ended the command")
				}
			}
			send(t, ends)
			select {
			case <-ctx.Done():
			case <-time.After(10 * time.Second):
				t.Fatalf("%v did not end the command", ends)
			}
		})
	}
}

// On a machine that just got Docker the command goes on in a second run, which the
// terminal gives each Ctrl-C too and which may take it as an answer. The first process
// passes none on, which would end it; a stop from outside it does.
func TestACtrlCIsLeftToTheSecondRun(t *testing.T) {
	m := standInMachine(t)
	m.member = []string{"docker"}
	record := sgStandIn(t, "0")
	t.Setenv(fakeSgWaits, "1")
	askTerminal = func() bool { return true }
	ctx, stop := signalled()
	defer stop()
	ended := make(chan error, 1)
	go func() {
		_, err := continueWithGroup(ctx, continuation{run: []string{"up"}, said: []string{"up"}}, "ana", io.Discard, io.Discard)
		ended <- err
	}()
	for start := time.Now(); !fileExists(record + ".run"); time.Sleep(20 * time.Millisecond) { // sleep-ok: polls for the stand-in's record, bounded below
		if time.Since(start) > 20*time.Second {
			t.Fatal("the second run did not start")
		}
	}
	for range 2 {
		send(t, syscall.SIGINT)
	}
	select {
	case err := <-ended:
		t.Fatalf("the Ctrl-C ended the second run: %v", err)
	case <-ctx.Done():
		t.Fatal("the Ctrl-C ended the first process, which ends the second run")
	case <-time.After(500 * time.Millisecond):
	}
	send(t, syscall.SIGTERM)
	select {
	case err := <-ended:
		if ExitStatus(err) != 128+int(syscall.SIGTERM) {
			t.Errorf("stopped, it answered %v, status %d", err, ExitStatus(err))
		}
	case <-time.After(20 * time.Second):
		t.Fatal("the stop did not reach the second run")
	}
	if takesCtrlC.Load() != nil {
		t.Error("a Ctrl-C is left to a second run that is over")
	}
}

// The browser that is opened for a person is in no process group of this command's,
// whose Ctrl-C would end it.
func TestABrowserIsOpenedApartFromTheTerminalsCtrlC(t *testing.T) {
	dir := t.TempDir()
	told := filepath.Join(dir, "group")
	for _, name := range []string{"xdg-open", "open"} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte("#!/bin/sh\nps -o pgid= -p $$ >'"+told+".part' && mv '"+told+".part' '"+told+"'\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
	if err := handToOpener("https://login.tailscale.com/a/approve-test"); err != nil {
		t.Fatal(err)
	}
	for start := time.Now(); !fileExists(told); time.Sleep(10 * time.Millisecond) { // sleep-ok: polls for the stand-in's record, bounded below
		if time.Since(start) > 20*time.Second {
			t.Fatal("nothing was opened")
		}
	}
	if group := strings.TrimSpace(read(t, told)); group == "" || group == fmt.Sprint(syscall.Getpgrp()) {
		t.Errorf("the browser is in the process group %q, which is this command's (%d)", group, syscall.Getpgrp())
	}
}
