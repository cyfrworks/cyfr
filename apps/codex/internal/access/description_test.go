// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/repotest"
	"gopkg.in/yaml.v3"
)

// described is the description the last start of h wrote.
func (h *testHome) described() Description {
	h.t.Helper()
	var d Description
	decoder := json.NewDecoder(strings.NewReader(h.fake.st.Description))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&d); err != nil {
		h.t.Fatalf("the description %q: %v", h.fake.st.Description, err)
	}
	return d
}

// set gives .env the values, each over the line that is there or as a new
// one; an empty one takes the line out.
func (h *testHome) set(values map[string]string) {
	h.t.Helper()
	var gone []string
	write := map[string]string{}
	for name, value := range values {
		if value == "" {
			gone = append(gone, name)
		} else {
			write[name] = value
		}
	}
	if err := EditEnvFile(h.e.envPath(), write, gone); err != nil {
		h.t.Fatal(err)
	}
}

func (h *testHome) start() {
	h.t.Helper()
	if rc, err := h.e.Start(bg, "up"); err != nil || rc.Outcome != "ok" {
		h.t.Fatalf("the start answered %+v, %v", rc, err)
	}
}

// heads are .env's settings for each way a CYFR is reached.
var heads = map[string]map[string]string{
	"none, linked": {"CYFR_LINK": "on"},
	"none":         {},
	"domain":       {"CYFR_BROWSER": "domain", "CYFR_HOST": "home.example.com", "CYFR_PUBLIC_URL": "https://home.example.com", "CYFR_LINK": "on"},
	"proxy": {"CYFR_BROWSER": "proxy", "CYFR_HOST": "home.example.com:8443", "CYFR_PUBLIC_URL": "https://home.example.com:8443",
		"CYFR_PROXY_PUBLISH": "127.0.0.1:4001", "CYFR_TRUSTED_PROXY_HOPS": "1"},
	"an operator's own network": {"CYFR_PRIVATE_EGRESS_TARGETS": "models.lan, 10.0.0.7 ,models.lan", "CYFR_DIRECTORY_URL": "https://accounts.example", "CYFR_CERTIFICATE_ROOTS": "roots.pem"},
}

// Every member a description of this cyfr's has is one that
// host_control.json's accepted ones have, of the same kind, so cyfrd knows
// it; and what it must have is there.
func TestDescriptionsAreOnesCyfrdOpensBy(t *testing.T) {
	var vector struct {
		Descriptions []struct {
			Opens       bool           `json:"opens"`
			Description map[string]any `json:"description"`
		} `json:"descriptions"`
	}
	if err := json.Unmarshal(repotest.File(t, "contracts/vectors/host_control.json"), &vector); err != nil {
		t.Fatal(err)
	}
	known := map[string]string{}
	var members func(at string, v any, each func(at, kind string))
	members = func(at string, v any, each func(at, kind string)) {
		each(at, fmt.Sprintf("%T", v))
		switch v := v.(type) {
		case map[string]any:
			for name, held := range v {
				members(at+"."+name, held, each)
			}
		case []any:
			for _, held := range v {
				members(at+"[]", held, each)
			}
		}
	}
	required := map[string]bool{}
	for i, d := range vector.Descriptions {
		if !d.Opens {
			continue
		}
		has := map[string]bool{}
		members("", d.Description, func(at, kind string) { known[at], has[at] = kind, true })
		if i == 0 {
			required = has
		}
		for at := range required {
			if !has[at] && !strings.HasPrefix(at, ".listeners.") {
				t.Fatalf("the least description has %s, and another does not", at)
			}
		}
	}
	for name, values := range heads {
		t.Run(name, func(t *testing.T) {
			h := newHome(t)
			writeFile(t, filepath.Join(h.dir, "roots.pem"), []byte("-----BEGIN CERTIFICATE-----\n"))
			h.set(values)
			h.start()
			var written map[string]any
			if err := json.Unmarshal([]byte(h.fake.st.Description), &written); err != nil {
				t.Fatal(err)
			}
			has := map[string]bool{}
			members("", written, func(at, kind string) {
				has[at] = true
				if known[at] != kind {
					t.Errorf("%s is a %s, and cyfrd knows it as %q", at, kind, known[at])
				}
			})
			for at := range required {
				if !has[at] && !strings.HasPrefix(at, ".listeners.") {
					t.Errorf("it lacks %s", at)
				}
			}
		})
	}
}

// Each way in answers to its own names, and no name is served by two: this
// computer's at the port it is published at, whoever ends TLS at the home's
// socket, and the link service at its own, with the secret it opens its
// channel by. Whoever is invited is told where a browser opens it, which is
// nowhere where it is reached from this computer alone.
func TestTheWaysInOfEachHead(t *testing.T) {
	here := AddressListener{Bind: "172.16.241.130:4000", Hosts: []string{"localhost", "127.0.0.1"}}
	tunnel := &SocketListener{Socket: "/run/cyfr-link/endpoint.sock", Secret: testSecret}
	for name, want := range map[string]HomeListeners{
		"none":         {Proxy: here},
		"none, linked": {Proxy: here, Tunnel: tunnel},
		"domain":       {Proxy: here, Tunnel: tunnel, Home: &SocketListener{Socket: "/run/cyfr-edge/http.sock", Hosts: []string{"home.example.com"}}},
		"proxy":        {Proxy: AddressListener{Bind: here.Bind, Hosts: []string{"localhost", "127.0.0.1", "home.example.com"}}},
	} {
		t.Run(name, func(t *testing.T) {
			h := newHome(t)
			h.set(heads[name])
			h.start()
			got, _ := json.Marshal(h.described().Listeners)
			if want, _ := json.Marshal(want); string(got) != string(want) {
				t.Errorf("the listeners are\n%s, want\n%s", got, want)
			}
			var ways *HomeWays
			if at := map[string]string{"domain": "https://home.example.com", "proxy": "https://home.example.com:8443"}[name]; at != "" {
				ways = &HomeWays{Browser: at}
			}
			if told := h.described().Ways; !reflect.DeepEqual(told, ways) {
				t.Errorf("the ways it tells are %+v, want %+v", told, ways)
			}
			if trusted := h.described().TrustedProxies; !slices.Equal(trusted, []string{"172.16.241.129"}) {
				t.Errorf("it trusts %v, not the gateway this machine comes by", trusted)
			}
			served := map[string]bool{}
			d := h.described().Listeners
			for _, hosts := range [][]string{d.Proxy.Hosts, hostsOf(d.Home), hostsOf(d.Tunnel)} {
				for _, host := range hosts {
					if served[host] {
						t.Errorf("%s is served by two listeners, which cyfrd refuses", host)
					}
					served[host] = true
				}
			}
		})
	}
}

// The tunnel's listener is told no name, and no other is told one that a link
// leads to: the home knows that name itself, and answers by the tunnel to it
// alone. Whoever comes to one of this machine's own names is taken for somebody
// at it, whose work goes on while their account cannot be read: by the name
// alone, in crates/prima/src/net.rs (is_this_computer). Told here, such a name
// would let anybody pass for them who comes by the link.
func TestTheTunnelsListenerIsToldNoName(t *testing.T) {
	for name, values := range heads {
		t.Run(name, func(t *testing.T) {
			h := newHome(t)
			writeFile(t, filepath.Join(h.dir, "roots.pem"), []byte("-----BEGIN CERTIFICATE-----\n"))
			linked := maps.Clone(values)
			linked["CYFR_LINK"] = "on"
			h.set(linked)
			h.start()
			var written struct {
				Listeners map[string]struct {
					Hosts []string `json:"hosts"`
				} `json:"listeners"`
			}
			if err := json.Unmarshal([]byte(h.fake.st.Description), &written); err != nil {
				t.Fatal(err)
			}
			tunnel, on := written.Listeners["tunnel"]
			if !on || tunnel.Hosts != nil {
				t.Errorf("the tunnel's listener is there: %t, and is told %v", on, tunnel.Hosts)
			}
			for way, listener := range written.Listeners {
				if slices.ContainsFunc(listener.Hosts, func(host string) bool { return strings.HasPrefix(host, "h-") }) {
					t.Errorf("%s is told a name by the link: %v", way, listener.Hosts)
				}
			}
		})
	}
}

func hostsOf(l *SocketListener) []string {
	if l == nil {
		return nil
	}
	return l.Hosts
}

// The home and its Locus are told the one secret the two hold alike, the home
// where each role of its Locus is, whatever else .env sets, and the teller
// allows the private hosts and the authorities the home does.
func TestWhatTheHomeAndItsNeighboursHoldAlike(t *testing.T) {
	h := newHome(t)
	writeFile(t, filepath.Join(h.dir, "roots.pem"), []byte("a certificate\n"))
	h.set(heads["an operator's own network"])
	h.start()
	d := h.described()
	locus, _ := json.Marshal(d.Locus)
	if want, _ := json.Marshal(HomeLocus{
		Address: "locus:4200", Service: "wrk_locus", Identities: "/run/cyfr-locus/locus.json", Secret: testRoot,
		Builds: "locus:4100", Backends: "locus:4101",
	}); string(locus) != string(want) {
		t.Errorf("Locus is %s, want %s", locus, want)
	}
	if d.HomeID != testInstance || d.Directory != "https://accounts.example" || !slices.Equal(d.DirectoryRoots, []string{"a certificate\n"}) {
		t.Errorf("the home is %+v", d)
	}
	if want := `{"private_hosts":["models.lan","10.0.0.7"],"certificate_roots":["a certificate\n"]}`; h.fake.st.Policy != want || !slices.Equal(d.PrivateHosts, []string{"models.lan", "10.0.0.7"}) {
		t.Errorf("the policy is %s, and the home allows %v", h.fake.st.Policy, d.PrivateHosts)
	}
	h.set(map[string]string{"LOCUS_RUNTIME_SERVICE_ID": "wrk_mine", RootsVar: "", privateVar: "", directoryVar: ""})
	h.start()
	if d := h.described(); d.Locus.Builds != "locus:4100" || d.Locus.Backends != "locus:4101" || d.Locus.Service != "wrk_mine" || d.Directory != DefaultDirectory || d.PrivateHosts != nil {
		t.Errorf("with nothing more allowed the home is %+v", d)
	}
	if h.fake.st.Policy != `{"private_hosts":[],"certificate_roots":[]}` {
		t.Errorf("what was allowed is still: %s", h.fake.st.Policy)
	}
}

// notThere is what this system says of name, by which nothing is there: its own
// words, without the path. Windows has others for a file that is missing than
// for the folder it would be in.
func notThere(t *testing.T, name string) string {
	t.Helper()
	_, err := os.ReadFile(filepath.Join(t.TempDir(), filepath.FromSlash(name)))
	at := (*fs.PathError)(nil)
	if !errors.As(err, &at) || !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("reading what is not there answered %v", err)
	}
	return at.Err.Error()
}

// What cannot be told to a home is refused before anything is written or
// started, by the setting that says it.
func TestSettingsNoHomeIsDescribedBy(t *testing.T) {
	proxy := func(trust map[string]string) map[string]string {
		values := maps.Clone(heads["proxy"])
		maps.Copy(values, trust)
		return values
	}
	for name, c := range map[string]struct {
		values map[string]string
		says   string
	}{
		"a keyring":                      {map[string]string{"CYFR_CRYPTO_KEYRING": "{}"}, "CYFR_CRYPTO_KEYRING is set in .env, but CYFR's keys are never read from there"},
		"what nothing reads":             {map[string]string{"CYFR_DATA_PATH": "data", "CYFR_STORAGE": "s3"}, ".env sets CYFR_DATA_PATH, CYFR_STORAGE, which CYFR does not know"},
		"no id":                          {map[string]string{InstanceVar: ""}, "Put the line CYFR_INSTANCE_ID=<the id> back: the .env of each backup in backups/ has it, and data/home/home.json has it as home_id"},
		"an id of no CYFR's":             {map[string]string{InstanceVar: "../../teller"}, ".env has a CYFR_INSTANCE_ID that is not a CYFR's"},
		"no root":                        {map[string]string{runtimeVar: ""}, ".env has no CYFR_LOCUS_RUNTIME_ROOT"},
		"half a root":                    {map[string]string{runtimeVar: testRoot[:32]}, "CYFR_LOCUS_RUNTIME_ROOT in .env is not 64 hexadecimal digits"},
		"a link and no secret":           {map[string]string{"CYFR_LINK": "on", "CYFR_LINK_SECRET": ""}, ".env has no CYFR_LINK_SECRET"},
		"a link's secret in capitals":    {map[string]string{"CYFR_LINK": "on", "CYFR_LINK_SECRET": strings.ToUpper(testSecret)}, "CYFR_LINK_SECRET in .env is not 64 lowercase hexadecimal digits"},
		"a range of private hosts":       {map[string]string{privateVar: "10.0.0.0/8"}, "lists a range of addresses"},
		"authorities that are not there": {map[string]string{RootsVar: "nowhere.pem"}, "nowhere.pem: " + notThere(t, "nowhere.pem") + ")"},
		"a domain's port that is none":   {map[string]string{HTTPSPortVar: "a-key-on-the-wrong-line"}, "CYFR_HTTPS_PORT in .env is not a port"},
		"an address half in brackets":    {map[string]string{HTTPPortVar: "[::1:8080"}, "CYFR_HTTP_PORT in .env is not a port"},
		"an address closed alone":        {map[string]string{HTTPPortVar: "127.0.0.1]:80"}, "CYFR_HTTP_PORT in .env is not a port"},
		"an address in two brackets":     {map[string]string{HTTPSPortVar: "[[::1]]:8443"}, "CYFR_HTTPS_PORT in .env is not a port"},
		"authorities by no path":         {map[string]string{RootsVar: "./a-key-on/the-wrong-line="}, "CYFR_CERTIFICATE_ROOTS names a file that could not be read (" + notThere(t, "no-folder/of-this-name") + ")"},
		"two proxies":                    {proxy(map[string]string{"CYFR_TRUSTED_PROXY_HOPS": "2"}), "access_setting_invalid key=CYFR_TRUSTED_PROXY_HOPS value=2"},
	} {
		t.Run(name, func(t *testing.T) {
			h := newHome(t)
			h.set(c.values)
			_, err := h.e.Start(bg, "up")
			if err == nil || !strings.Contains(err.Error(), c.says) {
				t.Fatalf("the start answered %v, want %q", err, c.says)
			}
			for _, secret := range []string{testSecret, testRoot, "a-key-on", "the-wrong-line"} {
				if strings.Contains(strings.ToLower(err.Error()), secret) {
					t.Errorf("it says a key: %v", err)
				}
			}
			for _, call := range h.fake.calls() {
				if call.Args[0] == "run" || slices.Contains(call.Args, "up") {
					t.Errorf("it ran %s", call)
				}
			}
		})
	}
}

// .env.example has every setting there is and no other, and each keeps its
// place in a first run's .env.
func TestEverySettingIsInTheExample(t *testing.T) {
	example := string(repotest.File(t, ".env.example"))
	named := map[string]bool{}
	for _, m := range regexp.MustCompile(`(?m)^#? ?([A-Z][A-Z0-9_]+)=`).FindAllStringSubmatch(example, -1) {
		named[m[1]] = true
	}
	// cyfr restore's own, for as long as it runs.
	written := map[string]bool{"CYFR_RESTORE_INCOMPLETE": true}
	for _, h := range []Head{{Browser: BrowserTailnet, Host: "h", NodeID: "n", PublicURL: "u"}, {Browser: BrowserProxy, Publish: "p"}} {
		for _, k := range envKeys {
			if k.value(h) != "" && !named[k.name] {
				written[k.name] = true // written by cyfr access, with the kind it is of
			}
		}
	}
	for _, name := range settings {
		if !named[name] && !written[name] {
			t.Errorf(".env.example does not have %s", name)
		}
	}
	for name := range named {
		if strings.HasPrefix(name, "CYFR_") && !slices.Contains(settings, name) {
			t.Errorf(".env.example has %s, which nothing reads", name)
		}
	}
}

// The configuration a start runs publishes the home on this machine's
// loopback alone, and is another as soon as what the home or its teller is
// started with is, so that compose makes that container again and no other.
func TestTheStackIsPublishedHereAndFollowsItsDescription(t *testing.T) {
	h := newHome(t)
	read := func() fakeConfig {
		t.Helper()
		if _, err := h.e.ComposeArgs(bg, h.head(), "ps"); err != nil {
			t.Fatal(err)
		}
		data, err := os.ReadFile(filepath.Join(h.dir, resolvedName(h.head().Digest())))
		if err != nil {
			t.Fatal(err)
		}
		var c fakeConfig
		if err := yaml.Unmarshal(data, &c); err != nil {
			t.Fatal(err)
		}
		return c
	}
	label := func(c fakeConfig, service string) any { return c.Services[service].Labels[digestLabel] }
	first := read()
	if want := []fakePort{{Target: 4000, HostIP: "127.0.0.1", Published: "4000", Protocol: "tcp"}}; !slices.Equal(first.Services["cyfrd"].Ports, want) {
		t.Errorf("it is published at %+v", first.Services["cyfrd"].Ports)
	}
	if again := read(); label(again, "cyfrd") != label(first, "cyfrd") || label(first, "cyfrd") == nil {
		t.Error("the same home is described as another")
	}
	h.set(map[string]string{privateVar: "models.lan"})
	allowed := read()
	if label(allowed, "cyfrd") == label(first, "cyfrd") || label(allowed, "teller") == label(first, "teller") {
		t.Error("a host the operator allows makes neither again")
	}
	h.set(map[string]string{serviceIDVar: "wrk_mine"})
	if named := read(); label(named, "cyfrd") == label(allowed, "cyfrd") || label(named, "teller") != label(allowed, "teller") {
		t.Error("another name of the Locus's runtime makes the teller again, or the home not")
	}
	h.set(map[string]string{"CYFR_PORT": "4100", "CYFR_BROWSER": "proxy", "CYFR_HOST": "home.example.com", "CYFR_PUBLIC_URL": "https://home.example.com", "CYFR_PROXY_PUBLISH": "127.0.0.2:5001", "CYFR_TRUSTED_PROXY_HOPS": "1"})
	if want := []fakePort{{4100, "127.0.0.1", "4100", "tcp"}, {4100, "127.0.0.2", "5001", "tcp"}}; !slices.Equal(read().Services["cyfrd"].Ports, want) {
		t.Errorf("with proxy it is published at %+v", read().Services["cyfrd"].Ports)
	}
}

// A compose file of the person's own may publish the home nowhere else: a
// network it is let in from there is believed about who it forwards for.
func TestNoOtherPublicationStands(t *testing.T) {
	for name, override := range map[string]string{
		"every address":     "services:\n  cyfrd:\n    ports:\n      - \"4000:4000\"\n",
		"another port":      "services:\n  cyfrd:\n    ports:\n      - \"127.0.0.1:5000:4000\"\n",
		"a port of its own": "services:\n  cyfrd:\n    ports:\n      - \"127.0.0.1:4300:4300\"\n",
		"over UDP as TCP":   "services:\n  cyfrd:\n    ports:\n      - \"127.0.0.1:4000:4000/udp\"\n",
	} {
		t.Run(name, func(t *testing.T) {
			h := newHome(t)
			writeFile(t, filepath.Join(h.dir, "docker-compose.override.yml"), []byte(override))
			if err := h.e.CheckStack(bg); err == nil || !strings.Contains(err.Error(), "published only on this machine's own loopback") {
				t.Errorf("CheckStack answered %v", err)
			}
		})
	}
	c := config{}
	if err := yaml.Unmarshal([]byte("services:\n  cyfrd:\n    network_mode: host\n"), &c); err != nil {
		t.Fatal(err)
	}
	if err := checkPublished(c, Head{Browser: BrowserNone, Port: 4000}); err == nil || !strings.Contains(err.Error(), "network_mode: host") {
		t.Errorf("a cyfrd in the host's network answered %v", err)
	}
}

// A stack without a fixed address, a gateway or a Locus's network cannot be
// described, and says which.
func TestAStackThatFixesNoAddressIsRefused(t *testing.T) {
	for name, c := range map[string]struct{ from, to, says string }{
		"its own":  {"        ipv4_address: 172.16.241.130\n", "", "no address of cyfrd on its default network"},
		"the way":  {"          gateway: 172.16.241.129\n", "", "no gateway of its default network"},
		"Locus's":  {"        ipv4_address: 172.16.241.2\n", "        aliases: [home]\n", "no address of cyfrd on the locus network"},
		"no cyfrd": {"  cyfrd:\n    <<", "  other:\n    <<", "has no cyfrd service"},
	} {
		t.Run(name, func(t *testing.T) {
			h := newHome(t)
			stack := string(repotest.Stack(t))
			changed := strings.Replace(stack, c.from, c.to, 1)
			if changed == stack {
				t.Fatalf("the stack has no %q", c.from)
			}
			writeFile(t, filepath.Join(h.dir, "docker-compose.yml"), []byte(changed))
			if err := h.e.CheckStack(bg); err == nil || !strings.Contains(err.Error(), c.says) {
				t.Errorf("CheckStack answered %v, want %q", err, c.says)
			}
		})
	}
}

// A start writes what CYFR is started with before CYFR starts, by a
// container that is on no network and reads the keys on its standard input
// alone, and answers once whether the home is new.
func TestAStartPlacesTheHomeFirst(t *testing.T) {
	h := newHome(t)
	if fresh, err := h.e.PlaceHome(bg); err != nil || !fresh {
		t.Fatalf("a new home answered %v, %v", fresh, err)
	}
	h.start()
	calls := h.fake.calls()
	placed := slices.IndexFunc(calls, func(c fakeCall) bool { return c.Args[0] == "run" })
	up := slices.IndexFunc(calls, func(c fakeCall) bool { return slices.Contains(c.Args, "up") })
	if placed < 0 || up < placed {
		t.Fatalf("CYFR started before its description was written: %v", calls)
	}
	args := strings.Join(calls[placed].Args, " ")
	for _, want := range []string{"--ulimit core=1:1", "--network none", "--read-only", "--cap-drop ALL", "source=" + filepath.Join(h.dir, "data") + ",target=/place"} {
		if !strings.Contains(args, want) {
			t.Errorf("it ran without %s: %s", want, args)
		}
	}
	if strings.Contains(args, testRoot) || strings.Contains(args, testSecret) {
		t.Error("a key is on its command line")
	}
	if want := `{"memory_bytes":null,"processors":null,"secret":"` + testRoot + `","v":1}`; h.fake.st.Known != want || h.fake.st.KnownAs != testInstance {
		t.Errorf("its Locus knows %q by %s, want %q by %s", h.fake.st.KnownAs, h.fake.st.Known, testInstance, want)
	}
	if fresh, err := h.e.PlaceHome(bg); err != nil || fresh {
		t.Errorf("a home that ran answered %v, %v", fresh, err)
	}
	h.unlock()
	if _, err := h.e.PlaceHome(bg); err == nil {
		t.Error("it wrote without the lock")
	}
}

// anotherRelease gives the home the stack of a release whose home does not
// dial its Locus, and the description that release's cyfr wrote.
func (h *testHome) anotherRelease() (told string) {
	h.t.Helper()
	h.start()
	stack := string(repotest.Stack(h.t))
	before := strings.Replace(stack, "      - ./data/locus/public:"+identitiesFolder+":ro\n", "", 1)
	if before == stack {
		h.t.Fatalf("the stack gives cyfrd nothing at %s", identitiesFolder)
	}
	writeFile(h.t, filepath.Join(h.dir, "docker-compose.yml"), []byte(before))
	var d Description
	if err := json.Unmarshal([]byte(h.fake.st.Description), &d); err != nil {
		h.t.Fatal(err)
	}
	d.Locus = nil
	said, err := json.Marshal(d)
	if err != nil {
		h.t.Fatal(err)
	}
	told = strings.TrimSuffix(string(said), "}") + `,"locus":{"worker":"http://locus:4200","host_api":"http://172.16.241.2:4300","secret":"` + testRoot + `"}}`
	h.fake.st.Description, h.fake.st.Known, h.fake.st.KnownAs = told, "", ""
	return told
}

// A CYFR whose stack is another release's, which an update that failed before
// its switch starts again and `cyfr up` does once the program alone was
// updated, is told what its own release's cyfr told it, to the byte; what of
// it is this cyfr's to say changes with .env, and what that release says of
// its Locus never does.
func TestAnotherReleasesHomeIsToldWhatItWas(t *testing.T) {
	h := newHome(t)
	told := h.anotherRelease()
	h.start()
	if h.fake.st.Description != told {
		t.Errorf("it is told\n%s\nand was\n%s", h.fake.st.Description, told)
	}
	if h.fake.st.KnownAs != "" {
		t.Error("a file was made for a Locus that reads none")
	}
	h.set(map[string]string{privateVar: "models.lan"})
	h.start()
	now := h.fake.st.Description
	if !strings.Contains(now, `"private_hosts":["models.lan"]`) || !strings.HasSuffix(now, told[strings.Index(told, `,"locus":`):]) {
		t.Errorf("with a host allowed it is told\n%s", now)
	}
}

// Where nothing says what another release's home was told, it is not started
// under a description of this one's, and no key is in why.
func TestAnotherReleasesHomeThatWasNeverToldDoesNotStart(t *testing.T) {
	for name, there := range map[string]string{"no description": "", "one of nothing": "{", "one without its Locus": `{"version":1}`} {
		t.Run(name, func(t *testing.T) {
			h := newHome(t)
			h.anotherRelease()
			h.fake.st.Description = there
			began := len(h.fake.calls())
			_, err := h.e.Start(bg, "up")
			if err == nil || !strings.Contains(err.Error(), "docker-compose.yml is another release's, and CYFR has never started on that release completely") || strings.Contains(err.Error(), testRoot) {
				t.Fatalf("the start answered %v", err)
			}
			for _, call := range h.fake.calls()[began:] {
				if slices.Contains(call.Args, "up") || slices.Contains(call.Args, placeScript) {
					t.Errorf("it ran %s", call)
				}
			}
			if h.fake.st.Description != there {
				t.Errorf("it was told %s", h.fake.st.Description)
			}
		})
	}
}

// What Locus knows the home by is written as the contract has it.
func TestTheHomeIsKnownToItsLocusAsTheContractHasIt(t *testing.T) {
	var vector struct {
		Homes []struct {
			Text   string `json:"text"`
			Secret string `json:"secret_hex"`
		} `json:"homes"`
	}
	if err := json.Unmarshal(repotest.Vector(t, "locus_homes.json"), &vector); err != nil || len(vector.Homes) == 0 {
		t.Fatalf("the vector file has no home: %v", err)
	}
	for _, home := range vector.Homes {
		h := newHome(t)
		h.set(map[string]string{runtimeVar: strings.ToUpper(home.Secret)})
		h.start()
		if h.fake.st.Known != home.Text || h.described().Locus.Secret != home.Secret {
			t.Errorf("its Locus knows it by %s, want %s, and it is told %s", h.fake.st.Known, home.Text, h.described().Locus.Secret)
		}
	}
}

// A home that says it is open is ready. One that ends is waited for while
// Docker starts it again, and one that refuses its home never opens: it is
// stopped, and the wait ends at once.
func TestWaitingForTheHomeToOpen(t *testing.T) {
	for _, c := range []struct {
		name, state string
		exit        int
		says        string
		stopped     bool
	}{
		{"refused, and started again", "restarting", 78, "cyfrd refused to open this CYFR, and was stopped", true},
		{"refused, and left", "exited", 78, "cyfrd refused to open this CYFR, and was stopped", true},
		{"its teller silent", "restarting", 75, "cyfrd was not open within 3m0s (it ended with status 75 and is starting again)", false},
		{"left", "exited", 1, "cyfrd exited with status 1 before it was open", false},
	} {
		t.Run(c.name, func(t *testing.T) {
			h := newHome(t)
			stopped := false
			h.fake.hook = func(_ context.Context, call *fakeCall) *fakeAnswer {
				switch call.Args[0] {
				case "inspect":
					return &fakeAnswer{Stdout: fmt.Sprintf(`{"Status":%q,"ExitCode":%d}`, c.state, c.exit)}
				case "stop":
					stopped = stopped || slices.Contains(call.Args, cyfrName)
				}
				return nil
			}
			before := h.clock.Now()
			_, err := h.e.Start(bg, "up")
			if err == nil || !strings.Contains(err.Error(), c.says) {
				t.Fatalf("the start answered %v, want %q", err, c.says)
			}
			if stopped != c.stopped {
				t.Errorf("stopped %v, want %v", stopped, c.stopped)
			}
			if waited := h.clock.Now().Sub(before); (c.exit == 78) != (waited < HealthDeadline) && c.exit != 1 {
				t.Errorf("it waited %s", waited)
			}
		})
	}
}

// unread is what cyfrd says of a database whose first bytes are none of SQLite's.
const unread = "open read what no release wrote"

// A path of certificates is said as it is only where .env writes it out: one that
// another setting is put into is not, whatever space stands around it and whoever
// has the setting, .env or the shell.
func TestCertificatesAreSaidWhereEnvWritesThemOut(t *testing.T) {
	t.Setenv("TEST_VALUE", "from-the-shell")
	for line, says := range map[string]bool{
		`CYFR_CERTIFICATE_ROOTS=certs/roots.pem`:                                                    true,
		`CYFR_CERTIFICATE_ROOTS=" certs/roots.pem "`:                                                true,
		`CYFR_CERTIFICATE_ROOTS=" certs/$TEST_VALUE/roots.pem "`:                                    false,
		`export CYFR_CERTIFICATE_ROOTS="	certs/${TEST_VALUE}/roots.pem"`:                            false,
		`CYFR_CERTIFICATE_ROOTS=${TEST_VALUE:+certs/}roots.pem`:                                     false,
		"KEY=a-runtime-key\nCYFR_CERTIFICATE_ROOTS=\" certs/${KEY}/roots.pem \"":                    false,
		"KEY=a-runtime-key\nCYFR_CERTIFICATE_ROOTS=\" certs/a-runtime-key/roots.pem \"":             false,
		"CYFR_CERTIFICATE_ROOTS=$TEST_VALUE\nCYFR_CERTIFICATE_ROOTS=certs/from-the-shell/roots.pem": false,
	} {
		dir := t.TempDir()
		writeFile(t, filepath.Join(dir, ".env"), []byte(line+"\n"))
		values, err := ReadEnvValues(filepath.Join(dir, ".env"))
		if err != nil {
			t.Fatal(err)
		}
		if got := SaysRoots(dir, values[RootsVar]); got != says {
			t.Errorf("%s: %q is said: %v, want %v", line, values[RootsVar], got, says)
		}
		if said := NewRedactor(dir).Text(RootsFile(dir, values)); !says && strings.Contains(said, "from-the-shell") {
			t.Errorf("%s: it is redacted as %q", line, said)
		}
	}
	// The line tells, whatever it came to when it was read.
	dir := t.TempDir()
	writeFile(t, filepath.Join(dir, ".env"), []byte("CYFR_CERTIFICATE_ROOTS=\" certs/$TEST_VALUE/roots.pem \"\n"))
	if SaysRoots(dir, "certs/what-it-was-before/roots.pem") {
		t.Error("a path that another setting is put into is said once the setting is another")
	}
}

// The statuses cyfrd is told by are those it ends with.
func TestTheStatusesCyfrdEndsWithAreItsOwn(t *testing.T) {
	var vector struct {
		Ends []struct {
			Why  string
			Code int
		}
	}
	if err := json.Unmarshal(repotest.Vector(t, "host_control.json"), &vector); err != nil {
		t.Fatal(err)
	}
	here := map[string]int{"panicked": ExitFaulted, "held": ExitHeld, "description_refused": ExitRefused}
	for _, end := range vector.Ends {
		if code, goneBy := here[end.Why]; goneBy && code != end.Code {
			t.Errorf("one that is %s ends with %d, and %d is gone by", end.Why, end.Code, code)
		}
		delete(here, end.Why)
	}
	if len(here) != 0 {
		t.Errorf("cyfrd has no end that is %v", here)
	}
}

// A home dials Locus's roles where its image has them.
func TestLocusIsDialedAtItsOwnPorts(t *testing.T) {
	var vector struct {
		Roles []struct {
			Name string
			Port int
		}
	}
	if err := json.Unmarshal(repotest.Vector(t, "locus_roles.json"), &vector); err != nil {
		t.Fatal(err)
	}
	here := map[string]int{"runtime": runtimePort, "builds": buildsPort, "backends": backendsPort}
	for _, role := range vector.Roles {
		if here[role.Name] != role.Port {
			t.Errorf("the %s is at %d, and dialed at %d", role.Name, role.Port, here[role.Name])
		}
		delete(here, role.Name)
	}
	if len(here) != 0 {
		t.Errorf("no role is at %v", here)
	}
}

// Every step at which cyfrd may find a database unread is one that is read here,
// by its own source, so that none it says is taken for a fault of another kind.
func TestEveryStepCyfrdNamesIsRead(t *testing.T) {
	arca := func(name string) string { return string(repotest.File(t, "crates/arca/src/"+name)) }
	if !strings.Contains(arca("error.rs"), `Self::Corrupt { statement } => write!(f, "{statement} read what no release wrote")`) {
		t.Error("cyfrd says it otherwise now")
	}
	named := map[string]bool{}
	for _, name := range []string{"open.rs", "aside.rs"} {
		source, _, _ := strings.Cut(arca(name), "\nmod tests {")
		for _, found := range regexp.MustCompile(`(?:stopped|corrupt)\("(\w+)"\)|statement: "(\w+)"`).FindAllStringSubmatch(source, -1) {
			named[found[1]+found[2]] = true
		}
	}
	_, tables, _ := strings.Cut(arca("schema.rs"), "const ARCA_TABLES: &[&str] = &[")
	tables, _, _ = strings.Cut(tables, "];")
	for _, found := range regexp.MustCompile(`"(\w+)"`).FindAllStringSubmatch(tables, -1) {
		named[found[1]] = true
	}
	if len(named) < 10 || !named["integrity_check"] || !named["outbox"] {
		t.Fatalf("the steps read of the source are %v", named)
	}
	for step := range named {
		if !SaysUnread(step + " read what no release wrote") {
			t.Errorf("cyfrd may name %q, which is not read", step)
		}
	}
	for _, step := range unreadSteps {
		if !named[step] {
			t.Errorf("cyfrd names no %q", step)
		}
	}
}

// What is near such a sentence is none: a part of it, another's word that ends as
// one of its, and one with anything before or after it.
func TestOnlyAWholeSentenceSaysUnread(t *testing.T) {
	for _, said := range []string{"read what no release wrote", "misread what no release wrote", "reopen read what no release wrote", "step read what no release wrote",
		unread + ")", unread + ".", unread + "\n", " " + unread, "/srv/cyfr/home/home.db: " + unread, unread + ": and more", "Open read what no release wrote", ""} {
		if SaysUnread(said) {
			t.Errorf("%q is taken for it", said)
		}
	}
	for text, tells := range map[string]bool{"(cyfrd: " + unread + "), so": true, "status 70: " + unread + ").": true, DatabaseUnread + ".": true, "misread what no release wrote": false, "reopen read what no release wrote": false, "read what no release wrote": false} {
		if TellsUnread(text) != tells {
			t.Errorf("%q tells of it: %v, want %v", text, !tells, tells)
		}
	}
}

// A home that ends with the same fault each time Docker starts it opens no
// more the fourth time, and the wait for it ends there. One whose database does
// not read is stopped. One that ends otherwise each time, or that was looked at
// twice after one end, is waited for.
func TestAHomeThatEndsAlikeEachTimeIsNotWaitedFor(t *testing.T) {
	for _, c := range []struct {
		name    string
		said    func(start int) string
		looks   int // how often each end is looked at
		says    string
		stopped bool
	}{
		{"a database that does not read", func(int) string { return unread }, 1, DatabaseUnread + " (cyfrd: " + unread + "), so it was stopped", true},
		{"looked at five times each", func(int) string { return unread }, 5, DatabaseUnread, true},
		{"another fault", func(int) string { return "the disk is full" }, 1, `cyfrd ends each time it is started, saying "the disk is full", and Docker keeps starting it`, false},
		{"a fault that is another each time", func(start int) string { return fmt.Sprintf("fault %d", start) }, 1, "within 3m0s (it ended with status 70 and is starting again)", false},
		{"a fault once more after another end", nil, 1, "within 3m0s (it ended with status", false},
		{"a fault that says nothing", func(int) string { return "" }, 1, "within 3m0s (it ended with status 70 and is starting again)", false},
	} {
		t.Run(c.name, func(t *testing.T) {
			h := newHome(t)
			looks, stopped := 0, false
			status, said := 70, c.said
			h.fake.hook = func(_ context.Context, call *fakeCall) *fakeAnswer {
				switch call.Args[0] {
				case "inspect":
					looks++
					if c.said == nil {
						// Every other start ends as one whose teller is silent.
						status, said = 70+5*(looks%2), func(int) string { return unread }
					}
					return &fakeAnswer{Stdout: fmt.Sprintf(`{"Status":"restarting","ExitCode":%d,"StartedAt":"run-%d","FinishedAt":"end-%d"}`, status, (looks-1)/c.looks, (looks-1)/c.looks)}
				case "logs":
					// Each run is read from its own beginning to its own end.
					start := (looks - 1) / c.looks
					if want := []string{"logs", "--since", fmt.Sprintf("run-%d", start), "--until", fmt.Sprintf("end-%d", start), "--tail", "20", cyfrName}; !slices.Equal(call.Args, want) {
						t.Errorf("the log is read by %q, want %q", call.Args, want)
					}
					said := said(start)
					if said == "" {
						return &fakeAnswer{Stderr: "a line of no program's\n"}
					}
					return &fakeAnswer{Stderr: "cyfrd: what an earlier start said\ncyfrd: " + said + "\n"}
				case "stop":
					stopped = stopped || slices.Contains(call.Args, cyfrName)
				}
				return nil
			}
			before := h.clock.Now()
			_, err := h.e.Start(bg, "up")
			if err == nil || !strings.Contains(err.Error(), c.says) {
				t.Fatalf("the start answered %v, want %q", err, c.says)
			}
			if stopped != c.stopped {
				t.Errorf("stopped %v, want %v", stopped, c.stopped)
			}
			if waited := h.clock.Now().Sub(before); strings.Contains(c.says, "within") != (waited >= HealthDeadline) {
				t.Errorf("it waited %s", waited)
			}
		})
	}
}

// What a run that Docker began meanwhile says is no part of the one that ended:
// two starts that ended with one fault, and a third that ended otherwise while
// the fourth has said it by the time the log is read, are not three alike.
func TestAFaultIsReadFromItsOwnRun(t *testing.T) {
	h := newHome(t)
	looks := 0
	h.fake.hook = func(_ context.Context, call *fakeCall) *fakeAnswer {
		switch {
		case looks > 3:
		case call.Args[0] == "inspect":
			if looks++; looks > 3 {
				return nil
			}
			return &fakeAnswer{Stdout: fmt.Sprintf(`{"Status":"restarting","ExitCode":70,"StartedAt":"2026-12-28T00:00:%d1Z","FinishedAt":"2026-12-28T00:00:%d2Z"}`, looks, looks)}
		case call.Args[0] == "logs":
			lines := map[string]string{"2026-12-28T00:00:115Z": unread, "2026-12-28T00:00:215Z": unread, "2026-12-28T00:00:315Z": "the disk is full", "2026-12-28T00:00:415Z": unread}
			at := func(flag string) string { return call.Args[slices.Index(call.Args, flag)+1] }
			said := ""
			for _, when := range slices.Sorted(maps.Keys(lines)) {
				if when >= at("--since") && when <= at("--until") {
					said += "cyfrd: " + lines[when] + "\n"
				}
			}
			return &fakeAnswer{Stderr: said}
		case call.Args[0] == "stop" && slices.Contains(call.Args, cyfrName):
			t.Error("CYFR was stopped")
		}
		return nil
	}
	h.start()
}

// A home that could not be stopped is not said to be: what stops it is.
func TestAStopThatFailsIsSaid(t *testing.T) {
	for name, c := range map[string]struct {
		exit int
		says string
	}{
		"a damaged database": {70, DatabaseUnread + " (cyfrd: " + unread + "), and could not be stopped (docker stop failed"},
		"a home refused":     {78, "cyfrd refused to open this CYFR, and could not be stopped (docker stop failed"},
	} {
		t.Run(name, func(t *testing.T) {
			h := newHome(t)
			looks := 0
			h.fake.hook = func(_ context.Context, call *fakeCall) *fakeAnswer {
				switch call.Args[0] {
				case "inspect":
					looks++
					return &fakeAnswer{Stdout: fmt.Sprintf(`{"Status":"restarting","ExitCode":%d,"FinishedAt":"end-%d"}`, c.exit, looks)}
				case "logs":
					return &fakeAnswer{Stderr: "cyfrd: " + unread + "\n"}
				case "stop":
					return &fakeAnswer{Stderr: "permission denied\n", Code: 1}
				}
				return nil
			}
			_, err := h.e.Start(bg, "up")
			if err == nil || !strings.Contains(err.Error(), c.says) || !strings.HasSuffix(err.Error(), "`cyfr down` stops it") {
				t.Fatalf("the start answered %v, want %q", err, c.says)
			}
		})
	}
}

// One end looked at again and again is one: a home that ended once, on a
// database that did not read then, and opens on its next start is ready.
func TestOneEndOfAHomeIsCountedOnce(t *testing.T) {
	h := newHome(t)
	looks := 0
	h.fake.hook = func(_ context.Context, call *fakeCall) *fakeAnswer {
		switch {
		case looks > 2*sameEnds:
		case call.Args[0] == "inspect":
			looks++
			return &fakeAnswer{Stdout: `{"Status":"restarting","ExitCode":70,"FinishedAt":"2026-12-28T00:00:01Z"}`}
		case call.Args[0] == "logs":
			return &fakeAnswer{Stderr: "cyfrd: " + unread + "\n"}
		}
		return nil
	}
	h.start()
}

// With no address there is no proxy to trust: a change to none takes the trust
// out of .env, says so before it does, and the next proxy has to state its own.
func TestNoAddressTrustsNoProxy(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	proxy := Target{Browser: BrowserProxy, Domain: "cyfr.example.com", Hops: "1"}
	if _, err := h.e.Switch(bg, h.request(id(1), proxy, "")); err != nil || !strings.Contains(h.env(), "\nCYFR_TRUSTED_PROXY_HOPS=1\n") {
		t.Fatalf("the switch to a proxy answered %v, and .env is\n%s", err, h.env())
	}
	if p := h.preview(Target{Browser: BrowserNone}, ""); p.Trust != [2]string{"1 proxy", "not set"} {
		t.Errorf("the preview of no address shows the trust %q", p.Trust)
	}
	if _, err := h.e.Switch(bg, h.request(id(2), Target{Browser: BrowserNone}, "")); err != nil || strings.Contains(h.env(), "\nCYFR_TRUSTED_PROXY_") {
		t.Fatalf("the switch to no address answered %v, and .env is\n%s", err, h.env())
	}
	proxy.Hops = ""
	if _, err := h.e.Preview(bg, proxy, ""); refusalCode(err) != "access_proxy_trust_missing" {
		t.Errorf("a proxy that states no trust answered %v", err)
	}
}

// A home's container says which home it was made for: every home of this
// machine's is at an address of the same form.
func TestAContainerSaysWhichHomeItIsOf(t *testing.T) {
	h := newHome(t)
	if _, err := h.e.ComposeArgs(bg, h.head(), "ps"); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(filepath.Join(h.dir, resolvedName(h.head().Digest())))
	if err != nil {
		t.Fatal(err)
	}
	var c fakeConfig
	if err := yaml.Unmarshal(data, &c); err != nil {
		t.Fatal(err)
	}
	if got := c.Services["cyfrd"].Labels[homeLabel]; got != testInstance {
		t.Errorf("cyfrd's container says it is of %v, want %s", got, testInstance)
	}
}

// A setup link is made by cyfrd's own user in a container that has the home's
// folder and nothing else, is on no network, and of which Docker keeps no log.
func TestASetupLinkIsLoggedNowhere(t *testing.T) {
	h := newHome(t)
	if _, err := h.e.MakeSetupLink(bg); err != nil {
		t.Fatal(err)
	}
	calls := h.fake.calls()
	args := strings.Join(calls[len(calls)-1].Args, " ")
	for _, want := range []string{"--rm", "--log-driver none", "--network none", "--read-only", "--cap-drop ALL", "--user 10001:10001",
		"source=" + filepath.Join(h.dir, "data", "home") + ",target=" + HomeFolder} {
		if !strings.Contains(args, want) {
			t.Errorf("it ran without %s: %s", want, args)
		}
	}
	if !strings.HasSuffix(args, " admin setup-link --description "+HomeDescription) || strings.Count(args, "--mount") != 1 || strings.Contains(args, "teller") {
		t.Errorf("it ran %s", args)
	}
	h.unlock()
	if _, err := h.e.MakeSetupLink(bg); err == nil {
		t.Error("a link was made without the lock")
	}
}
