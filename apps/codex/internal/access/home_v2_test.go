// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package access

import (
	"bytes"
	"encoding/base64"
	"slices"
	"strings"
	"testing"
)

// The keys a test's home has beside its tunnel's.
const (
	testInstance = "abcdefghijklmnop"
	testSecret   = "0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a"
	testRoot     = "0707070707070707070707070707070707070707070707070707070707070707"
	testBuilds   = "0808080808080808080808080808080808080808080808080808080808080808"
	testBackends = "0909090909090909090909090909090909090909090909090909090909090909"
)

// shippedStack is the compose file a home of a test has, as a first run
// writes it (scripts/v2/release/scaffold.sh): Locus is part of every CYFR.
func shippedStack(t testing.TB) []byte {
	t.Helper()
	stack := repoFile(t, "deploy/v2/docker-compose.yml")
	always := bytes.ReplaceAll(stack, []byte("    profiles: [\"locus\"]\n"), nil)
	if bytes.Equal(stack, always) {
		t.Fatal("deploy/v2/docker-compose.yml has no locus profile to take away")
	}
	const unnamed = "${CYFRD_IMAGE:?names the image, which docker build -f Dockerfile.cyfrd makes}"
	if !bytes.Contains(always, []byte(unnamed)) {
		t.Fatalf("deploy/v2/docker-compose.yml has no %s", unnamed)
	}
	return bytes.ReplaceAll(always, []byte(unnamed), []byte("ghcr.io/cyfrworks/cyfr:latest"))
}

// shippedEnv is its .env, with the keys a first run mints.
func shippedEnv(t testing.TB) []byte {
	t.Helper()
	env := string(withLink(repoFile(t, "deploy/v2/.env.example")))
	for name, value := range map[string]string{
		InstanceVar: testInstance, "CYFR_LINK_SECRET": testSecret,
		runtimeVar: testRoot, buildsVar: testBuilds, backendsVar: testBackends,
	} {
		filled := strings.Replace(env, "\n"+name+"=\n", "\n"+name+"="+value+"\n", 1)
		if filled == env {
			t.Fatalf(".env.example assigns no empty %s", name)
		}
		env = filled
	}
	return []byte(env)
}

// baseStack are the services every kind runs.
var baseStack = []string{"cyfrd", "locus", "locus-guard", "teller"}

// placed is what a fake Docker keeps for this build's CYFR alone: the
// description and the policy last written, and whether a database is there.
type placed struct {
	Description, Policy string
	Booted              bool
}

// runs answers the container that writes what CYFR is started with, and the one
// that makes its setup link.
func (f *fakeDocker) runs(c *fakeCall) (fakeAnswer, bool) {
	if slices.Contains(c.Args, "setup-link") {
		return fakeAnswer{Stdout: "http://localhost/setup#" + strings.Repeat("5e", 32) + "\n"}, true
	}
	if len(c.Args) < 3 || c.Args[len(c.Args)-1] != placeScript {
		return fakeAnswer{}, false
	}
	lines := strings.Split(c.Stdin, "\n")
	if len(lines) != 3 {
		return fail(1, "read: %d lines", len(lines)), true
	}
	for i, into := range []*string{&f.st.Description, &f.st.Policy} {
		data, err := base64.StdEncoding.DecodeString(lines[i])
		if err != nil {
			return fail(1, "base64: invalid input"), true
		}
		*into = string(data)
	}
	if f.st.Booted {
		return fakeAnswer{}, true
	}
	return fakeAnswer{Stdout: "fresh\n"}, true
}

// asks answers what cyfrd is asked in its container: it is open where its
// health is said to be good.
func (f *fakeDocker) asks(ct *fakeContainer, command []string) (fakeAnswer, bool) {
	if ct.Service != cyfrService || len(command) == 0 || command[0] != Cyfrd {
		return fakeAnswer{}, false
	}
	state := "opening"
	if ct.Health == "healthy" {
		state, f.st.Booted = "open", true
	}
	return fakeAnswer{Stdout: `CYFR_ROSTER={"state":"` + state + `","slots":[]}` + "\n"}, true
}

// serveOpen is Serve's configuration while it is open: the home's own socket,
// or for another port than the tests' own, one that is not the home's.
func serveOpen(port int) string {
	open := servedBy(config{})
	if port != 4001 {
		return strings.Replace(open, edgeSocket, "/run/another.sock", 1)
	}
	return open
}

// cyfrName is the name of CYFR's container in a test's stack, and configReads
// how often compose is asked for the configuration of one head.
const (
	cyfrName    = "home-cyfrd-1"
	configReads = 2
)

// fixedNetworks are the networks of the stack whose subnets its compose file
// fixes, by name and subnet.
var fixedNetworks = [][2]string{{"default", "172.16.241.128/25"}, {"locus", "172.16.241.0/25"}}

// testPrivateAt is the address a test's server has on this computer at port,
// and testPrivate the one at 4000.
const (
	testPrivateAt = "http://localhost:"
	testPrivate   = testPrivateAt + "4000"
)

// unhealthyWords is why a start fails of a CYFR that never opens, and
// unreadyWithin begins it.
const (
	unhealthyWords = unreadyWithin + "3m0s (it is opening)"
	unreadyWithin  = "cyfrd was not open within "
)

// overrides are the services beside CYFR's and the link's that run its image,
// as a compose file gives each image, and locusBuilds whether the stack says
// how Locus's is built.
func overrides(image string) string { return "  teller:\n    image: " + image + "\n" }

const locusBuilds = false
