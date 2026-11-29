// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

import (
	"bytes"
	"crypto/ecdh"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// vectors is tests/fixtures/link.json, which Cyfr.RuntimeConfig reads
// too: the package's one reader of it, which the grammar's and the
// service's tests read through.
type vectors struct {
	Names []struct {
		Why     string `json:"why"`
		Key     string `json:"key"`
		Public  string `json:"public"`
		Name    string `json:"name"`
		Port    int    `json:"port"`
		Address string `json:"address"`
	} `json:"names"`
	Refused []struct {
		Value string `json:"value"`
		Why   string `json:"why"`
	} `json:"refused"`
	Links []struct {
		Why     string `json:"why"`
		Text    string `json:"text"`
		Port    int    `json:"port"`
		Tailcat string `json:"tailcat"`
		Role    string `json:"role"`
		Secret  string `json:"secret"`
		Public  string `json:"public"`
	} `json:"links"`
	LinkRefusals []struct {
		Why   string `json:"why"`
		Text  string `json:"text"`
		Newer bool   `json:"newer"`
	} `json:"link_refusals"`
	Control struct {
		Path         string `json:"path"`
		Protocol     string `json:"protocol"`
		SecretHeader string `json:"secret_header"`
		PeerHeader   string `json:"peer_header"`
	} `json:"control"`
	Messages []struct {
		Why     string          `json:"why"`
		From    string          `json:"from"`
		Message json.RawMessage `json:"message"`
	} `json:"messages"`
	MessageRefusals []struct {
		Why  string `json:"why"`
		Text string `json:"text"`
	} `json:"message_refusals"`
	Requests []struct {
		Why     string `json:"why"`
		Key     string `json:"key"`
		Request string `json:"request"`
		Code    string `json:"code"`
		Check   string `json:"check"`
	} `json:"requests"`
	RequestRefusals []struct {
		Why  string `json:"why"`
		Text string `json:"text"`
	} `json:"request_refusals"`
	Secrets []struct {
		Why  string `json:"why"`
		Text string `json:"text"`
	} `json:"secrets"`
	SecretRefusals []struct {
		Why  string `json:"why"`
		Text string `json:"text"`
	} `json:"secret_refusals"`
}

// A control channel key is one of the vectors' secrets, and no refused
// form is, as Cyfr.RuntimeConfig.resolve_link_secret/1 reads them too.
func TestSecretVectors(t *testing.T) {
	v := readVectors(t)
	if len(v.Secrets) == 0 || len(v.SecretRefusals) == 0 {
		t.Fatal("link.json has no secrets or secret refusals")
	}
	for _, s := range v.Secrets {
		if !ValidSecret(s.Text) {
			t.Errorf("%s: ValidSecret(%q) = false", s.Why, s.Text)
		}
	}
	for _, s := range v.SecretRefusals {
		if ValidSecret(s.Text) {
			t.Errorf("%s: ValidSecret(%q) = true", s.Why, s.Text)
		}
	}
}

// An installation's request names its key, and its code and check are
// the vectors' digits; a text that is no request names none.
func TestRequestVectors(t *testing.T) {
	v := readVectors(t)
	if len(v.Requests) == 0 || len(v.RequestRefusals) == 0 {
		t.Fatal("link.json has no requests or request refusals")
	}
	for _, r := range v.Requests {
		p, ok := ParsePublic(r.Key)
		if !ok {
			t.Fatalf("%s: the key does not read", r.Why)
		}
		if got := Request(p); got != r.Request {
			t.Errorf("%s: Request = %q, want %q", r.Why, got, r.Request)
		}
		if back, ok := ParseRequest(r.Request); !ok || back != p {
			t.Errorf("%s: ParseRequest(%q) = %v, %v", r.Why, r.Request, back, ok)
		}
		if code, check := Code(p); code != r.Code || check != r.Check {
			t.Errorf("%s: Code = %s %s, want %s %s", r.Why, code, check, r.Code, r.Check)
		}
	}
	for _, r := range v.RequestRefusals {
		if _, ok := ParseRequest(r.Text); ok {
			t.Errorf("%s: ParseRequest(%q) read a key", r.Why, r.Text)
		}
	}
}

func readVectors(t *testing.T) vectors {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "tests", "fixtures", "link.json"))
	if err != nil {
		t.Fatal(err)
	}
	var v vectors
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	if len(v.Names) == 0 || len(v.Refused) == 0 || len(v.Links) == 0 || len(v.LinkRefusals) == 0 ||
		v.Control.Path == "" || len(v.Messages) == 0 || len(v.MessageRefusals) == 0 {
		t.Fatal("link.json has an empty or missing section")
	}
	return v
}

// publicOf is the public half of CYFR_LINK_KEY's private key, through
// crypto/ecdh.
func publicOf(t *testing.T, key string) string {
	t.Helper()
	m := keyText.FindStringSubmatch(key)
	if m == nil {
		t.Fatalf("%q is not privkey:<hex>,psk:<hex>", key)
	}
	b, _ := hex.DecodeString(m[1])
	k, err := ecdh.X25519().NewPrivateKey(b)
	if err != nil {
		t.Fatal(err)
	}
	return hex.EncodeToString(k.PublicKey().Bytes())
}

// Each row's public half is its private key's, and gives its name and
// address; every refused value is no public key.
func TestNameVectors(t *testing.T) {
	v := readVectors(t)
	for _, row := range v.Names {
		if got := publicOf(t, row.Key); got != row.Public {
			t.Errorf("%s: the key's public half is %s, want %s", row.Why, got, row.Public)
		}
		p, ok := ParsePublic(row.Public)
		if !ok {
			t.Errorf("%s: %s is refused", row.Why, row.Public)
			continue
		}
		if p.String() != row.Public {
			t.Errorf("%s: reads back as %s", row.Why, p.String())
		}
		if got := p.Name(); got != row.Name {
			t.Errorf("%s: name %s, want %s", row.Why, got, row.Name)
		}
		if got := p.Address(row.Port); got != row.Address {
			t.Errorf("%s: address %s, want %s", row.Why, got, row.Address)
		}
	}
	for _, row := range v.Refused {
		if _, ok := ParsePublic(row.Value); ok {
			t.Errorf("%s: %q is taken as a public key", row.Why, row.Value)
		}
	}
	if _, ok := ParsePublic(""); ok {
		t.Error("an empty value is taken as a public key")
	}
}

// A minted key is the text the link service reads: a clamped private
// key whose public half is the one answered, and a pre-shared key that
// is not all zero; no two mints are one.
func TestMint(t *testing.T) {
	seen := map[string]bool{}
	for range 8 {
		key, public, err := Mint()
		if err != nil {
			t.Fatal(err)
		}
		m := keyText.FindStringSubmatch(key)
		if m == nil {
			t.Fatalf("%q is not privkey:<hex>,psk:<hex>", key)
		}
		private, _ := hex.DecodeString(m[1])
		if private[0]&7 != 0 || private[31]&128 != 0 || private[31]&64 == 0 {
			t.Errorf("the private key %x is not clamped", private)
		}
		if psk, _ := hex.DecodeString(m[2]); bytes.Equal(psk, make([]byte, 32)) {
			t.Error("the pre-shared key is all zero")
		}
		if got := publicOf(t, key); got != public.String() {
			t.Errorf("the public half is %s, the key's is %s", public, got)
		}
		if p, ok := ParsePublic(public.String()); !ok || p != public {
			t.Errorf("%s does not read back", public)
		}
		for _, part := range strings.Split(key, ",") {
			if seen[part] {
				t.Errorf("%s was minted twice", part)
			}
			seen[part] = true
		}
	}
}
