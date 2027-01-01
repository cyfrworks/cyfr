// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"cmp"
	"context"
	"crypto/tls"
	"crypto/x509/pkix"
	"encoding/asn1"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/coder/websocket"
	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/loginpage"
)

// errWayInterrupted is the question of how CYFR is reached interrupted,
// before anything was changed.
var errWayInterrupted = errors.New("Interrupted. How CYFR is reached was not changed.")

// The answers to the question of how CYFR is reached from other devices
// (askWay), each the whole of it: what is on once it is made.
const (
	byLink = iota + 1
	byTailnet
	byDomain
	byProxy
	notAtAll
)

// waysAsked is that question, as the first start of a CYFR (askFirstWay) and
// `cyfr access` (runAccessAsk) ask it.
const waysAsked = `How do you want to reach this CYFR from other devices?
  1. With the CYFR app, by a private link. Nothing to set up, and no Tailscale account needed. ` + throughTailscale + `
  2. The private link, and a browser on your own devices that are on Tailscale
  3. The private link, and any browser, at your own domain
  4. The private link, and a browser through a proxy that you already run
  5. Only on this computer
`

// ways is waysAsked for the CYFR in the working directory: where it has a relay
// of its operator's own, the private link goes through that.
func ways() string {
	values, _ := access.ReadEnvValues(".env")
	relay, ok := link.ParseRelay(strings.TrimSpace(values[link.RelayVar]))
	if !ok {
		return waysAsked
	}
	return strings.Replace(waysAsked, throughTailscale, "It goes through your own relay, "+relay.Name()+".", 1)
}

// throughTailscale is what waysAsked says of Tailscale's relays.
const throughTailscale = "It goes through Tailscale's relays, which see who connects and from where, but never what."

// askWay asks for one of the answers of waysAsked, asked already, until it is
// given one: def for Enter, and 0 for none, as where the input ends or where
// def is none.
func askWay(ctx context.Context, in *bufio.Reader, out io.Writer, question, def string) (int, error) {
	for {
		a, err := ask(ctx, in, out, question, def)
		if err != nil {
			return 0, interruption{errWayInterrupted}
		}
		if a == "" {
			return 0, nil
		}
		if n, err := strconv.Atoi(a); err == nil && n >= byLink && n <= notAtAll {
			return n, nil
		}
		fmt.Fprintf(out, "Type a number from %d to %d.\n", byLink, notAtAll)
	}
}

// makeWay has the CYFR in the working directory, at the head was, be reached
// the way chosen: the change `cyfr access browser` makes, with the private link
// beside it. A domain or a proxy's address is asked for, the one it has offered
// again; with none given nothing is changed.
func makeWay(ctx context.Context, in *bufio.Reader, out io.Writer, chosen int, was access.Head, o accessOptions) error {
	kind, question, valid := access.BrowserNone, "", access.PublicDomain
	o.link = access.LinkOn
	switch chosen {
	case byTailnet:
		kind = access.BrowserTailnet
	case byDomain:
		http, https := domainPorts()
		fmt.Fprintf(out, "CYFR serves the domain on ports %s and %s of this machine. The domain's DNS has to name this machine.\n", http, https)
		kind, question = access.BrowserDomain, "Your domain, such as cyfr.example.com"
	case byProxy:
		kind, question, valid = access.BrowserProxy, "The address as your browser shows it, such as cyfr.example.com or cyfr.example.com:8443", access.ProxyHost
		o.proxyHops = "1"
	case notAtAll:
		o.link = access.LinkOff
	}
	if question != "" {
		had := ""
		if was.Browser == kind {
			had = was.Host
		}
		domain, err := askDomain(ctx, in, out, question, had, valid)
		if err != nil || domain == "" {
			return err
		}
		o.domain = domain
		if domain == had {
			o.acmeEmail = was.ACMEEmail
		}
	}
	return runAccess(ctx, kind, o, false, out)
}

// askFirstWay asks, before the CYFR in the working directory starts for the
// first time, how it is to be reached from other devices, and writes the answer
// to .env, so that it starts that way: Enter is the private link. It asks at a
// terminal alone, and nothing where a way is on already: what is on is never
// changed here, and with no terminal the link, which speaks to somebody else's
// servers, stays off. A way that did not come to be is said, and it asks again.
func askFirstWay(ctx context.Context, out io.Writer, pull bool) error {
	if !askTerminal() || !neverBooted() || !access.HasComposeFile(".") {
		return nil
	}
	e, err := openEngine(".")
	if err != nil {
		return engineFailure(err)
	}
	was, err := e.Head()
	if err != nil || was.Link() || was.Browser != access.BrowserNone {
		// Why .env says no way at all is the start's to say.
		return nil
	}
	in := bufio.NewReader(askInput)
	fmt.Fprint(out, ways())
	for {
		chosen, err := askWay(ctx, in, out, "Choose", strconv.Itoa(byLink))
		if err != nil {
			return firstRunInterrupted()
		}
		if chosen == 0 || chosen == notAtAll {
			return nil
		}
		if err := makeWay(ctx, in, out, chosen, was, accessOptions{pull: pull, again: "cyfr up", first: &was}); err != nil {
			if ctx.Err() != nil {
				return firstRunInterrupted()
			}
			fmt.Fprintln(out, err)
		}
		if stillUnchosen(e, was) != nil {
			return nil
		}
		fmt.Fprintf(out, "CYFR is still reached from this computer only. Choose again, or %d to keep it that way.\n", notAtAll)
	}
}

// stillUnchosen refuses the answer to the question of a first start
// (askFirstWay), asked while CYFR was at the head was, where CYFR has started
// since or is reached another way: another terminal chose, and that stays.
func stillUnchosen(e stackEngine, was access.Head) error {
	now, err := e.Head()
	if err != nil {
		return engineFailure(err)
	}
	if !neverBooted() || now.Digest() != was.Digest() {
		return errors.New("How CYFR is reached was chosen elsewhere while this question was open, and it stays that way. `cyfr access` changes it.")
	}
	return nil
}

// askDomain asks for the domain of a browser address until valid takes
// it, a whole address pasted from a browser read as its domain; Enter is had,
// the one CYFR has; "", with nothing changed, for none.
func askDomain(ctx context.Context, in *bufio.Reader, out io.Writer, question, had string, valid func(string) bool) (string, error) {
	for {
		a, err := ask(ctx, in, out, question, had)
		if err != nil {
			return "", interruption{errWayInterrupted}
		}
		if a == "" {
			fmt.Fprintln(out, "Nothing changed.")
			return "", nil
		}
		domain := strings.TrimSuffix(strings.TrimPrefix(strings.ToLower(a), "https://"), "/")
		if valid(domain) {
			return domain, nil
		}
		fmt.Fprintf(out, "CYFR cannot be reached at %s: it is not a public domain name.\n", a)
	}
}

// domainPorts are the ports of this machine a domain of the CYFR in the
// working directory is served on, as .env names them (access.DomainPorts).
func domainPorts() (http, https string) {
	values, _ := access.ReadEnvValues(".env")
	return access.DomainPorts(values)
}

// takenPorts says which of the ports a domain is served on (domainPorts)
// another program than CYFR's own Caddy answers at on this machine; ""
// for none. A program on an outside address alone is not seen: the start
// then fails in Docker's words, and the change is rolled back.
func takenPorts(ctx context.Context) string {
	var taken []string
	http, https := domainPorts()
	for _, port := range []string{http, https} {
		if n, err := strconv.Atoi(port); err == nil && machine.portTaken(n) {
			taken = append(taken, port)
		}
	}
	if len(taken) == 0 {
		return ""
	}
	if e, err := openEngine("."); err == nil {
		st, err := e.Status(ctx)
		if err == nil && slices.ContainsFunc(st.Containers, func(c access.Container) bool { return c.Service == "caddy" && c.Running() }) {
			return ""
		}
	}
	return plural(taken, "Port ", "Ports ") + joinNames(taken) + plural(taken, " is", " are")
}

// offerProxy is a change to the domain o names while another program holds
// its ports (takenPorts): it asks whether that program is a proxy of the
// person's, and then makes the change to that proxy instead.
func offerProxy(ctx context.Context, in *bufio.Reader, out io.Writer, o accessOptions) error {
	a, err := ask(ctx, in, out, "Is it a proxy of yours, such as nginx, that can serve "+o.domain+"? (yes/no)", "no")
	if err != nil {
		return interruption{errWayInterrupted}
	}
	if a = strings.ToLower(a); a != "yes" && a != "y" {
		http, https := domainPorts()
		fmt.Fprintf(out, "Nothing changed. Free ports %s and %s, then run `%s` again.\n", http, https, o.again)
		return nil
	}
	return runAccess(ctx, access.BrowserProxy, accessOptions{domain: o.domain, proxyHops: "1", link: o.link, pull: o.pull, again: o.again, first: o.first}, false, out)
}

// nginxSiteFile is where a proxy's change leaves nginx's site for CYFR, in
// CYFR's folder, beginning with nginxSiteNote.
const (
	nginxSiteFile = "nginx-site.conf"
	nginxSiteNote = "# CYFR's site for nginx. `cyfr access browser proxy` writes this file again, so\n# copy it into nginx's own folder rather than change or link it here.\n\n"
)

// nginxSiteTemplate is nginx's site for CYFR; README.md shows it filled in
// for cyfr.example.com:8443.
const nginxSiteTemplate = `map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}

server {
    listen @PORT@ ssl;
    server_name @NAME@;
    ssl_certificate     /etc/ssl/certs/@NAME@.pem;
    ssl_certificate_key /etc/ssl/private/@NAME@.key;

    location / {
        proxy_pass http://@PUBLISH@;
        proxy_http_version 1.1;
        proxy_set_header Host $http_host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
        proxy_buffer_size 32k;
        proxy_buffers 8 32k;
        proxy_busy_buffers_size 64k;
    }
}
`

// nginxSite is nginx's site for the CYFR at the proxy head h.
func nginxSite(h access.Head) string {
	name, port, _ := strings.Cut(h.Host, ":")
	return strings.NewReplacer("@NAME@", name, "@PORT@", cmp.Or(port, "443"), "@PUBLISH@", h.Publish).Replace(nginxSiteTemplate)
}

// The lines of nginx's site that say which CYFR it serves, a person's own
// writing of them too.
var (
	siteListens = regexp.MustCompile(`(?m)^\s*listen\s+(?:\S*:)?(\d+)\b`)
	siteNames   = regexp.MustCompile(`(?m)^\s*server_name\s+([^\s;]+)`)
	sitePasses  = regexp.MustCompile(`(?m)^\s*proxy_pass\s+http://([^\s;/]+)`)
)

// readSite reads the file held, a site in CYFR's folder: serves is the site as
// cyfr writes it for the CYFR that one is for, and isOwn whether it is that very
// one, with nothing in it a person changed.
func readSite(held string) (serves string, isOwn bool) {
	said := func(line *regexp.Regexp) string {
		if found := line.FindStringSubmatch(held); found != nil {
			return found[1]
		}
		return ""
	}
	h := access.Head{Host: said(siteNames), Publish: said(sitePasses)}
	if port := said(siteListens); port != "443" {
		h.Host += ":" + port
	}
	serves = nginxSite(h)
	return serves, held == nginxSiteNote+serves
}

// settleSite has nginx's site in CYFR's folder, the working directory, be for
// the CYFR at head h, under the lock of what brought CYFR there: a change, one
// that is finished later, or a restore. What cyfr wrote there, for whichever
// address, it writes anew, or removes where no proxy serves CYFR. What the
// person changed is theirs and stays. The site is printed, unless the one there
// is for h and nobody asked. Of nginx nothing is changed.
func settleSite(out io.Writer, h access.Head, asked bool) {
	held, err := folderFile{name: nginxSiteFile}.read()
	serves, isOwn := readSite(string(held.data))
	isOwn = isOwn && err == nil
	if h.Browser != access.BrowserProxy {
		if !held.gone {
			dropNginxSite(out, held, isOwn)
		}
		return
	}
	site := nginxSite(h)
	if err == nil && !held.gone && serves == site && !asked {
		return
	}
	fmt.Fprintf(out, "\nYour proxy must serve %s and forward to %s.\n", h.PublicURL, h.Publish)
	fmt.Fprintln(out, "It must pass on Host, X-Forwarded-For, X-Forwarded-Proto and the WebSocket upgrade. Without the Host that the browser asked for, or without X-Forwarded-Proto, CYFR refuses everyone who comes through it. README.md has the lines for HAProxy, under \"Your own proxy\".")
	fmt.Fprintf(out, "\nIf your proxy is nginx, this site serves CYFR. Put the paths of your own certificate on the two ssl_certificate lines:\n\n%s\n", site)
	path := nginxSiteFile
	if dir, err := os.Getwd(); err == nil {
		path = filepath.Join(dir, nginxSiteFile)
	}
	next := held
	next.data = []byte(nginxSiteNote + site)
	switch {
	case err != nil:
	case held.gone:
		next.gone, next.mode, next.list = false, 0o644, access.ListFor(0o644)
	case !isOwn:
		fmt.Fprintf(out, "You changed %s, so it stays as it is. Take from above what it lacks. cyfr does not change nginx: copy the site into nginx's own folder, then reload nginx.\n", path)
		return
	}
	if err == nil {
		_, err = next.replace(held)
	}
	if err != nil {
		fmt.Fprintf(out, "It could not be written to %s (%v), so copy it from above. cyfr does not change nginx.\n", path, err)
		return
	}
	fmt.Fprintf(out, "It is in %s too. cyfr does not change nginx: copy it into nginx's own folder, then reload nginx.\n", path)
}

// dropNginxSite is what becomes of the site in CYFR's folder once no proxy
// serves CYFR any more, held as it was read: removed where it is as cyfr wrote
// it (isOwn), and otherwise left and named, being the person's. nginx's own copy
// is theirs either way.
func dropNginxSite(out io.Writer, held folderFile, isOwn bool) {
	const own = "Remove the copy in nginx's own folder yourself."
	if isOwn {
		if change, _ := (folderFile{name: held.name, gone: true}).replace(held); change != nil {
			fmt.Fprintln(out, "Removed "+nginxSiteFile+", nginx's site for the address CYFR had. "+own)
			return
		}
	}
	fmt.Fprintln(out, nginxSiteFile+", nginx's site for the address CYFR had, is still in CYFR's folder. Delete it once you no longer need it. "+own)
}

// askProxyCheck asks whether to check that the person's proxy brings
// home, CYFR's browser address, to a CYFR, and says what came of it, until
// it does or the person leaves it.
func askProxyCheck(ctx context.Context, in *bufio.Reader, out io.Writer, home string) error {
	for {
		a, err := ask(ctx, in, out, "Once your proxy serves "+home+", check it from here? (yes/no)", "yes")
		if err != nil {
			return interruption{errors.New("Interrupted. CYFR is set to be reached at " + home + ". It was not checked whether your proxy serves it.")}
		}
		if a = strings.ToLower(a); a != "yes" && a != "y" {
			return nil
		}
		wrong := proxyFault(ctx, home)
		if wrong == "" {
			fmt.Fprintln(out, "A CYFR answers at "+home+": its sign-in page and its live connection both work.")
			return nil
		}
		fmt.Fprintln(out, wrong)
	}
}

// proxyClient makes proxyFault's requests; nil is Go's own client. Tests
// stand in a person's proxy with it.
var proxyClient *http.Client

// proxyFault is what keeps a browser or the desktop app at home, the address
// the person's proxy serves, from a CYFR: "" when its sign-in page
// (loginpage.Read) and the live connection of its pages both come through, by a
// certificate with a public log's receipt (publicly). It cannot tell which CYFR
// answers.
// No connection to home proves nothing, since a machine may not reach its own
// domain from inside its network.
func proxyFault(ctx context.Context, home string) string {
	if _, err := loginpage.Read(ctx, proxyClient, home); errors.Is(err, loginpage.ErrSchemeUnsaid) {
		return fmt.Sprintf("Your proxy brings %s to CYFR, but it does not pass on X-Forwarded-Proto, so CYFR refuses everyone there. Have it pass that on, as the site above does.", home)
	} else if errors.Is(err, loginpage.ErrHostUnsaid) {
		return fmt.Sprintf("Your proxy brings %s to CYFR, but with its own address as the Host, so CYFR refuses everyone there. Have it pass on the Host that the browser asked for, as the site above does: nginx needs `proxy_set_header Host $http_host`.", home)
	} else if err != nil {
		why := err.Error()
		var request *url.Error
		if errors.As(err, &request) {
			why = request.Err.Error()
			var op *net.OpError
			if request.Timeout() || errors.As(err, &op) && op.Op == "dial" {
				return fmt.Sprintf("%s could not be checked from here (%s). If your proxy serves it, open it in a browser on another device.", home, why)
			}
		}
		return fmt.Sprintf("CYFR's sign-in page did not come at %s (%s). Check that your proxy has loaded the site and forwards to the address in it, and that CYFR runs.", home, why)
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	ws, answer, err := websocket.Dial(ctx, "wss"+strings.TrimPrefix(home, "https")+livePath,
		&websocket.DialOptions{HTTPClient: proxyClient, HTTPHeader: http.Header{"Origin": {home}}})
	if err != nil {
		return fmt.Sprintf("CYFR's sign-in page comes at %s, but the live connection that its pages need does not (%v). Your proxy must pass on the WebSocket upgrade, Host and X-Forwarded-Proto, as the site above does.", home, err)
	}
	_ = ws.CloseNow()
	if !publicly(answer.TLS) {
		return fmt.Sprintf("CYFR answers at %s, but with a certificate that only this computer trusts. A browser on another computer shows a warning and stops. Every browser accepts a certificate from a public authority, such as Let's Encrypt.", home)
	}
	return ""
}

// logged is the certificate extension that holds its receipts from the public
// certificate logs (RFC 6962 3.3).
var logged = asn1.ObjectIdentifier{1, 3, 6, 1, 4, 1, 11129, 2, 4, 2}

// publicly is whether the certificate of the connection c, which this machine
// trusts, carries a public log's receipt, in itself or beside it. It is a sign
// and no proof: the receipt is not checked, and says nothing of any other
// computer. A public authority's certificate has one, since browsers refuse it
// without, and one a person made, or their own authority, has none, which is
// the case told here.
func publicly(c *tls.ConnectionState) bool {
	return c != nil && len(c.PeerCertificates) > 0 && (len(c.SignedCertificateTimestamps) > 0 ||
		slices.ContainsFunc(c.PeerCertificates[0].Extensions, func(e pkix.Extension) bool { return e.Id.Equal(logged) }))
}
