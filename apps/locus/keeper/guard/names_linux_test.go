// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package guard

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"

	"github.com/cyfr/locus/keeper/internal/protocol"
)

// islandNames stands in for the island's resolver: it answers every name
// with 192.0.2.7, over UDP and TCP, and keeps what it was asked.
type islandNames struct {
	addr string
	mu   sync.Mutex
	was  []string
}

func (i *islandNames) asked() []string {
	i.mu.Lock()
	defer i.mu.Unlock()
	return slices.Clone(i.was)
}

func (i *islandNames) answer(query []byte) []byte {
	var m dnsmessage.Message
	if m.Unpack(query) != nil {
		return nil
	}
	i.mu.Lock()
	i.was = append(i.was, m.Questions[0].Name.String())
	i.mu.Unlock()
	return packed(dnsmessage.Header{ID: m.ID, Response: true}, &m.Questions[0], []netip.Addr{netip.MustParseAddr("192.0.2.7")}, false)
}

func startIslandNames(t *testing.T) *islandNames {
	t.Helper()
	// One port of both kinds, which another process may hold one of.
	var pc net.PacketConn
	var ln net.Listener
	for range 20 {
		var err error
		if ln, err = net.Listen("tcp", "127.0.0.1:0"); err != nil {
			t.Fatal(err)
		}
		if pc, err = net.ListenPacket("udp", ln.Addr().String()); err == nil {
			break
		}
		ln.Close()
	}
	if pc == nil {
		t.Fatal("no port is free for UDP and TCP")
	}
	i := &islandNames{addr: ln.Addr().String()}
	t.Cleanup(func() { pc.Close(); ln.Close() })
	go func() {
		buf := make([]byte, 65535)
		for {
			n, from, err := pc.ReadFrom(buf)
			if err != nil {
				return
			}
			_, _ = pc.WriteTo(i.answer(buf[:n]), from)
		}
	}()
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			if query, err := readMessage(c, 65535); err == nil {
				_ = writeMessage(c, i.answer(query))
			}
			c.Close()
		}
	}()
	return i
}

// asker is a space's resolver on its two name sockets.
type asker struct{ udp, tcp string }

func askerOf(t *testing.T, udp, tcp *os.File) asker {
	t.Helper()
	pc, err := net.FilePacketConn(udp)
	if err != nil {
		t.Fatal(err)
	}
	ln, err := net.FileListener(tcp)
	if err != nil {
		t.Fatal(err)
	}
	defer pc.Close()
	defer ln.Close()
	return asker{pc.LocalAddr().String(), ln.Addr().String()}
}

func question(name string, kind dnsmessage.Type, edns bool) []byte {
	m := dnsmessage.Message{Header: dnsmessage.Header{ID: 77, RecursionDesired: true},
		Questions: []dnsmessage.Question{{Name: dnsmessage.MustNewName(name), Type: kind, Class: dnsmessage.ClassINET}}}
	if edns {
		var h dnsmessage.ResourceHeader
		_ = h.SetEDNS0(1232, dnsmessage.RCodeSuccess, false)
		m.Additionals = []dnsmessage.Resource{{Header: h, Body: &dnsmessage.OPTResource{}}}
	}
	q, err := m.Pack()
	if err != nil {
		panic(err)
	}
	return q
}

// send sends one message over network and reads its answer, nil for none.
func (a asker) send(t *testing.T, network string, query []byte) []byte {
	t.Helper()
	to := a.udp
	if network == "tcp" {
		to = a.tcp
	}
	c, err := net.Dial(network, to)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(3 * time.Second))
	if network == "tcp" {
		if err := writeMessage(c, query); err != nil {
			t.Fatal(err)
		}
		answer, err := readMessage(c, 65535)
		if err != nil {
			return nil
		}
		return answer
	}
	if _, err := c.Write(query); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 65535)
	n, err := c.Read(buf)
	if err != nil {
		return nil
	}
	return buf[:n]
}

// says is what a query is answered, as its code and its addresses.
func (a asker) says(t *testing.T, network, name string, kind dnsmessage.Type) string {
	t.Helper()
	var m dnsmessage.Message
	if err := m.Unpack(a.send(t, network, question(name, kind, true))); err != nil {
		t.Fatalf("%s over %s: no answer: %v", name, network, err)
	}
	if m.ID != 77 || !m.Response || len(m.Questions) != 1 || m.Questions[0].Name.String() != name {
		t.Fatalf("%s over %s answered %+v", name, network, m)
	}
	said := []string{strings.TrimPrefix(m.RCode.String(), "RCode")}
	for _, r := range m.Answers {
		switch body := r.Body.(type) {
		case *dnsmessage.AResource:
			said = append(said, netip.AddrFrom4(body.A).String())
		case *dnsmessage.AAAAResource:
			said = append(said, netip.AddrFrom16(body.AAAA).String())
		}
	}
	return strings.Join(said, " ")
}

// A route held to its hosts names them alone: each has the addresses the
// route was admitted with, any other is a name there is not, its keeper is told
// once of each that is not reached, and no query, whatever its name holds,
// reaches the island's resolver.
func TestARouteHeldToItsHostsAsksNobodyForAName(t *testing.T) {
	island := startIslandNames(t)
	ts := startServer(t, "net:[1]", func(s *server) { s.upstream = island.addr })
	netns, udp, tcp := descriptors(t)
	space := askerOf(t, udp, tcp)
	keeper := dialRaw(t, ts.path)
	admitted := keeper.send(t, []byte(`{"v":6,"type":"admit","spawn_id":"`+testSpawn+`","reach":"hosts","hosts":[
		{"name":"api.example.com","addresses":["1.2.3.4","1.2.3.5","2606:4700::1111"]},{"name":"six.example.com","addresses":["2606:4700::1111"]}]}`), netns, udp, tcp)
	if admitted.Type != TypeAdmitted {
		t.Fatalf("the admit answered %+v", admitted)
	}
	for _, network := range []string{"udp", "tcp"} {
		for _, c := range []struct {
			name string
			kind dnsmessage.Type
			want string
		}{
			{"api.example.com.", dnsmessage.TypeA, "Success 1.2.3.4 1.2.3.5"},
			{"API.Example.com.", dnsmessage.TypeA, "Success 1.2.3.4 1.2.3.5"},
			{"api.example.com.", dnsmessage.TypeAAAA, "Success 2606:4700::1111"},
			{"api.example.com.", dnsmessage.TypeTXT, "Success"},
			{"six.example.com.", dnsmessage.TypeA, "Success"},
			{"six.example.com.", dnsmessage.TypeAAAA, "Success 2606:4700::1111"},
			{"c2VjcmV0.attacker.example.", dnsmessage.TypeA, "NameError"},
			{"c2VjcmV0.attacker.example.", dnsmessage.TypeTXT, "NameError"},
			{"c2VjcmV0.api.example.com.", dnsmessage.TypeA, "NameError"},
			{"example.com.", dnsmessage.TypeA, "NameError"},
			{"cyfrd.", dnsmessage.TypeA, "NameError"},
			{".", dnsmessage.TypeNS, "NameError"},
		} {
			if got := space.says(t, network, c.name, c.kind); got != c.want {
				t.Errorf("%s %s over %s is answered %q, want %q", c.name, c.kind, network, got, c.want)
			}
		}
	}
	if asked := island.asked(); len(asked) != 0 {
		t.Fatalf("the island's resolver was asked %q", asked)
	}
	for _, want := range []refusal{{"six.example.com", protocol.ReasonNoIPv4}, {"c2vjcmv0.attacker.example", protocol.ReasonNotNamed},
		{"c2vjcmv0.api.example.com", protocol.ReasonNotNamed}, {"example.com", protocol.ReasonNotNamed}, {"cyfrd", protocol.ReasonNotNamed}} {
		if m := keeper.read(t); m.Type != TypeUnreached || m.SpawnID != testSpawn || m.Name != want.name || m.Reason != want.reason {
			t.Errorf("the keeper is told %+v, want %+v of the spawn", m, want)
		}
	}
	if m := keeper.send(t, []byte(`{"v":6,"type":"clear","spawn_id":"`+testSpawn+`"}`)); m.Type != TypeCleared {
		t.Errorf("a name was told twice: %+v", m)
	}
}

// A host is refused for want of an IPv4 address only where it has none: a
// question of another class than the Internet's has no answer and refuses
// nothing.
func TestOnlyAHostWithoutAnIPv4AddressIsRefusedForWantOfOne(t *testing.T) {
	k := knownOf(&route{reach: ReachHosts, hosts: []Host{{"both.example.com", []string{"1.2.3.4", "2606:4700::1111"}}, {"six.example.com", []string{"2606:4700::1111"}}}})
	for _, c := range []struct {
		host  string
		class dnsmessage.Class
		want  refusal
	}{
		{"both.example.com", dnsmessage.ClassINET, refusal{}},
		{"both.example.com", dnsmessage.ClassCHAOS, refusal{}},
		{"six.example.com", dnsmessage.ClassINET, refusal{"six.example.com", protocol.ReasonNoIPv4}},
		{"six.example.com", dnsmessage.ClassCHAOS, refusal{}},
	} {
		m := dnsmessage.Message{Questions: []dnsmessage.Question{{Name: dnsmessage.MustNewName(c.host + "."), Type: dnsmessage.TypeA, Class: c.class}}}
		query, err := m.Pack()
		if err != nil {
			t.Fatal(err)
		}
		if answer, refused := k.answer(query, true); answer == nil || refused != c.want {
			t.Errorf("an A question of class %s for %s refuses %+v, want %+v", c.class, c.host, refused, c.want)
		}
	}
}

// Each name is told once and two names are two, but for what a resolver tries
// next: the name it was refused below one of its search domains, which no
// connection asks for so. An address asked for backwards is no host, and no more
// than MaxUnreached are told.
func TestAnUnreachedNameIsToldOnceAndNoMoreThanItsBound(t *testing.T) {
	var told []string
	u := &unreached{search: searchDomains("nameserver 127.0.0.11\nsearch old.internal\nsearch corp.internal Lab.internal.\n"),
		tell: func(refused protocol.RefusedHost) { told = append(told, refused.Host) }}
	for _, name := range []string{"download.example", "download.example", "download.example.corp.internal", "download.example.lab.internal",
		"download.example.org", "download.examples", "download.example.old.internal", "4.3.2.1.in-addr.arpa", "1.2.3.4", "x y"} {
		u.asked(name, protocol.ReasonNotNamed)
	}
	u.dialled("download.example.corp.internal", protocol.ReasonNotNamed)
	want := []string{"download.example", "download.example.org", "download.examples", "download.example.old.internal", "download.example.corp.internal"}
	if !slices.Equal(told, want) {
		t.Fatalf("told %q, want %q", told, want)
	}
	for i := range 2 * MaxUnreached {
		u.asked(fmt.Sprintf("h%d.example", i), protocol.ReasonNotNamed)
	}
	if len(told) != MaxUnreached {
		t.Errorf("%d names are told, not %d", len(told), MaxUnreached)
	}
}

// A person's VM's keeper resolves a session's hosts again, by the VM's guard's
// answers: each has the addresses it was admitted with there too, one that has
// an IPv6 address alone among them, so none keeps the session from starting.
func TestEachAdmittedHostResolvesAgainInAVM(t *testing.T) {
	ts := startServer(t, "net:[1]")
	files := four(t)
	machine := askerOf(t, files[1], files[2])
	r := dialRaw(t, ts.path)
	if m := r.send(t, []byte(`{"v":6,"type":"admit","spawn_id":"`+testSpawn+`","machine_uid":30201,"reach":"hosts","hosts":[
		{"name":"both.example.com","addresses":["1.2.3.4","2606:4700::1111"]},{"name":"six.example.com","addresses":["2606:4700::1111"]}]}`), files...); m.Type != TypeAdmitted {
		t.Fatalf("the admit answered %+v", m)
	}
	resolver := &net.Resolver{PreferGo: true, Dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
		to := machine.udp
		if network == "tcp" {
			to = machine.tcp
		}
		return (&net.Dialer{}).DialContext(ctx, network, to)
	}}
	for host, want := range map[string][]string{"both.example.com": {"1.2.3.4", "2606:4700::1111"}, "six.example.com": {"2606:4700::1111"}} {
		addrs, err := resolver.LookupNetIP(t.Context(), "ip", host)
		var got []string
		for _, a := range addrs {
			got = append(got, a.Unmap().String())
		}
		slices.Sort(got)
		if err != nil || !slices.Equal(got, want) {
			t.Errorf("%s resolves to %q (%v), want %q", host, got, err, want)
		}
	}
}

// A route of the island's rule has every name, of the island's resolver.
func TestARouteOfTheIslandsRuleAsksItsResolver(t *testing.T) {
	island := startIslandNames(t)
	ts := startServer(t, "net:[1]", func(s *server) { s.upstream = island.addr })
	netns, udp, tcp := descriptors(t)
	space := askerOf(t, udp, tcp)
	if m := dialRaw(t, ts.path).send(t, []byte(`{"v":6,"type":"admit","spawn_id":"`+testSpawn+`","reach":"island"}`), netns, udp, tcp); m.Type != TypeAdmitted {
		t.Fatalf("the admit answered %+v", m)
	}
	for _, network := range []string{"udp", "tcp"} {
		if got := space.says(t, network, "any.example.", dnsmessage.TypeA); got != "Success 192.0.2.7" {
			t.Errorf("over %s it is answered %q", network, got)
		}
	}
	if asked := island.asked(); !slices.Equal(asked, []string{"any.example.", "any.example."}) {
		t.Fatalf("the island's resolver was asked %q", asked)
	}
	// One longer than any query is, which could carry as much out.
	if answer := space.send(t, "tcp", make([]byte, maxQueryBytes+1)); answer != nil {
		t.Errorf("a query of %d bytes is answered %x", maxQueryBytes+1, answer)
	}
}

// A person's machine has the names its live sessions may reach: none while
// it has no session, and what a change of its reach leaves.
func TestAMachinesNamesFollowItsReach(t *testing.T) {
	island := startIslandNames(t)
	ts := startServer(t, "net:[1]", func(s *server) { s.upstream = island.addr })
	files := four(t)
	machine := askerOf(t, files[1], files[2])
	r := dialRaw(t, ts.path)
	if m := r.send(t, []byte(`{"v":6,"type":"admit","spawn_id":"`+testSpawn+`","reach":"none","machine_uid":30201}`), files...); m.Type != TypeAdmitted {
		t.Fatalf("the admit answered %+v", m)
	}
	says := func(want string) {
		t.Helper()
		if got := machine.says(t, "udp", "api.example.com.", dnsmessage.TypeA); got != want {
			t.Errorf("api.example.com is answered %q, want %q", got, want)
		}
	}
	says("NameError")
	if m := r.read(t); m.Type != TypeUnreached {
		t.Fatalf("the refused name is told as %+v", m)
	}
	for _, c := range []struct{ reach, want string }{
		{`"hosts","hosts":[{"name":"api.example.com","addresses":["1.2.3.4"]}]`, "Success 1.2.3.4"},
		{`"hosts","hosts":[{"name":"other.example.com","addresses":["1.2.3.4"]}]`, "NameError"},
		{`"island"`, "Success 192.0.2.7"},
		{`"none"`, "NameError"},
	} {
		if m := r.send(t, []byte(`{"v":6,"type":"change","spawn_id":"`+testSpawn+`","reach":`+c.reach+`}`)); m.Type != TypeChanged {
			t.Fatalf("the change to %s answered %+v", c.reach, m)
		}
		says(c.want)
	}
	if asked := island.asked(); len(asked) != 1 {
		t.Fatalf("the island's resolver was asked %q", asked)
	}
}

// A host of more addresses than an answer over UDP holds is cut short there,
// so its asker comes again over TCP, where each of them is.
func TestAnAnswerTooLongForUDPIsWholeOverTCP(t *testing.T) {
	addresses := make([]string, MaxAddresses)
	for i := range addresses {
		addresses[i] = fmt.Sprintf("1.2.%d.%d", i/256, i%256)
	}
	hosts, _ := json.Marshal([]Host{{"api.example.com", addresses}})
	ts := startServer(t, "net:[1]")
	netns, udp, tcp := descriptors(t)
	space := askerOf(t, udp, tcp)
	if m := dialRaw(t, ts.path).send(t, []byte(`{"v":6,"type":"admit","spawn_id":"`+testSpawn+`","reach":"hosts","hosts":`+string(hosts)+`}`), netns, udp, tcp); m.Type != TypeAdmitted {
		t.Fatalf("the admit answered %+v", m)
	}
	for _, edns := range []bool{false, true} {
		short := space.send(t, "udp", question("api.example.com.", dnsmessage.TypeA, edns))
		var m dnsmessage.Message
		if err := m.Unpack(short); err != nil || !m.Truncated || len(m.Answers) != 0 || (len(m.Additionals) == 1) != edns {
			t.Errorf("over UDP, extended %v, it is answered %+v (%v)", edns, m, err)
		}
	}
	if got := strings.Fields(space.says(t, "tcp", "api.example.com.", dnsmessage.TypeA)); len(got) != 1+MaxAddresses {
		t.Errorf("over TCP it is answered %d words", len(got))
	}
}

// What is no query is dropped or refused as malformed, and the names after
// it are answered.
func TestWhatIsNoQueryIsNotAnsweredAsOne(t *testing.T) {
	k := knownOf(&route{reach: ReachHosts, hosts: []Host{{"api.example.com", []string{"1.2.3.4"}}}})
	whole := question("api.example.com.", dnsmessage.TypeA, true)
	answered, _ := k.answer(whole, false)
	status := slices.Clone(whole)
	status[2] |= 2 << 3
	two := slices.Clone(whole)
	two[5] = 2
	for name, c := range map[string]struct {
		query []byte
		want  dnsmessage.RCode
		none  bool
	}{
		"nothing":        {nil, 0, true},
		"half a header":  {whole[:7], 0, true},
		"an answer":      {answered, 0, true},
		"a cut name":     {whole[:20], dnsmessage.RCodeFormatError, false},
		"two questions":  {two, dnsmessage.RCodeFormatError, false},
		"another opcode": {status, dnsmessage.RCodeNotImplemented, false},
	} {
		got, refused := k.answer(c.query, false)
		var m dnsmessage.Message
		err := m.Unpack(got)
		if refused != (refusal{}) || c.none != (got == nil) || !c.none && (err != nil || m.RCode != c.want || len(m.Answers) != 0) {
			t.Errorf("%s is answered %+v, refusing %q (%v)", name, m, refused, err)
		}
	}
}

// The length a stream's message has before it bounds what is read of it.
func TestAStreamsMessageIsReadWithinItsBound(t *testing.T) {
	for _, c := range []struct {
		text string
		want error
	}{{"\x00\x02ab", nil}, {"\x00\x02a", io.ErrUnexpectedEOF}, {"", io.EOF}} {
		got, err := readMessage(strings.NewReader(c.text), 2)
		if !errors.Is(err, c.want) || err == nil && string(got) != "ab" {
			t.Errorf("%q reads as %q, %v", c.text, got, err)
		}
	}
	if _, err := readMessage(strings.NewReader("\x00\x03abc"), 2); err == nil {
		t.Error("a message past its bound is read")
	}
}
