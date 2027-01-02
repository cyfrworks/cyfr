// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

import (
	"bytes"
	"crypto/ecdh"
	"encoding/hex"
	"encoding/json"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/repotest"
)

// vectors is contracts/vectors/link.json, by the package's one reader of it
// (readVectors), which the grammar's and the service's tests read through.
type vectors struct {
	Keys []struct {
		Why    string `json:"why"`
		Key    string `json:"key"`
		Public string `json:"public"`
	} `json:"keys"`
	Names []struct {
		Why     string `json:"why"`
		HomeKey string `json:"home_key"`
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
		HomeKey string `json:"home_key"`
		Home    string `json:"home"`
		Role    string `json:"role"`
		Secret  string `json:"secret"`
		Public  string `json:"public"`
		Shut    bool   `json:"shut"`
	} `json:"links"`
	LinkRefusals []struct {
		Why   string `json:"why"`
		Text  string `json:"text"`
		Newer bool   `json:"newer"`
		// ByAddress is a refusal that only whoever reads the address has.
		ByAddress bool `json:"by_address"`
	} `json:"link_refusals"`
	Control struct {
		Path         string `json:"path"`
		Host         string `json:"host"`
		Protocol     string `json:"protocol"`
		SecretHeader string `json:"secret_header"`
		PeerHeader   string `json:"peer_header"`

		ConnectionsHeader string `json:"connections_header"`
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
// form is.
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

func readVectors(t *testing.T) vectors {
	t.Helper()
	raw := repotest.Vector(t, "link.json")
	var v vectors
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	if len(v.Keys) == 0 || len(v.Names) == 0 || len(v.Refused) == 0 || len(v.Links) == 0 || len(v.LinkRefusals) == 0 ||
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

// Each row's home key gives its name and address.
func TestNameVectors(t *testing.T) {
	for _, row := range readVectors(t).Names {
		k, ok := ParseHomeKey(row.HomeKey)
		if !ok || k.String() != row.HomeKey {
			t.Errorf("%s: %s reads back as %s, %t", row.Why, row.HomeKey, k, ok)
			continue
		}
		if got := k.Name(); got != row.Name {
			t.Errorf("%s: name %s, want %s", row.Why, got, row.Name)
		}
		if got := k.Address(row.Port); got != row.Address {
			t.Errorf("%s: address %s, want %s", row.Why, got, row.Address)
		}
	}
}

// Each row's public half is its private key's; every refused value is no
// public key.
func TestKeyVectors(t *testing.T) {
	v := readVectors(t)
	for _, row := range v.Keys {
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

// shut is a private key whose server refuses everybody, which internal/dial's
// tests see of the library: its public half begins with 0b1a.
const shut = "e83b208c1facde41ee059849857febbf3440473641017dc8cb52480a25d29d59"

// No key is minted under which nobody could reach the server: another is drawn.
func TestAKeyNobodyCouldReachIsNotMinted(t *testing.T) {
	private, err := hex.DecodeString(shut)
	if err != nil {
		t.Fatal(err)
	}
	next, psk := bytes.Repeat([]byte{0x48}, 32), bytes.Repeat([]byte{7}, 32)
	minted, err := mint(bytes.NewReader(slices.Concat(private, next, psk)))
	if want := "privkey:" + hex.EncodeToString(next) + ",psk:" + hex.EncodeToString(psk); err != nil || minted != want {
		t.Errorf("it is %q (%v), want %q", minted, err, want)
	}
}

// A minted key is the text the link service reads: a clamped private
// key that has a public half, and a pre-shared key that
// is not all zero; no two mints are one.
func TestMint(t *testing.T) {
	seen := map[string]bool{}
	for range 8 {
		key, err := Mint()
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
		if public := publicOf(t, key); seen[public] {
			t.Errorf("%s was minted twice", public)
		} else if seen[public] = true; len(public) != 64 {
			t.Errorf("the key's public half is %q", public)
		}
		for _, part := range strings.Split(key, ",") {
			if seen[part] {
				t.Errorf("%s was minted twice", part)
			}
			seen[part] = true
		}
	}
}
