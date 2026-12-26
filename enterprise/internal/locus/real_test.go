// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locus

import (
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// A Locus of the image that CYFR_LOCUS_IMAGE names, by this machine's own
// engine. It takes the AppArmor profile that scripts/ci/apparmor-profile.sh
// loads.
func TestALocusOfTheRealImageAnswersItsHome(t *testing.T) {
	image := os.Getenv("CYFR_LOCUS_IMAGE")
	if image == "" {
		t.Skip("CYFR_LOCUS_IMAGE names none")
	}
	profiles := t.TempDir()
	for name, from := range map[string]string{
		"guard.json": "apps/locus/keeper/seccomp/container.json", "keeper.json": "apps/locus/keeper/seccomp/keeper.json",
		"apparmor-profile": "apps/codex/internal/apparmor/name",
	} {
		text, err := os.ReadFile(filepath.Join("../../..", from))
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(profiles, name), text, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	config := Config{
		Engine: Engine{"/var/run/docker.sock"}, Image: image, Net: netip.MustParsePrefix("10.212.0.0/16"),
		Memory: 2 << 30, Processors: 1, Log: slog.New(slog.NewTextHandler(t.Output(), nil)),
	}
	if err := config.Read(profiles); err != nil {
		t.Fatal(err)
	}
	l, err := New(config)
	if err != nil {
		t.Fatal(err)
	}
	// Of a user that no home has here, so that no two of these meet.
	home := store.Home{ID: "smoke22222222222", Folder: t.TempDir(), UIDCyfrd: 60_000 + 2*(os.Getpid()%2_000)}
	defer func() {
		if err := l.Unmake(within(t, time.Minute), home); err != nil {
			t.Error(err)
		}
	}()
	if err := l.Make(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	at, err := l.Endpoint(home)
	if err != nil || at == nil {
		t.Fatalf("%v, %v", at, err)
	}
	// Its home can listen where it is called back at.
	listener, err := net.Listen("tcp", at.HostBind)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	began := time.Now()
	l.Begin(home)
	asks := http.Client{Timeout: time.Second}
	for {
		got, err := asks.Get(at.Worker + "/")
		if err == nil {
			got.Body.Close()
			t.Logf("it answers %d after %s", got.StatusCode, time.Since(began).Round(time.Millisecond))
			break
		}
		if time.Since(began) > time.Minute {
			t.Fatal(err)
		}
		time.Sleep(100 * time.Millisecond)
	}
	folder, err := l.Kept(t.Context(), home)
	if err != nil || folder == "" {
		t.Errorf("what its programs keep is in %q, %v", folder, err)
	}
	if all, err := l.find(t.Context(), home); err != nil || len(all) != 0 {
		t.Errorf("there is %v, %v", all, err)
	}
	t.Logf("it is gone after %s, and what its programs keep is in %s", time.Since(began).Round(time.Millisecond), folder)
}
