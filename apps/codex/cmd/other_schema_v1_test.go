// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"os"
	"strings"
	"testing"
)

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
			s.lose(databaseAt)
			lay(s)
			before := treeOf(t, s.project)
			s.refusedUnchanged(upForced(t), otherSchemaBuilt+".\n"+filesFirst+"To start over on release 0.9.0", before)
		})
	}
}
