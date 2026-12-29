// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package guard

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"strings"

	"github.com/cyfr/locus/keeper/internal/protocol"
)

// What the guard reads of a TLS connection it passes on (splice_linux.go):
// the name the client asks for, which TLS sends in the clear in its first
// message (RFC 8446 4.1.2, RFC 5246 7.4.1.2, RFC 6066 3), and whether the
// server asked for that message again. It holds no key, answers no
// handshake and changes no byte. What it cannot read as exactly one name is
// refused: the guard's reading must be the server's, whichever server.

const (
	recordChangeCipherSpec = 20
	recordAlert            = 21
	recordHandshake        = 22
	recordApplicationData  = 23

	handshakeClientHello = 1
	handshakeServerHello = 2

	extensionServerName = 0
	// extensionEncryptedHello and extensionEncryptedName carry a name the
	// guard cannot read, which a server that holds the key takes over the
	// one in the clear (RFC 9849, and the draft before it).
	extensionEncryptedHello = 0xfe0d
	extensionEncryptedName  = 0xffce

	recordHeaderBytes = 5
	// maxPlainRecord and maxRecord are the longest a record's content is, in
	// the clear and encrypted (RFC 8446 5.1 and 5.2).
	maxPlainRecord = 1 << 14
	maxRecord      = maxPlainRecord + 256
	// maxHelloBytes bounds a ClientHello, its records' headers with it. One
	// with a post-quantum key share and a session ticket is under 4 KiB.
	maxHelloBytes = 16 << 10
)

// clientHello is a client's first message: the one name it asks for, in
// lowercase, and the records that held it as they came.
type clientHello struct {
	name    string
	records []byte
}

// readClientHello reads one ClientHello from r, in as many records as it
// comes in, and no byte past the last of them.
func readClientHello(r io.Reader) (clientHello, error) {
	var records, message []byte
	for {
		kind, length, header, err := readRecordHeader(r)
		switch {
		case err != nil:
			return clientHello{}, err
		case kind != recordHandshake:
			return clientHello{}, fmt.Errorf("a record of type %d where a ClientHello was due", kind)
		case length == 0 || length > maxPlainRecord:
			return clientHello{}, fmt.Errorf("a handshake record of %d bytes", length)
		case len(records)+recordHeaderBytes+length > maxHelloBytes:
			return clientHello{}, fmt.Errorf("a ClientHello of more than %d bytes", maxHelloBytes)
		}
		records = append(records, header[:]...)
		at := len(records)
		records = append(records, make([]byte, length)...)
		if _, err := io.ReadFull(r, records[at:]); err != nil {
			return clientHello{}, err
		}
		message = append(message, records[at:]...)
		if message[0] != handshakeClientHello {
			return clientHello{}, fmt.Errorf("a handshake message of type %d where a ClientHello was due", message[0])
		}
		if len(message) < 4 {
			continue
		}
		whole := 4 + int(message[1])<<16 + int(binary.BigEndian.Uint16(message[2:4]))
		switch {
		case whole > maxHelloBytes:
			return clientHello{}, fmt.Errorf("a ClientHello of more than %d bytes", maxHelloBytes)
		case len(message) > whole:
			return clientHello{}, errors.New("bytes after the ClientHello in its record")
		case len(message) == whole:
			name, err := askedName(message[4:])
			return clientHello{name: name, records: records}, err
		}
	}
}

// readRecordHeader reads a TLS record's header: its content's type and
// length, and its bytes as they came.
func readRecordHeader(r io.Reader) (kind byte, length int, header [recordHeaderBytes]byte, err error) {
	if _, err = io.ReadFull(r, header[:]); err != nil {
		return 0, 0, header, err
	}
	if header[0] < recordChangeCipherSpec || header[0] > recordApplicationData || header[1] != 3 {
		return 0, 0, header, errors.New("not a TLS record")
	}
	return header[0], int(binary.BigEndian.Uint16(header[3:5])), header, nil
}

// cursor reads a message from its start on.
type cursor []byte

// take is the next n bytes, or false where fewer are left.
func (c *cursor) take(n int) ([]byte, bool) {
	if n > len(*c) {
		return nil, false
	}
	out := (*c)[:n]
	*c = (*c)[n:]
	return out, true
}

// vector is the next vector, whose length comes first in size bytes.
func (c *cursor) vector(size int) (cursor, bool) {
	prefix, ok := c.take(size)
	if !ok {
		return nil, false
	}
	n := 0
	for _, b := range prefix {
		n = n<<8 | int(b)
	}
	out, ok := c.take(n)
	return out, ok
}

var errHelloShape = errors.New("not a well-formed ClientHello")

// askedName is the one host_name of a ClientHello's body, in lowercase.
func askedName(body []byte) (string, error) {
	c := cursor(body)
	version, ok := c.take(2)
	if !ok || version[0] != 3 {
		return "", errHelloShape
	}
	_, random := c.take(32)
	session, okSession := c.vector(1)
	suites, okSuites := c.vector(2)
	compression, okCompression := c.vector(1)
	if !random || !okSession || len(session) > 32 || !okSuites || len(suites) == 0 || len(suites)%2 != 0 ||
		!okCompression || len(compression) == 0 {
		return "", errHelloShape
	}
	if len(c) == 0 {
		return "", errNoName
	}
	extensions, ok := c.vector(2)
	if !ok || len(c) != 0 {
		return "", errHelloShape
	}
	name, seen := "", map[uint16]bool{}
	for len(extensions) > 0 {
		kind, ok := extensions.take(2)
		data, okData := extensions.vector(2)
		if !ok || !okData {
			return "", errHelloShape
		}
		extension := binary.BigEndian.Uint16(kind)
		if seen[extension] {
			return "", fmt.Errorf("extension %d twice in a ClientHello", extension)
		}
		seen[extension] = true
		switch extension {
		case extensionEncryptedHello, extensionEncryptedName:
			return "", errHiddenName
		case extensionServerName:
			var err error
			if name, err = hostName(data); err != nil {
				return "", err
			}
		}
	}
	if !seen[extensionServerName] {
		return "", errNoName
	}
	return name, nil
}

var (
	errNoName = errors.New("a ClientHello that names no server")
	// errHiddenName is told apart: a client that sends a decoy of one, as
	// Chromium does, is answered as one that asks for a wrong name.
	errHiddenName = errors.New("a ClientHello that carries an encrypted name")
)

// hostName is a server_name extension's one entry, a host_name (type 0), in
// lowercase: an exact hostname and never an address.
func hostName(data cursor) (string, error) {
	list, ok := data.vector(2)
	if !ok || len(data) != 0 {
		return "", errHelloShape
	}
	kind, ok := list.take(1)
	name, okName := list.vector(2)
	if !ok || !okName {
		return "", errHelloShape
	}
	if kind[0] != 0 || len(list) != 0 {
		return "", errors.New("a ClientHello that names other than one host")
	}
	// The name's bytes are ASCII or the pattern refuses them; ToLower of a
	// letter outside ASCII could give one inside it.
	for _, b := range name {
		if b >= 0x80 {
			return "", errors.New("a server name that is no hostname")
		}
	}
	host := strings.ToLower(string(name))
	if !protocol.ValidHost(host) {
		return "", errors.New("a server name that is no hostname")
	}
	return host, nil
}

// helloRetryRandom is the random of a ServerHello that asks for the
// ClientHello again (RFC 8446 4.1.3).
var helloRetryRandom = sha256.Sum256([]byte("HelloRetryRequest"))

// readServerHello reads a server's answer from r as far as says whether it
// asks for the ClientHello again, and answers every byte it read. An alert
// before the answer is passed over. An end in place of a record is io.EOF,
// what came before it answered with it.
func readServerHello(r io.Reader) (read []byte, again bool, err error) {
	// The message's type and length, the version and the random.
	const enough = 4 + 2 + 32
	var message []byte
	for {
		kind, length, header, err := readRecordHeader(r)
		if err != nil {
			return read, false, err
		}
		want := length
		switch {
		case kind == recordAlert && length == 2 && len(message) == 0 && len(read) < maxHelloBytes:
		case kind == recordHandshake && length > 0 && length <= maxPlainRecord:
			want = min(length, enough-len(message))
		default:
			return read, false, fmt.Errorf("a record of type %d and %d bytes where a ServerHello was due", kind, length)
		}
		content := make([]byte, want)
		if _, err := io.ReadFull(r, content); err != nil {
			return read, false, noEOF(err)
		}
		read = append(append(read, header[:]...), content...)
		if kind == recordAlert {
			continue
		}
		message = append(message, content...)
		if message[0] != handshakeServerHello {
			return read, false, fmt.Errorf("a handshake message of type %d where a ServerHello was due", message[0])
		}
		if len(message) == enough {
			return read, bytes.Equal(message[enough-32:], helloRetryRandom[:]), nil
		}
	}
}

// passToSecondHello copies r's records to w until the ClientHello a server
// asked for again, which it reads as the first and answers unwritten: what
// may come before it is a change_cipher_spec, early data the server passes
// over, and an alert.
func passToSecondHello(w io.Writer, r io.Reader) (clientHello, error) {
	for {
		kind, length, header, err := readRecordHeader(r)
		if err != nil {
			return clientHello{}, err
		}
		if kind == recordHandshake {
			return readClientHello(io.MultiReader(bytes.NewReader(header[:]), r))
		}
		if length > maxRecord {
			return clientHello{}, fmt.Errorf("a record of %d bytes", length)
		}
		if _, err := w.Write(header[:]); err != nil {
			return clientHello{}, err
		}
		if _, err := io.CopyN(w, r, int64(length)); err != nil {
			return clientHello{}, noEOF(err)
		}
	}
}

// noEOF is err, an end inside a record told apart from one between two.
func noEOF(err error) error {
	if errors.Is(err, io.EOF) {
		return io.ErrUnexpectedEOF
	}
	return err
}

// unrecognizedName is the fatal alert a client that asked for a name its
// route does not hold, or for one the guard cannot read, is answered with
// (RFC 6066 3), so its program says which rule refused it.
var unrecognizedName = []byte{recordAlert, 3, 3, 0, 2, 2, 112}
