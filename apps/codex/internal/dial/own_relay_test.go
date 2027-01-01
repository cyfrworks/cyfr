// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package dial

import (
	"strings"
	"testing"

	"github.com/tailscale/tailcat"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"

	"github.com/cyfr/codex/internal/link"
)

// The app goes to each relay of its operator's own that a CYFR takes: what the
// one end writes in a link is nothing the other refuses.
func TestTheAppGoesToARelayOfOnesOwn(t *testing.T) {
	keyText, _, err := link.Mint()
	if err != nil {
		t.Fatal(err)
	}
	for relay, at := range map[string]string{"relay.example.com": "relay.example.com:443", "derp.lan:8443": "derp.lan:8443"} {
		env := map[string]string{link.KeyVar: keyText, link.SecretVar: strings.Repeat("5e", 32), link.SocketVar: "/run/cyfr-link/endpoint.sock", link.PortVar: "4000", link.RelayVar: relay}
		cfg, err := link.ConfigFromEnv(func(name string) string { return env[name] })
		if err != nil {
			t.Fatal(err)
		}
		ci := tailcat.ConnInfo{ServerPublic: tailcat.NodePublic{NodePublic: key.NewNode().Public()}, PresharedKey: cfg.PSK, Region: []*tailcfg.DERPRegion{cfg.Own}}
		l, err := link.ParseLink(link.Link{Port: 4000, Tailcat: ci.Addr()}.String())
		if err != nil {
			t.Fatal(err)
		}
		if relays, err := relaysOf(l); err != nil || len(relays) != 1 || relays[0].at != at {
			t.Errorf("%s: the app goes to %+v, %v", relay, relays, err)
		}
	}
}
