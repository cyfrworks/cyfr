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
	"sync"

	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/setup"
	"github.com/cyfr/codex/internal/shell"
)

// A CYFR reached by its link (link.Link): the chooser's address field
// takes a link beside an address, and its Connect, the person's own press,
// joins that CYFR as the account signed in: nothing of a link is kept or
// sent before it. The link names the CYFR's private
// address, which is its entry's in the list (shell.Homes.Join), with this
// computer's installation key there, kept from the paste on. The service
// opens the tunnel to it under that key and asks to be let in: until the
// CYFR lets this computer in, the chooser shows its request, as text and
// as a QR code, with its code and check, at once where that key was made
// for this link and the link only reaches, and asks again while it shows
// it, through that tunnel alone (request.Again). Every answer to a
// Connect through the link is given by one function (answeredFor), which
// closes the tunnel with
// the link's role and secret unless that answer is the request still
// waiting or the CYFR opened; and what
// ends it without an answer closes it too: the person's Cancel there
// (Service.cancel), Forget of that CYFR,
// a lock, a chooser shown anew (its first ask, Service.state), another
// link given or CYFR opened, and the app's end. Once let in, the CYFR
// is opened as one elsewhere, with every connection of the
// device's shell, HTTP and its channel, through the tunnel (Tunnel), and
// the engine's to its pages through a proxy on loopback that carries that
// one address alone (link.ServeSOCKS), named in home's proxy. A setup
// link's token is handed to the first hello as a folder's
// is, and an invitation's code the same way. Either is
// held from its Connect until it is handed on with the proposal (routed)
// or the tunnel closes, whichever is first, and the shell drops either
// once the hello it
// brought is admitted (shell.Shell.admitted), the code also once that
// hello is refused for good (shell.Shell.connect). The CYFR's entry keeps
// an invitation's code too, from its paste until that hello spends it
// (shell.Homes.Join): a Connect at that CYFR, its row pressed after a
// quit among them, hands that code to the shell again.

// Tunnel is a tunnel to one CYFR through its link (link.Tunnel): Ask is
// nil once that CYFR lets this computer in, and DialContext reaches its
// private address and no other.
type Tunnel interface {
	Ask(ctx context.Context) error
	DialContext(ctx context.Context, network, addr string) (net.Conn, error)
	Close() error
}

// through is the tunnel to the CYFR at home, opened for its link under
// key: the one a link was given for and that has not opened (joining), from
// before its tunnel is made (joinedTo), or the one open (linked). client
// reaches that CYFR through it. kept is the invitation's code that CYFR's entry keeps (shell.Homes.Join), under mu as
// role and secret are.
type through struct {
	home, text, key string
	host            string
	// tunnel and client are set once, by opened, before any use of them.
	tunnel Tunnel
	client *http.Client

	// mu holds what follows. role and secret are what the link given
	// last for it adds (a setup token or an invitation's code), in memory
	// alone, until they are handed on (routed) or t closes; route is the
	// engine's, served from that CYFR's proposal to main until t closes.
	// Once closed, t serves no route again.
	mu     sync.Mutex
	role   link.Role
	secret string
	kept   string
	route  *link.SOCKS
	closed bool
	// refused is that t's CYFR refused this computer at its door: the
	// request's page asks it nothing more by itself (connectLink's again),
	// so it takes none of that CYFR's joining places, sockets or requests,
	// and a press asks it anew.
	refused bool
}

// refuse marks t's CYFR as one that refused this computer at its door.
func (t *through) refuse() {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.refused = true
}

// refusedHere is whether t's CYFR refused this computer at its door.
func (t *through) refusedHere() bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.refused
}

// give is what the link l, given now for t's CYFR, adds: its role and
// secret, for this Connect.
func (t *through) give(l link.Link) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.role, t.secret = l.Role, l.Secret
}

// keep is the invitation's code t's CYFR's entry keeps now.
func (t *through) keep(code string) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.kept = code
}

// close ends what t holds: its route, its tunnel, and a role's secret not
// yet handed on.
func (t *through) close() {
	if t == nil {
		return
	}
	t.mu.Lock()
	route := t.route
	t.route, t.role, t.secret, t.kept, t.closed = nil, link.Reach, "", "", true
	tunnel := t.tunnel
	t.mu.Unlock()
	if route != nil {
		route.Close()
	}
	if tunnel != nil {
		tunnel.Close()
	}
}

// opened gives t its tunnel, and client, which reaches its CYFR through it,
// and answers whether t is still to be joined: one closed while its tunnel was
// made closes it.
func (t *through) opened(tunnel Tunnel, client *http.Client) bool {
	t.mu.Lock()
	closed := t.closed
	if !closed {
		t.tunnel, t.client = tunnel, client
	}
	t.mu.Unlock()
	if closed {
		tunnel.Close()
	}
	return !closed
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
		// The parser's reason is the parser's: a person acts on the link
		// alone.
		return l, true, "That is not a whole CYFR link. Copy it again, whole."
	}
	return l, true, ""
}

// joinAnswer is what the chooser shows while the CYFR a link reaches has
// not let this computer in: the request, its QR code, drawn by the page
// from the path's modules on a square of side size, and its code and
// check, for a device already in to approve.
//
// Offline says this computer could not reach the link's relay at the last
// ask (link.ErrRelayUnreached): the request is shown all the same. Before says
// that CYFR let this computer in once (admitted): its silence is then a CYFR's
// that is off or gone as much as one's that lets it in no more.
type joinAnswer struct {
	Request string `json:"request"`
	Code    string `json:"code"`
	Check   string `json:"check"`
	Size    int    `json:"size"`
	Path    string `json:"path"`
	Offline bool   `json:"offline,omitempty"`
	Before  bool   `json:"before,omitempty"`
	// Refused is that the CYFR refused this computer at its door: the page
	// waits for nothing and asks nothing by itself (through.refused).
	Refused bool `json:"refused,omitempty"`
}

// refusedAt is the request's page of a CYFR at home that refused this
// computer, under the installation key key, at its door.
func refusedAt(home, key string) answer {
	a := joinAt(home, key)
	if a.Join != nil {
		a.Join.Refused = true
	}
	return a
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

// admitted is whether the CYFR at home let this computer in once, as its entry
// in the list says.
func (s *Service) admitted(home string) (bool, error) {
	list, err := s.pressed().Load()
	rec := list.Homes[home]
	return err == nil && (rec.ClientID != "" || rec.Admitted), err
}

// connectLink is a Connect at the CYFR at home, which l reaches: its
// entry's installation key there, its tunnel, and either its opening or,
// until it lets this computer in, its request. An installation key made for
// this link is let in nowhere yet, so for a link that only reaches its
// request is answered at once, unasked; a setup link's CYFR, with no person
// yet, lets every installation in, and one with an invitation open lets
// any installation in as far as its sign-in, so either asks first, as a
// link whose CYFR's entry keeps an invitation's code does. At any other the tunnel is asked:
// that CYFR alone knows whom it lets in. The chooser's next ask (again) asks
// through the tunnel kept for it and opens none, so once that tunnel has
// closed nothing is asked. A CYFR that lets this computer in and does not
// answer yet ends no wait: the request stays shown, for the next ask to go
// through a tunnel made anew, since the one before may be lost and what it
// carried handed on.
func (s *Service) connectLink(run context.Context, epoch uint64, home string, l link.Link, from shell.Row, again bool) answer {
	if s.Tunnel == nil {
		return answer{Error: "This app reaches no CYFR by its link."}
	}
	var before *through
	if again {
		if before = s.joiningFor(home, l); before == nil {
			return answer{Error: stoppedAsking(home)}
		}
		if before.refusedHere() {
			return refusedAt(home, before.key)
		}
		a := s.ask(run, epoch, home, from, before)
		// The chooser's own deadline, which ends run, is no answer of the CYFR's.
		if a.Error == "" || !a.Retry && !errors.Is(run.Err(), context.DeadlineExceeded) {
			return a
		}
	}
	// The entry Join keeps lists that CYFR on the rail from the link's
	// paste on, before it lets this computer in: in the list of the account
	// the press was made under, while no lock, departure or sign-out ended
	// the press.
	s.mu.Lock()
	if s.epoch != epoch {
		s.mu.Unlock()
		return answer{Error: lockedSentence}
	}
	key, code, fresh, err := s.list.Join(l)
	if err == nil {
		s.changed()
	}
	s.mu.Unlock()
	if err != nil {
		return answer{Error: "This computer cannot keep the CYFR at " + home + ": " + err.Error() + "."}
	}
	t, err := s.joinedTo(home, l, key, before)
	switch {
	case !s.live(epoch):
		return answer{Error: lockedSentence}
	case errors.Is(err, errJoinEnded):
		return answer{Error: stoppedAsking(home)}
	case err != nil:
		return answer{Error: "This app could not open the link to " + home + " (" + err.Error() + ")."}
	}
	t.keep(code)
	if again || fresh && l.Role == link.Reach && code == "" {
		return joinAt(home, key)
	}
	brought := t.invited()
	a := s.ask(run, epoch, home, from, t)
	// A CYFR that does not answer, its link letting this computer through,
	// is silent as a link that lets nobody in is, and said so: its request,
	// under the one sentence where it let this computer in before
	// (answeredFor). A press that brought an invitation is told what it was
	// told.
	if a.Retry && a.Error != "" && !brought {
		return joinAt(home, key)
	}
	return a
}

// ask asks the CYFR at home through t to let this computer in: its
// request while it does not, else its opening as one elsewhere.
func (s *Service) ask(run context.Context, epoch uint64, home string, from shell.Row, t *through) answer {
	if err := t.tunnel.Ask(run); err != nil {
		switch {
		case !s.live(epoch):
			return answer{Error: lockedSentence}
		case !s.stillJoining(t):
			return answer{Error: stoppedAsking(home)}
		}
		return t.unanswered(err)
	}
	return s.elsewhere(run, epoch, home, from, t, "")
}

// unanswered is the chooser's answer to an ask through t that failed with
// err: this computer's request while t's CYFR does not let it in or the
// relay is out of reach, which the answer says, else a sentence. A press
// that brought an invitation's link is told why that CYFR may not let this
// computer in, never its request: a CYFR lets in any computer with an open
// invitation, so it is starting again or takes no more people joining at
// once (Sanctum.Link's bound), or its invitation is used, cancelled or
// expired. The link's silence is the same for each, so the sentence says the
// ones that pass first.
// Any other press, a row's among them, whatever code its entry keeps, is
// shown the request: the link's silence is a CYFR's that is off or out of
// reach as much as one's that lets this computer in no more.
func (t *through) unanswered(err error) answer {
	offline := errors.Is(err, link.ErrRelayUnreached)
	if !offline && !errors.Is(err, link.ErrNotLetIn) {
		return answer{Error: "The link to " + t.home + " did not answer. Check this computer's connection, then connect again."}
	}
	if !offline && t.invited() {
		return answer{Error: InvitationRefused}
	}
	a := joinAt(t.home, t.key)
	if a.Join != nil {
		a.Join.Offline = offline
	}
	return a
}

// answeredFor is a, the answer to a Connect at a CYFR reached by its link
// through t (Service.connect, past begin): the one way the service gives
// it. Unless a is that CYFR's request still waiting
// (Join) or that CYFR opened
// (Next), nothing asks for t any more, whatever ended it, so t closes, its
// route and its role's secret with it, where it is still the tunnel
// joining (drop).
func (s *Service) answeredFor(t *through, a answer) answer {
	if a.Join != nil {
		a.Join.Before, _ = s.admitted(a.Home)
	}
	if t != nil && a.Join == nil && a.Next == "" {
		s.drop(t)
	}
	return a
}

// InvitationRefused is what a computer holding an invitation's code is told
// when the CYFR does not let it in (unanswered).
const InvitationRefused = "This CYFR did not let this computer in. It may be starting again, or too many " +
	"people may be joining at once: try again in a minute. If it still does not, the invitation may have " +
	"been used, cancelled or expired: ask whoever invited you."

// invited is whether the press t answers brought an invitation: the link
// given for it is one. A code its CYFR's entry keeps from an earlier paste
// goes with the first hello all the same (routed), but is no invitation
// this press brought.
func (t *through) invited() bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.role == link.Invite && t.secret != ""
}

// joinAt is the chooser's answer showing this computer's request, under
// the installation key key, to the CYFR at home.
func joinAt(home, key string) answer {
	j, err := joinOf(key)
	if err != nil {
		return answer{Error: "This computer's key for " + home + " cannot be read (" + err.Error() + ")."}
	}
	return answer{Home: home, Join: j}
}

// stoppedAsking is the sentence of an ask at the CYFR at home whose tunnel
// has closed.
func stoppedAsking(home string) string {
	return "This app stopped asking the CYFR at " + home + " to let this computer in. Connect again to ask."
}

// joiningAt is the tunnel joining for the CYFR at home, or nil.
func (s *Service) joiningAt(home string) *through {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.joining != nil && s.joining.home == home {
		return s.joining
	}
	return nil
}

// joiningFor is the tunnel joining when it is the one for the CYFR at
// home that l reaches, l's role and secret given to it, or nil.
func (s *Service) joiningFor(home string, l link.Link) *through {
	reach := l
	reach.Role, reach.Secret = link.Reach, ""
	s.mu.Lock()
	defer s.mu.Unlock()
	t := s.joining
	if t == nil || t.home != home || t.text != reach.String() {
		return nil
	}
	t.give(l)
	return t
}

// unjoin closes the tunnel joining when it is the one for the CYFR at
// home: nothing of that link, its installation key or its role's secret is
// held from here on.
func (s *Service) unjoin(home string) {
	if t := s.joiningAt(home); t != nil {
		s.drop(t)
	}
}

// drop closes t where t is still the tunnel joining; one no longer
// joining was closed by what took its place.
func (s *Service) drop(t *through) {
	s.mu.Lock()
	if s.joining != t {
		s.mu.Unlock()
		return
	}
	s.joining = nil
	s.mu.Unlock()
	t.close()
}

// errJoinEnded is a join ended, however it was, while its tunnel was made.
var errJoinEnded = errors.New("the app stopped asking")

// joinedTo is the tunnel to the CYFR at home for its link l under key: the one
// joining, when it is that same one, or a new one in its place, the one before
// closed. With before, the tunnel of a wait that goes on, it is a new one in
// that one's place, where that one is still joining. The new one is the one
// joining from before its tunnel is made, so whatever ends a join ends it then
// too (through.opened). The link's role and secret are this Connect's.
func (s *Service) joinedTo(home string, l link.Link, key string, before *through) (*through, error) {
	reach := l
	reach.Role, reach.Secret = link.Reach, ""
	s.mu.Lock()
	was := s.joining
	if s.ended || before != nil && was != before {
		s.mu.Unlock()
		return nil, errJoinEnded
	}
	if before == nil && was != nil && was.home == home && was.key == key && was.text == reach.String() {
		was.give(l)
		s.mu.Unlock()
		return was, nil
	}
	t := &through{home: home, text: reach.String(), key: key, host: link.Host(l), role: l.Role, secret: l.Secret}
	s.joining = t
	s.mu.Unlock()
	was.close()
	tun, err := s.Tunnel(reach, key)
	if err != nil {
		s.drop(t)
		return nil, err
	}
	if !t.opened(tun, &http.Client{Transport: s.split(t.host, tun.DialContext)}) {
		return nil, errJoinEnded
	}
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
// the engine's route to it, served now and named in proposal, and a setup
// link's token or an invitation's code for the first hello. Handed
// on, none is held in t any more. With no t it
// changes nothing; a t closed serves no route. The shell asks through t
// too, once that CYFR stops answering it (shell.Config.Ask).
func (t *through) routed(cfg *shell.Config, proposal *Message) error {
	if t == nil {
		return nil
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed {
		return errors.New("this app stopped asking that CYFR")
	}
	route, err := link.ServeSOCKS(t.host, t.tunnel.DialContext)
	if err != nil {
		return err
	}
	t.route = route
	proposal.Proxy = route.Proxy()
	if t.role == link.Setup {
		token := t.secret
		cfg.SetupToken = func(context.Context) (string, http.RoundTripper) { return token, nil }
	}
	cfg.Invitation, cfg.Ask = t.kept, t.tunnel.Ask
	t.role, t.secret, t.kept = link.Reach, "", ""
	return nil
}
