// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"errors"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/release"
	"github.com/cyfr/codex/internal/scaffold"
	"github.com/cyfr/codex/internal/version"
)

// What a person on a CYFR another schema built meets: cyfr up --force, which
// puts this release's files over it, asks cyfr update's check first; every
// other start leaves the refusal to the release's own boot.

// olderFolder is CYFR's folder with a database in it, its .env one a first
// run wrote and its docker-compose.yml the one release 0.8.0 shipped, and a
// machine where no cyfr runs. This cyfr is release 0.9.0, whose scaffold lays
// its own docker-compose.yml down; cyfr, where it answers, is release 0.8.0
// on another schema.
func olderFolder(t *testing.T) *updateScenario {
	t.Helper()
	s := newFirstRunScenario(t)
	template, own := readShippedTemplate(t), switched(shippedCompose(t))
	fetchScaffold = func(string) (scaffoldRelease, error) {
		return releaseFiles{"docker-compose.yml": own, ".env.example": []byte(template), scaffold.KeeperProfile: []byte("{}")}, nil
	}
	s.edit(".env.example", string(template))
	env, _, _, err := newEnv(".env.example", func(string) map[string]string { return noDevices() })
	if err != nil {
		t.Fatal(err)
	}
	s.edit(".env", string(env))
	s.edit("docker-compose.yml", composeOf("0.8.0", digestOld, shippedCompose(t)))
	s.edit(databaseAt, "sqlite-main")
	s.answer("cyfrps.out", "")
	s.answer("schema.out", "CYFR_SCHEMA="+schemaOther+"\nCYFR_RELEASE=0.8.0\n")
	return s
}

// composeOf is the shipped compose file as release rel ships it, its cyfr
// image by digest.
func composeOf(rel, digest string, shipped []byte) string {
	return strings.ReplaceAll(strings.ReplaceAll(string(switched(shipped)), testVersion+"@", rel+"@"), digestCyfr, digest)
}

// runs has the older cyfr run.
func (s *updateScenario) runs() { s.answer("cyfrps.out", "c0ffee\n") }

func (s *updateScenario) lose(name string) {
	s.t.Helper()
	if err := os.RemoveAll(filepath.Join(s.project, name)); err != nil {
		s.t.Fatal(err)
	}
}

// refusedUnchanged fails unless err starts with want, the folder is as before
// and nothing was started.
func (s *updateScenario) refusedUnchanged(err error, want string, before map[string]string) {
	s.t.Helper()
	if err == nil || !strings.HasPrefix(err.Error(), want) {
		s.t.Fatalf("answered %v, want\n%s", err, want)
	}
	if s.engine.starts != 0 || !maps.Equal(before, treeOf(s.t, s.project)) {
		s.t.Errorf("the refused start changed the folder or started CYFR")
	}
}

// upHere is cyfr up in CYFR's folder.
func upHere(t *testing.T) error {
	t.Helper()
	_, err := runCommand(t, t.Context(), "up", "--no-pull")
	return err
}

const otherSchemaBuilt = "This CYFR's database was built from schema a0a0a0a0a0a0…, and release 0.9.0 runs only on a database built from schema 5e5e5e5e5e5e…: there is no upgrade path between them, so nothing was stopped or changed.\n" +
	"This CYFR works as it did. To keep it, put its own cyfr back: run 'cyfr update --version 0.8.0'"

const filesFirst = "The files in it are on its Files page: download the ones you want before you start over.\n"

// upForced is cyfr up --force in CYFR's folder.
func upForced(t *testing.T) error {
	t.Helper()
	t.Cleanup(func() { _ = upCmd.Flags().Set("force", "false") })
	_, err := runCommand(t, t.Context(), "up", "--force", "--no-pull")
	return err
}

// A CYFR that runs is asked itself, whatever docker-compose.yml's tag says,
// and one on another schema is refused with nothing written or started. Where
// the file names this release already, its own cyfr takes the CYFR back with
// --force, which the refusal says, and that works.
func TestUpForceRefusesARunningCYFRAnotherSchemaBuilt(t *testing.T) {
	for name, c := range map[string]struct{ compose, says string }{
		"its own file":                       {composeOf("0.8.0", digestOld, shippedCompose(t)), otherSchemaBuilt + ".\n" + filesFirst + "To start over on release 0.9.0"},
		"this release's file":                {composeOf(testVersion, digestCyfr, shippedCompose(t)), otherSchemaBuilt + ", then 'cyfr up --force'.\n" + filesFirst + "To start over on release 0.9.0"},
		"this release's tag, another digest": {composeOf(testVersion, digestOld, shippedCompose(t)), otherSchemaBuilt + ", then 'cyfr up --force'.\n" + filesFirst + "To start over on release 0.9.0"},
	} {
		t.Run(name, func(t *testing.T) {
			s := olderFolder(t)
			s.edit("docker-compose.yml", c.compose)
			s.runs()
			before := treeOf(t, s.project)
			s.refusedUnchanged(upForced(t), c.says, before)

			version.Version = "0.8.0"
			older := composeOf("0.8.0", digestOld, shippedCompose(t))
			fetchScaffold = func(string) (scaffoldRelease, error) {
				return releaseFiles{"docker-compose.yml": []byte(older)}, nil
			}
			fetchManifest = func(_ context.Context, v string) (*release.Manifest, error) {
				return &release.Manifest{Version: v, Images: testImages, SchemaFingerprint: schemaOther}, nil
			}
			if err := upForced(t); err != nil || s.engine.starts != 1 {
				t.Fatalf("its own cyfr's up --force answered %v after %d starts", err, s.engine.starts)
			}
			if got, _ := os.ReadFile("docker-compose.yml"); string(got) != older {
				t.Errorf("docker-compose.yml is not the older release's")
			}
		})
	}
}

// With no cyfr running and no database there is nothing to protect: an
// install that ended before its first boot is finished, its older image on
// this machine or not, and nothing is asked of it or pulled.
func TestUpForceFinishesAnInstallThatNeverBooted(t *testing.T) {
	for name, lay := range map[string]func(s *updateScenario){
		"no data folder":                 func(s *updateScenario) { s.lose("data") },
		"an empty folder, no image here": func(s *updateScenario) { s.lose(databaseAt); s.answer("schema.exit", "125") },
	} {
		t.Run(name, func(t *testing.T) {
			s := olderFolder(t)
			lay(s)
			err := upForced(t)
			asked := slices.DeleteFunc(s.log(), func(line string) bool {
				return line == mintCall || !strings.HasPrefix(line, "run ")
			})
			if err != nil || s.engine.starts != 1 || len(asked) != 0 || s.hasCall("pull ") {
				t.Fatalf("answered %v after %d starts:\n%s", err, s.engine.starts, strings.Join(s.log(), "\n"))
			}
			if got, _ := os.ReadFile("docker-compose.yml"); string(got) != composeOf(testVersion, digestCyfr, shippedCompose(t)) {
				t.Errorf("docker-compose.yml is not this release's")
			}
		})
	}
}

// What up --force still does as before, and where it refuses with nothing
// written because Docker, the schema or the manifest cannot be read.
func TestUpForceOfItsOwnSchemaGoesOn(t *testing.T) {
	sameSchema := "CYFR_SCHEMA=" + schemaRelease + "\nCYFR_RELEASE=0.8.0\n"
	thisRelease := composeOf(testVersion, digestCyfr, shippedCompose(t))
	for _, c := range []struct {
		name, refuses string
		lay           func(s *updateScenario)
	}{
		{"a stopped CYFR on the same schema", "", func(s *updateScenario) { s.answer("schema.out", sameSchema) }},
		{"a running CYFR on the same schema", "", func(s *updateScenario) { s.runs(); s.answer("schema.out", sameSchema) }},
		{"this release, its image gone", "", func(s *updateScenario) {
			s.edit("docker-compose.yml", thisRelease)
			s.answer("schema.exit", "125")
		}},
		{"this release, running and not answering", "", func(s *updateScenario) {
			s.runs()
			s.edit("docker-compose.yml", thisRelease)
			s.answer("schema.exit", "1")
		}},
		{"a development build", "", func(s *updateScenario) {
			version.Version = "dev"
			s.edit("docker-compose.yml", string(shippedCompose(s.t)))
			s.answer("schema.exit", "1")
			fetchScaffold = func(string) (scaffoldRelease, error) { return releaseFiles{}, nil }
		}},
		{"Docker does not answer", "cyfr up --force could not read which schema this CYFR's database was built from (docker ps failed: exit status 1: Cannot connect to the Docker daemon", func(s *updateScenario) {
			s.answer("cyfrps.exit", "1")
			s.answer("cyfrps.err", noDaemon)
		}},
		{"a schema that does not read", "cyfr up --force could not read which schema this CYFR's database was built from (0 lines starting CYFR_SCHEMA=, want one), and release 0.9.0 runs only on a database built from its own schema; nothing was stopped or changed. Fix the cause and run 'cyfr up --force' again", func(s *updateScenario) {
			s.answer("schema.out", "booting\n")
		}},
		{"no manifest", "cyfr up --force needs network access to release 0.9.0's manifest: offline; nothing was changed", func(*updateScenario) {
			fetchManifest = func(context.Context, string) (*release.Manifest, error) { return nil, errors.New("offline") }
		}},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := olderFolder(t)
			c.lay(s)
			before := treeOf(t, s.project)
			err := upForced(t)
			if c.refuses != "" {
				s.refusedUnchanged(err, c.refuses, before)
			} else if err != nil || s.engine.starts != 1 {
				t.Fatalf("answered %v after %d starts", err, s.engine.starts)
			}
		})
	}
}
