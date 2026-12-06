// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix

package access

import (
	"fmt"
	"os"
	"path/filepath"
	"testing"
)

// Before anything is written, the first run asks the same of the compose
// file the release lays down, as it ships, through the docker on PATH: a
// project holding every network it fixes is another CYFR, named by its
// folder. It needs no folder, so the folder the first run would make may
// not exist yet; a Docker that cannot be asked is said, never read as no
// other CYFR.
func TestHeldByReadsTheShippedComposeFile(t *testing.T) {
	bin := t.TempDir()
	network := func(name, subnet string) string {
		return fmt.Sprintf(`{"Labels":{%q:"cyfr-old",%q:%q},"IPAM":{"Config":[{"Subnet":%q}]}}`, labelProject, labelNetwork, name, subnet)
	}
	docker := "#!/bin/sh\n" +
		"[ -f \"$0.down\" ] && { echo 'Cannot connect to the Docker daemon.' >&2; echo 'Is it running?' >&2; exit 1; }\n" +
		"case \"$1 $2\" in\n" +
		"\"network ls\") printf 'n0\\nn1\\nn2\\n' ;;\n" +
		"\"network inspect\") printf '%s\\n%s\\n%s\\n' '" + network("default", "172.16.230.0/24") + "' '" + network("edge", "172.16.234.0/24") + "' '" + network("locus", "172.16.231.0/24") + "' ;;\n" +
		"\"ps -a\") echo /home/ada/cyfr ;;\n" +
		"esac\n"
	if err := os.WriteFile(filepath.Join(bin, "docker"), []byte(docker), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	compose := repoFile(t, "docker-compose.yml")
	t.Chdir(t.TempDir())
	if got, err := HeldBy(bg, "cyfr", compose); err != nil || got != "this computer already has a CYFR, in /home/ada/cyfr, and one computer holds one CYFR. A cyfr command acts on that CYFR with CYFR_FOLDER set to /home/ada/cyfr" {
		t.Errorf("HeldBy answered %q, %v", got, err)
	}
	if got, err := HeldBy(bg, "cyfr-old", compose); err != nil || got != "" {
		t.Errorf("the project's own networks answered %q, %v", got, err)
	}
	if got, err := HeldBy(bg, "cyfr", []byte("networks: [not, a, map]")); err != nil || got != "" {
		t.Errorf("a compose file that does not read answered %q, %v", got, err)
	}
	if err := os.WriteFile(filepath.Join(bin, "docker.down"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if got, err := HeldBy(bg, "cyfr", compose); err == nil || err.Error() != "Docker could not be asked whether this computer holds another CYFR (Cannot connect to the Docker daemon. Is it running?)" {
		t.Errorf("a Docker that does not answer answered %q, %v", got, err)
	}
}
