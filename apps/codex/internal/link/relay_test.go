// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/tailscale/tailcat"
	"tailscale.com/tailcfg"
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
		"derp.lan@10.0.0.5:443": "", "derp.lan@other.lan": "", "10.0.0.5@10.0.0.5": "", "@10.0.0.5": "", "derp.lan@0.0.0.0": "", "derp.lan@224.0.0.1": "", "derp.lan@100.100.100.200": "", "derp.lan@198.18.0.1": "", "derp.lan@fec0::1": "",
		"derp.lan@100.64.0.7":        "derp.lan@100.64.0.7",
		"derp.lan@10.0.0.5@10.0.0.6": "",
		"":                           "", "relay": "", "localhost": "", "relay.localhost": "", "Relay.example.com": "",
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
	keyText, err := Mint()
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

// On a relay of the operator's own the service asks nobody for another and is
// where its link says so. The region it was on before is kept as it is, and it
// goes back to that, with the link it had, once the relay is given up. Each time
// it is where the devices were told before, by what was known then: the relay, or
// the region that the service says it keeps.
func TestOnARelayOfOnesOwnNobodyIsAsked(t *testing.T) {
	folder := t.TempDir()
	path := filepath.Join(folder, "region")
	before := startWith(t, realClock{}, func(r *rig) { r.cfg.RegionFile = path })
	before.svc.Close()
	relays := before.cfg.DERPMap
	tailscales := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { json.NewEncoder(w).Encode(relays) }))
	defer tailscales.Close()
	asked := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { t.Error("the map of Tailscale's relays was asked for") }))
	defer asked.Close()
	same := func(r *rig) { r.cfg.Key, r.cfg.PSK, r.cfg.RegionFile = before.cfg.Key, before.cfg.PSK, path }
	// through is where the one at is, once it goes through region.
	through := func(at *rig, region *tailcfg.DERPRegion) tailcat.Addr {
		t.Helper()
		to, err := Link{Port: testPort, Tailcat: at.svc.Address(), Home: HomeKey{7}}.Through(region)
		if err != nil {
			t.Fatal(err)
		}
		return to
	}
	own := startWith(t, realClock{}, func(r *rig) {
		same(r)
		region := r.cfg.DERPMap.Regions[1].Clone()
		region.RegionID, region.Nodes[0].RegionID = ownRegion, ownRegion
		r.cfg.Own, r.cfg.DERPMap, r.cfg.Region, r.cfg.mapURL = region, nil, 0, asked.URL
	})
	if told := through(before, own.cfg.Own); own.svc.Region() != ownRegion || own.svc.Address() != told || told == before.svc.Address() {
		t.Errorf("on region %d it is not where its devices were told", own.svc.Region())
	}
	own.svc.Close()
	if kept, err := ReadRegion(path); err != nil || kept != 1 {
		t.Errorf("the region kept is %d now (%v)", kept, err)
	}
	if held, err := os.ReadDir(folder); err != nil || len(held) != 1 {
		t.Errorf("the folder holds %v (%v)", held, err)
	}
	region, err := keptRegion(t.Context(), path, tailscales.URL, t.Logf)
	if err != nil {
		t.Fatal(err)
	}
	// It goes to cyfr as text.
	text, err := json.Marshal(region)
	said := new(tailcfg.DERPRegion)
	if err != nil || json.Unmarshal(text, said) != nil {
		t.Fatalf("the region does not go as text: %v", err)
	}
	after := startWith(t, realClock{}, func(r *rig) {
		same(r)
		r.cfg.DERPMap, r.cfg.Region = relays, 0
	})
	if at := after.svc.Address(); at != before.svc.Address() || at != through(own, said) {
		t.Error("back on Tailscale's relays it is elsewhere than it was, or than its devices were told")
	}
	if none, err := keptRegion(t.Context(), filepath.Join(t.TempDir(), "region"), asked.URL, t.Logf); none != nil || err != nil {
		t.Errorf("with no region kept it says %v, %v", none, err)
	}
}
