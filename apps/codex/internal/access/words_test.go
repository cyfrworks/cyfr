// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"reflect"
	"strings"
	"testing"
)

func TestWordsVectors(t *testing.T) {
	for _, v := range readVectors(t).Words {
		words := Describe(v.Head, v.Private)
		if words.Who != v.Who {
			t.Errorf("%s: reached by %q, want %q", v.Head.Digest(), words.Who, v.Who)
		}
		got := words.Sentences()
		if v.Head.Link() {
			words.Relay = "relay.example.com"
			if own := words.Sentences(); own[0] != v.Sentences[0]+" It goes through your own relay, relay.example.com." || !reflect.DeepEqual(own[1:], got[1:]) {
				t.Errorf("%s: through a relay of one's own, words %q", v.Head.Digest(), own)
			}
		}
		if !reflect.DeepEqual(got, v.Sentences) {
			t.Errorf("%s: words\n got %q\nwant %q", v.Head.Digest(), got, v.Sentences)
		}
		for _, s := range got {
			for _, term := range []string{"profile", "compose", "caddy", "tailscale_", "CYFR_", "node_id", "<", "%", "http://localhost"} {
				if strings.Contains(s, term) {
					t.Errorf("%q names %q", s, term)
				}
			}
		}
	}
}

// A refusal's sentence carries its payload's values and no unfilled part.
func TestSentenceFillsEveryPart(t *testing.T) {
	for _, v := range readVectors(t).Heads {
		if v.Refusal == nil {
			continue
		}
		s := (&Refusal{Code: v.Refusal.Code, Payload: v.Refusal.Payload}).Message()
		if s == v.Refusal.Code || strings.Contains(s, "``") || strings.Contains(s, "map[") {
			t.Errorf("%s: %q", v.Name, s)
		}
		for _, value := range v.Refusal.Payload {
			if !strings.Contains(s, value) {
				t.Errorf("%s: %q does not name %q", v.Name, s, value)
			}
		}
	}
}
