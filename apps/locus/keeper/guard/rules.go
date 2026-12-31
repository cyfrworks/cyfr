// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package guard

// The guard's rules. docker-compose.yml runs one guard, locus-guard, from
// the Locus image as `cyfr-locus guard-control`, holding NET_ADMIN and no
// other capability, in a namespace whose net.ipv4.ip_forward is 1 and
// net.ipv4.icmp_ratelimit 0 (compose's sysctls; the guard refuses to start
// otherwise). The island's service shares this container's network
// namespace (`network_mode: service:`), and starts only once this container
// is healthy: healthy means the ready file is present, the static rules it
// records are still installed and every route the guard holds is too, and
// the ready file is written only once every rule is in and the control
// listens. A rule that cannot be installed ends the guard with an error
// naming it, before the ready file exists, so the island never starts
// behind a guard that holds fewer rules than these.
//
// Every build, every program's session and every role's service process
// runs in a space of its own, with its own network namespace, which the
// keeper makes; nothing of a space reaches this namespace's loopback, the
// island's service or another space. A routed space's one way out is its
// route: a veth pair whose guard's end is sp<slot> here, a /30 of the route
// range, and the route's own chains, installed as it is admitted and
// removed as it is withdrawn. The route range is the first IPv4 /16 of
// 10.0.0.0/8, from 10.213.0.0/16 on, that overlaps none of this
// namespace's routes and none of the private hosts' and resolvers' addresses; with none
// free the guard ends naming every overlap.
//
// A space's packet leaving through its route is judged, every packet of it,
// by its route's chain (CYFR_GUARD_R<slot>), in this order:
//  1. its source must be the route's inner address, else it is dropped;
//  2. another space, through another sp interface, is refused;
//  3. every metadata address (metadataV4: link-local, the clouds' metadata
//     endpoints), the control plane (cyfr's fixed address on each network it
//     is on, CYFR_GUARD_CONTROL_PLANE) and every subnet of this
//     namespace's own interfaces (cyfr's island address, the island's
//     gateway and the island itself) are refused (CYFR_GUARD_REFUSE);
//  4. the addresses the private hosts CYFR_PRIVATE_EGRESS_TARGETS names
//     resolve to, the deployment's own registries and MCP servers, pass; a
//     name that does not resolve when the guard starts is logged and opens
//     nothing, and the guard resolves again when it restarts;
//  5. every other private address (privateV4: loopback, RFC 1918, CGNAT,
//     the reserved and multicast ranges) is refused (CYFR_GUARD_PRIVATE);
//  6. a route of reach `island` or `role` passes everything else, the
//     public Internet; a route of reach `hosts` refuses everything else.
//
// A route of reach `hosts` reaches its hosts through the guard itself, which
// holds each connection to the host it asks for by name (splice_linux.go): a
// connection to TCP port 443 of an address its keeper admitted for one of its
// hosts is sent, before the route's chain would judge it, to the route's own
// listener on the guard's end of its pair (DNAT, by CYFR_GUARD_TLS and the
// route's chain CYFR_GUARD_T<slot> in the nat table), and the filter takes
// from the route, into this namespace, only what was sent there so
// (CYFR_GUARD_SPLICED). An address rules 3 to 5 judge is never one of them:
// it is judged by the route's chain as any other. So no packet of such a
// route leaves for a public address but the guard's own, on a connection
// whose name the guard has read: any other port, UDP and an address of no
// host's are refused by rule 6, and what is not TLS is reset by the guard. A
// machine's route has its listener and its chain in the nat table under every
// reach, the chain empty under any but `hosts`, so a change of its reach
// leaves the connections it still allows. One that was passed unread, under
// a reach of `island`, is reset once the reach is `hosts`.
//
// A route of reach `role` that is `private` (the role whose container sat
// on a network of its own) is judged instead, after rules 1 and 2:
//  3. what rule 3 above refuses stays refused, and so does the route range
//     (every other space);
//  4. everything else passes: every other private address and the public
//     Internet.
//
// No route opens a connection to cyfr: what a role has to say to it goes as
// replies of the connection cyfr made.
// What passes leaves masqueraded as this namespace's own address, and a
// connection it opens takes the route's mark as it is made, and never
// after: CONNMARK sets it only on a connection that carries no mark yet
// (through CYFR_GUARD_P<slot>; a route's mark is its own identity, a number
// the guard never gives twice in its life), so no route overwrites
// another's, an unreplied entry's included. A packet into a space passes
// only as a reply of a connection carrying its own route's mark, and a
// withdrawn route leaves no connection in the kernel's table (the control
// removes them as it removes the pair), so a later route that took its
// address inherits nothing of it. IPv6 has no route: a space holds no
// IPv6 address and sends none, and what IPv6 arrives from a route, which
// only a machine's guest can write, is dropped before routing, unanswered.
// Any packet a space sends to this namespace itself is refused, but for a
// connection sent to its route's listener. A refusal answers the sender at
// once with an administratively-prohibited ICMP, which it sees as
// EHOSTUNREACH, never a timeout: the namespace's ICMP rate limit is off, so
// every refusal is answered. A machine's route drops
// a packet of any source but its guest's own address the same way
// (routeRules), so no refusal or error of the kernel's is ever sent to an
// address the guest named.
//
// A route of reach `role` is a role's service process, listening on its
// port in its space, and is the one route anything enters by: a new TCP
// connection to one of this namespace's own island addresses (the
// addresses of its interfaces on the island's subnets, logged as the guard
// starts) at the role's port, arriving from the island's network or made
// by this namespace's own processes (a health probe), is forwarded to the
// space's address at that port (DNAT, by CYFR_GUARD_ROLES in the nat
// table). It enters as the route's own: it takes the route's mark as it is
// forwarded, its packets into the space pass only to that port of the
// route's address, and the space's replies pass as replies of a forwarded
// connection carrying the route's mark. The filter judges a connection
// this namespace's own processes make by the device it was routed to
// before it was forwarded, the loopback: for those, the forwarding is the
// one way in. One route holds a port at a time (the control refuses a
// second), and the forwarding goes with the route.
//
// The namespace's own processes (the island's service, its keeper, this
// guard) are held as before (CYFR_GUARD, in OUTPUT): a packet of a tracked
// connection passes, and a new one is refused the control plane and the
// island's subnets, then the metadata, and every private address but the
// namespace's loopback and the private hosts. Its resolvers alone pass before
// the metadata and what follows it, and never one of the control plane's
// addresses: port 53 of each server that Docker asks from here, unless it is at
// one of the island's, or, in their place, the one that CYFR_GUARD_RESOLVER
// names, at the port named there, on whatever subnet. What it sends into a
// space is refused, the ICMP that answers a space's refused packet, the reset
// of a connection its route no longer passes and the answers of its route's
// listener, both on a connection carrying that route's mark, and a connection
// forwarded to a role apart. The guard's connections to the hosts of a route
// are its own processes', and held to the same.
//
// The rules reach the kernel through iptables, as one command for each
// static rule and one iptables-restore --noflush for each route's change;
// iptables-save reads them back for the health check (guard_linux.go).

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"net/netip"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/cyfr/locus/keeper/internal/logx"
)

// The guard's chains.
const (
	chainOwn     = "CYFR_GUARD"
	chainRefuse  = "CYFR_GUARD_REFUSE"
	chainPrivate = "CYFR_GUARD_PRIVATE"
	chainOut     = "CYFR_GUARD_ROUTES"
	chainIn      = "CYFR_GUARD_REPLIES"
	chainRoute   = "CYFR_GUARD_R"
	chainPass    = "CYFR_GUARD_P"
	chainRoles   = "CYFR_GUARD_ROLES"
	// chainTLS (nat) holds each listening route's jump to its chainListen,
	// which sends its hosts' addresses to its listener, and chainSpliced
	// what the filter then takes of it.
	chainTLS     = "CYFR_GUARD_TLS"
	chainListen  = "CYFR_GUARD_T"
	chainSpliced = "CYFR_GUARD_SPLICED"
)

const (
	reject4 = "icmp-admin-prohibited"
	reject6 = "icmp6-adm-prohibited"
)

// resolverPort is a DNS server's port, and the one port of a metadata address
// that may be a resolver.
const resolverPort = 53

// dockerServers are the DNS servers that Docker's resolver asks from this
// namespace, as Docker lists them in the resolv.conf it writes for it: those the
// operator set as Docker's own `dns`, in any of a network's private addresses or,
// as Azure's is, at a metadata one. A server that the host's own resolv.conf
// names is asked from the host's namespace, and listed as `host(…)`. An address
// with a zone is of a link that this namespace does not have.
func dockerServers(resolvConf string) []netip.AddrPort {
	var servers []netip.AddrPort
	for line := range strings.Lines(resolvConf) {
		listed, is := strings.CutPrefix(strings.TrimSpace(line), "# ExtServers: [")
		if !is {
			continue
		}
		for _, server := range strings.Fields(strings.TrimSuffix(listed, "]")) {
			if addr, err := netip.ParseAddr(server); err == nil && addr.Zone() == "" && !addr.IsLoopback() {
				servers = append(servers, netip.AddrPortFrom(addr.Unmap(), resolverPort))
			}
		}
	}
	return servers
}

// rule is one static rule: the family's tool and its arguments.
type rule struct {
	family int
	args   []string
}

// tool is the family's iptables command.
func (r rule) tool() string {
	if r.family == 6 {
		return "ip6tables"
	}
	return "iptables"
}

// String is the rule as one command, as an error names it.
func (r rule) String() string { return r.tool() + " " + strings.Join(r.args, " ") }

// island is what the guard reads of its namespace as it starts.
type island struct {
	// controlPlane is CYFR_GUARD_CONTROL_PLANE's value.
	controlPlane string
	// targets are the private hosts' addresses and CIDRs, in the order
	// CYFR_PRIVATE_EGRESS_TARGETS names them, each name's addresses as it
	// resolved.
	targets []string
	// routes are the IPv4 destinations of the namespace's routes, the
	// default route and the routes' own pairs apart; subnets the on-link
	// ones of them, of interfaces other than the loopback (v4Routes).
	routes  []string
	subnets []string
	// v6Subnets are the IPv6 subnets of the namespace's interfaces
	// (v6Subnets).
	v6Subnets []string
	// local are the namespace's local IPv4 addresses (localAddresses).
	local []string
	// servers are the DNS servers Docker asks from the namespace
	// (dockerServers).
	servers []netip.AddrPort
	// resolver is CYFR_GUARD_RESOLVER's value, "" where it is unset and the
	// resolver is Docker's on the namespace's loopback.
	resolver string
}

// static is what the guard installs as it starts, and what each route's
// rules take of it.
type static struct {
	rules []rule
	// rng is the route range; targets every private host's address and
	// CIDR, both families.
	rng     string
	targets []string
	// own are the control plane's addresses, the namespace's subnets and its
	// local addresses, which no connection is spliced to.
	own []string
}

// splices is whether a connection to addr, an address of a host of a route
// of reach hosts, is the guard's to splice: a public IPv4 address, none of
// those the route's chain refuses every space or passes as a private host's.
func (st static) splices(addr string) bool {
	return family(addr) == 4 && len(within([]string{addr}, slices.Concat(metadataV4, privateV4, st.own, st.targets))) == 0
}

// spliced are the addresses r's connections are spliced to, each once, in
// the order its hosts name them.
func (st static) spliced(r *route) []string {
	var out []string
	if r.reach != ReachHosts {
		return nil
	}
	for _, h := range r.hosts {
		for _, a := range h.Addresses {
			if st.splices(a) && !slices.Contains(out, a) {
				out = append(out, a)
			}
		}
	}
	return out
}

// staticRules are the rules the guard installs on isl, in their order, or
// the refusal of the guard's start, logged. It logs what it reads of the
// island as it goes.
func staticRules(log *logx.Logger, isl island) (static, error) {
	refuse := func(format string, args ...any) (static, error) {
		err := fmt.Errorf(format, args...)
		log.Error("%v", err)
		return static{}, err
	}
	planes, err := controlPlanes(isl.controlPlane)
	if err != nil {
		return refuse("%v", err)
	}
	// The resolvers of the namespace's own processes: the DNS servers Docker
	// asks from here or, in their place, the one it was given, a person's VM's
	// guard's the host's guard on a link-local address.
	servers, given := isl.servers, []netip.AddrPort(nil)
	if isl.resolver != "" {
		servers, given = nil, []netip.AddrPort{netip.MustParseAddrPort(isl.resolver)}
	}
	// No space takes an address that something else is reached at.
	taken := slices.Clone(isl.routes)
	for _, t := range isl.targets {
		if family(t) == 4 {
			taken = append(taken, t)
		}
	}
	for _, r := range slices.Concat(given, servers) {
		if r.Addr().Is4() {
			taken = append(taken, r.Addr().String())
		}
	}
	rng, err := routeRange(log, taken)
	if err != nil {
		return static{}, err
	}
	log.Info("routes take %s", rng)
	addresses := within(isl.local, isl.subnets)

	var rules []rule
	v4 := func(args ...string) { rules = append(rules, rule{4, args}) }
	v6 := func(args ...string) { rules = append(rules, rule{6, args}) }
	reject := func(chain, cidr string) {
		if family(cidr) == 6 {
			v6("-A", chain, "-d", cidr, "-j", "REJECT", "--reject-with", reject6)
		} else {
			v4("-A", chain, "-d", cidr, "-j", "REJECT", "--reject-with", reject4)
		}
	}

	// The chains of the namespace's own processes and of the spaces.
	v4("-N", chainOwn)
	v6("-N", chainOwn)
	v4("-N", chainRefuse)
	v4("-N", chainPrivate)
	v4("-N", chainOut)
	v4("-N", chainIn)
	v4("-N", chainSpliced)

	// The namespace's own processes: OUTPUT.
	v4("-A", "OUTPUT", "-j", chainOwn)
	v6("-A", "OUTPUT", "-j", chainOwn)
	// Into a space, nothing but the ICMP that answers its refused packets,
	// the reset that ends a connection its route no longer passes and the
	// answers of its route's listener (a connection forwarded to a role is
	// seen here on the loopback).
	v4("-A", chainOwn, "-o", "sp+", "-p", "icmp", "-m", "conntrack", "--ctstate", "RELATED", "-j", "ACCEPT")
	v4("-A", chainOwn, "-o", "sp+", "-p", "tcp", "-m", "conntrack", "--ctstate", "RELATED,DNAT", "--ctdir", "REPLY", "-j", chainIn)
	v4("-A", chainOwn, "-o", "sp+", "-j", "REJECT", "--reject-with", reject4)
	v6("-A", chainOwn, "-o", "sp+", "-j", "REJECT", "--reject-with", reject6)
	v4("-A", chainOwn, "-m", "conntrack", "!", "--ctstate", "NEW", "-j", "ACCEPT")
	v6("-A", chainOwn, "-m", "conntrack", "!", "--ctstate", "NEW", "-j", "ACCEPT")
	// One port of a resolver, which its own processes reach past what follows,
	// the guard asking its routes' names among them.
	pass := func(r netip.AddrPort) {
		log.Info("resolver %s passes this namespace's own processes", r)
		add, host := v4, r.Addr().String()+"/32"
		if r.Addr().Is6() {
			add, host = v6, r.Addr().String()+"/128"
		}
		for _, proto := range []string{"udp", "tcp"} {
			add("-A", chainOwn, "-d", host, "-p", proto, "--dport", strconv.Itoa(int(r.Port())), "-j", "ACCEPT")
		}
	}
	// No resolver is at a home's address, and none of Docker's at one of the
	// island's. The given one may be: a person's VM has a route of its own to
	// the host's guard, which makes that address one of its networks.
	for _, plane := range planes {
		reject(chainOwn, plane+"/32")
	}
	for _, r := range given {
		pass(r)
	}
	for _, subnet := range slices.Concat(isl.subnets, isl.v6Subnets) {
		log.Info("island subnet %s", subnet)
		reject(chainOwn, subnet)
	}
	for _, r := range servers {
		pass(r)
	}
	for _, cidr := range metadataV4 {
		reject(chainOwn, cidr)
	}
	for _, cidr := range metadataV6 {
		reject(chainOwn, cidr)
	}
	v4("-A", chainOwn, "-o", "lo", "-j", "RETURN")
	v6("-A", chainOwn, "-o", "lo", "-j", "RETURN")
	for _, address := range isl.targets {
		if family(address) == 6 {
			v6("-A", chainOwn, "-d", address, "-j", "RETURN")
		} else {
			v4("-A", chainOwn, "-d", address, "-j", "RETURN")
		}
	}
	for _, cidr := range privateV4 {
		reject(chainOwn, cidr)
	}
	for _, cidr := range privateV6 {
		reject(chainOwn, cidr)
	}

	// The spaces: FORWARD, INPUT, the roles' forwarding and the masquerade.
	// A route's chain jumps to the first two for what every space is
	// refused.
	for _, cidr := range metadataV4 {
		reject(chainRefuse, cidr)
	}
	for _, plane := range planes {
		reject(chainRefuse, plane+"/32")
	}
	for _, subnet := range isl.subnets {
		reject(chainRefuse, subnet)
	}
	for _, cidr := range privateV4 {
		reject(chainPrivate, cidr)
	}
	v4("-A", "FORWARD", "-i", "sp+", "-j", chainOut)
	v4("-A", "FORWARD", "-i", "sp+", "-j", "REJECT", "--reject-with", reject4)
	v4("-A", "FORWARD", "-o", "sp+", "-j", chainIn)
	v4("-A", "FORWARD", "-o", "sp+", "-j", "REJECT", "--reject-with", reject4)
	// A role's reply to this namespace's own process: its route's chain
	// judges it.
	v4("-A", "INPUT", "-i", "sp+", "-p", "tcp", "-m", "conntrack", "--ctstate", "DNAT", "--ctdir", "REPLY", "-j", chainOut)
	// A space's connection sent to its route's listener.
	v4("-A", "INPUT", "-i", "sp+", "-p", "tcp", "-m", "conntrack", "--ctstate", "DNAT", "--ctdir", "ORIGINAL", "-j", chainSpliced)
	v4("-A", "INPUT", "-i", "sp+", "-j", "REJECT", "--reject-with", reject4)
	v6("-A", "FORWARD", "-i", "sp+", "-j", "REJECT", "--reject-with", reject6)
	v6("-A", "FORWARD", "-o", "sp+", "-j", "REJECT", "--reject-with", reject6)
	v6("-A", "INPUT", "-i", "sp+", "-j", "REJECT", "--reject-with", reject6)
	v4("-t", "nat", "-N", chainRoles)
	for _, address := range addresses {
		log.Info("island address %s", address)
		v4("-t", "nat", "-A", "PREROUTING", "-d", address+"/32", "!", "-i", "sp+", "-p", "tcp", "-j", chainRoles)
		v4("-t", "nat", "-A", "OUTPUT", "-d", address+"/32", "-p", "tcp", "-j", chainRoles)
	}
	v4("-t", "nat", "-N", chainTLS)
	v4("-t", "nat", "-A", "PREROUTING", "-i", "sp+", "-p", "tcp", "--dport", strconv.Itoa(tlsPort), "-j", chainTLS)
	v4("-t", "nat", "-A", "POSTROUTING", "-s", rng, "!", "-o", "sp+", "-j", "MASQUERADE")
	return static{rules: rules, rng: rng, targets: isl.targets, own: slices.Concat(planes, isl.subnets, isl.local)}, nil
}

// controlPlanes are the addresses CYFR_GUARD_CONTROL_PLANE's value names, or
// the refusal of one the guard cannot hold: read before any private host's
// name is resolved.
func controlPlanes(value string) ([]string, error) {
	if value == "" {
		return nil, errors.New("CYFR_GUARD_CONTROL_PLANE is unset: it names the fixed address of cyfr on each network it is on")
	}
	planes := strings.Split(value, ",")
	for _, plane := range planes {
		if !canonicalV4(plane) {
			return nil, fmt.Errorf("CYFR_GUARD_CONTROL_PLANE is '%s', not IPv4 addresses with commas between them", value)
		}
	}
	return planes, nil
}

// masquerade is the routes' masquerade rule of the nat table, as the
// health check asks the kernel whether it stands.
func masquerade(rng string) []string {
	return []string{"-t", "nat", "-C", "POSTROUTING", "-s", rng, "!", "-o", "sp+", "-j", "MASQUERADE"}
}

// family is an address or CIDR's family: 6 where it holds a colon, else 4.
func family(address string) int {
	if strings.Contains(address, ":") {
		return 6
	}
	return 4
}

// span is an IPv4 address or CIDR's first and last address, or false
// where text is neither.
func span(text string) (lo, hi uint64, ok bool) {
	addr, bits, found := strings.Cut(text, "/")
	n := 32
	if found {
		b, err := strconv.Atoi(bits)
		if err != nil || b < 0 || b > 32 {
			return 0, 0, false
		}
		n = b
	}
	// Each octet is read as decimal digits, leading zeros and all, as the
	// rules' text is taken.
	octets := strings.Split(addr, ".")
	if len(octets) != 4 {
		return 0, 0, false
	}
	var v uint64
	for _, o := range octets {
		d, err := strconv.ParseUint(o, 10, 32)
		if err != nil || o == "" || strings.ContainsAny(o, "+-") {
			return 0, 0, false
		}
		v = v*256 + d
	}
	size := uint64(1) << (32 - n)
	lo = v - v%size
	return lo, lo + size - 1, true
}

// within is each of addresses, in order, that lies in one of cidrs.
func within(addresses, cidrs []string) []string {
	var out []string
	for _, a := range addresses {
		v, _, ok := span(a)
		if !ok {
			continue
		}
		for _, c := range cidrs {
			if lo, hi, ok := span(c); ok && lo <= v && v <= hi {
				out = append(out, a)
				break
			}
		}
	}
	return out
}

// routeRange is the first /16 of 10.0.0.0/8, from 10.213.0.0/16 on and
// round to 10.212.0.0/16, that overlaps none of the IPv4 routes, private
// hosts and resolvers taken (an address is its /32). It logs each /16 passed
// over and what it overlaps, and with none free refuses naming them all.
func routeRange(log *logx.Logger, taken []string) (string, error) {
	type taking struct {
		lo, hi uint64
		name   string
	}
	var spans []taking
	for _, t := range taken {
		if lo, hi, ok := span(t); ok {
			spans = append(spans, taking{lo, hi, t})
		}
	}
	var all []string
	for k := 0; k < 256; k++ {
		b := (213 + k) % 256
		start := uint64(10<<24 | b<<16)
		end := start + 65535
		var hit []string
		for _, s := range spans {
			if s.lo <= end && start <= s.hi {
				hit = append(hit, s.name)
			}
		}
		name := fmt.Sprintf("10.%d.0.0/16", b)
		if hit == nil {
			return name, nil
		}
		log.Info("%s overlaps %s: the routes take another range", name, strings.Join(hit, ", "))
		all = append(all, name+": "+strings.Join(hit, ", "))
	}
	err := fmt.Errorf("no /16 of 10.0.0.0/8 is free for the routes of the spaces: the routes of this namespace, the private hosts and the resolvers overlap every one (%s)", strings.Join(all, "; "))
	log.Error("%v", err)
	return "", err
}

var canonicalOctet = regexp.MustCompile(`^(0|[1-9][0-9]?[0-9]?)$`)

// canonicalV4 is whether text is a dotted IPv4 address in its canonical
// form: no octet past 255, none with a leading zero.
func canonicalV4(text string) bool {
	octets := strings.Split(text, ".")
	if len(octets) != 4 {
		return false
	}
	for _, o := range octets {
		if !canonicalOctet.MatchString(o) {
			return false
		}
		if n, _ := strconv.Atoi(o); n > 255 {
			return false
		}
	}
	return true
}

// splitTargets is CYFR_PRIVATE_EGRESS_TARGETS's value as its names,
// addresses and CIDRs, split at commas and white space.
func splitTargets(value string) []string {
	return strings.FieldsFunc(value, func(r rune) bool { return r == ',' || r == ' ' || r == '\t' || r == '\n' })
}

// v4Routes are the IPv4 destinations of /proc/net/route's text, the
// default route, the loopback's and the routes' own pairs apart, as
// `<address>/<prefix length>`, sorted, each once; with onLink, those of
// on-link routes alone: the namespace's own subnets.
func v4Routes(text string, onLink bool) []string {
	var out []string
	for i, line := range strings.Split(text, "\n") {
		f := strings.Fields(line)
		if i == 0 || len(f) < 8 || f[0] == "lo" || routeLink.MatchString(f[0]) || f[7] == "00000000" || (onLink && f[2] != "00000000") {
			continue
		}
		dest, err1 := strconv.ParseUint(f[1], 16, 32)
		mask, err2 := strconv.ParseUint(f[7], 16, 32)
		if err1 != nil || err2 != nil {
			continue
		}
		// The kernel writes both in its own byte order, little-endian.
		ones := 0
		for m := mask; m != 0; m &= m - 1 {
			ones++
		}
		out = append(out, fmt.Sprintf("%d.%d.%d.%d/%d", dest&0xff, dest>>8&0xff, dest>>16&0xff, dest>>24, ones))
	}
	return sortedOnce(out)
}

// v6Subnets are the IPv6 subnets of /proc/net/ipv6_route's text, of
// interfaces other than the loopback and the routes' pairs: each on-link
// unicast route's prefix, written as eight groups of four digits, sorted,
// each once.
func v6Subnets(text string) []string {
	var out []string
	for _, line := range strings.Split(text, "\n") {
		f := strings.Fields(line)
		if len(f) < 10 || len(f[0]) != 32 || f[9] == "lo" || routeLink.MatchString(f[9]) || f[1] == "00" ||
			f[4] != "00000000000000000000000000000000" || strings.HasPrefix(f[0], "ff") {
			continue
		}
		bits, err := strconv.ParseUint(f[1], 16, 8)
		if err != nil {
			continue
		}
		groups := make([]string, 8)
		for g := range groups {
			groups[g] = f[0][4*g : 4*g+4]
		}
		out = append(out, strings.Join(groups, ":")+"/"+strconv.FormatUint(bits, 10))
	}
	return sortedOnce(out)
}

// localAddresses are the local IPv4 addresses /proc/net/fib_trie's text
// holds, sorted, each once.
func localAddresses(text string) []string {
	var out []string
	last := ""
	for _, line := range strings.Split(text, "\n") {
		if strings.Contains(line, "|-- ") {
			if f := strings.Fields(line); len(f) >= 2 {
				last = f[1]
			}
		}
		if strings.Contains(line, "/32 host LOCAL") && last != "" {
			out = append(out, last)
		}
	}
	return sortedOnce(out)
}

// resolveNetwork is the families a private host's name is resolved in, as
// Go's resolver names them: those the island has an address of, its local
// IPv4 addresses and /proc/net/if_inet6's text, loopback's apart, as glibc's
// AI_ADDRCONFIG counts them; "" with neither, where nothing opens. On the
// shipped islands, which have IPv4, that is what the script's getent gave.
// It differs on two that no deployment reaches: with IPv6 alone getent
// mapped an IPv4 host into IPv6 (::ffff:), and with loopback alone it
// filtered nothing and passed every host in both families.
func resolveNetwork(local []string, ifInet6 string) string {
	v4 := false
	for _, a := range local {
		if a != "127.0.0.1" {
			v4 = true
		}
	}
	v6 := false
	for _, line := range strings.Split(ifInet6, "\n") {
		if f := strings.Fields(line); len(f) >= 1 && f[0] != "00000000000000000000000000000001" {
			v6 = true
		}
	}
	switch {
	case v4 && v6:
		return "ip"
	case v4:
		return "ip4"
	case v6:
		return "ip6"
	}
	return ""
}

// resolveTarget is a private host's addresses in network's families: an
// address itself where it is of one of them, a name's as resolve answers
// it, and none in a family network lacks. An IPv4 address that is not
// written in full (looseIPv4) is none, and no resolver is asked of it,
// since one built on the C library reads it as inet_aton does, 010.9.9.9
// as 8.9.9.9.
func resolveTarget(target, network string, resolve func(name, network string) []string) []string {
	if network == "" {
		return nil
	}
	if a, err := netip.ParseAddr(target); err == nil {
		if (a.Is4() && network != "ip6") || (!a.Is4() && network != "ip4") {
			return []string{a.String()}
		}
		return nil
	}
	if looseIPv4.MatchString(target) {
		return nil
	}
	return resolve(target, network)
}

// looseIPv4 is what inet_aton reads as an IPv4 address: one to four parts
// split by dots, each decimal, octal or hexadecimal (0x), a trailing dot
// apart; one written in full and canonical netip takes first.
var looseIPv4 = regexp.MustCompile(`^(0[xX][0-9a-fA-F]*|[0-9]+)(\.(0[xX][0-9a-fA-F]*|[0-9]+)){0,3}\.?$`)

// routeLink is a route's guard's end.
var routeLink = regexp.MustCompile(`^sp[0-9]+$`)

func sortedOnce(list []string) []string {
	slices.Sort(list)
	return slices.Compact(list)
}

// routeRules are the iptables-restore lines that install r's route: its
// two chains, the jumps to them, what is sent to its listener and a role's
// forwarding, with what it takes of the static rules st.
func routeRules(r *route, st static) string {
	slot := strconv.Itoa(r.slot)
	iface := outerName(r.slot)
	inner := r.inner.String()
	mark := strconv.FormatUint(uint64(r.mark), 10)
	rc, pc := chainRoute+slot, chainPass+slot
	port := ""
	if r.reach == ReachRole {
		port = strconv.Itoa(r.port)
	}
	var b strings.Builder
	line := func(format string, args ...any) { fmt.Fprintf(&b, format+"\n", args...) }
	line("*filter")
	line(":%s - [0:0]", rc)
	line(":%s - [0:0]", pc)
	line("-A %s -m connmark --mark 0 -j CONNMARK --set-mark %s", pc, mark)
	line("-A %s -j ACCEPT", pc)
	b.WriteString(routeChain(r, st))
	line("-A %s -i %s -j %s", chainOut, iface, rc)
	line("-A %s -o %s -m connmark --mark %s -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT", chainIn, iface, mark)
	// A connection forwarded to the role, which took the route's mark as
	// it was forwarded. Through this route's pair, its destination is the
	// space's address: the rule names none, as iptables lists `-d` before
	// `-o` and every rule of a route in this chain is found by its `-o`.
	if port != "" {
		line("-A %s -o %s -p tcp --dport %s -m conntrack --ctstate DNAT --ctdir ORIGINAL -m connmark --mark %s -j ACCEPT", chainIn, iface, port, mark)
	}
	// What was sent to the route's listener, which takes the route's mark as
	// a connection that passes does. Written in the order iptables lists it.
	if r.listens() {
		line("-A %s -s %s/32 -d %s/32 -i %s -p tcp -m tcp --dport %d -j %s", chainSpliced, inner, r.gateway, iface, r.listenPort, pc)
	}
	line("COMMIT")
	// A machine's guest can write any source on its tap: a packet from the
	// route with any but its own is dropped before routing and the
	// connection table, so neither the rules nor the kernel answers it.
	if r.machine {
		line("*raw")
		line("%s", sourceLine(iface, inner))
		line("COMMIT")
	}
	if port != "" {
		line("*nat")
		line("-A %s -p tcp --dport %s -m comment --comment %s -j CONNMARK --set-mark %s", chainRoles, port, iface, mark)
		line("-A %s -p tcp --dport %s -m comment --comment %s -j DNAT --to-destination %s:%s", chainRoles, port, iface, inner, port)
		line("COMMIT")
	}
	if r.listens() {
		line("*nat")
		b.WriteString(listenChain(r, st))
		line("-A %s -s %s/32 -i %s -j %s", chainTLS, inner, iface, chainListen+slot)
		line("COMMIT")
	}
	return b.String()
}

// listenChain is the lines that make r's chain in the nat table, which sends
// each address its connections are spliced to to its listener: declaring it
// flushes it.
func listenChain(r *route, st static) string {
	lc := chainListen + strconv.Itoa(r.slot)
	var b strings.Builder
	fmt.Fprintf(&b, ":%s - [0:0]\n", lc)
	for _, a := range st.spliced(r) {
		fmt.Fprintf(&b, "-A %s -d %s/32 -p tcp -j DNAT --to-destination %s:%d\n", lc, a, r.gateway, r.listenPort)
	}
	return b.String()
}

// routeChain is the lines of r's route chain, which judges every packet of
// its space's out through the route: from its own address alone, to no
// other route, then by its reach. A machine's change replaces them alone
// (changeRules).
func routeChain(r *route, st static) string {
	rc, pc := chainRoute+strconv.Itoa(r.slot), chainPass+strconv.Itoa(r.slot)
	var b strings.Builder
	line := func(format string, args ...any) { fmt.Fprintf(&b, format+"\n", args...) }
	line("-A %s ! -s %s/32 -j DROP", rc, r.inner)
	// A role's replies on the connections forwarded to it.
	if r.reach == ReachRole {
		line("-A %s -p tcp --sport %d -m conntrack --ctstate DNAT --ctdir REPLY -m connmark --mark %d -j ACCEPT", rc, r.port, r.mark)
	}
	line("-A %s -o sp+ -j REJECT --reject-with %s", rc, reject4)
	switch {
	case r.reach == ReachRole && r.private:
		line("-A %s -j %s", rc, chainRefuse)
		line("-A %s -d %s -j REJECT --reject-with %s", rc, st.rng, reject4)
		line("-A %s -j %s", rc, pc)
	case r.reach == ReachNone:
		// A machine with no live session reaches nothing past the guard, nor
		// does one about to sleep, which has its reach back if work comes
		// first. So a connection passed unread, under a reach of island, is
		// refused here and not reset: it goes on then. One spliced by name
		// has ended with the change to this reach (splice.allow).
		line("-A %s -j %s", rc, chainRefuse)
		line("-A %s -j REJECT --reject-with %s", rc, reject4)
	default:
		line("-A %s -j %s", rc, chainRefuse)
		if r.reach == ReachHosts {
			// The guard alone answers its names (known.go): a private host
			// that answers DNS too would pass any other on. What a machine's
			// route passed there under another reach ends as below.
			if r.machine {
				line("-A %s -p tcp --dport %d -m conntrack --ctstate ESTABLISHED -j REJECT --reject-with tcp-reset", rc, resolverPort)
			}
			for _, proto := range []string{"udp", "tcp"} {
				line("-A %s -p %s --dport %d -j REJECT --reject-with %s", rc, proto, resolverPort, reject4)
			}
		}
		for _, t := range st.targets {
			if family(t) == 4 {
				line("-A %s -d %s -j %s", rc, t, pc)
			}
		}
		line("-A %s -j %s", rc, chainPrivate)
		if r.reach == ReachHosts {
			// What a machine's route passed unread under another reach ends
			// now, and its program is told so.
			if r.machine {
				line("-A %s -p tcp -m conntrack --ctstate ESTABLISHED -j REJECT --reject-with tcp-reset", rc)
			}
			line("-A %s -j REJECT --reject-with %s", rc, reject4)
		} else {
			line("-A %s -j %s", rc, pc)
		}
	}
	return b.String()
}

// changeRules are the iptables-restore lines that replace a machine's route
// chain and the one that sends to its listener with its reach's. Each is one
// commit, its table's: declaring a chain flushes it, so a chain holds the old
// lines or the new ones and never neither.
func changeRules(r *route, st static) string {
	return "*nat\n" + listenChain(r, st) + "COMMIT\n*filter\n:" + chainRoute + strconv.Itoa(r.slot) + " - [0:0]\n" + routeChain(r, st) + "COMMIT\n"
}

// installed is what the kernel lists of the route chains and jumps: each
// table's or chain's `iptables -S` text.
type installed struct {
	// r, p and listen are the route's own chains, each "" where it is
	// absent, as listen is of a route with no listener.
	r, p, listen string
	// out, in, spliced, roles and tls are the chains every route's jumps are
	// in, and raw the raw table's PREROUTING, which holds a machine's
	// source's line.
	out, in, spliced, roles, tls, raw string
}

// sourceLine is a machine's route's line in the raw table, which drops
// every packet from its route with any source but its guest's own: written
// in the order iptables lists it back (the source before the interface),
// so it is the one form the route's rules install, its record and its
// removal read, and the static rules' digest leaves out (sourceLines).
func sourceLine(iface, inner string) string {
	return fmt.Sprintf("-A PREROUTING ! -s %s/32 -i %s -j DROP", inner, iface)
}

// sourceLines are every route's raw-table line as iptables lists it,
// their route's interface the first group.
var sourceLines = regexp.MustCompile(`^-A PREROUTING ! -s [0-9.]+/32 -i (sp[0-9]+) -j DROP$`)

// jumpLines are the lines of the chains every route's jumps are in that are
// one route's, as iptables lists them, its guard's end the first group. A line
// of those chains that is none of these is no route's, and the static rules'
// digest holds it.
var jumpLines = []*regexp.Regexp{
	regexp.MustCompile(`^-A ` + chainOut + ` -i (sp[0-9]+) `),
	regexp.MustCompile(`^-A ` + chainIn + ` -o (sp[0-9]+) `),
	regexp.MustCompile(`^-A ` + chainRoles + ` .* --comment (sp[0-9]+) -j `),
	regexp.MustCompile(`^-A (?:` + chainSpliced + `|` + chainTLS + `) .* -i (sp[0-9]+) `),
	sourceLines,
}

// routeOf is the guard's end of the route l is a jump of, a role's
// forwarding or a source's line, or "" for any other line. It is the one
// reading of whose a line is: what it answers for is in that route's record,
// is counted among the routes the kernel holds, and is left out of the static
// rules' digest, so no line is in none of them.
func routeOf(l string) string {
	for _, re := range jumpLines {
		if m := re.FindStringSubmatch(l); m != nil {
			return m[1]
		}
	}
	return ""
}

// natLine is whether l, a line of a jump chain, is of the nat table.
func natLine(l string) bool {
	return strings.HasPrefix(l, "-A "+chainRoles+" ") || strings.HasPrefix(l, "-A "+chainTLS+" ")
}

// routeLines are the lines of the jump chains that are iface's: its jump
// out, its replies, what is sent to its listener, a role's forwarding and
// the jump that sends to its listener, in that order, and a machine's
// raw-table line.
func routeLines(iface string, k installed) []string {
	var lines []string
	for _, text := range []string{k.out, k.in, k.spliced, k.roles, k.tls, k.raw} {
		for _, l := range strings.Split(text, "\n") {
			if routeOf(l) == iface {
				lines = append(lines, l)
			}
		}
	}
	return lines
}

// routeText is what the kernel holds of the route whose guard's end is
// iface: its chains, the jumps to them, what its listener takes and a role's
// forwarding, as iptables lists them. It is the route's record.
func routeText(iface string, k installed) string {
	var b strings.Builder
	b.WriteString(strings.TrimRight(k.r, "\n") + "\n")
	b.WriteString(strings.TrimRight(k.p, "\n") + "\n")
	if k.listen != "" {
		b.WriteString(strings.TrimRight(k.listen, "\n") + "\n")
	}
	for _, l := range routeLines(iface, k) {
		b.WriteString(l + "\n")
	}
	return b.String()
}

// removal is the iptables-restore lines that remove every chain and jump
// of the route whose guard's end is iface and a role's forwarding, the
// nat table's first; a chain k does not hold is not named.
func removal(iface string, k installed) string {
	slot := strings.TrimPrefix(iface, "sp")
	var b strings.Builder
	lines := routeLines(iface, k)
	raw := func(l string) bool { return strings.HasPrefix(l, "-A PREROUTING ") }
	// Only a machine's route holds a line in the raw table.
	if slices.ContainsFunc(lines, raw) {
		b.WriteString("*raw\n")
		for _, l := range lines {
			if raw(l) {
				b.WriteString("-D " + l[3:] + "\n")
			}
		}
		b.WriteString("COMMIT\n")
	}
	b.WriteString("*nat\n")
	for _, l := range lines {
		if natLine(l) {
			b.WriteString("-D " + l[3:] + "\n")
		}
	}
	if k.listen != "" {
		b.WriteString("-F " + chainListen + slot + "\n-X " + chainListen + slot + "\n")
	}
	b.WriteString("COMMIT\n*filter\n")
	for _, l := range lines {
		if !natLine(l) && !raw(l) {
			b.WriteString("-D " + l[3:] + "\n")
		}
	}
	chains := []struct{ name, listed string }{{chainRoute + slot, k.r}, {chainPass + slot, k.p}}
	for _, c := range chains {
		if c.listed != "" {
			b.WriteString("-F " + c.name + "\n")
		}
	}
	for _, c := range chains {
		if c.listed != "" {
			b.WriteString("-X " + c.name + "\n")
		}
	}
	b.WriteString("COMMIT\n")
	return b.String()
}

// routeChains are the names of the chains each route has of its own, less
// its slot.
const routeChains = chainRoute + `|` + chainPass + `|` + chainListen

var (
	// digestDropped are the lines of a save the digest leaves out beside the
	// routes' jumps (routeOf): its comments and the routes' own chains.
	digestDropped = regexp.MustCompile(`^(#|:(` + routeChains + `)[0-9]+ |-A (` + routeChains + `)[0-9]+ )`)
	// dockerLines are what Docker's resolver keeps in the nat table.
	dockerLines = regexp.MustCompile(`^[:-](A )?DOCKER_(OUTPUT|POSTROUTING) |^-A (OUTPUT|POSTROUTING) -d 127\.0\.0\.11/32 -j DOCKER_(OUTPUT|POSTROUTING)$`)
	// counters are the packet and byte counters a save prints beside a
	// built-in chain's policy.
	counters = regexp.MustCompile(` \[[0-9]+:[0-9]+\]$`)
)

// digest is the digest of the static rules in the saves of both families'
// filter and raw tables (v4 and v6 each the two saves' text) and the IPv4
// nat table: every line of them but the save's comments and timestamps and
// the counters it prints beside each built-in chain's policy, since both move
// while the rules stand; what Docker's resolver keeps in the nat table; and
// the routes (their chains and routeOf's lines), which the routes' records
// hold.
func digest(v4, v6, nat string) string {
	var kept []string
	for _, l := range strings.Split(strings.TrimRight(v4, "\n")+"\n"+strings.TrimRight(v6, "\n")+"\n"+strings.TrimRight(nat, "\n"), "\n") {
		if !digestDropped.MatchString(l) && !dockerLines.MatchString(l) && routeOf(l) == "" {
			kept = append(kept, counters.ReplaceAllString(l, ""))
		}
	}
	sum := sha256.Sum256([]byte(strings.Join(kept, "\n") + "\n"))
	return hex.EncodeToString(sum[:])
}

// listedChain is a chain of a route's own, as iptables lists its making.
var listedChain = regexp.MustCompile(`^-N (` + routeChains + `)([0-9]+)$`)

// routesListed are the routes the kernel holds a chain of, by guard's end,
// and those it holds any other line of (routeOf), from each table's
// `iptables -S`, each sorted, each once.
func routesListed(tables ...string) (chains, jumps []string) {
	for _, l := range strings.Split(strings.Join(tables, "\n"), "\n") {
		if m := listedChain.FindStringSubmatch(l); m != nil {
			chains = append(chains, "sp"+m[2])
		}
		if iface := routeOf(l); iface != "" {
			jumps = append(jumps, iface)
		}
	}
	return sortedOnce(chains), sortedOnce(jumps)
}

// errNotReady is a health check's refusal, already logged.
var errNotReady = errors.New("not ready")
