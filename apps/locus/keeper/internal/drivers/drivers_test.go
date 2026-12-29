// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package drivers

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

// Each driver is declared whole, once, with a program of its own to build.
func TestEachDriverIsDeclaredWholeAndOnce(t *testing.T) {
	seen := map[string]bool{}
	for _, d := range All() {
		for what, value := range map[string]string{"driver": d.Driver, "name": d.Name, "title": d.Title} {
			if value == "" || seen[what+value] {
				t.Errorf("%s: its %s %q is missing or another's", d.Driver, what, value)
			}
			seen[what+value] = true
		}
		if d.Program == "" || d.SignIn != "required" && d.SignIn != "optional" {
			t.Errorf("%s: no program, or a sign-in of no kind (%q)", d.Driver, d.SignIn)
		}
		if _, err := os.Stat(filepath.Join("..", "..", "cmd", d.Binary, "main.go")); err != nil {
			t.Errorf("%s is built as %s, which is no command here: %v", d.Driver, d.Binary, err)
		}
		if d.Tools.MaxBytes < 0 || d.Tools.MaxDescription < 0 {
			t.Errorf("%s: limits that do not read: %+v", d.Driver, d.Tools)
		}
		if !reflect.DeepEqual(Named(d.Driver), d) {
			t.Errorf("%s is not found by its name", d.Driver)
		}
	}
}

// A driver built with no declaration does not run.
func TestADriverNotDeclaredIsRefused(t *testing.T) {
	for _, word := range []string{"", "nobody", "CYFR-codex"} {
		func() {
			defer func() {
				if recover() == nil {
					t.Errorf("%q names a driver", word)
				}
			}()
			Named(word)
		}()
	}
}
