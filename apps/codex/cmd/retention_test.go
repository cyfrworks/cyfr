// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"

	"github.com/spf13/pflag"
)

func TestRetentionSettings_SetPairsJoinTheNamedFlags(t *testing.T) {
	settings, err := retentionSettings(
		map[string]int{"executions": 100},
		[]string{"call_log_days=14", " projection_tombstone_days = 3 "},
	)
	if err != nil {
		t.Fatalf("unexpected err: %v", err)
	}
	encoded, err := json.Marshal(settings)
	if err != nil {
		t.Fatal(err)
	}
	want := `{"executions":100,"call_log_days":14,"projection_tombstone_days":3}`
	if string(encoded) != want {
		t.Errorf("want %s, got %s", want, encoded)
	}
}

// archive_days=0 turns the archive off: the zero is sent, never dropped as absent.
func TestRetentionSettings_SendsAZeroArchiveDays(t *testing.T) {
	settings, err := retentionSettings(map[string]int{}, []string{"archive_days=0"})
	if err != nil {
		t.Fatalf("unexpected err: %v", err)
	}
	encoded, err := json.Marshal(settings)
	if err != nil {
		t.Fatal(err)
	}
	if want := `{"archive_days":0}`; string(encoded) != want {
		t.Errorf("want %s, got %s", want, encoded)
	}
}

func TestRetentionSettings_RefusesAnUndeclaredKey(t *testing.T) {
	_, err := retentionSettings(map[string]int{}, []string{"made_up=3"})
	if err == nil || !strings.Contains(err.Error(), "made_up") {
		t.Errorf("want an unknown-key error naming made_up, got %v", err)
	}
}

func TestRetentionSettings_RefusesAMalformedPair(t *testing.T) {
	for _, pair := range []string{"executions", "=5", "executions=many"} {
		if _, err := retentionSettings(map[string]int{}, []string{pair}); err == nil {
			t.Errorf("%q: want an error, got nil", pair)
		}
	}
}

func TestRetentionSettings_RefusesAKeySetTwice(t *testing.T) {
	_, err := retentionSettings(map[string]int{"builds": 5}, []string{"builds=6"})
	if err == nil || !strings.Contains(err.Error(), "twice") {
		t.Errorf("want a set-twice error, got %v", err)
	}
}

func TestRetentionSettings_NeedsAtLeastOneValue(t *testing.T) {
	if _, err := retentionSettings(map[string]int{}, nil); err == nil {
		t.Error("want an error for an empty set, got nil")
	}
}

// A cleanup names its kind and sends dry_run whatever its flag, false
// included: the tool refuses a cleanup that leaves either out. With no
// --type nothing is sent.
func TestRetentionCleanupSendsItsKindAndDryRun(t *testing.T) {
	t.Cleanup(func() {
		retentionCleanupCmd.Flags().VisitAll(func(f *pflag.Flag) {
			_ = f.Value.Set(f.DefValue)
			f.Changed = false
		})
	})

	for _, c := range []struct {
		args []string
		want map[string]any
	}{
		{[]string{"--type", "executions"}, map[string]any{"action": "cleanup", "cleanup_type": "executions", "dry_run": false}},
		{[]string{"--type", "builds", "--dry-run"}, map[string]any{"action": "cleanup", "cleanup_type": "builds", "dry_run": true}},
	} {
		srv := newCLIServer(t, "", `{"action":"cleanup","deleted":0}`)
		if _, err := runCLI(t, srv, append([]string{"retention", "cleanup"}, c.args...)...); err != nil {
			t.Fatalf("cyfr retention cleanup %q: %v", c.args, err)
		}
		if name, args := srv.call(0); name != "retention" || !reflect.DeepEqual(args, c.want) {
			t.Fatalf("cyfr retention cleanup %q asked %s %v, want %v", c.args, name, args, c.want)
		}
		retentionCleanupCmd.Flags().VisitAll(func(f *pflag.Flag) {
			_ = f.Value.Set(f.DefValue)
			f.Changed = false
		})
	}

	srv := newCLIServer(t, "")
	if _, err := runCLI(t, srv, "retention", "cleanup"); err == nil || !strings.Contains(err.Error(), "--type") {
		t.Fatalf("cyfr retention cleanup with no --type: want an error naming --type, got %v", err)
	}
	if srv.count() != 0 {
		t.Fatalf("cyfr retention cleanup with no --type sent %d requests", srv.count())
	}
}
