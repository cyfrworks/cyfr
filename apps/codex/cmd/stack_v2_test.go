// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package cmd

import (
	"encoding/hex"
	"go/build"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/link"
)

// A new .env has every key of the stack and the one id its home opens under
// for good, each another in another .env, and no keyring and no setup token:
// the teller makes the first and the home the second, and neither is kept
// there.
func TestANewEnvHasTheStacksKeysAndNoKeyring(t *testing.T) {
	got, changes := newEnvFromTemplate(t)
	var added []string
	for _, c := range changes {
		added = append(added, c.key)
	}
	want := []string{backendsKeyVar, workerRootVar, serviceKeyVar, appArmorEnv, instanceIDVar, buildsKeyVar, link.KeyVar, link.PublicVar, link.SecretVar}
	if !slices.Equal(added, want) {
		t.Errorf("a new .env was given %v, want %v", added, want)
	}
	if strings.Count(got, "\n") != strings.Count(readShippedTemplate(t), "\n") {
		t.Errorf("keys were appended to the shipped template instead of set on its lines:\n%s", got)
	}
	again, _ := newEnvFromTemplate(t)
	values, others := envValuesOf(got), envValuesOf(again)
	for _, key := range []string{backendsKeyVar, workerRootVar, serviceKeyVar, buildsKeyVar, link.PublicVar, link.SecretVar} {
		if !regexp.MustCompile(`^[0-9a-f]{64}$`).MatchString(values[key]) || values[key] == others[key] {
			t.Errorf("%s is %q, and %q in another .env; want 64 lowercase hexadecimal digits of its own", key, values[key], others[key])
		}
	}
	if id := values[instanceIDVar]; !regexp.MustCompile(`^[a-z2-7]{16}$`).MatchString(id) || id == others[instanceIDVar] {
		t.Errorf("%s is %q, and %q in another .env; want 16 characters of [a-z2-7] of its own", instanceIDVar, id, others[instanceIDVar])
	}
	root, _ := decodeHexKey(values[workerRootVar])
	if values[serviceKeyVar] != hex.EncodeToString(workerKey(root, defaultServiceID)) {
		t.Errorf("%s does not derive from %s", serviceKeyVar, workerRootVar)
	}
	for _, key := range []string{keyringVar, setupTokenVar} {
		if v, there := values[key]; there {
			t.Errorf("a new .env assigns %s=%q", key, v)
		}
	}
	if _, more, err := stackKeys(values, false); err != nil || len(more) != 0 {
		t.Errorf("the .env a first run wrote is given %v more (%v)", more, err)
	}
}

// An .env that is there is given the keys the stack needs and it lacks, and
// nothing else: never another id, under which its home does not open, nor
// another tunnel key, which every saved link names.
func TestAnExistingEnvIsGivenOnlyWhatTheStackLacks(t *testing.T) {
	const root = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
	bytes, _ := decodeHexKey(root)
	key := hex.EncodeToString(workerKey(bytes, "wrk_locus"))
	const profile = appArmorEnv + "=" + "mine\n"
	for name, c := range map[string]struct {
		env, refused string
		added        []string
	}{
		"nothing but an address": {env: "CYFR_HOST=localhost\n" + profile, added: []string{backendsKeyVar, workerRootVar, serviceKeyVar}},
		"a root and no key":      {env: backendsKeyVar + "=" + root + "\n" + workerRootVar + "=" + root + "\n" + profile, added: []string{serviceKeyVar}},
		"every key":              {env: backendsKeyVar + "=" + root + "\n" + workerRootVar + "=" + root + "\n" + serviceKeyVar + "=" + key + "\n" + profile},
		"a key and no root":      {env: serviceKeyVar + "=" + key + "\n" + profile, refused: "LOCUS_RUNTIME_KEY is set in .env but CYFR_LOCUS_RUNTIME_ROOT, the root it is derived from, is not"},
		"another root's key":     {env: workerRootVar + "=" + strings.Repeat("ab", 32) + "\n" + serviceKeyVar + "=" + key + "\n" + profile, refused: "LOCUS_RUNTIME_KEY in .env is not the key CYFR_LOCUS_RUNTIME_ROOT derives"},
	} {
		t.Run(name, func(t *testing.T) {
			got, changes, err := withStackKeys(c.env)
			if c.refused != "" {
				if err == nil || !strings.Contains(err.Error(), c.refused) || got != "" {
					t.Fatalf("answered %q, %v, want it refused with %q", got, err, c.refused)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			var added []string
			for _, change := range changes {
				if change.key != appArmorEnv {
					added = append(added, change.key)
				}
			}
			if !slices.Equal(added, c.added) {
				t.Errorf("added %v, want %v", added, c.added)
			}
			for name, value := range envValuesOf(c.env) {
				if after := envValuesOf(got)[name]; after != value && name != appArmorEnv {
					t.Errorf("%s changed from %q to %q", name, value, after)
				}
			}
		})
	}
}

// `cyfr up --enterprise` sets nothing up, whatever the folder holds, and says
// what a machine that hosts many CYFRs runs and how a CYFR is made there.
func TestUpEnterpriseNamesWhatAHostingMachineRuns(t *testing.T) {
	s := newFirstRunScenario(t)
	absent := filepath.Join(t.TempDir(), "cyfr")
	for name, folder := range map[string]string{"no folder": absent, "a CYFR's folder": s.project} {
		t.Run(name, func(t *testing.T) {
			t.Setenv(folderVar, folder)
			if folder == s.project {
				s.edit(".env", scenarioEnv)
				s.edit("docker-compose.yml", string(shippedCompose(t)))
			}
			before := folderOf(t, folder)
			askTerminal = func() bool { return false }
			out, err := runCommand(t, t.Context(), "up", "--no-pull", "--enterprise")
			if err == nil || !strings.Contains(err.Error(), "cyfr up sets up one CYFR, and nothing was changed") || !strings.HasSuffix(err.Error(), "  cyfr-hostd home create --address https://<its address>") {
				t.Fatalf("cyfr up --enterprise answered %v\n%s", err, out)
			}
			if after := folderOf(t, folder); !maps.Equal(before, after) || s.engine.starts != 0 {
				t.Errorf("the refused start left %v, was %v, after %d starts", after, before, s.engine.starts)
			}
		})
	}
}

// What a program of the stack ends with when it refuses to start is said as
// it said it, whichever program that was.
func TestARefusalToStartIsSaidAsItsProgramSaidIt(t *testing.T) {
	for _, said := range []string{
		"cyfrd: /srv/cyfr/home/home.json: this program writes to it, and a home is told by one it cannot",
		"cyfr-teller: the keyring is older than its floor",
		"[Locus] FATAL: a server holding LOCUS_RUNTIME_KEY serves the runtime alone.",
	} {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.answer("up.exit", "1")
		s.answer("logs.out", "starting\n"+said+"\n")
		err := upHere(t)
		if err == nil || !strings.HasSuffix(err.Error(), "\nA service refused to boot, and its log says why:\n  "+said) {
			t.Errorf("cyfr up answered %v, want %q", err, said)
		}
	}
}

// A CYFR whose folders cyfr would not write is none it can copy: each of its
// programs has its folder where a start makes it.
func TestAStackWithItsFoldersElsewhereIsRefused(t *testing.T) {
	for service, says := range map[string]string{
		access.CyfrService: "the cyfrd service has another folder at /srv/cyfr/home than data/home, so cyfr backup cannot snapshot it; nothing was changed",
		"teller":           "the teller service has another folder at /srv/cyfr/teller than data/teller, so cyfr backup cannot snapshot it; nothing was changed",
	} {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.editService(service, func(service map[string]any) {
			service["volumes"].([]any)[0].(map[string]any)["source"] = filepath.Join(s.project, "elsewhere")
		})
		if out, err := s.backup(); err == nil || err.Error() != says {
			t.Errorf("cyfr backup answered %v, want %q\n%s", err, says, out)
		}
		s.nothingStopped()
		s.noBackups()
	}
}

// An `up --force` reads the schema of a stopped CYFR that has a database, from
// the image its own file names, and refuses another's before it writes
// anything.
func TestUpForceRefusesAStoppedCYFROfAnotherSchema(t *testing.T) {
	s := olderFolder(t)
	before := treeOf(t, s.project)
	s.refusedUnchanged(upForced(t), otherSchemaBuilt+".\n"+filesFirst+"To start over on release 0.9.0", before)
	if s.count("--entrypoint /usr/local/bin/cyfrd ghcr.io/cyfrworks/cyfr:0.8.0@"+digestOld+" admin schema") != 1 {
		t.Errorf("the stopped CYFR's own image was not asked:\n%s", strings.Join(s.log(), "\n"))
	}
}

// Nothing of a client of a CYFR's resources is in this cyfr: of the packages
// it is built from, none is the MCP client, and the shell alone still has the
// operations' types.
func TestThisCyfrIsNoClientOfACYFRsResources(t *testing.T) {
	const module = "github.com/cyfr/codex"
	root := filepath.Join(packageDir, "..")
	tagged := build.Default
	tagged.BuildTags = append(slices.Clone(tagged.BuildTags), "cyfr_v2")
	importers := map[string][]string{}
	for queue, seen := []string{module}, map[string]bool{module: true}; len(queue) > 0; queue = queue[1:] {
		p, err := tagged.ImportDir(filepath.Join(root, strings.TrimPrefix(queue[0], module)), 0)
		if err != nil {
			t.Fatal(err)
		}
		for _, imported := range p.Imports {
			if !strings.HasPrefix(imported, module+"/") {
				continue
			}
			importers[imported] = append(importers[imported], queue[0])
			if !seen[imported] {
				seen[imported] = true
				queue = append(queue, imported)
			}
		}
	}
	if len(importers[module+"/internal/access"]) == 0 {
		t.Fatalf("the packages of this cyfr did not read: %v", importers)
	}
	if by := importers[module+"/internal/mcp"]; len(by) != 0 {
		t.Errorf("%v import the MCP client", by)
	}
	if by := importers[module+"/internal/ops"]; !slices.Equal(by, []string{module + "/internal/shell"}) {
		t.Errorf("%v import the operations, want the shell alone", by)
	}
	if _, err := os.Stat(filepath.Join(root, "internal", "ops")); err != nil {
		t.Fatal(err)
	}
}
