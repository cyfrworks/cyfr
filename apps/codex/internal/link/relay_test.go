// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/tailscale/tailcat"
)

// A relay of the operator's own is a name, with a port where that is not 443.
func TestParseRelay(t *testing.T) {
	for text, want := range map[string]string{
		"relay.example.com":      "relay.example.com",
		"relay.example.com:443":  "relay.example.com",
		"relay.example.com:8443": "relay.example.com:8443",
		"derp.lan":               "derp.lan",
		"derp.lan@10.0.0.5":      "derp.lan@10.0.0.5",
		"derp.lan:443@fd00::5":   "derp.lan@fd00::5",
		"derp.lan:8443@10.0.0.5": "derp.lan:8443@10.0.0.5",
		"derp.lan@":              "", "derp.lan@127.0.0.1": "", "derp.lan@169.254.169.254": "", "derp.lan@fe80::1": "", "derp.lan@fe80::1%eth0": "", "derp.lan@::ffff:10.0.0.5": "",
		"derp.lan@10.0.0.5:443": "", "derp.lan@other.lan": "", "10.0.0.5@10.0.0.5": "", "@10.0.0.5": "", "derp.lan@0.0.0.0": "", "derp.lan@224.0.0.1": "", "derp.lan@10.0.0.5@10.0.0.6": "",
		"": "", "relay": "", "localhost": "", "relay.localhost": "", "Relay.example.com": "",
		"192.0.2.7": "", "192.0.2.7:443": "", "[2001:db8::7]:443": "", "https://relay.example.com": "", "relay.example.com/derp": "",
		"relay.example.com:": "", "relay.example.com:0": "", "relay.example.com:0443": "", "relay.example.com:65536": "", "-a.example.com": "",
		strings.Repeat("a.", 126) + "ab": "",
	} {
		relay, ok := ParseRelay(text)
		if ok != (want != "") || ok && relay.String() != want {
			t.Errorf("%q is read as %q, %v; want %q", text, relay, ok, want)
		}
	}
}

// The setting is no secret and is not required. What is no relay starts nothing.
func TestTheServiceTakesARelayOfItsOperators(t *testing.T) {
	keyText, _, err := Mint()
	if err != nil {
		t.Fatal(err)
	}
	good := map[string]string{KeyVar: keyText, SecretVar: strings.Repeat("ab", 32), SocketVar: "/run/cyfr-link/endpoint.sock", PortVar: "4000"}
	c, err := ConfigFromEnv(env(good, map[string]string{RelayVar: "relay.example.com:8443"}))
	if err != nil || c.Own == nil {
		t.Fatalf("read as %+v, %v", c, err)
	}
	node := c.Own.Nodes[0]
	if len(c.Own.Nodes) != 1 || node.HostName != "relay.example.com" || node.DERPPort != 8443 || node.CertName != "" || node.InsecureForTests || node.RegionID != c.Own.RegionID {
		t.Errorf("the region is %+v with %+v", c.Own, node)
	}
	for at, want := range map[string][2]string{"10.0.0.5": {"10.0.0.5", "none"}, "fd00::5": {"none", "fd00::5"}} {
		c, err := ConfigFromEnv(env(good, map[string]string{RelayVar: "derp.lan@" + at}))
		if err != nil {
			t.Fatal(err)
		}
		if node := c.Own.Nodes[0]; node.HostName != "derp.lan" || [2]string{node.IPv4, node.IPv6} != want {
			t.Errorf("at %s the region has %+v", at, node)
		}
	}
	if _, err := ConfigFromEnv(env(good, map[string]string{RelayVar: "localhost"})); err == nil || !strings.HasPrefix(err.Error(), RelayVar+" is not ") {
		t.Errorf("localhost answered %v", err)
	}
}

// On a relay of the operator's own the service asks nobody for another and
// names that one in its link. The region it was on before is kept as it is, and
// it goes back to that, with the link it had, once the relay is given up.
func TestOnARelayOfOnesOwnNobodyIsAsked(t *testing.T) {
	folder := t.TempDir()
	path := filepath.Join(folder, "region")
	before := startWith(t, realClock{}, func(r *rig) { r.cfg.RegionFile = path })
	before.svc.Close()
	site := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { t.Error("the map of Tailscale's relays was asked for") }))
	defer site.Close()
	same := func(r *rig) { r.cfg.Key, r.cfg.PSK, r.cfg.RegionFile = before.cfg.Key, before.cfg.PSK, path }
	own := startWith(t, realClock{}, func(r *rig) {
		same(r)
		region := *r.cfg.DERPMap.Regions[1]
		node := *region.Nodes[0]
		region.RegionID, node.RegionID = ownRegion, ownRegion
		region.Nodes[0] = &node
		r.cfg.Own, r.cfg.DERPMap, r.cfg.Region, r.cfg.mapURL = &region, nil, 0, site.URL
	})
	l, err := ParseLink(own.svc.Link())
	if err != nil {
		t.Fatal(err)
	}
	ci, err := tailcat.ParseAddr(l.Tailcat)
	if err != nil || own.svc.Region() != ownRegion || len(ci.Region) != 1 || ci.Region[0].Nodes[0].DERPPort != own.cfg.Own.Nodes[0].DERPPort {
		t.Errorf("on region %d, its link names %+v (%v)", own.svc.Region(), ci.Region, err)
	}
	own.svc.Close()
	if kept, err := ReadRegion(path); err != nil || kept != 1 {
		t.Errorf("the region kept is %d now (%v)", kept, err)
	}
	if held, err := os.ReadDir(folder); err != nil || len(held) != 1 {
		t.Errorf("the folder holds %v (%v)", held, err)
	}
	after := startWith(t, realClock{}, func(r *rig) {
		same(r)
		r.cfg.DERPMap, r.cfg.Region = before.cfg.DERPMap, 0
	})
	if after.svc.Link() != before.svc.Link() {
		t.Error("back on Tailscale's relays the link is another")
	}
}
