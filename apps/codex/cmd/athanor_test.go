// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"strings"
	"testing"
)

// `cyfr athanor get` reads the server's own `provisioned`, so a
// provisioned athanor is never called unprovisioned, and shows each
// setting the athanor holds; one not provisioned says why and where to
// retry it. `cyfr athanor` alone and `cyfr athanor show` say the same.
func TestAthanorGet_ReadsProvisionedAndShowsTheSettings(t *testing.T) {
	shown := map[string]any{"name": "Me", "route": "me", "status": "active"}
	with := func(set map[string]any) map[string]any {
		all := map[string]any{}
		for key, value := range shown {
			all[key] = value
		}
		for key, value := range set {
			all[key] = value
		}
		return all
	}
	provisioned := contractAnswer(t, "athanor.get", "athanor", "least", with(map[string]any{
		"provisioned": true,
		"settings":    map[string]any{"aqua": map[string]any{"answer_mode": "all"}, "theme": "dark"},
	}))
	pending := contractAnswer(t, "athanor.get", "athanor", "least", with(map[string]any{
		"provisioning_failure": map[string]any{"step": "seed", "detail": "bundle missing", "at": "2026-11-15T00:00:00Z"},
	}))
	for _, args := range [][]string{{"athanor", "get"}, {"athanor"}, {"athanor", "show"}} {
		out, err := runCLI(t, newCLIServer(t, "", provisioned), args...)
		if want := "Me (me) — active\n  settings:\n    aqua.answer_mode=all\n    theme=dark\n"; err != nil || out != want {
			t.Errorf("cyfr %v printed %q (error %v), want %q", args, out, err, want)
		}
	}
	out, err := runCLI(t, newCLIServer(t, "", pending), "athanor", "get")
	if want := "Me (me) — active\n  not provisioned yet: retry it from the Aqua panel in CYFR\n" +
		"  the last attempt failed at seed: bundle missing\n"; err != nil || out != want {
		t.Errorf("an unprovisioned athanor printed %q (error %v), want %q", out, err, want)
	}
}

// An athanor read this command line cannot read is the command's error,
// never an athanor called unprovisioned for a provisioned it could not read.
func TestAthanorGet_AReadItCannotReadIsAnError(t *testing.T) {
	for _, read := range []string{
		`{"name":"Me","route":"me","status":"active","settings":{}}`,
		contractAnswer(t, "athanor.get", "athanor", "least", map[string]any{"provisioned": "yes"}),
	} {
		for _, args := range [][]string{{"athanor", "get"}, {"athanor", "get", "--json"}} {
			out, err := runCLI(t, newCLIServer(t, "", read), args...)
			if err == nil || !strings.Contains(err.Error(), "athanor.get is not the shape") || strings.Contains(out, "not provisioned") {
				t.Errorf("cyfr %v read %s printed %q, err = %v; want the command's error", args, read, out, err)
			}
		}
	}
}
