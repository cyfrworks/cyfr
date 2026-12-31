// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locustest

import (
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/asn1"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
)

// Welcomes fails unless the Locus that a home was told of welcomes that home:
// it is at its address by a key the home's identities have, and knows the home
// by its secret. It is the first exchange of contracts/vectors/locus_stream.json
// and no more, by an opening that comes before any of the home's own.
func Welcomes(id string, told control.Locus) error {
	text, err := os.ReadFile(told.Identities)
	if err != nil {
		return err
	}
	var known struct{ Loci map[string]locus }
	if err := json.Unmarshal(text, &known); err != nil {
		return err
	}
	connection, err := dials(told.Address, known.Loci)
	if err != nil {
		return err
	}
	defer connection.Close()
	if err := connection.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
		return err
	}
	state := connection.ConnectionState()
	exported, err := state.ExportKeyingMaterial("EXPORTER-cyfr-locus/6", nil, 32)
	if err != nil {
		return err
	}
	root, err := hex.DecodeString(string(told.Secret))
	if err != nil {
		return err
	}
	const activation, generation = "00000000-0000-7000-8000-000000000000", 1
	worker := mac(root, "cyfr-locus/v1/runtime\n"+told.Service)
	hello, err := json.Marshal(map[string]any{"hello": map[string]any{
		"v": 6, "home": id, "activation": activation, "generation": generation,
		"mac": base64.RawURLEncoding.EncodeToString(mac(worker, fmt.Sprintf("cyfr-locus/v1/runtime/hello\n%s\n%s\n%d\n%x", id, activation, generation, exported))),
	}})
	if err != nil {
		return err
	}
	frame := binary.BigEndian.AppendUint32(nil, uint32(5+len(hello)))
	if _, err := connection.Write(append(append(frame, 'c', 0, 0, 0, 0), hello...)); err != nil {
		return err
	}
	head := make([]byte, 9)
	if _, err := io.ReadFull(connection, head); err != nil {
		return err
	}
	// The length is of the kind and the exchange too, which head has.
	length := binary.BigEndian.Uint32(head)
	if length < 5 || length > 5+64<<10 {
		return fmt.Errorf("it answered with a frame of %d bytes", length)
	}
	answered := make([]byte, length-5)
	if _, err := io.ReadFull(connection, answered); err != nil {
		return err
	}
	var says struct{ Welcome *struct{ Service string } }
	if err := json.Unmarshal(answered, &says); err != nil || says.Welcome == nil || says.Welcome.Service != told.Service {
		return fmt.Errorf("it answered %s", answered)
	}
	return nil
}

type locus struct {
	Key string `json:"tls_key"`
}

// dials connects to whichever of loci is at the address. Its name and its key
// are all there is to trust, as a trust anchor is no certificate (RFC 5280,
// 6.1.1): the one it shows is its where that key signed it and is the key of it.
func dials(address string, loci map[string]locus) (*tls.Conn, error) {
	err := errors.New("the home's identities have no Locus")
	for name, one := range loci {
		var key, subject []byte
		if key, err = base64.RawURLEncoding.DecodeString(one.Key); err != nil || len(key) != ed25519.PublicKeySize {
			return nil, fmt.Errorf("%s has no key: %w", name, err)
		}
		if subject, err = asn1.Marshal(pkix.Name{CommonName: name}.ToRDNSequence()); err != nil {
			return nil, err
		}
		roots := x509.NewCertPool()
		roots.AddCert(&x509.Certificate{
			Version: 3, RawSubject: subject, PublicKeyAlgorithm: x509.Ed25519, PublicKey: ed25519.PublicKey(key),
			BasicConstraintsValid: true, IsCA: true, NotBefore: time.Unix(0, 0), NotAfter: time.Now().Add(time.Hour),
		})
		var connection *tls.Conn
		connection, err = tls.DialWithDialer(&net.Dialer{Timeout: time.Second}, "tcp", address, &tls.Config{
			MinVersion: tls.VersionTLS13, NextProtos: []string{protocol}, ServerName: name, RootCAs: roots,
			VerifyConnection: func(c tls.ConnectionState) error {
				if len(c.PeerCertificates) != 1 || !ed25519.PublicKey(key).Equal(c.PeerCertificates[0].PublicKey) {
					return errors.New("it is by a key that the home's identities have not")
				}
				if c.NegotiatedProtocol != protocol {
					return fmt.Errorf("it speaks %q", c.NegotiatedProtocol)
				}
				return nil
			},
		})
		if err == nil {
			return connection, nil
		}
	}
	return nil, err
}

const protocol = "cyfr-locus/6"

func mac(key []byte, of string) []byte {
	by := hmac.New(sha256.New, key)
	_, _ = by.Write([]byte(of))
	return by.Sum(nil)
}
