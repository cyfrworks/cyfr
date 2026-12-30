// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bufio"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"io"
	"net"
)

const (
	// maxOwn is the most a server may say for TLS alone before any of its answer, or more
	// of it: its certificates above all, and its tickets. TLS has room for the longest of
	// them for as long as the connection lasts. A chain is 3 to 6 KiB commonly.
	maxOwn = 32 << 10
	// tlsHolds is what TLS holds of a connection at the most, beside what one without it
	// does: as much as maxOwn, a record as it comes, of up to 16 KiB, in room that grows by
	// doubling, and its keys and the server's certificate. An ordinary one has 20 KiB.
	tlsHolds = 72 << 10
)

var errLongOwn = errors.New("runtime: a server says more for TLS alone than is kept")

// records is the connection under a fetch's TLS. It hands on one record at a time and no
// byte behind it, so TLS holds one at the most; and it ends where what came since the last
// of the answer (secured.Read) is past maxOwn.
type records struct {
	net.Conn
	from io.Reader // the connection, or what a far one is read ahead with
	head [5]byte   // the header that comes: a type, a version and how long the record is
	n    int       // how much of it came
	left int       // how much of its record is to come
	own  int       // how much came since the last of the answer
}

func (r *records) Read(p []byte) (int, error) {
	if r.left > 0 {
		n, err := r.from.Read(p[:min(len(p), r.left)])
		r.left -= n
		return n, err
	}
	n, err := r.from.Read(p[:min(len(p), len(r.head)-r.n)])
	r.n += copy(r.head[r.n:], p[:n])
	if r.n == len(r.head) {
		r.left, r.n = int(binary.BigEndian.Uint16(r.head[3:])), 0
		if r.own += r.left; r.own > maxOwn {
			return 0, errLongOwn
		}
	}
	return n, err
}

// lets has TLS let go of the certificates a server sent beside its own, once they were
// used to check that: what is read of one may be ten times its length. Those of the
// chain that was found are kept.
func lets(state tls.ConnectionState) error {
	clear(state.PeerCertificates[1:])
	return nil
}

// secured is a fetch's connection over TLS.
type secured struct {
	*tls.Conn
	under *records
}

// secures is TLS over conn with the server that host names, before its handshake. A far
// one's buffer is under it, where it has the server send on; TLS hands on no more than a
// record at a time, however much is asked for.
func secures(conn net.Conn, host string, buffer int) *secured {
	under := &records{Conn: conn, from: conn}
	if buffer > headReadBytes {
		under.from = bufio.NewReaderSize(conn, buffer)
	}
	return &secured{under: under, Conn: tls.Client(under, &tls.Config{ServerName: host, MinVersion: tls.VersionTLS12,
		NextProtos: []string{"http/1.1"}, VerifyConnection: lets})}
}

func (s *secured) Read(p []byte) (int, error) {
	n, err := s.Conn.Read(p)
	if n > 0 {
		s.under.own = 0
	}
	return n, err
}
