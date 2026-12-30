// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

import (
	"bytes"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"

	"github.com/tailscale/tailcat"
	"tailscale.com/types/key"
)

// Version is the link's version, which an address or wire that differs
// from tailcat v0.8.0's raises.
const Version = 1

// The roles a link can add to reaching: a setup link carries the setup
// token, an invitation the invitation's code. A link with neither only
// reaches.
const (
	Reach  Role = ""
	Setup  Role = "setup"
	Invite Role = "invite"
)

// Role is what a link does beyond reaching its server.
type Role string

// Link is a server's link,
// cyfr://link/<version>/<port>/<tailcat address>[/setup|/invite][#<secret>]:
// the port its private address carries, its tailcat address in the
// self-contained form with the relay region inside, and the role and
// its secret, if any. contracts/vectors/link.json holds its parses and
// refusals.
type Link struct {
	Port    int
	Tailcat tailcat.Addr
	Role    Role
	Secret  string
}

// ErrNewer is the refusal of a link of a higher version than this
// build reads: the CYFR application that made it is newer.
var ErrNewer = errors.New("the link is for a newer CYFR application")

// errNotALink is every other refusal; its text names what is wrong and
// never quotes the link, which carries the server's pre-shared key and
// may carry a setup token.
var errNotALink = errors.New("not a CYFR link")

const scheme = "cyfr://link/"

var (
	versionText = regexp.MustCompile(`^[1-9][0-9]*$`)
	portText    = regexp.MustCompile(`^[1-9][0-9]{0,4}$`)
	tailcatText = regexp.MustCompile(`^tc[A-Za-z0-9_-]+$`)
	tokenText   = regexp.MustCompile(`^[0-9a-f]{64}$`)
	codeText    = regexp.MustCompile(`^[A-Za-z0-9_-]{43}$`)
)

// String is the link's text.
func (l Link) String() string {
	var b strings.Builder
	b.WriteString(scheme)
	b.WriteString(strconv.Itoa(Version))
	b.WriteString("/")
	b.WriteString(strconv.Itoa(l.Port))
	b.WriteString("/")
	b.WriteString(string(l.Tailcat))
	if l.Role != Reach {
		b.WriteString("/")
		b.WriteString(string(l.Role))
		b.WriteString("#")
		b.WriteString(l.Secret)
	}
	return b.String()
}

// Public is the server's tunnel public key, read from the link's own
// tailcat address: the key the private name is derived from. It is
// meaningful for a link ParseLink answered or one made from a running
// server's address.
func (l Link) Public() Public {
	ci, err := tailcat.ParseAddr(l.Tailcat)
	if err != nil {
		return Public{}
	}
	return Public(ci.ServerPublic.Raw32())
}

// ParseLink reads a link's text. A link of a higher version is refused
// with ErrNewer whatever follows its version; every other refusal is
// not a link.
func ParseLink(text string) (Link, error) {
	var l Link
	rest, ok := strings.CutPrefix(text, scheme)
	if !ok {
		return l, refuse("it does not begin " + scheme)
	}
	version, rest, ok := strings.Cut(rest, "/")
	if !ok || !versionText.MatchString(version) {
		return l, refuse("its version is not a number")
	}
	if version != strconv.Itoa(Version) {
		return l, ErrNewer
	}
	body, secret, hasSecret := strings.Cut(rest, "#")
	parts := strings.Split(body, "/")
	if len(parts) < 2 || len(parts) > 3 {
		return l, refuse("it has not a port and an address and at most a role")
	}
	if !portText.MatchString(parts[0]) {
		return l, refuse("its port is not a port")
	}
	l.Port, _ = strconv.Atoi(parts[0])
	if l.Port > 65535 {
		return l, refuse("its port is not a port")
	}
	if err := selfContained(parts[1]); err != nil {
		return l, err
	}
	l.Tailcat = tailcat.Addr(parts[1])
	if len(parts) == 3 {
		if l.Role = Role(parts[2]); l.Role == Reach {
			return l, refuse("its role is neither setup nor invite")
		}
	}
	switch l.Role {
	case Reach:
		if hasSecret {
			return l, refuse("it carries a secret and no role")
		}
	case Setup:
		if !hasSecret || !tokenText.MatchString(secret) {
			return l, refuse("its setup token is not 64 lowercase hexadecimal digits")
		}
	case Invite:
		if !hasSecret || !inviteCode(secret) {
			return l, refuse("its invitation code is not 32 bytes of unpadded base64url")
		}
	default:
		return l, refuse("its role is neither setup nor invite")
	}
	l.Secret = secret
	return l, nil
}

// selfContained reports why text is not a tailcat address in the form a
// link carries: one that decodes, names its server's key and pre-shared
// key, and holds its relay region itself rather than a region's number,
// which would make each client fetch Tailscale's region list first.
func selfContained(text string) error {
	if !tailcatText.MatchString(text) {
		return refuse("its address is not a tailcat address")
	}
	ci, err := tailcat.ParseAddr(tailcat.Addr(text))
	if err != nil {
		return refuse("its address is not a tailcat address")
	}
	if ci.ServerPublic.IsZero() || ci.PresharedKey.IsZero() {
		return refuse("its address names no server key or no pre-shared key")
	}
	if len(ci.Region) == 0 {
		return refuse("its address names a relay region by number")
	}
	return nil
}

// inviteCode is whether text is an invitation's code as a CYFR spells it:
// 32 bytes in unpadded base64url, in their one spelling.
func inviteCode(text string) bool {
	if !codeText.MatchString(text) {
		return false
	}
	b, err := base64.RawURLEncoding.Strict().DecodeString(text)
	return err == nil && len(b) == 32
}

// InvitePath is what follows a CYFR's address in an invitation at that
// address, as a CYFR makes its browser's: the code comes after
// it, in the fragment.
const InvitePath = "/invite#"

// InvitationAt reads text as an invitation at a CYFR's address, an http or
// https origin followed by InvitePath and the code (inviteCode): the origin
// as written, its code, and whether text is one. Shaped is whether text
// names an invitation at an address at all, whole or not; the origin is
// for the caller to read as a CYFR's address.
func InvitationAt(text string) (origin, code string, shaped, ok bool) {
	t := strings.TrimSpace(text)
	i := strings.Index(t, InvitePath)
	lower := strings.ToLower(t)
	if i <= 0 || !strings.HasPrefix(lower, "https://") && !strings.HasPrefix(lower, "http://") {
		return "", "", false, false
	}
	origin, code = t[:i], t[i+len(InvitePath):]
	if !inviteCode(code) {
		return "", "", true, false
	}
	return origin, code, true, true
}

func refuse(why string) error { return fmt.Errorf("%w: %s", errNotALink, why) }

// The control channel, cyfr-link-control/v1: one WebSocket from the link
// service to ControlPath on the endpoint's tunnel listener, offering
// ControlProtocol and carrying CYFR_LINK_SECRET in SecretHeader and no
// PeerHeader. Every other request the service sends there carries exactly
// one PeerHeader, the tunnel peer's public key in 64 lowercase hex.
// contracts/vectors/link.json pins the names and the messages.
const (
	ControlPath     = "/link/control"
	ControlProtocol = "cyfr-link-control/v1"
	SecretHeader    = "X-Cyfr-Link-Secret"
	PeerHeader      = "X-Cyfr-Link-Peer"
	// ConnectionsHeader comes with the answer that opens the channel: how
	// many connections the endpoint takes of the service at once.
	ConnectionsHeader = "X-Cyfr-Link-Connections"
)

// The paths a peer reaches the server by, as peers reports them.
const (
	Direct = "direct"
	Relay  = "relay"
	// Away is a peer still admitted that was not heard from of late, as one
	// whose app closed (pathOf).
	Away = "away"
)

// The service's messages: its link when the channel opens, a key to
// admit, and the peers it holds every PeersEvery and on change, each key
// with its path at the same index.
type (
	linkMessage struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	admitMessage struct {
		Type string `json:"type"`
		Key  string `json:"key"`
	}
	peersMessage struct {
		Type  string   `json:"type"`
		Keys  []string `json:"keys"`
		Paths []string `json:"paths"`
	}
)

// endpointMessage is one of the endpoint's: the answer to an admit, or a
// key to drop.
type endpointMessage struct {
	Type  string `json:"type"`
	Key   string `json:"key"`
	Admit *bool  `json:"admit,omitempty"`
}

var errMessage = errors.New("not a " + ControlProtocol + " message from the endpoint")

// readEndpointMessage reads one of the endpoint's messages:
// {"type":"answer","key":k,"admit":bool} or {"type":"drop","key":k}, with
// no other field.
func readEndpointMessage(b []byte) (endpointMessage, key.NodePublic, error) {
	var m endpointMessage
	d := json.NewDecoder(bytes.NewReader(b))
	d.DisallowUnknownFields()
	if err := d.Decode(&m); err != nil || d.More() {
		return m, key.NodePublic{}, errMessage
	}
	k, ok := nodeKey(m.Key)
	switch {
	case !ok:
		return m, k, errMessage
	case m.Type == "answer" && m.Admit != nil, m.Type == "drop" && m.Admit == nil:
		return m, k, nil
	}
	return m, k, errMessage
}

// hexKey is k as the control channel and PeerHeader carry it.
func hexKey(k key.NodePublic) string {
	raw := k.Raw32()
	return hex.EncodeToString(raw[:])
}

// nodeKey reads a key as hexKey spells it.
func nodeKey(text string) (key.NodePublic, bool) {
	var k key.NodePublic
	if _, ok := ParsePublic(text); !ok {
		return k, false
	}
	return k, k.UnmarshalText([]byte("nodekey:"+text)) == nil
}
