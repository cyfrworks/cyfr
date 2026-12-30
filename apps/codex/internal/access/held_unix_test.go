// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix

package access

import (
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"github.com/cyfr/codex/internal/repotest"
)

// Before anything is written, the first run asks the same of the compose
// file the release lays down, as it ships, through the docker on PATH: a
// project holding every network it fixes is another CYFR, named by its
// folder, even when its Compose project name matches the new folder's. It
// needs no folder on disk, so the folder the first run would make may not
// exist yet; a Docker that cannot be asked is said, never read as no other
// CYFR.
func TestHeldByReadsTheShippedComposeFile(t *testing.T) {
	bin := t.TempDir()
	network := func(name, subnet string) string {
		return fmt.Sprintf(`{"Labels":{%q:"cyfr-old",%q:%q},"IPAM":{"Config":[{"Subnet":%q}]}}`, labelProject, labelNetwork, name, subnet)
	}
	workingDir := filepath.Join(bin, "working-dir")
	if err := os.WriteFile(workingDir, []byte("/home/ada/cyfr\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	docker := "#!/bin/sh\n" +
		"[ -f \"$0.down\" ] && { echo 'Cannot connect to the Docker daemon.' >&2; echo 'Is it running?' >&2; exit 1; }\n" +
		"case \"$1 $2\" in\n" +
		"\"network ls\") printf 'n0\\nn1\\n' ;;\n" +
		"\"network inspect\") printf '%s\\n%s\\n' '" + network(fixedNetworks[0][0], fixedNetworks[0][1]) + "' '" + network(fixedNetworks[1][0], fixedNetworks[1][1]) + "' ;;\n" +
		"\"ps -a\")\n" +
		"  [ -f \"$0.ps-down\" ] && { echo 'permission denied' >&2; exit 1; }\n" +
		"  cat '" + workingDir + "' ;;\n" +
		"esac\n"
	if err := os.WriteFile(filepath.Join(bin, "docker"), []byte(docker), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	compose := repotest.Stack(t)
	t.Chdir(t.TempDir())
	wantHeld := "this computer already has a CYFR, in /home/ada/cyfr, and one computer holds one CYFR. A cyfr command acts on that CYFR with CYFR_FOLDER set to /home/ada/cyfr"
	if got, err := HeldBy(bg, "/root/cyfr", "cyfr", compose); err != nil || got != wantHeld {
		t.Errorf("different project name answered %q, %v", got, err)
	}
	if got, err := HeldBy(bg, "/root/cyfr-old", "cyfr-old", compose); err != nil || got != wantHeld {
		t.Errorf("same project name in another folder answered %q, %v", got, err)
	}
	if got, err := HeldBy(bg, "/home/ada/cyfr", "cyfr-old", compose); err != nil || got != "" {
		t.Errorf("same project name in the same folder answered %q, %v", got, err)
	}
	// Real directories on disk: two distinct folders of one name are refused,
	// while the folder itself and a symlink to it are recognized as the same.
	dirA := filepath.Join(t.TempDir(), "cyfr-old")
	dirB := filepath.Join(t.TempDir(), "cyfr-old")
	absent := filepath.Join(t.TempDir(), "cyfr-old")
	for _, d := range []string{dirA, dirB} {
		if err := os.Mkdir(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	linked := filepath.Join(t.TempDir(), "cyfr-old")
	if err := os.Symlink(dirA, linked); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(workingDir, []byte(dirA+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	wantDirA := "this computer already has a CYFR, in " + dirA + ", and one computer holds one CYFR. A cyfr command acts on that CYFR with CYFR_FOLDER set to " + dirA
	for _, other := range []string{dirB, absent} {
		if got, err := HeldBy(bg, other, "cyfr-old", compose); err != nil || got != wantDirA {
			t.Errorf("folder %q beside %q answered %q, %v", other, dirA, got, err)
		}
	}
	for _, same := range []string{dirA, linked} {
		if got, err := HeldBy(bg, same, "cyfr-old", compose); err != nil || got != "" {
			t.Errorf("same folder %q answered %q, %v", same, got, err)
		}
	}
	// Stopped CYFR (no containers left) with the same project name is refused on first run.
	if err := os.WriteFile(workingDir, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	wantStopped := "this computer already has a CYFR, stopped, which Docker names cyfr-old after its folder, and one computer holds one CYFR. A cyfr command acts on that CYFR with CYFR_FOLDER set to that folder's full path"
	if got, err := HeldBy(bg, absent, "cyfr-old", compose); err != nil || got != wantStopped {
		t.Errorf("stopped CYFR with same project name answered %q, %v", got, err)
	}
	// Failure asking Docker for containers fails closed on a same-name project.
	if err := os.WriteFile(filepath.Join(bin, "docker.ps-down"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if got, err := HeldBy(bg, absent, "cyfr-old", compose); err == nil || err.Error() != "Docker could not be asked whether this computer holds another CYFR (permission denied)" {
		t.Errorf("failed ps on same project name answered %q, %v", got, err)
	}
	_ = os.Remove(filepath.Join(bin, "docker.ps-down"))

	if got, err := HeldBy(bg, "/root/cyfr", "cyfr", []byte("networks: [not, a, map]")); err != nil || got != "" {
		t.Errorf("a compose file that does not read answered %q, %v", got, err)
	}
	if err := os.WriteFile(filepath.Join(bin, "docker.down"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if got, err := HeldBy(bg, "/root/cyfr", "cyfr", compose); err == nil || err.Error() != "Docker could not be asked whether this computer holds another CYFR (Cannot connect to the Docker daemon. Is it running?)" {
		t.Errorf("a Docker that does not answer answered %q, %v", got, err)
	}
}
