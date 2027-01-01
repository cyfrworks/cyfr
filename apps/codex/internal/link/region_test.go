// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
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
	cfg.DERPMap, _ = relay(t)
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

// A start that is given no relay map, or one that names no relay, runs by the
// one the last start was given: on the same region, with the same link, and it
// says so, and how old that is. What was no map takes nothing's place, so the
// next start runs as well.
func TestAStartWithoutAMapRunsByTheOneKept(t *testing.T) {
	path := filepath.Join(t.TempDir(), "region")
	var gives atomic.Pointer[func(http.ResponseWriter)]
	away := func(w http.ResponseWriter) { http.Error(w, "away", http.StatusServiceUnavailable) }
	says := func(body string) func(http.ResponseWriter) {
		return func(w http.ResponseWriter) { io.WriteString(w, body) }
	}
	site := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { (*gives.Load())(w) }))
	defer site.Close()
	fetches := func(cfg *Config) {
		cfg.Region, cfg.RegionFile, cfg.DERPMap, cfg.mapURL = 0, path, nil, site.URL
	}
	spelled := func(dm *tailcfg.DERPMap) string {
		b, err := json.Marshal(dm)
		if err != nil {
			t.Fatal(err)
		}
		return string(b)
	}

	var gave *tailcfg.DERPMap
	first := startWith(t, realClock{}, func(r *rig) {
		gave = r.cfg.DERPMap
		good := says(spelled(gave))
		gives.Store(&good)
		fetches(&r.cfg)
	})
	const kept = "so the service runs by the one kept in "
	if said := first.logs.String(); strings.Contains(said, kept) {
		t.Errorf("a start that was given a map said %s", said)
	}
	first.svc.Close()
	relays := filepath.Join(filepath.Dir(path), "relays.json")
	given := time.Now().Add(-75 * time.Hour)
	if err := os.Chtimes(relays, given, given); err != nil {
		t.Fatal(err)
	}

	key, psk := first.cfg.Key, first.cfg.PSK
	for name, answers := range map[string]func(http.ResponseWriter){
		"no answer":              away,
		"an empty object":        says(`{}`),
		"null":                   says(`null`),
		"no region":              says(`{"Regions":{}}`),
		"a region without relay": says(`{"Regions":{"1":{"RegionID":1,"Nodes":[]},"2":null,"3":{"RegionID":3,"Nodes":[null,{"Name":"3a","HostName":"stun.example","STUNOnly":true}]}}}`),
		"word of an outage":      says(`{"error":"down for maintenance"}`),
		"a page":                 says(`<html><title>Down for maintenance</title></html>`),
	} {
		gives.Store(&answers)
		r := startWith(t, realClock{}, func(r *rig) {
			r.cfg.Key, r.cfg.PSK = key, psk
			fetches(&r.cfg)
		})
		if r.svc.Region() != 1 || r.svc.Address() != first.svc.Address() {
			t.Errorf("given %s, the service runs on region %d, its address the same: %t", name, r.svc.Region(), r.svc.Address() == first.svc.Address())
		}
		if said := r.logs.String(); !strings.Contains(said, "it was last given 3 days ago, "+kept+relays+"\n") {
			t.Errorf("given %s, the start said %s", name, said)
		}
		r.svc.Close()
		if is, err := os.Stat(relays); err != nil || !is.ModTime().Equal(given.Truncate(time.Nanosecond)) {
			t.Fatalf("given %s, the map kept was written anew: %v, %v", name, is.ModTime(), err)
		}
	}

	// A map that is one takes the kept one's place, though it has the region no
	// more: that is then gone for a start that is given none, too.
	regions := map[tailcfg.DERPRegionID]*tailcfg.DERPRegion{2: {RegionID: 2, RegionCode: "other", Nodes: gave.Regions[1].Nodes}}
	other := says(spelled(&tailcfg.DERPMap{Regions: regions}))
	regions[1] = &tailcfg.DERPRegion{RegionID: 1, RegionCode: "test"}
	empty := says(spelled(&tailcfg.DERPMap{Regions: regions}))
	for _, now := range []struct {
		when  string
		gives func(http.ResponseWriter)
		why   string
	}{
		{"given a map without the region", other, "no such region exists"},
		{"given none after it", away, "no such region exists"},
		{"given a map with no relay in the region", empty, "it has no relay"},
	} {
		gives.Store(&now.gives)
		cfg := first.cfg
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		svc, err := Start(ctx, cfg)
		cancel()
		if err == nil {
			svc.Close()
			t.Fatalf("%s, the service started on region %d", now.when, svc.Region())
		}
		if !strings.Contains(err.Error(), "choose the relay region") || !strings.Contains(err.Error(), now.why) {
			t.Errorf("%s, the start failed with %v", now.when, err)
		}
	}
}

func TestHowOldAMapIsSaid(t *testing.T) {
	for age, said := range map[time.Duration]string{
		-time.Hour: "less than two hours", 59 * time.Minute: "less than two hours", 119 * time.Minute: "less than two hours",
		47 * time.Hour: "47 hours", 48 * time.Hour: "2 days", 400 * 24 * time.Hour: "400 days",
	} {
		if is := aged(age); is != said {
			t.Errorf("%v is said as %q", age, is)
		}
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
