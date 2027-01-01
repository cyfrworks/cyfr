// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"tailscale.com/tailcfg"
)

// With no region kept, the start chooses one and keeps it in the file
// before the endpoint is sent the link: the file holds it as the link
// arrives.
func TestRegionChosenIsKeptBeforeTheLink(t *testing.T) {
	path := filepath.Join(t.TempDir(), "region")
	var atLink []string
	r := startWith(t, realClock{}, func(r *rig) {
		r.cfg.Region = 0
		r.cfg.RegionFile = path
		r.ep.onMessage = func(m endpointSeen) {
			if m.Type == "link" {
				b, err := os.ReadFile(path)
				atLink = append(atLink, fmt.Sprintf("%q %v", b, err))
			}
		}
	})
	if r.svc.Region() != 1 {
		t.Errorf("the service runs on region %d, not the map's one", r.svc.Region())
	}
	r.ep.mu.Lock()
	seen := strings.Join(atLink, "; ")
	r.ep.mu.Unlock()
	if seen != `"1\n" <nil>` {
		t.Errorf("as the link reached the endpoint the region file read %s", seen)
	}
	if region, err := ReadRegion(path); region != 1 || err != nil {
		t.Errorf("the file keeps %d, %v", region, err)
	}
}

// A kept region is the one the start runs on, the nearest being another,
// and the file is left as it was.
func TestRegionKeptIsUsed(t *testing.T) {
	path := filepath.Join(t.TempDir(), "region")
	if err := os.WriteFile(path, []byte("2\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	r := startWith(t, realClock{}, func(r *rig) {
		r.cfg.Region = 0
		r.cfg.RegionFile = path
		r.cfg.DERPMap = withUnmeasured(r.cfg.DERPMap, 2)
	})
	if r.svc.Region() != 2 {
		t.Errorf("the service runs on region %d, not the kept 2", r.svc.Region())
	}
	if b, _ := os.ReadFile(path); string(b) != "2\n" {
		t.Errorf("the file now holds %q", b)
	}
}

// A kept region the relay map no longer holds fails the start, saying the
// region, its file and that removing it chooses anew, and no other region
// is chosen: the file stays as it was.
func TestRegionKeptThatTheMapLacksFailsTheStart(t *testing.T) {
	path := filepath.Join(t.TempDir(), "region")
	if err := os.WriteFile(path, []byte("5\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	keyText, _, err := Mint()
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := ConfigFromEnv(env(map[string]string{KeyVar: keyText, SecretVar: strings.Repeat("5e", 32), SocketVar: "/run/cyfr-link/endpoint.sock", PortVar: fmt.Sprint(testPort)}, nil))
	if err != nil {
		t.Fatal(err)
	}
	cfg.RegionFile = path
	cfg.DERPMap = relay(t)
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	svc, err := Start(ctx, cfg)
	if err == nil {
		svc.Close()
		t.Fatalf("the service started on region %d", svc.Region())
	}
	said := "(on relay region 5, kept in " + path + "; removing that file chooses a region anew, which is a new link to give every installation)"
	if errors.As(err, new(RegionRefusal)) || !strings.Contains(err.Error(), "choose the relay region") || !strings.HasSuffix(err.Error(), said) {
		t.Errorf("the start failed with %v", err)
	}
	if b, _ := os.ReadFile(path); string(b) != "5\n" {
		t.Errorf("the file now holds %q", b)
	}
}

// A start that is given no relay map runs by the one the last start was given:
// on the same region, with the same link, and it says so. A map that is given
// takes that one's place, so that a region it no longer holds is gone also for
// a start that is given none.
func TestAStartWithoutAMapRunsByTheOneKept(t *testing.T) {
	path := filepath.Join(t.TempDir(), "region")
	var gives atomic.Pointer[tailcfg.DERPMap]
	site := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		if dm := gives.Load(); dm != nil {
			json.NewEncoder(w).Encode(dm)
			return
		}
		http.Error(w, "away", http.StatusServiceUnavailable)
	}))
	defer site.Close()
	fetches := func(cfg *Config) {
		cfg.Region, cfg.RegionFile, cfg.DERPMap, cfg.mapURL = 0, path, nil, site.URL
	}

	var gave *tailcfg.DERPMap
	first := startWith(t, realClock{}, func(r *rig) {
		gave = r.cfg.DERPMap
		gives.Store(gave)
		fetches(&r.cfg)
	})
	const kept = "so the service runs by the one kept in "
	if said := first.logs.String(); strings.Contains(said, kept) {
		t.Errorf("a start that was given a map said %s", said)
	}
	first.svc.Close()

	gives.Store(nil)
	key, psk := first.cfg.Key, first.cfg.PSK
	second := startWith(t, realClock{}, func(r *rig) {
		r.cfg.Key, r.cfg.PSK = key, psk
		fetches(&r.cfg)
	})
	if second.svc.Region() != 1 || second.svc.Link() != first.svc.Link() {
		t.Errorf("given no map, the service runs on region %d, its link the same: %t", second.svc.Region(), second.svc.Link() == first.svc.Link())
	}
	if said := second.logs.String(); !strings.Contains(said, kept+filepath.Join(filepath.Dir(path), "relays.json")) {
		t.Errorf("given no map, the start said %s", said)
	}
	second.svc.Close()

	gives.Store(&tailcfg.DERPMap{Regions: map[tailcfg.DERPRegionID]*tailcfg.DERPRegion{2: {RegionID: 2, RegionCode: "other", Nodes: gave.Regions[1].Nodes}}})
	for _, when := range []string{"given a map without the region", "given none after it"} {
		cfg := second.cfg
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		svc, err := Start(ctx, cfg)
		cancel()
		if err == nil {
			svc.Close()
			t.Fatalf("%s, the service started on region %d", when, svc.Region())
		}
		if !strings.Contains(err.Error(), "choose the relay region") || !strings.Contains(err.Error(), "no such region exists") {
			t.Errorf("%s, the start failed with %v", when, err)
		}
		gives.Store(nil)
	}
}

// A first start that is given no map fails, and keeps neither.
func TestAFirstStartNeedsAMap(t *testing.T) {
	site := httptest.NewServer(http.NotFoundHandler())
	defer site.Close()
	folder := t.TempDir()
	keyText, _, err := Mint()
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := ConfigFromEnv(env(map[string]string{KeyVar: keyText, SecretVar: strings.Repeat("5e", 32), SocketVar: "/run/cyfr-link/endpoint.sock", PortVar: fmt.Sprint(testPort)}, nil))
	if err != nil {
		t.Fatal(err)
	}
	cfg.RegionFile, cfg.mapURL = filepath.Join(folder, "region"), site.URL
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	svc, err := Start(ctx, cfg)
	if err == nil {
		svc.Close()
		t.Fatalf("the service started on region %d", svc.Region())
	}
	if !strings.Contains(err.Error(), "404") {
		t.Errorf("the start failed with %v", err)
	}
	if held, err := os.ReadDir(folder); err != nil || len(held) != 0 {
		t.Errorf("the folder holds %v, %v", held, err)
	}
}

// withUnmeasured is dm with one more region, id, served by region 1's
// relay and never measured, so no start chooses it by itself.
func withUnmeasured(dm *tailcfg.DERPMap, id tailcfg.DERPRegionID) *tailcfg.DERPMap {
	one := dm.Regions[1]
	node := *one.Nodes[0]
	node.Name, node.RegionID = "t2", id
	out := &tailcfg.DERPMap{Regions: map[tailcfg.DERPRegionID]*tailcfg.DERPRegion{1: one}}
	out.Regions[id] = &tailcfg.DERPRegion{RegionID: id, RegionCode: "unmeasured", NoMeasureNoHome: true, Nodes: []*tailcfg.DERPNode{&node}}
	return out
}
