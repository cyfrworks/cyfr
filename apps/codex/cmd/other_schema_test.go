// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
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

// The rule every start passes (updater.holdSchema): a release is never put
// over a database another schema built. These tests read what a person meets
// at each command that starts CYFR.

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

// runs has the older cyfr run, made from image.
func (s *updateScenario) runs(image string) {
	s.answer("cyfrps.out", "c0ffee\n")
	s.answer("cyfrimage.out", image+"\n")
}

func (s *updateScenario) lose(names ...string) {
	s.t.Helper()
	for _, name := range names {
		if err := os.RemoveAll(filepath.Join(s.project, name)); err != nil {
			s.t.Fatal(err)
		}
	}
}

const olderImage = "ghcr.io/cyfrworks/cyfr:0.8.0"

// upForced is cyfr up --force in CYFR's folder.
func upForced(t *testing.T) error {
	t.Helper()
	t.Cleanup(func() { _ = upCmd.Flags().Set("force", "false") })
	_, err := runCommand(t, t.Context(), "up", "--force")
	return err
}

// startBy starts CYFR as a person does: up and up --force, the CYFR app's Set
// up and start, cyfr update, and the app's read of what an update changes.
func startBy(t *testing.T, s *updateScenario, way string) error {
	t.Helper()
	var err error
	var out bytes.Buffer
	switch way {
	case "app":
		err = setupProject(t.Context(), s.project, func(string) {})
	case "update":
		err = runHomeUpdate(t.Context(), &out, &out, updateOptions{yes: true})
	case "offer":
		err = runHomeUpdate(t.Context(), &out, &out, updateOptions{offer: true, version: testVersion})
	default:
		t.Cleanup(func() { _ = upCmd.Flags().Set("force", "false") })
		_, err = runCommand(t, t.Context(), append(strings.Fields(way), "--no-pull")...)
	}
	return err
}

// A CYFR that runs is asked itself, whatever the files say: this release's
// docker-compose.yml already in place, its tag on another digest, the file
// gone, or both files gone. One on another schema is refused by every command
// that starts CYFR, with neither file written and nothing started.
func TestARunningCYFROnAnotherSchemaIsRefusedWhateverTheFilesSay(t *testing.T) {
	own := composeOf(testVersion, digestCyfr, shippedCompose(t))
	for _, c := range []struct {
		name, compose string
		lose          []string
		ways          []string
	}{
		{"this release's file", own, nil, []string{"up", "up --force", "app", "update", "offer"}},
		{"this release's tag, another digest", composeOf(testVersion, digestOld, shippedCompose(t)), nil, []string{"up", "up --force", "app", "update", "offer"}},
		{"its own file", composeOf("0.8.0", digestOld, shippedCompose(t)), nil, []string{"up --force", "update", "offer"}},
		{"no docker-compose.yml", "", []string{"docker-compose.yml"}, []string{"up", "up --force"}},
		{"neither file", "", []string{"docker-compose.yml", ".env"}, []string{"up", "app"}},
		{"nothing in the folder", "", []string{"docker-compose.yml", ".env", "data"}, []string{"up", "app"}},
	} {
		for _, way := range c.ways {
			t.Run(c.name+", "+way, func(t *testing.T) {
				s := olderFolder(t)
				s.edit("docker-compose.yml", c.compose)
				s.lose(c.lose...)
				s.runs(olderImage + "@" + digestOld)
				before := treeOf(t, s.project)
				err := startBy(t, s, way)
				if err == nil || !strings.HasPrefix(err.Error(), "This CYFR's database was built from schema a0a0a0a0a0a0…, and release 0.9.0 runs only on a database built from schema 5e5e5e5e5e5e…: there is no upgrade path between them, so nothing was stopped or changed.\n") {
					t.Fatalf("answered %v", err)
				}
				after := treeOf(t, s.project)
				if way == "app" {
					// Its own lock is the app's, not the CYFR's.
					for _, tree := range []map[string]string{before, after} {
						maps.DeleteFunc(tree, func(path, _ string) bool {
							return path == s.project || strings.HasPrefix(path, filepath.Join(s.project, ".cyfr"))
						})
					}
				}
				if s.engine.starts != 0 || !maps.Equal(before, after) {
					t.Errorf("the refused start started %d times, folder changed %v", s.engine.starts, !maps.Equal(before, after))
				}
			})
		}
	}
}

// A start of the very image that runs asks it nothing, so cyfr up of a CYFR
// still booting, whose cyfr answers no one yet, goes on.
func TestUpOfTheImageThatRunsAsksItNothing(t *testing.T) {
	for _, way := range []string{"up", "app"} {
		s := olderFolder(t)
		s.runs(olderImage + "@" + digestOld)
		s.answer("schema.exit", "1")
		if err := startBy(t, s, way); err != nil || s.engine.starts != 1 || s.hasCall("exec c0ffee bin/cyfr rpc "+testSchema) {
			t.Errorf("%s of a CYFR still booting answered %v after %d starts:\n%s", way, err, s.engine.starts, strings.Join(s.log(), "\n"))
		}
	}
	// Its own release at another image is no other schema.
	s := olderFolder(t)
	s.runs("ghcr.io/cyfrworks/cyfr@" + digestOld)
	if err := startBy(t, s, "up"); err != nil || s.engine.starts != 1 {
		t.Errorf("up of a CYFR on the release its file names answered %v after %d starts", err, s.engine.starts)
	}
}

// With no cyfr running and no database there is nothing to protect: an
// install that ended before its first boot is finished, its older image on
// this machine or not, and nothing is asked of it.
func TestUpForceFinishesAnInstallThatNeverBooted(t *testing.T) {
	for name, lay := range map[string]func(s *updateScenario){
		"no data folder":    func(s *updateScenario) { s.lose("data") },
		"an empty folder":   func(s *updateScenario) { s.lose("data/cyfr.db") },
		"the image is gone": func(s *updateScenario) { s.lose("data"); s.answer("schema.exit", "125") },
	} {
		t.Run(name, func(t *testing.T) {
			s := olderFolder(t)
			lay(s)
			if err := startBy(t, s, "up --force"); err != nil || s.engine.starts != 1 {
				t.Fatalf("answered %v after %d starts", err, s.engine.starts)
			}
			if s.hasCall("run ") || s.hasCall("pull ") {
				t.Errorf("an install with no database was read or pulled:\n%s", strings.Join(s.log(), "\n"))
			}
			if got, _ := os.ReadFile("docker-compose.yml"); string(got) != composeOf(testVersion, digestCyfr, shippedCompose(t)) {
				t.Errorf("docker-compose.yml is not this release's")
			}
		})
	}
}

// A stopped CYFR that has a database, wherever its settings put it, is read
// from its own image, and refused on another schema. Where there is no telling
// whether there is a database, it is one.
func TestUpForceReadsAStoppedCYFRsImageWhereverItsDatabaseIs(t *testing.T) {
	config := func(t *testing.T, s *updateScenario, environment map[string]any, volumes ...map[string]any) {
		t.Helper()
		raw, err := marshalStack(environment, volumes)
		if err != nil {
			t.Fatal(err)
		}
		s.answer("config.out", raw)
	}
	bind := func(source, target string) map[string]any {
		return map[string]any{"type": "bind", "source": source, "target": target}
	}
	for name, lay := range map[string]func(t *testing.T, s *updateScenario){
		"data/cyfr.db": func(*testing.T, *updateScenario) {},
		"CYFR_DATABASE_PATH": func(t *testing.T, s *updateScenario) {
			elsewhere := t.TempDir()
			if err := os.WriteFile(filepath.Join(elsewhere, "mine.db"), []byte("sqlite"), 0600); err != nil {
				t.Fatal(err)
			}
			config(t, s, map[string]any{"CYFR_DATABASE_PATH": "/db/mine.db"}, bind(filepath.Join(s.project, "data"), "/app/data"), bind(elsewhere, "/db"))
		},
		"CYFR_DATA_PATH": func(t *testing.T, s *updateScenario) {
			elsewhere := t.TempDir()
			if err := os.WriteFile(filepath.Join(elsewhere, "cyfr.db"), []byte("sqlite"), 0600); err != nil {
				t.Fatal(err)
			}
			config(t, s, map[string]any{"CYFR_DATA_PATH": "/storage"}, bind(elsewhere, "/storage"))
		},
		"a hosting machine's CYFRs": func(t *testing.T, s *updateScenario) {
			s.edit("data/cyfrs/one/cyfr.db", "sqlite")
		},
		"a volume docker keeps": func(t *testing.T, s *updateScenario) {
			config(t, s, nil, map[string]any{"type": "volume", "source": "data", "target": "/app/data"})
		},
		"a link": func(t *testing.T, s *updateScenario) {
			s.lose("data")
			if err := os.MkdirAll("data", 0755); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink("/elsewhere/cyfr.db", "data/cyfr.db"); err != nil {
				t.Fatal(err)
			}
		},
		"a configuration that does not read": func(_ *testing.T, s *updateScenario) { s.answer("config.out", "not json") },
	} {
		t.Run(name, func(t *testing.T) {
			s := olderFolder(t)
			if name != "data/cyfr.db" {
				s.lose("data/cyfr.db")
			}
			lay(t, s)
			before := treeOf(t, s.project)
			err := startBy(t, s, "up --force")
			const want = "This CYFR's database was built from schema a0a0a0a0a0a0…, and release 0.9.0 runs only on a database built from schema 5e5e5e5e5e5e…: there is no upgrade path between them, so nothing was stopped or changed.\n" +
				"This CYFR works as it did. To keep it, put its own cyfr back: run 'cyfr update --version 0.8.0'.\n" +
				"To start over on release 0.9.0, keeping nothing of this CYFR: run 'cyfr uninstall', then "
			if err == nil || !strings.HasPrefix(err.Error(), want) {
				t.Fatalf("answered %v, want\n%s", err, want)
			}
			if s.engine.starts != 0 || !maps.Equal(before, treeOf(t, s.project)) {
				t.Errorf("the refused start changed the folder or started CYFR")
			}
		})
	}
}

// What a start still does as before: a same-schema CYFR is repaired, and so is
// one on this release whose image is gone; a development build and a CYFR kept
// on an older release start; and where Docker, the schema or the manifest
// cannot be read, --force refuses with nothing written.
func TestStartsOfTheirOwnSchemaGoOn(t *testing.T) {
	for _, c := range []struct {
		name, way string
		refuses   string
		lay       func(s *updateScenario)
	}{
		{"a stopped CYFR on the same schema", "up --force", "", func(s *updateScenario) {
			s.answer("schema.out", "CYFR_SCHEMA="+schemaRelease+"\nCYFR_RELEASE=0.8.0\n")
		}},
		{"a running CYFR on the same schema", "up --force", "", func(s *updateScenario) {
			s.runs(olderImage + "@" + digestOld)
			s.answer("schema.out", "CYFR_SCHEMA="+schemaRelease+"\nCYFR_RELEASE=0.8.0\n")
		}},
		{"this release, its image gone", "up --force", "", func(s *updateScenario) {
			s.edit("docker-compose.yml", composeOf(testVersion, digestCyfr, shippedCompose(s.t)))
			s.answer("schema.exit", "125")
		}},
		{"a development build", "up --force", "", func(s *updateScenario) {
			version.Version = "dev"
			s.edit("docker-compose.yml", string(shippedCompose(s.t)))
			s.answer("schema.exit", "1")
			fetchScaffold = func(string) (scaffoldRelease, error) { return releaseFiles{}, nil }
		}},
		{"kept on an older release", "up", "", func(s *updateScenario) { s.runs(olderImage + "@" + digestOld) }},
		{"kept on an older release, stopped", "up", "", func(*updateScenario) {}},
		{"Docker does not answer", "up --force", "cyfr up --force could not read which schema this CYFR's database was built from (docker ps failed: exit status 1: Cannot connect to the Docker daemon", func(s *updateScenario) {
			s.answer("cyfrps.exit", "1")
			s.answer("cyfrps.err", noDaemon)
		}},
		{"a schema that does not read", "up --force", "cyfr up --force could not read which schema this CYFR's database was built from (0 lines starting CYFR_SCHEMA=, want one), and release 0.9.0 runs only on a database built from its own schema; nothing was stopped or changed. Fix the cause and run 'cyfr up --force' again", func(s *updateScenario) {
			s.answer("schema.out", "booting\n")
		}},
		{"no manifest", "up --force", "cyfr up --force needs network access to release 0.9.0's manifest: offline; nothing was changed", func(*updateScenario) {
			fetchManifest = func(context.Context, string) (*release.Manifest, error) { return nil, errors.New("offline") }
		}},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := olderFolder(t)
			c.lay(s)
			before := treeOf(t, s.project)
			err := startBy(t, s, c.way)
			switch {
			case c.refuses == "" && (err != nil || s.engine.starts != 1):
				t.Fatalf("answered %v after %d starts", err, s.engine.starts)
			case c.refuses != "" && (err == nil || !strings.HasPrefix(err.Error(), c.refuses)):
				t.Fatalf("answered %v, want %s", err, c.refuses)
			case c.refuses != "" && (s.engine.starts != 0 || !maps.Equal(before, treeOf(t, s.project))):
				t.Errorf("the refused start changed the folder or started CYFR")
			}
		})
	}
}

// A refusal's way to keep a CYFR works from the files its folder holds: its
// own cyfr lays a lost docker-compose.yml down again and starts it, and takes
// back one this release's file replaced. The way to start over names no cyfr
// command that would answer no CYFR is set up.
func TestTheWayToKeepARefusedCYFRWorks(t *testing.T) {
	for _, c := range []struct {
		name, refused, back, says string
		lose                      []string
	}{
		{"no docker-compose.yml", "up", "up", "run 'cyfr update --version 0.8.0', then 'cyfr up'.\n", []string{"docker-compose.yml"}},
		{"this release's docker-compose.yml", "up", "up --force", "run 'cyfr update --version 0.8.0', then 'cyfr up --force'.\n", nil},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := olderFolder(t)
			s.edit("docker-compose.yml", composeOf(testVersion, digestCyfr, shippedCompose(t)))
			s.lose(c.lose...)
			s.runs(olderImage + "@" + digestOld)
			err := startBy(t, s, c.refused)
			if err == nil || !strings.Contains(err.Error(), c.says) {
				t.Fatalf("answered %v, want it to say %s", err, c.says)
			}
			if gone := len(c.lose) > 0; strings.Contains(err.Error(), "cyfr uninstall") == gone || strings.Contains(err.Error(), "docker compose -p ") != gone {
				t.Errorf("the way to start over is not one that works here: %v", err)
			}

			// The older release's own cyfr, as the person put it back.
			version.Version = "0.8.0"
			older := composeOf("0.8.0", digestOld, shippedCompose(t))
			fetchScaffold = func(string) (scaffoldRelease, error) {
				return releaseFiles{"docker-compose.yml": []byte(older)}, nil
			}
			if err := startBy(t, s, c.back); err != nil || s.engine.starts != 1 {
				t.Fatalf("its own cyfr's %s answered %v after %d starts", c.back, err, s.engine.starts)
			}
			if got, _ := os.ReadFile("docker-compose.yml"); string(got) != older {
				t.Errorf("docker-compose.yml is not the older release's")
			}
		})
	}

	// With .env gone too, its keys are said first.
	s := olderFolder(t)
	s.lose("docker-compose.yml", ".env")
	s.runs(olderImage)
	if err := startBy(t, s, "up"); err == nil || !strings.Contains(err.Error(), "Its .env is gone, and with it the keys to its data: first put back the .env a snapshot in backups/ holds. To keep it, ") {
		t.Errorf("a CYFR whose .env is gone is refused with %v", err)
	}
}

// A stopped CYFR with a database and no docker-compose.yml has nothing that
// says its schema, so cyfr up goes on; the boot refuses the database, and the
// way back it names works: the older cyfr's up --force, though
// docker-compose.yml names the newer release, since the boot that refused the
// database named its schema.
func TestTheWayBackFromARefusedBootWorks(t *testing.T) {
	s := olderFolder(t)
	s.lose("docker-compose.yml")
	s.answer("up.exit", "1")
	fatal := "[Arca] FATAL: /app/data/cyfr.db was made by another version of CYFR: it was built from a different schema (" + schemaOther + "), and this release's schema is " + schemaRelease + ". Nothing in it was changed.\n"
	s.answer("logs.out", fatal)
	err := startBy(t, s, "up")
	if err == nil || !strings.Contains(err.Error(), "To keep it, put the cyfr that made it back: run 'cyfr update --version' with the release it ran, then 'cyfr up --force'.\n") {
		t.Fatalf("the refused boot answered %v", err)
	}

	version.Version = "0.8.0"
	older := composeOf("0.8.0", digestOld, shippedCompose(t))
	fetchScaffold = func(string) (scaffoldRelease, error) {
		return releaseFiles{"docker-compose.yml": []byte(older)}, nil
	}
	fetchManifest = func(_ context.Context, v string) (*release.Manifest, error) {
		return &release.Manifest{Version: v, Images: testImages, SchemaFingerprint: schemaOther}, nil
	}
	s.answer("up.exit", "0")
	s.answer("schema.out", "CYFR_SCHEMA="+schemaRelease+"\nCYFR_RELEASE="+testVersion+"\n")
	s.answer("cyfrall.out", "c0ffee\n")
	s.answer("cyfrlogs.out", fatal)
	if err := startBy(t, s, "up --force"); err != nil {
		t.Fatalf("the older cyfr's up --force answered %v", err)
	}
	if got, _ := os.ReadFile("docker-compose.yml"); string(got) != older {
		t.Errorf("docker-compose.yml is not the older release's")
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
			err := startBy(t, s, "up")
			if err == nil || !strings.Contains(err.Error(), "\nA service refused to boot, and its log says why:\n  "+c.want) || strings.Contains(err.Error(), "Delete the database") {
				t.Fatalf("answered %v, want\n%s", err, c.want)
			}
		})
	}
}

// The read of which CYFR runs, and the read of one, are plain docker calls: a
// stopped CYFR's one-off container, and a running one's own cyfr.
func TestUpForceReadsTheSchemaAsUpdateDoes(t *testing.T) {
	for _, running := range []bool{true, false} {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.answer("schema.out", "CYFR_SCHEMA="+schemaOther+"\nCYFR_RELEASE=0.8.0\n")
		if !running {
			s.answer("cyfrps.out", "")
		}
		if err := startBy(t, s, "up --force"); err == nil {
			t.Fatal("up --force went on over another schema")
		}
		if got, want := s.log(), s.schemaRead(running); !slices.Equal(got, want) {
			t.Errorf("docker ran\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
		}
	}
}
