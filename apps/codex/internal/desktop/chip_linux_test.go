// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package desktop

import (
	"net/http"
	"net/url"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/account/accounttest"
	"github.com/cyfr/codex/internal/disk"
	"github.com/cyfr/codex/internal/holder"
	"github.com/cyfr/codex/internal/holder/holdertest"
	"github.com/cyfr/codex/internal/shell"
)

// A computer with a usable chip, whose system keeps no key store for the app,
// makes the account's key there as the person creates it at the app's sign-in,
// under a six-digit PIN the chip checks, as a box's screen does; one without a
// chip uses six words.
func TestTheSignInMakesItsKeyOnTheChipWhereThereIsOne(t *testing.T) {
	tpm := holdertest.New(t)
	t.Cleanup(holder.UseTPM(tpm.Sock()))
	tpm.Start(t)
	a := signingApp(t, accounttest.New(t), t.TempDir(), true)
	a.Shell = func(c *shell.Config) {
		c.Detect = func(string) disk.Report { return disk.Report{Root: disk.Unknown, Data: disk.Unknown} }
	}
	a.signInPages(nil, "")

	if page := a.press("/setup", url.Values{"way": {shell.WayNew}, "name": {"alice"}}).Body.String(); !strings.Contains(page, "Choose a six-digit PIN") || strings.Contains(page, "Show the passphrase") {
		t.Fatalf("a computer with a chip was not asked for a PIN:\n%s", page)
	}
	setup := a.press("/setup", url.Values{"way": {shell.WayNew}, "name": {"alice"}, "secret": {"135790"}, "again": {"135790"}})
	if setup.Code != http.StatusOK || proofShape.FindString(setup.Body.String()) == "" {
		t.Fatalf("setup with a PIN answered %d:\n%s", setup.Code, setup.Body)
	}
	making, err := a.Accounts.making()
	if err != nil {
		t.Fatal(err)
	}
	if rec, err := holder.Load(making); err != nil || rec.Kind != holder.KindChip {
		t.Fatalf("the key is not the chip's: %+v (%v)", rec, err)
	}
}
