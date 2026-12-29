// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package stream

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/asn1"
	"errors"
	"fmt"
	"io"
	"maps"
	"math/big"
	"net"
	"slices"
	"time"

	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	ls "github.com/cyfr/locus/keeper/internal/wire/locusstream"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// GreetedWithin is how long a connection may take to be made and its hello
// to be answered.
const GreetedWithin = ls.GreetedWithinMs * time.Millisecond

var (
	// ErrUnknownLocus is a certificate of a key none of the home's Loci has.
	ErrUnknownLocus = errors.New("stream: its key is none of the home's Loci's")
	// ErrProtocol is an end that does not speak this protocol.
	ErrProtocol = errors.New("stream: it does not speak " + ls.ALPN)
)

// Refused is a hello that Locus did not take.
type Refused struct{ Why ls.Unwelcome }

func (r Refused) Error() string { return "stream: the hello was refused: " + string(r.Why) }

// ReadFrame reads one frame.
func ReadFrame(r io.Reader) (ls.Frame, error) {
	var first [ls.HeadBytes]byte
	if _, err := io.ReadFull(r, first[:]); err != nil {
		return ls.Frame{}, err
	}
	head, err := ls.ReadHead(first)
	if err != nil {
		return ls.Frame{}, err
	}
	payload := make([]byte, head.Bytes)
	if _, err := io.ReadFull(r, payload); err != nil {
		return ls.Frame{}, err
	}
	return ls.ReadFrame(head, payload)
}

// Say writes one control frame of the connection itself.
func Say(w io.Writer, c ls.Control) error {
	b, err := ls.Frame{Says: &c}.Write()
	if err != nil {
		return err
	}
	_, err = w.Write(b)
	return err
}

// The certificate of a Locus says nothing that is true of it alone but its key:
// every one of them has been valid since ever and is for ever.
var validFrom, validTo = time.Unix(0, 0), time.Date(9999, 12, 31, 23, 59, 59, 0, time.UTC)

// ServerTLS is how the Locus id takes a home's connection: TLS 1.3 alone,
// under a certificate that says nothing but its name and its key, and with no
// ticket, so that every connection is made anew. A home of cyfrd's reads the
// key and no more of it.
func ServerTLS(id locushomes.Identity) (*tls.Config, error) {
	key := id.Key()
	certificate := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: id.Name}, DNSNames: []string{id.Name},
		NotBefore: validFrom, NotAfter: validTo,
	}
	made, err := x509.CreateCertificate(rand.Reader, certificate, certificate, key.Public(), key)
	if err != nil {
		return nil, fmt.Errorf("its certificate: %w", err)
	}
	return &tls.Config{
		MinVersion: tls.VersionTLS13, NextProtos: []string{ls.ALPN}, SessionTicketsDisabled: true,
		Certificates: []tls.Certificate{{Certificate: [][]byte{made}, PrivateKey: key}},
	}, nil
}

// clientTLS is how a home dials the Locus name, whose key is key. The two are
// all there is to trust, as a trust anchor is a name and a key and no
// certificate (RFC 5280, 6.1.1): the one shown is that Locus's where the key
// signed it, and is the key's own.
func clientTLS(name string, key ed25519.PublicKey) (*tls.Config, error) {
	subject, err := asn1.Marshal(pkix.Name{CommonName: name}.ToRDNSequence())
	if err != nil {
		return nil, err
	}
	roots := x509.NewCertPool()
	roots.AddCert(&x509.Certificate{
		Version: 3, RawSubject: subject, PublicKeyAlgorithm: x509.Ed25519, PublicKey: key,
		BasicConstraintsValid: true, IsCA: true, NotBefore: validFrom, NotAfter: validTo,
	})
	return &tls.Config{
		MinVersion: tls.VersionTLS13, NextProtos: []string{ls.ALPN}, ServerName: name, RootCAs: roots,
		VerifyConnection: func(c tls.ConnectionState) error {
			if len(c.PeerCertificates) != 1 || !key.Equal(c.PeerCertificates[0].PublicKey) {
				return ErrUnknownLocus
			}
			return nil
		},
	}, nil
}

// Connect makes the connection to the Locus at address, one of loci, and
// answers it once TLS is done. Each of them is asked for in turn, by its name.
func Connect(ctx context.Context, address string, loci map[string]ed25519.PublicKey) (*tls.Conn, error) {
	err := ErrUnknownLocus
	for _, name := range slices.Sorted(maps.Keys(loci)) {
		var conn *tls.Conn
		if conn, err = connect(ctx, address, name, loci[name]); err == nil {
			return conn, nil
		}
	}
	return nil, err
}

func connect(ctx context.Context, address, name string, key ed25519.PublicKey) (*tls.Conn, error) {
	ctx, cancel := context.WithTimeout(ctx, GreetedWithin)
	defer cancel()
	config, err := clientTLS(name, key)
	if err != nil {
		return nil, err
	}
	raw, err := (&net.Dialer{}).DialContext(ctx, "tcp", address)
	if err != nil {
		return nil, err
	}
	conn := tls.Client(raw, config)
	err = conn.HandshakeContext(ctx)
	var unverified *tls.CertificateVerificationError
	if errors.As(err, &unverified) {
		err = fmt.Errorf("%w: %w", ErrUnknownLocus, err)
	}
	if err != nil {
		_ = raw.Close()
		return nil, err
	}
	if conn.ConnectionState().NegotiatedProtocol != ls.ALPN {
		_ = conn.Close()
		return nil, ErrProtocol
	}
	return conn, nil
}

// Exported is a connection's own bytes, which no other has.
func Exported(conn *tls.Conn) ([ls.ExporterBytes]byte, error) {
	state := conn.ConnectionState()
	b, err := state.ExportKeyingMaterial(ls.Exporter, nil, ls.ExporterBytes)
	if err != nil {
		return [ls.ExporterBytes]byte{}, err
	}
	return [ls.ExporterBytes]byte(b), nil
}

// Greet says the hello of this opening of home on conn, under worker, and
// answers the welcome, or Refused. The connection is closed on any error.
func Greet(conn *tls.Conn, worker macenvelope.Key, home string, opening ls.Opening) (welcome ls.Welcome, err error) {
	defer func() {
		if err != nil {
			_ = conn.Close()
		}
	}()
	_ = conn.SetDeadline(time.Now().Add(GreetedWithin))
	exporter, err := Exported(conn)
	if err != nil {
		return ls.Welcome{}, err
	}
	hello, err := ls.Sign(worker, home, opening.Activation, opening.Generation, exporter)
	if err != nil {
		return ls.Welcome{}, err
	}
	if err := Say(conn, ls.Control{Hello: &hello}); err != nil {
		return ls.Welcome{}, err
	}
	f, err := ReadFrame(conn)
	switch {
	case err != nil:
		return ls.Welcome{}, err
	case f.Says != nil && f.Says.Refused != "":
		return ls.Welcome{}, Refused{f.Says.Refused}
	case f.Says == nil || f.Says.Welcome == nil:
		return ls.Welcome{}, ls.ErrOutOfOrder
	}
	_ = conn.SetDeadline(time.Time{})
	return *f.Says.Welcome, nil
}
