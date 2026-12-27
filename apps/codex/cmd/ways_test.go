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
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/desktop"
	"github.com/cyfr/codex/internal/setup"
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
	// The link init turned on is read under the lock, from a server that
	// does not answer here.
	unanswered := &desktop.WaysLink{State: access.LinkOn, Why: "The link is on, but not connected yet (the server did not answer: this test set up no fake docker). Open Ways in again in a minute; Open CYFR starts CYFR if it is stopped."}
	want := desktop.WaysAnswer{Kind: access.BrowserNone, Private: projectPrivate(t), Kinds: kinds, Link: unanswered}
	if !reflect.DeepEqual(*now, want) || s.locks != 1 {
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
	if s.locks != 1 || len(s.switches) != 0 {
		t.Fatalf("a preview took %d locks and made %d switches", s.locks-1, len(s.switches))
	}

	way.Old, way.New, way.Lines = shown.Old, shown.New, shown.Preview
	made, err := waysWork(t, desktop.WaysChange, &way)
	if err != nil {
		t.Fatal(err)
	}
	if made.Error != "" || !reflect.DeepEqual(made.Said, []string{"Done. CYFR is reached " + reached + "."}) ||
		made.Kind != access.BrowserDomain || made.Browser != "https://cyfr.example.com" || made.Private != projectPrivate(t) || !reflect.DeepEqual(made.Link, unanswered) {
		t.Fatalf("the change answered %+v", *made)
	}
	// The change's lock, then its read of the link's.
	if s.locks != 3 || len(s.switches) != 1 || s.switches[0].Target != (access.Target{Browser: access.BrowserDomain, Domain: "cyfr.example.com", ACMEEmail: "ops@example.com"}) ||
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
// or written.
func TestAChangeNeedsDockerHere(t *testing.T) {
	s := newAccessProject(t)
	saved := machine
	t.Cleanup(func() { machine = saved })
	way := shownWay(t, desktop.Way{Kind: access.BrowserDomain, Domain: "cyfr.example.com"})
	machine.dockerHere = func(context.Context) (bool, error) { return false, nil }
	made, err := waysWork(t, desktop.WaysChange, &way)
	if err != nil {
		t.Fatal(err)
	}
	want := "Docker here runs containers on another computer, so CYFR cannot be set up on this one with it. Nothing was written"
	if made.Error != want || s.locks != 0 || len(s.switches) != 0 || !reflect.DeepEqual(made.Link, &desktop.WaysLink{State: access.LinkOn}) {
		t.Fatalf("with Docker elsewhere the change answered %+v after %d locks and %d switches", *made, s.locks, len(s.switches))
	}
}

// shownWay is the change to way as the app's preview shows it, with its
// digests and lines, in the working directory.
func shownWay(t *testing.T, way desktop.Way) desktop.WaysAsk {
	t.Helper()
	ask := desktop.WaysAsk{Way: way}
	shown, err := waysWork(t, desktop.WaysPreview, &ask)
	if err != nil || shown.Error != "" {
		t.Fatalf("the preview answered %+v, %v", shown, err)
	}
	ask.Old, ask.New, ask.Lines = shown.Old, shown.New, shown.Preview
	return ask
}

// changeQuitting is the app's change of way in setup's work in the
// working directory, whose cancel, its stdin's end as the app quits, is
// handed to arm, which hears it at the stage it names.
func changeQuitting(t *testing.T, way desktop.WaysAsk, arm func(quit func())) error {
	t.Helper()
	dir, _ := os.Getwd()
	raw, _ := json.Marshal(way)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	arm(cancel)
	var out bytes.Buffer
	in, held := io.Pipe()
	defer held.Close()
	return runSetupWork(ctx, in, &out, []string{workAccess, dir, desktop.WaysChange, string(raw)})
}

// Until the change holds the lock a quit stops it with nothing recovered
// or written, a stalled Docker question included; from recovery on, the
// first step that may write, a quit stops nothing and the change is made.
func TestAChangeHeedsAQuitOnlyUntilItHoldsTheLock(t *testing.T) {
	s := newAccessProject(t)
	saved := machine
	t.Cleanup(func() { machine = saved })
	way := shownWay(t, desktop.Way{Kind: access.BrowserDomain, Domain: "cyfr.example.com"})

	ended := make(chan error, 1)
	go func() {
		ended <- changeQuitting(t, way, func(quit func()) {
			machine.reachable = func(ctx context.Context) bool {
				quit()
				<-ctx.Done()
				return false
			}
		})
	}()
	select {
	case <-ended:
	case <-time.After(10 * time.Second):
		t.Fatal("a change stalled on Docker outlived the app's quit")
	}
	if s.locks != 0 || len(s.switches) != 0 || accessOf(t) != access.BrowserNone {
		t.Fatalf("a change quit on Docker's question took %d locks and made %d switches", s.locks, len(s.switches))
	}
	machine = saved

	if err := changeQuitting(t, way, func(quit func()) { s.resuming = quit }); err != nil {
		t.Fatal(err)
	}
	if len(s.switches) != 1 || accessOf(t) != access.BrowserDomain {
		t.Fatalf("a change whose app quit in recovery made %d switches; .env holds %s", len(s.switches), accessOf(t))
	}
}

// A CYFR that booted and waits for its first person: the preview, which
// cannot read cyfr's log without the lock, lists what an address change
// breaks; the change, which reads under the lock that no one is set up,
// would list nothing, and is made all the same.
func TestAChangeShownWithAListThatNoLongerAppliesIsMade(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.edit(".env", scenarioEnv)
	s.engine.addressChanges = []string{"Every browser signs in again."}
	s.answer("ps.out", "c0ffee\n")
	s.answer("inspect.out", "2026-10-28T00:01:02.123456789Z\n")
	s.answer("logs.out", "booting\n[Cyfr] Not set up: no one is set up on this CYFR yet.\n")
	s.answer("logs.exit", "0")
	stubLauncher(t, true, nil)
	way := shownWay(t, desktop.Way{Kind: access.BrowserNone})
	if !slices.Contains(way.Lines, "The address changes, so:") {
		t.Fatalf("the preview, without the lock, showed %q", way.Lines)
	}
	made, err := waysWork(t, desktop.WaysChange, &way)
	if err != nil {
		t.Fatal(err)
	}
	if made.Error != "" || len(s.engine.switches) != 1 {
		t.Fatalf("a change shown with a list that no longer applies answered %+v after %d switches", *made, len(s.engine.switches))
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

// The app's Ways in shows the link and turns it off or on as cyfr access
// link shows and turns it: a look reads the link the server holds under
// the lock, with the line that says what to do with it and its QR code's
// modules, the setup link while no one is set up there, and why there is
// none while the server holds none; a link that is off is read without
// the lock. The switch is shown as the command shows it, taking no lock,
// and made under the lock bound to the digests and lines shown, through
// the engine's one switch of the link alone, ending on the command's
// sentences; a change bound to another preview is the engine's stale
// refusal, nothing switched.
func TestWaysInTurnsTheLinkOffAndOnThroughTheEngine(t *testing.T) {
	s := linkScenario(t, "")
	l := serverLink(t)
	s.answer("rpc.out", linkText(l))
	s.answer("logs.out", "booting\n")
	s.engine.status = access.Status{Containers: []access.Container{{Service: "cyfr", Name: "p-cyfr-1", State: "running"}}}
	reached := "by anyone on the internet, who still has to sign in, at https://cyfr.example.com, through ports 80 and 443 on this machine"
	shownLink := func(line, text string) *desktop.WaysLink {
		t.Helper()
		size, path, err := setup.QRPath(text)
		if err != nil {
			t.Fatal(err)
		}
		return &desktop.WaysLink{State: access.LinkOn, Line: line, Text: text, Size: size, Path: path}
	}

	logged := len(s.log())
	now, err := waysWork(t, desktop.WaysLook, nil)
	if err != nil {
		t.Fatal(err)
	}
	if want := shownLink(linkLine, l.String()); !reflect.DeepEqual(now.Link, want) {
		t.Fatalf("look showed the link %+v, want %+v", now.Link, want)
	}
	// The look reads the link under the lock and recovers nothing: a change
	// a command lost is left to a command, which says what it recovered.
	if looked := s.log()[logged:]; !slices.Contains(looked, "ENGINE lock access link show") || slices.Contains(looked, "ENGINE resume") {
		t.Fatalf("the look did\n%s", strings.Join(looked, "\n"))
	}

	off := desktop.WaysAsk{Way: desktop.Way{Link: access.LinkOff}}
	shown, err := waysWork(t, desktop.WaysPreview, &off)
	if err != nil {
		t.Fatal(err)
	}
	locks := s.engine.locks
	if !reflect.DeepEqual(shown.Preview, []string{"CYFR will be reached " + reached + ".", "  Link for the CYFR app: on → off"}) ||
		shown.Old == "" || shown.New == "" || shown.Error != "" || shown.Link != nil || len(s.engine.switches) != 0 {
		t.Fatalf("the switch's preview answered %+v after switches %+v", *shown, s.engine.switches)
	}

	// A change bound to another preview's lines is stale: nothing switched.
	stale := off
	stale.Old, stale.New, stale.Lines = shown.Old, shown.New, []string{"CYFR will be reached from this computer."}
	refused, err := waysWork(t, desktop.WaysChange, &stale)
	if err != nil {
		t.Fatal(err)
	}
	if want := staleNow(t, access.Target{Browser: access.BrowserDomain, Domain: "cyfr.example.com", Link: access.LinkOff}); refused.Error != want || len(s.engine.switches) != 0 {
		t.Fatalf("a change bound to other lines answered %+v after switches %+v, want %q", *refused, s.engine.switches, want)
	}

	off.Old, off.New, off.Lines = shown.Old, shown.New, shown.Preview
	made, err := waysWork(t, desktop.WaysChange, &off)
	if err != nil {
		t.Fatal(err)
	}
	if made.Error != "" || !reflect.DeepEqual(made.Said, []string{"Done. CYFR is reached " + reached + ".", "The CYFR app no longer reaches this server through its link."}) ||
		!reflect.DeepEqual(made.Link, &desktop.WaysLink{State: access.LinkOff}) || made.Kind != access.BrowserDomain {
		t.Fatalf("turning the link off answered %+v, the link %+v", *made, made.Link)
	}
	if _, on := envAssignments(".env")["CYFR_LINK"]; on {
		t.Errorf("off left CYFR_LINK in .env:\n%s", read(t, ".env"))
	}
	if len(s.engine.switches) != 1 || s.engine.switches[0].Target != (access.Target{Browser: access.BrowserDomain, Domain: "cyfr.example.com", Link: access.LinkOff}) ||
		s.engine.switches[0].OldDigest != shown.Old || s.engine.switches[0].NewDigest != shown.New || s.engine.locks <= locks {
		t.Fatalf("off switched %+v under %d locks, want one switch of the link alone, bound to the preview", s.engine.switches, s.engine.locks-locks)
	}
	locks = s.engine.locks
	if again, err := waysWork(t, desktop.WaysLook, nil); err != nil || !reflect.DeepEqual(again.Link, &desktop.WaysLink{State: access.LinkOff}) || s.engine.locks != locks {
		t.Fatalf("a look at a link that is off answered %+v, %v, after %d locks", again, err, s.engine.locks-locks)
	}

	// The change waits for the link the server holds once it is made, as
	// the command does, and the look after it reads it once more: two
	// reads of the endpoint's link.
	on := shownWay(t, desktop.Way{Link: access.LinkOn})
	rpcs := func() int { return strings.Count(strings.Join(s.log(), "\n"), linkReadLine) }
	before := rpcs()
	made, err = waysWork(t, desktop.WaysChange, &on)
	if err != nil {
		t.Fatal(err)
	}
	if n := rpcs() - before; n != 2 {
		t.Errorf("turning the link on read the endpoint's link %d times, want once as the change ends and once in the look", n)
	}
	if want := shownLink(linkLine, l.String()); made.Error != "" || !reflect.DeepEqual(made.Said, []string{"Done. CYFR is reached " + reached + "."}) || !reflect.DeepEqual(made.Link, want) {
		t.Fatalf("turning the link on answered %+v, the link %+v", *made, made.Link)
	}
	if got := envAssignments(".env")["CYFR_LINK"]; got != access.LinkOn || len(s.engine.switches) != 2 || s.engine.switches[1].Target.Link != access.LinkOn {
		t.Fatalf("on left CYFR_LINK=%q after switches %+v", got, s.engine.switches)
	}

	s.answer("logs.out", notSetUp)
	if setUp, err := waysWork(t, desktop.WaysLook, nil); err != nil || !reflect.DeepEqual(setUp.Link, shownLink(linkLine, l.String()+"/setup#"+linkSetupToken)) {
		t.Fatalf("a look at a CYFR no one is set up on answered %+v, %v", setUp.Link, err)
	}
	s.answer("rpc.out", linkMarker+"\n")
	notYet, err := waysWork(t, desktop.WaysLook, nil)
	want := &desktop.WaysLink{State: access.LinkOn, Why: "The link is on, but not connected yet (the link service has not given the server its link). Open Ways in again in a minute; Open CYFR starts CYFR if it is stopped."}
	if err != nil || !reflect.DeepEqual(notYet.Link, want) {
		t.Fatalf("a look while the server holds no link answered %+v, %v", notYet.Link, err)
	}

	// The link turned off at a terminal while its preview stood: the change
	// is refused, and says the link as .env has it now.
	off = shownWay(t, desktop.Way{Link: access.LinkOff})
	if err := runLink(t.Context(), access.LinkOff, true, "", &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	moved, err := waysWork(t, desktop.WaysChange, &off)
	if err != nil || moved.Error != "The link for the CYFR app is off already. Nothing was changed." || !reflect.DeepEqual(moved.Link, &desktop.WaysLink{State: access.LinkOff}) {
		t.Fatalf("a change of a link that moved answered %+v, %v, the link %+v", moved, err, moved.Link)
	}
	if holder := s.engine.held(); holder != "" {
		t.Errorf("the lock is still held, by %s", holder)
	}
}
