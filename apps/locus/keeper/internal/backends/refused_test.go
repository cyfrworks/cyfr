// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/protocol"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
)

func notNamed(host string) protocol.RefusedHost {
	return protocol.RefusedHost{Host: host, Reason: protocol.ReasonNotNamed}
}

// A session's answers say the hosts its process did not reach, its last answer
// too, and none that spells what it was shown: a short value too, the word after
// its scheme, and each form it may be written in.
func TestASessionsAnswersSayTheHostsItWasRefused(t *testing.T) {
	b := newBuffers(1 << 20)
	o := b.open("home", "ss_1", true, []string{"Bearer sk-CANARY-0123", "k9Z", "p@ss word?"})
	b.refused(o, notNamed("raw.githubusercontent.com"))
	for _, spelled := range []string{"sk-canary-0123", "x-k9z", base64.RawURLEncoding.EncodeToString([]byte("sk-CANARY-0123")),
		base64.RawStdEncoding.EncodeToString([]byte("p@ss word?")), hex.EncodeToString([]byte("p@ss word?")), hex.EncodeToString([]byte("word?"))} {
		b.refused(o, notNamed(strings.ToLower(spelled)+".example.com"))
	}
	b.stop(o)
	rd, ready, _ := b.read(o, 0, 1<<20)
	if want := []protocol.RefusedHost{notNamed("raw.githubusercontent.com")}; !ready || rd.running || !slices.Equal(rd.refused, want) || !slices.Equal(b.stands(o, 0).refused, want) {
		t.Fatalf("it is read as %+v", rd)
	}
	for i := range 2 * lb.MaxRefusedHosts {
		b.refused(o, notNamed(fmt.Sprintf("h%d.example.com", i)))
	}
	if rd, _, _ := b.read(o, 0, 1<<20); len(rd.refused) != lb.MaxRefusedHosts {
		t.Errorf("%d hosts are said", len(rd.refused))
	}
}
