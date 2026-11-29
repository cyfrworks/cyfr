// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package desktop

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/url"
	"strings"

	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/setup"
	"github.com/cyfr/codex/internal/shell"
)

// A CYFR reached by its link (link.Link): the chooser's address field
// takes a link beside an address. The link names the CYFR's private
// address, which is its entry's in the list (shell.Homes.Join), with this
// computer's installation key there, kept from the paste on. The service
// opens the tunnel to it under that key and asks to be let in: until the
// CYFR lets this computer in, the chooser shows its request, as text and
// as a QR code, with its code and check, and asks again while it shows
// it. Once let in, the CYFR is opened as one elsewhere, its account
// service read and approved as any, with every connection of the
// device's shell, HTTP and its channel, through the tunnel (Tunnel), and
// the engine's to its pages through a proxy on loopback that carries that
// one address alone (link.ServeSOCKS), named in home's proxy. A setup
// link's token is handed to the first hello and to main as a folder's
// is; an invitation's code to main alone, which opens its page on the
// passkey road.

// Tunnel is a tunnel to one CYFR through its link (link.Tunnel): Ask is
// nil once that CYFR lets this computer in, and DialContext reaches its
// private address and no other.
type Tunnel interface {
	Ask(ctx context.Context) error
	DialContext(ctx context.Context, network, addr string) (net.Conn, error)
	Close() error
}

// through is the tunnel to the CYFR at home, opened for its link under
// key: the one a link was given for and that has not opened (joining), or
// the one open (linked). client reaches that CYFR through it. role and
// secret are what the link given last for it adds (a setup token or an
// invitation's code), kept in memory alone; route is the engine's, served
// once that CYFR is proposed to main, and ended with it.
type through struct {
	home, text, key string
	host            string
	tunnel          Tunnel
	client          *http.Client
	role            link.Role
	secret          string
	route           *link.SOCKS
}

// close ends what t holds: its route and its tunnel.
func (t *through) close() {
	if t == nil {
		return
	}
	if t.route != nil {
		t.route.Close()
	}
	t.tunnel.Close()
}

// linkOf reads a link typed or pasted in the chooser's address field: a
// text that begins cyfr: is a link or refused, in a sentence; any other
// is an address (isLink false).
func linkOf(address string) (l link.Link, isLink bool, refusal string) {
	text := strings.TrimSpace(address)
	if !strings.HasPrefix(strings.ToLower(text), "cyfr:") {
		return l, false, ""
	}
	l, err := link.ParseLink(text)
	switch {
	case errors.Is(err, link.ErrNewer):
		return l, true, "This link is for a newer CYFR app. Update this app, then give it the link again."
	case err != nil:
		return l, true, "That is not a whole CYFR link (" + strings.TrimPrefix(err.Error(), "not a CYFR link: ") + "). Copy it again, whole."
	}
	return l, true, ""
}

// joinAnswer is what the chooser shows while the CYFR a link reaches has
// not let this computer in: the request, its QR code, drawn by the page
// from the path's modules on a square of side size, and its code and
// check, for a device already in to approve.
type joinAnswer struct {
	Request string `json:"request"`
	Code    string `json:"code"`
	Check   string `json:"check"`
	Size    int    `json:"size"`
	Path    string `json:"path"`
}

// joinOf is the join answer for the installation key key.
func joinOf(key string) (*joinAnswer, error) {
	k, err := link.ParseInstallKey(key)
	if err != nil {
		return nil, err
	}
	p := link.InstallPublic(k)
	j := &joinAnswer{Request: link.Request(p)}
	j.Code, j.Check = link.Code(p)
	if j.Size, j.Path, err = setup.QRPath(j.Request); err != nil {
		return nil, err
	}
	return j, nil
}

// connectLink is a Connect at the CYFR at home, which l reaches: its
// entry's installation key there, its tunnel, and either its opening or,
// until it lets this computer in, its request.
func (s *Service) connectLink(run context.Context, epoch uint64, home string, l link.Link, from shell.Row) answer {
	if s.Tunnel == nil {
		return answer{Error: "This app reaches no CYFR by its link."}
	}
	key, err := s.Homes.Join(l)
	if err != nil {
		return answer{Error: "This computer cannot keep the CYFR at " + home + ": " + err.Error() + "."}
	}
	t, err := s.joinedTo(home, l, key)
	if err != nil {
		return answer{Error: "This app could not open the link to " + home + " (" + err.Error() + ")."}
	}
	if err := t.tunnel.Ask(run); err != nil {
		if !s.live(epoch) {
			return answer{Error: lockedSentence}
		}
		if !errors.Is(err, link.ErrNotLetIn) {
			return answer{Error: "The link to " + home + " did not answer (" + err.Error() + ")."}
		}
		j, err := joinOf(key)
		if err != nil {
			return answer{Error: "This computer's key for " + home + " cannot be read (" + err.Error() + ")."}
		}
		return answer{Home: home, Join: j}
	}
	return s.elsewhere(run, epoch, home, from, t)
}

// joinedTo is the tunnel to the CYFR at home for its link l under key:
// the one joining kept, when it is that same one, or a new one in its
// place, the one before closed. The link's role and secret are this
// Connect's.
func (s *Service) joinedTo(home string, l link.Link, key string) (*through, error) {
	reach := l
	reach.Role, reach.Secret = link.Reach, ""
	s.mu.Lock()
	t := s.joining
	if t != nil && t.home == home && t.key == key && t.text == reach.String() {
		t.role, t.secret = l.Role, l.Secret
		s.mu.Unlock()
		return t, nil
	}
	s.joining = nil
	s.mu.Unlock()
	t.close()
	tun, err := s.Tunnel(reach, key)
	if err != nil {
		return nil, err
	}
	t = &through{home: home, text: reach.String(), key: key, host: link.Host(l), tunnel: tun, role: l.Role, secret: l.Secret}
	t.client = &http.Client{Transport: s.split(t.host, tun.DialContext)}
	s.mu.Lock()
	if s.ended {
		s.mu.Unlock()
		t.close()
		return nil, errors.New("this app is ending")
	}
	s.joining = t
	s.mu.Unlock()
	return t, nil
}

// split is the transport of a CYFR's shell reached by its link: a request
// to its private address, host, goes through dial, the tunnel, and never a
// proxy of the environment's; every other, to its account service, goes
// as the app's own client sends it.
func (s *Service) split(host string, dial func(ctx context.Context, network, addr string) (net.Conn, error)) http.RoundTripper {
	other := http.DefaultTransport
	if s.Client != nil && s.Client.Transport != nil {
		other = s.Client.Transport
	}
	tunnel := &http.Transport{DialContext: dial, Proxy: nil}
	return roundTripper(func(r *http.Request) (*http.Response, error) {
		if hostPort(r.URL) == host {
			return tunnel.RoundTrip(r)
		}
		return other.RoundTrip(r)
	})
}

type roundTripper func(*http.Request) (*http.Response, error)

func (f roundTripper) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

// hostPort is u's host and port as a dial names them, http's 80 and
// https's 443 where u names none.
func hostPort(u *url.URL) string {
	port := u.Port()
	if port == "" {
		port = map[string]string{"http": "80", "https": "443", "ws": "80", "wss": "443"}[u.Scheme]
	}
	return net.JoinHostPort(strings.ToLower(u.Hostname()), port)
}

// routed is what proposal and cfg carry of a CYFR reached by its link t:
// the engine's route to it, served now and named in proposal, a setup
// link's token, handed to the first hello and to main, and an invitation's
// code, to main. With no t it changes nothing.
func (t *through) routed(cfg *shell.Config, proposal *Message) error {
	if t == nil {
		return nil
	}
	route, err := link.ServeSOCKS(t.host, t.tunnel.DialContext)
	if err != nil {
		return err
	}
	t.route = route
	proposal.Proxy = route.Proxy()
	switch t.role {
	case link.Setup:
		token := t.secret
		proposal.Setup = token
		cfg.SetupToken = func(context.Context) (string, http.RoundTripper) { return token, nil }
	case link.Invite:
		proposal.Invite = t.secret
	}
	return nil
}

// unrouted ends t's route, the proposal it was served for having opened
// nothing; its tunnel stays joining, for the next Connect.
func (t *through) unrouted() {
	if t != nil && t.route != nil {
		t.route.Close()
		t.route = nil
	}
}
