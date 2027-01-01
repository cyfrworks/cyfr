// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"cmp"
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
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
)

// The certificates of the tests' own authorities: the one the snapshot holds, and
// the one that took its place since.
var theirRoots, sinceRoots = sync.OnceValue(func() string { return authority("the backup's") }), sync.OnceValue(func() string { return authority("since") })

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
				t.Fatalf("the backup holds %v, with the certificates %q", m.Parts, got)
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
	if got := read(t, "roots.pem"); got != theirRoots() || !strings.Contains(out, "Restored roots.pem, the certificates that CYFR_CERTIFICATE_ROOTS names, which were missing.\n") {
		t.Errorf("the certificates are %q, and the restore said\n%s", got, out)
	}
}

// Certificates that were gone are gone again where the restore is refused, before
// the stop or after it, with the folders made for them: CYFR's folder is as it was.
func TestARefusedRestoreTakesTheMissingCertificatesAwayAgain(t *testing.T) {
	for name, refuse := range map[string]func(r *restoreScenario){
		"a live server elsewhere, after the stop": (*restoreScenario).liveElsewhere,
		"no bar for CYFR, after the stop":         func(r *restoreScenario) { r.answer("config.nobar", "") },
		"a change recovery left unfinished": func(r *restoreScenario) {
			r.engine.resume = []access.Receipt{{RequestID: strings.Repeat("e", 32), Op: "switch", State: "accepted", Phase: "uncertain", Code: "access_uncertain", Payload: map[string]string{"observed": "caddy"}}}
		},
		"a recovery that fails": func(r *restoreScenario) { r.engine.resumeErr = errors.New("the journal does not read") },
		"a head that does not read": func(r *restoreScenario) {
			r.engine.headErr = access.Refuse("access_setting_invalid", map[string]string{"key": "CYFR_TAILNET_NODE_ID"})
		},
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
				if err := os.MkdirAll(filepath.Join(s.project, "own", "certs"), 0o755); err != nil {
					t.Fatal(err)
				}
				s.writeRoots("own/certs/roots.pem", theirRoots())
			})
			if err := os.RemoveAll("own"); err != nil {
				t.Fatal(err)
			}
			refuse(r)
			before := treeOf(t, r.project)
			out, err := r.restore(true)
			if err == nil || !strings.Contains(out, "Restored own/certs/roots.pem") {
				t.Fatalf("cyfr restore answered %v, or did not put the certificates back first\n%s", err, out)
			}
			if !strings.Contains(out, "Removed the certificates that CYFR_CERTIFICATE_ROOTS names again, because they were missing before.\n") {
				t.Errorf("it does not say that they are gone again:\n%s", out)
			}
			if after := treeOf(t, r.project); !maps.Equal(before, after) {
				t.Errorf("the refused restore changed CYFR's folder:\nbefore %v\nafter  %v", before, after)
			}
		})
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
		if err == nil || !strings.Contains(err.Error(), "Nothing was changed. Copy them there from the backup first:\n  "+shellQuote([]string{"cp", filepath.Join(r.dir, rootsPart), outside})) {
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
	for _, name := range []string{".", ".env", "./.ENV", "own/../.env", filepath.Join(r.project, ".env"), "docker-compose.yml", "compose.override.yaml", ".env.locus", "keeper.seccomp.json", "container.seccomp.json",
		"Caddyfile", "wit", "wit/host.wit", ".cyfr/lock", "data/home/home.db", "Data/roots.pem", "backups/roots.pem", "backups",
		"compose.override.yml/roots.pem", ".env/roots.pem", ".ENV/deep/roots.pem", "caddyfile/roots.pem", "keeper.seccomp.json/roots.pem", nginxSiteFile + "/roots.pem"} {
		r.tamper(name, theirRoots())
		tampered := treeOf(t, r.project)
		out, err := r.restore(true)
		if err == nil || !strings.Contains(err.Error(), "at a place that CYFR uses itself; nothing was changed") {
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
// rollback nowhere, out of CYFR's folder or in it.
func TestTheRollbackOfTheCertificatesStaysInTheFolder(t *testing.T) {
	for _, were := range []bool{true, false} {
		for _, link := range []string{"", "outside", "inside"} {
			r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
				if err := os.Mkdir(filepath.Join(s.project, "certs"), 0o755); err != nil {
					t.Fatal(err)
				}
				s.writeRoots("certs/roots.pem", theirRoots())
			})
			if were {
				r.edit("certs/roots.pem", sinceRoots())
				r.chmod("certs/roots.pem", 0o640)
			} else {
				r.lose("certs/roots.pem")
			}
			snap, err := readSnapshot(r.dir)
			if err != nil {
				t.Fatal(err)
			}
			held := &restorer{updater: updater{engine: &fakeEngine{s: r.engine, dir: r.project}}, snap: snap}
			if err := held.holdFolder(); err != nil {
				t.Fatal(err)
			}
			if err := held.note(putRoots(snap, held.held["certs/roots.pem"])); err != nil || read(t, "certs/roots.pem") != theirRoots() {
				t.Fatalf("the certificates were put in place with %v, and are %q", err, read(t, "certs/roots.pem"))
			}
			if link == "" {
				if theirs, err := held.undoChanges(); err != nil || len(theirs) > 0 {
					t.Fatalf("the rollback answered %v, %v", theirs, err)
				}
				switch _, err := os.Lstat("certs/roots.pem"); {
				case !were && !errors.Is(err, fs.ErrNotExist):
					t.Errorf("certificates that were not there stay (%v)", err)
				case were && (read(t, "certs/roots.pem") != sinceRoots() || r.mode("certs/roots.pem") != 0o640):
					t.Errorf("the certificates are %o, holding %q", r.mode("certs/roots.pem"), read(t, "certs/roots.pem"))
				}
				continue
			}
			to := map[string]string{"outside": t.TempDir(), "inside": filepath.Join(r.project, "theirs")}[link]
			if err := errors.Join(os.MkdirAll(to, 0o755), os.WriteFile(filepath.Join(to, "roots.pem"), []byte(theirRoots()), 0o600), os.RemoveAll("certs"), os.Symlink(to, "certs")); err != nil {
				t.Fatal(err)
			}
			if _, err := held.undoChanges(); err == nil {
				t.Errorf("the rollback went through a link %s the folder", link)
			}
			if got := read(t, filepath.Join(to, "roots.pem")); got != theirRoots() {
				t.Fatalf("the rollback left %q where the link leads", got)
			}
		}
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
	if err := runRestore(t.Context(), r.dir, true, &out, &out); err == nil || !strings.Contains(err.Error(), "Another cyfr command is running") {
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
		"PEM of no certificate":    {string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: []byte("x")})), "a certificate in it could not be read"},
		"one cut off":              {whole[:len(whole)/2], "a certificate in it is not complete"},
		"a whole one and half one": {whole + whole[:len(whole)/2], "a certificate in it is not complete"},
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
// refusal and no line, of the project's .env or of a snapshot's: neither whole, nor
// a part of it, nor a path that was made of it. The setting is, and the rule broken.
func TestNothingSaysAValueThatNamesNoFile(t *testing.T) {
	const first, second = "c2VjcmV0LWtleQ+", "s3cr3t=="
	const secret = first + "/" + second
	const url = "https://" + first + ":" + second + "@host/roots.pem"
	backup := func(r *restoreScenario, value string) (string, error) {
		r.edit(".env", scenarioEnv+access.RootsVar+"="+value+"\n")
		return r.backup()
	}
	restore := func(r *restoreScenario, value string) (string, error) {
		r.tamper(value, theirRoots())
		return r.restore(true)
	}
	inWay := func(r *restoreScenario) { r.edit(first, "a file where a folder is to be") }
	for name, c := range map[string]struct {
		run  func(r *restoreScenario) (string, error)
		says string
	}{
		"a backup, nothing there":     {func(r *restoreScenario) (string, error) { return backup(r, secret) }, "(no such file or directory)"},
		"a backup, a file in the way": {func(r *restoreScenario) (string, error) { inWay(r); return backup(r, secret) }, "(what it names is not a folder)"},
		"a backup, written longer":    {func(r *restoreScenario) (string, error) { inWay(r); return backup(r, "./x/.././"+secret) }, "(what it names is not a folder)"},
		"a backup, by its whole path": {func(r *restoreScenario) (string, error) { inWay(r); return backup(r, filepath.Join(r.project, secret)) }, "(what it names is not a folder)"},
		"a backup, outside":           {func(r *restoreScenario) (string, error) { return backup(r, "/nowhere/./"+secret) }, "(no such file or directory)"},
		"a backup, an address":        {func(r *restoreScenario) (string, error) { r.edit("https:", "x"); return backup(r, url) }, "(what it names is not a folder)"},
		"a backup, no certificate": {func(r *restoreScenario) (string, error) {
			r.edit(secret, "x")
			return backup(r, "./"+secret)
		}, "(it holds no certificate (PEM))"},
		"a restore, a file in the way": {func(r *restoreScenario) (string, error) { inWay(r); return restore(r, secret) }, "cannot go to the place it names, where its .env names them (CYFR_CERTIFICATE_ROOTS): what it names is not a folder."},
		"a restore, written longer":    {func(r *restoreScenario) (string, error) { inWay(r); return restore(r, "./"+secret) }, "what it names is not a folder."},
		"a restore, by its whole path": {func(r *restoreScenario) (string, error) {
			inWay(r)
			return restore(r, filepath.Join(r.project, secret))
		}, "what it names is not a folder."},
		"a restore, an address": {func(r *restoreScenario) (string, error) { r.edit("https:", "x"); return restore(r, url) }, "what it names is not a folder."},
		"a restore, outside":    {func(r *restoreScenario) (string, error) { return restore(r, "/nowhere/../nowhere/"+secret) }, "in a file outside CYFR's folder (CYFR_CERTIFICATE_ROOTS), which could not be read there (no such file or directory)."},
		"a restore, a folder not to be written": {func(r *restoreScenario) (string, error) {
			if os.Geteuid() == 0 {
				r.t.Skip("root writes everywhere")
			}
			if err := os.Mkdir(first, 0o500); err != nil {
				r.t.Fatal(err)
			}
			return restore(r, secret)
		}, "this account does not have permission to write the place it names (CYFR_CERTIFICATE_ROOTS)"},
		"another snapshot's bar": {func(r *restoreScenario) (string, error) {
			r.edit(".env", string(r.live)+restoreBarrier+"="+secret+"\n")
			return r.restore(true)
		}, "cyfr restore of <redacted> was cut short"},
		"cyfr up under a bar": {func(r *restoreScenario) (string, error) {
			r.edit(".env", string(r.live)+restoreBarrier+"="+secret+"\n")
			return "", refuseUndeclaredRestore()
		}, "cyfr restore of <redacted> was cut short"},
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.writeRoots("roots.pem", theirRoots()) })
			out, err := c.run(r)
			if err == nil || !strings.Contains(err.Error(), c.says) {
				t.Fatalf("it answered %v, want it to say %q\n%s", err, c.says, out)
			}
			for _, part := range []string{secret, first, second, "s3cr3t", "c2VjcmV0"} {
				if strings.Contains(out+err.Error(), part) {
					t.Errorf("it says %q:\n%v\n%s", part, err, out)
				}
			}
			r.nothingStopped()
		})
	}
	// scenarioKeys has the key, which .env puts into the path.
	t.Run("another setting in the path", func(t *testing.T) { anotherSettingIn(t, "certs/${CYFR_LOCUS_RUNTIME_ROOT}/roots.pem") })
	t.Run("another setting in the path, space around it", func(t *testing.T) {
		anotherSettingIn(t, `" certs/$CYFR_LOCUS_RUNTIME_ROOT/roots.pem "`)
	})
	t.Run("a disk that fails the rollback", func(t *testing.T) {
		r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.writeRoots("roots.pem", theirRoots()) })
		r.tamper(secret, theirRoots())
		snap, err := readSnapshot(r.dir)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { syncDir = access.SyncDir })
		syncDir = func(dir string) error { return &fs.PathError{Op: "sync", Path: dir, Err: syscall.EIO} }
		for _, before := range []string{"x", ""} {
			if r.lose(secret); before != "" {
				r.edit(secret, before)
			}
			f, err := snap.rootsFile()
			if err != nil {
				t.Fatal(err)
			}
			was, err := f.read()
			if err != nil {
				t.Fatal(err)
			}
			held := &restorer{updater: updater{engine: &fakeEngine{s: r.engine, dir: r.project}}, snap: snap, held: map[string]folderFile{}}
			// What was made before the fault is noted, and undone.
			if err := held.note(putRoots(snap, was)); err == nil || !strings.Contains(err.Error(), syscall.EIO.Error()) || strings.Contains(err.Error(), first) || read(t, secret) != theirRoots() {
				t.Errorf("the write answered %v, and left %q", err, read(t, secret))
			}
			if _, err := held.undoChanges(); err == nil || err.Error() != syscall.EIO.Error() {
				t.Errorf("the rollback answered %v, want the fault alone", err)
			}
			if got := read(t, secret); got != cmp.Or(before, "<absent>") {
				t.Errorf("the rollback left %q", got)
			}
		}
	})
	t.Run("a restore that puts it back", func(t *testing.T) {
		r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.writeRoots("roots.pem", theirRoots()) })
		r.edit(".env", string(r.live))
		if err := access.EditEnvFile(".env", map[string]string{access.RootsVar: secret}, nil); err != nil {
			t.Fatal(err)
		}
		out, err := restore(r, secret)
		if err != nil || !strings.Contains(out, "Restored the certificates that CYFR_CERTIFICATE_ROOTS names, which were missing.\n") || read(t, secret) != theirRoots() {
			t.Errorf("cyfr restore answered %v\n%s", err, out)
		}
		if strings.Contains(out, first) || strings.Contains(out, second) {
			t.Errorf("it says the value:\n%s", out)
		}
	})
	t.Run("a rollback", func(t *testing.T) {
		r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.writeRoots("roots.pem", theirRoots()) })
		r.tamper(secret, theirRoots())
		snap, err := readSnapshot(r.dir)
		if err != nil {
			t.Fatal(err)
		}
		inWay(r)
		held := &restorer{updater: updater{engine: &fakeEngine{s: r.engine, dir: r.project}}, snap: snap}
		unread := held.holdFolder()
		_, unwritten := putRoots(snap, folderFile{gone: true})
		held.changes = []*fileChange{changedRoots(t, snap)}
		_, rolled := held.undoChanges()
		for what, err := range map[string]error{"the hold": unread, "the rollback": rolled, "the write": unwritten} {
			if err == nil || strings.Contains(err.Error(), first) || strings.Contains(err.Error(), "s3cr3t") {
				t.Errorf("%s answered %v", what, err)
			}
		}
	})
	// The rollback comes once the restore's own copy, and the .env in it, is gone.
	t.Run("a rollback, another setting in the path", func(t *testing.T) {
		r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.writeRoots("roots.pem", theirRoots()) })
		env := filepath.Join(r.dir, ".env")
		raw := strings.Replace(read(t, env), access.RootsVar+"=roots.pem", access.RootsVar+"=certs/${CYFR_LOCUS_RUNTIME_ROOT}/roots.pem", 1)
		if err := os.WriteFile(env, []byte(raw), 0o600); err != nil {
			t.Fatal(err)
		}
		snap, err := readSnapshot(r.dir)
		if err != nil {
			t.Fatal(err)
		}
		const key = "0707070707070707"
		if !strings.Contains(snap.rootsHere(), key) {
			t.Fatal("no other setting is in the path")
		}
		r.edit("certs/"+strings.Repeat("07", 32), "a file where a folder is to be")
		held := &restorer{updater: updater{engine: &fakeEngine{s: r.engine, dir: r.project}}, snap: snap, changes: []*fileChange{changedRoots(t, snap)}}
		snap.at = filepath.Join(t.TempDir(), "gone")
		if _, err := held.undoChanges(); err == nil || strings.Contains(err.Error(), key) || strings.Contains(snap.rootsSaid(snap.rootsHere()), key) {
			t.Error("the rollback did not fail, or says the setting")
		}
	})
}

// changedRoots is a change of the snapshot's certificates, which left them as the
// snapshot has them where there were others.
func changedRoots(t *testing.T, snap *snapshotFiles) *fileChange {
	t.Helper()
	left, err := snap.rootsFile()
	if err != nil {
		t.Fatal(err)
	}
	before := *left
	before.data = []byte("x")
	return &fileChange{before: before, left: *left}
}

// anotherSettingIn has a backup and a restore refuse certificates that .env names
// by named, which has CYFR_LOCUS_RUNTIME_ROOT in it, and say nothing of that key.
func anotherSettingIn(t *testing.T, named string) {
	t.Helper()
	backup := func(r *restoreScenario) (string, error) {
		r.edit(".env", scenarioEnv+access.RootsVar+"="+named+"\n")
		return r.backup()
	}
	const key = "0707070707070707"
	for command, run := range map[string]func(r *restoreScenario) (string, error){
		"backup": backup,
		"restore": func(r *restoreScenario) (string, error) {
			env := filepath.Join(r.dir, ".env")
			raw := strings.Replace(read(t, env), access.RootsVar+"=roots.pem", access.RootsVar+"="+named, 1)
			if err := os.WriteFile(env, []byte(raw), 0o600); err != nil || !strings.Contains(raw, named) {
				t.Fatalf("the backup's .env names no other setting (%v)", err)
			}
			return r.restore(true)
		},
	} {
		r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.writeRoots("roots.pem", theirRoots()) })
		r.edit("certs/"+strings.Repeat("07", 32), "a file where a folder is to be")
		out, err := run(r)
		if err == nil || !strings.Contains(err.Error(), "what it names is not a folder") || strings.Contains(out+err.Error(), key) {
			t.Errorf("cyfr %s answered %v\n%s", command, err, out)
		}
		r.nothingStopped()
	}
}
