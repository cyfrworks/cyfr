// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package desktop

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"reflect"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/shell"
)

// postWay is a Ways in request as the chooser's page sends it, in the
// epoch and at the picks now, asking way.
func (a *app) postWay(t *testing.T, ctx context.Context, path string, way *WaysAsk) answer {
	t.Helper()
	a.mu.Lock()
	body := map[string]any{"epoch": a.epoch, "picks": a.picks}
	a.mu.Unlock()
	if way != nil {
		body["way"] = way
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

// waysAsked is a Ways the test answers: each step asked, with its folder
// and its context, and the answer the test gives it.
type waysAsked struct {
	folder string
	ask    WaysAsk
	ctx    context.Context
}

// Ways in asks setup's work (Ways) for the CYFR in the folder the page
// shows: what the page pressed reaches it as pressed, the step the
// route's; what it answers, the engine's kinds and sentences, is the
// page's answer word for word, a refusal included; a change needs the
// digests a preview showed, and runs to its end whatever its request does.
func TestWaysInReachesTheEngineAsPressedAndShowsItsSentences(t *testing.T) {
	a := newApp(t, t.TempDir(), nil)
	a.Folder = "/home/ada/cyfr"
	asked := make(chan waysAsked, 1)
	answers := make(chan WaysAnswer, 1)
	a.Ways = func(ctx context.Context, folder string, ask WaysAsk) WaysAnswer {
		asked <- waysAsked{folder, ask, ctx}
		return <-answers
	}
	ask := func(path string, way *WaysAsk, answer WaysAnswer) (waysAsked, answer) {
		t.Helper()
		answers <- answer
		got := a.postWay(t, t.Context(), path, way)
		select {
		case w := <-asked:
			return w, got
		default:
			t.Fatalf("%s asked nothing, and answered %+v", path, got)
		}
		return waysAsked{}, got
	}
	kinds := []WayKind{{Kind: access.BrowserNone, Who: "only this computer"}, {Kind: access.BrowserDomain, Who: "anyone on the internet, who still has to sign in", Options: []string{"domain", "acme-email"}}}
	now := WaysAnswer{Kind: access.BrowserNone, Private: "http://h-a6tyylpgsonbxnr7.localhost:4000", Kinds: kinds}

	w, got := ask("/bootstrap/ways", nil, now)
	if w.folder != a.Folder || w.ask != (WaysAsk{Step: WaysLook}) || got.Folder != a.Folder || got.Ways == nil || !reflect.DeepEqual(*got.Ways, now) {
		t.Fatalf("Ways in asked %+v and answered %+v", w, got)
	}

	shown := WaysAnswer{Preview: []string{"CYFR will be reached by anyone on the internet, who still has to sign in, at https://cyfr.example.com, through ports 80 and 443 on this machine."}, Old: "old", New: "new"}
	way := WaysAsk{Kind: access.BrowserDomain, Domain: "cyfr.example.com", Old: "from an earlier page", New: "of another"}
	w, got = ask("/bootstrap/preview", &way, shown)
	if w.ask != (WaysAsk{Step: WaysPreview, Kind: access.BrowserDomain, Domain: "cyfr.example.com"}) || !reflect.DeepEqual(*got.Ways, shown) {
		t.Fatalf("Show the change asked %+v and answered %+v", w.ask, got)
	}

	if got := a.postWay(t, t.Context(), "/bootstrap/change", &WaysAsk{Kind: access.BrowserDomain, Domain: "cyfr.example.com"}); got.Ways != nil || got.Error != "Show the change first, then make it." {
		t.Fatalf("a change no preview showed answered %+v", got)
	}

	refused := access.Refuse("access_stale", map[string]string{"words": "Who can reach CYFR: only this computer"}).Message()
	way.Old, way.New = "old", "new"
	w, got = ask("/bootstrap/change", &way, WaysAnswer{Kind: access.BrowserNone, Error: refused})
	if w.ask != (WaysAsk{Step: WaysChange, Kind: access.BrowserDomain, Domain: "cyfr.example.com", Old: "old", New: "new"}) || got.Ways.Error != refused {
		t.Fatalf("Make this change asked %+v and answered %+v, want the engine's %q", w.ask, got, refused)
	}

	// A change runs on once its request has gone.
	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan answer, 1)
	go func() { done <- a.postWay(t, ctx, "/bootstrap/change", &way) }()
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

	// Nothing is asked of a folder a setup still runs in.
	d := driveSetup(a)
	a.post(t, "/bootstrap/start", map[string]string{})
	if got := a.postWay(t, t.Context(), "/bootstrap/ways", nil); got.Ways != nil || got.Error != "CYFR is still being set up here." {
		t.Fatalf("Ways in during a setup answered %+v", got)
	}
	d.ends <- nil
}
