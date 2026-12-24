// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"errors"
	"maps"
	"os"
	"path/filepath"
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
	env, _, _, err := newEnv(".env.example", noDevices(), false)
	if err != nil {
		t.Fatal(err)
	}
	s.edit(".env", string(env))
	s.edit("docker-compose.yml", composeOf("0.8.0", digestOld, shippedCompose(t)))
	s.edit("data/cyfr.db", "sqlite-main")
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
		"an empty folder, no image here": func(s *updateScenario) { s.lose("data/cyfr.db"); s.answer("schema.exit", "125") },
	} {
		t.Run(name, func(t *testing.T) {
			s := olderFolder(t)
			lay(s)
			if err := upForced(t); err != nil || s.engine.starts != 1 || s.hasCall("run ") || s.hasCall("pull ") {
				t.Fatalf("answered %v after %d starts:\n%s", err, s.engine.starts, strings.Join(s.log(), "\n"))
			}
			if got, _ := os.ReadFile("docker-compose.yml"); string(got) != composeOf(testVersion, digestCyfr, shippedCompose(t)) {
				t.Errorf("docker-compose.yml is not this release's")
			}
		})
	}
}

// A stopped CYFR that has a database is read from its own image, and refused
// on another schema. Where a database may be that the folder does not show,
// there is one.
func TestUpForceReadsAStoppedCYFRsOwnImage(t *testing.T) {
	older := composeOf("0.8.0", digestOld, shippedCompose(t))
	for name, lay := range map[string]func(s *updateScenario){
		"data/cyfr.db": func(s *updateScenario) { s.edit("data/cyfr.db", "sqlite-main") },
		"a path .env names": func(s *updateScenario) {
			env, err := os.ReadFile(".env")
			if err != nil {
				t.Fatal(err)
			}
			s.edit(".env", string(env)+"\nCYFR_DATABASE_PATH=/db/mine.db\n")
		},
		"a path docker-compose.yml names": func(s *updateScenario) {
			s.edit("docker-compose.yml", strings.Replace(older, "    environment:\n", "    environment:\n      - CYFR_DATA_PATH=/storage\n", 1))
		},
		"another folder mounted": func(s *updateScenario) {
			s.edit("docker-compose.yml", strings.Replace(older, "./data:/app/data", "/mnt/disk:/app/data", 1))
		},
		"a folder beside it mounted": func(s *updateScenario) {
			s.edit("docker-compose.yml", strings.Replace(older, "./data:/app/data", "../data:/app/data", 1))
		},
		"an override file":          func(s *updateScenario) { s.edit("docker-compose.override.yml", "services: {}\n") },
		"a hosting machine's CYFRs": func(s *updateScenario) { s.edit("data/cyfrs/one/cyfr.db", "sqlite") },
	} {
		t.Run(name, func(t *testing.T) {
			s := olderFolder(t)
			s.lose("data/cyfr.db")
			lay(s)
			before := treeOf(t, s.project)
			s.refusedUnchanged(upForced(t), otherSchemaBuilt+".\n"+filesFirst+"To start over on release 0.9.0", before)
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

// A start that is not asked the schema ends at the release's own refusal, in
// this cyfr's words: cyfr up where docker-compose.yml was lost lays this
// release's down, its boot refuses the database, and the steps the person
// reads are ones that folder takes, cyfr uninstall's among them.
func TestUpOverALostComposeFileEndsAtTheBootsRefusal(t *testing.T) {
	s := olderFolder(t)
	s.lose("docker-compose.yml")
	s.answer("up.exit", "1")
	s.answer("logs.out", "[Arca] FATAL: /app/data/cyfr.db was made by another version of CYFR: it was built from a different schema ("+schemaOther+"), and this release's schema is "+schemaRelease+". Nothing in it was changed.\n")
	err := upHere(t)
	const want = "[Arca] FATAL: This CYFR's database was built from schema a0a0a0a0a0a0…, and release 0.9.0 runs only on a database built from schema 5e5e5e5e5e5e…: there is no upgrade path between them. Nothing in it was changed.\n" +
		"To keep it, put the cyfr that made it back: run 'cyfr update --version' with the release it ran, then 'cyfr up --force'.\n" +
		"To start over on release 0.9.0, keeping nothing of this CYFR: run 'cyfr uninstall', then "
	if err == nil || !strings.Contains(err.Error(), want) {
		t.Fatalf("answered %v, want\n%s", err, want)
	}
	if state, err := folderHolds(s.project); err != nil || state != folderSetUp {
		t.Errorf("cyfr uninstall finds no CYFR set up in the folder (%v, %v)", state, err)
	}
}

// A boot's refusal of a database another schema built is said in this cyfr's
// words, whichever release logged it: an older one's line tells the person to
// delete the database. A database that records no schema is promised to no
// release.
func TestABootsRefusalOfAnotherSchemaIsSaidInThisCyfrsWords(t *testing.T) {
	const over = "\nTo start over on release 0.8.0, keeping nothing of this CYFR: run 'cyfr uninstall', then "
	differs := "[Arca] FATAL: This CYFR's database was built from schema a0a0a0a0a0a0…, and release 0.8.0 runs only on a database built from schema 5e5e5e5e5e5e…: there is no upgrade path between them. Nothing in it was changed.\n" +
		"To keep it, put the cyfr that made it back: run 'cyfr update --version' with the release it ran, then 'cyfr up --force'." + over
	none := "[Arca] FATAL: This CYFR's database records no schema, so release 0.8.0 cannot tell which version of CYFR made it and does not open it. Nothing in it was changed." + over
	const old = ". There is no upgrade path. Delete the database (the SQLite file and its -wal/-shm siblings) and restart so it is created fresh."
	for name, c := range map[string]struct{ line, want string }{
		"an older release's line":  {"[Arca] FATAL: /app/data/cyfr.db was built from a different schema (" + schemaOther + "); this release's schema is " + schemaRelease + old, differs},
		"this release's line":      {"[Arca] FATAL: /app/data/cyfr.db was made by another version of CYFR: it was built from a different schema (" + schemaOther + "), and this release's schema is " + schemaRelease + ". Nothing in it was changed.", differs},
		"an older line, no schema": {"[Arca] FATAL: /app/data/cyfr.db records no schema fingerprint; this release's schema is " + schemaRelease + old, none},
		"no schema":                {"[Arca] FATAL: /app/data/cyfr.db records no schema fingerprint, so this release cannot tell which version of CYFR made it.", none},
	} {
		t.Run(name, func(t *testing.T) {
			s := olderFolder(t)
			s.answer("up.exit", "1")
			s.answer("logs.out", "12:00:00.000 [error] "+c.line+"\n")
			err := upHere(t)
			if err == nil || !strings.Contains(err.Error(), "\nA service refused to boot, and its log says why:\n  "+c.want) || strings.Contains(err.Error(), "Delete the database") {
				t.Fatalf("answered %v, want\n%s", err, c.want)
			}
		})
	}
}
