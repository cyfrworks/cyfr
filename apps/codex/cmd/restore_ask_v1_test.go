// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// A hosting machine's restore replaces every CYFR it serves, and says so.
func TestRestoreOfAHostingMachineAsksForEveryCYFR(t *testing.T) {
	r := newHostingRestore(t, nil)
	askedOf(t, true, strings.NewReader("no\n"))
	out, err := r.restore(true)
	if err == nil || !strings.HasPrefix(err.Error(), `Nothing was changed: "no" is not `) ||
		!strings.Contains(out, "It replaces everything each CYFR on this machine holds now: work made since that snapshot is gone.\n") {
		t.Errorf("the restore answered %v:\n%s", err, out)
	}
}

// The files in an S3 bucket are in no snapshot: the question does not say
// they are replaced.
func TestRestoreOnS3SaysTheBucketsFilesStay(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), map[string]string{"CYFR_STORAGE": "s3"}, nil)
	askedOf(t, true, strings.NewReader("no\n"))
	out, err := r.restore(true)
	if want := "It replaces everything this CYFR holds now but the files in the S3 bucket, which stay: other work made since that snapshot is gone.\n"; err == nil || !strings.Contains(out, want) {
		t.Errorf("the restore answered %v and does not say %q:\n%s", err, want, out)
	}
}

// A database in the folder beside CYFR's, which the compose file mounts, is
// this CYFR's work: the restore asks before it replaces it.
func TestRestoreOverADatabaseBesideTheFolderAsks(t *testing.T) {
	compose := strings.Replace(string(shippedCompose(t)), "      - ./data:/app/data\n", "      - ../data:/app/data\n", 1)
	var db string
	r := newRestoreScenario(t, []byte(compose), nil, func(s *updateScenario) {
		beside := filepath.Join(filepath.Dir(s.project), "data")
		if err := os.Rename(filepath.Join(s.project, "data"), beside); err != nil {
			t.Fatal(err)
		}
		db = filepath.Join(beside, "cyfr.db")
		s.editCyfr(func(c map[string]any) { c["volumes"].([]any)[0].(map[string]any)["source"] = beside })
		s.answer("eval.db", db)
	})
	if err := os.WriteFile(db, []byte(migratedDatabase), 0o600); err != nil {
		t.Fatal(err)
	}
	askedOf(t, true, strings.NewReader("no\n"))
	if out, err := r.restore(true); err == nil || asks(out) != 1 || read(t, db) != migratedDatabase {
		t.Errorf("the restore answered %v, asked %d times, the database %q:\n%s", err, asks(out), read(t, db), out)
	}
}
