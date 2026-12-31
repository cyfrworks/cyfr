// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix

package access

import (
	"encoding/json"
	"fmt"
	"math/rand/v2"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// A stand-in for the stack: cyfrd, its teller and its Locus on busybox,
// beside whatever a test adds. givenEnv is a line that gives cyfrd .env, as a
// person's own compose file may, and standInReady those by which it runs and
// says that it is open.
const (
	standInEnv = "CYFR_BROWSER=none\nCYFR_HOST=localhost\nCYFR_PORT=4000\n" + linkLine +
		InstanceVar + "=" + testInstance + "\n" + runtimeVar + "=" + testRoot + "\n"
	givenEnv = "    env_file: .env\n"
)

var standInReady = opens("exec sleep 600")

// opens is the command by which cyfrd's service has a program that answers as
// `cyfrd admin roster` does of a home that is open, and then does as script
// says.
func opens(script string) string {
	command, _ := json.Marshal([]string{"sh", "-c", `mkdir -p "${0%/*}"
printf '#!/bin/sh\necho CYFR_ROSTER={\\"state\\":\\"open\\"}\n' > "$0"
chmod +x "$0"
` + script, Cyfrd})
	// Compose reads a $ of its own.
	return "    init: true\n    command: " + strings.ReplaceAll(string(command), "$", "$$") + "\n"
}

// standIn is such a stack's compose file: cyfrd are more lines of cyfrd's
// service, and beside other services. Its networks' addresses are of the
// range that is for tests between networks (RFC 2544), drawn anew for each,
// so that two stacks on one machine have none in common; cyfrd's own are the
// last of each, since Docker gives out the first.
func standIn(cyfrd string, beside ...string) string {
	at := rand.IntN(1 << 12)
	net := fmt.Sprintf("198.%d.%d", 18+at>>11, at>>3&0xff)
	low := at & 7 << 5
	return `services:
  cyfrd:
    image: busybox:latest
    networks:
      default:
        ipv4_address: ` + fmt.Sprintf("%s.%d", net, low+14) + `
      locus:
        ipv4_address: ` + fmt.Sprintf("%s.%d", net, low+30) + `
    volumes:
      - ./data/home:` + HomeFolder + `
      - ./data/locus/public:` + identitiesFolder + `:ro
` + cyfrd + `  teller:
    image: busybox:latest
    init: true
    command: ["sleep", "600"]
  locus:
    image: busybox:latest
    init: true
    command: ["sleep", "600"]
    networks: [locus]
` + strings.Join(beside, "") + `networks:
  default:
    ipam:
      config:
        - subnet: ` + fmt.Sprintf("%s.%d/28", net, low) + `
          gateway: ` + fmt.Sprintf("%s.%d", net, low+1) + `
  locus:
    ipam:
      config:
        - subnet: ` + fmt.Sprintf("%s.%d/28", net, low+16) + `
  edge: {}
`
}

// besideStandIn are the services a stand-in runs with others beside it.
func besideStandIn(others ...string) []string {
	return slices.Sorted(slices.Values(append(others, "cyfrd", "locus", "teller")))
}

// removePlaced removes what a start placed in dir for CYFR, which is other
// users' than the test's.
func removePlaced(t *testing.T, dir string) {
	if _, err := os.Stat(filepath.Join(dir, "data")); err != nil {
		return
	}
	if out, err := exec.Command("docker", "run", "--rm", "--network", "none", "--mount", "type=bind,source="+dir+",target=/home-of-a-test", "busybox:latest", "rm", "-rf", "/home-of-a-test/data").CombinedOutput(); err != nil {
		t.Errorf("remove %s/data: %v\n%s", dir, err, out)
	}
}

// servingNetworks are how many networks servingStack's services are on.
const servingNetworks = 3

// servingStack is a stand-in that serves a page, its .env, and the port its
// container serves it at, which is the one it is published at: one that is
// free on this machine.
func servingStack(t *testing.T) (compose, env, port string) {
	t.Helper()
	port = freePort(t)
	serves := opens("mkdir -p /tmp/www; echo ready > /tmp/www/index.html; exec httpd -f -p " + port + " -h /tmp/www")
	return standIn(serves, "  proxy:\n    image: busybox:latest\n    init: true\n    command: [\"sleep\", \"600\"]\n    profiles: [\"domain\"]\n    networks: [edge]\n"),
		standInAt(t, port), port
}

// startedAtDomain holds what the container of cyfrd was started with to a
// home at home.example.com: the description in its folder, which cyfrd's own
// user alone reads, and the label compose made the container again by.
func startedAtDomain(t *testing.T, container string) {
	t.Helper()
	told, err := exec.Command("docker", "exec", container, "cat", HomeDescription).Output()
	if err != nil {
		t.Fatalf("read the description: %v", err)
	}
	var d Description
	if err := json.Unmarshal(told, &d); err != nil {
		t.Fatalf("the description %q: %v", told, err)
	}
	if home := d.Listeners.Home; d.HomeID != testInstance || home == nil || !slices.Equal(home.Hosts, []string{"home.example.com"}) {
		t.Errorf("cyfrd started with\n%s", told)
	}
	label, err := exec.Command("docker", "inspect", "--format", `{{index .Config.Labels "`+digestLabel+`"}}`, container).Output()
	if got, want := strings.TrimSpace(string(label)), sha256Hex(told); err != nil || got != want {
		t.Errorf("the container was made for the description %s (%v), and reads %s", got, err, want)
	}
	owner, err := exec.Command("docker", "exec", container, "stat", "-c", "%u:%g:%a", HomeDescription).Output()
	if got := strings.TrimSpace(string(owner)); err != nil || got != "10001:10001:400" {
		t.Errorf("the description is %s (%v)", got, err)
	}
}
