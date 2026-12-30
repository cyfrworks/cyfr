// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package place

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/homesock"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// Two nodes speak by a connection of TLS 1.3 at which each shows the one key that the
// other's operator pinned, and by nothing else: no authority, no name, no session of
// before. One connection has one question and its answer. Each of the two is signed
// as well, for the one node it is to, and an answer names the very question.

const (
	// of is what every message here is about, which it is signed with.
	of = "place"
	// speaks is what the two agree to speak (ALPN).
	speaks = "cyfr-place/1"
	// mostSaid is the longest that a question or an answer is.
	mostSaid = 64 << 10
	// atOnce is how many connections are taken at once, and hearsWithin how long each
	// has to say who it is and what it asks.
	atOnce      = 256
	hearsWithin = 5 * time.Second
	// asksWithin is how long an answer may take. Nothing is done for one that comes
	// later: whoever asked is gone.
	asksWithin = 4 * time.Second
)

// The kinds of question there are. Those of one home are about the home, and the others
// about the node. None has the node drain, or be drained: that is its own operator's to
// say, on its own machine.
const (
	asksReport = "report"
	// asksProvision has the home be known by a credential and room be held for it, and
	// asksReserve has room be held for a home that is known by the one of that epoch.
	asksProvision = "provision"
	asksReserve   = "reserve"
	asksRevoke    = "revoke"
	asksRelease   = "release"
	// asksForget has all that the home keeps be deleted, which is removed where it is.
	asksForget = "forget"
	// asksDrained has a node that is drained say so, and changes nothing.
	asksDrained = "drained"
)

// answers is the kind of the answer to a question of the kind.
func answers(kind string) string { return kind + ".answer" }

// ask is what a question says beside its kind and what it is about.
type ask struct {
	// Once is drawn for the question, so that no answer to another is one to it.
	Once string `json:"once"`
	// Term and Epoch count what is said of the home's credential at the node (store.Credential),
	// or are those of the one it has there.
	Term  int64 `json:"term,omitempty"`
	Epoch int64 `json:"epoch,omitempty"`
	// Secret is the credential.
	Secret control.Secret `json:"secret,omitempty"`
	// Memory and Processors are how much there is to be room for, or was, and Pinned
	// is whether it is for a disk that is there already.
	Memory     int64 `json:"memory_bytes,omitempty"`
	Processors int64 `json:"processors,omitempty"`
	Pinned     bool  `json:"pinned,omitempty"`
	// Opening is the last that the home had at the node that asks, or 0 where that one says
	// none. No handover that it signed before it counts any more.
	Opening int64 `json:"opening,omitempty"`
	// Handovers are what the nodes that had the home before signed, for one that knows it
	// by the word of one of them.
	Handovers [][]byte `json:"handovers,omitempty"`
}

// What an answer says that became of it.
const (
	done = "done"
	// behind is that something later was said by the node that asks, or that what counts by
	// now is what is said in another term: Term and Epoch.
	behind = "behind"
	// noRoom is that the node has not as much, and draining that nothing new comes to
	// it.
	noRoom   = "full"
	draining = "draining"
	// own is that the node has the home itself, and others that it is known there by the
	// word of another node than the one that asks. unknown is that it is not known there
	// by the credential of that term and epoch.
	own     = "own"
	others  = "others"
	unknown = "unknown"
	// ending is that its Locus has yet to end what it had of the home, and that nothing
	// is deleted before: it is to be asked again in a moment.
	ending = "ending"
	// failed is any other reason, and Why says it to an operator.
	failed = "failed"
)

// reply is what an answer says.
type reply struct {
	// Asked is the SHA-256 of the question as it was sent.
	Asked string `json:"asked"`
	Is    string `json:"is"`
	Why   string `json:"why,omitempty"`
	Term  int64  `json:"term,omitempty"`
	Epoch int64  `json:"epoch,omitempty"`
	// Host is where the homes of other nodes dial the node's Locus, and Identities who
	// that is.
	Host       string  `json:"host,omitempty"`
	Identities string  `json:"identities,omitempty"`
	Report     *report `json:"report,omitempty"`
}

// report is what a node says of itself, as totals: of what, is not said.
type report struct {
	Address         string          `json:"address"`
	KVM             bool            `json:"kvm"`
	Capacity        int64           `json:"capacity_bytes"`
	Available       int64           `json:"available_bytes"`
	Processors      int64           `json:"cpu_capacity"`
	Active          int64           `json:"active_vms"`
	Reserved        int64           `json:"reserved_bytes"`
	Hibernated      int64           `json:"hibernated_vms"`
	HibernatedBytes int64           `json:"hibernated_bytes"`
	KeptDisks       int64           `json:"kept_disks"`
	DiskFree        int64           `json:"disk_free_bytes"`
	State           store.NodeState `json:"state"`
	Epoch           int64           `json:"report_epoch"`
	At              int64           `json:"reported_at"`
}

// node is the row that the report makes of a node that is known by the key.
func (r report) node(id string, public ed25519.PublicKey) store.Node {
	return store.Node{
		ID: id, Public: public, Address: r.Address, KVM: r.KVM, Capacity: r.Capacity, Available: r.Available, Reserved: r.Reserved,
		Processors: r.Processors, DiskFree: r.DiskFree, Active: r.Active, Hibernated: r.Hibernated, HibernatedBytes: r.HibernatedBytes, KeptDisks: r.KeptDisks,
		State: r.State, Epoch: r.Epoch, At: r.At,
	}
}

// has is why a node that says so of itself is not rid of all it had, or empty.
func (r report) has() string {
	for _, one := range []struct {
		count int64
		of    string
	}{{r.Active, "virtual machines run"}, {r.Hibernated, "are asleep"}, {r.KeptDisks, "disks are kept: each goes with what it is of, once its person's work is elsewhere or removed"}, {r.Reserved, "bytes are promised to homes that were just given a place"}} {
		if one.count != 0 {
			return fmt.Sprintf("%d %s", one.count, one.of)
		}
	}
	return ""
}

// reads into the body what a message says, which has nothing else.
func body(text []byte, into any) error {
	from := json.NewDecoder(bytes.NewReader(text))
	from.DisallowUnknownFields()
	if err := from.Decode(into); err != nil {
		return identity.ErrUnsigned
	}
	if _, err := from.Token(); !errors.Is(err, io.EOF) {
		return identity.ErrUnsigned
	}
	return nil
}

func digest(text []byte) string {
	is := sha256.Sum256(text)
	return hex.EncodeToString(is[:])
}

// says is a message to the node, as it is sent.
func (p *Pool) says(to, kind, about string, what any) ([]byte, error) {
	text, err := json.Marshal(what)
	if err != nil {
		return nil, err
	}
	return p.Key.Sign(identity.Message{From: p.self, To: to, Of: of, Kind: kind, About: about, Body: text})
}

// heard is the message that the text is from the node of that key.
func (p *Pool) heard(text []byte, from string, public ed25519.PublicKey) (identity.Message, error) {
	is, err := identity.Verify(text, p.self, func(id string) (ed25519.PublicKey, bool) { return public, id == from })
	if err == nil && is.Of != of {
		err = identity.ErrUnsigned
	}
	return is, err
}

// asks has the node be asked, and is what it answers in time. This node asks itself the
// same way, but for the connection.
func (p *Pool) asks(ctx context.Context, node, kind, about string, q ask) (is reply, err error) {
	ctx, over := context.WithTimeout(ctx, asksWithin)
	defer over()
	var once [16]byte
	_, _ = rand.Read(once[:]) // It never fails.
	q.Once = hex.EncodeToString(once[:])
	text, err := p.says(node, kind, about, q)
	if err != nil {
		return is, err
	}
	var said []byte
	public := p.Key.Public()
	if node == p.self {
		said, err = p.replies(ctx, text, node, public)
	} else {
		if public, err = p.Rows.Trusted(node); err == nil {
			said, err = p.sends(ctx, node, text)
		}
	}
	if err != nil {
		return is, fmt.Errorf("the node %s: %w", node, err)
	}
	message, err := p.heard(said, node, public)
	if err == nil {
		err = body(message.Body, &is)
	}
	if err != nil || message.Kind != answers(kind) || message.About != about || is.Asked != digest(text) {
		return reply{}, fmt.Errorf("the node %s: %w", node, identity.ErrUnsigned)
	}
	return is, nil
}

// errSelf is of a connection by which this node would speak with itself.
var errSelf = errors.New("it is this node itself")

// errNowhere is of a node whose operator here has not said where it is asked.
var errNowhere = errors.New("nobody said where it is asked: `cyfr-hostd node trust NODE KEY --at HOST:PORT` does")

// sends has the text be sent to the node, and is the text it answers.
func (p *Pool) sends(ctx context.Context, node string, text []byte) ([]byte, error) {
	dials, err := p.dials(node)
	if err != nil {
		return nil, err
	}
	raw, err := new(net.Dialer).DialContext(ctx, "tcp", dials)
	if err != nil {
		return nil, err
	}
	defer raw.Close()
	defer context.AfterFunc(ctx, func() { _ = raw.Close() })()
	conn := tls.Client(raw, p.secured(func(id string) error {
		if id != node {
			return fmt.Errorf("another node answers there: %w", store.ErrUntrusted)
		}
		return nil
	}))
	if err := conn.HandshakeContext(ctx); err != nil {
		return nil, err
	}
	if _, err := conn.Write(homesock.WithLength(text)); err != nil {
		return nil, err
	}
	return homesock.ReadText(conn, mostSaid)
}

func (p *Pool) dials(node string) (string, error) {
	all, err := p.Rows.Nodes()
	if err != nil {
		return "", err
	}
	for _, one := range all {
		if one.ID == node {
			if one.Dials == "" {
				return "", errNowhere
			}
			return one.Dials, nil
		}
	}
	return "", store.ErrUntrusted
}

// secured is how the two ends of a connection are held to who they are. is has the
// last word of the node that was found at the other end, which is trusted then by the
// very key that it showed.
func (p *Pool) secured(is func(id string) error) *tls.Config {
	return &tls.Config{
		MinVersion: tls.VersionTLS13, MaxVersion: tls.VersionTLS13, NextProtos: []string{speaks},
		Certificates: []tls.Certificate{p.shows}, ClientAuth: tls.RequireAnyClientCert,
		// Whose key it is, is asked of hostd.db and of nobody else (VerifyConnection).
		// There is no authority that would know, and a name says nothing.
		InsecureSkipVerify: true, SessionTicketsDisabled: true,
		VerifyConnection: func(state tls.ConnectionState) error {
			if state.NegotiatedProtocol != speaks {
				return identity.ErrUnshown
			}
			shown, err := identity.Shown(state)
			if err != nil {
				return err
			}
			id := identity.IDOf(shown)
			if id == p.self {
				// A hostd.db that was another node's may trust this one's key.
				return errSelf
			}
			known, err := p.Rows.Trusted(id)
			if errors.Is(err, store.ErrUntrusted) {
				p.stranger(id)
			}
			if err == nil && !known.Equal(shown) {
				err = store.ErrUntrusted
			}
			if err != nil {
				return err
			}
			return is(id)
		},
	}
}

// serves answers the other nodes at the listener, until that is closed.
func (p *Pool) serves(ctx context.Context, listener net.Listener) {
	config := p.secured(func(string) error { return nil })
	places := make(chan struct{}, atOnce)
	for {
		select {
		case places <- struct{}{}:
		case <-ctx.Done():
			return
		}
		raw, err := listener.Accept()
		if errors.Is(err, net.ErrClosed) {
			return
		}
		if err != nil {
			<-places
			time.Sleep(homesock.AcceptAgain)
			continue
		}
		p.all.Go(func() {
			defer func() { <-places }()
			defer raw.Close()
			defer context.AfterFunc(ctx, func() { _ = raw.Close() })()
			p.answers(ctx, tls.Server(raw, config))
		})
	}
}

// answers answers the one question that a node asks by the connection. What is none,
// or not from the node that is connected, is not answered.
func (p *Pool) answers(ctx context.Context, conn *tls.Conn) {
	_ = conn.SetDeadline(time.Now().Add(hearsWithin))
	if conn.HandshakeContext(ctx) != nil {
		return
	}
	text, err := homesock.ReadText(conn, mostSaid)
	if err != nil {
		return
	}
	public, err := identity.Shown(conn.ConnectionState())
	if err != nil {
		return
	}
	until := time.Now().Add(asksWithin)
	_ = conn.SetDeadline(until)
	ctx, over := context.WithDeadline(ctx, until)
	defer over()
	// Whoever asked says nothing more: what is read next is that they are gone, and
	// nothing is done for them then that has not begun.
	go func() {
		_, _ = conn.Read(make([]byte, 1))
		over()
	}()
	said, err := p.replies(ctx, text, identity.IDOf(public), public)
	if err != nil {
		return
	}
	_, _ = conn.Write(homesock.WithLength(said))
}

// replies is the answer to the question that the node asks.
func (p *Pool) replies(ctx context.Context, text []byte, from string, public ed25519.PublicKey) ([]byte, error) {
	message, err := p.heard(text, from, public)
	var q ask
	if err == nil {
		err = body(message.Body, &q)
	}
	if err != nil {
		p.once("unsigned "+from, "what a node asks is not signed by it for this node, and is not heeded", "node", from)
		return nil, err
	}
	if p.runs == nil {
		return nil, errRunsNone
	}
	is := p.runs.does(ctx, message.Kind, message.About, from, public, q)
	is.Asked = digest(text)
	return p.says(from, answers(message.Kind), message.About, is)
}
