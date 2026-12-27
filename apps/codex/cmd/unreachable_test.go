// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/cyfr/codex/internal/mcp"
	"github.com/cyfr/codex/internal/prompt"
)

// runAt runs the command line with args at address with no key, and
// answers what Execute returned.
func runAt(t *testing.T, address string, args ...string) error {
	t.Helper()
	t.Setenv("HOME", t.TempDir())
	t.Setenv("CYFR_TOKEN", "")
	_, err := runCLIAt(t, address, args...)
	return err
}

// A command that reaches no CYFR names the address it tried, why nothing
// answered there, and how to name another: nothing listens at a port this
// test held and let go, so the cause is the refused connection.
func TestUnreachableCYFRIsNamedByItsAddressAndCause(t *testing.T) {
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	address := "http://" + l.Addr().String()
	l.Close()
	_, refused := net.Dial("tcp", l.Addr().String())
	if refused == nil {
		t.Fatal("a port this test let go still answered")
	}
	err = runAt(t, address, "whoami")
	want := "CYFR could not be reached at " + address + " (" + refused.Error() + "). Check that it is running there, or name the CYFR this command line uses: cyfr context add <name> <address>, then cyfr context set <name> (or --url for one command)."
	if err == nil || err.Error() != want {
		t.Errorf("cyfr whoami at a closed port answered %v, want %q", err, want)
	}
}

// noKey is the answer CYFR gives every call that carries no credential.
const noKey = `{"jsonrpc":"2.0","id":1,"error":{"code":-33001,"message":"Unauthorized: authentication required"}}`

// A call with no key reads one sentence, whichever command made it: the
// API Keys page and the two ways to pass a key, never a screen to sign in
// on, since the command line signs no one in.
func TestNoKeyIsOneSentenceOnEveryCommand(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusUnauthorized)
		io.WriteString(w, noKey)
	}))
	t.Cleanup(srv.Close)
	const want = "This command needs an API key: make one on CYFR's API Keys page and pass it with --token or CYFR_TOKEN."

	for _, args := range [][]string{{"whoami"}, {"list"}, {"key", "list"}, {"inspect", "r:local.http"}} {
		if err := runAt(t, srv.URL, args...); err == nil || err.Error() != want {
			t.Errorf("cyfr %v with no key answered %v, want %q", args, err, want)
		}
	}

	// At a terminal, inspect and run first look up the versions held of
	// the entry, and that lookup's failure is worded the same.
	_, fetchErr := prompt.FetchVersions(t.Context(), mcp.NewClient(srv.URL), "reagent", "local", "http")
	if got := forAPerson(fmt.Errorf("Failed to fetch versions: %w", fetchErr)); got == nil || got.Error() != want {
		t.Errorf("a version lookup with no key answered %v, want %q", got, want)
	}
}
