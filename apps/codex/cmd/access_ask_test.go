// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/asn1"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"os"
	"slices"
	"strings"
	"testing"

	"github.com/coder/websocket"
	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/repotest"
)

// Each answer to the first run's question of another way in runs the
// command of that way, which shows its change and asks before it makes
// it: CYFR, started first, is switched once to it, with the same tunnel
// key and setup token, and the setup link is said at the new address. A wrong
// number is asked again, and an address pasted whole is read as its
// domain.
func TestEachAnswerOfTheFirstRunStartsItsWayIn(t *testing.T) {
	for _, c := range []struct {
		name    string
		answers []string
		target  access.Target
		host    string
		joins   int
	}{
		{"Tailscale", []string{"2", "yes", "yes"}, access.Target{Browser: access.BrowserTailnet}, "cyfr.tail1234.ts.net", 1},
		{"a domain", []string{"9", "3", "cyfr", "https://CYFR.example.com/", "yes"}, access.Target{Browser: access.BrowserDomain, Domain: "cyfr.example.com"}, "cyfr.example.com", 0},
		{"their own proxy", []string{"4", "cyfr.example.com:8443", "yes", "no"}, access.Target{Browser: access.BrowserProxy, Domain: "cyfr.example.com:8443", Hops: "1"}, "cyfr.example.com:8443", 0},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newFirstRunScenario(t)
			s.engine.addressChanges = []string{"Every browser signs in again."}
			out, err := firstUp(t, true, c.answers...)
			if err != nil {
				t.Fatalf("cyfr up: %v\n%s", err, out)
			}
			if s.engine.starts != 1 || len(s.engine.joins) != c.joins || len(s.engine.switches) != 1 || s.engine.switches[0].Target != c.target {
				t.Fatalf("started %d times, joined %v and switched %+v, want one switch to %+v\n%s", s.engine.starts, s.engine.joins, s.engine.switches, c.target, out)
			}
			env := envAssignments(".env")
			if env["CYFR_BROWSER"] != c.target.Browser || env["CYFR_HOST"] != c.host {
				t.Errorf(".env says %s at %s, want %s at %s", env["CYFR_BROWSER"], env["CYFR_HOST"], c.target.Browser, c.host)
			}
			if at := "Open https://" + c.host + "/setup#" + setupTokenOf(t); strings.LastIndex(out, at) < strings.Index(out, "Do you want another way in?") {
				t.Errorf("the setup link is not said at the new address, %q:\n%s", at, out)
			}
			if holder := s.engine.held(); holder != "" {
				t.Errorf("the lock is still held, by %s", holder)
			}
		})
	}
}

// CYFR runs once the question is asked, so nothing after it changes cyfr
// up's exit status: a change that fails, one that leaves CYFR on this
// machine only, and an interrupt at the question are said in their own
// words, then that CYFR runs as before, only where it does.
func TestNothingAfterTheQuestionFailsCyfrUp(t *testing.T) {
	const (
		asBefore = "CYFR runs as before, and `cyfr access` asks again, any time.\n"
		look     = "`cyfr access status` shows what runs, and `cyfr access` asks again, any time.\n"
	)
	for _, c := range []struct {
		name    string
		set     func(s *fakeStack)
		answers []string
		// block leaves the question past answers unanswered, where the
		// person interrupts it.
		block bool
		said  string
	}{
		{"a change that fails", func(s *fakeStack) { s.switchErr = errors.New("the address could not be installed") },
			[]string{"3", "cyfr.example.com", "yes"}, false, "the address could not be installed\n" + asBefore},
		{"a change that leaves CYFR stopped and Locus running", func(s *fakeStack) {
			s.switchErr = errors.New("CYFR did not start again")
			s.status.Containers = []access.Container{{Service: endpointService, Name: "p-cyfr-1", State: "exited"}, {Service: "locus", Name: "p-locus-1", State: "running"}}
		}, []string{"3", "cyfr.example.com", "yes"}, false, "CYFR did not start again\n" + look},
		{"a tailnet not ready", func(s *fakeStack) {
			local := startedLocalReceipt("switch")
			s.switchReceipt = &local
		}, []string{"2", "yes", "yes"}, false, access.Refuse("tailnet_node_mismatch", mismatch()).Message() + "\n"},
		{"an interrupt of their proxy's check, the change made", func(*fakeStack) {}, []string{"4", "cyfr.example.com", "yes"}, true,
			"\nInterrupted. CYFR is set to be reached at https://cyfr.example.com, and whether your proxy serves it was not checked.\n" + look},
		{"an interrupt", func(*fakeStack) {}, nil, true, "\nInterrupted; how CYFR is reached was not changed.\n" + asBefore},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newFirstRunScenario(t)
			s.engine.status.Containers = []access.Container{{Service: endpointService, Name: "p-cyfr-1", State: "running"}}
			c.set(s.engine)
			var out string
			var err error
			if !c.block {
				out, err = firstUp(t, true, c.answers...)
			} else {
				in, asked := blockAfter(t, c.answers...)
				askTerminal = func() bool { return true }
				askInput = bufio.NewReader(in)
				err = interruptAt(t, asked, func(ctx context.Context) error {
					var err error
					out, err = runCommand(t, ctx, "up", "--no-pull")
					return err
				})
			}
			if err != nil || !strings.Contains(out, "CYFR is running.\n") || !strings.Contains(out, c.said) {
				t.Errorf("cyfr up exits %v, want 0, and it to say:\n%s\nit printed:\n%s", err, c.said, out)
			}
		})
	}
}

// A tailnet chosen at the question that cannot serve CYFR yet leaves it on this
// machine alone, where the setup link opens: the last one said is that one,
// over SSH with what brings it to the person's own computer, with what makes
// one for the tailnet once it serves CYFR, and then why it does not. No setup
// link is given where nothing answers.
func TestATailnetThatIsNotReadyLeavesTheSetupLinkHere(t *testing.T) {
	overSSH(t)
	for _, remote := range []bool{false, true} {
		t.Run(fmt.Sprintf("over SSH %v", remote), func(t *testing.T) {
			s := newFirstRunScenario(t)
			saved := machine.remote
			t.Cleanup(func() { machine.remote = saved })
			machine.remote = func() bool { return remote }
			s.engine.addressChanges = []string{"Every browser signs in again."}
			local := startedLocalReceipt("switch")
			s.engine.switchReceipt = &local
			out, err := firstUp(t, true, "2", "yes", "yes")
			if err != nil {
				t.Fatalf("cyfr up: %v\n%s", err, out)
			}
			_, after, _ := strings.Cut(out, "Do you want another way in?")
			want := setHere(projectPrivate(t), setupTokenOf(t))
			if remote {
				want = tunnelledTo(projectPrivate(t), setupTokenOf(t))
			}
			want = strings.TrimPrefix(want, "\n") + hereAlone + access.Refuse("tailnet_node_mismatch", mismatch()).Message() + "\n"
			if !strings.Contains(after, want) {
				t.Errorf("cyfr up ended\n%s\nwant it to say\n%s", after, want)
			}
			if strings.Contains(out, "ts.net/setup#") {
				t.Errorf("cyfr up gives a setup link where nothing answers:\n%s", out)
			}
		})
	}
}

// An interrupt at the question leaves CYFR started and reached as it was.
func TestTheQuestionOfAnotherWayInEndsOnAnInterrupt(t *testing.T) {
	s := newAccessProject(t)
	in, asked := blockAfter(t)
	askInput = in
	err := interruptAt(t, asked, func(ctx context.Context) error { return askWayIn(ctx, &bytes.Buffer{}, true) })
	wantInterrupted(t, err, "Interrupted; how CYFR is reached was not changed.")
	if len(s.switches) != 0 {
		t.Errorf("the interrupted question switched %+v", s.switches)
	}
}

// cyfr access alone says how CYFR is reached and asks the first run's
// question.
func TestAccessAloneSaysHowCYFRIsReachedAndAsks(t *testing.T) {
	s := newAccessProject(t)
	askTerminal = func() bool { return true }
	askInput = typed(t, "")
	out, err := runCommand(t, t.Context(), "access")
	want := "CYFR is reached as .env says:\n  Who can reach CYFR: only this computer\n  Address on this computer: " + projectPrivate(t) + "\n"
	if err != nil || !strings.HasPrefix(out, want) || !strings.Contains(out, "\nDo you want another way in?\n  1. No, leave it as it is (`cyfr access` asks again, any time)\n  2. Tailscale") || len(s.switches) != 0 {
		t.Errorf("cyfr access answered %v after the switches %+v:\n%s", err, s.switches, out)
	}
	askInput = typed(t, "3", "cyfr.example.com", "yes")
	if out, err := runCommand(t, t.Context(), "access"); err != nil || accessOf(t) != access.BrowserDomain {
		t.Errorf("cyfr access, answered a domain, left CYFR at %s (%v):\n%s", accessOf(t), err, out)
	}
}

// A domain asked for while another program holds port 80 or 443 says so
// and offers the person's own proxy: yes makes that change, no changes
// nothing. Confirmed by --yes it says so and goes on, as Docker decides.
// CYFR's own Caddy on those ports is no such program.
func TestADomainWhosePortsAreTakenOffersTheProxy(t *testing.T) {
	const said = "Port 443 is taken by another program on this machine, and CYFR serves a domain itself on ports 80 and 443.\n"
	for _, c := range []struct {
		name    string
		answers []string
		yes     bool
		caddy   bool
		said    bool
		target  *access.Target
	}{
		{"a proxy of theirs", []string{"yes", "yes", "no"}, false, false, true, &access.Target{Browser: access.BrowserProxy, Domain: "cyfr.example.com", Hops: "1"}},
		{"something else", []string{"no"}, false, false, true, nil},
		{"--yes", nil, true, false, true, &access.Target{Browser: access.BrowserDomain, Domain: "cyfr.example.com"}},
		{"CYFR's own Caddy", []string{"yes"}, false, true, false, &access.Target{Browser: access.BrowserDomain, Domain: "cyfr.example.com"}},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newAccessProject(t)
			saved := machine.portTaken
			t.Cleanup(func() { machine.portTaken = saved })
			machine.portTaken = func(port int) bool { return port == 443 }
			if c.caddy {
				s.status.Containers = []access.Container{{Service: "caddy", Name: "p-caddy-1", State: "running"}}
			}
			askTerminal = func() bool { return true }
			askInput = typed(t, c.answers...)
			var out bytes.Buffer
			if err := runAccess(context.Background(), access.BrowserDomain, accessOptions{domain: "cyfr.example.com", again: "cyfr access"}, c.yes, &out); err != nil {
				t.Fatalf("cyfr access browser domain: %v\n%s", err, out.String())
			}
			if strings.HasPrefix(out.String(), said) != c.said {
				t.Errorf("said the port is taken: %v, want %v:\n%s", !c.said, c.said, out.String())
			}
			var want []access.Target
			if c.target != nil {
				want = append(want, *c.target)
			}
			var got []access.Target
			for _, sw := range s.switches {
				got = append(got, sw.Target)
			}
			if !slices.Equal(got, want) {
				t.Errorf("switched to %+v, want %+v:\n%s", got, want, out.String())
			}
		})
	}
}

// The ports a domain is served on are .env's wherever they are named: what is
// looked at, what is said of a taken one, the menu, and what to free. A public
// certificate's need of 80 and 443 is said with them.
func TestADomainsPortsAreEnvs(t *testing.T) {
	s := newAccessProject(t)
	env := read(t, ".env")
	if err := os.WriteFile(".env", []byte(env+"CYFR_HTTP_PORT=8080\nCYFR_HTTPS_PORT=8443\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	saved := machine.portTaken
	t.Cleanup(func() { machine.portTaken = saved })
	machine.portTaken = func(port int) bool { return port == 443 || port == 8443 }
	askTerminal = func() bool { return true }
	askInput = typed(t, "no")
	var out bytes.Buffer
	if err := runAccess(context.Background(), access.BrowserDomain, accessOptions{domain: "cyfr.example.com", again: "cyfr access"}, false, &out); err != nil {
		t.Fatalf("cyfr access browser domain: %v\n%s", err, out.String())
	}
	for _, said := range []string{
		"Port 8443 is taken by another program on this machine, and CYFR serves a domain itself on ports 8080 and 8443.\n",
		"Nothing changed. Free ports 8080 and 8443, then run `cyfr access` again.\n",
	} {
		if !strings.Contains(out.String(), said) {
			t.Errorf("it does not say %q:\n%s", said, out.String())
		}
	}
	if len(s.switches) != 0 {
		t.Errorf("it switched to %+v", s.switches)
	}
	askInput = typed(t, "")
	out.Reset()
	if err := runAccessAsk(context.Background(), &out); err != nil || !strings.Contains(out.String(), "A domain, for anyone who signs in, on this machine's ports 8080 and 8443\n") {
		t.Errorf("cyfr access answered %v:\n%s", err, out.String())
	}
	out.Reset()
	printPreview(&out, access.Preview{New: access.Head{Browser: access.BrowserDomain, Host: "cyfr.example.com"}, NewWords: access.Words{Certificate: "What a certificate needs."}}, false)
	if !strings.Contains(out.String(), "\n  What a certificate needs.\n") {
		t.Errorf("the change is shown as\n%s", out.String())
	}
}

// Once no proxy serves CYFR, nginx's site in CYFR's folder goes, as cyfr wrote
// it. One the person changed is theirs, and is named. nginx's own copy is theirs
// either way.
func TestTheSiteOfAProxyThatIsNoMoreGoes(t *testing.T) {
	proxied := access.Head{Browser: access.BrowserProxy, Host: "cyfr.example.com", Publish: access.DefaultPublish}
	own := nginxSiteNote + nginxSite(proxied)
	for name, c := range map[string]struct {
		held, said string
		stays      bool
	}{
		"as cyfr wrote it": {own, "Removed nginx-site.conf, nginx's site for the address CYFR had. The copy nginx reads, in its own folder, is yours to remove.\n", false},
		"changed":          {own + "# mine\n", "nginx-site.conf, nginx's site for the address CYFR had, is still in CYFR's folder: remove it once you need nothing of it. The copy nginx reads, in its own folder, is yours to remove.\n", true},
		"none":             {"", "", false},
	} {
		t.Run(name, func(t *testing.T) {
			newAccessProject(t)
			if err := os.WriteFile(".env", []byte(scenarioEnv+"CYFR_TRUSTED_PROXY_HOPS=1\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			if err := access.EditEnvFile(".env", map[string]string{"CYFR_BROWSER": access.BrowserProxy, "CYFR_PROXY_PUBLISH": access.DefaultPublish}, nil); err != nil {
				t.Fatal(err)
			}
			if c.held != "" {
				if err := os.WriteFile(nginxSiteFile, []byte(c.held), 0o644); err != nil {
					t.Fatal(err)
				}
			}
			var out bytes.Buffer
			if err := runAccess(context.Background(), access.BrowserNone, accessOptions{}, true, &out); err != nil {
				t.Fatalf("cyfr access browser none: %v\n%s", err, out.String())
			}
			if strings.Contains(out.String(), nginxSiteFile) != (c.said != "") || !strings.Contains(out.String(), c.said) {
				t.Errorf("it said\n%s\nwant %q", out.String(), c.said)
			}
			if fileExists(nginxSiteFile) != c.stays {
				t.Errorf("the site is there: %v, want %v", !c.stays, c.stays)
			}
		})
	}
}

// README.md's nginx block is nginx's site as cyfr fills it in for the
// address the guide gives.
func TestTheReadmesNginxSiteIsTheTemplates(t *testing.T) {
	readme := string(repotest.File(t, "README.md"))
	site := nginxSite(access.Head{Host: "cyfr.example.com:8443", Publish: access.DefaultPublish})
	if strings.Count(readme, "```nginx\n") != 1 || !strings.Contains(readme, "```nginx\n"+site+"```\n") {
		t.Errorf("README.md's nginx block is not the template's; it must be:\n%s", site)
	}
}

// The site passes on the address as the browser says it, with its port, which
// nginx's $host leaves out: a CYFR that hears another one signs nobody in.
func TestNginxsSitePassesOnTheWholeAddress(t *testing.T) {
	site := nginxSite(access.Head{Host: "cyfr.example.com:8443", Publish: access.DefaultPublish})
	for _, line := range []string{"proxy_set_header Host $http_host;", "proxy_set_header X-Forwarded-Proto $scheme;"} {
		if !strings.Contains(site, "        "+line+"\n") {
			t.Errorf("nginx's site lacks %q:\n%s", line, site)
		}
	}
}

// personsProxy stands a person's proxy in for cyfr.example.com:8443,
// serving handler over HTTPS, for every request the check makes. Its
// certificate is trusted here alone, as one a person made is; receipt is the
// public logs' receipt served beside it, as a public authority's has.
func personsProxy(t *testing.T, handler http.Handler, receipt ...[]byte) {
	t.Helper()
	srv := httptest.NewUnstartedServer(handler)
	srv.StartTLS()
	srv.TLS.Certificates[0].SignedCertificateTimestamps = receipt
	t.Cleanup(srv.Close)
	client := srv.Client()
	transport := client.Transport.(*http.Transport).Clone()
	transport.TLSClientConfig.ServerName = "example.com"
	transport.DialContext = func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, srv.Listener.Addr().String())
	}
	saved := proxyClient
	t.Cleanup(func() { proxyClient = saved })
	proxyClient = &http.Client{Transport: transport}
}

// forwards is a proxy to the CYFR at to that passes on what CYFR asks for: the
// Host as the browser says it, and the scheme.
func forwards(to *url.URL) http.Handler {
	return &httputil.ReverseProxy{Rewrite: func(r *httputil.ProxyRequest) {
		r.SetURL(to)
		r.SetXForwarded()
		r.Out.Host = r.In.Host
	}}
}

// cyfrBehind is a CYFR's proxy listener as a proxy reaches it: its sign-in
// page, and the live connection for a page at its own address alone, by the
// scheme the proxy says. Where it says none, nothing is answered.
func cyfrBehind(t *testing.T) *url.URL {
	t.Helper()
	mux := http.NewServeMux()
	mux.HandleFunc("/login", func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`<!doctype html><div data-account-directory="https://cyfr.run"></div>`))
	})
	mux.HandleFunc(strings.SplitN(livePath, "?", 2)[0], func(w http.ResponseWriter, r *http.Request) {
		scheme, host, _ := strings.Cut(r.Header.Get("Origin"), "://")
		if told := r.Header.Get("X-Forwarded-Proto"); host != r.Host || told != scheme {
			w.WriteHeader(http.StatusForbidden)
			return
		}
		if ws, err := websocket.Accept(w, r, nil); err == nil {
			_, _, _ = ws.Read(r.Context())
		}
	})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("X-Forwarded-Proto") == "" {
			w.WriteHeader(http.StatusServiceUnavailable)
			_, _ = w.Write([]byte(`{"class":"unavailable","reason":"scheme_unsaid"}`))
			return
		}
		mux.ServeHTTP(w, r)
	}))
	t.Cleanup(srv.Close)
	at, _ := url.Parse(srv.URL)
	return at
}

// Their own proxy's change prints nginx's site and leaves it in CYFR's
// folder, then checks the address once they say it is served: a proxy
// that does not pass the WebSocket upgrade, the port or the scheme, one that cannot reach CYFR,
// another site, and an address this machine cannot reach are each said,
// and asked again; a proxy that passes both ends it.
func TestOwnProxyGetsItsSiteAndIsChecked(t *testing.T) {
	const home = "https://cyfr.example.com:8443"
	for _, c := range []struct {
		name  string
		serve func(t *testing.T)
		said  string
	}{
		{"it serves CYFR", func(t *testing.T) {
			personsProxy(t, forwards(cyfrBehind(t)), []byte("a public log's receipt"))
		}, "A CYFR answers at " + home + ": its sign-in page and its live connection both come through.\n"},
		{"a certificate trusted here alone", func(t *testing.T) {
			personsProxy(t, forwards(cyfrBehind(t)))
		}, home + " brings CYFR, by a certificate this computer trusts and no public authority issued. " +
			"A browser on another computer warns and stops, until that computer trusts it too."},
		{"it does not say the scheme", func(t *testing.T) {
			to := cyfrBehind(t)
			personsProxy(t, &httputil.ReverseProxy{Rewrite: func(r *httputil.ProxyRequest) {
				r.SetURL(to)
				r.Out.Host = r.In.Host
			}}, []byte("a public log's receipt"))
		}, "Your proxy brings " + home + " to CYFR and does not say by which scheme, so CYFR answers nobody there. It must pass X-Forwarded-Proto, as the site above does.\n"},
		{"it says another scheme", func(t *testing.T) {
			next := forwards(cyfrBehind(t)).(*httputil.ReverseProxy)
			says := next.Rewrite
			next.Rewrite = func(r *httputil.ProxyRequest) {
				says(r)
				r.Out.Header.Set("X-Forwarded-Proto", "http")
			}
			personsProxy(t, next, []byte("a public log's receipt"))
		}, home + " brings CYFR's sign-in page, and the live connection its pages need does not come through ("},
		{"it loses the port", func(t *testing.T) {
			to := cyfrBehind(t)
			personsProxy(t, &httputil.ReverseProxy{Rewrite: func(r *httputil.ProxyRequest) {
				r.SetURL(to)
				r.SetXForwarded()
				r.Out.Host, _, _ = strings.Cut(r.In.Host, ":")
			}}, []byte("a public log's receipt"))
		}, home + " brings CYFR's sign-in page, and the live connection its pages need does not come through ("},
		{"it drops the upgrade", func(t *testing.T) {
			next := forwards(cyfrBehind(t))
			personsProxy(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				r.Header.Del("Upgrade")
				next.ServeHTTP(w, r)
			}))
		}, home + " brings CYFR's sign-in page, and the live connection its pages need does not come through ("},
		{"it cannot reach CYFR", func(t *testing.T) {
			personsProxy(t, http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusBadGateway) }))
		}, home + " does not bring CYFR's sign-in page (the sign-in page at " + home + " answered HTTP 502)."},
		{"another site", func(t *testing.T) {
			personsProxy(t, http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte("Welcome to nginx!")) }))
		}, home + " does not bring CYFR's sign-in page (the sign-in page at " + home + " names no directory of accounts (missing))."},
		{"a certificate for another name", func(t *testing.T) {
			personsProxy(t, http.NotFoundHandler())
			proxyClient.Transport.(*http.Transport).TLSClientConfig.ServerName = "elsewhere.test"
		}, home + " does not bring CYFR's sign-in page (tls: failed to verify certificate"},
		{"an address this machine cannot reach", func(t *testing.T) {
			personsProxy(t, http.NotFoundHandler())
			proxyClient.Transport.(*http.Transport).DialContext = func(context.Context, string, string) (net.Conn, error) {
				return nil, &net.OpError{Op: "dial", Net: "tcp", Err: &net.DNSError{Err: "no such host", Name: "cyfr.example.com", IsNotFound: true}}
			}
		}, home + " could not be checked from here ("},
	} {
		t.Run(c.name, func(t *testing.T) {
			newAccessProject(t)
			bootedHere(t)
			c.serve(t)
			answers := []string{"yes", "yes"}
			if c.name != "it serves CYFR" {
				answers = append(answers, "no")
			}
			askTerminal = func() bool { return true }
			askInput = typed(t, answers...)
			var out bytes.Buffer
			if err := runAccess(context.Background(), access.BrowserProxy, accessOptions{domain: "cyfr.example.com:8443", proxyHops: "1"}, false, &out); err != nil {
				t.Fatalf("cyfr access browser proxy: %v\n%s", err, out.String())
			}
			site := nginxSite(access.Head{Host: "cyfr.example.com:8443", Publish: access.DefaultPublish})
			if !strings.Contains(out.String(), "\n\n"+site+"\n") || read(t, nginxSiteFile) != nginxSiteNote+site {
				t.Errorf("nginx's site was not printed and written:\n%s", out.String())
			}
			const question = "Once your proxy serves " + home + ", check it from here? (yes/no) [yes]: "
			_, checked, _ := strings.Cut(out.String(), question)
			if strings.Contains(checked, "everywhere") {
				t.Errorf("the check speaks for other computers:\n%s", checked)
			}
			if !strings.HasPrefix(checked, c.said) || strings.Count(out.String(), question) != len(answers)-1 {
				t.Errorf("the check said:\n%s\nwant:\n%s", checked, c.said)
			}
		})
	}
}

// A certificate with a public log's receipt in it, or served beside it, is a
// public authority's; any other is not, however it is trusted here.
func TestACertificateIsPublicByItsLogsReceipt(t *testing.T) {
	with := func(ids ...asn1.ObjectIdentifier) *x509.Certificate {
		cert := &x509.Certificate{}
		for _, id := range ids {
			cert.Extensions = append(cert.Extensions, pkix.Extension{Id: id})
		}
		return cert
	}
	receipt, names := asn1.ObjectIdentifier{1, 3, 6, 1, 4, 1, 11129, 2, 4, 2}, asn1.ObjectIdentifier{2, 5, 29, 17}
	for name, c := range map[string]struct {
		state  *tls.ConnectionState
		public bool
	}{
		"a receipt in it":             {&tls.ConnectionState{PeerCertificates: []*x509.Certificate{with(names, receipt)}}, true},
		"a receipt beside it":         {&tls.ConnectionState{PeerCertificates: []*x509.Certificate{with(names)}, SignedCertificateTimestamps: [][]byte{{1}}}, true},
		"none":                        {&tls.ConnectionState{PeerCertificates: []*x509.Certificate{with(names)}}, false},
		"a receipt in its issuer's":   {&tls.ConnectionState{PeerCertificates: []*x509.Certificate{with(names), with(receipt)}}, false},
		"no certificate, nor any TLS": {nil, false},
	} {
		if got := publicly(c.state); got != c.public {
			t.Errorf("%s: public %v", name, got)
		}
	}
}
