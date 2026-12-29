// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package identity

import (
	"crypto"
	"crypto/ed25519"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"errors"
	"fmt"
	"io"
	"math/big"
	"time"
)

// signs is the key as a connection has it sign: what TLS has signed begins as no
// message of a node's does (signedAs), and nor does a certificate.
type signs struct{ of *Key }

func (signs) Format(to fmt.State, _ rune) { _, _ = io.WriteString(to, "[secret]") }

func (s signs) Public() crypto.PublicKey { return s.of.Public() }

func (s signs) Sign(random io.Reader, said []byte, how crypto.SignerOpts) ([]byte, error) {
	return s.of.private.Sign(random, said, how)
}

// Certificate is what the node shows whoever it is connected to. It says the node's
// key and nothing else that counts: no authority vouches for it, it names no host,
// and it does not run out. Who the node is, is by whether the key is pinned.
func (k *Key) Certificate() (tls.Certificate, error) {
	about := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: k.ID()}, KeyUsage: x509.KeyUsageDigitalSignature,
		// As one that does not run out is written (RFC 5280, 4.1.2.5).
		NotBefore: time.Unix(0, 0), NotAfter: time.Date(9999, 12, 31, 23, 59, 59, 0, time.UTC),
	}
	text, err := x509.CreateCertificate(nil, about, about, k.Public(), signs{k})
	return tls.Certificate{Certificate: [][]byte{text}, PrivateKey: signs{k}, SupportedSignatureAlgorithms: []tls.SignatureScheme{tls.Ed25519}}, err
}

// ErrUnshown is of a connection by which nobody has shown one key of a node.
var ErrUnshown = errors.New("whoever is connected shows no node's key")

// Shown is the key that whoever is at the other end of the connection has, which TLS
// has proven by then.
func Shown(by tls.ConnectionState) (ed25519.PublicKey, error) {
	if by.Version != tls.VersionTLS13 || by.DidResume || len(by.PeerCertificates) != 1 {
		return nil, ErrUnshown
	}
	public, is := by.PeerCertificates[0].PublicKey.(ed25519.PublicKey)
	if !is || len(public) != ed25519.PublicKeySize {
		return nil, ErrUnshown
	}
	return public, nil
}
