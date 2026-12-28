// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"cmp"
	"net/netip"
	"strconv"
	"strings"
)

// Words are what a person reads for a head, each shown as before → after
// when a change is previewed. None names a compose term. Private is the
// address the server's own machine reaches it at, which every server has;
// Browser is its browser address, "" with none, and said only when it has
// one, as Forward is said with proxy alone; Link is "on" or "off", the
// link the CYFR app reaches the server through. CertificateEmail is the
// email a domain's certificates are asked for under, "" with none, and
// said only when there is one. Hosted is where a hosting
// machine's CYFRs are reached, with proxy and no browser address of the
// machine's own: each at its own address, "" otherwise. Certificate is what a
// domain's public certificate needs of the ports, "" where the ports are the
// ones it is asked for by.
type Words struct {
	Who, Private, Browser, Link, CertificateEmail, Ports, Certificate, Forward, Hosted string
}

// The settings that name the ports a domain is served on, on this machine.
const (
	HTTPPortVar  = "CYFR_HTTP_PORT"
	HTTPSPortVar = "CYFR_HTTPS_PORT"
)

// portOf is the port that value, a setting of one, names, alone or after an
// address of this machine as an address and its port are written together
// ([::1]:8080); "" where it names none.
func portOf(value string) string {
	port := value
	if i := strings.LastIndex(value, ":"); i >= 0 {
		if at, err := netip.ParseAddrPort(value); err != nil || at.Addr().Zone() != "" {
			return ""
		}
		port = value[i+1:]
	}
	if n, err := strconv.ParseUint(port, 10, 16); err != nil || n == 0 || strconv.FormatUint(n, 10) != port {
		return ""
	}
	return port
}

// DomainPorts are the ports of this machine that Caddy serves a domain on, as
// .env's values name them: 80 and 443 where they name none. One that is no port
// is said by its setting's name alone, and starts nothing (checkSettings). .env
// alone names them (environFiltered).
func DomainPorts(values map[string]string) (http, https string) {
	port := func(name, usual string) string {
		value := strings.TrimSpace(values[name])
		if value == "" {
			return usual
		}
		return cmp.Or(portOf(value), "("+name+" is no port)")
	}
	return port(HTTPPortVar, "80"), port(HTTPSPortVar, "443")
}

// on is w for a domain served on the ports .env's values name (DomainPorts).
func (w Words) on(values map[string]string) Words {
	http, https := DomainPorts(values)
	w.Ports = http + " and " + https
	if http != "80" || https != "443" {
		w.Certificate = "A public certificate is issued only where ports 80 and 443 of the domain's address reach ports " + w.Ports + " of this machine."
	}
	return w
}

// Describe is the words a head reads as, on a server whose private
// address is private.
func Describe(h Head, private string) Words {
	w := Words{Private: private, Browser: h.PublicURL, Link: LinkOff, Ports: "none"}
	if h.Link() {
		w.Link = LinkOn
	}
	switch h.Browser {
	case BrowserNone:
		w.Who = "only this computer"
		if h.Link() {
			w.Who = "this computer, and the CYFR app on the devices you approve"
		}
	case BrowserTailnet:
		w.Who = "your devices on Tailscale, and people you share this machine with"
	case BrowserDomain:
		w.Who = "anyone on the internet, who still has to sign in"
		w = w.on(nil)
	case BrowserProxy:
		w.Who = "whoever your own proxy lets through, who still has to sign in"
		w.Forward = "http://" + h.Publish
		if h.PublicURL == "" {
			w.Hosted = "each CYFR's own address"
		}
	}
	if h.ACMEEmail != "" {
		w.CertificateEmail = h.ACMEEmail
	}
	return w
}

// Shared is the address the server gives out: its browser address when it
// has one, otherwise its private address.
func (w Words) Shared() string {
	if w.Browser != "" {
		return w.Browser
	}
	return w.Private
}

// Sentences are the lines the words are printed as, in the order shown:
// who reaches CYFR, its address on this computer when it has one (a
// hosting machine has none of its own), its browser address when it has
// one (on a hosting machine each CYFR's own), whether its link is on, the
// certificate email when there is one, the ports, and with proxy where the
// person's proxy sends CYFR's requests.
func (w Words) Sentences() []string {
	lines := []string{"Who can reach CYFR: " + w.Who}
	if w.Private != "" {
		lines = append(lines, "Address on this computer: "+w.Private)
	}
	if w.Browser != "" {
		lines = append(lines, "Browser address: "+w.Browser)
	}
	if w.Hosted != "" {
		lines = append(lines, "Browser address: "+w.Hosted)
	}
	lines = append(lines, "Link for the CYFR app: "+w.Link)
	if w.CertificateEmail != "" {
		lines = append(lines, "Certificate email: "+w.CertificateEmail)
	}
	lines = append(lines, "Ports opened on this machine: "+w.Ports)
	if w.Certificate != "" {
		lines = append(lines, w.Certificate)
	}
	if w.Forward != "" {
		lines = append(lines, "Your proxy sends CYFR's requests to: "+w.Forward)
	}
	return lines
}

// settingForms is the form each setting a boot reads strictly must take.
var settingForms = map[string]string{
	"CYFR_PORT":                   "a port from 1 to 65535",
	"CYFR_PROXY_PORT":             "a port from 1 to 65535",
	"CYFR_BIND_ADDRESS":           "an IPv4 or IPv6 address",
	"CYFR_PROXY_BIND_ADDRESS":     "an IPv4 or IPv6 address",
	"CYFR_LOCAL_INGRESS_ASSERTED": "true, the one value the compose file asserts",
	"CYFR_TRUSTED_PROXY_HOPS":     "a whole number of proxy hops from 0 to 16",
	"CYFR_TRUSTED_PROXY_CIDRS":    "a comma-separated list of IP addresses and CIDRs",
	"CYFR_PROXY_PUBLISH":          "an IPv4 loopback address and a port, as 127.0.0.1:4001",
	"CYFR_LINK":                   "on or off",
	"CYFR_LINK_SOCKET":            "a clean absolute path of at most 107 bytes",
}

// Sentence is a boot refusal's sentence, word for word the release's
// (Prima.Refusal), which cyfr up prints for an incoherent .env. A code
// that is not a boot refusal reads as its code.
func (r *Refusal) Sentence() string {
	p := r.Payload
	tailnet := func(what string) string {
		return "CYFR_BROWSER is `tailnet`, but " + what + ". Run `cyfr access browser tailnet`, which reads both from Tailscale."
	}
	hostIs := func(fallback string) string {
		if host, ok := p["host"]; ok {
			return "CYFR_HOST `" + host + "` is not"
		}
		return fallback
	}
	switch r.Code {
	case "access_source_conflict":
		there := "blank"
		if p["process_value"] != "" {
			there = "`" + p["process_value"] + "`"
		}
		return "`" + p["key"] + "` is `" + p["file_value"] + "` in .env and " + there + " in this process's environment; CYFR is reached one way. Remove one of them."
	case "access_assertion_from_file":
		return "CYFR_LOCAL_INGRESS_ASSERTED is the compose file's assertion and cannot come from .env. Remove it from .env."
	case "access_missing":
		return "CYFR_BROWSER is not set in .env, so CYFR's first run is not finished. Nothing started. Run `cyfr up` to finish it."
	case "access_proxy_trust_missing":
		return "Your own proxy's forwarded headers are trusted only as you state, and .env states no trust: neither CYFR_TRUSTED_PROXY_HOPS nor CYFR_TRUSTED_PROXY_CIDRS is set. Nothing was started or changed. Run `cyfr access browser proxy --domain <your domain> --proxy-hops 1`, with the number of proxies in front of CYFR (1 for your proxy alone), or give `--proxy-cidrs` the addresses your proxy connects from."
	case "access_unknown_browser":
		return "CYFR_BROWSER is `" + p["value"] + "`; it must be `none`, `tailnet`, `domain` or `proxy`. Run `cyfr access browser <kind>` to set it with the address it implies."
	case "access_none_mismatch":
		return "CYFR_BROWSER is `none`, which serves this computer alone at its private address, but " + p["key"] + " is `" + p["value"] + "`. Run `cyfr access browser none` to write the matching settings, or `cyfr access browser tailnet|domain|proxy` to reach it from other devices."
	case "access_tailnet_host_invalid":
		return tailnet(hostIs("CYFR_HOST is not set to") + " a tailnet machine name (<machine>.<tailnet>.ts.net)")
	case "access_tailnet_node_invalid":
		if value, ok := p["value"]; ok {
			return tailnet("CYFR_TAILNET_NODE_ID `" + value + "` is malformed")
		}
		return tailnet("CYFR_TAILNET_NODE_ID is missing")
	case "access_domain_host_invalid":
		if p["port"] == "443" {
			name := strings.TrimSuffix(p["host"], ":443")
			return "CYFR_BROWSER is `proxy`, but CYFR_HOST `" + p["host"] + "` writes out port 443, which a browser leaves out of the address, so no page's origin would match it. Run `cyfr access browser proxy --domain " + name + "`, which writes CYFR_HOST without the port."
		}
		return "CYFR_BROWSER is `" + p["browser"] + "`, but " + hostIs("CYFR_HOST is not set to") + " a public domain name (not localhost, an IP address or a ts.net name). Run `cyfr access browser " + p["browser"] + " --domain <your domain>`."
	case "access_public_url_mismatch":
		now := "it is not set"
		if value, ok := p["value"]; ok {
			now = "it is `" + value + "`"
		}
		return "CYFR_PUBLIC_URL must be exactly " + p["expected"] + " when CYFR_BROWSER is `" + p["browser"] + "`; " + now + ". Run `cyfr access browser " + p["browser"] + "` to rewrite both."
	case "access_key_outside_browser":
		return "`" + p["key"] + "` is set, but only `" + p["needs"] + "` uses it (CYFR_BROWSER is `" + p["browser"] + "`). Remove it, or run `cyfr access browser " + p["needs"] + "`."
	case "access_bind_not_loopback":
		return "CYFR_BIND_ADDRESS `" + p["address"] + "` is not a loopback address, so other machines could reach CYFR's loopback listener. Bind 127.0.0.1 or ::1; to reach CYFR from other devices, give it a browser address with `cyfr access browser`."
	case "access_setting_invalid":
		if _, ok := p["bind"]; ok {
			return "`CYFR_PROXY_PORT` is `" + p["value"] + "` on `" + p["address"] + "`, and the loopback listener takes CYFR_PORT `" + p["port"] + "` on `" + p["bind"] + "`: the proxy listener's port must differ from the loopback listener's on the same address. Nothing started. Set CYFR_PROXY_PORT to another port."
		}
		if _, ok := p["port"]; ok {
			return "`CYFR_PROXY_PUBLISH` is `" + p["value"] + "`, where the loopback listener is published already (127.0.0.1 on CYFR_PORT `" + p["port"] + "`). Nothing started. Publish the proxy listener at another port."
		}
		if _, ok := p["value"]; !ok {
			return "`" + p["key"] + "` is not valid UTF-8 text. Nothing started. Correct it, or remove it."
		}
		return "`" + p["key"] + "` is `" + p["value"] + "`, which is not " + settingForms[p["key"]] + ". Nothing started. Correct it, or remove it to take the default."
	}
	return r.Code
}
