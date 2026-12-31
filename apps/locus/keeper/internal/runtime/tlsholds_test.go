// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The race detector has what is allocated hold more than it does.

//go:build !race

package runtime

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"os"
	"os/exec"
	goruntime "runtime"
	"strconv"
	"sync"
	"testing"
	"time"
)

// hostile is a server that has a connection hold what it can, of its own certificate on
// each.
type hostile struct {
	// Names are how many names of no length its certificates of no use have, in how many of
	// them, and Timestamps and Staple what comes beside them.
	Names, Certificates, Timestamps, Staple int
	// Old is that it speaks TLS 1.2, where it cuts its records as it likes, into Cuts.
	Old  bool
	Cuts []int
	// Gate is how many connections it has come before it answers any.
	Gate int
}

// hostileEnv has the test run again as such a server.
const hostileEnv = "RUNTIME_TEST_HOSTILE"

// Whatever a server sends, TLS holds no more of a connection than a fetch over https is
// charged for, and one that sends more than is kept is refused. The server is a process of
// its own, so that what is measured is this end's alone.
func TestTLSHoldsNoMoreThanItIsChargedFor(t *testing.T) {
	if !hostileHere(t) {
		return
	}
	const many = 30
	for what, c := range map[string]struct {
		hostile
		refused bool
	}{
		"ordinary":                     {hostile{}, false},
		"names":                        {hostile{Names: 7150, Certificates: 1}, false},
		"certificates":                 {hostile{Certificates: 36}, false},
		"a staple":                     {hostile{Names: 6000, Certificates: 1, Staple: 100}, false},
		"a long staple":                {hostile{Staple: 14_300}, false},
		"names, in records it cuts":    {hostile{Names: 7150, Certificates: 1, Old: true, Cuts: []int{7600, 7700}}, false},
		"a staple, in records it cuts": {hostile{Staple: 14_300, Old: true, Cuts: []int{7600, 7700}}, false},
		"some timestamps":              {hostile{Timestamps: maxTimestamps}, false},
		"many timestamps":              {hostile{Timestamps: 4500}, true},
		"more than is kept":            {hostile{Names: 8100, Certificates: 1}, true},
	} {
		port, ends := c.serves(t)
		kept, errs := make([]*secured, many), make([]error, many)
		before := heap()
		connects(port, many, func(i int, conn net.Conn) {
			kept[i], errs[i] = secures(conn, "api.test", headReadBytes), nil
			room := roomOf(handshakesRoom, handshakesRoom, time.Minute)
			if errs[i] = kept[i].handshakes(context.Background(), room, "home", 20*time.Second); errs[i] == nil {
				_, _ = kept[i].Write([]byte("GET"))
				_, errs[i] = io.CopyN(io.Discard, kept[i], grown())
			}
		})
		each := (heap() - before) / many
		t.Logf("%s: a connection holds %d bytes", what, each)
		for _, err := range errs {
			if c.refused != errors.Is(err, errLongOwn) || !c.refused && err != nil {
				t.Fatalf("%s: %v", what, err)
			}
		}
		// One that was refused is let go of.
		if !c.refused && each > tlsHolds {
			t.Errorf("%s: a connection holds %d bytes, and is charged for %d", what, each, tlsHolds)
		}
		goruntime.KeepAlive(kept)
		ends()
	}
}

// A handshake holds no more than it is charged for as its server's certificates are
// checked, when all that is read of them is there; and of servers that all send theirs in
// one instant no more are under way than there is room for, nor of a home's than its share.
func TestHandshakesHoldNoMoreThanTheirRoom(t *testing.T) {
	if !hostileHere(t) {
		return
	}
	const many, homes = 48, 6
	// What the first handshake of a process leaves for all of them is not this one's.
	port, ends := hostile{}.serves(t)
	connects(port, 1, func(_ int, conn net.Conn) {
		before := heap()
		if err := secures(conn, "api.test", headReadBytes).handshakes(context.Background(), roomOf(handshakesRoom, handshakesShare, time.Minute), "home", 20*time.Second); err != nil {
			t.Error(err)
		}
		t.Logf("the first handshake leaves %d bytes", heap()-before)
	})
	ends()
	for what, h := range map[string]hostile{
		"names":                 {Names: 7150, Certificates: 1},
		"names in certificates": {Names: 5100, Certificates: 11},
		"names, in an old one":  {Names: 7150, Certificates: 1, Old: true},
	} {
		port, ends := h.serves(t)
		connects(port, 1, func(_ int, conn net.Conn) {
			s, holds := secures(conn, "api.test", headReadBytes), int64(0)
			before := heap()
			s.Conn = tls.Client(s.under, &tls.Config{ServerName: "api.test", VerifyConnection: func(state tls.ConnectionState) error {
				holds = heap() - before
				goruntime.KeepAlive(state)
				return lets(state)
			}})
			if err := s.handshakes(context.Background(), roomOf(handshakesRoom, handshakesShare, time.Minute), "home", 20*time.Second); err != nil {
				t.Errorf("%s: %v", what, err)
			}
			t.Logf("%s: a handshake holds %d bytes", what, holds)
			if holds > handshakeHolds+tlsHolds || holds < handshakeHolds/8 {
				t.Errorf("%s: a handshake holds %d bytes, and is charged for %d", what, holds, handshakeHolds+tlsHolds)
			}
		})
		ends()

		h.Gate = many
		port, ends = h.serves(t)
		room := roomOf(handshakesRoom, handshakesShare, time.Minute)
		most, each, stop, done := int64(0), int64(0), make(chan struct{}), make(chan struct{})
		go func() {
			defer close(done)
			for {
				all, of := int64(0), map[string]int64{}
				room.mu.Lock()
				for r := range room.held {
					all += r.bytes
					of[r.home] += r.bytes
					each = max(each, of[r.home])
				}
				room.mu.Unlock()
				most = max(most, all)
				select {
				case <-stop:
					return
				case <-time.After(20 * time.Microsecond):
				}
			}
		}()
		errs := make([]error, many)
		connects(port, many, func(i int, conn net.Conn) {
			errs[i] = secures(conn, "api.test", headReadBytes).handshakes(context.Background(), room, "home "+strconv.Itoa(i%homes), 20*time.Second)
		})
		close(stop)
		<-done
		t.Logf("%s: of %d handshakes at once %d are under way, and %d of one home's", what, many, most/handshakeHolds, each/handshakeHolds)
		if most == 0 || most > handshakesRoom || each > handshakesShare {
			t.Errorf("%s: handshakes under way have %d bytes, and one home's %d", what, most, each)
		}
		if err := errors.Join(errs...); err != nil || room.count.Held() != 0 {
			t.Errorf("%s: %v; %d bytes are held of handshakes that are over", what, err, room.count.Held())
		}
		ends()
	}
}

func heap() int64 {
	for range 3 { // a pool lets go of what it has at the second
		goruntime.GC()
	}
	var m goruntime.MemStats
	goruntime.ReadMemStats(&m)
	return int64(m.HeapAlloc)
}

func connects(port, many int, do func(i int, conn net.Conn)) {
	var all sync.WaitGroup
	for i := range many {
		all.Go(func() {
			if conn, err := net.Dial("tcp", "127.0.0.1:"+strconv.Itoa(port)); err == nil {
				do(i, conn)
			}
		})
	}
	all.Wait()
}

// grows are records each a little longer than twice the one before leaves room for.
var grows = []int{100, 700, 1500, 3000, 6100, 8000, 12000, 16000, 16384}

func grown() (n int64) {
	for _, r := range grows {
		n += int64(r)
	}
	return n
}

// hostileHere is whether this process is the test's own that trusts its CA; the one that
// serves for it answers there and never returns.
func hostileHere(t *testing.T) bool {
	t.Helper()
	ca, trusted := trustedCA(t)
	if !trusted {
		return false
	}
	if how := os.Getenv(hostileEnv); how != "" {
		var h hostile
		if err := json.Unmarshal([]byte(how), &h); err != nil {
			t.Fatal(err)
		}
		h.serve(ca)
	}
	return true
}

func (h hostile) serves(t *testing.T) (port int, ends func()) {
	t.Helper()
	how, _ := json.Marshal(h)
	server := exec.Command(os.Args[0], "-test.run=^"+t.Name()+"$")
	server.Env = append(os.Environ(), hostileEnv+"="+string(how))
	out, err := server.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := server.Start(); err != nil {
		t.Fatal(err)
	}
	if _, err := fmt.Fscanf(out, "%d\n", &port); err != nil {
		t.Fatal(err)
	}
	return port, func() { _ = server.Process.Kill(); _ = server.Wait() }
}

func (h hostile) serve(ca tls.Certificate) {
	parent, err := x509.ParseCertificate(ca.Certificate[0])
	if err != nil {
		panic(err)
	}
	var came sync.WaitGroup
	came.Add(h.Gate)
	config := &tls.Config{NextProtos: []string{"http/1.1"}, GetCertificate: func(*tls.ClientHelloInfo) (*tls.Certificate, error) {
		key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		c := &tls.Certificate{PrivateKey: key, OCSPStaple: make([]byte, h.Staple),
			Certificate: [][]byte{certificate(&x509.Certificate{DNSNames: []string{"api.test"}}, 0, parent, key, ca.PrivateKey)}}
		for range h.Certificates {
			c.Certificate = append(c.Certificate, certificate(&x509.Certificate{}, h.Names/h.Certificates, nil, key, key))
		}
		for range h.Timestamps {
			c.SignedCertificateTimestamps = append(c.SignedCertificateTimestamps, []byte{1})
		}
		if h.Gate > 0 {
			came.Done()
			came.Wait()
		}
		return c, nil
	}}
	if h.Old {
		config.MaxVersion = tls.VersionTLS12
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		panic(err)
	}
	fmt.Println(ln.Addr().(*net.TCPAddr).Port)
	for {
		raw, err := ln.Accept()
		if err != nil {
			panic(err)
		}
		go func() {
			if h.Cuts != nil {
				raw = &cutting{Conn: raw, cuts: h.Cuts}
			}
			conn := tls.Server(raw, config)
			if _, err := io.ReadFull(conn, make([]byte, 3)); err != nil {
				return
			}
			for _, n := range grows {
				_, _ = conn.Write(make([]byte, n))
			}
			_, _ = io.Copy(io.Discard, conn)
		}()
	}
}

// certificate is one of so many names of no length beside what template has, each an
// address as it is read: signed by parent's key, or its own.
func certificate(template *x509.Certificate, names int, parent *x509.Certificate, key *ecdsa.PrivateKey, by any) []byte {
	serial, _ := rand.Int(rand.Reader, big.NewInt(1<<62))
	template.SerialNumber, template.Subject = serial, pkix.Name{CommonName: "x"}
	template.NotBefore, template.NotAfter = time.Now().Add(-time.Hour), time.Now().Add(time.Hour)
	if names > 0 {
		var all []byte
		for range names {
			all = append(all, 0x86, 0)
		}
		template.ExtraExtensions = []pkix.Extension{{Id: []int{2, 5, 29, 17}, Value: append([]byte{0x30, 0x82, byte(len(all) >> 8), byte(len(all))}, all...)}}
	}
	if parent == nil {
		parent = template
	}
	der, err := x509.CreateCertificate(rand.Reader, template, parent, &key.PublicKey, by)
	if err != nil {
		panic(err)
	}
	return der
}

// cutting has a TLS 1.2 server's first flight, which is in the clear, come in records of
// these lengths behind its first message.
type cutting struct {
	net.Conn
	cuts []int
	over bool
}

func (c *cutting) Write(p []byte) (int, error) {
	if c.over || p[0] != 22 {
		return c.Conn.Write(p)
	}
	c.over = true
	var said, out []byte
	for q := p; len(q) >= 5; {
		n := int(q[3])<<8 | int(q[4])
		said, q = append(said, q[5:5+n]...), q[5+n:]
	}
	hello := 4 + (int(said[1])<<16 | int(said[2])<<8 | int(said[3]))
	for _, n := range append(append([]int{hello}, c.cuts...), len(said)) {
		if n = min(n, len(said)); n > 0 {
			out = append(append(out, 22, 3, 3, byte(n>>8), byte(n)), said[:n]...)
			said = said[n:]
		}
	}
	if _, err := c.Conn.Write(out); err != nil {
		return 0, err
	}
	return len(p), nil
}
