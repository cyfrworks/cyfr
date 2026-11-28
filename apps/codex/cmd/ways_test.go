// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/desktop"
	"github.com/cyfr/codex/internal/shell"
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

// staleNow is the engine's refusal of a change shown before how CYFR is
// reached moved to what the working directory's .env says now, as a
// change to target reads it.
func staleNow(t *testing.T, target access.Target) string {
	t.Helper()
	e, err := openEngine(".")
	if err != nil {
		t.Fatal(err)
	}
	p, err := e.Preview(t.Context(), target, "")
	if err != nil {
		t.Fatal(err)
	}
	return access.Stale(p.OldWords).Message()
}

// The app's Ways in is cyfr access browser's own steps, in setup's work:
// it reads how CYFR is reached and the engine's kinds; it shows a change as
// the command shows it, taking no lock and changing nothing; it makes the
// change a person pressed under the lock, bound to the digests and lines
// the preview showed, ending on the command's sentence; and a refusal is
// the engine's sentence, word for word.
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

	way := desktop.WaysAsk{Way: desktop.Way{Kind: access.BrowserDomain, Domain: "cyfr.example.com", ACMEEmail: "ops@example.com"}}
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

	way.Old, way.New, way.Lines = shown.Old, shown.New, shown.Preview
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
	again, err := waysWork(t, desktop.WaysChange, &desktop.WaysAsk{Way: desktop.Way{Kind: access.BrowserNone}, Old: shown.Old, New: shown.New, Lines: shown.Preview})
	if err != nil {
		t.Fatal(err)
	}
	stale := staleNow(t, access.Target{Browser: access.BrowserNone})
	if again.Error != stale || again.Said != nil || again.Kind != access.BrowserDomain || len(s.switches) != 1 {
		t.Fatalf("a stale change answered %+v, want the refusal %q", *again, stale)
	}

	// A machine that has not joined a tailnet is the engine's refusal: its
	// join is the command's.
	tailnet, err := waysWork(t, desktop.WaysPreview, &desktop.WaysAsk{Way: desktop.Way{Kind: access.BrowserTailnet}})
	if err != nil {
		t.Fatal(err)
	}
	if want := access.Refuse("tailnet_not_joined", nil).Message(); tailnet.Error != want || tailnet.Preview != nil {
		t.Fatalf("tailnet answered %+v, want %q", *tailnet, want)
	}
}

// What a preview lists of what an address change breaks follows the
// command's confirmed rule (setUpAt), and the change works it out again
// under the lock: a change shown before CYFR first booted, with no list,
// and confirmed once it has booted, when the list applies, is the
// engine's stale refusal, nothing switched; what recovery printed first is
// said with it.
func TestAChangeWhoseListMovedSinceItWasShownIsRefused(t *testing.T) {
	s := newAccessProject(t)
	s.addressChanges = []string{"Every browser signs in again."}
	way := desktop.WaysAsk{Way: desktop.Way{Kind: access.BrowserDomain, Domain: "cyfr.example.com"}}
	shown, err := waysWork(t, desktop.WaysPreview, &way)
	if err != nil {
		t.Fatal(err)
	}
	if len(shown.Preview) != 1 || shown.Error != "" {
		t.Fatalf("before a first boot the preview showed %q", shown.Preview)
	}
	// CYFR boots, and someone may be set up at the old address.
	if err := os.MkdirAll("data", 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join("data", "cyfr.db"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	listed, err := waysWork(t, desktop.WaysPreview, &way)
	if err != nil {
		t.Fatal(err)
	}
	if len(listed.Preview) < 3 || listed.Preview[1] != "The address changes, so:" {
		t.Fatalf("once booted the preview showed %q", listed.Preview)
	}
	s.resume = []access.Receipt{okReceipt("switch")}
	way.Old, way.New, way.Lines = shown.Old, shown.New, shown.Preview
	made, err := waysWork(t, desktop.WaysChange, &way)
	if err != nil {
		t.Fatal(err)
	}
	if want := staleNow(t, access.Target{Browser: access.BrowserDomain, Domain: "cyfr.example.com"}); made.Error != want || len(s.switches) != 0 {
		t.Fatalf("a change whose list moved answered %+v after %d switches, want %q", *made, len(s.switches), want)
	}
	if len(made.Said) != 1 || !strings.HasPrefix(made.Said[0], "Recovered: ") {
		t.Fatalf("what recovery printed was said as %q", made.Said)
	}
	// The lines now shown are made.
	way.Lines = listed.Preview
	if made, err = waysWork(t, desktop.WaysChange, &way); err != nil || made.Error != "" || len(s.switches) != 1 {
		t.Fatalf("the change shown now answered %+v, %v, after %d switches", made, err, len(s.switches))
	}
}

// A change is made only with this computer's own Docker answering, as
// setup's run requires, in setup's sentence, before anything is recovered
// or written; and once asked it runs to its end though the app quit: the
// work's stdin closed, its one cancel, is not heeded.
func TestAChangeNeedsDockerHereAndOutlivesTheApp(t *testing.T) {
	s := newAccessProject(t)
	saved := machine
	t.Cleanup(func() { machine = saved })
	way := desktop.WaysAsk{Way: desktop.Way{Kind: access.BrowserDomain, Domain: "cyfr.example.com"}}
	shown, err := waysWork(t, desktop.WaysPreview, &way)
	if err != nil {
		t.Fatal(err)
	}
	way.Old, way.New, way.Lines = shown.Old, shown.New, shown.Preview

	machine.dockerHere = func(context.Context) (bool, error) { return false, nil }
	made, err := waysWork(t, desktop.WaysChange, &way)
	if err != nil {
		t.Fatal(err)
	}
	want := "Docker here runs containers on another computer, so CYFR cannot be set up on this one with it. Nothing was written"
	if made.Error != want || s.locks != 0 || len(s.switches) != 0 {
		t.Fatalf("with Docker elsewhere the change answered %+v after %d locks and %d switches", *made, s.locks, len(s.switches))
	}
	machine = saved

	// The app quit as the change began: the work's stdin is closed, and
	// its cancel heard before the change's first step.
	dir, _ := os.Getwd()
	raw, _ := json.Marshal(way)
	var out bytes.Buffer
	quit, cancel := context.WithCancel(t.Context())
	cancel()
	if err := runSetupWork(quit, strings.NewReader(""), &out, []string{workAccess, dir, desktop.WaysChange, string(raw)}); err != nil {
		t.Fatal(err)
	}
	if len(s.switches) != 1 || accessOf(t) != access.BrowserDomain {
		t.Fatalf("a change whose app quit made %d switches; .env holds %s\n%s", len(s.switches), accessOf(t), out.String())
	}
}

// When setup's work ends without answering after a change began, the
// person reads the engine's own uncertain outcome, which names cyfr access
// --resume; work that never began changed nothing, and says so as the app
// saw it.
func TestAChangeWhoseWorkDiedIsTheEnginesUncertainOutcome(t *testing.T) {
	saved := startWork
	t.Cleanup(func() { startWork = saved })
	startWork = func(context.Context, []string) (workBegin, error) {
		return func() (*workProcess, error) {
			_, in := io.Pipe()
			return &workProcess{in: in, out: strings.NewReader(""), wait: func() error { return errors.New("signal: killed") }, kill: func() {}}, nil
		}, nil
	}
	ask := desktop.WaysAsk{Step: desktop.WaysChange, Way: desktop.Way{Kind: access.BrowserNone}, Old: "a", New: "b"}
	got := waysOf(t.Context(), shell.NewWork(t.Context()), t.TempDir(), ask)
	want := access.Refuse("access_outcome_unknown", map[string]string{"reason": "setup's work ended before it finished (signal: killed)"}).Message()
	if got.Error != want || got.Kinds != nil {
		t.Fatalf("a change whose work died answered %+v, want %q", got, want)
	}
	// A reading that died is no change's outcome.
	if got := waysOf(t.Context(), shell.NewWork(t.Context()), t.TempDir(), desktop.WaysAsk{Step: desktop.WaysLook}); got.Error == want {
		t.Fatalf("a look whose work died answered %q", got.Error)
	}
	startWork = func(context.Context, []string) (workBegin, error) { return nil, errors.New("no program") }
	if got := waysOf(t.Context(), shell.NewWork(t.Context()), t.TempDir(), ask); got.Error == want || got.Error == "" {
		t.Fatalf("a change whose work never began answered %q", got.Error)
	}
}
