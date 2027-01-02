// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"maps"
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

	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/operator"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
)

// paths are those that a command prints, as README has them read.
func paths(t *testing.T, root string, args ...string) []string {
	t.Helper()
	out := does(t, root, append(args, "--null")...)
	return strings.Split(strings.TrimSuffix(out, "\x00"), "\x00")
}

// spaced is a hosting root with a space in its path.
func spaced(t *testing.T) string {
	t.Helper()
	in := daemons(t)
	root := filepath.Join(in, "hosting folder")
	if err := errors.Join(os.Mkdir(root, 0o700), os.Symlink(filepath.Join(in, "fakehome"), filepath.Join(root, "fakehome"))); err != nil {
		t.Fatal(err)
	}
	return root
}

// README's own lines, by a shell, hand every path on whole to what copies it and to what
// deletes it, whatever is in the path of the root and of the Locus's folder. Each of them
// names the root it is of: without one it would be of another installation.
func TestReadmeHandsOnEachPathWhole(t *testing.T) {
	t.Parallel()
	root := spaced(t)
	locus := filepath.Join(filepath.Dir(root), "the Locus")
	d := must(t, root, "--locus", "10.0.0.2", "--locus-dir", locus)
	id, _ := creates(t, root, "home.example")
	d.ends(d.terminate)
	kept := filepath.Join(locus, "private", "kept", id)
	if err := errors.Join(os.MkdirAll(filepath.Join(kept, "disk"), 0o700), os.WriteFile(filepath.Join(root, "homes", id, "home", "home.db"), nil, 0o600)); err != nil {
		t.Fatal(err)
	}
	home := filepath.Join(root, "homes", id)
	want := []string{filepath.Join(root, "hostd.db"), filepath.Join(home, "home"), filepath.Join(home, "teller"), kept}
	readme, err := os.ReadFile("../../../README.md")
	if err != nil {
		t.Fatal(err)
	}
	own, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	lines := 0
	for line := range strings.Lines(string(readme)) {
		if strings.HasPrefix(line, "cyfr-hostd ") && !strings.Contains(line, ` --root "$root"`) {
			t.Errorf("README does not say of which root this is: %q", line)
		}
		if !strings.HasPrefix(line, "cyfr-hostd node parts") {
			continue
		}
		lines++
		reads, does, is := strings.Cut(line, "| xargs -0 ")
		if !is || !strings.HasPrefix(does, "cp -a --parents -t /backup") && !strings.HasPrefix(does, "rm -rf -- ") {
			t.Errorf("README has %q", line)
			continue
		}
		shell := exec.Command("bash", "-euo", "pipefail", "-c", `cyfr-hostd() { "$OWN" hostd "$@"; }; whose=(); `+reads+`| xargs -0 printf '%s\n'`)
		shell.Env = append(os.Environ(), "OWN="+own, "root="+root)
		out, err := shell.Output()
		paths := want
		if strings.Contains(line, "--on-disk") { // What a snapshot has no use for is here too.
			paths = append(slices.Clone(want), filepath.Join(home, "run"))
		}
		if got := strings.Split(strings.TrimSpace(string(out)), "\n"); err != nil || !slices.Equal(got, paths) {
			t.Errorf("%q hands on %q, %v, and not %q", line, got, err, paths)
		}
	}
	if lines != 2 {
		t.Errorf("README has %d such lines", lines)
	}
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

// follows runs the steps that README has in parentheses after what it says, of this root and
// with the backup at that folder, and is what they say. Each line of words is there once, and
// is answered for it: the operator's own answers.
func follows(t *testing.T, after, root, backup string, whose ...string) (said string, err error) {
	t.Helper()
	readme, err := os.ReadFile("../../../README.md")
	if err != nil {
		t.Fatal(err)
	}
	_, steps, _ := strings.Cut(string(readme), after)
	_, steps, _ = strings.Cut(steps, "\n```bash\n")
	steps, _, _ = strings.Cut(steps, "\n)\n")
	steps += "\n)\n"
	for is, own := range map[string]string{
		"root=/var/lib/cyfr-hostd ": `root=$ROOT `,
		"/backup\n":                 "\"$BACKUP\"\n",
		"whose=() ":                 `whose=("$@") `,
		// The folders above the root are everybody's.
		" -C /\n": " -C / --no-overwrite-dir\n",
	} {
		if !strings.Contains(steps, is) && strings.HasPrefix(after, "To restore") {
			t.Fatalf("README has no %q:\n%s", is, steps)
		}
		steps = strings.ReplaceAll(steps, is, own)
	}
	own, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	shell := exec.Command("bash", append([]string{"-c", `cyfr-hostd() { "$OWN" hostd "$@"; }` + "\n" + steps, "bash"}, whose...)...)
	shell.Env = append(os.Environ(), "OWN="+own, "ROOT="+root, "BACKUP="+backup)
	text, err := shell.CombinedOutput()
	return string(text), err
}

func backsUp(t *testing.T, root string) (backup string) {
	t.Helper()
	backup = filepath.Join(t.TempDir(), "backup")
	if said, err := follows(t, "**Backing the machine up.**", root, backup); err != nil {
		t.Fatalf("%v: %s", err, said)
	}
	return backup
}

func restores(t *testing.T, root, backup string, whose ...string) (said string, err error) {
	t.Helper()
	return follows(t, "To restore, on the same machine", root, backup, whose...)
}

// under is every file and folder under the path, with what is in it, but for what says how the
// Locus and the sockets are.
func under(t *testing.T, path string) map[string]string {
	t.Helper()
	all := map[string]string{}
	err := filepath.WalkDir(path, func(at string, one fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		text := ""
		if one.Type().IsRegular() {
			is, err := os.ReadFile(at)
			if err != nil {
				return err
			}
			text = string(is)
		}
		all[strings.TrimPrefix(at, path)] = text
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return all
}

// trusts has the node at root trust another, and is that one's id.
func trusts(t *testing.T, root string) string {
	t.Helper()
	key, err := identity.Load(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	does(t, root, "node", "trust", key.ID(), identity.WritePublic(key.Public()))
	return key.ID()
}

// The machine went down, whatever became of its hostd.db and its homes, and is restored by the
// steps that README has. What was there goes, and what another node's programs keep stays. Where
// nothing here says whose the programs' folders are the steps end before anything is deleted or put
// back, and name each: they go on by their operator's answer. What the last hostd.db had in its log is
// not taken for what was put back: each home is held, and opens once its restore is declared.
func TestAMachineIsRestoredAfterItWentDown(t *testing.T) {
	type lost struct {
		damages func(t *testing.T, root, backup string) error
		asks    string // what they say of why they ask, or nothing where they do not.
	}
	goes := func(names ...string) func(*testing.T, string, string) error {
		return func(_ *testing.T, root, _ string) (err error) {
			for _, name := range names {
				err = errors.Join(err, os.RemoveAll(filepath.Join(root, name)))
			}
			return err
		}
	}
	for what, one := range map[string]lost{
		"nothing is lost":             {goes(), ""},
		"its homes' folders are gone": {goes("homes"), ""},
		"its database is gone":        {goes("hostd.db"), "hostd.db is gone"},
		"both are gone":               {goes("hostd.db", "homes"), "hostd.db is gone"},
		"its database is damaged": {func(_ *testing.T, root, _ string) error {
			return os.WriteFile(filepath.Join(root, "hostd.db"), []byte("no database any more"), 0o600)
		}, "and hostd.db does not say it: "},
		// As where the steps ended as they put it back.
		"its database is put back already": {func(_ *testing.T, root, backup string) error {
			text, err := os.ReadFile(filepath.Join(backup, root, "hostd.db"))
			return errors.Join(err, os.WriteFile(filepath.Join(root, "hostd.db"), text, 0o600))
		}, "hostd.db was put back"},
		// As where cyfr-hostd was started once more before the restore.
		"its database is another by now": {func(t *testing.T, root, _ string) error {
			if err := goes("hostd.db", "hostd.db-wal", "hostd.db-shm", "homes")(t, root, ""); err != nil {
				return err
			}
			d := must(t, root)
			d.ends(d.terminate)
			return nil
		}, "hostd.db does not say whose it is"},
	} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			root := spaced(t)
			d := must(t, root)
			id, _ := creates(t, root, "home.example")
			if _, status := d.ask("home.example"); status != http.StatusOK {
				t.Fatalf("it answers %d", status)
			}
			const other = "ponmlkjihgfedcba"
			own, others := programsKept(t, root, id), programsKept(t, root, other)
			does(t, root, "node", "rebind", other, trusts(t, root))
			d.ends(d.terminate)
			if parts := paths(t, root, "node", "parts"); !slices.Contains(parts, own) || slices.Contains(parts, others) {
				t.Errorf("a snapshot is of %q", parts)
			}
			backup := backsUp(t, root)

			d = must(t, root)
			if _, status := d.ask("home.example"); status != http.StatusOK {
				t.Fatalf("it answers %d", status)
			}
			since, _ := creates(t, root, "since.example")
			// What a program of each home made since the backup.
			later, theirs := filepath.Join(own, strings.Repeat("0a", 32), "later"), filepath.Join(others, "later")
			if err := errors.Join(os.WriteFile(later, nil, 0o600), os.WriteFile(theirs, nil, 0o600)); err != nil {
				t.Fatal(err)
			}
			d.kill()
			down(t, root)
			if err := one.damages(t, root, backup); err != nil {
				t.Fatal(err)
			}
			was := under(t, root)
			said, err := restores(t, root, backup)
			if one.asks != "" {
				if err == nil || !strings.Contains(said, one.asks) || !strings.Contains(said, own) || !strings.Contains(said, others) {
					t.Errorf("the steps ended with %v, and said %s", err, said)
				}
				if is := under(t, root); !maps.Equal(is, was) {
					t.Errorf("they changed what is here: %q, and not %q", slices.Sorted(maps.Keys(is)), slices.Sorted(maps.Keys(was)))
				}
				// An answer for one alone is none for the other.
				if said, err = restores(t, root, backup, "--ours", id); err == nil || strings.Contains(said, own) || !strings.Contains(said, others) || !maps.Equal(under(t, root), was) {
					t.Errorf("with one answer they ended with %v, and said %s", err, said)
				}
				said, err = restores(t, root, backup, "--ours", id, "--theirs", other)
			}
			if err != nil || !strings.Contains(said, others+" is for a home that another node has") {
				t.Fatalf("the steps ended with %v, and said %s", err, said)
			}
			for path, there := range map[string]bool{own: true, later: false, theirs: true, filepath.Join(root, "homes", id, "home"): true, filepath.Join(root, "homes", since, "home"): false} {
				if _, err := os.Lstat(path); (err == nil) != there {
					t.Errorf("once it is restored: %s: %v", path, err)
				}
			}
			d = must(t, root)
			if _, status := d.ask("home.example"); status != http.StatusServiceUnavailable {
				t.Errorf("it answers %d, and its restore was not declared", status)
			}
			if _, status := d.ask("since.example"); status != http.StatusMisdirectedRequest {
				t.Errorf("one that is not in the snapshot answers %d", status)
			}
			if out := does(t, root, "node", "unbar"); !strings.Contains(out, "CYFR_RESTORE_DECLARED=1\n") {
				t.Errorf("it printed %q", out)
			}
			_, status := d.ask("home.example")
			if status != http.StatusOK {
				t.Errorf("once it is declared it answers %d", status)
			}
			if _, err := os.Lstat(theirs); err != nil {
				t.Errorf("what another node's programs keep: %v", err)
			}
			if log := d.ends(d.terminate); status != http.StatusOK {
				t.Logf("it wrote down\n%s", log)
			}
		})
	}
}

// A home went from this node to another since the backup, and its programs run here again, by the
// other's word. Whatever is left here of the home, what they keep is the other node's: no restore
// deletes it, and none puts what the home had here before over it.
func TestWhatAHomeKeepsHereThatWentToAnotherNodeOutlivesARestore(t *testing.T) {
	machine(t)
	bucket, first, second := replicatest.New(t), spaced(t), daemons(t)
	args, _ := keeps(t, first, bucket)
	others, _ := keeps(t, second, bucket)
	with := append(args, "--locus", "10.0.0.2", "--kvm-host", "kvm-1.example", "--kvm-listen")
	a := must(t, first, append(with, "127.0.0.1:0")...)
	if err := os.WriteFile(filepath.Join(first, "locus/public/locus.json"), []byte(whom), 0o444); err != nil {
		t.Fatal(err)
	}
	at := a.kvm
	b := must(t, second, append(others, "--place")...)
	home, _ := creates(t, first, "home.example")
	does(t, first, "home", "replicate", home)
	kept := programsKept(t, first, home)
	a.ends(a.terminate)
	backup := backsUp(t, first)

	a = must(t, first, append(with, at)...)
	to := knows(t, first, second)
	knows(t, second, first)
	idA, keyA := identityOf(t, first)
	does(t, second, "node", "trust", idA, keyA, "--at", at)
	id := transfers(t, first, "home.example", to, "--without-programs")
	comes(t, first, id, "done")
	comes(t, second, id, "done")
	if _, err := os.Lstat(kept); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("what its programs kept here as it went: %v", err)
	}
	eventually(t, "it is placed here by the node that has it", func() bool { return b.places("home.example", asksPlace)["is"] == "placed" })
	a.ends(a.terminate)

	// The programs have yet to keep anything here: what the home's had before is not put back.
	unbars := func() {
		t.Helper()
		a := must(t, first, append(with, at)...)
		if out, said, exit := types(t, first, "node", "unbar"); exit != operator.Done || !strings.Contains(out+said, home) {
			t.Errorf("the restore is declared with %d: %q, %s", exit, out, said)
		}
		a.ends(a.terminate)
	}
	nothing := func(when string) {
		t.Helper()
		if _, err := os.Lstat(kept); !errors.Is(err, fs.ErrNotExist) {
			t.Errorf("%s what its programs kept here once is back: %v", when, err)
		}
	}
	record := map[string][]byte{filepath.Join(first, "hostd.db"): nil, filepath.Join(first, "hostd.run"): nil}
	for path := range record {
		text, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		record[path] = text
	}
	if said, err := restores(t, first, backup, "--ours", home); err == nil || !strings.Contains(said, "another node's by hostd.db") {
		t.Errorf("against hostd.db the steps ended with %v, and said %s", err, said)
	}
	if said, err := restores(t, first, backup); err != nil || !strings.Contains(said, kept+" is for a home that another node has") {
		t.Fatalf("the steps ended with %v, and said %s", err, said)
	}
	nothing("once it is restored")
	unbars()
	nothing("once it is declared")
	if err := os.Remove(filepath.Join(first, "hostd.db")); err != nil {
		t.Fatal(err)
	}
	if said, err := restores(t, first, backup); err == nil || !strings.Contains(said, home+"  "+kept) {
		t.Errorf("of a home that the backup alone has the steps ended with %v, and said %s", err, said)
	}
	if said, err := restores(t, first, backup, "--theirs", home); err != nil {
		t.Fatalf("the steps ended with %v, and said %s", err, said)
	}
	nothing("once its operator said whose it is")
	for path, text := range record {
		if err := os.WriteFile(path, text, 0o600); err != nil {
			t.Fatal(err)
		}
	}

	note := filepath.Join(kept, strings.Repeat("0b", 32), "since")
	left := filepath.Join(first, "homes", home, "home")
	if err := errors.Join(os.MkdirAll(filepath.Dir(note), 0o700), os.WriteFile(note, []byte("the other node's"), 0o600),
		os.MkdirAll(left, 0o700), os.WriteFile(filepath.Join(left, "home.db"), []byte("left behind"), 0o600)); err != nil {
		t.Fatal(err)
	}
	was := under(t, kept)
	is := func(when string) {
		t.Helper()
		if is := under(t, kept); !maps.Equal(is, was) {
			t.Errorf("%s the home's programs keep %q, and not %q", when, is, was)
		}
	}
	// hostd.db says whose the home is, and once that is the backup's its operator does.
	for _, whose := range [][]string{nil, {"--theirs", home}} {
		if said, err := restores(t, first, backup, whose...); err != nil || !strings.Contains(said, kept+" is for a home that another node has") {
			t.Fatalf("by %q the steps ended with %v, and said %s", whose, err, said)
		}
		is("once it is restored")
		if said, err := restores(t, first, backup); err == nil || !strings.Contains(said, kept) {
			t.Errorf("once more they ended with %v, and said %s", err, said)
		}
	}
	unbars()
	is("once it is declared")
	if _, status := b.ask("home.example"); status != http.StatusOK {
		t.Errorf("the node that has the home answers %d", status)
	}
	b.ends(b.terminate)
}

// What is not for the operator to answer is not answered so: hostd.db has the last word where it
// has one, and no home is both.
func TestWhoseAHomeIsIsNotSaidAgainstHostdDB(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	d := must(t, root)
	id, _ := creates(t, root, "home.example")
	const other = "ponmlkjihgfedcba"
	own, others := programsKept(t, root, id), programsKept(t, root, other)
	does(t, root, "node", "rebind", other, trusts(t, root))
	d.ends(d.terminate)
	parts := []string{"node", "parts", "--on-disk"}
	refuses(t, root, "this node's own by hostd.db", append(parts, "--theirs", id)...)
	refuses(t, root, "another node's by hostd.db", append(parts, "--ours", other)...)
	if out := does(t, root, append(parts, "--ours", id, "--theirs", other, "--null")...); !strings.Contains(out, own+"\x00") || strings.Contains(out, others) {
		t.Errorf("what goes is %q", out)
	}
	// What stays is asked where the backup is, and nowhere else.
	refuses(t, root, "is no folder with a backup of "+root, append(parts, "--stays")...)
	for folder, want := range map[string]bool{backsUp(t, root): true, "/": false} {
		for _, as := range []string{"--null", "--json"} {
			asks := hostd(t, append(parts, "--root", root, "--stays", as)...)
			asks.Dir = folder
			out, err := asks.Output()
			if (err == nil) != want || strings.Contains(string(out), others) != want || strings.Contains(string(out), own) {
				t.Errorf("in %s what stays is %q, %v", folder, out, err)
			}
		}
	}
	for _, typed := range [][]string{{"node", "parts", "--stays"}, {"node", "parts", "--ours", id}, append(parts, "--ours", "home.example"), append(parts, "--ours", id, "--theirs", id)} {
		if _, said, exit := types(t, root, typed...); exit != operator.Misused {
			t.Errorf("%q ended with %d: %s", typed, exit, said)
		}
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

// Whoever finds out that hostd.db was put back says so once, and what is held. Whom this node
// trusted then it trusts again only as its operator says: also on a machine that has no home,
// which runs virtual machines for others.
func TestARestoreIsSaidAndHoldsWhomTheNodeTrusts(t *testing.T) {
	t.Parallel()
	// Each has served once, and says who it is.
	served := func() string {
		root := daemons(t)
		d := must(t, root)
		d.ends(d.terminate)
		return root
	}
	other, third := served(), served()
	for what, serves := range map[string]bool{"a cyfr-hostd that serves": true, "a command": false} {
		root := daemons(t)
		database := filepath.Join(root, "hostd.db")
		d := must(t, root)
		stays := knows(t, root, other)
		goes := knows(t, root, third)
		d.ends(d.terminate)
		backup, err := os.ReadFile(database)
		if err != nil {
			t.Fatal(err)
		}
		does(t, root, "node", "untrust", goes)
		if err := os.WriteFile(database, backup, 0o600); err != nil {
			t.Fatal(err)
		}
		const says = "hostd.db was put back, or hostd.run beside it is lost: 0 homes and the trust in 2 other nodes are held"
		if serves {
			d = must(t, root)
		} else if _, said, _ := types(t, root, "home", "list"); !strings.Contains(said, says) {
			t.Errorf("%s says %s", what, said)
		}
		out, said, _ := types(t, root, "node", "list")
		if strings.Count(out, " held ") != 2 || strings.Contains(said, says) {
			t.Errorf("%s: it trusts\n%s and says %s", what, out, said)
		}
		refuses(t, root, "a restore is under way", "home", "create", "--address", "https://new.example")
		does(t, root, "node", "untrust", goes)
		if out, said, exit := types(t, root, "node", "unbar"); exit != operator.Done || out != "CYFR_RESTORE_DECLARED=0\n" || !strings.Contains(said, "trusted again, as when the backup was made: "+stays+".") {
			t.Errorf("%s: it ended with %d, printed %q, and said %s", what, exit, out, said)
		}
		if out := does(t, root, "node", "list"); strings.Contains(out, goes) || !strings.Contains(out, stays) || strings.Contains(out, " held ") {
			t.Errorf("%s: it trusts\n%s", what, out)
		}
		creates(t, root, "new.example")
		if serves {
			if log := d.ends(d.terminate); strings.Count(log, says) != 1 {
				t.Errorf("it wrote down\n%s", log)
			}
		}
	}
}

// undeclared has `node unbar` not declare the restore of a home, or of every home where none is
// named: since it is another node's by its claim, which is said, or since its files are lost.
func undeclared(t *testing.T, root, home string, others bool) {
	t.Helper()
	args := []string{"node", "unbar"}
	if home != "" {
		args = append(args, home)
	}
	out, said, exit := types(t, root, args...)
	if others && (exit != operator.Done || out != "CYFR_RESTORE_DECLARED=0\n" || !strings.Contains(said, "no restore of it is declared: the home's claim names the node")) || !others && exit == operator.Done {
		t.Errorf("it ended with %d, printed %q, and said %s", exit, out, said)
	}
}

// askedBy is the transfer of the home by which the node that has it by its claim is asked whether
// it does.
func askedBy(t *testing.T, root, home string) (id string) {
	t.Helper()
	eventually(t, "the other node is asked", func() bool {
		var all []struct{ ID, Home, State string }
		if err := json.Unmarshal([]byte(does(t, root, "transfer", "list", "--json")), &all); err != nil {
			t.Fatal(err)
		}
		for _, one := range all {
			if one.Home == home && one.State == "claimed" {
				id = one.ID
			}
		}
		return id != ""
	})
	return id
}

// The machine had a home that another node stands by for, and the home's files are lost. Its
// restore is not to be declared, and it is not removed while that node stands by: that ends
// while the restore is under way, whoever has the home by then, and the restore ends after it.
func TestALostHomeThatANodeStandsByForHoldsUpNoRestore(t *testing.T) {
	t.Parallel()
	for what, taken := range map[string]bool{"it is this node's still": false, "the other node took it over": true} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
			args, _ := keeps(t, first, bucket)
			others, _ := keeps(t, second, bucket)
			a, b := must(t, first, args...), must(t, second, others...)
			home, _ := creates(t, first, "home.example")
			does(t, first, "home", "replicate", home)
			to := knows(t, first, second)
			knows(t, second, first)
			does(t, first, "standby", "set", home, "--to", to)
			current(t, first, second)
			a.ends(a.terminate)
			ended := time.Now()
			database := filepath.Join(first, "hostd.db")
			backup, err := os.ReadFile(database)
			if err != nil {
				t.Fatal(err)
			}
			rows(t, first) // It is opened since.
			if taken {
				takesOver(t, second, home, ended)
			}
			if err := errors.Join(os.WriteFile(database, backup, 0o600), os.RemoveAll(filepath.Join(first, "homes", home))); err != nil {
				t.Fatal(err)
			}
			a = must(t, first, args...)
			undeclared(t, first, home, taken)
			refuses(t, first, "standby clear", "home", "remove", home, "--yes")
			refuses(t, first, "a restore was under way", "standby", "set", home, "--to", to)
			began := time.Now()
			_, said, exit := types(t, first, "standby", "clear", home)
			if exit != operator.Done {
				t.Fatalf("it ended with %d, and said %s", exit, said)
			}
			// No other node is trusted before the restore is over. What is at that one is not heard of,
			// and is waited for by nobody: the list, which says nothing of it, is not named for it.
			if !taken && (!strings.Contains(said, "the node "+to+" is not trusted here, and nothing more is heard here of its copy") || !strings.Contains(said, "It goes by itself once that machine is back")) ||
				strings.Contains(said, "says so here") || strings.Contains(said, "node untrust") {
				t.Errorf("it said %s", said)
			}
			if took := time.Since(began); took > 10*time.Second {
				t.Errorf("it took %s", took)
			}
			if is := standsBy(t, first).State; is != map[bool]string{false: "cleared", true: "taken"}[taken] {
				t.Errorf("it is %s", is)
			}
			does(t, first, "home", "remove", home, "--yes")
			claim := claimOf(t, bucket, home)
			if taken && (claim == nil || claim.Owner != to || claim.Retired) || !taken && claim != nil {
				t.Errorf("its claim is %+v", claim)
			}
			refuses(t, first, "a restore is under way", "home", "create", "--address", "https://new.example")
			does(t, first, "node", "unbar")
			creates(t, first, "new.example")
			if taken {
				if _, status := b.ask("home.example"); status != http.StatusOK {
					t.Errorf("it answers %d where it is by now", status)
				}
			} else {
				// It has what may be the last that opens the home, until this one says that the home was
				// removed by its operator's word, which it does once it hears others again.
				a.ends(a.terminate)
				a = must(t, first, args...)
				eventually(t, "the other node hears of it", func() bool { return standsBy(t, second).State == "cleared" })
			}
			a.ends(a.terminate)
			b.ends(b.terminate)
		})
	}
}

// The same of a home that was on its way as the backup was made, and whose files are lost. It
// stays, and is held as before, or it is the other node's since and is waited for no more. The
// operator had stopped trusting that node, or not: where they say so again it stays out, and
// what is left of the transfer here ends all the same, by the home's claim.
func TestALostHomeThatWasOnItsWayHoldsUpNoRestore(t *testing.T) {
	t.Parallel()
	for what, one := range map[string]struct{ handed, out bool }{
		"it is this node's still":                                   {false, false},
		"it went to the other node":                                 {true, false},
		"it went to the other node, which is trusted no more":       {true, true},
		"it is this node's still, and the other is trusted no more": {false, true},
	} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
			args, _ := keeps(t, first, bucket)
			others, _ := keeps(t, second, bucket)
			a, b := must(t, first, args...), must(t, second, others...)
			home, _ := creates(t, first, "home.example")
			does(t, first, "home", "replicate", home)
			to := knows(t, first, second)
			knows(t, second, first)
			bucket.Breaks(func(r *http.Request) int {
				if r.Method == http.MethodPut && strings.HasSuffix(r.URL.Path, "/bundle") {
					return http.StatusServiceUnavailable
				}
				return 0
			})
			id := transfers(t, first, home, to)
			comes(t, first, id, "draining")
			a.ends(a.terminate)
			database := filepath.Join(first, "hostd.db")
			backup, err := os.ReadFile(database)
			if err != nil {
				t.Fatal(err)
			}
			rows(t, first)
			kept := ""
			if one.handed {
				bucket.Breaks(nil)
				a = must(t, first, args...)
				comes(t, first, id, "done")
				if one.out {
					does(t, first, "node", "untrust", to)
				}
				a.ends(a.terminate)
				// The node that has it has had it be placed here since.
				kept = programsKept(t, first, home)
			}
			if err := errors.Join(os.WriteFile(database, backup, 0o600), os.RemoveAll(filepath.Join(first, "homes", home))); err != nil {
				t.Fatal(err)
			}
			a = must(t, first, args...)
			undeclared(t, first, home, one.handed)
			if one.out {
				does(t, first, "node", "untrust", to)
			}
			if one.handed {
				for range 2 { // Nobody is heard before that.
					refuses(t, first, "No restore waits for it any more", "transfer", "abandon", id)
				}
			} else {
				does(t, first, "transfer", "abandon", id)
				if row := stateOf(t, first, home); row != "barred" {
					t.Errorf("it is %s", row)
				}
				does(t, first, "home", "remove", home, "--yes")
			}
			// One that is on its way still is said not to be declared. Nobody is trusted again
			// whom the operator has taken out.
			if !one.out || one.handed {
				_, said, exit := types(t, first, "node", "unbar")
				if one.out && exit != operator.NotDone || !one.out && exit != operator.Done ||
					strings.Contains(said, "not declared: "+home) != one.handed || strings.Contains(said, "trusted again") == one.out {
					t.Errorf("it ended with %d, and said %s", exit, said)
				}
			}
			if list := does(t, first, "node", "list"); strings.Contains(list, to) == one.out {
				t.Errorf("it trusts\n%s", list)
			}
			creates(t, first, "new.example")
			// Started again it goes on with what there is to do with other nodes.
			a.ends(a.terminate)
			a = must(t, first, args...)
			if one.handed {
				if one.out {
					// Whether that node has it is never heard, so it is this one's operator's to end.
					if out := does(t, first, "transfer", "abandon", askedBy(t, first, home)); !strings.Contains(out, "is not this node's by its claim") {
						t.Errorf("it printed %q", out)
					}
					does(t, first, "home", "remove", home, "--yes")
				}
				eventually(t, "nothing of it is here", func() bool { return stateOf(t, first, home) == "" })
				if _, err := os.Lstat(kept); err != nil {
					t.Errorf("what the node that has it keeps here: %v", err)
				}
				if claim := claimOf(t, bucket, home); claim == nil || claim.Owner != to || claim.Retired {
					t.Errorf("its claim is %+v", claim)
				}
				if _, status := b.ask("home.example"); status != http.StatusOK {
					t.Errorf("it answers %d where it is by now", status)
				}
			}
			if list := does(t, first, "node", "list"); strings.Contains(list, to) == one.out {
				t.Errorf("once it is started again it trusts\n%s", list)
			}
			a.ends(a.terminate)
			b.ends(b.terminate)
		})
	}
}

// copied is a backup of the machine at the root as README has one made, and puts has the machine
// be as that was, as README has one put back.
func copied(t *testing.T, root string) (puts func()) {
	t.Helper()
	snapshot := t.TempDir()
	runs := func(name string, args ...string) {
		t.Helper()
		if out, err := exec.Command(name, args...).CombinedOutput(); err != nil {
			t.Fatalf("%v: %s", err, out)
		}
	}
	runs("cp", append([]string{"-a", "--parents", "-t", snapshot}, paths(t, root, "node", "parts")...)...)
	return func() {
		t.Helper()
		for _, path := range paths(t, root, "node", "parts", "--on-disk") {
			if err := os.RemoveAll(path); err != nil {
				t.Fatal(err)
			}
		}
		runs("cp", "-a", filepath.Join(snapshot, root)+"/.", root)
	}
}

// All of a machine is put back that a home was leaving as the backup was made, and that home is
// the other node's since. README's steps are done as for any restore, and whether or not that
// node is trusted again the home is let go of once cyfr-hostd is started anew: its name is free,
// and nothing of it opens here.
func TestAHomeThatLeftSinceTheBackupIsLetGoOfByTheUsualSteps(t *testing.T) {
	t.Parallel()
	for what, out := range map[string]bool{"the other node is trusted again": false, "it is trusted no more": true} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
			args, _ := keeps(t, first, bucket)
			others, _ := keeps(t, second, bucket)
			a, b := must(t, first, args...), must(t, second, others...)
			home, _ := creates(t, first, "home.example")
			does(t, first, "home", "replicate", home)
			to := knows(t, first, second)
			knows(t, second, first)
			bucket.Breaks(func(r *http.Request) int {
				if r.Method == http.MethodPut && strings.HasSuffix(r.URL.Path, "/bundle") {
					return http.StatusServiceUnavailable
				}
				return 0
			})
			id := transfers(t, first, home, to)
			comes(t, first, id, "draining")
			a.ends(a.terminate)
			puts := copied(t, first)
			bucket.Breaks(nil)
			a = must(t, first, args...)
			comes(t, first, id, "done")
			if out {
				does(t, first, "node", "untrust", to)
			}
			a.ends(a.terminate)
			puts()
			a = must(t, first, args...)
			if out {
				does(t, first, "node", "untrust", to)
			}
			undeclared(t, first, "", true)
			if _, status := a.ask("home.example"); status == http.StatusOK {
				t.Error("it opens where it was")
			}
			a.ends(a.terminate)
			a = must(t, first, args...)
			if out {
				// It waits for the word of a node that is not heard, and its operator ends that.
				if out := does(t, first, "transfer", "abandon", askedBy(t, first, home)); !strings.Contains(out, "is not this node's by its claim") {
					t.Errorf("it printed %q", out)
				}
				does(t, first, "home", "remove", home, "--yes")
			}
			eventually(t, "nothing of it is here", func() bool { return stateOf(t, first, home) == "" })
			creates(t, first, "home.example")
			if !out {
				does(t, first, "node", "untrust", to)
			}
			if is, status := b.ask("home.example"); status != http.StatusOK || is.Home != home {
				t.Errorf("it answers %d as %+v where it is", status, is)
			}
			a.ends(a.terminate)
			b.ends(b.terminate)
		})
	}
}

// All of a machine is put back that a home was to come to as the backup was made. Both nodes gave
// that up since, and all that they said is gone. README's steps are done as for any restore, and
// whether or not the other node is trusted again the home does not come: its name is free, and it
// is where it was.
func TestAHomeThatWasToComeAsTheBackupWasMadeIsLetGoOf(t *testing.T) {
	t.Parallel()
	for what, out := range map[string]bool{"the other node is trusted again": false, "it is trusted no more": true} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
			args, _ := keeps(t, first, bucket)
			others, _ := keeps(t, second, bucket)
			a, b := must(t, first, args...), must(t, second, others...)
			home, _ := creates(t, first, "home.example")
			does(t, first, "home", "replicate", home)
			to := knows(t, first, second)
			from := knows(t, second, first)
			bucket.Breaks(func(r *http.Request) int {
				if r.Method == http.MethodPut && strings.HasSuffix(r.URL.Path, "/bundle") {
					return http.StatusServiceUnavailable
				}
				return 0
			})
			id := transfers(t, first, home, to)
			comes(t, first, id, "draining")
			comes(t, second, id, "preparing")
			b.ends(b.terminate)
			puts := copied(t, second)
			does(t, first, "transfer", "abandon", id)
			bucket.Breaks(nil)
			b = must(t, second, others...)
			comes(t, second, id, "abandoned")
			b.ends(b.terminate)
			puts()
			b = must(t, second, others...)
			if out {
				does(t, second, "node", "untrust", from)
			} else if _, said, exit := types(t, second, "node", "unbar"); exit != operator.Done {
				t.Errorf("it ended with %d: %s", exit, said)
			}
			b.ends(b.terminate)
			b = must(t, second, others...)
			if out {
				// The one that has it is not heard, so what was made here is its operator's to end.
				does(t, second, "transfer", "abandon", id)
			}
			comes(t, second, id, "abandoned")
			if is := stateOf(t, second, home); is != "" {
				t.Errorf("it is %s here still", is)
			}
			creates(t, second, "home.example")
			if !out {
				does(t, second, "node", "untrust", from)
			}
			if is, _ := state(t, first, id); is != "abandoned" {
				t.Errorf("where the home is the transfer is %s", is)
			}
			if is, status := a.ask("home.example"); status != http.StatusOK || is.Home != home {
				t.Errorf("it answers %d as %+v where it is", status, is)
			}
			a.ends(a.terminate)
			b.ends(b.terminate)
		})
	}
}

// A machine is put back to before a home was sent to it, which was handed over meanwhile. It says
// that it has nothing of it, and the one that sent it, which was never put back, has it stay: by
// itself where the home was not open there yet, and else by its operator's word.
func TestAHomeIsHadBackFromAMachineThatLostIt(t *testing.T) {
	t.Parallel()
	for what, opened := range map[string]bool{"it was handed over": false, "it was open there": true} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
			args, _ := keeps(t, first, bucket)
			others, _ := keeps(t, second, bucket)
			a, b := must(t, first, args...), must(t, second, others...)
			home, _ := creates(t, first, "home.example")
			does(t, first, "home", "replicate", home)
			to := knows(t, first, second)
			knows(t, second, first)
			b.ends(b.terminate)
			puts := copied(t, second)
			b = must(t, second, others...)
			kind := map[bool]string{false: "/handed_off", true: "/claimed"}[opened]
			bucket.Breaks(func(r *http.Request) int {
				if r.Method == http.MethodPut && strings.HasSuffix(r.URL.Path, kind) {
					return http.StatusServiceUnavailable
				}
				return 0
			})
			id := transfers(t, first, home, to)
			comes(t, first, id, "handed_off")
			if opened {
				eventually(t, "it is open there", func() bool { _, status := b.ask("home.example"); return status == http.StatusOK })
			}
			b.ends(b.terminate)
			puts()
			b = must(t, second, others...)
			does(t, second, "node", "unbar")
			b.ends(b.terminate)
			bucket.Breaks(nil)
			b = must(t, second, others...)
			if opened {
				eventually(t, "it says what to do", func() bool { _, why := state(t, first, id); return strings.Contains(why, "transfer abandon "+id) })
				if out := does(t, first, "transfer", "abandon", id); !strings.Contains(out, "stays here") {
					t.Errorf("it printed %q", out)
				}
			}
			comes(t, first, id, "abandoned")
			if is, status := a.ask("home.example"); status != http.StatusOK || is.Home != home {
				t.Errorf("it answers %d as %+v where it is", status, is)
			}
			if claim := claimOf(t, bucket, home); claim == nil || claim.Owner == to || claim.OfferedTo != "" {
				t.Errorf("its claim is %+v", claim)
			}
			creates(t, second, "home.example")
			a.ends(a.terminate)
			b.ends(b.terminate)
		})
	}
}

// A machine took a home over from another that was down, and is put back to before it stood by for
// it: nothing of the home is there. It says so, and the first, which was never put back and has all
// that opens the home, has it back by its operator's word.
func TestAHomeIsHadBackFromAMachineThatTookItOverAndLostIt(t *testing.T) {
	t.Parallel()
	bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
	args, _ := keeps(t, first, bucket)
	others, _ := keeps(t, second, bucket)
	a, b := must(t, first, args...), must(t, second, others...)
	home, _ := creates(t, first, "home.example")
	does(t, first, "home", "replicate", home)
	to := knows(t, first, second)
	knows(t, second, first)
	b.ends(b.terminate)
	puts := copied(t, second)
	b = must(t, second, others...)
	does(t, first, "standby", "set", home, "--to", to)
	current(t, first, second)
	a.ends(a.terminate)
	takesOver(t, second, home, time.Now())
	b.ends(b.terminate)
	puts()
	b = must(t, second, others...)
	does(t, second, "node", "unbar")
	b.ends(b.terminate)
	b = must(t, second, others...)
	a = must(t, first, args...)
	id := askedBy(t, first, home)
	eventually(t, "it says what to do", func() bool { _, why := state(t, first, id); return strings.Contains(why, "transfer abandon "+id) })
	if out := does(t, first, "transfer", "abandon", id); !strings.Contains(out, "stays here") {
		t.Errorf("it printed %q", out)
	}
	if is, status := a.ask("home.example"); status != http.StatusOK || is.Home != home {
		t.Errorf("it answers %d as %+v where it is", status, is)
	}
	if claim := claimOf(t, bucket, home); claim == nil || claim.Owner == to || claim.OfferedTo != "" {
		t.Errorf("its claim is %+v", claim)
	}
	if _, status := b.ask("home.example"); status == http.StatusOK {
		t.Error("it is open there too")
	}
	a.ends(a.terminate)
	b.ends(b.terminate)
}

// A machine took a home over from another that was down, and is gone for good then. The first has
// all that opens the home, and nobody to ask. Its operator has it asked for, is told what their
// word means, and has the home back once its claim has stood still for as long as a takeover waits.
// Where the other machine comes back all the same, the home stays shut there.
func TestAHomeIsHadBackFromAMachineThatIsGoneForGood(t *testing.T) {
	t.Parallel()
	bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
	args, _ := keeps(t, first, bucket)
	others, _ := keeps(t, second, bucket)
	a, b := must(t, first, args...), must(t, second, others...)
	home, _ := creates(t, first, "home.example")
	does(t, first, "home", "replicate", home)
	to := knows(t, first, second)
	knows(t, second, first)
	does(t, first, "standby", "set", home, "--to", to)
	current(t, first, second)
	a.ends(a.terminate)
	takesOver(t, second, home, time.Now())
	b.kill()
	a = must(t, first, args...)
	eventually(t, "it is known to be gone from here", func() bool { return standsBy(t, first).State == "taken" })
	undeclared(t, first, home, true)
	id, began := askedBy(t, first, home), time.Now()
	if _, why := state(t, first, id); !strings.Contains(why, "it waits for the node "+to) || !strings.Contains(why, "gone for good") || !strings.Contains(why, "must not come back with this home") {
		t.Errorf("it says %q", why)
	}
	refuses(t, first, "from the node "+to+", which has it by its claim and has not said whether it is there", "transfer", "abandon", id)
	out := does(t, first, "transfer", "abandon", id, "--yes")
	if took := time.Since(began); took < 18*time.Second || !strings.Contains(out, "is open here again") || !strings.Contains(out, "must not come back with this home") {
		t.Errorf("after %s it printed %q", took, out)
	}
	if is, status := a.ask("home.example"); status != http.StatusOK || is.Home != home {
		t.Errorf("it answers %d as %+v", status, is)
	}
	b = must(t, second, others...)
	if _, status := b.ask("home.example"); status == http.StatusOK {
		t.Error("it is open on the one that came back")
	}
	if is, status := a.ask("home.example"); status != http.StatusOK || is.Home != home {
		t.Errorf("once that is back it answers %d as %+v", status, is)
	}
	if claim := claimOf(t, bucket, home); claim == nil || claim.Owner == to || claim.OfferedTo != "" {
		t.Errorf("its claim is %+v", claim)
	}
	a.ends(a.terminate)
	b.ends(b.terminate)
}

// A home went to another machine while this one was off, and that one's operator trusts this one no
// more: nobody answers what this one asks. Its operator is told what may be so, and nothing that they
// type deletes what is here, which may be the last of the home, or takes the home from there. Once the
// other machine trusts this one again it says that it has the home, and what is here goes.
func TestWhatAMachineHasOfAHomeThatWentStaysUntilTheOtherSaysSo(t *testing.T) {
	t.Parallel()
	bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
	args, _ := keeps(t, first, bucket)
	others, _ := keeps(t, second, bucket)
	a, b := must(t, first, args...), must(t, second, others...)
	home, _ := creates(t, first, "home.example")
	does(t, first, "home", "replicate", home)
	to := knows(t, first, second)
	from := knows(t, second, first)
	bucket.Breaks(func(r *http.Request) int {
		if r.Method == http.MethodPut && strings.HasSuffix(r.URL.Path, "/claimed") {
			return http.StatusServiceUnavailable
		}
		return 0
	})
	id := transfers(t, first, home, to)
	comes(t, first, id, "handed_off")
	comes(t, second, id, "claimed")
	a.ends(a.terminate)
	bucket.Breaks(nil)
	comes(t, second, id, "done")
	does(t, second, "node", "untrust", from)
	a = must(t, first, args...)
	eventually(t, "it says what may be so", func() bool {
		_, why := state(t, first, id)
		return strings.Contains(why, "may not trust this one") && strings.Contains(why, "`cyfr-hostd node trust` there")
	})
	does(t, second, "home", "close", home)
	// To end the transfer would take the home, which is said once its claim has stood still.
	refuses(t, first, "Nothing is done: --yes says that it is meant", "transfer", "abandon", id)
	t.Run("at a terminal", func(t *testing.T) {
		const asks = "Type the home's hostname if this is meant: "
		_, said, exit := typesAt(t, first, asks, "other.example\n", "transfer", "abandon", id)
		if exit != operator.NotDone || !strings.Contains(said, "from the node "+to) || !strings.Contains(said, "`cyfr-hostd node trust` there") || !strings.HasSuffix(said, "is not the hostname of the home "+home+", and nothing is done\n") {
			t.Errorf("it ended with %d: %s", exit, said)
		}
		if claim := claimOf(t, bucket, home); claim == nil || claim.Owner != to || claim.OfferedTo != "" {
			t.Errorf("its claim is %+v", claim)
		}
	})
	refuses(t, first, "nothing is deleted: the node "+to+" has the home by its claim, and has not said that it is there", "home", "remove", home, "--yes")
	knows(t, second, first)
	eventually(t, "what was here is gone", func() bool { return !strings.Contains(does(t, first, "home", "list"), home) })
	comes(t, first, id, "done")
	does(t, first, "node", "untrust", to)
	if out := does(t, first, "home", "list"); strings.Contains(out, home) {
		t.Errorf("it lists %q", out)
	}
	if is, status := b.ask("home.example"); status != http.StatusOK || is.Home != home {
		t.Errorf("it answers %d as %+v", status, is)
	}
	if claim := claimOf(t, bucket, home); claim == nil || claim.Owner != to || claim.Retired {
		t.Errorf("its claim is %+v", claim)
	}
	a.ends(a.terminate)
	b.ends(b.terminate)
}

// As the backup was made a node stood by for a home, or was about to be handed one. The operator
// trusts it no more since, and says so again while all is held. It gets neither: the home stays,
// the claim names that node no more, and nothing is offered to it.
func TestANodeThatIsTrustedNoMoreGetsNothingByARestore(t *testing.T) {
	t.Parallel()
	for what, goes := range map[string]bool{"it stood by": false, "it was about to be handed the home": true} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
			args, _ := keeps(t, first, bucket)
			others, _ := keeps(t, second, bucket)
			a, b := must(t, first, args...), must(t, second, others...)
			home, _ := creates(t, first, "home.example")
			does(t, first, "home", "replicate", home)
			to := knows(t, first, second)
			knows(t, second, first)
			id := ""
			if goes {
				bucket.Breaks(func(r *http.Request) int {
					body, _ := io.ReadAll(r.Body)
					r.Body = io.NopCloser(bytes.NewReader(body))
					if r.Method == http.MethodPut && bytes.Contains(body, []byte(`"offered_to"`)) {
						return http.StatusServiceUnavailable
					}
					return 0
				})
				id = transfers(t, first, home, to)
				comes(t, first, id, "shipped")
			} else {
				does(t, first, "standby", "set", home, "--to", to)
				current(t, first, second)
			}
			a.ends(a.terminate)
			database := filepath.Join(first, "hostd.db")
			backup, err := os.ReadFile(database)
			if err != nil {
				t.Fatal(err)
			}
			rows(t, first)
			bucket.Breaks(nil)
			if err := os.WriteFile(database, backup, 0o600); err != nil {
				t.Fatal(err)
			}
			a = must(t, first, args...)
			does(t, first, "node", "untrust", to)
			does(t, first, "node", "unbar")
			a.ends(a.terminate)
			a = must(t, first, args...)
			if goes {
				comes(t, first, id, "abandoned")
				if claim := claimOf(t, bucket, home); claim == nil || claim.Owner == to || claim.OfferedTo != "" {
					t.Errorf("its claim is %+v", claim)
				}
			} else {
				eventually(t, "it stands by no more", func() bool { return standsBy(t, first).State == "cleared" })
				if claim := claimOf(t, bucket, home); claim == nil || claim.Standby != "" {
					t.Errorf("its claim is %+v", claim)
				}
			}
			if _, status := a.ask("home.example"); status != http.StatusOK {
				t.Errorf("it answers %d", status)
			}
			a.ends(a.terminate)
			b.ends(b.terminate)
		})
	}
}

// stateOf is the state of a home as a cyfr-hostd that serves has it.
func stateOf(t *testing.T, root, home string) (state string) {
	t.Helper()
	var all []struct{ ID, State string }
	if err := json.Unmarshal([]byte(does(t, root, "home", "list", "--json")), &all); err != nil {
		t.Fatal(err)
	}
	for _, one := range all {
		if one.ID == home {
			state = one.State
		}
	}
	return state
}
