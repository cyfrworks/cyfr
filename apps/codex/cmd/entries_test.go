// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"fmt"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/ops"
	"github.com/spf13/pflag"
)

// forgetFlags puts every flag of the named commands back to its default,
// now and after the test.
func forgetFlags(t *testing.T, names ...string) {
	t.Helper()
	reset := func() {
		for _, name := range names {
			findCommand(t, name).Flags().VisitAll(func(f *pflag.Flag) {
				_ = f.Value.Set(f.DefValue)
				f.Changed = false
			})
		}
	}
	reset()
	t.Cleanup(reset)
}

// The root help's Entries group says what the Compendium, an entry, a
// reagent and a tincture are, in Prima.Glossary's sentences, before its
// commands; search and list say how a reference names its kind.
func TestHelpSaysTheEntriesWords(t *testing.T) {
	var out bytes.Buffer
	rootCmd.SetOut(&out)
	t.Cleanup(func() { rootCmd.SetOut(nil) })
	if err := customUsage(rootCmd); err != nil {
		t.Fatal(err)
	}
	help := out.String()
	at := strings.Index(help, "Entries:\n")
	if at < 0 {
		t.Fatalf("the help has no Entries group:\n%s", help)
	}
	group := help[at:]
	want := "Entries:\n"
	for _, word := range []string{"compendium", "entry", "reagent", "tincture"} {
		want += "  " + ops.Glossary[word] + "\n"
	}
	if !strings.HasPrefix(group, want+"\n  new ") {
		t.Errorf("the Entries group does not begin with its sentences:\n%s", group)
	}

	for _, c := range []string{"search", "list"} {
		if long := findCommand(t, c).Long; !strings.Contains(long, ops.Glossary["reference"]) {
			t.Errorf("cyfr %s --help does not say %q:\n%s", c, ops.Glossary["reference"], long)
		}
	}
}

// cyfr new names the kind by its word and asks entry.create for its
// letter; another word is refused before anything is asked.
func TestNew_AsksForTheKindsLetter(t *testing.T) {
	for word, kind := range map[string]string{"reagent": "r", "tincture": "t"} {
		forgetFlags(t, "new")
		srv := newCLIServer(t, "", `{"reference":"`+kind+`:local.my-api:0.1.0"}`)
		if _, err := runCLI(t, srv, "new", word, "my-api"); err != nil {
			t.Fatalf("cyfr new %s: %v", word, err)
		}
		want := map[string]any{"action": "create", "kind": kind, "name": "my-api", "version": "0.1.0"}
		if name, args := srv.call(0); name != "entry" || !reflect.DeepEqual(args, want) {
			t.Errorf("cyfr new %s asked %s %v, want entry %v", word, name, args, want)
		}
	}

	forgetFlags(t, "new")
	srv := newCLIServer(t, "")
	_, err := runCLI(t, srv, "new", "plugin", "my-api")
	if err == nil || err.Error() != `cyfr new makes a reagent or a tincture, not "plugin": cyfr new reagent <name> or cyfr new tincture <name>` {
		t.Errorf("cyfr new plugin answered %v", err)
	}
	if srv.count() != 0 {
		t.Errorf("cyfr new plugin asked the server %d times", srv.count())
	}
}

// --kind narrows list and search to one kind, and each row reads its kind
// as a word beside its reference.
func TestListAndSearch_ByKind(t *testing.T) {
	rows := `{"entries":[{"entry_ref":"r:local.http:2.0.1","kind":"r","description":"Fetch pages"}],"total":1}`

	forgetFlags(t, "list")
	srv := newCLIServer(t, "", rows)
	out, err := runCLI(t, srv, "list", "--kind", "r")
	if err != nil {
		t.Fatalf("cyfr list --kind r: %v", err)
	}
	if name, args := srv.call(0); name != "entry" || !reflect.DeepEqual(args, map[string]any{"action": "list", "kind": "r"}) {
		t.Errorf("cyfr list --kind r asked %s %v", name, args)
	}
	if !strings.Contains(out, "REFERENCE") || !strings.Contains(out, "KIND") ||
		!strings.Contains(out, "r:local.http:2.0.1  reagent  Fetch pages") {
		t.Errorf("cyfr list printed:\n%s", out)
	}

	forgetFlags(t, "search")
	srv = newCLIServer(t, "", rows)
	if _, err := runCLI(t, srv, "search", "weather", "--kind", "t"); err != nil {
		t.Fatalf("cyfr search --kind t: %v", err)
	}
	if name, args := srv.call(0); name != "entry" ||
		!reflect.DeepEqual(args, map[string]any{"action": "search", "query": "weather", "kind": "t"}) {
		t.Errorf("cyfr search --kind t asked %s %v", name, args)
	}
}

// TestListAndSearch_Embeddable: --embeddable asks the entry tool for the
// reagents another may embed, and says nothing of it when not given.
func TestListAndSearch_Embeddable(t *testing.T) {
	rows := `{"entries":[{"entry_ref":"r:local.indicators:0.1.0","kind":"r","description":"Averages"}],"total":1}`

	forgetFlags(t, "list")
	srv := newCLIServer(t, "", rows)
	if _, err := runCLI(t, srv, "list", "--embeddable"); err != nil {
		t.Fatalf("cyfr list --embeddable: %v", err)
	}
	if name, args := srv.call(0); name != "entry" ||
		!reflect.DeepEqual(args, map[string]any{"action": "list", "embeddable": true}) {
		t.Errorf("cyfr list --embeddable asked %s %v", name, args)
	}

	forgetFlags(t, "search")
	srv = newCLIServer(t, "", rows)
	if _, err := runCLI(t, srv, "search", "indicators", "--embeddable"); err != nil {
		t.Fatalf("cyfr search --embeddable: %v", err)
	}
	if name, args := srv.call(0); name != "entry" ||
		!reflect.DeepEqual(args, map[string]any{"action": "search", "query": "indicators", "embeddable": true}) {
		t.Errorf("cyfr search --embeddable asked %s %v", name, args)
	}
}

// An empty listing says nothing is installed only when nothing narrowed
// it: under --kind or --embeddable it says nothing installed matches.
func TestList_EmptySaysWhetherAFilterNarrowedIt(t *testing.T) {
	empty := `{"entries":[],"total":0}`

	forgetFlags(t, "list")
	out, err := runCLI(t, newCLIServer(t, "", empty), "list")
	if err != nil {
		t.Fatalf("cyfr list: %v", err)
	}
	if !strings.HasPrefix(out, "Nothing is installed.\n") || strings.Contains(out, "matches") {
		t.Errorf("cyfr list with nothing installed printed:\n%s", out)
	}

	for _, filter := range [][]string{{"--kind", "r"}, {"--embeddable"}, {"--kind", "t", "--embeddable"}} {
		forgetFlags(t, "list")
		out, err := runCLI(t, newCLIServer(t, "", empty), append([]string{"list"}, filter...)...)
		if err != nil {
			t.Fatalf("cyfr list %v: %v", filter, err)
		}
		if out != "Nothing installed matches the filter.\n" {
			t.Errorf("cyfr list %v with no match printed:\n%s", filter, out)
		}
	}
}

// cyfr inspect prints the entry's digest, the one a reagent's embeds pins
// a library at, from the entry tool's answer.
func TestInspect_PrintsTheDigest(t *testing.T) {
	forgetFlags(t, "inspect")
	answer := `{"entry_ref":"r:local.indicators:0.1.0","kind":"r","digest":"sha256:716b"}`
	out, err := runCLI(t, newCLIServer(t, "", answer), "inspect", "r:local.indicators:0.1.0")
	if err != nil {
		t.Fatalf("cyfr inspect: %v", err)
	}
	if want := fmt.Sprintf("%-20s %s", "digest:", "sha256:716b"); !slices.Contains(strings.Split(out, "\n"), want) {
		t.Errorf("cyfr inspect printed no line %q:\n%s", want, out)
	}
}
