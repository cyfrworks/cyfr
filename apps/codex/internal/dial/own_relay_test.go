// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package dial

import (
	"context"
	"encoding/json"
	"fmt"
	"net/netip"
	"testing"

	"github.com/tailscale/tailcat"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"

	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/repotest"
)

// The app goes to each relay of its operator's own that a CYFR takes, at each
// address there is a rule for, and a CYFR takes none that the app refuses.
func TestTheAppGoesToARelayOfOnesOwn(t *testing.T) {
	keyText, err := link.Mint()
	if err != nil {
		t.Fatal(err)
	}
	_, psk, err := link.ParseKey(keyText)
	if err != nil {
		t.Fatal(err)
	}
	// goes is where the app goes by the link of a CYFR on relay.
	goes := func(relay link.OwnRelay) (string, error) {
		ci := tailcat.ConnInfo{ServerPublic: tailcat.NodePublic{NodePublic: key.NewNode().Public()}, PresharedKey: tailcat.PresharedKey(psk), Region: []*tailcfg.DERPRegion{relay.Region()}}
		l, err := link.ParseLink(link.Link{Port: 4000, Tailcat: ci.Addr(), Home: link.HomeKey{7}}.String())
		if err != nil {
			t.Fatal(err)
		}
		relays, err := relaysOf(l)
		if err != nil {
			return "", err
		}
		lookup := func(context.Context, string, string) ([]netip.Addr, error) {
			return addresses("10.0.0.7", "192.0.2.7"), nil
		}
		at, err := (&Dialer{lookup: lookup}).find(t.Context(), relays[0])
		return fmt.Sprint(relays[0].name, " ", relays[0].port, " ", at), err
	}
	for text, want := range map[string]string{
		"relay.example.com":      "relay.example.com 443 [192.0.2.7]",
		"derp.lan:8443@10.0.0.5": "derp.lan 8443 [10.0.0.5]",
		"derp.lan@fd00::5":       "derp.lan 443 [fd00::5]",
	} {
		relay, ok := link.ParseRelay(text)
		if at, err := goes(relay); !ok || err != nil || at != want {
			t.Errorf("%s: the app goes to %s (%v), want %s", text, at, err, want)
		}
	}
	var vectors struct{ Addresses []struct{ Address string } }
	if err := json.Unmarshal(repotest.Vector(t, "egress_blocks.json"), &vectors); err != nil {
		t.Fatal(err)
	}
	taken := 0
	for _, row := range vectors.Addresses {
		at := netip.MustParseAddr(row.Address)
		_, takes := link.ParseRelay("derp.lan@" + at.String())
		if _, err := goes(link.OwnRelay{Host: "derp.lan", Port: 443, At: at}); takes != (err == nil) {
			t.Errorf("at %s a CYFR takes a relay: %v, and the app answers %v", at, takes, err)
		}
		if takes {
			taken++
		}
	}
	if taken == 0 || taken == len(vectors.Addresses) {
		t.Errorf("%d of %d are taken", taken, len(vectors.Addresses))
	}
}
