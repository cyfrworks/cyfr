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
	"io"
	"math"
	"net/netip"
	"net/url"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/cyfrworks/cyfr/enterprise/internal/control/controltest"
)

// description is what the fake needs of one, which it holds to all of the
// contract.
type description struct {
	HomeID, Folder, Teller string
	Host                   string // at the home's socket
	ListenerFD, StatusFD   int    // 0 where it is told of none
	Connections            int
	PeerConnections        int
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

// address is an http or https address: a home's, and a path that ends in no
// slash if it may have one.
func address(pathToo bool) func(any) (string, bool) {
	return func(value any) (string, bool) {
		said, _ := text(value)
		at, err := url.Parse(said)
		if err != nil || at.Scheme != "http" && at.Scheme != "https" || !isHost(at.Hostname()) {
			return said, false
		}
		held := at.User == nil && !strings.ContainsAny(said, "?#") && !strings.HasSuffix(said, "/")
		return said, held && (pathToo || at.Path == "")
	}
}

func inTheClear(value any) (string, bool) {
	said, _ := text(value)
	at, err := url.Parse(said)
	return said, err == nil && at.Scheme == "http" && at.Host != ""
}

func key(value any) (string, bool) {
	said, ok := text(value)
	return said, ok && !strings.ContainsFunc(said, func(r rune) bool { return r <= ' ' || r > '~' })
}

func secret(value any) (string, bool) {
	said, _ := text(value)
	held, err := hex.DecodeString(said)
	return said, err == nil && len(held) == 32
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

// document reads one JSON document whole, in which no object has a member
// twice.
func document(bytesOf []byte) (any, error) {
	tokens := json.NewDecoder(bytes.NewReader(bytesOf))
	tokens.UseNumber()
	held, err := value(tokens)
	if err != nil {
		return nil, err
	}
	if _, err := tokens.Token(); !errors.Is(err, io.EOF) {
		return nil, errors.New("something follows it")
	}
	return held, nil
}

func value(tokens *json.Decoder) (any, error) {
	token, err := tokens.Token()
	if err != nil {
		return nil, err
	}
	switch token {
	case json.Delim('{'):
		all := map[string]any{}
		for tokens.More() {
			name, err := tokens.Token()
			if err != nil {
				return nil, err
			}
			if _, twice := all[name.(string)]; twice {
				return nil, errors.New("a member is there twice")
			}
			if all[name.(string)], err = value(tokens); err != nil {
				return nil, err
			}
		}
		_, err := tokens.Token()
		return all, err
	case json.Delim('['):
		all := []any{}
		for tokens.More() {
			one, err := value(tokens)
			if err != nil {
				return nil, err
			}
			all = append(all, one)
		}
		_, err := tokens.Token()
		return all, err
	default:
		return token, nil
	}
}

// describes is what the text tells a home of itself, which came by the
// descriptor cameBy, or 0 for a file.
func describes(contract *controltest.Contract, said []byte, cameBy int) (d description, err error) {
	if len(said) > contract.Bounds.DescriptionBytes {
		return d, errors.New("the description is too long")
	}
	whole, err := document(said)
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
		return id, regexp.MustCompile(`^[a-z2-7]{16}$`).MatchString(id)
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
	each := func(name string, read func(members)) bool {
		value, there := may(listeners, name, anything)
		if !there {
			return false
		}
		one := object("listeners."+name+".", value)
		read(one)
		names := need(one, "hosts", hosts)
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
	if len(served) == 0 {
		top.wrong("listeners", "has none of them")
	}
	if _, trusted := may(top, "trusted_proxies", proxies); trusted != proxied {
		top.wrong("trusted_proxies", "is there without a proxy, or a proxy without it")
	}

	may(top, "private_hosts", hosts)
	if value, there := may(top, "locus", anything); there {
		m := object("locus.", value)
		need(m, "worker", inTheClear)
		need(m, "service", text)
		need(m, "host_api", inTheClear)
		at := need(m, "host_bind", bind)
		need(m, "secret", secret)
		if !internal(at.Addr()) {
			m.wrong("host_bind", "is not an address of a network of its own")
		}
		places = append(places, place{"locus.host_bind", at.String()})
		m.end()
	}
	if value, there := may(top, "blobs", anything); there {
		blobs(object("blobs.", value), top)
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
	may(top, "prism", path)
	may(top, "seed", path)
	may(top, "telegram_api", text)
	top.end()
	for i, one := range places {
		if slices.ContainsFunc(places[:i], func(other place) bool { return other.at == one.at }) {
			top.wrong(one.name, "is where another is")
		}
	}
	return d
}

func blobs(m, top members) {
	_, folder := may(m, "path", path)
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
}
