// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix && !cyfr_v2

package access

import (
	"crypto/rand"
	"encoding/hex"
	"io"
	"maps"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"gopkg.in/yaml.v3"
)

// requireCompose skips t, naming why, where `docker compose version`
// fails: t asks real Docker Compose. The macOS runner has no Docker;
// codex-ci.yml's Linux job has it and requires every test that calls
// this to pass.
func requireCompose(t *testing.T) {
	t.Helper()
	if out, err := exec.Command("docker", "compose", "version").CombinedOutput(); err != nil {
		t.Skipf("needs real Docker Compose, and `docker compose version` failed: %v\n%s", err, out)
	}
}

// realHome is a home with the shipped compose file and .env.example's
// .env, its engine on the real docker.
func realHome(t *testing.T) (*Engine, string) {
	t.Helper()
	dir := filepath.Join(t.TempDir(), "home")
	os.Mkdir(dir, 0o755)
	writeFile(t, filepath.Join(dir, "docker-compose.yml"), repoFile(t, "docker-compose.yml"))
	writeFile(t, filepath.Join(dir, ".env"), withLink(repoFile(t, ".env.example")))
	e, err := Open(dir, nil)
	if err != nil {
		t.Fatal(err)
	}
	return e, dir
}

// The positive case against real compose: access settings reaching cyfr only
// through env_file: .env pass, sources and effective values alike.
func TestRealComposeCheckStackAcceptsAccessKeysThroughEnvFile(t *testing.T) {
	requireCompose(t)
	e, _ := realHome(t)
	if err := e.CheckStack(bg); err != nil {
		t.Fatalf("the shipped stack is refused: %v", err)
	}
}

// The negative case: an override that sets CYFR_HOST in cyfr's
// environment, to the very value .env holds, is refused naming the
// override. Compose's flattened configuration is the same with and
// without it, so only the sources show it.
func TestRealComposeCheckStackRefusesAnOverrideSettingAHeadKey(t *testing.T) {
	requireCompose(t)
	e, dir := realHome(t)
	h, err := e.Head()
	if err != nil {
		t.Fatal(err)
	}
	without, err := e.flatten(bg, h)
	if err != nil {
		t.Fatal(err)
	}
	writeFile(t, filepath.Join(dir, "docker-compose.override.yml"), []byte("services:\n  cyfr:\n    environment:\n      - CYFR_HOST=localhost\n"))
	with, err := e.flatten(bg, h)
	if err != nil {
		t.Fatal(err)
	}
	a, _ := parseConfig(without)
	b, _ := parseConfig(with)
	if ea, eb := cyfrEnv(a), cyfrEnv(b); ea["CYFR_HOST"] != "localhost" || eb["CYFR_HOST"] != "localhost" {
		t.Fatalf("compose flattens CYFR_HOST as %q and %q", ea["CYFR_HOST"], eb["CYFR_HOST"])
	}
	if err := e.checkEffective(h, with); err != nil {
		t.Fatalf("the flattened values alone are refused: %v", err)
	}
	err = e.CheckStack(bg)
	var r *Refusal
	if !asRefusal(err, &r) || r.Code != "compose_override_refused" || r.Message() != overrideSets("docker-compose.override.yml", "cyfr", "CYFR_HOST") {
		t.Fatalf("CheckStack answered %v", err)
	}
}

// Provenance reads names, not values, against what real compose makes
// of them: a name written with `$` in a service's environment is refused
// as written, compose_override_refused naming the file, the service and
// the name, whatever compose resolves it to (CYFR_HOST through .env's own
// nested interpolation, or a literal name compose leaves alone); a value
// is not read, and a key outside the access settings whose value
// interpolates a variable set nowhere passes, as compose takes it. A
// mapping compose refuses is never started.
func TestRealComposeProvenanceReadsNamesNotValues(t *testing.T) {
	requireCompose(t)
	home := func(t *testing.T, env, override string) *Engine {
		t.Helper()
		dir := t.TempDir()
		writeFile(t, filepath.Join(dir, ".env"), []byte("CYFR_BROWSER=none\nCYFR_HOST=localhost\nCYFR_PORT=4000\n"+linkLine+env))
		writeFile(t, filepath.Join(dir, "compose.yml"), []byte("services:\n  cyfr:\n    image: busybox:latest\n    env_file: .env\n"))
		writeFile(t, filepath.Join(dir, "compose.override.yml"), []byte(override))
		e, err := Open(dir, nil)
		if err != nil {
			t.Fatal(err)
		}
		return e
	}
	flattened := func(t *testing.T, e *Engine) (map[string]string, error) {
		t.Helper()
		h, err := e.Head()
		if err != nil {
			t.Fatal(err)
		}
		content, err := e.flatten(bg, h)
		if err != nil {
			return nil, err
		}
		c, err := parseConfig(content)
		if err != nil {
			t.Fatal(err)
		}
		return cyfrEnv(c), nil
	}
	// The verdict is held whole as the check gives it, before the
	// boundary's redaction pass, which blanks a .env value wherever it
	// appears in the name (HOST, PART's value, in ${HOSTKEY}); past the
	// boundary the code and the payload's keys are the same.
	refused := func(t *testing.T, e *Engine, key string) {
		t.Helper()
		want := map[string]string{"file": "compose.override.yml", "service": "cyfr", "key": key, "why": "interpolated"}
		var r *Refusal
		if err := e.checkStack(bg); !asRefusal(err, &r) || r.Code != "compose_override_refused" || !mapsEqual(r.Payload, want) || r.Message() != overrideNames("compose.override.yml", "cyfr", key) {
			t.Fatalf("the stack's check answered %v, want compose_override_refused %v", err, want)
		}
		var past *Refusal
		if err := e.CheckStack(bg); !asRefusal(err, &past) || past.Code != r.Code || !slices.Equal(slices.Sorted(maps.Keys(past.Payload)), slices.Sorted(maps.Keys(want))) {
			t.Fatalf("CheckStack answered %v, want compose_override_refused with %v's keys", err, want)
		}
	}

	t.Run("nested interpolation", func(t *testing.T) {
		e := home(t, "PART=HOST\nHOSTKEY=CYFR_${PART}\n", "services:\n  cyfr:\n    environment:\n      - ${HOSTKEY}=localhost\n")
		env, err := flattened(t, e)
		if err != nil || env["HOSTKEY"] != "CYFR_HOST" || env["CYFR_HOST"] != "localhost" {
			t.Fatalf("compose resolves HOSTKEY=%q, CYFR_HOST=%q: %v", env["HOSTKEY"], env["CYFR_HOST"], err)
		}
		refused(t, e, "${HOSTKEY}")
	})
	t.Run("literal mapping key", func(t *testing.T) {
		e := home(t, "HOSTKEY=CYFR_HOST\n", "services:\n  cyfr:\n    environment:\n      ${HOSTKEY}: localhost\n")
		// compose keeps the name as written, writing its `$` as `$$`.
		env, err := flattened(t, e)
		if err != nil || env["$${HOSTKEY}"] != "localhost" {
			t.Fatalf("compose flattens %v: %v", env, err)
		}
		refused(t, e, "${HOSTKEY}")
	})
	t.Run("dotenv escape", func(t *testing.T) {
		e := home(t, "HOSTKEY=\"CYFR_\\u0048OST\"\n", "services:\n  cyfr:\n    environment:\n      - ${HOSTKEY}=localhost\n")
		if _, err := flattened(t, e); err != nil {
			t.Fatalf("compose refuses the stack: %v", err)
		}
		refused(t, e, "${HOSTKEY}")
	})
	t.Run("unset value", func(t *testing.T) {
		t.Setenv("ACCESS_PROVENANCE_UNSET", "")
		os.Unsetenv("ACCESS_PROVENANCE_UNSET")
		e := home(t, "", "services:\n  cyfr:\n    environment:\n      - SOME_SETTING=${ACCESS_PROVENANCE_UNSET}\n")
		if env, err := flattened(t, e); err != nil || env["SOME_SETTING"] != "" {
			t.Fatalf("compose flattens SOME_SETTING=%q: %v", env["SOME_SETTING"], err)
		}
		if err := e.CheckStack(bg); err != nil {
			t.Fatalf("a key outside the access settings with a value compose leaves empty is refused: %v", err)
		}
	})
	for name, override := range map[string]string{
		"numeric service":         "services:\n  123:\n    image: busybox:latest\n  cyfr:\n    environment:\n      CYFR_HOST: localhost\n",
		"numeric environment key": "services:\n  cyfr:\n    environment:\n      123: value\n      CYFR_HOST: localhost\n",
	} {
		t.Run(name, func(t *testing.T) {
			e := home(t, "", override)
			if _, err := flattened(t, e); err == nil {
				if err := e.CheckStack(bg); refusalCode(err) != "compose_override_refused" {
					t.Fatalf("compose takes the mapping, and CheckStack answered %v", err)
				}
			}
			if err := e.CheckStack(bg); err == nil {
				t.Fatal("CheckStack passes a stack that assigns CYFR_HOST in cyfr's environment")
			}
		})
	}
}

// boxProject is a project directory named uniquely, so its compose
// project collides with no one else's on a shared host.
func boxProject(t *testing.T, compose, env string) (string, string) {
	t.Helper()
	b := make([]byte, 6)
	rand.Read(b)
	name := "reachs1" + hex.EncodeToString(b)
	dir := filepath.Join(t.TempDir(), name)
	os.Mkdir(dir, 0o755)
	writeFile(t, filepath.Join(dir, "compose.yml"), []byte(compose))
	writeFile(t, filepath.Join(dir, ".env"), []byte(env))
	t.Cleanup(func() {
		out, _ := exec.Command("docker", "ps", "-aq", "--filter", "label=com.docker.compose.project="+name).Output()
		if ids := strings.Fields(string(out)); len(ids) > 0 {
			exec.Command("docker", append([]string{"rm", "-f"}, ids...)...).Run()
		}
		out, _ = exec.Command("docker", "network", "ls", "-q", "--filter", "label=com.docker.compose.project="+name).Output()
		if ids := strings.Fields(string(out)); len(ids) > 0 {
			exec.Command("docker", append([]string{"network", "rm"}, ids...)...).Run()
		}
	})
	return dir, name
}

// The proxy trust is .env's alone: with .env stating no hops and the
// command run under an exported CYFR_TRUSTED_PROXY_CIDRS, the real compose
// configuration cyfr would start with trusts no hop and no listed proxy.
func TestRealComposeProxyTrustIsEnvsAlone(t *testing.T) {
	requireCompose(t)
	e, dir := realHome(t)
	env := strings.Replace(strings.Replace(string(withLink(repoFile(t, ".env.example"))), "CYFR_BROWSER=none\n", "CYFR_BROWSER=proxy\n", 1), "CYFR_HOST=localhost\n", "CYFR_HOST=cyfr.example.com\n", 1)
	env += "CYFR_PUBLIC_URL=https://cyfr.example.com\nCYFR_PROXY_PUBLISH=127.0.0.2:4101\nCYFR_TRUSTED_PROXY_HOPS=0\n"
	writeFile(t, filepath.Join(dir, ".env"), []byte(env))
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
	env := strings.Replace(strings.Replace(string(withLink(repoFile(t, ".env.example"))), "CYFR_BROWSER=none\n", "CYFR_BROWSER=proxy\n", 1), "CYFR_HOST=localhost\n", "CYFR_HOST=cyfr.example.com\n", 1)
	env += "CYFR_PUBLIC_URL=https://cyfr.example.com\nCYFR_PROXY_PUBLISH=127.0.0.2:4101\nCYFR_TRUSTED_PROXY_HOPS=1\n"
	writeFile(t, filepath.Join(dir, ".env"), []byte(env))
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

// Compose merges the files' published ports into one entry per host
// address, published port, target and protocol: the shipped loopback
// binding repeated, identical, in an override file is one binding in the
// configuration cyfr starts with, and a proxy head over it is accepted.
func TestRealComposeRepeatedBindingIsOneEntry(t *testing.T) {
	requireCompose(t)
	e, dir := realHome(t)
	env := strings.Replace(strings.Replace(string(withLink(repoFile(t, ".env.example"))), "CYFR_BROWSER=none\n", "CYFR_BROWSER=proxy\n", 1), "CYFR_HOST=localhost\n", "CYFR_HOST=cyfr.example.com\n", 1)
	env += "CYFR_PUBLIC_URL=https://cyfr.example.com\nCYFR_PROXY_PUBLISH=127.0.0.2:4101\nCYFR_TRUSTED_PROXY_HOPS=1\n"
	writeFile(t, filepath.Join(dir, ".env"), []byte(env))
	writeFile(t, filepath.Join(dir, "docker-compose.override.yml"), []byte("services:\n  cyfr:\n    ports:\n      - \"127.0.0.1:${CYFR_PORT:-4000}:${CYFR_PORT:-4000}\"\n"))
	sys := e.docker.(*systemDocker)
	sys.watchdog, sys.environ = []string{exeOrSkip(t), "-access.watchdog"}, func() []string { return childEnv() }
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
	var loopback int
	for _, p := range c.Services[cyfrService].Ports {
		if p.Target == 4000 {
			loopback++
		}
	}
	if loopback != 1 {
		t.Errorf("the repeated binding is %d entries in compose's configuration: %v", loopback, c.Services[cyfrService].Ports)
	}
	if err := e.checkEffective(h, content); err != nil {
		t.Errorf("the configuration is refused: %v", err)
	}
}

// A profile of the stack's own, one no kind selects, is read from
// compose itself, every service's whichever selection runs it; a head
// that names it beside its kind's materializes a configuration holding
// that profile's service, checked against .env's head, while a head
// naming another kind's profile is still refused.
func TestRealComposeSelectsTheStacksOwnProfiles(t *testing.T) {
	requireCompose(t)
	dir := filepath.Join(t.TempDir(), "home")
	os.Mkdir(dir, 0o755)
	writeFile(t, filepath.Join(dir, "compose.yml"), []byte("services:\n  cyfr:\n    image: busybox:latest\n    env_file: .env\n"+
		"  builds:\n    image: busybox:latest\n    profiles: [\"builds\"]\n  proxy:\n    image: busybox:latest\n    profiles: [\"domain\"]\n"))
	writeFile(t, filepath.Join(dir, ".env"), []byte("CYFR_BROWSER=none\nCYFR_HOST=localhost\nCYFR_PORT=4000\n"+linkLine))
	e, err := Open(dir, nil)
	if err != nil {
		t.Fatal(err)
	}
	sys := e.docker.(*systemDocker)
	sys.watchdog, sys.environ = []string{exeOrSkip(t), "-access.watchdog"}, func() []string { return childEnv() }
	unlock, err := e.Lock("test")
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	declared, err := e.DeclaredProfiles(bg)
	if slices.Sort(declared); err != nil || !slices.Equal(declared, []string{"builds", "domain"}) {
		t.Fatalf("DeclaredProfiles answered %v, %v", declared, err)
	}
	h, err := e.Head()
	if err != nil {
		t.Fatal(err)
	}
	own := h
	own.Profiles = append(slices.Clone(h.Profiles), "builds")
	args, err := e.ComposeArgs(bg, own, "config", "--services")
	if err != nil {
		t.Fatalf("a head naming the stack's own profile is refused: %v", err)
	}
	cmd := exec.Command("docker", args...)
	cmd.Dir, cmd.Env = dir, childEnv()
	out, err := cmd.Output()
	services := strings.Fields(string(out))
	if slices.Sort(services); err != nil || !slices.Equal(services, []string{"builds", "cyfr"}) {
		t.Fatalf("the configuration under the stack's own profile runs %v (%v)", services, err)
	}
	other := h
	other.Profiles = []string{"domain"}
	if _, err := e.ComposeArgs(bg, other, "ps"); err == nil || !strings.Contains(err.Error(), "starts cyfr reached as") {
		t.Fatalf("a head of none naming the domain profile answered %v", err)
	}
}

// The lock stays held while a real `docker compose` call runs, and
// after the command that started it is killed, as flock -n from outside
// shows, until the call ends.
func TestRealComposeCallHoldsTheLock(t *testing.T) {
	requireCompose(t)
	requireDocker(t)
	dir, name := boxProject(t, "services:\n  box:\n    image: busybox:latest\n    network_mode: none\n", "")
	ready := filepath.Join(t.TempDir(), "ready")
	cmd := exec.Command(exeOrSkip(t), "-access.holder", dir, ready, "docker",
		"compose", "-p", name, "-f", "compose.yml", "--project-directory", ".", "run", "--rm", "--no-deps", "box", "sleep", "6")
	cmd.Env = childEnv()
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { cmd.Process.Kill(); cmd.Wait() })
	waitFor(t, 60*time.Second, "the compose call's container", func() bool {
		out, _ := exec.Command("docker", "ps", "-q", "--filter", "label=com.docker.compose.project="+name).Output()
		return len(strings.TrimSpace(string(out))) > 0
	})
	if !heldFromOutside(t, dir) {
		t.Fatal("the lock is free while its holder's compose call runs")
	}
	cmd.Process.Kill()
	cmd.Wait()
	if !heldFromOutside(t, dir) {
		t.Fatal("the lock went with its holder while the compose call ran")
	}
	waitFor(t, 60*time.Second, "the lock to free once the compose call ended", func() bool { return !heldFromOutside(t, dir) })
}

// A stack shaped like the product's, on busybox: the one start path runs
// real compose on the materialized file, its explicit selection and
// cyfr's Docker health; a switch then starts the domain profile's proxy;
// a full stop removes every project container, including an orphan, and
// keeps the networks unchanged; a start serves the published port again.
func TestRealComposeRunsTheMaterializedConfiguration(t *testing.T) {
	requireCompose(t)
	requireDocker(t)
	compose := `services:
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
`
	dir, name := boxProject(t, compose, "CYFR_BROWSER=none\nCYFR_HOST=localhost\nCYFR_PORT=4000\n"+linkLine)
	e, err := Open(dir, nil)
	if err != nil {
		t.Fatal(err)
	}
	sys := e.docker.(*systemDocker)
	sys.watchdog, sys.environ = []string{exeOrSkip(t), "-access.watchdog"}, func() []string { return childEnv() }
	unlock, err := e.Lock("test")
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	if rc, err := e.Start(bg, "up"); err != nil || rc.Outcome != "ok" {
		t.Fatalf("start answered %+v, %v", rc, err)
	}
	services := func() []string {
		cs, err := e.observe(bg)
		if err != nil {
			t.Fatal(err)
		}
		var out []string
		for _, c := range cs {
			if running(c.State) {
				out = append(out, c.Service)
			}
		}
		slices.Sort(out)
		return out
	}
	if got := services(); !slices.Equal(got, []string{"cyfr"}) {
		t.Errorf("running %v", got)
	}
	p, err := e.Preview(bg, Target{Browser: BrowserDomain, Domain: "home.example.com"}, "")
	if err != nil {
		t.Fatal(err)
	}
	if rc, err := e.Switch(bg, SwitchRequest{ID: id(1), Target: Target{Browser: BrowserDomain, Domain: "home.example.com"}, OldDigest: p.OldDigest, NewDigest: p.NewDigest}); err != nil || rc.Outcome != "ok" {
		t.Fatalf("switch answered %+v, %v", rc, err)
	}
	if got := services(); !slices.Equal(got, []string{"cyfr", "proxy"}) {
		t.Errorf("running %v after the switch", got)
	}
	out, _ := exec.Command("docker", "inspect", "--format", `{{range .Config.Env}}{{println .}}{{end}}`, name+"-cyfr-1").Output()
	if !strings.Contains(string(out), "CYFR_BROWSER=domain\n") || !strings.Contains(string(out), "CYFR_HOST=home.example.com\n") {
		t.Errorf("cyfr started with\n%s", out)
	}
	networks := func() []string {
		t.Helper()
		out, err := exec.Command("docker", "network", "ls", "--no-trunc", "--filter", "label=com.docker.compose.project="+name, "--format", "{{.Name}} {{.ID}}").CombinedOutput()
		if err != nil {
			t.Fatalf("list project networks: %v\n%s", err, out)
		}
		rows := strings.Split(strings.TrimSpace(string(out)), "\n")
		slices.Sort(rows)
		return rows
	}
	before := networks()
	if len(before) != 2 {
		t.Fatalf("project networks are %v, want two", before)
	}
	published := func() {
		t.Helper()
		out, err := exec.Command("docker", "port", name+"-cyfr-1", "4000/tcp").CombinedOutput()
		if err != nil {
			t.Fatalf("read published port: %v\n%s", err, out)
		}
		client := &http.Client{Timeout: time.Second}
		response, err := client.Get("http://" + strings.TrimSpace(string(out)) + "/")
		if err != nil {
			t.Fatalf("published port: %v", err)
		}
		defer response.Body.Close()
		body, err := io.ReadAll(response.Body)
		if err != nil || response.StatusCode != http.StatusOK || string(body) != "ready\n" {
			t.Fatalf("published port answered %d %q, %v", response.StatusCode, body, err)
		}
	}
	published()
	if out, err := exec.Command("docker", "run", "-d", "--label", labelProject+"="+name, "--label", labelService+"=old-proxy", "busybox:latest", "sleep", "600").CombinedOutput(); err != nil {
		t.Fatalf("start project orphan: %v\n%s", err, out)
	}
	if rc, err := e.Stop(bg, "down", true); err != nil || rc.Outcome != "ok" {
		t.Fatalf("stop answered %+v, %v", rc, err)
	}
	if got := services(); len(got) != 0 {
		t.Errorf("running %v after the stop", got)
	}
	if cs, err := e.observe(bg); err != nil || len(cs) != 0 {
		t.Errorf("project containers after the stop: %v, %v", cs, err)
	}
	if after := networks(); !slices.Equal(before, after) {
		t.Errorf("stop changed project networks: before %v, after %v", before, after)
	}
	if left, _ := filepath.Glob(filepath.Join(dir, stateDir, resolvedGlob)); len(left) != 0 {
		t.Errorf("materialized files are left: %v", left)
	}
	if rc, err := e.Start(bg, "up"); err != nil || rc.Outcome != "ok" {
		t.Fatalf("restart answered %+v, %v", rc, err)
	}
	published()
}

// Compose's own diagnostics quote .env's text: a malformed line holding a
// database credential, or a secret interpolated into a value compose
// cannot convert. CheckStack reports what failed, by file and line or by
// configuration path, never that text: a .env line compose cannot read is
// refused by its number before compose is asked.
func TestRealComposeDiagnosticsCarryNoEnvValue(t *testing.T) {
	requireCompose(t)
	const secret = "sentinel-secret-from-env"
	for name, c := range map[string]struct{ env, override, says string }{
		"unterminated quote": {env: "DATABASE_URL=\"postgres://alice:" + secret + "@localhost/db\n", says: "Line {line} of `.env` does not read as Docker Compose reads it"},
		"no separator":       {env: "DATABASE_URL postgres://alice:" + secret + "@localhost/db\n", says: "Line {line} of `.env` does not read as Docker Compose reads it"},
		"bad name":           {env: "BROKEN! " + secret + " =value\n", says: "Line {line} of `.env` does not read as Docker Compose reads it"},
		"conversion":         {env: "CYFR_LIMIT=" + secret + "\n", override: "services:\n  cyfr:\n    deploy:\n      resources:\n        limits:\n          cpus: ${CYFR_LIMIT}\n", says: "it refused the value of services[cyfr].deploy.resources.limits.cpus"},
	} {
		t.Run(name, func(t *testing.T) {
			e, dir := realHome(t)
			data, _ := os.ReadFile(filepath.Join(dir, ".env"))
			writeFile(t, filepath.Join(dir, ".env"), append(data, []byte(c.env)...))
			// The malformed line is the first after the template's own.
			says := strings.Replace(c.says, "{line}", strconv.Itoa(strings.Count(string(data), "\n")+1), 1)
			if c.override != "" {
				writeFile(t, filepath.Join(dir, "docker-compose.override.yml"), []byte(c.override))
			}
			err := e.CheckStack(bg)
			if err == nil {
				t.Fatal("the stack was accepted")
			}
			said := err.Error()
			if r, ok := err.(*Refusal); ok {
				said = r.Message()
			}
			if strings.Contains(err.Error(), secret) || !strings.Contains(said, says) {
				t.Errorf("CheckStack's error reads %v (%s)", err, said)
			}
		})
	}
}
