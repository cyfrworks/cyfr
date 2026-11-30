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
	"path/filepath"
	"slices"
	"testing"
)

// checkPackages are the packages whose checks decide what the builds
// wire admits and writes, and what the builds role's settings accept:
// this one, the path grammar, the keeper protocol, the role's settings,
// the shared header verify and the athanor grammar.
var checkPackages = []string{".", "../pathsafety", "../../protocol", "../../role", "../macenvelope", "../locuspool"}

// sentinels are the one exception: each package's error values, which a
// caller compares and nothing reads to decide what is admitted. Assigning
// one fails a request closed, never lets one in, as Go's own are.
var sentinels = map[string][]string{
	"../macenvelope": {"ErrBadMAC", "ErrMalformed", "ErrNoKey", "ErrOutsideWindow", "ErrUnknownVersion", "ErrUnsealable"},
	"../locuspool":   {"ErrBadMAC", "ErrMalformed", "ErrOutsideWindow", "ErrVersion"},
}

// No check of these packages reads a value another package can change. A
// package-level variable is exported by none of them but the sentinels:
// another package could assign or append to one and so widen a check that
// reads it (a kind appended to the keeper's kinds made EncodeRefusal write
// a no_memory line Prima refuses). And no exported function or method
// returns a package-level slice, map or pointer as it is, which a caller
// could change in place: a value read outside its package is a constant
// or a fresh copy.
func TestNoCheckReadsAVariableAnotherPackageCanAssign(t *testing.T) {
	imports := importer.ForCompiler(token.NewFileSet(), "source", nil)
	for _, dir := range checkPackages {
		fset := token.NewFileSet()
		var files []*ast.File
		// The files this build compiles, its constraints applied.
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
			t.Fatalf("%s does not type-check: %v", dir, err)
		}

		var exported []string
		for _, name := range pkg.Scope().Names() {
			if v, ok := pkg.Scope().Lookup(name).(*types.Var); ok && v.Exported() {
				exported = append(exported, name)
			}
		}
		if allowed := sentinels[dir]; !slices.Equal(exported, allowed) {
			t.Errorf("%s exports the variables %q; only its sentinel errors %q may be", dir, exported, allowed)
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
							t.Errorf("%s: %s returns the package's %s %s uncopied", fset.Position(ret.Pos()), fn.Name.Name, kindOf(v.Type()), v.Name())
						}
					}
					return true
				})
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
