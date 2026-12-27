// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
)

// vectors is tests/fixtures/access.json, which binds this package to
// Cyfr.RuntimeConfig: Elixir generated every canonical, digest and boot
// answer in it, and every section is read here.
type vectors struct {
	Derive   []deriveVector  `json:"derive"`
	Boot     []bootVector    `json:"boot"`
	Profiles []profileVector `json:"profiles"`
	Names    struct {
		TailnetNames []nameVector `json:"tailnet_names"`
		NodeIDs      []nameVector `json:"node_ids"`
		Domains      []nameVector `json:"domains"`
		ProxyHosts   []nameVector `json:"proxy_hosts"`
	} `json:"names"`
	Words []wordsVector `json:"words"`
	Heads []headsVector `json:"heads"`
}

type refusalVector struct {
	Code     string            `json:"code"`
	Class    string            `json:"class"`
	Payload  map[string]string `json:"payload"`
	Sentence string            `json:"sentence"`
}

type deriveVector struct {
	Name        string            `json:"name"`
	Target      map[string]string `json:"target"`
	Current     Current           `json:"current"`
	Join        *Join             `json:"join"`
	Head        *Head             `json:"head"`
	Canonical   string            `json:"canonical"`
	Digest      string            `json:"digest"`
	Assignments map[string]string `json:"assignments"`
	Removals    []string          `json:"removals"`
	Refusal     *refusalVector    `json:"refusal"`
}

type bootVector struct {
	Name  string `json:"name"`
	Input struct {
		File    map[string]string `json:"file"`
		Process map[string]string `json:"process"`
		Release bool              `json:"release?"`
	} `json:"input"`
	Access  map[string]any `json:"access"`
	Refusal *refusalVector `json:"refusal"`
}

type profileVector struct {
	Browser  string   `json:"browser"`
	Link     bool     `json:"link"`
	Profiles []string `json:"profiles"`
}

type nameVector struct {
	Value string `json:"value"`
	Valid bool   `json:"valid"`
	Why   string `json:"why"`
}

// headsVector is a .env's own read: the head it holds, or the refusal
// that says why it holds none, on an ordinary machine and a hosting one
// (CYFR_ENTERPRISE=on).
type headsVector struct {
	Name    string            `json:"name"`
	Env     map[string]string `json:"env"`
	Head    *Head             `json:"head"`
	Refusal *refusalVector    `json:"refusal"`
}

type wordsVector struct {
	Head      Head     `json:"head"`
	Private   string   `json:"private"`
	Sentences []string `json:"sentences"`
}

func (c *Current) UnmarshalJSON(b []byte) error {
	var raw struct {
		Port       int    `json:"port"`
		Publish    string `json:"publish"`
		Trusted    bool   `json:"trusted"`
		Link       bool   `json:"link"`
		Enterprise bool   `json:"enterprise"`
	}
	err := json.Unmarshal(b, &raw)
	c.Port, c.Publish, c.Trusted, c.Link, c.Enterprise = raw.Port, raw.Publish, raw.Trusted, raw.Link, raw.Enterprise
	return err
}

func (j *Join) UnmarshalJSON(b []byte) error {
	var raw struct {
		Name   string `json:"name"`
		NodeID string `json:"node_id"`
	}
	err := json.Unmarshal(b, &raw)
	j.Name, j.NodeID = raw.Name, raw.NodeID
	return err
}

func readVectors(t *testing.T) vectors {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "tests", "fixtures", "access.json"))
	if err != nil {
		t.Fatalf("read access.json: %v", err)
	}
	var v vectors
	dec := json.NewDecoder(strings.NewReader(string(raw)))
	if err := dec.Decode(&v); err != nil {
		t.Fatalf("decode access.json: %v", err)
	}
	if len(v.Derive) == 0 || len(v.Boot) == 0 || len(v.Profiles) == 0 || len(v.Words) == 0 || len(v.Heads) == 0 ||
		len(v.Names.TailnetNames) == 0 || len(v.Names.NodeIDs) == 0 || len(v.Names.Domains) == 0 ||
		len(v.Names.ProxyHosts) == 0 {
		t.Fatal("access.json has an empty or missing section")
	}
	return v
}

func TestProfilesVectors(t *testing.T) {
	for _, v := range readVectors(t).Profiles {
		if got := Profiles(v.Browser, v.Link); !reflect.DeepEqual(got, v.Profiles) {
			t.Errorf("Profiles(%q, %v) = %v, want %v", v.Browser, v.Link, got, v.Profiles)
		}
	}
}

// Each kind selects its own proxy's profile, and none and proxy, whose
// proxy is not the stack's, select none; the link's follows while it is
// on; HeadProfiles is their union, in byte order.
func TestProfilesOfEveryKind(t *testing.T) {
	want := map[string][]string{
		BrowserNone: {}, BrowserTailnet: {"tailnet"}, BrowserDomain: {"domain"}, BrowserProxy: {},
	}
	if len(want) != len(Browsers) {
		t.Fatalf("Browsers is %v", Browsers)
	}
	for _, browser := range Browsers {
		if got := Profiles(browser, false); !reflect.DeepEqual(got, want[browser]) {
			t.Errorf("Profiles(%q, false) = %#v, want %#v", browser, got, want[browser])
		}
		if got := Profiles(browser, true); !reflect.DeepEqual(got, append(slices.Clone(want[browser]), "link")) {
			t.Errorf("Profiles(%q, true) = %#v", browser, got)
		}
	}
	if got := HeadProfiles(); !reflect.DeepEqual(got, []string{"domain", "link", "tailnet"}) {
		t.Errorf("HeadProfiles() = %v", got)
	}
}

func TestNamesVectors(t *testing.T) {
	v := readVectors(t)
	for _, set := range []struct {
		name  string
		check func(string) bool
		cases []nameVector
	}{
		{"TailnetName", TailnetName, v.Names.TailnetNames},
		{"NodeID", NodeID, v.Names.NodeIDs},
		{"PublicDomain", PublicDomain, v.Names.Domains},
		{"ProxyHost", ProxyHost, v.Names.ProxyHosts},
	} {
		var valid, invalid int
		for _, c := range set.cases {
			if got := set.check(c.Value); got != c.Valid {
				t.Errorf("%s(%q) = %v, want %v (%s)", set.name, c.Value, got, c.Valid, c.Why)
			}
			if c.Valid {
				valid++
			} else {
				invalid++
			}
		}
		if valid == 0 || invalid == 0 {
			t.Errorf("%s has %d valid and %d invalid vectors; both are needed", set.name, valid, invalid)
		}
	}
}

// Every derived head's canonical bytes and digest are Elixir's, from
// Go's own derivation of the head.
func TestHeadCanonicalAgreesWithElixir(t *testing.T) {
	seen := map[string]string{}
	for _, v := range readVectors(t).Derive {
		if v.Head == nil {
			continue
		}
		if got := string(v.Head.Canonical()); got != v.Canonical {
			t.Errorf("%s: canonical\n got %s\nwant %s", v.Name, got, v.Canonical)
		}
		if got := v.Head.Digest(); got != v.Digest {
			t.Errorf("%s: digest %s, want %s", v.Name, got, v.Digest)
		}
		if other, ok := seen[v.Digest]; ok {
			t.Errorf("%s and %s share a digest", v.Name, other)
		}
		seen[v.Digest] = v.Name
	}
}

// A change to any one field of a head changes its digest, and the digest
// is over the bytes, not the struct.
func TestDigestBindsEveryField(t *testing.T) {
	base := Head{Browser: BrowserDomain, Host: "cyfr.example.com", PublicURL: "https://cyfr.example.com", Port: 4000,
		ACMEEmail: "ops@example.com", Profiles: []string{"domain"}}
	changes := map[string]func(*Head){
		"browser":    func(h *Head) { h.Browser = BrowserTailnet },
		"host":       func(h *Head) { h.Host = "other.example.com" },
		"node_id":    func(h *Head) { h.NodeID = "n1" },
		"public_url": func(h *Head) { h.PublicURL = "https://other.example.com" },
		"port":       func(h *Head) { h.Port = 4001 },
		"acme_email": func(h *Head) { h.ACMEEmail = "admin@example.com" },
		"profiles":   func(h *Head) { h.Profiles = []string{} },
		"publish":    func(h *Head) { h.Publish = DefaultPublish },
	}
	for field, change := range changes {
		h := base
		h.Profiles = append([]string(nil), base.Profiles...)
		change(&h)
		if h.Digest() == base.Digest() {
			t.Errorf("changing %s leaves the digest", field)
		}
	}
	if !strings.HasPrefix(base.Digest(), "sha256:") || len(base.Digest()) != len("sha256:")+64 {
		t.Errorf("digest %q is not sha256: and 64 hex digits", base.Digest())
	}
}

// RFC 8785 escapes only what JSON requires: HTML characters and U+2028
// stay as they are, unlike encoding/json's default.
func TestCanonicalEscapesOnlyWhatJSONRequires(t *testing.T) {
	h := Head{Browser: BrowserNone, Host: "localhost", Port: 4000, PublicURL: "http://b/?a=1&b=< \"\\\x01>", Profiles: []string{}}
	want := `{"browser":"none","host":"localhost","port":4000,"profiles":[],"public_url":"http://b/?a=1&b=<` + " " + `\"\\\u0001>"}`
	if got := string(h.Canonical()); got != want {
		t.Errorf("canonical\n got %s\nwant %s", got, want)
	}
}

// Every .env's own read holds its head, or is refused with its code,
// class, payload and sentence: on a hosting machine its access settings
// alone, with no link key asked; on an ordinary machine, as the ordinary
// release's CYFR description requires, a browser address for proxy, then
// the link key. Both ways are among the vectors.
func TestHeadsVectors(t *testing.T) {
	var hosting, ordinary, refused int
	for _, v := range readVectors(t).Heads {
		if v.Env["CYFR_ENTERPRISE"] == "on" {
			hosting++
		} else {
			ordinary++
		}
		h, err := headOf(v.Env)
		if unread := checkSettings(v.Env); unread != nil {
			// A setting nothing of this build's CYFR reads, a hosting
			// machine's among them.
			if err == nil || err.Error() != unread.Error() {
				t.Errorf("%s: %v, want %v", v.Name, err, unread)
			}
			continue
		}
		if v.Refusal != nil {
			refused++
			var r *Refusal
			if !errors.As(err, &r) {
				t.Errorf("%s: %v, want refusal %s", v.Name, err, v.Refusal.Code)
				continue
			}
			if r.Code != v.Refusal.Code || r.Class != v.Refusal.Class || !reflect.DeepEqual(r.Payload, v.Refusal.Payload) || r.Message() != v.Refusal.Sentence {
				t.Errorf("%s: refusal %s %s %v %q, want %+v", v.Name, r.Code, r.Class, r.Payload, r.Message(), *v.Refusal)
			}
			continue
		}
		if err != nil {
			t.Errorf("%s: %v", v.Name, err)
		} else if !reflect.DeepEqual(h, *v.Head) {
			t.Errorf("%s: head\n got %+v\nwant %+v", v.Name, h, *v.Head)
		}
	}
	if hosting == 0 || ordinary == 0 || refused == 0 {
		t.Errorf("the heads vectors hold %d hosting, %d ordinary and %d refused; each is needed", hosting, ordinary, refused)
	}
}
