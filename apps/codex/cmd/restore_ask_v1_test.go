// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import "strings"

import "testing"

// A hosting machine's restore replaces every CYFR it serves, and says so.
func TestRestoreOfAHostingMachineAsksForEveryCYFR(t *testing.T) {
	r := newHostingRestore(t, nil)
	askedOf(t, true, strings.NewReader("no\n"))
	out, err := r.restore(true)
	if err == nil || !strings.HasPrefix(err.Error(), `Nothing was changed: "no" is not `) ||
		!strings.Contains(out, "It replaces everything each CYFR on this machine holds now: work made since that snapshot is gone.\n") {
		t.Errorf("the restore answered %v:\n%s", err, out)
	}
}

// The files in an S3 bucket are in no snapshot: the question does not say
// they are replaced.
func TestRestoreOnS3SaysTheBucketsFilesStay(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), map[string]string{"CYFR_STORAGE": "s3"}, nil)
	askedOf(t, true, strings.NewReader("no\n"))
	out, err := r.restore(true)
	if want := "It replaces everything this CYFR holds now but the files in the S3 bucket, which stay: other work made since that snapshot is gone.\n"; err == nil || !strings.Contains(out, want) {
		t.Errorf("the restore answered %v and does not say %q:\n%s", err, want, out)
	}
}
