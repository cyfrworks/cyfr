// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"
)

// What a command that changes something is given in a copy of a CYFR's folder,
// which runs before the original does, or in the folder itself, moved.
const (
	refused = "refused"        // the stack stays the original's, and nothing changed
	asked   = "refused, asked" // so too, until a person says that it was moved
	stop    = "refused, runs"  // so too, whatever anybody says, while it runs
	given   = "given"          // the folder has the stack
	itsOwn  = "its own"        // a project of its own, the stack left as it is
)

// cell is what is right while the stack runs, and while it is stopped.
type cell struct{ runs, stopped string }

func both(want string) cell { return cell{want, want} }

// whose is the one table of whose a stack is: by what the original still says of
// its project or what became of it, and what the folder at hand does. One that says
// nothing has the name of its folder, which is the project's, or another.
var whose = []struct {
	original string
	// line is of a folder that says the project's name in .env alone, record of one
	// with the record that the original made, named of one that says nothing in a
	// folder with the project's name, and other in one with another.
	line, record, named, other cell
}{
	{"the line", both(refused), both(refused), both(refused), both(itsOwn)},
	{"the record", both(refused), both(refused), both(refused), both(itsOwn)},
	{"both", both(refused), both(refused), both(refused), both(itsOwn)},
	{"neither", both(refused), both(refused), both(refused), both(itsOwn)},
	{"another project", both(given), both(given), both(refused), both(itsOwn)},
	// The folder at hand is the original, renamed: its record knows it.
	{"moved", cell{stop, asked}, both(given), cell{stop, asked}, both(itsOwn)},
	// It is a copy, and the original is not there, or an empty folder is, as the
	// place of a disk that is not plugged in.
	{"gone", cell{stop, asked}, cell{stop, asked}, cell{stop, asked}, both(itsOwn)},
	{"empty", cell{stop, asked}, cell{stop, asked}, cell{stop, asked}, both(itsOwn)},
}

// Every row holds whether the project has the folder's name, as one of a release
// before this one, or one that was minted; and whether the original is reached by its
// own path or by a link of another name.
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
							at := row.record
							switch {
							case copySays == "the line":
								at = row.line
							case copySays == "neither" && copyNamed == project:
								at = row.named
							case copySays == "neither":
								at = row.other
							}
							want := at.stopped
							if running {
								want = at.runs
							}
							name := fmt.Sprintf("original %s, folder %s says %s, project %s, linked %v, running %v", row.original, copyNamed, copySays, project, linked, running)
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

// says makes the folder dir a CYFR that says what of project: the line in .env, the
// record that the folder place made, both or neither.
func says(t *testing.T, dir, what, project, place, directory string) {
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
		writeFile(t, filepath.Join(dir, stateDir, claimFile), fmt.Appendf(nil, `{"project":%q,"folder":%q,"directory":%q}`, project, place, directory))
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
	directory := directoryOf(place)
	if directory == "" {
		t.Skip("this disk does not say which directory one is")
	}
	dir := filepath.Join(temp, "beside", copyNamed)
	if err := os.Mkdir(filepath.Dir(dir), 0o755); err != nil {
		t.Fatal(err)
	}
	if original == "moved" {
		says(t, place, copySays, project, place, directory)
		if err := os.Rename(place, dir); err != nil {
			t.Fatal(err)
		}
	} else {
		says(t, dir, copySays, project, place, directory)
	}
	switch original {
	case "another project":
		says(t, place, "the line", "cyfr-another", place, directory)
	case "gone":
		if err := os.Remove(place); err != nil {
			t.Fatal(err)
		}
	case "empty", "moved":
	default:
		says(t, place, original, project, place, directory)
	}
	docker := newFakeDocker(typed, newFakeClock())
	docker.st.Project = project
	docker.st.Marks[project] = place
	docker.st.Volumes[project+"_homes"] = &fakeNode{}
	docker.st.Networks[project+"_default"] = true
	docker.st.Containers["cyfrd"] = &fakeContainer{Name: "cyfrd", Service: CyfrService, State: "running", Folder: typed}
	if !running {
		clear(docker.st.Containers)
	}

	before := evidence(t, docker, place, dir)
	e, err := locks(t, dir, docker.beside(dir, project))
	got := itsOwn
	var moved *Moved
	switch {
	case errors.As(err, &moved):
		got = asked
	case errors.As(err, new(errRuns)):
		got = stop
	case err != nil:
		got = refused
	case e.Project() == project:
		got = given
	}
	if got != want {
		t.Fatalf("it is %s, and is to be %s (%v)", got, want, err)
	}
	switch want {
	case given:
		if !sameDir(docker.st.Marks[project], dir) {
			t.Errorf("the marks are %v", docker.st.Marks)
		}
		return
	case itsOwn:
		if docker.st.Marks[project] != place || !sameDir(docker.st.Marks[e.Project()], dir) {
			t.Errorf("the marks are %v, the folder's project %q", docker.st.Marks, e.Project())
		}
		return
	}
	if after := evidence(t, docker, place, dir); after != before {
		t.Errorf("the refusal left\n%s\nof\n%s", after, before)
	}
	switch want {
	case refused:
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
	case stop:
		if !strings.Contains(err.Error(), "`docker compose -p "+project+" stop`") {
			t.Errorf("the refusal does not say how it is stopped:\n%v", err)
		}
	case asked:
		// Said to be moved, it is this folder's, and says so itself from then on.
		e, err := Open(dir, docker.beside(dir, project))
		if err != nil {
			t.Fatal(err)
		}
		e.SayMoved(moved)
		unlock, err := e.Lock("up")
		if err == nil {
			defer unlock()
			err = e.Take(bg)
		}
		if n, readErr := namingOf(dir); err != nil || readErr != nil || !sameDir(docker.st.Marks[project], dir) || !n.stated || n.name != project || n.directory != directoryOf(dir) {
			t.Errorf("said to be moved, it answered %v, says %+v (%v), and the marks are %v", err, n, readErr, docker.st.Marks)
		}
	}
}

// A disk that is not plugged in takes its CYFR's folder away, and leaves nothing or
// an empty folder at its path. A copy of it that is used meanwhile is given nothing
// by itself, so that the CYFR goes on once its disk is back; and has the stack only
// once it does not run and a person said, by cyfr up's question or by the docker
// commands the refusal gives, that it was moved. The CYFR that comes back then is
// refused.
func TestACYFRWhoseDiskIsAwayKeepsItsStack(t *testing.T) {
	for _, empty := range []bool{false, true} {
		for _, said := range []string{"nothing", "by the question", "by the commands"} {
			for _, running := range []bool{false, true} {
				t.Run(fmt.Sprintf("an empty folder %v, said %s, running %v", empty, said, running), func(t *testing.T) {
					h := newHome(t)
					if directoryOf(h.dir) == "" {
						t.Skip("this disk does not say which directory one is")
					}
					h.fake.startStack(t, h.head())
					if !running {
						if _, err := h.e.Stop(bg, "down", true); err != nil {
							t.Fatal(err)
						}
					}
					h.unlock()
					// Copied whole, the record too.
					dir := filepath.Join(t.TempDir(), "copy")
					if err := os.CopyFS(dir, os.DirFS(h.dir)); err != nil {
						t.Fatal(err)
					}
					docker := h.fake.beside(dir, "home")
					parked := filepath.Join(t.TempDir(), "parked")
					if err := os.Rename(h.dir, parked); err != nil {
						t.Fatal(err)
					}
					if empty {
						if err := os.Mkdir(h.dir, 0o755); err != nil {
							t.Fatal(err)
						}
					}
					back := func() {
						t.Helper()
						if empty {
							if err := os.Remove(h.dir); err != nil {
								t.Fatal(err)
							}
						}
						if err := os.Rename(parked, h.dir); err != nil {
							t.Fatal(err)
						}
					}
					takes := func(m *Moved) error {
						t.Helper()
						e, err := Open(dir, docker)
						if err != nil {
							t.Fatal(err)
						}
						e.SayMoved(m)
						unlock, err := e.Lock("up")
						if err == nil {
							defer unlock()
							err = e.Take(bg)
						}
						return err
					}
					before := fmt.Sprint(h.fake.st.Marks, h.fake.runningServices())
					err := takes(nil)
					var m *Moved
					if running {
						if !errors.As(err, new(errRuns)) {
							t.Fatalf("while it runs, the copy answered %v", err)
						}
						// No word helps while it runs.
						m = &Moved{Project: "home", From: h.dir}
						if err := takes(m); !errors.As(err, new(errRuns)) {
							t.Errorf("said to be moved while it runs, it answered %v", err)
						}
						h.fake.st.Marks["home"] = dir
						if err := takes(nil); !errors.As(err, new(errRuns)) {
							t.Errorf("marked as moved while it runs, it answered %v", err)
						}
						h.fake.st.Marks["home"] = h.dir
					} else if !errors.As(err, &m) {
						t.Fatalf("the copy answered %v", err)
					}
					if after := fmt.Sprint(h.fake.st.Marks, h.fake.runningServices()); after != before {
						t.Fatalf("there is now %s of %s", after, before)
					}
					if said == "nothing" {
						back()
						if _, err := locks(t, h.dir, h.fake); err != nil {
							t.Errorf("the CYFR is refused as it comes back: %v", err)
						}
						return
					}
					// Stopped as the refusal says, and asked again.
					for _, c := range h.fake.st.Containers {
						c.State = "exited"
					}
					if err := takes(nil); !errors.As(err, &m) {
						t.Fatalf("stopped, the copy answered %v", err)
					}
					if said == "by the question" {
						if err := takes(&Moved{Project: m.Project, From: "/elsewhere"}); err == nil {
							t.Error("the word for another folder was taken for this one")
						}
						if err := takes(m); err != nil {
							t.Fatalf("said to be moved, it answered %v", err)
						}
					} else {
						for _, args := range [][]string{{"volume", "rm", markOf("home")}, markArgs("home", placeOf(dir))} {
							if !strings.Contains(m.Error(), "`docker "+strings.Join(quoted(runtime.GOOS, args), " ")+"`") {
								t.Fatalf("the refusal does not give docker %v:\n%v", args, m)
							}
							if _, err := docker.Run(bg, Call{Args: args}); err != nil {
								t.Fatal(err)
							}
						}
						if err := takes(nil); err != nil {
							t.Fatalf("marked by hand, it answered %v", err)
						}
					}
					back()
					if _, err := locks(t, h.dir, h.fake); err == nil || !strings.Contains(err.Error(), "is of the CYFR in "+placeOf(dir)) {
						t.Errorf("the CYFR that comes back answered %v", err)
					}
					if err := takes(nil); err != nil {
						t.Errorf("the folder it was moved to is refused: %v", err)
					}
				})
			}
		}
	}
}

// Each system cyfr ships for says which directory one is: a rename keeps it, and a
// copy, one made anew at its path and one beside it have others. The tests above skip
// where a disk does not say, and this one does not.
func TestADirectoryIsKnownWhateverItsPath(t *testing.T) {
	temp := t.TempDir()
	at := func(name string) string { return filepath.Join(temp, name) }
	if err := os.MkdirAll(at("home/data"), 0o755); err != nil {
		t.Fatal(err)
	}
	itself := directoryOf(at("home"))
	if itself == "" {
		t.Fatal("this system does not say which directory one is")
	}
	if err := os.CopyFS(at("copy"), os.DirFS(at("home"))); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(at("home"), at("moved")); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(at("home"), 0o755); err != nil {
		t.Fatal(err)
	}
	if got := directoryOf(at("moved")); got != itself {
		t.Errorf("renamed, it is %s and was %s", got, itself)
	}
	for _, other := range []string{"copy", "home", "moved/data", "nothing"} {
		if got := directoryOf(at(other)); got == itself || (got == "") != (other == "nothing") {
			t.Errorf("%s is %q, and the renamed one %q", other, got, itself)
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
