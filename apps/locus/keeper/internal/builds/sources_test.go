// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"bytes"
	"errors"
	"go/ast"
	"go/constant"
	"go/format"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"testing/fstest"

	"github.com/cyfr/locus/keeper/internal/builds/sourcesgen"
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

// failingWriter refuses every write, as a closed or full output does.
type failingWriter struct{}

func (failingWriter) Write([]byte) (int, error) { return 0, errors.New("the output is closed") }

// A write of builds-sources that fails is said on its standard error and
// exits nonzero, in both forms: the image's Cargo seed trusts its status.
func TestBuildsSourcesExitsNonzeroWhenItsWriteFails(t *testing.T) {
	for _, args := range [][]string{nil, {"Cargo.toml"}} {
		var errs bytes.Buffer
		if code := SourcesMain(args, failingWriter{}, &errs); code != exitWrite ||
			!strings.Contains(errs.String(), "the output is closed") {
			t.Errorf("builds-sources %q with a failing output exited %d, saying %q", args, code, errs.String())
		}
	}
}

// sources_gen.go is the render of the repository's wit/ as it is on disk and
// of the Cargo.toml template: a WIT file edited, added or taken away, or
// another template, fails here until `go generate` has written it again.
func TestTheSourcesAreTheRenderOfWitAndTheTemplate(t *testing.T) {
	want, err := sourcesgen.Render(os.DirFS(sourcesgen.Wit))
	if err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile("sources_gen.go")
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != want {
		t.Error("sources_gen.go is not the render of wit/ and sourcesgen/Cargo.toml.template: run `go generate` in apps/locus/keeper/internal/builds")
	}
	if Template != sourcesgen.Template {
		t.Errorf("a build is given the Cargo.toml\n%s\nand not the template\n%s", Template, sourcesgen.Template)
	}
	disk, err := os.ReadDir(sourcesgen.Wit)
	if err != nil {
		t.Fatal(err)
	}
	if len(disk) != len(wit) {
		t.Fatalf("a build is given %d WIT files, and wit/ holds %d", len(wit), len(disk))
	}
	for i, file := range disk {
		text, err := os.ReadFile(filepath.Join(sourcesgen.Wit, file.Name()))
		if err != nil {
			t.Fatal(err)
		}
		if wit[i].Path != "wit/deps/cyfr-host/"+file.Name() || wit[i].Text != string(text) {
			t.Errorf("%s is not wit/%s", wit[i].Path, file.Name())
		}
	}
}

// Each file of wit/ is in the render, in byte order and with its bytes as Go
// reads them back, and one that no build would be given is refused, by name.
func TestTheRenderHoldsEveryFileOfWit(t *testing.T) {
	odd := "a \"quote\", a \\, a\ttab,\r\x01\x7f and ünïcode ✓\n\nwith no end"
	text, err := sourcesgen.Render(fstest.MapFS{"b.wit": {Data: []byte("b\n")}, "a.wit": {Data: []byte(odd)}, "empty.wit": {}})
	if err != nil {
		t.Fatal(err)
	}
	file, err := parser.ParseFile(token.NewFileSet(), "sources_gen.go", text, 0)
	if err != nil {
		t.Fatal(err)
	}
	if formatted, err := format.Source([]byte(text)); err != nil || string(formatted) != text {
		t.Errorf("the render is not as gofmt leaves it (%v)", err)
	}
	var said []string
	ast.Inspect(file, func(n ast.Node) bool {
		if pair, ok := n.(*ast.KeyValueExpr); ok {
			said = append(said, constant.StringVal(valueOf(t, pair.Value)))
			return false
		}
		return true
	})
	want := []string{"wit/deps/cyfr-host/a.wit", odd, "wit/deps/cyfr-host/b.wit", "b\n", "wit/deps/cyfr-host/empty.wit", ""}
	if !slices.Equal(said, want) {
		t.Errorf("the render says %q, want %q", said, want)
	}
	for name, files := range map[string]fstest.MapFS{
		"deps":      {"a.wit": {}, "deps/b.wit": {}},
		"README.md": {"a.wit": {}, "README.md": {}},
	} {
		if _, err := sourcesgen.Render(files); err == nil || !strings.Contains(err.Error(), "wit/"+name+" ") {
			t.Errorf("wit/%s answered %v", name, err)
		}
	}
	if _, err := sourcesgen.Render(fstest.MapFS{}); err == nil {
		t.Error("a wit/ that holds nothing was rendered")
	}
}

// valueOf is the constant a render's expression comes to.
func valueOf(t *testing.T, e ast.Expr) constant.Value {
	t.Helper()
	switch e := e.(type) {
	case *ast.BasicLit:
		return constant.MakeFromLiteral(e.Value, e.Kind, 0)
	case *ast.BinaryExpr:
		return constant.BinaryOp(valueOf(t, e.X), e.Op, valueOf(t, e.Y))
	}
	t.Fatalf("the render holds a %T", e)
	return nil
}
