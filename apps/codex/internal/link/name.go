// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package link owns a server's tunnel key as cyfr keeps it, which the first
// run (`cyfr up`) mints, and the private name and address a server has by the
// key that lasts, which contracts/vectors/link.json holds. It also holds the
// link service, cyfr-link (Serve), and the grammar of the link and of an
// installation's request.
//
// The link service's outbound calls, the whole of the pinned tailcat
// library's network use, are its own inventory:
//   - at every start, a GET of https://tailcat.dev/derpmap.json, Tailscale's
//     relay regions, with the header Tailcat-Mode: server (a DNS lookup;
//     HTTPS_PROXY is honoured); where it gives none, or one that names no relay,
//     the start runs by the map it last gave; none where the operator has a
//     relay of their own (RelayVar), which is then the chosen region below and
//     the only one;
//   - at a start with no region kept (RegionFile), STUN over IPv4 and
//     IPv6 to every region, falling back to an HTTPS /derp/latency-check
//     and an ICMP echo per region;
//   - while it runs, the chosen region alone: its relay on 443 or the port it
//     gives, STUN every 20 to 26 seconds while a peer is connected, and a
//     network check every 5 minutes and on a network change;
//   - after a failed DNS lookup alone, a cloud resolver fallback that can
//     ask 169.254.169.254 on Azure, Hyper-V or old GCP.
//
// Never a control plane, a log upload, an update check or a metrics
// upload: the image builds it with tailcat's build tags, which leave out
// captive portal detection, log upload, client metrics and the port
// mapper. An admitted peer is told the public address and port the relay's
// STUN sees and never this container's own interface addresses
// (tellsNoOwnAddress). The service still answers
// the endpoints a peer advertises, so whether a peer on the server's
// network forms a direct path depends on the peer's end. The library
// registers /debug/pprof and /debug/vars on Go's default mux, which the
// service never serves. On disk it keeps two files, the relay region it
// runs on (RegionFile) and the relay map it was last given beside it, in a
// volume of its own, and it makes no TUN device, route or firewall rule.
package link

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/base32"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"io"
	"net/netip"
	"regexp"
	"strconv"

	"go4.org/mem"
	"tailscale.com/net/tsaddr"
	"tailscale.com/types/key"
)

// KeyVar is the .env name of the tunnel key: its private half and pre-shared
// key, read by the link service alone.
const KeyVar = "CYFR_LINK_KEY"

// Public is a tunnel public key, the X25519 public half.
type Public [32]byte

var (
	publicText  = regexp.MustCompile(`^[0-9a-f]{64}$`)
	keyText     = regexp.MustCompile(`^privkey:([0-9a-f]{64}),psk:([0-9a-f]{64})$`)
	base32Lower = base32.NewEncoding("abcdefghijklmnopqrstuvwxyz234567").WithPadding(base32.NoPadding)
)

// ParsePublic reads a tunnel public key as the home and cyfr-dial name one:
// exactly 64 lowercase hexadecimal digits.
func ParsePublic(text string) (Public, bool) {
	var p Public
	if !publicText.MatchString(text) {
		return p, false
	}
	_, err := hex.Decode(p[:], []byte(text))
	return p, err == nil
}

// String is p as ParsePublic reads it.
func (p Public) String() string { return hex.EncodeToString(p[:]) }

// HomeKey is the public half of the key a server lasts by, which every device
// of it knows it by and which its teller alone uses.
type HomeKey [32]byte

// ParseHomeKey reads a key as String spells it: 32 bytes in unpadded
// base64url, in their one spelling.
func ParseHomeKey(text string) (HomeKey, bool) {
	var k HomeKey
	b, err := base64.RawURLEncoding.Strict().DecodeString(text)
	// The decoder passes over line ends.
	if err != nil || len(b) != len(k) || len(text) != base64.RawURLEncoding.EncodedLen(len(k)) {
		return k, false
	}
	copy(k[:], b)
	return k, true
}

// String is k as a link has it.
func (k HomeKey) String() string { return base64.RawURLEncoding.EncodeToString(k[:]) }

// Name is the server's private name: `h-` and the first 26 characters of
// the lowercase, unpadded base32 (RFC 4648) of the SHA-256 of the key's
// 32 bytes, 130 bits in 28 characters. It stays when the tunnel's key is
// another.
func (k HomeKey) Name() string {
	sum := sha256.Sum256(k[:])
	return "h-" + base32Lower.EncodeToString(sum[:])[:26]
}

// Address is the server's address by its link on port:
// http://<private name>.localhost:<port>, at which the link leads to it on
// whichever computer has the link. On its own machine it is at localhost. It is
// the origin as a browser serialises it, so on port 80, http's default, it has
// no port.
func (k HomeKey) Address(port int) string {
	if port == 80 {
		return "http://" + k.Name() + ".localhost"
	}
	return "http://" + k.Name() + ".localhost:" + strconv.Itoa(port)
}

// Mint is a new tunnel key: CYFR_LINK_KEY's text, the private key and the
// pre-shared key in the text forms the link service reads
// (`privkey:<hex>,psk:<hex>`). The private key is 32
// random bytes clamped as an X25519 node key is, and none that nobody could
// reach (isShut); the pre-shared key is 32 random bytes, never all zero.
func Mint() (string, error) { return mint(rand.Reader) }

func mint(random io.Reader) (string, error) {
	var private, psk [32]byte
	for private == ([32]byte{}) || isShut(private) {
		if _, err := io.ReadFull(random, private[:]); err != nil {
			return "", err
		}
		private[0] &= 248
		private[31] = (private[31] & 127) | 64
	}
	for psk == ([32]byte{}) {
		if _, err := io.ReadFull(random, psk[:]); err != nil {
			return "", err
		}
	}
	return "privkey:" + hex.EncodeToString(private[:]) + ",psk:" + hex.EncodeToString(psk[:]), nil
}

// isShut is whether a server of this private key refuses everybody: tailcat gives
// it an address in the tunnel by the first ten bytes of its public key, and where
// that lies among those by which Tailscale leads to an IPv4 address, as one in
// 65,536 does, its network stack takes no connection for the server itself.
func isShut(private [32]byte) bool {
	public := key.NodePrivateFromRaw32(mem.B(private[:])).Public().Raw32()
	at := tsaddr.TailscaleULARange().Addr().As16()
	copy(at[6:], public[:10])
	return tsaddr.TailscaleViaRange().Contains(netip.AddrFrom16(at))
}

// errKeyText is ParseKey's one refusal. It names the variable and its
// form and never the value, which is the server's tunnel secret.
var errKeyText = errors.New(KeyVar + " is not privkey:<64 hex>,psk:<64 hex> with neither key all zero")

// ParseKey reads CYFR_LINK_KEY's text as Mint writes it: the private key
// and the pre-shared key, 32 bytes each. A zero key of either kind is
// refused: tailcat takes a zero key as "make a new one" at each start,
// which would give the server a new address, or its link a new
// pre-shared key, every time it starts.
func ParseKey(text string) (private, psk [32]byte, err error) {
	m := keyText.FindStringSubmatch(text)
	if m == nil {
		return private, psk, errKeyText
	}
	hex.Decode(private[:], []byte(m[1]))
	hex.Decode(psk[:], []byte(m[2]))
	if private == ([32]byte{}) || psk == ([32]byte{}) {
		return [32]byte{}, [32]byte{}, errKeyText
	}
	return private, psk, nil
}
