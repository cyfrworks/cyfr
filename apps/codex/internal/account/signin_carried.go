// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package account

// purposeCarries is what a request of each purpose may carry beside its
// own fields: nothing.
var purposeCarries = map[string][]string{}

// readCarried holds a request to what purposeCarries lets it carry.
func readCarried(map[string]any) error { return nil }
