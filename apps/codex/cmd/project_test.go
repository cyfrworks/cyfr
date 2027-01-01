// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/spf13/pflag"
)

// markedDocker is a Docker that says whose each project is, by its marks, as the
// real engine asks it (access, owner.go). It keeps every other call, and under
// answers it, or nothing where there is none.
type markedDocker struct {
	marks map[string]string
	// turns are the turns of the marks after the first.
	turns map[string]int
	calls []string
	under access.Docker
	// before runs before a call is kept.
	before func(line string)
}

// marked is d, beside whose answers every project is its folder's own. nil stays
// this computer's Docker.
func marked(d access.Docker) access.Docker {
	if _, is := d.(*markedDocker); is || d == nil {
		return d
	}
	return &markedDocker{marks: map[string]string{}, under: d}
}

const (
	folderLabel  = "run.cyfr.folder"
	projectLabel = "com.docker.compose.project"
	markSuffix   = "_cyfr-folder"
)

func (d *markedDocker) Run(ctx context.Context, c access.Call) (access.Result, error) {
	line := strings.Join(c.Args, " ")
	after := func(prefix string) string {
		_, rest, _ := strings.Cut(line, prefix)
		value, _, _ := strings.Cut(rest, " ")
		return value
	}
	var out strings.Builder
	switch {
	case strings.HasPrefix(line, "volume ls ") && strings.Contains(line, "label="+folderLabel):
		for _, project := range slices.Sorted(maps.Keys(d.marks)) {
			if of := after("label=" + projectLabel + "="); of == "" || of == project {
				fmt.Fprintf(&out, "[%q,%q,%q]\n", project+markSuffix+d.turn(project, 0), d.marks[project], project)
			}
		}
	case strings.HasSuffix(line, "--format [{{json .Name}}]"):
	case strings.HasPrefix(line, "volume create ") && strings.Contains(line, markSuffix):
		project := after(projectLabel + "=")
		if d.marks[project] == "" {
			d.marks[project] = after(folderLabel + "=")
		} else if strings.HasSuffix(line, markSuffix+d.turn(project, 1)) {
			if d.turns == nil {
				d.turns = map[string]int{}
			}
			d.turns[project] = max(d.turns[project], 1) + 1
			d.marks[project] = after(folderLabel + "=")
		}
	case strings.HasPrefix(line, "volume rm ") && strings.Contains(line, markSuffix):
		// Of a turn before.
	case strings.HasPrefix(line, "ps ") && strings.Contains(line, projectLabel+".working_dir"):
	default:
		if d.before != nil {
			d.before(line)
		}
		d.calls = append(d.calls, line)
		if d.under != nil {
			return d.under.Run(ctx, c)
		}
	}
	return access.Result{Stdout: []byte(out.String())}, nil
}

// turn is what the name of project's mark ends in, more turns from now.
func (d *markedDocker) turn(project string, more int) string {
	if turn := max(d.turns[project], 1) + more; turn > 1 {
		return fmt.Sprintf("-%d", turn)
	}
	return ""
}

// treeAt is every file under dir with its bytes, but the engine's own under
// .cyfr/.
func treeAt(t *testing.T, dir string) map[string]string {
	t.Helper()
	files := map[string]string{}
	err := filepath.WalkDir(dir, func(p string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() || strings.Contains(p, string(filepath.Separator)+".cyfr"+string(filepath.Separator)) {
			return err
		}
		if d.Type().IsRegular() {
			files[strings.TrimPrefix(p, dir)] = read(t, p)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return files
}

// Every command that touches the stack, run in a folder that is a copy of
// another CYFR's, which runs or is stopped, is refused by the engine itself
// before Docker is asked or told anything of that stack, names the folder it is
// of, and leaves the copy as it was.
func TestNoCommandOfACopyTouchesTheOriginal(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	original := filepath.Join(t.TempDir(), filepath.Base(r.project))
	if err := os.MkdirAll(original, 0o755); err != nil {
		t.Fatal(err)
	}
	for name, data := range map[string]string{
		".env":               "CYFR_BROWSER=none\n" + access.ProjectVar + "=" + projectName(r.project) + "\n",
		"docker-compose.yml": string(shippedCompose(t)),
	} {
		if err := os.WriteFile(filepath.Join(original, name), []byte(data), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	docker := &markedDocker{marks: map[string]string{projectName(r.project): original}}
	useRealEngine(t, docker)
	savedSelf, savedLink := selfExecutable, usrLocalLink
	t.Cleanup(func() { selfExecutable, usrLocalLink = savedSelf, savedLink })
	self := filepath.Join(t.TempDir(), "cyfr")
	if err := os.WriteFile(self, []byte("program"), 0o755); err != nil {
		t.Fatal(err)
	}
	selfExecutable = func() (string, error) { return self, nil }
	usrLocalLink = filepath.Join(t.TempDir(), "no-link")
	before := treeAt(t, r.project)
	changes := regexp.MustCompile(`(^| )(up|down|stop|start|restart|kill|rm|create|run|exec|pull)( |$)`)
	for _, args := range [][]string{
		{"up", "--no-pull"},
		{"up", "--force", "--no-pull"},
		{"down"},
		{"access", "browser", "none", "--yes"},
		{"access", "link", "on", "--yes"},
		{"access", "link", "rotate", "--yes"},
		{"access", "--resume"},
		{"access", "status"},
		{"access", "link", "show"},
		{"setup-link", "--yes"},
		{"backup"},
		{"update", "--yes"},
		{"restore", r.dir},
		{"uninstall", "--yes"},
	} {
		t.Run(strings.Join(args, " "), func(t *testing.T) {
			docker.calls = nil
			os.Remove(filepath.Join(r.fake, "log"))
			flagsAsTheyWere(t, args)
			out, err := runCommand(t, t.Context(), args...)
			if err == nil || !strings.Contains(err.Error(), "is of the CYFR in "+original) || !strings.Contains(err.Error(), "Nothing was started or changed") {
				t.Fatalf("it answered %v\n%s", err, out)
			}
			for _, call := range slices.Concat(docker.calls, r.dockerLog()) {
				if changes.MatchString(call) {
					t.Errorf("docker ran: %s", call)
				}
			}
			if after := treeAt(t, r.project); !maps.Equal(after, before) {
				t.Errorf("the copy holds %v, want %v", slices.Sorted(maps.Keys(after)), slices.Sorted(maps.Keys(before)))
			}
			if !exists(self) {
				t.Error("the program is gone")
			}
			if got := docker.marks[projectName(r.project)]; len(docker.marks) != 1 || got != original {
				t.Errorf("Docker's marks are %v", docker.marks)
			}
		})
	}
}

// flagsAsTheyWere has the flags that the command line args sets be none again once
// the test is over: a command keeps them, and the next test runs it too.
func flagsAsTheyWere(t *testing.T, args []string) {
	t.Helper()
	command, _, err := rootCmd.Find(args)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		command.Flags().Visit(func(f *pflag.Flag) {
			if err := f.Value.Set(f.DefValue); err != nil {
				t.Errorf("--%s: %v", f.Name, err)
			}
			f.Changed = false
		})
	})
}

// An update to another release asks CYFR itself which schema it has, and in a copy
// never the original's.
func TestAnUpdateOfACopyAsksTheOriginalNothing(t *testing.T) {
	r := newUpdateScenario(t, shippedCompose(t), nil)
	original := t.TempDir()
	if err := os.WriteFile(filepath.Join(original, ".env"), []byte(access.ProjectVar+"="+projectName(r.project)+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	useRealEngine(t, &markedDocker{marks: map[string]string{projectName(r.project): original}})
	flagsAsTheyWere(t, []string{"update"})
	os.Remove(filepath.Join(r.fake, "log"))
	out, err := runCommand(t, t.Context(), "update", "--yes")
	if err == nil || !strings.Contains(err.Error(), "is of the CYFR in "+original) {
		t.Fatalf("cyfr update answered %v\n%s", err, out)
	}
	for _, call := range r.dockerLog() {
		if strings.Contains(call, "exec ") {
			t.Errorf("docker ran %s", call)
		}
	}
}

// cyfr up in a folder whose stack is of a CYFR that is not where it was asks at a
// terminal whether that one was moved here. Only a yes gives this folder the stack,
// and says what it would mean of a copy; a no, and no terminal, are refused with
// what to type, and leave .env and Docker's mark as they were. A folder that lost its
// .env is asked the same by the first run.
func TestUpAsksWhetherTheCYFRWasMovedHere(t *testing.T) {
	for _, lost := range []bool{false, true} {
		for _, c := range []struct {
			terminal bool
			answer   string
			moved    bool
		}{{true, "yes\n", true}, {true, "no\n", false}, {true, "\n", false}, {false, "", false}} {
			t.Run(fmt.Sprintf(".env lost %v, terminal %v, answer %q", lost, c.terminal, c.answer), func(t *testing.T) {
				s := newFirstRunScenario(t)
				before := filepath.Join(t.TempDir(), "gone")
				docker := &markedDocker{marks: map[string]string{"cyfr-kept": before}}
				useRealEngine(t, docker)
				recorded(t, s.project, "cyfr-kept")
				if !lost {
					for name, text := range map[string]string{".env": "CYFR_BROWSER=none\n" + access.ProjectVar + "=cyfr-kept\n", composeName: string(shippedCompose(t))} {
						if err := os.WriteFile(name, []byte(text), 0o600); err != nil {
							t.Fatal(err)
						}
					}
				}
				files := treeAt(t, s.project)
				askWith(t, c.terminal, strings.NewReader(c.answer))
				var out strings.Builder
				var err error
				if lost {
					err = initProject(t.Context(), initOptions{noPull: true}, &out, &out)
				} else {
					err = ownFolder(t.Context(), &out)
				}
				if asked := strings.Contains(out.String(), "Did you move that folder here?"); asked != c.terminal || asked && (!strings.Contains(out.String(), before) || !strings.Contains(out.String(), "on a disk that is not plugged in, answer no")) {
					t.Errorf("it said\n%s", out.String())
				}
				if c.moved {
					if err != nil || !sameFolder(docker.marks["cyfr-kept"], s.project) || envAssignments(".env")[access.ProjectVar] != "cyfr-kept" {
						t.Errorf("said to be moved, it answered %v, the marks are %v and .env states %q", err, docker.marks, envAssignments(".env")[access.ProjectVar])
					}
					return
				}
				if err == nil || strings.Contains(err.Error(), "docker ") || !strings.Contains(err.Error(), "run `cyfr up` in a terminal, which asks") {
					t.Errorf("it answered %v", err)
				}
				if now := treeAt(t, s.project); !maps.Equal(now, files) || docker.marks["cyfr-kept"] != before {
					t.Errorf("the folder holds %v, and the marks are %v", slices.Sorted(maps.Keys(now)), docker.marks)
				}
			})
		}
	}
}

// typing answers yes, and does while the person types it.
type typing struct {
	while func()
	r     io.Reader
}

func (t *typing) Read(p []byte) (int, error) {
	if t.while != nil {
		t.while()
		t.while = nil
	}
	return t.r.Read(p)
}

// The yes is for the folder that was asked about, and for a CYFR that is still away:
// another folder put in its place while the person types, and one whose disk is back
// by then, are refused, with Docker's mark and both folders as they were.
func TestTheAnswerIsForTheFolderThatWasAsked(t *testing.T) {
	for _, lost := range []bool{false, true} {
		for _, while := range []string{"another is put in its place", "the old one is back", "its project is another"} {
			t.Run(fmt.Sprintf(".env lost %v, %s", lost, while), func(t *testing.T) {
				s := newFirstRunScenario(t)
				before, aside, other := filepath.Join(t.TempDir(), "gone"), filepath.Join(t.TempDir(), "aside"), t.TempDir()
				docker := &markedDocker{marks: map[string]string{"cyfr-kept": before}}
				useRealEngine(t, docker)
				cyfr := func(dir string) {
					t.Helper()
					for name, text := range map[string]string{".env": "CYFR_BROWSER=none\n" + access.ProjectVar + "=cyfr-kept\n", composeName: string(shippedCompose(t))} {
						if err := os.WriteFile(filepath.Join(dir, name), []byte(text), 0o600); err != nil {
							t.Error(err)
						}
					}
				}
				recorded(t, s.project, "cyfr-kept")
				if !lost {
					cyfr(s.project)
				}
				cyfr(other)
				mine, others := treeAt(t, s.project), treeAt(t, other)
				at := s.project
				askWith(t, true, &typing{r: strings.NewReader("yes\n"), while: func() {
					if while == "the old one is back" {
						if err := os.Mkdir(before, 0o755); err != nil {
							t.Error(err)
						}
						cyfr(before)
						return
					}
					if while == "its project is another" {
						if err := os.WriteFile(".env", []byte("CYFR_BROWSER=none\n"+access.ProjectVar+"=cyfr-another\n"), 0o600); err != nil {
							t.Error(err)
						}
						mine = treeAt(t, s.project)
						return
					}
					at = aside
					if err := os.Rename(s.project, aside); err != nil {
						t.Skip("this system keeps a folder that is in use: ", err)
					}
					if err := os.Rename(other, s.project); err != nil {
						t.Error(err)
					}
					other = s.project
				}})
				var out strings.Builder
				var err error
				if lost {
					err = initProject(t.Context(), initOptions{noPull: true}, &out, &out)
				} else {
					err = ownFolder(t.Context(), &out)
				}
				want := "is another folder by now than the one that was asked about"
				switch while {
				case "the old one is back":
					want = "is of the CYFR in " + before
				case "its project is another":
					want = "has another project by now than cyfr-kept, which was asked about"
				}
				if err == nil || !strings.Contains(err.Error(), want) || !strings.Contains(out.String(), "Did you move that folder here?") {
					t.Errorf("it answered %v\n%s", err, out.String())
				}
				if len(docker.marks) != 1 || docker.marks["cyfr-kept"] != before || !maps.Equal(treeAt(t, at), mine) || !maps.Equal(treeAt(t, other), others) {
					t.Errorf("the marks are %v, and the folders hold %v and %v", docker.marks, slices.Sorted(maps.Keys(treeAt(t, at))), slices.Sorted(maps.Keys(treeAt(t, other))))
				}
			})
		}
	}
}

// quietDocker puts a docker on PATH that answers nothing to anything, or what
// networks says of the networks this computer has.
func quietDocker(t *testing.T, networks ...string) {
	t.Helper()
	bin := t.TempDir()
	name, script := "docker", "#!/bin/sh\ncase \"$1 $2 $3\" in\n\"network ls -q\") echo '"+strings.Repeat("n ", len(networks))+"' ;;\n\"network inspect --format\") printf '%s\\n' '"+strings.Join(networks, "' '")+"' ;;\nesac\n"
	if runtime.GOOS == "windows" {
		if len(networks) > 0 {
			t.Skip("the stand-in that names networks is a shell script")
		}
		name, script = "docker.cmd", "@echo off\r\n"
	}
	if err := os.WriteFile(filepath.Join(bin, name), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
}

// emptyFolder is a folder with nothing in it beside another CYFR's, original,
// whose snapshot is snap, and the Docker of both: the original's stack is marked
// as its own. The engine is the real one.
func emptyFolder(t *testing.T) (dir, original, snap string, docker *markedDocker) {
	t.Helper()
	original = t.TempDir()
	write := platformScenario(t, original)
	write(".env", scenarioEnv+access.ProjectVar+"=cyfr-original\n", 0o600)
	var out strings.Builder
	if err := runBackup(t.Context(), &out, &out); err != nil {
		t.Fatalf("the backup: %v\n%s", err, out.String())
	}
	snap = filepath.Join(original, "backups", "20261016T120000Z")
	dir = filepath.Join(t.TempDir(), "elsewhere")
	if err := os.Mkdir(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	config := scenarioConfig(&updateScenario{project: dir}, nil)
	pool := func(subnet, gateway string) map[string]any {
		return map[string]any{"ipam": map[string]any{"config": []map[string]any{{"subnet": subnet, "gateway": gateway}}}}
	}
	config["networks"] = map[string]any{"default": pool("172.16.241.128/25", "172.16.241.129"), "locus": pool("172.16.241.0/25", "172.16.241.1")}
	config["services"].(map[string]any)[access.CyfrService].(map[string]any)["networks"] = map[string]any{
		"default": map[string]any{"ipv4_address": "172.16.241.130"}, "locus": map[string]any{"ipv4_address": "172.16.241.2"},
	}
	config["services"].(map[string]any)[access.CyfrService].(map[string]any)["ports"] = []map[string]any{{"host_ip": "127.0.0.1", "published": "4000", "target": 4000, "protocol": "tcp"}}
	docker = &markedDocker{marks: map[string]string{"cyfr-original": original}, under: &pureGoDocker{project: dir, config: config}}
	useRealEngine(t, docker)
	t.Setenv(folderVar, dir)
	return dir, original, snap, docker
}

// A restore into a folder that holds no CYFR gives it a project of its own,
// never the snapshot's: no call names the stack the snapshot was taken of, whose
// folder is there and has it. Cut off right after its bar, or with .env in place
// and no compose file yet, it is gone on with under the same name.
func TestARestoreIntoAnEmptyFolderHasAProjectOfItsOwn(t *testing.T) {
	for _, cut := range []string{"", "after its bar", "before the compose file"} {
		t.Run("cut off "+cut, func(t *testing.T) {
			dir, original, snap, docker := emptyFolder(t)
			quietDocker(t)
			before := treeAt(t, original)
			barred := ""
			switch cut {
			case "after its bar":
				barred = "cyfr-aaaaaaaaaaaa"
				cutOff(t, dir, snap, barred)
			case "before the compose file":
				docker.before = func(string) {
					// The first call that finds the bar in place is the kill.
					if values, err := access.ReadEnvValues(filepath.Join(dir, ".env")); err == nil && values[restoreBarrier] != "" {
						barred = values[access.ProjectVar]
						docker.before = nil
						runtime.Goexit()
					}
				}
				done := make(chan struct{})
				go func() {
					defer close(done)
					_, _ = runCommand(t, t.Context(), "restore", snap, "--no-start")
				}()
				<-done
				if !strings.HasPrefix(barred, "cyfr-") || barred == "cyfr-original" {
					t.Fatalf("cut off, .env states the project %q", barred)
				}
			}
			out, err := runCommand(t, t.Context(), "restore", snap, "--no-start")
			if err != nil {
				t.Fatalf("cyfr restore answered %v\n%s", err, out)
			}
			values, err := access.ReadEnvValues(filepath.Join(dir, ".env"))
			if err != nil {
				t.Fatal(err)
			}
			own := values[access.ProjectVar]
			if !regexp.MustCompile(`^cyfr-[0-9a-f]{12}$`).MatchString(own) || cut != "" && own != barred || values[restoreBarrier] != "" || values["CYFR_BROWSER"] != "domain" {
				t.Errorf("the restored .env states the project %q and %s=%q", own, restoreBarrier, values[restoreBarrier])
			}
			if got := read(t, filepath.Join(dir, databaseAt)); got != sqliteBytes {
				t.Errorf("the database holds %q", got)
			}
			for _, call := range docker.calls {
				if strings.Contains(call, "cyfr-original") || strings.HasPrefix(call, "compose ") && !strings.HasPrefix(call, "compose -p "+own+" ") {
					t.Errorf("docker ran %s", call)
				}
			}
			if docker.marks["cyfr-original"] != original || !maps.Equal(treeAt(t, original), before) {
				t.Errorf("the original is not as it was, and the marks are %v", docker.marks)
			}
		})
	}
}

// A folder that a restore gave a project has it from the first moment on, with no
// container started, or cut off right after its bar: a copy of the folder that
// runs first is refused, and the folder itself goes on.
func TestACopyOfARestoredFolderTakesNothing(t *testing.T) {
	for _, cut := range []bool{false, true} {
		t.Run(fmt.Sprintf("cut off %v", cut), func(t *testing.T) {
			dir, _, snap, docker := emptyFolder(t)
			quietDocker(t)
			if cut {
				docker.before = func(string) {
					if _, barred := restoreBarred(filepath.Join(dir, ".env")); barred {
						docker.before = nil
						runtime.Goexit()
					}
				}
			}
			done := make(chan struct{})
			go func() {
				defer close(done)
				if _, err := runCommand(t, t.Context(), "restore", snap, "--no-start"); err != nil {
					t.Error(err)
				}
			}()
			<-done
			own := envAssignments(filepath.Join(dir, ".env"))[access.ProjectVar]
			if _, barred := restoreBarred(filepath.Join(dir, ".env")); barred != cut || !sameFolder(docker.marks[own], dir) {
				t.Fatalf("barred %v, the project %q is marked as of %q", barred, own, docker.marks[own])
			}
			other := filepath.Join(t.TempDir(), "elsewhere")
			if err := os.CopyFS(other, os.DirFS(dir)); err != nil {
				t.Fatal(err)
			}
			t.Setenv(folderVar, other)
			args := []string{"down"}
			if cut {
				args = []string{"restore", snap, "--no-start"}
			}
			before := treeAt(t, other)
			if out, err := runCommand(t, t.Context(), args...); err == nil || !strings.Contains(err.Error(), "is of the CYFR in ") {
				t.Errorf("in the copy it answered %v\n%s", err, out)
			}
			if !sameFolder(docker.marks[own], dir) || !maps.Equal(treeAt(t, other), before) {
				t.Errorf("the copy was changed, or the marks: %v", docker.marks)
			}
			t.Setenv(folderVar, dir)
			if out, err := runCommand(t, t.Context(), args...); err != nil {
				t.Errorf("in the folder itself it answered %v\n%s", err, out)
			}
		})
	}
}

// What a person declines has changed nothing: not .env, which states no project
// yet, nor whose Docker says the stack is.
func TestADeclinedChangeTakesNothing(t *testing.T) {
	for _, args := range [][]string{{"restore", "SNAPSHOT", "--no-start"}, {"access", "browser", "none", "--yes=false"}} {
		t.Run(args[0], func(t *testing.T) {
			dir, _, snap, docker := emptyFolder(t)
			quietDocker(t)
			for file, text := range map[string]string{".env": scenarioEnv, "docker-compose.yml": string(shippedCompose(t))} {
				if err := os.WriteFile(filepath.Join(dir, file), []byte(text), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			if args[0] == "access" {
				// Of a CYFR that has started before, a change is asked about.
				if err := os.MkdirAll(filepath.Join(dir, "data", "home"), 0o755); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(filepath.Join(dir, databaseAt), []byte("db"), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			before := treeAt(t, dir)
			askWith(t, true, strings.NewReader("no\n"))
			args := slices.Clone(args)
			if args[1] == "SNAPSHOT" {
				args[1] = snap
			}
			out, err := runCommand(t, t.Context(), args...)
			if said := out + fmt.Sprint(err); !strings.Contains(said, "Nothing was changed") && !strings.Contains(said, "Nothing changed") {
				t.Fatalf("it answered %v\n%s", err, out)
			}
			if after := treeAt(t, dir); !maps.Equal(after, before) {
				t.Errorf(".env is %q, was %q", after["/.env"], before["/.env"])
			}
			if len(docker.marks) != 1 || exists(filepath.Join(dir, ".cyfr", "project.json")) {
				t.Errorf("the marks are %v", docker.marks)
			}
		})
	}
}

// One computer holds one CYFR, so a restore into a folder that holds none is
// refused beside another as a first run there is, with nothing written and
// nothing of the other touched; and so is one that was cut short, and is gone on
// with once another CYFR was set up.
func TestARestoreBesideAnotherCYFRWritesNothing(t *testing.T) {
	for _, cut := range []bool{false, true} {
		t.Run(fmt.Sprintf("cut off before %v", cut), func(t *testing.T) { restoresBesideAnother(t, cut) })
	}
}

// anotherNetworks are the networks of another CYFR's stack, as Docker shows them.
func anotherNetworks() []string {
	network := func(name, subnet string) string {
		return fmt.Sprintf(`{"Labels":{%q:"cyfr-original","com.docker.compose.network":%q},"IPAM":{"Config":[{"Subnet":%q}]}}`, projectLabel, name, subnet)
	}
	return []string{network("default", "172.16.241.128/25"), network("locus", "172.16.241.0/25")}
}

func restoresBesideAnother(t *testing.T, cut bool) {
	dir, original, snap, docker := emptyFolder(t)
	if cut {
		cutOff(t, dir, snap, "cyfr-aaaaaaaaaaaa")
	}
	mine := treeAt(t, dir)
	quietDocker(t, anotherNetworks()...)
	before := treeAt(t, original)
	out, err := runCommand(t, t.Context(), "restore", snap, "--no-start")
	if err == nil || !strings.Contains(err.Error(), "this computer already has a CYFR, stopped, which Docker calls cyfr-original") || !strings.Contains(err.Error(), "nothing was changed") {
		t.Fatalf("cyfr restore answered %v\n%s", err, out)
	}
	if after := treeAt(t, dir); !maps.Equal(after, mine) || len(docker.calls) != 0 || len(docker.marks) != 1 || !maps.Equal(treeAt(t, original), before) {
		t.Errorf("the folder holds %v, docker ran %v, and the marks are %v", after, docker.calls, docker.marks)
	}
}

// What a person keeps for another stack in the folder is no restore's to
// replace.
func TestARestoreLeavesAnotherStacksFolder(t *testing.T) {
	for _, name := range []string{"docker-compose.yml", ".env"} {
		dir, _, snap, docker := emptyFolder(t)
		quietDocker(t)
		if err := os.WriteFile(filepath.Join(dir, name), []byte("# mine\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := runCommand(t, t.Context(), "restore", snap, "--no-start"); err == nil || err.Error() != noCYFR(dir).Error() || len(docker.calls) != 0 {
			t.Errorf("beside a %s of the person's, cyfr restore answered %v", name, err)
		}
	}
}

// A first run's name is the folder's own, whatever the folder is called, and is
// the folder's in Docker from then on. One that lost its .env goes on with the
// project its record names, and one at a path that another CYFR has left has a
// project of its own.
func TestTheFirstRunNamesItsProject(t *testing.T) {
	for _, before := range []string{"nothing", "its record", "another's mark of the path"} {
		s := newFirstRunScenario(t)
		docker := &markedDocker{marks: map[string]string{}}
		if before != "nothing" {
			docker.marks["cyfr-kept"] = s.project
		}
		if before == "its record" {
			recorded(t, s.project, "cyfr-kept")
		}
		useRealEngine(t, docker)
		var out strings.Builder
		if err := initProject(t.Context(), initOptions{noPull: true}, &out, &out); err != nil {
			t.Fatalf("the first run answered %v\n%s", err, out.String())
		}
		name := envAssignments(".env")[access.ProjectVar]
		if kept := before == "its record"; kept && name != "cyfr-kept" || !kept && !regexp.MustCompile(`^cyfr-[0-9a-f]{12}$`).MatchString(name) || !sameFolder(docker.marks[name], s.project) {
			t.Errorf("with %s before, the first run names its project %q, and the marks are %v", before, name, docker.marks)
		}
	}
}

// cutOff leaves the empty folder dir as a restore of snap does that is killed right
// after its bar, the project named project taken for it.
func cutOff(t *testing.T, dir, snap, project string) {
	t.Helper()
	recorded(t, dir, project)
	for _, name := range []string{access.RestoreRecord, ".env"} {
		if err := os.WriteFile(filepath.Join(dir, filepath.FromSlash(name)), barredText(t, nil, snap), 0o600); err != nil {
			t.Fatal(err)
		}
	}
}

// Whose the stack is, and whether this computer has another CYFR, a restore asks
// once more right before it replaces what CYFR holds: one that became another's
// meanwhile is left alone, and the folder is as it was.
func TestARestoreAsksWhoseTheStackIsLast(t *testing.T) {
	for _, late := range []string{"a copy has the project", "another CYFR was set up"} {
		t.Run(late, func(t *testing.T) {
			dir, original, snap, docker := emptyFolder(t)
			quietDocker(t)
			other, own := t.TempDir(), ""
			docker.before = func(string) {
				// The first call once every file of the folder is in place.
				if !exists(filepath.Join(dir, composeName)) {
					return
				}
				docker.before = nil
				own = envAssignments(filepath.Join(dir, ".env"))[access.ProjectVar]
				if late == "another CYFR was set up" {
					quietDocker(t, anotherNetworks()...)
					return
				}
				if err := os.WriteFile(filepath.Join(other, ".env"), []byte(access.ProjectVar+"="+own+"\n"), 0o600); err != nil {
					t.Error(err)
				}
				docker.marks[own] = other
			}
			before := treeAt(t, original)
			out, err := runCommand(t, t.Context(), "restore", snap, "--no-start")
			want := "is of the CYFR in " + other
			if late == "another CYFR was set up" {
				want = "this computer already has a CYFR"
			}
			if err == nil || own == "" || !strings.Contains(err.Error(), want) || !strings.HasSuffix(err.Error(), "is as it was. There is no CYFR in this folder, as before") {
				t.Fatalf("cyfr restore answered %v (of the project %q)\n%s", err, own, out)
			}
			if after := treeAt(t, dir); len(after) != 0 {
				t.Errorf("the refused restore left %v", slices.Sorted(maps.Keys(after)))
			}
			if _, barred := restoreBarred(filepath.Join(dir, ".env")); barred {
				t.Error("the refused restore left its bar")
			}
			if late != "another CYFR was set up" && docker.marks[own] != other || !maps.Equal(treeAt(t, original), before) {
				t.Errorf("the marks are %v", docker.marks)
			}
		})
	}
}

// recorded has the folder dir say that it took the project named project.
func recorded(t *testing.T, dir, project string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Join(dir, ".cyfr"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, ".cyfr", "project.json"), fmt.Appendf(nil, `{"project":%q,"folder":%q}`, project, dir), 0o600); err != nil {
		t.Fatal(err)
	}
}
