// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"bytes"
	"strings"
	"testing"
)

// builds-sources lists the files a build whose sources carry none is given,
// the Cargo.toml first, and prints each one's bytes as the builder lays
// them; any other argument is a usage error that prints nothing on its
// standard output.
func TestBuildsSourcesPrintsTheFilesABuildIsGivenAndNothingElse(t *testing.T) {
	sources := func(args ...string) (int, string, string) {
		var out, errs bytes.Buffer
		code := SourcesMain(args, &out, &errs)
		return code, out.String(), errs.String()
	}
	code, out, _ := sources()
	paths := strings.Split(strings.TrimSuffix(out, "\n"), "\n")
	if code != 0 || len(paths) != 1+len(wit) || paths[0] != "Cargo.toml" {
		t.Fatalf("builds-sources exited %d listing %q", code, out)
	}
	if code, out, _ := sources("Cargo.toml"); code != 0 || out != Template {
		t.Fatalf("the Cargo.toml exited %d as %q, not the Template", code, out)
	}
	for i, s := range wit {
		if paths[1+i] != s.Path || !strings.HasPrefix(s.Path, "wit/deps/cyfr-host/") {
			t.Fatalf("path %d is %q; the builder lays %q", 1+i, paths[1+i], s.Path)
		}
		if code, out, _ := sources(s.Path); code != 0 || out != s.Text {
			t.Fatalf("%s exited %d as %d bytes, not its %d", s.Path, code, len(out), len(s.Text))
		}
	}
	for _, args := range [][]string{{"src/lib.rs"}, {""}, {"Cargo.toml", "Cargo.toml"}, {"wit/deps/cyfr-host/"}} {
		if code, out, errs := sources(args...); code != exitUsage || out != "" || !strings.HasPrefix(errs, "usage: cyfr-locus builds-sources") {
			t.Fatalf("builds-sources %q exited %d, printing %q and %q", args, code, out, errs)
		}
	}
}
