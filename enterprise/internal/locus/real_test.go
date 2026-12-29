// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locus

import (
	"log/slog"
	"net/netip"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/locus/locustest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// A Locus of the image that CYFR_LOCUS_IMAGE names, by this machine's own
// engine. It takes the AppArmor profile that scripts/ci/apparmor-profile.sh
// loads.
func TestALocusOfTheRealImageWelcomesItsHome(t *testing.T) {
	image := os.Getenv("CYFR_LOCUS_IMAGE")
	if image == "" {
		t.Skip("CYFR_LOCUS_IMAGE names none")
	}
	config := Config{
		Engine: Engine{"/var/run/docker.sock"}, Image: image, Net: netip.MustParsePrefix("10.212.0.0/16"),
		Memory: 2 << 30, Processors: 1, Log: slog.New(slog.NewTextHandler(t.Output(), nil)),
	}
	if err := config.Read(locustest.Profiles(t)); err != nil {
		t.Fatal(err)
	}
	l, err := New(config)
	if err != nil {
		t.Fatal(err)
	}
	// Far from the first, which is a hosting node's, and so that no two of these
	// meet.
	home := store.Home{ID: "smoke22222222222", Folder: t.TempDir(), Island: on(4_000 + int64(os.Getpid()%4_000))}
	defer func() {
		if err := l.Unmake(within(t, time.Minute), home); err != nil {
			t.Error(err)
		}
	}()
	if err := l.Make(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	at := l.Endpoint(home)
	if at == nil {
		t.Fatal("it is told of none")
	}
	began := time.Now()
	l.Begin(home)
	for {
		err := locustest.Welcomes(home.ID, *at)
		if err == nil {
			t.Logf("it welcomes its home after %s", time.Since(began).Round(time.Millisecond))
			break
		}
		if time.Since(began) > time.Minute {
			t.Fatal(err)
		}
		time.Sleep(100 * time.Millisecond)
	}
	// Whoever has not its secret is nobody's home there.
	another := *at
	another.Secret = control.Secret(strings.Repeat("0f", 32))
	if err := locustest.Welcomes(home.ID, another); err == nil || !strings.Contains(err.Error(), "bad_mac") {
		t.Errorf("another secret is answered with %v", err)
	}
	if err := locustest.Welcomes("smoke33333333333", *at); err == nil || !strings.Contains(err.Error(), "unknown_home") {
		t.Errorf("another home is answered with %v", err)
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
