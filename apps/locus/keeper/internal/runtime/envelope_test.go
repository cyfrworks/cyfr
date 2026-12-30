// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	goruntime "runtime"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
)

// A call's body is read as far as the relay needs it: a guest's document inside is
// checked and holds nothing of its own, however many values it has, and one that is no
// JSON, or an event past the attempt's bound, is refused.
func TestACallsBodyIsReadAsFarAsItsEnvelope(t *testing.T) {
	r := newRelayRig(t)
	keys := r.attempt.Keys
	fields := r.fieldsOf(0, nil)
	b := &bound{sealKey: keys.Seal}
	b.limits.MaxRequestSize = 1000
	zeros := strings.Repeat("0,", 1<<17)
	for what, c := range map[string]struct{ op, args, refused string }{
		"many small values":  {"storage", `{"op":"set","key":"k","value":[` + zeros + `0]}`, ""},
		"many events":        {"push_deltas", `{"deltas":[` + strings.Repeat(`{"event":"{}"},`, 1<<14) + `{"event":"{}"}]}`, ""},
		"no JSON inside":     {"storage", `{"value":[` + zeros + `]}`, "malformed_call"},
		"many args":          {"storage", `{"a":0` + strings.Repeat(`,"a":0`, 1<<14) + `}`, "malformed_call"},
		"an event too long":  {"push_deltas", `{"deltas":[{"event":"a"},{"event":"` + strings.Repeat("a", 1001) + `"}]}`, "request_too_large"},
		"an event of many":   {"push_deltas", `{"deltas":[{"event":"a"` + strings.Repeat(`,"b":0`, 50) + `}]}`, "malformed_call"},
		"another op's frame": {"take_rate", `{}`, "malformed_call"},
	} {
		plain := []byte(`{"v":5,"op":"` + c.op + `","args":` + c.args + `}`)
		sealed, err := workerauth.SealCall(keys.Seal, workerauth.Body, macenvelope.Message(fields), plain)
		if err != nil {
			t.Fatal(err)
		}
		op := c.op
		if op == "take_rate" {
			op = "storage"
		}
		f := runnerwire.Frame{Op: op, Body: []byte(sealed)}
		var before, after goruntime.MemStats
		goruntime.ReadMemStats(&before)
		_, refused := checkedBody(b, fields, f)
		goruntime.ReadMemStats(&after)
		if refused != c.refused {
			t.Errorf("%s: %q, want %q", what, refused, c.refused)
		}
		// Read, a document of small values takes some fifty times its length. Events are
		// read one after another, and none is kept.
		if took := after.TotalAlloc - before.TotalAlloc; c.op == "storage" && took > 6*uint64(len(plain))+64<<10 {
			t.Errorf("%s: %d bytes for a body of %d", what, took, len(plain))
		}
	}
}
