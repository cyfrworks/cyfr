// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"slices"
	"testing"
)

// An edit is taken back out of a text saved since: each setting it changed as it was
// written before, but for one the text has otherwise by now, and every other line
// as it stands.
func TestRevertEnvTakesBackTheEditAlone(t *testing.T) {
	before := "A=1\nSET='old one' # said\nTWICE=0\nTWICE=1\nGONE=\"two\nlines\"\nB=2\n"
	set, unset := map[string]string{"SET": "new", "TWICE": "2", "ADDED": "3"}, []string{"GONE", "NEVER"}
	left, err := EditEnv([]byte(before), set, unset)
	if err != nil || string(left) != "A=1\nSET=new\nTWICE=2\nB=2\nADDED=3\n" {
		t.Fatalf("the edit made %q (%v)", left, err)
	}
	for name, c := range map[string]struct {
		text, want string
		kept       []string
	}{
		"saved beside it": {"# mine\nA=9\nSET=new\nTWICE=2\nADDED=3\nMORE=1\n", "# mine\nA=9\nSET='old one' # said\nTWICE=1\nMORE=1\nGONE=\"two\nlines\"\n", nil},
		"other line ends": {"A=9\r\nSET=new\r\nTWICE=2\r\nADDED=3\r\n", "A=9\r\nSET='old one' # said\nTWICE=1\nGONE=\"two\nlines\"\n", nil},
		"each set since":  {"SET=mine\nGONE=back\nADDED=4\n", "SET=mine\nGONE=back\nADDED=4\n", []string{"ADDED", "GONE", "SET", "TWICE"}},
		"one set twice":   {"SET=new\nSET=new\nTWICE=2\nADDED=3\n", "SET=new\nSET=new\nTWICE=1\nGONE=\"two\nlines\"\n", []string{"SET"}},
	} {
		if got, kept, err := RevertEnv([]byte(c.text), []byte(before), left); err != nil || string(got) != c.want || !slices.Equal(kept, c.kept) {
			t.Errorf("%s: it is %q, keeps %q (%v)", name, got, kept, err)
		}
	}
	if _, _, err := RevertEnv([]byte("A='1\n"), []byte(before), left); err == nil {
		t.Error("a text that does not read was changed")
	}
}
