// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package cmd

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
)

// writeRoots writes the scenario's file of certificates at name and has .env
// name it.
func (s *updateScenario) writeRoots(name, content string) {
	s.t.Helper()
	at := name
	if !filepath.IsAbs(at) {
		at = filepath.Join(s.project, name)
	}
	if err := os.WriteFile(at, []byte(content), 0o644); err != nil {
		s.t.Fatal(err)
	}
	s.edit(".env", read(s.t, filepath.Join(s.project, ".env"))+access.RootsVar+"="+name+"\n")
}

// The file of certificates .env names is a part of the snapshot, and goes back
// where .env has it in CYFR's folder, by whatever name it is named there.
func TestTheCertificatesGoWithTheSnapshot(t *testing.T) {
	for _, named := range []string{"roots.pem", "./own/roots.pem", "whole path"} {
		t.Run(named, func(t *testing.T) {
			var at string
			r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
				name := named
				if name == "whole path" {
					name = filepath.Join(s.project, "roots.pem")
				}
				if err := os.MkdirAll(filepath.Join(s.project, "own"), 0o755); err != nil {
					t.Fatal(err)
				}
				s.writeRoots(name, "the snapshot's")
				at = strings.TrimPrefix(name, "./")
			})
			var m snapshotManifest
			if err := json.Unmarshal([]byte(read(t, filepath.Join(r.dir, "snapshot.json"))), &m); err != nil {
				t.Fatal(err)
			}
			if got := read(t, filepath.Join(r.dir, rootsPart)); !slices.Contains(m.Parts, rootsPart) || got != "the snapshot's" {
				t.Fatalf("the snapshot holds %v, with the certificates %q", m.Parts, got)
			}
			if err := os.WriteFile(at, []byte("since"), 0o644); err != nil {
				t.Fatal(err)
			}
			if out, err := r.restore(true); err != nil {
				t.Fatalf("cyfr restore answered %v\n%s", err, out)
			}
			if got := read(t, at); got != "the snapshot's" {
				t.Errorf("the certificates are %q", got)
			}
		})
	}
}

// A file of certificates that is gone, which nothing of the stack could be
// asked without, is put back before anything is asked, and said.
func TestMissingCertificatesAreBackBeforeTheStop(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.writeRoots("roots.pem", "the snapshot's") })
	r.lose("roots.pem")
	out, err := r.restore(true)
	if err != nil {
		t.Fatalf("cyfr restore answered %v\n%s", err, out)
	}
	if got := read(t, "roots.pem"); got != "the snapshot's" || !strings.Contains(out, "Put roots.pem back, the certificates CYFR_CERTIFICATE_ROOTS names, which were not there.\n") {
		t.Errorf("the certificates are %q, and the restore said\n%s", got, out)
	}
}

// Certificates outside of CYFR's folder are copied into the snapshot and
// written nowhere: where they are gone the restore is refused before anything
// stops, with the command that puts the copy there, and where they are there
// they stay as they are.
func TestCertificatesOutsideTheFolderAreNotWritten(t *testing.T) {
	outside := filepath.Join(t.TempDir(), "roots.pem")
	taken := func(t *testing.T) *restoreScenario {
		return newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.writeRoots(outside, "the snapshot's") })
	}
	t.Run("gone", func(t *testing.T) {
		r := taken(t)
		if err := os.Remove(outside); err != nil {
			t.Fatal(err)
		}
		compose, env := read(t, "docker-compose.yml"), read(t, ".env")
		out, err := r.restore(true)
		if err == nil || !strings.Contains(err.Error(), "Nothing was changed. Put the snapshot's copy there first:\n  "+shellQuote([]string{"cp", filepath.Join(r.dir, rootsPart), outside})) {
			t.Fatalf("cyfr restore answered %v\n%s", err, out)
		}
		r.nothingStopped()
		r.configAsBefore(compose, env)
	})
	t.Run("there", func(t *testing.T) {
		r := taken(t)
		if err := os.WriteFile(outside, []byte("since"), 0o644); err != nil {
			t.Fatal(err)
		}
		if out, err := r.restore(true); err != nil {
			t.Fatalf("cyfr restore answered %v\n%s", err, out)
		}
		if got := read(t, outside); got != "since" {
			t.Errorf("the restore wrote %q outside of CYFR's folder", got)
		}
	})
}

// A restore refused once the snapshot's certificates are in place puts the ones
// that were there back.
func TestARefusedRestoreLeavesTheCertificatesAsTheyWere(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.writeRoots("roots.pem", "the snapshot's") })
	r.edit("roots.pem", "since")
	r.answer("eval.out", `CYFR_LIVE_SLOTS={"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@other-host","owner":"o2","release":"0.8.0","lease_until":"2026-10-16T12:00:10Z"}]}`+"\n")
	if out, err := r.restore(true); err == nil || !strings.Contains(err.Error(), "cyfr@other-host") {
		t.Fatalf("cyfr restore answered %v\n%s", err, out)
	}
	if got := read(t, "roots.pem"); got != "since" {
		t.Errorf("the certificates are %q", got)
	}
}

// A backup of a CYFR whose certificates are not there takes no snapshot, since
// what was put back of it would not start.
func TestABackupNeedsTheCertificates(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.edit(databaseAt, sqliteBytes)
	s.writeRoots("roots.pem", "a certificate")
	s.lose("roots.pem")
	out, err := s.backup()
	if err == nil || !strings.Contains(err.Error(), access.RootsVar) || !strings.Contains(err.Error(), "roots.pem") {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
	if _, err := readSnapshot(s.snapshotDir()); err == nil {
		t.Error("a snapshot is left")
	}
}
