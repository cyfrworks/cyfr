// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package loginpage

import (
	"context"
	"encoding/json"
	"errors"
	"html"
	"net/http"
	"net/http/cookiejar"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/cyfr/codex/internal/repotest"
)

type loginDirectory struct {
	Path      string `json:"path"`
	Attribute string `json:"attribute"`
	Unsaid    struct {
		Status int    `json:"status"`
		Reason string `json:"reason"`
	} `json:"unsaid"`
	Pages []struct {
		Name      string `json:"name"`
		HTML      string `json:"html"`
		Directory string `json:"directory"`
		Refused   string `json:"refused"`
	} `json:"pages"`
}

// readLoginDirectory is the vectors of a CYFR's sign-in page, held to the
// attribute and the path the reader reads.
func read(t *testing.T, name string, into any) {
	t.Helper()
	if err := json.Unmarshal(repotest.Vector(t, name), into); err != nil {
		t.Fatal(err)
	}
}

func readLoginDirectory(t *testing.T) loginDirectory {
	t.Helper()
	var v loginDirectory
	read(t, "login_directory.json", &v)
	return v
}

func TestDirectoryVectors(t *testing.T) {
	v := readLoginDirectory(t)
	if v.Attribute != directoryAttribute || v.Path != "/login" {
		t.Fatalf("the vector names %s on %s; the reader reads %s on /login", v.Attribute, v.Path, directoryAttribute)
	}
	refusals := map[string]error{
		"missing": errDirectoryMissing, "duplicate": errDirectoryDuplicate, "invalid": errDirectoryInvalid,
	}
	for _, p := range v.Pages {
		t.Run(p.Name, func(t *testing.T) {
			got, err := readDirectory([]byte(p.HTML))
			if p.Refused != "" {
				want, ok := refusals[p.Refused]
				if !ok {
					t.Fatalf("unknown refusal %q", p.Refused)
				}
				if !errors.Is(err, want) {
					t.Fatalf("got %q, %v; want refused %s", got, err, p.Refused)
				}
				return
			}
			if err != nil || got != p.Directory {
				t.Fatalf("got %q, %v; want %q", got, err, p.Directory)
			}
		})
	}
}

const page = `<div data-account-directory="https://accounts.example.com/cyfr"></div>`

func TestReadReadsTheSignInPageWithoutCredentials(t *testing.T) {
	var cookie atomic.Value
	cookie.Store("")
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		cookie.Store(r.Header.Get("Cookie") + r.Header.Get("Authorization"))
		if r.URL.Path != "/login" || r.Method != http.MethodGet {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write([]byte(page))
	}))
	defer srv.Close()
	jar, _ := cookiejar.New(nil)
	u, _ := url.Parse(srv.URL)
	jar.SetCookies(u, []*http.Cookie{{Name: "_cyfr_key", Value: "session"}})

	got, err := Read(context.Background(), &http.Client{Jar: jar}, srv.URL)
	if want := "https://accounts.example.com/cyfr"; err != nil || got != want {
		t.Fatalf("got %q, %v; want %q", got, err, want)
	}
	if c := cookie.Load().(string); c != "" {
		t.Fatalf("the read carried a credential: %q", c)
	}
}

func TestReadRefuses(t *testing.T) {
	var followed atomic.Bool
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/elsewhere":
			followed.Store(true)
			_, _ = w.Write([]byte(page))
		case r.Host == "redirect":
			http.Redirect(w, r, "/elsewhere", http.StatusFound)
		case r.Host == "error":
			http.Error(w, page, http.StatusServiceUnavailable)
		case r.Host == "large":
			_, _ = w.Write([]byte(page + strings.Repeat(" ", maxLoginPage)))
		case r.Host == "none":
			_, _ = w.Write([]byte(`<div></div>`))
		}
	}))
	defer srv.Close()
	for _, host := range []string{"redirect", "error", "large", "none"} {
		t.Run(host, func(t *testing.T) {
			client := &http.Client{Transport: hostRewriter{host: host}}
			got, err := Read(context.Background(), client, srv.URL)
			if err == nil {
				t.Fatalf("got %q; want a refusal", got)
			}
		})
	}
	if followed.Load() {
		t.Fatal("a redirect was followed")
	}
	if _, err := Read(context.Background(), nil, srv.URL+"/login"); err == nil {
		t.Fatal("an address with a path was read")
	}
}

// A CYFR whose proxy does not say the scheme is told from any other page that
// does not come, by the refusal the vectors give it.
func TestReadTellsAProxyThatSaysNoScheme(t *testing.T) {
	v := readLoginDirectory(t)
	for name, c := range map[string]struct {
		status int
		body   string
		unsaid bool
	}{
		"the refusal":        {v.Unsaid.Status, `{"class":"unavailable","reason":"` + v.Unsaid.Reason + `"}`, true},
		"another refusal":    {v.Unsaid.Status, `{"class":"unavailable","reason":"busy"}`, false},
		"another status":     {http.StatusForbidden, `{"reason":"` + v.Unsaid.Reason + `"}`, false},
		"a proxy's own page": {v.Unsaid.Status, "<h1>" + v.Unsaid.Reason + "</h1>", false},
	} {
		t.Run(name, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.WriteHeader(c.status)
				_, _ = w.Write([]byte(c.body))
			}))
			defer srv.Close()
			if _, err := Read(context.Background(), nil, srv.URL); err == nil || errors.Is(err, ErrSchemeUnsaid) != c.unsaid {
				t.Fatalf("got %v; want it told apart: %v", err, c.unsaid)
			}
		})
	}
}

// hostRewriter sends each request with host as its Host, so one server
// answers each case by name.
type hostRewriter struct{ host string }

func (h hostRewriter) RoundTrip(r *http.Request) (*http.Response, error) {
	r = r.Clone(r.Context())
	r.Host = h.host
	return http.DefaultTransport.RoundTrip(r)
}

// An address has the one grammar every side reads: whether it names a
// CYFR, and whether it is a directory URL.
func TestAddressVectors(t *testing.T) {
	var v struct {
		Addresses []struct {
			Name      string `json:"name"`
			Value     string `json:"value"`
			Home      bool   `json:"home"`
			Directory bool   `json:"directory"`
		} `json:"addresses"`
	}
	read(t, "addresses.json", &v)
	if len(v.Addresses) == 0 {
		t.Fatal("the fixture holds no address")
	}
	for _, a := range v.Addresses {
		t.Run(a.Name, func(t *testing.T) {
			if got := isHome(a.Value); got != a.Home {
				t.Errorf("%q names a CYFR: %v", a.Value, got)
			}
			if got := isDirectory(a.Value); got != a.Directory {
				t.Errorf("%q is a directory URL: %v", a.Value, got)
			}
		})
	}
}

// The document a CYFR serves at /login is Prism's kernel document, with
// the directory written on its root as HTML escapes an attribute: the
// reader reads every directory the vectors name from it, over HTTP and
// without credentials, on the attribute and at the path the vectors give.
func TestReadReadsPrismsKernelDocument(t *testing.T) {
	raw := repotest.File(t, "web/prism/kernel/static/index.html")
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
		got, err := Read(t.Context(), srv.Client(), srv.URL)
		srv.Close()
		if err != nil || got != p.Directory {
			t.Errorf("%s: read %q (%v), want %q", p.Name, got, err, p.Directory)
		}
	}
	if read == 0 {
		t.Fatal("the vectors name no directory")
	}
}
