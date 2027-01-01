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
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/coder/websocket"
	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/loginpage"
)

// errWayInterrupted is the question of another way in interrupted, before
// its command began.
var errWayInterrupted = errors.New("Interrupted; how CYFR is reached was not changed.")

// askWayIn asks at the terminal whether the person wants another way into
// the CYFR in the working directory and runs the command of the one they
// choose, which shows its change and asks before it makes it. Enter, the
// first answer, changes nothing. pull is whether a change pulls the images it
// starts that this machine lacks.
func askWayIn(ctx context.Context, out io.Writer, pull bool) error {
	in := bufio.NewReader(askInput)
	browser := func(kind string, o accessOptions) error {
		o.pull, o.again = pull, "cyfr access"
		return runAccess(ctx, kind, o, false, out)
	}
	type way struct {
		said string
		run  func() error
	}
	http, https := domainPorts()
	ways := []way{
		{"No, leave it as it is (`cyfr access` asks again, any time)", func() error { return nil }},
		{"Tailscale, for your own devices", func() error { return browser(access.BrowserTailnet, accessOptions{}) }},
		{"A domain, for anyone who signs in, on this machine's ports " + http + " and " + https, func() error {
			domain, err := askDomain(ctx, in, out, "Your domain, such as cyfr.example.com", access.PublicDomain)
			if err != nil || domain == "" {
				return err
			}
			return browser(access.BrowserDomain, accessOptions{domain: domain})
		}},
		{"My own proxy, such as nginx, which serves a domain", func() error {
			domain, err := askDomain(ctx, in, out, "The address as a browser shows it, such as cyfr.example.com or cyfr.example.com:8443", access.ProxyHost)
			if err != nil || domain == "" {
				return err
			}
			return browser(access.BrowserProxy, accessOptions{domain: domain, proxyHops: "1"})
		}},
	}
	fmt.Fprintln(out, "Do you want another way in?")
	for i, w := range ways {
		fmt.Fprintf(out, "  %d. %s\n", i+1, w.said)
	}
	fmt.Fprintln(out, "Tailscale, a domain or a proxy restarts CYFR.")
	for {
		a, err := ask(ctx, in, out, "Choose", "1")
		if err != nil {
			return interruption{errWayInterrupted}
		}
		if a == "" {
			return nil
		}
		if n, err := strconv.Atoi(a); err == nil && n >= 1 && n <= len(ways) {
			return ways[n-1].run()
		}
		fmt.Fprintf(out, "Type a number from 1 to %d.\n", len(ways))
	}
}

// sayWayNotAdded says why the way chosen at cyfr up's question did not
// come through, err, in its own words, then that the CYFR e opened, started
// as was, runs as before, where that is so: the failure of a change that
// was made, or one that left CYFR stopped, says what stands itself.
func sayWayNotAdded(ctx context.Context, e stackEngine, was access.Head, err error, out io.Writer) {
	fmt.Fprintln(out, err)
	now, headErr := e.Head()
	st, _ := e.Status(ctx)
	runs := slices.ContainsFunc(st.Containers, func(c access.Container) bool { return c.Service == endpointService && c.Running() })
	if headErr == nil && runs && now.Digest() == was.Digest() {
		fmt.Fprintln(out, "CYFR runs as before, and `cyfr access` asks again, any time.")
		return
	}
	fmt.Fprintln(out, "`cyfr access status` shows what runs, and `cyfr access` asks again, any time.")
}

// askDomain asks for the domain of a browser address until valid takes
// it, a whole address pasted from a browser read as its domain; "", with
// nothing changed, for none.
func askDomain(ctx context.Context, in *bufio.Reader, out io.Writer, question string, valid func(string) bool) (string, error) {
	for {
		a, err := ask(ctx, in, out, question, "")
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
		fmt.Fprintf(out, "%s is not a public domain name CYFR can be reached at; press Enter alone to change nothing.\n", a)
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
	return runAccess(ctx, access.BrowserProxy, accessOptions{domain: o.domain, proxyHops: "1", pull: o.pull, again: o.again}, false, out)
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

// sayNginxSite prints nginx's site for the CYFR at the proxy head h and
// writes it into CYFR's folder, the working directory, changing nothing of
// nginx.
func sayNginxSite(out io.Writer, h access.Head) {
	site := nginxSite(h)
	fmt.Fprintf(out, "\nIf your proxy is nginx, this site serves CYFR. Name your certificate's own files on its two ssl_certificate lines:\n\n%s\n", site)
	path := nginxSiteFile
	if dir, err := os.Getwd(); err == nil {
		path = filepath.Join(dir, nginxSiteFile)
	}
	if err := writeFileAtomic(nginxSiteFile, []byte(nginxSiteNote+site), 0o644); err != nil {
		fmt.Fprintf(out, "It could not be written to %s (%v), so copy it from above. cyfr changes nothing of nginx.\n", path, err)
		return
	}
	fmt.Fprintf(out, "It is in %s too. cyfr changes nothing of nginx: copy it into nginx's own folder, then reload nginx.\n", path)
}

// dropNginxSite is what becomes of the site a proxy's change left in CYFR's
// folder, once no proxy serves CYFR at the head old any more: removed where
// it is as cyfr wrote it, and otherwise left and named, being the person's.
// nginx's own copy is theirs either way.
func dropNginxSite(out io.Writer, old access.Head) {
	held, err := os.ReadFile(nginxSiteFile)
	if err != nil {
		return
	}
	const own = "The copy nginx reads, in its own folder, is yours to remove."
	if string(held) == nginxSiteNote+nginxSite(old) && os.Remove(nginxSiteFile) == nil {
		fmt.Fprintln(out, "Removed "+nginxSiteFile+", nginx's site for the address CYFR had. "+own)
		return
	}
	fmt.Fprintln(out, nginxSiteFile+", nginx's site for the address CYFR had, is still in CYFR's folder: remove it once you need nothing of it. "+own)
}

// askProxyCheck asks whether to check that the person's proxy brings
// home, CYFR's browser address, to a CYFR, and says what came of it, until
// it does or the person leaves it.
func askProxyCheck(ctx context.Context, in *bufio.Reader, out io.Writer, home string) error {
	for {
		a, err := ask(ctx, in, out, "Once your proxy serves "+home+", check it from here? (yes/no)", "yes")
		if err != nil {
			return interruption{errors.New("Interrupted. CYFR is set to be reached at " + home + ", and whether your proxy serves it was not checked.")}
		}
		if a = strings.ToLower(a); a != "yes" && a != "y" {
			return nil
		}
		wrong := proxyFault(ctx, home)
		if wrong == "" {
			fmt.Fprintln(out, "A CYFR answers at "+home+": its sign-in page and its live connection both come through.")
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
// (loginpage.Read) and the live connection of its pages both come through,
// told by which scheme, by a certificate with a public log's receipt
// (publicly). It cannot tell which CYFR answers.
// No connection to home proves nothing, since a machine may not reach its own
// domain from inside its network.
func proxyFault(ctx context.Context, home string) string {
	if _, err := loginpage.Read(ctx, proxyClient, home); err != nil {
		why := err.Error()
		var request *url.Error
		if errors.As(err, &request) {
			why = request.Err.Error()
			var op *net.OpError
			if request.Timeout() || errors.As(err, &op) && op.Op == "dial" {
				return fmt.Sprintf("%s could not be checked from here (%s). If your proxy serves it, open it in a browser on another device.", home, why)
			}
		}
		return fmt.Sprintf("%s does not bring CYFR's sign-in page (%s). Check that your proxy has loaded the site and forwards to the address it names, and that CYFR runs.", home, why)
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	from := func(origin string) (*websocket.Conn, *http.Response, error) {
		return websocket.Dial(ctx, "wss"+strings.TrimPrefix(home, "https")+livePath,
			&websocket.DialOptions{HTTPClient: proxyClient, HTTPHeader: http.Header{"Origin": {origin}}})
	}
	ws, answer, err := from(home)
	if err != nil {
		return fmt.Sprintf("%s brings CYFR's sign-in page, and the live connection its pages need does not come through (%v). Your proxy must pass the WebSocket upgrade and the Host, as the site above does.", home, err)
	}
	_ = ws.CloseNow()
	// A CYFR that is told the scheme takes no page of the same name by the
	// other one. The app signs for the address with its scheme, and so in vain
	// where the CYFR does not know it.
	if ws, _, err := from("http" + strings.TrimPrefix(home, "https")); err == nil {
		_ = ws.CloseNow()
		return fmt.Sprintf("%s brings CYFR to a browser, and the CYFR app cannot sign in there. Your proxy must pass X-Forwarded-Proto, as the site above does.", home)
	}
	if !publicly(answer.TLS) {
		return fmt.Sprintf("%s brings CYFR, by a certificate this computer trusts and no public authority issued. A browser on another computer warns and stops, until that computer trusts it too. A public authority, such as Let's Encrypt, issues one that browsers know.", home)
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
