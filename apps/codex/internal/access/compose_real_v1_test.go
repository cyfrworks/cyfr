// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix && !cyfr_v2

package access

import (
	"os/exec"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/release"
	"gopkg.in/yaml.v3"
)

// A stand-in for the stack: CYFR's service on busybox, beside whatever a test
// adds. givenEnv is the line that gives it .env, and standInReady those by
// which it runs and is healthy.
const (
	standInEnv   = "CYFR_BROWSER=none\nCYFR_HOST=localhost\nCYFR_PORT=4000\n" + linkLine
	givenEnv     = "    env_file: .env\n"
	standInReady = "    init: true\n    command: [\"sleep\", \"600\"]\n    healthcheck:\n      test: [\"CMD\", \"true\"]\n      interval: 1s\n      start_period: 1s\n"
)

// standIn is such a stack's compose file: cyfr are more lines of CYFR's
// service, and beside other services.
func standIn(cyfr string, beside ...string) string {
	return "services:\n  cyfr:\n    image: busybox:latest\n" + cyfr + strings.Join(beside, "")
}

// besideStandIn are the services a stand-in runs with others beside it.
func besideStandIn(others ...string) []string {
	return slices.Sorted(slices.Values(append(others, "cyfr")))
}

// removePlaced removes what a start placed in dir for CYFR: nothing.
func removePlaced(*testing.T, string) {}

// unplanted are the settings of .env.example, beside those the boot reads,
// that hold no secret by design: the machine's kind, which the engine reads
// before the head, and the tunnel key's public half.
var unplanted = []string{link.PublicVar, release.EnterpriseVar}

// leastPlanted is how many settings of .env.example a secret is planted in, at
// the least.
const leastPlanted = 20

// refusedSettings are lines of .env this build refuses before it asks
// compose, by the setting's name: none.
func refusedSettings(string) map[string]string { return nil }

// writtenKeys are the names the engine and the CLI write to .env beside the
// head's: restore's bar, the snapshot keyring's, and init's.
var writtenKeys = []string{
	"CYFR_RESTORE_INCOMPLETE",
	"CYFR_CRYPTO_KEYRING",
	"CYFR_SECRET_KEY_BASE", "CYFR_CORS_ALLOWED_ORIGINS", "CYFR_SETUP_TOKEN",
	"LOCUS_RUNTIME_KEY", "CYFR_LOCUS_BACKENDS_KEY", "CYFR_LOCUS_BUILDS_KEY", "CYFR_PRIVATE_EGRESS_TARGETS",
}

// servingNetworks are how many networks servingStack's services are on.
const servingNetworks = 2

// servingStack is a stand-in that serves a page, its .env, and the port its
// container serves it at.
func servingStack(*testing.T) (compose, env, port string) {
	return `services:
  cyfr:
    image: busybox:latest
    init: true
    command: ["sh", "-c", "mkdir -p /tmp/www; printf 'ready\\n' > /tmp/www/index.html; exec httpd -f -p 4000 -h /tmp/www"]
    ports:
      - "127.0.0.1::4000"
    networks: [default, edge]
    env_file:
      - .env
    environment:
      - CYFR_BIND_ADDRESS=172.16.230.2
      - CYFR_LOCAL_INGRESS_ASSERTED=true
    healthcheck:
      test: ["CMD", "wget", "-q", "-O", "/dev/null", "http://127.0.0.1:4000/"]
      interval: 1s
      start_period: 1s
  proxy:
    image: busybox:latest
    init: true
    command: ["sleep", "600"]
    profiles: ["domain"]
    networks: [edge]
networks:
  default: {}
  edge: {}
`, standInEnv, "4000"
}

// startedAtDomain holds what the container of CYFR was started with to a
// home at home.example.com.
func startedAtDomain(t *testing.T, container string) {
	t.Helper()
	out, _ := exec.Command("docker", "inspect", "--format", `{{range .Config.Env}}{{println .}}{{end}}`, container).Output()
	if !strings.Contains(string(out), "CYFR_BROWSER=domain\n") || !strings.Contains(string(out), "CYFR_HOST=home.example.com\n") {
		t.Errorf("cyfr started with\n%s", out)
	}
}

// The proxy trust is .env's alone: with .env stating no hops and the
// command run under an exported CYFR_TRUSTED_PROXY_CIDRS, the real compose
// configuration cyfr would start with trusts no hop and no listed proxy.
func TestRealComposeProxyTrustIsEnvsAlone(t *testing.T) {
	requireCompose(t)
	e, dir := realHome(t)
	writeFile(t, filepath.Join(dir, ".env"), proxiedEnv(t, 0))
	sys := e.docker.(*systemDocker)
	sys.watchdog, sys.environ = []string{exeOrSkip(t), "-access.watchdog"}, func() []string {
		return append(childEnv(), "CYFR_TRUSTED_PROXY_CIDRS=10.0.0.0/8")
	}
	unlock, err := e.Lock("test")
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	h, err := e.Head()
	if err != nil {
		t.Fatal(err)
	}
	content, err := e.flatten(bg, h)
	if err != nil {
		t.Fatal(err)
	}
	c, err := parseConfig(content)
	if err != nil {
		t.Fatal(err)
	}
	b, err := ResolveBoot(BootInput{Process: cyfrEnv(c), Release: true})
	if err != nil {
		t.Fatal(err)
	}
	if want := (Trust{Kind: "hops", Hops: 0}); !reflect.DeepEqual(b.Trust, want) {
		t.Errorf("cyfr would start trusting %+v, not .env's %+v", b.Trust, want)
	}
	if err := e.checkEffective(h, content); err != nil {
		t.Errorf("the configuration is refused: %v", err)
	}
}

// With proxy, real compose flattens the shipped compose file with the
// overlay read from standard input: cyfr publishes the proxy listener's
// port at the head's loopback address alone, beside the loopback
// listener's own publication, binds the listener at the loopback
// listener's address, leaves its trust to .env, and the configuration
// boots as the head.
func TestRealComposeProxyOverlay(t *testing.T) {
	requireCompose(t)
	e, dir := realHome(t)
	writeFile(t, filepath.Join(dir, ".env"), proxiedEnv(t, 1))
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
	var flat struct {
		Services map[string]struct {
			Ports []struct {
				HostIP    string `yaml:"host_ip"`
				Target    int    `yaml:"target"`
				Published string `yaml:"published"`
				Protocol  string `yaml:"protocol"`
			} `yaml:"ports"`
			Environment map[string]string `yaml:"environment"`
		} `yaml:"services"`
	}
	if err := yaml.Unmarshal(content, &flat); err != nil {
		t.Fatal(err)
	}
	cyfr, ok := flat.Services[cyfrService]
	if !ok {
		t.Fatalf("the configuration has no cyfr:\n%s", content)
	}
	if _, ok := flat.Services["caddy"]; ok {
		t.Error("the proxy configuration runs caddy")
	}
	var proxy, loopback int
	for _, p := range cyfr.Ports {
		switch p.Target {
		case 4001:
			proxy++
			if p.HostIP != "127.0.0.2" || p.Published != "4101" || p.Protocol != "tcp" {
				t.Errorf("the proxy listener is published as %+v", p)
			}
		case 4000:
			loopback++
			if p.HostIP != "127.0.0.1" || p.Published != "4000" {
				t.Errorf("the loopback listener is published as %+v", p)
			}
		default:
			t.Errorf("cyfr publishes %+v", p)
		}
	}
	if proxy != 1 || loopback != 1 {
		t.Errorf("cyfr publishes the proxy listener %d times and the loopback listener %d times:\n%v", proxy, loopback, cyfr.Ports)
	}
	if bind := cyfr.Environment["CYFR_BIND_ADDRESS"]; bind == "" || cyfr.Environment["CYFR_PROXY_BIND_ADDRESS"] != bind {
		t.Errorf("the proxy listener binds %q, the loopback listener %q", cyfr.Environment["CYFR_PROXY_BIND_ADDRESS"], bind)
	}
	if cidrs := cyfr.Environment["CYFR_TRUSTED_PROXY_CIDRS"]; cidrs != "" {
		t.Errorf("the proxy listener trusts the stack's CIDRs %q", cidrs)
	}
	if err := e.checkEffective(h, content); err != nil {
		t.Errorf("the proxy configuration does not boot as its head: %v", err)
	}
}
