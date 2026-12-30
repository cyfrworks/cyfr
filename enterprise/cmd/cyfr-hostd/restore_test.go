// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"errors"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/operator"
)

// paths are what a command prints last in each line but the first, as README has them read.
func paths(t *testing.T, root string, args ...string) (all []string) {
	t.Helper()
	for i, line := range strings.Split(strings.TrimSpace(does(t, root, args...)), "\n") {
		if words := strings.Fields(line); i > 0 {
			all = append(all, words[len(words)-1])
		}
	}
	return all
}

// down ends every process of the homes under the root where it stands, as a machine that goes
// down does. Where no home has groups, `node stop` finds none of them.
func down(t *testing.T, root string) {
	t.Helper()
	for deadline := time.Now().Add(10 * time.Second); ; time.Sleep(5 * time.Millisecond) {
		left := 0
		all, err := filepath.Glob("/proc/[0-9]*/cmdline")
		if err != nil {
			t.Fatal(err)
		}
		for _, path := range all {
			text, err := os.ReadFile(path)
			if err != nil || !strings.HasPrefix(string(text), filepath.Join(root, "fakehome")+"\x00") {
				continue
			}
			left++
			if pid, err := strconv.Atoi(filepath.Base(filepath.Dir(path))); err == nil {
				_ = syscall.Kill(pid, syscall.SIGKILL)
			}
		}
		if left == 0 {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("%d processes of its homes do not go", left)
		}
	}
}

// The machine went down, whatever became of its hostd.db, and is restored as README has it. No
// step fails for want of what is restored. What was there goes, but no other node's disks. What
// the last hostd.db had in its log is not taken for what was put back: each home is held, and
// opens once its restore is declared.
func TestAMachineIsRestoredAfterItWentDown(t *testing.T) {
	for what, damages := range map[string]func(string) error{
		"its database is well":    func(string) error { return nil },
		"its database is damaged": func(at string) error { return os.WriteFile(at, []byte("no database any more"), 0o600) },
		"its database is gone":    os.Remove,
	} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			root := daemons(t)
			d := must(t, root)
			kept, _ := creates(t, root, "home.example")
			if _, status := d.ask("home.example"); status != http.StatusOK {
				t.Fatalf("it answers %d", status)
			}
			// By this it is seen on the disk that the home was open here: cyfrd leaves it, and
			// the stand-in does not.
			if err := os.WriteFile(filepath.Join(root, "homes", kept, "home", "home.db"), []byte("a database"), 0o600); err != nil {
				t.Fatal(err)
			}
			own := programsKept(t, root, kept)
			others := programsKept(t, root, "ponmlkjihgfedcba")
			d.ends(d.terminate)
			snapshot := t.TempDir()
			parts := paths(t, root, "node", "parts")
			if !slices.Contains(parts, own) || slices.Contains(parts, others) {
				t.Errorf("a snapshot is of %q", parts)
			}
			copies := func(from, to string, paths ...string) {
				t.Helper()
				if said, err := exec.Command("sh", append([]string{"-c", `cd "$0" && to=$1 && shift && tar -c "$@" | tar -x -p -C "$to"`, from, to}, paths...)...).CombinedOutput(); err != nil {
					t.Fatalf("%v: %s", err, said)
				}
			}
			var under []string
			for _, path := range parts {
				under = append(under, strings.TrimPrefix(path, "/"))
			}
			copies("/", snapshot, under...)

			d = must(t, root)
			if _, status := d.ask("home.example"); status != http.StatusOK {
				t.Fatalf("it answers %d", status)
			}
			since, _ := creates(t, root, "since.example")
			d.kill()
			down(t, root)
			database := filepath.Join(root, "hostd.db")
			if err := damages(database); err != nil {
				t.Fatal(err)
			}
			if out := does(t, root, "node", "stop"); !strings.HasPrefix(out, "nothing to stop") {
				t.Errorf("it printed %q", out)
			}
			here := paths(t, root, "node", "parts", "--on-disk")
			for _, path := range []string{database, database + "-wal", own, filepath.Join(root, "homes", kept, "home"), filepath.Join(root, "homes", since, "teller")} {
				if !slices.Contains(here, path) {
					t.Errorf("%s is not among what is here: %q", path, here)
				}
			}
			for _, path := range here {
				if err := os.RemoveAll(path); err != nil {
					t.Fatal(err)
				}
			}
			copies(snapshot, "/", under...)
			for _, path := range paths(t, root, "node", "parts", "--on-disk") {
				if _, err := os.Lstat(path); err != nil || strings.Contains(path, since) {
					t.Errorf("%s is said to be here: %v", path, err)
				}
			}
			d = must(t, root)
			if _, status := d.ask("home.example"); status != http.StatusServiceUnavailable {
				t.Errorf("it answers %d, and its restore was not declared", status)
			}
			if _, status := d.ask("since.example"); status != http.StatusMisdirectedRequest {
				t.Errorf("one that is not in the snapshot answers %d", status)
			}
			if out := does(t, root, "node", "unbar"); !strings.HasSuffix(out, "CYFR_RESTORE_DECLARED=1\n") {
				t.Errorf("it printed %q", out)
			}
			_, status := d.ask("home.example")
			if status != http.StatusOK {
				t.Errorf("once it is declared it answers %d", status)
			}
			for _, path := range []string{own, others} {
				if _, err := os.Lstat(path); err != nil {
					t.Errorf("what programs keep: %v", err)
				}
			}
			if log := d.ends(d.terminate); status != http.StatusOK {
				t.Logf("it wrote down\n%s", log)
			}
		})
	}
}

// hostd.db is put back while a cyfr-hostd serves, which nobody stopped, or which was started
// again. It writes nothing into that, and does nothing for its operator any more: the next one
// finds what was put back, and holds each home of it.
func TestARestoreUnderADaemonThatServesIsFoundOut(t *testing.T) {
	for what, puts := range map[string]func(path string, text []byte) error{
		"renamed to it": func(path string, text []byte) error {
			return errors.Join(os.WriteFile(path+".tmp", text, 0o600), os.Rename(path+".tmp", path))
		},
		"copied over it": func(path string, text []byte) error { return os.WriteFile(path, text, 0o600) },
	} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			root := daemons(t)
			database := filepath.Join(root, "hostd.db")
			d := must(t, root)
			creates(t, root, "home.example")
			d.ends(d.terminate)
			backup, err := os.ReadFile(database)
			if err != nil {
				t.Fatal(err)
			}
			d = must(t, root)
			creates(t, root, "since.example")
			if err := puts(database, backup); err != nil {
				t.Fatal(err)
			}
			refuses(t, root, "was put in the place", "home", "create", "--address", "https://late.example")
			if _, _, exit := types(t, root, "node", "unbar"); exit == operator.Done {
				t.Error("it declares a restore of what it does not have")
			}
			if err := d.cmd.Process.Signal(syscall.SIGTERM); err != nil {
				t.Fatal(err)
			}
			said := <-d.said
			if err := d.cmd.Wait(); err == nil || !strings.Contains(said, "was put in the place") {
				t.Errorf("it ends as any, %v, and says\n%s", err, said)
			}
			if is, err := os.ReadFile(database); err != nil || string(is) != string(backup) {
				t.Errorf("it is another than was put there: %v", err)
			}
			d = must(t, root)
			for host, want := range map[string]int{"home.example": http.StatusServiceUnavailable, "since.example": http.StatusMisdirectedRequest} {
				if _, status := d.ask(host); status != want {
					t.Errorf("%s answers %d", host, status)
				}
			}
			d.ends(d.terminate)
		})
	}
}

// The files of one home are lost, and its restore is not to be declared. It is removed by its
// operator, and holds up no other: homes are made here again.
func TestAHomeWhoseFilesAreLostHoldsUpNoOther(t *testing.T) {
	root := daemons(t)
	database := filepath.Join(root, "hostd.db")
	d := must(t, root)
	lost, _ := creates(t, root, "lost.example")
	well, _ := creates(t, root, "well.example")
	d.ends(d.terminate)
	backup, err := os.ReadFile(database)
	if err != nil {
		t.Fatal(err)
	}
	d = must(t, root)
	d.ends(d.terminate)
	if err := errors.Join(os.WriteFile(database, backup, 0o600), os.RemoveAll(filepath.Join(root, "homes", lost))); err != nil {
		t.Fatal(err)
	}
	d = must(t, root)
	if _, _, exit := types(t, root, "node", "unbar", lost); exit == operator.Done {
		t.Error("the restore of a home that is lost is declared")
	}
	does(t, root, "node", "unbar", well)
	refuses(t, root, "a restore is under way", "home", "create", "--address", "https://new.example")
	if out := does(t, root, "home", "remove", lost, "--yes"); !strings.Contains(out, lost) {
		t.Errorf("it printed %q", out)
	}
	creates(t, root, "new.example")
	for _, host := range []string{"well.example", "new.example"} {
		if _, status := d.ask(host); status != http.StatusOK {
			t.Errorf("%s answers %d", host, status)
		}
	}
	d.ends(d.terminate)
}
