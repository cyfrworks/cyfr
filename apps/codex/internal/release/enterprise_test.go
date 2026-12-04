// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package release

import (
	"strings"
	"testing"
)

func TestEnterprise(t *testing.T) {
	for _, c := range []struct {
		values map[string]string
		want   bool
	}{
		{map[string]string{}, false},
		{map[string]string{EnterpriseVar: ""}, false},
		{map[string]string{EnterpriseVar: " "}, false},
		{map[string]string{EnterpriseVar: "on"}, true},
	} {
		if got, err := Enterprise(c.values); got != c.want || err != nil {
			t.Errorf("%v: %v, %v; want %v", c.values, got, err, c.want)
		}
	}
	for _, value := range []string{"off", "On", "ON", "true", "1", "yes", "ghcr.io/cyfrworks/cyfr-enterprise"} {
		got, err := Enterprise(map[string]string{EnterpriseVar: value})
		if got || err == nil || !strings.Contains(err.Error(), EnterpriseVar) || !strings.Contains(err.Error(), "`on`") {
			t.Errorf("%q: %v, %v; want a refusal naming %s and its values", value, got, err, EnterpriseVar)
		}
	}
}
