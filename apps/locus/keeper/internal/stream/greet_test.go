// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package stream

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"net"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	ls "github.com/cyfr/locus/keeper/internal/wire/locusstream"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

func identity(name string, seed byte) locushomes.Identity {
	var s [ed25519.SeedSize]byte
	s[0] = seed
	return locushomes.NewIdentity(name, s)
}

func known(ids ...locushomes.Identity) map[string]ed25519.PublicKey {
	out := map[string]ed25519.PublicKey{}
	for _, id := range ids {
		out[id.Name] = id.Key().Public().(ed25519.PublicKey)
	}
	return out
}

// serve takes connections under config until t ends, and hands each on once
// TLS is done.
func serve(t *testing.T, config *tls.Config, on func(*tls.Conn)) string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			raw, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				conn := tls.Server(raw, config)
				_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
				if conn.Handshake() == nil && on != nil {
					on(conn)
				}
				_ = conn.Close()
			}()
		}
	}()
	return ln.Addr().String()
}

func TestAHomeTakesNobodyButItsLoci(t *testing.T) {
	its, another := identity("loc_its", 1), identity("loc_another", 2)
	config := func(id locushomes.Identity) *tls.Config {
		c, err := ServerTLS(id)
		if err != nil {
			t.Fatal(err)
		}
		return c
	}
	// The certificate of the home's Locus, shown by one who has not its key.
	forged := config(another)
	forged.Certificates[0].Certificate = config(its).Certificates[0].Certificate
	other := config(its)
	other.NextProtos = []string{"h2"}
	plain := config(its)
	plain.NextProtos = nil
	// Another key's certificate that the home's Locus signed, and its own with
	// one more beside it: neither is the one certificate of its key.
	leaf, err := x509.ParseCertificate(config(its).Certificates[0].Certificate[0])
	if err != nil {
		t.Fatal(err)
	}
	made, err := x509.CreateCertificate(rand.Reader, leaf, leaf, another.Key().Public(), its.Key())
	if err != nil {
		t.Fatal(err)
	}
	vouched := config(another)
	vouched.Certificates[0].Certificate = [][]byte{made}
	beside := config(its)
	beside.Certificates[0].Certificate = append(beside.Certificates[0].Certificate, made)
	misnamed := map[string]ed25519.PublicKey{another.Name: known(its)[its.Name]}
	old := config(its)
	old.MinVersion, old.MaxVersion = tls.VersionTLS12, tls.VersionTLS12
	for name, c := range map[string]struct {
		config *tls.Config
		loci   map[string]ed25519.PublicKey
		ok     bool
	}{
		"its own":                     {config(its), known(its), true},
		"one of two":                  {config(its), known(another, its), true},
		"another":                     {config(another), known(its), false},
		"none known":                  {config(its), nil, false},
		"a certificate without a key": {forged, known(its), false},
		"another it vouches for":      {vouched, known(its), false},
		"one more beside its own":     {beside, known(its), false},
		"its key by another name":     {config(its), misnamed, false},
		"another protocol":            {other, known(its), false},
		"no protocol":                 {plain, known(its), false},
		"TLS 1.2":                     {old, known(its), false},
	} {
		conn, err := Connect(context.Background(), serve(t, c.config, nil), c.loci)
		if (err == nil) != c.ok {
			t.Errorf("%s: %v", name, err)
		}
		if err == nil {
			state := conn.ConnectionState()
			if state.Version != tls.VersionTLS13 || state.NegotiatedProtocol != ls.ALPN || state.DidResume {
				t.Errorf("%s: %x %q %v", name, state.Version, state.NegotiatedProtocol, state.DidResume)
			}
			_ = conn.Close()
		}
	}
}

func TestAHelloIsForItsConnectionAlone(t *testing.T) {
	worker, _ := macenvelope.KeyFromBytes(make([]byte, 32))
	const home = "abcdefghijklmnop"
	id := identity("loc_its", 1)
	config, err := ServerTLS(id)
	if err != nil {
		t.Fatal(err)
	}
	heard := make(chan ls.Hello, 2)
	address := serve(t, config, func(conn *tls.Conn) {
		f, err := ReadFrame(conn)
		if err != nil || f.Says == nil || f.Says.Hello == nil {
			t.Errorf("no hello: %v, %v", f, err)
			return
		}
		exporter, err := Exported(conn)
		if err != nil {
			t.Error(err)
		}
		heard <- *f.Says.Hello
		if !f.Says.Hello.IsOf(worker, exporter) {
			_ = Say(conn, ls.Control{Refused: ls.BadMAC})
			return
		}
		_ = Say(conn, ls.Control{Welcome: &ls.Welcome{Service: "wrk_a", Boot: "boot_a", Attempts: []string{"one"}}})
	})
	connect := func() *tls.Conn {
		conn, err := Connect(context.Background(), address, known(id))
		if err != nil {
			t.Fatal(err)
		}
		return conn
	}
	welcome, err := Greet(connect(), worker, home, ls.Opening{Generation: 7, Activation: "a"})
	if err != nil || welcome.Service != "wrk_a" || welcome.Boot != "boot_a" || len(welcome.Attempts) != 1 {
		t.Errorf("%+v, %v", welcome, err)
	}
	// The hello of the first connection, said on a second.
	conn := connect()
	said := <-heard
	if err := Say(conn, ls.Control{Hello: &said}); err != nil {
		t.Fatal(err)
	}
	if f, err := ReadFrame(conn); err != nil || f.Says == nil || f.Says.Refused != ls.BadMAC {
		t.Errorf("a hello said again: %v, %v", f, err)
	}
	var refused Refused
	if _, err := Greet(connect(), macenvelope.Derive(worker, "another"), home, ls.Opening{Generation: 7, Activation: "a"}); !errors.As(err, &refused) || refused.Why != ls.BadMAC {
		t.Errorf("a hello under another key: %v", err)
	}
}
