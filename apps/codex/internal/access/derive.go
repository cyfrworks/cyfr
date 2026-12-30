// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"cmp"
	"net"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/cyfr/codex/internal/link"
)

// Target is the browser address a person asks for, with proxy the trust
// in its forwarded headers they state with it (Hops, as
// CYFR_TRUSTED_PROXY_HOPS holds it), and the link: "on" or "off", or ""
// to keep the one the current settings hold.
type Target struct {
	Browser, Domain, ACMEEmail, Publish string
	Hops                                string
	Link                                string
}

// Current is what the head keeps from .env whatever the kind: the
// loopback listener's port, where the proxy listener is published when
// .env has proxy, whether .env states whose forwarded headers the proxy
// listener trusts, read by a start's rule (TrustErr is a start's
// refusal of a stated trust no rule reads), and whether the link is on.
type Current struct {
	Port     int
	Publish  string
	Trusted  bool
	TrustErr error
	Link     bool
}

// Join is a tailnet join's record: the machine's name and its stable node
// id, frozen when it joined.
type Join struct {
	Name, NodeID string
}

// Derivation is a target's head and the .env change that writes it: the
// access settings assigned, and the access settings removed because the
// head holds no value for them, a stated trust's among them. Trust is
// that trust's keys, each its value or "" for removed, nil when the
// target states none and .env's stays.
type Derivation struct {
	Head        Head
	Assignments map[string]string
	Removals    []string
	Trust       map[string]string
}

// envKeys are the .env names of the head's keys, the access settings a switch
// writes. Every other line of .env is kept byte for byte.
var envKeys = []struct {
	name  string
	value func(Head) string
}{
	{"CADDY_ACME_EMAIL", func(h Head) string { return h.ACMEEmail }},
	{"CYFR_HOST", func(h Head) string { return h.Host }},
	{"CYFR_PORT", func(h Head) string { return strconv.Itoa(h.Port) }},
	{"CYFR_BROWSER", func(h Head) string { return h.Browser }},
	// The link is written while it is on; off is its absence.
	{"CYFR_LINK", func(h Head) string {
		if h.Link() {
			return LinkOn
		}
		return ""
	}},
	{"CYFR_PROXY_PUBLISH", func(h Head) string { return h.Publish }},
	{"CYFR_PUBLIC_URL", func(h Head) string { return h.PublicURL }},
	{"CYFR_TAILNET_NODE_ID", func(h Head) string { return h.NodeID }},
}

var emailLocal = regexp.MustCompile(`^[A-Za-z0-9._+-]{1,64}$`)

const (
	domainRule      = "a domain is two or more labels of letters, digits and hyphens, and not localhost, an IP address or a ts.net name"
	proxyDomainRule = domainRule + ", with :<port> after it when your proxy serves another port than 443, as the browser's address shows it"
	tailnetNameRule = "a tailnet machine name is <machine>.<tailnet>.ts.net"
	emailRule       = "an email address is a name of letters, digits, dots, plus signs, hyphens and underscores, then @ and a domain"
)

// optionKinds are the kinds each option of a target is for.
var optionKinds = []struct {
	option string
	kinds  []string
	value  func(t Target) string
}{
	{"--domain", []string{BrowserDomain, BrowserProxy}, func(t Target) string { return strings.TrimSpace(t.Domain) }},
	{"--acme-email", []string{BrowserDomain}, func(t Target) string { return strings.TrimSpace(t.ACMEEmail) }},
	{"--publish", []string{BrowserProxy}, func(t Target) string { return strings.TrimSpace(t.Publish) }},
	{"--proxy-hops", []string{BrowserProxy}, func(t Target) string { return strings.TrimSpace(t.Hops) }},
}

// Kept is the target that derives h's browser address again with the
// link set to link ("on" or "off"): a change of the link alone. A tailnet
// head's machine is the join's or the running machine's, as Derive takes
// it.
func Kept(h Head, link string) Target {
	t := Target{Browser: h.Browser, ACMEEmail: h.ACMEEmail, Publish: h.Publish, Link: link}
	if (h.Browser == BrowserDomain || h.Browser == BrowserProxy) && h.PublicURL != "" {
		t.Domain = h.Host
	}
	return t
}

// Derive is the head a target makes from the current settings and, for
// tailnet, the join record, with the .env change that writes it. A domain
// is read without case; every other input is taken as given. An input that
// is not UTF-8 is refused first, by the name it would be written under.
func Derive(t Target, cur Current, join *Join) (Derivation, error) {
	if key := unreadableInput(t, join); key != "" {
		return Derivation{}, refuse("access_setting_invalid", map[string]string{"key": key})
	}
	domain := strings.ToLower(strings.TrimSpace(t.Domain))
	email := strings.TrimSpace(t.ACMEEmail)
	if !slices.Contains(Browsers, t.Browser) {
		return Derivation{}, refuse("access_unknown_browser", map[string]string{"value": t.Browser})
	}
	if cur.Port < 1 || cur.Port > 65535 {
		return Derivation{}, refuse("access_setting_invalid", map[string]string{"key": "CYFR_PORT", "value": strconv.Itoa(cur.Port)})
	}
	on := cur.Link
	switch t.Link {
	case "":
	case LinkOn, LinkOff:
		on = t.Link == LinkOn
	default:
		return Derivation{}, settingInvalid("CYFR_LINK", t.Link)
	}
	// A trust every start would refuse is refused before .env is written,
	// whether or not the stack runs, unless the target states the one
	// that replaces it.
	hops := strings.TrimSpace(t.Hops)
	stated := hops != ""
	if cur.TrustErr != nil && !stated {
		return Derivation{}, cur.TrustErr
	}
	for _, o := range optionKinds {
		if o.value(t) != "" && !slices.Contains(o.kinds, t.Browser) {
			return Derivation{}, refuse("access_option_outside_browser", map[string]string{"option": o.option, "browser": t.Browser})
		}
	}
	h := Head{Browser: t.Browser, Port: cur.Port}
	switch t.Browser {
	case BrowserNone:
		h.Host = "localhost"
	case BrowserTailnet:
		if join == nil {
			return Derivation{}, refuse("tailnet_not_joined", nil)
		}
		if !TailnetName(join.Name) {
			return Derivation{}, invalid(join.Name, "tailnet_name", tailnetNameRule)
		}
		if !NodeID(join.NodeID) {
			return Derivation{}, refuse("tailnet_node_id_unsupported", map[string]string{"value": join.NodeID})
		}
		h.Host, h.NodeID, h.PublicURL = join.Name, join.NodeID, "https://"+join.Name
	case BrowserDomain, BrowserProxy:
		if domain == "" {
			return Derivation{}, refuse("access_domain_host_invalid", map[string]string{"browser": t.Browser})
		}
		valid, rule := PublicDomain, domainRule
		if t.Browser == BrowserProxy {
			// A browser's address leaves out port 443, and so does this
			// one: a bare domain with :443 typed after it is that domain.
			if name, ported := strings.CutSuffix(domain, ":443"); ported && PublicDomain(name) {
				domain = name
			}
			valid, rule = ProxyHost, proxyDomainRule
		}
		if !valid(domain) {
			return Derivation{}, invalid(t.Domain, "domain", rule)
		}
		if email != "" && !validEmail(email) {
			return Derivation{}, invalid(email, "email", emailRule)
		}
		h.Host, h.PublicURL, h.ACMEEmail = domain, "https://"+domain, email
	}
	if t.Browser == BrowserProxy {
		h.Publish = strings.TrimSpace(t.Publish)
		if h.Publish == "" {
			h.Publish = cmp.Or(cur.Publish, DefaultPublish)
		}
		if _, err := publishOf(h.Publish, h.Port); err != nil {
			return Derivation{}, err
		}
		if !cur.Trusted && !stated {
			return Derivation{}, refuse("access_proxy_trust_missing", nil)
		}
	}
	h.Profiles = Profiles(h.Browser, on)

	d := Derivation{Head: h, Assignments: map[string]string{}, Removals: []string{}}
	for _, k := range envKeys {
		if v := k.value(h); v != "" {
			d.Assignments[k.name] = v
		} else {
			d.Removals = append(d.Removals, k.name)
		}
	}
	if stated {
		if hops != "1" {
			return Derivation{}, invalid(t.Hops, "proxy_hops", hopsRule)
		}
		d.Trust = map[string]string{"CYFR_TRUSTED_PROXY_CIDRS": "", "CYFR_TRUSTED_PROXY_HOPS": hops}
		d.Assignments["CYFR_TRUSTED_PROXY_HOPS"] = hops
		d.Removals = append(d.Removals, "CYFR_TRUSTED_PROXY_CIDRS")
	}
	return d, nil
}

const hopsRule = "1, your own proxy alone: CYFR believes the one proxy that calls it about who is calling, and no other"

func invalid(input, kind, rule string) *Refusal {
	return refuse("access_invalid", map[string]string{"input": input, "kind": kind, "rule": rule})
}

// unreadableInput is the first name, in byte order, whose input is not
// UTF-8, or "". Every refusal after it carries only UTF-8 text.
func unreadableInput(t Target, join *Join) string {
	var name, nodeID string
	if join != nil {
		name, nodeID = join.Name, join.NodeID
	}
	for _, input := range []struct{ key, value string }{
		{"CADDY_ACME_EMAIL", t.ACMEEmail},
		{"CYFR_HOST", t.Domain},
		{"CYFR_HOST", name},
		{"CYFR_BROWSER", t.Browser},
		{"CYFR_PROXY_PUBLISH", t.Publish},
		{"CYFR_TAILNET_NODE_ID", nodeID},
	} {
		if !utf8.ValidString(input.value) {
			return input.key
		}
	}
	return ""
}

func validEmail(email string) bool {
	at := strings.LastIndexByte(email, '@')
	return at > 0 && emailLocal.MatchString(email[:at]) && PublicDomain(strings.ToLower(email[at+1:]))
}

// Listener is an address and a port a listener binds.
type Listener struct {
	Address string
	Port    int
}

// The link's two settings (CYFR_LINK).
const (
	LinkOn  = "on"
	LinkOff = "off"
)

// ReadHead is the head that .env's access settings, values, hold together, or
// the first refusal of them (contracts/vectors/access.json, heads).
func ReadHead(values map[string]string) (Head, error) {
	get := func(key string) string { return strings.TrimSpace(values[key]) }

	// A value no rule can read is refused before any rule reads it, by
	// its name alone.
	for _, key := range slices.Concat(headKeys(), trustKeys) {
		if !utf8.ValidString(values[key]) {
			return Head{}, refuse("access_setting_invalid", map[string]string{"key": key})
		}
	}
	browser := get("CYFR_BROWSER")
	switch {
	case browser == "":
		return Head{}, refuse("access_missing", nil)
	case !slices.Contains(Browsers, browser):
		return Head{}, refuse("access_unknown_browser", map[string]string{"value": browser})
	}
	h, err := kindHead(browser, get)
	if err != nil {
		return Head{}, err
	}
	trusted, err := proxyTrust(get)
	if err != nil {
		return Head{}, err
	}
	if browser == BrowserProxy {
		if _, err := publishOf(h.Publish, h.Port); err != nil {
			return Head{}, err
		}
		if !trusted {
			return Head{}, refuse("access_proxy_trust_missing", nil)
		}
	}
	return h, nil
}

// linkOf is the tunnel key CYFR_LINK_PUBLIC's text is, or the refusal of a
// start whose tunnel key is missing (access_link_missing) or is not a public
// key (access_link_invalid).
func linkOf(text string) (link.Public, *Refusal) {
	text = strings.TrimSpace(text)
	if text == "" {
		return link.Public{}, Refuse("access_link_missing", nil)
	}
	public, ok := link.ParsePublic(text)
	if !ok {
		return link.Public{}, Refuse("access_link_invalid", nil)
	}
	return public, nil
}

// kindHead is the head the kind's settings make, once each is the one
// the kind allows, checked in order: the host, the node id, the URL, the
// keys outside the kind, the port, the link (unset is off).
func kindHead(browser string, get func(string) string) (Head, error) {
	host, nodeID, publicURL := get("CYFR_HOST"), get("CYFR_TAILNET_NODE_ID"), get("CYFR_PUBLIC_URL")
	email, publish := get("CADDY_ACME_EMAIL"), get("CYFR_PROXY_PUBLISH")

	switch browser {
	case BrowserNone:
		if host != "" && host != "localhost" {
			return Head{}, refuse("access_none_mismatch", map[string]string{"key": "CYFR_HOST", "value": host})
		}
	case BrowserTailnet:
		if !TailnetName(host) {
			return Head{}, refuse("access_tailnet_host_invalid", omitEmpty(map[string]string{"host": host}))
		}
		if !NodeID(nodeID) {
			return Head{}, refuse("access_tailnet_node_invalid", omitEmpty(map[string]string{"value": nodeID}))
		}
	case BrowserDomain, BrowserProxy:
		valid := PublicDomain
		if browser == BrowserProxy {
			valid = ProxyHost
		}
		if !valid(host) {
			payload := omitEmpty(map[string]string{"browser": browser, "host": host})
			if name, ported := strings.CutSuffix(host, ":443"); browser == BrowserProxy && ported && PublicDomain(name) {
				// The one fault is the default port written out.
				payload["port"] = "443"
			}
			return Head{}, refuse("access_domain_host_invalid", payload)
		}
	}
	switch {
	case browser == BrowserNone && publicURL != "":
		return Head{}, refuse("access_none_mismatch", map[string]string{"key": "CYFR_PUBLIC_URL", "value": publicURL})
	case browser != BrowserNone && publicURL != "https://"+host:
		return Head{}, refuse("access_public_url_mismatch", omitEmpty(map[string]string{"browser": browser, "expected": "https://" + host, "value": publicURL}))
	case browser != BrowserDomain && email != "":
		return Head{}, refuse("access_key_outside_browser", map[string]string{"key": "CADDY_ACME_EMAIL", "browser": browser, "needs": BrowserDomain})
	case browser != BrowserTailnet && nodeID != "":
		return Head{}, refuse("access_key_outside_browser", map[string]string{"key": "CYFR_TAILNET_NODE_ID", "browser": browser, "needs": BrowserTailnet})
	case browser != BrowserProxy && publish != "":
		return Head{}, refuse("access_key_outside_browser", map[string]string{"key": "CYFR_PROXY_PUBLISH", "browser": browser, "needs": BrowserProxy})
	}
	p, err := port(get, "CYFR_PORT", 4000)
	if err != nil {
		return Head{}, err
	}
	on := false
	switch v := get("CYFR_LINK"); v {
	case "", LinkOff:
	case LinkOn:
		on = true
	default:
		return Head{}, settingInvalid("CYFR_LINK", v)
	}
	if host == "" {
		host = "localhost"
	}
	if browser == BrowserProxy && publish == "" {
		publish = DefaultPublish
	}
	return Head{
		Browser: browser, Host: host, NodeID: nodeID, PublicURL: publicURL, Port: p,
		ACMEEmail: email, Publish: publish, Profiles: Profiles(browser, on),
	}, nil
}

// publishOf reads where the proxy listener is published, text: an IPv4
// loopback address and a port, apart from the loopback listener's own
// publication at 127.0.0.1 on port. IPv4 alone: the listener binds the
// container's IPv4 address, which Docker's IPv6 publication of [::1] does
// not reach.
func publishOf(text string, port int) (*Listener, error) {
	addr, portText, ok := strings.Cut(text, ":")
	if !ok || strings.Contains(addr, ":") || strings.Contains(addr, "%") || strings.Contains(portText, ":") {
		return nil, settingInvalid("CYFR_PROXY_PUBLISH", text)
	}
	n, err := strconv.Atoi(portText)
	if ip := ipLiteral(addr); err != nil || !digits.MatchString(portText) || n < 1 || n > 65535 || ip == nil || ip.To4() == nil || ip.To4()[0] != 127 {
		return nil, settingInvalid("CYFR_PROXY_PUBLISH", text)
	}
	if n == port && ipLiteral(addr).Equal(net.IPv4(127, 0, 0, 1)) {
		return nil, refuse("access_setting_invalid", map[string]string{"key": "CYFR_PROXY_PUBLISH", "value": text, "port": strconv.Itoa(port)})
	}
	return &Listener{addr, n}, nil
}

func omitEmpty(m map[string]string) map[string]string {
	for k, v := range m {
		if v == "" {
			delete(m, k)
		}
	}
	return m
}

func settingInvalid(key, value string) *Refusal {
	return refuse("access_setting_invalid", map[string]string{"key": key, "value": value})
}

func port(get func(string) string, key string, def int) (int, error) {
	text := get(key)
	if text == "" {
		return def, nil
	}
	if n, err := strconv.Atoi(text); err == nil && digits.MatchString(text) && n >= 1 && n <= 65535 {
		return n, nil
	}
	return 0, settingInvalid(key, text)
}

// proxyTrust is whether .env states a trust in a proxy's forwarded headers.
func proxyTrust(get func(string) string) (stated bool, err error) {
	if text := get("CYFR_TRUSTED_PROXY_CIDRS"); text != "" {
		listed := false
		for _, e := range strings.Split(text, ",") {
			if e = strings.TrimSpace(e); e == "" {
				continue
			}
			if !cidr(e) {
				return false, settingInvalid("CYFR_TRUSTED_PROXY_CIDRS", text)
			}
			listed = true
		}
		if !listed {
			return false, settingInvalid("CYFR_TRUSTED_PROXY_CIDRS", text)
		}
		return true, nil
	}
	text := get("CYFR_TRUSTED_PROXY_HOPS")
	if text == "" {
		return false, nil
	}
	if n, err := strconv.Atoi(text); err == nil && digits.MatchString(text) && n <= 16 {
		return true, nil
	}
	return false, settingInvalid("CYFR_TRUSTED_PROXY_HOPS", text)
}

var prefixDigits = regexp.MustCompile(`^[0-9]{1,3}$`)

func cidr(entry string) bool {
	addr, prefix, ranged := strings.Cut(entry, "/")
	if ipLiteral(addr) == nil || strings.Contains(prefix, "/") {
		return false
	}
	if !ranged {
		return true
	}
	limit := 32
	if strings.Contains(addr, ":") {
		limit = 128
	}
	n, err := strconv.Atoi(prefix)
	return err == nil && prefixDigits.MatchString(prefix) && n <= limit
}

// ipLiteral parses an IP literal strictly: dotted quads in full, no zone.
func ipLiteral(text string) net.IP {
	if strings.Contains(text, "%") {
		return nil
	}
	return net.ParseIP(text)
}
