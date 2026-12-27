// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"strings"
	"testing"
)

// With storage in a bucket (S3) the copy holds none of its objects, and the
// way back says what going back undoes there.
func TestTheWayBackSaysWhatStaysInTheBucket(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), map[string]string{"CYFR_STORAGE": "s3"})
	want := "\nTo go back to release 0.8.0, restore the copy this update took. That undoes what was done on this computer since, while newer objects stay in your bucket, and everyone signs in and enters their Vault's credentials again:\n"
	if end := s.updated(); !strings.Contains(end, want) {
		t.Errorf("the update ended on\n%s\nwant %q in it", end, want)
	}
}
