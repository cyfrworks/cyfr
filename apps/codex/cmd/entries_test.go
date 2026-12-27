// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"bytes"
	"encoding/json"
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

// contractRows is the least answer of operation's entry with its list
// field holding one row per given set: the full example's row with the
// set's fields put over it, as a server answers it.
func contractRows(t *testing.T, operation, entry, field string, rows ...map[string]any) string {
	t.Helper()
	var full map[string]any
	if err := json.Unmarshal([]byte(contractAnswer(t, operation, entry, "full", nil)), &full); err != nil {
		t.Fatal(err)
	}
	example, _ := full[field].([]any)
	if len(example) != 1 {
		t.Fatalf("%s's full %s answer holds no %s row", operation, entry, field)
	}
	listed := make([]any, 0, len(rows))
	for _, set := range rows {
		row := map[string]any{}
		for key, value := range example[0].(map[string]any) {
			row[key] = value
		}
		for key, value := range set {
			row[key] = value
		}
		listed = append(listed, row)
	}
	return contractAnswer(t, operation, entry, "least", map[string]any{field: listed})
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
	rows := contractRows(t, "entry.list", "rows", "entries",
		map[string]any{"entry_ref": "r:local.http:2.0.1", "kind": "r", "description": "Fetch pages"})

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
	srv = newCLIServer(t, "", contractRows(t, "entry.search", "results", "entries",
		map[string]any{"entry_ref": "r:local.http:2.0.1", "kind": "r", "description": "Fetch pages"}))
	if _, err := runCLI(t, srv, "search", "weather", "--kind", "t"); err != nil {
		t.Fatalf("cyfr search --kind t: %v", err)
	}
	if name, args := srv.call(0); name != "entry" ||
		!reflect.DeepEqual(args, map[string]any{"action": "search", "query": "weather", "kind": "t"}) {
		t.Errorf("cyfr search --kind t asked %s %v", name, args)
	}
}

// What comes with CYFR and is not installed is listed apart, with the
// installed version it is newer than and how to install it; a search that
// finds only such an entry has found something.
func TestListAndSearch_SayWhatComesWithCyfr(t *testing.T) {
	for _, c := range []struct{ operation, entry string }{
		{"entry.list", "rows"},
		{"entry.search", "results"},
	} {
		command := strings.TrimPrefix(c.operation, "entry.")
		args := []string{command}
		if command == "search" {
			args = append(args, "watch")
		}
		forgetFlags(t, command)
		answer := contractRows(t, c.operation, c.entry, "offered",
			map[string]any{"entry_ref": "r:local.pr-watch:1.0.0", "kind": "r", "description": "Follows checks", "held": nil},
			map[string]any{"entry_ref": "r:local.watch:1.1.0", "kind": "r", "description": "Tells time", "held": "1.0.0"})
		out, err := runCLI(t, newCLIServer(t, "", answer), args...)
		if err != nil {
			t.Fatalf("cyfr %s: %v", command, err)
		}
		squeezed := strings.Join(strings.Fields(out), " ")
		for _, want := range []string{
			"Comes with CYFR, not installed:",
			"r:local.pr-watch:1.0.0 reagent - Follows checks",
			"r:local.watch:1.1.0 reagent 1.0.0 Tells time",
			"'cyfr pull <reference>' installs one.",
		} {
			if !strings.Contains(squeezed, want) {
				t.Errorf("cyfr %s prints no %q:\n%s", command, want, out)
			}
		}
		if strings.Contains(out, "Nothing found.") {
			t.Errorf("cyfr %s says it found nothing:\n%s", command, out)
		}
	}
}

// Each row's VERSION is its own, whatever newer version of the entry is
// held or on the registry: "(remote)" on one not held, and the update a
// registry offers on the row of the newest held or of the newer one.
func TestSearch_EachRowsVersionIsItsOwn(t *testing.T) {
	row := func(version, local, remote string, held []any, update bool) map[string]any {
		fields := map[string]any{"entry_ref": "r:local.greeting:" + version, "kind": "r", "version": version,
			"local_version": local, "held_versions": held, "update_available": update}
		if remote != "" {
			fields["remote_latest"] = remote
		}
		return fields
	}
	for _, c := range []struct {
		row  map[string]any
		want string
	}{
		{row("0.1.0", "0.2.0", "", []any{"0.1.0"}, false), "0.1.0"},
		{row("0.2.0", "0.2.0", "", []any{"0.2.0"}, false), "0.2.0"},
		{row("0.1.0", "0.2.0", "0.3.0", []any{"0.1.0"}, true), "0.1.0"},
		{row("0.2.0", "0.2.0", "0.3.0", []any{"0.2.0"}, true), "0.2.0 → 0.3.0"},
		{row("0.3.0", "0.2.0", "0.3.0", []any{"0.2.0"}, true), "0.2.0 → 0.3.0"},
		{row("0.1.0", "0.2.0", "0.2.0", []any{}, false), "0.1.0 (remote)"},
	} {
		forgetFlags(t, "search")
		out, err := runCLI(t, newCLIServer(t, "", contractRows(t, "entry.search", "results", "entries", c.row)), "search", "greeting", "--versions")
		if err != nil {
			t.Fatalf("cyfr search greeting --versions: %v", err)
		}
		if want := c.row["entry_ref"].(string) + "  reagent  " + c.want + " "; !strings.Contains(out, want) {
			t.Errorf("%v printed no %q:\n%s", c.row, want, out)
		}
	}
}

// cyfr search says what the registry's half answered: a failed search's
// warning prints whatever the rows, and a registry that answered with
// nothing says so after the local rows. An embeddable search never asks
// the registry and says nothing of it.
func TestSearch_SaysWhatTheRegistryAnswered(t *testing.T) {
	const empty = "The registry lists nothing matching \"weather\"."
	for _, tc := range []struct {
		name, answer string
		args         []string
		want, never  []string
	}{
		{
			name:   "the registry failed and nothing here matches",
			answer: `{"entries":[],"total":0,"incomplete":true,"note":"INCOMPLETE RESULTS — 127.0.0.1:19 search failed: refused. Only local entries are shown.","offered":[]}`,
			want:   []string{"Nothing found.", "Warning: INCOMPLETE RESULTS — 127.0.0.1:19 search failed: refused. Only local entries are shown."},
			never:  []string{empty},
		},
		{
			name:   "the registry answered nothing and nothing here matches",
			answer: `{"entries":[],"total":0,"local_count":0,"remote_count":0,"offered":[]}`,
			want:   []string{"Nothing found.", empty},
			never:  []string{"Warning:"},
		},
		{
			name:   "the registry answered nothing beside a local row",
			answer: `{"entries":[{"entry_ref":"r:local.weather:0.1.0","kind":"r","description":"Forecasts","local_version":"0.1.0","remote_latest":null,"held_versions":["0.1.0"]}],"total":1,"offered":[]}`,
			want:   []string{"r:local.weather:0.1.0", empty},
		},
		{
			name:   "the registry answered a row",
			answer: `{"entries":[{"entry_ref":"r:alice.weather:1.0.0","kind":"r","description":"Forecasts","remote_latest":"1.0.0","held_versions":[]}],"total":1,"offered":[]}`,
			want:   []string{"r:alice.weather:1.0.0"},
			never:  []string{empty},
		},
		{
			name:   "the registry answered a row with no version of an entry held here",
			answer: `{"entries":[{"kind":"r","name":"weather","publisher":"alice","namespace_slug":"alice","remote_latest":null,"local_version":"1.0.0","remote_versions":[null],"entry_ref":"r:alice.weather","update_available":false,"held_versions":["1.0.0"]}],"total":1,"local_count":0,"remote_count":1,"offered":[]}`,
			want:   []string{"r:alice.weather"},
			never:  []string{empty},
		},
		{
			name:   "the registry answered a row with no version",
			answer: `{"entries":[{"kind":"r","name":"weather","publisher":"alice","namespace_slug":"alice","remote_latest":null,"local_version":null,"remote_versions":[null],"entry_ref":"r:alice.weather","update_available":false,"held_versions":[]}],"total":1,"local_count":0,"remote_count":1,"offered":[]}`,
			want:   []string{"r:alice.weather"},
			never:  []string{empty},
		},
		{
			name:   "an embeddable search never asked the registry",
			answer: `{"entries":[],"total":0,"offered":[]}`,
			args:   []string{"--embeddable"},
			want:   []string{"Nothing found."},
			never:  []string{empty},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			forgetFlags(t, "search")
			srv := newCLIServer(t, "", tc.answer)
			out, err := runCLI(t, srv, append([]string{"search", "weather"}, tc.args...)...)
			if err != nil {
				t.Fatalf("cyfr search weather: %v\n%s", err, out)
			}
			for _, w := range tc.want {
				if !strings.Contains(out, w) {
					t.Errorf("cyfr search weather does not print %q:\n%s", w, out)
				}
			}
			for _, n := range tc.never {
				if strings.Contains(out, n) {
					t.Errorf("cyfr search weather prints %q:\n%s", n, out)
				}
			}
		})
	}
}

// TestListAndSearch_Embeddable: --embeddable asks the entry tool for the
// reagents another may embed, and says nothing of it when not given.
func TestListAndSearch_Embeddable(t *testing.T) {
	rows := contractRows(t, "entry.list", "rows", "entries",
		map[string]any{"entry_ref": "r:local.indicators:0.1.0", "kind": "r", "description": "Averages"})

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
	srv = newCLIServer(t, "", contractRows(t, "entry.search", "results", "entries",
		map[string]any{"entry_ref": "r:local.indicators:0.1.0", "kind": "r", "description": "Averages"}))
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
	empty := `{"entries":[],"total":0,"offered":[]}`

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
	answer := contractAnswer(t, "entry.inspect", "entry", "least",
		map[string]any{"entry_ref": "r:local.indicators:0.1.0", "kind": "r", "digest": "sha256:716b"})
	out, err := runCLI(t, newCLIServer(t, "", answer), "inspect", "r:local.indicators:0.1.0")
	if err != nil {
		t.Fatalf("cyfr inspect: %v", err)
	}
	if want := fmt.Sprintf("%-20s %s", "digest:", "sha256:716b"); !slices.Contains(strings.Split(out, "\n"), want) {
		t.Errorf("cyfr inspect printed no line %q:\n%s", want, out)
	}
}

// A pull prints what CYFR answers it pulled: the reference it landed, the
// dependencies pulled with it, and each one that could not be pulled as a
// warning, never left out.
func TestPull_PrintsWhatCYFRPulled(t *testing.T) {
	answer := `{"status":"pulled","entry_ref":"r:acme.weather:1.2.0",` +
		`"pulled_dependencies":["r:acme.http:1.0.0"],"failed_pulls":["r:acme.geo:2.0.0"],` +
		`"optional_missing":["r:acme.maps:0.3.0"]}`
	srv := newCLIServer(t, "", answer)
	out, err := runCLI(t, srv, "pull", "r:acme.weather")
	if err != nil {
		t.Fatalf("cyfr pull: %v", err)
	}
	for _, want := range []string{
		"Pulled r:acme.weather:1.2.0.",
		"Pulled 1 dependency: r:acme.http:1.0.0",
		"Warning: 1 dependency could not be pulled: r:acme.geo:2.0.0",
		"Warning: 1 optional dependency not available: r:acme.maps:0.3.0",
	} {
		if !slices.Contains(strings.Split(out, "\n"), want) {
			t.Errorf("cyfr pull printed no line %q:\n%s", want, out)
		}
	}
	if _, args := srv.call(0); args["reference"] != "r:acme.weather" {
		t.Errorf("cyfr pull sent %v, want the reference as typed", args["reference"])
	}
}
