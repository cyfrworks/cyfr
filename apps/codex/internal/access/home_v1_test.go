// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package access

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// shippedStack is the compose file a home of a test has, and shippedEnv its
// .env, as a first run writes them.
func shippedStack(t testing.TB) []byte { return repoFile(t, "docker-compose.yml") }
func shippedEnv(t testing.TB) []byte   { return withLink(repoFile(t, ".env.example")) }

// baseStack are the services every kind runs.
var baseStack = []string{"cyfr", "locus", "locus-guard"}

// placed is what a fake Docker keeps for this build's CYFR alone: nothing.
type placed struct{}

// runs answers a container cyfr runs of its own for this build's CYFR, and
// asks one it runs in CYFR's: neither is this build's.
func (f *fakeDocker) runs(*fakeCall) (fakeAnswer, bool)                { return fakeAnswer{}, false }
func (f *fakeDocker) asks(*fakeContainer, []string) (fakeAnswer, bool) { return fakeAnswer{}, false }

// cyfrName is the name of CYFR's container in a test's stack, and configReads
// how often compose is asked for the configuration of one head.
const (
	cyfrName    = "cyfr"
	configReads = 1
)

// A stack whose cyfr service does not take .env through its env_file is
// refused, whichever file defines it first: cyfr would not read how it is
// reached.
func TestCheckStackHoldsCyfrToItsEnvFile(t *testing.T) {
	h := newHome(t)
	compose := filepath.Join(h.dir, "docker-compose.yml")
	data, _ := os.ReadFile(compose)
	writeFile(t, compose, []byte(strings.Replace(string(data), "    env_file:\n      - .env\n    # Every access", "    # Every access", 1)))
	writeFile(t, filepath.Join(h.dir, "docker-compose.override.yml"), []byte("services:\n  cyfr:\n    image: ghcr.io/cyfrworks/cyfr:latest\n"))
	var r *Refusal
	err := h.e.CheckStack(bg)
	if !asRefusal(err, &r) || r.Code != "compose_override_refused" || !mapsEqual(r.Payload, map[string]string{"file": "docker-compose.yml", "service": cyfrService}) {
		t.Fatalf("a cyfr service without .env in its env_file answered %v", err)
	}
	if want := "`docker-compose.yml` does not give the `cyfr` service .env through its env_file, so it would not read how CYFR is reached. Nothing started. Add `env_file: .env` to the `cyfr` service in `docker-compose.yml`, as the shipped docker-compose.yml has it."; r.Message() != want {
		t.Errorf("the sentence reads %q", r.Message())
	}
}

// The effective values are checked as the release would boot them: .env
// against what compose gives cyfr.
func TestCheckStackValidatesTheEffectiveValues(t *testing.T) {
	h := newHome(t)
	writeFile(t, filepath.Join(h.dir, ".env"), append(withLink(repoFile(t, ".env.example")), []byte("CYFR_BIND_ADDRESS=127.0.0.1\n")...))
	if err := h.e.CheckStack(bg); refusalCode(err) != "access_source_conflict" {
		t.Errorf("a .env bind the compose file overrides answered %v", err)
	}
	writeFile(t, filepath.Join(h.dir, ".env"), append(withLink(repoFile(t, ".env.example")), []byte("CYFR_LOCAL_INGRESS_ASSERTED=true\n")...))
	if err := h.e.CheckStack(bg); refusalCode(err) != "access_source_conflict" && refusalCode(err) != "access_assertion_from_file" {
		t.Errorf("the assertion from .env answered %v", err)
	}
}

// fixedNetworks are the networks of the stack whose subnets its compose file
// fixes, by name and subnet.
var fixedNetworks = [][2]string{{"default", "172.16.230.0/24"}, {"locus", "172.16.231.0/24"}, {"edge", "172.16.234.0/24"}}
