// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package guard

import (
	"bytes"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"slices"
	"strings"
	"testing"
	"time"
)

// u16 is v in two bytes, and vec b after its length in size bytes.
func u16(v int) []byte { return []byte{byte(v >> 8), byte(v)} }

func vec(size int, b ...byte) []byte {
	out := make([]byte, size)
	for i, n := size-1, len(b); i >= 0; i, n = i-1, n>>8 {
		out[i] = byte(n)
	}
	return append(out, b...)
}

func join(parts ...[]byte) []byte { return slices.Concat(parts...) }

func extension(kind int, data ...byte) []byte { return join(u16(kind), vec(2, data...)) }

// asks is a server_name extension of one entry of type 0 for each name.
func asks(names ...string) []byte {
	var list []byte
	for _, n := range names {
		list = append(append(list, 0), vec(2, []byte(n)...)...)
	}
	return extension(extensionServerName, vec(2, list...)...)
}

// hello is a ClientHello of these extensions, its message without records.
func hello(extensions ...[]byte) []byte {
	return message(handshakeClientHello, join([]byte{3, 3}, make([]byte, 32), vec(1, make([]byte, 32)...), vec(2, 0x13, 0x01), vec(1, 0),
		vec(2, join(extensions...)...)))
}

func message(kind byte, body []byte) []byte { return join([]byte{kind}, vec(3, body...)) }

func record(kind byte, content []byte) []byte { return join([]byte{kind, 3, 1}, vec(2, content...)) }

// inRecords is a message in handshake records of at most size bytes each.
func inRecords(m []byte, size int) []byte {
	var out []byte
	for chunk := range slices.Chunk(m, size) {
		out = append(out, record(recordHandshake, chunk)...)
	}
	return out
}

// goHello is the first message of Go's own client for name.
func goHello(t testing.TB, name string) []byte {
	t.Helper()
	near, far := net.Pipe()
	defer near.Close()
	defer far.Close()
	go func() { _ = tls.Client(near, &tls.Config{ServerName: name, InsecureSkipVerify: true}).Handshake() }()
	_ = far.SetDeadline(time.Now().Add(10 * time.Second))
	h, err := readClientHello(far)
	if err != nil {
		t.Fatalf("Go's ClientHello for %s: %v", name, err)
	}
	return h.records
}

// goAsked is the name Go's own server takes of a client's first bytes, and
// whether it took them for a ClientHello.
func goAsked(stream []byte) (name string, ok bool) {
	conn := &played{Reader: bytes.NewReader(stream)}
	_ = tls.Server(conn, &tls.Config{GetConfigForClient: func(h *tls.ClientHelloInfo) (*tls.Config, error) {
		name, ok = h.ServerName, true
		return nil, errors.New("read")
	}}).Handshake()
	return name, ok
}

// played is a connection that answers what it holds and takes anything.
type played struct {
	io.Reader
	net.Conn
}

func (p *played) Read(b []byte) (int, error)     { return p.Reader.Read(b) }
func (*played) Write(b []byte) (int, error)      { return len(b), nil }
func (*played) Close() error                     { return nil }
func (*played) SetDeadline(time.Time) error      { return nil }
func (*played) SetReadDeadline(time.Time) error  { return nil }
func (*played) SetWriteDeadline(time.Time) error { return nil }

// A ClientHello's one name is read in lowercase however its records split
// it, and its records are taken byte for byte with nothing past them.
func TestAClientHellosNameIsReadHoweverItsRecordsSplitIt(t *testing.T) {
	const after = "what the client sends next"
	whole := goHello(t, "api.example.com")
	real := whole[recordHeaderBytes:]
	for name, m := range map[string][]byte{
		"Go's own":            real,
		"in capitals":         hello(asks("API.Example.COM")),
		"beside others":       hello(extension(0x0a0a), extension(10, 0, 2, 0, 29), asks("api.example.com"), extension(0x1a1a, 0)),
		"with an underscore":  hello(asks("_dmarc.example.com")),
		"of a post-quantum's": hello(asks("api.example.com"), extension(51, make([]byte, 1300)...)),
	} {
		want := "api.example.com"
		if name == "with an underscore" {
			want = "_dmarc.example.com"
		}
		for _, size := range []int{1, 3, 4, 5, 63, 512, maxPlainRecord} {
			stream := inRecords(m, size)
			if len(stream) > maxHelloBytes {
				continue
			}
			r := strings.NewReader(string(stream) + after)
			got, err := readClientHello(r)
			rest, _ := io.ReadAll(r)
			if err != nil || got.name != want || !bytes.Equal(got.records, stream) || string(rest) != after {
				t.Errorf("%s in records of %d: %q, %v, %d of %d bytes, then %q", name, size, got.name, err, len(got.records), len(stream), rest)
			}
		}
	}
}

// What is not one ClientHello asking for one hostname is refused.
func TestWhatNamesNoOneHostIsRefused(t *testing.T) {
	ok := hello(asks("api.example.com"))
	entry := func(kind byte, name string) []byte { return join([]byte{kind}, vec(2, []byte(name)...)) }
	list := func(entries ...[]byte) []byte { return extension(extensionServerName, vec(2, join(entries...)...)...) }
	noExtensions := message(handshakeClientHello, join([]byte{3, 3}, make([]byte, 32), vec(1), vec(2, 0x13, 1), vec(1, 0)))
	body := func(b []byte) []byte { return inRecords(message(handshakeClientHello, b), maxPlainRecord) }
	head := join([]byte{3, 3}, make([]byte, 32))
	named := vec(2, asks("api.example.com")...)
	for why, stream := range map[string][]byte{
		"nothing":                    nil,
		"HTTP":                       []byte("GET / HTTP/1.1\r\nHost: api.example.com\r\n\r\n"),
		"SSH":                        []byte("SSH-2.0-OpenSSH_9.9\r\n"),
		"HTTP/2 in the clear":        []byte("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"),
		"SSL 2's ClientHello":        {0x80, 0x2e, 1, 3, 1, 0, 0x15, 0, 0, 0, 0x10},
		"another major version":      append([]byte{22, 2, 0}, vec(2, ok...)...),
		"an alert first":             join(record(recordAlert, []byte{1, 0}), inRecords(ok, 512)),
		"application data first":     record(recordApplicationData, ok),
		"a ServerHello":              inRecords(message(handshakeServerHello, ok[4:]), 512),
		"an empty record":            join(record(recordHandshake, nil), inRecords(ok, 512)),
		"another record in between":  join(record(recordHandshake, ok[:20]), record(recordChangeCipherSpec, []byte{1}), record(recordHandshake, ok[20:])),
		"a message after it":         record(recordHandshake, join(ok, ok)),
		"a byte after it":            record(recordHandshake, join(ok, []byte{0})),
		"a record too long":          join([]byte{22, 3, 1, 0x40, 1}, make([]byte, maxPlainRecord+1)),
		"a message too long":         record(recordHandshake, []byte{handshakeClientHello, 0xff, 0xff, 0xff}),
		"more than the bound":        inRecords(hello(asks("api.example.com"), extension(21, make([]byte, maxHelloBytes)...)), 4096),
		"more in tiny records":       inRecords(hello(asks("api.example.com"), extension(21, make([]byte, maxHelloBytes/4)...)), 1),
		"no extensions":              inRecords(noExtensions, 512),
		"no server name":             inRecords(hello(extension(10, 0, 2, 0, 29)), 512),
		"an empty server name":       inRecords(hello(asks("")), 512),
		"an empty list":              inRecords(hello(list()), 512),
		"an empty extension":         inRecords(hello(extension(extensionServerName)), 512),
		"two hosts":                  inRecords(hello(asks("api.example.com", "other.example.com")), 512),
		"the same host twice":        inRecords(hello(asks("api.example.com", "api.example.com")), 512),
		"another kind of name":       inRecords(hello(list(entry(1, "api.example.com"))), 512),
		"another kind beside a host": inRecords(hello(list(entry(0, "api.example.com"), entry(1, "x"))), 512),
		"two server_name extensions": inRecords(hello(asks("api.example.com"), asks("other.example.com")), 512),
		"another extension twice":    inRecords(hello(asks("api.example.com"), extension(43), extension(43)), 512),
		"bytes after the list":       inRecords(hello(extension(extensionServerName, append(vec(2, entry(0, "api.example.com")...), 0)...)), 512),
		"bytes after the entry":      inRecords(hello(list(entry(0, "api.example.com"), []byte{0})), 512),
		"an encrypted hello":         inRecords(hello(asks("api.example.com"), extension(extensionEncryptedHello, 0)), 512),
		"an encrypted name":          inRecords(hello(asks("api.example.com"), extension(extensionEncryptedName, 0)), 512),
		"an IPv4 address":            inRecords(hello(asks("93.184.216.34")), 512),
		"an IPv6 address":            inRecords(hello(asks("2606:4700::1111")), 512),
		"an IPv6 in brackets":        inRecords(hello(asks("[2606:4700::1111]")), 512),
		"a wildcard":                 inRecords(hello(asks("*.example.com")), 512),
		"a trailing dot":             inRecords(hello(asks("api.example.com.")), 512),
		"a NUL within":               inRecords(hello(asks("api.example.com\x00.other.example.com")), 512),
		"a NUL after":                inRecords(hello(asks("api.example.com\x00")), 512),
		"a space":                    inRecords(hello(asks(" api.example.com")), 512),
		"a port":                     inRecords(hello(asks("api.example.com:443")), 512),
		"a letter that lowers to k":  inRecords(hello(asks("\u212aey.example.com")), 512),
		"a name too long":            inRecords(hello(asks(strings.Repeat("a.", 127)+"a")), 512),
		"a session id of 33":         body(join(head, vec(1, make([]byte, 33)...), vec(2, 0x13, 1), vec(1, 0), named)),
		"no cipher suite":            body(join(head, vec(1), vec(2), vec(1, 0), named)),
		"half a cipher suite":        body(join(head, vec(1), vec(2, 0x13), vec(1, 0), named)),
		"no compression":             body(join(head, vec(1), vec(2, 0x13, 1), vec(1), named)),
		"SSL 2 within":               body(join([]byte{2, 0}, make([]byte, 32), vec(1), vec(2, 0x13, 1), vec(1, 0), named)),
		"bytes after the extensions": body(join(head, vec(1), vec(2, 0x13, 1), vec(1, 0), named, []byte{0})),
		"extensions cut short":       body(join(head, vec(1), vec(2, 0x13, 1), vec(1, 0), u16(len(named)+7), named[2:])),
	} {
		if got, err := readClientHello(bytes.NewReader(stream)); err == nil {
			t.Errorf("%s was taken for %q", why, got.name)
		}
	}
	// The bound is of what is read as well as of what is taken.
	endless := &counted{r: io.MultiReader(bytes.NewReader(record(recordHandshake, []byte{handshakeClientHello, 0, 0x3f, 0xf0})), &repeated{record(recordHandshake, []byte{0})})}
	if _, err := readClientHello(endless); err == nil || endless.n > maxHelloBytes+recordHeaderBytes {
		t.Errorf("a ClientHello without end was read for %d bytes: %v", endless.n, err)
	}
}

// repeated answers b over and over; counted counts what is read of r.
type repeated struct{ b []byte }

func (r *repeated) Read(p []byte) (int, error) {
	n := copy(p, r.b)
	r.b = append(slices.Clone(r.b[n:]), r.b[:n]...)
	return n, nil
}

type counted struct {
	r io.Reader
	n int
}

func (c *counted) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	c.n += n
	return n, err
}

// sameReading holds the guard's reading of stream to Go's own server's: what
// the guard takes, that server reads as asking for the same name.
func sameReading(t *testing.T, stream []byte) {
	t.Helper()
	got, err := readClientHello(bytes.NewReader(stream))
	if err != nil {
		return
	}
	if !bytes.HasPrefix(stream, got.records) || len(got.records) > maxHelloBytes {
		t.Fatalf("%x: the records taken are not the stream's own", stream)
	}
	if name, ok := goAsked(stream); ok && strings.ToLower(name) != got.name {
		t.Fatalf("%x asks for %q, and Go's server reads %q", stream, got.name, name)
	}
}

// No cut and no changed byte of a ClientHello makes the guard read another
// name than a server does.
func TestAChangedClientHelloIsRefusedOrReadAsAServerReadsIt(t *testing.T) {
	for _, stream := range [][]byte{goHello(t, "api.example.com"), inRecords(hello(asks("api.example.com"), extension(43, 2, 3, 4)), 7)} {
		if _, ok := goAsked(stream); !ok {
			t.Fatalf("Go's server does not take the control: %x", stream)
		}
		for cut := range stream {
			if got, err := readClientHello(bytes.NewReader(stream[:cut])); err == nil {
				t.Fatalf("its first %d bytes were taken for %q", cut, got.name)
			}
		}
		for i := range stream {
			for _, b := range []byte{0, 1, 0x7f, 0x80, 0xff, stream[i] ^ 0x20, stream[i] + 1, stream[i] - 1} {
				changed := slices.Clone(stream)
				changed[i] = b
				sameReading(t, changed)
			}
		}
	}
}

func FuzzReadClientHello(f *testing.F) {
	f.Add(goHello(f, "api.example.com"))
	f.Add(inRecords(hello(asks("api.example.com"), extension(43, 2, 3, 4)), 7))
	f.Add([]byte("GET / HTTP/1.1\r\n\r\n"))
	f.Fuzz(func(t *testing.T, stream []byte) { sameReading(t, stream) })
}

// A server's answer is read as far as says whether it asks for the
// ClientHello again, however its records split it, and no further.
func TestAServersAnswerSaysWhetherItAsksAgain(t *testing.T) {
	answer := func(random []byte) []byte {
		return message(handshakeServerHello, join([]byte{3, 3}, random, vec(1), []byte{0x13, 1, 0}, vec(2)))
	}
	alert := record(recordAlert, []byte{1, 112})
	for name, c := range map[string]struct {
		message []byte
		again   bool
	}{"a ServerHello": {answer(bytes.Repeat([]byte{7}, 32)), false}, "a HelloRetryRequest": {answer(helloRetryRandom[:]), true}} {
		for _, before := range [][]byte{nil, alert} {
			for _, size := range []int{1, 7, maxPlainRecord} {
				stream := append(slices.Clone(before), inRecords(c.message, size)...)
				r := bytes.NewReader(stream)
				read, again, err := readServerHello(r)
				rest, _ := io.ReadAll(r)
				if err != nil || again != c.again || !bytes.Equal(append(read, rest...), stream) {
					t.Errorf("%s in records of %d: again %t, %v, %d and %d of %d bytes", name, size, again, err, len(read), len(rest), len(stream))
				}
			}
		}
	}
	if binary.BigEndian.Uint32(helloRetryRandom[:]) != 0xcf21ad74 {
		t.Errorf("the retry's random is %x", helloRetryRandom)
	}
	// An alert and an end is what a server that refuses answers with.
	if read, _, err := readServerHello(bytes.NewReader(alert)); !errors.Is(err, io.EOF) || !bytes.Equal(read, alert) {
		t.Errorf("an alert alone: %x %v", read, err)
	}
	for why, stream := range map[string][]byte{
		"HTTP":                []byte("HTTP/1.1 400 Bad Request\r\n\r\n"),
		"SSH":                 []byte("SSH-2.0-OpenSSH_9.9\r\n"),
		"a ClientHello":       inRecords(hello(asks("api.example.com")), 512),
		"application data":    record(recordApplicationData, []byte{1}),
		"an end in a record":  {22, 3, 3, 0, 9, 2},
		"alerts without end":  bytes.Repeat(alert, maxHelloBytes),
		"an alert too long":   record(recordAlert, []byte{1, 0, 0}),
		"an alert in between": join(record(recordHandshake, answer(helloRetryRandom[:])[:9]), alert, record(recordHandshake, answer(helloRetryRandom[:])[9:])),
	} {
		if _, _, err := readServerHello(bytes.NewReader(stream)); err == nil || errors.Is(err, io.EOF) {
			t.Errorf("%s: %v", why, err)
		}
	}
}

// What comes before a second ClientHello passes as it came, and the hello
// itself is read and not passed.
func TestASecondClientHelloIsReadBeforeItPasses(t *testing.T) {
	before := join(record(recordChangeCipherSpec, []byte{1}), record(recordApplicationData, make([]byte, maxRecord)))
	second := inRecords(hello(asks("other.example.com")), 100)
	var passed bytes.Buffer
	got, err := passToSecondHello(&passed, bytes.NewReader(join(before, second, []byte("more"))))
	if err != nil || got.name != "other.example.com" || !bytes.Equal(got.records, second) || !bytes.Equal(passed.Bytes(), before) {
		t.Errorf("read %q, %v; passed %d bytes of %d", got.name, err, passed.Len(), len(before))
	}
	if _, err := passToSecondHello(io.Discard, bytes.NewReader(before)); !errors.Is(err, io.EOF) {
		t.Errorf("a client that ends in place of it: %v", err)
	}
	for why, stream := range map[string][]byte{"no TLS": []byte("GET / HTTP/1.1\r\n\r\n"), "a cut record": before[:len(before)-1],
		"a record too long": {recordApplicationData, 3, 3, 0xff, 0xff}} {
		if _, err := passToSecondHello(io.Discard, bytes.NewReader(stream)); err == nil || errors.Is(err, io.EOF) {
			t.Errorf("%s: %v", why, err)
		}
	}
}
