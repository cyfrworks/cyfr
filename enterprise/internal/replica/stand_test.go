// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package replica_test

import (
	"errors"
	"net/http"
	"reflect"
	"strings"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
)

// Who stands by is said by the owner alone, in a claim that is otherwise as it was,
// and is written anew each time: what was written before, and nobody heard of, is in
// the place of a version that is there no more.
func TestWhoStandsByIsSaidByTheOwnerAlone(t *testing.T) {
	bucket := replicatest.New(t)
	group := groupOf(bucket, t)
	was := settled()
	was.Open = true // It may have been killed.
	puts(t, bucket, was)
	writes := map[string]bool{was.Write: true}
	for _, to := range []string{there, there, elsenow, "", ""} {
		if err := group.Stand(t.Context(), home, to, 7); err != nil {
			t.Fatal(err)
		}
		is := claimIn(t, bucket)
		want := was
		want.Standby, want.Write = to, is.Write
		if writes[is.Write] || !reflect.DeepEqual(is, want) {
			t.Errorf("its claim is %+v, and is to be %+v", is, want)
		}
		writes[is.Write] = true
	}
	for what, one := range map[string]struct {
		change func(*replica.Claim)
		why    error
	}{
		"it is another's":               {func(c *replica.Claim) { c.Owner = there }, replica.ErrElsewhere},
		"it was handed to another":      {func(c *replica.Claim) { c.OfferedTo = there }, replica.ErrElsewhere},
		"it is removed":                 {func(c *replica.Claim) { c.Retired = true }, replica.ErrElsewhere},
		"it is from an earlier opening": {func(c *replica.Claim) { c.Generation, c.At = 6, nil; c.Base = nil }, replica.ErrPutBack},
	} {
		claim := settled()
		one.change(&claim)
		puts(t, bucket, claim)
		for _, to := range []string{elsenow, ""} {
			if err := group.Stand(t.Context(), home, to, 7); !errors.Is(err, one.why) || !reflect.DeepEqual(claimIn(t, bucket), claim) {
				t.Errorf("%s: %v, by %+v", what, err, claimIn(t, bucket))
			}
		}
	}
	// The one that stands by takes the home over between the look and the write.
	puts(t, bucket, settled())
	taken := settled()
	taken.Owner, taken.Generation, taken.Write = there, 8, "taken"
	bucket.Breaks(func(r *http.Request) int {
		if r.Method == http.MethodPut && strings.HasSuffix(r.URL.Path, "/claim") {
			puts(t, bucket, taken)
		}
		return 0
	})
	if err := group.Stand(t.Context(), home, "", 7); err == nil || !reflect.DeepEqual(claimIn(t, bucket), taken) {
		t.Errorf("it is written over: %v, by %+v", err, claimIn(t, bucket))
	}
}

// What two nodes say of a home that one stands by for is where no transfer looks.
func TestWhatIsSaidOfAStandbyIsNoTransfers(t *testing.T) {
	bucket := replicatest.New(t)
	group := groupOf(bucket, t)
	if err := group.Letters(replica.Standbys).Post(t.Context(), there, "appoint", []byte("said")); err != nil {
		t.Fatal(err)
	}
	if keys := bucket.Keys(); len(keys) != 1 || keys[0] != "group/standby/"+there+"/appoint" {
		t.Errorf("there is %q", keys)
	}
	if all, err := group.Letters(replica.Transfers).List(t.Context()); err != nil || len(all) != 0 {
		t.Errorf("a transfer finds %v, %v", all, err)
	}
}
