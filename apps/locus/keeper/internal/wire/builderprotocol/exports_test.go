// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builderprotocol

import (
	"go/ast"
	"go/build"
	"go/importer"
	"go/parser"
	"go/token"
	"go/types"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// checkPackages are the packages whose checks decide what the builds
// wire admits and writes, what the builds role's settings accept and
// what a build is given and answers: this one, the path grammar, the
// keeper protocol, the role's settings, the shared header verify, the
// athanor grammar, and the builder (its output archive's reader, a
// build's environment, the WIT it compiles against).
var checkPackages = []string{".", "../pathsafety", "../../protocol", "../../role", "../macenvelope", "../locuspool", "../../builds"}

// sentinels are the one exception: each package's error values, which a
// caller compares and nothing reads to decide what is admitted. Assigning
// one fails a request closed, never lets one in, as Go's own are.
var sentinels = map[string][]string{
	"../macenvelope": {"ErrBadMAC", "ErrMalformed", "ErrNoKey", "ErrOutsideWindow", "ErrUnknownVersion", "ErrUnsealable"},
	"../locuspool":   {"ErrBadMAC", "ErrDeclared", "ErrMalformed", "ErrOutsideWindow", "ErrRead", "ErrUnknownHome", "ErrVersion"},
}

// No check of these packages reads a value another package can change. A
// package-level variable is exported by none of them but the sentinels:
// another package could assign or append to one and so widen a check that
// reads it (a kind appended to the keeper's kinds made EncodeRefusal write
// a no_memory line a home refuses). That rule is one of syntax, so it reads
// every non-test Go file of each package's folder, whatever its build
// constraints.
func TestNoCheckPackageExportsAVariableButItsSentinels(t *testing.T) {
	for _, dir := range checkPackages {
		entries, err := os.ReadDir(dir)
		if err != nil {
			t.Fatal(err)
		}
		seen := map[string]bool{}
		for _, e := range entries {
			name := e.Name()
			if !strings.HasSuffix(name, ".go") || strings.HasSuffix(name, "_test.go") {
				continue
			}
			file, err := parser.ParseFile(token.NewFileSet(), filepath.Join(dir, name), nil, parser.SkipObjectResolution)
			if err != nil {
				t.Fatal(err)
			}
			for _, decl := range file.Decls {
				if gen, ok := decl.(*ast.GenDecl); ok && gen.Tok == token.VAR {
					for _, spec := range gen.Specs {
						for _, id := range spec.(*ast.ValueSpec).Names {
							if id.IsExported() {
								seen[id.Name] = true
							}
						}
					}
				}
			}
		}
		exported := slices.Sorted(maps.Keys(seen))
		if allowed := sentinels[dir]; !slices.Equal(exported, allowed) {
			t.Errorf("%s exports the variables %q; only its sentinel errors %q may be", dir, exported, allowed)
		}
	}
}

// buildTags are the builds the packages are compiled in: the default and
// the directlaunch one the keeper's launch tests use.
var buildTags = [][]string{nil, {"directlaunch"}}

// No exported function or method of these packages returns a
// package-level slice, map or pointer as it is, which a caller could
// change in place. Types decide what a variable is, so each package is
// type-checked in each of buildTags.
//
// What it holds: a return of the variable itself, its address, or a slice
// of it (an array's too). What it does not: a struct returned by value
// that shares a slice, a field selector, an unexported helper's return or
// a local alias of the variable. None of those exists in these packages
// today, and no analysis is built for them.
func TestNoCheckPackageHandsOutAPackageValueUncopied(t *testing.T) {
	saved := build.Default.BuildTags
	t.Cleanup(func() { build.Default.BuildTags = saved })
	for _, tags := range buildTags {
		// The source importer reads build.Default, so the dependencies are
		// built with the same tags.
		build.Default.BuildTags = tags
		imports := importer.ForCompiler(token.NewFileSet(), "source", nil)
		for _, dir := range checkPackages {
			fset := token.NewFileSet()
			var files []*ast.File
			built, err := build.Default.ImportDir(dir, 0)
			if err != nil {
				t.Fatal(err)
			}
			for _, name := range built.GoFiles {
				file, err := parser.ParseFile(fset, filepath.Join(dir, name), nil, parser.SkipObjectResolution)
				if err != nil {
					t.Fatal(err)
				}
				files = append(files, file)
			}
			info := &types.Info{Uses: map[*ast.Ident]types.Object{}}
			pkg, err := (&types.Config{Importer: imports}).Check(dir, fset, files, info)
			if err != nil {
				t.Fatalf("%s %v does not type-check: %v", dir, tags, err)
			}
			for _, file := range files {
				for _, decl := range file.Decls {
					fn, ok := decl.(*ast.FuncDecl)
					if !ok || !fn.Name.IsExported() || fn.Body == nil {
						continue
					}
					ast.Inspect(fn.Body, func(n ast.Node) bool {
						if _, nested := n.(*ast.FuncLit); nested {
							return false
						}
						ret, ok := n.(*ast.ReturnStmt)
						if !ok {
							return true
						}
						for _, result := range ret.Results {
							if v := handedOut(info, pkg, result); v != nil {
								t.Errorf("%s %v: %s returns the package's %s %s uncopied", fset.Position(ret.Pos()), tags, fn.Name.Name, kindOf(v.Type()), v.Name())
							}
						}
						return true
					})
				}
			}
		}
	}
}

// handedOut is the package-level variable of a slice, map or pointer
// that expr gives out as it is: the variable, its address, or a slice of
// it (an array's too).
func handedOut(info *types.Info, pkg *types.Package, expr ast.Expr) *types.Var {
	sliced := false
	for {
		switch e := expr.(type) {
		case *ast.ParenExpr:
			expr = e.X
			continue
		case *ast.UnaryExpr:
			if e.Op == token.AND {
				if v := packageVar(info, pkg, e.X); v != nil {
					return v
				}
			}
			return nil
		case *ast.SliceExpr:
			expr, sliced = e.X, true
			continue
		}
		break
	}
	v := packageVar(info, pkg, expr)
	if v == nil {
		return nil
	}
	if _, array := v.Type().Underlying().(*types.Array); kindOf(v.Type()) == "" && !(sliced && array) {
		return nil
	}
	return v
}

func packageVar(info *types.Info, pkg *types.Package, expr ast.Expr) *types.Var {
	id, ok := expr.(*ast.Ident)
	if !ok {
		return nil
	}
	v, ok := info.Uses[id].(*types.Var)
	if !ok || v.Parent() != pkg.Scope() {
		return nil
	}
	return v
}

func kindOf(t types.Type) string {
	switch t.Underlying().(type) {
	case *types.Slice:
		return "slice"
	case *types.Map:
		return "map"
	case *types.Pointer:
		return "pointer"
	}
	return ""
}
