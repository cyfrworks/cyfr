// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/repotest"
	"gopkg.in/yaml.v3"
)

// copied is h's folder copied whole beside it, under the same name in another
// folder, as `cp -a` leaves it, and the one Docker as that folder reaches it.
func copied(t *testing.T, h *testHome) (dir string, docker *fakeDocker) {
	t.Helper()
	dir = filepath.Join(t.TempDir(), "home")
	if err := os.CopyFS(dir, os.DirFS(h.dir)); err != nil {
		t.Fatal(err)
	}
	os.RemoveAll(filepath.Join(dir, stateDir))
	return dir, h.fake.beside(dir, h.fake.st.Project)
}

// locks opens the engine of the folder dir on docker, takes its lock and the
// project, as a command does that changes the stack.
func locks(t *testing.T, dir string, docker *fakeDocker) (*Engine, error) {
	t.Helper()
	e, err := Open(dir, docker)
	if err != nil {
		t.Fatal(err)
	}
	e.clock = docker.clock
	unlock, err := e.Lock("test")
	if err == nil {
		t.Cleanup(unlock)
		err = e.Take(bg)
	}
	return e, err
}

// evidence is everything that says whose a stack is: what Docker is marked with,
// and .env and the record in each folder.
func evidence(t *testing.T, docker *fakeDocker, dirs ...string) string {
	t.Helper()
	said := fmt.Sprint(docker.st.Marks)
	for _, dir := range dirs {
		for _, name := range []string{".env", filepath.Join(stateDir, claimFile)} {
			data, err := os.ReadFile(filepath.Join(dir, name))
			said += fmt.Sprintf("\n%s: %q %v", filepath.Join(dir, name), data, errors.Is(err, fs.ErrNotExist))
		}
	}
	return said
}

// untouched fails unless docker was asked nothing but whose the project is, and
// marks it as of want.
func untouched(t *testing.T, docker *fakeDocker, want string) {
	t.Helper()
	if calls := docker.calls(); len(calls) != 0 {
		t.Errorf("docker ran %v", calls)
	}
	if got := docker.st.Marks[docker.st.Project]; !sameDir(got, want) {
		t.Errorf("the stack is marked as of %q, not %q", got, want)
	}
}

func sameDir(a, b string) bool {
	x, errX := os.Stat(a)
	y, errY := os.Stat(b)
	return errX == nil && errY == nil && os.SameFile(x, y)
}

// A folder copied beside its original has the original's name for Docker, and
// is refused before anything of the stack is asked or changed, whether the
// original runs, is stopped with nothing left but its mark, or has only
// containers that no mark is beside, as one a release without marks started.
// The refusal names the original and gives the copy a name of its own, with
// which it is a CYFR of its own; the original goes on as it was.
func TestACopyNeverTouchesTheOriginalsStack(t *testing.T) {
	for name, prepare := range map[string]func(h *testHome){
		"running": func(h *testHome) { h.fake.startStack(t, h.head()) },
		"stopped": func(h *testHome) {},
		"running, with no mark yet": func(h *testHome) {
			h.fake.startStack(t, h.head())
			clear(h.fake.st.Marks)
		},
	} {
		t.Run(name, func(t *testing.T) {
			h := newHome(t)
			prepare(h)
			h.unlock()
			dir, docker := copied(t, h)
			env := read(t, filepath.Join(dir, ".env"))
			_, err := locks(t, dir, docker)
			if err == nil {
				t.Fatal("the copy was given the original's stack")
			}
			for _, says := range []string{"is of the CYFR in " + h.dir, "Nothing was started or changed", "set CYFR_FOLDER to " + h.dir, "To make this folder, " + dir} {
				if !strings.Contains(err.Error(), says) {
					t.Errorf("the refusal does not say %q:\n%v", says, err)
				}
			}
			if name != "running, with no mark yet" {
				untouched(t, docker, h.dir)
			}
			if now := read(t, filepath.Join(dir, ".env")); now != env {
				t.Errorf("the refusal wrote .env:\n%s", now)
			}

			// The line the refusal gives makes it another CYFR.
			_, line, _ := strings.Cut(err.Error(), "put the line ")
			line, _, _ = strings.Cut(line, " ")
			own, ok := strings.CutPrefix(line, ProjectVar+"=")
			if !ok || !projectPattern.MatchString(own) || own == h.fake.st.Project {
				t.Fatalf("the refusal gives the line %q", line)
			}
			if err := EditEnvFile(filepath.Join(dir, ".env"), map[string]string{ProjectVar: own}, nil); err != nil {
				t.Fatal(err)
			}
			e, err := locks(t, dir, docker.beside(dir, own))
			if err != nil {
				t.Fatalf("the copy under a name of its own answered %v", err)
			}
			if rc, err := e.Stop(bg, "down", true); err != nil {
				t.Errorf("its stop answered %+v, %v", rc, err)
			}
			if e.Project() != own || !sameDir(docker.st.Marks[own], dir) {
				t.Errorf("the copy's project is %q, marked as of %q", e.Project(), docker.st.Marks[own])
			}
			if got := h.fake.runningServices(); name != "stopped" && !slices.Equal(got, baseStack) {
				t.Errorf("of the original there runs %v", got)
			}
			if _, err := locks(t, h.dir, h.fake); err != nil {
				t.Errorf("the original is refused: %v", err)
			}
		})
	}
}

// A folder that was moved keeps its stack: nothing is at its old path, or what
// is there by now is another CYFR's, or no stack's. The stack is marked as of
// the new path from then on, so a copy put back at the old one is refused.
func TestAMovedFolderKeepsItsStack(t *testing.T) {
	for name, after := range map[string]func(old string){
		"nothing at the old path": func(string) {},
		"another CYFR at the old path": func(old string) {
			os.Mkdir(old, 0o755)
			writeFile(t, filepath.Join(old, "docker-compose.yml"), []byte("services: {}\n"))
			writeFile(t, filepath.Join(old, ".env"), []byte(ProjectVar+"=cyfr-000000000001\n"))
		},
		"a folder with no stack at the old path": func(old string) { os.Mkdir(old, 0o755) },
	} {
		t.Run(name, func(t *testing.T) {
			h := newHome(t)
			h.fake.startStack(t, h.head())
			h.unlock()
			moved := filepath.Join(filepath.Dir(h.dir), "moved")
			if err := os.Rename(h.dir, moved); err != nil {
				t.Fatal(err)
			}
			after(h.dir)
			docker := h.fake.beside(moved, h.fake.st.Project)
			e, err := locks(t, moved, docker)
			if err != nil {
				t.Fatalf("the moved folder answered %v", err)
			}
			if e.Project() != h.fake.st.Project || !sameDir(docker.st.Marks[e.Project()], moved) {
				t.Errorf("its project is %q, marked as of %q", e.Project(), docker.st.Marks[e.Project()])
			}
			if _, err := e.Stop(bg, "down", true); err != nil || len(docker.runningServices()) != 0 {
				t.Errorf("its stop answered %v, with %v running", err, docker.runningServices())
			}
			// Windows copies no lock that is held.
			e.unlock()
			os.RemoveAll(h.dir)
			if err := os.CopyFS(h.dir, os.DirFS(moved)); err != nil {
				t.Fatal(err)
			}
			os.RemoveAll(filepath.Join(h.dir, stateDir))
			if _, err := locks(t, h.dir, h.fake); err == nil || !strings.Contains(err.Error(), "is of the CYFR in ") {
				t.Errorf("a copy at the old path answered %v", err)
			}
		})
	}
}

// A folder reached by a link, under whatever name, is the folder it links to.
func TestALinkToTheFolderIsTheFolder(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	h.unlock()
	link := filepath.Join(t.TempDir(), "another-name")
	if err := os.Symlink(h.dir, link); err != nil {
		t.Skip("this account makes no links: ", err)
	}
	for _, dir := range []string{link, h.dir} {
		e, err := Open(dir, h.fake.beside(dir, h.fake.st.Project))
		if err != nil {
			t.Fatal(err)
		}
		unlock, err := e.Lock("test")
		if err != nil {
			t.Fatalf("%s answered %v", dir, err)
		}
		if e.Project() != h.fake.st.Project {
			t.Errorf("by %s its project is %q", dir, e.Project())
		}
		unlock()
	}
	untouched(t, h.fake, h.dir)
}

// A folder in one that is reached by a link has one name, by which it is written
// down and compared, whichever way it was named to a command: before it is there,
// while it is, once it was moved and once it is gone. Its copy is another all the
// same.
func TestAFolderBehindALinkHasOneName(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	h.unlock()
	above, link := filepath.Dir(h.dir), filepath.Join(t.TempDir(), "link")
	if err := os.Symlink(above, link); err != nil {
		t.Skip("this account makes no links: ", err)
	}
	for _, below := range []string{"home", "gone", filepath.Join("gone", "home"), ""} {
		if got, want := placeOf(filepath.Join(link, below)), filepath.Join(above, below); got != want {
			t.Errorf("%q behind the link is known as %s, want %s", below, got, want)
		}
	}
	// takes has the folder dir take the stack, whose mark and record then name it
	// as want.
	takes := func(dir, want string) {
		t.Helper()
		e, err := locks(t, dir, h.fake.beside(dir, "home"))
		if err != nil {
			t.Fatalf("%s answered %v", dir, err)
		}
		e.unlock()
		var c claim
		if _, err := readJSON(filepath.Join(want, stateDir, claimFile), &c); err != nil || c.Folder != want || len(h.fake.st.Marks) != 1 || h.fake.st.Marks["home"] != want {
			t.Errorf("by %s its record names %s (%v), and the marks are %v, want %s", dir, c.Folder, err, h.fake.st.Marks, want)
		}
	}
	// Taken by the link, it is asked for by its own path, and the other way.
	clear(h.fake.st.Marks)
	os.RemoveAll(filepath.Join(h.dir, stateDir))
	takes(filepath.Join(link, "home"), h.dir)
	takes(h.dir, h.dir)

	dir, docker := copied(t, h)
	if _, err := locks(t, dir, docker); err == nil || !strings.Contains(err.Error(), "is of the CYFR in "+h.dir) {
		t.Errorf("the copy answered %v", err)
	}

	moved := filepath.Join(above, "moved")
	if err := os.Rename(h.dir, moved); err != nil {
		t.Fatal(err)
	}
	takes(filepath.Join(link, "moved"), moved)
	takes(moved, moved)

	// A stack whose folder is gone is of the path a command is given, by the link
	// too, and of no folder that somebody could be sent to.
	if err := os.RemoveAll(moved); err != nil {
		t.Fatal(err)
	}
	var held string
	for _, n := range fixedNetworks {
		held += fmt.Sprintf(`{"Labels":{%q:"home",%q:%q},"IPAM":{"Config":[{"Subnet":%q}]}}`, labelProject, labelNetwork, n[0], n[1]) + "\n"
	}
	var c struct {
		Networks networks `yaml:"networks"`
	}
	if err := yaml.Unmarshal(repotest.Stack(t), &c); err != nil {
		t.Fatal(err)
	}
	for _, dir := range []string{filepath.Join(link, "moved"), moved} {
		docker := h.fake.beside(dir, "")
		docker.hook = func(_ context.Context, c *fakeCall) *fakeAnswer {
			switch strings.Join(c.Args[:min(2, len(c.Args))], " ") {
			case "network ls":
				return &fakeAnswer{Stdout: "n0\nn1\n"}
			case "network inspect":
				return &fakeAnswer{Stdout: held}
			}
			return nil
		}
		e, err := Open(dir, docker)
		if err != nil {
			t.Fatal(err)
		}
		if err := e.CheckOwner(bg); err != nil {
			t.Fatal(err)
		}
		if said, err := e.heldBy(bg, c.Networks); err != nil || !strings.HasPrefix(said, "Docker still holds a CYFR that was in this folder, as home") {
			t.Errorf("at %s, with its folder gone, it says %q (%v)", dir, said, err)
		}
	}
}

// A folder that says no name has the one its spelling ends in, and one folder may
// have two: Docker marks it by its own path, and Compose started its containers by a
// link of another name. The stack goes to no copy that says the name of either.
func TestACopyTakesNoStackOfAFolderKnownByTwoNames(t *testing.T) {
	h := newHome(t)
	h.unlock()
	physical := filepath.Join(filepath.Dir(h.dir), "physical")
	if err := os.Rename(h.dir, physical); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(physical, h.dir); err != nil {
		t.Skip("this account makes no links: ", err)
	}
	// Taken anew, by the link.
	clear(h.fake.st.Marks)
	if err := os.Remove(filepath.Join(h.dir, stateDir, claimFile)); err != nil {
		t.Fatal(err)
	}
	e, err := locks(t, h.dir, h.fake)
	if err != nil {
		t.Fatal(err)
	}
	h.fake.startStack(t, h.head())
	e.unlock()
	if h.fake.st.Marks["home"] != physical {
		t.Fatalf("the stack is marked as of %q, want %s", h.fake.st.Marks["home"], physical)
	}
	for _, c := range h.fake.st.Containers {
		if c.Folder != h.dir {
			t.Fatalf("%s was started from %q, want the link", c.Name, c.Folder)
		}
	}
	dir, docker := copied(t, h)
	// The original keeps its files, and neither the name nor the record.
	if err := EditEnvFile(filepath.Join(h.dir, ".env"), nil, []string{ProjectVar}); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(filepath.Join(h.dir, stateDir, claimFile)); err != nil {
		t.Fatal(err)
	}
	before := evidence(t, h.fake, h.dir, dir)
	if _, err := locks(t, dir, docker); err == nil || !strings.Contains(err.Error(), "is of the CYFR in "+h.dir) {
		t.Errorf("the copy answered %v", err)
	}
	if after := evidence(t, h.fake, h.dir, dir); after != before {
		t.Errorf("the refusal left\n%s\nof\n%s", after, before)
	}
}

// A command that locked a folder by a link changes nothing in another that the link
// leads to by then, whose lock somebody else holds: neither its record nor who holds
// it, not as it ends either.
func TestALinkThatLeadsElsewhereByNowIsRefused(t *testing.T) {
	h := newHome(t)
	h.unlock()
	alt := t.TempDir()
	writeFile(t, filepath.Join(alt, ".env"), []byte(ProjectVar+"=second\n"))
	other, err := Open(alt, h.fake.beside(alt, "second"))
	if err != nil {
		t.Fatal(err)
	}
	release, err := other.Lock("second")
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	link := filepath.Join(t.TempDir(), "current")
	if err := os.Symlink(h.dir, link); err != nil {
		t.Skip("this account makes no links: ", err)
	}
	e, err := Open(link, h.fake)
	if err != nil {
		t.Fatal(err)
	}
	unlock, err := e.Lock("first")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(link); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(alt, link); err != nil {
		t.Fatal(err)
	}
	before := evidence(t, h.fake, h.dir, alt)
	if err := e.Take(bg); err == nil || !strings.Contains(err.Error(), "is no longer the folder that this command locked") {
		t.Errorf("the project was taken: %v", err)
	}
	if _, err := e.Stop(bg, "down", true); err == nil {
		t.Error("the stack was stopped")
	}
	unlock()
	if after := evidence(t, h.fake, h.dir, alt); after != before {
		t.Errorf("there is now\n%s\nof\n%s", after, before)
	}
	if _, err := os.Stat(filepath.Join(alt, stateDir, holderFile)); err != nil {
		t.Errorf("who holds the other folder's lock is gone: %v", err)
	}
	if _, err := locks(t, h.dir, h.fake); err != nil {
		t.Errorf("the first folder's lock is still held: %v", err)
	}
}

// The name a stack has had, its folder's, is written into a .env that states
// none by the first command that changes something, and holds from then on under
// whatever name the folder has. A folder whose name leaves Docker none is given
// a new one.
func TestTheFirstChangeWritesTheProjectsName(t *testing.T) {
	h := newHome(t)
	if got := envValue(t, h.dir); got != "home" {
		t.Fatalf(".env states %q after the first change, not the folder's name", got)
	}
	h.unlock()
	nameless := filepath.Join(t.TempDir(), "日本")
	if err := os.Rename(h.dir, nameless); err != nil {
		t.Fatal(err)
	}
	e, err := locks(t, nameless, h.fake.beside(nameless, "home"))
	if err != nil || e.Project() != "home" {
		t.Errorf("renamed, its project is %q (%v)", e.Project(), err)
	}
	// Windows copies no lock that is held.
	e.unlock()
	if err := EditEnvFile(filepath.Join(nameless, ".env"), nil, []string{ProjectVar}); err != nil {
		t.Fatal(err)
	}
	other := filepath.Join(t.TempDir(), "日本")
	if err := os.CopyFS(other, os.DirFS(nameless)); err != nil {
		t.Fatal(err)
	}
	os.RemoveAll(filepath.Join(other, stateDir))
	e, err = locks(t, other, h.fake.beside(other, ""))
	if err != nil || !strings.HasPrefix(e.Project(), "cyfr-") || envValue(t, other) != e.Project() {
		t.Errorf("a folder of no name has the project %q, and .env states %q (%v)", e.Project(), envValue(t, other), err)
	}
}

func envValue(t *testing.T, dir string) string {
	t.Helper()
	values, err := ReadEnvValues(filepath.Join(dir, ".env"))
	if err != nil {
		t.Fatal(err)
	}
	return values[ProjectVar]
}

// A .env that does not read, or that states a name Docker does not take or one
// that is another variable's, is refused before Docker is asked anything, with
// how it is set right, and stays as it is. The folder's own name never stands
// in for it.
func TestADamagedNameIsRefused(t *testing.T) {
	t.Setenv("ELSEWHERE", "home")
	for _, c := range []struct{ name, line, why string }{
		{"a capital", ProjectVar + "=Home", "invalid"},
		{"a leading dash", ProjectVar + "=-home", "invalid"},
		{"another variable's", ProjectVar + "=${ELSEWHERE}", "invalid"},
		{"a bare name", ProjectVar, "invalid"},
		{"a line that does not read", "CYFR_PORT='4000", ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			h := newHome(t)
			h.fake.startStack(t, h.head())
			h.unlock()
			path := filepath.Join(h.dir, ".env")
			text := strings.Replace(h.env(), ProjectVar+"=home\n", "", 1) + c.line + "\n"
			writeFile(t, path, []byte(text))
			_, err := locks(t, h.dir, h.fake)
			var r *Refusal
			if !errors.As(err, &r) || r.Code != "compose_env_refused" || r.Payload["why"] != c.why || c.why == "" && r.Payload["line"] == "" {
				t.Fatalf("the lock answered %v", err)
			}
			untouched(t, h.fake, h.dir)
			if h.env() != text || !slices.Equal(h.fake.runningServices(), baseStack) {
				t.Errorf("something changed: %v runs, and .env is\n%s", h.fake.runningServices(), h.env())
			}
		})
	}
}

// A folder that has lost its .env has the project that its own record names. With
// none, and what a CYFR keeps in it, it is refused while Docker holds a stack of
// this path, by mark or by container, with the line that says that it is its
// own; and a folder with nothing of a CYFR in it is given a project of its own,
// never one named after the folder.
func TestAFolderWithNoEnvFindsItsProject(t *testing.T) {
	bare := func(h *testHome) { os.RemoveAll(filepath.Join(h.dir, stateDir)) }
	keeps := func(h *testHome) { os.MkdirAll(filepath.Join(h.dir, "data", "home"), 0o755) }
	for _, c := range []struct {
		name    string
		prepare []func(h *testHome)
		want    string
	}{
		{"its record", nil, "home"},
		{"a mark of its path and a home", []func(*testHome){bare, keeps}, "refused"},
		{"containers of its path and a home", []func(*testHome){bare, keeps, func(h *testHome) { clear(h.fake.st.Marks) }}, "refused"},
		{"a mark of its path alone", []func(*testHome){bare}, "new"},
		{"a home, and Docker's of another path", []func(*testHome){bare, keeps, func(h *testHome) { clear(h.fake.st.Containers); h.fake.st.Marks["home"] = "/somewhere/home" }}, "new"},
	} {
		t.Run(c.name, func(t *testing.T) {
			h := newHome(t)
			h.fake.startStack(t, h.head())
			h.unlock()
			if err := os.Remove(filepath.Join(h.dir, ".env")); err != nil {
				t.Fatal(err)
			}
			for _, p := range c.prepare {
				p(h)
			}
			before := evidence(t, h.fake, h.dir)
			e, err := locks(t, h.dir, h.fake.beside(h.dir, ""))
			switch {
			case c.want == "refused":
				if err == nil || !strings.Contains(err.Error(), "put the line "+ProjectVar+"=home into its .env") || !strings.Contains(err.Error(), "Nothing was started or changed") {
					t.Fatalf("it answered %v", err)
				}
				if after := evidence(t, h.fake, h.dir); after != before {
					t.Errorf("the refusal left\n%s\nof\n%s", after, before)
				}
				writeFile(t, filepath.Join(h.dir, ".env"), []byte(ProjectVar+"=home\n"))
				if e, err := locks(t, h.dir, h.fake); err != nil || e.Project() != "home" {
					t.Errorf("with the line, its project is %q (%v)", e.Project(), err)
				}
			case err != nil:
				t.Fatal(err)
			case c.want == "new" && !strings.HasPrefix(e.Project(), "cyfr-") || c.want != "new" && e.Project() != c.want:
				t.Errorf("its project is %q, want %s", e.Project(), c.want)
			case !sameDir(h.fake.st.Marks[e.Project()], h.dir):
				t.Errorf("the marks are %v", h.fake.st.Marks)
			}
		})
	}
}

// A .env that has lost its line alone goes on with the project the folder's
// record names, whatever the folder is called by now, and has the line again.
// Without the record, a stack Docker holds of this path under another name than
// the folder's is not left behind for a new one.
func TestAnEnvThatLostItsLineKeepsItsProject(t *testing.T) {
	for _, line := range []string{"", ProjectVar + "=\n"} {
		h := newHome(t)
		h.unlock()
		moved := filepath.Join(t.TempDir(), "moved")
		if err := os.Rename(h.dir, moved); err != nil {
			t.Fatal(err)
		}
		docker := h.fake.beside(moved, "home")
		e, err := locks(t, moved, docker)
		if err != nil {
			t.Fatal(err)
		}
		e.unlock()
		text := strings.Replace(read(t, filepath.Join(moved, ".env")), ProjectVar+"=home\n", line, 1)
		writeFile(t, filepath.Join(moved, ".env"), []byte(text))
		if e, err = locks(t, moved, docker); err != nil || e.Project() != "home" || envValue(t, moved) != "home" || len(docker.st.Marks) != 1 {
			t.Fatalf("with %q its project is %q (%v), .env states %q and the marks are %v", line, e.Project(), err, envValue(t, moved), docker.st.Marks)
		}
		e.unlock()
		os.RemoveAll(filepath.Join(moved, stateDir))
		writeFile(t, filepath.Join(moved, ".env"), []byte(text))
		before := evidence(t, docker, moved)
		if _, err = locks(t, moved, docker); err == nil || !strings.Contains(err.Error(), "put the line "+ProjectVar+"=home into its .env") {
			t.Errorf("with no record it answered %v", err)
		}
		if after := evidence(t, docker, moved); after[:strings.Index(after, "\n")] != before[:strings.Index(before, "\n")] || read(t, filepath.Join(moved, ".env")) != text {
			t.Errorf("the refusal left\n%s\nof\n%s", after, before)
		}
	}
}

// A path that is used again is not the folder that moved away from it: neither a
// folder that is not there yet, nor an empty one, nor another CYFR that says no
// name is given the stack, and the moved one has it whichever of them runs
// first: beside another CYFR once that one says a name of its own, as the refusal
// has it.
func TestAUsedPathIsNotTheFolderThatMovedAway(t *testing.T) {
	for _, at := range []string{"nothing", "an empty folder", "another CYFR"} {
		t.Run(at, func(t *testing.T) {
			h := newHome(t)
			h.unlock()
			h.fake.st.Volumes["home_homes"] = &fakeNode{}
			moved := filepath.Join(t.TempDir(), "moved")
			if err := os.Rename(h.dir, moved); err != nil {
				t.Fatal(err)
			}
			switch at {
			case "an empty folder":
				os.Mkdir(h.dir, 0o755)
			case "another CYFR":
				if err := os.MkdirAll(filepath.Join(h.dir, "data", "home"), 0o755); err != nil {
					t.Fatal(err)
				}
				writeFile(t, filepath.Join(h.dir, "docker-compose.yml"), []byte("services: {}\n"))
				writeFile(t, filepath.Join(h.dir, ".env"), []byte("CYFR_PORT=4000\n"))
			}
			e, err := Open(h.dir, h.fake)
			if err != nil {
				t.Fatal(err)
			}
			err = e.CheckOwner(bg)
			if refused := err != nil; refused != (at == "another CYFR") || !refused && e.Project() == "home" {
				t.Errorf("at the old path the project is %q (%v)", e.Project(), err)
			}
			if at == "another CYFR" {
				if _, err := locks(t, moved, h.fake.beside(moved, "home")); err == nil || !strings.Contains(err.Error(), "put a line like that into the .env of "+h.dir+" instead") {
					t.Errorf("the moved folder answered %v", err)
				}
				if err := EditEnvFile(filepath.Join(h.dir, ".env"), map[string]string{ProjectVar: "cyfr-bbbbbbbbbbbb"}, nil); err != nil {
					t.Fatal(err)
				}
			}
			e, err = locks(t, moved, h.fake.beside(moved, "home"))
			if err != nil || e.Project() != "home" || !sameDir(h.fake.st.Marks["home"], moved) {
				t.Errorf("the moved folder's project is %q (%v), and the marks are %v", e.Project(), err, h.fake.st.Marks)
			}
		})
	}
}

// Networks and volumes with neither a mark nor a container are taken by no
// folder that does not say itself that they are its own: which of two folders
// runs first settles nothing. The refusal's own words settle it, for the folder
// they are followed in.
func TestNobodyTakesWhatNothingSaysTheOwnerOf(t *testing.T) {
	for _, first := range []string{"the original", "the copy"} {
		for _, record := range []bool{true, false} {
			for _, kind := range []string{"network", "volume"} {
				t.Run(fmt.Sprintf("%s first, record %v, %s", first, record, kind), func(t *testing.T) {
					h := newHome(t)
					h.unlock()
					clear(h.fake.st.Marks)
					if kind == "network" {
						h.fake.st.Networks["home_default"] = true
					} else {
						h.fake.st.Volumes["home_homes"] = &fakeNode{}
					}
					dir, docker := copied(t, h)
					if record {
						// As `cp -a` leaves it, the record included.
						os.Mkdir(filepath.Join(dir, stateDir), 0o700)
						writeFile(t, filepath.Join(dir, stateDir, claimFile), []byte(read(t, filepath.Join(h.dir, stateDir, claimFile))))
					} else {
						os.RemoveAll(filepath.Join(h.dir, stateDir))
					}
					original := func() {
						t.Helper()
						_, err := locks(t, h.dir, h.fake)
						if record {
							if err != nil {
								t.Errorf("the original is refused: %v", err)
							}
							return
						}
						args := markArgs("home", placeOf(h.dir))
						if err == nil || !strings.Contains(err.Error(), "Docker holds the "+kind+" home_") || !strings.Contains(err.Error(), "run `docker "+strings.Join(quoted(runtime.GOOS, args), " ")+"`") || len(h.fake.st.Marks) != 0 {
							t.Fatalf("the original answered %v, and the marks are %v", err, h.fake.st.Marks)
						}
						if _, err := h.fake.Run(bg, Call{Args: args}); err != nil {
							t.Fatal(err)
						}
						if _, err := locks(t, h.dir, h.fake); err != nil {
							t.Errorf("marked by hand, the original is refused: %v", err)
						}
					}
					if first == "the original" {
						original()
					}
					marks := len(h.fake.st.Marks)
					if _, err := locks(t, dir, docker); err == nil || !strings.Contains(err.Error(), "Nothing was started or changed") || len(h.fake.st.Marks) != marks {
						t.Errorf("the copy answered %v, and the marks are %v", err, h.fake.st.Marks)
					}
					if first == "the copy" {
						original()
					}
				})
			}
		}
	}
}

// The command a refusal gives is typed as it stands, whatever the folder is
// called.
func TestTheCommandOfARefusalIsReadBackAsItIs(t *testing.T) {
	for _, dir := range []string{"/home/ada/cyfr", "/home/ada/my cyfr", "/srv/$HOME/`id`", `/srv/it's "mine"\n!`, "/srv/日本"} {
		args := []string{"--label", labelFolder + "=" + dir}
		if runtime.GOOS != "windows" {
			out, err := exec.Command("sh", "-c", `printf '%s\n' `+strings.Join(quoted("linux", args), " ")).Output()
			if want := strings.Join(args, "\n") + "\n"; err != nil || string(out) != want {
				t.Errorf("a shell reads %q back as %q (%v)", want, out, err)
			}
		}
	}
	for path, want := range map[string]string{
		`C:\Users\ada\cyfr`:  `C:\Users\ada\cyfr`,
		`C:\My CYFR`:         `"C:\My CYFR"`,
		`C:\it's $mine\cyfr`: `'C:\it''s $mine\cyfr'`,
	} {
		if got := quoted("windows", []string{path}); got[0] != want {
			t.Errorf("on Windows %s is typed %s, want %s", path, got[0], want)
		}
	}
}

// Containers of a folder that is gone are no word that this one is it, moved,
// where it does not say the name itself.
func TestAnUnnamedFolderIsNotTheOneThatIsGone(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	h.unlock()
	clear(h.fake.st.Marks)
	if err := EditEnvFile(filepath.Join(h.dir, ".env"), nil, []string{ProjectVar}); err != nil {
		t.Fatal(err)
	}
	dir, docker := copied(t, h)
	os.RemoveAll(h.dir)
	if _, err := locks(t, dir, docker); err == nil || !strings.Contains(err.Error(), "which is gone or has given it up") || len(docker.st.Marks) != 0 {
		t.Fatalf("it answered %v, and the marks are %v", err, docker.st.Marks)
	}
	if err := EditEnvFile(filepath.Join(dir, ".env"), map[string]string{ProjectVar: "home"}, nil); err != nil {
		t.Fatal(err)
	}
	if _, err := locks(t, dir, docker); err != nil {
		t.Errorf("with the line it answered %v", err)
	}
}

// What only looks takes nothing: the lock, and every read without it, leave
// Docker's marks, .env and the folder's record as they were, and in a copy they
// read nothing of the original's stack.
func TestALookTakesNothingAndReadsNoOthersStack(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	h.unlock()
	clear(h.fake.st.Marks)
	os.RemoveAll(filepath.Join(h.dir, stateDir))
	if err := EditEnvFile(filepath.Join(h.dir, ".env"), nil, []string{ProjectVar}); err != nil {
		t.Fatal(err)
	}
	reads := map[string]func(e *Engine) error{
		"lock": func(e *Engine) error {
			unlock, err := e.Lock("access link show")
			if err == nil {
				unlock()
			}
			return err
		},
		"status":     func(e *Engine) error { _, err := e.Status(bg); return err },
		"containers": func(e *Engine) error { _, err := e.Containers(bg); return err },
		"volumes":    func(e *Engine) error { _, err := e.Volumes(bg); return err },
		"preview": func(e *Engine) error {
			_, err := e.Preview(bg, Target{Browser: BrowserDomain, Domain: "cyfr.example.com"}, "")
			return err
		},
	}
	dir, docker := copied(t, h)
	before := evidence(t, h.fake, h.dir, dir)
	for name, look := range reads {
		e, err := Open(h.dir, h.fake)
		if err != nil {
			t.Fatal(err)
		}
		if err := look(e); err != nil {
			t.Errorf("%s of the original answered %v", name, err)
		}
		asked := len(h.fake.calls())
		copy, err := Open(dir, docker)
		if err != nil {
			t.Fatal(err)
		}
		if err := look(copy); err == nil || !strings.Contains(err.Error(), "is of the CYFR in "+h.dir) {
			t.Errorf("%s of the copy answered %v", name, err)
		}
		if calls := h.fake.calls()[asked:]; len(calls) != 0 {
			t.Errorf("%s of the copy ran %v", name, calls)
		}
	}
	if after := evidence(t, h.fake, h.dir, dir); after != before {
		t.Errorf("the reads left\n%s\nof\n%s", after, before)
	}
}

// A volume that has the labels of a mark and not its name is none.
func TestAMarkIsTheVolumeOfItsName(t *testing.T) {
	h := newHome(t)
	h.unlock()
	e, err := Open(h.dir, &silentDocker{answer: fmt.Sprintf("[%q,%q,%q]\n[%q,%q,%q]\n", "home_homes", h.dir, "home", markOf("home"), "/elsewhere", "home")})
	if err != nil {
		t.Fatal(err)
	}
	if marks, err := e.marks(bg, "home"); err != nil || !slices.Equal(marks, []folderMark{{project: "home", folder: "/elsewhere"}}) {
		t.Errorf("the marks are %v (%v)", marks, err)
	}
}

// A record that does not read says nothing, and nothing stands in for it.
func TestARecordThatDoesNotReadIsRefused(t *testing.T) {
	h := newHome(t)
	h.unlock()
	for _, text := range []string{"{", `{"project":"Not A Name"}`} {
		writeFile(t, filepath.Join(h.dir, stateDir, claimFile), []byte(text))
		if _, err := locks(t, h.dir, h.fake); err == nil || !strings.Contains(err.Error(), "Remove that file") {
			t.Errorf("the record %q answered %v", text, err)
		}
	}
	untouched(t, h.fake, h.dir)
}

// Whoever's folder cannot be looked into may have the name, so the stack is not
// taken from it.
func TestAFolderThatCannotBeReadKeepsItsStack(t *testing.T) {
	h := newHome(t)
	h.unlock()
	dir, docker := copied(t, h)
	writeFile(t, filepath.Join(h.dir, ".env"), []byte("CYFR_PORT='4000\n"))
	if _, err := locks(t, dir, docker); err == nil || !strings.Contains(err.Error(), "may still have it") {
		t.Errorf("the copy answered %v", err)
	}
	untouched(t, docker, h.dir)
}

// A Docker that does not say whose the stack is, or whose answer does not read,
// leaves it alone.
func TestNothingIsDoneWhereDockerDoesNotSayWhoseTheStackIs(t *testing.T) {
	for answer, said := range map[string]string{
		"":               "Cannot connect to the Docker daemon",
		"/home/ada\n":    "its answer does not read: ",
		"[]\n":           "its answer has 0 fields of a thing where 3 were asked",
		"[\"/a\",\"b\"]": "its answer has 2 fields of a thing where 3 were asked",
	} {
		t.Run(said, func(t *testing.T) {
			h := newHome(t)
			h.unlock()
			silent := &silentDocker{answer: answer}
			e, err := Open(h.dir, silent)
			if err != nil {
				t.Fatal(err)
			}
			if _, err := e.Lock("down"); err == nil || !strings.HasPrefix(err.Error(), "Docker could not say whose the stack is ("+said) || !strings.HasSuffix(err.Error(), "). Nothing was started or changed") {
				t.Errorf("the lock answered %v", err)
			}
			if len(silent.calls) != 1 {
				t.Errorf("docker was asked %v", silent.calls)
			}
			if _, err := locks(t, h.dir, h.fake); err != nil {
				t.Errorf("the refused lock is still held: %v", err)
			}
		})
	}
}

type silentDocker struct {
	calls [][]string
	// answer is what it says all the same, "" for a failure.
	answer string
}

func (d *silentDocker) Run(_ context.Context, c Call) (Result, error) {
	d.calls = append(d.calls, c.Args)
	if d.answer != "" {
		return Result{Stdout: []byte(d.answer)}, nil
	}
	return Result{ExitCode: 1, Stderr: []byte("Cannot connect to the Docker daemon\n")}, &CallError{ExitCode: 1}
}

// Of two folders that take one name at once, one has the stack and the other is
// refused, each time: a stack nobody has marked, and one whose folder is gone.
func TestOneOfTwoFoldersThatTakeANameAtOnceHasIt(t *testing.T) {
	for _, mark := range []string{"", "/gone/home"} {
		for range 20 {
			h := newHome(t)
			h.unlock()
			dir, docker := copied(t, h)
			clear(h.fake.st.Marks)
			if mark != "" {
				h.fake.st.Marks["home"] = mark
			}
			var wg sync.WaitGroup
			var errs [2]error
			begin := make(chan struct{})
			for i, side := range []struct {
				dir    string
				docker *fakeDocker
			}{{h.dir, h.fake}, {dir, docker}} {
				e, err := Open(side.dir, side.docker)
				if err != nil {
					t.Fatal(err)
				}
				wg.Go(func() {
					<-begin
					var unlock func()
					if unlock, errs[i] = e.Lock("up"); errs[i] == nil {
						defer unlock()
						errs[i] = e.Take(bg)
					}
				})
			}
			close(begin)
			wg.Wait()
			if (errs[0] == nil) == (errs[1] == nil) {
				t.Fatalf("marked %q before, the two answered %v and %v", mark, errs[0], errs[1])
			}
		}
	}
}

// The lock of a name keeps out who asks for the same one and nobody else, and
// one that was cleaned away while it was held keeps nobody out.
func TestTheLockOfAName(t *testing.T) {
	saved := ProjectLocks
	t.Cleanup(func() { ProjectLocks = saved })
	dir := t.TempDir()
	ProjectLocks = func() string { return dir }
	release, err := lockProjectName(bg, "home")
	if err != nil {
		t.Fatal(err)
	}
	other, err := lockProjectName(bg, "another")
	if err != nil {
		t.Fatalf("another name answered %v", err)
	}
	other()
	taken := make(chan func())
	go func() {
		next, err := lockProjectName(bg, "home")
		if err != nil {
			t.Error(err)
		}
		taken <- next
	}()
	select {
	case <-taken:
		t.Fatal("one name was taken twice")
	case <-time.After(150 * time.Millisecond):
	}
	release()
	(<-taken)()
	// Windows removes no file that is open.
	held, err := lockProjectName(bg, "home")
	if err != nil {
		t.Fatal(err)
	}
	defer held()
	files, _ := filepath.Glob(filepath.Join(dir, "*"))
	for _, f := range files {
		if err := os.Remove(f); err != nil {
			t.Skip("this system keeps an open file: ", err)
		}
	}
	next, err := lockProjectName(bg, "home")
	if err != nil {
		t.Fatalf("with the lock's file cleaned away the name answered %v", err)
	}
	next()
}

func read(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}
