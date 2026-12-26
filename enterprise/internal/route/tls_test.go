// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package route

import (
	"bufio"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/acme"
)

// authority is a CA of this test's own, and speaks ACME (RFC 8555) as far as
// a client needs that gets on with it. It takes a name for its owner's once
// it has asked there as tls-alpn-01 has it (RFC 8737). Who signs its requests
// it does not check.
type authority struct {
	*testing.T
	*httptest.Server
	key  *ecdsa.PrivateKey
	root *x509.Certificate
	// asksAt is where it finds every name.
	asksAt string

	mu     sync.Mutex
	orders []string // by name
	proved map[string]bool
	made   map[string][]byte
}

func newAuthority(t *testing.T) *authority {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	a := &authority{T: t, key: key, proved: map[string]bool{}, made: map[string][]byte{}}
	a.root = a.signs(&x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "a CA of a test"}, IsCA: true, BasicConstraintsValid: true,
		KeyUsage: x509.KeyUsageCertSign, NotAfter: time.Now().Add(time.Hour),
	}, nil, key.Public())
	a.Server = httptest.NewServer(a)
	t.Cleanup(a.Close)
	return a
}

// signs is a certificate by the CA, or its own where it has none yet.
func (a *authority) signs(of, by *x509.Certificate, key any) *x509.Certificate {
	if by == nil {
		by = of
	}
	der, err := x509.CreateCertificate(rand.Reader, of, by, key, a.key)
	if err != nil {
		a.Error(err)
		return nil
	}
	made, err := x509.ParseCertificate(der)
	if err != nil {
		a.Error(err)
	}
	return made
}

// leaf is a certificate for the names.
func (a *authority) leaf(key any, names ...string) *x509.Certificate {
	serial, _ := rand.Int(rand.Reader, big.NewInt(1<<62))
	return a.signs(&x509.Certificate{
		SerialNumber: serial, DNSNames: names, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(90 * 24 * time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}, a.root, key)
}

func (a *authority) ordered() []string {
	a.mu.Lock()
	defer a.mu.Unlock()
	return slices.Clone(a.orders)
}

func (a *authority) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	a.mu.Lock()
	defer a.mu.Unlock()
	what, name, _ := strings.Cut(strings.TrimPrefix(r.URL.Path, "/"), "/")
	at := func(what string) string { return a.URL + "/" + what }
	var envelope struct{ Payload string }
	var asked struct {
		Identifiers []struct{ Value string }
		CSR         string
	}
	if r.Method == http.MethodPost {
		_ = json.NewDecoder(r.Body).Decode(&envelope)
		payload, _ := base64.RawURLEncoding.DecodeString(envelope.Payload)
		_ = json.Unmarshal(payload, &asked)
	}
	w.Header().Set("Replay-Nonce", rand.Text())
	says := func(status int, body map[string]any) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		_ = json.NewEncoder(w).Encode(body)
	}
	order := func(status int) {
		body := map[string]any{"status": "pending", "authorizations": []string{at("proof/" + name)}, "finalize": at("finish/" + name)}
		if a.proved[name] {
			body["status"] = "ready"
		}
		if a.made[name] != nil {
			body["status"], body["certificate"] = "valid", at("certificate/"+name)
		}
		w.Header().Set("Location", at("order/"+name))
		says(status, body)
	}
	challenge := func() map[string]any {
		status := map[bool]string{true: "valid", false: "pending"}[a.proved[name]]
		return map[string]any{"type": "tls-alpn-01", "url": at("ask/" + name), "token": "token", "status": status}
	}
	switch what {
	case "directory":
		says(http.StatusOK, map[string]any{"newNonce": at("nonce"), "newAccount": at("account"), "newOrder": at("orders")})
	case "nonce":
	case "account":
		w.Header().Set("Location", at("account/1"))
		says(http.StatusCreated, map[string]any{"status": "valid"})
	case "orders":
		name = asked.Identifiers[0].Value
		a.orders = append(a.orders, name)
		delete(a.made, name)
		order(http.StatusCreated)
	case "order":
		order(http.StatusOK)
	case "proof":
		says(http.StatusOK, map[string]any{
			"status": challenge()["status"], "identifier": map[string]string{"type": "dns", "value": name}, "challenges": []any{challenge()},
		})
	case "ask":
		a.proved[name] = a.finds(name) == nil
		says(http.StatusOK, challenge())
	case "finish":
		der, _ := base64.RawURLEncoding.DecodeString(asked.CSR)
		csr, err := x509.ParseCertificateRequest(der)
		if err != nil {
			a.Error(err)
			return
		}
		a.made[name] = a.leaf(csr.PublicKey, name).Raw
		order(http.StatusOK)
	case "certificate":
		for _, der := range [][]byte{a.made[name], a.root.Raw} {
			_ = pem.Encode(w, &pem.Block{Type: "CERTIFICATE", Bytes: der})
		}
	default:
		w.WriteHeader(http.StatusNotFound)
	}
}

// finds is whether the name leads to who asked for it.
func (a *authority) finds(name string) error {
	conn, err := tls.Dial("tcp", a.asksAt, &tls.Config{ServerName: name, NextProtos: []string{acme.ALPNProto}, InsecureSkipVerify: true})
	if err != nil {
		return err
	}
	defer conn.Close()
	is := conn.ConnectionState()
	if is.NegotiatedProtocol != acme.ALPNProto || !slices.Equal(is.PeerCertificates[0].DNSNames, []string{name}) ||
		!slices.ContainsFunc(is.PeerCertificates[0].Extensions, func(e pkix.Extension) bool { return e.Critical && e.Id.String() == "1.3.6.1.5.5.7.1.31" }) {
		return errors.New("it does not answer the challenge")
	}
	return nil
}

// ends is a router that ends TLS by these certificates, before a home that
// answers so.
func ends(t *testing.T, certificates Certificates, answer func(net.Conn, *bufio.Reader)) (address string, log *syncBuffer) {
	t.Helper()
	home := &raw{T: t, socket: filepath.Join(t.TempDir(), "http.sock"), over: make(chan struct{})}
	inside, err := net.Listen("unix", home.socket)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { inside.Close() })
	go func() {
		for {
			conn, err := inside.Accept()
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				answer(conn, bufio.NewReader(conn))
			}()
		}
	}()
	log = new(syncBuffer)
	server := NewServer(home, slog.New(slog.NewJSONHandler(log, nil)), certificates)
	outside, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	served := make(chan struct{})
	go func() {
		_ = Serve(server, outside)
		close(served)
	}()
	t.Cleanup(func() {
		server.Close()
		<-served
	})
	return outside.Addr().String(), log
}

// tells answers with the head of the request.
func tells(conn net.Conn, from *bufio.Reader) {
	text := head(from)
	_, _ = fmt.Fprintf(conn, "HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n%s", len(text), text)
}

// connects connects by TLS as a browser does, for the name.
func (a *authority) connects(address, name string) (*tls.Conn, error) {
	trusts := x509.NewCertPool()
	trusts.AddCert(a.root)
	return tls.DialWithDialer(&net.Dialer{Timeout: 10 * time.Second}, "tcp", address, &tls.Config{
		ServerName: name, RootCAs: trusts, NextProtos: []string{"h2", "http/1.1"},
	})
}

// asks sends a request to the name for the host, and is what comes back.
func (a *authority) asks(address, name, host string) (*http.Response, string, error) {
	conn, err := a.connects(address, name)
	if err != nil {
		return nil, "", err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
	if _, err := fmt.Fprintf(conn, "GET /path?query HTTP/1.1\r\nHost: %s\r\nX-Forwarded-For: 9.9.9.9\r\nForwarded: for=9.9.9.9\r\nX-Forwarded-Proto: http\r\n\r\n", host); err != nil {
		return nil, "", err
	}
	got, err := http.ReadResponse(bufio.NewReader(conn), nil)
	if err != nil {
		return nil, "", err
	}
	defer got.Body.Close()
	text, err := io.ReadAll(got.Body)
	return got, string(text), err
}

func TestACertificateIsMadeForAHomeAndForNoOtherName(t *testing.T) {
	ca := newAuthority(t)
	folder := filepath.Join(t.TempDir(), "certs")
	var mu sync.Mutex
	known := map[string]bool{host: true, "home-02.example": true}
	certificates := &ACME{Folder: folder, Directory: ca.URL + "/directory", Known: func(name string) bool {
		mu.Lock()
		defer mu.Unlock()
		return known[name]
	}}
	address, log := ends(t, certificates, tells)
	ca.asksAt = address
	got, text, err := ca.asks(address, host, host)
	if err != nil || got.StatusCode != http.StatusOK {
		t.Fatalf("%v, %v", got, err)
	}
	// Whoever connects is nobody's proxy.
	for line, is := range map[string]bool{
		"X-Forwarded-For: 127.0.0.1": true, "X-Forwarded-Proto: https": true, "X-Forwarded-Host: " + host: true, "9.9.9.9": false,
	} {
		if strings.Contains(text, line) != is {
			t.Errorf("the home is asked with %q: %v, in\n%s", line, !is, text)
		}
	}
	// It is made once, in whatever case it is asked for.
	if _, _, err := ca.asks(address, "HOME-01.example", strings.ToUpper(host)); err != nil {
		t.Error(err)
	}
	if orders := ca.ordered(); !slices.Equal(orders, []string{host}) {
		t.Errorf("it was asked for %v", orders)
	}
	// Nothing is made for a name that is no home's, nor asked.
	for _, name := range []string{"home-03.example", "example", "a.home-01.example"} {
		if _, _, err := ca.asks(address, name, host); err == nil {
			t.Errorf("%s has a certificate", name)
		}
	}
	if orders := ca.ordered(); len(orders) != 1 {
		t.Errorf("it was asked for %v", orders)
	}
	if _, _, err := ca.asks(address, "home-02.example", host); err != nil {
		t.Error(err)
	}
	about, err := os.Stat(folder)
	if err != nil || about.Mode().Perm() != 0o700 {
		t.Errorf("they are in a folder of mode %v, %v", about.Mode(), err)
	}

	// One that is removed is shown no more, and nothing is kept for it. The
	// others are as they were, and are not asked for again.
	mu.Lock()
	delete(known, host)
	mu.Unlock()
	old := certificates.current()
	if _, _, err := ca.asks(address, host, host); err == nil {
		t.Error("a home that is removed has a certificate")
	}
	if err := certificates.Forget(); err != nil {
		t.Error(err)
	}
	kept, err := os.ReadDir(folder)
	if err != nil || slices.ContainsFunc(kept, func(one os.DirEntry) bool { return strings.HasPrefix(one.Name(), host) }) || len(kept) != 2 {
		t.Errorf("there is kept %v, %v", kept, err)
	}
	if ca.finds(host) == nil {
		t.Error("it proves to a CA that the name is its own")
	}
	if _, err := old.Client.Discover(t.Context()); err == nil {
		if _, err := old.Client.AuthorizeOrder(t.Context(), acme.DomainIDs(host)); err == nil {
			t.Error("the CA may be asked for its next one")
		}
	}
	if _, _, err := ca.asks(address, "home-02.example", "home-02.example"); err != nil {
		t.Error(err)
	}
	if orders := ca.ordered(); !slices.Equal(orders, []string{host, "home-02.example"}) {
		t.Errorf("it was asked for %v", orders)
	}
	// One that is made after that has its own.
	mu.Lock()
	known["home-04.example"] = true
	mu.Unlock()
	if _, _, err := ca.asks(address, "home-04.example", "home-04.example"); err != nil {
		t.Error(err)
	}
	if text := log.String(); strings.Contains(text, "path") || strings.Contains(text, "9.9.9.9") {
		t.Errorf("it wrote down\n%s", text)
	}
}

// writes puts a certificate for the names where the operator has theirs.
func (a *authority) writes(folder string, names ...string) *Files {
	a.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		a.Fatal(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		a.Fatal(err)
	}
	f := &Files{Certificate: filepath.Join(folder, "certificate.pem"), Key: filepath.Join(folder, "key.pem"), Log: slog.New(slog.DiscardHandler)}
	if err := errors.Join(
		os.WriteFile(f.Certificate, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: a.leaf(key.Public(), names...).Raw}), 0o644),
		os.WriteFile(f.Key, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}), 0o600),
	); err != nil {
		a.Fatal(err)
	}
	return f
}

func TestTheOperatorsOwnCertificateIsForEveryHome(t *testing.T) {
	ca := newAuthority(t)
	folder := t.TempDir()
	certificates := ca.writes(folder, "*.example")
	if err := certificates.Read(); err != nil {
		t.Fatal(err)
	}
	address, _ := ends(t, certificates, tells)
	for _, one := range []struct {
		name, host string
		status     int
	}{
		{host, host, http.StatusOK}, {host, host + ":8443", http.StatusOK},
		// By one certificate a client may come for one name and ask for another.
		{"home-02.example", host, http.StatusMisdirectedRequest},
		{host, "home-02.example", http.StatusMisdirectedRequest},
		{"home-02.example", "home-02.example", http.StatusMisdirectedRequest},
	} {
		if got, _, err := ca.asks(address, one.name, one.host); err != nil || got.StatusCode != one.status {
			t.Errorf("%s for %s: %v, %v", one.name, one.host, got, err)
		}
	}
	conn, err := ca.connects(address, host)
	if err != nil {
		t.Fatal(err)
	}
	if is := conn.ConnectionState(); is.NegotiatedProtocol != "http/1.1" {
		t.Errorf("it speaks %q", is.NegotiatedProtocol)
	}
	conn.Close()

	// Another in its place is shown before long, and half of one is not.
	was := certificates.held
	if err := os.WriteFile(certificates.Certificate, []byte("half"), 0o644); err != nil {
		t.Fatal(err)
	}
	certificates.looked = time.Time{}
	if is, err := certificates.GetCertificate(nil); err != nil || is != was {
		t.Errorf("%v, %v", is, err)
	}
	ca.writes(folder, "*.example")
	if is, err := certificates.GetCertificate(nil); err != nil || is != was {
		t.Errorf("it was looked at at once: %v, %v", is, err)
	}
	certificates.looked = time.Now().Add(-lookAfter)
	if is, err := certificates.GetCertificate(nil); err != nil || is == was {
		t.Errorf("it is the last one still: %v, %v", is, err)
	}
}

func TestAKeyThatIsEverybodysIsNotTaken(t *testing.T) {
	ca := newAuthority(t)
	f := ca.writes(t.TempDir(), "*.example")
	if err := os.Chmod(f.Key, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := f.Read(); err == nil {
		t.Error("it was taken")
	}
	if err := os.Chmod(f.Key, 0o640); err != nil {
		t.Fatal(err)
	}
	if err := f.Read(); err != nil {
		t.Error(err)
	}
	other := ca.writes(t.TempDir(), "*.example")
	f.Key = other.Key
	if err := f.Read(); err == nil {
		t.Error("a key of another certificate was taken")
	}
}

func TestAWebSocketComesByTLSAndEndsOneSideAtATime(t *testing.T) {
	ca := newAuthority(t)
	certificates := ca.writes(t.TempDir(), "*.example")
	address, _ := ends(t, certificates, func(conn net.Conn, from *bufio.Reader) {
		head(from)
		_, _ = io.WriteString(conn, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
		echoed, _ := io.Copy(conn, from)
		_, _ = fmt.Fprintf(conn, " %d bytes", echoed)
	})
	certificates.looked = time.Time{}
	conn, err := ca.connects(address, host)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
	if _, err := fmt.Fprintf(conn, "GET /sync HTTP/1.1\r\nHost: %s\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\nhello", host); err != nil {
		t.Fatal(err)
	}
	from := bufio.NewReader(conn)
	if got, err := http.ReadResponse(from, nil); err != nil || got.StatusCode != http.StatusSwitchingProtocols {
		t.Fatalf("%v, %v", got, err)
	}
	if err := conn.CloseWrite(); err != nil {
		t.Fatal(err)
	}
	if said, err := io.ReadAll(from); err != nil || string(said) != "hello 5 bytes" {
		t.Errorf("it said %q, %v", said, err)
	}
}
