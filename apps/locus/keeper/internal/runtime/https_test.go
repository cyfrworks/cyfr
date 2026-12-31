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
	"io"
	"math/big"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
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

// An upstream that offers HTTP/2 through ALPN is spoken to in HTTP/1.1:
// the fetch offers no protocol but HTTP/1.1, so the request the upstream
// reads is an HTTP/1 one, and its answer is carried whole. A client that
// offers h2 is answered h2 by the same upstream, so the upstream does
// offer it.
func TestAnHTTPSUpstreamOfferingHTTP2IsSpokenToInHTTP1(t *testing.T) {
	pair, trusted := trustedLeaf(t)
	if !trusted {
		return
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	var majors []int
	srv := &http.Server{
		Handler: http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			mu.Lock()
			majors = append(majors, req.ProtoMajor)
			mu.Unlock()
			_, _ = io.WriteString(w, "spoken")
		}),
		TLSConfig:         &tls.Config{Certificates: []tls.Certificate{pair}, NextProtos: []string{"h2", "http/1.1"}},
		ReadHeaderTimeout: 10 * time.Second,
	}
	go func() { _ = srv.ServeTLS(ln, "", "") }()
	t.Cleanup(func() { _ = srv.Close() })
	c, err := tls.Dial("tcp", ln.Addr().String(), &tls.Config{ServerName: "api.test", NextProtos: []string{"h2", "http/1.1"}})
	if err != nil {
		t.Fatal(err)
	}
	offered := c.ConnectionState().NegotiatedProtocol
	_ = c.Close()
	if offered != "h2" {
		t.Fatalf("the upstream answered a client offering h2 with %q", offered)
	}
	r := newFetchRig(t)
	url := "https://api.test:" + strconv.Itoa(ln.Addr().(*net.TCPAddr).Port) + "/"
	got := r.read(r.fetch(r.pin(url, "fetch", ""), "GET", "/", nil, nil), true)
	mu.Lock()
	defer mu.Unlock()
	if got.end != "" || got.status != 200 || string(got.body) != "spoken" || len(majors) != 1 || majors[0] != 1 {
		t.Fatalf("ended %q, %d %q; the upstream read requests of HTTP/%v", got.end, got.status, got.body, majors)
	}
}

// trustedLeaf is the certificate and key for api.test the test's own CA
// signs, and true, in the process of its own that trusts that CA; outside
// it, it runs t again in such a process, fails t unless it passed there,
// and answers false.
func trustedLeaf(t *testing.T) (tls.Certificate, bool) {
	t.Helper()
	leaf := os.Getenv(httpsLeafEnv)
	if leaf == "" {
		dir := t.TempDir()
		ca, cert, key := testCertificates(t, dir)
		cmd := exec.Command(os.Args[0], "-test.run=^"+t.Name()+"$", "-test.count=1", "-test.v")
		cmd.Env = append(os.Environ(), "SSL_CERT_FILE="+ca, "SSL_CERT_DIR="+filepath.Join(dir, "none"),
			httpsLeafEnv+"="+cert+string(os.PathListSeparator)+key)
		out, err := cmd.CombinedOutput()
		if err != nil || !strings.Contains(string(out), "--- PASS: "+t.Name()) {
			t.Fatalf("%s, in a process of its own: %v\n%s", t.Name(), err, out)
		}
		return tls.Certificate{}, false
	}
	cert, key, _ := strings.Cut(leaf, string(os.PathListSeparator))
	pair, err := tls.LoadX509KeyPair(cert, key)
	if err != nil {
		t.Fatal(err)
	}
	return pair, true
}

// trustedCA is trustedLeaf for the CA itself, which signs what more a test needs.
func trustedCA(t *testing.T) (tls.Certificate, bool) {
	t.Helper()
	if _, trusted := trustedLeaf(t); !trusted {
		return tls.Certificate{}, false
	}
	ca := os.Getenv("SSL_CERT_FILE")
	pair, err := tls.LoadX509KeyPair(ca, filepath.Join(filepath.Dir(ca), "ca-key.pem"))
	if err != nil {
		t.Fatal(err)
	}
	return pair, true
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
	caKeyDER, err := x509.MarshalECPrivateKey(caKey)
	if err != nil {
		t.Fatal(err)
	}
	write("ca-key.pem", "EC PRIVATE KEY", caKeyDER)
	return write("ca.pem", "CERTIFICATE", caDER), write("leaf.pem", "CERTIFICATE", leafDER),
		write("leaf-key.pem", "EC PRIVATE KEY", leafKeyDER)
}
