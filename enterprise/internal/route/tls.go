// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package route

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/acme"
	"golang.org/x/crypto/acme/autocert"

	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// Certificates are what a node that has its homes' names to itself shows
// whoever connects.
type Certificates interface {
	GetCertificate(*tls.ClientHelloInfo) (*tls.Certificate, error)
}

// terminates is how a server ends TLS with these. It speaks HTTP/1.1 alone,
// by which a WebSocket comes too, and what a CA asks a name by.
func terminates(certificates Certificates) *tls.Config {
	return &tls.Config{
		MinVersion: tls.VersionTLS12, NextProtos: []string{"http/1.1", acme.ALPNProto},
		GetCertificate: certificates.GetCertificate,
	}
}

// isNamed is whether a request is for the name its connection was made to.
// One certificate may be for more names than one, and a connection for one of
// them is no way to another.
func isNamed(request *http.Request) bool {
	return request.TLS == nil || strings.EqualFold(strings.TrimSuffix(request.TLS.ServerName, "."), hostname(request.Host))
}

// Names are the homes that names lead to, and the state each is in.
type Names interface {
	Named(host string) (id string, state store.State, is bool)
}

// ACME has a certificate made for each home's name by a CA, the first time
// somebody connects to it, and made anew before that ends.
type ACME struct {
	// Names are the homes there are now. For no other name is anything asked
	// of the CA, or shown, and for that of a home that is held nothing is made.
	Names Names
	// Folder is where certificates and their keys are kept.
	Folder string
	// Directory is the CA's address, and Email whom it may write to, or empty.
	Directory, Email string
	// Client is how the CA is reached, or nil for the usual way.
	Client *http.Client
	Log    *slog.Logger

	mu      sync.Mutex
	manager *autocert.Manager
	// retire ends what the manager would yet ask of the CA.
	retire func()
	// said is when it was written down last that a home has no certificate.
	said map[string]time.Time
}

var (
	// errUnknown is of a name that is no home's, and errHeld of one whose home
	// is held and has no certificate, or had: none is made for it meanwhile.
	errUnknown = errors.New("no home has this name")
	errHeld    = errors.New("the home is held, and has none that is good")
)

// GetCertificate asks whether the name is a home's first, whoever connects:
// a CA that is to see that the name leads here does as well.
func (a *ACME) GetCertificate(hello *tls.ClientHelloInfo) (*tls.Certificate, error) {
	name := strings.ToLower(strings.TrimSuffix(hello.ServerName, "."))
	id, state, is := a.Names.Named(name)
	if !is {
		return nil, errUnknown
	}
	if held(state) {
		// The CA is asked for nothing by that, and is proved nothing.
		return a.had(name, hello)
	}
	certificate, err := a.current().GetCertificate(hello)
	switch {
	case err != nil:
		a.says(id, err)
	case endsSoon(certificate.Leaf):
		// It is made anew long before, and why it was not nobody says.
		a.says(id, fmt.Errorf("it ends on %s, and is not made anew", certificate.Leaf.NotAfter.UTC().Format(time.DateOnly)))
	}
	return certificate, err
}

// held is whether nobody opens a home in the state, for as long as it takes.
func held(state store.State) bool {
	return state == store.Barred || state == store.Moving || state == store.Standby
}

// had is the certificate that a home which is held has from before, by which
// whoever asks for it is told to come back. There may be two, as autocert
// keeps them: by the name one of the kind that is usual, and after a plus one
// for whoever takes no such. The one that the client takes is shown.
func (a *ACME) had(name string, hello *tls.ClientHelloInfo) (had *tls.Certificate, err error) {
	err = errHeld
	for _, key := range []string{name, name + "+rsa"} {
		one, failed := a.good(name, key)
		if failed != nil {
			continue
		}
		if hello.SupportsCertificate(one) == nil {
			return one, nil
		}
		if had == nil {
			had, err = one, nil
		}
	}
	return had, err
}

// good is what is kept by the key, if that is a certificate for the name, and
// is good now.
func (a *ACME) good(name, key string) (*tls.Certificate, error) {
	// The key is first in it, and then the certificate and those above it.
	text, err := os.ReadFile(filepath.Join(a.Folder, key))
	if err != nil {
		return nil, err
	}
	one, err := tls.X509KeyPair(text, text)
	if err != nil {
		return nil, err
	}
	if now := time.Now(); now.Before(one.Leaf.NotBefore) || now.After(one.Leaf.NotAfter) {
		return nil, errHeld
	}
	return &one, one.Leaf.VerifyHostname(name)
}

// orders fails unless a certificate may be asked for of the CA for the name.
func (a *ACME) orders(name string) error {
	_, state, is := a.Names.Named(name)
	switch {
	case !is:
		return errUnknown
	case held(state):
		return errHeld
	}
	return nil
}

// endsSoon is whether the certificate has a tenth of its time left, or less.
func endsSoon(is *x509.Certificate) bool {
	return is != nil && time.Until(is.NotAfter) < is.NotAfter.Sub(is.NotBefore)/10
}

// sayAgain is how often it is written down that a home has no certificate:
// whoever connects may do so as often as they like.
const sayAgain = time.Minute

func (a *ACME) says(id string, why error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if last, is := a.said[id]; is && time.Since(last) < sayAgain {
		return
	}
	if a.said == nil {
		a.said = map[string]time.Time{}
	}
	a.said[id] = time.Now()
	a.Log.Error("a home has no certificate", "home", id, "why", why)
}

func (a *ACME) current() *autocert.Manager {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.manager == nil {
		client := http.Client{Timeout: time.Minute}
		if a.Client != nil {
			client = *a.Client
		}
		asks, retire := context.WithCancel(context.Background())
		client.Transport, a.retire = way{asks, a, client.Transport}, retire
		a.manager = &autocert.Manager{
			Prompt: autocert.AcceptTOS, Cache: kept{autocert.DirCache(a.Folder), a}, Email: a.Email,
			Client:     &acme.Client{DirectoryURL: a.Directory, HTTPClient: &client},
			HostPolicy: func(_ context.Context, name string) error { return a.orders(name) },
		}
	}
	return a.manager
}

// kept is what is kept. A certificate that was made while its home was
// removed is not.
type kept struct {
	autocert.DirCache
	of *ACME
}

func (k kept) Put(ctx context.Context, key string, data []byte) error {
	k.of.mu.Lock()
	defer k.of.mu.Unlock()
	if !k.of.keeps(key) {
		return errUnknown
	}
	return k.DirCache.Put(ctx, key, data)
}

// keeps is whether what is kept by the key is a home's, or the account's: a
// name, and what is kept for it after a plus. The account's own key is after
// one with a plus too, and that is no home's name.
func (a *ACME) keeps(key string) bool {
	name, _, _ := strings.Cut(key, "+")
	_, _, is := a.Names.Named(name)
	return is || name == "acme_account"
}

// way is the way to the CA until its context ends. By it no order goes for a
// name that none is to be made for, whoever asks: a certificate that is made
// anew is asked for by a clock, and by no connection.
type way struct {
	context.Context
	of *ACME
	by http.RoundTripper
}

func (w way) RoundTrip(request *http.Request) (*http.Response, error) {
	if err := w.Err(); err != nil {
		return nil, err
	}
	if err := w.of.asks(request); err != nil {
		return nil, err
	}
	by := w.by
	if by == nil {
		by = http.DefaultTransport
	}
	return by.RoundTrip(request)
}

// asks fails where the request is for a certificate that is not to be made.
// Every request to a CA is signed, and what it says is the payload (RFC 8555,
// 6.2): of all there are an order alone has identifiers (7.4).
func (a *ACME) asks(request *http.Request) error {
	if request.Body == nil {
		return nil
	}
	if request.GetBody == nil {
		return errors.New("a request to the CA is not to be read")
	}
	body, err := request.GetBody()
	if err != nil {
		return err
	}
	defer body.Close()
	var signed struct{ Payload string }
	if err := json.NewDecoder(body).Decode(&signed); err != nil {
		return fmt.Errorf("a request to the CA does not read: %w", err)
	}
	payload, err := base64.RawURLEncoding.DecodeString(signed.Payload)
	if err != nil {
		return fmt.Errorf("a request to the CA does not read: %w", err)
	}
	var said struct{ Identifiers []struct{ Value string } }
	_ = json.Unmarshal(payload, &said) // It may be none, or empty.
	for _, one := range said.Identifiers {
		if err := a.orders(one.Value); err != nil {
			return err
		}
	}
	return nil
}

// Forget takes away what is kept for names that are no home's any more, and
// asks the CA nothing for them from here on, whatever was under way.
func (a *ACME) Forget() error {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.manager != nil {
		a.retire()
		a.manager = nil
	}
	all, err := os.ReadDir(a.Folder)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	for _, one := range all {
		if a.keeps(one.Name()) {
			continue
		}
		// What autocert itself takes away meanwhile, a proof that the CA has
		// asked for, is gone as it is to be.
		if failed := os.Remove(filepath.Join(a.Folder, one.Name())); !errors.Is(failed, fs.ErrNotExist) {
			err = errors.Join(err, failed)
		}
	}
	return err
}

// Files is one certificate for every home's name, which the operator has
// made and puts another in the place of. It is read again once it changed.
type Files struct {
	Certificate, Key string
	Log              *slog.Logger

	mu     sync.Mutex
	held   *tls.Certificate
	read   [2]stamp
	looked time.Time
}

// stamp is what a file was when it was read.
type stamp struct {
	at   time.Time
	size int64
}

// lookAfter is how often the files are looked at at the most.
const lookAfter = time.Minute

// Read reads the two files, of which the key may be nobody's to read but
// this user's and its group's.
func (f *Files) Read() error {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.reads()
}

func (f *Files) reads() error {
	f.looked = time.Now()
	var now [2]stamp
	for i, path := range []string{f.Certificate, f.Key} {
		about, err := os.Stat(path)
		if err != nil {
			return err
		}
		if path == f.Key && about.Mode().Perm()&0o007 != 0 {
			return fmt.Errorf("%s is every user's on this machine, and the homes' are among them", path)
		}
		now[i] = stamp{about.ModTime(), about.Size()}
	}
	if f.held != nil && now == f.read {
		return nil
	}
	f.read = now
	held, err := tls.LoadX509KeyPair(f.Certificate, f.Key)
	if err != nil {
		return err
	}
	f.held = &held
	return nil
}

// GetCertificate is the one there is, whatever name it is asked for: a name
// that is no home's is refused as any request for it is.
func (f *Files) GetCertificate(*tls.ClientHelloInfo) (*tls.Certificate, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if time.Since(f.looked) >= lookAfter {
		// Half of a new one may be there, and is the other half's to wait for.
		if err := f.reads(); err != nil {
			f.Log.Error("the certificate is as it was", "why", err)
		}
	}
	if f.held == nil {
		return nil, errors.New("there is no certificate")
	}
	return f.held, nil
}
