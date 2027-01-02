// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"cmp"
	"context"
	"crypto/sha256"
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
	"github.com/cyfr/codex/internal/loginpage"
)

// errWayInterrupted is the question of how CYFR is reached interrupted,
// before anything was changed.
var errWayInterrupted = errors.New("Interrupted. How CYFR is reached was not changed.")

// The answers to the question of where a browser on another device opens CYFR
// (askWay).
const (
	appOnly = iota + 1
	byTailnet
	byDomain
	byProxy
)

// waysAsked is that question, as the first start of a CYFR (askFirstWay) and
// `cyfr access` (runAccessAsk) ask it.
const waysAsked = `How do you want to open CYFR in a browser on your other devices?
  1. Not in a browser, only in the CYFR app
  2. With Tailscale
  3. At your own domain (CYFR sets up Caddy for it)
  4. Through your own proxy, such as nginx
`

// defaultLink is the private link of a way that is chosen for the CYFR in the
// working directory, by the question or by `cyfr access browser`: on, where it has
// never started, somebody is at a terminal and nobody has decided the link yet; ""
// for any other, which keeps it as it is.
func defaultLink(out io.Writer) string {
	values, err := access.ReadEnvValues(".env")
	if err != nil || !personAt(out) || !neverBooted() || !access.LinkUndecided(values) {
		return ""
	}
	return access.LinkOn
}

// askWay asks waysAsked until it is given one of its answers: def for Enter, and
// 0 for none, as where the input ends or where def is none.
func askWay(ctx context.Context, in *bufio.Reader, out io.Writer, question, def string) (int, error) {
	at, done := askedAt(out, true)
	defer done()
	fmt.Fprint(at, waysAsked)
	for {
		a, err := ask(ctx, in, at, question, def)
		if err != nil {
			return 0, interruption{errWayInterrupted}
		}
		if a == "" {
			return 0, nil
		}
		if n, err := strconv.Atoi(a); err == nil && n >= appOnly && n <= byProxy {
			return n, nil
		}
		fmt.Fprintf(at, "Type a number from %d to %d.\n", appOnly, byProxy)
	}
}

// makeWay has a browser open the CYFR in the working directory, at the head
// was, the way chosen: the change `cyfr access browser` makes, as o says it. A
// domain or a proxy's address is asked for, the one it has offered again; with
// none given nothing is changed.
func makeWay(ctx context.Context, in *bufio.Reader, out io.Writer, chosen int, was access.Head, o accessOptions) error {
	kind, about, question, valid := access.BrowserNone, "", "", access.PublicDomain
	switch chosen {
	case byTailnet:
		kind = access.BrowserTailnet
	case byDomain:
		http, https := domainPorts()
		about = fmt.Sprintf("CYFR serves the domain on ports %s and %s of this machine. The domain's DNS has to name this machine.\n", http, https)
		kind, question = access.BrowserDomain, "Your domain, such as cyfr.example.com"
	case byProxy:
		kind, question, valid = access.BrowserProxy, "The address as your browser shows it, such as cyfr.example.com or cyfr.example.com:8443", access.ProxyHost
		o.proxyHops = "1"
	}
	if question != "" {
		had := ""
		if was.Browser == kind {
			had = was.Host
		}
		domain, err := askDomain(ctx, in, out, about, question, had, valid)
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
// first time, where a browser on another device is to open it, and writes the
// answer to .env, so that it starts that way: Enter is no browser. The private
// link comes with every answer (defaultLink), and is said where it is printed
// (relaySaid). It asks at a terminal alone, and nothing where a way is on already: what is on is
// never changed here, and with no terminal the link, which speaks to somebody
// else's servers, stays off. A way that did not come to be is said, and it asks
// again, but for Tailscale left out while it waited (errTailscaleLeftOut): CYFR then
// starts as with no browser.
func askFirstWay(ctx context.Context, out io.Writer, pull bool) error {
	if !personAt(out) || !neverBooted() || !access.HasComposeFile(".") {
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
	take := func(chosen int) error {
		if chosen != appOnly || defaultLink(out) != "" {
			return makeWay(ctx, in, out, chosen, was, accessOptions{pull: pull, again: "cyfr up", first: &was})
		}
		// Nothing is left to change, unless another terminal chose meanwhile.
		if err := stillUnchosen(e, was); err != nil {
			return err
		}
		fmt.Fprintln(out, access.LinkStaysOff)
		return nil
	}
	for {
		chosen, err := askWay(ctx, in, out, "Choose", strconv.Itoa(appOnly))
		if err != nil {
			return firstRunInterrupted()
		}
		if chosen == 0 {
			return nil
		}
		err = take(chosen)
		if errors.Is(err, errTailscaleLeftOut) {
			fmt.Fprintln(out, err)
			chosen = appOnly
			err = take(chosen)
		}
		if err != nil {
			if ctx.Err() != nil {
				return firstRunInterrupted()
			}
			fmt.Fprintln(out, err)
		}
		if chosen == appOnly && err == nil || stillUnchosen(e, was) != nil {
			return nil
		}
		fmt.Fprintln(out)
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

// askDomain says about and asks for the domain of a browser address until valid takes
// it, a whole address pasted from a browser read as its domain; Enter is had,
// the one CYFR has; "", with nothing changed, for none.
func askDomain(ctx context.Context, in *bufio.Reader, out io.Writer, about, question, had string, valid func(string) bool) (string, error) {
	at, done := askedAt(out, true)
	defer done()
	fmt.Fprint(at, about)
	for {
		a, err := ask(ctx, in, at, question, had)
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
		fmt.Fprintf(at, "CYFR cannot be reached at %s: it is not a public domain name.\n", a)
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
// its ports, as taken says (takenPorts): it asks whether that program is a proxy
// of the person's, and then makes the change to that proxy instead.
func offerProxy(ctx context.Context, in *bufio.Reader, out io.Writer, taken string, o accessOptions) error {
	a, err := ask(ctx, in, out, taken+"\nIs it a proxy of yours, such as nginx, that can serve "+o.domain+"? (yes/no)", "no")
	if err != nil {
		return interruption{errWayInterrupted}
	}
	if a = strings.ToLower(a); a != "yes" && a != "y" {
		http, https := domainPorts()
		fmt.Fprintf(out, "Nothing changed. Free ports %s and %s, then run `%s` again.\n", http, https, o.again)
		return nil
	}
	return runAccess(ctx, access.BrowserProxy, accessOptions{domain: o.domain, proxyHops: "1", pull: o.pull, again: o.again, first: o.first}, false, out)
}

// nginxSiteFile is where a proxy's change leaves nginx's site for CYFR, in
// CYFR's folder (siteFile).
const nginxSiteFile = "nginx-site.conf"

// What that file begins with: in its first line a digest of everything after that
// line, by which cyfr knows what it wrote itself, and a note to whoever opens it.
const (
	siteDigest = "# CYFR's site for nginx, as cyfr wrote it: sha256:"
	siteNote   = "# Copy it into nginx's configuration folder and replace the two ssl_certificate\n# paths in the copy with your certificate and key: nginx will not start or\n# reload if any site points to a missing file. Check with 'nginx -t', then\n# reload nginx.\n#\n# cyfr updates this file when CYFR's address changes, unless you changed it here:\n# then it stays as you left it.\n\n"
)

// siteFile is the file nginxSiteFile with site.
func siteFile(site string) string {
	return fmt.Sprintf("%s%x\n%s%s", siteDigest, sha256.Sum256([]byte(siteNote+site)), siteNote, site)
}

// isSiteFile is whether held is such a file as cyfr wrote it, for whichever address:
// any other, one that a person changed anything in among them, is the person's.
func isSiteFile(held string) bool {
	first, rest, _ := strings.Cut(held, "\n")
	return first == fmt.Sprintf("%s%x", siteDigest, sha256.Sum256([]byte(rest)))
}

// nginxSiteTemplate is nginx's site for CYFR; README.md shows it filled in
// for cyfr.example.com:8443.
const nginxSiteTemplate = `map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}

server {
    listen @PORT@ ssl;
    server_name @NAME@;
    # Put the paths of your own certificate and its key here.
    ssl_certificate     /path/to/your/certificate.pem;
    ssl_certificate_key /path/to/your/certificate.key;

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

// siteNext is what a person does with nginx's site in CYFR's folder, from which
// they copy it.
const siteNext = "copy it into nginx's configuration folder and replace the two ssl_certificate paths in the copy with your certificate and key, check with `nginx -t`, then reload nginx."

// proxyNext is what is left to do before the browser address of the CYFR at the
// proxy head h opens, for the end of its first start: the site was said before the
// images were pulled, and has gone by. Of nginx it is said where CYFR's folder, the
// working directory, has the site.
func proxyNext(h access.Head) string {
	next := "Your proxy still has to serve " + h.PublicURL + " and forward to " + h.Publish + "."
	if fileExists(nginxSiteFile) {
		next += " For nginx, the site is in " + sitePath() + ": " + siteNext
	}
	return next
}

// sitePath is where nginx's site is in CYFR's folder, the working directory.
func sitePath() string {
	dir, err := os.Getwd()
	if err != nil {
		return nginxSiteFile
	}
	return filepath.Join(dir, nginxSiteFile)
}

// nginxSite is nginx's site for the CYFR at the proxy head h.
func nginxSite(h access.Head) string {
	name, port, _ := strings.Cut(h.Host, ":")
	return strings.NewReplacer("@NAME@", name, "@PORT@", cmp.Or(port, "443"), "@PUBLISH@", h.Publish).Replace(nginxSiteTemplate)
}

// The lines of a site for nginx that say which CYFR it serves, in a person's own
// writing of them too.
var (
	siteListens = regexp.MustCompile(`(?m)^\s*listen\s+(?:\S*:)?(\d+)\b`)
	siteNames   = regexp.MustCompile(`(?m)^\s*server_name\s+([^\s;]+)`)
	sitePasses  = regexp.MustCompile(`(?m)^\s*proxy_pass\s+http://([^\s;/]+)`)
)

// servesSite is whether the site held, whoever wrote it, is for the CYFR that site,
// one of cyfr's, is for: by the name, the port and the address those lines say.
func servesSite(held, site string) bool {
	return !slices.ContainsFunc([]*regexp.Regexp{siteNames, siteListens, sitePasses}, func(line *regexp.Regexp) bool {
		its, to := line.FindStringSubmatch(held), line.FindStringSubmatch(site)
		return its == nil || its[1] != to[1]
	})
}

// settleSite has nginx's site in CYFR's folder, the working directory, be for
// the CYFR at head h, under the lock of what brought CYFR there: a change, one
// that is finished later, or a restore. What cyfr wrote there, for whichever
// address, it writes anew, or removes where no proxy serves CYFR. What the
// person changed is theirs and stays (isSiteFile). The site is printed, unless the
// one there is for h and nobody asked. Of nginx nothing is changed.
func settleSite(out io.Writer, h access.Head, asked bool) {
	held, err := folderFile{name: nginxSiteFile}.read()
	isOwn := err == nil && isSiteFile(string(held.data))
	if h.Browser != access.BrowserProxy {
		if !held.gone {
			dropNginxSite(out, held, isOwn)
		}
		return
	}
	site := nginxSite(h)
	if err == nil && !held.gone && servesSite(string(held.data), site) && !asked {
		return
	}
	fmt.Fprintf(out, "\nYour proxy must serve %s and forward to %s.\n", h.PublicURL, h.Publish)
	fmt.Fprintln(out, "It must pass on Host, X-Forwarded-For, X-Forwarded-Proto and the WebSocket upgrade. Without the Host that the browser asked for, or without X-Forwarded-Proto, CYFR refuses everyone who comes through it. README.md has the lines for HAProxy, under \"Your own proxy\".")
	fmt.Fprintf(out, "\nIf your proxy is nginx, use this site for CYFR and put the paths to your certificate and key on the two ssl_certificate lines:\n\n%s\n", site)
	path := sitePath()
	next := held
	next.data = []byte(siteFile(site))
	switch {
	case err != nil:
	case held.gone:
		next.gone, next.mode, next.list = false, 0o644, access.ListFor(0o644)
	case !isOwn:
		fmt.Fprintf(out, "You changed %s, so it stays as it is. Take from above what it lacks. cyfr does not change nginx: %s\n", path, siteNext)
		return
	}
	if err == nil {
		_, err = next.replace(held)
	}
	if !isThere(err) {
		fmt.Fprintf(out, "Could not write %s (%v). Save the config above in nginx's configuration folder, replace the two ssl_certificate paths with your certificate and key, check with `nginx -t`, then reload nginx.\n", path, err)
		return
	}
	fmt.Fprintf(out, "It is in %s too. cyfr does not change nginx: %s\n", path, siteNext)
}

// dropNginxSite is what becomes of the site in CYFR's folder once no proxy
// serves CYFR any more, held as it was read: removed where it is as cyfr wrote
// it (isOwn), and otherwise left and named, being the person's. nginx's own copy
// is theirs either way.
func dropNginxSite(out io.Writer, held folderFile, isOwn bool) {
	const own = "Remove the copy in nginx's own folder yourself."
	if isOwn {
		if _, err := (folderFile{name: held.name, gone: true}).replace(held); isThere(err) {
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
	at, done := askedAt(out, true)
	defer done()
	for {
		a, err := ask(ctx, in, at, "Once your proxy serves "+home+", check it from here? (yes/no)", "yes")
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
		fmt.Fprintln(at, wrong)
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
		return fmt.Sprintf("Your proxy forwards %s to CYFR, but does not pass on X-Forwarded-Proto, so CYFR refuses everyone there. Have it pass that header on, as the config above does.", home)
	} else if errors.Is(err, loginpage.ErrHostUnsaid) {
		return fmt.Sprintf("Your proxy forwards %s to CYFR, but sends its own address as the Host header, so CYFR refuses everyone there. Have it pass on the Host header that the browser asked for, as the config above does: nginx needs `proxy_set_header Host $http_host`.", home)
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
		return fmt.Sprintf("CYFR's sign-in page was not served at %s (%s). Check that your proxy has loaded the config and forwards to the address in it, and that CYFR is running.", home, why)
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	ws, answer, err := websocket.Dial(ctx, "wss"+strings.TrimPrefix(home, "https")+livePath,
		&websocket.DialOptions{HTTPClient: proxyClient, HTTPHeader: http.Header{"Origin": {home}}})
	if err != nil {
		return fmt.Sprintf("CYFR's sign-in page loads at %s, but the live connection that its pages need failed (%v). Your proxy must pass on the WebSocket upgrade, Host and X-Forwarded-Proto headers, as the config above does.", home, err)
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
