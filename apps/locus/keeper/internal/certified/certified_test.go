// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package certified

import (
	"context"
	"crypto/ed25519"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"maps"
	"math/big"
	"net"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

type shown struct {
	Why  string `json:"why"`
	Role string `json:"role"`
	At   int64  `json:"at"`
	Hex  string `json:"certificate_hex"`
}

// Every home, whatever it is written in, takes and refuses the same certificates,
// and the first of them is what a keeper makes.
func TestTheCertificatesAreTheVectors(t *testing.T) {
	var v struct {
		Identity struct {
			SeedHex    string `json:"seed_hex"`
			Name       string `json:"name"`
			TLSSeedHex string `json:"tls_seed_hex"`
			TLSKeyHex  string `json:"tls_key_hex"`
			SPKIHex    string `json:"spki_hex"`
		} `json:"identity"`
		RoleKey struct {
			SeedHex     string `json:"seed_hex"`
			KeyHex      string `json:"key_hex"`
			CertifiedAt int64  `json:"certified_at"`
		} `json:"role_key"`
		Taken   []shown `json:"certificates"`
		Refused []shown `json:"certificates_refused"`
	}
	wiretest.Load(t, "locus_homes.json", &v)
	bytesOf := func(text string) []byte {
		b, err := hex.DecodeString(text)
		if err != nil {
			t.Fatal(err)
		}
		return b
	}
	id := locushomes.NewIdentity(v.Identity.Name, [32]byte(bytesOf(v.Identity.TLSSeedHex)))
	key := ed25519.NewKeyFromSeed(bytesOf(v.RoleKey.SeedHex))
	if !slices.Equal(key.Public().(ed25519.PublicKey), bytesOf(v.RoleKey.KeyHex)) {
		t.Fatal("the role's key is another")
	}
	made, err := id.Certify(v.Taken[0].Role, key.Public().(ed25519.PublicKey), time.Unix(v.RoleKey.CertifiedAt, 0))
	if err != nil || hex.EncodeToString(made) != v.Taken[0].Hex {
		t.Errorf("the keeper makes %x, %v", made, err)
	}
	loci := map[string]ed25519.PublicKey{id.Name: id.Key().Public().(ed25519.PublicKey)}
	takes := func(c shown) error {
		config, err := Dials(c.Role, loci)
		if err != nil {
			t.Fatal(err)
		}
		config.Time = func() time.Time { return time.Unix(c.At, 0) }
		its := key
		if strings.HasPrefix(c.Why, "the runtime's own") {
			its = id.Key()
		}
		return connects(t, &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{bytesOf(c.Hex)}, PrivateKey: its}}}, config)
	}
	for _, c := range v.Taken {
		if err := takes(c); err != nil {
			t.Errorf("a certificate %s is refused: %v", c.Why, err)
		}
	}
	for _, c := range v.Refused {
		var unverified *tls.CertificateVerificationError
		if err := takes(c); !errors.As(err, &unverified) {
			t.Errorf("a certificate %s: %v", c.Why, err)
		}
	}
}

// connects is why no connection is made between the two.
func connects(t *testing.T, server, client *tls.Config) error {
	t.Helper()
	here, there := net.Pipe()
	defer here.Close()
	go func() {
		defer there.Close()
		conn := tls.Server(there, server)
		if conn.Handshake() == nil {
			_, _ = conn.Write([]byte("!"))
		}
	}()
	conn := tls.Client(here, client)
	if err := conn.Handshake(); err != nil {
		return err
	}
	_, err := io.ReadFull(conn, make([]byte, 1))
	return err
}

// keeper certifies as the keeper does, by a clock of the test's, unless it is not
// to.
type keeper struct {
	id      locushomes.Identity
	now     func() time.Time
	refuses error
	asked   int
}

func (k *keeper) Ask(_ context.Context, req protocol.Request) (any, error) {
	k.asked++
	if k.refuses != nil {
		return nil, k.refuses
	}
	key, _ := macenvelope.DecodeURL(req.PublicKey)
	certificate, err := k.id.Certify("builds", key, k.now())
	return protocol.NewCertified(req.ID, certificate), err
}

type lines []string

func (l *lines) Error(format string, args ...any) {
	*l = append(*l, "error: "+fmt.Sprintf(format, args...))
}
func (l *lines) Info(format string, args ...any) {
	*l = append(*l, "info: "+fmt.Sprintf(format, args...))
}

func made(t *testing.T) (*keeper, map[string]ed25519.PublicKey) {
	t.Helper()
	folder := locushomes.Folder(t.TempDir())
	id, err := folder.Identity()
	if err != nil {
		t.Fatal(err)
	}
	k := &keeper{id: id, now: time.Now}
	loci, err := folder.Loci()
	if err != nil {
		t.Fatal(err)
	}
	return k, loci
}

// A role's certificate is another once half its day is over and no sooner. One
// that is not to be had is asked for again at every look, and said once; while
// the last is good homes connect by it, and after it none does, which is said too.
// A connection that stands goes on. All is well again as soon as the keeper
// certifies.
func TestACertificateIsRenewedByItselfOrSaysWhyNot(t *testing.T) {
	k, loci := made(t)
	began := time.Now()
	now := began
	var said lines
	k.now = func() time.Time { return now }
	o, err := draw(context.Background(), k, &said, k.now)
	if err != nil {
		t.Fatal(err)
	}
	homes, err := Dials("builds", loci)
	if err != nil {
		t.Fatal(err)
	}
	homes.Time = func() time.Time { return now }
	first := o.certificate()
	look := func(after time.Duration) {
		now = began.Add(after)
		o.looks(context.Background())
	}
	reaches := func() error { return connects(t, o.Config(), homes) }
	look(11 * time.Hour)
	if o.certificate() != first || k.asked != 1 || reaches() != nil {
		t.Fatalf("within its first half it is asked for %d times, %v", k.asked, reaches())
	}
	k.refuses = errors.New("planted")
	for minute := range 3 {
		for second := range 60 {
			look(13*time.Hour + time.Duration(60*minute+second)*time.Second)
		}
	}
	if k.asked != 4 || reaches() != nil || len(said) != 1 || !strings.Contains(said[0], "is not renewed: planted") || !strings.HasPrefix(said[0], "error: ") {
		t.Fatalf("it was asked for %d times, %v; the log is %q", k.asked, reaches(), said)
	}
	stands := standing(t, o.Config(), homes)
	// It slept until its day was over, and the first look is at once.
	look(25 * time.Hour)
	look(25*time.Hour + time.Minute)
	if err := reaches(); err == nil {
		t.Fatal("a home connects by a certificate that ran out")
	}
	if len(said) != 2 || !strings.HasPrefix(said[1], "error: no home can connect to the role: its certificate was good until ") {
		t.Fatalf("the log is %q", said)
	}
	if err := stands(); err != nil {
		t.Fatalf("a connection that stood ended with it: %v", err)
	}
	k.refuses = nil
	look(25*time.Hour + 2*time.Minute)
	if o.certificate() == first || reaches() != nil || len(said) != 3 || said[2] != "info: the role's certificate is renewed" {
		t.Fatalf("it is not another once the keeper certifies, %v; the log is %q", reaches(), said)
	}
	look(26 * time.Hour)
	if k.asked != 7 || len(said) != 3 {
		t.Fatalf("a new one is asked for again: %d; the log is %q", k.asked, said)
	}
}

// standing makes a connection, and answers how to say something on it.
func standing(t *testing.T, server, client *tls.Config) func() error {
	t.Helper()
	here, there := net.Pipe()
	t.Cleanup(func() { _ = here.Close(); _ = there.Close() })
	at := tls.Server(there, server)
	go func() { _, _ = io.Copy(at, at) }()
	conn := tls.Client(here, client)
	if err := conn.Handshake(); err != nil {
		t.Fatal(err)
	}
	return func() error {
		if _, err := conn.Write([]byte("?")); err != nil {
			return err
		}
		_, err := io.ReadFull(conn, make([]byte, 1))
		return err
	}
}

// A role that nobody certifies has no certificate, and says why.
func TestAKeyThatIsNotCertifiedIsNoRoles(t *testing.T) {
	k, _ := made(t)
	k.refuses = errors.New("planted")
	if o, err := Draw(context.Background(), k, new(lines)); o != nil || err == nil || !strings.HasSuffix(err.Error(), ": planted") {
		t.Fatalf("%v, %v", o, err)
	}
}

// The Locus's own certificate, which its runtime shows, is no role's.
func TestTheRuntimesCertificateIsNoRoles(t *testing.T) {
	k, loci := made(t)
	own, err := stream.ServerTLS(k.id)
	if err != nil {
		t.Fatal(err)
	}
	own.NextProtos = []string{protocolName}
	homes, err := Dials("builds", loci)
	if err != nil {
		t.Fatal(err)
	}
	var unverified *tls.CertificateVerificationError
	if err := connects(t, own, homes); !errors.As(err, &unverified) {
		t.Fatalf("it is taken for the builds role's: %v", err)
	}
}

// A role that has a certificate makes one of another role with it, and shows both.
// It is none: only the Locus certifies.
func TestARoleCertifiesNoOther(t *testing.T) {
	k, loci := made(t)
	o, err := Draw(context.Background(), k, new(lines))
	if err != nil {
		t.Fatal(err)
	}
	its := o.certificate()
	public, key, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	another, err := x509.CreateCertificate(nil, &x509.Certificate{
		SerialNumber: big.NewInt(7), DNSNames: []string{"backends"}, NotBefore: time.Now().Add(-time.Minute), NotAfter: time.Now().Add(time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}, BasicConstraintsValid: true,
	}, its.Leaf, public, its.PrivateKey)
	if err != nil {
		t.Fatal(err)
	}
	homes, err := Dials("backends", loci)
	if err != nil {
		t.Fatal(err)
	}
	shows := &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{another, its.Certificate[0]}, PrivateKey: key}}}
	var unverified *tls.CertificateVerificationError
	if err := connects(t, shows, homes); !errors.As(err, &unverified) {
		t.Fatalf("it is taken: %v", err)
	}
}

// Whoever knows two Loci takes the roles of both.
func TestTheRolesOfEachLocusThatIsKnownAreTaken(t *testing.T) {
	one, both := made(t)
	other, second := made(t)
	maps.Copy(both, second)
	homes, err := Dials("builds", both)
	if err != nil {
		t.Fatal(err)
	}
	for _, k := range []*keeper{one, other} {
		o, err := Draw(context.Background(), k, new(lines))
		if err != nil {
			t.Fatal(err)
		}
		if err := connects(t, o.Config(), homes); err != nil {
			t.Errorf("a role of %s is refused: %v", k.id, err)
		}
	}
}

// Whoever took the role's key on one day, and has the certificate that it shows to
// anybody who connects, is no role once that day is over, however long the role goes on.
func TestAKeyThatWasTakenOpensNothingOnceItsDayIsOver(t *testing.T) {
	k, loci := made(t)
	began := time.Now()
	now := began
	k.now = func() time.Time { return now }
	o, err := draw(context.Background(), k, new(lines), k.now)
	if err != nil {
		t.Fatal(err)
	}
	homes, err := Dials("builds", loci)
	if err != nil {
		t.Fatal(err)
	}
	homes.Time = k.now
	first := o.certificate()
	for hour := range 30*24 + 1 {
		now = began.Add(time.Duration(hour) * time.Hour)
		o.looks(context.Background())
	}
	if err := connects(t, o.Config(), homes); err != nil || k.asked != 61 {
		t.Fatalf("after 30 days and %d certificates the role is taken no more: %v", k.asked, err)
	}
	for why, shows := range map[string][]byte{"its own certificate": first.Certificate[0], "the one the role shows now": o.certificate().Certificate[0]} {
		taken := &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{shows}, PrivateKey: first.PrivateKey}}}
		if err := connects(t, taken, homes); err == nil {
			t.Errorf("whoever has the key of the first day is the role, by %s", why)
		}
	}
}
