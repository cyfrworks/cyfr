// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package access

import (
	"cmp"
	"context"
	"encoding/json"
	"fmt"
	"strconv"
	"time"

	"github.com/cyfr/codex/internal/link"
	"gopkg.in/yaml.v3"
)

// CyfrService is the stack's service that is CYFR itself.
const CyfrService = "cyfr"

// cyfrService is CyfrService, as the engine names it.
const cyfrService = CyfrService

// readsEnvFile is whether CYFR reads .env itself, through its service's
// env_file.
const readsEnvFile = true

// checkSettings is what .env may not say beside what the head's rules refuse:
// nothing, since CYFR refuses what it does not know itself.
func checkSettings(map[string]string) error { return nil }

// checkTrust is what of a trust in a proxy that .env can state CYFR cannot
// hold to: nothing, since it reads both kinds.
func checkTrust(map[string]string) error { return nil }

// privateAddress is the address the server the tunnel key public names has on
// this computer.
func privateAddress(public link.Public, port int) string { return public.Address(port) }

// bootEnv is what CYFR boots with beside .env's values file: its service's
// environment.
func bootEnv(_ map[string]string, c config) map[string]string { return cyfrEnv(c) }

// overlaid is whether h has a compose file of its own (overlay).
func overlaid(h Head) bool { return h.Browser == BrowserProxy }

// overlay is the compose file read last for h over the configuration c
// (proxyOverlay).
func (e *Engine) overlay(h Head, c config) ([]byte, error) {
	return proxyOverlay(h, cyfrEnv(c)["CYFR_BIND_ADDRESS"])
}

// placeHome is what a start of h writes for CYFR before it starts it:
// nothing, since CYFR reads .env itself.
func (e *Engine) placeHome(context.Context, Head, config) string { return "" }

// proxyOverlay is the compose file, read last, that publishes the proxy
// listener for proxy, the one kind whose proxy is outside the stack. No
// other kind publishes it, so only proxy lets anything outside the stack
// send the proxy listener forwarded headers it trusts.
//
//   - It publishes the proxy listener's port at the head's CYFR_PROXY_PUBLISH,
//     an IPv4 loopback address of this machine.
//   - The listener binds the loopback listener's own address, bind, on
//     the stack's default network: Docker publishes a port at the
//     container's address on that network, and the edge network's,
//     which the listener binds for Caddy and Tailscale, receives nothing
//     published. No other container joins the default network. A stack
//     whose cyfr service names no such address is refused: the
//     publication would reach no listener.
//   - CYFR_TRUSTED_PROXY_CIDRS is .env's alone: the stack's default names
//     Caddy's and Tailscale's addresses, which do not run with proxy, and
//     would stand in for the trust proxy requires .env to state.
func proxyOverlay(h Head, bind string) ([]byte, error) {
	published, err := publishOf(h.Publish, h.Port)
	if err != nil {
		return nil, err
	}
	if bind == "" {
		return nil, fmt.Errorf("access: the stack's %s service names no CYFR_BIND_ADDRESS, the address its proxy listener is published at with proxy, so CYFR cannot be reached through your proxy. Nothing started. Give the %s service the shipped docker-compose.yml's CYFR_BIND_ADDRESS", cyfrService, cyfrService)
	}
	overlay := map[string]any{"services": map[string]any{cyfrService: map[string]any{
		"ports": []map[string]any{{
			"host_ip": published.Address, "published": strconv.Itoa(published.Port),
			"target": "${CYFR_PROXY_PORT:-4001}", "protocol": "tcp",
		}},
		"environment": map[string]string{
			"CYFR_PROXY_BIND_ADDRESS":  bind,
			"CYFR_TRUSTED_PROXY_CIDRS": "${CYFR_TRUSTED_PROXY_CIDRS:-}",
		},
	}}}
	return yaml.Marshal(overlay)
}

// checkPublished holds cyfr's final published ports, whatever file put
// them there, to what b's kind allows, judged by the listener each
// binding reaches: a binding reaches the listener on its target port. The
// loopback listener is every kind's; the proxy listener, the one whose
// forwarded headers are trusted, exists with a browser address alone.
//
//   - With proxy, cyfr publishes exactly two bindings: the loopback
//     listener once on this machine's 127.0.0.1, and the proxy listener
//     once at CYFR_PROXY_PUBLISH. Nothing else, and neither is missing.
//     Its two listeners bind one address (proxyOverlay), so they cannot
//     share a port; if they did, no binding could be told apart, and it
//     is refused.
//   - With tailnet and domain, no binding reaches the proxy listener alone.
//     Where the two listeners share a port number at different addresses,
//     which the boot allows, the configuration cannot tell which a binding
//     of that port reaches (Docker publishes at the address of the
//     container's gateway network, which the flattened file does not
//     settle): such a binding stands.
//   - With none there is no proxy listener, and every binding stands.
//
// A cyfr service in the host's network is refused whatever the kind:
// there Docker publishes nothing and every listener is on the host's own
// addresses, so no publication holds.
func checkPublished(c config, b Boot) error {
	if mode := c.Services[cyfrService].NetworkMode; mode == "host" {
		return fmt.Errorf("access: the stack's cyfr service runs in the host's network (network_mode: host), where Docker publishes no port and CYFR's listeners are on the host's own addresses, so neither is held to its publication. Nothing started. Remove network_mode from the cyfr service")
	}
	refused := func(p publication, why string) error {
		return fmt.Errorf("access: the stack's configuration publishes cyfr's port %s, and %s. Nothing started. Remove that publication from the compose file that adds it", p, why)
	}
	loopback := func(p publication) bool { return p.Target == b.Loopback.Port }
	proxy := func(p publication) bool { return b.Proxy != nil && p.Target == b.Proxy.Port }
	tcp := func(p publication) bool { return cmp.Or(p.Protocol, "tcp") == "tcp" }
	ports := c.Services[cyfrService].Ports
	if b.Published == nil {
		for _, p := range ports {
			if proxy(p) && !loopback(p) && tcp(p) {
				return refused(p, "the proxy listener, whose forwarded headers are trusted, is published only with CYFR_BROWSER=proxy, at CYFR_PROXY_PUBLISH")
			}
		}
		return nil
	}
	if b.Proxy.Port == b.Loopback.Port {
		return fmt.Errorf("access: cyfr's loopback listener and proxy listener both take port %d, so no publication of that port can be told to reach the one and not the other. Nothing started. Give CYFR_PORT and CYFR_PROXY_PORT different ports", b.Loopback.Port)
	}
	only := "with proxy cyfr publishes its loopback listener once on 127.0.0.1 and its proxy listener once at CYFR_PROXY_PUBLISH, " + b.Published.Address + ":" + strconv.Itoa(b.Published.Port) + ", and nothing else"
	var loopbacks, proxies int
	for _, p := range ports {
		switch {
		case !tcp(p):
			return refused(p, only)
		case loopback(p) && p.HostIP == "127.0.0.1" && loopbacks == 0:
			loopbacks++
		case proxy(p) && p.HostIP == b.Published.Address && p.Published == strconv.Itoa(b.Published.Port) && proxies == 0:
			proxies++
		default:
			return refused(p, only)
		}
	}
	switch {
	case loopbacks == 0:
		return fmt.Errorf("access: the stack's configuration does not publish cyfr's loopback listener on this machine's 127.0.0.1, which %s. Nothing started", only)
	case proxies == 0:
		return fmt.Errorf("access: the stack's configuration does not publish cyfr's proxy listener at CYFR_PROXY_PUBLISH, %s:%d, so your proxy cannot reach it. Nothing started", b.Published.Address, b.Published.Port)
	}
	return nil
}

// proxyPort is the port cyfr's proxy listener takes in c.
func proxyPort(c config) int {
	if n, err := strconv.Atoi(cyfrEnv(c)["CYFR_PROXY_PORT"]); err == nil && n > 0 {
		return n
	}
	return 4001
}

// waitHealthy waits for the cyfr container's Docker health to read
// healthy, within limit, answering why it did not, or "".
func (e *Engine) waitHealthy(ctx context.Context, limit time.Duration) string {
	end := e.now().Add(limit)
	last := "it was not found"
	for {
		cs, err := e.observe(ctx)
		if err != nil {
			last = err.Error()
		} else if name, ok := containerOf(cs, cyfrService); ok {
			res, err := e.docker.Run(ctx, Call{Args: []string{"inspect", "--format", "{{json .State}}", name}, Deadline: probeDeadline})
			var st struct {
				Status   string
				ExitCode int
				Health   *struct{ Status string }
			}
			switch {
			case err != nil:
				last = fmt.Sprintf("docker inspect failed (%v)", err)
			case json.Unmarshal(res.Stdout, &st) != nil:
				last = "docker inspect answered what is not its JSON"
			case st.Status == "exited" || st.Status == "dead":
				return fmt.Sprintf("cyfr exited with status %d before it was healthy", st.ExitCode)
			case st.Health == nil:
				last = "cyfr has no health check"
			case st.Health.Status == "healthy":
				return ""
			case st.Health.Status == "unhealthy":
				return "cyfr's health check failed"
			default:
				last = "its health is " + st.Health.Status
			}
		}
		if !e.now().Before(end) {
			return fmt.Sprintf("cyfr was not healthy within %s (%s)", limit, last)
		}
		if err := e.sleep(ctx, ReadsApart); err != nil {
			return err.Error()
		}
	}
}

// servedBy is Serve's configuration while it is open over the configuration
// c: it forwards to CYFR's proxy listener.
func servedBy(c config) string { return serveOpen(proxyPort(c)) }

func serveOpen(proxyPort int) string {
	return `{"TCP":{"443":{"HTTPS":true}},"Web":{"${TS_CERT_DOMAIN}:443":{"Handlers":{"/":{"Proxy":"http://cyfr:` + strconv.Itoa(proxyPort) + `"}}}}}`
}

// publishedHome is what more is read of a published container: nothing, since a
// server's address on this computer names it by its tunnel key.
const publishedHome = ""

// HomeNamed is the home .env's values name where an address on this computer
// does not: none.
func HomeNamed(map[string]string) (string, error) { return "", nil }
