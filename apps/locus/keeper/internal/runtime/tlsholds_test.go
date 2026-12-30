// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The race detector has what is allocated hold more than it does.

//go:build !race

package runtime

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"os"
	"os/exec"
	goruntime "runtime"
	"sync"
	"testing"
	"time"
)

// saysEnv has the test run again as a server that sends so many bytes of certificates of
// no use beside its own, others on each connection.
const saysEnv = "RUNTIME_TEST_TLS_SAYS"

// Whatever a server sends, TLS holds no more of a connection than a fetch over https is
// charged for: certificates of no use, with many names in each, and records each a little
// longer than what there is room for. The server is a process of its own, so that what is
// measured is this end's alone. One that sends more certificates than are kept is refused.
func TestTLSHoldsNoMoreThanItIsChargedFor(t *testing.T) {
	pair, trusted := trustedLeaf(t)
	if !trusted {
		return
	}
	if says := os.Getenv(saysEnv); says != "" {
		saysMuch(t, pair, says)
		return
	}
	const many = 30
	for _, c := range []struct {
		says    string
		refused bool
	}{{"0", false}, {"26000", false}, {"60000", true}} {
		server := exec.Command(os.Args[0], "-test.run=^"+t.Name()+"$")
		server.Env = append(os.Environ(), saysEnv+"="+c.says)
		out, err := server.StdoutPipe()
		if err != nil {
			t.Fatal(err)
		}
		if err := server.Start(); err != nil {
			t.Fatal(err)
		}
		var port int
		if _, err := fmt.Fscanf(out, "%d\n", &port); err != nil {
			t.Fatal(err)
		}
		holds := func() int64 {
			for range 3 { // a pool lets go of what it has at the second
				goruntime.GC()
			}
			var m goruntime.MemStats
			goruntime.ReadMemStats(&m)
			return int64(m.HeapAlloc)
		}
		kept := make([]*secured, many)
		errs := make([]error, many)
		before := holds()
		var all sync.WaitGroup
		for i := range many {
			all.Go(func() {
				conn, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", port))
				if err != nil {
					errs[i] = err
					return
				}
				kept[i] = secures(conn, "api.test", headReadBytes)
				if _, errs[i] = kept[i].Write([]byte("GET")); errs[i] == nil {
					_, errs[i] = io.CopyN(io.Discard, kept[i], grown())
				}
			})
		}
		all.Wait()
		each := (holds() - before) / many
		t.Logf("a connection with a server of %s bytes of certificates holds %d bytes", c.says, each)
		for _, err := range errs {
			if c.refused != errors.Is(err, errLongOwn) || !c.refused && err != nil {
				t.Fatalf("a server of %s bytes: %v", c.says, err)
			}
		}
		if each > tlsHolds {
			t.Errorf("a server of %s bytes has a connection hold %d, and it is charged for %d", c.says, each, tlsHolds)
		}
		goruntime.KeepAlive(kept)
		_ = server.Process.Kill()
		_ = server.Wait()
	}
}

// grows are records each a little longer than twice the one before leaves room for.
var grows = []int{100, 700, 1500, 3000, 6100, 8000, 12000, 16000, 16384}

func grown() (n int64) {
	for _, r := range grows {
		n += int64(r)
	}
	return n
}

func saysMuch(t *testing.T, pair tls.Certificate, says string) {
	var much int
	_, _ = fmt.Sscan(says, &much)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	config := &tls.Config{NextProtos: []string{"http/1.1"}, GetCertificate: func(*tls.ClientHelloInfo) (*tls.Certificate, error) {
		c := pair
		c.Certificate = append([][]byte(nil), pair.Certificate...)
		for n := 0; n < much; {
			serial, _ := rand.Int(rand.Reader, big.NewInt(1<<62))
			template := &x509.Certificate{SerialNumber: serial, NotBefore: time.Now(), NotAfter: time.Now().Add(time.Hour)}
			for i := range 40 {
				template.DNSNames = append(template.DNSNames, fmt.Sprint("a", i))
			}
			der, err := x509.CreateCertificate(rand.Reader, template, template, key.Public(), key)
			if err != nil {
				return nil, err
			}
			c.Certificate = append(c.Certificate, der)
			n += len(der)
		}
		return &c, nil
	}}
	fmt.Println(ln.Addr().(*net.TCPAddr).Port)
	for {
		raw, err := ln.Accept()
		if err != nil {
			return
		}
		go func() {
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
