// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"fmt"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

// snapshot is every file under .cyfr/ and .env, for a check that nothing
// changed.
func (h *testHome) snapshot() map[string]string {
	out := map[string]string{".env": h.env()}
	filepath.WalkDir(filepath.Join(h.dir, stateDir), func(path string, d fs.DirEntry, err error) error {
		if err == nil && !d.IsDir() {
			data, _ := os.ReadFile(path)
			out[path] = string(data)
		}
		return nil
	})
	return out
}

// Status reads while another command holds the lock, takes none, writes
// nothing and runs no docker command that changes anything; it shows the
// head, its words, the containers, the unfinished operation, the newest
// receipt, and the proxy's health.
func TestStatusTakesNoLockAndChangesNothing(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	h.toTailnet(1, testKey, false)
	before := h.snapshot()
	calls := len(h.fake.calls())
	reader, err := Open(h.dir, h.fake)
	if err != nil {
		t.Fatal(err)
	}
	s, err := reader.Status(bg)
	if err != nil {
		t.Fatal(err)
	}
	if s.HeadErr != nil || s.Head.Browser != BrowserTailnet || s.Words.Browser != "https://cyfr.tail1234.ts.net" || s.Words.Private != testPrivate {
		t.Errorf("status shows %+v (%v)", s.Head, s.HeadErr)
	}
	if s.Last == nil || s.Last.Op != "switch" || s.Unfinished != nil {
		t.Errorf("status shows last %+v, unfinished %+v", s.Last, s.Unfinished)
	}
	if !slices.ContainsFunc(s.Containers, func(c Container) bool { return c.Service == "tailscale" && c.State == "running" }) {
		t.Errorf("status shows %v", s.Containers)
	}
	for _, want := range []string{"Tailscale: connected as cyfr.tail1234.ts.net, the machine .env names", "HTTPS certificates: on", "Serve: open", "Certificate: "} {
		if !slices.ContainsFunc(s.Health, func(l string) bool { return strings.HasPrefix(l, want) }) {
			t.Errorf("health lacks %q: %v", want, s.Health)
		}
	}
	if slices.ContainsFunc(s.Health, func(l string) bool { return strings.Contains(l, "n0001CNTRL") }) {
		t.Errorf("health names the node id of the machine .env names: %v", s.Health)
	}
	if after := h.snapshot(); !mapsEqual(before, after) {
		t.Error("status changed a file")
	}
	for _, c := range h.fake.calls()[calls:] {
		if !slices.Contains([]string{"ps", "inspect", "exec"}, c.Args[0]) && !(c.Args[0] == "compose" && slices.Contains(c.Args, "config")) {
			t.Errorf("status ran %s", c)
		}
	}
	if reader.lockFile() != nil {
		t.Error("status took the lock")
	}
	if _, _, err := reader.Receipt("../../.env"); err == nil {
		t.Error("a receipt is read from a path an id names")
	}
}

// A domain's health is its proxy's alone, its certificate said once: the
// link, which the head also selects, is no proxy and holds none. The
// proxy's state is the list of containers', said there once.
func TestStatusOfADomainSaysItsProxyCertificateOnce(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	linked := domainTarget
	linked.Link = LinkOn
	if _, err := h.e.Switch(bg, h.request(id(1), linked, "")); err != nil {
		t.Fatal(err)
	}
	s, err := h.e.Status(bg)
	if err != nil {
		t.Fatal(err)
	}
	if !s.Head.Link() {
		t.Fatalf("the domain head has the link off: %v", s.Head.Profiles)
	}
	certificates := 0
	for _, l := range s.Health {
		if strings.HasPrefix(l, "Certificate: ") {
			certificates++
		}
		if strings.HasPrefix(l, "link") {
			t.Errorf("health names the link as the domain's proxy: %v", s.Health)
		}
	}
	if certificates != 1 || len(s.Health) != 1 {
		t.Errorf("health is %v, want one certificate line alone", s.Health)
	}
	if !slices.ContainsFunc(s.Containers, func(c Container) bool { return c.Service == "caddy" && running(c.State) }) {
		t.Errorf("the containers %v do not list caddy running", s.Containers)
	}
}

// A domain is said to be served on the ports of this machine .env names, in a
// preview and in the status alike, with what its public certificate then needs.
// With neither named the ports are the certificate's own, and nothing is said
// of them.
func TestADomainIsServedOnThePortsEnvNames(t *testing.T) {
	const needs = "A public certificate is issued only where ports 80 and 443 of the domain's address reach ports 8080 and 8443 of this machine."
	h := newHome(t)
	if p := h.preview(domainTarget, ""); p.NewWords.Ports != "80 and 443" || p.NewWords.Certificate != "" {
		t.Errorf("with no ports named the preview says %+v", p.NewWords)
	}
	writeFile(t, h.e.envPath(), []byte(h.env()+"CYFR_HTTP_PORT=8080\nCYFR_HTTPS_PORT=0.0.0.0:8443\n"))
	p := h.preview(domainTarget, "")
	if p.NewWords.Ports != "8080 and 8443" || p.NewWords.Certificate != needs || p.OldWords.Ports != "none" {
		t.Errorf("the preview says %+v, from %+v", p.NewWords, p.OldWords)
	}
	if _, err := h.e.Switch(bg, h.request(id(1), domainTarget, "")); err != nil {
		t.Fatal(err)
	}
	s, err := h.e.Status(bg)
	if err != nil {
		t.Fatal(err)
	}
	if said := strings.Join(s.Words.Sentences(), "\n"); s.Words.Ports != "8080 and 8443" || !strings.Contains(said, needs) {
		t.Errorf("the status says\n%s", said)
	}
}

// A Docker that does not answer leaves status saying why, never that
// nothing runs: the stack's containers run on, unlisted.
func TestStatusSaysDockerDidNotAnswer(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	h.fake.hook = func(_ context.Context, c *fakeCall) *fakeAnswer {
		if c.Args[0] == "ps" {
			return &fakeAnswer{Stderr: "permission denied while trying to connect to the docker API at unix:///var/run/docker.sock", Code: 1}
		}
		return nil
	}
	s, err := h.e.Status(bg)
	if err != nil {
		t.Fatal(err)
	}
	if s.Unobserved == nil || !strings.Contains(s.Unobserved.Error(), "docker ps failed") || s.Containers != nil {
		t.Errorf("status shows %v, unobserved %v", s.Containers, s.Unobserved)
	}
	if s.HeadErr != nil || s.Head.Browser != BrowserNone {
		t.Errorf("status shows %+v (%v)", s.Head, s.HeadErr)
	}
}

func mapsEqual(a, b map[string]string) bool {
	if len(a) != len(b) {
		return false
	}
	for k, v := range a {
		if b[k] != v {
			return false
		}
	}
	return true
}

// The preview shows both complete heads, their digests and words, and lists
// what changes with a browser address only where one goes: who signed in there
// is signed out, and no passkey or device is made or approved again.
func TestPreviewShowsBothHeadsAndTheAddressChange(t *testing.T) {
	h := newHome(t)
	p := h.preview(domainTarget, "")
	if p.Old.Browser != BrowserNone || p.New.Host != "home.example.com" || p.OldDigest != h.head().Digest() || p.NewDigest != p.New.Digest() {
		t.Errorf("preview %+v", p)
	}
	if p.OldWords.Who != "only this computer" || p.NewWords.Ports != "80 and 443" || p.NewWords.Browser != "https://home.example.com" || p.OldWords.Private != testPrivate {
		t.Errorf("words %+v → %+v", p.OldWords, p.NewWords)
	}
	// A first browser address takes none away: CYFR keeps the one on this computer.
	if len(p.AddressChanges) != 0 {
		t.Errorf("a first browser address changes %q", p.AddressChanges)
	}
	if _, err := h.e.Switch(bg, h.request(id(1), domainTarget, "")); err != nil {
		t.Fatal(err)
	}
	email := h.preview(Target{Browser: BrowserDomain, Domain: "home.example.com", ACMEEmail: "ops@example.com"}, "")
	if len(email.AddressChanges) != 0 || email.OldWords.CertificateEmail != "" || email.NewWords.CertificateEmail != "ops@example.com" {
		t.Errorf("an email-only change previews %+v", email)
	}
	// Whatever takes its place, whoever signed in at an address that goes is
	// signed out, and only where there is a new one is anybody told to use it.
	stays := "The CYFR app stays as it is: it uses the private link."
	for _, c := range []struct {
		to   Target
		says []string
	}{
		{Target{Browser: BrowserDomain, Domain: "other.example.com"}, otherAddress},
		{Target{Browser: BrowserProxy, Domain: "home.example.com:8443", Hops: "1"}, otherAddress},
		{Target{Browser: BrowserNone}, append(slices.Clone(noAddress), LinkStaysOff)},
		{Target{Browser: BrowserNone, Link: LinkOn}, append(slices.Clone(noAddress), stays)},
	} {
		changes := h.preview(c.to, "").AddressChanges
		if !slices.Equal(changes, c.says) || !strings.Contains(changes[0], "for good once CYFR starts without it") {
			t.Errorf("to %+v the address changes %q", c.to, changes)
		}
		for _, change := range changes {
			if lower := strings.ToLower(change); strings.Contains(lower, "register the") || strings.Contains(lower, "registers") || strings.Contains(lower, "pair") {
				t.Errorf("an address change asks for a passkey or a device again: %q", change)
			}
			if c.to.Browser == BrowserNone && (strings.Contains(change, "new") || strings.Contains(change, "change it")) {
				t.Errorf("a closed address is said to have another: %q", change)
			}
		}
	}
	if same := h.preview(Target{Browser: BrowserProxy, Domain: "home.example.com", Hops: "1"}, ""); len(same.AddressChanges) != 0 {
		t.Errorf("the same address by another proxy changes %q", same.AddressChanges)
	}
}

// Receipts are kept at least 24 hours and at least the newest 256: a
// receipt goes only when it is both older and outside the newest 256.
func TestReceiptRetentionKeepsBothMinimums(t *testing.T) {
	h := newHome(t)
	now := h.clock.Now()
	write := func(n int, at time.Time) {
		h.e.writeReceipt(Receipt{RequestID: id(n), Op: "switch", State: "completed", At: at})
	}
	for n := range 280 {
		write(n, now.Add(-25*time.Hour-time.Duration(n)*time.Minute))
	}
	for n := range 20 {
		write(1000+n, now.Add(-time.Duration(n)*time.Minute))
	}
	h.e.prune()
	for n := range 280 {
		_, ok, _ := h.e.readReceipt(id(n))
		if want := n < 236; ok != want {
			t.Errorf("old receipt %d kept %v, want %v", n, ok, want)
		}
	}
	for n := range 20 {
		if _, ok, _ := h.e.readReceipt(id(1000 + n)); !ok {
			t.Errorf("a receipt %d minutes old was pruned", n)
		}
	}

	// All within the day: none goes, however many.
	h2 := newHome(t)
	for n := range 300 {
		h2.e.writeReceipt(Receipt{RequestID: id(n), Op: "switch", State: "completed", At: h2.clock.Now().Add(-time.Duration(n) * time.Minute)})
	}
	h2.e.prune()
	names, _ := readDirNames(filepath.Join(h2.dir, stateDir, receiptsDir))
	if len(names) != 300 {
		t.Errorf("%d of 300 receipts within the day are kept", len(names))
	}
}

// No error, receipt or state file carries a .env value from what docker
// wrote: every diagnosis names what failed, never the text docker quoted.
func TestDockerDiagnosticsCarryNoEnvValue(t *testing.T) {
	const secret = "sentinel-secret-from-env"
	h := newHome(t)
	h.fake.startStack(t, h.head())
	writeFile(t, h.e.envPath(), []byte(h.env()+"DATABASE_URL=postgres://alice:"+secret+"@db/cyfr\n"))
	// Docker's diagnostic as compose writes it, then one no form names.
	stderr := "failed to read .env: line 7: unterminated quoted value \"postgres://alice:" + secret + "@db/cyfr\n'services[cyfr].x' parsing \"" + secret + "\": invalid syntax\n"
	h.fake.hook = func(_ context.Context, c *fakeCall) *fakeAnswer {
		return &fakeAnswer{Stderr: stderr, Code: 1}
	}
	var texts []string
	note := func(rc Receipt, err error) {
		if err != nil {
			texts = append(texts, err.Error())
			if r, ok := err.(*Refusal); ok {
				texts = append(texts, r.Message())
			}
		}
		texts = append(texts, fmt.Sprintf("%+v", rc))
	}
	texts = append(texts, fmt.Sprint(h.e.CheckStack(bg)))
	note(h.e.Start(bg, "up"))
	note(h.e.Switch(bg, h.request(id(1), domainTarget, "")))
	note(h.e.Join(bg, JoinRequest{ID: id(2)}))
	note(h.e.Stop(bg, "down", true))
	s, err := h.e.Status(bg)
	texts = append(texts, fmt.Sprintf("%+v %v", s, err))
	_, err = h.e.ComposeArgs(bg, h.head(), "ps")
	texts = append(texts, fmt.Sprint(err))
	stderr = "error: the daemon could not use " + secret + "\n"
	texts = append(texts, fmt.Sprint(h.e.CheckStack(bg)))
	note(h.e.Start(bg, "up"))
	note(h.e.Switch(bg, h.request(id(3), domainTarget, "")))
	for path, data := range h.snapshot() {
		if path != ".env" {
			texts = append(texts, data)
		}
	}
	// A flattened configuration holds .env's values; one compose wrote
	// that does not read is said by its line. YAML quotes a short value
	// whole.
	const short = "s3cr3tVal"
	h.fake.hook = func(_ context.Context, c *fakeCall) *fakeAnswer {
		if c.Args[0] == "compose" && slices.Contains(c.Args, "config") {
			return &fakeAnswer{Stdout: "services:\n  cyfr:\n    environment: " + short + "\n"}
		}
		return nil
	}
	texts = append(texts, fmt.Sprint(h.e.CheckStack(bg)))
	for _, text := range texts {
		if strings.Contains(text, secret) || strings.Contains(text, short) {
			t.Errorf("a diagnosis carries the .env value: %s", text)
		}
	}
}

// The health line names the node ids only where the names alone do not
// tell the running machine from the one .env names.
func TestStatusNamesNodeIDsOnlyForTheSameName(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	h.toTailnet(1, testKey, false)
	for _, c := range []struct {
		host, node, want string
	}{
		{"cyfr.tail1234.ts.net", "nOTHERNODE", "Tailscale: connected as cyfr.tail1234.ts.net (node ID n0001CNTRL), but .env names cyfr.tail1234.ts.net (node ID nOTHERNODE)"},
		{"other.tail1234.ts.net", "nOTHERNODE", "Tailscale: connected as cyfr.tail1234.ts.net, but .env names other.tail1234.ts.net"},
	} {
		if err := EditEnvFile(filepath.Join(h.dir, ".env"), map[string]string{"CYFR_HOST": c.host, "CYFR_PUBLIC_URL": "https://" + c.host, "CYFR_TAILNET_NODE_ID": c.node}, nil); err != nil {
			t.Fatal(err)
		}
		reader, err := Open(h.dir, h.fake)
		if err != nil {
			t.Fatal(err)
		}
		s, err := reader.Status(bg)
		if err != nil {
			t.Fatal(err)
		}
		if !slices.Contains(s.Health, c.want) {
			t.Errorf("with .env naming %s (%s), health is %v, want %q", c.host, c.node, s.Health, c.want)
		}
	}
}

// The images a change to proxy pulls are read before .env holds the trust the
// change states: they are those the start of its head runs, and .env stays as
// it is.
func TestStartImagesOfAHeadEnvDoesNotHoldYet(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	target := Target{Browser: BrowserProxy, Domain: "cyfr.example.com", Hops: "1"}
	before := h.env()
	if strings.Contains(before, "\nCYFR_TRUSTED_PROXY_HOPS=1") {
		t.Fatal("the control: .env holds the trust already")
	}
	p, err := h.e.Preview(bg, target, "")
	if err != nil {
		t.Fatal(err)
	}
	pulled, err := h.e.StartImages(bg, p.New)
	if err != nil {
		t.Fatalf("the images of the head the change makes: %v", err)
	}
	if h.env() != before {
		t.Errorf("reading the images wrote .env:\n%s", h.env())
	}
	rc, err := h.e.Switch(bg, h.request(id(1), target, ""))
	if err != nil || rc.Outcome != "ok" {
		t.Fatalf("switch answered %+v, %v", rc, err)
	}
	run, err := h.e.flatten(bg, h.head())
	if err != nil {
		t.Fatal(err)
	}
	c, err := parseConfig(run)
	if err != nil {
		t.Fatal(err)
	}
	started := map[string]bool{}
	for _, svc := range c.Services {
		started[svc.Image] = true
	}
	refs := []string{}
	for _, i := range pulled {
		refs = append(refs, i.Ref)
	}
	if want := slices.Sorted(maps.Keys(started)); !slices.Equal(refs, want) {
		t.Errorf("the change pulls %v, and its start runs %v", refs, want)
	}
}

// The images a start runs are the configuration's, the default file set's
// override included: an image the override names replaces the base
// file's, and one a service builds is said to be built.
func TestStartImagesAreTheConfigurationsOverrideIncluded(t *testing.T) {
	h := newHome(t)
	const local = "proof/cyfr:local"
	writeFile(t, filepath.Join(h.dir, "docker-compose.override.yml"), []byte("services:\n"+overrides(local)+"  "+CyfrService+":\n    image: "+local+"\n    build: .\n  link:\n    image: "+local+"\n"))
	head, err := h.e.Head()
	if err != nil {
		t.Fatal(err)
	}
	images, err := h.e.StartImages(bg, head)
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Contains(images, StartImage{Ref: local, Buildable: true}) {
		t.Errorf("the start's images %+v do not hold the override's %s, built", images, local)
	}
	if slices.ContainsFunc(images, func(i StartImage) bool { return strings.HasPrefix(i.Ref, "ghcr.io/cyfrworks/cyfr:") }) {
		t.Errorf("the start's images %+v hold the base file's cyfr image, which no service runs", images)
	}
	if !slices.ContainsFunc(images, func(i StartImage) bool {
		return strings.HasPrefix(i.Ref, "ghcr.io/cyfrworks/cyfr-locus:") && i.Buildable == locusBuilds
	}) {
		t.Errorf("the start's images %+v do not hold Locus's as the base file has it", images)
	}
}
