// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package fakehome

import (
	"bytes"
	"encoding/json"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

func TestMain(m *testing.M) {
	Main()
	// The fake teller takes nothing that it is not to be handed, and what this process was itself started
	// with may have been left open for whatever it starts: cyfr-hostd closes that for each program too.
	if err := unix.CloseRange(3, math.MaxUint32, unix.CLOSE_RANGE_CLOEXEC); err != nil {
		panic(err)
	}
	os.Exit(m.Run())
}

const homeOfTest = "abcdefghijklmnop"

// asksOf has the fake teller do one thing, as cyfr-hostd has the real one do it, and is what it says, what
// it says is wrong, and how it ends.
func asksOf(t *testing.T, told string, args ...string) (said, wrong string, code int) {
	t.Helper()
	cmd := exec.Command("/proc/self/exe", args...)
	var out, failed bytes.Buffer
	cmd.Env, cmd.Stdin, cmd.Stdout, cmd.Stderr = []string{}, strings.NewReader(told), &out, &failed
	if err := cmd.Run(); cmd.ProcessState == nil {
		t.Fatal(err)
	}
	return out.String(), failed.String(), cmd.ProcessState.ExitCode()
}

// The fake teller answers for a folder by what is there of it as cyfr-teller does, which is held to the
// same answers (crates/teller/tests/process/transfer.rs): what cyfr-hostd makes of them is seen by it alone.
func TestTheFakeTellerAnswersAsTheRealOneDoes(t *testing.T) {
	text, err := os.ReadFile("../../../contracts/vectors/teller_transfer.json")
	if err != nil {
		t.Fatal(err)
	}
	var vectors struct {
		Answers []struct {
			Why   string            `json:"why"`
			There []string          `json:"there"`
			Said  map[string]string `json:"said"`
		} `json:"answers"`
	}
	if err := json.Unmarshal(text, &vectors); err != nil || len(vectors.Answers) == 0 {
		t.Fatalf("%d answers, %v", len(vectors.Answers), err)
	}
	uid := strconv.Itoa(os.Geteuid() + 1)
	folder := func(files map[string]string, there ...string) string {
		at := t.TempDir()
		if err := os.Chmod(at, 0o700); err != nil {
			t.Fatal(err)
		}
		for _, name := range there {
			if err := os.WriteFile(filepath.Join(at, name), []byte(files[name]), 0o400); err != nil || files[name] == "" {
				t.Fatalf("%s: %v", name, err)
			}
		}
		return at
	}
	of := func(what, folder string, more ...string) []string {
		return append([]string{what, "--dir", folder, "--home-uid", uid, "--home", homeOfTest}, more...)
	}
	done := func(told string, args []string, begins string) string {
		t.Helper()
		said, wrong, code := asksOf(t, told, args...)
		at := strings.Index(said, begins)
		if code != 0 || at < 0 {
			t.Fatalf("%q: it ends with %d, and says %q and %q", args, code, said, wrong)
		}
		return strings.TrimSpace(said[at+len(begins):])
	}
	files := map[string]string{keyringFile: SecretBegins + "one", floorFile: "41"}
	waiting := folder(nil)
	key := done("", of("import-key", waiting, "--transfer", "move-1"), "CYFR_IMPORT_KEY=")
	pending, err := os.ReadFile(filepath.Join(waiting, pendingFile))
	if err != nil {
		t.Fatal(err)
	}
	files[pendingFile] = string(pending)
	bundle := done(key, of("export", folder(files, floorFile, keyringFile), "--transfer", "move-1"), "CYFR_BUNDLE=")

	for _, one := range vectors.Answers {
		for asked, name := range one.Said {
			at, told := folder(files, one.There...), ""
			var args []string
			switch asked {
			case "custody":
				args = of("custody", at)
			case "export":
				args, told = of("export", at, "--transfer", "move-1"), key
			case "import_key":
				args = of("import-key", at, "--transfer", "move-1")
			case "import_key_of_another":
				args = of("import-key", at, "--transfer", "move-2")
			case "import":
				args, told = of("import", at, "--transfer", "move-1"), bundle
			case "import_of_another":
				args, told = of("import", at, "--transfer", "move-2"), bundle
			case "serve":
				args = []string{"--dir", at, "--socket", filepath.Join(at, "socket"), "--home-uid", uid}
			default:
				t.Fatalf("nothing asks %s", asked)
			}
			_, wrong, code := asksOf(t, told, args...)
			switch {
			case name == "done" && code != 0:
				t.Errorf("%s: %s: it ends with %d, and says %q", one.Why, asked, code, wrong)
			case name != "done" && (code != tellerRefused || !strings.HasPrefix(wrong, "faketeller: "+name+": ")):
				t.Errorf("%s: %s: it ends with %d, and says %q, and not %s", one.Why, asked, code, wrong, name)
			}
		}
	}
}
