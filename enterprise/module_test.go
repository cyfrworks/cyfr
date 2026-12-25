// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package enterprise is the hosting layer's module, which has no code here.
package enterprise

import (
	"go/parser"
	"go/token"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
)

const module = "github.com/cyfrworks/cyfr/enterprise"

// allowed is every module this one may ask for beside Go's own library:
// none of CYFR's own, and none that could ask a home for anything.
var allowed = []string{"golang.org/x/crypto", "golang.org/x/sys", "modernc.org/sqlite"}

func of(path string, modules ...string) bool {
	return slices.ContainsFunc(modules, func(one string) bool { return path == one || strings.HasPrefix(path, one+"/") })
}

func TestNothingIsImportedThatMayNotBe(t *testing.T) {
	read := 0
	err := filepath.WalkDir(".", func(path string, entry fs.DirEntry, err error) error {
		if err != nil || entry.IsDir() || filepath.Ext(path) != ".go" {
			return err
		}
		read++
		file, err := parser.ParseFile(token.NewFileSet(), path, nil, parser.ImportsOnly)
		if err != nil {
			return err
		}
		for _, one := range file.Imports {
			name, _ := strconv.Unquote(one.Path.Value)
			// Go's own have no dot in what comes first.
			if first, _, _ := strings.Cut(name, "/"); strings.Contains(first, ".") && !of(name, append(allowed, module)...) {
				t.Errorf("%s imports %s", path, name)
			}
		}
		return nil
	})
	if err != nil || read < 15 {
		t.Errorf("%d files were read, %v", read, err)
	}
}

func TestNoModuleIsAskedForThatMayNotBe(t *testing.T) {
	text, err := os.ReadFile("go.mod")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(text), "\nmodule "+module+"\n") {
		t.Errorf("this is another module:\n%s", text)
	}
	for line := range strings.Lines(string(text)) {
		words := strings.Fields(strings.TrimPrefix(strings.TrimSpace(line), "require "))
		if strings.HasPrefix(line, "replace") {
			t.Errorf("a module is another than it says: %s", line)
		}
		if len(words) == 2 && strings.HasPrefix(words[1], "v") && !of(words[0], allowed...) {
			t.Errorf("it asks for %s", words[0])
		}
	}
}
