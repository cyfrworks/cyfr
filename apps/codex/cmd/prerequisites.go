// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/apparmor"
	"github.com/cyfr/codex/internal/prompt"
	"github.com/spf13/cobra"
	"github.com/spf13/pflag"
)

// dockerPackages are the packages the first run installs.
var dockerPackages = []string{"docker.io", "docker-compose-v2", "apparmor"}

// machineSeams is how cyfr observes a machine and changes it.
type machineSeams struct {
	// supported is Ubuntu 26.04, run by an account that is not root.
	supported func() bool
	// arch is this program's architecture.
	arch func() string
	// reachable is whether Docker answers this process before ctx ends.
	reachable func(ctx context.Context) bool
	// refusal is what asking Docker's info showed where it does not
	// answer this process: the kind of refusal its stderr says and its
	// words (access.ReadDockerRefusal), or that there is no docker program
	// to ask.
	refusal func(ctx context.Context) (kind access.DockerRefusal, said string, absent bool)
	// dockerHere is whether the Docker this process reaches runs its
	// containers on this computer.
	dockerHere func(ctx context.Context) (bool, error)
	// selinux is whether the Docker this process reaches confines its
	// containers by SELinux.
	selinux func(ctx context.Context) (bool, error)
	// installed is whether dpkg holds the package installed.
	installed func(pkg string) bool
	// installedByRPM is whether rpm holds the package installed.
	installedByRPM func(pkg string) bool
	// there is whether path is on this machine, a link among them.
	there func(path string) bool
	// localData and localCache are the folders this account's programs keep
	// their data in, and what only makes them faster, on this computer alone.
	localData, localCache func() (string, error)
	// running is whether the Docker service runs.
	running func() bool
	// groups lists the groups of account, or of this process when account
	// is empty.
	groups func(ctx context.Context, account string) []string
	// portTaken is whether a program answers at port on this machine's
	// loopback.
	portTaken func(port int) bool
	// system is the operating system this program runs on.
	system func() string
	// passwordless is whether sudo runs any command now without asking for
	// a password: a login it still keeps, or no entry that asks one.
	passwordless func() bool
	// terminal is whether this process has a terminal for sudo to ask at.
	terminal func() bool
	// remote is whether this session reached the machine over SSH, where
	// an address on the machine's loopback opens nothing on the computer
	// the person sits at.
	remote func() bool
	// authenticate is sudo's own password prompt on this terminal; it
	// runs no command.
	authenticate func() error
	// appArmor is whether the kernel enforces AppArmor profiles.
	appArmor func() bool
	// appArmorLoaded is whether the kernel holds the profile named name,
	// by its own list of loaded policy, and whether that list is visible
	// here: a container sees no host's.
	appArmorLoaded func(name string) (loaded, visible bool)
	// devices is whether this machine has both devices a person's
	// computer of their own needs (vmDevices, hasDevices).
	devices func() bool
	// apply runs the commands as root through one sudo, what they say
	// going to out.
	apply func(out io.Writer, commands []string) error
	// applyInput runs the commands as root through one sudo, input on
	// their stdin.
	applyInput func(commands []string, input []byte) error
	// forget invalidates sudo's cached login.
	forget func()
}

// machine is this machine, as cyfr observes and changes it. Tests stand
// in for all of it.
var machine = machineSeams{
	supported: func() bool {
		raw, _ := os.ReadFile("/etc/os-release")
		lines := strings.Split(string(raw), "\n")
		return runtime.GOOS == "linux" && os.Geteuid() != 0 && slices.Contains(lines, "ID=ubuntu") && slices.Contains(lines, `VERSION_ID="26.04"`)
	},
	arch:      func() string { return runtime.GOARCH },
	reachable: dockerAnswers,
	refusal: func(ctx context.Context) (access.DockerRefusal, string, bool) {
		_, err := askDocker(ctx, access.Call{Args: []string{"info"}})
		if errors.Is(err, exec.ErrNotFound) {
			return access.RefusalUnsaid, "", true
		}
		var exit *exec.ExitError
		if !errors.As(err, &exit) {
			return access.RefusalUnsaid, "", false
		}
		kind, said := access.ReadDockerRefusal(exit.Stderr)
		return kind, said, false
	},
	dockerHere: func(ctx context.Context) (bool, error) {
		return access.DockerIsHere(ctx, dockerProgram{})
	},
	selinux: func(ctx context.Context) (bool, error) {
		return access.ConfinesBySELinux(ctx, dockerProgram{})
	},
	installed: func(pkg string) bool {
		out, err := exec.Command("dpkg-query", "-W", "-f", "${db:Status-Status}", pkg).Output()
		return err == nil && string(out) == "installed"
	},
	installedByRPM: func(pkg string) bool {
		return exec.Command("rpm", "--query", "--quiet", pkg).Run() == nil
	},
	localData:  localData,
	localCache: localCache,
	there: func(path string) bool {
		_, err := os.Lstat(path)
		return err == nil
	},
	running: func() bool { return exec.Command("systemctl", "is-active", "--quiet", "docker").Run() == nil },
	portTaken: func(port int) bool {
		conn, err := net.DialTimeout("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)), time.Second)
		if err != nil {
			return false
		}
		conn.Close()
		return true
	},
	groups: func(ctx context.Context, account string) []string {
		args := []string{"-nG"}
		if account != "" {
			args = append(args, account)
		}
		out, _ := exec.CommandContext(ctx, "id", args...).Output()
		return strings.Fields(string(out))
	},
	system:  func() string { return runtime.GOOS },
	devices: hasDevices,
	// sudo -n -v fails rather than ask, and passes without a password only
	// with the login cached or every entry of the account's NOPASSWD:
	// sudoers' verifypw at its default (all) in sudo's manual, and sudo-rs's
	// one rule, its manual's "sudo -v" sentence. A password any command
	// would ask is asked here first, after the sentence.
	passwordless: func() bool { return exec.Command("sudo", "-n", "-v").Run() == nil },
	terminal:     ownTerminal,
	remote:       func() bool { return os.Getenv("SSH_CONNECTION") != "" || os.Getenv("SSH_TTY") != "" },
	appArmor: func() bool {
		raw, err := os.ReadFile("/sys/module/apparmor/parameters/enabled")
		return err == nil && strings.TrimSpace(string(raw)) == "Y"
	},
	appArmorLoaded: func(want string) (bool, bool) {
		entries, err := os.ReadDir(appArmorPolicies)
		if err != nil {
			return false, false
		}
		for _, e := range entries {
			name, err := os.ReadFile(filepath.Join(appArmorPolicies, e.Name(), "name"))
			if err == nil && strings.TrimSpace(string(name)) == want {
				return true, true
			}
		}
		return false, true
	},
	authenticate: func() error {
		cmd := exec.Command("sudo", "-v")
		cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
		return cmd.Run()
	},
	apply: func(out io.Writer, commands []string) error {
		cmd := asRoot(commands)
		cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, out, out
		cmd.WaitDelay = boundGrace
		return cmd.Run()
	},
	applyInput: func(commands []string, input []byte) error {
		cmd := asRoot(commands)
		cmd.Stdin, cmd.Stdout, cmd.Stderr = bytes.NewReader(input), os.Stdout, os.Stderr
		return cmd.Run()
	},
	forget: func() { _ = exec.Command("sudo", "-k").Run() },
}

// rootPath is the PATH the commands run as root find their programs by,
// set before anything runs: never the caller's, which sudo may keep and a
// project's entry may lead.
const rootPath = "/usr/sbin:/usr/bin:/sbin:/bin"

// asRoot is the one sudo that runs commands, joined by &&, as root: sudo
// is the person's own, found as every sudo cyfr runs is, by their PATH; it
// runs /bin/sh by its path, whose first act fixes PATH to rootPath. Where nothing
// may be asked sudo fails rather than ask: the login it had may have ended by now.
func asRoot(commands []string) *exec.Cmd {
	args := []string{"/bin/sh", "-c", "PATH=" + rootPath + "; export PATH; " + strings.Join(commands, " && ")}
	if prompt.IsForbidden(flagNoInteractive) {
		args = append([]string{"-n"}, args...)
	}
	return exec.Command("sudo", args...)
}

// dockerGroup is the group that reaches Docker.
const dockerGroup = "docker"

// administrators are the groups whose members Ubuntu lets administer the
// machine through sudo.
var administrators = []string{"sudo", "admin"}

// administrator is this account's name and whether it is in Ubuntu's sudo
// or admin group.
func administrator() (string, bool, error) {
	account, err := user.Current()
	if err != nil {
		return "", false, err
	}
	return account.Username, slices.ContainsFunc(machine.groups(context.Background(), account.Username), func(g string) bool { return slices.Contains(administrators, g) }), nil
}

// mayAdminister refuses, before anything asks, runs or is written, an
// account outside Ubuntu's sudo and admin groups (notAdministrator), with the one
// sudo line (rootLine) of commands, and of the profile's load where withProfile.
func mayAdminister(commands []string, withProfile bool, out io.Writer, again string) error {
	account, administers, err := administrator()
	if err != nil || administers {
		return err
	}
	return notAdministrator(out, account, rootLine(commands, withProfile), withProfile, again)
}

// notAdministrator refuses account, which is outside Ubuntu's sudo and admin
// groups: it says what was checked and shows forThem, one line for whoever
// administers the machine, again being the command to run once they have. A line
// that runs cyfr (loadAppArmor) runs their own, which they are told to install: this
// account's is in its own home, which they may not reach, and is no file that root
// takes a profile from.
func notAdministrator(out io.Writer, account, forThem string, runsCyfr bool, again string) error {
	theirs := ""
	if runsCyfr {
		theirs = "install the cyfr command for their own account, then "
	}
	fmt.Fprintf(out, "Your account, %s, is not in the sudo or admin group, so cyfr cannot run commands as root. Ask an administrator of this machine to %srun this:\n  %s\n", account, theirs, forThem)
	return fmt.Errorf("Nothing was changed. Run `%s` again afterwards", again)
}

// rootLine is commands as the one line a person runs them by as root: one
// sudo sh -c, the commands joined by &&, a line each, and where
// withProfile, then the one command that loads the profile built into
// this cyfr (loadAppArmor), whose input is the profile alone.
func rootLine(commands []string, withProfile bool) string {
	line := "sudo sh -c " + shellQuote([]string{strings.Join(commands, " &&\n    ")})
	if withProfile {
		return line + " &&\n  " + loadAppArmor
	}
	return line
}

// passwordRefused is sudo's own prompt refused: nothing has run.
type passwordRefused struct{ again string }

func (p passwordRefused) Error() string {
	return fmt.Sprintf("The password was not accepted, so nothing was changed. Run `%s` again to try again", p.again)
}

// unlockSudo is the password step after mayAdminister and any question,
// before root commands and before anything is written for them. CYFR
// never asks for, reads or keeps a password: when sudo will ask, the one
// sentence before its prompt says whose, naming Ubuntu only where it is
// Ubuntu 26.04, and sudo asks on this terminal before any command runs
// (passwordRefused). With no terminal for sudo to ask at, nothing is
// announced and the step refuses at once, and so it does where nothing may be
// asked (prompt.IsForbidden). The caller forgets sudo's
// login (machine.forget).
func unlockSudo(out io.Writer, again string) error {
	return sudoLogin(out, again, false)
}

// rootStepStop is the sentence a root step (rootStep) says after whose
// password sudo asks for.
const rootStepStop = "Ctrl-C at its prompt stops here, and nothing is changed."

// rootStep is a step that needs root and asks nothing, since CYFR needs it
// or the person typed the command that takes it: the first run's Docker and
// the AppArmor profile. It says what is about to happen and why (about, the line before the commands), shows the commands, and goes
// to sudo (unlockSudo), saying, where sudo will ask, that Ctrl-C at its
// prompt stops with nothing changed. An interrupt there ends as
// interruptedStep(interrupted, again), exit 130; the caller runs the
// commands and forgets sudo's login.
func rootStep(ctx context.Context, out io.Writer, about string, commands []string, again, interrupted string) error {
	at, done := askedAt(out, true)
	defer done()
	fmt.Fprintln(at, about)
	for _, c := range commands {
		fmt.Fprintf(at, "  %s\n", c)
	}
	if err := sudoLogin(at, again, true); err != nil {
		if ctx.Err() != nil {
			return interruptedStep(interrupted, again)
		}
		return err
	}
	return nil
}

// interruptedStep is a step the person interrupted, exit 130: sentence,
// which says what was left as it was, then the command that goes on,
// again, the one the person gave.
func interruptedStep(sentence, again string) error {
	return interruption{fmt.Errorf("%s Run `%s` again to continue.", sentence, again)}
}

// sudoLogin is unlockSudo, saying rootStepStop after whose password sudo
// asks for where stoppable.
func sudoLogin(out io.Writer, again string, stoppable bool) error {
	if machine.passwordless() {
		return nil
	}
	if prompt.IsForbidden(flagNoInteractive) {
		return fmt.Errorf("sudo needs your password, and --no-interactive or CYFR_NO_INTERACTIVE lets nothing be asked, so nothing was changed. Run `%s` without it", again)
	}
	if !machine.terminal() {
		return sudoNeedsATerminal(again)
	}
	if machine.supported() {
		fmt.Fprintln(out, "Ubuntu will now ask for your password: the one you log in to this machine with.")
	} else {
		fmt.Fprintln(out, "This machine will now ask for your password: the one you log in to it with.")
	}
	if stoppable {
		fmt.Fprintln(out, rootStepStop)
	}
	flush(out)
	if machine.authenticate() != nil {
		return passwordRefused{again}
	}
	return nil
}

// sudoNeedsATerminal is the refusal where sudo would ask for a password
// and there is no terminal for it to ask at.
func sudoNeedsATerminal(again string) error {
	return fmt.Errorf("sudo needs your password and there is no terminal for it to ask at, so nothing was changed. Run `%s` at a terminal", again)
}

// dockerProgram is askDocker as an access.Docker.
type dockerProgram struct{}

func (dockerProgram) Run(ctx context.Context, c access.Call) (access.Result, error) {
	return askDocker(ctx, c)
}

// askDocker runs docker as it is, for what is asked of Docker before a
// project, and so an engine, exists: whether it answers and where it runs
// containers. It changes nothing. ctx's end ends docker.
func askDocker(ctx context.Context, c access.Call) (access.Result, error) {
	if c.Deadline > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, c.Deadline)
		defer cancel()
	}
	cmd := exec.CommandContext(ctx, "docker", c.Args...)
	cmd.WaitDelay = dockerWaitDelay
	out, err := cmd.Output()
	res := access.Result{Stdout: out}
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		res.ExitCode = exit.ExitCode()
	}
	return res, err
}

// dockerWaitDelay bounds how long an interrupted docker's output may take
// to drain.
const dockerWaitDelay = 10 * time.Second

// dockerAnswers asks Docker for its info. It runs before a project or an
// engine exists.
func dockerAnswers(ctx context.Context) bool {
	_, err := askDocker(ctx, access.Call{Args: []string{"info"}})
	return err == nil
}

// dockerNeeded refuses a first run that does not install Docker itself,
// with no terminal or on a system other than Ubuntu 26.04, where Docker
// does not answer this account, before anything is asked of Docker or
// written: why (dockerSentence), and what mends that cause
// (dockerRemedy). Only a Docker that is absent is to be installed: on
// Ubuntu 26.04 the command again at a terminal, which installs it, or the
// commands as root; elsewhere Docker's page. One installed that does not
// answer is given, on Ubuntu 26.04, the commands it lacks, and elsewhere
// its cause alone.
func dockerNeeded(ctx context.Context, again string) error {
	if machine.reachable(ctx) {
		return nil
	}
	seen := seeDocker(ctx, olderThanGroup(ctx))
	why, fixable := dockerSentence(seen)
	if why == "" {
		return nil
	}
	refusal := "CYFR needs Docker on this machine: " + why + ". Nothing was written"
	if !fixable {
		return errors.New(refusal)
	}
	commands, page := dockerRemedy()
	// The line loads the profile too where this machine lacks it, as the
	// first run at a terminal does (installRequirements).
	profile := len(commands) > 0 && appArmorNeeded()
	switch {
	case len(commands) > 0 && seen.absent:
		return fmt.Errorf("%s. Run `%s` at a terminal, which installs it, or run this as root first:\n  %s", refusal, again, rootLine(commands, profile))
	case len(commands) > 0:
		return fmt.Errorf("%s. Run `%s` at a terminal, which runs this as root itself, or run it as root first:\n  %s", refusal, again, rootLine(commands, profile))
	case page != "" && seen.absent:
		return fmt.Errorf("%s. Install it (%s), then run `%s` again", refusal, page, again)
	}
	return errors.New(refusal)
}

// dockerRemedy is what makes Docker answer this account here, for a person
// to do: on Ubuntu 26.04 the commands to run as root, as cyfr up runs
// them (requirementCommands); on macOS and Windows Docker Desktop's page;
// on any other Linux Docker's own page on installing it.
func dockerRemedy() (commands []string, page string) {
	switch system := machine.system(); {
	case system == "darwin" || system == "windows":
		return nil, dockerDesktopPage
	case machine.supported():
		if account, err := user.Current(); err == nil {
			return requirementCommands(account.Username), ""
		}
		return nil, ""
	}
	return nil, dockerEnginePage
}

// dockerAnswersHere refuses, before anything is written, a Docker that does
// not run containers on this computer for this process. Where it runs them is
// asked first, of Docker's own settings (seeDocker): a Docker elsewhere says
// so, and only this computer's own Docker refusing a process still older than
// the docker group is cured by a new login.
func dockerAnswersHere(ctx context.Context) error {
	if why, _ := dockerSentence(seeDocker(ctx, olderThanGroup(ctx))); why != "" {
		return fmt.Errorf("%s. Nothing was written", why)
	}
	return nil
}

// refuseSELinux refuses a Docker that confines its containers by SELinux
// (selinux-enabled), under which none of CYFR's can write CYFR's folders and
// Locus refuses to start, before command, which starts or changes the stack,
// pulls or writes anything. A Docker that does not say is left to the command,
// which asks it next and says why it does not answer.
func refuseSELinux(ctx context.Context, command string) error {
	if on, err := machine.selinux(ctx); err != nil || !on {
		return nil
	}
	return fmt.Errorf(`CYFR does not run while Docker's own setting selinux-enabled is on. Nothing was changed.
Turn that setting off. SELinux itself may stay enforcing:
  Fedora's own Docker (moby-engine) has it in its service: run `+"`sudo systemctl edit --full docker.service`"+` and remove the line with --selinux-enabled.
  Any other Docker has it as "selinux-enabled" in /etc/docker/daemon.json: remove it there.
Then run `+"`sudo systemctl restart docker`, and `%s`"+` again. SELinux then no longer separates this Docker's other containers. If you need that, give CYFR a Docker of its own`, command)
}

// requirementCommands are the commands that give account what this machine
// lacks of Docker, each only if needed. apt waits for another that holds
// its lock, saying whose: a new machine's own upgrade can hold it for many
// minutes.
func requirementCommands(account string) []string {
	var commands []string
	missing := slices.DeleteFunc(slices.Clone(dockerPackages), func(pkg string) bool { return machine.installed(pkg) })
	if len(missing) > 0 {
		commands = append(commands, "apt-get update", "apt-get install -y -o DPkg::Lock::Timeout=-1 --no-install-recommends "+strings.Join(missing, " "))
	}
	if !machine.running() {
		commands = append(commands, "systemctl enable --now docker")
	}
	if !slices.Contains(machine.groups(context.Background(), account), dockerGroup) {
		commands = append(commands, "usermod -aG docker "+account)
	}
	return commands
}

// prepareMachine is the first run's first step. Where only a new login gives
// this process the docker group (loginIsMissing) it says so and ends the first run,
// at a terminal or not. Otherwise, at a terminal when this account cannot
// reach Docker: on Ubuntu 26.04 it says it installs what is missing and
// installs it through one sudo, with the AppArmor profile where the
// machine lacks that too, asking nothing, since CYFR does not run
// without either (installRequirements); on macOS and Windows it
// waits for Docker Desktop (awaitDockerDesktop). Where it installs nothing,
// with no terminal or on another system, a Docker that does not answer
// ends the first run there, saying so and how to get it (dockerNeeded),
// before one CYFR per computer is asked of Docker (oneCYFR). It answers
// true when the run
// ends here, the rest of it run in a process carrying the docker group or
// Docker Desktop declined, false when this process goes on to prepare
// the project. Running cyfr up again is the retry.
func prepareMachine(ctx context.Context, again continuation, out, errOut io.Writer) (bool, error) {
	// Only a new login cures this, with a terminal or without, so it is
	// said before anything is installed or written.
	if loginIsMissing(ctx) {
		return true, fmt.Errorf("%s. Then run `%s` again", loginAgain, commandSaid(again.said))
	}
	if !personAtTerminal() {
		return false, dockerNeeded(ctx, again.typed())
	}
	if system := machine.system(); system == "darwin" || system == "windows" {
		if machine.reachable(ctx) {
			return false, nil
		}
		return awaitDockerDesktop(ctx, system, out)
	}
	if machine.reachable(ctx) {
		return false, nil
	}
	if !machine.supported() {
		return false, dockerNeeded(ctx, again.typed())
	}
	account, err := user.Current()
	if err != nil {
		return false, err
	}
	if commands := requirementCommands(account.Username); len(commands) > 0 {
		if err := installRequirements(ctx, out, account.Username, commands, again.typed()); err != nil {
			return false, err
		}
		if machine.reachable(ctx) {
			return false, nil
		}
	}
	return continueWithGroup(ctx, again, account.Username, out, errOut)
}

// installRequirements is the first run's one root step on Ubuntu 26.04 at
// a terminal: what account lacks of Docker (commands), and where this
// machine lacks the AppArmor profile built into this cyfr
// (appArmorNeeded), the profile's two commands after them, so the run's
// later offer of it finds it loaded. It says once what CYFR needs, refuses
// an account that does not administer the machine (mayAdminister), shows
// every command and goes to sudo once (rootStep). Under that one login it
// runs Docker's commands with the terminal on their input, as apt and
// dpkg may ask the person, then the profile's with the profile on theirs,
// as ensureAppArmor does: only its own two commands ever read it. sudo's
// own prompt comes again only where the first run outlasts the login sudo
// keeps. sudo's login is forgotten once, on every exit after
// mayAdminister. A failure stops there and says which of Docker and the
// profile is in place (inPlace).
func installRequirements(ctx context.Context, out io.Writer, account string, commands []string, again string) error {
	profile := appArmorNeeded()
	about, interrupted := "These commands install what is missing, as root:", "Interrupted; Docker was not installed, so nothing was changed."
	shown := commands
	fmt.Fprintln(out, "CYFR needs Docker on this machine.")
	if profile {
		fmt.Fprintln(out, appArmorLacking+".")
		shown = append(slices.Clone(commands), appArmorCommands(apparmor.ProfileName)...)
		about = "These commands install what is missing, as root. The last two read the profile from the cyfr command:"
		interrupted = "Interrupted; neither Docker nor the AppArmor profile was installed, so nothing was changed."
	}
	if err := mayAdminister(commands, profile, out, again); err != nil {
		return err
	}
	defer machine.forget()
	if err := rootStep(ctx, out, about, shown, again, interrupted); err != nil {
		return err
	}
	failed := func() error {
		if !profile {
			return fmt.Errorf("Installing what CYFR needs failed. Fix what is shown above, then run `%s` again", again)
		}
		return fmt.Errorf("Installing what CYFR needs failed: %s. Fix what is shown above, then run `%s` again", inPlace(account), again)
	}
	if machine.apply(out, commands) != nil {
		return failed()
	}
	if profile && machine.applyInput(appArmorCommands(apparmor.ProfileName), apparmor.Profile) != nil {
		return failed()
	}
	return nil
}

// inPlace says which of Docker and the AppArmor profile this machine
// holds, as observed: Docker by nothing left of it to install for account
// (requirementCommands), the profile by the kernel's own list.
func inPlace(account string) string {
	docker, profile := len(requirementCommands(account)) == 0, !appArmorNeeded()
	switch {
	case docker && profile:
		return "Docker and the AppArmor profile " + apparmor.ProfileName + " are in place"
	case docker:
		return "Docker is in place, and the AppArmor profile " + apparmor.ProfileName + " is not"
	case profile:
		return "the AppArmor profile " + apparmor.ProfileName + " is in place, and Docker is not"
	}
	return "neither Docker nor the AppArmor profile " + apparmor.ProfileName + " is in place"
}

// dockerDesktopPage is where Docker offers Docker Desktop's installer for
// macOS and Windows.
const dockerDesktopPage = "https://www.docker.com/products/docker-desktop/"

// dockerEnginePage is Docker's own page on installing it on Linux.
const dockerEnginePage = "https://docs.docker.com/engine/install/"

// dockerDesktop is where Docker Desktop is installed on system, and the
// folder of the docker program it carries. A test stands in for it.
var dockerDesktop = func(system string) (app, bin string) {
	if system == "darwin" {
		return "/Applications/Docker.app", "/Applications/Docker.app/Contents/Resources/bin"
	}
	app = filepath.Join(os.Getenv("ProgramFiles"), "Docker", "Docker")
	return app, filepath.Join(app, "resources", "bin")
}

// dockerDesktopPrompts are what the system asks while Docker Desktop
// installs: its prompt, not CYFR's.
var dockerDesktopPrompts = map[string]string{
	"darwin":  "While Docker Desktop installs, macOS asks for this Mac's login password or Touch ID.",
	"windows": `While Docker Desktop installs, Windows asks "Do you want to allow this app to make changes to your device?": answer Yes.`,
}

// dockerPoll is how often the first run asks whether Docker answers yet.
var dockerPoll = 2 * time.Second

// awaitDockerDesktop is the first run's first step on macOS and Windows while Docker
// does not answer. Without Docker Desktop it offers to open Docker's own
// installer page and says what the installer's prompt will be; declined,
// the run ends having written nothing. Then it waits, writing nothing, until
// Docker answers, with Docker Desktop's own docker program on this
// process's PATH, since a terminal opened before the install lacks it; an
// interrupt ends the run there.
func awaitDockerDesktop(ctx context.Context, system string, out io.Writer) (bool, error) {
	app, bin := dockerDesktop(system)
	if _, err := os.Stat(app); err != nil {
		answer, err := ask(ctx, bufio.NewReader(askInput), out, "CYFR needs Docker Desktop on this machine.\nOpen Docker's installer page? (yes/no)", "yes")
		if err != nil {
			return false, interruption{errQuestionInterrupted}
		}
		if !strings.EqualFold(answer, "yes") && !strings.EqualFold(answer, "y") {
			fmt.Fprintln(out, "Nothing was opened or written. Install Docker Desktop, then run cyfr up again.")
			return true, nil
		}
		if err := launchBrowser(dockerDesktopPage); err != nil {
			fmt.Fprintf(out, "Could not open a browser here (%v). Open %s yourself.\n", err, dockerDesktopPage)
		}
		fmt.Fprintln(out, dockerDesktopPrompts[system])
	} else {
		fmt.Fprintln(out, "Docker Desktop is installed but does not answer yet. Start it.")
	}
	fmt.Fprintln(out, "Setup continues when Docker answers. Nothing is written until then. Ctrl+C stops here.")
	if err := os.Setenv("PATH", os.Getenv("PATH")+string(os.PathListSeparator)+bin); err != nil {
		return false, err
	}
	tick := time.NewTicker(dockerPoll)
	defer tick.Stop()
	for !machine.reachable(ctx) {
		select {
		case <-ctx.Done():
			return false, interruption{errQuestionInterrupted}
		case <-tick.C:
		}
	}
	fmt.Fprintln(out, "Docker answers. Continuing.")
	return false, nil
}

// dockerAnnotation marks a command that reaches Docker, and with it each
// command under it: the root's one step (withDockerGroup) runs before it.
const dockerAnnotation = "cyfr.docker"

// startsAnnotation marks a command that starts the stack as .env stands,
// itself and none under it: the root's one step refuses a device .env names
// that this machine does not have (refuseDevices) before it. A command
// that writes .env's devices before its start (update, restore), or starts
// nothing (down, uninstall, access status), carries none.
const startsAnnotation = "cyfr.starts"

// needsDocker is whether c or a command above it carries dockerAnnotation.
func needsDocker(c *cobra.Command) bool {
	for ; c != nil; c = c.Parent() {
		if c.Annotations[dockerAnnotation] != "" {
			return true
		}
	}
	return false
}

// withDockerGroup is the first step of every command that reaches Docker
// (needsDocker), in a terminal older than the account's docker group: the
// command again, as it was given, through sg, so no person has to refresh
// the terminal and every step of its run reaches Docker. It asks Docker
// nothing unless this process lacks the group /etc/group gives its
// account (staleGroup, two reads of id), so a terminal that holds the
// group, or an account outside it, pays no Docker call; only then does it
// ask whether Docker answers this process all the same, a rootless Docker
// included, within groupProbe. It answers true when the second run did the
// work; with no sg to run it with it says to log in again
// (continueWithGroup). A ctx that ends in the step ends the command: an
// interruption, never carried into its run.
func withDockerGroup(ctx context.Context, c *cobra.Command, args []string, out, errOut io.Writer) (bool, error) {
	if !machine.supported() {
		return false, nil
	}
	account, err := user.Current()
	if err != nil {
		return false, err
	}
	if !staleGroup(ctx, account.Username) {
		return false, stepInterrupted(ctx)
	}
	probe, stop := context.WithTimeout(ctx, groupProbe)
	answers := machine.reachable(probe)
	stop()
	if err := stepInterrupted(ctx); err != nil || answers {
		return false, err
	}
	return continueWithGroup(ctx, continued(c, args), account.Username, out, errOut)
}

// whyNoLogin is why Docker does not answer a process older than the
// group, read within groupProbe (seeDocker, dockerSentence); none where
// it answers. A ctx that ends meanwhile is an interruption.
func whyNoLogin(ctx context.Context) (string, error) {
	probe, stop := context.WithTimeout(ctx, groupProbe)
	defer stop()
	seen := seeDocker(probe, true)
	if err := stepInterrupted(ctx); err != nil {
		return "", err
	}
	// A Docker that did not answer within the bound is one that does not
	// answer, never one that was not waited for.
	seen.cancelled = false
	why, _ := dockerSentence(seen)
	return why, nil
}

// groupProbe bounds every question the group step asks Docker.
var groupProbe = 10 * time.Second

// stepInterrupted is the interruption of a step whose ctx ended, none
// while it runs.
func stepInterrupted(ctx context.Context) error {
	if ctx.Err() != nil {
		return interruption{errQuestionInterrupted}
	}
	return nil
}

// loginAgain is said where only a new login gives this account the docker
// group: there is no sg, which is also newgrp, both of them an optional
// package's on Ubuntu 26.04.
const loginAgain = "Docker does not answer this account until you log out and in again"

// dockerSeen is what asking Docker showed this process: all the Docker
// sentence is written from (dockerSentence).
type dockerSeen struct {
	// cancelled is the asking ended before Docker was heard.
	cancelled bool
	// hereErr is where Docker runs its containers left unread; here is
	// that its endpoint is this computer's own socket or pipe.
	hereErr error
	here    bool
	answers bool
	// absent is there being no docker program to ask; refusal and said
	// what docker's stderr said where it did not answer.
	absent  bool
	refusal access.DockerRefusal
	said    string
	// stale is the account's docker group being newer than this process,
	// which has no way into it but a new login.
	stale bool
}

// seeDocker asks Docker where it runs its containers, whether it answers
// this process, and where it does not, what it said; stale is the
// membership the caller observed.
func seeDocker(ctx context.Context, stale bool) dockerSeen {
	s := dockerSeen{stale: stale}
	s.here, s.hereErr = machine.dockerHere(ctx)
	if s.hereErr == nil && s.here {
		s.answers = machine.reachable(ctx)
	}
	if !s.answers && (s.hereErr != nil || s.here) {
		s.refusal, s.said, s.absent = machine.refusal(ctx)
	}
	s.cancelled = ctx.Err() != nil
	return s
}

// dockerSentence is the one sentence of why Docker does not answer this
// account, none where it does, and whether installing or starting Docker
// here, or giving the account its group, is what is missing
// (dockerRemedy). It names a cause only where s saw it: a new login only
// for this computer's own socket refusing a process older than the
// account's group, the daemon's own error in its words.
func dockerSentence(s dockerSeen) (why string, fixable bool) {
	switch {
	case s.cancelled:
		return "Docker was not waited for", false
	case s.absent:
		return "Docker is not installed here", true
	case s.hereErr != nil:
		return "Docker did not say where it runs containers", true
	case !s.here:
		return "Docker here runs containers on another computer, so CYFR cannot be set up on this one with it", false
	case s.answers:
		return "", false
	case s.refusal == access.RefusalDenied && s.stale:
		return loginAgain, false
	case s.refusal == access.RefusalDaemon:
		return "Docker's daemon refused this account: " + s.said, false
	case s.refusal == access.RefusalUnsaid && s.said != "":
		return "Docker does not answer this account: " + s.said, false
	case s.said != "":
		return "Docker does not answer this account: " + s.said, true
	}
	return "Docker does not answer this account", true
}

// loginIsMissing is whether only a new login lets this process reach
// Docker: this computer's own Docker does not answer it, /etc/group lists
// its account in the docker group, the process is older than that, there
// is no sg to reach the group with, and Docker's socket refused this
// process when asked: a daemon's own refusal is no missing login.
func loginIsMissing(ctx context.Context) bool {
	if _, err := os.Stat(sgProgram); err == nil || !olderThanGroup(ctx) {
		return false
	}
	why, _ := whyNoLogin(ctx)
	return why == loginAgain
}

// sgProgram runs a command with a group the account's processes do not
// carry yet, without a password when /etc/group lists the account in it;
// tests stand in for it.
var sgProgram = "/usr/bin/sg"

// staleGroup is whether /etc/group lists account in the docker group and
// this process lacks it, being older than that.
func staleGroup(ctx context.Context, account string) bool {
	return slices.Contains(machine.groups(ctx, account), dockerGroup) && !slices.Contains(machine.groups(ctx, ""), dockerGroup)
}

// olderThanGroup is whether this process lacks the docker group its account
// is in (staleGroup), on the one system that has that group.
func olderThanGroup(ctx context.Context) bool {
	if machine.system() != "linux" {
		return false
	}
	account, err := user.Current()
	return err == nil && staleGroup(ctx, account.Username)
}

// continueWithGroup runs cyfr again with argv, the command's words and
// the flags and arguments the person gave, through sg with the docker
// group (groupRun), with this process's terminal and directory. It
// answers false, having run nothing, when /etc/group does not list the
// account in the group, and when this process already has it: sg would
// give it nothing, and its child would land here again. With no sg, or a
// program path sg's string cannot carry as it is (groupRun), it runs
// nothing and says why Docker does not answer: to log in again
// (loginAgain) only where its socket refused this process, naming the
// command to run again as the person gave it (commandSaid). A Ctrl-C at the
// terminal reaches the second run by itself, which may take it as an answer
// (untilCtrlC), so this process leaves it to that one. Any other signal that
// ends this process's ctx (Main) is passed to the
// second run, so a stop from outside stops the work, and this process
// exits as the second run did: with its status, or with 128 and the number
// of the signal that killed it, as a shell reports one.
func continueWithGroup(ctx context.Context, c continuation, account string, out, errOut io.Writer) (bool, error) {
	if !staleGroup(ctx, account) {
		return false, nil
	}
	again := "Then run `" + commandSaid(c.said) + "` again"
	self, err := os.Executable()
	if err != nil {
		return true, fmt.Errorf("cyfr could not restart itself with the docker group (%v). Run `newgrp docker`, or log out and in again. %s", err, again)
	}
	cmd, err := groupRun(sgProgram, self, c.run)
	if err != nil {
		why, err := whyNoLogin(ctx)
		if err != nil || why == "" {
			return false, err
		}
		return true, fmt.Errorf("%s. %s", why, again)
	}
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, out, errOut
	if personAtTerminal() {
		its := func() bool { return true }
		takesCtrlC.Store(&its)
		defer takesCtrlC.CompareAndSwap(&its, nil)
	}
	if err := cmd.Start(); err != nil {
		return true, fmt.Errorf("cyfr could not continue with the docker group (%v). Run `newgrp docker`, or log out and in again. %s", err, again)
	}
	done := make(chan struct{})
	go func() {
		select {
		case <-ctx.Done():
			_ = cmd.Process.Signal(syscall.SIGTERM)
		case <-done:
		}
	}()
	err = cmd.Wait()
	close(done)
	var exit *exec.ExitError
	switch {
	case errors.As(err, &exit):
		if status, ok := exit.Sys().(syscall.WaitStatus); ok && status.Signaled() {
			return true, handedOver{128 + int(status.Signal())}
		}
		return true, handedOver{exit.ExitCode()}
	case err != nil:
		return true, fmt.Errorf("cyfr could not continue with the docker group (%v). Run `newgrp docker`, or log out and in again. %s", err, again)
	}
	return true, nil
}

// groupWord is the one word sg's string carries after this program's
// path, and groupRunVar the variable the second run reads its arguments
// from: sg hands its string to the account's login shell, whatever that
// is (dash, bash, fish, tcsh), and no value of the person's travels where
// a shell reads it.
const (
	groupWord   = "--continue-with-docker-group"
	groupRunVar = "CYFR_DOCKER_GROUP_RUN"
)

// plainPath is the program path sg's string carries as it is: characters
// every shell reads alike, unquoted.
var plainPath = regexp.MustCompile(`^/[A-Za-z0-9/._+-]*$`)

// groupRun is self run again with argv through sg with the docker group,
// for continueWithGroup, in this process's environment: sg's string is
// `exec <self> --continue-with-docker-group`, and argv travels in
// groupRunVar, JSON in unpadded URL-safe base64, which no shell reads and
// no value breaks out of. A self outside plainPath is refused: the caller
// runs nothing through sg. sg is setuid, so glibc drops its unsafe
// variables (TMPDIR, LD_LIBRARY_PATH, TZDIR, LOCALDOMAIN and the rest)
// from the second run's environment, which keeps every other one: there
// os.TempDir is /tmp. The account's login shell runs its own startup files
// first.
func groupRun(sg, self string, argv []string) (*exec.Cmd, error) {
	if !plainPath.MatchString(self) {
		return nil, fmt.Errorf("the program's path %q is not one sg's command line carries as it is", self)
	}
	if _, err := os.Stat(sg); err != nil {
		return nil, err
	}
	data, err := json.Marshal(argv)
	if err != nil {
		return nil, err
	}
	cmd := exec.Command(sg, dockerGroup, "-c", "exec "+self+" "+groupWord)
	cmd.Env = append(slices.DeleteFunc(os.Environ(), func(e string) bool { return strings.HasPrefix(e, groupRunVar+"=") }),
		groupRunVar+"="+base64.RawURLEncoding.EncodeToString(data))
	return cmd, nil
}

// takeGroupRun is the command line of a second run groupRun started:
// args, this process's own, are groupWord alone, and the arguments are
// groupRunVar's. The variable is removed from the environment first,
// whatever the arguments, so nothing this process starts inherits it.
func takeGroupRun(args []string) ([]string, bool, error) {
	value, set := os.LookupEnv(groupRunVar)
	os.Unsetenv(groupRunVar)
	if len(args) != 1 || args[0] != groupWord {
		return nil, false, nil
	}
	if !set {
		return nil, true, errors.New("cyfr was asked to continue with the docker group, but was given no command")
	}
	data, err := base64.RawURLEncoding.DecodeString(value)
	var argv []string
	if err == nil {
		err = json.Unmarshal(data, &argv)
	}
	if err != nil {
		return nil, true, fmt.Errorf("cyfr was asked to continue with the docker group, but the command it was given could not be read (%v)", err)
	}
	return argv, true, nil
}

// groupRunning is whether this process is a second run through the
// docker group (groupRun): the terminal that started it lacks the group
// until its next login, so a bare docker command it is told to run there
// is refused.
var groupRunning bool

// groupLogin is why a bare docker command fails in the terminal of a run
// through the group (groupRunning), said where cyfr gives one to run
// there: the uninstall's volume command.
const groupLogin = "the docker group applies from your next login"

// commandSaid is the command a person runs again: cyfr and argv, each
// word quoted for a shell where it needs it.
func commandSaid(argv []string) string {
	words := []string{"cyfr"}
	for _, w := range argv {
		words = append(words, shellWord(w))
	}
	return strings.Join(words, " ")
}

// shellWord is w as one word of a command a person pastes into sh, quoted
// where it needs it.
func shellWord(w string) string {
	if plainWord.MatchString(w) {
		return w
	}
	return shellQuote([]string{w})
}

// plainWord is a word a shell reads as it is.
var plainWord = regexp.MustCompile(`^[A-Za-z0-9@%+=:,./_-]+$`)

// shellQuote joins argv as one command line for sh -c: each word in single
// quotes, a single quote within it closed, escaped and reopened, so sh
// reads every word back as it is.
func shellQuote(argv []string) string {
	words := make([]string, len(argv))
	for i, w := range argv {
		words[i] = "'" + strings.ReplaceAll(w, "'", `'\''`) + "'"
	}
	return strings.Join(words, " ")
}

// continuation is a command to run again: run, the second run's command
// line, every flag and argument as given; and said, the words a sentence
// gives a person to run it again (commandSaid), where a flag marked
// credentialFlag stands with credentialPlaceholder for its value and a
// hidden flag, one only cyfr passes itself, is not named at all.
type continuation struct{ run, said []string }

// typed is the command a sentence gives the person to run again: the one
// they gave, or cyfr up for a first run no command line started.
func (c continuation) typed() string {
	if len(c.said) == 0 {
		return "cyfr up"
	}
	return commandSaid(c.said)
}

// credentialFlag marks a flag whose value is a credential: no sentence
// prints its value back (continued).
const credentialFlag = "cyfr.credential"

// credentialPlaceholder stands where a credential's value was.
const credentialPlaceholder = "YOUR-KEY"

// continued is c run again with args: its words, each flag the person
// gave, as --name=value or --name for a switch given on, then args, none
// of which begins with a dash: a word its command line checked, or a path
// made absolute (enterFolder).
func continued(c *cobra.Command, args []string) continuation {
	words := strings.Fields(strings.TrimPrefix(c.CommandPath(), c.Root().Name()+" "))
	again := continuation{run: slices.Clone(words), said: slices.Clone(words)}
	c.Flags().VisitAll(func(f *pflag.Flag) {
		if !f.Changed {
			return
		}
		word := "--" + f.Name + "=" + f.Value.String()
		if f.Value.Type() == "bool" && f.Value.String() == "true" {
			word = "--" + f.Name
		}
		again.run = append(again.run, word)
		switch {
		case f.Hidden:
		case f.Annotations[credentialFlag] != nil:
			again.said = append(again.said, "--"+f.Name+"="+credentialPlaceholder)
		default:
			again.said = append(again.said, word)
		}
	})
	again.run, again.said = append(again.run, args...), append(again.said, args...)
	return again
}
