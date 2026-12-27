// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package cmd

import (
	"context"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/coder/websocket"
)

// linkReadLine is how the stand-in docker's log line of a read of the
// endpoint's link ends.
const linkReadLine = "exec -T cyfrd /usr/local/bin/cyfrd admin link-text --description /srv/cyfr/home/home.json"

// The check of a person's proxy opens the connection a CYFR's pages keep,
// /sync, as a page at the CYFR's own address does and with no session: a
// CYFR completes the upgrade, says there is no session and closes, which
// is a connection that came through; one whose proxy does not pass the
// address the browser asked for refuses it before the upgrade.
func TestProxyCheckOpensTheConnectionItsPagesKeep(t *testing.T) {
	const home = "https://cyfr.example.com:8443"
	var asked atomic.Int32
	mux := http.NewServeMux()
	mux.HandleFunc("/login", func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`<!doctype html><div data-account-directory="https://cyfr.run"></div>`))
	})
	mux.HandleFunc("/sync", func(w http.ResponseWriter, r *http.Request) {
		asked.Add(1)
		if r.Header.Get("Origin") != "https://"+r.Host || r.Header.Get("Cookie") != "" || r.URL.RawQuery != "" {
			http.Error(w, "another origin", http.StatusForbidden)
			return
		}
		ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{InsecureSkipVerify: true})
		if err != nil {
			return
		}
		_ = ws.Write(r.Context(), websocket.MessageText, []byte(`{"t":"revoke","reason":"no_session"}`))
		_ = ws.Close(websocket.StatusNormalClosure, "")
	})
	srv := httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	behind, _ := url.Parse(srv.URL)
	passes := &httputil.ReverseProxy{Rewrite: func(r *httputil.ProxyRequest) {
		r.SetURL(behind)
		r.Out.Host = r.In.Host
	}}

	personsProxy(t, passes, []byte("a public log's receipt"))
	if wrong := proxyFault(context.Background(), home); wrong != "" || asked.Load() != 1 {
		t.Fatalf("a proxy that passes the address: %q, /sync asked %d times", wrong, asked.Load())
	}

	renames := &httputil.ReverseProxy{Rewrite: func(r *httputil.ProxyRequest) { r.SetURL(behind) }}
	personsProxy(t, renames, []byte("a public log's receipt"))
	wrong := proxyFault(context.Background(), home)
	if !strings.HasPrefix(wrong, home+" brings CYFR's sign-in page, and the live connection its pages need does not come through (") {
		t.Fatalf("a proxy that passes another address: %q", wrong)
	}
}

// lockedAnswer is what a CYFR answers session.lock, and ticketedAnswer what
// it answers a session.unlock that carried its proof, with ticket.
func lockedAnswer() map[string]any { return map[string]any{"locked": map[string]any{}} }

func ticketedAnswer(ticket map[string]any) map[string]any { return map[string]any{"ticketed": ticket} }
