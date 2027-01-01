// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"errors"
	"maps"
	"reflect"
	"slices"
	"testing"
	"unicode/utf8"
)

func TestDeriveVectors(t *testing.T) {
	var refused int
	for _, v := range readVectors(t).Derive {
		target := Target{Browser: v.Target["browser"], Domain: v.Target["domain"], ACMEEmail: v.Target["acme_email"], Publish: v.Target["publish"], Hops: v.Target["hops"], Link: v.Target["link"]}
		d, err := Derive(target, v.Current, v.Join)
		if v.Refusal != nil {
			refused++
			var r *Refusal
			if !errors.As(err, &r) {
				t.Errorf("%s: %v, want refusal %s", v.Name, err, v.Refusal.Code)
				continue
			}
			if r.Code != v.Refusal.Code || r.Class != v.Refusal.Class || !reflect.DeepEqual(r.Payload, v.Refusal.Payload) {
				t.Errorf("%s: refusal %s %s %v, want %s %s %v", v.Name, r.Code, r.Class, r.Payload, v.Refusal.Code, v.Refusal.Class, v.Refusal.Payload)
			}
			continue
		}
		if err != nil {
			t.Errorf("%s: %v", v.Name, err)
			continue
		}
		if !reflect.DeepEqual(d.Head, *v.Head) {
			t.Errorf("%s: head\n got %+v\nwant %+v", v.Name, d.Head, *v.Head)
		}
		if string(d.Head.Canonical()) != v.Canonical || d.Head.Digest() != v.Digest {
			t.Errorf("%s: canonical or digest differs from the vector's", v.Name)
		}
		if !reflect.DeepEqual(d.Assignments, v.Assignments) {
			t.Errorf("%s: assignments %v, want %v", v.Name, d.Assignments, v.Assignments)
		}
		if !reflect.DeepEqual(d.Removals, v.Removals) {
			t.Errorf("%s: removals %v, want %v", v.Name, d.Removals, v.Removals)
		}
		// A head written to .env reads back as itself, with the
		// trust the vector's .env states when it states one.
		env := maps.Clone(d.Assignments)
		if v.Current.Trusted {
			env["CYFR_TRUSTED_PROXY_HOPS"] = "1"
		}
		h, err := ReadHead(env)
		if err != nil {
			t.Errorf("%s: its .env holds no head: %v", v.Name, err)
		} else if h.Digest() != v.Digest {
			t.Errorf("%s: its .env holds %s", v.Name, h.Digest())
		}
	}
	if refused == 0 {
		t.Error("no refused derive vector")
	}
}

// A change of the link alone derives every vector's head again, browser address
// and all, with only its link changed, and with no tailnet machine to ask: on
// selects the link's profile and writes CYFR_LINK=on, off selects none and
// removes the line.
func TestAChangeOfTheLinkAloneKeepsTheHead(t *testing.T) {
	kept := 0
	for _, v := range readVectors(t).Derive {
		if v.Head == nil {
			continue
		}
		cur := v.Current
		cur.Head = *v.Head
		for _, link := range []string{LinkOn, LinkOff} {
			d, err := Derive(LinkTarget(link), cur, nil)
			if err != nil {
				t.Errorf("%s: the link %s does not derive: %v", v.Name, link, err)
				continue
			}
			want := *v.Head
			want.Profiles = Profiles(want.Browser, link == LinkOn)
			if !reflect.DeepEqual(d.Head, want) || d.Head.Link() != (link == LinkOn) {
				t.Errorf("%s: the link %s derives\n %+v\nwant %+v", v.Name, link, d.Head, want)
			}
			if got := d.Assignments["CYFR_LINK"]; got != link || slices.Contains(d.Removals, "CYFR_LINK") {
				t.Errorf("%s: the link %s assigns CYFR_LINK=%q and removes %v", v.Name, link, got, d.Removals)
			}
			kept++
		}
	}
	if kept == 0 {
		t.Error("no derive vector has a head")
	}
}

// A change of the browser address keeps what .env says of the link: on, off where that
// was decided, and nothing where nobody has.
func TestAChangeOfTheAddressKeepsWhatIsSaidOfTheLink(t *testing.T) {
	for _, says := range []string{LinkOn, LinkOff, ""} {
		d, err := Derive(Target{Browser: BrowserDomain, Domain: "cyfr.example.com"}, Current{Port: 4000, Link: says}, nil)
		if got := d.Assignments["CYFR_LINK"]; err != nil || got != says || d.Head.Link() != (says == LinkOn) || slices.Contains(d.Removals, "CYFR_LINK") != (says == "") {
			t.Errorf("of a link said %q it writes %q and removes %v (%v)", says, got, d.Removals, err)
		}
		if undecided := LinkUndecided(map[string]string{"CYFR_LINK": " " + says}); undecided != (says == "") {
			t.Errorf("a link said %q is undecided: %v", says, undecided)
		}
	}
}

// Leaving a kind removes every key only that kind holds.
func TestSwitchRemovesTheOldKindsKeys(t *testing.T) {
	d, err := Derive(Target{Browser: BrowserNone}, Current{Port: 4000, Publish: DefaultPublish, Trusted: true}, nil)
	if err != nil {
		t.Fatal(err)
	}
	for _, key := range []string{"CADDY_ACME_EMAIL", "CYFR_PROXY_PUBLISH", "CYFR_PUBLIC_URL", "CYFR_TAILNET_NODE_ID"} {
		if _, ok := d.Assignments[key]; ok {
			t.Errorf("none assigns %s", key)
		}
		if !slices.Contains(d.Removals, key) {
			t.Errorf("none does not remove %s", key)
		}
	}
}

// A value that is not UTF-8 is refused by its name, never carried into a
// head's canonical bytes or a sentence.
func TestInvalidUTF8Refuses(t *testing.T) {
	domain := map[string]string{"CYFR_BROWSER": "domain", "CYFR_HOST": "cyfr.example.com", "CYFR_PUBLIC_URL": "https://cyfr.example.com"}
	for _, key := range []string{"CADDY_ACME_EMAIL", "CYFR_HOST", "CYFR_BROWSER", "CYFR_PORT", "CYFR_PROXY_PUBLISH"} {
		env := map[string]string{}
		for k, v := range domain {
			env[k] = v
		}
		env[key] = "a" + string([]byte{255})
		_, err := ReadHead(env)
		var r *Refusal
		if !errors.As(err, &r) || r.Code != "access_setting_invalid" || !reflect.DeepEqual(r.Payload, map[string]string{"key": key}) {
			t.Errorf("ReadHead with non-UTF-8 %s: %v", key, err)
		}
	}
}

// Every input Derive reads that is not UTF-8 is refused by the name it
// would be written under, before any other rule reads it: the payload is
// that name alone, and the sentence is UTF-8.
func TestDeriveRefusesInputThatIsNotUTF8(t *testing.T) {
	bad := string([]byte{255})
	tn := "cyfr.tail1a2b3c.ts.net"
	for _, c := range []struct {
		key     string
		target  Target
		current Current
		join    *Join
	}{
		{"CYFR_TAILNET_NODE_ID", Target{Browser: BrowserTailnet}, Current{Port: 4000}, &Join{Name: tn, NodeID: "n" + bad}},
		{"CYFR_HOST", Target{Browser: BrowserTailnet}, Current{Port: 4000}, &Join{Name: "cyfr" + bad + ".tail1a2b3c.ts.net", NodeID: "n1"}},
		{"CYFR_HOST", Target{Browser: BrowserDomain, Domain: "cyfr.example.com" + bad}, Current{Port: 4000}, nil},
		{"CADDY_ACME_EMAIL", Target{Browser: BrowserDomain, Domain: "cyfr.example.com", ACMEEmail: "ops" + bad + "@example.com"}, Current{Port: 4000}, nil},
		{"CYFR_BROWSER", Target{Browser: "none" + bad}, Current{Port: 4000}, nil},
		{"CYFR_PROXY_PUBLISH", Target{Browser: BrowserProxy, Domain: "cyfr.example.com", Publish: "127.0.0.1:" + bad}, Current{Port: 4000, Trusted: true}, nil},
		// Encoding comes first: the domain is outside its kind too, and
		// that is not answered.
		{"CADDY_ACME_EMAIL", Target{Browser: BrowserNone, Domain: "cyfr.example.com", ACMEEmail: bad}, Current{Port: 4000}, nil},
	} {
		_, err := Derive(c.target, c.current, c.join)
		var r *Refusal
		if !errors.As(err, &r) {
			t.Errorf("%s: %v, want a refusal", c.key, err)
			continue
		}
		if r.Code != "access_setting_invalid" || r.Class != "invalid_argument" || !reflect.DeepEqual(r.Payload, map[string]string{"key": c.key}) {
			t.Errorf("%s: refusal %s %s %#v", c.key, r.Code, r.Class, r.Payload)
		}
		want := "`" + c.key + "` is not valid UTF-8 text. Nothing was started. Correct it, or remove it."
		if s := r.Sentence(); s != want || !utf8.ValidString(s) {
			t.Errorf("%s: sentence %q", c.key, s)
		}
	}
}

// An option that only some kinds take, given for another kind, is refused
// as that option, never as an invalid value.
func TestOptionOutsideItsKind(t *testing.T) {
	for _, c := range []struct {
		target Target
		join   *Join
		option string
	}{
		{Target{Browser: BrowserNone, Domain: "cyfr.example.com"}, nil, "--domain"},
		{Target{Browser: BrowserTailnet, ACMEEmail: "ops@example.com"}, &Join{Name: "cyfr.tail1a2b3c.ts.net", NodeID: "n1"}, "--acme-email"},
		{Target{Browser: BrowserNone, ACMEEmail: "ops@example.com"}, nil, "--acme-email"},
		{Target{Browser: BrowserTailnet, Domain: "cyfr.example.com"}, &Join{Name: "cyfr.tail1a2b3c.ts.net", NodeID: "n1"}, "--domain"},
		{Target{Browser: BrowserProxy, Domain: "cyfr.example.com", ACMEEmail: "ops@example.com"}, nil, "--acme-email"},
		{Target{Browser: BrowserNone, Publish: DefaultPublish}, nil, "--publish"},
		{Target{Browser: BrowserTailnet, Publish: DefaultPublish}, &Join{Name: "cyfr.tail1a2b3c.ts.net", NodeID: "n1"}, "--publish"},
		{Target{Browser: BrowserDomain, Domain: "cyfr.example.com", Publish: DefaultPublish}, nil, "--publish"},
	} {
		_, err := Derive(c.target, Current{Port: 4000, Trusted: true}, c.join)
		var r *Refusal
		want := map[string]string{"option": c.option, "browser": c.target.Browser}
		if !errors.As(err, &r) || r.Code != "access_option_outside_browser" || !reflect.DeepEqual(r.Payload, want) {
			t.Errorf("%+v: %v", c.target, err)
		}
	}
}

// A domain asked for without one, through Caddy or the person's own
// proxy, reads as the boot's absent host, word for word, never as an empty
// value that is not a domain.
func TestDomainWithoutADomainReadsAsAnAbsentHost(t *testing.T) {
	for _, browser := range []string{BrowserDomain, BrowserProxy} {
		_, err := Derive(Target{Browser: browser}, Current{Port: 4000, Trusted: true}, nil)
		var r *Refusal
		if !errors.As(err, &r) || !reflect.DeepEqual(r.Payload, map[string]string{"browser": browser}) {
			t.Fatalf("Derive %s without a domain: %v", browser, err)
		}
		want := "CYFR_BROWSER is `" + browser + "`, but CYFR_HOST is not set to a public domain name (not localhost, an IP address or a ts.net name). Run `cyfr access browser " + browser + " --domain <your domain>`."
		if got := r.Sentence(); got != want {
			t.Errorf("sentence\n got %s\nwant %s", got, want)
		}
	}
}

// proxy publishes the proxy listener at the default address, at the one
// asked for, or at the one .env already has, and writes it to .env with
// no key of Caddy's or Tailscale's.
func TestDeriveProxyPublication(t *testing.T) {
	trusted := Current{Port: 4000, Trusted: true}
	kept := Current{Port: 4000, Publish: "127.0.0.2:5000", Trusted: true}
	for _, c := range []struct {
		name    string
		publish string
		cur     Current
		want    string
	}{
		{"the default", "", trusted, DefaultPublish},
		{"--publish", "127.0.0.2:8443", trusted, "127.0.0.2:8443"},
		{"--publish, trimmed", " 127.0.0.1:8443 ", trusted, "127.0.0.1:8443"},
		{"the publication .env has", "", kept, "127.0.0.2:5000"},
		{"--publish over the publication .env has", "127.0.0.1:4002", kept, "127.0.0.1:4002"},
	} {
		d, err := Derive(Target{Browser: BrowserProxy, Domain: "cyfr.example.com", Publish: c.publish}, c.cur, nil)
		if err != nil {
			t.Errorf("%s: %v", c.name, err)
			continue
		}
		want := Head{Browser: BrowserProxy, Host: "cyfr.example.com", PublicURL: "https://cyfr.example.com", Port: 4000, Publish: c.want, Profiles: []string{}}
		if !reflect.DeepEqual(d.Head, want) {
			t.Errorf("%s: head\n got %+v\nwant %+v", c.name, d.Head, want)
		}
		assigned := map[string]string{"CYFR_BROWSER": "proxy", "CYFR_HOST": "cyfr.example.com", "CYFR_PORT": "4000", "CYFR_PROXY_PUBLISH": c.want, "CYFR_PUBLIC_URL": "https://cyfr.example.com"}
		if !reflect.DeepEqual(d.Assignments, assigned) || !reflect.DeepEqual(d.Removals, []string{"CADDY_ACME_EMAIL", "CYFR_LINK", "CYFR_TAILNET_NODE_ID"}) {
			t.Errorf("%s: assigns %v and removes %v", c.name, d.Assignments, d.Removals)
		}
	}
}

// proxy refuses a .env that states no trust in the person's proxy, and
// a publication that is not a loopback address and a port of its own,
// before anything is written.
func TestDeriveProxyRefusals(t *testing.T) {
	for _, c := range []struct {
		name    string
		publish string
		cur     Current
		code    string
		payload map[string]string
	}{
		{"no stated trust", "", Current{Port: 4000}, "access_proxy_trust_missing", map[string]string{}},
		{"no stated trust, a publication of its own", "127.0.0.2:8443", Current{Port: 4000}, "access_proxy_trust_missing", map[string]string{}},
		{"an IPv6 publication", "[::1]:4002", Current{Port: 4000, Trusted: true}, "access_setting_invalid", map[string]string{"key": "CYFR_PROXY_PUBLISH", "value": "[::1]:4002"}},
		{"a publication off the loopback", "192.0.2.1:4002", Current{Port: 4000, Trusted: true}, "access_setting_invalid", map[string]string{"key": "CYFR_PROXY_PUBLISH", "value": "192.0.2.1:4002"}},
		{"a publication without a port", "127.0.0.1", Current{Port: 4000, Trusted: true}, "access_setting_invalid", map[string]string{"key": "CYFR_PROXY_PUBLISH", "value": "127.0.0.1"}},
		{"a host name for a publication", "localhost:4002", Current{Port: 4000, Trusted: true}, "access_setting_invalid", map[string]string{"key": "CYFR_PROXY_PUBLISH", "value": "localhost:4002"}},
		{"published at the loopback listener's own", "127.0.0.1:4000", Current{Port: 4000, Trusted: true}, "access_setting_invalid", map[string]string{"key": "CYFR_PROXY_PUBLISH", "value": "127.0.0.1:4000", "port": "4000"}},
	} {
		_, err := Derive(Target{Browser: BrowserProxy, Domain: "cyfr.example.com", Publish: c.publish}, c.cur, nil)
		var r *Refusal
		if !errors.As(err, &r) || r.Code != c.code || !reflect.DeepEqual(r.Payload, c.payload) {
			t.Errorf("%s: %v", c.name, err)
			continue
		}
		if r.Class != classes[c.code] {
			t.Errorf("%s: class %s", c.name, r.Class)
		}
	}
	_, err := Derive(Target{Browser: BrowserProxy, Domain: "cyfr.example.com"}, Current{Port: 4000}, nil)
	var r *Refusal
	if !errors.As(err, &r) || r.Class != "setup_required" {
		t.Fatalf("no stated trust: %v", err)
	}
	want := "CYFR trusts your own proxy to say who is calling only if .env says so, and CYFR_TRUSTED_PROXY_HOPS is not set there. Nothing was started or changed. Run `cyfr access browser proxy --domain <your domain> --proxy-hops 1`, which sets it."
	if got := r.Sentence(); got != want {
		t.Errorf("sentence\n got %s\nwant %s", got, want)
	}
}

// A publication is refused in each form that is no IPv4 loopback address and
// port of its own, in the .env that states a trust.
func TestReadHeadRefusesAPublication(t *testing.T) {
	for text, own := range map[string]bool{
		"127.0.0.1:":              false,
		"[::ffff:127.0.0.1]:4002": false,
		"::1:4002":                false,
		"127.0.0.1:0":             false,
		"[::]:4002":               false,
		"127.0.0.1:4000":          true,
	} {
		_, err := ReadHead(map[string]string{"CYFR_BROWSER": "proxy", "CYFR_HOST": "cyfr.example.com", "CYFR_PUBLIC_URL": "https://cyfr.example.com",
			"CYFR_TRUSTED_PROXY_HOPS": "1", "CYFR_PROXY_PUBLISH": text})
		want := map[string]string{"key": "CYFR_PROXY_PUBLISH", "value": text}
		if own {
			want["port"] = "4000"
		}
		var r *Refusal
		if !errors.As(err, &r) || r.Code != "access_setting_invalid" || !reflect.DeepEqual(r.Payload, want) {
			t.Errorf("%s: %v, want it refused as %v", text, err, want)
		}
	}
}
