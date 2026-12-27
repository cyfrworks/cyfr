// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux && cyfr_v2

package access

import (
	"encoding/base64"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// places runs placeScript over the folder data as root would in its container,
// but as whoever runs the test, whose every file then is: a link it followed
// would lead it to the teller's files here as it would there. It answers what
// the script printed.
func places(t *testing.T, data, description, policy string) (string, error) {
	t.Helper()
	me := fmt.Sprintf("%d:%d", os.Getuid(), os.Getgid())
	script := strings.NewReplacer("cd /place\n", "cd '"+data+"'\n", "10001:10001", me, "10002:10001", me, "0:10001", me, "0:0", me).Replace(placeScript)
	if !strings.Contains(script, data) || strings.Contains(script, "/place\n") {
		t.Fatal("placeScript does not work in /place")
	}
	cmd := exec.Command("sh", "-c", script)
	cmd.Stdin = strings.NewReader(base64.StdEncoding.EncodeToString([]byte(description)) + "\n" + base64.StdEncoding.EncodeToString([]byte(policy)) + "\n")
	out, err := cmd.CombinedOutput()
	return string(out), err
}

// Whoever has the home's folder to write in, or its teller's, may put anything
// at any name there, and what a start writes as root then lands in no other
// file: nothing of the teller's is written to, given away or made readable
// through the home's folder, nor the other way around, and the description and
// the policy are files of their own afterwards.
func TestAStartWritesThroughNoLinkOfTheHomes(t *testing.T) {
	const keyring, database = `{"primary":"k1"}`, "SQLite format 3\x00"
	link := func(target, name string) func(t *testing.T, data string) {
		return func(t *testing.T, data string) {
			os.Remove(filepath.Join(data, name))
			if err := os.Symlink(target, filepath.Join(data, name)); err != nil {
				t.Fatal(err)
			}
		}
	}
	for name, plant := range map[string]func(t *testing.T, data string){
		"the name it is made at":              link("../teller/keyring.json", "home/home.json.next"),
		"its own name":                        link("../teller/keyring.json", "home/home.json"),
		"its own name, to a folder":           link("../teller", "home/home.json"),
		"its own name, to nothing yet":        link("../teller/made", "home/home.json"),
		"the policy's name, by the teller":    link("../home/home.db", "teller/policy.json"),
		"where the policy was made, likewise": link("../home/home.db", "teller/policy.json.next"),
		"a name of root's own folder":         link("../teller/keyring.json", "home/.placing"),
	} {
		t.Run(name, func(t *testing.T) {
			data := t.TempDir()
			if out, err := places(t, data, "the first description", "the first policy"); err != nil || strings.TrimSpace(out) != "fresh" {
				t.Fatalf("a new home answered %q, %v", out, err)
			}
			for file, content := range map[string]string{"teller/keyring.json": keyring, "home/home.db": database} {
				if err := os.WriteFile(filepath.Join(data, file), []byte(content), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			plant(t, data)
			if out, err := places(t, data, "the next description", "the next policy"); err != nil || out != "" {
				t.Fatalf("the next start answered %q, %v", out, err)
			}
			for file, want := range map[string]struct {
				content string
				mode    os.FileMode
			}{
				"teller/keyring.json": {keyring, 0o600}, "home/home.db": {database, 0o600},
				"home/home.json": {"the next description", 0o400}, "teller/policy.json": {"the next policy", 0o400},
			} {
				path := filepath.Join(data, file)
				info, err := os.Lstat(path)
				if err != nil {
					t.Fatal(err)
				}
				got, _ := os.ReadFile(path)
				if !info.Mode().IsRegular() || info.Mode().Perm() != want.mode || string(got) != want.content {
					t.Errorf("%s is %v holding %q, want %v holding %q", file, info.Mode(), got, want.mode, want.content)
				}
			}
			for _, file := range []string{"teller/made", "teller/home.json", "teller/home.json.next", ".placing"} {
				if _, err := os.Lstat(filepath.Join(data, file)); err == nil {
					t.Errorf("the start left data/%s", file)
				}
			}
		})
	}
}

// A folder of a program's that is a link is none: the start is refused before
// anything is written, and what the link leads to is as it was.
func TestAStartRefusesALinkedFolder(t *testing.T) {
	for _, folder := range []string{"home", "teller", "run"} {
		t.Run(folder, func(t *testing.T) {
			data, elsewhere := t.TempDir(), t.TempDir()
			if err := os.Symlink(elsewhere, filepath.Join(data, folder)); err != nil {
				t.Fatal(err)
			}
			out, err := places(t, data, "a description", "a policy")
			if err == nil || !strings.Contains(out, "data/"+folder+" is a link") {
				t.Fatalf("the start answered %q, %v", out, err)
			}
			if made, _ := os.ReadDir(elsewhere); len(made) != 0 {
				t.Errorf("the start made %v where the link leads", made)
			}
		})
	}
}

// What is there as it should be is left as it is, so that no container is made
// again for it.
func TestAStartLeavesWhatIsAsItShouldBe(t *testing.T) {
	data := t.TempDir()
	at := func() os.FileInfo {
		info, err := os.Lstat(filepath.Join(data, "home", "home.json"))
		if err != nil {
			t.Fatal(err)
		}
		return info
	}
	if out, err := places(t, data, "a description", "a policy"); err != nil {
		t.Fatalf("%s: %v", out, err)
	}
	first := at()
	if out, err := places(t, data, "a description", "a policy"); err != nil {
		t.Fatalf("%s: %v", out, err)
	}
	if !os.SameFile(first, at()) {
		t.Error("a description that had not changed was written again")
	}
	if err := os.Chmod(filepath.Join(data, "home", "home.json"), 0o600); err != nil {
		t.Fatal(err)
	}
	if out, err := places(t, data, "a description", "a policy"); err != nil || at().Mode().Perm() != 0o400 {
		t.Errorf("a description its reader could write stays %v (%s, %v)", at().Mode(), out, err)
	}
}
