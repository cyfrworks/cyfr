// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"testing"

	"github.com/spf13/cobra"
)

// runCLI runs the cyfr command line with args against srv, with a
// credential and no config file of the person's, and answers what it
// printed and the error main maps to its exit code.
func runCLI(t *testing.T, srv *cliServer, args ...string) (string, error) {
	t.Helper()
	t.Setenv("HOME", t.TempDir())
	t.Setenv("CYFR_TOKEN", "cyfr-test-session")
	return runCLIAt(t, srv.URL, args...)
}

// runCLIAt runs the command line with args at address, under the
// credential the test's environment holds, and answers its output and
// what Execute returned.
func runCLIAt(t *testing.T, address string, args ...string) (string, error) {
	t.Helper()
	var err error
	out := captureStdout(t, func() { err = executeAt(t, address, args...) })
	return out, err
}

// executeAt is Execute of the command line with args at address, as a
// process of its own under the test's context.
func executeAt(t *testing.T, address string, args ...string) error {
	t.Helper()
	reset := func() {
		resetFlags()
		rootCmd.SetArgs(nil)
	}
	reset()
	t.Cleanup(reset)

	// Cobra hands a command the context of its first execution and keeps
	// it unless it is nil; each run here is a process of its own, under its
	// own test's context.
	var forget func(c *cobra.Command)
	forget = func(c *cobra.Command) {
		c.SetContext(nil)
		for _, sub := range c.Commands() {
			forget(sub)
		}
	}
	forget(rootCmd)

	rootCmd.SetArgs(append(args, "--url", address))
	return Execute(t.Context())
}

func (s *cliServer) call(i int) (string, map[string]any) {
	s.mu.Lock()
	defer s.mu.Unlock()
	name, _ := s.requests[i]["name"].(string)
	args, _ := s.requests[i]["arguments"].(map[string]any)
	return name, args
}

func (s *cliServer) count() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.requests)
}
