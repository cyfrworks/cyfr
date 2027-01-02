// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package fakehome

import (
	"bytes"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"math"
	"net"
	"net/netip"
	"net/url"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/control/controltest"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
)

// description is what the fake needs of one, which it holds to all of the
// contract.
type description struct {
	HomeID, Folder, Teller string
	// Witness is where its rollback witness is, or nothing where its teller is that.
	Witness string
	// Place is where it asks for a place on another node, or nothing where it has none.
	Place                string
	Host                 string // at the home's socket
	ListenerFD, StatusFD int    // 0 where it is told of none
	Connections          int
	PeerConnections      int
	// Locus is where its runs are, and Builds and Backends where its builds and its
	// programs are, if it has any.
	Locus, Builds, Backends string
	// Replica is how it is claimed in object storage, if it is kept in one.
	Replica *control.Replica
	// Opens is whether a home opens that is told so, where all it names is
	// there: this release opens none whose blobs are in a bucket.
	Opens bool
}

// refused is why a document is no description of a home, by the member that
// is wrong. Of a text that is no document there is no such member.
type refused struct{ names, why string }

func (r *refused) Error() string { return "the description: " + r.names + " " + r.why }

// members are what is left to read of one object.
type members struct {
	of  string // Its name, with a dot, or nothing for the document's.
	all map[string]any
}

func object(of string, value any) members {
	all, ok := value.(map[string]any)
	if !ok {
		panic(&refused{strings.TrimSuffix(of, "."), "is no object"})
	}
	return members{of, all}
}

func (m members) wrong(name, why string) { panic(&refused{m.of + name, why}) }

// may reads the member name, if there is one.
func may[T any](m members, name string, read func(any) (T, bool)) (held T, there bool) {
	value, there := m.all[name]
	if !there {
		return held, false
	}
	delete(m.all, name)
	held, ok := read(value)
	if !ok {
		m.wrong(name, "is not what it is to be")
	}
	return held, true
}

func need[T any](m members, name string, read func(any) (T, bool)) T {
	held, there := may(m, name, read)
	if !there {
		m.wrong(name, "is missing")
	}
	return held
}

// end fails if anything is left.
func (m members) end() {
	for name := range m.all {
		m.wrong(name, "is not a member it has")
	}
}

func anything(value any) (any, bool) { return value, true }

func text(value any) (string, bool) {
	said, ok := value.(string)
	return said, ok && said != ""
}

func flag(value any) (bool, bool) {
	said, ok := value.(bool)
	return said, ok
}

func texts(value any) ([]string, bool) {
	items, ok := value.([]any)
	said := make([]string, len(items))
	for i, item := range items {
		one, is := text(item)
		said[i], ok = one, ok && is
	}
	return said, ok
}

// whole is a number from least to most, written as one.
func whole(least, most int) func(any) (int, bool) {
	return func(value any) (int, bool) {
		said, _ := value.(json.Number)
		number, err := strconv.Atoi(said.String())
		return number, err == nil && least <= number && number <= most
	}
}

func path(value any) (string, bool) {
	said, ok := text(value)
	back := slices.Contains(strings.Split(said, "/"), "..")
	return said, ok && filepath.IsAbs(said) && !back && !strings.Contains(said, "\x00")
}

var isNode = regexp.MustCompile(`^[A-Za-z0-9]{1,64}$`)

func nodeID(value any) (string, bool) {
	said, _ := text(value)
	return said, isNode.MatchString(said)
}

var label = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$`)

func isHost(said string) bool {
	labels := strings.Split(said, ".")
	return len(said) <= 253 && !slices.ContainsFunc(labels, func(one string) bool { return !label.MatchString(one) })
}

func once(all []string) bool {
	return len(all) > 0 && len(slices.Compact(slices.Sorted(slices.Values(all)))) == len(all)
}

func hosts(value any) ([]string, bool) {
	said, ok := texts(value)
	return said, ok && once(said) && !slices.ContainsFunc(said, func(one string) bool { return !isHost(one) })
}

func internal(at netip.Addr) bool {
	at = at.Unmap()
	return at.IsLoopback() || at.IsPrivate() || netip.MustParsePrefix("100.64.0.0/10").Contains(at)
}

func bind(value any) (netip.AddrPort, bool) {
	said, _ := text(value)
	at, err := netip.ParseAddrPort(said)
	return at, err == nil
}

func proxies(value any) ([]string, bool) {
	said, ok := texts(value)
	for i, one := range said {
		at, err := netip.ParseAddr(one)
		ok = ok && err == nil && internal(at)
		said[i] = at.Unmap().String()
	}
	return said, ok && once(said)
}

// segment is one segment of a path: RFC 3986's pchars, one at least.
var segment = regexp.MustCompile(`^([A-Za-z0-9._~!$&'()*+,;=:@-]|%[0-9A-Fa-f]{2})+$`)

// address is an http or https address: a home's, and after it a path that
// ends in no slash where pathToo. It has one spelling, so its scheme's own
// port is not named, nor another with a zero before it.
func address(pathToo bool) func(any) (string, bool) {
	return func(value any) (string, bool) {
		said, _ := text(value)
		scheme, after, _ := strings.Cut(said, "://")
		own, known := map[string]string{"http": "80", "https": "443"}[scheme]
		authority, path, hasPath := strings.Cut(after, "/")
		host, port, hasPort := strings.Cut(authority, ":")
		if hasPort {
			number, err := strconv.ParseUint(port, 10, 16)
			known = known && err == nil && port != own && strconv.FormatUint(number, 10) == port
		}
		held := !slices.ContainsFunc(strings.Split(path, "/"), func(one string) bool { return !segment.MatchString(one) })
		return said, known && isHost(host) && len(said) <= 2_048 && (!hasPath || pathToo && held)
	}
}

// atHostAndPort is a host or an IPv6 address where a Locus is, and a port, with
// nobody it is asked as.
var atHostAndPort = regexp.MustCompile(`^([A-Za-z0-9._-]+|\[[0-9A-Fa-f.]*:[0-9A-Fa-f.:]*\]):[0-9]+$`)

// dialled is that, and the port that is dialled there.
func dialled(value any) (string, bool) {
	said, _ := text(value)
	_, port, _ := net.SplitHostPort(said)
	number, err := strconv.ParseUint(port, 10, 16)
	return said, err == nil && number > 0 && atHostAndPort.MatchString(said)
}

func key(value any) (string, bool) {
	said, ok := text(value)
	return said, ok && !strings.ContainsFunc(said, func(r rune) bool { return r <= ' ' || r > '~' })
}

// secret is 32 bytes in hex, in lower case.
func secret(value any) (string, bool) {
	said, _ := text(value)
	held, err := hex.DecodeString(said)
	return said, err == nil && len(held) == 32 && said == strings.ToLower(said)
}

func certificates(value any) ([]string, bool) {
	said, ok := texts(value)
	for _, one := range said {
		found := 0
		for rest := []byte(one); ; found++ {
			var block *pem.Block
			if block, rest = pem.Decode(rest); block == nil {
				ok = ok && found > 0 && !bytes.Contains(rest, []byte("-----"))
				break
			}
			if _, err := x509.ParseCertificate(block.Bytes); err != nil {
				return said, false
			}
		}
	}
	return said, ok
}

// describes is what the text tells a home of itself, which came by the
// descriptor cameBy, or 0 for a file.
func describes(contract *controltest.Contract, said []byte, cameBy int) (d description, err error) {
	if len(said) > contract.Bounds.DescriptionBytes {
		return d, errors.New("the description is too long")
	}
	whole, err := controltest.Document(said)
	if err != nil {
		return d, fmt.Errorf("the description is no document: %w", err)
	}
	if _, ok := whole.(map[string]any); !ok {
		return d, errors.New("the description is no object")
	}
	defer func() {
		switch why := recover().(type) {
		case nil:
		case *refused:
			err = why
		default:
			panic(why)
		}
	}()
	return reads(contract, object("", whole), cameBy), nil
}

// abroad is an https origin that leads whoever is told it to another computer
// than their own.
func abroad(value any) (string, bool) {
	said, _ := value.(string)
	to, err := url.Parse(said)
	if err != nil || to.Scheme != "https" || said != "https://"+to.Host {
		return "", false
	}
	name := to.Hostname()
	at, err := netip.ParseAddr(name)
	own := name == "localhost" || strings.HasSuffix(name, ".localhost")
	return said, name != "" && !own && (err != nil || at.IsGlobalUnicast())
}

// place is something that only one thing may be at, by the member that names
// it.
type place struct{ name, at string }

func fdPlace(fd int) string { return "fd:" + strconv.Itoa(fd) }

func reads(contract *controltest.Contract, top members, cameBy int) (d description) {
	socket := func(value any) (string, bool) {
		at, ok := path(value)
		return at, ok && len(at) <= contract.Bounds.SocketPathBytes
	}
	descriptor := whole(3, math.MaxInt32)

	need(top, "version", whole(contract.Version, contract.Version))
	d.HomeID = need(top, "home_id", func(value any) (string, bool) {
		id, _ := text(value)
		return id, replica.IsHome(id)
	})
	d.Folder = need(top, "folder", path)
	d.Teller = need(top, "teller", socket)
	need(top, "directory", address(true))

	places := []place{{"teller", d.Teller}}
	if cameBy != 0 {
		places = append(places, place{"--description", fdPlace(cameBy)})
	}
	listeners := object("listeners.", need(top, "listeners", anything))
	var served []string
	listens := false
	each := func(name string, read func(members)) bool {
		value, there := may(listeners, name, anything)
		if !there {
			return false
		}
		listens = true
		one := object("listeners."+name+".", value)
		read(one)
		var names []string
		// By its link the home has a name of its own, which it knows itself.
		if name != "tunnel" {
			names = need(one, "hosts", hosts)
		}
		if name == "home" {
			if len(names) != 1 {
				one.wrong("hosts", "is not the one name the home has there")
			}
			d.Host = names[0]
		}
		one.end()
		for _, host := range names {
			if slices.Contains(served, host) {
				top.wrong("listeners", "has two that serve one name")
			}
		}
		served = append(served, names...)
		return true
	}
	bound := func(m members, held func(netip.Addr) bool) {
		at := need(m, "bind", bind)
		if !held(at.Addr()) {
			m.wrong("bind", "is not an address it may be")
		}
		if at.Port() != 0 {
			places = append(places, place{m.of + "bind", at.String()})
		}
	}
	each("loopback", func(m members) { bound(m, netip.Addr.IsLoopback) })
	proxied := each("proxy", func(m members) { bound(m, internal) })
	each("tunnel", func(m members) {
		need(m, "secret", secret)
		places = append(places, place{m.of + "socket", need(m, "socket", socket)})
	})
	each("home", func(m members) {
		fd, given := may(m, "fd", descriptor)
		at, own := may(m, "socket", socket)
		switch {
		case given && own:
			m.wrong("fd", "is beside a socket")
		case given:
			d.ListenerFD = fd
			places = append(places, place{m.of + "fd", fdPlace(fd)})
		case own:
			places = append(places, place{m.of + "socket", at})
		default:
			m.wrong("socket", "is missing, and so is fd")
		}
	})
	listeners.end()
	if !listens {
		top.wrong("listeners", "has none of them")
	}
	if value, there := may(top, "ways", anything); there {
		m := object("ways.", value)
		may(m, "browser", abroad)
		may(m, "network", abroad)
		m.end()
	}
	if _, trusted := may(top, "trusted_proxies", proxies); trusted != proxied {
		top.wrong("trusted_proxies", "is there without a proxy, or a proxy without it")
	}

	may(top, "private_hosts", hosts)
	if value, there := may(top, "locus", anything); there {
		m := object("locus.", value)
		d.Locus = need(m, "address", dialled)
		need(m, "service", text)
		need(m, "identities", path)
		need(m, "secret", secret)
		d.Builds, _ = may(m, "builds", dialled)
		d.Backends, _ = may(m, "backends", dialled)
		m.end()
	}
	if value, there := may(top, "replica", anything); there {
		m := object("replica.", value)
		d.Replica = &control.Replica{Socket: need(m, "socket", socket), Node: need(m, "node", nodeID)}
		if d.Replica.Standby, _ = may(m, "standby", nodeID); d.Replica.Standby == d.Replica.Node {
			m.wrong("standby", "is the node itself")
		}
		d.Replica.Takeover, _ = may(m, "takeover", text)
		m.end()
		places = append(places, place{"replica.socket", d.Replica.Socket})
	}
	if at, there := may(top, "witness", socket); there {
		d.Witness = at
		places = append(places, place{"witness", at})
	}
	if at, there := may(top, "place", socket); there {
		d.Place = at
		places = append(places, place{"place", at})
	}
	d.Opens = true
	if value, there := may(top, "blobs", anything); there {
		at := blobs(object("blobs.", value), top)
		d.Opens = at == filepath.Join(d.Folder, "blobs")
	}
	d.Connections, d.PeerConnections = contract.Bounds.Connections, contract.Bounds.PeerConnections
	if value, there := may(top, "limits", anything); there {
		m := object("limits.", value)
		if most, there := may(m, "connections", whole(1, 65_536)); there {
			d.Connections, d.PeerConnections = most, min(d.PeerConnections, most)
		}
		if most, there := may(m, "peer_connections", whole(1, 65_536)); there {
			if d.PeerConnections = most; most > d.Connections {
				m.wrong("peer_connections", "is more than a listener has room for")
			}
		}
		m.end()
	}
	if fd, there := may(top, "status_fd", descriptor); there {
		d.StatusFD = fd
		places = append(places, place{"status_fd", fdPlace(fd)})
	}
	may(top, "directory_roots", certificates)
	may(top, "chat_socket_roots", certificates)
	// How often an account is read and how long it is believed. Each is the
	// usual, the most there is, where nothing is said of it.
	poll, polls := may(top, "account_poll_ms", whole(2_000, 300_000))
	if !polls {
		poll = 300_000
	}
	if lasts, there := may(top, "account_freshness_ms", whole(10_000, 86_400_000)); there && lasts < 3*poll {
		top.wrong("account_freshness_ms", "is less than 3 times account_poll_ms")
	}
	may(top, "prism", path)
	may(top, "seed", path)
	may(top, "telegram_api", text)
	may(top, "discord_api", text)
	may(top, "discord_gateway", text)
	may(top, "whatsapp_api", text)
	top.end()
	for i, one := range places {
		if slices.ContainsFunc(places[:i], func(other place) bool { return other.at == one.at }) {
			top.wrong(one.name, "is where another is")
		}
	}
	return d
}

// blobs is the folder the home's blobs are in, or nothing for a bucket.
func blobs(m, top members) string {
	at, folder := may(m, "path", path)
	value, bucket := may(m, "s3", anything)
	if bucket {
		s3 := object("blobs.s3.", value)
		need(s3, "bucket", func(value any) (string, bool) {
			said, _ := text(value)
			return said, 3 <= len(said) && len(said) <= 63 && isHost(said)
		})
		need(s3, "region", func(value any) (string, bool) {
			said, _ := text(value)
			return said, isHost(said) && !strings.Contains(said, ".")
		})
		may(s3, "endpoint", address(false))
		may(s3, "prefix", func(value any) (string, bool) {
			said, _ := text(value)
			return said, !slices.ContainsFunc(strings.Split(said, "/"), func(part string) bool {
				return part == "" || part == "." || part == ".."
			})
		})
		may(s3, "path_style", flag)
		need(s3, "access_key_id", key)
		need(s3, "secret_access_key", key)
		s3.end()
	}
	m.end()
	if folder == bucket {
		top.wrong("blobs", "has no place, or two")
	}
	return at
}
