// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package guard

import (
	"bytes"
	"fmt"
	"net/netip"
	"reflect"
	"slices"
	"strings"
	"sync"
	"testing"

	"github.com/cyfr/locus/keeper/internal/logx"
)

// controlPlane is cyfr's address on its own network and on one of the
// island's.
const controlPlane = "172.16.230.2,172.18.0.2"

// anIsland is a namespace on two island subnets, with a local address on
// each, the loopback's and one outside both, and an IPv6 subnet.
func anIsland() island {
	return island{
		controlPlane: controlPlane,
		targets:      []string{"10.9.8.0/24", "fd12:3456::/64"},
		routes:       []string{"172.18.0.0/16", "192.168.5.0/24", "203.0.113.0/24"},
		subnets:      []string{"172.18.0.0/16", "192.168.5.0/24"},
		v6Subnets:    []string{"fd00:0000:0000:0000:0000:0000:0000:0000/64"},
		local:        []string{"10.1.1.1", "127.0.0.1", "172.18.0.3", "192.168.5.7"},
	}
}

// lockedBuffer is a log the guard's goroutines write and a test reads,
// each under its lock.
type lockedBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *lockedBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

func (l *lockedBuffer) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.String()
}

func logged() (*logx.Logger, *lockedBuffer) {
	b := &lockedBuffer{}
	return logx.NewWriter(b, "cyfr-guard", false), b
}

func commands(rules []rule) []string {
	out := make([]string, len(rules))
	for i, r := range rules {
		out[i] = r.String()
	}
	return out
}

func rejects(chain string, ranges []string) []string {
	var out []string
	for _, r := range ranges {
		if strings.Contains(r, ":") {
			out = append(out, "ip6tables -A "+chain+" -d "+r+" -j REJECT --reject-with icmp6-adm-prohibited")
		} else {
			out = append(out, "iptables -A "+chain+" -d "+r+" -j REJECT --reject-with icmp-admin-prohibited")
		}
	}
	return out
}

func cat(lists ...[]string) []string {
	var out []string
	for _, l := range lists {
		out = append(out, l...)
	}
	return out
}

// The guard installs every metadata and private row of its table and the
// island's own rows, in this order: for the namespace's own processes,
// the control plane, the island's subnets, the service's own loopback and the
// deployment's private hosts; and for the spaces, what every route is held
// to (the metadata, the control plane and the island's subnets; then the
// private rows), the jumps to each route's chain and to its replies, the
// refusal of all else from or into a space, of both families, the jumps of
// the connections to the island's own addresses to the roles' forwarding and
// of a space's to port 443 to its route's listener, and the masquerade of the
// route range it chose.
func TestTheStaticRulesAreTheTableAndTheIslandsRowsInOrder(t *testing.T) {
	log, out := logged()
	st, err := staticRules(log, anIsland())
	if err != nil {
		t.Fatal(err)
	}
	want := cat(
		[]string{
			"iptables -N CYFR_GUARD",
			"ip6tables -N CYFR_GUARD",
			"iptables -N CYFR_GUARD_REFUSE",
			"iptables -N CYFR_GUARD_PRIVATE",
			"iptables -N CYFR_GUARD_ROUTES",
			"iptables -N CYFR_GUARD_REPLIES",
			"iptables -N CYFR_GUARD_SPLICED",
			"iptables -A OUTPUT -j CYFR_GUARD",
			"ip6tables -A OUTPUT -j CYFR_GUARD",
			"iptables -A CYFR_GUARD -o sp+ -p icmp -m conntrack --ctstate RELATED -j ACCEPT",
			"iptables -A CYFR_GUARD -o sp+ -p tcp -m conntrack --ctstate RELATED,DNAT --ctdir REPLY -j CYFR_GUARD_REPLIES",
			"iptables -A CYFR_GUARD -o sp+ -j REJECT --reject-with icmp-admin-prohibited",
			"ip6tables -A CYFR_GUARD -o sp+ -j REJECT --reject-with icmp6-adm-prohibited",
			"iptables -A CYFR_GUARD -m conntrack ! --ctstate NEW -j ACCEPT",
			"ip6tables -A CYFR_GUARD -m conntrack ! --ctstate NEW -j ACCEPT",
		},
		rejects("CYFR_GUARD", []string{"172.16.230.2/32", "172.18.0.2/32"}),
		rejects("CYFR_GUARD", []string{"172.18.0.0/16", "192.168.5.0/24", "fd00:0000:0000:0000:0000:0000:0000:0000/64"}),
		rejects("CYFR_GUARD", metadataV4),
		rejects("CYFR_GUARD", metadataV6),
		[]string{
			"iptables -A CYFR_GUARD -o lo -j RETURN",
			"ip6tables -A CYFR_GUARD -o lo -j RETURN",
			"iptables -A CYFR_GUARD -d 10.9.8.0/24 -j RETURN",
			"ip6tables -A CYFR_GUARD -d fd12:3456::/64 -j RETURN",
		},
		rejects("CYFR_GUARD", privateV4),
		rejects("CYFR_GUARD", privateV6),
		rejects("CYFR_GUARD_REFUSE", metadataV4),
		rejects("CYFR_GUARD_REFUSE", []string{"172.16.230.2/32", "172.18.0.2/32"}),
		rejects("CYFR_GUARD_REFUSE", []string{"172.18.0.0/16", "192.168.5.0/24"}),
		rejects("CYFR_GUARD_PRIVATE", privateV4),
		[]string{
			"iptables -A FORWARD -i sp+ -j CYFR_GUARD_ROUTES",
			"iptables -A FORWARD -i sp+ -j REJECT --reject-with icmp-admin-prohibited",
			"iptables -A FORWARD -o sp+ -j CYFR_GUARD_REPLIES",
			"iptables -A FORWARD -o sp+ -j REJECT --reject-with icmp-admin-prohibited",
			"iptables -A INPUT -i sp+ -p tcp -m conntrack --ctstate DNAT --ctdir REPLY -j CYFR_GUARD_ROUTES",
			"iptables -A INPUT -i sp+ -p tcp -m conntrack --ctstate DNAT --ctdir ORIGINAL -j CYFR_GUARD_SPLICED",
			"iptables -A INPUT -i sp+ -j REJECT --reject-with icmp-admin-prohibited",
			"ip6tables -A FORWARD -i sp+ -j REJECT --reject-with icmp6-adm-prohibited",
			"ip6tables -A FORWARD -o sp+ -j REJECT --reject-with icmp6-adm-prohibited",
			"ip6tables -A INPUT -i sp+ -j REJECT --reject-with icmp6-adm-prohibited",
			"iptables -t nat -N CYFR_GUARD_ROLES",
			// The island's own addresses are its local addresses on its
			// subnets: neither the loopback's nor one outside them.
			"iptables -t nat -A PREROUTING -d 172.18.0.3/32 ! -i sp+ -p tcp -j CYFR_GUARD_ROLES",
			"iptables -t nat -A OUTPUT -d 172.18.0.3/32 -p tcp -j CYFR_GUARD_ROLES",
			"iptables -t nat -A PREROUTING -d 192.168.5.7/32 ! -i sp+ -p tcp -j CYFR_GUARD_ROLES",
			"iptables -t nat -A OUTPUT -d 192.168.5.7/32 -p tcp -j CYFR_GUARD_ROLES",
			"iptables -t nat -N CYFR_GUARD_TLS",
			"iptables -t nat -A PREROUTING -i sp+ -p tcp --dport 443 -j CYFR_GUARD_TLS",
			"iptables -t nat -A POSTROUTING -s 10.213.0.0/16 ! -o sp+ -j MASQUERADE",
		},
	)
	if got := commands(st.rules); !reflect.DeepEqual(got, want) {
		t.Fatalf("the static rules:\n%s\nwant:\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
	if st.rng != "10.213.0.0/16" || !reflect.DeepEqual(st.targets, anIsland().targets) {
		t.Fatalf("the static rules' range %q, targets %q", st.rng, st.targets)
	}
	for _, line := range []string{
		"[cyfr-guard] info: routes take 10.213.0.0/16\n",
		"[cyfr-guard] info: island subnet 172.18.0.0/16\n",
		"[cyfr-guard] info: island subnet fd00:0000:0000:0000:0000:0000:0000:0000/64\n",
		"[cyfr-guard] info: island address 192.168.5.7\n",
	} {
		if !strings.Contains(out.String(), line) {
			t.Errorf("the log lacks %q:\n%s", line, out)
		}
	}
}

// The table holds every range the island must refuse.
func TestTheTableHoldsEveryRangeTheIslandMustRefuse(t *testing.T) {
	has := func(list []string, r string) bool {
		for _, x := range list {
			if x == r {
				return true
			}
		}
		return false
	}
	for _, r := range strings.Fields("169.254.0.0/16 100.100.100.200/32 192.0.0.192/32 168.63.129.16/32 fe80::/10 fd00:ec2::254/128 fd20:ce::254/128") {
		if !has(metadataV4, r) && !has(metadataV6, r) {
			t.Errorf("the metadata rows lack %s", r)
		}
	}
	for _, r := range strings.Fields(`127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 0.0.0.0/8 100.64.0.0/10
		192.0.0.0/24 198.18.0.0/15 224.0.0.0/4 240.0.0.0/4 fc00::/7 64:ff9b:1::/48 ff00::/8`) {
		if !has(privateV4, r) && !has(privateV6, r) {
			t.Errorf("the private rows lack %s", r)
		}
	}
}

// The control plane is the one value the guard requires: IPv4 addresses, each
// written as an address is.
func TestTheGuardRefusesAControlPlaneItCannotHold(t *testing.T) {
	for value, want := range map[string]string{
		"":                         "[cyfr-guard] error: CYFR_GUARD_CONTROL_PLANE is unset: it names the fixed address of cyfr on each network it is on\n",
		"fd00::2":                  "[cyfr-guard] error: CYFR_GUARD_CONTROL_PLANE is 'fd00::2', not IPv4 addresses with commas between them\n",
		"172.16.230.2,":            "[cyfr-guard] error: CYFR_GUARD_CONTROL_PLANE is '172.16.230.2,', not ",
		"172.16.230.2, 172.18.0.2": "[cyfr-guard] error: CYFR_GUARD_CONTROL_PLANE is '172.16.230.2, 172.18.0.2', not ",
		"172.16.230.2,cyfr":        "[cyfr-guard] error: CYFR_GUARD_CONTROL_PLANE is '172.16.230.2,cyfr', not ",
		"172.16.230.2/16":          "[cyfr-guard] error: CYFR_GUARD_CONTROL_PLANE is '172.16.230.2/16', not ",
	} {
		isl := anIsland()
		isl.controlPlane = value
		log, out := logged()
		if st, err := staticRules(log, isl); err == nil || st.rules != nil || !strings.Contains(out.String(), want) {
			t.Errorf("a control plane of %q: %v\n%s", value, err, out)
		}
	}
}

// The route range is the first /16 of 10.0.0.0/8 from 10.213.0.0/16 on
// that no route of the namespace and no private host overlaps: one that
// does is passed over and logged naming what it overlaps.
func TestTheRouteRangePassesOverASlash16APrivateHostOverlapsNamingIt(t *testing.T) {
	isl := anIsland()
	isl.targets = []string{"10.213.4.0/24", "10.214.0.9", "fd00::1"}
	log, out := logged()
	st, err := staticRules(log, isl)
	if err != nil {
		t.Fatal(err)
	}
	for _, line := range []string{
		"[cyfr-guard] info: 10.213.0.0/16 overlaps 10.213.4.0/24: the routes take another range\n",
		"[cyfr-guard] info: 10.214.0.0/16 overlaps 10.214.0.9: the routes take another range\n",
		"[cyfr-guard] info: routes take 10.215.0.0/16\n",
	} {
		if !strings.Contains(out.String(), line) {
			t.Errorf("the log lacks %q:\n%s", line, out)
		}
	}
	if st.rng != "10.215.0.0/16" {
		t.Fatalf("the range %s", st.rng)
	}
	// A route of the namespace's own counts as a private host does, and
	// the search goes round past 10.255.0.0/16 to 10.0.0.0/16.
	if got, err := routeRange(log, []string{"10.213.0.0/16", "10.214.0.0/15", "10.216.0.0/13", "10.224.0.0/11"}); err != nil || got != "10.0.0.0/16" {
		t.Fatalf("the range past 10.255.0.0/16: %q %v", got, err)
	}
}

func TestTheGuardRefusesToStartWithNoFreeSlash16(t *testing.T) {
	isl := anIsland()
	isl.targets = []string{"10.0.0.0/8"}
	log, out := logged()
	st, err := staticRules(log, isl)
	if err == nil || st.rules != nil {
		t.Fatalf("a guard with no free /16 started: %d rules", len(st.rules))
	}
	for _, want := range []string{
		"[cyfr-guard] error: no /16 of 10.0.0.0/8 is free for the routes of the spaces: the routes of this namespace, the private hosts and the resolvers overlap every one (10.213.0.0/16: 10.0.0.0/8; ",
		"; 10.212.0.0/16: 10.0.0.0/8)\n",
	} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("the refusal lacks %q:\n%s", want, out)
		}
	}
}

// The guard reads its routes, subnets and addresses from the kernel's own
// tables, the loopback and the routes' pairs apart.
func TestTheGuardReadsItsIslandFromTheKernelsTables(t *testing.T) {
	route := "Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n" +
		"eth0\t00000000\t010012AC\t0003\t0\t0\t0\t00000000\t0\t0\t0\n" +
		"eth0\t000012AC\t00000000\t0001\t0\t0\t0\t0000FFFF\t0\t0\t0\n" +
		"eth1\t0005A8C0\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\n" +
		"eth1\t007100CB\t0105A8C0\t0003\t0\t0\t0\t00FFFFFF\t0\t0\t0\n" +
		"sp3\t0C00D50A\t00000000\t0001\t0\t0\t0\tFCFFFFFF\t0\t0\t0\n" +
		"lo\t0000007F\t00000000\t0001\t0\t0\t0\t000000FF\t0\t0\t0\n"
	if got, want := v4Routes(route, false), []string{"172.18.0.0/16", "192.168.5.0/24", "203.0.113.0/24"}; !reflect.DeepEqual(got, want) {
		t.Errorf("the routes %q, want %q", got, want)
	}
	if got, want := v4Routes(route, true), []string{"172.18.0.0/16", "192.168.5.0/24"}; !reflect.DeepEqual(got, want) {
		t.Errorf("the subnets %q, want %q", got, want)
	}
	v6 := "fd000000000000000000000000000000 40 00000000000000000000000000000000 00 00000000000000000000000000000000 00000100 00000001 00000000 00000001     eth0\n" +
		"fe800000000000000000000000000000 40 00000000000000000000000000000000 00 00000000000000000000000000000000 00000100 00000001 00000000 00000001     eth0\n" +
		"fe800000000000000000000000000000 40 00000000000000000000000000000000 00 00000000000000000000000000000000 00000100 00000001 00000000 00000001     eth1\n" +
		"00000000000000000000000000000000 00 00000000000000000000000000000000 00 fd000000000000000000000000000001 00000400 00000001 00000000 00000003     eth0\n" +
		"20010db8000000000000000000000000 30 00000000000000000000000000000000 00 fd000000000000000000000000000001 00000400 00000001 00000000 00000003     eth0\n" +
		"ff000000000000000000000000000000 08 00000000000000000000000000000000 00 00000000000000000000000000000000 00000100 00000001 00000000 00000001     eth0\n" +
		"fe800000000000000000000000000000 40 00000000000000000000000000000000 00 00000000000000000000000000000000 00000100 00000001 00000000 00000001      sp3\n" +
		"00000000000000000000000000000001 80 00000000000000000000000000000000 00 00000000000000000000000000000000 00000000 00000001 00000000 00000001       lo\n"
	if got, want := v6Subnets(v6), []string{"fd00:0000:0000:0000:0000:0000:0000:0000/64", "fe80:0000:0000:0000:0000:0000:0000:0000/64"}; !reflect.DeepEqual(got, want) {
		t.Errorf("the IPv6 subnets %q, want %q", got, want)
	}
	trie := "Main:\n  +-- 0.0.0.0/0 3 0 5\n     |-- 0.0.0.0\n        /0 universe UNICAST\n" +
		"     +-- 172.18.0.0/16 2 0 2\n        +-- 172.18.0.0/30 2 0 2\n           |-- 172.18.0.0\n              /16 link UNICAST\n" +
		"           |-- 172.18.0.3\n              /32 host LOCAL\n        |-- 172.18.255.255\n           /32 link BROADCAST\n" +
		"Local:\n  +-- 0.0.0.0/0 3 0 5\n     |-- 127.0.0.1\n        /32 host LOCAL\n     |-- 172.18.0.3\n        /32 host LOCAL\n"
	if got, want := localAddresses(trie), []string{"127.0.0.1", "172.18.0.3"}; !reflect.DeepEqual(got, want) {
		t.Errorf("the local addresses %q, want %q", got, want)
	}
	if got, want := splitTargets("locus, 10.9.8.0/24,,fd00::1\tdb"), []string{"locus", "10.9.8.0/24", "fd00::1", "db"}; !reflect.DeepEqual(got, want) {
		t.Errorf("the targets %q, want %q", got, want)
	}
}

func aRoute(reach string) *route {
	gateway, inner := slotAddresses(netip.MustParsePrefix("10.213.0.0/16"), 3)
	return &route{slot: 3, gateway: gateway, inner: inner, mark: 7, reach: reach}
}

// Each reach's route is installed as one restore of its chains and jumps:
// a route of the island's reach passes the public Internet, one of reach
// hosts nothing public, its hosts' public IPv4 addresses sent to its listener
// at port 443, each once, and none that every space is refused, that is
// private or that is a private host's (the chain judges those), and no private
// host's port 53, a role's its port forwarded in, and a private role every
// private address but the route range and what every space is refused, cyfr's
// addresses among it.
func TestEachReachsRouteIsItsChainsAndJumps(t *testing.T) {
	st := static{rng: "10.213.0.0/16", targets: []string{"10.9.8.0/24", "fd12:3456::/64", "172.18.0.9"}}
	head := "*filter\n:CYFR_GUARD_R3 - [0:0]\n:CYFR_GUARD_P3 - [0:0]\n" +
		"-A CYFR_GUARD_P3 -m connmark --mark 0 -j CONNMARK --set-mark 7\n-A CYFR_GUARD_P3 -j ACCEPT\n" +
		"-A CYFR_GUARD_R3 ! -s 10.213.0.14/32 -j DROP\n"
	other := "-A CYFR_GUARD_R3 -o sp+ -j REJECT --reject-with icmp-admin-prohibited\n"
	refuse := "-A CYFR_GUARD_R3 -j CYFR_GUARD_REFUSE\n"
	noDNS := "-A CYFR_GUARD_R3 -p udp --dport 53 -j REJECT --reject-with icmp-admin-prohibited\n" +
		"-A CYFR_GUARD_R3 -p tcp --dport 53 -j REJECT --reject-with icmp-admin-prohibited\n"
	private := "-A CYFR_GUARD_R3 -d 10.9.8.0/24 -j CYFR_GUARD_P3\n" +
		"-A CYFR_GUARD_R3 -d 172.18.0.9 -j CYFR_GUARD_P3\n-A CYFR_GUARD_R3 -j CYFR_GUARD_PRIVATE\n"
	jumps := "-A CYFR_GUARD_ROUTES -i sp3 -j CYFR_GUARD_R3\n" +
		"-A CYFR_GUARD_REPLIES -o sp3 -m connmark --mark 7 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT\n"
	roleIn := "-A CYFR_GUARD_REPLIES -o sp3 -p tcp --dport 4101 -m conntrack --ctstate DNAT --ctdir ORIGINAL -m connmark --mark 7 -j ACCEPT\n"
	roleReply := "-A CYFR_GUARD_R3 -p tcp --sport 4101 -m conntrack --ctstate DNAT --ctdir REPLY -m connmark --mark 7 -j ACCEPT\n"
	forward := "*nat\n-A CYFR_GUARD_ROLES -p tcp --dport 4101 -m comment --comment sp3 -j CONNMARK --set-mark 7\n" +
		"-A CYFR_GUARD_ROLES -p tcp --dport 4101 -m comment --comment sp3 -j DNAT --to-destination 10.213.0.14:4101\nCOMMIT\n"

	hosts := aRoute(ReachHosts)
	hosts.listenPort = 40001
	hosts.hosts = []Host{{"a.test", []string{"1.2.3.4", "2606:4700::1111", "5.6.7.8", "169.254.169.254", "10.1.2.3", "172.18.0.9", "198.51.100.9", "10.9.8.7"}},
		{"b.test", []string{"1.2.3.4", "8.8.4.4", "203.0.113.5"}}}
	st.own = []string{"203.0.113.5", "198.51.100.0/24"}
	taken := "-A CYFR_GUARD_SPLICED -s 10.213.0.14/32 -d 10.213.0.13/32 -i sp3 -p tcp -m tcp --dport 40001 -j CYFR_GUARD_P3\n"
	sending := ":CYFR_GUARD_T3 - [0:0]\n-A CYFR_GUARD_T3 -d 1.2.3.4/32 -p tcp -j DNAT --to-destination 10.213.0.13:40001\n" +
		"-A CYFR_GUARD_T3 -d 5.6.7.8/32 -p tcp -j DNAT --to-destination 10.213.0.13:40001\n" +
		"-A CYFR_GUARD_T3 -d 8.8.4.4/32 -p tcp -j DNAT --to-destination 10.213.0.13:40001\n"
	sent := func(chain string) string {
		return "*nat\n" + chain + "-A CYFR_GUARD_TLS -s 10.213.0.14/32 -i sp3 -j CYFR_GUARD_T3\nCOMMIT\n"
	}
	unsent := ":CYFR_GUARD_T3 - [0:0]\n"
	role := aRoute(ReachRole)
	role.port = 4101
	privateRole := aRoute(ReachRole)
	privateRole.port, privateRole.private = 4101, true
	for _, c := range []struct {
		name string
		r    *route
		st   static
		want string
	}{
		{"island", aRoute(ReachIsland), st, head + other + refuse + private + "-A CYFR_GUARD_R3 -j CYFR_GUARD_P3\n" + jumps + "COMMIT\n"},
		{"hosts", hosts, st, head + other + refuse + noDNS + private +
			"-A CYFR_GUARD_R3 -j REJECT --reject-with icmp-admin-prohibited\n" + jumps + taken + "COMMIT\n" + sent(sending)},
		{"role", role, st, head + roleReply + other + refuse + private + "-A CYFR_GUARD_R3 -j CYFR_GUARD_P3\n" + jumps + roleIn + "COMMIT\n" + forward},
		{"private role", privateRole, st, head + roleReply + other +
			"-A CYFR_GUARD_R3 -j CYFR_GUARD_REFUSE\n-A CYFR_GUARD_R3 -d 10.213.0.0/16 -j REJECT --reject-with icmp-admin-prohibited\n" +
			"-A CYFR_GUARD_R3 -j CYFR_GUARD_P3\n" + jumps + roleIn + "COMMIT\n" + forward},
	} {
		if got := routeRules(c.r, c.st); got != c.want {
			t.Errorf("%s's route:\n%s\nwant:\n%s", c.name, got, c.want)
		}
	}

	// A machine's route is a space's of its reach; with no live session it
	// reaches nothing past the guard, not even a target the deployment
	// names, its listener standing and sent nothing, and a change replaces
	// its route chain and what is sent to its listener alone, declaring each
	// first so its commit flushes the old lines.
	none := aRoute(ReachNone)
	none.machine, none.uid, none.listenPort = true, 30201, 40001
	refuseAll := "-A CYFR_GUARD_R3 -j CYFR_GUARD_REFUSE\n-A CYFR_GUARD_R3 -j REJECT --reject-with icmp-admin-prohibited\n"
	// A machine's route drops, before routing, what its guest sends from
	// any address but its own.
	sources := "*raw\n-A PREROUTING ! -s 10.213.0.14/32 -i sp3 -j DROP\nCOMMIT\n"
	if got, want := routeRules(none, st), head+other+refuseAll+jumps+taken+"COMMIT\n"+sources+sent(unsent); got != want {
		t.Errorf("a machine's route with no session:\n%s\nwant:\n%s", got, want)
	}
	if got, want := changeRules(none, st), "*nat\n"+unsent+"COMMIT\n*filter\n:CYFR_GUARD_R3 - [0:0]\n-A CYFR_GUARD_R3 ! -s 10.213.0.14/32 -j DROP\n"+other+refuseAll+"COMMIT\n"; got != want {
		t.Errorf("a change to none:\n%s\nwant:\n%s", got, want)
	}
	machineHosts := *hosts
	machineHosts.machine, machineHosts.uid = true, 30201
	// What a machine's route passed unread, under a reach of island, is reset.
	unread := "-A CYFR_GUARD_R3 -p tcp -m conntrack --ctstate ESTABLISHED -j REJECT --reject-with tcp-reset\n"
	unreadDNS := "-A CYFR_GUARD_R3 -p tcp --dport 53 -m conntrack --ctstate ESTABLISHED -j REJECT --reject-with tcp-reset\n"
	last := "-A CYFR_GUARD_R3 -j REJECT --reject-with icmp-admin-prohibited\n"
	if got, want := routeRules(&machineHosts, st), head+other+refuse+unreadDNS+noDNS+private+unread+last+jumps+taken+"COMMIT\n"+sources+sent(sending); got != want {
		t.Errorf("a machine's hosts route is not a space's, its unread connections' reset and its sources' line:\n%s\nwant:\n%s", got, want)
	}
	if got, want := changeRules(&machineHosts, st), "*nat\n"+sending+"COMMIT\n*filter\n:CYFR_GUARD_R3 - [0:0]\n-A CYFR_GUARD_R3 ! -s 10.213.0.14/32 -j DROP\n"+other+refuse+unreadDNS+noDNS+private+unread+last+"COMMIT\n"; got != want {
		t.Errorf("a change to hosts:\n%s\nwant:\n%s", got, want)
	}
}

// A route's record is what the kernel lists of its chains and of its jumps,
// and its removal deletes each of those jumps, the forwarding first, then
// empties and deletes its chains; a chain the kernel does not hold is not
// named, so a route already gone is removed.
func TestARoutesRecordAndRemovalAreItsOwnLinesAlone(t *testing.T) {
	k := installed{
		r:   "-N CYFR_GUARD_R3\n-A CYFR_GUARD_R3 ! -s 10.213.0.14/32 -j DROP\n",
		p:   "-N CYFR_GUARD_P3\n-A CYFR_GUARD_P3 -j ACCEPT\n",
		out: "-N CYFR_GUARD_ROUTES\n-A CYFR_GUARD_ROUTES -i sp3 -j CYFR_GUARD_R3\n-A CYFR_GUARD_ROUTES -i sp31 -j CYFR_GUARD_R31\n",
		in: "-N CYFR_GUARD_REPLIES\n-A CYFR_GUARD_REPLIES -o sp31 -m connmark --mark 9 -j ACCEPT\n" +
			"-A CYFR_GUARD_REPLIES -o sp3 -m connmark --mark 7 -j ACCEPT\n",
		roles: "-N CYFR_GUARD_ROLES\n-A CYFR_GUARD_ROLES -p tcp -m tcp --dport 4101 -m comment --comment sp3 -j DNAT --to-destination 10.213.0.14:4101\n" +
			"-A CYFR_GUARD_ROLES -p tcp -m tcp --dport 4100 -m comment --comment sp31 -j DNAT --to-destination 10.213.0.126:4100\n",
	}
	wantText := k.r + k.p + "-A CYFR_GUARD_ROUTES -i sp3 -j CYFR_GUARD_R3\n-A CYFR_GUARD_REPLIES -o sp3 -m connmark --mark 7 -j ACCEPT\n" +
		"-A CYFR_GUARD_ROLES -p tcp -m tcp --dport 4101 -m comment --comment sp3 -j DNAT --to-destination 10.213.0.14:4101\n"
	if got := routeText("sp3", k); got != wantText {
		t.Errorf("the record:\n%s\nwant:\n%s", got, wantText)
	}
	wantRemoval := "*nat\n-D CYFR_GUARD_ROLES -p tcp -m tcp --dport 4101 -m comment --comment sp3 -j DNAT --to-destination 10.213.0.14:4101\nCOMMIT\n" +
		"*filter\n-D CYFR_GUARD_ROUTES -i sp3 -j CYFR_GUARD_R3\n-D CYFR_GUARD_REPLIES -o sp3 -m connmark --mark 7 -j ACCEPT\n" +
		"-F CYFR_GUARD_R3\n-F CYFR_GUARD_P3\n-X CYFR_GUARD_R3\n-X CYFR_GUARD_P3\nCOMMIT\n"
	if got := removal("sp3", k); got != wantRemoval {
		t.Errorf("the removal:\n%s\nwant:\n%s", got, wantRemoval)
	}
	gone := installed{out: k.out, in: k.in, roles: k.roles}
	if got, want := removal("sp4", gone), "*nat\nCOMMIT\n*filter\nCOMMIT\n"; got != want {
		t.Errorf("the removal of a route gone:\n%s", got)
	}
	k.p = ""
	if got := removal("sp3", k); strings.Contains(got, "CYFR_GUARD_P3") {
		t.Errorf("the removal names a chain the kernel does not hold:\n%s", got)
	}
	k.p = "-N CYFR_GUARD_P3\n"
	k.listen = "-N CYFR_GUARD_T3\n-A CYFR_GUARD_T3 -d 1.2.3.4/32 -p tcp -j DNAT --to-destination 10.213.0.13:40001\n"
	k.spliced = "-N CYFR_GUARD_SPLICED\n-A CYFR_GUARD_SPLICED -s 10.213.0.126/32 -d 10.213.0.125/32 -i sp31 -p tcp -m tcp --dport 40001 -j CYFR_GUARD_P31\n" +
		"-A CYFR_GUARD_SPLICED -s 10.213.0.14/32 -d 10.213.0.13/32 -i sp3 -p tcp -m tcp --dport 40001 -j CYFR_GUARD_P3\n"
	k.tls = "-N CYFR_GUARD_TLS\n-A CYFR_GUARD_TLS -s 10.213.0.14/32 -i sp3 -j CYFR_GUARD_T3\n-A CYFR_GUARD_TLS -s 10.213.0.126/32 -i sp31 -j CYFR_GUARD_T31\n"
	k.roles = "-N CYFR_GUARD_ROLES\n"
	if got, want := routeText("sp3", k), k.r+k.p+k.listen+"-A CYFR_GUARD_ROUTES -i sp3 -j CYFR_GUARD_R3\n-A CYFR_GUARD_REPLIES -o sp3 -m connmark --mark 7 -j ACCEPT\n"+
		"-A CYFR_GUARD_SPLICED -s 10.213.0.14/32 -d 10.213.0.13/32 -i sp3 -p tcp -m tcp --dport 40001 -j CYFR_GUARD_P3\n"+
		"-A CYFR_GUARD_TLS -s 10.213.0.14/32 -i sp3 -j CYFR_GUARD_T3\n"; got != want {
		t.Errorf("a listening route's record:\n%s\nwant:\n%s", got, want)
	}
	if got, want := removal("sp3", k), "*nat\n-D CYFR_GUARD_TLS -s 10.213.0.14/32 -i sp3 -j CYFR_GUARD_T3\n-F CYFR_GUARD_T3\n-X CYFR_GUARD_T3\nCOMMIT\n"+
		"*filter\n-D CYFR_GUARD_ROUTES -i sp3 -j CYFR_GUARD_R3\n-D CYFR_GUARD_REPLIES -o sp3 -m connmark --mark 7 -j ACCEPT\n"+
		"-D CYFR_GUARD_SPLICED -s 10.213.0.14/32 -d 10.213.0.13/32 -i sp3 -p tcp -m tcp --dport 40001 -j CYFR_GUARD_P3\n"+
		"-F CYFR_GUARD_R3\n-F CYFR_GUARD_P3\n-X CYFR_GUARD_R3\n-X CYFR_GUARD_P3\nCOMMIT\n"; got != want {
		t.Errorf("a listening route's removal:\n%s\nwant:\n%s", got, want)
	}
	// Each chain and each jump alone tells of its route.
	for _, c := range []struct{ filter, nat, chains, jumps string }{
		{k.r, "", "[sp3]", "[]"}, {k.p, "", "[sp3]", "[]"}, {"", k.listen, "[sp3]", "[]"},
		{k.spliced, "", "[]", "[sp3 sp31]"}, {"", k.tls, "[]", "[sp3 sp31]"},
	} {
		if chains, jumps := routesListed(c.filter, c.nat); fmt.Sprint(chains) != c.chains || fmt.Sprint(jumps) != c.jumps {
			t.Errorf("of %q the routes listed are %v, jumped to %v", c.filter+c.nat, chains, jumps)
		}
	}
	if chains, jumps := routesListed("", "", "-P PREROUTING ACCEPT\n-A PREROUTING ! -s 10.213.0.38/32 -i sp9 -j DROP\n"); chains != nil || fmt.Sprint(jumps) != "[sp9]" {
		t.Errorf("a machine's source's line tells of %v and %v", chains, jumps)
	}
	chains, jumps := routesListed(k.r+k.out+k.in, k.roles)
	if !reflect.DeepEqual(chains, []string{"sp3"}) || !reflect.DeepEqual(jumps, []string{"sp3", "sp31"}) {
		t.Errorf("the routes listed %q, jumped to %q", chains, jumps)
	}

	// A machine's route's line in the raw table is its own as well: in its
	// record, and removed first, and another machine's stays.
	machine := installed{r: "-N CYFR_GUARD_R3\n", p: "-N CYFR_GUARD_P3\n", out: "-N CYFR_GUARD_ROUTES\n", in: "-N CYFR_GUARD_REPLIES\n",
		roles: "-N CYFR_GUARD_ROLES\n",
		raw:   "-P PREROUTING ACCEPT\n-A PREROUTING ! -s 10.213.0.14/32 -i sp3 -j DROP\n-A PREROUTING ! -s 10.213.0.126/32 -i sp31 -j DROP\n"}
	if got, want := routeText("sp3", machine), machine.r+machine.p+"-A PREROUTING ! -s 10.213.0.14/32 -i sp3 -j DROP\n"; got != want {
		t.Errorf("a machine's record:\n%s\nwant:\n%s", got, want)
	}
	if got, want := removal("sp3", machine), "*raw\n-D PREROUTING ! -s 10.213.0.14/32 -i sp3 -j DROP\nCOMMIT\n*nat\nCOMMIT\n*filter\n"+
		"-F CYFR_GUARD_R3\n-F CYFR_GUARD_P3\n-X CYFR_GUARD_R3\n-X CYFR_GUARD_P3\nCOMMIT\n"; got != want {
		t.Errorf("a machine's removal:\n%s\nwant:\n%s", got, want)
	}
}

// The digest is of the static rules: comments, the policies' counters,
// other nat rules than the guard's own and every route's lines leave it as
// it is, and any other change moves it.
func TestTheDigestIsOfTheStaticRulesAlone(t *testing.T) {
	v4 := "# Generated by iptables-save v1.8.11 on Fri Nov 27 10:00:00 2026\n*filter\n:INPUT ACCEPT [0:0]\n:FORWARD ACCEPT [0:0]\n" +
		":CYFR_GUARD - [0:0]\n:CYFR_GUARD_ROUTES - [0:0]\n-A FORWARD -i sp+ -j CYFR_GUARD_ROUTES\nCOMMIT\n# Completed on Fri Nov 27 10:00:00 2026\n"
	v6 := "*filter\n:OUTPUT ACCEPT [0:0]\n-A OUTPUT -j CYFR_GUARD\nCOMMIT\n"
	nat := "*nat\n:DOCKER_OUTPUT - [0:0]\n:CYFR_GUARD_ROLES - [0:0]\n:CYFR_GUARD_TLS - [0:0]\n-A PREROUTING -i sp+ -p tcp -m tcp --dport 443 -j CYFR_GUARD_TLS\n-A OUTPUT -d 127.0.0.11/32 -j DOCKER_OUTPUT\n-A OUTPUT -d 172.18.0.3/32 -p tcp -j CYFR_GUARD_ROLES\nCOMMIT\n"
	base := digest(v4, v6, nat)
	if len(base) != 64 {
		t.Fatalf("the digest %q", base)
	}
	same := map[string][3]string{
		"other timestamps and counters": {strings.ReplaceAll(strings.ReplaceAll(v4, "10:00:00", "11:11:11"), "INPUT ACCEPT [0:0]", "INPUT ACCEPT [12:3400]"), v6, nat},
		"a route's chain and jumps": {strings.Replace(v4, "COMMIT", ":CYFR_GUARD_R3 - [0:0]\n:CYFR_GUARD_P3 - [0:0]\n-A CYFR_GUARD_R3 -j CYFR_GUARD_P3\n"+
			"-A CYFR_GUARD_ROUTES -i sp3 -j CYFR_GUARD_R3\n-A CYFR_GUARD_REPLIES -o sp3 -j ACCEPT\nCOMMIT", 1), v6,
			strings.Replace(nat, "COMMIT", "-A CYFR_GUARD_ROLES -p tcp -m tcp --dport 4101 -m comment --comment sp3 -j DNAT --to-destination 10.213.0.14:4101\nCOMMIT", 1)},
		"a route's listener's": {strings.Replace(v4, "COMMIT", "-A CYFR_GUARD_SPLICED -s 10.213.0.14/32 -d 10.213.0.13/32 -i sp3 -p tcp -m tcp --dport 40001 -j CYFR_GUARD_P3\nCOMMIT", 1), v6,
			strings.Replace(nat, "COMMIT", ":CYFR_GUARD_T3 - [0:0]\n-A CYFR_GUARD_T3 -d 1.2.3.4/32 -p tcp -j DNAT --to-destination 10.213.0.13:40001\n"+
				"-A CYFR_GUARD_TLS -s 10.213.0.14/32 -i sp3 -j CYFR_GUARD_T3\nCOMMIT", 1)},
		"Docker's own nat rules": {v4, v6, strings.Replace(nat, "COMMIT", "-A DOCKER_OUTPUT -p udp -j DNAT --to-destination 127.0.0.11:53\nCOMMIT", 1)},
	}
	for name, s := range same {
		if digest(s[0], s[1], s[2]) != base {
			t.Errorf("%s move the digest", name)
		}
	}
	insert := func(text, line string) string { return strings.Replace(text, "COMMIT", line+"\nCOMMIT", 1) }
	moved := map[string][3]string{
		// A line of the routes' own jump chains that is no route's.
		"every space sent past the listeners":     {v4, v6, insert(nat, "-A CYFR_GUARD_TLS -j RETURN")},
		"every space sent elsewhere":              {v4, v6, insert(nat, "-A CYFR_GUARD_TLS -i sp+ -p tcp -j DNAT --to-destination 198.51.100.9:443")},
		"a route's line that says no route's":     {v4, v6, insert(nat, `-A CYFR_GUARD_TLS -m comment --comment "x-i sp3 y" -j RETURN`)},
		"anything taken into the namespace":       {insert(v4, "-A CYFR_GUARD_SPLICED -j ACCEPT"), v6, nat},
		"anything of any space taken":             {insert(v4, "-A CYFR_GUARD_SPLICED -i sp+ -p tcp -j ACCEPT"), v6, nat},
		"every space's packets passed":            {insert(v4, "-A CYFR_GUARD_ROUTES -j ACCEPT"), v6, nat},
		"every packet into a space passed":        {insert(v4, "-A CYFR_GUARD_REPLIES -j ACCEPT"), v6, nat},
		"a role's port forwarded for no route":    {v4, v6, insert(nat, "-A CYFR_GUARD_ROLES -p tcp -j DNAT --to-destination 10.213.0.14:22")},
		"a nat rule outside the guard's chains":   {v4, v6, insert(nat, "-A PREROUTING -i sp+ -j ACCEPT")},
		"a nat rule that only speaks of Docker's": {v4, v6, insert(nat, "-A PREROUTING -m comment --comment DOCKER_OUTPUT -j ACCEPT")},
		"a static rule removed":                   {strings.Replace(v4, "-A FORWARD -i sp+ -j CYFR_GUARD_ROUTES\n", "", 1), v6, nat},
		"an IPv6 rule removed":                    {v4, strings.Replace(v6, "-A OUTPUT -j CYFR_GUARD\n", "", 1), nat},
		"a nat jump removed":                      {v4, v6, strings.Replace(nat, "-A OUTPUT -d 172.18.0.3/32 -p tcp -j CYFR_GUARD_ROLES\n", "", 1)},
		"the jump to the listeners removed":       {v4, v6, strings.Replace(nat, "-A PREROUTING -i sp+ -p tcp -m tcp --dport 443 -j CYFR_GUARD_TLS\n", "", 1)},
		"a policy changed":                        {strings.Replace(v4, ":FORWARD ACCEPT", ":FORWARD DROP", 1), v6, nat},
	}
	for name, s := range moved {
		if digest(s[0], s[1], s[2]) == base {
			t.Errorf("%s leaves the digest", name)
		}
	}
	// A machine's route's raw-table line, as iptables lists it back, is the
	// route's, and leaves the digest as it is; any other raw line moves it.
	raw := func(lines string) string { return v4 + "*raw\n:PREROUTING ACCEPT [0:0]\n" + lines + "COMMIT\n" }
	if digest(raw("-A PREROUTING ! -s 10.213.0.14/32 -i sp3 -j DROP\n"), v6, nat) != digest(raw(""), v6, nat) {
		t.Error("a machine's source line moves the digest")
	}
	if digest(raw("-A PREROUTING -i sp3 -j DROP\n"), v6, nat) == digest(raw(""), v6, nat) {
		t.Error("another raw line leaves the digest")
	}
}

// The namespace's own processes reach the DNS servers Docker asks from it, a
// private one and a metadata one too, at port 53 alone and before the rules that
// would refuse them; a guard given a resolver, a person's VM's given the host's
// guard at a link-local address, that one address and port in their place. What
// refuses every address of a home comes before either, and what refuses the
// island's before Docker's servers, so a server at one of those is not reached;
// the given one is reached though its own route makes it one of the island's.
// A space is refused what it was.
func TestTheResolversAreTheOnlyOwnDestinationsPastTheRefusals(t *testing.T) {
	log, _ := logged()
	island := func() island {
		isl := anIsland()
		isl.subnets = append(isl.subnets, "169.254.0.53/32")
		return isl
	}
	plain, err := staticRules(log, island())
	if err != nil {
		t.Fatal(err)
	}
	home := []string{"172.16.230.2/32", "172.18.0.2/32"}
	servers := dockerServers("nameserver 127.0.0.11\n# ExtServers: [192.168.1.1 168.63.129.16 fd12::53 172.16.230.2 host(10.0.0.2)]\n")
	passes := func(tool, address, port string) []string {
		return []string{tool + " -A CYFR_GUARD -d " + address + " -p udp --dport " + port + " -j ACCEPT", tool + " -A CYFR_GUARD -d " + address + " -p tcp --dport " + port + " -j ACCEPT"}
	}
	for name, c := range map[string]struct {
		resolver string
		refused  []string
		want     []string
	}{
		"Docker's servers": {"", cat(home, []string{"172.18.0.0/16", "192.168.5.0/24", "169.254.0.53/32", "fd00:0000:0000:0000:0000:0000:0000:0000/64"}),
			cat(passes("iptables", "192.168.1.1/32", "53"), passes("iptables", "168.63.129.16/32", "53"),
				passes("ip6tables", "fd12::53/128", "53"), passes("iptables", "172.16.230.2/32", "53"))},
		"a given resolver": {"169.254.0.53:53", home, passes("iptables", "169.254.0.53/32", "53")},
	} {
		isl := island()
		isl.servers, isl.resolver = servers, c.resolver
		with, err := staticRules(log, isl)
		if err != nil {
			t.Fatal(err)
		}
		lines := commands(with.rules)
		first := slices.IndexFunc(lines, func(l string) bool { return strings.Contains(l, " CYFR_GUARD -d ") })
		at := first + len(c.refused)
		if want := cat(rejects("CYFR_GUARD", c.refused), c.want); at+len(c.want) > len(lines) || !slices.Equal(lines[first:at+len(c.want)], want) {
			t.Fatalf("%s: the namespace's own processes are held to\n%s\nwant first\n%s", name, strings.Join(lines[first:], "\n"), strings.Join(want, "\n"))
		}
		if rest := slices.Delete(slices.Clone(lines), at, at+len(c.want)); !slices.Equal(rest, commands(plain.rules)) {
			t.Errorf("%s changed more than those rules:\n%s", name, strings.Join(lines, "\n"))
		}
	}
}

// No space takes the address of a DNS server Docker asks from the guard's
// namespace, or of a resolver the guard was given: the routes take another
// range, and what the spaces are refused stays as it was.
func TestTheRoutesTakeNoResolversAddress(t *testing.T) {
	for name, set := range map[string]func(*island){
		"Docker's server":  func(isl *island) { isl.servers = dockerServers("# ExtServers: [10.213.0.2]\n") },
		"a given resolver": func(isl *island) { isl.resolver = "10.213.7.7:53" },
	} {
		log, _ := logged()
		plain, err := staticRules(log, anIsland())
		if err != nil {
			t.Fatal(err)
		}
		isl := anIsland()
		set(&isl)
		with, err := staticRules(log, isl)
		if err != nil || plain.rng != "10.213.0.0/16" || with.rng != "10.214.0.0/16" {
			t.Fatalf("%s: the routes take %s, and %s beside it (%v)", name, plain.rng, with.rng, err)
		}
		spaces := func(rules []rule) (out []string) {
			for _, l := range commands(rules) {
				if strings.Contains(l, "CYFR_GUARD_REFUSE") || strings.Contains(l, "CYFR_GUARD_PRIVATE") {
					out = append(out, l)
				}
			}
			return out
		}
		if !slices.Equal(spaces(with.rules), spaces(plain.rules)) || !slices.Equal(with.targets, plain.targets) {
			t.Errorf("%s changed what the spaces are refused", name)
		}
	}
}

// Docker lists beside its own resolver which servers it asks and from where.
func TestTheServersDockerAsksFromHereAreTheOnesItLists(t *testing.T) {
	for text, want := range map[string]string{
		"# ExtServers: [host(127.0.0.53)]\n":                    "[]",
		"# ExtServers: [host(192.168.10.1)]\n":                  "[]",
		"# ExtServers: [192.168.10.1]\n":                        "[192.168.10.1:53]",
		"# ExtServers: [192.168.10.1 host(10.0.0.2) 1.1.1.1]\n": "[192.168.10.1:53 1.1.1.1:53]",
		"# ExtServers: [fe80::1%2 fd00::53 127.0.0.53 name]\n":  "[[fd00::53]:53]",
		"nameserver 192.168.10.1\n# Overrides: [nameservers]\n": "[]",
		"": "[]",
	} {
		if got := fmt.Sprint(dockerServers(text)); got != want {
			t.Errorf("%q lists %s, want %s", text, got, want)
		}
	}
}
