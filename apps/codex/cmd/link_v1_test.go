// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"bytes"
	"context"
	"errors"
	"strconv"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/link"
)

// A rotate is a change of the private address, so before it is made it
// lists what an address change breaks, the engine's own list cyfr access
// browser prints (access.AddressChanges), and what this computer's own
// screens do: unless no one can be signed in at the old address, a CYFR
// that never booted here or, read under the lock, one whose log says no
// one is set up on it. With no terminal, unlocked, the log is not read and
// the list is shown.
func TestAccessLinkRotateSaysWhatAnAddressChangeBreaks(t *testing.T) {
	s := linkScenario(t, "")
	l := serverLink(t)
	s.answer("rpc.out", linkText(l))
	s.answer("logs.out", "booting\n")
	s.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfr-1", State: "running"}}}
	bootedHere(t)
	breaks := addressBreaks()
	if !strings.Contains(breaks, "Every browser and CYFR app signed in at the address that goes signs in again") {
		t.Fatalf("the engine's list says nothing of the sign-ins at the address that goes:\n%s", breaks)
	}
	from := envAssignments(".env")[link.PublicVar]
	shown := func(to string) string {
		return "This gives CYFR a new tunnel key. Its private address changes from " + testPrivate + " to " + to + ", and its link changes, so every installation of the CYFR app must be given the new link; each stays on the device list.\n"
	}

	var out bytes.Buffer
	if err := runLink(context.Background(), "rotate", false, "", &out); !errors.Is(err, errNoTerminal) || out.String() != shown("a new one")+breaks {
		t.Errorf("rotate with no terminal answered %v and printed\n%s", err, out.String())
	}
	out.Reset()
	if err := runLink(context.Background(), "rotate", true, "", &out); err != nil {
		t.Fatalf("cyfr access link rotate: %v\n%s", err, out.String())
	}
	p, _ := link.ParsePublic(envAssignments(".env")[link.PublicVar])
	if want := shown(p.Address(4000)) + breaks; !strings.HasPrefix(out.String(), want) || envAssignments(".env")[link.PublicVar] == from {
		t.Errorf("rotate printed\n%s\nwant it to begin\n%s", out.String(), want)
	}

	// No one set up: nothing is signed in at the old address, where CYFR says
	// so.
	s.answer("logs.out", notSetUp)
	out.Reset()
	if err := runLink(context.Background(), "rotate", true, "", &out); err != nil {
		t.Fatalf("cyfr access link rotate: %v", err)
	}
	if strings.Contains(out.String(), "The address changes, so:") == saysWhoIsSetUp {
		t.Errorf("a rotate of a CYFR no one is set up on (said %t) listed what an address change breaks:\n%s", saysWhoIsSetUp, out.String())
	}
	if holder := s.engine.held(); holder != "" {
		t.Errorf("the lock is still held, by %s", holder)
	}
}

// addressBreaks is what a rotate prints of what an address change breaks:
// the engine's list, the line on accounts, and this computer's screens.
func addressBreaks() string {
	breaks := "The address changes, so:\n"
	for i, change := range access.AddressChanges() {
		breaks += "  " + strconv.Itoa(i+1) + ". " + change + "\n"
	}
	return breaks + access.AccountsUnchanged + "\n" +
		"On this computer, the CYFR app and the box's screen send nothing more to the old address: press this CYFR in the list, on a box's screen This box, to open it at the new one.\n"
}

// rotateSays is what a rotate prints before it is made, the new private
// address told as to, of a CYFR someone may be signed in at.
func rotateSays(to string) string {
	return "This gives CYFR a new tunnel key. Its private address changes from " + testPrivate + " to " + to + ", and its link changes, so every installation of the CYFR app must be given the new link; each stays on the device list.\n" + addressBreaks()
}

// rotateEnds is what it prints once made, before the new link.
func rotateEnds(next string) string {
	return "Done. CYFR's private address is " + next + " now, and its link is new: give every installation of the CYFR app the new link.\n"
}
