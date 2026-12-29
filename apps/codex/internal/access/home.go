// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"bytes"
	"cmp"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/cyfr/codex/internal/link"
	"gopkg.in/yaml.v3"
)

// CyfrService is the stack's service that is CYFR itself: cyfrd.
const CyfrService = "cyfrd"

// Where cyfrd's container has what it reads, as docker-compose.yml mounts it
// and Dockerfile places it.
const (
	// Cyfrd is the program, which cyfr asks through `admin` too.
	Cyfrd = "/usr/local/bin/cyfrd"
	// HomeFolder and TellerFolder are the home's own folder and its
	// teller's, each at its place under the project's data/.
	HomeFolder   = "/srv/cyfr/home"
	TellerFolder = "/srv/cyfr/teller"
	// HomeDescription is the home's description.
	HomeDescription = HomeFolder + "/home.json"
	// identitiesFolder is where cyfrd has what its Locus says of itself,
	// which Locus writes in the project's data/locus/public.
	identitiesFolder = "/run/cyfr-locus"

	tellerSocket = "/run/cyfr/teller.sock"
	edgeSocket   = "/run/cyfr-edge/http.sock"
	linkSocket   = DefaultSocket
	prismFolder  = "/usr/share/cyfr/prism"
	seedFolder   = "/usr/share/cyfr/seed"
)

// The ports of Locus's roles on the stack's own network. cyfrd listens for
// this machine at the port it is published at, and for its Locus at none: it
// is the home that dials.
const (
	runtimePort  = 4200
	buildsPort   = 4100
	backendsPort = 4101
)

const (
	locusService  = "locus"
	tellerService = "teller"
	defaultLocus  = "wrk_locus"

	// DefaultDirectory is the account service people sign in through when
	// .env names none.
	DefaultDirectory = "https://cyfr.run"
)

// homeLabel is the label that says which home cyfrd's container was made for:
// every one of this machine's is at an address of the same form, so that the
// address does not tell one from another (PublishedBy).
const homeLabel = "run.cyfr.home"

// publishedHome is what more is read of a published container: the home it was
// made for.
const publishedHome = `,"home":{{json (index .Config.Labels "` + homeLabel + `")}}`

// HomeNamed is the home .env's values name, by its id.
func HomeNamed(values map[string]string) (string, error) {
	id := strings.TrimSpace(values[InstanceVar])
	if id == "" {
		return "", fmt.Errorf("its .env names no CYFR (%s)", InstanceVar)
	}
	return id, nil
}

// digestLabel is the label by which compose makes a container again whose
// file (a description, a policy) is not the one it was started with.
const digestLabel = "run.cyfr.started-with"

// The settings a home is described by beside the head's.
const (
	InstanceVar  = "CYFR_INSTANCE_ID"
	directoryVar = "CYFR_DIRECTORY_URL"
	RootsVar     = "CYFR_CERTIFICATE_ROOTS"
	privateVar   = "CYFR_PRIVATE_EGRESS_TARGETS"
	runtimeVar   = "CYFR_LOCUS_RUNTIME_ROOT"
	buildsVar    = "CYFR_LOCUS_BUILDS_KEY"
	backendsVar  = "CYFR_LOCUS_BACKENDS_KEY"
	serviceIDVar = "LOCUS_RUNTIME_SERVICE_ID"

	// KeyringVar is the setting a keyring is never in: it is in the
	// teller's folder, which the teller alone reads.
	KeyringVar = "CYFR_CRYPTO_KEYRING"
)

// settings are every CYFR_* name .env may assign: the head's, those above,
// and those docker-compose.yml alone reads. Any other is refused by name
// (checkSettings), so none is taken for one that holds.
var settings = slices.Concat(headKeys(), []string{
	"CYFR_TRUSTED_PROXY_HOPS", "CYFR_TRUSTED_PROXY_CIDRS",
	InstanceVar, directoryVar, RootsVar, privateVar, runtimeVar, buildsVar, backendsVar,
	link.KeyVar, link.PublicVar, link.SecretVar,
	"CYFR_LOCUS_APPARMOR", "CYFR_LOCUS_KVM", "CYFR_LOCUS_TUN",
	HTTPPortVar, HTTPSPortVar, "CYFR_RESTORE_INCOMPLETE",
})

// checkSettings refuses a CYFR_* setting no part of the stack reads
// (settings), except a setting the update removes. A keyring is always refused.
func checkSettings(values map[string]string, retired []string) error {
	if _, set := values[KeyringVar]; set {
		return fmt.Errorf("%s is set in .env, and a keyring is never kept there: CYFR's is in data/teller, which its teller alone reads. Nothing started. Take the line out of .env; a CYFR of a release that kept its keyring there is not carried over to this one", KeyringVar)
	}
	for _, name := range []string{HTTPPortVar, HTTPSPortVar} {
		if value := strings.TrimSpace(values[name]); value != "" && portOf(value) == "" {
			return fmt.Errorf("%s in .env is no port: it is a number from 1 to 65535, with an address of this machine and a colon before it where a domain is served on that address alone. Nothing started", name)
		}
	}
	return unknownSettings(values, retired)
}

func unknownSettings(values map[string]string, retired []string) error {
	var unknown []string
	for name := range values {
		if strings.HasPrefix(name, "CYFR_") && !slices.Contains(settings, name) && !slices.Contains(retired, name) {
			unknown = append(unknown, name)
		}
	}
	if len(unknown) == 0 {
		return nil
	}
	slices.Sort(unknown)
	return &UnknownSettingsError{names: unknown}
}

// UnknownSettingsError names settings absent from this release. An update
// checks the two releases' scaffolds before accepting a retirement.
type UnknownSettingsError struct{ names []string }

// Names lists the settings this release does not read.
func (e *UnknownSettingsError) Names() []string { return slices.Clone(e.names) }

func (e *UnknownSettingsError) Error() string {
	return fmt.Sprintf("nothing of CYFR reads %s, which .env sets. Nothing started. If this home is on an older release than this cyfr, run 'cyfr update' before removing any settings. For a misspelled or unused setting, correct the name or take the line out", strings.Join(e.names, ", "))
}

// privateAddress is the address the server has on this computer, at port. The
// name its tunnel key gives it is the link's: a home answers to a name on one
// of its listeners alone, and there the CYFR app calls it by that one.
func privateAddress(port int) string {
	if port == 80 {
		// As a browser writes it.
		return "http://localhost"
	}
	return "http://localhost:" + strconv.Itoa(port)
}

// checkTrust refuses a trust in a proxy, as .env's values state it, that CYFR
// cannot hold to: it believes the last proxy in front of it, the one that
// calls it, about who is calling, and none before that one.
func checkTrust(values map[string]string) error {
	if strings.TrimSpace(values["CYFR_TRUSTED_PROXY_CIDRS"]) == "" && strings.TrimSpace(values["CYFR_TRUSTED_PROXY_HOPS"]) == "1" {
		return nil
	}
	return errors.New("with proxy, CYFR believes the one proxy that calls it about who is calling, and no other, so it is the only trust to state: --proxy-hops 1 (CYFR_TRUSTED_PROXY_HOPS=1 in .env, and no CYFR_TRUSTED_PROXY_CIDRS)")
}

// overlaid is whether h has a compose file of its own (overlay): every head
// does but the selection of a stack's services by their profiles alone.
func overlaid(h Head) bool { return h.Browser != "" }

// overlay is the compose file read last for h over the configuration c. It
// publishes the ways in from this machine (published), and labels cyfrd and
// the teller with what each is started with, so that a start makes the
// container again whose file changed since.
func (e *Engine) overlay(h Head, c config) ([]byte, error) {
	home, err := e.home(h, c)
	if err != nil {
		return nil, err
	}
	var ports []map[string]any
	for _, at := range home.published {
		ports = append(ports, map[string]any{
			"host_ip": at.Address, "published": strconv.Itoa(at.Port), "target": strconv.Itoa(h.Port), "protocol": "tcp",
		})
	}
	return yaml.Marshal(map[string]any{"services": map[string]any{
		CyfrService:   map[string]any{"ports": ports, "labels": map[string]string{digestLabel: sha256Hex(home.description), homeLabel: home.id}},
		tellerService: map[string]any{"labels": map[string]string{digestLabel: sha256Hex(home.policy)}},
	}})
}

// published are where the ways in are published on this machine's loopback:
// the home at its port, and with proxy at the address the person's own proxy
// forwards to as well.
func published(h Head) ([]Listener, error) {
	all := []Listener{{Address: "127.0.0.1", Port: h.Port}}
	if h.Browser == BrowserProxy {
		at, err := publishOf(h.Publish, h.Port)
		if err != nil {
			return nil, err
		}
		all = append(all, *at)
	}
	return all, nil
}

// checkPublished holds cyfrd's final published ports, whatever file put them
// there, to the ones the head has (published), each once: whoever comes by
// one comes from this machine, and is believed about who they forward for.
// So a network a compose file adds to that would be let in as this machine
// is. A cyfrd in the host's network is refused too: nothing is published
// there, and it is on no network of the stack's.
func checkPublished(c config, b Boot) error {
	cyfrd := c.Services[CyfrService]
	if cyfrd.NetworkMode != "" {
		return fmt.Errorf("access: the stack's %s service runs in another network than its own (network_mode: %s), where nothing holds it to where it is published. Nothing started. Remove network_mode from it", CyfrService, cyfrd.NetworkMode)
	}
	want, err := published(b.Head)
	if err != nil {
		return err
	}
	for _, p := range cyfrd.Ports {
		at := slices.IndexFunc(want, func(l Listener) bool {
			return p.Target == b.Head.Port && cmp.Or(p.Protocol, "tcp") == "tcp" && p.HostIP == l.Address && p.Published == strconv.Itoa(l.Port)
		})
		if at < 0 {
			return fmt.Errorf("access: the stack's configuration publishes %s's port %s, and it is published on this machine's own loopback alone, where cyfr publishes it. Nothing started. Remove that publication from the compose file that adds it", CyfrService, p)
		}
		want = slices.Delete(want, at, at+1)
	}
	if len(want) > 0 {
		return fmt.Errorf("access: the stack's configuration does not publish %s at %s:%d. Nothing started", CyfrService, want[0].Address, want[0].Port)
	}
	return nil
}

// servedBy is Serve's configuration while it is open: it forwards to the
// socket cyfrd answers at for whoever ends TLS in front of it.
func servedBy(config) string {
	return `{"TCP":{"443":{"HTTPS":true}},"Web":{"${TS_CERT_DOMAIN}:443":{"Handlers":{"/":{"Proxy":"unix:` + edgeSocket + `"}}}}}`
}

// Description is a home's description, home.json, as this cyfr writes one
// (contracts/vectors/host_control.json). cyfrd refuses a member it does not
// know, one that is missing and one that contradicts another, by its name.
type Description struct {
	Version        int           `json:"version"`
	HomeID         string        `json:"home_id"`
	Folder         string        `json:"folder"`
	Teller         string        `json:"teller"`
	Directory      string        `json:"directory"`
	DirectoryRoots []string      `json:"directory_roots,omitempty"`
	Listeners      HomeListeners `json:"listeners"`
	TrustedProxies []string      `json:"trusted_proxies"`
	PrivateHosts   []string      `json:"private_hosts,omitempty"`
	Prism          string        `json:"prism"`
	Seed           string        `json:"seed"`
	Locus          *HomeLocus    `json:"locus,omitempty"`
}

// HomeListeners are the ways in: Proxy the one published on this machine,
// Home the socket of whoever ends TLS in front of the home, Tunnel the link
// service's.
type HomeListeners struct {
	Proxy  AddressListener `json:"proxy"`
	Home   *SocketListener `json:"home,omitempty"`
	Tunnel *SocketListener `json:"tunnel,omitempty"`
}

// AddressListener is a listener at an address, with the names it answers to.
type AddressListener struct {
	Bind  string   `json:"bind"`
	Hosts []string `json:"hosts"`
}

// SocketListener is a listener at a socket; Secret is what the link service
// opens its channel with, the tunnel's alone.
type SocketListener struct {
	Socket string   `json:"socket"`
	Hosts  []string `json:"hosts"`
	Secret string   `json:"secret,omitempty"`
}

// HomeLocus is where the home dials its Locus's runtime, the file of the
// identities it takes for its own, and what the two hold alike.
type HomeLocus struct {
	Address    string     `json:"address"`
	Service    string     `json:"service"`
	Identities string     `json:"identities"`
	Secret     string     `json:"secret"`
	Builds     *LocusRole `json:"builds,omitempty"`
	Backends   *LocusRole `json:"backends,omitempty"`
}

// LocusRole is a role of the home's Locus beside its runtime.
type LocusRole struct {
	URL    string `json:"url"`
	Secret string `json:"secret"`
}

// tellerPolicy is the teller's policy.json: what the operator allows beyond
// its defaults.
type tellerPolicy struct {
	PrivateHosts     []string `json:"private_hosts"`
	CertificateRoots []string `json:"certificate_roots"`
}

// locusHome is the file Locus knows a home by, homes/<its id>.json
// (contracts/vectors/locus_homes.json): its secret, and what it may have of
// the machine there, which for the only home of a Locus is all of it.
type locusHome struct {
	MemoryBytes *int64 `json:"memory_bytes"`
	Processors  *int64 `json:"processors"`
	Secret      string `json:"secret"`
	Version     int    `json:"v"`
}

// home is what a start of one head writes: the home's description, the
// teller's policy, the file its Locus knows it by, and where the home is
// published.
type home struct {
	id                         string
	description, policy, known []byte
	published                  []Listener
}

// home describes .env's home at h, over the configuration c, whose fixed
// addresses the description binds.
func (e *Engine) home(h Head, c config) (home, error) {
	env, err := e.readEnv()
	if err != nil {
		return home{}, err
	}
	if env == nil {
		return home{}, errors.New("access: there is no .env to describe CYFR from")
	}
	values := env.values()
	at, err := addressesOf(c)
	if err != nil {
		return home{}, err
	}
	roots, err := e.certificateRoots(values[RootsVar])
	if err != nil {
		return home{}, err
	}
	d, err := describeHome(values, h, at, roots)
	if err != nil {
		return home{}, err
	}
	if !dialsLocus(c) {
		d.Locus = nil
	}
	description, err := json.Marshal(d)
	if err != nil {
		return home{}, err
	}
	policy, err := json.Marshal(tellerPolicy{PrivateHosts: append([]string{}, d.PrivateHosts...), CertificateRoots: append([]string{}, roots...)})
	if err != nil {
		return home{}, err
	}
	var known []byte
	if d.Locus != nil {
		if known, err = json.Marshal(locusHome{Secret: d.Locus.Secret, Version: 1}); err != nil {
			return home{}, err
		}
	}
	ways, err := published(h)
	return home{d.HomeID, description, policy, known, ways}, err
}

// dialsLocus is whether the home of the stack c is one that dials its Locus,
// which it needs Locus's identities for. The home of another release's stack
// may be none: an update that fails before its switch starts that stack again,
// and so does a start once the program alone was updated. What such a home is
// told of its Locus is its own release's to say (keptLocus).
func dialsLocus(c config) bool {
	return slices.ContainsFunc(c.Services[CyfrService].Volumes, func(v mount) bool { return v.Target == identitiesFolder })
}

// addresses are what the stack's networks fix: cyfrd's address on its own,
// the gateway by which this machine reaches it there, and its address on
// Locus's, which Locus's guard keeps every role from, empty for a stack
// without one.
type addresses struct{ own, gateway, island string }

func addressesOf(c config) (addresses, error) {
	refuse := func(what string) (addresses, error) {
		return addresses{}, fmt.Errorf("access: the stack's configuration fixes no %s, by which CYFR is reached. Nothing started. Give it the shipped docker-compose.yml's", what)
	}
	cyfrd, ok := c.Services[CyfrService]
	if !ok {
		return addresses{}, fmt.Errorf("access: the stack's configuration has no %s service", CyfrService)
	}
	at := addresses{own: cyfrd.Networks["default"].IPv4Address}
	if at.own == "" {
		return refuse("address of " + CyfrService + " on its default network")
	}
	for _, pool := range c.Networks["default"].Ipam.Config {
		at.gateway = cmp.Or(at.gateway, pool.Gateway)
	}
	if at.gateway == "" {
		return refuse("gateway of its default network")
	}
	if _, runs := c.Services[locusService]; runs {
		if at.island = cyfrd.Networks[locusService].IPv4Address; at.island == "" {
			return refuse("address of " + CyfrService + " on the locus network")
		}
	}
	return at, nil
}

// certificateRoots are the authorities CYFR_CERTIFICATE_ROOTS names a file
// of, PEM, beside the public ones: whoever vouches for an account service or
// a private host of the operator's own. None for an empty name.
func (e *Engine) certificateRoots(named string) ([]string, error) {
	name := RootsFile(e.dir, map[string]string{RootsVar: named})
	if name == "" {
		return nil, nil
	}
	data, err := os.ReadFile(name)
	if at := (*fs.PathError)(nil); errors.As(err, &at) && !SaysRoots(e.dir, named) {
		err = at.Err
	}
	if err != nil {
		return nil, fmt.Errorf("access: %s names a file that does not read (%w)", RootsVar, err)
	}
	return []string{string(data)}, nil
}

// SaysRoots is whether named, the value of CYFR_CERTIFICATE_ROOTS in the .env in
// dir, is a path that is said as it is (plainSettings): one that no other setting is
// put into there ($), with no other value of that .env in it. Of any other neither
// it nor a path made of it is: a part of one, or one made shorter, is no value the
// redactor knows.
func SaysRoots(dir, named string) bool {
	data, _ := os.ReadFile(filepath.Join(dir, ".env"))
	written, _ := scanDotenv(string(data), true, func(int, string) {})
	if slices.ContainsFunc(written, func(st statement) bool { return st.key == RootsVar && strings.Contains(st.raw, "$") }) {
		return false
	}
	named = strings.TrimSpace(named)
	return plainSettings[RootsVar](named) && NewRedactor(dir).Text(named) == named
}

// RootsFile is the file of certificate authorities that the .env values of the
// CYFR in dir name (CYFR_CERTIFICATE_ROOTS), by its path from the root of the
// disk: one named otherwise lies in dir. "" where they name none.
func RootsFile(dir string, values map[string]string) string {
	name := strings.TrimSpace(values[RootsVar])
	if name == "" || filepath.IsAbs(name) {
		return name
	}
	return filepath.Join(dir, filepath.FromSlash(name))
}

// describeHome is the description of the home .env's values name, reached as
// h says, at the addresses at.
func describeHome(values map[string]string, h Head, at addresses, roots []string) (Description, error) {
	set := func(name string) string { return strings.TrimSpace(values[name]) }
	need := func(name, what string) (string, error) {
		if set(name) == "" {
			return "", fmt.Errorf("access: .env sets no %s, %s. Nothing started. `cyfr up` writes it into a new folder", name, what)
		}
		return set(name), nil
	}
	id := set(InstanceVar)
	if !homeID.MatchString(id) {
		says := "sets no " + InstanceVar
		if id != "" {
			says = "has a " + InstanceVar + " that is no CYFR's"
		}
		return Description{}, fmt.Errorf("access: .env %s, the id that names this CYFR for good, and its database opens under no other. Nothing started. Put the line %s=<the id> back: the .env of each snapshot in backups/ has it, and data/home/home.json says it as home_id", says, InstanceVar)
	}
	private, err := privateHosts(set(privateVar))
	if err != nil {
		return Description{}, err
	}
	d := Description{
		Version: 1, HomeID: id, Folder: HomeFolder, Teller: tellerSocket,
		Directory: cmp.Or(set(directoryVar), DefaultDirectory), DirectoryRoots: roots,
		// Whoever comes by the published port comes from the gateway, and
		// nobody else is on that network. It is a proxy's listener, since a
		// loopback one is the container's own, which this machine cannot
		// reach. The home takes http://localhost for this machine's own
		// address by either (crates/sanctum/src/people.rs, local). What
		// differs is that a program here says itself where it is, in
		// X-Forwarded-For, which its tries are counted by, and that
		// /api/health/metrics is a loopback listener's alone.
		Listeners:      HomeListeners{Proxy: AddressListener{Bind: net.JoinHostPort(at.own, strconv.Itoa(h.Port)), Hosts: []string{"localhost", "127.0.0.1"}}},
		TrustedProxies: []string{at.gateway},
		PrivateHosts:   private, Prism: prismFolder, Seed: seedFolder,
	}
	name, _, _ := strings.Cut(h.Host, ":")
	switch h.Browser {
	case BrowserProxy:
		if err := checkTrust(values); err != nil {
			return Description{}, err
		}
		d.Listeners.Proxy.Hosts = append(d.Listeners.Proxy.Hosts, name)
	case BrowserDomain, BrowserTailnet:
		d.Listeners.Home = &SocketListener{Socket: edgeSocket, Hosts: []string{name}}
	}
	if h.Link() {
		public, ref := linkOf(set(link.PublicVar))
		if ref != nil {
			return Description{}, ref
		}
		secret, err := need(link.SecretVar, "the key the link service opens its channel to CYFR with")
		if err != nil {
			return Description{}, err
		}
		if !lowerKey.MatchString(secret) {
			return Description{}, fmt.Errorf("access: %s in .env is not 64 lowercase hexadecimal digits. Nothing started. Replace it with `openssl rand -hex 32`", link.SecretVar)
		}
		d.Listeners.Tunnel = &SocketListener{Socket: linkSocket, Hosts: []string{linkName(public)}, Secret: secret}
	}
	if at.island == "" {
		return d, nil
	}
	root, err := need(runtimeVar, "the key CYFR and its Locus know each other by")
	if err != nil {
		return Description{}, err
	}
	// Either reads it in either case, and Locus's file has it in one.
	root = strings.ToLower(root)
	if !lowerKey.MatchString(root) {
		return Description{}, fmt.Errorf("access: %s in .env is not 64 hexadecimal digits. Nothing started. Replace it with `openssl rand -hex 32`", runtimeVar)
	}
	role := func(port int) string { return "http://" + net.JoinHostPort(locusService, strconv.Itoa(port)) }
	d.Locus = &HomeLocus{
		Address: net.JoinHostPort(locusService, strconv.Itoa(runtimePort)), Service: cmp.Or(set(serviceIDVar), defaultLocus),
		Identities: identitiesFolder + "/locus.json", Secret: root,
	}
	if key := set(buildsVar); key != "" {
		d.Locus.Builds = &LocusRole{URL: role(buildsPort), Secret: key}
	}
	if key := set(backendsVar); key != "" {
		d.Locus.Backends = &LocusRole{URL: role(backendsPort), Secret: key}
	}
	return d, nil
}

// homeID is the id of a CYFR (crates/prima's HomeId).
var homeID = regexp.MustCompile(`^[a-z2-7]{16}$`)

// lowerKey is 32 bytes in lowercase hexadecimal.
var lowerKey = regexp.MustCompile(`^[0-9a-f]{64}$`)

// linkName is the name the CYFR app calls the server by through its link,
// which its tunnel key names.
func linkName(public link.Public) string { return public.Name() + ".localhost" }

// privateHosts are the names and addresses text lists, by commas, each once.
// Locus's guard takes a range too, and CYFR and its teller none, so one is
// refused rather than held to in one of the three.
func privateHosts(text string) ([]string, error) {
	var hosts []string
	for host := range strings.SplitSeq(text, ",") {
		host = strings.ToLower(strings.TrimSpace(host))
		if strings.Contains(host, "/") {
			return nil, fmt.Errorf("access: %s in .env lists a range of addresses, and CYFR allows a private host by its name or its one address. Nothing started. List each host", privateVar)
		}
		if host != "" && !slices.Contains(hosts, host) {
			hosts = append(hosts, host)
		}
	}
	return hosts, nil
}

// placeScript makes the home's three folders under /place, each its
// program's own, and puts the description and the policy it is handed on its
// standard input, one a line in base64, each whole at its name or not at all.
// Given the home's id, it makes the folder the home and its Locus share too,
// and puts the third line there as what Locus knows the home by, the only one
// it knows. A file that is there as it should be is left. It says fresh when
// the home has no database yet.
//
// It runs as root, and home and teller are other users' to write in, who may
// be at it meanwhile. So nothing is made, given away or written to by a name
// in either: each file is made in a folder of root's own beside them, and
// renamed to its place, which follows no link and opens nothing there.
const placeScript = `set -eu
umask 077
cd /place
chown 0:0 .
chmod 0711 .
folder() {
  if [ -L "$1" ]; then echo "data/$1 is a link, and it is CYFR's own folder" >&2; exit 1; fi
  [ -d "$1" ] || mkdir "$1"
  chown "$2" "$1"
  chmod "$3" "$1"
}
folder home 10001:10001 0700
folder teller 10002:10001 0700
folder run 0:10001 1770
rm -rf .placing
mkdir .placing
trap 'rm -rf .placing' EXIT
put() {
  read -r data
  next=".placing/${1##*/}"
  printf %s "$data" | base64 -d >"$next"
  if [ ! -L "$1" ] && [ -f "$1" ] && [ "$(stat -c %u:%g:%a "$1")" = "$2:400" ] && cmp -s "$next" "$1"; then return; fi
  chown "$2" "$next"
  chmod 0400 "$next"
  sync "$next"
  mv -f -T "$next" "$1"
  sync "${1%/*}"
}
put home/home.json 10001:10001
put teller/policy.json 10002:10001
if [ $# -gt 0 ]; then
  folder locus 0:0 0711
  folder locus/homes 0:0 0700
  folder locus/public 0:0 0755
  for held in locus/homes/*; do
    [ "$held" = "locus/homes/$1.json" ] || rm -rf "$held"
  done
  put "locus/homes/$1.json" 0:0
fi
[ -e home/home.db ] || echo fresh
`

// placeHome is what a start of h writes for CYFR before it starts it: its
// folders, its description, its teller's policy and what its Locus knows it
// by (placeScript), through a
// container of the image the stack's Locus runs, since they are other
// users' than the person's and cyfrd's own image holds nothing but its
// programs. It answers why it failed, or "".
func (e *Engine) placeHome(ctx context.Context, h Head, c config) string {
	_, err := e.place(ctx, h, c)
	if err != nil {
		return err.Error()
	}
	return ""
}

func (e *Engine) place(ctx context.Context, h Head, c config) (fresh bool, err error) {
	home, err := e.home(h, c)
	if err != nil {
		return false, err
	}
	image := c.Services[locusService].Image
	if image == "" {
		return false, fmt.Errorf("access: the stack's configuration has no %s service with an image, through which cyfr writes CYFR's folders", locusService)
	}
	data := filepath.Join(e.dir, "data")
	if err := os.MkdirAll(data, 0o755); err != nil {
		return false, fmt.Errorf("access: %w", err)
	}
	files := [][]byte{home.description, home.policy}
	script := []string{"-c", placeScript}
	if dialsLocus(c) {
		files, script = append(files, home.known), append(script, "sh", home.id)
	} else if files[0], err = e.keptLocus(ctx, home.description, data, image); err != nil {
		return false, err
	}
	var stdin strings.Builder
	for _, file := range files {
		stdin.WriteString(base64.StdEncoding.EncodeToString(file) + "\n")
	}
	res, err := e.docker.Run(ctx, Call{Deadline: StartDeadline, Stdin: strings.NewReader(stdin.String()), Args: ContainerRun(append([]string{
		"--rm", "-i", "--network", "none", "--log-driver", "none", "--user", "0:0", "--cap-drop", "ALL",
		"--cap-add", "CHOWN", "--cap-add", "DAC_OVERRIDE", "--cap-add", "FOWNER", "--cap-add", "FSETID",
		"--security-opt", "no-new-privileges", "--read-only",
		"--mount", "type=bind,source=" + data + ",target=/place", "--entrypoint", "sh", image}, script...)...)})
	if err != nil {
		return false, fmt.Errorf("access: CYFR's folders could not be written: %s", e.callFailed("docker run", err, res.Stderr))
	}
	return strings.TrimSpace(string(res.Stdout)) == "fresh", nil
}

// keptLocus is description with what the home's own release says there of its
// Locus, which is all of it that another release writes in a form of its own:
// so that a home that is started again as it was is told what it was. It is
// read as cyfrd's user, who may be told no more than that.
func (e *Engine) keptLocus(ctx context.Context, description []byte, data, image string) ([]byte, error) {
	res, err := e.docker.Run(ctx, Call{Deadline: StartDeadline, Args: ContainerRun(
		"--rm", "--network", "none", "--log-driver", "none", "--user", "10001:10001", "--cap-drop", "ALL",
		"--security-opt", "no-new-privileges", "--read-only",
		"--mount", "type=bind,source="+data+",target=/place,readonly", "--entrypoint", "cat", image, "/place/home/home.json")})
	var told struct {
		Locus json.RawMessage `json:"locus"`
	}
	if err != nil || json.Unmarshal(res.Stdout, &told) != nil || told.Locus == nil {
		return nil, errors.New("access: this CYFR's docker-compose.yml is another release's, and data/home/home.json does not say where its Locus is, which only the cyfr of that release writes. Nothing started. Start it with that release's cyfr first, or, where it never ran, set up a CYFR in an empty folder")
	}
	return slices.Concat(description[:len(description)-1], []byte(`,"locus":`), told.Locus, []byte("}")), nil
}

// PlaceHome writes what a start of .env's head writes before it starts
// CYFR, and answers whether the home has no database yet, so that whoever
// sets it up can be asked for before anybody serves it. It requires the lock.
func (e *Engine) PlaceHome(ctx context.Context) (fresh bool, err error) {
	h, c, err := e.lockedStack(ctx)
	if err == nil {
		fresh, err = e.place(ctx, h, c)
	}
	return fresh, e.redactor().err(err)
}

// lockedStack is .env's head and the stack it starts, for whoever holds the
// lock.
func (e *Engine) lockedStack(ctx context.Context) (h Head, c config, err error) {
	if err := e.requireLock(); err != nil {
		return h, c, err
	}
	if h, err = e.envHead(); err != nil {
		return h, c, err
	}
	content, err := e.materialize(ctx, h, nil)
	if err != nil {
		return h, c, err
	}
	c, err = parseConfig(content)
	return h, c, err
}

// MakeSetupLink has the home make its setup link (`cyfrd admin setup-link`),
// which it does only while nobody serves it, and answers what came of the
// call: the link is on its standard output. The container is cyfrd's user in
// cyfrd's image, on no network, with the home's folder and nothing else, and
// Docker keeps no log of what it says: the link is told once. It requires the
// lock.
func (e *Engine) MakeSetupLink(ctx context.Context) (Result, error) {
	_, c, err := e.lockedStack(ctx)
	if err != nil {
		return Result{}, e.redactor().err(err)
	}
	image := c.Services[CyfrService].Image
	if image == "" {
		return Result{}, fmt.Errorf("access: the stack's configuration has no %s service with an image", CyfrService)
	}
	return e.docker.Run(ctx, Call{Deadline: StartDeadline, Args: append(ContainerRun(
		"--rm", "--network", "none", "--log-driver", "none", "--user", "10001:10001", "--cap-drop", "ALL",
		"--security-opt", "no-new-privileges", "--read-only",
		"--mount", "type=bind,source="+filepath.Join(e.dir, "data", "home")+",target="+HomeFolder, image), Ask("setup-link")...)})
}

// Ask is the arguments of cyfrd, after its name, that ask it what through
// `admin`, of the home of the container it runs in.
func Ask(what string) []string { return []string{"admin", what, "--description", HomeDescription} }

// The statuses cyfrd ends with that a wait for it reads: exitRefused when it is
// not to be started again until somebody acts (a description, a database or a
// bar it refuses), exitFaulted when it failed, which the next start may not.
const (
	exitRefused = 78
	exitFaulted = 70
)

// sameEnds is how many starts one after another end with the same fault before
// a wait takes the next to end with it too.
const sameEnds = 3

// unreadSteps are the steps cyfrd names where the bytes of a home's database are
// none a release wrote: what it does as it opens, checks or asks one, and the
// table it read (crates/arca/src/open.rs, aside.rs and schema.rs).
var unreadSteps = []string{
	"open", "begin", "commit", "integrity_check", "foreign_key_check", "quick_check", "sqlite_schema", "views",
	"blobs", "leases", "migrations", "outbox", "server_meta", "storage_reserve",
}

// unreadWords are how cyfrd says so, and unreadWhole such a sentence alone.
var (
	unreadWords = `(` + strings.Join(unreadSteps, "|") + `) read what no release wrote`
	unreadIn    = regexp.MustCompile(`(^|[^\w./-])` + unreadWords + `($|\W)`)
	unreadWhole = regexp.MustCompile(`^` + unreadWords + `$`)
)

// DatabaseUnread begins the reason a start fails of a CYFR whose database does
// not read, which no other start mends.
const DatabaseUnread = "CYFR's database, data/home/home.db, is damaged"

// SaysUnread is whether said, what cyfrd ended with, is that its database's
// bytes are none a release wrote: that sentence, whole, and nothing beside it.
func SaysUnread(said string) bool { return unreadWhole.MatchString(said) }

// TellsUnread is whether text, a reason with cyfrd's words somewhere in it, tells
// of such a database, for what is advised of it alone.
func TellsUnread(text string) bool {
	return unreadIn.MatchString(text) || strings.Contains(text, DatabaseUnread)
}

// ofItsLocus begins what cyfrd says of its Locus while it is open, which it is
// whether or not it has one (crates/cyfrd/src/locus.rs).
var ofItsLocus = regexp.MustCompile(`^` + CyfrService + `: (the home is on its Locus$|no Locus is reached: |its Locus )`)

// SaysOfItsLocus is whether a line of cyfrd's log tells of its Locus, and so is
// never why it ended.
func SaysOfItsLocus(line string) bool { return ofItsLocus.MatchString(line) }

// lastFault is what the container name of cyfrd ended with in its run from began
// to ended, as its log has it, without the program's name; "" where the log says
// nothing of that run. A run that Docker has begun since is another.
func (e *Engine) lastFault(ctx context.Context, name, began, ended string) string {
	res, err := e.docker.Run(ctx, Call{Args: []string{"logs", "--since", began, "--until", ended, "--tail", "20", name}, Deadline: probeDeadline})
	if err != nil {
		return ""
	}
	said := ""
	for line := range strings.Lines(string(res.Stdout) + "\n" + string(res.Stderr)) {
		line = strings.TrimSpace(line)
		if why, ok := strings.CutPrefix(line, CyfrService+": "); ok && !SaysOfItsLocus(line) {
			said = why
		}
	}
	return said
}

// waitHealthy waits until cyfrd says it is open (`cyfrd admin roster`),
// within limit, answering why it did not, or "". One that ends is started
// again by Docker, and may open the next time; one that refuses its home
// (exitRefused) never does, so it is stopped and the wait ends. So does the
// wait for one that ends with the same fault each time it is started
// (sameEnds), and with nothing else between: it is stopped where its database
// does not read, and left to Docker otherwise.
func (e *Engine) waitHealthy(ctx context.Context, limit time.Duration) string {
	end := e.now().Add(limit)
	last := "it was not found"
	var fault struct {
		at, said string
		times    int
	}
	// stopped stops name and is how the reason goes on: with was, or with why it
	// was not. An end of ctx, which ends the wait alone, does not leave it half
	// done.
	stopped := func(name, was string) string {
		res, err := e.docker.Run(context.WithoutCancel(ctx), Call{Args: []string{"stop", name}, Deadline: StopDeadline})
		if err != nil {
			return ", and could not be stopped (" + e.callFailed("docker stop", err, res.Stderr) + "): `cyfr down` stops it"
		}
		return was
	}
	for {
		cs, err := e.observe(ctx)
		if err != nil {
			last = err.Error()
		} else if name, ok := containerOf(cs, CyfrService); ok {
			res, err := e.docker.Run(ctx, Call{Args: []string{"inspect", "--format", "{{json .State}}", name}, Deadline: probeDeadline})
			var st struct {
				Status     string
				ExitCode   int
				StartedAt  string
				FinishedAt string
			}
			switch {
			case err != nil:
				last = fmt.Sprintf("docker inspect failed (%v)", err)
			case json.Unmarshal(res.Stdout, &st) != nil:
				last = "docker inspect answered what is not its JSON"
			case st.Status != "running" && st.ExitCode == exitRefused:
				return CyfrService + " refused to open this CYFR" + stopped(name, ", and was stopped")
			case st.Status == "exited" || st.Status == "dead":
				return fmt.Sprintf("%s exited with status %d before it was open", CyfrService, st.ExitCode)
			case st.Status != "running":
				last = fmt.Sprintf("it ended with status %d and is started again", st.ExitCode)
				if st.FinishedAt == fault.at {
					break
				}
				said := ""
				if st.ExitCode == exitFaulted {
					said = e.lastFault(ctx, name, st.StartedAt, st.FinishedAt)
				}
				if said == "" || said != fault.said {
					fault.times = 0
				}
				fault.at, fault.said = st.FinishedAt, said
				if fault.times++; said == "" || fault.times < sameEnds {
					break
				}
				if SaysUnread(said) {
					return fmt.Sprintf("%s (%s: %s)%s", DatabaseUnread, CyfrService, said, stopped(name, ", so it was stopped"))
				}
				return fmt.Sprintf("%s ends each time it is started with the same words, %q, and Docker goes on starting it", CyfrService, said)
			default:
				state, err := e.state(ctx, name)
				if state == "open" {
					return ""
				}
				if last = "it is " + state; err != nil {
					last = "it does not say that it is open"
				}
			}
		}
		if !e.now().Before(end) {
			return fmt.Sprintf("%s was not open within %s (%s)", CyfrService, limit, last)
		}
		if err := e.sleep(ctx, ReadsApart); err != nil {
			return err.Error()
		}
	}
}

// rosterLine begins what `cyfrd admin roster` prints.
const rosterLine = "CYFR_ROSTER="

// state is where the home in the container name says it is at: opening, open
// or closing.
func (e *Engine) state(ctx context.Context, name string) (string, error) {
	res, err := e.docker.Run(ctx, Call{Args: append([]string{"exec", name, Cyfrd}, Ask("roster")...), Deadline: probeDeadline})
	if err != nil {
		return "", err
	}
	for line := range bytes.Lines(res.Stdout) {
		if told, ok := bytes.CutPrefix(line, []byte(rosterLine)); ok {
			var roster struct{ State string }
			if err := json.Unmarshal(told, &roster); err != nil {
				return "", err
			}
			return roster.State, nil
		}
	}
	return "", errors.New("it printed no roster")
}
