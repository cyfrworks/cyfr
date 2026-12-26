// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package route

import (
	"context"
	"crypto/tls"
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

// ACME has a certificate made for each home's name by a CA, the first time
// somebody connects to it, and made anew before that ends.
type ACME struct {
	// Known is whether a home of this node has the name now. For no other is
	// anything asked of the CA, or shown.
	Known func(host string) bool
	// Folder is where certificates and their keys are kept.
	Folder string
	// Directory is the CA's address, and Email whom it may write to, or empty.
	Directory, Email string
	// Client is how the CA is reached, or nil for the usual way.
	Client *http.Client

	mu      sync.Mutex
	manager *autocert.Manager
	// retire ends what the manager would yet ask of the CA.
	retire func()
}

// errUnknown is of a name that is no home's.
var errUnknown = errors.New("no home has this name")

// GetCertificate asks whether the name is a home's first, whoever connects:
// a CA that is to see that the name leads here does as well.
func (a *ACME) GetCertificate(hello *tls.ClientHelloInfo) (*tls.Certificate, error) {
	if !a.knows(hello.ServerName) {
		return nil, errUnknown
	}
	return a.current().GetCertificate(hello)
}

func (a *ACME) knows(name string) bool {
	return a.Known(strings.ToLower(strings.TrimSuffix(name, ".")))
}

func (a *ACME) current() *autocert.Manager {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.manager == nil {
		asks, retire := context.WithCancel(context.Background())
		client := http.Client{Timeout: time.Minute}
		if a.Client != nil {
			client = *a.Client
		}
		client.Transport = until{asks, client.Transport}
		a.retire = retire
		a.manager = &autocert.Manager{
			Prompt: autocert.AcceptTOS, Cache: autocert.DirCache(a.Folder), Email: a.Email,
			Client: &acme.Client{DirectoryURL: a.Directory, HTTPClient: &client},
			HostPolicy: func(_ context.Context, name string) error {
				if !a.knows(name) {
					return errUnknown
				}
				return nil
			},
		}
	}
	return a.manager
}

// until is a way to the CA until its context ends.
type until struct {
	context.Context
	by http.RoundTripper
}

func (u until) RoundTrip(request *http.Request) (*http.Response, error) {
	if err := u.Err(); err != nil {
		return nil, err
	}
	by := u.by
	if by == nil {
		by = http.DefaultTransport
	}
	return by.RoundTrip(request)
}

// Forget takes away what is kept for names that are no home's any more, and
// asks the CA nothing for them from here on.
func (a *ACME) Forget() error {
	kept, err := os.ReadDir(a.Folder)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	var failed error
	forgot := false
	for _, one := range kept {
		// A name, and what is kept for it after a plus. The account's own key
		// is after one with a plus too, and that is no home's name.
		name, _, _ := strings.Cut(one.Name(), "+")
		if name == "acme_account" || a.Known(name) {
			continue
		}
		forgot = true
		failed = errors.Join(failed, os.Remove(filepath.Join(a.Folder, one.Name())))
	}
	if forgot {
		a.mu.Lock()
		defer a.mu.Unlock()
		if a.manager != nil {
			a.retire()
			a.manager = nil
		}
	}
	return failed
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
