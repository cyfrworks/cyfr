// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"golang.org/x/sys/windows"
)

// openToAll makes a folder whose access list lets every account read what is
// in it and whatever is made there, as a shared folder's does.
func openToAll(t *testing.T) string {
	t.Helper()
	dir := filepath.Join(t.TempDir(), "shared")
	if err := os.Mkdir(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	everyone, err := windows.CreateWellKnownSid(windows.WinWorldSid)
	if err != nil {
		t.Fatal(err)
	}
	sd, err := windows.GetNamedSecurityInfo(dir, windows.SE_FILE_OBJECT, windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		t.Fatal(err)
	}
	old, _, err := sd.DACL()
	if err != nil {
		t.Fatal(err)
	}
	acl, err := windows.ACLFromEntries([]windows.EXPLICIT_ACCESS{{
		AccessPermissions: windows.GENERIC_READ | windows.GENERIC_EXECUTE,
		AccessMode:        windows.GRANT_ACCESS,
		Inheritance:       windows.SUB_CONTAINERS_AND_OBJECTS_INHERIT,
		Trustee: windows.TRUSTEE{TrusteeForm: windows.TRUSTEE_IS_SID, TrusteeType: windows.TRUSTEE_IS_WELL_KNOWN_GROUP,
			TrusteeValue: windows.TrusteeValueFromSID(everyone)},
	}}, old)
	if err != nil {
		t.Fatal(err)
	}
	if err := windows.SetNamedSecurityInfo(dir, windows.SE_FILE_OBJECT, windows.DACL_SECURITY_INFORMATION, nil, nil, acl, nil); err != nil {
		t.Fatal(err)
	}
	return dir
}

// heldPrivately fails for each file and folder under dir, itself among them, that
// another account than this one and the system may open, and answers how many
// there are.
func heldPrivately(t *testing.T, dir string) (looked int) {
	t.Helper()
	err := filepath.WalkDir(dir, func(p string, _ fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		looked++
		if err := access.OthersOpen(p); err != nil {
			t.Errorf("%s: %v", p, err)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return looked
}

// listOf is who may open the file at name, without how Windows came by it.
func listOf(t *testing.T, name string) string {
	t.Helper()
	list, err := access.ListOf(name)
	if err != nil {
		t.Fatal(err)
	}
	flags, entries, _ := strings.Cut(list, "(")
	return strings.NewReplacer("AI", "", "AR", "").Replace(flags) + "(" + entries
}

// In a folder that lets every account read what is in it, a snapshot, the log
// beside it and the copy a restore works from are this account's and the system's
// alone: every key of CYFR is in the one and the other. A log that is there and is
// not takes no line.
func TestSnapshotsArePrivateInAFolderOpenToAll(t *testing.T) {
	project := openToAll(t)
	write := platformScenario(t, project)
	if access.OthersOpen(filepath.Join(project, ".env.locus")) == nil {
		t.Fatal("a file made in that folder is not open to all, so nothing is shown here")
	}
	// The snapshots folder may be there since before, open to all.
	write("backups/.gitignore", backupsIgnore, 0o600)
	var out bytes.Buffer
	if err := runBackup(t.Context(), &out, &out); err != nil {
		t.Fatalf("cyfr backup answered %v\n%s", err, out.String())
	}
	snapshot := filepath.Join(project, "backups", "20261016T120000Z")
	if n := heldPrivately(t, snapshot); n < len(snapshotParts) {
		t.Errorf("the snapshot holds %d files and folders", n)
	}

	copied := 0
	askedOf(t, true, &onRead{Reader: strings.NewReader("shared\n"), then: func() {
		copies, _ := filepath.Glob(filepath.Join(project, stagesFolder, stageNames+"*"))
		for _, folder := range copies {
			copied += heldPrivately(t, folder)
		}
	}})
	if err := runRestore(t.Context(), snapshot, false, &out, &out); err != nil {
		t.Fatalf("cyfr restore answered %v\n%s", err, out.String())
	}
	if copied < len(snapshotParts) {
		t.Errorf("the restore held %d files and folders of its own at the question", copied)
	}

	log := filepath.Join(project, "backups", "kept.log")
	for range 2 {
		f, err := openToolLog(log)
		if err != nil {
			t.Fatal(err)
		}
		f.Close()
		heldPrivately(t, log)
	}
	write("backups/open.log", "before\n", 0o600)
	u := &updater{command: "restore", toolLog: filepath.Join(project, "backups", "open.log")}
	err := u.keepNamed(homesFault{"holds a device", "letters-to-a-lawyer"})
	if got := read(t, u.toolLog); got != "before\n" || err == nil || !strings.Contains(err.Error(), "could not be kept") || strings.Contains(err.Error(), "lawyer") {
		t.Errorf("a log every account may read holds %q, and it is said: %v", got, err)
	}

	if err := access.MkdirPrivate(snapshot); !errors.Is(err, fs.ErrExist) {
		t.Errorf("a folder that is there is answered with %v", err)
	}
	if _, err := access.CreatePrivateAt(log); !errors.Is(err, fs.ErrExist) {
		t.Errorf("a file that is there is answered with %v", err)
	}
}

// The person's settings are nobody else's to read once a restore has put them
// back, though CYFR's folder lets every account read what is made in it; and a
// refusal gives each file back with who could open it before.
func TestARestoreOpensNoSettingToOthers(t *testing.T) {
	project := openToAll(t)
	platformScenario(t, project)
	shut := func(name string) {
		t.Helper()
		f, err := access.CreatePrivate(project, "private-*")
		if err != nil {
			t.Fatal(err)
		}
		f.Close()
		list, err := access.ListOf(f.Name())
		if err == nil {
			err = errors.Join(os.Remove(f.Name()), access.GiveList(filepath.Join(project, name), list))
		}
		if err != nil {
			t.Fatal(err)
		}
	}
	// Caddyfile is private as it is saved, and the compose file is not.
	shut("Caddyfile")
	var out bytes.Buffer
	if err := runBackup(t.Context(), &out, &out); err != nil {
		t.Fatalf("cyfr backup answered %v\n%s", err, out.String())
	}
	snapshot := filepath.Join(project, "backups", "20261016T120000Z")
	settings := []string{".env", ".env.locus", "docker-compose.override.yml", "Caddyfile"}
	files := append(slices.Clone(settings), "docker-compose.yml", "wit/host.wit")

	// Another account, the guests', may read one of them, and no other the next.
	since := func() {
		t.Helper()
		for _, name := range files {
			at := filepath.Join(project, filepath.FromSlash(name))
			if err := os.WriteFile(at, append([]byte(read(t, at)), "\n# since\n"...), 0o600); err != nil {
				t.Fatal(err)
			}
		}
		shut(".env")
		list, err := access.ListOf(filepath.Join(project, ".env"))
		if err == nil {
			err = access.GiveList(filepath.Join(project, ".env.locus"), list+"(A;;FR;;;BG)")
		}
		if err == nil {
			err = access.GiveList(filepath.Join(project, "Caddyfile"), "D:")
		}
		if err != nil {
			t.Fatal(err)
		}
	}
	since()
	before := map[string]string{}
	for _, name := range files {
		at := filepath.Join(project, filepath.FromSlash(name))
		before[name] = listOf(t, at) + read(t, at)
	}
	if !strings.Contains(before[".env.locus"], ";BG)") || access.OthersOpen(filepath.Join(project, ".env")) != nil || access.OthersOpen(filepath.Join(project, "Caddyfile")) == nil {
		t.Fatalf("the files are not open to whom the test is of: %v", before)
	}
	t.Setenv("FAKE_LIVE_ELSEWHERE", "1")
	if err := runRestore(t.Context(), snapshot, false, &out, &out); err == nil || !strings.Contains(err.Error(), "cyfr@other-host") {
		t.Fatalf("cyfr restore answered %v\n%s", err, out.String())
	}
	for _, name := range files {
		at := filepath.Join(project, filepath.FromSlash(name))
		if got := listOf(t, at) + read(t, at); got != before[name] {
			t.Errorf("after the refusal %s is\n%s\nand was\n%s", name, got, before[name])
		}
	}

	t.Setenv("FAKE_LIVE_ELSEWHERE", "")
	if err := runRestore(t.Context(), snapshot, false, &out, &out); err != nil {
		t.Fatalf("cyfr restore answered %v\n%s", err, out.String())
	}
	for _, name := range settings {
		if err := access.OthersOpen(filepath.Join(project, name)); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
	if access.OthersOpen(filepath.Join(project, "docker-compose.yml")) == nil {
		t.Error("docker-compose.yml, which every account could read as it was saved, is shut")
	}
}

// Who may open a file that somebody shut comes back with it, a second account
// among them, and nobody else: not whoever the folder it comes back into lets,
// wherever that file is gone or stands open to all. So it is for the certificates
// too, from their first byte, where they are put back before the stop and the
// restore is refused. A list this account is not in, as another machine's, and
// one Windows does not read leave the file this account's alone.
func TestARestoreKeepsWhoMayOpenAFile(t *testing.T) {
	project := openToAll(t)
	write := platformScenario(t, project)
	at := func(name string) string { return filepath.Join(project, name) }
	give := func(name, list string) {
		t.Helper()
		if err := access.GiveList(at(name), list); err != nil {
			t.Fatal(err)
		}
	}
	effective := func(name string) string {
		t.Helper()
		list, err := access.ListOf(at(name))
		if err != nil {
			t.Fatal(err)
		}
		return access.Effective(list)
	}
	write("roots.pem", theirRoots(), 0o600)
	write(".env", scenarioEnv+access.RootsVar+"=roots.pem\n", 0o600)
	// This account, the system and the guests.
	guests := access.ListFor(0o600) + "(A;;FR;;;BG)"
	shut := []string{"Caddyfile", "docker-compose.yml", ".env", ".env.locus", "docker-compose.override.yml", "roots.pem"}
	saved := map[string]string{}
	for _, name := range shut {
		give(name, guests)
		if saved[name] = effective(name); !strings.Contains(saved[name], ";BG)") || strings.Contains(saved[name], ";WD)") {
			t.Fatalf("%s is open to %s", name, saved[name])
		}
	}
	var out bytes.Buffer
	if err := runBackup(t.Context(), &out, &out); err != nil {
		t.Fatalf("cyfr backup answered %v\n%s", err, out.String())
	}
	snapshot := filepath.Join(project, "backups", "20261016T120000Z")
	restore := func() error { return runRestore(t.Context(), snapshot, false, &out, &out) }
	open := func() {
		t.Helper()
		for _, name := range shut {
			give(name, "D:")
			if !strings.Contains(effective(name), ";WD)") {
				t.Fatalf("%s is not open to all: %s", name, effective(name))
			}
		}
	}
	asSaved := func(when string) {
		t.Helper()
		for _, name := range shut {
			if got := effective(name); got != saved[name] {
				t.Errorf("%s, %s is open to\n%s\nand was saved open to\n%s", when, name, got, saved[name])
			}
		}
	}

	// On a system with modes they are this account's alone.
	var taken snapshotManifest
	if err := json.Unmarshal([]byte(read(t, filepath.Join(snapshot, "snapshot.json"))), &taken); err != nil {
		t.Fatal(err)
	}
	for part, mode := range taken.Modes {
		if mode != "0600" {
			t.Errorf("%s, which somebody shut, is recorded as %s", part, mode)
		}
	}

	open()
	if err := restore(); err != nil {
		t.Fatalf("cyfr restore answered %v\n%s", err, out.String())
	}
	asSaved("over files open to all")

	// The very bytes, shut too, but to one account less.
	for _, name := range shut {
		give(name, guests+"(A;;FR;;;BU)")
	}
	if err := restore(); err != nil {
		t.Fatalf("cyfr restore answered %v\n%s", err, out.String())
	}
	asSaved("over files shut to others than those")

	open()
	for _, name := range []string{"Caddyfile", ".env.locus", "docker-compose.override.yml", "roots.pem"} {
		if err := os.Remove(at(name)); err != nil {
			t.Fatal(err)
		}
	}
	e, err := openEngine(".")
	if err != nil {
		t.Fatal(err)
	}
	stack, looked := e.(*pureGoEngine).s, 0
	stack.resuming = func() {
		looked++
		if got := effective("roots.pem"); got != saved["roots.pem"] {
			t.Errorf("before the stop the certificates are open to\n%s", got)
		}
	}
	stack.resumeErr = errors.New("the journal does not read")
	if err := restore(); err == nil || fileExists(at("roots.pem")) {
		t.Fatalf("a restore whose recovery fails answered %v, with the certificates there: %t", err, fileExists(at("roots.pem")))
	}
	stack.resumeErr = nil
	if err := restore(); err != nil {
		t.Fatalf("cyfr restore answered %v\n%s", err, out.String())
	}
	if looked != 2 {
		t.Errorf("the certificates were looked at %d times", looked)
	}
	asSaved("where they were gone")
	stack.resuming = nil

	// Lists that cannot be kept.
	record := filepath.Join(snapshot, "snapshot.json")
	for _, list := range []string{"D:P(A;;FA;;;S-1-5-21-1-2-3-1001)", "D:P(nonsense)"} {
		var m snapshotManifest
		if err := json.Unmarshal([]byte(read(t, record)), &m); err != nil {
			t.Fatal(err)
		}
		if len(m.Lists) != len(shut) {
			t.Fatalf("the record has the lists %v", m.Lists)
		}
		for part := range m.Lists {
			m.Lists[part] = list
		}
		data, err := json.Marshal(m)
		if err == nil {
			err = os.WriteFile(record, data, 0o600)
		}
		if err != nil {
			t.Fatal(err)
		}
		open()
		if err := restore(); err != nil {
			t.Fatalf("%s: cyfr restore answered %v\n%s", list, err, out.String())
		}
		for _, name := range shut {
			if err := access.OthersOpen(at(name)); err != nil {
				t.Errorf("%s: %s: %v", list, name, err)
			}
			if _, err := os.ReadFile(at(name)); err != nil {
				t.Errorf("%s: %v", list, err)
			}
		}
	}
	if left, _ := filepath.Glob(at(".*.tmp-*")); len(left) != 0 {
		t.Errorf("temporary files are left: %v", left)
	}
	if left, _ := filepath.Glob(at(".list-*")); len(left) != 0 {
		t.Errorf("empty files are left: %v", left)
	}
}

// In a folder that is this account's alone a Caddyfile that takes the folder's list
// is no less one the update put there: a switch that fails takes it away again.
func TestTheSwitchTakesItsCaddyfileBackInAPrivateFolder(t *testing.T) {
	project := filepath.Join(t.TempDir(), "private")
	if err := access.MkdirPrivate(project); err != nil {
		t.Fatal(err)
	}
	t.Chdir(project)
	snapshot := t.TempDir()
	u := &updater{command: "update", version: testVersion, out: io.Discard, snapshot: snapshot,
		scaffold: fakeScaffold{&updateScenario{t: t, project: project}, testVersion}, caddy: folderFile{name: caddyfile, linked: true, gone: true}}
	if err := u.switchCaddyfile(); err != nil || read(t, caddyfile) != theCaddyfile {
		t.Fatalf("the switch answered %v, and Caddyfile holds %q", err, read(t, caddyfile))
	}
	if now, err := u.caddy.read(); err != nil || now.mode != 0o600 {
		t.Fatalf("Caddyfile is no file of a private folder: %o (%v)", now.mode, err)
	}
	if err := u.putCaddyfileBack(); err != nil || fileExists(caddyfile) || fileExists(filepath.Join(snapshot, laidRecord)) {
		t.Errorf("taking it back answered %v, with the file there: %t", err, fileExists(caddyfile))
	}
}
