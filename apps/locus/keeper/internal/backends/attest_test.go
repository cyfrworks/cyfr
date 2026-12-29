// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"encoding/json"
	"testing"

	"github.com/cyfr/locus/keeper/internal/backends/backendstest"
)

// The keeper is asked of the VM of the session itself, for this start and the
// opening of the home that asks, with the nonce of the very message that is
// answered, and a VM wakes for an open alone.
func TestAnOpenWakesItsVMAndAStatusDoesNot(t *testing.T) {
	v := loadVectors(t)
	for name, want := range map[string][]bool{
		"an_open_says_what_the_vm_of_its_session_is_attested_to_be":         {true, true, true, true, true},
		"a_status_says_what_the_vm_of_an_owners_sessions_is_attested_to_be": {true, false, false},
	} {
		ran := false
		for _, c := range append(decodeCases(t, v.Session), decodeCases(t, v.Control)...) {
			if c.Name != name {
				continue
			}
			ran = true
			r := newRig(t, v, c.Given)
			for i, st := range c.Steps {
				r.step(t, i, st)
			}
			if len(r.keeper.attests) != len(want) {
				t.Fatalf("%s: the keeper was asked %d times, want %d", name, len(r.keeper.attests), len(want))
			}
			for i, req := range r.keeper.attests {
				var asked struct {
					Nonce string `json:"nonce"`
				}
				// The first step syncs, and each after it is one that asks.
				var body string
				_ = json.Unmarshal(c.Steps[i+1].Body, &body)
				if err := json.Unmarshal([]byte(body), &asked); err != nil || asked.Nonce == "" || req.Nonce != asked.Nonce {
					t.Errorf("%s: ask %d has the nonce %q, and the message %q, %v", name, i, req.Nonce, asked.Nonce, err)
				}
				if req.Wakes == nil || *req.Wakes != want[i] || req.Place != c.Given.SessionIDs[0] || req.Boot != r.boot || req.Generation != 3 {
					t.Errorf("%s: ask %d is %+v", name, i, req)
				}
			}
		}
		if !ran {
			t.Errorf("no case is called %s", name)
		}
	}
}

// A process that ended before the keeper said anything of its VM is said to have, so
// that whoever opened it gives it nothing, and does not take it for one that runs in
// no VM.
func TestAnOpenWhoseProcessEndedFirstSaysSo(t *testing.T) {
	for name, says := range map[string]string{"nothing is said": `[null]`, "its VM is gone too": `["unavailable"]`} {
		id := "ss_00000000000000000000000000000001"
		r := newOwnerRig(t, given{SessionIDs: []string{id}, Keeper: keeperGiven{"attests": json.RawMessage(says)}})
		o := r.c.Owner("ath_a", "mcp_a", 1)
		r.sync(t, o, 600_000, program("scratch", nil))
		k := holding(r.rig, "attest")
		opened := r.async(func() backendstest.Answer { return r.openOf(t, o, 1, nil) })
		<-k.entered
		r.exits(t, id)
		close(k.proceed)
		a := answerWithin(t, opened, "the open")
		if a.Status != 200 || a.Body["status"] != "ended" || a.Body["session"] != id || a.Body["vm"] != nil {
			t.Errorf("%s: the open is answered %s", name, a.Raw)
		}
	}
}
