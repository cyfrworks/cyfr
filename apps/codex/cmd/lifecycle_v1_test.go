// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"bytes"
	"encoding/hex"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/apparmor"
	"github.com/cyfr/codex/internal/link"
)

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
