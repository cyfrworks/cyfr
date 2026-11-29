// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
)

// httpsLeafEnv names the upstream's certificate and key for the test run
// again in a process of its own.
const httpsLeafEnv = "RUNTIME_TEST_HTTPS_LEAF"

// A fetch over https is carried whole, and its headers are the ones the
// same answer over http gives, in the same order: nothing of the answer is
// read below TLS; and its target goes out as over http. The upstream's certificate is signed by a CA of the
// test's own, which the test trusts by running again in a process of its
// own with SSL_CERT_FILE naming it, since a process reads the system's
// roots once.
func TestAnHTTPSFetchIsCarriedWholeWithTheHeadersOfHTTP(t *testing.T) {
	leaf := os.Getenv(httpsLeafEnv)
	if leaf == "" {
		dir := t.TempDir()
		ca, cert, key := testCertificates(t, dir)
		cmd := exec.Command(os.Args[0], "-test.run=^TestAnHTTPSFetchIsCarriedWholeWithTheHeadersOfHTTP$", "-test.count=1", "-test.v")
		cmd.Env = append(os.Environ(), "SSL_CERT_FILE="+ca, "SSL_CERT_DIR="+filepath.Join(dir, "none"),
			httpsLeafEnv+"="+cert+string(os.PathListSeparator)+key)
		out, err := cmd.CombinedOutput()
		if err != nil || !strings.Contains(string(out), "--- PASS: TestAnHTTPSFetchIsCarriedWholeWithTheHeadersOfHTTP") {
			t.Fatalf("the https fetch, in a process of its own: %v\n%s", err, out)
		}
		return
	}
	cert, key, _ := strings.Cut(leaf, string(os.PathListSeparator))
	pair, err := tls.LoadX509KeyPair(cert, key)
	if err != nil {
		t.Fatal(err)
	}
	over := &tls.Config{Certificates: []tls.Certificate{pair}, NextProtos: []string{"http/1.1"}}
	body := strings.Repeat("b", 1<<20)
	answer := "HTTP/1.1 200 OK\r\nzeta: 1\r\nalpha: 2\r\nMid: 3\r\nalpha: 4\r\ncontent-length: " + strconv.Itoa(len(body)) +
		"\r\n\r\n" + body
	var heads []string
	for _, scheme := range []string{"http", "https"} {
		var u *rawUpstream
		if scheme == "https" {
			u = serveRaw(t, answer, over)
		} else {
			u = serveRaw(t, answer, nil)
		}
		r := newFetchRig(t, func(o *runtimetest.AttemptOptions) { o.Limits = map[string]any{"max_response_size": 2 * len(body)} })
		got := r.read(r.fetch(r.pin(u.url(scheme, "/"), "fetch", ""), "GET", "/", nil, nil), true)
		if got.end != "" || got.status != 200 || string(got.body) != body {
			t.Fatalf("over %s: ended %q, %d, %d bytes of %d", scheme, got.end, got.status, len(got.body), len(body))
		}
		heads = append(heads, joined(got.headers))
	}
	if heads[0] != heads[1] || heads[0] != "alpha: 2, alpha: 4, content-length: 1048576, mid: 3, zeta: 1" {
		t.Fatalf("the headers over http %q, over https %q", heads[0], heads[1])
	}
	// Over https as over http, a path that begins with slashes goes out as
	// written, in origin form, never naming another host.
	u := serveRaw(t, "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok", over)
	for _, path := range []string{"////evil.test/x", "/////evil.test/x", "//x//evil.test/p", "//evil.test/x"} {
		r := newFetchRig(t)
		before := len(u.requests())
		got := r.read(r.fetch(r.pin(u.url("https", "/"), "fetch", ""), "GET", path, nil, nil), true)
		seen := u.requests()[before:]
		if got.end != "" || len(seen) != 1 || !strings.HasPrefix(seen[0], "GET "+path+" HTTP/1.1\r\nHost: api.test:") {
			t.Fatalf("over https %s ended %q, the upstream saw %q", path, got.end, seen)
		}
	}
}

// testCertificates writes a CA and a certificate for api.test it signs into
// dir, and answers their files: the CA's, the certificate's and its key's.
func testCertificates(t *testing.T, dir string) (ca, cert, key string) {
	t.Helper()
	caKey, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	caTemplate := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "runtime test CA"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour), IsCA: true,
		BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
	caDER, err := x509.CreateCertificate(rand.Reader, caTemplate, caTemplate, &caKey.PublicKey, caKey)
	if err != nil {
		t.Fatal(err)
	}
	caCert, _ := x509.ParseCertificate(caDER)
	leafKey, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	leafTemplate := &x509.Certificate{SerialNumber: big.NewInt(2), Subject: pkix.Name{CommonName: "api.test"},
		DNSNames: []string{"api.test"}, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	leafDER, err := x509.CreateCertificate(rand.Reader, leafTemplate, caCert, &leafKey.PublicKey, caKey)
	if err != nil {
		t.Fatal(err)
	}
	leafKeyDER, err := x509.MarshalECPrivateKey(leafKey)
	if err != nil {
		t.Fatal(err)
	}
	write := func(name, kind string, der []byte) string {
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, pem.EncodeToMemory(&pem.Block{Type: kind, Bytes: der}), 0o600); err != nil {
			t.Fatal(err)
		}
		return path
	}
	return write("ca.pem", "CERTIFICATE", caDER), write("leaf.pem", "CERTIFICATE", leafDER),
		write("leaf-key.pem", "EC PRIVATE KEY", leafKeyDER)
}
