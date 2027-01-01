// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package dial

import (
	"context"
	"fmt"
	"net/netip"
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
	public := func(context.Context, string, string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("10.0.0.7"), netip.MustParseAddr("192.0.2.7")}, nil
	}
	for relay, want := range map[string]string{
		"relay.example.com":      "relay.example.com 443 192.0.2.7",
		"derp.lan:8443@10.0.0.5": "derp.lan 8443 10.0.0.5",
		"derp.lan@fd00::5":       "derp.lan 443 fd00::5",
	} {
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
		relays, err := relaysOf(l)
		if err != nil || len(relays) != 1 {
			t.Errorf("%s: the app goes to %+v, %v", relay, relays, err)
			continue
		}
		at, err := (&Dialer{lookup: public}).find(t.Context(), relays[0])
		if err != nil || len(at) != 1 || fmt.Sprint(relays[0].name, " ", relays[0].port, " ", at[0]) != want {
			t.Errorf("%s: the app goes to %s on port %d at %v (%v), want %s", relay, relays[0].name, relays[0].port, at, err, want)
		}
	}
}
