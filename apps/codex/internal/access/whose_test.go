// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

// What a command that changes something is given in a folder that is not the one
// Docker's mark names: a copy of that CYFR's, or itself, moved, which none can tell
// apart, and which runs before the other does.
const (
	refused = "refused"        // the stack stays the other's, and nothing changed
	asked   = "refused, asked" // so too, until a person says that it was moved
	stop    = "refused, runs"  // so too, whatever anybody says, while it runs
	itsOwn  = "its own"        // a project of its own, the stack left as it is
)

// cell is what is right while the stack runs, and while it is stopped.
type cell struct{ runs, stopped string }

func both(want string) cell { return cell{want, want} }

// whose is the one table of whose a stack is: by what the original, which the mark
// names, still says of its project or what became of it, and what the folder at hand
// does. One that says nothing has the name of its folder, which is the project's, or
// another. No cell gives the stack without a word.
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
	{"another project", cell{stop, asked}, cell{stop, asked}, cell{stop, asked}, both(itsOwn)},
	// It is not there, or an empty folder is, as the place of a disk that is not
	// plugged in.
	{"gone", cell{stop, asked}, cell{stop, asked}, cell{stop, asked}, both(itsOwn)},
	{"empty", cell{stop, asked}, cell{stop, asked}, cell{stop, asked}, both(itsOwn)},
	// The folder at hand had the stack before, and comes back after it was handed to
	// the one that is gone now: its record is its own.
	{"gone, and had it from here", cell{stop, asked}, cell{stop, asked}, cell{stop, asked}, both(itsOwn)},
	// The one that had it before is there again and says its name; a container that it
	// left, and the record of the folder at hand, still name it. The mark does not.
	{"gone, and had it from another", cell{stop, asked}, cell{stop, asked}, cell{stop, asked}, both(itsOwn)},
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
func says(t *testing.T, dir, what, project, place string) {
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
	if err := os.Mkdir(filepath.Dir(dir), 0o755); err != nil {
		t.Fatal(err)
	}
	recorded, older := place, filepath.Join(temp, "older")
	switch original {
	case "gone, and had it from here":
		recorded = dir
	case "gone, and had it from another":
		recorded = older
		says(t, older, "both", project, older)
	}
	says(t, dir, copySays, project, recorded)
	switch original {
	case "another project":
		says(t, place, "the line", "cyfr-another", place)
	case "gone", "gone, and had it from here", "gone, and had it from another":
		if err := os.Remove(place); err != nil {
			t.Fatal(err)
		}
	case "empty":
	default:
		says(t, place, original, project, place)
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
	if original == "gone, and had it from another" {
		docker.st.Containers["older"] = &fakeContainer{Name: "older", Service: "teller", State: "exited", Folder: older}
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
		got = "given"
	}
	if got != want {
		t.Fatalf("it is %s, and is to be %s (%v)", got, want, err)
	}
	switch want {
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
		if n, readErr := namingOf(dir); err != nil || readErr != nil || !sameDir(docker.st.Marks[project], dir) || !n.stated || n.name != project || n.folder != dir {
			t.Errorf("said to be moved, it answered %v, says %+v (%v), and the marks are %v", err, n, readErr, docker.st.Marks)
		}
	}
}

// away is a CYFR in h's folder, running or stopped, a whole copy of that folder,
// and what takes the folder away and brings it back, as a disk that is unplugged
// does: nothing is at its path meanwhile, or an empty folder.
type away struct {
	h             *testHome
	dir           string
	empty         bool
	parked        string
	copyOf, first *fakeDocker
	head          Head
}

func newAway(t *testing.T, running, empty bool) *away {
	t.Helper()
	h := newHome(t)
	h.fake.startStack(t, h.head())
	if !running {
		if _, err := h.e.Stop(bg, "down", true); err != nil {
			t.Fatal(err)
		}
	}
	h.unlock()
	temp, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	a := &away{h: h, dir: filepath.Join(temp, "copy"), empty: empty, parked: filepath.Join(t.TempDir(), "parked"), first: h.fake, head: h.head()}
	if err := os.CopyFS(a.dir, os.DirFS(h.dir)); err != nil {
		t.Fatal(err)
	}
	a.copyOf = h.fake.beside(a.dir, "home")
	return a
}

func (a *away) goes(t *testing.T, dir, parked string) {
	t.Helper()
	if err := os.Rename(dir, parked); err != nil {
		t.Fatal(err)
	}
	if a.empty {
		if err := os.Mkdir(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
}

func (a *away) comes(t *testing.T, dir, parked string) {
	t.Helper()
	if a.empty {
		if err := os.Remove(dir); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Rename(parked, dir); err != nil {
		t.Fatal(err)
	}
}

// takes is a command in dir that changes something, with the word of m, nil for
// none.
func takes(t *testing.T, dir string, docker *fakeDocker, m *Moved) error {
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

// movedTo is what a person does who moved the CYFR to dir: asked, they say yes.
func movedTo(t *testing.T, dir string, docker *fakeDocker) {
	t.Helper()
	var m *Moved
	if err := takes(t, dir, docker, nil); !errors.As(err, &m) {
		t.Fatalf("%s is not asked whether it was moved there: %v", dir, err)
	}
	if err := takes(t, dir, docker, m); err != nil {
		t.Fatalf("said to be moved to %s, it answered %v", dir, err)
	}
}

// A disk that is not plugged in takes its CYFR's folder away, and leaves nothing or
// an empty folder at its path. A copy of it that is used meanwhile is given nothing
// by itself, so that the CYFR goes on once its disk is back.
func TestACYFRWhoseDiskIsAwayKeepsItsStack(t *testing.T) {
	for _, empty := range []bool{false, true} {
		for _, running := range []bool{false, true} {
			t.Run(fmt.Sprintf("an empty folder %v, running %v", empty, running), func(t *testing.T) {
				a := newAway(t, running, empty)
				a.goes(t, a.h.dir, a.parked)
				before := fmt.Sprint(a.first.st.Marks, a.first.runningServices())
				err := takes(t, a.dir, a.copyOf, nil)
				if running {
					if !errors.As(err, new(errRuns)) || !strings.Contains(err.Error(), "`docker compose -p home stop`") {
						t.Errorf("while it runs, the copy answered %v", err)
					}
					// No word helps while it runs.
					if err := takes(t, a.dir, a.copyOf, &Moved{Project: "home", From: a.h.dir, at: folderNow(a.dir)}); !errors.As(err, new(errRuns)) {
						t.Errorf("said to be moved while it runs, it answered %v", err)
					}
					a.first.st.Marks["home"] = a.dir
					if err := takes(t, a.dir, a.copyOf, nil); !errors.As(err, new(errRuns)) {
						t.Errorf("marked as moved while it runs, it answered %v", err)
					}
					a.first.st.Marks["home"] = a.h.dir
				} else if !errors.As(err, new(*Moved)) {
					t.Errorf("the copy answered %v", err)
				}
				if after := fmt.Sprint(a.first.st.Marks, a.first.runningServices()); after != before {
					t.Errorf("there is now %s of %s", after, before)
				}
				a.comes(t, a.h.dir, a.parked)
				if err := takes(t, a.h.dir, a.first, nil); err != nil {
					t.Errorf("the CYFR is refused as it comes back: %v", err)
				}
			})
		}
	}
}

// A stack that was handed to another folder is that one's: the folder that had it
// before comes back and is refused beside it, and once the new one is away too it is
// refused while the stack runs, and asked while it is stopped, as any other. It has
// it again by a word alone.
func TestAFolderThatHadTheStackBeforeIsAskedToo(t *testing.T) {
	for _, running := range []bool{false, true} {
		t.Run(fmt.Sprintf("running %v", running), func(t *testing.T) {
			a := newAway(t, false, false)
			a.goes(t, a.h.dir, a.parked)
			movedTo(t, a.dir, a.copyOf)
			if a.first.st.Marks["home"] != a.dir || len(a.first.st.OldMarks) != 0 {
				t.Errorf("the marks are %v, and of the turns before %v", a.first.st.Marks, a.first.st.OldMarks)
			}
			if running {
				e, err := locks(t, a.dir, a.copyOf)
				if err != nil {
					t.Fatal(err)
				}
				a.copyOf.startStack(t, a.head)
				e.unlock()
			}
			a.comes(t, a.h.dir, a.parked)
			if err := takes(t, a.h.dir, a.first, nil); err == nil || !strings.Contains(err.Error(), "is of the CYFR in "+a.dir) {
				t.Errorf("beside the new one, the old answered %v", err)
			}
			a.goes(t, a.dir, a.parked)
			err := takes(t, a.h.dir, a.first, nil)
			if running {
				if !errors.As(err, new(errRuns)) || len(a.first.runningServices()) == 0 {
					t.Fatalf("while it runs, the old one answered %v", err)
				}
				for _, c := range a.first.st.Containers {
					c.State = "exited"
				}
			}
			if a.first.st.Marks["home"] != a.dir {
				t.Fatalf("the marks are %v", a.first.st.Marks)
			}
			movedTo(t, a.h.dir, a.first)
			if a.first.st.Marks["home"] != a.h.dir {
				t.Errorf("handed back, the marks are %v", a.first.st.Marks)
			}
		})
	}
}

// Moved again and again, a CYFR goes on from where it was last, whatever the places
// before still have: the first is there and says the name, each has left a container
// that ended, the marks of the turns before could not be removed, and no folder but
// the first has a record of its own.
func TestMovesInALineGoOnFromTheLastOne(t *testing.T) {
	a := newAway(t, false, false)
	a.goes(t, a.h.dir, a.parked)
	docker := a.first.beside(a.dir, "home")
	leaves := func(dir string) {
		a.first.st.Containers["left by "+dir] = &fakeContainer{Name: "left by " + dir, Service: CyfrService, State: "exited", Folder: dir}
	}
	leaves(a.h.dir)
	last := a.dir
	for turn := 2; turn < 6; turn++ {
		docker = a.first.beside(last, "home")
		docker.hook = func(_ context.Context, c *fakeCall) *fakeAnswer {
			if c.Args[0] == "volume" && c.Args[1] == "rm" {
				return &fakeAnswer{Code: 1, Stderr: "volume is in use\n"}
			}
			return nil
		}
		record := read(t, filepath.Join(last, stateDir, claimFile))
		movedTo(t, last, docker)
		if a.first.st.Marks["home"] != last || a.first.st.Turns["home"] != turn {
			t.Fatalf("moved for the turn %d, the marks are %v and %v", turn, a.first.st.Marks, a.first.st.Turns)
		}
		if turn == 2 {
			a.comes(t, a.h.dir, a.parked)
		}
		leaves(last)
		// The folder's own word was not written.
		writeFile(t, filepath.Join(last, stateDir, claimFile), []byte(record))
		next := filepath.Join(filepath.Dir(last), fmt.Sprintf("turn-%d", turn))
		if err := os.Rename(last, next); err != nil {
			t.Fatal(err)
		}
		last = next
		if err := takes(t, a.h.dir, a.first, nil); !errors.As(err, new(*Moved)) {
			t.Errorf("after the turn %d, the first folder is not asked: %v", turn, err)
		}
	}
	// Once the stack runs from any of them, nobody else is given it.
	a.first.st.Containers["left by "+a.h.dir].State = "running"
	if err := takes(t, last, a.first.beside(last, "home"), nil); !errors.As(err, new(errRuns)) {
		t.Errorf("while the first folder's runs, the last answered %v", err)
	}
}

// The word is for the folder that was asked about, for its project and for the CYFR it
// is of, and is held to them before anything is given: also where the folder at hand
// would have something of its own by then, or nobody has the stack.
func TestTheWordIsForWhatWasAsked(t *testing.T) {
	for _, c := range []struct {
		name string
		// then is what happens between the question and the answer; moved is where
		// the folder that was asked about is by then.
		then func(t *testing.T, a *away, aside string)
		says string
	}{
		{"a copy is put in its place", func(t *testing.T, a *away, aside string) {
			if err := os.CopyFS(a.dir, os.DirFS(aside)); err != nil {
				t.Fatal(err)
			}
		}, "is another folder by now"},
		{"an empty folder is put in its place", func(t *testing.T, a *away, _ string) {
			if err := os.Mkdir(a.dir, 0o755); err != nil {
				t.Fatal(err)
			}
		}, "is another folder by now"},
		{"a CYFR with another project is put in its place", func(t *testing.T, a *away, _ string) {
			says(t, a.dir, "the line", "cyfr-another", a.dir)
		}, "is another folder by now"},
		{"its project is another", func(t *testing.T, a *away, aside string) {
			if err := os.Rename(aside, a.dir); err != nil {
				t.Fatal(err)
			}
			if err := EditEnvFile(filepath.Join(a.dir, ".env"), map[string]string{ProjectVar: "cyfr-another"}, nil); err != nil {
				t.Fatal(err)
			}
		}, "has another project by now than home"},
		{"it is empty", func(t *testing.T, a *away, aside string) {
			if err := os.Rename(aside, a.dir); err != nil {
				t.Fatal(err)
			}
			for _, name := range []string{".env", "docker-compose.yml", stateDir} {
				if err := os.RemoveAll(filepath.Join(a.dir, name)); err != nil {
					t.Fatal(err)
				}
			}
		}, "has another project by now than home"},
	} {
		for _, marked := range []bool{true, false} {
			for _, back := range []bool{false, true} {
				t.Run(fmt.Sprintf("%s, marked %v, the old one is back and runs %v", c.name, marked, back), func(t *testing.T) {
					a := newAway(t, false, false)
					// Without a mark, the containers that ended say whose it is.
					a.first.st.Containers["cyfrd"] = &fakeContainer{Name: "cyfrd", Service: CyfrService, State: "exited", Folder: a.h.dir}
					if !marked {
						clear(a.first.st.Marks)
					}
					a.goes(t, a.h.dir, a.parked)
					e, err := Open(a.dir, a.copyOf)
					if err != nil {
						t.Fatal(err)
					}
					var m *Moved
					if err := e.CheckOwner(bg); !errors.As(err, &m) {
						t.Fatalf("the copy answered %v", err)
					}
					aside := filepath.Join(t.TempDir(), "aside")
					if err := os.Rename(a.dir, aside); err != nil {
						t.Fatal(err)
					}
					c.then(t, a, aside)
					if back {
						a.comes(t, a.h.dir, a.parked)
						a.first.st.Containers["cyfrd"].State = "running"
					}
					before := evidence(t, a.first, a.dir, aside, a.h.dir)
					// By the engine that asked, as cyfr up goes on, and by a new one.
					other, err := Open(a.dir, a.copyOf)
					if err != nil {
						t.Fatal(err)
					}
					for _, e := range []*Engine{e, other} {
						e.SayMoved(m)
						unlock, err := e.Lock("up")
						if err == nil {
							err = e.Take(bg)
							unlock()
						}
						if err == nil || !strings.Contains(err.Error(), c.says) {
							t.Errorf("it answered %v", err)
						}
					}
					if after := evidence(t, a.first, a.dir, aside, a.h.dir); after != before {
						t.Errorf("there is now\n%s\nof\n%s", after, before)
					}
				})
			}
		}
	}
	a := newAway(t, false, false)
	a.goes(t, a.h.dir, a.parked)
	if err := takes(t, a.dir, a.copyOf, &Moved{Project: "home", From: "/elsewhere", at: folderNow(a.dir)}); !errors.As(err, new(*Moved)) {
		t.Errorf("by the word for another CYFR it answered %v", err)
	}
}

// waited is a context that says when it is first waited on.
type waited struct {
	context.Context
	once sync.Once
	on   chan struct{}
}

func (w *waited) Done() <-chan struct{} {
	w.once.Do(func() { close(w.on) })
	return w.Context.Done()
}

// What was asked about is looked at once more under the lock of the project's name,
// and last before the mark is made: a change that comes while that lock is waited
// for, or while Docker is asked, has nothing marked or written down.
func TestAChangeWhileATakeWaitsIsRefused(t *testing.T) {
	another := func(t *testing.T, a *away) {
		if err := EditEnvFile(filepath.Join(a.dir, ".env"), map[string]string{ProjectVar: "cyfr-another"}, nil); err != nil {
			t.Error(err)
		}
	}
	for name, change := range map[string]func(t *testing.T, a *away){
		"the folder says another project": another,
		"the folder says none any more": func(t *testing.T, a *away) {
			if err := EditEnvFile(filepath.Join(a.dir, ".env"), nil, []string{ProjectVar}); err != nil {
				t.Error(err)
			}
		},
		"the old one is back": func(t *testing.T, a *away) { a.comes(t, a.h.dir, a.parked) },
		"it is marked as another's": func(_ *testing.T, a *away) {
			a.first.st.Marks["home"] = "/gone/elsewhere"
		},
		"it runs": func(_ *testing.T, a *away) {
			a.first.st.Containers["cyfrd"] = &fakeContainer{Name: "cyfrd", Service: CyfrService, State: "running", Folder: a.h.dir}
		},
	} {
		// The questions of Docker's that the take asks, and the lock before them.
		for at := -1; at < 2; at++ {
			if at == 1 && name == "it is marked as another's" {
				// Docker has said by then whose it is, and nobody else has the name.
				continue
			}
			t.Run(fmt.Sprintf("%s, at %d", name, at), func(t *testing.T) {
				a := newAway(t, false, false)
				a.goes(t, a.h.dir, a.parked)
				e, err := Open(a.dir, a.copyOf)
				if err != nil {
					t.Fatal(err)
				}
				var m *Moved
				if err := e.CheckOwner(bg); !errors.As(err, &m) {
					t.Fatalf("the copy answered %v", err)
				}
				e.SayMoved(m)
				unlock, err := e.Lock("up")
				if err != nil {
					t.Fatal(err)
				}
				defer unlock()
				record := read(t, filepath.Join(a.dir, stateDir, claimFile))
				if at < 0 {
					release, err := lockProjectName(bg, "home")
					if err != nil {
						t.Fatal(err)
					}
					c := &waited{Context: bg, on: make(chan struct{})}
					done := make(chan error, 1)
					go func() { done <- e.Take(c) }()
					select {
					case <-c.on:
					case err := <-done:
						release()
						t.Fatalf("the take waited for no lock, and answered %v", err)
					}
					change(t, a)
					release()
					err = <-done
					if err == nil {
						t.Error("changed while the lock was waited for, the project was taken")
					}
				} else {
					asked := 0
					a.copyOf.hook = func(context.Context, *fakeCall) *fakeAnswer {
						if asked == at {
							change(t, a)
						}
						asked++
						return nil
					}
					if err := e.Take(bg); err == nil {
						t.Errorf("changed at the question %d, the project was taken", at)
					}
				}
				if of := a.first.st.Marks["home"]; of == a.dir {
					t.Errorf("the stack is marked as of %s", of)
				}
				if now := read(t, filepath.Join(a.dir, stateDir, claimFile)); now != record {
					t.Errorf("the folder writes down %s", now)
				}
			})
		}
	}
}

// Where a project has a mark, a container that a folder left which had it before does
// not have it told that the project is its own.
func TestAContainerThatEndedNamesNoOwnerBesideAMark(t *testing.T) {
	a := newAway(t, true, false)
	for _, c := range a.first.st.Containers {
		c.State = "exited"
	}
	a.goes(t, a.h.dir, a.parked)
	movedTo(t, a.dir, a.copyOf)
	a.comes(t, a.h.dir, a.parked)
	// The one it was of before lost its .env and its record, and has its data.
	for _, name := range []string{filepath.Join(stateDir, claimFile), ".env"} {
		if err := os.Remove(filepath.Join(a.h.dir, name)); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.MkdirAll(filepath.Join(a.h.dir, "data", "home"), 0o700); err != nil {
		t.Fatal(err)
	}
	e, err := Open(a.h.dir, a.first)
	if err != nil {
		t.Fatal(err)
	}
	if err := e.CheckOwner(bg); err != nil || e.Project() == "home" {
		t.Errorf("its project is %q (%v), and is to be one of its own", e.Project(), err)
	}
	if a.first.st.Marks["home"] != a.dir {
		t.Errorf("the marks are %v", a.first.st.Marks)
	}
	// Without the mark, that container is what says it.
	clear(a.first.st.Marks)
	if e, err = Open(a.h.dir, a.first); err != nil {
		t.Fatal(err)
	}
	if err := e.CheckOwner(bg); err == nil || !strings.Contains(err.Error(), "Docker holds home as of the CYFR in "+a.h.dir) {
		t.Errorf("without a mark it answered %v", err)
	}
}

// What a move is refused with holds no command that would make it, whenever it is
// typed: a terminal asks.
func TestTheRefusalOfAMoveGivesNoCommandOfDockers(t *testing.T) {
	a := newAway(t, false, false)
	a.goes(t, a.h.dir, a.parked)
	err := takes(t, a.dir, a.copyOf, nil)
	if !errors.As(err, new(*Moved)) || strings.Contains(err.Error(), "docker ") || !strings.Contains(err.Error(), "run `cyfr up` in a terminal, which asks") {
		t.Errorf("the refusal reads %v", err)
	}
}

// A handover that is cut off or fails at any docker call or write leaves the stack
// the old folder's or the new one's, and says which: the old one goes on where it
// comes back before the mark is made, and the new one, unasked, after it.
func TestAHandoverThatFailsLeavesOneOwner(t *testing.T) {
	for _, c := range []struct {
		name string
		// fails makes the handover fail in e.
		fails func(e *Engine, docker *fakeDocker)
		made  bool
		says  string
	}{
		{"the mark is not made", func(_ *Engine, d *fakeDocker) {
			d.hook = func(_ context.Context, c *fakeCall) *fakeAnswer {
				if c.Args[0] == "volume" && c.Args[1] == "create" {
					return &fakeAnswer{Code: 1, Stderr: "no space left on device\n"}
				}
				return nil
			}
		}, false, "Docker did not take home for the CYFR in "},
		{"Docker is gone once it is asked for the mark", func(_ *Engine, d *fakeDocker) {
			down := false
			d.hook = func(_ context.Context, c *fakeCall) *fakeAnswer {
				if down = down || c.Args[0] == "volume" && c.Args[1] == "create"; down {
					return &fakeAnswer{Code: 1, Stderr: "Cannot connect to the Docker daemon\n"}
				}
				return nil
			}
		}, false, "Docker did not say whether it has home as of the CYFR in "},
		{"the mark is made, and the answer lost", func(_ *Engine, d *fakeDocker) {
			d.hook = func(_ context.Context, c *fakeCall) *fakeAnswer {
				if c.Args[0] == "volume" && c.Args[1] == "create" {
					d.owners(c.Args)
					return &fakeAnswer{Code: 1, Stderr: "unexpected EOF\n"}
				}
				return nil
			}
		}, true, ""},
		{"the record is not written", func(e *Engine, _ *fakeDocker) {
			e.failWrite = func(name, step string) error {
				if filepath.Base(name) == claimFile {
					return errors.New("the disk is full")
				}
				return nil
			}
		}, true, "Docker has home as of the CYFR in "},
		{"the old mark is not removed", func(_ *Engine, d *fakeDocker) {
			d.hook = func(_ context.Context, c *fakeCall) *fakeAnswer {
				if c.Args[0] == "volume" && c.Args[1] == "rm" {
					return &fakeAnswer{Code: 1, Stderr: "volume is in use\n"}
				}
				return nil
			}
		}, true, ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			for _, back := range []bool{false, true} {
				a := newAway(t, false, false)
				a.goes(t, a.h.dir, a.parked)
				var m *Moved
				if err := takes(t, a.dir, a.copyOf, nil); !errors.As(err, &m) {
					t.Fatalf("the copy answered %v", err)
				}
				record := read(t, filepath.Join(a.dir, stateDir, claimFile))
				docker := a.h.fake.beside(a.dir, "home")
				e, err := Open(a.dir, docker)
				if err != nil {
					t.Fatal(err)
				}
				e.SayMoved(m)
				unlock, err := e.Lock("up")
				if err != nil {
					t.Fatal(err)
				}
				c.fails(e, docker)
				err = e.Take(bg)
				unlock()
				if (err == nil) != (c.says == "") || err != nil && !strings.Contains(err.Error(), c.says) {
					t.Fatalf("the handover answered %v", err)
				}
				if err != nil && c.made && strings.Contains(err.Error(), "or changed") {
					t.Errorf("it says that nothing changed: %v", err)
				}
				if now := read(t, filepath.Join(a.dir, stateDir, claimFile)); !c.made && now != record {
					t.Errorf("not handed over, the folder writes down %s", now)
				}
				if owner := a.first.st.Marks["home"]; (owner == a.dir) != c.made || !c.made && owner != a.h.dir {
					t.Fatalf("the marks are %v", a.first.st.Marks)
				}
				if back {
					a.comes(t, a.h.dir, a.parked)
					err := takes(t, a.h.dir, a.first, nil)
					if (err == nil) == c.made {
						t.Errorf("the old one comes back and answered %v", err)
					}
				}
				err = takes(t, a.dir, a.copyOf, nil)
				switch {
				case c.made && (err != nil || len(a.first.st.OldMarks) != 0):
					t.Errorf("run again, it answered %v, and the marks of the turns before are %v", err, a.first.st.OldMarks)
				case !c.made && back && (err == nil || !strings.Contains(err.Error(), "is of the CYFR in "+a.h.dir)):
					t.Errorf("run again beside the old one, it answered %v", err)
				case !c.made && !back && !errors.As(err, new(*Moved)):
					t.Errorf("run again, it is not asked: %v", err)
				}
			}
		})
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
		if of == "the copy" {
			movedTo(t, dir, docker.beside(dir, project))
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
