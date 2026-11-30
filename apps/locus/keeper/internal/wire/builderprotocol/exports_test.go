// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builderprotocol

import (
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// checkPackages are the packages whose checks decide what the builds
// wire admits and writes, and what the builds role's settings accept.
var checkPackages = []string{".", "../pathsafety", "../../protocol", "../../role"}

// No package-level variable of these is exported: another package could
// assign or append to one and so widen a check that reads it (a kind
// appended to the keeper's kinds made EncodeRefusal write a no_memory line
// Prima refuses). A value read outside its package is a constant or a
// function's fresh copy.
func TestNoCheckReadsAVariableAnotherPackageCanAssign(t *testing.T) {
	for _, dir := range checkPackages {
		entries, err := os.ReadDir(dir)
		if err != nil {
			t.Fatal(err)
		}
		for _, e := range entries {
			name := e.Name()
			if !strings.HasSuffix(name, ".go") || strings.HasSuffix(name, "_test.go") {
				continue
			}
			path := filepath.Join(dir, name)
			file, err := parser.ParseFile(token.NewFileSet(), path, nil, parser.SkipObjectResolution)
			if err != nil {
				t.Fatal(err)
			}
			for _, decl := range file.Decls {
				gen, ok := decl.(*ast.GenDecl)
				if !ok || gen.Tok != token.VAR {
					continue
				}
				for _, spec := range gen.Specs {
					for _, ident := range spec.(*ast.ValueSpec).Names {
						if ident.IsExported() {
							t.Errorf("%s: var %s is exported", path, ident.Name)
						}
					}
				}
			}
		}
	}
}
