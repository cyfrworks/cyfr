// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"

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
	_, mine, err := private()
	if err != nil {
		t.Fatal(err)
	}
	err = filepath.WalkDir(dir, func(p string, _ fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		looked++
		if err := heldPrivate(p, mine); err != nil {
			t.Errorf("%s: %v", p, err)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return looked
}

// In a folder that lets every account read what is in it, a snapshot, the log
// beside it and the copy a restore works from are this account's and the system's
// alone: every key of CYFR is in the one and the other.
func TestSnapshotsArePrivateInAFolderOpenToAll(t *testing.T) {
	project := openToAll(t)
	write := platformScenario(t, project)
	_, mine, err := private()
	if err != nil {
		t.Fatal(err)
	}
	if err := heldPrivate(filepath.Join(project, ".env.locus"), mine); err == nil {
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
	f, err := openToolLog(log)
	if err != nil {
		t.Fatal(err)
	}
	f.Close()
	heldPrivately(t, log)

	if err := mkdirPrivate(snapshot); !errors.Is(err, fs.ErrExist) {
		t.Errorf("a folder that is there is answered with %v", err)
	}
	if _, err := createPrivate(log); !errors.Is(err, fs.ErrExist) {
		t.Errorf("a file that is there is answered with %v", err)
	}
}
