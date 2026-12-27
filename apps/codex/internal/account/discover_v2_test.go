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
// reader reads every directory the vectors name from it, over HTTP and
// without credentials, on the attribute and at the path the vectors give.
func TestDiscoverReadsPrismsKernelDocument(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "web", "prism", "kernel", "static", "index.html"))
	if err != nil {
		t.Fatal(err)
	}
	v := readLoginDirectory(t)
	const place = "{{account_directory}}"
	if strings.Count(string(raw), v.Attribute+`="`+place+`"`) != 1 {
		t.Fatalf("the kernel document does not name its directory once on %s", v.Attribute)
	}
	read := 0
	for _, p := range v.Pages {
		if p.Refused != "" {
			continue
		}
		read++
		document := strings.Replace(string(raw), place, html.EscapeString(p.Directory), 1)
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path != v.Path || r.Method != http.MethodGet || r.Header.Get("Cookie") != "" {
				http.NotFound(w, r)
				return
			}
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			_, _ = w.Write([]byte(document))
		}))
		got, err := Discover(t.Context(), srv.Client(), srv.URL)
		srv.Close()
		if want := (Discovered{Directory: p.Directory, Origin: p.Origin}); err != nil || got != want {
			t.Errorf("%s: read %+v (%v), want %+v", p.Name, got, err, want)
		}
	}
	if read == 0 {
		t.Fatal("the vectors name no directory")
	}
}
