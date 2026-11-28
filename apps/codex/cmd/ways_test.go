// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"os"
	"reflect"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/desktop"
)

// waysWork is setup's work's access step asked in this process for the
// CYFR in the working directory, over the test's engine, with way as the
// way asked: what it answered, and how it ended.
func waysWork(t *testing.T, step string, way *desktop.WaysAsk) (*desktop.WaysAnswer, error) {
	t.Helper()
	dir, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	args := []string{workAccess, dir, step}
	if way != nil {
		raw, _ := json.Marshal(way)
		args = append(args, string(raw))
	}
	// The app holds the work's stdin open until it has answered: its end
	// is the work's one cancel.
	in, held := io.Pipe()
	defer held.Close()
	var out bytes.Buffer
	ran := runSetupWork(t.Context(), in, &out, args)
	lines := printedLines(&out)
	if len(lines) == 0 {
		t.Fatalf("setup's work said nothing, and ended %v", ran)
	}
	var end workMessage
	if err := json.Unmarshal([]byte(lines[len(lines)-1]), &end); err != nil {
		t.Fatal(err)
	}
	if ran != nil {
		return nil, ran
	}
	if end.Type != workDone || end.Ways == nil {
		t.Fatalf("setup's work ended %+v", end)
	}
	return end.Ways, nil
}

// The app's Ways in is cyfr access browser's own steps, in setup's work:
// it reads how CYFR is reached and the engine's kinds; it shows a change as
// the command shows it, taking no lock and changing nothing; it makes the
// change a person pressed under the lock, bound to the digests the preview
// showed, ending on the command's sentence; and a refusal is the engine's
// sentence, word for word.
func TestTheAppsWaysInAreCyfrAccessOwnSteps(t *testing.T) {
	s := newAccessProject(t)
	saved := lookupDomain
	t.Cleanup(func() { lookupDomain = saved })
	lookupDomain = func(context.Context, string) error { return nil }

	now, err := waysWork(t, desktop.WaysLook, nil)
	if err != nil {
		t.Fatal(err)
	}
	var kinds []desktop.WayKind
	for _, kind := range access.Browsers {
		kinds = append(kinds, desktop.WayKind{Kind: kind, Who: access.Describe(access.Head{Browser: kind}, "").Who, Options: access.Options(kind)})
	}
	want := desktop.WaysAnswer{Kind: access.BrowserNone, Private: projectPrivate(t), Kinds: kinds}
	if !reflect.DeepEqual(*now, want) {
		t.Fatalf("look answered %+v, want %+v", *now, want)
	}
	if got := access.Options(access.BrowserDomain); !reflect.DeepEqual(got, []string{"domain", "acme-email"}) {
		t.Errorf("domain takes %v", got)
	}
	if got := access.Options(access.BrowserProxy); !reflect.DeepEqual(got, []string{"domain", "publish"}) {
		t.Errorf("proxy takes %v", got)
	}

	way := desktop.WaysAsk{Kind: access.BrowserDomain, Domain: "cyfr.example.com", ACMEEmail: "ops@example.com"}
	shown, err := waysWork(t, desktop.WaysPreview, &way)
	if err != nil {
		t.Fatal(err)
	}
	reached := "by anyone on the internet, who still has to sign in, at https://cyfr.example.com, through ports 80 and 443 on this machine"
	if !reflect.DeepEqual(shown.Preview, []string{"CYFR will be reached " + reached + ".", "  Certificate email: none → ops@example.com"}) ||
		shown.Old == "" || shown.New == "" || shown.Error != "" || shown.Kind != access.BrowserNone {
		t.Fatalf("preview answered %+v", *shown)
	}
	if s.locks != 0 || len(s.switches) != 0 {
		t.Fatalf("a preview took %d locks and made %d switches", s.locks, len(s.switches))
	}

	way.Old, way.New = shown.Old, shown.New
	made, err := waysWork(t, desktop.WaysChange, &way)
	if err != nil {
		t.Fatal(err)
	}
	if made.Error != "" || !reflect.DeepEqual(made.Said, []string{"Done. CYFR is reached " + reached + "."}) ||
		made.Kind != access.BrowserDomain || made.Browser != "https://cyfr.example.com" || made.Private != projectPrivate(t) {
		t.Fatalf("the change answered %+v", *made)
	}
	if s.locks != 1 || len(s.switches) != 1 || s.switches[0].Target != (access.Target{Browser: access.BrowserDomain, Domain: "cyfr.example.com", ACMEEmail: "ops@example.com"}) ||
		s.switches[0].OldDigest != shown.Old || s.switches[0].NewDigest != shown.New {
		t.Fatalf("%d locks, switches %+v", s.locks, s.switches)
	}
	if holder := s.held(); holder != "" {
		t.Errorf("the lock is still held, by %s", holder)
	}

	// A change bound to that preview is stale now: how CYFR is reached
	// moved since it was shown.
	again, err := waysWork(t, desktop.WaysChange, &desktop.WaysAsk{Kind: access.BrowserNone, Old: shown.Old, New: shown.New})
	if err != nil {
		t.Fatal(err)
	}
	e, _ := openEngine(".")
	words, _ := e.Words()
	stale := access.Refuse("access_stale", map[string]string{"words": strings.Join(words.Sentences(), "; ")}).Message()
	if again.Error != stale || again.Said != nil || again.Kind != access.BrowserDomain {
		t.Fatalf("a stale change answered %+v, want the refusal %q", *again, stale)
	}

	// A machine that has not joined a tailnet is the engine's refusal: its
	// join is the command's.
	tailnet, err := waysWork(t, desktop.WaysPreview, &desktop.WaysAsk{Kind: access.BrowserTailnet})
	if err != nil {
		t.Fatal(err)
	}
	if want := access.Refuse("tailnet_not_joined", nil).Message(); tailnet.Error != want || tailnet.Preview != nil {
		t.Fatalf("tailnet answered %+v, want %q", *tailnet, want)
	}
}
