// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"cmp"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/setup"
	"github.com/spf13/cobra"
)

// No test resolves a name over the network: every domain resolves, unless
// a test stands in otherwise.
func init() { lookupDomain = func(context.Context, string) error { return nil } }

// A public domain is resolved before the change ends on Done; one that
// does not resolve from this machine is said in Done's place, with what
// the change left: CYFR set to be reached there, its certificate waiting
// on the domain's DNS. The change stands and is no failure.
func TestAccessPublicSaysADomainThatDoesNotResolve(t *testing.T) {
	s := newAccessProject(t)
	saved := lookupDomain
	t.Cleanup(func() { lookupDomain = saved })
	var asked []string
	lookupDomain = func(_ context.Context, domain string) error {
		asked = append(asked, domain)
		return &net.DNSError{Err: "no such host", Name: "cyfr.example.com", IsNotFound: true}
	}
	var out bytes.Buffer
	if err := runAccess(context.Background(), access.BrowserDomain, accessOptions{domain: "cyfr.example.com"}, true, &out); err != nil {
		t.Fatalf("cyfr access browser domain: %v\n%s", err, out.String())
	}
	want := "CYFR will be reached by anyone on the internet, who still has to sign in, at https://cyfr.example.com, through ports 80 and 443 on this machine.\n" +
		"CYFR is set to be reached by anyone on the internet, who still has to sign in, at https://cyfr.example.com, through ports 80 and 443 on this machine, but cyfr.example.com does not resolve from this machine (lookup cyfr.example.com: no such host). No one reaches CYFR there, and no certificate is issued, until the domain's DNS names this machine's public address; CYFR takes its certificate once it does, and cyfr access status shows it.\n" +
		addressShown(t, "https://cyfr.example.com")
	if out.String() != want {
		t.Errorf("cyfr access printed:\n%s\nwant:\n%s", out.String(), want)
	}
	if !slices.Equal(asked, []string{"cyfr.example.com"}) || len(s.switches) != 1 || accessOf(t) != access.BrowserDomain {
		t.Errorf("resolved %v, %d switches, CYFR reached as %s; want cyfr.example.com resolved once after one switch to domain", asked, len(s.switches), accessOf(t))
	}

	// A lookup that times out, or fails short of an answer, is a check
	// this machine could not make, never a name that does not resolve.
	for i, failed := range []error{
		context.DeadlineExceeded,
		&net.DNSError{Err: "i/o timeout", Name: "cyfr.example.com", IsTimeout: true},
		&net.DNSError{Err: "server misbehaving", Name: "cyfr.example.com", IsTemporary: true},
	} {
		domain := fmt.Sprintf("c%d.example.com", i)
		lookupDomain = func(context.Context, string) error { return failed }
		out.Reset()
		if err := runAccess(context.Background(), access.BrowserDomain, accessOptions{domain: domain}, true, &out); err != nil {
			t.Fatalf("cyfr access browser domain: %v\n%s", err, out.String())
		}
		reached := "by anyone on the internet, who still has to sign in, at https://" + domain + ", through ports 80 and 443 on this machine"
		want := "CYFR will be reached " + reached + ".\n" +
			"CYFR is set to be reached " + reached + ", but this machine could not check whether " + domain + " resolves (" + failed.Error() + "). CYFR takes its certificate once the domain's DNS names this machine's public address; cyfr access status shows whether it has one.\n" +
			addressShown(t, "https://"+domain)
		if out.String() != want {
			t.Errorf("after %v cyfr access printed:\n%s\nwant:\n%s", failed, out.String(), want)
		}
	}
	lookupDomain = func(_ context.Context, domain string) error { asked = append(asked, domain); return nil }

	// none and tailnet name no domain to resolve.
	asked = nil
	if err := runAccess(context.Background(), access.BrowserNone, accessOptions{}, true, &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	if len(asked) != 0 {
		t.Errorf("none resolved %v", asked)
	}
}

// newAccessProject makes the working directory a project whose .env is the
// shipped template written for a server with no browser address, as init
// writes it.
func newAccessProject(t *testing.T) *fakeStack {
	t.Helper()
	newInitProject(t)
	holdShippedCompose(t)
	s := useFakeEngine(t)
	if err := initProject(context.Background(), initOptions{noPull: true}, nil, &bytes.Buffer{}, &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	s.locks, s.switches = 0, nil
	return s
}

// holdShippedCompose lays the shipped docker-compose.yml down in the
// working directory, as a CYFR's folder holds it beside its .env.
func holdShippedCompose(t *testing.T) {
	t.Helper()
	if err := os.WriteFile("docker-compose.yml", shippedCompose(t), 0o644); err != nil {
		t.Fatal(err)
	}
}

// `cyfr access browser <kind>` shows the change before it makes it: who will reach
// CYFR and where, then each other setting that changes, and when the
// address changes on a CYFR someone may be set up on (its database exists),
// what changes with it; it makes the change only once confirmed, as a switch
// bound to both digests the preview showed, under the lock.
func TestAccessShowsTheChangeAndSwitchesOnceConfirmed(t *testing.T) {
	s := newAccessProject(t)
	if err := os.WriteFile(filepath.Join("data", "cyfr.db"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	s.addressChanges = []string{"Every browser signs in again.", "Update your OAuth apps."}
	askTerminal = func() bool { return true }
	askInput = strings.NewReader("yes\n")
	var out bytes.Buffer
	if err := runAccess(context.Background(), access.BrowserDomain, accessOptions{domain: "cyfr.example.com", acmeEmail: "ops@example.com"}, false, &out); err != nil {
		t.Fatalf("cyfr access browser domain: %v\n%s", err, out.String())
	}
	text := out.String()
	preview := "CYFR will be reached by anyone on the internet, who still has to sign in, at https://cyfr.example.com, through ports 80 and 443 on this machine.\n" +
		"  Certificate email: none → ops@example.com\n" +
		"The address changes, so:\n  1. Every browser signs in again.\n  2. Update your OAuth apps.\n" +
		"Accounts and their passkeys do not change: they live at the account service, not at CYFR's address.\n" +
		"Make this change? (yes/no) [no]: "
	// After the change nothing more is said but the address and its QR
	// code: the preview listed what changes, and the setup link opens
	// nothing on a CYFR someone is set up on.
	done := "Done. CYFR is reached by anyone on the internet, who still has to sign in, at https://cyfr.example.com, through ports 80 and 443 on this machine.\n" +
		addressShown(t, "https://cyfr.example.com")
	if text != preview+done {
		t.Errorf("cyfr access printed:\n%s\nwant:\n%s", text, preview+done)
	}
	if len(s.switches) != 1 || s.locks != 1 {
		t.Fatalf("%d switches under %d locks, want one under the lock", len(s.switches), s.locks)
	}
	sw := s.switches[0]
	before := access.Head{Browser: "none", Host: "localhost", Port: 4000, Profiles: []string{access.ProfileLink}}
	if !requestIDPattern.MatchString(sw.ID) || sw.OldDigest != before.Digest() || sw.NewDigest == "" || sw.Target != (access.Target{Browser: "domain", Domain: "cyfr.example.com", ACMEEmail: "ops@example.com"}) {
		t.Errorf("the switch was %+v", sw)
	}
	if got := accessOf(t); got != access.BrowserDomain {
		t.Errorf("the home is %s after the switch", got)
	}
	if holder := s.held(); holder != "" {
		t.Errorf("the lock is still held, by %s", holder)
	}
}

// On a CYFR that never booted, no one is signed in or connected at the old
// address: the preview lists nothing of it, and after the change the next
// step is cyfr up and the setup link at the new address.
func TestAccessListsNoConsequenceWhenNoOneIsSetUp(t *testing.T) {
	s := newAccessProject(t)
	s.addressChanges = []string{"Every browser signs in again.", "Update your OAuth apps."}
	askTerminal = func() bool { return true }
	askInput = strings.NewReader("yes\n")
	var out bytes.Buffer
	if err := runAccess(context.Background(), access.BrowserDomain, accessOptions{domain: "cyfr.example.com"}, false, &out); err != nil {
		t.Fatalf("cyfr access browser domain: %v\n%s", err, out.String())
	}
	want := "CYFR will be reached by anyone on the internet, who still has to sign in, at https://cyfr.example.com, through ports 80 and 443 on this machine.\n" +
		"Make this change? (yes/no) [no]: " +
		"Done. CYFR is reached by anyone on the internet, who still has to sign in, at https://cyfr.example.com, through ports 80 and 443 on this machine.\n" +
		addressShown(t, "https://cyfr.example.com") +
		"Next: cyfr up. Then open https://cyfr.example.com/setup#" + setupTokenOf(t) + " to set up its first person.\n"
	if out.String() != want {
		t.Errorf("cyfr access printed:\n%s\nwant:\n%s", out.String(), want)
	}
}

// With no setup token in .env there is no setup link: on a CYFR that never
// booted the change ends with no setup step.
func TestAccessSaysNoSetupLinkWithoutASetupToken(t *testing.T) {
	s := newAccessProject(t)
	s.addressChanges = []string{"Every browser signs in again."}
	env := regexp.MustCompile(`(?m)^CYFR_SETUP_TOKEN=.*\n`).ReplaceAllString(read(t, ".env"), "")
	if err := os.WriteFile(".env", []byte(env), 0o600); err != nil {
		t.Fatal(err)
	}
	askTerminal = func() bool { return true }
	askInput = strings.NewReader("yes\n")
	var out bytes.Buffer
	if err := runAccess(context.Background(), access.BrowserDomain, accessOptions{domain: "cyfr.example.com"}, false, &out); err != nil {
		t.Fatalf("cyfr access browser domain: %v\n%s", err, out.String())
	}
	want := "CYFR will be reached by anyone on the internet, who still has to sign in, at https://cyfr.example.com, through ports 80 and 443 on this machine.\n" +
		"Make this change? (yes/no) [no]: " +
		"Done. CYFR is reached by anyone on the internet, who still has to sign in, at https://cyfr.example.com, through ports 80 and 443 on this machine.\n" +
		addressShown(t, "https://cyfr.example.com")
	if out.String() != want {
		t.Errorf("cyfr access printed:\n%s\nwant:\n%s", out.String(), want)
	}
}

// Unconfirmed, nothing changes: an answer other than yes, which says so
// and is no failure, and no terminal to ask on without --yes, which
// refuses before the lock.
func TestAccessChangesNothingUnconfirmed(t *testing.T) {
	s := newAccessProject(t)
	before := read(t, ".env")
	askTerminal = func() bool { return true }
	askInput = strings.NewReader("no\n")
	var declined bytes.Buffer
	err := runAccess(context.Background(), access.BrowserDomain, accessOptions{domain: "cyfr.example.com"}, false, &declined)
	if err != nil || !strings.HasSuffix(declined.String(), "Make this change? (yes/no) [no]: Nothing changed.\n") {
		t.Errorf("a declined change answered %v:\n%s", err, declined.String())
	}
	askTerminal = func() bool { return false }
	locks := s.locks
	err = runAccess(context.Background(), access.BrowserDomain, accessOptions{domain: "cyfr.example.com"}, false, &bytes.Buffer{})
	if err == nil || !strings.Contains(err.Error(), "Nothing changed: there is no terminal to confirm the change on. Run it again with --yes") || s.locks != locks {
		t.Errorf("a change with no terminal and no --yes answered %v (locks %d → %d)", err, locks, s.locks)
	}
	if len(s.switches) != 0 || read(t, ".env") != before {
		t.Errorf("an unconfirmed change switched %+v", s.switches)
	}
	var out bytes.Buffer
	if err := runAccess(context.Background(), access.BrowserDomain, accessOptions{domain: "cyfr.example.com"}, true, &out); err != nil || accessOf(t) != access.BrowserDomain {
		t.Errorf("--yes did not make the change: %v", err)
	}
	// The fake engine's preview names no change of address here.
	if strings.Contains(out.String(), "The address changes") {
		t.Errorf("a change the preview says keeps the address listed what changes with it:\n%s", out.String())
	}
}

// noInput is a terminal's input no test may read from.
type noInput struct{ t *testing.T }

func (r noInput) Read([]byte) (int, error) {
	r.t.Error("the command read its input")
	return 0, io.EOF
}

// With no terminal to confirm on and no --yes, `cyfr access browser <kind>` shows the
// change when its preview needs no join, and refuses it, without the lock,
// any change or a read of its input; a change that needs the machine
// joined first is refused before the join.
func TestAccessWithoutAConfirmationShowsTheChangeAndMakesNone(t *testing.T) {
	s := newAccessProject(t)
	before := read(t, ".env")
	askTerminal = func() bool { return false }
	askInput = noInput{t}
	var out bytes.Buffer
	err := runAccess(context.Background(), access.BrowserDomain, accessOptions{domain: "cyfr.example.com"}, false, &out)
	if err == nil || !strings.Contains(err.Error(), "Nothing changed: there is no terminal to confirm the change on. Run it again with --yes") || ExitStatus(err) != exitFailure {
		t.Errorf("an unconfirmed change answered %v", err)
	}
	if !strings.Contains(out.String(), "CYFR will be reached by anyone on the internet, who still has to sign in, at https://cyfr.example.com, through ports 80 and 443 on this machine.\n") {
		t.Errorf("the change was not shown:\n%s", out.String())
	}
	for name, o := range map[string]accessOptions{"a machine not joined": {}, "a new node": {newNode: true}} {
		out.Reset()
		err := runAccess(context.Background(), access.BrowserTailnet, o, false, &out)
		if err == nil || !strings.Contains(err.Error(), "Nothing changed: this machine must join your tailnet before the change can be shown") {
			t.Errorf("%s: an unconfirmed tailnet change answered %v", name, err)
		}
		if out.Len() != 0 {
			t.Errorf("%s: an unconfirmed tailnet change printed %q", name, out.String())
		}
	}
	if s.locks != 0 || len(s.switches) != 0 || len(s.joins) != 0 || read(t, ".env") != before {
		t.Errorf("an unconfirmed change took the lock (%d), switched (%v) or joined (%v)", s.locks, s.switches, s.joins)
	}
}

// For tailnet the machine joins first, printing the approval link, under a
// join request id derived from the switch's; the switch takes the joined
// machine. A machine already joined
// is not joined again, and --new-node always joins.
func TestAccessTailnetJoinsFirstUnlessJoined(t *testing.T) {
	s := newAccessProject(t)
	var out bytes.Buffer
	if err := runAccess(context.Background(), access.BrowserTailnet, accessOptions{hostname: "home"}, true, &out); err != nil {
		t.Fatalf("cyfr access browser tailnet: %v\n%s", err, out.String())
	}
	if !strings.Contains(out.String(), "open this link and approve the machine within 10 minutes:\n  https://login.tailscale.com/a/approve-test\n") {
		t.Errorf("the approval link is not printed:\n%s", out.String())
	}
	if len(s.switches) != 1 || !requestIDPattern.MatchString(s.switches[0].ID) {
		t.Fatalf("the switch was %+v", s.switches)
	}
	id := s.switches[0].ID
	if len(s.joins) != 1 || s.joins[0].ID != joinRequestID(id) || s.joins[0].Hostname != "home" || s.joins[0].NewNode {
		t.Fatalf("the join was %+v", s.joins)
	}
	if joinRequestID(id) == id || !requestIDPattern.MatchString(joinRequestID(id)) || joinRequestID(id) != joinRequestID(id) {
		t.Errorf("the join's request id %q is no request id of its own", joinRequestID(id))
	}
	if s.switches[0].JoinID != "join-"+joinRequestID(id) {
		t.Fatalf("the switch was %+v", s.switches)
	}
	if host, _ := projectEnv(t).value("CYFR_HOST"); host != "cyfr.tail1234.ts.net" {
		t.Errorf("CYFR_HOST is %q", host)
	}

	// Joined already: the preview takes the machine as it is.
	s = newAccessProject(t)
	s.joined[""] = access.Join{Name: "cyfr.tail1234.ts.net", NodeID: "nTESTNODE1CNTRL"}
	if err := runAccess(context.Background(), access.BrowserTailnet, accessOptions{}, true, &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	if len(s.joins) != 0 || len(s.switches) != 1 || s.switches[0].JoinID != "" {
		t.Errorf("a joined machine was joined again: joins %+v, switches %+v", s.joins, s.switches)
	}

	// --new-node replaces the identity, so it joins.
	s = newAccessProject(t)
	s.joined[""] = access.Join{Name: "cyfr.tail1234.ts.net", NodeID: "nTESTNODE1CNTRL"}
	if err := runAccess(context.Background(), access.BrowserTailnet, accessOptions{newNode: true}, true, &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	if len(s.joins) != 1 || !s.joins[0].NewNode {
		t.Errorf("--new-node did not join as a new node: %+v", s.joins)
	}
}

// Every refusal is its sentence, word for word the generated one, and a
// failure: from the switch's receipt, the preview, the lock, the
// engine's open and the join; a tailnet option for another kind and a
// request id that is none refuse before the lock.
func TestAccessRefusalsAreTheirSentences(t *testing.T) {
	rolled := access.Receipt{Op: "switch", State: "completed", Outcome: "rolled_back", Code: "access_rolled_back", Payload: map[string]string{"new": "public", "old": "local", "reason": "cyfr did not become healthy"}}
	cases := []struct {
		name    string
		prepare func(s *fakeStack)
		browser string
		o       accessOptions
		want    string
	}{
		{"a rolled-back switch", func(s *fakeStack) { s.switchReceipt = &rolled }, access.BrowserDomain, accessOptions{domain: "cyfr.example.com"}, access.Refuse(rolled.Code, rolled.Payload).Message()},
		{"no change", nil, access.BrowserNone, accessOptions{}, "CYFR is already reached that way, at http://h-"},
		{"an option of another kind", nil, access.BrowserNone, accessOptions{domain: "cyfr.example.com"}, access.Refuse("access_option_outside_browser", map[string]string{"option": "--domain", "browser": "none"}).Message()},
		{"a publication for a domain", nil, access.BrowserDomain, accessOptions{domain: "cyfr.example.com", publish: access.DefaultPublish}, access.Refuse("access_option_outside_browser", map[string]string{"option": "--publish", "browser": "domain"}).Message()},
		{"proxy with no stated trust", nil, access.BrowserProxy, accessOptions{domain: "cyfr.example.com"}, access.Refuse("access_proxy_trust_missing", nil).Message()},
		{"the lock held", func(s *fakeStack) { s.holder = "update" }, access.BrowserDomain, accessOptions{domain: "cyfr.example.com"}, "Another cyfr command holds CYFR's lock (`update`)"},
		{"COMPOSE_* in .env", func(*fakeStack) {
			f, _ := os.OpenFile(".env", os.O_APPEND|os.O_WRONLY, 0)
			f.WriteString("COMPOSE_PROFILES=domain,tailnet\n")
			f.Close()
		}, access.BrowserNone, accessOptions{}, access.Refuse("compose_env_refused", map[string]string{"key": "COMPOSE_PROFILES"}).Message()},
		{"HTTPS off", func(s *fakeStack) {
			s.join = func(ctx context.Context, r access.JoinRequest) (access.Receipt, error) {
				return access.Receipt{Op: "join", State: "completed", Outcome: "failed", Code: "tailnet_https_off", Payload: map[string]string{"name": "cyfr.tail1234.ts.net"}}, nil
			}
		}, access.BrowserTailnet, accessOptions{}, access.Refuse("tailnet_https_off", map[string]string{"name": "cyfr.tail1234.ts.net"}).Message()},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			s := newAccessProject(t)
			if c.prepare != nil {
				c.prepare(s)
			}
			err := runAccess(context.Background(), c.browser, c.o, true, &bytes.Buffer{})
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("cyfr access answered %v, want %q", err, c.want)
			}
			var r *access.Refusal
			if strings.Contains(c.want, "Nothing") && errors.As(err, &r) && err.Error() != r.Message() {
				t.Errorf("the failure %q is not the refusal's sentence %q", err, r.Message())
			}
		})
	}
}

// requestIDPattern is a request id: 32 lowercase hexadecimal characters.
var requestIDPattern = regexp.MustCompile(`^[0-9a-f]{32}$`)

// `cyfr access status` reads without the lock, so it answers while another
// command holds it, and prints how the home is reached, what runs, the
// unfinished change and the last one.
func TestAccessStatusTakesNoLock(t *testing.T) {
	s := newAccessProject(t)
	s.holder = "update"
	last := access.Receipt{RequestID: strings.Repeat("a", 32), Op: "switch", State: "completed", Outcome: "ok", At: time.Date(2026, 10, 19, 8, 0, 0, 0, time.UTC)}
	unfinished := access.Receipt{RequestID: strings.Repeat("b", 32), Op: "switch", State: "accepted", Phase: "stopped"}
	head := access.Head{Browser: "none", Host: "localhost", Port: 4000, Profiles: []string{}}
	s.status = access.Status{Head: head, Words: access.Describe(head, testPrivate), Containers: []access.Container{{Service: "cyfr", Name: "p-cyfr-1", State: "running"}}, Health: []string{"cyfr: healthy"}, Unfinished: &unfinished, Last: &last}
	var out bytes.Buffer
	if err := runAccessStatus(context.Background(), &out); err != nil {
		t.Fatalf("cyfr access status: %v", err)
	}
	for _, line := range []string{
		"  Who can reach CYFR: only this computer\n",
		"  Address on this computer: " + testPrivate + "\n",
		"  cyfr (p-cyfr-1): running\n",
		"\ncyfr: healthy\n",
		"Unfinished: The change of how CYFR is reached (request " + strings.Repeat("b", 32) + ") is unfinished (stopped). Run `cyfr access --resume` to finish it.\n",
		"Last change, 2026-10-19T08:00:00Z: The change of how CYFR is reached (request " + strings.Repeat("a", 32) + ") is done.\n",
	} {
		if !strings.Contains(out.String(), line) {
			t.Errorf("the status lacks %q:\n%s", line, out.String())
		}
	}
	if s.locks != 0 || s.holder != "update" {
		t.Errorf("status took the lock")
	}

	s.status = access.Status{Head: head, Words: access.Describe(head, testPrivate), Unobserved: errors.New("docker ps failed (docker exited with status 1: this user may not use the Docker daemon)")}
	out.Reset()
	if err := runAccessStatus(context.Background(), &out); err != nil || strings.Contains(out.String(), "Nothing of the stack runs.") ||
		!strings.Contains(out.String(), "\nDocker did not answer: docker ps failed (docker exited with status 1: this user may not use the Docker daemon)\n") {
		t.Errorf("status with Docker not answering answered %v:\n%s", err, out.String())
	}

	s.status = access.Status{HeadErr: access.Refuse("access_missing", nil)}
	out.Reset()
	if err := runAccessStatus(context.Background(), &out); err != nil || !strings.Contains(out.String(), access.Refuse("access_missing", nil).Message()) {
		t.Errorf("status of a .env without CYFR_BROWSER answered %v:\n%s", err, out.String())
	}
}

// `cyfr access status` says, in its own line under how CYFR is reached,
// whether this machine's own screen shows CYFR, now or from the next
// power-on, as its cyfr-screen service says; on a machine whose screen
// could not show it, it says nothing of the screen.
func TestAccessStatusSaysWhetherTheScreenShowsCYFR(t *testing.T) {
	s := newAccessProject(t)
	head := access.Head{Browser: "none", Host: "localhost", Port: 4000, Profiles: []string{access.ProfileLink}}
	s.status = access.Status{Head: head, Words: access.Describe(head, testPrivate)}
	savedInstalled, savedService, savedSupported := screenInstalled, machine.screenService, machine.supported
	t.Cleanup(func() {
		screenInstalled, machine.screenService, machine.supported = savedInstalled, savedService, savedSupported
	})
	// The unit is present wherever the service is enabled: screen on
	// installs and enables it and starts it at the next power-on.
	for _, c := range []struct {
		name                       string
		enabled, active, supported bool
		want                       string
	}{
		{"running", true, true, true, "\n  This machine's own screen: shows CYFR\n"},
		{"before the reboot", true, false, true, "\n  This machine's own screen: shows CYFR from the next power-on\n"},
		{"off", false, false, true, "\n  This machine's own screen: does not show CYFR\n"},
		{"another system", false, false, false, ""},
	} {
		screenInstalled = func() bool { return c.enabled }
		machine.screenService = func() (bool, bool, error) { return c.enabled, c.active, nil }
		machine.supported = func() bool { return c.supported }
		var out bytes.Buffer
		if err := runAccessStatus(context.Background(), &out); err != nil {
			t.Fatal(err)
		}
		if c.want == "" && strings.Contains(out.String(), "own screen") || c.want != "" && !strings.Contains(out.String(), c.want) {
			t.Errorf("%s: the status says:\n%s\nwant %q", c.name, out.String(), c.want)
		}
	}
}

// After a tailnet change, the tailnet machine as it stands now is said, and
// so is a Docker that did not answer the read of it.
func TestTailscaleNowSaysDockerDidNotAnswer(t *testing.T) {
	s := newAccessProject(t)
	s.status = access.Status{Unobserved: errors.New("docker ps failed (context deadline exceeded)")}
	e, err := openEngine(".")
	if err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	printTailscale(context.Background(), e, &out)
	if got, want := out.String(), "Tailscale now:\n  Docker did not answer: docker ps failed (context deadline exceeded)\n"; got != want {
		t.Errorf("said %q, want %q", got, want)
	}
	s.status = access.Status{Health: []string{"Tailscale: not running"}}
	out.Reset()
	printTailscale(context.Background(), e, &out)
	if got, want := out.String(), "Tailscale now:\n  Tailscale: not running\n"; got != want {
		t.Errorf("said %q, want %q", got, want)
	}
}

// `cyfr access --resume` takes the lock, runs recovery and reports each
// receipt it wrote; a change recovery could not finish is a failure whose
// sentence says what to do next.
func TestAccessResumeReportsRecovery(t *testing.T) {
	s := newAccessProject(t)
	var out bytes.Buffer
	if err := runAccessResume(context.Background(), &out); err != nil || out.String() != "Nothing was left unfinished.\n" || s.locks != 1 {
		t.Errorf("a resume with nothing unfinished answered %v:\n%s", err, out.String())
	}
	s.resume = []access.Receipt{
		{RequestID: strings.Repeat("c", 32), Op: "switch", State: "completed", Outcome: "not_applied"},
		{RequestID: strings.Repeat("d", 32), Op: "switch", State: "accepted", Phase: "uncertain", Code: "access_uncertain", Payload: map[string]string{"observed": "caddy, cyfr"}},
	}
	out.Reset()
	err := runAccessResume(context.Background(), &out)
	want := access.Refuse("access_uncertain", map[string]string{"observed": "caddy, cyfr"}).Message()
	if err == nil || err.Error() != want {
		t.Errorf("a resume that leaves a change unfinished answered %v, want %q", err, want)
	}
	if !strings.Contains(out.String(), "Recovered: The change of how CYFR is reached (request "+strings.Repeat("c", 32)+") is not applied.") {
		t.Errorf("the resume does not report what recovery finished:\n%s", out.String())
	}

	// A recovered switch whose start was on this machine only is that
	// start's refusal, and exits 3.
	s.resume = []access.Receipt{startedLocalReceipt("switch")}
	if err := runAccessResume(context.Background(), &bytes.Buffer{}); err == nil || err.Error() != access.Refuse("tailnet_node_mismatch", mismatch()).Message() || ExitStatus(err) != exitStartedLocally {
		t.Errorf("a resume that started the home on this machine only answered %v (exit %d)", err, ExitStatus(err))
	}

	// Recovery's finished changes answer as each finished: a failure, a
	// rollback and an edited .env exit 1 with their sentences, a change
	// not applied or done exits 0.
	for name, c := range map[string]struct {
		r    access.Receipt
		exit int
	}{
		"failed":      {access.Receipt{Op: "switch", State: "completed", Outcome: "failed", Code: "access_failed", Payload: map[string]string{"new": "public", "env": "local"}}, exitFailure},
		"rolled back": {access.Receipt{Op: "switch", State: "completed", Outcome: "rolled_back", Code: "access_rolled_back", Payload: map[string]string{"new": "public", "old": "local", "reason": "x"}}, exitFailure},
		"env edited":  {access.Receipt{Op: "switch", State: "completed", Outcome: "failed", Code: "access_env_edited", Payload: map[string]string{"then": "started", "env": "local"}}, exitFailure},
		"not applied": {access.Receipt{Op: "switch", State: "completed", Outcome: "not_applied"}, 0},
		"done":        {access.Receipt{Op: "switch", State: "completed", Outcome: "ok"}, 0},
	} {
		s.resume = []access.Receipt{c.r}
		err := runAccessResume(context.Background(), &bytes.Buffer{})
		status := 0
		if err != nil {
			status = ExitStatus(err)
		}
		if status != c.exit || c.r.Code != "" && (err == nil || err.Error() != c.r.Refusal().Message()) {
			t.Errorf("%s: a resume answered %v (exit %d), want exit %d with the receipt's sentence", name, err, status, c.exit)
		}
	}

	// An unfinished change with no refusal of its own says what to run, as
	// the refusals quote commands.
	s.resume = []access.Receipt{{RequestID: strings.Repeat("e", 32), Op: "join", State: "accepted", Phase: "waiting"}}
	if err := runAccessResume(context.Background(), &bytes.Buffer{}); err == nil || !strings.HasSuffix(err.Error(), "Nothing was done; run `cyfr access --resume` to finish it") {
		t.Errorf("a resume that leaves a join unfinished answered %v", err)
	}
	if holder := s.held(); holder != "" {
		t.Errorf("the lock is still held, by %s", holder)
	}
}

// removedOld is how a change declined after a new node's join that removed
// old.tail1234.ts.net ends: what stands, and that identity to remove.
const removedOld = "Make this change? (yes/no) [no]: This machine is on your tailnet as cyfr.tail1234.ts.net now, and its old tailnet identity old.tail1234.ts.net was removed: remove old.tail1234.ts.net in the Tailscale admin console too. Nothing else changed; run cyfr access browser tailnet again when you want CYFR reached there.\n"

// answers is a terminal's input of one answer per line.
func answers(lines ...string) io.Reader { return strings.NewReader(strings.Join(lines, "\n") + "\n") }

// A tailnet change that needs this machine joined asks about the join
// before it starts, since the join changes the tailnet whether or not the
// change follows, saying first that the name it joins as becomes public:
// declined, nothing runs and nothing changed is said, as no failure; confirmed, the machine joins, and a switch then declined says
// the machine stays on the tailnet and how to go on, as no failure either.
// With --new-node it names the identity the join removes before anything
// runs, and a switch declined after it says to remove that identity.
func TestAccessConfirmsTheJoinBeforeItStarts(t *testing.T) {
	t.Run("declined", func(t *testing.T) {
		s := newAccessProject(t)
		askTerminal = func() bool { return true }
		askInput = answers("no")
		var out bytes.Buffer
		err := runAccess(context.Background(), access.BrowserTailnet, accessOptions{hostname: "home"}, false, &out)
		if err != nil || !strings.HasSuffix(out.String(), tailnetNamePublic+"\nJoin it? (yes/no) [no]: Nothing changed.\n") || len(s.joins) != 0 {
			t.Fatalf("a declined join answered %v and joined %v:\n%s", err, s.joins, out.String())
		}
		if !strings.Contains(out.String(), "This joins this machine to your tailnet as `home`") {
			t.Errorf("the join was not described before it was asked:\n%s", out.String())
		}
	})
	t.Run("joined, then the change declined", func(t *testing.T) {
		s := newAccessProject(t)
		askTerminal = func() bool { return true }
		askInput = answers("yes", "no")
		var out bytes.Buffer
		err := runAccess(context.Background(), access.BrowserTailnet, accessOptions{}, false, &out)
		want := "Make this change? (yes/no) [no]: Nothing changed. This machine stays on your tailnet as cyfr.tail1234.ts.net; run cyfr access browser tailnet again when you want CYFR reached there.\n"
		if err != nil || !strings.HasSuffix(out.String(), want) || len(s.joins) != 1 || len(s.switches) != 0 {
			t.Fatalf("a declined change after a join answered %v (joins %d, switches %d), want it to end %q:\n%s", err, len(s.joins), len(s.switches), want, out.String())
		}
	})
	t.Run("a new node", func(t *testing.T) {
		s := newAccessProject(t)
		s.joined[""] = access.Join{Name: "old.tail1234.ts.net", NodeID: "nOLDNODECNTRL"}
		askTerminal = func() bool { return true }
		askInput = answers("no")
		var out bytes.Buffer
		err := runAccess(context.Background(), access.BrowserTailnet, accessOptions{newNode: true}, false, &out)
		if err != nil || !strings.HasSuffix(out.String(), "Nothing changed.\n") || len(s.joins) != 0 || len(s.switches) != 0 {
			t.Fatalf("a declined new node answered %v, joined %v", err, s.joins)
		}
		if !strings.Contains(out.String(), "This joins this machine to your tailnet as `cyfr`, after removing its current tailnet identity, `old.tail1234.ts.net`, which the Tailscale admin console still lists") {
			t.Errorf("the identity --new-node removes was not named before anything ran:\n%s", out.String())
		}
	})
	// The join a new node makes removes the machine's identity before it
	// joins, so a change declined after it says so, naming the identity
	// the admin console still lists.
	t.Run("a new node joined, then the change declined", func(t *testing.T) {
		s := newAccessProject(t)
		s.joined[""] = access.Join{Name: "old.tail1234.ts.net", NodeID: "nOLDNODECNTRL"}
		askTerminal = func() bool { return true }
		askInput = answers("yes", "no")
		var out bytes.Buffer
		err := runAccess(context.Background(), access.BrowserTailnet, accessOptions{newNode: true}, false, &out)
		want := removedOld
		if err != nil || !strings.HasSuffix(out.String(), want) || len(s.joins) != 1 || len(s.switches) != 0 {
			t.Fatalf("a declined change after a new node answered %v (joins %d, switches %d), want %q\n%s", err, len(s.joins), len(s.switches), want, out.String())
		}
	})
}

// A change declined after a new node's join says a tailnet identity was
// removed only when the join replaced a machine the engine knew this home
// had and .env agrees with, and names that machine; the question before
// the join names it too. An identity .env names that no machine is known
// joined as, or that names another node than the machine known, is never
// said to be removed, before the join or after it.
func TestAccessSaysAnIdentityWasRemovedOnlyForTheMachineTheJoinReplaced(t *testing.T) {
	envHead := func(t *testing.T, name, node string) {
		t.Helper()
		if err := access.EditEnvFile(".env", map[string]string{"CYFR_BROWSER": access.BrowserTailnet, "CYFR_HOST": name, "CYFR_TAILNET_NODE_ID": node, "CYFR_PUBLIC_URL": "https://" + name}, nil); err != nil {
			t.Fatal(err)
		}
	}
	unknown := "This joins this machine to your tailnet as `cyfr`, after removing its current tailnet identity, if it has one.\n" + tailnetNamePublic + "\n"
	joinedOnly := "Make this change? (yes/no) [no]: Nothing changed. This machine stays on your tailnet as cyfr.tail1234.ts.net; run cyfr access browser tailnet again when you want CYFR reached there.\n"
	for name, c := range map[string]struct {
		prepare        func(t *testing.T, s *fakeStack)
		question, want string
	}{
		".env names a machine none is joined as": {
			prepare:  func(t *testing.T, s *fakeStack) { envHead(t, "snapshot-a.tail1234.ts.net", "nAAAAAAAAACNTRL") },
			question: unknown, want: joinedOnly,
		},
		"the machine joined as .env names it": {
			prepare: func(t *testing.T, s *fakeStack) {
				envHead(t, "old.tail1234.ts.net", "nOLDNODECNTRL")
				s.joined[""] = access.Join{Name: "old.tail1234.ts.net", NodeID: "nOLDNODECNTRL"}
			},
			question: "This joins this machine to your tailnet as `cyfr`, after removing its current tailnet identity, `old.tail1234.ts.net`, which the Tailscale admin console still lists until you remove it there.\n" + tailnetNamePublic + "\n",
			want:     removedOld,
		},
		// A restore leaves the machine's state and its last join as they
		// were, so .env can name machine A while the engine knows B: the
		// preview moves A to B, and neither is said to be removed.
		".env names another node than the machine joined": {
			prepare: func(t *testing.T, s *fakeStack) {
				envHead(t, "a.tail1234.ts.net", "nAAAAAAAAACNTRL")
				s.joined[""] = access.Join{Name: "b.tail1234.ts.net", NodeID: "nBBBBBBBBBCNTRL"}
			},
			question: unknown, want: joinedOnly,
		},
		".env's head does not read": {
			prepare: func(t *testing.T, s *fakeStack) {
				s.headErr = access.Refuse("access_setting_invalid", map[string]string{"key": "CYFR_TAILNET_NODE_ID"})
				s.joined[""] = access.Join{Name: "b.tail1234.ts.net", NodeID: "nBBBBBBBBBCNTRL"}
			},
			question: unknown, want: joinedOnly,
		},
		"a join that kept the machine's node": {
			prepare: func(t *testing.T, s *fakeStack) {
				s.joined[""] = access.Join{Name: "cyfr.tail1234.ts.net", NodeID: "nTESTNODE1CNTRL"}
			},
			question: "This joins this machine to your tailnet as `cyfr`, after removing its current tailnet identity, `cyfr.tail1234.ts.net`, which the Tailscale admin console still lists until you remove it there.\n" + tailnetNamePublic + "\n",
			want:     joinedOnly,
		},
	} {
		t.Run(name, func(t *testing.T) {
			s := newAccessProject(t)
			c.prepare(t, s)
			askTerminal = func() bool { return true }
			askInput = answers("yes", "no")
			var out bytes.Buffer
			err := runAccess(context.Background(), access.BrowserTailnet, accessOptions{newNode: true}, false, &out)
			if err != nil || !strings.HasSuffix(out.String(), c.want) || len(s.joins) != 1 || len(s.switches) != 0 {
				t.Fatalf("a change declined after a new node's join answered %v (joins %d, switches %d), want %q\n%s", err, len(s.joins), len(s.switches), c.want, out.String())
			}
			if !strings.Contains(out.String(), c.question) {
				t.Errorf("the join was not asked as %q:\n%s", c.question, out.String())
			}
		})
	}
}

// The preview shows every field of the head that changes, in words, and
// only those: after who will reach CYFR and where, a line for each other
// changed field, the tailnet machine a new node replaces under the same
// name and the port on this computer, so no change reads as none; no node
// id is shown.
func TestAccessPreviewShowsEveryChangedField(t *testing.T) {
	tailnet := access.Head{Browser: access.BrowserTailnet, Host: "cyfr.tail1234.ts.net", NodeID: "nAAAAAAAAACNTRL", PublicURL: "https://cyfr.tail1234.ts.net", Port: 4000, Profiles: []string{access.BrowserTailnet}}
	for name, c := range map[string]struct {
		change func(h *access.Head)
		line   string
	}{
		"another node, the same name": {func(h *access.Head) { h.NodeID = "nBBBBBBBBBCNTRL" }, "  Tailnet machine: cyfr.tail1234.ts.net → a new machine, cyfr.tail1234.ts.net\n"},
		"the port on this computer":   {func(h *access.Head) { h.Port = 4123 }, "  Port on this computer: 4000 → 4123\n"},
	} {
		t.Run(name, func(t *testing.T) {
			next := tailnet
			next.Profiles = slices.Clone(tailnet.Profiles)
			c.change(&next)
			if next.Digest() == tailnet.Digest() {
				t.Fatal("the change does not change the head")
			}
			var out bytes.Buffer
			printPreview(&out, access.Preview{Old: tailnet, New: next, OldDigest: tailnet.Digest(), NewDigest: next.Digest(), OldWords: access.Describe(tailnet, testPrivate), NewWords: access.Describe(next, testPrivateAt+strconv.Itoa(next.Port))}, true)
			if !strings.Contains(out.String(), c.line) {
				t.Errorf("the preview lacks %q:\n%s", c.line, out.String())
			}
			changed := 0
			for _, line := range strings.Split(out.String(), "\n") {
				if _, change, ok := strings.Cut(line, ": "); ok {
					if before, after, ok := strings.Cut(change, " → "); ok && before != after {
						changed++
					}
				}
			}
			if changed != 1 || strings.Contains(out.String(), "CNTRL") {
				t.Errorf("the preview shows %d changed lines, want the one, and no node id:\n%s", changed, out.String())
			}
		})
	}
	// A machine joined for the first time shows who will reach CYFR and
	// where, and nothing that stays as it was.
	local := access.Head{Browser: access.BrowserNone, Host: "localhost", Port: 4000, Profiles: []string{}}
	var out bytes.Buffer
	printPreview(&out, access.Preview{Old: local, New: tailnet, OldWords: access.Describe(local, testPrivate), NewWords: access.Describe(tailnet, testPrivate), AddressChanges: []string{"Every browser signs in again."}}, false)
	if want := "CYFR will be reached by your devices on Tailscale at https://cyfr.tail1234.ts.net.\n"; out.String() != want {
		t.Errorf("the preview of a first join on a CYFR no one is set up on is\n%s\nwant\n%s", out.String(), want)
	}
	// A .env whose head could not be read has no old address to compare:
	// the list is what follows if the address changes, and says so.
	out.Reset()
	printPreview(&out, access.Preview{New: local, NewWords: access.Describe(local, testPrivate), AddressChanges: []string{"Every browser signs in again."}}, true)
	if want := "CYFR will be reached from this computer at " + testPrivate + ".\ncyfr could not read the address .env had, so it cannot say whether the address changes. If it does:\n  1. Every browser signs in again.\n" + access.AccountsUnchanged + "\n"; out.String() != want {
		t.Errorf("the preview from an unreadable .env is\n%s\nwant\n%s", out.String(), want)
	}
	// A proxy shows the trust it takes from .env when none is stated, even
	// from a .env whose head could not be read.
	proxy := access.Head{Browser: access.BrowserProxy, Host: "cyfr.example.com", PublicURL: "https://cyfr.example.com", Port: 4000, Publish: access.DefaultPublish}
	for _, p := range []access.Preview{
		{Old: local, OldWords: access.Describe(local, testPrivate), New: proxy, NewWords: access.Describe(proxy, testPrivate), TrustHeld: "3 proxies"},
		{New: proxy, NewWords: access.Describe(proxy, testPrivate), TrustHeld: "3 proxies"},
	} {
		out.Reset()
		printPreview(&out, p, false)
		if want := "  Proxies whose forwarded headers CYFR trusts: 3 proxies, as .env states\n"; !strings.Contains(out.String(), want) {
			t.Errorf("the preview of a proxy that states no trust is\n%s\nwant it to hold\n%s", out.String(), want)
		}
	}
	// Leaving a domain closes its ports.
	public := access.Head{Browser: access.BrowserDomain, Host: "cyfr.example.com", PublicURL: "https://cyfr.example.com", Port: 4000, ACMEEmail: "ops@example.com", Profiles: []string{access.BrowserDomain}}
	out.Reset()
	printPreview(&out, access.Preview{Old: public, New: local, OldWords: access.Describe(public, testPrivate), NewWords: access.Describe(local, testPrivate)}, true)
	if want := "CYFR will be reached from this computer at " + testPrivate + ".\n  Certificate email: ops@example.com → none\n  Ports opened on this machine: 80 and 443 → none\n"; out.String() != want {
		t.Errorf("the preview of leaving a domain is\n%s\nwant\n%s", out.String(), want)
	}
}

// On a hosting machine proxy has no browser address of the machine's
// own: the preview, and the sentence a change ends on, say each CYFR is
// reached at its own address through the person's proxy, which forwards
// to the published listener, and no line reads as an empty address.
func TestAccessPreviewOfAHostingMachinesProxy(t *testing.T) {
	local := access.Head{Browser: access.BrowserNone, Host: "localhost", Port: 4000, Profiles: []string{}}
	hosted := access.Head{Browser: access.BrowserProxy, Host: "localhost", Port: 4000, Publish: access.DefaultPublish, Profiles: []string{}}
	reached := "by whoever your own proxy lets through, who still has to sign in, at each CYFR's own address, through your proxy, which forwards to http://127.0.0.1:4001"
	var out bytes.Buffer
	printPreview(&out, access.Preview{Old: local, New: hosted, OldWords: access.Describe(local, ""), NewWords: access.Describe(hosted, ""), TrustHeld: "1 proxy"}, false)
	if first, _, _ := strings.Cut(out.String(), "\n"); first != "CYFR will be reached "+reached+"." {
		t.Errorf("the preview of a hosting machine's proxy begins\n%s\nwant\nCYFR will be reached %s.", first, reached)
	}
	if got := switchedSentence(context.Background(), hosted, access.Describe(hosted, "")); got != "Done. CYFR is reached "+reached+"." {
		t.Errorf("the change ends on %q", got)
	}
	out.Reset()
	printAddress(&out, access.Describe(hosted, ""))
	for _, text := range []string{out.String(), access.Describe(hosted, "").Shared()} {
		if text != "" {
			t.Errorf("a hosting machine prints an address of its own: %q", text)
		}
	}
	// An ordinary proxy reads as before, at its browser address.
	proxy := access.Head{Browser: access.BrowserProxy, Host: "cyfr.example.com", PublicURL: "https://cyfr.example.com", Port: 4000, Publish: access.DefaultPublish, Profiles: []string{}}
	if got := reachedBy(proxy, access.Describe(proxy, testPrivate)); got != "by whoever your own proxy lets through, who still has to sign in, at https://cyfr.example.com, through your proxy, which forwards to http://127.0.0.1:4001" {
		t.Errorf("an ordinary proxy is reached %q", got)
	}
}

// A machine already on the tailnet refuses --hostname and
// --tailscale-auth-key-file, which apply to a new join, before anything
// changes, naming the machine and the --new-node that would use them.
func TestAccessRefusesJoinOptionsForAJoinedMachine(t *testing.T) {
	keyFile := filepath.Join(t.TempDir(), "authkey")
	if err := os.WriteFile(keyFile, []byte("tskey-auth-kTEST\n"), 0600); err != nil {
		t.Fatal(err)
	}
	for name, c := range map[string]struct {
		o    accessOptions
		want string
	}{
		"--hostname":                {accessOptions{hostname: "home"}, "`--hostname` is for a new join"},
		"--tailscale-auth-key-file": {accessOptions{keyFile: keyFile}, "`--tailscale-auth-key-file` is for a new join"},
	} {
		t.Run(name, func(t *testing.T) {
			s := newAccessProject(t)
			s.joined[""] = access.Join{Name: "cyfr.tail1234.ts.net", NodeID: "nTESTNODE1CNTRL"}
			before := read(t, ".env")
			err := runAccess(context.Background(), access.BrowserTailnet, c.o, true, &bytes.Buffer{})
			if err == nil || !strings.Contains(err.Error(), "This machine is already on your tailnet as `cyfr.tail1234.ts.net`") || !strings.Contains(err.Error(), c.want) || !strings.Contains(err.Error(), "Run `cyfr access browser tailnet --new-node` with it") {
				t.Fatalf("cyfr access browser tailnet %s answered %v", name, err)
			}
			if len(s.joins) != 0 || len(s.switches) != 0 || read(t, ".env") != before {
				t.Errorf("the refusal changed something: joins %v, switches %v", s.joins, s.switches)
			}
			// With no terminal and no --yes, the same refusal, not a
			// preview that --yes would then refuse.
			if err := runAccess(context.Background(), access.BrowserTailnet, c.o, false, &bytes.Buffer{}); err == nil || !strings.Contains(err.Error(), "This machine is already on your tailnet as `cyfr.tail1234.ts.net`") {
				t.Errorf("cyfr access browser tailnet %s with no terminal answered %v", name, err)
			}
		})
	}
}

// Every rolled-back change is a failure, exit 1 with its sentence, the
// local form of a rollback whose old head answers on this machine only
// included, never the 3 of a start on this machine only.
func TestAccessRolledBackExitsOne(t *testing.T) {
	for name, payload := range map[string]map[string]string{
		"put back running":         {"new": "public", "old": "local", "reason": "cyfr did not become healthy"},
		"put back on this machine": {"new": "public", "old": "tailnet", "reason": "cyfr did not become healthy", "local": "tailnet_node_mismatch"},
	} {
		t.Run(name, func(t *testing.T) {
			s := newAccessProject(t)
			rolled := access.Receipt{Op: "switch", State: "completed", Outcome: "rolled_back", Code: "access_rolled_back", Payload: payload}
			s.switchReceipt = &rolled
			err := runAccess(context.Background(), access.BrowserDomain, accessOptions{domain: "cyfr.example.com"}, true, &bytes.Buffer{})
			if want := access.Refuse("access_rolled_back", payload).Message(); err == nil || err.Error() != want || ExitStatus(err) != exitFailure {
				t.Errorf("a rollback answered %v (exit %d), want %q and exit 1", err, ExitStatus(err), want)
			}
		})
	}
}

// A tailnet server whose Serve is closed, its machine not ready when it
// started (HTTPS off, say), is served on the tailnet again by `cyfr access
// tailnet`, as tailnet_https_off's sentence says: the preview says so, the
// change is confirmed (or --yes), and the switch of the head .env holds
// runs only the start; the result says Serve is open, or answers
// started_local's sentence with exit 3.
func TestAccessTailnetServesAClosedHomeAgain(t *testing.T) {
	if !strings.Contains(access.Refuse("tailnet_https_off", httpsOff()).Message(), "then run `cyfr access browser tailnet` again, which uses this machine as it is") {
		t.Fatal("tailnet_https_off no longer says to run `cyfr access browser tailnet` again")
	}
	s := newAccessProject(t)
	s.joined[""] = access.Join{Name: "cyfr.tail1234.ts.net", NodeID: "nTESTNODE1CNTRL"}
	if err := runAccess(context.Background(), access.BrowserTailnet, accessOptions{}, true, &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	s.switches, s.serveClosed = nil, true
	askTerminal = func() bool { return true }
	askInput = answers("yes")
	var out bytes.Buffer
	if err := runAccess(context.Background(), access.BrowserTailnet, accessOptions{}, false, &out); err != nil {
		t.Fatalf("cyfr access browser tailnet answered %v\n%s", err, out.String())
	}
	for _, want := range []string{
		"CYFR answers on this computer only right now. Once the tailnet machine checks out, CYFR will be reached by your devices on Tailscale at https://cyfr.tail1234.ts.net.\n",
		"Make this change? (yes/no)",
		"Done. CYFR is reached by your devices on Tailscale at https://cyfr.tail1234.ts.net.\n",
		"Tailscale now:\n  Serve: open\n",
	} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("the reopen lacks %q:\n%s", want, out.String())
		}
	}
	if len(s.switches) != 1 || s.switches[0].OldDigest != s.switches[0].NewDigest {
		t.Errorf("the reopen switched %+v, want one switch to the head .env holds", s.switches)
	}

	// The machine still not ready: started_local's sentence, exit 3.
	s.serveClosed = true
	local := startedLocalFor("switch", "tailnet_https_off", httpsOff())
	s.reopenReceipt = &local
	err := runAccess(context.Background(), access.BrowserTailnet, accessOptions{}, true, &bytes.Buffer{})
	if want := access.Refuse("tailnet_https_off", httpsOff()).Message(); err == nil || err.Error() != want || ExitStatus(err) != exitStartedLocally {
		t.Errorf("a reopen on a machine still not ready answered %v (exit %d), want %q and exit 3", err, ExitStatus(err), want)
	}
}

// The command tree is the contract's: `cyfr access browser <kind>` with
// its flags, `cyfr access --resume` and `cyfr access status`, and `cyfr
// setup` with no subcommand.
func TestAccessCommandsAreTheContractsSurface(t *testing.T) {
	browser := subcommand(accessCmd, "browser")
	if browser == nil {
		t.Fatal("cyfr access browser is missing")
	}
	for _, name := range []string{"domain", "acme-email", "publish", "tailscale-auth-key-file", "hostname", "no-open", "new-node", "yes"} {
		if browser.Flags().Lookup(name) == nil {
			t.Errorf("cyfr access browser has no --%s", name)
		}
		if accessCmd.Flags().Lookup(name) != nil {
			t.Errorf("cyfr access itself has --%s", name)
		}
	}
	if accessCmd.Flags().Lookup("resume") == nil || browser.Flags().Lookup("resume") != nil {
		t.Errorf("--resume is not cyfr access's alone")
	}
	if err := browser.Args(browser, nil); err == nil {
		t.Errorf("cyfr access browser with no kind is accepted")
	}
	for _, name := range []string{"no-pull", "force", "enterprise"} {
		if upCmd.Flags().Lookup(name) == nil {
			t.Errorf("cyfr up has no --%s", name)
		}
	}
	if subcommand(accessCmd, "status") == nil {
		t.Errorf("cyfr access status is missing")
	}
	if setup := subcommand(rootCmd, "setup"); setup == nil || setup.HasSubCommands() || setup.Flags().Lookup("port") != nil || setup.Flags().Lookup("no-pull") != nil || setup.Flags().Lookup("no-open") != nil {
		t.Errorf("cyfr setup is not the one command without --port, --no-pull or --no-open")
	}
	internal := subcommand(rootCmd, "internal")
	if internal == nil || !internal.Hidden || subcommand(internal, "docker-run") == nil || !subcommand(internal, "docker-run").DisableFlagParsing {
		t.Errorf("cyfr internal docker-run is not the hidden, unparsed watchdog command")
	}
	if err := accessCmd.Args(accessCmd, nil); err == nil || !strings.Contains(err.Error(), "cyfr access browser none, tailnet, domain or proxy") || !strings.Contains(err.Error(), "cyfr access status") {
		t.Errorf("cyfr access with no subcommand answered %v", err)
	}
}

// The help says what each exit status means, and what 3 means for each
// command that starts the home.
func TestHelpNamesTheExitStatuses(t *testing.T) {
	for _, want := range []string{"Exit status: 0 on success; 1 on a failure; 3 when", "not ready to serve it (not the one .env names, not\njoined, or HTTPS off", "130 when interrupted at a prompt"} {
		if !strings.Contains(rootCmd.Long, want) {
			t.Errorf("cyfr's help lacks %q", want)
		}
	}
	for _, c := range []*cobra.Command{upCmd, updateCmd, restoreCmd, accessBrowserCmd} {
		if !strings.Contains(c.Long, "Exit status 3: ") || !strings.Contains(c.Long, "on this machine only, because the tailnet machine is not ready to serve it") {
			t.Errorf("cyfr %s's help does not say what exit status 3 means for it", c.Name())
		}
	}
}

// readAuthKey reads one key from its file, trimmed; a file with none, or
// with more than one line, refuses.
func TestReadAuthKey(t *testing.T) {
	dir := t.TempDir()
	for text, want := range map[string]string{"tskey-auth-k1\n": "tskey-auth-k1", "  tskey-auth-k1  ": "tskey-auth-k1", "": "", "a\nb\n": ""} {
		path := filepath.Join(dir, "key")
		if err := os.WriteFile(path, []byte(text), 0600); err != nil {
			t.Fatal(err)
		}
		key, err := readAuthKey(path)
		if string(key) != want || (want == "") != (err != nil) {
			t.Errorf("readAuthKey(%q) = %q, %v", text, key, err)
		}
		if err != nil && strings.Contains(err.Error(), "tskey") {
			t.Errorf("a refusal names the key: %v", err)
		}
	}
	if key, err := readAuthKey(""); key != nil || err != nil {
		t.Errorf("no key file answered %q, %v", key, err)
	}
}

// `cyfr access browser tailnet` opens the join's approval link as init does: on a
// machine with a display, once it has printed it, unless --no-open; the
// join still waits and the change follows it.
func TestAccessOpensTheJoinLinkOnADisplay(t *testing.T) {
	const link = "https://login.tailscale.com/a/approve-test"
	for _, c := range []struct {
		name                 string
		display, noOpen, yes bool
	}{
		{"a display", true, false, false},
		{"a display, --yes", true, false, true},
		{"--no-open", true, true, false},
		{"no display", false, false, false},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newAccessProject(t)
			l := stubLauncher(t, c.display, nil)
			askTerminal = func() bool { return true }
			askInput = answers("yes", "yes")
			var out bytes.Buffer
			if err := runAccess(context.Background(), access.BrowserTailnet, accessOptions{noOpen: c.noOpen}, c.yes, &out); err != nil {
				t.Fatalf("access: %v\n%s", err, out.String())
			}
			opened := c.display && !c.noOpen
			between := ""
			var handed []string
			if opened {
				between, handed = "Opened it in your browser.\n", []string{link}
			}
			want := "open this link and approve the machine within 10 minutes:\n  " + link + "\n" + between + "Waiting for the approval (Ctrl-C cancels the join)...\n"
			if !strings.Contains(out.String(), want) {
				t.Errorf("access printed:\n%s\nwant within it:\n%s", out.String(), want)
			}
			if got := l.all(); !slices.Equal(got, handed) {
				t.Errorf("the launcher was handed %v, want %v", got, handed)
			}
			if len(s.joins) != 1 || len(s.switches) != 1 || accessOf(t) != access.BrowserTailnet {
				t.Errorf("joined %d times and switched %d times, the home %s", len(s.joins), len(s.switches), accessOf(t))
			}
		})
	}
}

// --no-open is a flag of `cyfr access browser`, read into the options it
// applies.
func TestNoOpenIsAnAccessFlag(t *testing.T) {
	for _, c := range []*cobra.Command{accessBrowserCmd} {
		f := c.Flags().Lookup("no-open")
		if f == nil || f.Value.Type() != "bool" {
			t.Fatalf("%s has no --no-open", c.Name())
		}
		t.Cleanup(func() { _ = f.Value.Set("false"); f.Changed = false })
		if err := f.Value.Set("true"); err != nil {
			t.Fatal(err)
		}
		if !accessFlags(c).noOpen {
			t.Errorf("%s --no-open is not read into its options", c.Name())
		}
	}
}

// On a running CYFR, cyfr's log since its start decides the list: the
// boot's not-set-up line with no set-up line after it leaves the list out,
// and after the change the setup link at the new address is the next
// step, except at the private address over SSH, where it opens nothing
// where the person sits; a set-up line after it, or neither line, keeps
// the list and says nothing after the change, as a log that cannot be
// read does.
func TestAccessReadsWhetherAnyoneIsSetUpFromTheLog(t *testing.T) {
	const startedAt = "2026-10-28T00:01:02.123456789Z"
	const notSetUp = "[Cyfr] Not set up: no one is set up on this CYFR yet.\n"
	const setUp = "[Cyfr] Set up: this CYFR has its first person.\n"
	const token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	lead := "CYFR will be reached from this computer at " + testPrivate + ".\n  Ports opened on this machine: 80 and 443 → none\n"
	list := "The address changes, so:\n  1. Every browser signs in again.\n" + access.AccountsUnchanged + "\n"
	done := "Done. CYFR is reached from this computer at " + testPrivate + ".\n" + "CYFR's address on this computer: " + testPrivate + "\n"
	for _, c := range []struct {
		name, log, exit, setup, want string
		remote                       bool
	}{
		{"no one set up", "booting\n" + notSetUp, "0", token, lead + done + "Open " + testPrivate + "/setup#" + token + " to set up its first person.\n", false},
		{"no one set up, over SSH", "booting\n" + notSetUp, "0", token, lead + done, true},
		{"no one set up and no setup token", "booting\n" + notSetUp, "0", "", lead + done, false},
		{"set up since the boot", notSetUp + setUp, "0", token, lead + list + done, false},
		{"set up at the boot", "booting\n", "0", token, lead + list + done, false},
		{"a log unread", notSetUp, "1", token, lead + list + done, false},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			env := scenarioEnv
			if c.setup != "" {
				env += "CYFR_SETUP_TOKEN=" + c.setup + "\n"
			}
			s.edit(".env", env)
			s.engine.addressChanges = []string{"Every browser signs in again."}
			s.answer("ps.out", "c0ffee\n")
			s.answer("inspect.out", startedAt+"\n")
			s.answer("logs.out", c.log)
			s.answer("logs.exit", c.exit)
			stubLauncher(t, true, nil)
			saved := machine.remote
			t.Cleanup(func() { machine.remote = saved })
			machine.remote = func() bool { return c.remote }
			var out bytes.Buffer
			if err := runAccess(context.Background(), access.BrowserNone, accessOptions{}, true, &out); err != nil {
				t.Fatalf("cyfr access browser none: %v\n%s", err, out.String())
			}
			if out.String() != c.want {
				t.Errorf("cyfr access printed\n%s\nwant\n%s", out.String(), c.want)
			}
		})
	}
}

// With no terminal to confirm on and no --yes, the preview takes no lock,
// so it cannot read cyfr's log: the consequence list stays, as whenever
// the read cannot tell, unless CYFR never booted in this directory.
func TestAccessPreviewWithoutATerminalKeepsTheListUnlessNeverBooted(t *testing.T) {
	const startedAt = "2026-10-28T00:01:02.123456789Z"
	const notSetUp = "[Cyfr] Not set up: no one is set up on this CYFR yet.\n"
	lead := "CYFR will be reached from this computer at " + testPrivate + ".\n  Ports opened on this machine: 80 and 443 → none\n"
	list := "The address changes, so:\n  1. Every browser signs in again.\n" + access.AccountsUnchanged + "\n"
	for _, c := range []struct {
		name, log string
		booted    bool
		want      string
	}{
		{"no one set up, which cannot be told without the lock", "booting\n" + notSetUp, true, lead + list},
		{"set up at the boot", "booting\n", true, lead + list},
		{"never booted", "", false, lead},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.edit(".env", scenarioEnv)
			if !c.booted {
				if err := os.Remove(filepath.Join("data", "cyfr.db")); err != nil {
					t.Fatal(err)
				}
			}
			s.engine.addressChanges = []string{"Every browser signs in again."}
			s.answer("ps.out", "c0ffee\n")
			s.answer("inspect.out", startedAt+"\n")
			s.answer("logs.out", c.log)
			s.answer("logs.exit", "0")
			askTerminal = func() bool { return false }
			var out bytes.Buffer
			err := runAccess(context.Background(), access.BrowserNone, accessOptions{}, false, &out)
			if err == nil || !strings.Contains(err.Error(), "Nothing changed: there is no terminal to confirm the change on.") {
				t.Fatalf("cyfr access browser none with no terminal answered %v\n%s", err, out.String())
			}
			if out.String() != c.want {
				t.Errorf("cyfr access printed\n%s\nwant\n%s", out.String(), c.want)
			}
		})
	}
}

// addressShown is what a change that took prints after its Done line: the
// address and its QR code.
func addressShown(t *testing.T, browser string) string {
	t.Helper()
	text := "CYFR's address on this computer: " + projectPrivate(t) + "\n"
	if browser == "" {
		return text
	}
	code, err := setup.QRText(browser)
	if err != nil {
		t.Fatal(err)
	}
	return text + "CYFR's browser address: " + browser + "\n" + code
}

// projectPrivate is the private address of the CYFR in the working
// directory: the one its .env's tunnel key names on its port.
func projectPrivate(t *testing.T) string {
	t.Helper()
	values := envAssignments(".env")
	port, err := strconv.Atoi(cmp.Or(values["CYFR_PORT"], "4000"))
	if err != nil {
		t.Fatal(err)
	}
	private, err := access.ResolveLink(values[link.PublicVar], port)
	if err != nil {
		t.Fatalf("the project has no private address: %v", err)
	}
	return private
}

// `cyfr access browser proxy` refuses a .env that states no trust in the
// person's proxy before the lock; with the trust stated it shows where
// the proxy forwards to, writes the publication, resolves no domain (the
// domain names the person's proxy), and once the change took prints the
// address and its QR code.
func TestAccessBrowserProxy(t *testing.T) {
	s := newAccessProject(t)
	saved := lookupDomain
	t.Cleanup(func() { lookupDomain = saved })
	var asked []string
	lookupDomain = func(_ context.Context, domain string) error { asked = append(asked, domain); return nil }
	o := accessOptions{domain: "cyfr.example.com"}
	err := runAccess(context.Background(), access.BrowserProxy, o, true, &bytes.Buffer{})
	if err == nil || err.Error() != access.Refuse("access_proxy_trust_missing", nil).Message() || len(s.switches) != 0 || s.locks != 1 {
		t.Fatalf("proxy with no stated trust answered %v after %d switches under %d locks", err, len(s.switches), s.locks)
	}
	f, err := os.OpenFile(".env", os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	f.WriteString("CYFR_TRUSTED_PROXY_HOPS=1\n")
	f.Close()

	var out bytes.Buffer
	if err := runAccess(context.Background(), access.BrowserProxy, o, true, &out); err != nil {
		t.Fatalf("cyfr access browser proxy: %v\n%s", err, out.String())
	}
	reached := "by whoever your own proxy lets through, who still has to sign in, at https://cyfr.example.com, through your proxy, which forwards to http://127.0.0.1:4001"
	want := "CYFR will be reached " + reached + ".\n" +
		"Done. CYFR is reached " + reached + ".\n" +
		addressShown(t, "https://cyfr.example.com") +
		"A stated limit: every program on this machine that can connect to 127.0.0.1:4001 counts as your proxy: CYFR sees Docker's gateway as the peer and cannot tell one local program from another. " +
		"With CYFR_TRUSTED_PROXY_HOPS=0 no forwarded address is believed, and every caller counts as one address. " +
		"With one hop or more, or a CYFR_TRUSTED_PROXY_CIDRS that covers Docker's gateway, any such program chooses the client address CYFR uses for its per-address limits and for an API key's address allowlist. " +
		"Credentials are still required either way, and the scheme is the listener's, not a header's.\n"
	if !strings.HasPrefix(out.String(), want) {
		t.Errorf("cyfr access browser proxy printed:\n%s\nwant it to begin:\n%s", out.String(), want)
	}
	if len(asked) != 0 {
		t.Errorf("proxy resolved %v", asked)
	}
	env := projectEnv(t)
	for key, want := range map[string]string{"CYFR_BROWSER": "proxy", "CYFR_HOST": "cyfr.example.com", "CYFR_PUBLIC_URL": "https://cyfr.example.com", "CYFR_PROXY_PUBLISH": access.DefaultPublish} {
		if got, _ := env.value(key); got != want {
			t.Errorf(".env's %s is %q, want %q", key, got, want)
		}
	}
	if len(s.switches) != 1 || s.switches[0].Target != (access.Target{Browser: access.BrowserProxy, Domain: "cyfr.example.com"}) {
		t.Errorf("the switches were %+v", s.switches)
	}

	// --publish moves the publication; leaving proxy removes it.
	if err := runAccess(context.Background(), access.BrowserProxy, accessOptions{domain: "cyfr.example.com", publish: "127.0.0.2:5000"}, true, &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	if got, _ := projectEnv(t).value("CYFR_PROXY_PUBLISH"); got != "127.0.0.2:5000" {
		t.Errorf("--publish wrote %q", got)
	}
	if err := runAccess(context.Background(), access.BrowserNone, accessOptions{}, true, &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	if got, ok := projectEnv(t).value("CYFR_PROXY_PUBLISH"); ok {
		t.Errorf("none keeps CYFR_PROXY_PUBLISH=%q", got)
	}
}

// cyfr access browser changes how CYFR is reached only with this
// computer's own Docker answering, as setup's run and the app's change
// require, in setup's sentence, before anything is locked or written.
func TestAccessBrowserNeedsDockerHere(t *testing.T) {
	s := newAccessProject(t)
	saved := machine
	t.Cleanup(func() { machine = saved })
	machine.dockerHere = func(context.Context) (bool, error) { return false, nil }
	before, err := os.ReadFile(".env")
	if err != nil {
		t.Fatal(err)
	}
	err = runAccess(context.Background(), access.BrowserDomain, accessOptions{domain: "cyfr.example.com"}, true, &bytes.Buffer{})
	want := "Docker here runs containers on another computer, so CYFR cannot be set up on this one with it. Nothing was written"
	after, _ := os.ReadFile(".env")
	if err == nil || err.Error() != want || s.locks != 0 || len(s.switches) != 0 || !bytes.Equal(before, after) {
		t.Fatalf("with Docker elsewhere cyfr access browser answered %v after %d locks and %d switches", err, s.locks, len(s.switches))
	}
}

// A folder whose .env has no compose file beside it is refused before
// anything is read or changed, as one that holds no CYFR.
func TestAccessBrowserNeedsAComposeFile(t *testing.T) {
	s := newAccessProject(t)
	folder, _ := os.Getwd()
	for _, name := range access.ComposeMainFiles {
		if err := os.Remove(name); err != nil && !os.IsNotExist(err) {
			t.Fatal(err)
		}
	}
	before, err := os.ReadFile(".env")
	if err != nil {
		t.Fatal(err)
	}
	_, err = runCommand(t, t.Context(), "access", "browser", "domain", "--domain", "cyfr.example.com", "--yes")
	want := noCYFR(folder).Error()
	after, _ := os.ReadFile(".env")
	if err == nil || err.Error() != want || s.locks != 0 || len(s.switches) != 0 || !bytes.Equal(before, after) {
		t.Fatalf("with no compose file cyfr access browser answered %v after %d locks and %d switches", err, s.locks, len(s.switches))
	}
}

// A completed operation reads as it ended: a failed one failed, and an
// outcome without words of its own ended so.
func TestAReceiptReadsAsItsOperationEnded(t *testing.T) {
	for outcome, want := range map[string]string{
		"failed":      "Joining the tailnet (request r1) failed.",
		"ok":          "Joining the tailnet (request r1) is done.",
		"rolled_back": "Joining the tailnet (request r1) is rolled back.",
		"unheard":     "Joining the tailnet (request r1) ended unheard.",
	} {
		if got := describeReceipt(access.Receipt{RequestID: "r1", Op: "join", State: "completed", Outcome: outcome}); got != want {
			t.Errorf("a %s join reads %q, want %q", outcome, got, want)
		}
	}
	// A join a person cancelled is recorded failed, and read as cancelled
	// alone.
	cancelled := access.Receipt{RequestID: "r1", Op: "join", State: "completed", Outcome: "failed", Code: "tailnet_join_cancelled"}
	if got, want := describeReceipt(cancelled), "Joining the tailnet (request r1) ended. Joining your tailnet was cancelled. How CYFR is reached was not changed."; got != want {
		t.Errorf("a cancelled join reads %q, want %q", got, want)
	}
}

// The change of how CYFR is reached pulls the images its new head starts
// that this machine lacks, that one alone, once confirmed and before the
// switch starts it: Caddy's for a domain, said as the first run says it.
func TestAccessPullsTheImagesItsNewHeadStartsThatThisMachineLacks(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.edit(".env", "CYFR_BROWSER=none\nCYFR_PORT=4000\n"+testLinkLine)
	caddy := ""
	for _, image := range imagesFromCompose("docker-compose.yml", access.Profiles(access.BrowserDomain, true)) {
		if strings.HasPrefix(image, "caddy:") {
			caddy = image
		}
	}
	if caddy == "" {
		t.Fatal("the shipped compose file starts no Caddy for a domain")
	}
	s.answer("image.absent", caddy+"\n")
	var out bytes.Buffer
	if err := runAccess(context.Background(), access.BrowserDomain, accessOptions{domain: "cyfr.example.com", pull: true}, true, &out); err != nil {
		t.Fatalf("cyfr access browser domain: %v\n%s", err, out.String())
	}
	log := s.log()
	var pulls []string
	for _, line := range log {
		if line, _, _ = strings.Cut(line, " {"); strings.HasPrefix(line, "pull ") {
			pulls = append(pulls, line)
		}
	}
	if want := []string{"pull --quiet " + caddy}; !slices.Equal(pulls, want) {
		t.Errorf("docker pulled %q, want %q", pulls, want)
	}
	pulled := slices.IndexFunc(log, func(l string) bool { return strings.HasPrefix(l, "pull ") })
	switched := slices.IndexFunc(log, func(l string) bool { return strings.HasPrefix(l, "ENGINE switch") })
	if switched < 0 || pulled > switched {
		t.Errorf("the pull did not come before the switch:\n%s", strings.Join(log, "\n"))
	}
	if !strings.Contains(out.String(), "Pulling "+shortDigest(caddy)+"\n") {
		t.Errorf("the change did not say its pull:\n%s", out.String())
	}
}
