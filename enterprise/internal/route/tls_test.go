// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package route

import (
	"bufio"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"io/fs"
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

	"github.com/cyfrworks/cyfr/enterprise/internal/store"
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

	// left is how long a certificate has yet, if not all of its time.
	left time.Duration
	// making is called as a certificate is asked for that is as good as made,
	// or nil.
	making func()
	// asking is called before a name is asked at whether it is its owner's, or
	// nil.
	asking func()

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
	const whole = 90 * 24 * time.Hour
	ends := time.Now().Add(whole - time.Hour)
	if a.left != 0 {
		ends = time.Now().Add(a.left)
	}
	return a.signs(&x509.Certificate{
		SerialNumber: serial, DNSNames: names, NotBefore: ends.Add(-whole), NotAfter: ends,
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
		delete(a.proved, name) // Each time anew.
		order(http.StatusCreated)
	case "order":
		order(http.StatusOK)
	case "proof":
		says(http.StatusOK, map[string]any{
			"status": challenge()["status"], "identifier": map[string]string{"type": "dns", "value": name}, "challenges": []any{challenge()},
		})
	case "ask":
		if a.asking != nil {
			a.asking()
		}
		a.proved[name] = a.finds(name) == nil
		says(http.StatusOK, challenge())
	case "finish":
		if a.making != nil {
			a.making()
		}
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
	server := NewServer(home, slog.New(slog.NewJSONHandler(log, nil)), certificates, new(Seen))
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

// names are homes by their names, each the one its name says, and the state
// it is in.
type names struct {
	mu  sync.Mutex
	all map[string]store.State
}

func (n *names) Named(host string) (string, store.State, bool) {
	n.mu.Lock()
	defer n.mu.Unlock()
	state, is := n.all[host]
	return "id of " + host, state, is
}

// is has the home at host be in the state, or be none where it is empty.
func (n *names) is(host string, state store.State) {
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.all[host] = state; state == "" {
		delete(n.all, host)
	}
}

// certifies is an ACME for these homes, by the CA of the test.
func (a *authority) certifies(homes *names) *ACME {
	certificates := &ACME{Folder: filepath.Join(a.TempDir(), "certs"), Directory: a.URL + "/directory", Names: homes, Log: slog.New(slog.DiscardHandler)}
	// A certificate that ends soon is made anew by a clock of its own, which
	// nobody waits for. With no home left none is kept, and whoever has the
	// lock that keeping one takes knows that none is being kept either: from
	// then on nothing is put in the folder, which goes after this.
	a.Cleanup(func() {
		homes.mu.Lock()
		clear(homes.all)
		homes.mu.Unlock()
		certificates.mu.Lock()
		defer certificates.mu.Unlock()
		if certificates.retire != nil {
			certificates.retire()
		}
	})
	return certificates
}

func TestACertificateIsMadeForAHomeAndForNoOtherName(t *testing.T) {
	ca := newAuthority(t)
	known := &names{all: map[string]store.State{host: store.Open, "home-02.example": store.Closed}}
	certificates := ca.certifies(known)
	folder := certificates.Folder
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
	known.is(host, "")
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
	known.is("home-04.example", store.Closed)
	if _, _, err := ca.asks(address, "home-04.example", "home-04.example"); err != nil {
		t.Error(err)
	}
	if text := log.String(); strings.Contains(text, "path") || strings.Contains(text, "9.9.9.9") {
		t.Errorf("it wrote down\n%s", text)
	}
}

// Nothing is made for a home that is held. Where it had a certificate that is
// shown, by which whoever asks for it is told to come back.
func TestNoCertificateIsMadeForAHomeThatIsHeld(t *testing.T) {
	ca := newAuthority(t)
	const other = "home-02.example"
	known := &names{all: map[string]store.State{host: store.Closed, other: store.Barred}}
	certificates := ca.certifies(known)
	address, _ := ends(t, certificates, tells)
	ca.asksAt = address
	if _, _, err := ca.asks(address, host, host); err != nil {
		t.Fatal(err)
	}
	for _, state := range []store.State{store.Barred, store.Moving, store.Standby} {
		known.is(host, state)
		known.is(other, state)
		if conn, err := ca.connects(address, host); err != nil {
			t.Errorf("one that is %s and has a certificate: %v", state, err)
		} else {
			conn.Close()
		}
		// Whoever takes no such key is not another reason to make one.
		trusts := x509.NewCertPool()
		trusts.AddCert(ca.root)
		conn, err := tls.Dial("tcp", address, &tls.Config{ServerName: host, RootCAs: trusts, MaxVersion: tls.VersionTLS12, CipherSuites: []uint16{tls.TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256}})
		if err == nil {
			conn.Close()
			t.Errorf("one that is %s has a certificate it had not", state)
		}
		if _, err := ca.connects(address, other); err == nil {
			t.Errorf("one that is %s and has none is shown one", state)
		}
		if ca.finds(host) == nil || ca.finds(other) == nil {
			t.Errorf("one that is %s proves to a CA that its name is its own", state)
		}
	}
	if orders := ca.ordered(); !slices.Equal(orders, []string{host}) {
		t.Errorf("it was asked for %v", orders)
	}
}

// had puts a certificate for the name where the last ones are kept, which has
// so long yet.
func (a *authority) had(certificates *ACME, name string, left time.Duration) {
	a.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		a.Fatal(err)
	}
	der, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		a.Fatal(err)
	}
	a.keeps(certificates, name, name, left, key.Public(), &pem.Block{Type: "EC PRIVATE KEY", Bytes: der})
}

// hadRSA is had, of the kind that whoever takes no other is shown, kept where
// autocert keeps those.
func (a *authority) hadRSA(certificates *ACME, name string, left time.Duration) {
	a.Helper()
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		a.Fatal(err)
	}
	a.keeps(certificates, name+"+rsa", name, left, key.Public(), &pem.Block{Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(key)})
}

func (a *authority) keeps(certificates *ACME, as, name string, left time.Duration, public any, key *pem.Block) {
	a.Helper()
	a.left = left
	defer func() { a.left = 0 }()
	text := append(pem.EncodeToMemory(key), pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: a.leaf(public, name).Raw})...)
	if err := errors.Join(os.MkdirAll(certificates.Folder, 0o700), os.WriteFile(filepath.Join(certificates.Folder, as), text, 0o600)); err != nil {
		a.Fatal(err)
	}
}

// Of a home that is held one that is good is shown, and one that has ended is
// not, and is not made anew: neither as somebody connects nor by the clock.
func TestTheCAIsAskedForNothingWhileAHomeIsHeld(t *testing.T) {
	ca := newAuthority(t)
	known := &names{all: map[string]store.State{host: store.Barred}}
	certificates := ca.certifies(known)
	address, _ := ends(t, certificates, tells)
	ca.asksAt = address
	for _, state := range []store.State{store.Barred, store.Moving, store.Standby} {
		known.is(host, state)
		for left, shown := range map[time.Duration]bool{-time.Hour: false, time.Hour: true, 200 * 24 * time.Hour: false} {
			ca.had(certificates, host, left) // The last is of a time to come.
			if _, err := certificates.GetCertificate(&tls.ClientHelloInfo{ServerName: host}); (err == nil) != shown {
				t.Errorf("one that is %s and has one for %s: %v", state, left, err)
			}
			if conn, err := ca.connects(address, host); (err == nil) != shown {
				t.Errorf("one that is %s and has one for %s is shown it: %v", state, left, err)
			} else if err == nil {
				conn.Close()
			}
		}
		if err := os.WriteFile(filepath.Join(certificates.Folder, host), []byte("half"), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := ca.connects(address, host); err == nil {
			t.Error("half of one is shown")
		}
	}
	if orders := ca.ordered(); len(orders) != 0 {
		t.Errorf("it was asked for %v", orders)
	}
	// The manager asks by itself, for one that ends soon, and is stopped on the
	// way.
	known.is(host, store.Closed)
	ca.had(certificates, host, -time.Hour)
	ca.left, ca.making = 5*24*time.Hour, func() { known.is(host, store.Barred) }
	if conn, err := ca.connects(address, host); err == nil {
		conn.Close()
	}
	client := certificates.current().Client
	for name, may := range map[string]bool{host: false, "none.example": false, "home-02.example": true} {
		known.is("home-02.example", store.Closed)
		if _, err := client.AuthorizeOrder(t.Context(), acme.DomainIDs(name)); (err == nil) != may {
			t.Errorf("an order for %s: %v", name, err)
		}
	}
	time.Sleep(50 * time.Millisecond) // In which it is made anew, if it is.
	if orders := ca.ordered(); !slices.Equal(orders, []string{host, "home-02.example"}) {
		t.Errorf("it was asked for %v", orders)
	}
}

// A home may have two certificates, of which each client takes one, and is
// shown it while the home is held as before. One of another name is none.
func TestAHomeThatIsHeldIsShownTheCertificateThatTheClientTakes(t *testing.T) {
	ca := newAuthority(t)
	known := &names{all: map[string]store.State{host: store.Closed, "home-02.example": store.Closed}}
	certificates := ca.certifies(known)
	address, _ := ends(t, certificates, tells)
	ca.asksAt = address
	trusts := x509.NewCertPool()
	trusts.AddCert(ca.root)
	// shown is the kind of the certificate that a client is shown which takes
	// one kind alone, or any.
	shown := func(suites ...uint16) string {
		conn, err := tls.Dial("tcp", address, &tls.Config{ServerName: host, RootCAs: trusts, MaxVersion: tls.VersionTLS12, CipherSuites: suites})
		if err != nil {
			return ""
		}
		defer conn.Close()
		return conn.ConnectionState().PeerCertificates[0].PublicKeyAlgorithm.String()
	}
	const byRSA, byECDSA = tls.TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256, tls.TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256
	// By whoever takes no other the CA makes one of that kind.
	if kind := shown(byRSA); kind != "RSA" {
		t.Fatalf("it is shown one of %q", kind)
	}
	for _, state := range []store.State{store.Barred, store.Moving, store.Standby} {
		known.is(host, state)
		if rsa, any, ecdsa := shown(byRSA), shown(byRSA, byECDSA), shown(byECDSA); rsa != "RSA" || any != "RSA" || ecdsa != "" {
			t.Errorf("one that is %s is shown as %q, %q and %q", state, rsa, any, ecdsa)
		}
	}
	ca.had(certificates, host, time.Hour)
	if rsa, any, ecdsa := shown(byRSA), shown(byRSA, byECDSA), shown(byECDSA); rsa != "RSA" || any != "ECDSA" || ecdsa != "ECDSA" {
		t.Errorf("one that has both is shown as %q, %q and %q", rsa, any, ecdsa)
	}
	ca.hadRSA(certificates, host, -time.Hour)
	if rsa := shown(byRSA); rsa != "" {
		t.Error("one that has ended is shown")
	}
	// Whatever is where its own is to be is not its own.
	for _, key := range []string{host, host + "+rsa"} {
		for _, one := range []string{host, host + "+rsa"} {
			if err := os.RemoveAll(filepath.Join(certificates.Folder, one)); err != nil {
				t.Fatal(err)
			}
		}
		ca.had(certificates, "home-02.example", time.Hour)
		if err := os.Rename(filepath.Join(certificates.Folder, "home-02.example"), filepath.Join(certificates.Folder, key)); err != nil {
			t.Fatal(err)
		}
		if one, err := certificates.GetCertificate(&tls.ClientHelloInfo{ServerName: host}); err == nil {
			t.Errorf("by %s it is shown one for %v", key, one.Leaf.DNSNames)
		}
	}
	if orders := ca.ordered(); !slices.Equal(orders, []string{host}) {
		t.Errorf("it was asked for %v", orders)
	}
}

// One that a home has is made anew by itself, and not while it is held.
func TestNoCertificateIsMadeAnewForAHomeThatIsHeld(t *testing.T) {
	ca := newAuthority(t)
	known := &names{all: map[string]store.State{host: store.Closed}}
	certificates := ca.certifies(known)
	address, _ := ends(t, certificates, tells)
	asked, again := 0, make(chan struct{})
	ca.asksAt, ca.left = address, 5*24*time.Hour
	ca.asking = func() {
		if asked++; asked == 2 {
			known.is(host, store.Barred)
			defer close(again)
		}
	}
	if _, _, err := ca.asks(address, host, host); err != nil {
		t.Fatal(err)
	}
	select {
	case <-again:
	case <-time.After(10 * time.Second):
		t.Fatal("it is not made anew, and nothing is tested")
	}
	ca.mu.Lock() // Which the CA has until it has asked there.
	defer ca.mu.Unlock()
	if ca.proved[host] {
		t.Error("it has proved that its name is its own")
	}
}

// A home may be removed while its first certificate is made: that is not kept
// then, whoever is told of the removal first.
func TestACertificateIsNotKeptForAHomeThatIsGoneByThen(t *testing.T) {
	for what, forgets := range map[string]bool{"and is forgotten": true, "and is not yet": false} {
		t.Run(what, func(t *testing.T) {
			ca := newAuthority(t)
			known := &names{all: map[string]store.State{host: store.Closed}}
			certificates := ca.certifies(known)
			address, _ := ends(t, certificates, tells)
			ca.asksAt = address
			ca.making = func() {
				known.is(host, "")
				if forgets {
					if err := certificates.Forget(); err != nil {
						t.Error(err)
					}
				}
			}
			if conn, err := ca.connects(address, host); err == nil {
				conn.Close()
			}
			if len(ca.ordered()) != 1 {
				t.Fatal("none was made, and nothing was tested")
			}
			all, err := os.ReadDir(certificates.Folder)
			if err != nil || slices.ContainsFunc(all, func(one os.DirEntry) bool { return strings.HasPrefix(one.Name(), host) }) {
				t.Errorf("there is kept %v, %v", all, err)
			}
		})
	}
}

// asked are homes that are asked after each time by whoever does, first.
type asked struct {
	*names
	after func(host string)
}

func (a asked) Named(host string) (string, store.State, bool) {
	a.after(host)
	return a.names.Named(host)
}

// What is gone by the time it is to be taken away, as autocert takes a proof
// away once the CA has it, is no failure of that. Whatever else keeps a file
// where it is is one, and keeps no other there.
func TestWhatIsGoneAlreadyIsForgotten(t *testing.T) {
	folder := t.TempDir()
	proof, stays, last := filepath.Join(folder, "a.example+token"), filepath.Join(folder, "b.example"), filepath.Join(folder, "c.example")
	taken := 0
	certificates := &ACME{Folder: folder, Log: slog.New(slog.DiscardHandler), Names: asked{&names{}, func(host string) {
		if host != "a.example" {
			return
		}
		// It was there as the folder was read, and Forget has not come to it.
		if err := os.Remove(proof); err != nil {
			t.Error(err)
		}
		taken++
	}}}
	writes := func(path string) {
		t.Helper()
		if err := os.WriteFile(path, nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	writes(proof)
	writes(last)
	if err := certificates.Forget(); err != nil || taken != 1 {
		t.Errorf("%d were taken away under it, and it says %v", taken, err)
	}
	// A folder that something is in is taken away by nobody.
	writes(proof)
	writes(last)
	if err := os.Mkdir(stays, 0o700); err != nil {
		t.Fatal(err)
	}
	writes(filepath.Join(stays, "something"))
	err := certificates.Forget()
	if failed := new(fs.PathError); !errors.As(err, &failed) || failed.Path != stays || errors.Is(err, fs.ErrNotExist) {
		t.Errorf("it says %v", err)
	}
	if left, err := os.ReadDir(folder); err != nil || len(left) != 1 || left[0].Name() != "b.example" {
		t.Errorf("there is left %v, %v", left, err)
	}
}

// Its operator is told why a home has no certificate, once in a while however
// often somebody connects, and by the home's id.
func TestAHomeThatHasNoCertificateIsReported(t *testing.T) {
	ca := newAuthority(t)
	certificates := ca.certifies(&names{all: map[string]store.State{host: store.Closed}})
	wrote := new(syncBuffer)
	certificates.Directory, certificates.Log = "http://127.0.0.1:1/directory", slog.New(slog.NewJSONHandler(wrote, nil))
	address, _ := ends(t, certificates, tells)
	for range 5 {
		for _, name := range []string{host, "none.example"} {
			if _, _, err := ca.asks(address, name, name); err == nil {
				t.Errorf("%s has a certificate", name)
			}
		}
	}
	text := wrote.String()
	if strings.Count(text, "a home has no certificate") != 1 || !strings.Contains(text, `"home":"id of `+host+`"`) || !strings.Contains(text, "refused") || strings.Contains(text, "none.example") {
		t.Errorf("it wrote down\n%s", text)
	}
	// One that is not made anew in time is said, before it ends.
	certificates = ca.certifies(&names{all: map[string]store.State{host: store.Closed}})
	ca.left, certificates.Log = 5*24*time.Hour, slog.New(slog.NewJSONHandler(wrote, nil))
	address, _ = ends(t, certificates, tells)
	ca.asksAt = address
	if _, _, err := ca.asks(address, host, host); err != nil {
		t.Error(err)
	}
	if text := wrote.String(); !strings.Contains(text, "is not made anew") {
		t.Errorf("it wrote down\n%s", text)
	}
	for left, soon := range map[time.Duration]bool{8 * 24 * time.Hour: true, 30 * 24 * time.Hour: false} {
		if is := endsSoon(&x509.Certificate{NotBefore: time.Now().Add(left - 90*24*time.Hour), NotAfter: time.Now().Add(left)}); is != soon {
			t.Errorf("one that has %s left ends soon: %v", left, is)
		}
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
