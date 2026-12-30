// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

// What a command that changes something is given in a copy of a CYFR's folder,
// which runs before the original does.
const (
	refused = "refused" // the stack stays the original's, and nothing changed
	given   = "given"   // the original has given it up: the copy is that CYFR, moved
	itsOwn  = "its own" // a project of its own, the stack left as it is
)

// whose is the one table of whose a stack is: by what the original still says of
// its project, and what its copy does. A copy that says nothing has the name of its
// folder, which is the project's, or another.
var whose = []struct {
	original string
	// says is of a copy that says the project's name in .env, by its record or both;
	// named of one that says nothing in a folder with the project's name, and other
	// in one with another.
	says, named, other string
}{
	{"the line", refused, refused, itsOwn},
	{"the record", refused, refused, itsOwn},
	{"both", refused, refused, itsOwn},
	{"neither", refused, refused, itsOwn},
	{"another project", given, refused, itsOwn},
	{"gone", given, refused, itsOwn},
	{"empty", given, refused, itsOwn},
}

// Every row holds whether the project has the folder's name, as one of a release
// before this one, or one that was minted; whether the original is reached by its
// own path or by a link of another name; and whether its stack runs or is stopped.
func TestWhoseAStackIs(t *testing.T) {
	for _, row := range whose {
		for _, copySays := range []string{"the line", "the record", "both", "neither"} {
			for _, copyNamed := range []string{"home", "copy"} {
				for _, minted := range []bool{false, true} {
					for _, linked := range []bool{false, true} {
						for _, running := range []bool{false, true} {
							project := "home"
							if minted {
								project = "cyfr-0123456789ab"
							}
							want := row.says
							if copySays == "neither" {
								if want = row.other; copyNamed == project {
									want = row.named
								}
							}
							name := fmt.Sprintf("original says %s, copy %s says %s, project %s, linked %v, running %v", row.original, copyNamed, copySays, project, linked, running)
							t.Run(name, func(t *testing.T) {
								t.Parallel()
								whoseIs(t, row.original, copySays, copyNamed, project, linked, running, want)
							})
						}
					}
				}
			}
		}
	}
}

func whoseIs(t *testing.T, original, copySays, copyNamed, project string, linked, running bool, want string) {
	temp, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	// typed is the original's folder as it is given to a command, and place where
	// it is.
	typed := filepath.Join(temp, "home")
	place := typed
	if linked {
		place = filepath.Join(temp, "physical")
	}
	if err := os.Mkdir(place, 0o755); err != nil {
		t.Fatal(err)
	}
	if linked {
		if err := os.Symlink(place, typed); err != nil {
			t.Skip("this account makes no links: ", err)
		}
	}
	dir := filepath.Join(temp, "beside", copyNamed)
	says := func(dir, what, project string) {
		t.Helper()
		if err := os.MkdirAll(filepath.Join(dir, stateDir), 0o700); err != nil {
			t.Fatal(err)
		}
		writeFile(t, filepath.Join(dir, "docker-compose.yml"), []byte("services: {cyfrd: {image: cyfr}}\n"))
		env := "CYFR_PORT=4000\n"
		if what == "the line" || what == "both" {
			env += ProjectVar + "=" + project + "\n"
		}
		writeFile(t, filepath.Join(dir, ".env"), []byte(env))
		if what == "the record" || what == "both" {
			writeFile(t, filepath.Join(dir, stateDir, claimFile), fmt.Appendf(nil, `{"project":%q,"folder":%q}`, project, place))
		}
	}
	says(dir, copySays, project)
	switch original {
	case "another project":
		says(place, "the line", "cyfr-another")
	case "gone":
		if err := os.Remove(place); err != nil {
			t.Fatal(err)
		}
	case "empty":
	default:
		says(place, original, project)
	}
	docker := newFakeDocker(typed, newFakeClock())
	docker.st.Project = project
	docker.st.Marks[project] = place
	docker.st.Volumes[project+"_homes"] = &fakeNode{}
	docker.st.Networks[project+"_default"] = true
	if running {
		docker.st.Containers["cyfrd"] = &fakeContainer{Name: "cyfrd", Service: CyfrService, State: "running", Folder: typed}
	}

	before := evidence(t, docker, place, dir)
	e, err := locks(t, dir, docker.beside(dir, project))
	switch {
	case err != nil:
		if want != refused {
			t.Fatalf("the copy is refused, and is to be %s: %v", want, err)
		}
	case e.Project() == project:
		if want != given {
			t.Fatalf("the copy is given the stack, and is to be %s", want)
		}
	case want != itsOwn:
		t.Fatalf("the copy has the project %q, and is to be %s", e.Project(), want)
	}
	switch want {
	case given:
		if !sameDir(docker.st.Marks[project], dir) {
			t.Errorf("the marks are %v", docker.st.Marks)
		}
	case itsOwn:
		if docker.st.Marks[project] != place || !sameDir(docker.st.Marks[e.Project()], dir) {
			t.Errorf("the marks are %v, the copy's project %q", docker.st.Marks, e.Project())
		}
	case refused:
		if after := evidence(t, docker, place, dir); after != before {
			t.Errorf("the refusal left\n%s\nof\n%s", after, before)
		}
		// Only of an original that has the name, itself or by its folder's, is
		// it said that it has.
		has := slices.Contains([]string{"the line", "the record", "both"}, original) ||
			original == "neither" && project == "home" && (!linked || running)
		if says := strings.Contains(err.Error(), "has the same name for Docker"); says != has {
			t.Errorf("the refusal says that the original has the name: %v, want %v:\n%v", says, has, err)
		}
		if !has && (!strings.Contains(err.Error(), "It cannot be told whose a stack is") || !strings.Contains(err.Error(), "put the line "+ProjectVar+"=")) {
			t.Errorf("the refusal does not say what to do:\n%v", err)
		}
	}
}

// The refusal beside an original that says nothing any more gives two lines, one
// for each folder it may be of: either, put where it says, settles it.
func TestTheLineForAnUntoldStackSettlesIt(t *testing.T) {
	const project = "cyfr-0123456789ab"
	for _, of := range []string{"the original", "the copy"} {
		temp, err := filepath.EvalSymlinks(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		original, dir := filepath.Join(temp, "original"), filepath.Join(temp, "copy")
		for d, env := range map[string]string{original: "CYFR_PORT=4000\n", dir: ProjectVar + "=" + project + "\n"} {
			if err := os.Mkdir(d, 0o755); err != nil {
				t.Fatal(err)
			}
			writeFile(t, filepath.Join(d, "docker-compose.yml"), []byte("services: {cyfrd: {image: cyfr}}\n"))
			writeFile(t, filepath.Join(d, ".env"), []byte(env))
		}
		docker := newFakeDocker(original, newFakeClock())
		docker.st.Marks[project] = original
		_, err = locks(t, dir, docker.beside(dir, project))
		if err == nil {
			t.Fatal("the copy was given the stack")
		}
		// line is the one the refusal gives after the words says.
		line := func(says string) string {
			_, rest, _ := strings.Cut(err.Error(), says)
			_, rest, _ = strings.Cut(rest, "put the line ")
			line, _, _ := strings.Cut(rest, " ")
			return line
		}
		if of == "the copy" {
			line := line("If it is this folder's")
			if !strings.Contains(err.Error(), line+" into the .env of "+original) {
				t.Fatalf("it says %v", err)
			}
			writeFile(t, filepath.Join(original, ".env"), []byte(line+"\n"))
		} else {
			line := line("If it is not")
			if !strings.Contains(err.Error(), line+" into the .env of "+dir) {
				t.Fatalf("it says %v", err)
			}
			writeFile(t, filepath.Join(dir, ".env"), []byte(line+"\n"))
		}
		e, err := locks(t, dir, docker.beside(dir, project))
		if err != nil || (e.Project() == project) != (of == "the copy") {
			t.Errorf("with the line for %s, the copy's project is %q (%v)", of, e.Project(), err)
		}
	}
}

// A link that leads elsewhere while Docker is asked whose the stack is, or by the
// time a docker call begins, has nothing written there: no record, no mark, and
// nothing of who holds the other folder's lock.
func TestALinkSwappedWhileDockerIsAskedIsRefused(t *testing.T) {
	h := newHome(t)
	h.unlock()
	clear(h.fake.st.Marks)
	if err := os.Remove(filepath.Join(h.dir, stateDir, claimFile)); err != nil {
		t.Fatal(err)
	}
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
	leads := func(to string) {
		t.Helper()
		if err := os.Remove(link); err != nil && !os.IsNotExist(err) {
			t.Fatal(err)
		}
		if err := os.Symlink(to, link); err != nil {
			t.Skip("this account makes no links: ", err)
		}
	}
	held := read(t, filepath.Join(alt, stateDir, holderFile))
	// Each question of the take is the one it is swapped at, until none is left.
	for at := 0; ; at++ {
		leads(h.dir)
		docker := h.fake.beside(link, "home")
		e, err := Open(link, docker)
		if err != nil {
			t.Fatal(err)
		}
		unlock, err := e.Lock("first")
		if err != nil {
			t.Fatal(err)
		}
		before := evidence(t, h.fake.beside(alt, "second"), alt)
		asked := 0
		docker.hook = func(_ context.Context, c *fakeCall) *fakeAnswer {
			if c.Args[0] == "volume" && c.Args[1] == "create" {
				return nil
			}
			if asked == at {
				leads(alt)
			}
			asked++
			return nil
		}
		err = e.Take(bg)
		if at == asked {
			if err != nil || at < 3 {
				t.Errorf("with no swap, after %d questions, the take answered %v", asked, err)
			}
			unlock()
			return
		}
		if err == nil || !strings.Contains(err.Error(), "is no longer the folder that this command locked") {
			t.Fatalf("swapped at question %d of %d, the project was taken: %v", at, asked, err)
		}
		if err := e.noteWatchdog(os.Getpid(), time.Now()); err == nil {
			t.Error("the watchdog was noted in the other folder")
		}
		unlock()
		if of := h.fake.st.Marks["home"]; of != "" && of != h.dir {
			t.Fatalf("swapped at question %d, the stack is marked as of %s", at, of)
		}
		// What was taken before the swap is the first folder's.
		delete(h.fake.st.Marks, "home")
		if after := evidence(t, h.fake.beside(alt, "second"), alt); after != before {
			t.Fatalf("swapped at question %d, there is now\n%s\nof\n%s", at, after, before)
		}
		if now := read(t, filepath.Join(alt, stateDir, holderFile)); now != held {
			t.Fatalf("swapped at question %d, who holds the other folder's lock is now\n%s", at, now)
		}
		// What the swap left of who held the first is a dead holder's.
		os.Remove(filepath.Join(h.dir, stateDir, holderFile))
		os.Remove(filepath.Join(h.dir, stateDir, claimFile))
	}
}
