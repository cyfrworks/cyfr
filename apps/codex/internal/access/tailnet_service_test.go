// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"strings"
	"testing"

	"gopkg.in/yaml.v3"

	"github.com/cyfr/codex/internal/repotest"
)

// The stack's Tailscale serves CYFR's socket to the tailnet and is nobody's way
// into it: none of what its image takes to listen on its container's own network,
// which every program of this computer can reach, is set, and no port is
// published.
func TestTheTailnetServiceIsNoProxy(t *testing.T) {
	var stack struct {
		Services map[string]struct {
			Environment []string
			Command     any
			Ports       []any
		}
	}
	if err := yaml.Unmarshal(repotest.Stack(t), &stack); err != nil {
		t.Fatal(err)
	}
	tailscale, ok := stack.Services["tailscale"]
	if !ok || len(tailscale.Environment) == 0 {
		t.Fatal("the stack has no tailscale service with an environment")
	}
	if tailscale.Command != nil || tailscale.Ports != nil {
		t.Errorf("tailscale is given the command %v and the ports %v", tailscale.Command, tailscale.Ports)
	}
	for _, set := range tailscale.Environment {
		name, _, _ := strings.Cut(set, "=")
		switch name {
		case "TS_SOCKS5_SERVER", "TS_OUTBOUND_HTTP_PROXY_LISTEN", "TS_TAILSCALED_EXTRA_ARGS", "TS_LOCAL_ADDR_PORT", "TS_HEALTHCHECK_ADDR_PORT", "TS_DEBUG_ADDR_PORT", "TS_ENABLE_HEALTH_CHECK", "TS_ENABLE_METRICS":
			t.Errorf("tailscale listens on its container's network: %s", set)
		}
	}
}
