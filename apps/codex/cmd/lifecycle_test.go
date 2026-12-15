// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/apparmor"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/release"
	"github.com/cyfr/codex/internal/scaffold"
	"github.com/sigstore/sigstore-go/pkg/root"
)

// envFile is a dotenv file's lines as a test reads them: its values as
// access.ReadEnvValues reads them (value), and the lines that name a key
// (assignments), which a test counts on files with no value running
// across lines.
type envFile struct {
	lines []string
}

func parseEnvFile(text string) *envFile { return &envFile{lines: strings.Split(text, "\n")} }

func (f *envFile) String() string { return strings.Join(f.lines, "\n") }

// assignments are the indexes of the lines that assign key, in the forms
// access.ReadEnvValues reads: `key=…`, `export key=…`, `key: …` and a bare
// `key`.
func (f *envFile) assignments(key string) []int {
	var found []int
	for i, line := range f.lines {
		line = strings.TrimLeft(line, " \t")
		if rest, ok := strings.CutPrefix(line, "export"); ok && rest != "" && (rest[0] == ' ' || rest[0] == '\t') {
			line = strings.TrimLeft(rest, " \t")
		}
		if rest, ok := strings.CutPrefix(line, key); ok {
			if rest = strings.TrimLeft(strings.TrimRight(rest, "\r"), " \t"); rest == "" || rest[0] == '=' || rest[0] == ':' {
				found = append(found, i)
			}
		}
	}
	return found
}

// A generated key is 32 random bytes as 64 lowercase hexadecimal digits,
// the form cyfr, the worker and both Locus services all accept, and
// never repeats.
func TestGenerateHexKey(t *testing.T) {
	first, err := generateHexKey()
	if err != nil {
		t.Fatal(err)
	}
	second, err := generateHexKey()
	if err != nil {
		t.Fatal(err)
	}
	if !regexp.MustCompile(`^[0-9a-f]{64}$`).MatchString(first) {
		t.Errorf("key %q is not 64 hexadecimal digits", first)
	}
	if first == second {
		t.Error("two generated keys are equal")
	}
}

// workerAuthVectors is the part of tests/fixtures/worker_auth.json, the
// vector file of Prima.WorkerAuth, that the CLI's derivation consumes.
type workerAuthVectors struct {
	RootHex  string `json:"root_hex"`
	Service  string `json:"service"`
	RootText struct {
		Valid   []string `json:"valid"`
		Invalid []string `json:"invalid"`
	} `json:"root_text"`
	Keys struct {
		WorkerHex string `json:"worker_hex"`
	} `json:"keys"`
}

// The service key init writes is Prima.WorkerAuth.worker_key/2's: the value
// the vector file records for its root and service, and the root is read
// as the platform reads CYFR_LOCUS_RUNTIME_ROOT.
func TestWorkerKeyReproducesTheVectorFile(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "tests", "fixtures", "worker_auth.json"))
	if err != nil {
		t.Fatalf("read the vector file: %v", err)
	}
	var v workerAuthVectors
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	if v.RootHex == "" || v.Service == "" || v.Keys.WorkerHex == "" || len(v.RootText.Valid) == 0 || len(v.RootText.Invalid) == 0 {
		t.Fatalf("the vector file lacks what this test reads: %+v", v)
	}

	root, ok := decodeHexKey(v.RootHex)
	if !ok {
		t.Fatalf("root_hex %q does not decode", v.RootHex)
	}
	if got := hex.EncodeToString(workerKey(root, v.Service)); got != v.Keys.WorkerHex {
		t.Errorf("worker key for %s = %s, the vector file records %s", v.Service, got, v.Keys.WorkerHex)
	}

	for _, text := range v.RootText.Valid {
		if got, ok := decodeHexKey(text); !ok || hex.EncodeToString(got) != strings.ToLower(v.RootHex) {
			t.Errorf("valid root text %q decodes to %x, %v", text, got, ok)
		}
	}
	for _, text := range v.RootText.Invalid {
		if _, ok := decodeHexKey(text); ok {
			t.Errorf("invalid root text %q decodes", text)
		}
	}
}

// packageDir is the package's own directory, the working directory tests
// start in, from which the repository's files are found whatever
// directory a test has moved into.
var packageDir, _ = os.Getwd()

// readShippedTemplate reads the .env.example the first run downloads.
func readShippedTemplate(t *testing.T) string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(packageDir, "..", "..", "..", ".env.example"))
	if err != nil {
		t.Fatalf("read shipped .env.example: %v", err)
	}
	return string(raw)
}

// The shipped template documents every setting init writes: the local
// head's keys assigned once each, no key of another kind's head
// assigned. Each key stackKeys writes is assigned there once, empty, so
// the editor writes every one on its own line.
func TestShippedTemplateCarriesInitsAnchors(t *testing.T) {
	text := readShippedTemplate(t)
	f := parseEnvFile(text)
	for key, want := range map[string]string{"CYFR_BROWSER": "none", "CYFR_HOST": "localhost", "CYFR_PORT": "4000"} {
		if v, assigned := f.value(key); !assigned || v != want || len(f.assignments(key)) != 1 {
			t.Errorf("the shipped template's %s is %q (assigned: %v, on %d lines), want %s on one line", key, v, assigned, len(f.assignments(key)), want)
		}
	}
	for _, key := range []string{"CYFR_PUBLIC_URL", "CYFR_TAILNET_NODE_ID", "CADDY_ACME_EMAIL", "CYFR_PROXY_PUBLISH"} {
		if _, assigned := f.value(key); assigned {
			t.Errorf("the shipped template assigns %s, which none's head omits", key)
		}
	}
	for _, key := range []string{secretKeyBaseVar, keyringVar, instanceIDVar, backendsKeyVar, setupTokenVar, workerRootVar, serviceKeyVar, buildsKeyVar, corsOriginsVar, appArmorEnv} {
		if v, assigned := f.value(key); !assigned || v != "" || len(f.assignments(key)) != 1 {
			t.Errorf("the shipped template does not assign %s empty on one line (%q, assigned: %v)", key, v, assigned)
		}
	}
	if _, assigned := f.value(serviceIDVar); assigned {
		t.Errorf("the shipped template assigns %s; compose's default names the runtime role", serviceIDVar)
	}
}

// envValuesOf is the dotenv text's values as access.ReadEnvValues reads
// them, the one reader of .env values the CLI has.
func envValuesOf(text string) map[string]string {
	f, err := os.CreateTemp("", "cyfr-env-*")
	if err != nil {
		panic(err)
	}
	defer os.Remove(f.Name())
	if _, err := f.WriteString(text); err != nil {
		panic(err)
	}
	if err := f.Close(); err != nil {
		panic(err)
	}
	values, err := access.ReadEnvValues(f.Name())
	if err != nil {
		panic(err)
	}
	return values
}

// value reads key from the file's text as access.ReadEnvValues reads it,
// assigned whether any line assigns it.
func (f *envFile) value(key string) (value string, assigned bool) {
	value, assigned = envValuesOf(f.String())[key]
	return value, assigned
}

// withStackKeys is text with the stack keys it lacks (stackKeys) written
// through the engine's editor, as init writes an existing .env.
func withStackKeys(text string) (string, []envChange, error) {
	add, changes, err := stackKeys(envValuesOf(text), false)
	if err != nil {
		return "", nil, err
	}
	out, err := access.EditEnv([]byte(text), add, nil)
	return string(out), changes, err
}

// .env is written through the engine's editor, with the grammar it is read
// with: a quoted value running across lines is one value, whose lines are
// never read as assignments, whatever they look like, in the `=` and the
// `:` form. init's minting and restore's bar keep it byte for byte and
// write their own assignments.
func TestEnvWritesKeepQuotedValuesWhole(t *testing.T) {
	for _, form := range []string{"=", ": "} {
		quoted := "CUSTOM='first\n" + corsOriginsVar + form + "literal quoted data\n" + restoreBarrier + form + "more quoted data\nlast'\n"
		path := filepath.Join(t.TempDir(), ".env")
		if err := os.WriteFile(path, []byte(quoted), 0600); err != nil {
			t.Fatal(err)
		}
		before, err := access.ReadEnvValues(path)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := ensureEnvFileKeys(path); err != nil {
			t.Fatal(err)
		}
		after, err := access.ReadEnvValues(path)
		if err != nil {
			t.Fatal(err)
		}
		if after["CUSTOM"] != before["CUSTOM"] {
			t.Errorf("init (%q form) changed the quoted value from %q to %q", form, before["CUSTOM"], after["CUSTOM"])
		}
		if cors, ok := after[corsOriginsVar]; !ok || cors != "" {
			t.Errorf("init (%q form) did not write its own %s assignment (%q, %v)", form, corsOriginsVar, cors, ok)
		}

		barred := barredEnv(t, []byte(quoted), "/tmp/snapshot")
		if !strings.HasPrefix(string(barred), quoted) {
			t.Errorf("the bar (%q form) changed the quoted value's bytes: %q", form, barred)
		}
		if v := envValuesOf(string(barred)); v[restoreBarrier] != "/tmp/snapshot" || v["CUSTOM"] != before["CUSTOM"] {
			t.Errorf("the bar (%q form) reads as %q beside %q", form, v[restoreBarrier], v["CUSTOM"])
		}
	}
}

// newEnvFromTemplate is the .env init writes from the shipped template: the
// keys minted, then the local head written.
func newEnvFromTemplate(t *testing.T) (string, []envChange) {
	t.Helper()
	text, changes, _, err := newEnv(writeTemp(t, ".env.example", readShippedTemplate(t)), noDevices(), false)
	if err != nil {
		t.Fatal(err)
	}
	return string(text), changes
}

// Every key init writes into the shipped .env.example lands on the line the
// template assigns it on, every other line kept, and nothing is appended;
// the result is the pair-consistent .env, reached from this computer only, that the
// stack boots from.
func TestRenderEnvFileShippedTemplate(t *testing.T) {
	raw := readShippedTemplate(t)
	got, changes := newEnvFromTemplate(t)
	if strings.Count(got, "\n") != strings.Count(raw, "\n") {
		t.Errorf("keys were appended to the shipped template instead of set on its lines:\n%s", got)
	}
	var added []string
	for _, c := range changes {
		added = append(added, c.key)
	}
	// A fresh .env gets the keyring, the CYFR's id and the builds key too,
	// so a new home starts and builds.
	if want := []string{secretKeyBaseVar, backendsKeyVar, setupTokenVar, workerRootVar, serviceKeyVar, appArmorEnv, keyringVar, instanceIDVar, buildsKeyVar, link.KeyVar, link.PublicVar, link.SecretVar}; !slices.Equal(added, want) {
		t.Errorf("added %v, want %v", added, want)
	}
	assertStackPairs(t, got, defaultServiceID)
	// The keyring is the CYFR's own, never the key base's: 32 random bytes
	// under their own label, which is the primary, and another .env's is
	// another.
	first := assertKeyring(t, got)
	again, _ := newEnvFromTemplate(t)
	if second := assertKeyring(t, again); bytes.Equal(first, second) {
		t.Errorf("two new .env files hold the same keyring key")
	}
	// The CYFR's id, as cyfr reads it (Prima.Instance.valid_id?/1): 16
	// characters of [a-z2-7], and another .env's is another.
	id, _ := parseEnvFile(got).value(instanceIDVar)
	if !regexp.MustCompile(`^[a-z2-7]{16}$`).MatchString(id) {
		t.Errorf("a fresh .env's %s is %q, not 16 characters of [a-z2-7]", instanceIDVar, id)
	}
	if other, _ := parseEnvFile(again).value(instanceIDVar); other == id {
		t.Errorf("two new .env files name the same CYFR, %s", id)
	}
	if v, _ := parseEnvFile(got).value(buildsKeyVar); !regexp.MustCompile(`^[0-9a-f]{64}$`).MatchString(v) {
		t.Errorf("a fresh .env's %s is %q, not a minted key", buildsKeyVar, v)
	}

	// The template assigns the empty allowlist itself, so `cp .env.example
	// .env` boots a release too; init has nothing to add and leaves it.
	f := parseEnvFile(got)
	if cors, assigned := f.value(corsOriginsVar); !assigned || cors != "" {
		t.Errorf("the shipped template's %s is %q (assigned: %v)", corsOriginsVar, cors, assigned)
	}

	env := envAssignments(writeTemp(t, ".env", got))
	boot, err := access.ResolveBoot(access.BootInput{File: env, Process: env, Release: true})
	if err != nil {
		t.Fatalf("the .env init writes does not boot: %v", engineFailure(err))
	}
	if boot.Head.Browser != access.BrowserNone || boot.BrowserAddress != "" || boot.Head.Port != 4000 || !slices.Equal(boot.Head.Profiles, []string{access.ProfileLink}) || boot.Tunnel != access.DefaultSocket {
		t.Errorf("a project fresh from init is reached as %+v at %q, want no browser address on port 4000 and the link on", boot.Head, boot.BrowserAddress)
	}
	if private, err := access.ResolveLink(env[link.PublicVar], 4000); err != nil || !strings.HasPrefix(private, "http://h-") || !strings.HasSuffix(private, ".localhost:4000") {
		t.Errorf("a project fresh from init has the private address %q (%v)", private, err)
	}
	if _, again, err := stackKeys(envValuesOf(got), false); err != nil || len(again) != 0 {
		t.Errorf("a second init changes %v (%v)", again, err)
	}
}

// writeTemp writes text to a file named name in a directory of the test's
// own and answers its path.
func writeTemp(t *testing.T, name, text string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), name)
	if err := os.WriteFile(path, []byte(text), 0600); err != nil {
		t.Fatal(err)
	}
	return path
}

// A new CYFR given a public address is answered at that address: the .env
// for a public name names the https origin the name implies, the one
// Sanctum.origin/0 and every policy derived from it read. Through init
// itself, then the access engine's switch of the stopped stack.
func TestANewCYFRWritesThePublicURLItsAddressImplies(t *testing.T) {
	newInitProject(t)
	holdShippedCompose(t)
	useRealEngine(t, &stoppedDocker{})
	var out bytes.Buffer
	if err := initThenPublic(context.Background(), "", &out); err != nil {
		t.Fatalf("the first run's files, then cyfr access browser domain: %v\n%s", err, out.String())
	}
	got, err := os.ReadFile(".env")
	if err != nil {
		t.Fatal(err)
	}
	if url, assigned := parseEnvFile(string(got)).value("CYFR_PUBLIC_URL"); !assigned || url != "https://cyfr.example.com" {
		t.Errorf("init for cyfr.example.com writes CYFR_PUBLIC_URL %q (assigned: %v), want https://cyfr.example.com", url, assigned)
	}
}

// assertKeyring checks the keyring a new .env holds, as cyfr reads
// CYFR_CRYPTO_KEYRING: JSON naming its primary label and one key of 32
// bytes, base64, under it, and answers the key.
func assertKeyring(t *testing.T, text string) []byte {
	t.Helper()
	f := parseEnvFile(text)
	raw, _ := f.value(keyringVar)
	var ring struct {
		Primary string            `json:"primary"`
		Keys    map[string]string `json:"keys"`
	}
	if err := json.Unmarshal([]byte(raw), &ring); err != nil || ring.Primary == "" || len(ring.Keys) != 1 {
		t.Fatalf("%s does not read as a keyring of one key (%v)", keyringVar, err)
	}
	key, err := base64.StdEncoding.DecodeString(ring.Keys[ring.Primary])
	if err != nil || len(key) != 32 {
		t.Fatalf("%s's primary %q is not 32 bytes of base64 (%d bytes, %v)", keyringVar, ring.Primary, len(key), err)
	}
	if secret, _ := f.value(secretKeyBaseVar); strings.Contains(raw, secret) {
		t.Errorf("%s holds %s", keyringVar, secretKeyBaseVar)
	}
	return key
}

// assertStackPairs checks what init promises of a .env: every key well
// formed, the service key the one the root derives for serviceID, and the
// builds URL and key set together.
func assertStackPairs(t *testing.T, text, serviceID string) {
	t.Helper()
	f := parseEnvFile(text)
	hexKey := regexp.MustCompile(`^[0-9A-Fa-f]{64}$`)
	for _, key := range []string{backendsKeyVar, workerRootVar, serviceKeyVar} {
		if v, _ := f.value(key); !hexKey.MatchString(v) {
			t.Errorf("%s is %q, not 64 hexadecimal digits", key, v)
		}
	}
	if v, _ := f.value(secretKeyBaseVar); len(v) < 64 {
		t.Errorf("%s is %q", secretKeyBaseVar, v)
	}
	rootText, _ := f.value(workerRootVar)
	serviceKey, _ := f.value(serviceKeyVar)
	if root, ok := decodeHexKey(rootText); !ok || serviceKey != hex.EncodeToString(workerKey(root, serviceID)) {
		t.Errorf("%s does not derive from %s for %s", serviceKeyVar, workerRootVar, serviceID)
	}
	// Unassigned, the application's configured list stands, which a
	// deployment's own configuration may set; a wildcard here would open the
	// door a release with sign-in configured refuses to boot behind.
	cors, assigned := f.value(corsOriginsVar)
	if !assigned {
		t.Errorf("%s is not assigned, so the wildcard default stands", corsOriginsVar)
	}
	if strings.Contains(cors, "*") {
		t.Errorf("%s is %q", corsOriginsVar, cors)
	}
}

// Each state of an existing .env, as the plan names them: init adds only the
// keys it lacks and only consistently, never rewrites a key present, and
// refuses — writing nothing — a service key without its root or one that
// does not derive from the root present.
func TestEnsureStackKeysOverAnExistingEnv(t *testing.T) {
	const root = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
	rootBytes, _ := decodeHexKey(root)
	runtimeKey := hex.EncodeToString(workerKey(rootBytes, "wrk_locus"))
	otherKey := hex.EncodeToString(workerKey(rootBytes, "wrk_other"))
	const buildsKey = "b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1"
	const setupToken = "5e75e75e75e75e75e75e75e75e75e75e75e75e75e75e75e75e75e75e75e75e75"
	base := "CYFR_SECRET_KEY_BASE=kept-secret-key-base-kept-secret-key-base-kept-secret-key-base-kept\nCYFR_LOCUS_BACKENDS_KEY=" + buildsKey + "\nCYFR_SETUP_TOKEN=" + setupToken + "\nCYFR_LOCUS_APPARMOR=" + apparmor.ProfileName + "\n"
	// builds is a builds key, which builds are on with.
	const builds = "CYFR_LOCUS_BUILDS_KEY=" + buildsKey + "\n"

	cases := []struct {
		name    string
		body    string
		added   []string
		kept    map[string]string // settings that must read exactly so afterwards
		service string
		refusal string // a fragment of the refusal, when init refuses
	}{
		{
			name:    "no root and no service key: both are minted, and the builds key is kept",
			body:    base + builds + "CYFR_LOCUS_RUNTIME_ROOT=\nLOCUS_RUNTIME_KEY=\n",
			added:   []string{workerRootVar, serviceKeyVar, corsOriginsVar},
			kept:    map[string]string{buildsKeyVar: buildsKey},
			service: "wrk_locus",
		},
		{
			name:    "a root and no service key: the key is derived from that root",
			body:    base + builds + "CYFR_LOCUS_RUNTIME_ROOT=" + root + "\n# LOCUS_RUNTIME_KEY=\n",
			added:   []string{serviceKeyVar, corsOriginsVar},
			kept:    map[string]string{workerRootVar: root},
			service: "wrk_locus",
		},
		{
			name:    "a root spelled in capitals derives the same key",
			body:    base + builds + "CYFR_LOCUS_RUNTIME_ROOT=\"" + strings.ToUpper(root) + "\"\n",
			added:   []string{serviceKeyVar, corsOriginsVar},
			kept:    map[string]string{workerRootVar: strings.ToUpper(root)},
			service: "wrk_locus",
		},
		{
			name:    "a service id .env names is the one the key derives for",
			body:    base + builds + "CYFR_LOCUS_RUNTIME_ROOT=" + root + "\nLOCUS_RUNTIME_SERVICE_ID=wrk_other\n",
			added:   []string{serviceKeyVar, corsOriginsVar},
			kept:    map[string]string{serviceKeyVar: otherKey},
			service: "wrk_other",
		},
		{
			name:    "a consistent pair is kept as it is",
			body:    base + builds + "CYFR_LOCUS_RUNTIME_ROOT=" + root + "\nLOCUS_RUNTIME_KEY=" + runtimeKey + "\n",
			added:   []string{corsOriginsVar},
			kept:    map[string]string{workerRootVar: root, serviceKeyVar: runtimeKey},
			service: "wrk_locus",
		},
		{
			name:    "a service key without a root is refused",
			body:    base + "CYFR_LOCUS_RUNTIME_ROOT=\nLOCUS_RUNTIME_KEY=" + runtimeKey + "\n",
			refusal: "LOCUS_RUNTIME_KEY is set in .env but CYFR_LOCUS_RUNTIME_ROOT, the root it is derived from, is not",
		},
		{
			name:    "a service key another root derives is refused",
			body:    base + "CYFR_LOCUS_RUNTIME_ROOT=" + strings.Repeat("ab", 32) + "\nLOCUS_RUNTIME_KEY=" + runtimeKey + "\n",
			refusal: "LOCUS_RUNTIME_KEY in .env is not the key CYFR_LOCUS_RUNTIME_ROOT derives for LOCUS_RUNTIME_SERVICE_ID wrk_locus",
		},
		{
			name:    "a service key derived for another service id is refused",
			body:    base + "CYFR_LOCUS_RUNTIME_ROOT=" + root + "\nLOCUS_RUNTIME_SERVICE_ID=wrk_other\nLOCUS_RUNTIME_KEY=" + runtimeKey + "\n",
			refusal: "for LOCUS_RUNTIME_SERVICE_ID wrk_other",
		},
		{
			name:    "a malformed service key is refused",
			body:    base + "CYFR_LOCUS_RUNTIME_ROOT=" + root + "\nLOCUS_RUNTIME_KEY=abc\n",
			refusal: "is not the key CYFR_LOCUS_RUNTIME_ROOT derives",
		},
		{
			name:    "a malformed root is refused",
			body:    base + "CYFR_LOCUS_RUNTIME_ROOT=" + root[:63] + "\n",
			refusal: "CYFR_LOCUS_RUNTIME_ROOT in .env is not 64 hexadecimal digits",
		},
		{
			name:    "a malformed service id is refused",
			body:    base + "LOCUS_RUNTIME_SERVICE_ID=runtime\n",
			refusal: "LOCUS_RUNTIME_SERVICE_ID in .env is \"runtime\"",
		},
		{
			// The last assignment is the one compose and cyfr read.
			name:    "a root assigned twice is its last assignment",
			body:    base + builds + "CYFR_LOCUS_RUNTIME_ROOT=\nexport CYFR_LOCUS_RUNTIME_ROOT=" + root + "\n",
			added:   []string{serviceKeyVar, corsOriginsVar},
			kept:    map[string]string{workerRootVar: root},
			service: "wrk_locus",
		},
		{
			// .env is read as compose reads it, so a pair spelled
			// `export NAME=` and `NAME: value` is the pair, kept.
			name:    "a consistent pair in the export and colon forms is kept",
			body:    base + builds + "export CYFR_LOCUS_RUNTIME_ROOT=" + root + "\nLOCUS_RUNTIME_KEY: " + runtimeKey + "\n",
			added:   []string{corsOriginsVar},
			kept:    map[string]string{workerRootVar: root, serviceKeyVar: runtimeKey},
			service: "wrk_locus",
		},
		{
			name:  "a builds key set empty is builds turned off, and left so",
			body:  base + "CYFR_LOCUS_RUNTIME_ROOT=" + root + "\nLOCUS_RUNTIME_KEY=" + runtimeKey + "\nCYFR_LOCUS_BUILDS_KEY=\n",
			added: []string{corsOriginsVar},
		},
		{
			name:  "an allowlist .env assigns is kept, empty or not",
			body:  base + "CYFR_LOCUS_RUNTIME_ROOT=" + root + "\nLOCUS_RUNTIME_KEY=" + runtimeKey + "\nCYFR_LOCUS_BUILDS_KEY=\nCYFR_CORS_ALLOWED_ORIGINS=https://app.example.com\n",
			added: nil,
			kept:  map[string]string{corsOriginsVar: "https://app.example.com"},
		},
		{
			name:  "a setup token .env holds is kept as it is",
			body:  base + "CYFR_LOCUS_RUNTIME_ROOT=" + root + "\nLOCUS_RUNTIME_KEY=" + runtimeKey + "\nCYFR_LOCUS_BUILDS_KEY=\nCYFR_CORS_ALLOWED_ORIGINS=\n",
			added: nil,
			kept:  map[string]string{setupTokenVar: setupToken},
		},
		{
			name:  "a setup token assigned empty is minted",
			body:  strings.Replace(base, setupToken, "", 1) + "CYFR_LOCUS_RUNTIME_ROOT=" + root + "\nLOCUS_RUNTIME_KEY=" + runtimeKey + "\nCYFR_LOCUS_BUILDS_KEY=\nCYFR_CORS_ALLOWED_ORIGINS=\n",
			added: []string{setupTokenVar},
		},
		{
			name:  "no line for any key: each is appended, no builds key is builds off, and no keyring is minted for data sealed under another",
			body:  "CYFR_HOST=localhost",
			added: []string{secretKeyBaseVar, backendsKeyVar, setupTokenVar, workerRootVar, serviceKeyVar, corsOriginsVar, appArmorEnv},
			kept:  map[string]string{"CYFR_HOST": "localhost"},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, changes, err := withStackKeys(tc.body)
			if tc.refusal != "" {
				if err == nil || !strings.Contains(err.Error(), tc.refusal) || !strings.HasSuffix(err.Error(), ".env is unchanged.") {
					t.Fatalf("want a refusal saying %q, got %v", tc.refusal, err)
				}
				if got != "" || changes != nil {
					t.Errorf("a refusal wrote %q, %v", got, changes)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			var added []string
			for _, c := range changes {
				added = append(added, c.key)
			}
			if !slices.Equal(added, tc.added) {
				t.Errorf("added %v, want %v", added, tc.added)
			}
			f := parseEnvFile(got)
			for key, want := range tc.kept {
				if v, _ := f.value(key); want != "" && v != want {
					t.Errorf("%s changed to %q", key, v)
				}
			}
			for _, key := range added {
				if len(f.assignments(key)) > 1 {
					t.Errorf("%s is assigned twice", key)
				}
			}
			if tc.service != "" {
				assertStackPairs(t, got, tc.service)
			}
			if key, _ := f.value(buildsKeyVar); !strings.Contains(tc.body, builds) && key != "" {
				t.Errorf("builds turned on (%s set)", buildsKeyVar)
			}
			// Every line of the input that init had no key to write on is
			// still there, unchanged.
			for _, line := range strings.Split(tc.body, "\n") {
				if !strings.Contains(got, line) && !strings.HasSuffix(line, "=") && !strings.HasPrefix(line, "#") {
					t.Errorf("line %q was rewritten", line)
				}
			}
		})
	}
}

// At the file: a refused .env is left byte for byte, and one init
// completes keeps its mode and every line init had no key for.
func TestEnsureEnvFileKeys(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, ".env")

	refused := "# mine\nCYFR_LOCUS_RUNTIME_ROOT=\nLOCUS_RUNTIME_KEY=" + strings.Repeat("ab", 32) + "\n"
	if err := os.WriteFile(path, []byte(refused), 0640); err != nil {
		t.Fatal(err)
	}
	if _, err := ensureEnvFileKeys(path); err == nil {
		t.Fatal("a service key without its root was accepted")
	}
	if got, _ := os.ReadFile(path); string(got) != refused {
		t.Errorf("a refused .env was written:\n%s", got)
	}

	partial := "# mine\nCYFR_HOST=cyfr.example.com\nCYFR_LOCUS_RUNTIME_ROOT=\n"
	if err := os.WriteFile(path, []byte(partial), 0640); err != nil {
		t.Fatal(err)
	}
	// WriteFile's mode passes through the process umask (077 under
	// scripts/heavy-check.sh); the mode init must keep is set outright.
	if err := os.Chmod(path, 0640); err != nil {
		t.Fatal(err)
	}
	changes, err := ensureEnvFileKeys(path)
	if err != nil || len(changes) == 0 {
		t.Fatalf("changes %v, %v", changes, err)
	}
	got, _ := os.ReadFile(path)
	if !strings.HasPrefix(string(got), "# mine\nCYFR_HOST=cyfr.example.com\nCYFR_LOCUS_RUNTIME_ROOT=") {
		t.Errorf("the file's own lines moved:\n%s", got)
	}
	assertStackPairs(t, string(got), defaultServiceID)
	if info, _ := os.Stat(path); info.Mode().Perm() != 0640 {
		t.Errorf("mode %v, want 0640", info.Mode().Perm())
	}

	// Complete, it is not written again.
	before, _ := os.Stat(path)
	if changes, err := ensureEnvFileKeys(path); err != nil || len(changes) != 0 {
		t.Errorf("a complete .env changed: %v, %v", changes, err)
	}
	if after, _ := os.Stat(path); !after.ModTime().Equal(before.ModTime()) {
		t.Error("a complete .env was rewritten")
	}
	if leftovers, _ := filepath.Glob(filepath.Join(dir, ".*.tmp-*")); len(leftovers) != 0 {
		t.Errorf("temporary files left behind: %v", leftovers)
	}
}

// .env's replacement is written beside it as `..env.tmp-*` (writeFileAtomic,
// as the engine's durable write names it) and gone on every path a living
// process takes, a write that fails included; only a process that died
// inside the write leaves one, which the project's .gitignore ignores.
func TestEnvWritesLeaveNoTemporaryFile(t *testing.T) {
	dir := t.TempDir()
	if err := writeFileAtomic(filepath.Join(dir, ".env"), []byte("A=1\n"), 0600); err != nil {
		t.Fatal(err)
	}
	// A directory where .env goes: the rename fails after the temporary
	// file is written.
	if err := os.Mkdir(filepath.Join(dir, "sub"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(dir, "sub", ".env", "kept"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := writeFileAtomic(filepath.Join(dir, "sub", ".env"), []byte("A=1\n"), 0600); err == nil {
		t.Fatal("a write over a directory succeeded")
	}
	for _, d := range []string{dir, filepath.Join(dir, "sub")} {
		if left, _ := filepath.Glob(filepath.Join(d, "..env.tmp-*")); len(left) != 0 {
			t.Errorf("a write left %v", left)
		}
	}
}

func TestImagesFromCompose(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "docker-compose.yml")
	body := `services:
  cyfr:
    image: ghcr.io/cyfrworks/cyfr:latest
  caddy:
    image: caddy:2-alpine
    profiles: ["domain"]
  locus:
    image: ghcr.io/cyfrworks/cyfr-locus:latest
  locus-guard:
    image: ghcr.io/cyfrworks/cyfr-locus:latest
  source-built:
    build:
      context: .
`
	if err := os.WriteFile(path, []byte(body), 0644); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		profiles []string
		want     []string
	}{
		{nil, []string{"ghcr.io/cyfrworks/cyfr:latest", "ghcr.io/cyfrworks/cyfr-locus:latest"}},
		{[]string{"domain"}, []string{"ghcr.io/cyfrworks/cyfr:latest", "caddy:2-alpine", "ghcr.io/cyfrworks/cyfr-locus:latest"}},
		{[]string{"other"}, []string{"ghcr.io/cyfrworks/cyfr:latest", "ghcr.io/cyfrworks/cyfr-locus:latest"}},
	} {
		got := imagesFromCompose(path, tc.profiles)
		if strings.Join(got, ",") != strings.Join(tc.want, ",") {
			t.Errorf("profiles %v: images mismatch\n  got:  %v\n  want: %v", tc.profiles, got, tc.want)
		}
	}

	if imagesFromCompose(filepath.Join(dir, "missing.yml"), nil) != nil {
		t.Error("expected nil for a missing file")
	}
}

// The shipped compose file: the cyfr-locus image is pulled once, for
// locus and locus-guard, which always start.
func TestShippedComposePullsTheLocusImageOnce(t *testing.T) {
	const image = "ghcr.io/cyfrworks/cyfr-locus:latest"
	compose := filepath.Join("..", "..", "..", "docker-compose.yml")
	n := 0
	for _, img := range imagesFromCompose(compose, nil) {
		if img == image {
			n++
		}
	}
	if n != 1 {
		t.Errorf("the Locus image is pulled %d times, want once for locus and locus-guard", n)
	}
}

// `cyfr up --force` lays the tarball's deploy files down again, the
// seccomp profiles among them as `cyfr update` refreshes them, so a forced
// init never keeps a profile older than the images it pulls; a dev
// build, whose tarball is a no-op, removes none.
func TestForceRefetchesTheSeccompProfiles(t *testing.T) {
	got := forceRefetched(true)
	for _, want := range append([]string{"docker-compose.yml", "Caddyfile"}, scaffold.SeccompProfiles...) {
		if !slices.Contains(got, want) {
			t.Errorf("cyfr up --force re-fetches %v, which lacks %s", got, want)
		}
	}
	for _, kept := range []string{".env", ".env.example"} {
		if slices.Contains(got, kept) {
			t.Errorf("cyfr up --force re-fetches %s, which it must keep", kept)
		}
	}
	if dev := forceRefetched(false); len(dev) != 0 {
		t.Errorf("a dev build's cyfr up --force removes %v, which its no-op tarball cannot replace", dev)
	}
}

// upForced is cyfr up --force in the scenario's folder.
func upForced(t *testing.T) error {
	t.Helper()
	_, err := runCommand(t, t.Context(), "up", "--force", "--no-pull")
	return err
}

// cyfr up --force by a cyfr whose release's schema is not the one the
// folder's CYFR was built from is refused as cyfr update refuses it, before
// anything of the folder is written, anything fetched or stopped: through
// the running cyfr, or offline from the stopped one's image. A schema that
// cannot be read is refused too.
func TestUpForceRefusesACYFRAnotherSchemaBuilt(t *testing.T) {
	const other = "This CYFR's database was built from schema a0a0a0a0a0a0…, and release 0.9.0 runs only on a database built from schema 5e5e5e5e5e5e…: there is no upgrade path between them, so nothing was stopped or changed.\n" +
		"This CYFR works as it did. To keep it, put its own cyfr back: run 'cyfr update --version 0.8.0'.\n"
	for _, c := range []struct {
		name, schema string
		running      bool
		want         string
	}{
		{"running", "CYFR_SCHEMA=" + schemaOther + "\nCYFR_RELEASE=0.8.0\n", true, other},
		{"stopped", "CYFR_SCHEMA=" + schemaOther + "\nCYFR_RELEASE=0.8.0\n", false, other},
		{"unread", "booting\n", true, "cyfr up --force could not read which schema this CYFR's database was built from (0 lines starting CYFR_SCHEMA=, want one), and release 0.9.0 runs only on a database built from its own schema; nothing was stopped or changed. Fix the cause and run 'cyfr up --force' again"},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.answer("schema.out", c.schema)
			if !c.running {
				s.answer("cyfrps.out", "")
			}
			before := treeOf(t, s.project)
			err := upForced(t)
			if err == nil || !strings.HasPrefix(err.Error(), c.want) {
				t.Fatalf("cyfr up --force answered %v, want\n%s", err, c.want)
			}
			if got, want := s.log(), s.schemaRead(c.running); !slices.Equal(got, want) {
				t.Errorf("docker ran\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
			}
			if after := treeOf(t, s.project); !maps.Equal(after, before) {
				t.Errorf("the refused cyfr up --force changed CYFR's folder:\nbefore %v\nafter  %v", before, after)
			}
		})
	}
}

// cyfr up --force lays the files down again for a CYFR its own release's
// schema built; for one docker-compose.yml names at this release already,
// whose schema it does not ask; and for a stopped one whose
// docker-compose.yml names no cyfr, which leaves none to ask.
func TestUpForceLaysTheFilesDownForItsOwnSchema(t *testing.T) {
	onRelease := strings.ReplaceAll(string(shippedCompose(t)), "ghcr.io/cyfrworks/cyfr:latest", "ghcr.io/cyfrworks/cyfr:"+testVersion+"@"+digestCyfr)
	for _, c := range []struct {
		name, compose, schema string
		running, asked        bool
	}{
		{"another release on the same schema", string(shippedCompose(t)), "CYFR_SCHEMA=" + schemaRelease + "\nCYFR_RELEASE=0.8.0\n", true, true},
		{"on this release", onRelease, "booting\n", false, false},
		{"a file that names no cyfr, stopped", "services: {}\n", "booting\n", false, false},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newUpdateScenario(t, []byte(c.compose), nil)
			s.answer("schema.out", c.schema)
			if !c.running {
				s.answer("cyfrps.out", "")
			}
			shipped := shippedCompose(t)
			fetchScaffold = func(string) (scaffoldRelease, error) {
				return releaseFiles{"docker-compose.yml": shipped}, nil
			}
			if err := upForced(t); err != nil {
				t.Fatalf("cyfr up --force answered %v", err)
			}
			if got, _ := os.ReadFile("docker-compose.yml"); !bytes.Equal(got, shipped) {
				t.Errorf("docker-compose.yml was not laid down again:\n%s", got)
			}
			if asked := s.hasCall("exec c0ffee bin/cyfr rpc " + testSchema); asked != c.asked {
				t.Errorf("the schema was asked %v, want %v:\n%s", asked, c.asked, strings.Join(s.log(), "\n"))
			}
			if !s.hasCall("ENGINE start up") {
				t.Errorf("CYFR was not started:\n%s", strings.Join(s.log(), "\n"))
			}
		})
	}
}

// A CYFR whose docker-compose.yml is gone holds no CYFR set up, and cyfr up
// lays its own release's down: refused, before anything is written, where
// the cyfr that still runs there was built from another schema, and done
// where none runs to ask.
func TestUpOverARunningCYFRWithNoComposeFileReadsItsSchema(t *testing.T) {
	gone := func(t *testing.T) *updateScenario {
		s := newFirstRunScenario(t)
		s.edit(".env", scenarioEnv)
		s.edit("data/cyfr.db", "sqlite-main")
		s.answer("schema.out", "CYFR_SCHEMA="+schemaOther+"\nCYFR_RELEASE=0.8.0\n")
		return s
	}
	s := gone(t)
	before := treeOf(t, s.project)
	if out, err := firstUp(t, true); err == nil || !strings.HasPrefix(err.Error(), "This CYFR's database was built from schema a0a0a0a0a0a0…") ||
		!strings.Contains(err.Error(), "run 'cyfr update --version 0.8.0'") {
		t.Fatalf("cyfr up over a running CYFR of another schema answered %v\n%s", err, out)
	}
	if after := treeOf(t, s.project); !maps.Equal(after, before) {
		t.Errorf("the refused cyfr up changed CYFR's folder:\nbefore %v\nafter  %v", before, after)
	}

	s = gone(t)
	s.answer("cyfrps.out", "")
	if out, err := firstUp(t, true); err != nil || !fileExists("docker-compose.yml") {
		t.Fatalf("cyfr up where no cyfr runs to ask answered %v\n%s", err, out)
	}
}

// A first run stops when the scaffold of its release fails verification,
// naming the release and that nothing was extracted, and when the download
// itself fails, saying the network is the likely cause and what to run.
func TestScaffoldDownloadFailure(t *testing.T) {
	unverified := fmt.Errorf("checksums.txt for 1.2.3: %w: not signed by the release workflow", release.ErrUnverified)
	err := scaffoldDownloadFailure("1.2.3", unverified, "cyfr up")
	if !errors.Is(err, release.ErrUnverified) || !strings.Contains(err.Error(), "1.2.3") || !strings.Contains(err.Error(), "nothing was extracted") {
		t.Errorf("the refusal is %v", err)
	}

	transport := errors.New("checksums.txt: download https://example.invalid/checksums.txt: HTTP 503")
	want := "CYFR's files for release 1.2.3 could not be downloaded (checksums.txt: download https://example.invalid/checksums.txt: HTTP 503), so nothing was started. This is most often the network: check that this computer reaches github.com, then run `cyfr up` again"
	if err := scaffoldDownloadFailure("1.2.3", transport, "cyfr up"); err == nil || err.Error() != want {
		t.Errorf("a failed download ends with %v, want %q", err, want)
	}
}

func TestFileExists(t *testing.T) {
	dir := t.TempDir()
	if fileExists(dir + "/nope") {
		t.Error("fileExists returned true for a missing path")
	}
	if !fileExists(dir) {
		t.Error("fileExists returned false for an existing directory")
	}
}

type roundTripper func(*http.Request) (*http.Response, error)

func (f roundTripper) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

// The first run stops on a scaffold its release's signed checksums.txt does
// not name, rather than warn and go on to an unpinned warm pull: the real
// download path, under the vector file's test trust root, answers a
// verification failure, and init reads it as one.
func TestInitRefusesAlteredScaffold(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "tests", "fixtures", "release_manifest.json"))
	if err != nil {
		t.Fatal(err)
	}
	var fixture struct {
		Signature struct {
			TrustedRoot json.RawMessage `json:"trusted_root"`
			Checksums   struct {
				Version   string          `json:"version"`
				Checksums string          `json:"checksums"`
				Bundle    json.RawMessage `json:"bundle"`
			} `json:"checksums"`
		} `json:"signature"`
	}
	if err := json.Unmarshal(raw, &fixture); err != nil {
		t.Fatal(err)
	}
	trusted, err := root.NewTrustedRootFromJSON(fixture.Signature.TrustedRoot)
	if err != nil {
		t.Fatal(err)
	}
	savedTrust, savedTransport := release.TrustMaterial, http.DefaultTransport
	t.Cleanup(func() { release.TrustMaterial, http.DefaultTransport = savedTrust, savedTransport })
	release.TrustMaterial = func(context.Context) (root.TrustedMaterial, error) { return trusted, nil }
	checksums := fixture.Signature.Checksums
	http.DefaultTransport = roundTripper(func(r *http.Request) (*http.Response, error) {
		var content string
		switch filepath.Base(r.URL.Path) {
		case "checksums.txt":
			content = checksums.Checksums
		case "checksums.txt.sigstore.json":
			content = string(checksums.Bundle)
		case "cyfr-scaffold.tar.gz":
			content = "tampered scaffold"
		default:
			return nil, fmt.Errorf("unexpected request: %s", r.URL)
		}
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(content)), Header: make(http.Header), Request: r}, nil
	})
	t.Chdir(t.TempDir())

	_, downloadErr := scaffold.Fetch(checksums.Version)
	if downloadErr == nil || !strings.Contains(downloadErr.Error(), "checksum mismatch") {
		t.Fatalf("expected the checksum mismatch, got %v", downloadErr)
	}
	if stop := scaffoldDownloadFailure(checksums.Version, downloadErr, "cyfr up"); !errors.Is(stop, release.ErrUnverified) {
		t.Fatalf("the refusal of a tarball the signed checksums.txt refused is %v", stop)
	}
}

// The first run's .gitignore ignores the snapshots `cyfr update` takes
// under backups/, each of which holds the keyring and the database, and
// the access engine's state under .cyfr/, beside the runtime state and the
// environment files.
func TestTheFirstRunIgnoresTheSnapshots(t *testing.T) {
	// The stand-in machine, at no terminal, its docker this test binary,
	// answering every call with success.
	standInMachine(t).reachable = true
	askTerminal = func() bool { return false }
	t.Chdir(t.TempDir())
	fake := os.Getenv("PATH")
	t.Setenv("FAKE_DOCKER_DIR", fake)
	dockerStandIn(t, fake)
	if err := firstRunHere(context.Background(), initOptions{}, io.Discard, io.Discard); err != nil {
		t.Fatalf("the first run: %v", err)
	}
	got, err := os.ReadFile(".gitignore")
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(string(got), "\n")
	for _, want := range []string{"/backups/", "/data/", "/.cyfr/", ".env", "..env.tmp-*"} {
		if !slices.Contains(lines, want) {
			t.Errorf(".gitignore lacks %s:\n%s", want, got)
		}
	}
}
