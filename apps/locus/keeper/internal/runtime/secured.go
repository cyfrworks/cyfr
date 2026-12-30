// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bufio"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"time"
)

const (
	// maxHandshake is the most a server may say before its handshake is through, its
	// certificates above all: 3 to 6 KiB commonly, and 14.5 the most of 74 sites asked.
	maxHandshake = 16 << 10
	// maxBetween is the most it may say after that for TLS alone, its tickets, before some
	// of its answer, or more of it, comes: the record that comes then is not among it.
	maxBetween = 4 << 10
	// maxTimestamps is the most timestamps of its certificate that it may send beside that,
	// of which some have 2 to 5.
	maxTimestamps = 16
	// tlsHolds is what TLS holds of a connection at the most, beside what one without it
	// does: a record as it comes, and what the server says of its own as it is put
	// together, each in room that grows by doubling; the longest message of a handshake,
	// of which some part may be kept; and its keys. An ordinary one has 20 KiB.
	tlsHolds = 96 << 10
	// handshakeHolds is what a handshake holds at the most beside that, from the server's
	// first word until it is through: its certificates as they are read, some 75 times
	// their length where they are of names of no length.
	handshakeHolds = 1280 << 10
	// handshakesRoom is the room there is for those of all homes, and handshakesShare a
	// home's. One waits for it until then unread. One that stood still for
	// handshakeStands gives way to what waits, as asks has it.
	handshakesRoom  = 10 * handshakeHolds
	handshakesShare = 3 * handshakeHolds
	handshakeStands = time.Second
)

var errLongOwn = errors.New("runtime: a server says more for TLS alone than is kept")

// records is the connection under a fetch's TLS. It hands on one record at a time and no
// byte behind it, so TLS holds one at the most; and it ends where a server says more of its
// own than it may.
type records struct {
	net.Conn
	from io.Reader // the connection, or what a far one is read ahead with
	head [5]byte   // the header that comes: a type, a version and how long the record is
	n    int       // how much of it came
	left int       // how much of its record is to come
	own  int       // how much came in all, and once through, since the last of the answer
	// through is that the handshake is.
	through bool
	// comes is called once, as the server's first word came and before any of it is handed
	// on, and room what the handshake has.
	comes func() error
	room  *request
}

func (r *records) Read(p []byte) (int, error) {
	n, err := r.reads(p)
	if n > 0 {
		if comes := r.comes; comes != nil {
			r.comes = nil
			if err := comes(); err != nil {
				return 0, err
			}
		}
		r.room.goes(nil)
	}
	return n, err
}

func (r *records) reads(p []byte) (int, error) {
	if r.left > 0 {
		n, err := r.from.Read(p[:min(len(p), r.left)])
		r.left -= n
		return n, err
	}
	n, err := r.from.Read(p[:min(len(p), len(r.head)-r.n)])
	r.n += copy(r.head[r.n:], p[:n])
	if r.n == len(r.head) {
		r.left, r.n = int(binary.BigEndian.Uint16(r.head[3:])), 0
		if r.through && r.own > maxBetween || !r.through && r.own+r.left > maxHandshake {
			return 0, errLongOwn
		}
		r.own += r.left
	}
	return n, err
}

// lets has TLS let go of what a server sent to prove whose it is, once that was checked:
// certificates as they are read, which may be many times their length, and the message they
// came in, which each of them points into. All that is used of them from here on is the
// server's public key.
func lets(state tls.ConnectionState) error {
	if len(state.SignedCertificateTimestamps) > maxTimestamps {
		return errLongOwn
	}
	key := &x509.Certificate{PublicKey: state.PeerCertificates[0].PublicKey, PublicKeyAlgorithm: state.PeerCertificates[0].PublicKeyAlgorithm}
	clear(state.PeerCertificates)
	state.PeerCertificates[0] = key
	for _, chain := range state.VerifiedChains {
		clear(chain)
	}
	clear(state.SignedCertificateTimestamps)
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

// handshakes is the handshake, for home: the server's first word is to come within that
// long, and all else as long after it has room, whose wait is not the server's. One that gives way
// ends as one whose time is over.
func (s *secured) handshakes(ctx context.Context, room *asks, home string, within time.Duration) error {
	ctx, ends := context.WithCancelCause(ctx)
	defer ends(nil)
	late := time.AfterFunc(within, func() { ends(context.DeadlineExceeded) })
	defer late.Stop()
	s.under.comes = func() error {
		late.Stop()
		r, ok := room.take(ctx, home, handshakeHolds, func(*request) { ends(context.DeadlineExceeded) })
		if !ok {
			return context.Cause(ctx)
		}
		s.under.room = r
		late.Reset(within)
		return nil
	}
	err := s.HandshakeContext(ctx)
	s.under.room.gone()
	s.under.room, s.under.own, s.under.through = nil, 0, true
	if err != nil && ctx.Err() != nil {
		return context.Cause(ctx)
	}
	return err
}

func (s *secured) Read(p []byte) (int, error) {
	n, err := s.Conn.Read(p)
	if n > 0 {
		s.under.own = 0
	}
	return n, err
}
