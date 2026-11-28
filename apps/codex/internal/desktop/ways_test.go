// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package desktop

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"reflect"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/shell"
)

// postWay is a Ways in request as the chooser's page sends it, in the
// epoch and at the picks now, asking way where it names one, and naming
// the preview shown where shown is not 0.
func (a *app) postWay(t *testing.T, ctx context.Context, path string, way *Way, shown ...uint64) answer {
	t.Helper()
	a.mu.Lock()
	body := map[string]any{"epoch": a.epoch, "picks": a.picks}
	a.mu.Unlock()
	if way != nil {
		body["way"] = way
	}
	if len(shown) == 1 && shown[0] != 0 {
		body["shown"] = shown[0]
	}
	raw, _ := json.Marshal(body)
	r := httptest.NewRequestWithContext(ctx, http.MethodPost, "http://"+shell.Listen+path, bytes.NewReader(raw))
	r.Host = shell.Listen
	r.Header.Set("Origin", shell.Origin)
	r.Header.Set("Content-Type", "application/json")
	r.Header.Set(RunHeader, a.Token)
	w := httptest.NewRecorder()
	a.ServeHTTP(w, r)
	var got answer
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &got) != nil {
		t.Fatalf("%s answered %d %s", path, w.Code, w.Body)
	}
	return got
}

// waysAsked is a step a Ways spy was asked: its folder, the step, and its
// context.
type waysAsked struct {
	folder string
	ask    WaysAsk
	ctx    context.Context
}

// waysSpy stands a Ways in for setup's work on a: each step asked is
// recorded, and answered with what the test queued for it, or at once with
// a refusal where it queued nothing, so a step the test did not expect
// fails it rather than waits. The folder shown reads as a CYFR set up
// there.
func waysSpy(a *app) (asked chan waysAsked, answers chan WaysAnswer) {
	asked, answers = make(chan waysAsked, 8), make(chan WaysAnswer, 1)
	a.Local = func(string) (Local, error) { return Local{}, nil }
	a.Ways = func(ctx context.Context, folder string, ask WaysAsk) WaysAnswer {
		asked <- waysAsked{folder, ask, ctx}
		select {
		case w := <-answers:
			return w
		default:
			return WaysAnswer{Error: "The test answered nothing."}
		}
	}
	return asked, answers
}

// notAsked fails t when the spy was asked anything.
func notAsked(t *testing.T, asked chan waysAsked, what string) {
	t.Helper()
	select {
	case w := <-asked:
		t.Fatalf("%s asked setup's work %+v", what, w.ask)
	default:
	}
}

var (
	waysKinds = []WayKind{{Kind: access.BrowserNone, Who: "only this computer"}, {Kind: access.BrowserDomain, Who: "anyone on the internet, who still has to sign in", Options: []string{"domain", "acme-email"}}}
	waysNowIs = WaysAnswer{Kind: access.BrowserNone, Private: "http://h-a6tyylpgsonbxnr7.localhost:4000", Kinds: waysKinds}
	toDomain  = Way{Kind: access.BrowserDomain, Domain: "cyfr.example.com"}
	shownTo   = []string{"CYFR will be reached by anyone on the internet, who still has to sign in, at https://cyfr.example.com, through ports 80 and 443 on this machine."}
)

// Ways in asks setup's work (Ways) for the CYFR in the folder the page
// shows: what the page pressed reaches it as pressed, the step the
// route's; what it answers, the engine's kinds and sentences, is the
// page's answer word for word, a refusal included. The digests a preview
// answers stay with the service: Make this change names nothing, and
// makes the change shown, with its digests and lines, once.
func TestWaysInReachesTheEngineAsPressedAndShowsItsSentences(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	a.Folder = "/home/ada/cyfr"
	asked, answers := waysSpy(a)
	ask := func(path string, way *Way, answer WaysAnswer, shown ...uint64) (waysAsked, answer) {
		t.Helper()
		answers <- answer
		got := a.postWay(t, t.Context(), path, way, shown...)
		select {
		case w := <-asked:
			return w, got
		default:
			t.Fatalf("%s asked nothing, and answered %+v", path, got)
		}
		return waysAsked{}, got
	}

	w, got := ask("/bootstrap/ways", nil, waysNowIs)
	if w.folder != a.Folder || !reflect.DeepEqual(w.ask, WaysAsk{Step: WaysLook}) || got.Folder != a.Folder || got.Ways == nil || !reflect.DeepEqual(*got.Ways, waysNowIs) {
		t.Fatalf("Ways in asked %+v and answered %+v", w, got)
	}

	w, got = ask("/bootstrap/preview", &toDomain, WaysAnswer{Preview: shownTo, Old: "old", New: "new"})
	if !reflect.DeepEqual(w.ask, WaysAsk{Step: WaysPreview, Way: toDomain}) || !reflect.DeepEqual(*got.Ways, WaysAnswer{Preview: shownTo}) || got.Shown == 0 {
		t.Fatalf("Show the change asked %+v and answered %+v, digests and all", w.ask, got)
	}
	shown := got.Shown
	if got := a.postWay(t, t.Context(), "/bootstrap/change", nil, shown+1); got.Ways != nil || got.Error != "Show the change first, then make it." {
		t.Fatalf("a change naming another preview answered %+v", got)
	}
	notAsked(t, asked, "a change naming another preview")

	refused := access.Refuse("access_stale", map[string]string{"words": "only this computer, at http://h-a6tyylpgsonbxnr7.localhost:4000"}).Message()
	w, got = ask("/bootstrap/change", nil, WaysAnswer{Kind: access.BrowserNone, Error: refused}, shown)
	if !reflect.DeepEqual(w.ask, WaysAsk{Step: WaysChange, Way: toDomain, Old: "old", New: "new", Lines: shownTo}) || got.Ways.Error != refused {
		t.Fatalf("Make this change asked %+v and answered %+v, want the engine's %q", w.ask, got, refused)
	}

	// The change took what was shown: a second press has nothing to make.
	if got := a.postWay(t, t.Context(), "/bootstrap/change", nil, shown); got.Ways != nil || got.Error != "Show the change first, then make it." {
		t.Fatalf("a change with no preview kept answered %+v", got)
	}
	notAsked(t, asked, "a change with no preview kept")

	// A change runs on once its request has gone.
	_, got = ask("/bootstrap/preview", &toDomain, WaysAnswer{Preview: shownTo, Old: "old", New: "new"})
	shown = got.Shown
	spied := a.Ways
	a.Ways = func(ctx context.Context, folder string, ask WaysAsk) WaysAnswer {
		asked <- waysAsked{folder, ask, ctx}
		return <-answers
	}
	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan answer, 1)
	go func() { done <- a.postWay(t, ctx, "/bootstrap/change", nil, shown) }()
	var running waysAsked
	select {
	case running = <-asked:
	case <-time.After(10 * time.Second):
		t.Fatal("the change was never asked")
	}
	cancel()
	if running.ctx.Err() != nil {
		t.Fatalf("a change ended with its request: %v", running.ctx.Err())
	}
	answers <- WaysAnswer{Said: []string{"Done."}}
	<-done
	a.Ways = spied

	// Nothing is asked of a folder a setup still runs in.
	d := driveSetup(a)
	a.post(t, "/bootstrap/start", map[string]string{})
	if got := a.postWay(t, t.Context(), "/bootstrap/ways", nil); got.Ways != nil || got.Error != "CYFR is still being set up here." {
		t.Fatalf("Ways in during a setup answered %+v", got)
	}
	d.ends <- nil
	notAsked(t, asked, "Ways in during a setup")
}

// Make this change makes only the change this chooser was shown, while
// nothing it was shown under moved: none with no preview issued, none once
// the folder picked moved, a lock came, a setup began or a newer preview
// was asked, whether that one answered a change or a refusal.
func TestMakeThisChangeMakesOnlyTheChangeShown(t *testing.T) {
	cases := []struct {
		name  string
		moved func(*app, chan WaysAnswer)
	}{
		{"no preview issued", nil},
		{"the folder picked moved", func(a *app, _ chan WaysAnswer) {
			a.FolderPicked(Message{Type: TypeFolderPicked, Path: new("/home/ada/other"), Epoch: a.epoch, Pick: a.picks})
		}},
		{"a pick answered for the same folder", func(a *app, _ chan WaysAnswer) {
			a.FolderPicked(Message{Type: TypeFolderPicked, Path: nil, Epoch: a.epoch, Pick: a.picks})
		}},
		{"a lock", func(a *app, _ chan WaysAnswer) {
			a.Lock("Locked.")
			<-a.sent
		}},
		{"a newer preview refused", func(a *app, answers chan WaysAnswer) {
			answers <- WaysAnswer{Error: access.Refuse("tailnet_not_joined", nil).Message()}
		}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			a := newApp(t, t.TempDir(), nil)
			a.Folder = "/home/ada/cyfr"
			asked, answers := waysSpy(a)
			var shown uint64
			if c.moved != nil {
				answers <- WaysAnswer{Preview: shownTo, Old: "old", New: "new"}
				shown = a.postWay(t, t.Context(), "/bootstrap/preview", &toDomain).Shown
				<-asked
				c.moved(a, answers)
				if c.name == "a newer preview refused" {
					a.postWay(t, t.Context(), "/bootstrap/preview", &Way{Kind: access.BrowserTailnet})
					<-asked
				}
			}
			got := a.postWay(t, t.Context(), "/bootstrap/change", nil, shown)
			if got.Ways != nil || got.Error != "Show the change first, then make it." {
				t.Fatalf("after %s, Make this change answered %+v", c.name, got)
			}
			notAsked(t, asked, "after "+c.name+", Make this change")
		})
	}
}

// Ways in is for a CYFR set up on this computer, as the service reads the
// folder: on a box's screen, or for a folder whose CYFR does not read, no
// route asks setup's work anything, whatever the page sends.
func TestWaysInAsksNothingOfACYFRNotSetUpHere(t *testing.T) {
	routes := []struct {
		path string
		way  *Way
	}{{"/bootstrap/ways", nil}, {"/bootstrap/preview", &toDomain}, {"/bootstrap/change", nil}}
	for _, c := range []struct {
		name, want string
		set        func(*app)
	}{
		{"a box's screen", "This box's screen does not change how its CYFR is reached.", func(a *app) { a.Box = "/home/ada/cyfr" }},
		{"a folder whose CYFR does not read", "CYFR is not set up in /home/ada/cyfr.", func(a *app) {
			a.Local = func(string) (Local, error) { return Local{}, errors.New("no .env") }
		}},
	} {
		t.Run(c.name, func(t *testing.T) {
			a := newApp(t, t.TempDir(), nil)
			a.Folder = "/home/ada/cyfr"
			asked, _ := waysSpy(a)
			c.set(a)
			for _, r := range routes {
				if got := a.postWay(t, t.Context(), r.path, r.way); got.Ways != nil || got.Error != c.want {
					t.Fatalf("on %s, %s answered %+v", c.name, r.path, got)
				}
			}
			notAsked(t, asked, c.name)
		})
	}
}

// gatedSpy stands a Ways in for setup's work on a whose each preview waits
// for its own answer, by the kind it asks for: entered says a preview of
// that kind is in setup's work, and the test answers it when it chooses.
// Every other step is recorded in asked and answered at once.
func gatedSpy(a *app, kinds ...string) (entered map[string]chan struct{}, gate map[string]chan WaysAnswer, asked chan waysAsked) {
	entered, gate, asked = map[string]chan struct{}{}, map[string]chan WaysAnswer{}, make(chan waysAsked, 8)
	for _, k := range kinds {
		entered[k], gate[k] = make(chan struct{}, 1), make(chan WaysAnswer, 1)
	}
	a.Local = func(string) (Local, error) { return Local{}, nil }
	a.Ways = func(ctx context.Context, folder string, ask WaysAsk) WaysAnswer {
		if ask.Step == WaysPreview {
			entered[ask.Kind] <- struct{}{}
			return <-gate[ask.Kind]
		}
		asked <- waysAsked{folder, ask, ctx}
		return WaysAnswer{Said: []string{"Done."}}
	}
	return entered, gate, asked
}

// The change made is the one on the screen: a preview A still running when
// the person edits and is shown B keeps nothing when it ends after B, and
// Make this change, naming B, makes B; naming A, it makes nothing.
func TestAPreviewAnsweredAfterANewerOneKeepsNothing(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	a.Folder = "/home/ada/cyfr"
	entered, gate, asked := gatedSpy(a, access.BrowserDomain, access.BrowserNone)
	firstDone := make(chan answer, 1)
	go func() { firstDone <- a.postWay(t, t.Context(), "/bootstrap/preview", &toDomain) }()
	<-entered[access.BrowserDomain]
	toNone := Way{Kind: access.BrowserNone}
	gate[access.BrowserNone] <- WaysAnswer{Preview: []string{"CYFR will be reached from this computer."}, Old: "b-old", New: "b-new"}
	shownB := a.postWay(t, t.Context(), "/bootstrap/preview", &toNone)
	<-entered[access.BrowserNone]
	gate[access.BrowserDomain] <- WaysAnswer{Preview: shownTo, Old: "a-old", New: "a-new"}
	shownA := <-firstDone
	if shownB.Shown == 0 || shownA.Shown != 0 {
		t.Fatalf("B answered number %d, A answered %d after it", shownB.Shown, shownA.Shown)
	}
	if got := a.postWay(t, t.Context(), "/bootstrap/change", nil, shownB.Shown-1); got.Error != "Show the change first, then make it." {
		t.Fatalf("a change naming A answered %+v", got)
	}
	notAsked(t, asked, "a change naming A")
	a.postWay(t, t.Context(), "/bootstrap/change", nil, shownB.Shown)
	w := <-asked
	if !reflect.DeepEqual(w.ask, WaysAsk{Step: WaysChange, Way: toNone, Old: "b-old", New: "b-new", Lines: []string{"CYFR will be reached from this computer."}}) {
		t.Fatalf("Make this change, naming B, asked %+v", w.ask)
	}
}

// A preview still running when a setup begins, a pick is answered or a
// lock comes keeps nothing when it ends.
func TestAPreviewHeldAcrossADropKeepsNothing(t *testing.T) {
	for _, c := range []struct {
		name string
		drop func(*testing.T, *app)
	}{
		{"a setup begun", func(t *testing.T, a *app) {
			d := driveSetup(a)
			a.post(t, "/bootstrap/start", map[string]string{})
			t.Cleanup(func() { d.ends <- nil })
		}},
		{"a pick answered", func(_ *testing.T, a *app) {
			a.mu.Lock()
			epoch, picks := a.epoch, a.picks
			a.mu.Unlock()
			a.FolderPicked(Message{Type: TypeFolderPicked, Epoch: epoch, Pick: picks})
		}},
		{"a lock", func(_ *testing.T, a *app) {
			a.Lock("Locked.")
			<-a.sent
		}},
	} {
		t.Run(c.name, func(t *testing.T) {
			a := newApp(t, t.TempDir(), nil)
			a.Folder = "/home/ada/cyfr"
			entered, gate, _ := gatedSpy(a, access.BrowserDomain)
			done := make(chan answer, 1)
			go func() { done <- a.postWay(t, t.Context(), "/bootstrap/preview", &toDomain) }()
			<-entered[access.BrowserDomain]
			c.drop(t, a)
			gate[access.BrowserDomain] <- WaysAnswer{Preview: shownTo, Old: "old", New: "new"}
			got := <-done
			a.mu.Lock()
			kept := a.waysKept
			a.mu.Unlock()
			if got.Shown != 0 || kept != nil {
				t.Fatalf("a preview held across %s answered number %d and kept %+v", c.name, got.Shown, kept)
			}
		})
	}
}
