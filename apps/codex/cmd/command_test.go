// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"testing"

	"github.com/spf13/cobra"
	"github.com/spf13/pflag"
)

// freshCommandLine has the command line be as a process of its own finds it, now and
// again when the test ends: cobra keeps what one run was given, each flag's value
// among it, to the next.
func freshCommandLine(t *testing.T) {
	t.Helper()
	var forget func(c *cobra.Command)
	forget = func(c *cobra.Command) {
		c.SetContext(nil)
		c.Flags().VisitAll(func(f *pflag.Flag) {
			if err := f.Value.Set(f.DefValue); err != nil {
				t.Errorf("--%s of %s does not take its default: %v", f.Name, c.CommandPath(), err)
			}
			f.Changed = false
		})
		for _, sub := range c.Commands() {
			forget(sub)
		}
	}
	fresh := func() {
		forget(rootCmd)
		rootCmd.SetArgs(nil)
	}
	fresh()
	t.Cleanup(fresh)
}

// What one run of the command line was given, the next is not: each command is given
// every flag it takes, and --help, so it does nothing.
func TestARunIsGivenNothingOfTheOneBefore(t *testing.T) {
	var walk func(c *cobra.Command)
	walk = func(c *cobra.Command) {
		for _, sub := range c.Commands() {
			walk(sub)
		}
		if c == rootCmd || c.DisableFlagParsing {
			return
		}
		args := append(strings.Fields(c.CommandPath())[1:], "--help")
		eachFlag := func(do func(*pflag.Flag)) {
			c.LocalFlags().VisitAll(do)
			rootCmd.PersistentFlags().VisitAll(do)
		}
		eachFlag(func(f *pflag.Flag) {
			switch kind := f.Value.Type(); {
			case f.Name == "help":
			case kind == "bool" && f.DefValue == "false":
				args = append(args, "--"+f.Name)
			case kind == "string":
				args = append(args, "--"+f.Name+"=given")
			default:
				t.Errorf("%s --%s is a %s of %s, which this test has nothing to give", c.CommandPath(), f.Name, kind, f.DefValue)
			}
		})
		t.Run(c.CommandPath(), func(t *testing.T) {
			if out, err := runCommand(t, t.Context(), args...); err != nil {
				t.Errorf("%v answered %v\n%s", args, err, out)
			}
		})
		eachFlag(func(f *pflag.Flag) {
			if f.Changed || f.Value.String() != f.DefValue {
				t.Errorf("%s: --%s is still %q", c.CommandPath(), f.Name, f.Value)
			}
		})
	}
	walk(rootCmd)
}

// runCommand runs the command line with args, as given, under ctx.
func runCommand(t *testing.T, ctx context.Context, args ...string) (string, error) {
	t.Helper()
	freshCommandLine(t)
	rootCmd.SetArgs(args)
	var err error
	out := captureStdout(t, func() { err = Execute(ctx) })
	return out, err
}

// standInStreams puts in, out and errOut in the place of this process's own streams,
// nil for one that stays, and answers what puts them back. No test does so but by
// it (TestTheStreamsAreStoodInForInOnePlace): the test program reports to os.Stdout
// and writes its coverage there last, so with another left behind it ends with an
// error and names no test. What has not been put back when the test ends is, and the
// test fails.
func standInStreams(t *testing.T, in, out, errOut *os.File) (back func()) {
	t.Helper()
	stdin, stdout, stderr := os.Stdin, os.Stdout, os.Stderr
	if in != nil {
		os.Stdin = in
	}
	if out != nil {
		os.Stdout = out
	}
	if errOut != nil {
		os.Stderr = errOut
	}
	back = sync.OnceFunc(func() { os.Stdin, os.Stdout, os.Stderr = stdin, stdout, stderr })
	t.Cleanup(func() {
		left := out != nil && os.Stdout == out || errOut != nil && os.Stderr == errOut || in != nil && os.Stdin == in
		back()
		if left {
			t.Error("the test ended with other streams in the place of the test program's own")
		}
	})
	return back
}

// captureStdout redirects os.Stdout+os.Stderr for the duration of fn and
// returns their combined output. Simplest way to snapshot renderWhoami
// since it writes to fmt.Println (stdout) and fmt.Fprintln(os.Stderr, ...). They
// are put back however fn ends, one that ends its goroutine included.
func captureStdout(t *testing.T, fn func()) string {
	t.Helper()
	var said [2]bytes.Buffer
	var ends [2]*os.File
	var read sync.WaitGroup
	for i := range ends {
		r, w, err := os.Pipe()
		if err != nil {
			t.Fatal(err)
		}
		ends[i] = w
		read.Go(func() {
			_, _ = io.Copy(&said[i], r)
			r.Close()
		})
	}
	func() {
		back := standInStreams(t, nil, ends[0], ends[1])
		defer func() {
			back()
			ends[0].Close()
			ends[1].Close()
		}()
		fn()
	}()
	read.Wait()
	return said[0].String() + said[1].String()
}

// The streams are stood in for by standInStreams alone, in every test of the
// module.
func TestTheStreamsAreStoodInForInOnePlace(t *testing.T) {
	var found []string
	err := filepath.WalkDir("..", func(path string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() || !strings.HasSuffix(path, "_test.go") {
			return err
		}
		file, err := parser.ParseFile(token.NewFileSet(), path, nil, 0)
		if err != nil {
			return err
		}
		for _, decl := range file.Decls {
			ast.Inspect(decl, func(n ast.Node) bool {
				assigned, is := n.(*ast.AssignStmt)
				if !is {
					return true
				}
				for _, to := range assigned.Lhs {
					field, is := to.(*ast.SelectorExpr)
					if !is {
						continue
					}
					if of, is := field.X.(*ast.Ident); is && of.Name == "os" && strings.HasPrefix(field.Sel.Name, "Std") {
						in := path
						if f, is := decl.(*ast.FuncDecl); is {
							in = f.Name.Name
						}
						if !slices.Contains(found, in) {
							found = append(found, in)
						}
					}
				}
				return true
			})
		}
		return nil
	})
	if err != nil || !slices.Equal(found, []string{"standInStreams"}) {
		t.Errorf("os's streams are assigned in %v (%v), want standInStreams alone", found, err)
	}
}

// A test that ends with its output still captured has the test program's own back.
func TestTheStreamsAreBackHoweverACommandEnds(t *testing.T) {
	stdout, stderr := os.Stdout, os.Stderr
	done := make(chan struct{})
	go func() {
		defer close(done)
		captureStdout(t, runtime.Goexit)
	}()
	<-done
	if os.Stdout != stdout || os.Stderr != stderr {
		t.Fatal("a command that ended midway left its streams behind")
	}
	// More than a pipe holds.
	if said := captureStdout(t, func() { fmt.Print(strings.Repeat("a", 1<<17)) }); len(said) != 1<<17 {
		t.Errorf("of %d bytes %d were read", 1<<17, len(said))
	}
}
