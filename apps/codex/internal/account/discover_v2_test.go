// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package account

import (
	"html"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The document a CYFR serves at /login is Prism's kernel document, with
// the directory written on its root as HTML escapes an attribute: the
// reader reads each directory from it, over HTTP and without credentials.
func TestDiscoverReadsPrismsKernelDocument(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "web", "prism", "kernel", "static", "index.html"))
	if err != nil {
		t.Fatal(err)
	}
	const place = "{{account_directory}}"
	if strings.Count(string(raw), directoryAttribute+`="`+place+`"`) != 1 {
		t.Fatalf("the kernel document does not name its directory once on %s", directoryAttribute)
	}
	for directory, origin := range map[string]string{
		"https://cyfr.run":                            "https://cyfr.run",
		"https://accounts.example.com:8443/a&b":       "https://accounts.example.com:8443",
		"https://accounts.example.com/cyfr/directory": "https://accounts.example.com",
	} {
		document := strings.Replace(string(raw), place, html.EscapeString(directory), 1)
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path != "/login" || r.Method != http.MethodGet || r.Header.Get("Cookie") != "" {
				http.NotFound(w, r)
				return
			}
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			_, _ = w.Write([]byte(document))
		}))
		got, err := Discover(t.Context(), srv.Client(), srv.URL)
		srv.Close()
		if want := (Discovered{Directory: directory, Origin: origin}); err != nil || got != want {
			t.Errorf("%s: read %+v (%v), want %+v", directory, got, err, want)
		}
	}
}
