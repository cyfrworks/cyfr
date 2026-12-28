// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package shell

import (
	"testing"

	"github.com/cyfr/codex/internal/repotest"
)

// The device's pages read the terms as the account pages do: their script is a
// copy of the account pages' own.
func TestTheTermsAreReadAsTheAccountPagesReadThem(t *testing.T) {
	if string(repotest.File(t, "web/account/src/markdown.js")) != markdownScript {
		t.Error("internal/shell/markdown.js is not web/account/src/markdown.js: copy it here again")
	}
}
