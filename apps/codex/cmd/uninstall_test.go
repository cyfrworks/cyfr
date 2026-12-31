// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"cmp"
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/scaffold"
)

// uninstallDocker stands in for docker inside the test process: it records
// each call, with the project folder written <dir>, and answers the
// project's networks, its tailnet join's network j1 among them, and its
// volumes; an image in inUse is another container's,
// one in absent is not on the machine, and every other call (the engine's
// recovery and stop) is answered with nothing, a daemon with no container
// of the project.
type uninstallDocker struct {
	dir    string
	mu     sync.Mutex
	calls  []string
	inUse  map[string]bool
	absent map[string]bool
	// noVolumes is a stack that never started, which made none; with
	// volumesLater it makes them after the uninstall's first look.
	noVolumes, volumesLater bool
	volumeLooks             int
	// refuses is what a call docker fails has in it, "" for none.
	refuses string
}

func (d *uninstallDocker) Run(ctx context.Context, c access.Call) (access.Result, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.calls = append(d.calls, strings.ReplaceAll(strings.Join(c.Args, " "), d.dir, "<dir>"))
	var res access.Result
	if d.refuses != "" && strings.Contains(strings.Join(c.Args, " "), d.refuses) {
		return access.Result{ExitCode: 1, Stderr: []byte("Error response from daemon: refused")}, errors.New("docker exited with status 1")
	}
	switch strings.Join(c.Args[:min(2, len(c.Args))], " ") {
	case "network ls":
		res.Stdout = []byte("n1\nn2\n")
		if strings.Contains(c.Args[len(c.Args)-1], "com.cyfr.access.project=") {
			res.Stdout = []byte("j1\n")
		}
	case "volume ls":
		d.volumeLooks++
		if !d.noVolumes || d.volumesLater && d.volumeLooks > 1 {
			res.Stdout = []byte("cyfr_homes\ncyfr_tailscale\n")
		}
	case "image rm":
		switch image := c.Args[2]; {
		case d.inUse[image]:
			res.ExitCode, res.Stderr = 1, []byte("Error response from daemon: conflict: unable to remove repository reference \""+image+"\" (must force) - container 0123 is using its referenced image")
		case d.absent[image]:
			res.ExitCode, res.Stderr = 1, []byte("Error response from daemon: No such image: "+image)
		}
	}
	if res.ExitCode != 0 {
		// As the engine's own runner answers a call that ended so.
		return res, fmt.Errorf("docker exited with status %d", res.ExitCode)
	}
	return res, nil
}

// uninstallScenario is two identical CYFR folders, each holding everything
// an install makes, a person's own files and links beside them, a leftover
// materialized compose file and an open Serve configuration: cyfr down runs
// in one (down) and cyfr uninstall in the other (dir), each through the
// real engine over a docker of its own in this process. This
// program sits at a path of the test's with its link onto PATH. root is the commands sudo was handed.
type uninstallScenario struct {
	t                        *testing.T
	dir, down, home, outside string
	self, link               string
	docker, downDocker       *uninstallDocker
	root                     []string
	refuseRoot               string
	// notAdministrator is the account outside the sudo and admin groups;
	// asks is sudo asking a password, whose prompt authErr refuses;
	// authenticated counts the prompts.
	notAdministrator, asks bool
	// notUbuntu is a machine other than Ubuntu 26.04, a Mac among them;
	// noTerminal is no terminal for sudo to ask at.
	notUbuntu, noTerminal bool
	// adminGroup is the administrators\' group the account is in, sudo
	// unless a test names admin, a Mac\'s.
	adminGroup string
	// installed are the packages and paths of CYFR's other parts on this
	// machine (installedParts).
	installed []string
	// byRPM is a system whose packages rpm keeps, and not dpkg.
	byRPM         bool
	authErr       error
	authenticated int
	compose       []byte
	// marks are the projects Docker marks as a folder's before the uninstall.
	marks map[string]string
}

// newUninstallScenario builds the scenario. It fails at once unless no sh,
// rm, sudo or docker can be found: PATH is one empty folder of the test's,
// every docker call goes to the in-process fake through the engine, and
// sudo's commands are recorded and applied here, in Go.
func newUninstallScenario(t *testing.T) *uninstallScenario {
	s := &uninstallScenario{t: t, dir: filepath.Join(t.TempDir(), "my-cyfr"), down: filepath.Join(t.TempDir(), "my-cyfr"), home: t.TempDir(), outside: t.TempDir(), compose: shippedCompose(t)}
	t.Setenv("PATH", t.TempDir())
	for _, program := range []string{"sh", "rm", "sudo", "docker"} {
		if found, err := exec.LookPath(program); err == nil {
			t.Fatalf("%s is reachable at %s: no test of the uninstall may run it", program, found)
		}
	}
	bin := t.TempDir()
	s.self, s.link = filepath.Join(bin, "cyfr"), filepath.Join(bin, "link", "cyfr")
	s.write(filepath.Join(s.outside, "target.txt"), "outside")
	s.fill(s.dir)
	s.fill(s.down)
	s.write(filepath.Join(s.home, ".cyfr", "version-check.json"), "{}")
	s.write(filepath.Join(s.home, ".cyfr", "other.json"), "not cyfr's")
	s.write(s.self, "program")
	if err := os.MkdirAll(filepath.Dir(s.link), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(s.self, s.link); err != nil {
		t.Fatal(err)
	}
	// Every folder of an account's, whatever names it, is the test's own.
	t.Setenv("HOME", s.home)
	t.Setenv("USERPROFILE", s.home)
	t.Setenv("APPDATA", filepath.Join(s.home, "AppData", "Roaming"))
	t.Setenv("LOCALAPPDATA", filepath.Join(s.home, "AppData", "Local"))
	s.docker = &uninstallDocker{dir: s.dir, inUse: map[string]bool{}, absent: map[string]bool{}}
	s.downDocker = &uninstallDocker{dir: s.down}

	savedSelf, savedLink := selfExecutable, usrLocalLink
	savedMachine := machine
	savedOpen, savedTerminal, savedInput := openEngine, askTerminal, askInput
	t.Cleanup(func() {
		selfExecutable, usrLocalLink = savedSelf, savedLink
		machine = savedMachine
		openEngine, askTerminal, askInput = savedOpen, savedTerminal, savedInput
	})
	machine.installed = func(pkg string) bool { return !s.byRPM && slices.Contains(s.installed, pkg) }
	machine.installedByRPM = func(pkg string) bool { return s.byRPM && slices.Contains(s.installed, pkg) }
	machine.there = func(path string) bool {
		return slices.Contains(s.installed, path) || strings.HasPrefix(path, s.home) && exists(path)
	}
	machine.groups = func(context.Context, string) []string {
		if s.notAdministrator {
			return []string{"users"}
		}
		return []string{"users", cmp.Or(s.adminGroup, "sudo")}
	}
	machine.passwordless = func() bool { return !s.asks }
	machine.supported = func() bool { return !s.notUbuntu }
	machine.terminal = func() bool { return !s.noTerminal }
	machine.authenticate = func() error {
		s.authenticated++
		return s.authErr
	}
	selfExecutable = func() (string, error) { return s.self, nil }
	usrLocalLink = s.link
	machine.apply = func(_ io.Writer, commands []string) error {
		if len(commands) != 1 {
			t.Fatalf("sudo was handed %d commands at once: %q", len(commands), commands)
		}
		c := commands[0]
		s.root = append(s.root, c)
		if s.refuseRoot != "" && strings.Contains(c, s.refuseRoot) {
			return errors.New("sudo: 3 incorrect password attempts")
		}
		if c == shellQuote([]string{"rm", "-f", "--", s.link}) {
			return os.Remove(s.link)
		}
		t.Fatalf("sudo was handed %q, which no step of the uninstall runs", c)
		return nil
	}
	machine.forget = func() {}
	askTerminal = func() bool { return false }
	return s
}

// fill makes dir one of the scenario's CYFR folders: the same files, links
// and modes every time.
func (s *uninstallScenario) fill(dir string) {
	s.t.Helper()
	for name, data := range map[string]string{
		"docker-compose.yml":                string(s.compose),
		"Caddyfile":                         "",
		".env":                              "CYFR_BROWSER=none\n",
		".env.example":                      "CYFR_BROWSER=\n",
		".env.locus.example":                "",
		"keeper.seccomp.json":               "{}",
		aGuide:                              "# guide\n",
		"LICENSE":                           "",
		"LICENSES/Apache-2.0.txt":           "",
		"wit/cyfr/a.wit":                    "package cyfr:a;\n",
		"wit/cyfr/mine.wit":                 "package mine:own;\n",
		".gitignore":                        projectGitignore + "# the person's own line\n",
		".cyfr/access/journal.json":         "{}",
		".cyfr/compose.resolved.orphan.yml": "services: {}\n",
		".cyfr/tailscale-serve/serve.json":  `{"TCP":{"443":{"HTTPS":true}},"Web":{"cyfr:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:4000"}}}}}`,
		"notes/mine.md":                     "# the person's own notes\n",
		"data/home/home.db":                 "db",
		"data/teller/keyring.json":          "{}",
		"backups/x/db":                      "db",
		"personal-document.txt":             "not CYFR's",
	} {
		s.write(filepath.Join(dir, name), data)
	}
	for name, target := range map[string]string{
		"a-link-to-a-file":   filepath.Join(s.outside, "target.txt"),
		"a-link-to-a-folder": s.outside,
		"a-dangling-link":    filepath.Join(s.outside, "gone"),
		"notes/shared":       s.outside,
	} {
		if err := os.Symlink(target, filepath.Join(dir, name)); err != nil {
			s.t.Fatal(err)
		}
	}
}

// appData is the CYFR app's own data in the scenario's account, with a file in
// it.
func (s *uninstallScenario) appData() string {
	s.t.Helper()
	local, err := machine.localData()
	if err != nil || !strings.HasPrefix(local, s.home+string(filepath.Separator)) {
		s.t.Fatalf("this account's data is in %q (%v), not the test's own %s", local, err, s.home)
	}
	data := filepath.Join(local, "run.cyfr.app")
	s.write(filepath.Join(data, "device.pub"), "a key")
	return data
}

// both writes data at name in each of the two folders.
func (s *uninstallScenario) both(name, data string) {
	s.write(filepath.Join(s.dir, name), data)
	s.write(filepath.Join(s.down, name), data)
}

func (s *uninstallScenario) write(path, data string) {
	s.t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0755); err != nil {
		s.t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(data), 0644); err != nil {
		s.t.Fatal(err)
	}
}

// runDown is cyfr down in the down folder.
func (s *uninstallScenario) runDown() {
	s.t.Helper()
	s.t.Chdir(s.down)
	openRealEngine(s.downDocker)
	var out bytes.Buffer
	if err := runDown(context.Background(), &out); err != nil {
		s.t.Fatalf("cyfr down answered %v\n%s", err, out.String())
	}
}

// run is cyfr uninstall in the scenario's folder.
func (s *uninstallScenario) run(yes bool) (string, error) {
	s.t.Helper()
	s.t.Chdir(s.dir)
	marks := map[string]string{}
	maps.Copy(marks, s.marks)
	openRealEngine(&markedDocker{marks: marks, under: s.docker})
	var out bytes.Buffer
	err := runUninstall(context.Background(), &out, yes)
	return out.String(), err
}

// openRealEngine has every command open the access engine itself, over d.
func openRealEngine(d access.Docker) {
	d = marked(d)
	openEngine = func(dir string) (stackEngine, error) {
		e, err := access.Open(dir, d)
		if err != nil {
			return nil, err
		}
		return e, nil
	}
}

// listing is every entry under dir by its path in dir, read through no
// link: its kind, size, every mode bit, owner, a file's content digest and
// a link's target.
func listing(t *testing.T, dir string) map[string]string {
	t.Helper()
	entries := map[string]string{}
	err := filepath.WalkDir(dir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		info, err := os.Lstat(path)
		if err != nil {
			return err
		}
		entry := fmt.Sprintf("%s %d %s", info.Mode(), info.Size(), fileOwner(info))
		switch {
		case info.Mode().IsRegular():
			data, err := os.ReadFile(path)
			if err != nil {
				return err
			}
			entry += fmt.Sprintf(" sha256:%x", sha256.Sum256(data))
		case info.Mode()&fs.ModeSymlink != 0:
			target, err := os.Readlink(path)
			if err != nil {
				return err
			}
			entry += " -> " + target
		}
		rel, err := filepath.Rel(dir, path)
		if err != nil {
			return err
		}
		entries[rel] = entry
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return entries
}

func exists(path string) bool {
	_, err := os.Lstat(path)
	return err == nil
}

func (s *uninstallScenario) images() []string {
	path := filepath.Join(s.t.TempDir(), "docker-compose.yml")
	s.write(path, string(s.compose))
	return imagesFromCompose(path, access.HeadProfiles())
}

// volumeCall is the uninstall's one look at the stack's volumes, before
// its plan is shown: the volumes are kept.
func (s *uninstallScenario) volumeCall() string {
	return "volume ls -q --filter label=com.docker.compose.project=" + projectName(s.dir)
}

// ownCalls are the docker calls the uninstall makes after the stop: its
// networks, the tailnet join's among them, and images removed, its volumes
// listed and kept.
func (s *uninstallScenario) ownCalls() []string {
	label := "label=com.docker.compose.project=" + projectName(s.dir)
	calls := []string{"network ls -q --filter " + label, "network ls -q --filter label=com.cyfr.access.project=" + projectName(s.dir), "network rm n1 n2 j1"}
	for _, image := range s.images() {
		calls = append(calls, "image rm "+image)
	}
	return append(calls, "volume ls -q --filter "+label)
}

// The uninstall stops the stack as cyfr down does and removes nothing else
// from the folder: two identical folders, cyfr down run in one and cyfr
// uninstall in the other, list the same afterwards, entry for entry, and
// the uninstall's docker calls are cyfr down's followed by its own. Away
// from the user folder, at it, at it through a link, with ~/.cyfr a link
// into the folder's data, with the program inside the folder, and with the
// program a link in the folder to one outside it. The program or its link
// stays when the folder holds it or its target, and is named. ~/.cyfr
// outside the folder loses the record of the newest release alone, and is
// named with its removal; one the folder holds is the folder's.
func TestUninstallStopsAsDownDoesAndRemovesNothingElseFromTheFolder(t *testing.T) {
	for _, place := range []string{"away from the user folder", "at the user folder", "at the user folder through a link", "with ~/.cyfr a link into the folder's data", "with the program inside the folder", "with the program a link in the folder to one outside it"} {
		t.Run(place, func(t *testing.T) {
			s := newUninstallScenario(t)
			home := s.home
			gone := []string{s.self, s.link}
			var stays []string
			root := []string{shellQuote([]string{"rm", "-f", "--", s.link})}
			switch place {
			case "at the user folder", "at the user folder through a link":
				s.both(".cyfr/other.json", "{}")
				s.both(".cyfr/version-check.json", "{}")
				home = s.dir
				if place == "at the user folder through a link" {
					home = filepath.Join(t.TempDir(), "home-link")
					if err := os.Symlink(s.dir, home); err != nil {
						t.Fatal(err)
					}
				}
			case "with ~/.cyfr a link into the folder's data":
				s.both("data/other.json", "{}")
				s.both("data/version-check.json", "{}")
				home = t.TempDir()
				if err := os.Symlink(filepath.Join(s.dir, "data"), filepath.Join(home, ".cyfr")); err != nil {
					t.Fatal(err)
				}
			case "with the program inside the folder":
				s.both("bin/cyfr", "program")
				s.self = filepath.Join(s.dir, "bin", "cyfr")
				if err := os.Remove(s.link); err != nil {
					t.Fatal(err)
				}
				if err := os.Symlink(s.self, s.link); err != nil {
					t.Fatal(err)
				}
				stays, gone, root = []string{s.self, s.link}, nil, nil
			case "with the program a link in the folder to one outside it":
				for _, dir := range []string{s.dir, s.down} {
					if err := os.MkdirAll(filepath.Join(dir, "bin"), 0755); err != nil {
						t.Fatal(err)
					}
					if err := os.Symlink(s.self, filepath.Join(dir, "bin", "cyfr")); err != nil {
						t.Fatal(err)
					}
				}
				stays, gone = []string{filepath.Join(s.dir, "bin", "cyfr"), s.self}, []string{s.link}
				selfExecutable = func() (string, error) { return stays[0], nil }
			}
			t.Setenv("HOME", home)
			t.Setenv("USERPROFILE", home)
			// ~/.cyfr loses the record, so a Mac, whose folder's size is
			// its entries', lists its size changed: it is compared without.
			homeListing := func() map[string]string {
				l := listing(t, s.home)
				if home == s.home {
					delete(l, ".cyfr/version-check.json")
					fields := strings.Fields(l[".cyfr"])
					l[".cyfr"] = strings.Join(slices.Delete(fields, 1, 2), " ")
				}
				return l
			}
			homeBefore := homeListing()
			s.runDown()
			out, err := s.run(true)
			if err != nil {
				t.Fatalf("cyfr uninstall answered %v\n%s", err, out)
			}
			folder, downs := listing(t, s.dir), listing(t, s.down)
			// Each folder's record of its project names the folder itself.
			record := filepath.Join(".cyfr", "project.json")
			if folder[record] == "" || downs[record] == "" {
				t.Errorf("a folder has no record of its project: %q and %q", folder[record], downs[record])
			}
			delete(folder, record)
			delete(downs, record)
			if !maps.Equal(folder, downs) {
				t.Errorf("the folder after cyfr uninstall differs from the one after cyfr down:\nuninstall %v\ndown      %v", folder, downs)
			}
			if got := homeListing(); !maps.Equal(got, homeBefore) {
				t.Errorf("the scenario's home changed:\nbefore %v\nafter  %v", homeBefore, got)
			}
			if want := append(append([]string{s.volumeCall()}, s.downDocker.calls...), s.ownCalls()...); !slices.Equal(s.docker.calls, want) {
				t.Errorf("docker ran\n%s\nwant its look at the volumes, cyfr down's calls, then the uninstall's own\n%s", strings.Join(s.docker.calls, "\n"), strings.Join(want, "\n"))
			}
			if !slices.Equal(s.root, root) {
				t.Errorf("sudo ran %q, want %q", s.root, root)
			}
			for _, path := range gone {
				if exists(path) {
					t.Errorf("%s is still there", path)
				}
			}
			for _, path := range stays {
				if !exists(path) {
					t.Errorf("%s is gone, though the folder holds it or its target", path)
				}
			}
			want := "CYFR is uninstalled. Left as they were:\n  every file in " + s.dir + ", CYFR's data among them, which this command removes:\n    " + folderRemoval(s.dir) + "\n"
			if place == "with the program inside the folder" {
				want += "  " + s.self + ", " + s.link + ", which resolve into that folder\n"
			} else if place == "with the program a link in the folder to one outside it" {
				want += "  " + stays[0] + ", which resolve into that folder\n"
			}
			if !exists(filepath.Join(home, ".cyfr", "other.json")) {
				t.Errorf("the other file in %s is gone", home)
			}
			if home == s.home {
				want += "  whatever else is in " + s.home + "/.cyfr\n"
			}
			want += "  the stack's volumes, which this command removes:\n    docker volume rm 'cyfr_homes' 'cyfr_tailscale'\n"
			if !strings.HasSuffix(out, want) {
				t.Errorf("cyfr uninstall ended\n%s\nwant it to end\n%s", out, want)
			}
		})
	}
}

// Without a terminal and --yes, and answered no, nothing is stopped or
// removed.
func TestUninstallRemovesNothingUnconfirmed(t *testing.T) {
	s := newUninstallScenario(t)
	before := listing(t, s.dir)
	_, err := s.run(false)
	if err == nil || err.Error() != "Nothing was removed: there is no terminal to confirm the uninstall on. Run it again with --yes to uninstall, or at a terminal" {
		t.Fatalf("cyfr uninstall with no terminal answered %v", err)
	}
	s.nothingRemoved(before)

	askWith(t, true, strings.NewReader("no\n"))
	out, err := s.run(false)
	if err != nil || !strings.HasSuffix(out, "Uninstall CYFR? (yes/no) [no]: Nothing was removed.\n") {
		t.Fatalf("cyfr uninstall answered no answered %v\n%s", err, out)
	}
	s.nothingRemoved(before)
}

func (s *uninstallScenario) nothingRemoved(before map[string]string) {
	s.t.Helper()
	// Its one look at the volumes, before the plan, changes nothing.
	if calls := slices.DeleteFunc(slices.Clone(s.docker.calls), func(c string) bool { return c == s.volumeCall() }); len(calls) != 0 {
		s.t.Errorf("cyfr uninstall ran docker:\n%s", strings.Join(calls, "\n"))
	}
	if len(s.root) != 0 {
		s.t.Errorf("sudo ran %q", s.root)
	}
	if got := listing(s.t, s.dir); !maps.Equal(got, before) {
		s.t.Errorf("the folder changed:\nbefore %v\nafter  %v", before, got)
	}
	for _, path := range []string{s.self, s.link, filepath.Join(s.home, ".cyfr", "other.json")} {
		if !exists(path) {
			s.t.Errorf("%s is gone", path)
		}
	}
}

// A failure says what is gone and what is still here.
func TestUninstallSaysWhatIsGoneWhenAStepFails(t *testing.T) {
	s := newUninstallScenario(t)
	s.refuseRoot = "'-f'"
	_, err := s.run(true)
	want := "cyfr uninstall stopped: removing the link " + s.link + " failed (sudo: 3 incorrect password attempts). Already removed: the stack's containers. Every file in " + s.dir + " is still here, so 'cyfr up' starts the stack again. Run 'cyfr uninstall' again to finish."
	if err == nil || err.Error() != want {
		t.Fatalf("a refused link removal answered %v, want %q", err, want)
	}
	if !exists(s.self) || !exists(filepath.Join(s.home, ".cyfr", "other.json")) {
		t.Error("the program or its files went after the failure")
	}
}

// Its root steps take the machine's one order. An account outside the sudo
// and admin groups is refused before anything is shown or asked, with the
// link's command as one sudo line for whoever administers the machine; a refused password, asked after the question
// and before the stack stops, changes nothing; an accepted one comes after
// the sentence, once, before every root command. The sentence names Ubuntu
// on Ubuntu 26.04 alone, and with no terminal for sudo nothing is
// announced.
func TestUninstallChecksTheAccountAndThePasswordFirst(t *testing.T) {
	t.Run("outside the groups", func(t *testing.T) {
		s := newUninstallScenario(t)
		s.notAdministrator = true
		before := listing(t, s.dir)
		out, err := s.run(true)
		if err == nil || err.Error() != "Nothing was changed. Run `cyfr uninstall` again once they have" {
			t.Fatalf("cyfr uninstall answered %v\n%s", err, out)
		}
		want := "Your account, " + currentAccount(t) + ", is not in the sudo or admin group, so CYFR does not run commands as root for it. Whoever administers this machine can run this for you:\n" +
			"  sudo sh -c " + shellQuote([]string{linkRemoval()}) + "\n"
		if out != want {
			t.Errorf("cyfr uninstall printed:\n%s\nwant:\n%s", out, want)
		}
		s.nothingRemoved(before)
		if s.authenticated != 0 {
			t.Errorf("sudo asked %d times", s.authenticated)
		}
	})
	t.Run("the password refused", func(t *testing.T) {
		s := newUninstallScenario(t)
		s.asks, s.authErr = true, errors.New("exit status 1")
		plan, _ := s.plan()
		before := listing(t, s.dir)
		out, err := s.run(true)
		if err == nil || err.Error() != "The password was not accepted, so nothing was changed. Run `cyfr uninstall` again to try again" {
			t.Fatalf("cyfr uninstall answered %v\n%s", err, out)
		}
		if want := plan + passwordSentence; out != want || s.authenticated != 1 {
			t.Errorf("sudo asked %d times; printed:\n%s\nwant:\n%s", s.authenticated, out, want)
		}
		s.nothingRemoved(before)
	})
	t.Run("the password accepted", func(t *testing.T) {
		s := newUninstallScenario(t)
		s.asks = true
		plan, removed := s.plan()
		out, err := s.run(true)
		if err != nil {
			t.Fatalf("cyfr uninstall answered %v\n%s", err, out)
		}
		if want := plan + passwordSentence + removed; out != want || s.authenticated != 1 {
			t.Errorf("sudo asked %d times; printed:\n%s\nwant:\n%s", s.authenticated, out, want)
		}
		if !slices.Equal(s.root, []string{linkRemoval()}) {
			t.Errorf("sudo ran %q", s.root)
		}
	})
	// An install.sh install on a Mac has the link onto PATH: sudo's
	// sentence names no system there.
	t.Run("a Mac", func(t *testing.T) {
		s := newUninstallScenario(t)
		s.asks, s.notUbuntu, s.adminGroup = true, true, "admin"
		plan, removed := s.plan()
		out, err := s.run(true)
		if err != nil {
			t.Fatalf("cyfr uninstall answered %v\n%s", err, out)
		}
		want := plan + "This machine will now ask for your password: the one you log in to it with.\n" + removed
		if out != want || s.authenticated != 1 {
			t.Errorf("sudo asked %d times; printed:\n%s\nwant:\n%s", s.authenticated, out, want)
		}
	})
	// With --yes, no terminal and sudo needing a password, nothing is
	// announced and nothing removed: the uninstall is to run at a terminal.
	t.Run("no terminal", func(t *testing.T) {
		s := newUninstallScenario(t)
		s.asks, s.noTerminal = true, true
		plan, _ := s.plan()
		before := listing(t, s.dir)
		out, err := s.run(true)
		if err == nil || err.Error() != "sudo needs your password and there is no terminal for it to ask at, so nothing was changed. Run `cyfr uninstall` at a terminal" {
			t.Fatalf("cyfr uninstall answered %v\n%s", err, out)
		}
		if out != plan || s.authenticated != 0 {
			t.Errorf("sudo asked %d times; printed:\n%s\nwant:\n%s", s.authenticated, out, plan)
		}
		s.nothingRemoved(before)
	})
}

// plan is what the uninstall shows before it asks, and what a whole run
// of the scenario as made prints after it: each removal, then what is
// left.
func (s *uninstallScenario) plan() (shown, removed string) {
	s.t.Helper()
	s.t.Chdir(s.dir)
	p, err := readUninstallPlan()
	if err != nil {
		s.t.Fatal(err)
	}
	p.volumes = []string{"cyfr_homes", "cyfr_tailscale"}
	var b strings.Builder
	p.show(&b)
	removed = "Stopping the CYFR server...\nRemoved the stack's containers.\nRemoved the link " + s.link + ".\nRemoved the stack's networks.\nRemoved the stack's images.\nRemoved this program.\nRemoved this program's record of the newest release.\n" +
		p.left(p.volumes)
	return b.String(), removed
}

// Only a CYFR the first run made is uninstalled: a folder with an unrelated
// compose project, which holds none of the files CYFR's release lays down,
// is refused as one that holds no CYFR, with nothing stopped or removed.
func TestUninstallRefusesWhatIsNotACYFR(t *testing.T) {
	s := newUninstallScenario(t)
	s.write(filepath.Join(s.dir, ".env"), "OTHER=1\n")
	if err := os.Remove(filepath.Join(s.dir, scaffold.KeeperProfile)); err != nil {
		t.Fatal(err)
	}
	before := listing(t, s.dir)
	_, err := s.run(true)
	if want := noCYFR(s.dir); err == nil || err.Error() != want.Error() {
		t.Fatalf("cyfr uninstall answered %v, want %q", err, want)
	}
	s.nothingRemoved(before)
}

// A first run not finished, its .env not yet saying how CYFR is reached or
// not yet written, is taken off as a finished one is: its plan shows the
// stack and the images its compose file names, the stack is stopped, and
// its networks, images and this program go.
func TestUninstallTakesOffAFirstRunNotFinished(t *testing.T) {
	for _, env := range []string{"a .env that does not say how CYFR is reached", "no .env"} {
		t.Run(env, func(t *testing.T) {
			s := newUninstallScenario(t)
			own := s.ownCalls()
			if env == "no .env" {
				s.marks = map[string]string{projectName(s.dir): s.dir}
				recorded(t, s.dir, projectName(s.dir))
				if err := os.Remove(filepath.Join(s.dir, ".env")); err != nil {
					t.Fatal(err)
				}
			} else {
				s.write(filepath.Join(s.dir, ".env"), "CYFR_PORT=4000\n")
			}
			out, err := s.run(true)
			if err != nil {
				t.Fatalf("cyfr uninstall answered %v\n%s", err, out)
			}
			plan := "  the CYFR stack of " + s.dir + ": its containers and networks, and the images " + strings.Join(s.images(), ", ") + "\n"
			if !strings.HasPrefix(out, "cyfr uninstall removes:\n"+plan) || !strings.Contains(out, "CYFR is uninstalled.") {
				t.Errorf("cyfr uninstall said\n%s\nwant the plan's first line\n%s", out, plan)
			}
			if !slices.Equal(s.docker.calls[len(s.docker.calls)-len(own):], own) {
				t.Errorf("docker ran\n%s\nwant it to end on the uninstall's own calls\n%s", strings.Join(s.docker.calls, "\n"), strings.Join(own, "\n"))
			}
			if exists(s.self) {
				t.Errorf("this program, %s, is still there", s.self)
			}
		})
	}
}

// The volumes a stack made by the end, after the plan looked, are named
// at the end: the ending looks again.
func TestUninstallEndingNamesTheVolumesThereAtTheEnd(t *testing.T) {
	s := newUninstallScenario(t)
	s.docker.noVolumes, s.docker.volumesLater = true, true
	out, err := s.run(true)
	if err != nil {
		t.Fatalf("cyfr uninstall answered %v\n%s", err, out)
	}
	plan, ending, _ := strings.Cut(out, "CYFR is uninstalled.")
	if strings.Contains(plan, "volumes") || !strings.Contains(ending, "  the stack's volumes, which this command removes:\n    docker volume rm 'cyfr_homes' 'cyfr_tailscale'\n") {
		t.Errorf("cyfr uninstall did not name, at its end alone, the volumes there then:\n%s", out)
	}
}

// Run through the docker group (groupRunning), the uninstall's volume
// command, bare docker, is said to need a new login: this terminal's
// docker is refused until then.
func TestUninstallThroughTheDockerGroupSaysTheVolumesNeedANewLogin(t *testing.T) {
	saved := groupRunning
	t.Cleanup(func() { groupRunning = saved })
	groupRunning = true
	s := newUninstallScenario(t)
	out, err := s.run(true)
	if err != nil {
		t.Fatalf("cyfr uninstall answered %v\n%s", err, out)
	}
	if want := "  the stack's volumes, which this command removes once you log in again (the docker group applies from your next login):\n    docker volume rm 'cyfr_homes' 'cyfr_tailscale'\n"; !strings.Contains(out, want) {
		t.Errorf("cyfr uninstall through the docker group printed\n%s\nwant\n%s", out, want)
	}
}

// A stack that never started made no volumes, and neither the plan nor
// the ending names any: they say what Docker holds of the stack.
func TestUninstallNamesNoVolumesWhereTheStackHasNone(t *testing.T) {
	s := newUninstallScenario(t)
	s.docker.noVolumes = true
	out, err := s.run(true)
	if err != nil || !strings.Contains(out, "CYFR is uninstalled.") {
		t.Fatalf("cyfr uninstall answered %v\n%s", err, out)
	}
	if strings.Contains(out, "volumes") {
		t.Errorf("cyfr uninstall named the stack's volumes, which it has none of:\n%s", out)
	}
}

// An image another container uses stays and is said, and one that is not on
// the machine is no failure.
func TestUninstallKeepsAnImageInUse(t *testing.T) {
	s := newUninstallScenario(t)
	images := s.images()
	s.docker.inUse[images[0]] = true
	s.docker.absent[images[1]] = true
	out, err := s.run(true)
	if err != nil {
		t.Fatalf("cyfr uninstall answered %v\n%s", err, out)
	}
	if line := "The image " + images[0] + " stays: another container uses it.\n"; !strings.Contains(out, line) {
		t.Errorf("the output lacks %q:\n%s", line, out)
	}
}

// removes is the ending of a part that one command removes.
func removes(command string) string { return ", which this command removes:\n    " + command + "\n" }

// What else of CYFR's a computer holds, the CYFR app with its own data and
// what shows CYFR on a machine's screen, is never removed: the plan names each
// as it is left, and the ending says how each is removed, by the Homebrew that
// installed it where one did, and what stops working without it. A computer
// that holds none is told of none.
func TestUninstallLeavesAndNamesTheInstalledParts(t *testing.T) {
	for name, c := range map[string]struct {
		system    string
		installed []string
		byRPM     bool
		data      bool
		parts     [][2]string
	}{
		"none": {"linux", nil, false, false, nil},
		"Linux, whole": {"linux", []string{"/etc/systemd/system/cyfr-screen.service", "cyfr"}, false, true, [][2]string{
			{"this machine's screen service, cyfr-screen", removes("sudo sh -c 'systemctl disable --now cyfr-screen; rm -f /etc/systemd/system/cyfr-screen.service; systemctl daemon-reload; systemctl enable --now getty@tty1'")},
			{"the CYFR app, the package cyfr", removes("sudo apt-get remove cyfr")},
		}},
		"Linux, by rpm": {"linux", []string{"cyfr"}, true, false, [][2]string{
			{"the CYFR app, the package cyfr", removes("sudo dnf remove cyfr")},
		}},
		"a Mac": {"darwin", []string{"/Applications/CYFR.app"}, false, true, [][2]string{
			{"the CYFR app, /Applications/CYFR.app", removes("rm -rf -- '/Applications/CYFR.app'")},
		}},
		"a Mac, by Homebrew": {"darwin", []string{"/Applications/CYFR.app", "/opt/homebrew/Caskroom/cyfr"}, false, false, [][2]string{
			{"the CYFR app, which Homebrew in /opt/homebrew installed", removes("/opt/homebrew/bin/brew uninstall --cask cyfr")},
		}},
		"an Intel Mac, by Homebrew": {"darwin", []string{"/Applications/CYFR.app", "/usr/local/Caskroom/cyfr"}, false, false, [][2]string{
			{"the CYFR app, which Homebrew in /usr/local installed", removes("/usr/local/bin/brew uninstall --cask cyfr")},
		}},
		"Windows": {"windows", nil, false, true, nil},
	} {
		t.Run(name, func(t *testing.T) {
			s := newUninstallScenario(t)
			machine.system = func() string { return c.system }
			s.installed, s.byRPM = c.installed, c.byRPM
			if c.system == "windows" {
				local, err := machine.localData()
				if err != nil {
					t.Fatal(err)
				}
				app := filepath.Join(local, "CYFR", "prism.exe")
				s.write(app, "the app")
				c.parts = append(c.parts, [2]string{"the CYFR app, " + app, ", which you remove in Windows' Settings, under Apps, Installed apps\n"})
			}
			if c.data {
				data := s.appData()
				part := [2]string{"the CYFR app's own data and its key, in " + data, ". Without it, this computer is a new device to the account signed in to the app, and to each CYFR that let it in by that key, where somebody has to let it in again. This command removes it:\n    " + removal(data, false) + "\n"}
				if c.system == "linux" {
					c.parts = append(c.parts, [2]string{"the CYFR app's key, \"CYFR: this device's key\" in this desktop's keyring", ", which you remove in the desktop's own app for passwords and keys. Without it, this computer is a new device to the account signed in to the app, and to each CYFR that let it in by that key, where somebody has to let it in again.\n"})
					part = [2]string{"the CYFR app's own data, in " + data, removes(removal(data, false))}
				}
				c.parts = append(c.parts, part)
			}
			parts := installedParts(c.system, machine.there)
			if len(parts) != len(c.parts) {
				t.Fatalf("the computer holds %v, want %v", parts, c.parts)
			}
			p := &uninstallPlan{dir: s.dir, parts: parts}
			var plan strings.Builder
			p.show(&plan)
			left := p.left(nil)
			for i, want := range c.parts {
				if got := parts[i].ending(); got != "  "+want[0]+want[1] {
					t.Errorf("part %d ends as %q, want %q", i, got, want)
				}
				if removes, stays, _ := strings.Cut(plan.String(), "It leaves, as they are:\n"); strings.Contains(removes, want[0]) || !strings.Contains(stays, "  "+want[0]+"\n") {
					t.Errorf("the plan does not leave %q:\n%s", want[0], plan.String())
				}
				if !strings.Contains(left, "  "+want[0]+want[1]) {
					t.Errorf("the ending lacks %q:\n%s", want, left)
				}
			}
			if c.parts == nil && strings.Contains(plan.String()+left, "CYFR app") {
				t.Errorf("a computer with no other part is told of one:\n%s%s", plan.String(), left)
			}
		})
	}
}

// A whole uninstall on a machine that holds the app and its data runs no
// command of theirs, and says how each is removed.
func TestUninstallTouchesNoInstalledPart(t *testing.T) {
	s := newUninstallScenario(t)
	s.installed = []string{appPackage}
	data := s.appData()
	out, err := s.run(true)
	if err != nil {
		t.Fatalf("cyfr uninstall answered %v\n%s", err, out)
	}
	if !slices.Equal(s.root, []string{linkRemoval()}) {
		t.Errorf("sudo ran %q, want the link's removal alone", s.root)
	}
	if !exists(filepath.Join(data, "device.pub")) {
		t.Error("the app's data is gone")
	}
	if !strings.Contains(out, "sudo apt-get remove cyfr\n") || !strings.Contains(out, removal(data, false)) {
		t.Errorf("the uninstall did not say how the parts are removed:\n%s", out)
	}
}

// How the parts are removed is said where the uninstall had nothing to remove,
// and where a step of it failed: there without the folder's and the volumes'
// removals, whose stack may still run.
func TestTheInstalledPartsAreNamedWhateverBecameOfTheUninstall(t *testing.T) {
	const app = "  the CYFR app, the package cyfr, which this command removes:\n    sudo apt-get remove cyfr\n"
	parts := func(t *testing.T, s *uninstallScenario) string {
		s.installed = []string{appPackage}
		key := filepath.Join(s.home, ".cyfr", "device", "holder.json")
		s.write(key, "{}")
		return fileRemoval(key) + "\n"
	}
	t.Run("nothing to remove", func(t *testing.T) {
		s := newUninstallScenario(t)
		key := parts(t, s)
		t.Setenv(folderVar, filepath.Join(t.TempDir(), "cyfr"))
		bundle := filepath.Join(t.TempDir(), "CYFR.app")
		s.self = filepath.Join(bundle, "Contents", "Resources", "cyfr")
		s.write(s.self, "the app's cyfr")
		openRealEngine(s.docker)
		askInput = noInput{t}
		out, err := runCommand(t, t.Context(), "uninstall")
		if err != nil || !strings.Contains(out, "cyfr uninstall finds nothing here to remove.\nLeft as they were:\n") || !strings.Contains(out, app) || !strings.Contains(out, key) {
			t.Errorf("cyfr uninstall answered %v\n%s", err, out)
		}
	})
	for _, step := range []string{"stopping the stack", "removing this program"} {
		t.Run(step+" fails", func(t *testing.T) {
			s := newUninstallScenario(t)
			key := parts(t, s)
			if step == "removing this program" {
				saved := removeProgram
				t.Cleanup(func() { removeProgram = saved })
				removeProgram = func(string) error { return errors.New("the disk is read only") }
			} else {
				s.docker.refuses = "ps "
			}
			out, err := s.run(true)
			if err == nil || !strings.HasPrefix(err.Error(), "cyfr uninstall stopped: "+step) {
				t.Fatalf("cyfr uninstall answered %v\n%s", err, out)
			}
			if !strings.Contains(out, app) || !strings.Contains(out, key) {
				t.Errorf("a failed uninstall does not say how the parts are removed:\n%s", out)
			}
			if strings.Contains(out, folderRemoval(s.dir)) || strings.Contains(out, "docker volume rm") {
				t.Errorf("a failed uninstall says how CYFR's data is removed:\n%s", out)
			}
		})
	}
}

// Windows removes no program that runs: the uninstall does the rest, says that
// this program is still there and the command that removes it once it ended,
// and is no failure.
func TestAProgramWindowsKeepsWhileItRunsIsNamedAtTheEnd(t *testing.T) {
	s := newUninstallScenario(t)
	machine.system = func() string { return "windows" }
	saved := removeProgram
	t.Cleanup(func() { removeProgram = saved })
	removeProgram = func(path string) error { return &fs.PathError{Op: "remove", Path: path, Err: fs.ErrPermission} }
	out, err := s.run(true)
	if err != nil {
		t.Fatalf("cyfr uninstall answered %v\n%s", err, out)
	}
	if want := "Windows keeps a program while it runs, so this one, " + s.self + ", is still there. Once this command has ended, this one removes it:\n    " + removal(s.self, false) + "\n"; !strings.HasSuffix(out, want) || strings.Contains(out, "Removed this program.") {
		t.Errorf("cyfr uninstall ended\n%s\nwant\n%s", out, want)
	}
	if !exists(s.self) || exists(filepath.Join(s.home, ".cyfr", "version-check.json")) {
		t.Error("the program is gone, or its record of the newest release is still there")
	}
}

// appLayouts are where a cyfr lies inside the CYFR app, on each system, with
// the app's own program beside it: the app's folder, then cyfr in it.
func appLayouts(t *testing.T) map[string][2]string {
	t.Helper()
	at := map[string][2]string{}
	for name, l := range map[string][3]string{
		"a Mac":   {"CYFR.app", "Contents/Resources/cyfr", "Contents/MacOS/CYFR"},
		"Windows": {"cyfr-desktop", "resources/cyfr.exe", "CYFR.exe"},
		"Linux":   {"cyfr", "resources/cyfr", "CYFR"},
	} {
		app := filepath.Join(resolvedPath(t, t.TempDir()), l[0])
		cyfr := filepath.Join(app, filepath.FromSlash(l[1]))
		for path, data := range map[string]string{cyfr: "the app's cyfr", filepath.Join(app, filepath.FromSlash(l[2])): "the app"} {
			if err := errors.Join(os.MkdirAll(filepath.Dir(path), 0o755), os.WriteFile(path, []byte(data), 0o755)); err != nil {
				t.Fatal(err)
			}
		}
		at[name] = [2]string{app, cyfr}
	}
	return at
}

// A cyfr inside the CYFR app stays with it, run by its own path or by a link:
// the uninstall takes off the stack, and neither that program nor its link.
func TestUninstallLeavesTheCyfrInsideAnApp(t *testing.T) {
	for name, at := range appLayouts(t) {
		for _, byLink := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s, by a link %v", name, byLink), func(t *testing.T) {
				s := newUninstallScenario(t)
				app, cyfr := at[0], at[1]
				if err := errors.Join(os.Remove(s.link), os.Symlink(cyfr, s.link)); err != nil {
					t.Fatal(err)
				}
				s.self = cyfr
				if byLink {
					s.self = s.link
				}
				out, err := s.run(true)
				if err != nil {
					t.Fatalf("cyfr uninstall answered %v\n%s", err, out)
				}
				line := "  this program, " + s.self + ", inside the CYFR app at " + app + ", which goes with the app\n"
				if strings.Count(out, line) != 2 || strings.Contains(out, "Removed this program.") {
					t.Errorf("cyfr uninstall does not leave %q:\n%s", line, out)
				}
				if !exists(cyfr) || !exists(s.link) || len(s.root) != 0 {
					t.Errorf("the app's cyfr or its link is gone; root ran %q", s.root)
				}
			})
		}
	}
}

// A cyfr the package records name as a package's never removes itself,
// reached by its own path or by a link: the uninstall removes what it owns,
// the link in /usr/local/bin among it, and leaves the program, naming the
// package's tool. Where the records cannot answer it stays too, saying why;
// one no package installed goes.
func TestUninstallLeavesAPackagesProgramToThePackage(t *testing.T) {
	for _, c := range []struct {
		name   string
		byLink bool
		dpkg   string // "owns", "says no" or "fails"
	}{
		{"the package's, by its own path", false, "owns"},
		{"the package's, by a link", true, "owns"},
		{"records that fail", false, "fails"},
		{"an install script's", false, "says no"},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newUninstallScenario(t)
			switch c.dpkg {
			case "owns":
				standInDpkg(t, map[string]string{s.self: "cyfr-other"}, false)
			case "says no":
				standInDpkg(t, nil, false)
			case "fails":
				standInDpkg(t, nil, true)
			}
			runs := s.self
			if c.byLink {
				runs = filepath.Join(t.TempDir(), "cyfr")
				if err := os.Symlink(s.self, runs); err != nil {
					t.Fatal(err)
				}
				selfExecutable = func() (string, error) { return runs, nil }
			}
			out, err := s.run(true)
			if err != nil {
				t.Fatalf("cyfr uninstall answered %v\n%s", err, out)
			}
			var lines []string
			switch c.dpkg {
			case "owns":
				lines = []string{
					"  this program, " + runs + ", which the package cyfr-other installed: remove it with the system's package tool ('sudo apt remove cyfr-other')\n",
					"  this program's link " + s.link + "\n",
					"  this program, " + runs + ", which goes with the package cyfr-other:\n    sudo apt remove cyfr-other\n",
				}
			case "fails":
				lines = []string{"  this program, " + runs + ", since this system's package records could not tell whether a package installed it (dpkg-query --search " + s.self + ": exit status 2)\n"}
			}
			for _, line := range lines {
				if !strings.Contains(out, line) {
					t.Errorf("the output lacks %q:\n%s", line, out)
				}
			}
			if stays := c.dpkg != "says no"; exists(s.self) != stays || !exists(runs) && stays {
				t.Errorf("the program stays %v (want %v), or its link was removed", exists(s.self), stays)
			}
			if _, err := os.Lstat(s.link); err == nil {
				t.Error("the link cyfr owns stays")
			}
		})
	}
}

// This account's keys, the machine's screen's and the CYFR app's for each of
// its accounts, are outside the project folder: the uninstall leaves them and
// names each by its own record, with what stops working without it and the
// command that removes that file alone. A folder that holds no key's record is
// no key, whatever else is in it: the app leaves the list of an account's CYFRs
// there once its key is gone. No command it prints removes anything else of
// ~/.cyfr.
func TestUninstallNamesEachKeyByItsOwnRecord(t *testing.T) {
	s := newUninstallScenario(t)
	machine.system = func() string { return "linux" }
	own := filepath.Join(s.home, ".cyfr")
	at := func(name string) string { return filepath.Join(own, filepath.FromSlash(name)) }
	for _, file := range []string{
		"device/holder.json", "device/homes.json",
		"app/current", "app/new/holder.json", "app/new/attempt.json",
		"app/accounts/per_0/holder.json", "app/accounts/per_0/homes.json",
		"app/accounts/per_1/homes.json",             // its key was taken off it
		"app/accounts/per_2/holder.json/homes.json", // a folder by the record's name
		"app/accounts/notes.txt",
	} {
		s.write(at(file), "{}")
	}
	// The record of the newest release goes, and with it a Mac's size of the
	// folder.
	left := func() map[string]string {
		l := listing(t, own)
		delete(l, "version-check.json")
		delete(l, ".")
		return l
	}
	before := left()
	plan, _ := s.plan()
	out, err := s.run(true)
	if err != nil {
		t.Fatal(err)
	}
	fresh := func(to string) string {
		return "this computer is a new device to " + to + ", and to each CYFR that let it in by that key, where somebody has to let it in again"
	}
	var commands []string
	for _, key := range [][3]string{
		{"the key of this machine's CYFR screen", "device/holder.json", fresh("the account signed in on that screen")},
		{"the CYFR app's key of the account per_0", "app/accounts/per_0/holder.json", fresh("that account")},
		{"the CYFR app's key of an account it was making or adding", "app/new/holder.json", "an account that has no other key yet cannot be signed in to"},
	} {
		record := at(key[1])
		command := "rm -f -- '" + record + "'"
		commands = append(commands, command)
		if line := "  " + key[0] + ", " + record + "\n"; !strings.Contains(plan, line) {
			t.Errorf("the plan does not leave %q:\n%s", line, plan)
		}
		if line := "  " + key[0] + ", " + record + ". Without it, " + key[2] + ". This command removes it:\n    " + command + "\n"; !strings.Contains(out, line) {
			t.Errorf("the ending lacks %q:\n%s", line, out)
		}
	}
	var printed []string
	for _, line := range strings.Split(out, "\n") {
		if command, ok := strings.CutPrefix(line, "    "); ok && strings.Contains(command, own) {
			printed = append(printed, command)
		}
	}
	if !slices.Equal(printed, commands) {
		t.Errorf("the commands about %s are\n%s\nwant\n%s", own, strings.Join(printed, "\n"), strings.Join(commands, "\n"))
	}
	for _, said := range []string{plan, out} {
		if !strings.Contains(said, "  whatever else is in "+own+"\n") || strings.Contains(said, "per_1") || strings.Contains(said, "per_2") || strings.Contains(said, "notes.txt") {
			t.Errorf("what is no key is named as one, or the rest of %s is not left:\n%s", own, said)
		}
	}
	if after := left(); !maps.Equal(before, after) {
		t.Errorf("~/.cyfr holds %v, want it as it was, %v", after, before)
	}
}

// What CYFR made outside its folder is removed or named with the command
// that removes it: the plan removes the tailnet join's network with the
// stack's and the record of the newest release in ~/.cyfr, and ~/.cyfr
// with it where the record is all it holds, said as a link where it is one,
// whose target stays; it names CYFR's folder, whose data is the
// containers' user's, with its removal as root on Linux and as this
// account elsewhere.
func TestUninstallRemovesWhatHoldsNothingOfThePersonsAndNamesTheRest(t *testing.T) {
	for _, kind := range []string{"a folder", "a link"} {
		t.Run(kind, func(t *testing.T) {
			s := newUninstallScenario(t)
			machine.system = func() string { return "linux" }
			own := filepath.Join(s.home, ".cyfr")
			if err := os.Remove(filepath.Join(own, "other.json")); err != nil {
				t.Fatal(err)
			}
			cache := filepath.Join(own, "version-check.json")
			said := "this program's folder for this account, " + own
			target := filepath.Join(s.outside, "cyfr-files")
			if kind == "a link" {
				if err := os.Rename(own, target); err != nil {
					t.Fatal(err)
				}
				if err := os.Symlink(target, own); err != nil {
					t.Fatal(err)
				}
				said = "this program's link " + own + ", to " + target
			}
			plan, _ := s.plan()
			if line := "  " + said + ", and this program's record of the newest release in it, " + cache + ", which is all it holds\n"; !strings.Contains(plan, line) || strings.Index(plan, line) > strings.Index(plan, "It leaves") {
				t.Errorf("the plan does not remove %q:\n%s", line, plan)
			}
			out, err := s.run(true)
			if err != nil {
				t.Fatalf("cyfr uninstall answered %v\n%s", err, out)
			}
			if _, err := os.Lstat(own); err == nil {
				t.Errorf("%s stays, though it held the record of the newest release alone", own)
			}
			if !strings.Contains(out, "Removed "+said+".\n") {
				t.Errorf("the uninstall did not say %s went:\n%s", own, out)
			}
			if kind == "a link" && !exists(target) {
				t.Errorf("the folder %s links to went with the link", target)
			}
			if !slices.Contains(s.docker.calls, "network rm n1 n2 j1") {
				t.Errorf("the tailnet join's network j1 was not removed:\n%s", strings.Join(s.docker.calls, "\n"))
			}
			if line := "  every file in " + s.dir + ", CYFR's data among them, which this command removes:\n    sudo rm -rf -- '" + s.dir + "'\n"; !strings.Contains(out, line) {
				t.Errorf("the uninstall did not name CYFR's folder with its removal:\n%s", out)
			}
			machine.system = func() string { return "darwin" }
			if got, want := folderRemoval(s.dir), "rm -rf -- '"+s.dir+"'"; got != want {
				t.Errorf("a Mac removes the folder with %q, want %q", got, want)
			}
			machine.system = func() string { return "windows" }
			if got, want := folderRemoval(s.dir), "Remove-Item -LiteralPath '"+s.dir+"' -Recurse -Force"; got != want {
				t.Errorf("Windows removes the folder with %q, want %q", got, want)
			}
		})
	}
}

// On Windows a path is one PowerShell word: in single quotes, with every
// single quote inside doubled, the typographic ones PowerShell takes as
// single quotes too.
func TestUninstallQuotesAPathForPowerShell(t *testing.T) {
	old := machine.system
	t.Cleanup(func() { machine.system = old })
	machine.system = func() string { return "windows" }
	for path, want := range map[string]string{
		`C:\Users\a b\cyfr`:                 `'C:\Users\a b\cyfr'`,
		`C:\Users\o'neil\cyfr`:              `'C:\Users\o''neil\cyfr'`,
		"C:\\x\u2018\u2019\u201a\u201b$(y)": "'C:\\x\u2018\u2018\u2019\u2019\u201a\u201a\u201b\u201b$(y)'",
	} {
		if got, want := removal(path, false), "Remove-Item -LiteralPath "+want+" -Recurse -Force"; got != want {
			t.Errorf("removal(%q) = %q, want %q", path, got, want)
		}
	}
}

// Where CYFR's folder holds no CYFR, or is not there, cyfr uninstall says so and
// takes off this program and its link alone, whatever else is installed:
// ~/.cyfr stays, Docker is asked nothing, and nothing of the folder changes.
func TestUninstallTakesTheProgramOffWithNoCYFR(t *testing.T) {
	for name, there := range map[string]bool{"no folder": false, "a folder with nothing of CYFR's": true} {
		t.Run(name, func(t *testing.T) {
			s := newUninstallScenario(t)
			folder := filepath.Join(t.TempDir(), "cyfr")
			t.Setenv(folderVar, folder)
			if there {
				s.write(filepath.Join(folder, "note.txt"), "the person's")
			}
			openRealEngine(s.docker)
			s.installed = []string{appPackage}
			own := listing(t, filepath.Join(s.home, ".cyfr"))
			t.Cleanup(func() { _ = uninstallCmd.Flags().Set("yes", "false") })
			out, err := runCommand(t, t.Context(), "uninstall", "--yes")
			if err != nil {
				t.Fatalf("cyfr uninstall answered %v\n%s", err, out)
			}
			for _, says := range []string{
				"No CYFR is set up in the folder " + folder + ", so there is no stack to stop.\ncyfr uninstall removes:\n  this program, " + s.self + ", and its link " + s.link + "\n",
				"Removed the link " + s.link + ".\n", "Removed this program.\n",
				"  a CYFR set up in another folder: CYFR_FOLDER=<that folder> cyfr uninstall takes it off\n",
				"  the CYFR app, the package cyfr\n",
				"  the CYFR app, the package cyfr, which this command removes:\n    sudo apt-get remove cyfr\n",
				"Done. Left as they were:\n  Docker, and a CYFR set up in another folder than " + folder + "\n",
			} {
				if !strings.Contains(out, says) {
					t.Errorf("cyfr uninstall does not say %q:\n%s", says, out)
				}
			}
			for _, untrue := range []string{"the stack's", "CYFR's data among them", "cyfr up"} {
				if strings.Contains(out, untrue) {
					t.Errorf("cyfr uninstall says %q of no CYFR:\n%s", untrue, out)
				}
			}
			if exists(s.self) || exists(s.link) {
				t.Error("the program or its link is still there")
			}
			if len(s.docker.calls) != 0 {
				t.Errorf("Docker was asked %q", s.docker.calls)
			}
			if want := []string{shellQuote([]string{"rm", "-f", "--", s.link})}; !slices.Equal(s.root, want) {
				t.Errorf("root ran %q, want %q", s.root, want)
			}
			if got := listing(t, filepath.Join(s.home, ".cyfr")); !maps.Equal(got, own) {
				t.Errorf("~/.cyfr holds %v, want it as it was, %v", got, own)
			}
			if exists(folder) != there || there && !exists(filepath.Join(folder, "note.txt")) {
				t.Error("the folder is not as it was")
			}
		})
	}
}

// Unconfirmed, it removes nothing with no CYFR either.
func TestUninstallWithNoCYFRAsksToo(t *testing.T) {
	s := newUninstallScenario(t)
	folder := filepath.Join(t.TempDir(), "cyfr")
	t.Setenv(folderVar, folder)
	openRealEngine(s.docker)
	if _, err := runCommand(t, t.Context(), "uninstall"); err == nil || !strings.HasPrefix(err.Error(), "Nothing was removed: there is no terminal") {
		t.Errorf("cyfr uninstall with nobody to ask answered %v", err)
	}
	askTerminal = func() bool { return true }
	askInput = strings.NewReader("no\n")
	if out, err := runCommand(t, t.Context(), "uninstall"); err != nil || !strings.HasSuffix(out, "Nothing was removed.\n") {
		t.Errorf("cyfr uninstall declined answered %v\n%s", err, out)
	}
	if !exists(s.self) || !exists(s.link) || len(s.root) != 0 {
		t.Error("something was removed")
	}
}

// With no CYFR, a program that a package installed stays, and with it the link
// to it: nothing is left to remove.
func TestUninstallWithNoCYFRLeavesAPackagesProgram(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("only Linux has package records of a program")
	}
	s := newUninstallScenario(t)
	t.Setenv(folderVar, filepath.Join(t.TempDir(), "cyfr"))
	openRealEngine(s.docker)
	standInDpkg(t, map[string]string{s.self: appPackage}, false)
	askInput = noInput{t}
	out, err := runCommand(t, t.Context(), "uninstall")
	if err != nil || !strings.Contains(out, "cyfr uninstall finds nothing here to remove.\n") || !strings.Contains(out, "which goes with the package "+appPackage+":\n    sudo apt remove "+appPackage+"\n") {
		t.Errorf("cyfr uninstall answered %v\n%s", err, out)
	}
	if !exists(s.self) || !exists(s.link) || len(s.root) != 0 {
		t.Error("something was removed")
	}
}
