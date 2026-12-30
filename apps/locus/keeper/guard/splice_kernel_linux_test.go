// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package guard

import (
	"bytes"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/logx"

	"github.com/cyfr/locus/keeper/internal/protocol"
)

// The real-kernel proof of a route held to its hosts by name: a stand-in
// guard, in a user and network namespace of its own, installs its static
// rules, makes each route with kernelRoutes and serves the control. Past it
// is the outside, a namespace whose one address serves allowed.test and
// other.test over TLS under one certificate, as a content network's does,
// and answers any other port. A space behind the guard asks for what it is
// told to and says what became of it.

const (
	spliceGuardMode   = "CYFR_GUARD_TEST_SPLICE"
	spliceOutsideMode = "CYFR_GUARD_TEST_OUTSIDE"
	spliceSpaceMode   = "CYFR_GUARD_TEST_ASKER"
)

// Where the outside serves both names, an address of its that is no host's,
// and one the deployment names as a private host.
const (
	sharedAddress   = "203.0.113.50"
	unlistedAddress = "203.0.113.51"
	targetAddress   = "203.0.113.77"
)

func TestARouteIsHeldToItsHostsByNameOnTheRealRules(t *testing.T) {
	if os.Getuid() != 0 {
		t.Skip("the real rules are installed by root alone")
	}
	for _, tool := range []string{"iptables-restore", "ip6tables"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skipf("this host has no %s: %v", tool, err)
		}
	}
	cmd := exec.Command(os.Args[0], "-test.run=^$")
	cmd.Env = append(os.Environ(), spliceGuardMode+"=1")
	cmd.SysProcAttr = userNetAttr()
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("the stand-in guard: %v\n%s", err, out)
	}
	for _, want := range []string{"ok: a space's route", "ok: a machine's route"} {
		if !strings.Contains(string(out), want) {
			t.Errorf("lacks %q:\n%s", want, out)
		}
	}
	t.Logf("%s", out)
}

// peer is a process of the proof that does what it is told, one line each
// way.
type peer struct {
	in  *json.Encoder
	out *json.Decoder
	end func()
	raw *os.File
}

type ask struct {
	Op, Name, To string
	Trust        []byte
}

// tell is what the peer said of one ask.
func (p *peer) tell(a ask) string {
	if err := p.in.Encode(a); err != nil {
		return "the peer is gone: " + err.Error()
	}
	var said string
	if err := p.out.Decode(&said); err != nil {
		return "the peer is gone: " + err.Error()
	}
	return said
}

// startPeer runs this binary as mode in a user and network namespace of its
// own and answers the descriptors it hands up first.
func startPeer(mode string) (*peer, []*os.File, error) {
	pair, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		return nil, nil, err
	}
	mine, theirs := os.NewFile(uintptr(pair[0]), "peer"), os.NewFile(uintptr(pair[1]), "guard")
	defer theirs.Close()
	cmd := exec.Command(os.Args[0], "-test.run=^$")
	cmd.Env = []string{mode + "=1"}
	cmd.ExtraFiles = []*os.File{theirs}
	cmd.Stdout, cmd.Stderr = os.Stdout, os.Stdout
	cmd.SysProcAttr = &syscall.SysProcAttr{
		Cloneflags:  syscall.CLONE_NEWUSER | syscall.CLONE_NEWNET,
		UidMappings: []syscall.SysProcIDMap{{ContainerID: 0, HostID: 0, Size: 1}},
		GidMappings: []syscall.SysProcIDMap{{ContainerID: 0, HostID: 0, Size: 1}},
		Pdeathsig:   syscall.SIGKILL,
	}
	if err := cmd.Start(); err != nil {
		return nil, nil, err
	}
	buf, oob := make([]byte, 1), make([]byte, unix.CmsgSpace(12))
	_, oobn, _, _, err := unix.Recvmsg(int(mine.Fd()), buf, oob, 0)
	if err != nil {
		return nil, nil, err
	}
	msgs, err := unix.ParseSocketControlMessage(oob[:oobn])
	if err != nil || len(msgs) != 1 {
		return nil, nil, fmt.Errorf("%s handed up nothing: %v", mode, err)
	}
	fds, err := unix.ParseUnixRights(&msgs[0])
	if err != nil {
		return nil, nil, err
	}
	var files []*os.File
	for _, fd := range fds {
		files = append(files, os.NewFile(uintptr(fd), mode))
	}
	return &peer{in: json.NewEncoder(mine), out: json.NewDecoder(mine), raw: mine,
		end: func() { _ = cmd.Process.Kill(); _ = cmd.Wait() }}, files, nil
}

// answers hands fds up to the guard and answers each ask as does says.
func answers(does func(ask) string, fds ...int) int {
	guard := os.NewFile(3, "guard")
	if err := unix.Sendmsg(int(guard.Fd()), []byte{'r'}, unix.UnixRights(fds...), nil, 0); err != nil {
		fmt.Printf("handing up: %v\n", err)
		return 1
	}
	for _, fd := range fds {
		unix.Close(fd)
	}
	in, out := json.NewDecoder(guard), json.NewEncoder(guard)
	for {
		var a ask
		if err := in.Decode(&a); err != nil {
			return 0
		}
		if err := out.Encode(does(a)); err != nil {
			return 1
		}
	}
}

func ownNetns() int {
	fd, _ := unix.Open("/proc/thread-self/ns/net", unix.O_RDONLY|unix.O_CLOEXEC, 0)
	return fd
}

func ioctlSocket() int {
	fd, _ := unix.Socket(unix.AF_INET, unix.SOCK_DGRAM|unix.SOCK_CLOEXEC, 0)
	return fd
}

// standInOutside is the outside: it says, once its link is there, what
// certificate it serves both names with, then how often it was reached at
// port 443 and by what names, and how many of those connections stand.
func standInOutside() int {
	var mu sync.Mutex
	made, open := 0, 0
	standing := map[*tls.Conn]bool{}
	var names []string
	cert, _, err := certified("allowed.test", "other.test")
	if err != nil {
		fmt.Println(err)
		return 1
	}
	counted := func(n int) {
		mu.Lock()
		open += n
		mu.Unlock()
	}
	config := &tls.Config{Certificates: []tls.Certificate{cert}, GetConfigForClient: func(h *tls.ClientHelloInfo) (*tls.Config, error) {
		mu.Lock()
		names = append(names, h.ServerName)
		mu.Unlock()
		return nil, nil
	}}
	serve := func(port string, each func(net.Conn)) error {
		l, err := net.Listen("tcp4", "0.0.0.0:"+port)
		if err != nil {
			return err
		}
		go func() {
			for {
				c, err := l.Accept()
				if err != nil {
					return
				}
				go func() { defer c.Close(); each(c) }()
			}
		}()
		return nil
	}
	return answers(func(a ask) string {
		switch a.Op {
		case "serve":
			ctl := ioctlSocket()
			// The loopback's own subnet is local whole, so every address of
			// it answers.
			for _, l := range []struct{ name, address, mask string }{{"lo", sharedAddress, "255.255.255.0"}, {"up0", "198.51.100.254", "255.255.255.0"}} {
				if err := setAddress(ctl, l.name, netip.MustParseAddr(l.address), netip.MustParseAddr(l.mask)); err != nil {
					return err.Error()
				}
			}
			if err := serve("443", func(c net.Conn) {
				mu.Lock()
				made++
				mu.Unlock()
				counted(1)
				defer counted(-1)
				conn := tls.Server(c, config)
				mu.Lock()
				standing[conn] = true
				mu.Unlock()
				_, _ = io.Copy(conn, conn)
				mu.Lock()
				delete(standing, conn)
				mu.Unlock()
			}); err != nil {
				return err.Error()
			}
			for _, port := range []string{"80", "53"} {
				if err := serve(port, func(c net.Conn) { _, _ = c.Write([]byte("port " + port + "\n")) }); err != nil {
					return err.Error()
				}
			}
			udp, err := net.ListenPacket("udp4", "0.0.0.0:443")
			if err != nil {
				return err.Error()
			}
			go func() {
				b := make([]byte, 512)
				for {
					n, from, err := udp.ReadFrom(b)
					if err != nil {
						return
					}
					_, _ = udp.WriteTo(b[:n], from)
				}
			}()
			return hex.EncodeToString(cert.Certificate[0])
		case "reached":
			mu.Lock()
			defer mu.Unlock()
			said := fmt.Sprintf("%d%v", made, names)
			made, names = 0, nil
			return said
		case "push":
			mu.Lock()
			defer mu.Unlock()
			for conn := range standing {
				if _, err := conn.Write([]byte("pushed")); err != nil {
					return err.Error()
				}
			}
			return fmt.Sprintf("to %d", len(standing))
		case "standing":
			mu.Lock()
			defer mu.Unlock()
			return fmt.Sprint(open)
		}
		return "unknown"
	}, ownNetns())
}

// standInAsker is the space: it makes the connections it is told to.
func standInAsker() int {
	ctl := ioctlSocket()
	if err := linkUp(ctl, "lo"); err != nil {
		fmt.Println(err)
		return 1
	}
	at := &unix.SockaddrInet4{Port: 53, Addr: [4]byte{127, 0, 0, 11}}
	udp, _ := unix.Socket(unix.AF_INET, unix.SOCK_DGRAM|unix.SOCK_CLOEXEC, 0)
	tcp, _ := unix.Socket(unix.AF_INET, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
	if err := errors.Join(unix.Bind(udp, at), unix.Bind(tcp, at), unix.Listen(tcp, 4)); err != nil {
		fmt.Println(err)
		return 1
	}
	const patience = 8 * time.Second
	pool := x509.NewCertPool()
	held := map[string]net.Conn{}
	// said is an outcome with the kernel's own words alone.
	said := func(err error) string {
		var errno syscall.Errno
		if errors.As(err, &errno) {
			return unix.ErrnoName(errno)
		}
		return err.Error()
	}
	dial := func(a ask) (net.Conn, error) {
		c, err := net.DialTimeout("tcp4", a.To, patience)
		if err == nil {
			_ = c.SetDeadline(time.Now().Add(patience))
		}
		return c, err
	}
	greeted := func(a ask) (*tls.Conn, error) {
		c, err := dial(a)
		if err != nil {
			return nil, err
		}
		conn := tls.Client(c, &tls.Config{ServerName: a.Name, RootCAs: pool})
		if err := conn.Handshake(); err != nil {
			c.Close()
			return nil, err
		}
		return conn, nil
	}
	return answers(func(a ask) string {
		switch a.Op {
		case "trust":
			leaf, err := x509.ParseCertificate(a.Trust)
			if err != nil {
				return err.Error()
			}
			pool.AddCert(leaf)
			return "trusted"
		case "tls", "hold":
			c, err := greeted(a)
			if err != nil {
				return said(err)
			}
			if err := echoes(c, "there and back"); err != nil {
				return said(err)
			}
			if a.Op == "hold" {
				held[a.Name] = c
			} else {
				defer c.Close()
			}
			sum := sha256.Sum256(c.ConnectionState().PeerCertificates[0].Raw)
			return "served " + hex.EncodeToString(sum[:])
		case "held", "pushed":
			c := held[a.Name]
			_ = c.SetDeadline(time.Now().Add(patience))
			if a.Op == "pushed" {
				got := make([]byte, len("pushed"))
				if _, err := io.ReadFull(c, got); err != nil {
					return said(err)
				}
			}
			if err := echoes(c, "still"); err != nil {
				return said(err)
			}
			return "passes"
		case "plain", "nameless", "split":
			c, err := dial(a)
			if err != nil {
				return said(err)
			}
			defer c.Close()
			sent := []byte("GET / HTTP/1.1\r\nHost: allowed.test\r\n\r\n")
			if a.Op == "nameless" {
				sent = inRecords(hello(), 512)
			}
			if a.Op == "split" {
				near, far := net.Pipe()
				go func() { _ = tls.Client(near, &tls.Config{ServerName: a.Name}).Handshake() }()
				h, err := readClientHello(far)
				if err != nil {
					return said(err)
				}
				sent = inRecords(h.records[recordHeaderBytes:], 40)
				for len(sent) > 64 {
					if _, err := c.Write(sent[:64]); err != nil {
						return said(err)
					}
					sent = sent[64:]
					time.Sleep(time.Millisecond) // sleep-ok: the hello comes in many segments
				}
			}
			if _, err := c.Write(sent); err != nil {
				return said(err)
			}
			b := make([]byte, 64)
			n, err := c.Read(b)
			switch {
			case err != nil:
				return said(err)
			case a.Op == "split" && b[0] == recordHandshake:
				return "answered"
			}
			return fmt.Sprintf("%q", b[:n])
		case "udp":
			c, err := net.Dial("udp4", a.To)
			if err != nil {
				return said(err)
			}
			defer c.Close()
			// Asked again each second, as a resolver does: past the first few
			// refusals the kernel sends one a second, where it keeps the test
			// from lifting that limit.
			for until := time.Now().Add(patience); ; {
				if _, err := c.Write([]byte("q")); err != nil {
					return said(err)
				}
				_ = c.SetReadDeadline(time.Now().Add(time.Second))
				answer := make([]byte, 1)
				_, err := c.Read(answer)
				if err == nil {
					return string(answer)
				}
				if !errors.Is(err, os.ErrDeadlineExceeded) || time.Now().After(until) {
					return said(err)
				}
			}
		}
		return "unknown"
	}, ownNetns(), udp, tcp)
}

// placedPair makes a veth pair, outer in this namespace and inner in the one
// netns names.
func placedPair(outer, inner string, netns *os.File) error {
	fd := [4]byte{}
	fd[0], fd[1] = byte(netns.Fd()), byte(netns.Fd()>>8)
	peer := rtattr(rtattr(ifinfomsg(), unix.IFLA_IFNAME, cstring(inner)), unix.IFLA_NET_NS_FD, fd[:])
	info := rtattr(rtattr(nil, unix.IFLA_INFO_KIND, cstring("veth")), unix.IFLA_INFO_DATA, rtattr(nil, vethInfoPeer, peer))
	return netlinkDo(unix.RTM_NEWLINK, unix.NLM_F_CREATE|unix.NLM_F_EXCL, rtattr(rtattr(ifinfomsg(), unix.IFLA_IFNAME, cstring(outer)), unix.IFLA_LINKINFO, info))
}

// spliceProof is the stand-in guard with its outside.
type spliceProof struct {
	outside *peer
	leaf    []byte
	st      static
	k       kernelRoutes
	rng     netip.Prefix
	at      place
	log     *logx.Logger
	failed  bool
}

// holds says what holds, or what was said in its place.
func (p *spliceProof) holds(what string, holds bool, said ...any) {
	if holds {
		fmt.Printf("holds: %s\n", what)
		return
	}
	p.failed = true
	fmt.Printf("FAIL: %s: %q\n", what, fmt.Sprint(said...))
}

func (p *spliceProof) says(what string, by *peer, a ask, want string) {
	got := by.tell(a)
	p.holds(what, got == want, got, ", want ", want)
}

func (p *spliceProof) served() string {
	sum := sha256.Sum256(p.leaf)
	return "served " + hex.EncodeToString(sum[:])
}

// ends waits for the outside's connections to be n.
func (p *spliceProof) ends(what string, n int) {
	got := ""
	for deadline := time.Now().Add(3 * time.Second); time.Now().Before(deadline); time.Sleep(10 * time.Millisecond) { // sleep-ok: a bounded poll of the outside
		if got = p.outside.tell(ask{Op: "standing"}); got == fmt.Sprint(n) {
			break
		}
	}
	p.holds(what, got == fmt.Sprint(n), got)
}

// sockets is how many sockets this process holds.
func sockets() int {
	n := 0
	entries, _ := os.ReadDir("/proc/self/fd")
	for _, e := range entries {
		if to, _ := os.Readlink("/proc/self/fd/" + e.Name()); strings.HasPrefix(to, "socket:") {
			n++
		}
	}
	return n
}

// change runs one iptables command and answers its error.
func change(args string) error {
	ctx, cancel := bounded()
	defer cancel()
	_, err := iptables(ctx, false, strings.Fields(args)...)
	return err
}

func standInSpliceGuard() int {
	p := &spliceProof{log: logx.New("cyfr-guard-test")}
	fail := func(what string, err error) int {
		fmt.Printf("FAIL: %s: %v\n", what, err)
		return 1
	}
	ctl := ioctlSocket()
	if err := linkUp(ctl, "lo"); err != nil {
		return fail("the loopback", err)
	}
	var netns []*os.File
	var err error
	if p.outside, netns, err = startPeer(spliceOutsideMode); err != nil {
		return fail("the outside", err)
	}
	defer p.outside.end()
	if err := errors.Join(placedPair("ext0", "up0", netns[0]),
		setAddress(ctl, "ext0", netip.MustParseAddr("198.51.100.1"), netip.MustParseAddr("255.255.255.0")),
		defaultRoute(ctl, netip.MustParseAddr("198.51.100.254"))); err != nil {
		return fail("the way out", err)
	}
	said := p.outside.tell(ask{Op: "serve"})
	if p.leaf, err = hex.DecodeString(said); err != nil {
		return fail("the outside's servers", errors.New(said))
	}
	for _, file := range []string{"ip_forward", "icmp_ratelimit"} {
		value := map[string]string{"ip_forward": "1", "icmp_ratelimit": "0"}[file]
		_ = os.WriteFile("/proc/sys/net/ipv4/"+file, []byte(value), 0o644)
	}
	// The outside itself, before any rule: what a route refuses is there.
	direct, err := tls.Dial("tcp4", sharedAddress+":443", &tls.Config{ServerName: "other.test", InsecureSkipVerify: true})
	if err != nil {
		return fail("the control", err)
	}
	direct.Close()
	p.outside.tell(ask{Op: "reached"})

	isl := island{controlPlane: "192.0.2.1", targets: []string{targetAddress}, routes: []string{"198.51.100.0/24"},
		subnets: []string{"198.51.100.0/24"}, local: []string{"198.51.100.1"}}
	if p.st, err = staticRules(p.log, isl); err != nil {
		return fail("the static rules", err)
	}
	for _, r := range p.st.rules {
		ctx, cancel := bounded()
		_, err := tool(ctx, "", false, r.tool(), append([]string{"-w", "5"}, r.args...)...)
		cancel()
		if err != nil {
			return fail(r.String(), err)
		}
	}
	dir, err := os.MkdirTemp("", "cyfr-guard-splice-")
	if err != nil {
		return fail("a folder", err)
	}
	defer os.RemoveAll(dir)
	// The check reads the namespace's two settings, which the guard's
	// compose service makes: here a proc of the test's own holds them.
	p.at = place{dir: dir, proc: filepath.Join(dir, "proc")}
	settings := filepath.Join(p.at.proc, "sys/net/ipv4")
	if err := errors.Join(os.MkdirAll(settings, 0o755), os.MkdirAll(p.at.routes(), 0o755),
		os.WriteFile(filepath.Join(settings, "ip_forward"), []byte("1\n"), 0o644),
		os.WriteFile(filepath.Join(settings, "icmp_ratelimit"), []byte("0\n"), 0o644),
		writeFile(p.at.rangeFile(), p.st.rng+"\n")); err != nil {
		return fail("the guard's files", err)
	}
	ctx, cancel := bounded()
	recorded, err := saves(ctx, p.log)
	cancel()
	if err == nil {
		err = writeFile(p.at.ready(), recorded+"\n")
	}
	if err != nil {
		return fail("the static rules' record", err)
	}
	lock, err := os.OpenFile(p.at.lock(), os.O_RDWR|os.O_CREATE, 0o644)
	if err != nil {
		return fail("the lock", err)
	}
	p.k = newKernelRoutes(p.st, &rulesOf{log: p.log, at: p.at, st: p.st, lock: lock, bound: applyTimeout})
	p.rng, _ = ParseRange(p.st.rng)

	if err := p.space(); err != nil {
		return fail("a space's route", err)
	}
	if !p.failed {
		fmt.Println("ok: a space's route")
	}
	if err := p.machine(); err != nil {
		return fail("a machine's route", err)
	}
	if p.failed {
		return 1
	}
	fmt.Println("ok: a machine's route")
	return 0
}

// forwards makes slot's link and the way out forward, as the guard's
// container does by its sysctl.
func forwards(slot int) error {
	for _, name := range []string{outerName(slot), "ext0"} {
		index, err := linkIndex(name)
		if err == nil {
			err = netlinkDo(unix.RTM_SETLINK, 0, inetConf(index, 1, 1))
		}
		if err != nil {
			return err
		}
	}
	return nil
}

// space is the proof of a space's route, admitted and cleared over the
// control.
func (p *spliceProof) space() error {
	srv := newServer(p.log, "net:[test]", p.rng, p.k)
	ended := make(chan struct{}, 1)
	srv.onEnd = func() { ended <- struct{}{} }
	sock := filepath.Join(p.at.dir, "guard.sock")
	l, err := net.ListenUnix("unixpacket", &net.UnixAddr{Name: sock, Net: "unixpacket"})
	if err != nil {
		return err
	}
	defer l.Close()
	go func() {
		conn, err := l.AcceptUnix()
		if err == nil {
			srv.serve(conn)
		}
	}()
	unreached := make(chan string, MaxUnreached)
	client := NewClient(sock, "net:[test]", nil, func(spawnID string, refused protocol.RefusedHost) {
		unreached <- spawnID + " " + refused.Host + " " + refused.Reason
	})
	space, files, err := startPeer(spliceSpaceMode)
	if err != nil {
		return err
	}
	defer space.end()
	space.tell(ask{Op: "trust", Trust: p.leaf})
	hosts := []Host{{"allowed.test", []string{sharedAddress, "2001:db8::50"}}, {"elsewhere.test", []string{targetAddress, "10.1.2.3", "198.51.100.254"}}}
	route, err := client.Admit(testSpawn, "", ReachHosts, hosts, files[0], files[1], files[2])
	if err != nil {
		return err
	}
	if err := forwards(0); err != nil {
		return err
	}
	https := sharedAddress + ":443"

	p.says("the allowed name is served under the server's own certificate", space, ask{Op: "tls", Name: "allowed.test", To: https}, p.served())
	p.says("the server was reached for it alone", p.outside, ask{Op: "reached"}, "1[allowed.test]")
	p.says("another name at the same address is refused", space, ask{Op: "tls", Name: "other.test", To: https}, "remote error: tls: unrecognized name")
	client.Heard()
	told := ""
	if len(unreached) == 1 {
		told = <-unreached
	}
	p.holds("the keeper is told that name of that spawn", told == testSpawn+" other.test not_named", told)
	p.says("HTTP on port 443 is reset", space, ask{Op: "plain", To: https}, "ECONNRESET")
	p.says("a hello that names no host is reset", space, ask{Op: "nameless", To: https}, "ECONNRESET")
	p.says("the server was reached for none of them", p.outside, ask{Op: "reached"}, "0[]")
	p.says("a hello in many records and segments is passed", space, ask{Op: "split", Name: "allowed.test", To: https}, "answered")
	p.says("the server was reached for it", p.outside, ask{Op: "reached"}, "1[allowed.test]")
	p.says("port 80 of the allowed host is refused at once", space, ask{Op: "plain", To: sharedAddress + ":80"}, "EHOSTUNREACH")
	p.says("UDP to its port 443 is refused at once", space, ask{Op: "udp", To: https}, "EHOSTUNREACH")
	p.says("an address of no host is refused at once", space, ask{Op: "tls", Name: "allowed.test", To: unlistedAddress + ":443"}, "EHOSTUNREACH")
	p.says("a private address stays refused, a host's or not", space, ask{Op: "tls", Name: "elsewhere.test", To: "10.1.2.3:443"}, "EHOSTUNREACH")
	p.says("the island stays refused, a host's or not", space, ask{Op: "tls", Name: "elsewhere.test", To: "198.51.100.254:443"}, "EHOSTUNREACH")
	p.says("a private host the deployment names passes as before", space, ask{Op: "plain", To: targetAddress + ":80"}, `"port 80\n"`)
	p.says("its port 53 is refused at once, a DNS server that would pass a name on", space, ask{Op: "plain", To: targetAddress + ":53"}, "EHOSTUNREACH")
	p.says("over UDP too", space, ask{Op: "udp", To: targetAddress + ":53"}, "EHOSTUNREACH")
	gateway, inner := slotAddresses(p.rng, 0)
	srv.mu.Lock()
	port := srv.routes[1][testSpawn].listenPort
	srv.mu.Unlock()
	p.says("the listener itself is no destination", space, ask{Op: "tls", Name: "allowed.test", To: fmt.Sprintf("%s:%d", gateway, port)}, "EHOSTUNREACH")
	p.says("the server was reached for none of them", p.outside, ask{Op: "reached"}, "0[]")

	checks := func(what string, healthy bool) { p.holds(what, (check(p.log, p.at) == nil) == healthy) }
	checks("the check passes with the route in", true)
	sends := fmt.Sprintf("-p tcp -j DNAT --to-destination %s:%d", gateway, port)
	for _, c := range []struct{ what, do, undo string }{
		{"the address no longer sent to the listener", "-t nat -D CYFR_GUARD_T0 -d " + sharedAddress + " " + sends, "-t nat -A CYFR_GUARD_T0 -d " + sharedAddress + " " + sends},
		{"another address sent to it", "-t nat -A CYFR_GUARD_T0 -d " + unlistedAddress + " " + sends, "-t nat -D CYFR_GUARD_T0 -d " + unlistedAddress + " " + sends},
		{"the route's jump to its chain gone", "-t nat -D CYFR_GUARD_TLS 1", fmt.Sprintf("-t nat -A CYFR_GUARD_TLS -s %s/32 -i sp0 -j CYFR_GUARD_T0", inner)},
		{"every route's jump gone", "-t nat -D PREROUTING -i sp+ -p tcp --dport 443 -j CYFR_GUARD_TLS", "-t nat -A PREROUTING -i sp+ -p tcp --dport 443 -j CYFR_GUARD_TLS"},
		{"more taken from the route than was sent to its listener", "-A CYFR_GUARD_SPLICED -i sp0 -p tcp -j ACCEPT", "-D CYFR_GUARD_SPLICED -i sp0 -p tcp -j ACCEPT"},
		{"a public address passed by the route's chain", "-I CYFR_GUARD_R0 1 -d " + sharedAddress + " -j ACCEPT", "-D CYFR_GUARD_R0 1"},
		{"every space sent past the listeners", "-t nat -I CYFR_GUARD_TLS 1 -j RETURN", "-t nat -D CYFR_GUARD_TLS 1"},
		{"every space sent past every chain", "-t nat -I PREROUTING 1 -i sp+ -j ACCEPT", "-t nat -D PREROUTING 1"},
		{"anything taken that was sent to any listener", "-I CYFR_GUARD_SPLICED 1 -j ACCEPT", "-D CYFR_GUARD_SPLICED 1"},
		{"the same of every space", "-I CYFR_GUARD_SPLICED 1 -i sp+ -p tcp -j ACCEPT", "-D CYFR_GUARD_SPLICED 1"},
		{"every space's packets passed", "-I CYFR_GUARD_ROUTES 1 -j ACCEPT", "-D CYFR_GUARD_ROUTES 1"},
		{"every packet into a space passed", "-I CYFR_GUARD_REPLIES 1 -j ACCEPT", "-D CYFR_GUARD_REPLIES 1"},
		{"a source's line of no route", "-t raw -A PREROUTING ! -s 192.0.2.9/32 -i sp9 -j DROP", "-t raw -D PREROUTING ! -s 192.0.2.9/32 -i sp9 -j DROP"},
		{"a listener's chain of no route", "-t nat -N CYFR_GUARD_T9", "-t nat -X CYFR_GUARD_T9"},
	} {
		if err := change(c.do); err != nil {
			return fmt.Errorf("%s: %w", c.do, err)
		}
		checks("the check fails with "+c.what, false)
		if err := change(c.undo); err != nil {
			return fmt.Errorf("%s: %w", c.undo, err)
		}
		checks("and passes once that is undone", true)
	}

	p.says("a connection is held as the route is withdrawn", space, ask{Op: "hold", Name: "allowed.test", To: https}, p.served())
	entries, err := conntrackOf(inner)
	p.holds("the connection table has it", err == nil && len(entries) > 0, err)
	began := time.Now()
	if err := client.Clear(testSpawn, route); err != nil {
		return err
	}
	p.holds("the clear is prompt", time.Since(began) < 5*time.Second, time.Since(began))
	p.ends("the clear ended the server's side of it", 0)
	entries, err = conntrackOf(inner)
	p.holds("the connection table has nothing of the route", err == nil && len(entries) == 0, len(entries), err)
	ctx, cancel := bounded()
	defer cancel()
	var left bytes.Buffer
	for _, table := range []string{"filter", "nat", "raw"} {
		rules, err := tool(ctx, "", false, "iptables-save", "-t", table)
		if err != nil {
			return err
		}
		for _, line := range strings.Split(rules, "\n") {
			if strings.Contains(line, "sp0") || strings.Contains(line, "CYFR_GUARD_T0") {
				left.WriteString(line + "\n")
			}
		}
	}
	p.holds("no rule names the route", left.Len() == 0, left.String())
	checks("the check passes with the route gone", true)

	// Again over the keeper's connection's end, which leaves no socket of
	// the route's.
	again, files, err := startPeer(spliceSpaceMode)
	if err != nil {
		return err
	}
	defer again.end()
	again.tell(ask{Op: "trust", Trust: p.leaf})
	// What the space handed up is held apart from what the guard makes.
	before := sockets()
	if _, err := client.Admit(testSpawn, "", ReachHosts, hosts, files[0], files[1], files[2]); err != nil {
		return err
	}
	if err := forwards(0); err != nil {
		return err
	}
	p.says("a second route's connection is held", again, ask{Op: "hold", Name: "allowed.test", To: https}, p.served())
	client.mu.Lock()
	client.end(client.link)
	client.mu.Unlock()
	select {
	case <-ended:
	case <-time.After(10 * time.Second):
		return errors.New("the connection's withdrawal did not finish")
	}
	p.ends("the keeper's loss ended the server's side of it", 0)
	// The control's own two ends are gone beside the route's.
	after := sockets()
	p.holds("no socket of the route's is left", after <= before, before, " before and ", after)
	return nil
}

// machine is the proof of the changes of a machine's route: a space's links
// stand for the guest's, which the rules and the listener do not tell apart.
func (p *spliceProof) machine() error {
	space, files, err := startPeer(spliceSpaceMode)
	if err != nil {
		return err
	}
	defer space.end()
	space.tell(ask{Op: "trust", Trust: p.leaf})
	https := sharedAddress + ":443"
	gateway, inner := slotAddresses(p.rng, 1)
	r := &route{spawnID: testSpawn, slot: 1, gateway: gateway, inner: inner, mark: 77, reach: ReachNone, netns: files[0], udp: files[1], tcp: files[2]}
	if err := p.k.links(r); err != nil {
		return err
	}
	r.machine, r.uid = true, vmmUID
	if r.splice, err = spliceRoute(r, hostSetOf(r, p.st), p.k.guarded, func(string, string) {}); err != nil {
		return err
	}
	r.listenPort = r.splice.port()
	if err := p.k.rules(r); err != nil {
		return err
	}
	if err := forwards(1); err != nil {
		return err
	}
	to := func(reach string, names ...string) error {
		next := *r
		next.reach, next.hosts = reach, nil
		for _, n := range names {
			next.hosts = append(next.hosts, Host{n, []string{sharedAddress}})
		}
		if err := p.k.change(r, &next); err != nil {
			return err
		}
		*r = next
		if check(p.log, p.at) != nil {
			return fmt.Errorf("the check fails under a reach of %s %v", reach, names)
		}
		return nil
	}
	p.says("a machine with no session reaches nothing", space, ask{Op: "tls", Name: "allowed.test", To: https}, "EHOSTUNREACH")
	if err := to(ReachHosts, "allowed.test", "other.test"); err != nil {
		return err
	}
	p.says("two sessions' hosts are both served: one", space, ask{Op: "hold", Name: "allowed.test", To: https}, p.served())
	p.says("two sessions' hosts are both served: the other", space, ask{Op: "hold", Name: "other.test", To: https}, p.served())
	if err := to(ReachHosts, "allowed.test"); err != nil {
		return err
	}
	p.ends("the change ended the dropped host's connection", 1)
	p.says("and no other", space, ask{Op: "held", Name: "allowed.test"}, "passes")
	p.says("the dropped host's is broken off", space, ask{Op: "held", Name: "other.test"}, "ECONNRESET")
	p.outside.tell(ask{Op: "reached"})
	p.says("and is refused from then on", space, ask{Op: "tls", Name: "other.test", To: https}, "remote error: tls: unrecognized name")
	p.says("the server never hearing of it", p.outside, ask{Op: "reached"}, "0[]")
	if err := to(ReachIsland); err != nil {
		return err
	}
	p.says("under the island's reach what was passed by name goes on", space, ask{Op: "held", Name: "allowed.test"}, "passes")
	p.says("and every name is served", space, ask{Op: "hold", Name: "other.test", To: https}, p.served())
	p.says("and port 80", space, ask{Op: "plain", To: sharedAddress + ":80"}, `"port 80\n"`)
	if err := to(ReachHosts, "allowed.test", "other.test"); err != nil {
		return err
	}
	p.says("held to hosts again, what was passed by name goes on", space, ask{Op: "held", Name: "allowed.test"}, "passes")
	p.says("what was passed unread is reset at once", space, ask{Op: "held", Name: "other.test"}, "ECONNRESET")
	p.says("and is made again by name", space, ask{Op: "tls", Name: "other.test", To: https}, p.served())
	if err := to(ReachNone); err != nil {
		return err
	}
	p.says("with no session left nothing goes on", space, ask{Op: "held", Name: "allowed.test"}, "ECONNRESET")
	// A VM that is about to sleep has its route closed while its kernel still
	// runs, and has it back where work comes first: what a server sends
	// meanwhile, which the guest's kernel answers, ends no connection.
	if err := to(ReachIsland); err != nil {
		return err
	}
	p.says("a session that names no host is served", space, ask{Op: "hold", Name: "other.test", To: https}, p.served())
	if err := to(ReachNone); err != nil {
		return err
	}
	// One reset on the space's side alone may still stand on the server's.
	sent := p.outside.tell(ask{Op: "push"})
	p.holds("its server sends while the route is closed", strings.HasPrefix(sent, "to ") && sent != "to 0", sent)
	time.Sleep(200 * time.Millisecond) // sleep-ok: the space's kernel answers the server's packet meanwhile
	if err := to(ReachIsland); err != nil {
		return err
	}
	p.says("and the connection goes on once it is open again", space, ask{Op: "pushed", Name: "other.test"}, "passes")
	if err := p.k.unpair(r); err != nil {
		return err
	}
	r.splice.stop()
	if err := p.k.unrules(r); err != nil {
		return err
	}
	p.holds("every place of the guard's connections is free again", p.k.guarded.count() == 0, p.k.guarded.count())
	p.holds("the check passes with the machine's route gone", check(p.log, p.at) == nil)
	return nil
}
