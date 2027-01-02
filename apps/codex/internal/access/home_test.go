// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"encoding/base64"
	"encoding/json"
	"maps"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/repotest"
)

// The keys a test's home has beside its tunnel's.
const (
	testInstance = "abcdefghijklmnop"
	testSecret   = "0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a"
	testRoot     = "0707070707070707070707070707070707070707070707070707070707070707"
)

// shippedEnv is the .env a home of a test has, beside the stack's file
// (repotest.Stack), with the keys a first run mints.
func shippedEnv(t testing.TB) []byte {
	t.Helper()
	env := string((repotest.File(t, ".env.example")))
	for name, value := range map[string]string{
		InstanceVar: testInstance, "CYFR_LINK_SECRET": testSecret,
		runtimeVar: testRoot,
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

// placed is what a fake Docker keeps of what CYFR is started with: the
// description and the policy last written, what Locus knows which home by, and
// whether a database is there.
type placed struct {
	Description, Policy, Known, KnownAs string
	Booted                              bool
}

// runs answers the container that writes what CYFR is started with, and the one
// that makes its setup link.
func (f *fakeDocker) runs(c *fakeCall) (fakeAnswer, bool) {
	if slices.Contains(c.Args, "setup-link") {
		return fakeAnswer{Stdout: "http://localhost/setup#" + strings.Repeat("5e", 32) + "\n"}, true
	}
	if slices.Contains(c.Args, "cat") {
		if f.st.Description == "" {
			return fail(1, "cat: %s: No such file or directory", c.Args[len(c.Args)-1]), true
		}
		return fakeAnswer{Stdout: f.st.Description}, true
	}
	at := slices.Index(c.Args, placeScript)
	if at < 0 {
		return fakeAnswer{}, false
	}
	files := []*string{&f.st.Description, &f.st.Policy}
	if given := c.Args[at+1:]; len(given) == 2 {
		files, f.st.KnownAs = append(files, &f.st.Known), given[1]
	}
	lines := strings.Split(c.Stdin, "\n")
	if len(lines) != len(files)+1 {
		return fail(1, "read: %d lines", len(lines)), true
	}
	for i, into := range files {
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
	if ct.Service != CyfrService || len(command) == 0 || command[0] != Cyfrd {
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

// The home's description has each of Locus's roles at the port the role has.
func TestEachRoleIsAtItsPort(t *testing.T) {
	var vectors struct {
		Roles []struct {
			Name string
			Port int
		}
	}
	if err := json.Unmarshal(repotest.Vector(t, "locus_roles.json"), &vectors); err != nil {
		t.Fatal(err)
	}
	ports := map[string]int{}
	for _, role := range vectors.Roles {
		ports[role.Name] = role.Port
	}
	if want := map[string]int{"runtime": runtimePort, "builds": buildsPort, "backends": backendsPort}; !maps.Equal(ports, want) {
		t.Errorf("a home is told %v; the roles are at %v", want, ports)
	}
}
