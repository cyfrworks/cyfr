// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package enterprise is the hosting layer's module, which has no code here.
package enterprise

import (
	"encoding/json"
	"errors"
	"io"
	"os/exec"
	"slices"
	"strings"
	"testing"
)

const module = "github.com/cyfrworks/cyfr/enterprise"

// packages are what this module may import beside Go's own library and
// itself, each with what is below it: of golang.org/x/crypto that is ACME
// alone. None is CYFR's own, and none could ask a home for anything.
var packages = []string{"golang.org/x/crypto/acme", "golang.org/x/sys", "modernc.org/sqlite"}

// modules are what those are in, and beneath is what the SQLite driver and
// ACME are made of: every module there is to build this one, each by its
// whole name.
var (
	modules = []string{"golang.org/x/crypto", "golang.org/x/sys", "modernc.org/sqlite"}
	beneath = []string{
		"github.com/dustin/go-humanize", "github.com/google/uuid", "github.com/mattn/go-isatty", "github.com/ncruces/go-strftime",
		"github.com/remyoudompheng/bigfft", "golang.org/x/net", "golang.org/x/text", "modernc.org/libc", "modernc.org/mathutil", "modernc.org/memory",
	}
)

func mayImport(path string) bool {
	return slices.ContainsFunc(append([]string{module}, packages...), func(one string) bool {
		return path == one || strings.HasPrefix(path, one+"/")
	})
}

// mayRequire is whether go.mod may have the module, as one that is imported
// here or as one that is not.
func mayRequire(path string, indirect bool) bool {
	return slices.Contains(modules, path) || indirect && slices.Contains(beneath, path)
}

// goSays is what the go command answers.
func goSays(t *testing.T, args ...string) *json.Decoder {
	t.Helper()
	said, err := exec.Command("go", args...).Output()
	if err != nil {
		var ended *exec.ExitError
		if errors.As(err, &ended) {
			t.Fatalf("go %v: %v: %s", args, err, ended.Stderr)
		}
		t.Fatal(err)
	}
	return json.NewDecoder(strings.NewReader(string(said)))
}

func TestWhatMayBeImported(t *testing.T) {
	for path, may := range map[string]bool{
		module + "/internal/homes": true, "golang.org/x/sys/unix": true, "modernc.org/sqlite": true,
		"golang.org/x/crypto/acme": true, "golang.org/x/crypto/acme/autocert": true,
		"golang.org/x/crypto": false, "golang.org/x/crypto/ssh": false, "golang.org/x/crypto/acmes": false,
		"github.com/cyfr/codex/internal/access": false, "github.com/cyfr/locus/keeper": false,
		module + "s": false, "github.com/cyfrworks/cyfr": false, "modernc.org/libc": false, "github.com/google/uuid": false,
	} {
		if mayImport(path) != may {
			t.Errorf("%s may be imported: %v", path, !may)
		}
	}
	for path, may := range map[string][2]bool{
		"modernc.org/sqlite": {true, true}, "golang.org/x/crypto": {true, true}, "modernc.org/libc": {false, true},
		"github.com/cyfr/codex": {false, false}, "github.com/cyfr/locus/keeper": {false, false}, "golang.org/x/net": {false, true}, "golang.org/x/term": {false, false},
	} {
		if got := [2]bool{mayRequire(path, false), mayRequire(path, true)}; got != may {
			t.Errorf("%s may be required, and as indirect: %v", path, got)
		}
	}
}

// What is imported here, by the program and by any test, and what module each
// package is of that is built with it.
func TestNothingIsImportedThatMayNotBe(t *testing.T) {
	own := 0
	for packs := goSays(t, "list", "-deps", "-test", "-json=ImportPath,Standard,Module,Imports", "./..."); ; {
		var one struct {
			ImportPath string
			Standard   bool
			Module     *struct{ Path string }
			Imports    []string
		}
		if err := packs.Decode(&one); errors.Is(err, io.EOF) {
			break
		} else if err != nil {
			t.Fatal(err)
		}
		if one.Standard || one.Module == nil {
			continue
		}
		if one.Module.Path != module {
			if !mayRequire(one.Module.Path, true) {
				t.Errorf("%s is built with it, of %s", one.ImportPath, one.Module.Path)
			}
			continue
		}
		own++
		for _, path := range one.Imports {
			// A package as it is built for a test has the test's name after it.
			path, _, _ = strings.Cut(path, " ")
			// Go's own have no dot in what comes first.
			if first, _, _ := strings.Cut(path, "/"); strings.Contains(first, ".") && !mayImport(path) {
				t.Errorf("%s imports %s", one.ImportPath, path)
			}
		}
	}
	if own < 15 {
		t.Errorf("%d packages of this module were read", own)
	}
}

func TestNoModuleIsAskedForThatMayNotBe(t *testing.T) {
	var is struct {
		Module  struct{ Path string }
		Require []struct {
			Path     string
			Indirect bool
		}
		Replace []struct{ Old, New struct{ Path string } }
	}
	if err := goSays(t, "mod", "edit", "-json").Decode(&is); err != nil {
		t.Fatal(err)
	}
	if is.Module.Path != module {
		t.Errorf("this is %s", is.Module.Path)
	}
	if len(is.Replace) != 0 {
		t.Errorf("a module is another than it says: %v", is.Replace)
	}
	asked := map[string]bool{}
	for _, one := range is.Require {
		if asked[one.Path] = true; !mayRequire(one.Path, one.Indirect) {
			t.Errorf("it asks for %s, as indirect: %v", one.Path, one.Indirect)
		}
	}
	for _, one := range beneath {
		if !asked[one] {
			t.Errorf("%s may be asked for, and is not", one)
		}
	}
}
