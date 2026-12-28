// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix && cyfr_v2

package access

import (
	"encoding/json"
	"fmt"
	"math/rand/v2"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/link"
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

// unplanted are the settings of .env.example, beside those the boot reads,
// that hold no secret by design: the tunnel key's public half, and what is
// said as it is where it is a path or a port (plainSettings), and refused
// where it is none (refusedSettings).
var unplanted = []string{link.PublicVar, HTTPPortVar, HTTPSPortVar, RootsVar}

// refusedSettings are lines of .env that hold text where no home can be
// described by it, by what is wrong: each is refused before compose is asked
// or by what the home is described by, and says none of it.
func refusedSettings(text string) map[string]string {
	return map[string]string{
		"a port that is none":            HTTPPortVar + "=" + text + "\n",
		"certificates that are no file":  RootsVar + "=" + text + "\n",
		"a range of private hosts":       privateVar + "=" + text + "/8\n",
		"a link's secret that is no key": "CYFR_LINK=on\n" + link.SecretVar + "=" + text + "\n",
		"a keyring":                      KeyringVar + "=" + text + "\n",
		"a setting nothing reads":        "CYFR_SETUP_TOKEN=" + text + "\n",
	}
}

// writtenKeys are the names the engine and the CLI write to .env beside the
// head's: every setting there is, and those of Locus's own a first run mints.
var writtenKeys = slices.DeleteFunc(append(Settings(), "LOCUS_RUNTIME_KEY", serviceIDVar), func(name string) bool {
	return slices.Contains(headKeys(), name)
})

// servingNetworks are how many networks servingStack's services are on.
const servingNetworks = 3

// servingStack is a stand-in that serves a page, its .env, and the port its
// container serves it at, which is the one it is published at: one that is
// free on this machine.
func servingStack(t *testing.T) (compose, env, port string) {
	t.Helper()
	free, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer free.Close()
	port = strconv.Itoa(free.Addr().(*net.TCPAddr).Port)
	serves := opens("mkdir -p /tmp/www; echo ready > /tmp/www/index.html; exec httpd -f -p "+port+" -h /tmp/www") +
		"    volumes:\n      - ./data/home:" + HomeFolder + "\n"
	return standIn(serves, "  proxy:\n    image: busybox:latest\n    init: true\n    command: [\"sleep\", \"600\"]\n    profiles: [\"domain\"]\n    networks: [edge]\n"),
		strings.Replace(standInEnv, "CYFR_PORT=4000\n", "CYFR_PORT="+port+"\n", 1), port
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

// proxied is the home realHome's stack describes with .env's proxy and the
// person's own compose file override, and the configuration it starts with.
func proxied(t *testing.T, override string) (Description, config) {
	t.Helper()
	e, dir := realHome(t)
	writeFile(t, filepath.Join(dir, ".env"), proxiedEnv(t, 1))
	writeFile(t, filepath.Join(dir, "docker-compose.override.yml"), []byte(override))
	sys := e.docker.(*systemDocker)
	sys.watchdog, sys.environ = []string{exeOrSkip(t), "-access.watchdog"}, func() []string { return childEnv() }
	unlock, err := e.Lock("test")
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	h, err := e.Head()
	if err != nil || h.Browser != BrowserProxy || h.Publish != "127.0.0.2:4101" {
		t.Fatalf("the proxy .env holds %+v (%v)", h, err)
	}
	content, err := e.flatten(bg, h)
	if err != nil {
		t.Fatal(err)
	}
	if err := e.checkEffective(h, content); err != nil {
		t.Errorf("the proxy configuration does not boot as its head: %v", err)
	}
	c, err := parseConfig(content)
	if err != nil {
		t.Fatal(err)
	}
	home, err := e.home(h, c)
	if err != nil {
		t.Fatal(err)
	}
	var d Description
	if err := json.Unmarshal(home.description, &d); err != nil {
		t.Fatal(err)
	}
	return d, c
}

// The proxy trust is .env's alone: with the command run under an exported
// CYFR_TRUSTED_PROXY_CIDRS and CYFR_TRUSTED_PROXY_HOPS, the home real compose
// describes trusts the gateway this machine comes by and nobody else, a
// compose file that names the two is given .env's, and a .env that would take
// either from outside it is refused.
func TestRealComposeProxyTrustIsEnvsAlone(t *testing.T) {
	requireCompose(t)
	t.Setenv("CYFR_TRUSTED_PROXY_CIDRS", "10.77.0.0/16")
	t.Setenv("CYFR_TRUSTED_PROXY_HOPS", "4177")
	d, c := proxied(t, "services:\n  cyfrd:\n    environment:\n      - TRUSTED=${CYFR_TRUSTED_PROXY_HOPS:-none},${CYFR_TRUSTED_PROXY_CIDRS:-none}\n")
	if gateway := []string{"172.16.241.129"}; !slices.Equal(d.TrustedProxies, gateway) {
		t.Errorf("cyfrd would start trusting %v, not the gateway %v", d.TrustedProxies, gateway)
	}
	if got := cyfrEnv(c)["TRUSTED"]; got != "1,none" {
		t.Errorf("compose reads the trust as %q, not .env's one hop and no address", got)
	}
	for _, line := range []string{"CYFR_TRUSTED_PROXY_HOPS=${CYFR_TRUSTED_PROXY_HOPS:-1}\n", "CYFR_TRUSTED_PROXY_CIDRS\n"} {
		e, dir := realHome(t)
		writeFile(t, filepath.Join(dir, ".env"), append(proxiedEnv(t, 1), line...))
		if err := e.CheckStack(bg); refusalCode(err) != "access_trust_interpolated" {
			t.Errorf("a .env with the line %q answered %v", line, err)
		}
	}
}

// With proxy, real compose flattens the shipped compose file with the
// overlay read from standard input: cyfrd's one listener for this machine is
// published at 127.0.0.1 and at the head's address for the proxy, and
// nowhere else, it answers to the proxy's name there, and no proxy of the
// stack's own runs.
func TestRealComposeProxyOverlay(t *testing.T) {
	requireCompose(t)
	d, c := proxied(t, "services: {}\n")
	want := []publication{
		{Target: 4000, HostIP: "127.0.0.1", Published: "4000", Protocol: "tcp"},
		{Target: 4000, HostIP: "127.0.0.2", Published: "4101", Protocol: "tcp"},
	}
	if ports := c.Services[cyfrService].Ports; !slices.Equal(ports, want) {
		t.Errorf("cyfrd is published at %v, want %v", ports, want)
	}
	for _, proxy := range []string{"caddy", serveService} {
		if _, runs := c.Services[proxy]; runs {
			t.Errorf("the proxy configuration runs %s", proxy)
		}
	}
	proxy := AddressListener{Bind: "172.16.241.130:4000", Hosts: []string{"localhost", "127.0.0.1", "cyfr.example.com"}}
	if got := d.Listeners; got.Proxy.Bind != proxy.Bind || !slices.Equal(got.Proxy.Hosts, proxy.Hosts) || got.Home != nil || got.Tunnel != nil {
		t.Errorf("cyfrd listens at %+v, want %+v alone", got, proxy)
	}
}
