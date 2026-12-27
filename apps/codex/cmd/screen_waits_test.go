//go:build linux

// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"crypto/x509"
	"encoding/json"
	"errors"
	"html"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/account/accounttest"
	"github.com/cyfr/codex/internal/holder"
	"github.com/cyfr/codex/internal/idle/idletest"
	"github.com/cyfr/codex/internal/version"
)

// hungScreen is a screen whose key is on an account and whose Docker never
// answers, running until the test ends.
type hungScreen struct {
	*runningScreen
	compositor *idletest.Compositor
	passphrase string
	asked      string
}

func startHungScreen(t *testing.T, edit ...func(*holder.Record)) *hungScreen {
	t.Helper()
	screenProject(t)
	// The folder's account service too, or a test of making an account asks
	// cyfr.run: one on this computer, which the folder's client sends
	// nothing (localFolder.transport).
	env, err := os.OpenFile(".env", os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	_, err = env.WriteString("CYFR_DIRECTORY_URL=" + unreachedAccounts + "\n")
	if err = errors.Join(err, env.Close()); err != nil {
		t.Fatal(err)
	}
	passphrase, err := holder.GeneratePassphrase()
	if err != nil {
		t.Fatal(err)
	}
	rec, err := holder.NewSoftware([]byte(passphrase))
	if err != nil {
		t.Fatal(err)
	}
	rec.Identifier, rec.Directory = "per_"+strings.Repeat("e", 64), unreachedAccounts
	for _, e := range edit {
		e(rec)
	}
	device := filepath.Join(os.Getenv("HOME"), ".cyfr", "device")
	if err := os.MkdirAll(device, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := rec.Create(filepath.Join(device, "holder.json")); err != nil {
		t.Fatal(err)
	}
	seen := t.TempDir()
	h := &hungScreen{passphrase: passphrase, asked: filepath.Join(seen, "asked")}
	h.compositor = screenCompositor(t, idletest.Options{})
	programs := quietScreen()
	// sleep-ok: stand-ins that run until what started them ends them
	programs["docker"] = "echo asked $$ >>" + h.asked + "\nexec /bin/sleep 100"
	screenPrograms(t, programs)
	h.runningScreen = startScreen(t)
	return h
}

// unreachedAccounts is the hung screen's account service.
const unreachedAccounts = "https://accounts.localhost"

// ownProcessVar names the case a run of this test binary runs alone
// (inOwnProcess).
const ownProcessVar = "CYFR_CMD_TEST_OWN_PROCESS"

// inOwnProcess reports whether the calling case was run, and passed, in a
// run of this test binary of its own, where it alone runs: the caller
// then returns. In that run it answers false, and the case runs. What the
// case changes for its whole process, such as the roots it trusts
// (trustTestServers), ends with that run, and no other case meets it.
func inOwnProcess(t *testing.T) bool {
	t.Helper()
	if os.Getenv(ownProcessVar) == t.Name() {
		return false
	}
	run := exec.Command(os.Args[0], "-test.run=^"+regexp.QuoteMeta(t.Name())+"$", "-test.count=1", "-test.v")
	run.Env = append(os.Environ(), ownProcessVar+"="+t.Name())
	out, err := run.CombinedOutput()
	if err != nil {
		t.Fatalf("%s in its own process: %v\n%s", t.Name(), err, out)
	}
	if !strings.Contains(string(out), "--- PASS: "+t.Name()) {
		t.Fatalf("%s did not run in its own process:\n%s", t.Name(), out)
	}
	return true
}

// screenAccounts is the folder's account service, accounts, as the
// screen's shell reaches it: the screen makes its shell itself
// (runScreenShell), whose client reaches an account service this
// computer's own way, by its own roots and a connection to the service's
// name (localFolder.transport). The roots trust the test servers'
// certificate for the rest of this process, which is the case's own
// (inOwnProcess), and that connection reaches accounts here and through
// no proxy, for the rest of the process too: the shell's client may still
// be dialling a connection its ended request began when the case ends,
// and that dial reads dialTCP.
func screenAccounts(t *testing.T, accounts *accounttest.Service) {
	t.Helper()
	if os.Getenv(ownProcessVar) != t.Name() {
		t.Fatal("the test servers' certificate is trusted only in a case's own process (inOwnProcess)")
	}
	trustTestServers(accounts.Certificate())
	at, err := url.Parse(accounts.URL())
	if err != nil {
		t.Fatal(err)
	}
	name := hostPort(at)
	savedDial := dialTCP
	dialTCP = func(ctx context.Context, network, address string) (net.Conn, error) {
		if address == name {
			address = accounts.Addr()
		}
		return savedDial(ctx, network, address)
	}
	computersProxy = func(*http.Request) (*url.URL, error) { return nil, nil }
}

var trustedTestServers sync.Once

// trustTestServers adds certificate, the one every test server answers
// with, to this process's own roots, once and for the rest of the run,
// which is one case's alone (screenAccounts): roots set later replace the
// system's only under GODEBUG x509usefallbackroots, which is read as they
// are set.
func trustTestServers(certificate *x509.Certificate) {
	trustedTestServers.Do(func() {
		roots, err := x509.SystemCertPool()
		if err != nil {
			roots = x509.NewCertPool()
		}
		roots.AddCert(certificate)
		godebug, had := os.LookupEnv("GODEBUG")
		os.Setenv("GODEBUG", strings.TrimPrefix(godebug+",x509usefallbackroots=1", ","))
		x509.SetFallbackRoots(roots)
		if had {
			os.Setenv("GODEBUG", godebug)
		} else {
			os.Unsetenv("GODEBUG")
		}
	})
}

func (h *hungScreen) timesAsked() int {
	raw, _ := os.ReadFile(h.asked)
	return strings.Count(string(raw), "asked")
}

func (h *hungScreen) until(what string, ok func() bool) {
	h.t.Helper()
	for deadline := time.Now().Add(15 * time.Second); !ok(); {
		if time.Now().After(deadline) {
			h.t.Fatalf("never: %s", what)
		}
		time.Sleep(20 * time.Millisecond) // sleep-ok: polls an observable condition
	}
}

// unlocking begins an unlock and returns once Docker holds it.
func (h *hungScreen) unlocking() <-chan struct{} {
	h.t.Helper()
	h.shows(watchedPage)
	h.until("the page's reading reached Docker", func() bool { return h.timesAsked() > 0 })
	before := h.timesAsked()
	answered := make(chan struct{})
	go func() {
		defer close(answered)
		if resp, err := h.ask(http.MethodPost, "/unlock", url.Values{"secret": {h.passphrase}}); err == nil {
			resp.Body.Close()
		}
	}()
	h.until("the unlock reached Docker", func() bool { return h.timesAsked() > before })
	return answered
}

// soon is f, which is to wait for nothing Docker holds.
func (h *hungScreen) soon(what string, f func()) {
	h.t.Helper()
	began := time.Now()
	f()
	if took := time.Since(began); took > productBounds.answerWithin {
		h.t.Errorf("%s took %v", what, took)
	}
}

// With Docker never answering, the screen's page says at once that CYFR
// is starting, and says it again as it refreshes.
func TestScreenShell_AHungDockerHoldsUpNoPage(t *testing.T) {
	h := startHungScreen(t)
	h.shows(watchedPage)
	h.until("the page's reading reached Docker", func() bool { return h.timesAsked() > 0 })
	h.soon("a page beside the reading", func() {
		resp, err := h.ask(http.MethodGet, "/", nil)
		if err != nil {
			t.Fatal(err)
		}
		raw, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		if page := html.UnescapeString(string(raw)); !strings.Contains(page, watchedPage) || !strings.Contains(page, `http-equiv="refresh"`) {
			t.Fatalf("the page is\n%s", page)
		}
	})
}

// A suspend locks at once beside an unlock Docker holds, and the watches
// take none of it for a sleep they were not told of.
func TestScreenShell_ASuspendWaitsForNoUnlock(t *testing.T) {
	said, err := os.Create(filepath.Join(t.TempDir(), "stderr"))
	if err != nil {
		t.Fatal(err)
	}
	stderr := os.Stderr
	os.Stderr = said
	t.Cleanup(func() {
		os.Stderr = stderr
		said.Close()
	})
	h := startHungScreen(t)
	unlocked := h.unlocking()
	if err := syscall.Kill(os.Getpid(), syscall.SIGUSR1); err != nil {
		t.Fatal(err)
	}
	h.soon("the suspend's lock", func() { <-unlocked })
	// sleep-ok: two looks of the watches, where a late lock would be seen
	time.Sleep(2*watchesTick + watchesTick/2)
	h.shows(watchedPage)
	if raw, _ := os.ReadFile(said.Name()); strings.Contains(string(raw), "this device slept") {
		t.Fatalf("the watches said %s", raw)
	}
}

// A lost watch says why at once beside an unlock Docker holds.
func TestScreenShell_ALostWatchWaitsForNoUnlock(t *testing.T) {
	h := startHungScreen(t)
	unlocked := h.unlocking()
	h.compositor.Stop()
	h.soon("the reason", func() { h.shows(idleUnwatched) })
	h.soon("the loss's lock", func() { <-unlocked })
}

// The app's lock (a page it lost, among others) locks an unlock still in
// flight, which no page is left to finish for.
func TestScreenShell_TheAppsLockLocksAnUnlockInFlight(t *testing.T) {
	h := startHungScreen(t)
	unlocked := h.unlocking()
	h.app.send(mainLocks)
	h.soon("the app's lock", func() { <-unlocked })
}

// It locks with nothing in flight and no channel open too: the proof a
// typed passphrase handed the page ends with that page.
func TestScreenShell_TheAppsLockLocksWithNothingInFlight(t *testing.T) {
	h := startHungScreen(t, func(r *holder.Record) { r.Identifier, r.Directory = "", "" })
	post := h.posted
	_, after, ok := strings.Cut(post("/create", url.Values{"name": {"ada"}, "secret": {h.passphrase}}), `data-proof="`)
	proof, _, _ := strings.Cut(after, `"`)
	if !ok || proof == "" {
		t.Fatal("the typed passphrase handed its page no proof")
	}
	if page := post("/saved", url.Values{"proof": {proof}}); strings.Contains(page, onlyThatPage) {
		t.Fatalf("that page's proof was refused before the app's lock:\n%s", page)
	}
	h.app.send(mainLocks)
	h.app.until("locked")
	if page := post("/saved", url.Values{"proof": {proof}}); !strings.Contains(page, onlyThatPage) {
		t.Fatalf("the proof outlived the app's lock:\n%s", page)
	}
}

// A recovery code shown and not yet saved ends with the app's lock: the
// screen's next page is the account made again.
func TestScreenShell_TheAppsLockEndsAnUnsavedRecoveryCode(t *testing.T) {
	if inOwnProcess(t) {
		return
	}
	screenProject(t)
	dir, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	// The folder's account service is this test's own, so the test asks
	// no network.
	accounts := accounttest.NewTLS(t)
	screenAccounts(t, accounts)
	port := screenCYFR(t)
	env := "CYFR_BROWSER=none\nCYFR_PORT=" + port + "\n" + screenToken + "CYFR_DIRECTORY_URL=" + accounts.URL() + "\n" + testLinkLine
	if err := os.WriteFile(".env", []byte(env), 0o600); err != nil {
		t.Fatal(err)
	}
	container, err := json.Marshal(map[string]any{"id": "c0ffee", "running": true, "started": "t1", "dir": dir, "home": servedHome,
		"ports": map[string]any{port + "/tcp": []map[string]string{{"HostIp": "127.0.0.1", "HostPort": port}}}})
	if err != nil {
		t.Fatal(err)
	}
	h := &hungScreen{}
	h.compositor = screenCompositor(t, idletest.Options{})
	programs := quietScreen()
	programs["docker"] = "case \"$1\" in\ncontext) echo unix:///var/run/docker.sock;;\nps) echo c0ffee;;\ninspect) echo '" + string(container) + "';;\nesac"
	screenPrograms(t, programs)
	h.runningScreen = startScreen(t)
	h.shows(`href="/?way=new"`)

	drawn := pageCode.FindStringSubmatch(h.posted("/passphrase", url.Values{}))
	if drawn == nil {
		t.Fatal("no passphrase was drawn")
	}
	setUp := h.posted("/setup", url.Values{"name": {"ada"}, "secret": {drawn[1]}, "again": {drawn[1]}})
	proof := pageProof.FindStringSubmatch(setUp)
	if proof == nil {
		t.Fatalf("setup reached no recovery code:\n%s", setUp)
	}
	h.app.send(mainLocks)
	h.app.until("locked")
	if page := h.posted("/", nil); !strings.Contains(page, "No @name yet?") {
		t.Fatalf("after the app's lock the account is not to be made again:\n%s", page)
	}
	if page := h.posted("/saved", url.Values{"proof": {proof[1]}}); !strings.Contains(page, onlyThatPage) {
		t.Fatalf("the code's proof outlived the app's lock:\n%s", page)
	}
}

// screenCYFR is the port of a stand-in for the folder's CYFR on loopback,
// which answers every request not found.
func screenCYFR(t *testing.T) string {
	t.Helper()
	cyfr := httptest.NewServer(http.NotFoundHandler())
	t.Cleanup(cyfr.Close)
	at, err := url.Parse(cyfr.URL)
	if err != nil {
		t.Fatal(err)
	}
	return at.Port()
}

// posted is the page a form is answered with, or with no fields the page
// at path.
func (h *hungScreen) posted(path string, fields url.Values) string {
	h.t.Helper()
	method := http.MethodPost
	if fields == nil {
		method = http.MethodGet
	}
	resp, err := h.ask(method, path, fields)
	if err != nil {
		h.t.Fatal(err)
	}
	raw, err := io.ReadAll(resp.Body)
	resp.Body.Close()
	if err != nil {
		h.t.Fatal(err)
	}
	return html.UnescapeString(string(raw))
}

const onlyThatPage = "Only the page this device's PIN or passphrase was typed on can do that."

// mainLocks is main's lock, as the app sends it when it lost its page.
const mainLocks = `{"version":2,"type":"lock"}`

// Where only a new login gives the screen's setup's work the docker group,
// the screen's page says so in place of "CYFR is starting", which is for a
// CYFR that may yet answer.
func TestScreenShell_SaysToLogInAgainWhereThatIsWhatIsMissing(t *testing.T) {
	screenProject(t)
	t.Setenv(workStaleGroup, "1")
	_ = screenCompositor(t, idletest.Options{})
	programs := quietScreen()
	// This computer's own Docker, whose socket refuses a process without
	// the docker group.
	programs["docker"] = `[ "$1" = context ] && echo unix:///var/run/docker.sock && exit 0
echo "permission denied while trying to connect to the Docker daemon socket at unix:///var/run/docker.sock" >&2
exit 1`
	screenPrograms(t, programs)
	s := startScreen(t)
	s.shows(loginAgain)
	resp, err := s.ask(http.MethodGet, "/", nil)
	if err != nil {
		t.Fatal(err)
	}
	raw, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if page := html.UnescapeString(string(raw)); strings.Contains(page, "CYFR is starting") {
		t.Fatalf("the page says CYFR is starting:\n%s", page)
	}
}

// A screen that ends while its context lives on, main's pipe ending,
// ends the reading it began too: the Docker call that holds it is gone at
// once, not at the reading's own bound.
func TestScreenShell_AScreenThatEndsEndsItsReadings(t *testing.T) {
	h := startHungScreen(t)
	h.shows(watchedPage)
	h.until("the page's reading reached Docker", func() bool { return h.timesAsked() > 0 })
	h.app.reply.Close()
	select {
	case err := <-h.ended:
		if err != nil {
			t.Fatalf("the screen ended with %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the screen did not end")
	}
	ended := time.Now()
	// The Docker calls this screen's readings made, by pid, and no other
	// program's on this computer.
	h.until("the Docker call the reading held to end", func() bool {
		raw, _ := os.ReadFile(h.asked)
		for _, line := range strings.Split(strings.TrimSpace(string(raw)), "\n") {
			if f := strings.Fields(line); len(f) == 2 {
				if pid, err := strconv.Atoi(f[1]); err == nil && !gone(pid) {
					return false
				}
			}
		}
		return true
	})
	if took := time.Since(ended); took > 3*time.Second {
		t.Fatalf("the reading's Docker call ended %v after the screen", took)
	}
}

// The screen's warning is read as each page is drawn: one shell on one
// listener, its CYFR answering and its folder set to the app's release,
// draws its lock page with no warning; once only the folder's release
// changes, as a `cyfr update` at the same address leaves it, the next
// lock page from that listener names the folder's release.
func TestScreenShell_TheNextLockPageNamesTheFolderUpdatedAtItsAddress(t *testing.T) {
	if inOwnProcess(t) {
		return
	}
	screenProject(t)
	saved := version.Version
	t.Cleanup(func() { version.Version = saved })
	version.Version = "0.6.0"
	dir, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	compose := func(tag string) {
		if err := os.WriteFile("docker-compose.yml", []byte("services:\n  cyfr:\n    image: ghcr.io/cyfrworks/cyfr:"+tag+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	compose("0.6.0")
	accounts := accounttest.NewTLS(t)
	screenAccounts(t, accounts)
	port := screenCYFR(t)
	env := "CYFR_BROWSER=none\nCYFR_PORT=" + port + "\n" + screenToken + "CYFR_DIRECTORY_URL=" + accounts.URL() + "\n" + testLinkLine
	if err := os.WriteFile(".env", []byte(env), 0o600); err != nil {
		t.Fatal(err)
	}
	container, err := json.Marshal(map[string]any{"id": "c0ffee", "running": true, "started": "t1", "dir": dir, "home": servedHome,
		"ports": map[string]any{port + "/tcp": []map[string]string{{"HostIp": "127.0.0.1", "HostPort": port}}}})
	if err != nil {
		t.Fatal(err)
	}
	h := &hungScreen{}
	h.compositor = screenCompositor(t, idletest.Options{})
	programs := quietScreen()
	programs["docker"] = "case \"$1\" in\ncontext) echo unix:///var/run/docker.sock;;\nps) echo c0ffee;;\ninspect) echo '" + string(container) + "';;\nesac"
	screenPrograms(t, programs)
	h.runningScreen = startScreen(t)
	h.shows(`href="/?way=new"`)
	drawn := pageCode.FindStringSubmatch(h.posted("/passphrase", url.Values{}))
	if drawn == nil {
		t.Fatal("no passphrase was drawn")
	}
	proof := pageProof.FindStringSubmatch(h.posted("/setup", url.Values{"name": {"ada"}, "secret": {drawn[1]}, "again": {drawn[1]}}))
	if proof == nil {
		t.Fatal("setup reached no recovery code")
	}
	h.posted("/saved", url.Values{"proof": {proof[1]}})
	h.app.send(mainLocks)
	h.app.until("locked")
	const named = "is set to release 0.6.1"
	if page := h.posted("/", nil); !strings.Contains(page, "CYFR is locked") || strings.Contains(page, "is set to release") {
		t.Fatalf("the lock page, the releases agreeing:\n%s", page)
	}
	compose("0.6.1")
	if page := h.posted("/", nil); !strings.Contains(page, "CYFR is locked") || !strings.Contains(page, named) {
		t.Fatalf("the next lock page does not name the folder's release:\n%s", page)
	}
}

// No case's trust of the test servers' certificate reaches another case:
// after the cases that trust it, each in its own process (inOwnProcess),
// this process still refuses a TLS test server it never trusted.
func TestTheTestServersCertificateIsTrustedInNoOtherCase(t *testing.T) {
	srv := httptest.NewTLSServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {}))
	defer srv.Close()
	resp, err := (&http.Client{Transport: &http.Transport{}}).Get(srv.URL)
	if err == nil {
		resp.Body.Close()
		t.Fatal("this process trusts the test servers' certificate")
	}
	var unknown x509.UnknownAuthorityError
	if !errors.As(err, &unknown) {
		t.Fatalf("the test server was refused for another reason: %v", err)
	}
}
