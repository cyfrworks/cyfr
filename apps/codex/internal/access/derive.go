// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"cmp"
	"net"
	"path"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/cyfr/codex/internal/link"
)

// Target is the browser address a person asks for, with proxy the trust
// in its forwarded headers they state with it (Hops or CIDRs, as
// CYFR_TRUSTED_PROXY_HOPS and CYFR_TRUSTED_PROXY_CIDRS read them, CIDRs
// over hops as the boot reads both), and the link: "on" or "off", or ""
// to keep the one the current settings hold.
type Target struct {
	Browser, Domain, ACMEEmail, Publish string
	Hops, CIDRs                         string
	Link                                string
}

// Current is what the head keeps from .env whatever the kind: the
// loopback listener's port, where the proxy listener is published when
// .env has proxy, whether .env states whose forwarded headers the proxy
// listener trusts, read by the boot's rule (TrustErr is the boot's
// refusal of a stated trust no rule reads), whether the link is on, and
// whether this is a hosting machine (CYFR_ENTERPRISE=on,
// release.Enterprise), whose proxy needs no domain.
type Current struct {
	Port       int
	Publish    string
	Trusted    bool
	TrustErr   error
	Link       bool
	Enterprise bool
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
	{"--proxy-cidrs", []string{BrowserProxy}, func(t Target) string { return strings.TrimSpace(t.CIDRs) }},
}

// commandOnly are the options the command takes and a page does not ask
// for: the app's Ways in states no trust.
var commandOnly = []string{"--proxy-hops", "--proxy-cidrs"}

// Options are the options of a target kind takes, by their names without
// the dashes ("domain", "acme-email", "publish"), in optionKinds' order:
// what a page asks for beside the kind.
func Options(kind string) []string {
	var takes []string
	for _, o := range optionKinds {
		if slices.Contains(o.kinds, kind) && !slices.Contains(commandOnly, o.option) {
			takes = append(takes, strings.TrimPrefix(o.option, "--"))
		}
	}
	return takes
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
// Proxy with no domain is a hosting machine's alone: its head has host
// localhost and no browser address of the machine's own, each request's
// host choosing among its CYFRs; an ordinary machine refuses it.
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
	stated := strings.TrimSpace(t.Hops) != "" || strings.TrimSpace(t.CIDRs) != ""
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
		if domain == "" && t.Browser == BrowserProxy && cur.Enterprise {
			// A hosting machine's proxy: no browser address of its own.
			h.Host = "localhost"
			break
		}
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
		trust, err := statedTrust(t)
		if err == nil {
			err = checkTrust(trust)
		}
		if err != nil {
			return Derivation{}, err
		}
		d.Trust = trust
		for _, key := range trustKeys {
			if v := trust[key]; v != "" {
				d.Assignments[key] = v
			} else {
				d.Removals = append(d.Removals, key)
			}
		}
	}
	return d, nil
}

const (
	hopsRule  = "the number of proxies in front of CYFR, a whole number from 0 to 16 (1 for your proxy alone)"
	cidrsRule = "a comma-separated list of the IP addresses and CIDRs your proxy connects to CYFR from"
)

// statedTrust is the trust a target states, as .env would hold it: its
// CIDRs when it gives them, else its hops, read by the boot's rules
// (proxyTrust); the other key removed.
func statedTrust(t Target) (map[string]string, error) {
	get := func(key string) string {
		return map[string]string{"CYFR_TRUSTED_PROXY_CIDRS": strings.TrimSpace(t.CIDRs), "CYFR_TRUSTED_PROXY_HOPS": strings.TrimSpace(t.Hops)}[key]
	}
	trust, err := proxyTrust(get)
	switch {
	case err != nil && get("CYFR_TRUSTED_PROXY_CIDRS") != "":
		return nil, invalid(t.CIDRs, "proxy_cidrs", cidrsRule)
	case err != nil:
		return nil, invalid(t.Hops, "proxy_hops", hopsRule)
	case trust.Kind == "cidrs":
		return map[string]string{"CYFR_TRUSTED_PROXY_CIDRS": strings.Join(trust.CIDRs, ","), "CYFR_TRUSTED_PROXY_HOPS": ""}, nil
	}
	return map[string]string{"CYFR_TRUSTED_PROXY_CIDRS": "", "CYFR_TRUSTED_PROXY_HOPS": strconv.Itoa(trust.Hops)}, nil
}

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

// BootInput is what a boot read: the names and values .env assigns, nil
// when no .env was read itself; the environment merged over it; and
// whether this is a release, where an unset kind is refused, or a dev or
// test run, where it is none.
type BootInput struct {
	File    map[string]string
	Process map[string]string
	Release bool
}

// Listener is an address and a port a listener binds.
type Listener struct {
	Address string
	Port    int
}

// Trust is whose forwarded headers the proxy listener trusts: none, the
// listed addresses and CIDRs, or a count of hops.
type Trust struct {
	Kind  string // "none", "cidrs" or "hops"
	CIDRs []string
	Hops  int
}

// The link's two settings (CYFR_LINK), and the tunnel listener's socket
// when the compose file names none (CYFR_LINK_SOCKET). A socket's address
// holds at most socketMax bytes of path before its terminating NUL.
const (
	LinkOn        = "on"
	LinkOff       = "off"
	DefaultSocket = "/run/cyfr-link/endpoint.sock"
	socketMax     = 107
)

// Boot is a coherent deployment's browser address and link, as the
// release resolves them.
type Boot struct {
	Head     Head
	Exposure string // "public" for domain and proxy, "private" otherwise
	// BrowserAddress is the browser address, CYFR_PUBLIC_URL, "" with
	// none. The private address every server has is ResolveLink's.
	BrowserAddress string
	Loopback       Listener
	Proxy          *Listener // nil with none, which has no proxy listener
	// Published is where the proxy listener is published on this
	// machine's loopback: with proxy alone, nil otherwise.
	Published *Listener
	Trust     Trust
	HSTS      string // "none", "endpoint_on_proxy" or "caddy"
	Assertion string // "absent" or "process"
	// Tunnel is the tunnel listener's socket while the link is on, ""
	// while it is off.
	Tunnel string
}

// accessKeys are every name the boot reads but the compose file's
// assertion, in byte order: the order a source conflict is looked for.
var accessKeys = []string{
	"CADDY_ACME_EMAIL", "CYFR_BIND_ADDRESS", "CYFR_BROWSER", "CYFR_HOST",
	"CYFR_LINK", "CYFR_LINK_SOCKET", "CYFR_PORT", "CYFR_PROXY_BIND_ADDRESS", "CYFR_PROXY_PORT", "CYFR_PROXY_PUBLISH", "CYFR_PUBLIC_URL",
	"CYFR_TAILNET_NODE_ID", "CYFR_TRUSTED_PROXY_CIDRS", "CYFR_TRUSTED_PROXY_HOPS",
}

const assertionKey = "CYFR_LOCAL_INGRESS_ASSERTED"

// readKeys are every name the boot reads, in byte order.
var readKeys = func() []string {
	keys := append([]string{assertionKey}, accessKeys...)
	slices.Sort(keys)
	return keys
}()

// ResolveBoot answers what Cyfr.RuntimeConfig.resolve_access/1 answers for
// the same input, a refusal by the same code and payload: the first in
// the order that function documents.
func ResolveBoot(in BootInput) (Boot, error) {
	get := func(key string) string { return strings.TrimSpace(in.Process[key]) }

	// A value no rule can read is refused before any rule reads it, by
	// its name alone.
	for _, key := range readKeys {
		if !utf8.ValidString(in.File[key]) || !utf8.ValidString(in.Process[key]) {
			return Boot{}, refuse("access_setting_invalid", map[string]string{"key": key})
		}
	}
	for _, key := range accessKeys {
		if file := strings.TrimSpace(in.File[key]); file != "" && file != get(key) {
			return Boot{}, refuse("access_source_conflict", map[string]string{"key": key, "file_value": file, "process_value": get(key)})
		}
	}
	if _, ok := in.File[assertionKey]; ok {
		return Boot{}, refuse("access_assertion_from_file", nil)
	}

	browser := get("CYFR_BROWSER")
	switch {
	case browser == "" && in.Release:
		return Boot{}, refuse("access_missing", nil)
	case browser == "":
		browser = BrowserNone
	case !slices.Contains(Browsers, browser):
		return Boot{}, refuse("access_unknown_browser", map[string]string{"value": browser})
	}

	h, err := bootHead(browser, get)
	if err != nil {
		return Boot{}, err
	}

	bind, err := address(get, "CYFR_BIND_ADDRESS")
	if err != nil {
		return Boot{}, err
	}
	assertion := "absent"
	switch v := get(assertionKey); v {
	case "":
	case "true":
		assertion = "process"
	default:
		return Boot{}, settingInvalid(assertionKey, v)
	}
	proxyBind, err := address(get, "CYFR_PROXY_BIND_ADDRESS")
	if err != nil {
		return Boot{}, err
	}
	proxyPort, err := port(get, "CYFR_PROXY_PORT", 4001)
	if err != nil {
		return Boot{}, err
	}
	trust, err := proxyTrust(get)
	if err != nil {
		return Boot{}, err
	}
	var published *Listener
	if browser == BrowserProxy {
		if published, err = publishOf(h.Publish, h.Port); err != nil {
			return Boot{}, err
		}
		if trust.Kind == "" {
			return Boot{}, refuse("access_proxy_trust_missing", nil)
		}
	}
	if trust.Kind == "" {
		trust = Trust{Kind: "hops", Hops: defaultHops}
	}
	if browser != BrowserNone && proxyPort == h.Port && overlapping(bind, proxyBind) {
		return Boot{}, refuse("access_setting_invalid", map[string]string{
			"key": "CYFR_PROXY_PORT", "value": strconv.Itoa(proxyPort), "address": proxyBind,
			"bind": bind, "port": strconv.Itoa(h.Port),
		})
	}
	tunnel := ""
	if h.Link() {
		tunnel = cmp.Or(get("CYFR_LINK_SOCKET"), DefaultSocket)
		if !strings.HasPrefix(tunnel, "/") || path.Clean(tunnel) != tunnel || len(tunnel) > socketMax {
			return Boot{}, settingInvalid("CYFR_LINK_SOCKET", tunnel)
		}
	}
	if assertion == "absent" && !loopback(bind) {
		return Boot{}, refuse("access_bind_not_loopback", map[string]string{"address": bind})
	}

	b := Boot{
		Head:           h,
		Exposure:       exposure(browser),
		BrowserAddress: h.PublicURL,
		Loopback:       Listener{bind, h.Port},
		Published:      published,
		Trust:          Trust{Kind: "none"},
		HSTS:           map[string]string{BrowserNone: "none", BrowserTailnet: "endpoint_on_proxy", BrowserDomain: "caddy", BrowserProxy: "endpoint_on_proxy"}[browser],
		Assertion:      assertion,
		Tunnel:         tunnel,
	}
	if browser != BrowserNone {
		b.Proxy = &Listener{proxyBind, proxyPort}
		b.Trust = trust
	}
	return b, nil
}

// ResolveLink answers what Cyfr.RuntimeConfig.resolve_link/3 answers for
// CYFR_LINK_PUBLIC's text and the server's port, which the boot asks once
// its access settings are coherent: the server's private address, or the
// refusal of a boot whose tunnel key is missing (access_link_missing) or
// is not a public key (access_link_invalid).
func ResolveLink(text string, port int) (string, error) {
	public, err := linkOf(text)
	if err != nil {
		return "", err
	}
	return public.Address(port), nil
}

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

// bootHead is the head the kind's settings make, once each is the one
// the kind allows, checked in order: the host, the node id, the URL, the
// keys outside the kind, the port, the link (unset is off).
func bootHead(browser string, get func(string) string) (Head, error) {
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
		if !valid(host) && !addressless(browser, host, publicURL) {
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
	case browser != BrowserNone && !addressless(browser, host, publicURL) && publicURL != "https://"+host:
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

// addressless reports whether the settings are proxy with no browser
// address of the machine's own: CYFR_HOST localhost and no
// CYFR_PUBLIC_URL, the head a hosting machine's derivation writes. Both
// releases boot it; the ordinary CYFR's description refuses it, as the
// engine's head read does on an ordinary machine (headOf).
func addressless(browser, host, publicURL string) bool {
	return browser == BrowserProxy && host == "localhost" && publicURL == ""
}

// exposure is how far a kind reaches: public for a domain, whether
// through Caddy or the person's own proxy, private otherwise.
func exposure(browser string) string {
	if browser == BrowserDomain || browser == BrowserProxy {
		return "public"
	}
	return "private"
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

func address(get func(string) string, key string) (string, error) {
	text := get(key)
	if text == "" {
		text = "127.0.0.1"
	}
	if ipLiteral(text) == nil {
		return "", settingInvalid(key, text)
	}
	return text, nil
}

// defaultHops is the proxy hops trusted when no trust is stated, by every
// kind but proxy.
const defaultHops = 1

// proxyTrust is the trust .env and the environment state, its Kind ""
// when they state none.
func proxyTrust(get func(string) string) (Trust, error) {
	if text := get("CYFR_TRUSTED_PROXY_CIDRS"); text != "" {
		var entries []string
		for _, e := range strings.Split(text, ",") {
			if e = strings.TrimSpace(e); e != "" {
				entries = append(entries, e)
			}
		}
		if len(entries) == 0 || slices.ContainsFunc(entries, func(e string) bool { return !cidr(e) }) {
			return Trust{}, settingInvalid("CYFR_TRUSTED_PROXY_CIDRS", text)
		}
		return Trust{Kind: "cidrs", CIDRs: entries}, nil
	}
	text := get("CYFR_TRUSTED_PROXY_HOPS")
	if text == "" {
		// Unstated: proxy refuses it, every other kind takes the default.
		return Trust{}, nil
	}
	if n, err := strconv.Atoi(text); err == nil && digits.MatchString(text) && n <= 16 {
		return Trust{Kind: "hops", Hops: n}, nil
	}
	return Trust{}, settingInvalid("CYFR_TRUSTED_PROXY_HOPS", text)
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

// overlapping reports whether two listeners' addresses take a port the
// other takes too: the same address (an IPv4-mapped IPv6 address is the
// IPv4 address it maps), or an unspecified one that takes it as well
// (0.0.0.0 every IPv4 address, :: every address).
func overlapping(a, b string) bool {
	ia, ib := ipLiteral(a), ipLiteral(b)
	v4 := func(ip net.IP) bool { return ip.To4() != nil }
	switch {
	case ia.Equal(ib):
		return true
	case !v4(ia) && ia.IsUnspecified(), !v4(ib) && ib.IsUnspecified():
		return true
	case v4(ia) && v4(ib):
		return ia.IsUnspecified() || ib.IsUnspecified()
	}
	return false
}

// loopback reports whether text is an IPv4 loopback address or ::1, the
// addresses only this machine reaches.
func loopback(text string) bool {
	ip := ipLiteral(text)
	if ip == nil {
		return false
	}
	if strings.Contains(text, ":") {
		return ip.Equal(net.IPv6loopback)
	}
	return ip.To4()[0] == 127
}
