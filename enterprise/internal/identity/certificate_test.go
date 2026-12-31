// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package identity

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"
)

func TestACertificateSaysTheNodesKeyAndDoesNotRunOut(t *testing.T) {
	key := load(t, t.TempDir())
	is, err := key.Certificate()
	must(t, err)
	about, err := x509.ParseCertificate(is.Certificate[0])
	must(t, err)
	if len(is.Certificate) != 1 || !key.Public().Equal(about.PublicKey) || about.CheckSignature(about.SignatureAlgorithm, about.RawTBSCertificate, about.Signature) != nil {
		t.Errorf("it is of %v", about.PublicKey)
	}
	if !about.NotBefore.Before(time.Now()) || about.NotAfter.Year() != 9999 || len(about.DNSNames)+len(about.IPAddresses) != 0 || about.Subject.CommonName != key.ID() {
		t.Errorf("it says %+v", about)
	}
	seed := key.private.Seed()
	for _, shown := range []string{fmt.Sprintf("%v %+v %#v %x", is, is, is.PrivateKey, is.PrivateKey), fmt.Sprintf("%s %d", is.PrivateKey, is.PrivateKey)} {
		if strings.Contains(shown, fmt.Sprintf("%x", seed)) || strings.Contains(shown, strings.Trim(fmt.Sprint(seed), "[]")) {
			t.Errorf("the key prints as %s", shown)
		}
	}
	// What is signed for a certificate or a connection begins as no message does.
	if bytes.HasPrefix(about.RawTBSCertificate, []byte(signedAs)) {
		t.Error("it is signed as a message is")
	}
}

func TestOneKeyIsShownByOneConnectionOfTLS13(t *testing.T) {
	key := load(t, t.TempDir())
	of, err := key.Certificate()
	must(t, err)
	about, err := x509.ParseCertificate(of.Certificate[0])
	must(t, err)
	curve, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	must(t, err)
	for what, one := range map[string]tls.ConnectionState{
		"it is well":      {Version: tls.VersionTLS13, PeerCertificates: []*x509.Certificate{about}},
		"TLS 1.2":         {Version: tls.VersionTLS12, PeerCertificates: []*x509.Certificate{about}},
		"one from before": {Version: tls.VersionTLS13, DidResume: true, PeerCertificates: []*x509.Certificate{about}},
		"none":            {Version: tls.VersionTLS13},
		"two":             {Version: tls.VersionTLS13, PeerCertificates: []*x509.Certificate{about, about}},
		"another sort":    {Version: tls.VersionTLS13, PeerCertificates: []*x509.Certificate{{PublicKey: curve.Public()}}},
	} {
		if is, err := Shown(one); (err == nil) != (what == "it is well") || err == nil && !is.Equal(key.Public()) || err != nil && !errors.Is(err, ErrUnshown) {
			t.Errorf("%s: %x, %v", what, is, err)
		}
	}
}
