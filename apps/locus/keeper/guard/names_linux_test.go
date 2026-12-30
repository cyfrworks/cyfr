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
	pc, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	i := &islandNames{addr: pc.LocalAddr().String()}
	ln, err := net.Listen("tcp", i.addr)
	if err != nil {
		t.Fatal(err)
	}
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
// route was admitted with, any other is a name there is not, which its keeper
// is told once, and no query, whatever its name holds, reaches the island's
// resolver.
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
	for _, name := range []string{"c2vjcmv0.attacker.example", "c2vjcmv0.api.example.com", "example.com", "cyfrd"} {
		if m := keeper.read(t); m.Type != TypeUnnamed || m.SpawnID != testSpawn || m.Name != name {
			t.Errorf("the keeper is told %+v, want %s refused to the spawn", m, name)
		}
	}
	if m := keeper.send(t, []byte(`{"v":6,"type":"clear","spawn_id":"`+testSpawn+`"}`)); m.Type != TypeCleared {
		t.Errorf("a name was told twice: %+v", m)
	}
}

// What a resolver tries next, the same name below its search domains, is not
// told, nor an address asked for backwards, and no more than MaxUnnamed are.
func TestARefusedNameIsToldOnceAndNoMoreThanItsBound(t *testing.T) {
	var told []string
	r := &refusedNames{tell: func(name string) { told = append(told, name) }}
	for _, name := range []string{"a.example", "a.example", "a.example.corp.internal", "a.examples", "4.3.2.1.in-addr.arpa", "1.2.3.4", "_sip._tcp", "x y"} {
		r.add(name)
	}
	if want := []string{"a.example", "a.examples"}; !slices.Equal(told[:2], want) || slices.ContainsFunc(told, func(n string) bool { return strings.Contains(n, " ") || strings.HasSuffix(n, "arpa") || n == "1.2.3.4" }) {
		t.Fatalf("told %q", told)
	}
	for i := range 2 * MaxUnnamed {
		r.add(fmt.Sprintf("h%d.example", i))
	}
	if len(told) != MaxUnnamed {
		t.Errorf("%d names are told, not %d", len(told), MaxUnnamed)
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
	if m := r.send(t, []byte(`{"v":5,"type":"admit","spawn_id":"`+testSpawn+`","machine_uid":30201,"reach":"hosts","hosts":[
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
	if m := r.read(t); m.Type != TypeUnnamed {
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
		got, unnamed := k.answer(c.query, false)
		var m dnsmessage.Message
		err := m.Unpack(got)
		if unnamed != "" || c.none != (got == nil) || !c.none && (err != nil || m.RCode != c.want || len(m.Answers) != 0) {
			t.Errorf("%s is answered %+v, refusing %q (%v)", name, m, unnamed, err)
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
