// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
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

// locks opens the engine of the folder dir on docker and takes its lock.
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
	}
	return e, err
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

// The name a stack has had, its folder's, is written into a .env that states
// none by the first command that takes the lock, and holds from then on under
// whatever name the folder has. A folder whose name leaves Docker none is given
// a new one.
func TestTheFirstLockWritesTheProjectsName(t *testing.T) {
	h := newHome(t)
	if got := envValue(t, h.dir); got != "home" {
		t.Fatalf(".env states %q after the first lock, not the folder's name", got)
	}
	h.unlock()
	nameless := filepath.Join(t.TempDir(), "日本")
	if err := os.Rename(h.dir, nameless); err != nil {
		t.Fatal(err)
	}
	if e, err := locks(t, nameless, h.fake.beside(nameless, "home")); err != nil || e.Project() != "home" {
		t.Errorf("renamed, its project is %q (%v)", e.Project(), err)
	}
	if err := EditEnvFile(filepath.Join(nameless, ".env"), nil, []string{ProjectVar}); err != nil {
		t.Fatal(err)
	}
	other := filepath.Join(t.TempDir(), "日本")
	if err := os.CopyFS(other, os.DirFS(nameless)); err != nil {
		t.Fatal(err)
	}
	os.RemoveAll(filepath.Join(other, stateDir))
	e, err := locks(t, other, h.fake.beside(other, ""))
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

// A folder that has lost its .env has the project that Docker holds as its own,
// by the mark or by the containers of a stack with none, and otherwise a new
// one that no other has: never one named after the folder.
func TestAFolderWithNoEnvFindsItsProject(t *testing.T) {
	for name, held := range map[string]func(h *testHome){
		"by its mark": func(*testHome) {},
		"by its containers": func(h *testHome) {
			h.fake.startStack(t, h.head())
			clear(h.fake.st.Marks)
		},
		"none": func(h *testHome) { h.fake.st.Marks["home"] = "/somewhere/home" },
	} {
		t.Run(name, func(t *testing.T) {
			h := newHome(t)
			held(h)
			h.unlock()
			if err := os.Remove(filepath.Join(h.dir, ".env")); err != nil {
				t.Fatal(err)
			}
			e, err := locks(t, h.dir, h.fake.beside(h.dir, ""))
			if err != nil {
				t.Fatal(err)
			}
			if found := e.Project() == "home"; found != (name != "none") || !found && !strings.HasPrefix(e.Project(), "cyfr-") {
				t.Errorf("its project is %q", e.Project())
			}
		})
	}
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
		"[]\n":           "its answer has 0 labels of a thing where 1 were asked",
		"[\"/a\",\"b\"]": "its answer has 2 labels of a thing where 1 were asked",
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
