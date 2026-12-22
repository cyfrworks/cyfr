// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"cmp"
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/apparmor"
	"github.com/cyfr/codex/internal/version"
)

// standIn is a machine for prepareMachine, a fresh Ubuntu 26.04 unless a
// test says otherwise, run by an administrator whose sudo asks for a
// password, recording what it applied. prompt, when set, is called where
// sudo would show its own password prompt.
type standIn struct {
	supported, running, reachableAfter bool
	reachable, displayManager          bool
	passwordless, noTerminal           bool
	arch, system                       string
	installed, member, process         []string
	// app is the release the installed CYFR app's cyfr answers, "" none.
	app                      string
	administrator            []string
	applied                  [][]string
	applyErr, authErr        error
	authenticated, forgotten int
	prompt                   func()
	// refused is what docker writes where it does not answer.
	refused string
	// appArmor is the kernel enforcing AppArmor, loaded the names of the
	// profiles it holds, and hidden its policy list unseen, as from a
	// container.
	appArmor, hidden bool
	loaded           []string
	// input is what each run gave root on its stdin, one for each of
	// applied: nil for apply, whose input is the terminal.
	input [][]byte
}

// The daemon's two refusals of a call, as docker writes them: its socket
// refusing this process, and no daemon at the socket.
const (
	socketDenied = "permission denied while trying to connect to the Docker daemon socket at unix:///var/run/docker.sock\n"
	noDaemon     = "Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?\n"
)

// refusedWith is the machine's refusal seam where docker wrote stderr.
func refusedWith(stderr string) func(context.Context) (access.DockerRefusal, string, bool) {
	return func(context.Context) (access.DockerRefusal, string, bool) {
		kind, said := access.ReadDockerRefusal([]byte(stderr))
		return kind, said, false
	}
}

// standInMachine stands s in for the machine until t ends. It fails at
// once unless no sh, rm, sudo or docker can be found: PATH is one empty
// folder of the test's, where a test puts its own stand-ins (fakeSudo).
func standInMachine(t *testing.T) *standIn {
	t.Helper()
	t.Setenv("PATH", t.TempDir())
	for _, program := range []string{"sh", "rm", "sudo", "docker"} {
		if found, err := exec.LookPath(program); err == nil {
			t.Fatalf("%s is reachable at %s: no test of the machine may run it", program, found)
		}
	}
	// The CYFR app of this cyfr's version is installed, unless a test says
	// otherwise, so `cyfr access screen on` fetches nothing.
	s := &standIn{supported: true, arch: "amd64", system: "linux", administrator: []string{"sudo"},
		installed: []string{appPackage}, app: version.Version}
	saved, savedTerminal, savedPerson, savedInput, savedSg := machine, askTerminal, personAtTerminal, askInput, sgProgram
	t.Cleanup(func() {
		machine, askTerminal, personAtTerminal, askInput, sgProgram = saved, savedTerminal, savedPerson, savedInput, savedSg
	})
	// No test reaches the real sg, which would run this test binary again.
	sgProgram = "/bin/false"
	askTerminal = func() bool { return true }
	askInput = strings.NewReader("yes\n")
	machine.supported = func() bool { return s.supported }
	machine.arch = func() string { return s.arch }
	machine.reachable = func(context.Context) bool { return s.reachable }
	machine.refusal = func(ctx context.Context) (access.DockerRefusal, string, bool) {
		if s.reachable {
			return access.RefusalUnsaid, "", false
		}
		return refusedWith(s.refused)(ctx)
	}
	machine.dockerHere = func(context.Context) (bool, error) { return true, nil }
	machine.installed = func(pkg string) bool { return slices.Contains(s.installed, pkg) }
	machine.appRelease = func() string { return s.app }
	machine.appPresent = func() bool { return slices.Contains(s.installed, appPackage) }
	machine.running = func() bool { return s.running }
	machine.displayManager = func() bool { return s.displayManager }
	machine.system = func() string { return s.system }
	machine.groups = func(_ context.Context, account string) []string {
		if account == "" {
			return s.process
		}
		return append(slices.Clone(s.member), s.administrator...)
	}
	machine.passwordless = func() bool { return s.passwordless }
	machine.terminal = func() bool { return !s.noTerminal }
	machine.appArmor = func() bool { return s.appArmor }
	machine.appArmorLoaded = func(name string) (bool, bool) { return slices.Contains(s.loaded, name), !s.hidden }
	machine.authenticate = func() error {
		s.authenticated++
		if s.prompt != nil {
			s.prompt()
		}
		return s.authErr
	}
	// A run joins the account to the docker group where it has usermod,
	// loads the profile its apparmor_parser names where it succeeds, and
	// leaves Docker answering as reachableAfter says where it installs
	// Docker.
	run := func(commands []string) error {
		s.applied = append(s.applied, commands)
		if slices.ContainsFunc(commands, func(c string) bool { return strings.HasPrefix(c, "usermod") }) {
			s.member = append(s.member, dockerGroup)
		}
		for _, c := range commands {
			if profile, ok := strings.CutPrefix(c, "apparmor_parser -r -W /etc/apparmor.d/"); ok && s.applyErr == nil {
				s.loaded = append(s.loaded, profile)
			}
		}
		if !slices.Equal(commands, appArmorCommands(apparmor.ProfileName)) {
			s.reachable = s.reachableAfter
		}
		return s.applyErr
	}
	machine.applyInput = func(commands []string, input []byte) error {
		s.input = append(s.input, input)
		return run(commands)
	}
	machine.apply = func(_ io.Writer, commands []string) error {
		s.input = append(s.input, nil)
		return run(commands)
	}
	machine.forget = func() { s.forgotten++ }
	return s
}

// standInPerson is standInMachine with a person at its terminal.
func standInPerson(t *testing.T) *standIn {
	t.Helper()
	s := standInMachine(t)
	personAtTerminal = func() bool { return true }
	return s
}

// stoppedAtSudo is how a load ends that an interrupt stopped at sudo's
// own prompt.
const stoppedAtSudo = "Interrupted; the AppArmor profile was not loaded, so nothing was changed."

// dockerStoppedAtSudo is how the first run's install of Docker ends that
// an interrupt stopped at sudo's own prompt.
const dockerStoppedAtSudo = "Interrupted; Docker was not installed, so nothing was changed."

// goOn is an interrupted step's sentence ending on the command that goes
// on, again, the one the person gave (interruptedStep).
func goOn(sentence, again string) string {
	return sentence + " Run `" + again + "` again to go on."
}

// interruptAtSudo makes sudo's own prompt on the machine authenticate
// stands for the place a person presses Ctrl-C: the interrupt ends the
// context it returns, and sudo, which the same Ctrl-C ends, refuses.
func interruptAtSudo(t *testing.T, authenticate *func() error) context.Context {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	*authenticate = func() error {
		cancel()
		return errors.New("sudo ended by the interrupt")
	}
	return ctx
}

// initProjectOnScreen makes the working directory CYFR's folder for a
// first run (cyfr up), with a compose file and the fake engine, on a
// machine that can show CYFR, at a terminal, whose Docker answers this
// account.
func initProjectOnScreen(t *testing.T) (*standIn, *fakeStack) {
	t.Helper()
	dir, err := filepath.EvalSymlinks(newInitProject(t))
	if err != nil {
		t.Fatal(err)
	}
	t.Chdir(dir)
	if err := os.WriteFile("docker-compose.yml", []byte("services: {}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	engine := useFakeEngine(t)
	s := standInMachine(t)
	s.reachable = true
	return s, engine
}

// fakeSudoRecord marks a run of this test binary as the sudo fakeSudo put
// on PATH: it appends its arguments, as one line, to the file the variable
// names and runs nothing. -k answers 0, -n 1 (a password is needed), -v
// fakeSudoVerdict's status, and a command 1, or, where fakeSudoInputs
// names a folder, 0 having written its whole input to the next numbered
// file there.
const (
	fakeSudoRecord  = "CYFR_CMD_TEST_FAKE_SUDO"
	fakeSudoVerdict = "CYFR_CMD_TEST_FAKE_SUDO_VERDICT"
	fakeSudoInputs  = "CYFR_CMD_TEST_FAKE_SUDO_INPUTS"
)

// fakeSgRecord marks a run of this test binary as the sg sgStandIn names:
// it writes its arguments, one a line, to the file the variable names,
// runs nothing, and exits with fakeSgStatus.
const (
	fakeSgRecord = "CYFR_CMD_TEST_FAKE_SG"
	fakeSgStatus = "CYFR_CMD_TEST_FAKE_SG_STATUS"
	fakeSgWaits  = "CYFR_CMD_TEST_FAKE_SG_WAITS"
)

// fakeGroupDump marks a run of this test binary as a second run groupRun
// started: it prints, as JSON, the command line takeGroupRun read and
// whether groupRunVar was left in its environment, and runs nothing.
const fakeGroupDump = "CYFR_CMD_TEST_GROUP_DUMP"

// fakeDockerAnswers marks a run of this test binary as the docker
// dockerStandIn put on PATH: it answers from FAKE_DOCKER_DIR as the update
// scenario's fakeDocker does, a call's <key>.out on stdout, <key>.err on
// stderr and <key>.exit its status, its argv appended to log, and runs
// nothing.
const fakeDockerAnswers = "CYFR_CMD_TEST_FAKE_DOCKER"

// fakeRecord marks a run of this test binary as a curl or an sh a test put
// on PATH only to see that nothing runs it, or as the installed CYFR app
// cyfr setup opens: it appends its name and arguments, as one line, to the
// file the variable names, and runs nothing.
const fakeRecord = "CYFR_CMD_TEST_FAKE_RECORD"

// fakeBrewDir marks a run of this test binary as the brew fakeBrew put on
// PATH, its state in the folder the variable names (runFakeBrew).
const fakeBrewDir = "CYFR_CMD_TEST_FAKE_BREW"

// runStandIn is this test binary run as the stand-in its name says, sudo,
// sg, docker, brew, curl, sh or CYFR, when the test that started it set that
// stand-in's record; ok is false for any other run.
func runStandIn() (status int, ok bool) {
	switch name := filepath.Base(os.Args[0]); {
	case (name == "curl" || name == "sh" || name == "CYFR") && os.Getenv(fakeRecord) != "":
		f, err := os.OpenFile(os.Getenv(fakeRecord), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
		if err != nil {
			return 3, true
		}
		_, err = f.WriteString(strings.Join(os.Args, " ") + "\n")
		if f.Close() != nil || err != nil {
			return 3, true
		}
		return 0, true
	case name == "brew" && os.Getenv(fakeBrewDir) != "":
		return runFakeBrew(os.Getenv(fakeBrewDir), strings.Join(os.Args[1:], " ")), true
	case name == "docker" && os.Getenv(fakeDockerAnswers) != "":
		return runFakeDocker(os.Getenv("FAKE_DOCKER_DIR"), os.Args[1:]), true
	case name == "sudo" && os.Getenv(fakeSudoRecord) != "":
		return runFakeSudo(os.Getenv(fakeSudoRecord)), true
	case name == "sg" && os.Getenv(fakeSgRecord) != "":
		var lines strings.Builder
		for _, a := range os.Args[1:] {
			lines.WriteString(a + "\n")
		}
		if os.WriteFile(os.Getenv(fakeSgRecord), []byte(lines.String()), 0o600) != nil {
			return 3, true
		}
		// The command line the second run was given (groupRun), as it was
		// handed over.
		if run, ok := os.LookupEnv(groupRunVar); ok && os.WriteFile(os.Getenv(fakeSgRecord)+".run", []byte(run), 0o600) != nil {
			return 3, true
		}
		// A second run a signal stops: it waits for one, and dies of it.
		if os.Getenv(fakeSgWaits) != "" {
			time.Sleep(time.Minute) // sleep-ok: the stand-in second run waits for the signal that ends it
			return 3, true
		}
		status, err := strconv.Atoi(os.Getenv(fakeSgStatus))
		if err != nil {
			return 3, true
		}
		return status, true
	}
	return 0, false
}

// runFakeBrew records each run in dir's log, answers --prefix with dir,
// `list --cask cyfr` as installed and `list --cask --versions cyfr` with
// dir's version file, which `upgrade --cask cyfr` sets to dir's upgrade-to
// file; `update` succeeds and anything else fails.
func runFakeBrew(dir, args string) int {
	f, err := os.OpenFile(filepath.Join(dir, "log"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return 3
	}
	_, err = f.WriteString(args + "\n")
	if f.Close() != nil || err != nil {
		return 3
	}
	switch args {
	case "--prefix":
		fmt.Println(dir)
	case "list --cask --versions cyfr":
		v, err := os.ReadFile(filepath.Join(dir, "version"))
		if err != nil {
			return 3
		}
		fmt.Println("cyfr " + strings.TrimSpace(string(v)))
	case "info --cask --json=v2 cyfr":
		to, err := os.ReadFile(filepath.Join(dir, "offers"))
		sum, serr := os.ReadFile(filepath.Join(dir, "sha256"))
		if err != nil || serr != nil {
			return 3
		}
		fmt.Printf("{\"formulae\":[],\"casks\":[{\"token\":\"cyfr\",\"version\":%q,\"sha256\":%q}]}\n", strings.TrimSpace(string(to)), strings.TrimSpace(string(sum)))
	case "list --cask cyfr", "update":
	case "upgrade --cask cyfr":
		// Homebrew's own refresh of its taps, between the update's check
		// of the cask and this upgrade, is off.
		if os.Getenv("HOMEBREW_NO_AUTO_UPDATE") != "1" {
			return 9
		}
		to, err := os.ReadFile(filepath.Join(dir, "upgrade-to"))
		if err != nil || os.WriteFile(filepath.Join(dir, "version"), to, 0o644) != nil {
			return 3
		}
	default:
		return 1
	}
	return 0
}

// runFakeDocker answers args from dir: a compose call by its subcommand
// (exec as rpc, stop as stop-<service>, run as eval), any other by its
// first word (ps as cyfrps, exec as schema).
func runFakeDocker(dir string, args []string) int {
	f, err := os.OpenFile(filepath.Join(dir, "log"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return 3
	}
	_, err = f.WriteString(strings.Join(args, " ") + "\n")
	if f.Close() != nil || err != nil {
		return 3
	}
	args = append(args, "", "")
	key := map[string]string{"ps": "cyfrps", "exec": "schema"}[args[0]]
	if args[0] == "compose" {
		rest := args[1:]
		for slices.Contains([]string{"-p", "-f", "--project-directory", "--profile"}, rest[0]) {
			rest = rest[2:]
		}
		key = rest[0]
		switch key {
		case "exec":
			key = "rpc"
		case "run":
			key = "eval"
		case "stop":
			key = "stop-" + cmp.Or(rest[1], "all")
		}
	}
	key = cmp.Or(key, args[0])
	if out, err := os.ReadFile(filepath.Join(dir, key+".out")); err == nil {
		os.Stdout.Write(out)
	}
	if out, err := os.ReadFile(filepath.Join(dir, key+".err")); err == nil {
		os.Stderr.Write(out)
	}
	status, err := os.ReadFile(filepath.Join(dir, key+".exit"))
	if err != nil {
		return 0
	}
	n, err := strconv.Atoi(strings.TrimSpace(string(status)))
	if err != nil {
		return 3
	}
	return n
}

// dockerStandIn makes dir's docker this test binary (runFakeDocker), in
// place of the script a scenario wrote there, and fails the test unless
// PATH's docker is it.
func dockerStandIn(t *testing.T, dir string) {
	t.Helper()
	if err := os.Remove(filepath.Join(dir, "docker")); err != nil && !os.IsNotExist(err) {
		t.Fatal(err)
	}
	standInLink(t, filepath.Join(dir, "docker"))
	t.Setenv(fakeDockerAnswers, "1")
	if found, err := exec.LookPath("docker"); err != nil || found != filepath.Join(dir, "docker") {
		t.Fatalf("PATH's docker is %q (%v), not the stand-in", found, err)
	}
}

// folderState is every entry under dir, by path: its kind and mode, a
// link's target, a file's size and content digest.
func folderState(t *testing.T, dir string) map[string]string {
	t.Helper()
	state := map[string]string{}
	err := filepath.WalkDir(dir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		info, err := os.Lstat(path)
		if err != nil {
			return err
		}
		entry := info.Mode().String()
		switch {
		case info.Mode()&fs.ModeSymlink != 0:
			target, err := os.Readlink(path)
			if err != nil {
				return err
			}
			entry += " -> " + target
		case info.Mode().IsRegular():
			data, err := os.ReadFile(path)
			if err != nil {
				return err
			}
			entry += fmt.Sprintf(" %d %x", len(data), sha256.Sum256(data))
		}
		state[path] = entry
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return state
}

func runFakeSudo(record string) int {
	f, err := os.OpenFile(record, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return 3
	}
	_, err = f.WriteString(strings.Join(os.Args[1:], " ") + "\n")
	if f.Close() != nil || err != nil {
		return 3
	}
	switch first := append(os.Args[1:], "")[0]; first {
	case "-k":
		return 0
	case "-v":
		if os.Getenv(fakeSudoVerdict) == "0" {
			return 0
		}
	case "-n":
	default:
		if inputs := os.Getenv(fakeSudoInputs); inputs != "" {
			runs, _ := os.ReadDir(inputs)
			input, err := io.ReadAll(os.Stdin)
			if err != nil || os.WriteFile(filepath.Join(inputs, strconv.Itoa(len(runs))), input, 0o600) != nil {
				return 3
			}
			return 0
		}
	}
	return 1
}

// standInLink makes path a link to this test binary, which runStandIn
// then runs as the program path names.
func standInLink(t *testing.T, path string) {
	t.Helper()
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(self, path); err != nil {
		t.Fatal(err)
	}
}

// fakeSudo puts this test binary in standInMachine's PATH folder as sudo
// (runFakeSudo), -v answering verdict, and answers the file its calls are
// recorded in. It fails the test unless PATH's sudo is the fake.
func fakeSudo(t *testing.T, verdict string) string {
	t.Helper()
	dir := os.Getenv("PATH")
	standInLink(t, filepath.Join(dir, "sudo"))
	record := filepath.Join(t.TempDir(), "calls")
	t.Setenv(fakeSudoRecord, record)
	t.Setenv(fakeSudoVerdict, verdict)
	if found, err := exec.LookPath("sudo"); err != nil || found != filepath.Join(dir, "sudo") {
		t.Fatalf("PATH's sudo is %q (%v), not the fake", found, err)
	}
	return record
}

// passwordSentence is the one line before sudo's own prompt.
const passwordSentence = "Ubuntu will now ask for your password: the one you log in to this machine with.\n"

func currentAccount(t *testing.T) string {
	t.Helper()
	u, err := user.Current()
	if err != nil {
		t.Fatal(err)
	}
	return u.Username
}
