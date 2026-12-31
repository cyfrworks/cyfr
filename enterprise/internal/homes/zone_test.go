// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

// Started as `zone FILE`, this test's program takes away the file of its time
// zone, and says which zone it is in.
func TestMain(m *testing.M) {
	if len(os.Args) == 3 && os.Args[1] == "zone" {
		if err := os.Remove(os.Args[2]); err != nil {
			fmt.Println(err)
			os.Exit(1)
		}
		fmt.Println(time.Now().Format("MST"))
		os.Exit(0)
	}
	os.Exit(m.Run())
}

// Go would open the file for the first line of the log, and leave it open for
// a home that is started then. By the time there is a home it has been read.
func TestTheTimeZoneIsReadBeforeAnythingIsStarted(t *testing.T) {
	// The least that is a zone: one, of an hour, that is called XYZ.
	zone := append([]byte("TZif"), make([]byte, 40)...)
	zone[39], zone[43] = 1, 4 // so many zones, and characters of names
	zone = append(zone, 0, 0, 14, 16, 0, 0, 'X', 'Y', 'Z', 0)
	path := filepath.Join(t.TempDir(), "zone")
	if err := os.WriteFile(path, zone, 0o600); err != nil {
		t.Fatal(err)
	}
	own, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(own, "zone", path)
	cmd.Env = []string{"TZ=" + path}
	if said, err := cmd.CombinedOutput(); err != nil || string(said) != "XYZ\n" {
		t.Errorf("it is in the zone %q, %v", said, err)
	}
}
