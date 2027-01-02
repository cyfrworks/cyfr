// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

import (
	"encoding/json"
	"errors"
	"net/http"
	"reflect"
	"strings"
	"testing"

	"github.com/tailscale/tailcat"
)

// Each link reads as its row says and is written back as the same text;
// each refusal is refused, as made by a newer application exactly where
// the row says so, and its error does not quote the text.
func TestLinkVectors(t *testing.T) {
	v := readVectors(t)
	shut := 0
	for _, row := range v.Links {
		if row.Shut {
			shut++
		}
		l, err := ParseLink(row.Text)
		if err != nil {
			t.Errorf("%s: refused: %v", row.Why, err)
			continue
		}
		if l.Port != row.Port || string(l.Tailcat) != row.Tailcat || string(l.Role) != row.Role || l.Secret != row.Secret ||
			l.Home.String() != row.HomeKey || l.Home.Address(l.Port) != row.Home {
			t.Errorf("%s: read as %+v", row.Why, l)
		}
		if l.IsShut() != row.Shut {
			t.Errorf("%s: nobody gets in by it: %v", row.Why, !row.Shut)
		}
		ci, err := tailcat.ParseAddr(l.Tailcat)
		if err != nil {
			t.Fatal(err)
		}
		if got := Public(ci.ServerPublic.Raw32()).String(); got != row.Public {
			t.Errorf("%s: names the server key %s, want %s", row.Why, got, row.Public)
		}
		if got := l.String(); got != row.Text {
			t.Errorf("%s: written back as %s", row.Why, got)
		}
	}
	if shut == 0 {
		t.Error("no link is one that nobody gets in by")
	}
	for _, row := range v.LinkRefusals {
		_, err := ParseLink(row.Text)
		if err == nil {
			t.Errorf("%s: %q is read as a link", row.Why, row.Text)
			continue
		}
		if errors.Is(err, ErrNewer) != row.Newer {
			t.Errorf("%s: refused as %v, want newer %v", row.Why, err, row.Newer)
		}
		if len(row.Text) > 40 && strings.Contains(err.Error(), row.Text[20:40]) {
			t.Errorf("%s: the refusal quotes the link: %v", row.Why, err)
		}
	}
}

// The control channel's names are the vectors', and each message decodes
// as its sender's: the service's into the very shape it writes, with no
// field more or less, the endpoint's through the service's reader; every
// refused text is no message from the endpoint.
func TestControlVectors(t *testing.T) {
	v := readVectors(t)
	if v.Control.Path != ControlPath || v.Control.Host != ControlHost || v.Control.Protocol != ControlProtocol ||
		http.CanonicalHeaderKey(v.Control.SecretHeader) != SecretHeader ||
		http.CanonicalHeaderKey(v.Control.PeerHeader) != PeerHeader ||
		http.CanonicalHeaderKey(v.Control.ConnectionsHeader) != ConnectionsHeader {
		t.Errorf("the control names are %+v", v.Control)
	}
	for _, row := range v.Messages {
		var head struct {
			Type string `json:"type"`
		}
		if err := json.Unmarshal(row.Message, &head); err != nil {
			t.Fatalf("%s: %v", row.Why, err)
		}
		switch row.From {
		case "service":
			var m any
			switch head.Type {
			case "link":
				m = &linkMessage{}
			case "admit":
				m = &admitMessage{}
			case "peers":
				m = &peersMessage{}
			default:
				t.Errorf("%s: the service sends no %q", row.Why, head.Type)
				continue
			}
			d := json.NewDecoder(strings.NewReader(string(row.Message)))
			d.DisallowUnknownFields()
			if err := d.Decode(m); err != nil {
				t.Errorf("%s: %v", row.Why, err)
				continue
			}
			sameJSON(t, row.Why, m, row.Message)
		case "endpoint":
			m, k, err := readEndpointMessage(row.Message)
			if err != nil {
				t.Errorf("%s: refused", row.Why)
				continue
			}
			sameJSON(t, row.Why, m, row.Message)
			if hexKey(k) != m.Key {
				t.Errorf("%s: read the key as %s", row.Why, hexKey(k))
			}
		default:
			t.Errorf("%s: from %q", row.Why, row.From)
		}
	}
	for _, row := range v.MessageRefusals {
		if _, _, err := readEndpointMessage([]byte(row.Text)); err == nil {
			t.Errorf("%s: %q is read as a message", row.Why, row.Text)
		}
	}
}

// The service's peers with no peer is two empty lists, never null.
func TestPeersMessageWithNoPeers(t *testing.T) {
	sameJSON(t, "no peers", peersMessage{Type: "peers", Keys: []string{}, Paths: []string{}}, []byte(`{"type":"peers","keys":[],"paths":[]}`))
}

// sameJSON fails unless m marshals to the JSON value want is.
func sameJSON(t *testing.T, why string, m any, want []byte) {
	t.Helper()
	got, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	var a, b any
	if err := json.Unmarshal(got, &a); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(want, &b); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(a, b) {
		t.Errorf("%s: written as %s, want %s", why, got, want)
	}
}
