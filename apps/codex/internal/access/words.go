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
// when a change is previewed. None names a compose term. Opens is who can open
// the page at its browser address, and who can sign in there. Private is the
// address the server's own machine reaches it at, which every server has;
// Browser is its browser address, "" with none, and said only when it has
// one, as Forward is said with proxy alone; Link is "on" or "off", the
// tunnel the devices a person approves reach the server through, and Relay the
// operator's own relay it goes through, "" on Tailscale's.
// CertificateEmail is the email a domain's certificates are asked for under,
// "" with none, and said only when there is one. Certificate is what a domain's public
// certificate needs of the ports, "" where the ports are the ones it is asked
// for by.
type Words struct {
	Who, Opens, Private, Browser, Link, Relay, CertificateEmail, Ports, Certificate, Forward string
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

// signsIn is who gets further than the page at a browser address.
const signsIn = "Only people who are let in can sign in."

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
			w.Who = "this computer, and the CYFR app of people who are let in"
		}
	case BrowserTailnet:
		w.Who = "your devices on Tailscale, and people you share this machine with"
		w.Opens = "Your devices on Tailscale, and people you share this machine with there, can open the page. " + signsIn
	case BrowserDomain:
		w.Who = "anyone on the internet, who still has to sign in"
		w.Opens = "Anyone can open the page. " + signsIn
		w = w.on(nil)
	case BrowserProxy:
		w.Who = "whoever your own proxy lets through, who still has to sign in"
		w.Opens = "Whoever your own proxy lets through can open the page. " + signsIn
		w.Forward = "http://" + h.Publish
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

// Sentences are the lines the words are printed as, in the order shown: each
// way to CYFR, whether it is on and whom it lets through, then its address on
// this computer, the certificate email when there is one, the ports, and with
// proxy where the person's proxy sends CYFR's requests.
func (w Words) Sentences() []string {
	app, browser := "The CYFR app, by a private link: "+w.Link+".", "A browser on other devices: off."
	if w.Link == LinkOn {
		app += " Only people who are let in get through."
		if w.Relay != "" {
			app += " It goes through your own relay, " + w.Relay + "."
		}
	}
	if w.Browser != "" {
		browser = "A browser, at " + w.Browser + ": on. " + w.Opens
	}
	lines := []string{app, browser}
	if w.Private != "" {
		lines = append(lines, "Address on this computer: "+w.Private)
	}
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

// settingForms is the form each setting a start reads strictly must take.
var settingForms = map[string]string{
	"CYFR_PORT":                "a port from 1 to 65535",
	"CYFR_TRUSTED_PROXY_HOPS":  hopsRule,
	"CYFR_TRUSTED_PROXY_CIDRS": "a trust CYFR holds to: it takes no addresses, and CYFR_TRUSTED_PROXY_HOPS=1 states the one it does, your own proxy alone",
	"CYFR_PROXY_PUBLISH":       "an IPv4 loopback address and a port, as 127.0.0.1:4001",
	"CYFR_LINK":                "on or off",
}

// Sentence is the sentence of a refusal of .env's settings (ReadHead), which
// cyfr up prints for an incoherent .env (contracts/vectors/access.json,
// heads). A code that is none reads as its code.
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
	case "access_missing":
		return "CYFR_BROWSER is not set in .env, so CYFR's first run is not finished. Nothing started. Run `cyfr up` to finish it."
	case "access_proxy_trust_missing":
		return "Your own proxy's forwarded headers are trusted only as you state, and .env states no trust: CYFR_TRUSTED_PROXY_HOPS is not set. Nothing was started or changed. Run `cyfr access browser proxy --domain <your domain> --proxy-hops 1`: CYFR believes your own proxy about who is calling, and no other."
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
	case "access_setting_invalid":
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
