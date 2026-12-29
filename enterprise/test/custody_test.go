// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package test

import (
	"context"
	"path/filepath"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/fakehome"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// What a home's teller keeps is asked of it while it serves, by processes of its own
// user in groups of their own: neither it nor the home ends for that, however often
// it is asked, and nothing of them is left once the home has closed.
func TestATellerIsAskedWhatItKeepsWhileItServes(t *testing.T) {
	t.Parallel()
	n := start(t, 1, nil)
	home := n.Homes[0]
	if err := n.Open(t.Context(), home.ID); err != nil {
		t.Fatal(err)
	}
	was := n.teller(home)
	heard, followed := make(chan store.Custody, 16), make(chan error, 1)
	go func() {
		followed <- n.Follow(context.WithoutCancel(t.Context()), home.ID, func(is store.Custody) { heard <- is })
	}()
	first := <-heard
	if first.Generation == 0 || !homes.IsRevision(first.Revision) {
		t.Errorf("it keeps %+v", first)
	}
	if n.Grouped {
		n.Eventually("whoever follows is in a group of its own", func() bool {
			return hosttest.Running(home.ID, "follow") != 0 && hosttest.Running(home.ID, "teller") == was.PID
		})
	}
	// A key that is none is refused by the teller's own program, which has asked by then.
	for range 3 {
		if _, err := n.Seal(t.Context(), home.ID, "standby", homes.Recipient{KID: "kid", Public: "key"}); err == nil {
			t.Error("it is sealed to no key")
		}
	}
	if err := fakehome.Rotates(filepath.Join(home.Folder, "teller")); err != nil {
		t.Fatal(err)
	}
	if second := <-heard; second.Generation != first.Generation || second.Revision == first.Revision {
		t.Errorf("it keeps %+v, and kept %+v", second, first)
	}
	if is := n.teller(home); is.PID != was.PID || is.Starts != was.Starts {
		t.Errorf("its teller is another: %+v, and was %+v", is, was)
	}
	if err := n.Close(t.Context(), home.ID); err != nil {
		t.Error(err)
	}
	if err := <-followed; err != nil {
		t.Errorf("it is followed to its end: %v", err)
	}
	for _, program := range []string{"teller", "follow", "custody"} {
		if pid := hosttest.Running(home.ID, program); pid != 0 {
			t.Errorf("%d of its %s is there", pid, program)
		}
	}
	// Closed, it is asked by itself.
	if _, err := n.Custody(t.Context(), home.ID); err != nil {
		t.Error(err)
	}
}
