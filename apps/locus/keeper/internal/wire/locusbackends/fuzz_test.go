// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusbackends

import (
	"bytes"
	"encoding/json"
	"os"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

// The readers a handler runs on what a client sent: a header and a body. A panic in a handler ends the backends role
// for every session it runs (package backends' rule), so each reader is
// held here to answer every input, never to panic: every header and body
// locus_backends.json holds, and fixed mutations of each, are added to the
// corpus with f.Add, so an ordinary `go test` runs each as a seed, and
// `go test -fuzz` searches on from them.

// fuzzNow is the vectors' clock: every signed case's ts is near it.
const fuzzNow = 1789305250000

// replacements are the bytes a mutation writes over one of a seed's: the
// JSON and header grammars' own punctuation, a digit, a sign, a space, a
// NUL and a byte that is no UTF-8.
var replacements = []byte{0x00, '"', '{', '}', '[', ',', ':', '\\', 0xff, '9', '-', ' ', '=', '_'}

// mutations are fixed mutations of seed: prefixes cut at about every
// twenty-fourth of its length, the same places overwritten each with one
// of replacements, and seed doubled.
func mutations(seed []byte) [][]byte {
	step := max(1, len(seed)/24)
	var out [][]byte
	for i := 0; i < len(seed); i += step {
		out = append(out, bytes.Clone(seed[:i]))
		b := bytes.Clone(seed)
		b[i] = replacements[(i/step)%len(replacements)]
		out = append(out, b)
	}
	return append(out, append(bytes.Clone(seed), seed...))
}

// fuzzVectors are the vector's headers (every string that begins "v1 ")
// and bodies (every member named "body"), each once, in the order the file gives
// them.
type fuzzVectors struct {
	headers, bodies []string
}

func loadFuzzVectors(tb testing.TB) fuzzVectors {
	tb.Helper()
	data, err := os.ReadFile(wiretest.Fixture(tb, "locus_backends.json"))
	if err != nil {
		tb.Fatal(err)
	}
	var top any
	if err := json.Unmarshal(data, &top); err != nil {
		tb.Fatal(err)
	}
	var v fuzzVectors
	seen := map[string]bool{}
	add := func(to *[]string, s string) {
		if !seen[s] {
			seen[s] = true
			*to = append(*to, s)
		}
	}
	var walk func(x any, key string)
	walk = func(x any, key string) {
		switch x := x.(type) {
		case map[string]any:
			// Keys are walked in byte order, so the corpus is the same at
			// every run.
			keys := make([]string, 0, len(x))
			for k := range x {
				keys = append(keys, k)
			}
			slices.Sort(keys)
			for _, k := range keys {
				walk(x[k], k)
			}
		case []any:
			for _, e := range x {
				walk(e, key)
			}
		case string:
			switch {
			case strings.HasPrefix(x, "v1 "):
				add(&v.headers, x)
			case key == "body":
				add(&v.bodies, x)
			}
		}
	}
	walk(top, "")
	if len(v.headers) < 100 || len(v.bodies) < 100 {
		tb.Fatalf("the vectors gave %d headers and %d bodies", len(v.headers), len(v.bodies))
	}
	return v
}

// bodyHash is a header's body hash as the wire writes it, and namedHash
// the text a header names as its body's hash, whatever it is.
var (
	bodyHash  = regexp.MustCompile(`^[0-9a-f]{64}$`)
	namedHash = regexp.MustCompile(`body=([^ ]*)`)
)

// fuzzKeys are the vectors' keys and their owner.
func fuzzKeys(tb testing.TB) (Keys, keyVectors) {
	tb.Helper()
	var v keyVectors
	wiretest.Load(tb, "locus_backends.json", &v)
	root, ok := macenvelope.DecodeRoot(v.KeyHex)
	if !ok {
		tb.Fatalf("%q is no key", v.KeyHex)
	}
	return NewKeys(root), v
}

// FuzzTheHeaderReaders holds both header readers to an answer for every
// header: a refusal's reason, or the fields and the body hash it names;
// and the body's check to an answer for whatever hash a header names.
func FuzzTheHeaderReaders(f *testing.F) {
	v := loadFuzzVectors(f)
	k, _ := fuzzKeys(f)
	nows := []int64{fuzzNow, 0, -1, 1 << 62, -1 << 63}
	for i, h := range v.headers {
		f.Add(h, nows[i%len(nows)])
		for _, m := range mutations([]byte(h)) {
			f.Add(string(m), int64(fuzzNow))
		}
	}
	for _, h := range []string{"", "v1", "v1 ", strings.Repeat("v1 kind=control ", 4096),
		"v1 kind=control gen=18446744073709551616 seq=1", "v1 kind=invoke ts=9223372036854775808",
		"v1 kind=invoke ts=18446744073709551615 nonce=n body=" + strings.Repeat("0", 64)} {
		f.Add(h, int64(fuzzNow))
	}
	f.Fuzz(func(t *testing.T, header string, now int64) {
		if _, hash, why := k.VerifyControl(header, now); why == "" && !bodyHash.MatchString(hash) {
			t.Fatalf("a control header verified naming the body hash %q", hash)
		}
		if _, hash, why := k.VerifyInvoke(header, now); why == "" && !bodyHash.MatchString(hash) {
			t.Fatalf("an invoke header verified naming the body hash %q", hash)
		}
		if named := namedHash.FindStringSubmatch(header); named != nil {
			_ = VerifyBody(named[1], []byte(header))
		}
	})
}

// FuzzTheBodyReaders holds every body reader to an answer for every body:
// a message of a type its route serves, or a refusal its status answers.
func FuzzTheBodyReaders(f *testing.F) {
	v := loadFuzzVectors(f)
	for _, b := range v.bodies {
		f.Add([]byte(b))
		for _, m := range mutations([]byte(b)) {
			f.Add(m)
		}
	}
	for _, b := range [][]byte{nil, []byte("null"), []byte("[]"), []byte(`{"version":12}`),
		[]byte(strings.Repeat("[", wirejson.MaxDepth+1) + strings.Repeat("]", wirejson.MaxDepth+1)),
		[]byte(`{"version":12,"version":12}`), []byte(`{"version":9e999999}`), []byte(`{"version":-0}`),
		[]byte(`{"version":18446744073709551616,"type":"hello"}`), []byte(`{"version":12,"type":"\ud800"}`),
		append([]byte(`{"version":12,"type":"`), bytes.Repeat([]byte("a"), MaxControlBytes)...)} {
		f.Add(b)
	}
	refused := func(t *testing.T, reader string, err *ReadError) {
		if _, ok := Status(err.Refusal()); !ok || err.Error() == "" {
			t.Fatalf("%s refused with %+v, whose refusal %q has no status", reader, err, err.Refusal())
		}
	}
	f.Fuzz(func(t *testing.T, body []byte) {
		if m, err := ReadControl(body); err != nil {
			refused(t, "ReadControl", err)
		} else if m == nil || m.Type() == "" {
			t.Fatalf("ReadControl read %#v", m)
		}
		if m, err := ReadSession(body); err != nil {
			refused(t, "ReadSession", err)
		} else if m == nil || m.Type() == "" {
			t.Fatalf("ReadSession read %#v", m)
		}
		if c, err := ReadClose(body); err != nil {
			refused(t, "ReadClose", err)
		} else if !Lifetime(c.Lifetime) {
			t.Fatalf("ReadClose read %+v", c)
		}
		if err := ReadHealth(body); err != nil {
			refused(t, "ReadHealth", err)
		}
	})
}
