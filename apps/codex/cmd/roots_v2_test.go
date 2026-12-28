// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package cmd

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io/fs"
	"maps"
	"math/big"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
)

// The certificates of the tests' own authorities: the one the snapshot holds, and
// the one that took its place since.
var theirRoots, sinceRoots = sync.OnceValue(func() string { return authority("the snapshot's") }), sync.OnceValue(func() string { return authority("since") })

// authority is a certificate that name signed itself, PEM.
func authority(name string) string {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		panic(err)
	}
	its := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: name}, NotBefore: time.Unix(0, 0), NotAfter: time.Unix(1<<32, 0), IsCA: true, BasicConstraintsValid: true}
	der, err := x509.CreateCertificate(rand.Reader, its, its, &key.PublicKey, key)
	if err != nil {
		panic(err)
	}
	return string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}))
}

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
				s.writeRoots(name, theirRoots())
				at = strings.TrimPrefix(name, "./")
			})
			var m snapshotManifest
			if err := json.Unmarshal([]byte(read(t, filepath.Join(r.dir, "snapshot.json"))), &m); err != nil {
				t.Fatal(err)
			}
			if got := read(t, filepath.Join(r.dir, rootsPart)); !slices.Contains(m.Parts, rootsPart) || got != theirRoots() {
				t.Fatalf("the snapshot holds %v, with the certificates %q", m.Parts, got)
			}
			if err := os.WriteFile(at, []byte(sinceRoots()), 0o644); err != nil {
				t.Fatal(err)
			}
			if out, err := r.restore(true); err != nil {
				t.Fatalf("cyfr restore answered %v\n%s", err, out)
			}
			if got := read(t, at); got != theirRoots() {
				t.Errorf("the certificates are %q", got)
			}
			if info, err := os.Stat(at); err != nil || info.Mode().Perm() != 0o600 {
				t.Errorf("the certificates are %v (%v), want 0600", info.Mode(), err)
			}
		})
	}
}

// A file of certificates that is gone, which nothing of the stack could be
// asked without, is put back before anything is asked, and said.
func TestMissingCertificatesAreBackBeforeTheStop(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.writeRoots("roots.pem", theirRoots()) })
	r.lose("roots.pem")
	out, err := r.restore(true)
	if err != nil {
		t.Fatalf("cyfr restore answered %v\n%s", err, out)
	}
	if got := read(t, "roots.pem"); got != theirRoots() || !strings.Contains(out, "Put roots.pem back, the certificates CYFR_CERTIFICATE_ROOTS names, which were not there.\n") {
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
		return newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.writeRoots(outside, theirRoots()) })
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
		if err := os.WriteFile(outside, []byte(sinceRoots()), 0o644); err != nil {
			t.Fatal(err)
		}
		if out, err := r.restore(true); err != nil {
			t.Fatalf("cyfr restore answered %v\n%s", err, out)
		}
		if got := read(t, outside); got != sinceRoots() {
			t.Errorf("the restore wrote %q outside of CYFR's folder", got)
		}
	})
}

// A restore refused once the snapshot's certificates are in place puts the ones
// that were there back.
func TestARefusedRestoreLeavesTheCertificatesAsTheyWere(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.writeRoots("roots.pem", theirRoots()) })
	r.edit("roots.pem", sinceRoots())
	r.answer("eval.out", `CYFR_LIVE_SLOTS={"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@other-host","owner":"o2","release":"0.8.0","lease_until":"2026-10-16T12:00:10Z"}]}`+"\n")
	if out, err := r.restore(true); err == nil || !strings.Contains(err.Error(), "cyfr@other-host") {
		t.Fatalf("cyfr restore answered %v\n%s", err, out)
	}
	if got := read(t, "roots.pem"); got != sinceRoots() {
		t.Errorf("the certificates are %q", got)
	}
}

// A backup of a CYFR whose certificates are not there takes no snapshot, since
// what was put back of it would not start.
func TestABackupNeedsTheCertificates(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.edit(databaseAt, sqliteBytes)
	s.writeRoots("roots.pem", theirRoots())
	s.lose("roots.pem")
	out, err := s.backup()
	if err == nil || !strings.Contains(err.Error(), access.RootsVar) || !strings.Contains(err.Error(), "roots.pem") {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
	if _, err := readSnapshot(s.snapshotDir()); err == nil {
		t.Error("a snapshot is left")
	}
}

// tamper changes the snapshot's .env to name its certificates name, and puts
// data in their place in it.
func (r *restoreScenario) tamper(name, data string) {
	r.t.Helper()
	env := filepath.Join(r.dir, ".env")
	text, err := access.EditEnv([]byte(read(r.t, env)), map[string]string{access.RootsVar: name}, nil)
	if err != nil {
		r.t.Fatal(err)
	}
	for at, content := range map[string][]byte{env: text, filepath.Join(r.dir, rootsPart): []byte(data)} {
		if err := os.WriteFile(at, content, 0o600); err != nil {
			r.t.Fatal(err)
		}
	}
}

// Certificates go to no place of CYFR's own, by no spelling of it: a snapshot
// that names one is refused before anything is written or stopped, the bar in
// .env, which such a file would take away, above all.
func TestCertificatesTakeNoPlaceOfCYFRsOwn(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.writeRoots("roots.pem", theirRoots()) })
	before := treeOf(t, r.project)
	for _, name := range []string{".", ".env", "./.ENV", "own/../.env", filepath.Join(r.project, ".env"), "docker-compose.yml", "compose.override.yaml", stagedCompose, "keeper.seccomp.json", "container.seccomp.json",
		"Caddyfile", "wit", "wit/host.wit", ".cyfr/lock", "data/home/home.db", "Data/roots.pem", "backups/roots.pem", "backups",
		stagedCompose + "/roots.pem", "compose.override.yml/roots.pem", ".env/roots.pem", ".ENV/deep/roots.pem", "caddyfile/roots.pem", "keeper.seccomp.json/roots.pem", nginxSiteFile + "/roots.pem"} {
		r.tamper(name, theirRoots())
		tampered := treeOf(t, r.project)
		out, err := r.restore(true)
		if err == nil || !strings.Contains(err.Error(), "that is a place of CYFR's own in its folder; nothing was changed") {
			t.Errorf("%s: cyfr restore answered %v\n%s", name, err, out)
		}
		if after := treeOf(t, r.project); len(after) != len(before) || !maps.Equal(after, tampered) {
			t.Errorf("%s: the refused restore changed the folder", name)
		}
	}
	r.nothingStopped()
}

// Certificates are followed through no link: one at their place or on the way to
// it is refused before anything stops, and what it leads to is as it was. A
// backup is refused alike, since what it took could not be put back.
func TestCertificatesAreFollowedThroughNoLink(t *testing.T) {
	for name, link := range map[string]struct{ at, named string }{
		"at the file":        {"certs/roots.pem", "certs/roots.pem"},
		"on the way to it":   {"certs", "certs/roots.pem"},
		"inside the folder":  {"certs", "certs/deep/roots.pem"},
		"to nothing, at all": {"certs/roots.pem", "certs/roots.pem"},
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
				if err := os.MkdirAll(filepath.Join(s.project, filepath.Dir(link.named)), 0o755); err != nil {
					t.Fatal(err)
				}
				s.writeRoots(link.named, theirRoots())
			})
			elsewhere := t.TempDir()
			if name == "inside the folder" {
				elsewhere = filepath.Join(r.project, "elsewhere")
			}
			if err := os.MkdirAll(filepath.Join(elsewhere, "deep"), 0o755); err != nil {
				t.Fatal(err)
			}
			target := elsewhere
			if link.at == link.named {
				target = filepath.Join(elsewhere, "roots.pem")
			}
			if name != "to nothing, at all" {
				for _, at := range []string{"roots.pem", "deep/roots.pem"} {
					if err := os.WriteFile(filepath.Join(elsewhere, at), []byte(sinceRoots()), 0o644); err != nil {
						t.Fatal(err)
					}
				}
			}
			if err := os.RemoveAll(link.at); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(target, link.at); err != nil {
				t.Fatal(err)
			}
			was, folder := treeOf(t, elsewhere), treeOf(t, r.project)
			for command, run := range map[string]func() (string, error){"restore": func() (string, error) { return r.restore(true) }, "backup": r.backup} {
				out, err := run()
				if err == nil || !strings.Contains(err.Error(), link.at+" is a link, which is not followed there") || !strings.Contains(strings.ToLower(err.Error()), "nothing was changed") {
					t.Errorf("cyfr %s answered %v\n%s", command, err, out)
				}
			}
			r.nothingStopped()
			if !maps.Equal(was, treeOf(t, elsewhere)) || !maps.Equal(folder, treeOf(t, r.project)) {
				t.Error("something was written")
			}
		})
	}
}

// A refusal once the snapshot's certificates are in place takes them away again
// where there were none, and gives back ones that were there with whose they
// were to read. A link that took their folder's place meanwhile leads the
// rollback nowhere.
func TestTheRollbackOfTheCertificatesStaysInTheFolder(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
		if err := os.Mkdir(filepath.Join(s.project, "certs"), 0o755); err != nil {
			t.Fatal(err)
		}
		s.writeRoots("certs/roots.pem", theirRoots())
	})
	snap, err := readSnapshot(r.dir)
	if err != nil {
		t.Fatal(err)
	}
	held := &restorer{updater: updater{engine: &fakeEngine{s: r.engine, dir: r.project}}, snap: snap}
	outside := filepath.Join(t.TempDir(), "roots.pem")
	if err := os.WriteFile(outside, []byte("theirs"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod("certs/roots.pem", 0o640); err != nil {
		t.Fatal(err)
	}
	if err := held.holdConfigFiles(); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile("certs/roots.pem", []byte("the restore's"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := held.putBackHeld(); err != nil {
		t.Fatal(err)
	}
	if info, err := os.Stat("certs/roots.pem"); err != nil || info.Mode().Perm() != 0o640 || read(t, "certs/roots.pem") != theirRoots() {
		t.Errorf("the certificates are %v (%v), holding %q", info.Mode(), err, read(t, "certs/roots.pem"))
	}
	if err := os.RemoveAll("certs"); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Dir(outside), "certs"); err != nil {
		t.Fatal(err)
	}
	for _, data := range [][]byte{[]byte("anything"), nil} {
		held.held["certs/roots.pem"] = data
		if err := held.putBackHeld(); err == nil {
			t.Error("the rollback went through a link out of the folder")
		}
		if got := read(t, outside); got != "theirs" {
			t.Fatalf("the rollback wrote %q outside of the folder", got)
		}
	}
	// A link to another folder of CYFR's own folder leads it nowhere either.
	if err := os.Remove("certs"); err != nil {
		t.Fatal(err)
	}
	r.edit("theirs/roots.pem", "theirs")
	if err := os.Symlink("theirs", "certs"); err != nil {
		t.Fatal(err)
	}
	for _, data := range [][]byte{[]byte("anything"), nil} {
		held.held["certs/roots.pem"] = data
		if err := held.putBackHeld(); err == nil {
			t.Error("the rollback went through a link in the folder")
		}
		if got := read(t, "theirs/roots.pem"); got != "theirs" {
			t.Fatalf("the rollback left %q where the link leads", got)
		}
	}
	if err := os.Remove("certs"); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir("certs", 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile("certs/roots.pem", []byte("the restore's"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := held.putBackHeld(); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat("certs/roots.pem"); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("certificates that were not there stay (%v)", err)
	}
}

// Certificates that are gone are put back under the lock alone: a restore that
// another command's lock refuses writes nothing.
func TestMissingCertificatesWaitForTheLock(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.writeRoots("roots.pem", theirRoots()) })
	r.lose("roots.pem")
	r.engine.holder = "update"
	defer func() { r.engine.holder = "" }()
	var out bytes.Buffer
	if err := runRestore(t.Context(), r.dir, true, &out, &out); err == nil || !strings.Contains(err.Error(), "Another cyfr command holds CYFR's lock") {
		t.Fatalf("cyfr restore answered %v\n%s", err, out.String())
	}
	if fileExists("roots.pem") {
		t.Error("the refused restore wrote the certificates")
	}
}

// A file that holds no whole certificate is none: neither a snapshot that has one
// is put back, nor one taken of it, and nothing stops for either.
func TestOnlyWholeCertificatesAreTakenOrPutBack(t *testing.T) {
	whole := theirRoots()
	for name, c := range map[string]struct{ data, says string }{
		"empty":                    {"", "it holds no certificate (PEM)"},
		"text":                     {"a certificate", "it holds no certificate (PEM)"},
		"a key alone":              {string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: []byte("x")})), "it holds no certificate (PEM)"},
		"PEM of no certificate":    {string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: []byte("x")})), "a certificate in it does not read"},
		"one cut off":              {whole[:len(whole)/2], "a certificate in it is not whole"},
		"a whole one and half one": {whole + whole[:len(whole)/2], "a certificate in it is not whole"},
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.writeRoots("roots.pem", whole) })
			if err := os.WriteFile(filepath.Join(r.dir, rootsPart), []byte(c.data), 0o600); err != nil {
				t.Fatal(err)
			}
			if out, err := r.restore(true); err == nil || !strings.Contains(err.Error(), c.says) || !strings.Contains(err.Error(), "nothing was changed") {
				t.Errorf("cyfr restore answered %v, want %q\n%s", err, c.says, out)
			}
			r.edit("roots.pem", c.data)
			if out, err := r.backup(); err == nil || !strings.Contains(err.Error(), c.says) || !strings.Contains(err.Error(), "nothing was changed") {
				t.Errorf("cyfr backup answered %v, want %q\n%s", err, c.says, out)
			}
			r.nothingStopped()
		})
	}
	if err := usableRoots([]byte("# two of them\n" + whole + "\n" + sinceRoots())); err != nil {
		t.Errorf("two whole certificates are refused: %v", err)
	}
}

// A value that names no file, a key on the wrong line among them, is said in no
// refusal, of the project's .env or of a snapshot's.
func TestNoRefusalSaysAValueThatNamesNoFile(t *testing.T) {
	const secret = "c2VjcmV0LWtleQ+/s3cr3t=="
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.writeRoots("roots.pem", theirRoots()) })
	said := map[string]func() (string, error){
		"cyfr backup": func() (string, error) {
			r.edit(".env", scenarioEnv+access.RootsVar+"="+secret+"\n")
			return r.backup()
		},
		"a restore, the file in the way": func() (string, error) {
			r.edit(".env", string(r.live))
			r.tamper(secret, theirRoots())
			r.edit("c2VjcmV0LWtleQ+", "a file where a folder is to be")
			return r.restore(true)
		},
		"a restore of an outside file": func() (string, error) {
			r.edit(".env", string(r.live))
			r.tamper("/nowhere/"+secret, theirRoots())
			return r.restore(true)
		},
		"another snapshot's bar": func() (string, error) {
			r.edit(".env", string(r.live)+restoreBarrier+"="+secret+"\n")
			return r.restore(true)
		},
		"cyfr up under a bar": func() (string, error) {
			r.edit(".env", string(r.live)+restoreBarrier+"="+secret+"\n")
			return "", refuseUndeclaredRestore()
		},
	}
	for name, run := range said {
		out, err := run()
		if err == nil || strings.Contains(out+err.Error(), secret) || strings.Contains(out+err.Error(), "s3cr3t") || !strings.Contains(err.Error(), "<redacted>") {
			t.Errorf("%s answered %v\n%s", name, err, out)
		}
	}
	r.nothingStopped()
}
