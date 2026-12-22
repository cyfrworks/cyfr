// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"embed"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"os/user"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/desktop"
	"github.com/cyfr/codex/internal/holder"
	"github.com/cyfr/codex/internal/release"
	"github.com/cyfr/codex/internal/shell"
	"github.com/cyfr/codex/internal/version"
	"github.com/cyfr/codex/internal/wayland"
	"github.com/spf13/cobra"
)

//go:embed screen
var screenFiles embed.FS

const (
	screenDir  = ".cyfr/screen"
	screenUnit = "/etc/systemd/system/cyfr-screen.service"
	// appPackage is the CYFR app's Linux package (desktop/scripts/build.mjs),
	// the screen's browser, which the launcher runs.
	appPackage = "cyfr-desktop"
	// screenAppFile is where `cyfr access screen on` keeps the app's
	// package it fetched, the account's alone, until the command ends.
	screenAppFile = screenDir + "/" + appPackage + ".deb"
)

// appCyfr is the cyfr inside the installed CYFR app (installedAppCyfr),
// the one that runs the screen's shell; a variable so tests stand in for
// it.
var appCyfr = installedAppCyfr

// appProgram is the CYFR app's own program in its package.
const appProgram = "/opt/cyfr/CYFR"

// appPackageSum and fetchAppPackage are release.PackageChecksum and
// release.FetchPackage, variables so tests stand in for the release.
var (
	appPackageSum   = release.PackageChecksum
	fetchAppPackage = release.FetchPackage
)

// screenPath is a project path the service's unit can hold as it is.
var screenPath = regexp.MustCompile(`^[A-Za-z0-9/._-]+$`)

var accessScreenCmd = &cobra.Command{
	Use:         "screen <on|off>",
	Annotations: map[string]string{hostingAnnotation: "yes"},
	Short:       "Show CYFR on this machine's own screen, or give the screen back to its login prompt",
	Long: `Show CYFR full-screen on this machine's own screen at power-on, alone on it with no login prompt, on Ubuntu 26.04 LTS on amd64 or arm64. The screen runs the CYFR app on this machine, self-contained: it gets you your @name, with a PIN (a passphrase on a machine without a TPM chip) and this box as its first device, and shows your recovery code, or adds the box to the account you have once a device of yours approves it; then it opens Prism. It locks after five minutes without input, whatever is playing on it, at a suspend and from its Lock, and unlocks with the PIN. It never starts or stops CYFR.

  on   shows CYFR on the screen from the next power-on: it says what it does, shows the commands and runs them through one sudo, asking nothing; Ctrl-C at sudo's prompt stops with nothing changed. Where the machine lacks the CYFR app of this cyfr's release, it first downloads the app's package and installs it only as the release's signed checksums name it. Run it again to rewrite what shows CYFR.
  off  gives the screen back to its login prompt, leaving the packages, the CYFR app among them`,
	Example: `  cyfr access screen on
  cyfr access screen off`,
	// The word, and a machine the screen cannot show CYFR on, are refused
	// before CYFR's folder is looked for (enterFolder): cobra checks Args
	// first.
	Args: func(cmd *cobra.Command, args []string) error {
		if err := oneWord("cyfr access screen", []string{"on", "off"}, args); err != nil {
			return err
		}
		if args[0] == "on" {
			return screenMachine()
		}
		return nil
	},
	RunE: func(cmd *cobra.Command, args []string) error {
		ctx := cmd.Context()
		if ctx == nil {
			ctx = context.Background()
		}
		if args[0] == "off" {
			return screenOff(ctx, cmd.OutOrStdout())
		}
		return runScreenOn(ctx, cmd.OutOrStdout())
	},
}

// runScreenOn is `cyfr access screen on`: screenOn, then the next step.
func runScreenOn(ctx context.Context, out io.Writer) error {
	if err := screenOn(ctx, out); err != nil {
		return err
	}
	fmt.Fprintln(out, "The screen starts at the next boot. Where CYFR does not run, start it with `cyfr up`; then run `sudo reboot`.")
	return nil
}

// screenShellCmd and screenAppCmd are the screen's own, which the CYFR app
// and the screen's launcher run, and no person.
var screenShellCmd = &cobra.Command{
	Use:    "screen-shell",
	Hidden: true,
	Short:  "Run this machine's screen: its pages, keyboard and idle lock, for the CYFR app that started it (the app runs it)",
	Args:   cobra.NoArgs,
	RunE: func(cmd *cobra.Command, _ []string) error {
		return runScreenShell(cmd.Context(), shell.ListenLoopback, os.Stdin, os.Stdout)
	},
}

var screenAppCmd = &cobra.Command{
	Use:    "screen-app DIR",
	Hidden: true,
	Short:  "Start the CYFR app as this machine's screen for the project in DIR, on the route its CYFR takes (the screen's launcher runs it)",
	Args:   cobra.ExactArgs(1),
	RunE: func(_ *cobra.Command, args []string) error {
		return screenExec(screenAppArgs(args[0]))
	},
}

// screenAppArgs is the CYFR app's command line as this machine's screen
// for the project in dir, which becomes the app's process (screenExec).
// The route to the folder's CYFR comes with its proposal, as on a
// desktop, and the app sets it on that CYFR's own stores. The folder is
// read as This box is pressed, by the chooser or the person: one that
// cannot be read is said there, beside the list, and pressing This box
// again reads it again.
func screenAppArgs(dir string) []string {
	return []string{appProgram, "--screen-project=" + dir}
}

func init() {
	accessCmd.AddCommand(accessScreenCmd)
	internalCmd.AddCommand(screenShellCmd, screenAppCmd)
}

// screenPossible is a machine `cyfr access screen on` runs on: one the CYFR app
// is released for.
func screenPossible() bool {
	arch := machine.arch()
	return askTerminal() && machine.supported() && (arch == "amd64" || arch == "arm64")
}

// screenMachine refuses a machine whose screen cannot show CYFR.
func screenMachine() error {
	switch {
	case !screenPossible():
		return errors.New("`cyfr access screen on` runs at a terminal on Ubuntu 26.04 LTS on amd64 or arm64, as your own account")
	case machine.displayManager():
		return errors.New("This machine's display manager has the screen. Stop it, then run `cyfr access screen on` again")
	}
	return nil
}

// screenOffered is a screen `cyfr access screen on` would show CYFR on
// (screenAllowed) and that does not: its cyfr-screen service neither
// enabled nor running. The question of another way in offers it there
// (askWayIn).
func screenOffered() bool {
	if _, _, err := screenAllowed(); err != nil {
		return false
	}
	enabled, active, _ := machine.screenService()
	return !enabled && !active
}

// screenStatus is cyfr access status's line for this machine's own
// screen, read from its cyfr-screen service as cyfr up's ending reads it
// (machine.screenService): it shows CYFR where the service runs, from the
// next power-on where it is enabled and has not started, and on Ubuntu
// 26.04, where it could, it does not; elsewhere "".
func screenStatus() string {
	enabled, active, _ := machine.screenService()
	switch {
	case active:
		return "This machine's own screen: shows CYFR"
	case enabled:
		return "This machine's own screen: shows CYFR from the next power-on"
	case machine.supported():
		return "This machine's own screen: does not show CYFR"
	}
	return ""
}

// screenAllowed is what `cyfr access screen on` refuses before it says
// anything: a machine
// whose screen cannot show CYFR (screenMachine), a folder path the
// service's unit cannot hold (screenSite) and an account outside the sudo
// and admin groups (screenAdministrator). Otherwise it is the project
// directory and the account the screen's files name.
func screenAllowed() (string, string, error) {
	if err := screenMachine(); err != nil {
		return "", "", err
	}
	dir, account, err := screenSite()
	if err != nil {
		return "", "", err
	}
	if err := screenAdministrator("cyfr access screen on"); err != nil {
		return "", "", err
	}
	return dir, account, nil
}

// screenOn writes what shows CYFR into the project, then installs it
// through one sudo, asking nothing: the person typed the command
// (rootStep). It starts nothing, so the terminal it runs in is never taken
// away, on tty1 included: the screen starts at the next boot. It runs in
// CYFR's folder: its entry refused one that holds no CYFR (enterFolder).
func screenOn(ctx context.Context, out io.Writer) error {
	dir, account, err := screenAllowed()
	if err != nil {
		return err
	}
	sum, err := screenAppSum(ctx)
	if ctx.Err() != nil {
		return interruptedStep(screenInterrupted, "cyfr access screen on")
	}
	if err != nil {
		return err
	}
	// The package is fetched before sudo asks, so a slow download outlasts
	// no login, and removed as the command ends; the files the commands
	// install are written once sudo has the login, so a refusal or an
	// interrupt leaves the project as it was.
	if sum != "" {
		app, err := screenFetchApp(ctx, out, sum)
		defer app.remove()
		if ctx.Err() != nil {
			return interruptedStep(screenInterrupted, "cyfr access screen on")
		}
		if err != nil {
			return err
		}
	}
	commands := screenCommands(dir, account, sum)
	defer machine.forget()
	if err := rootStep(ctx, out, "These commands show CYFR on this machine's own screen from its next power-on, as root:", commands, "cyfr access screen on", screenInterrupted); err != nil {
		return err
	}
	if _, err := writeScreenFiles(dir, account); err != nil {
		return fmt.Errorf("cyfr access screen on could not write %s (%v)", screenDir, err)
	}
	if machine.apply(out, commands) != nil {
		return errors.New("Showing CYFR on this screen failed. Fix what is shown above, then run `cyfr access screen on` again")
	}
	return nil
}

// screenInterrupted is what `cyfr access screen on` interrupted before
// root ran anything left (interruptedStep).
const screenInterrupted = "Interrupted; CYFR was not put on this machine's screen, so nothing was changed."

// screenAdministrator refuses an account outside the sudo and admin groups
// before anything is said of the screen or written, in words alone:
// the screen is this account's, so it cannot be set up from another, and
// CYFR prints no command that grants an account sudo.
func screenAdministrator(again string) error {
	account, administers, err := administrator()
	if err != nil || administers {
		return err
	}
	return fmt.Errorf("Your account, %s, is not in the sudo or admin group, so CYFR does not run commands as root for it. Nothing was changed. Whoever administers this machine can add your account to the sudo group; then run `%s` again", account, again)
}

// screenSite is the project directory and the account the screen's files
// name: the working directory, refused when the service's unit could not
// hold its path as it is, and this account.
func screenSite() (string, string, error) {
	dir, err := os.Getwd()
	if err != nil {
		return "", "", err
	}
	if !screenPath.MatchString(dir) {
		return "", "", fmt.Errorf("`cyfr access screen on` needs CYFR's folder at a path of letters, digits and / . _ - alone, and it is %q", dir)
	}
	account, err := user.Current()
	if err != nil {
		return "", "", err
	}
	return dir, account.Username, nil
}

// screenAppSum is the sha256 the signed checksums of this cyfr's release
// name for the CYFR app's package for this machine, read before anything is
// said, downloaded or written, or "" where the machine holds the app of
// this release already (machine.appRelease). A development build, with no
// release to read, is refused.
func screenAppSum(ctx context.Context) (string, error) {
	if machine.appRelease() == version.Version {
		return "", nil
	}
	if !release.IsVersion(version.Version) {
		return "", fmt.Errorf("This cyfr is a development build (%s), so there is no release of the CYFR app to download for it, and this machine has none installed at it. Install the CYFR app's package built with this cyfr, then run `cyfr access screen on` again", version.Version)
	}
	sum, err := appPackageSum(ctx, version.Version, "linux", machine.arch())
	if err != nil {
		return "", fmt.Errorf("The signed checksums of release %s could not be read for the CYFR app, so nothing was installed (%v). Run `cyfr access screen on` again", version.Version, err)
	}
	return sum, nil
}

// fetchedApp is the CYFR app's package `cyfr access screen on` fetched
// into screenAppFile; the zero fetchedApp is none.
type fetchedApp struct {
	fetched bool
	// made are the folders the fetch made, removed with the file when the
	// command ends, so the project is left as it was unless the screen's
	// files were written into them since.
	made []string
}

// screenFetchApp downloads the CYFR app's package of this cyfr's release
// for this machine into screenAppFile, mode 0600, its bytes kept only once
// their sha256 is sum, the one screenAppSum read.
func screenFetchApp(ctx context.Context, out io.Writer, sum string) (fetchedApp, error) {
	app := fetchedApp{fetched: true}
	for _, d := range []string{filepath.Dir(screenDir), screenDir} {
		if !fileExists(d) {
			if err := os.Mkdir(d, 0o700); err != nil {
				return app, fmt.Errorf("cyfr access screen on could not make %s (%v)", d, err)
			}
			app.made = append([]string{d}, app.made...)
		}
	}
	fmt.Fprintf(out, "Downloading the CYFR app, release %s for %s, and checking it against the release's signed checksums.\n", version.Version, machine.arch())
	data, err := fetchAppPackage(ctx, version.Version, "linux", machine.arch(), sum)
	if err != nil {
		return app, fmt.Errorf("The CYFR app could not be downloaded, so nothing was installed (%v). Run `cyfr access screen on` again", err)
	}
	if err := writeFileAtomic(screenAppFile, data, 0o600); err != nil {
		return app, fmt.Errorf("cyfr access screen on could not keep the CYFR app's package in %s (%v)", screenAppFile, err)
	}
	return app, nil
}

// remove removes the fetched package, and the folders the fetch made that
// nothing else was written into since.
func (a fetchedApp) remove() {
	if a.fetched {
		_ = os.Remove(screenAppFile)
	}
	for _, d := range a.made {
		_ = os.Remove(d)
	}
}

// screenCommands are the commands `cyfr access screen on` runs, the packages'
// only if needed. fonts-noto-mono has the small arrow wvkbd draws on its key
// to figures, which the app's fonts lack. app is the sha256 of the CYFR app's
// package fetched into the project, or "" where the machine has it. The package is the
// account's file, so root takes its bytes from a process of the
// account's and installs them only once it has checked them against app,
// in a folder only root may enter: a package changed after the fetch is
// never installed (stageApp).
func screenCommands(dir, account, app string) []string {
	base := machine.installed("labwc") && machine.installed("wvkbd") && machine.installed("fonts-noto-mono") && machine.installed("swayidle")
	var commands []string
	if !base || app != "" {
		commands = append(commands, "apt-get update")
	}
	if app != "" {
		commands = append(commands, stageApp(filepath.Join(dir, screenAppFile), app, account))
	}
	if !base {
		commands = append(commands, "apt-get install -y --no-install-recommends labwc wvkbd fonts-noto-mono swayidle")
	}
	files := shellQuote([]string{filepath.Join(dir, screenDir)})
	return append(commands,
		// The TPM's resource manager is the tss group's: the screen's
		// account joins it, where there is one, to keep its PIN in the chip.
		"{ ! getent group tss >/dev/null || usermod -aG tss "+shellQuote([]string{account})+"; }",
		"install -m 0644 "+files+"/cyfr-screen.service "+screenUnit,
		"systemctl daemon-reload",
		"systemctl disable getty@tty1",
		"systemctl enable cyfr-screen")
}

// stageApp is the one command that installs the CYFR app's package from
// the account's file at path, whose sha256 is sum, as root. Root never
// opens path: a process of account's own (runuser) reads it, with no more
// than account may, and hands root its bytes, which root writes into a
// folder of its own that only root may enter (mktemp -d), checks there
// against sum and hands to apt from there. A link at path to a file only
// root may read is refused as account would be, and nothing of what it
// reads is put where another account could see it. The folder is that
// command's alone, a subshell whose exit removes it on every way out, the
// read, the check or apt failing, an interrupt, or apt done, so nothing
// staged outlives it; it runs before anything of the screen is installed,
// so a failure leaves no part of the screen behind. options are apt-get
// install's own, before the package (cyfr update's).
func stageApp(path, sum, account string, options ...string) string {
	deb := "\"$d/" + appPackage + ".deb\""
	install := strings.Join(append([]string{"apt-get", "install", "-y"}, options...), " ")
	return "( trap 'rm -rf \"$d\"' EXIT && trap 'exit 1' INT TERM HUP && d=$(mktemp -d) && chmod 0700 \"$d\"" +
		" && runuser -u " + shellQuote([]string{account}) + " -- cat -- " + shellQuote([]string{path}) + " > " + deb +
		" && echo '" + sum + "  '" + deb + " | sha256sum --check --strict --quiet" +
		" && " + install + " " + deb + " )"
}

// screenOffCommands give this machine's screen back to its login prompt,
// as root: `cyfr access screen off` and `cyfr uninstall` run them.
var screenOffCommands = []string{
	"{ systemctl disable --now cyfr-screen || true; }",
	"rm -f " + screenUnit,
	"systemctl daemon-reload",
	"systemctl enable --now getty@tty1",
}

// screenOff leaves the packages, the CYFR app's among them, and the
// project. The person typed it, so it asks nothing (rootStep).
func screenOff(ctx context.Context, out io.Writer) error {
	if !askTerminal() || !machine.supported() {
		return errors.New("`cyfr access screen off` runs at a terminal on Ubuntu 26.04 LTS, as your own account")
	}
	if err := screenAdministrator("cyfr access screen off"); err != nil {
		return err
	}
	defer machine.forget()
	if err := rootStep(ctx, out, "These commands give this machine's screen back to its login prompt, as root:", screenOffCommands, "cyfr access screen off", "Interrupted; nothing was run as root, so nothing was changed."); err != nil {
		return err
	}
	if machine.apply(out, screenOffCommands) != nil {
		return errors.New("Giving the screen back failed. Fix what is shown above, then run `cyfr access screen off` again")
	}
	return nil
}

// writeScreenFiles renders the embedded files into the project, naming
// the directory and the account, which `cyfr access screen on` writes and
// `cyfr update` writes again (updateScreenFiles). They hold nothing of how
// CYFR is reached: the shell reads that from the folder each time it
// starts. It answers whether any file's bytes changed.
func writeScreenFiles(dir, account string) (bool, error) {
	fill := strings.NewReplacer("@DIR@", dir, "@ACCOUNT@", account)
	if err := os.MkdirAll(screenDir, 0o700); err != nil {
		return false, err
	}
	entries, err := screenFiles.ReadDir("screen")
	if err != nil {
		return false, err
	}
	changed := false
	for _, e := range entries {
		raw, err := screenFiles.ReadFile("screen/" + e.Name())
		if err != nil {
			return changed, err
		}
		mode := os.FileMode(0o644)
		if strings.HasSuffix(e.Name(), ".sh") {
			mode = 0o755
		}
		path, data := filepath.Join(screenDir, e.Name()), []byte(fill.Replace(string(raw)))
		if held, err := os.ReadFile(path); err != nil || !bytes.Equal(held, data) {
			changed = true
		}
		if err := writeFileAtomic(path, data, mode); err != nil {
			return changed, err
		}
	}
	return changed, nil
}

// readScreenUnit is the unit `cyfr access screen on` installed, as root
// holds it; tests stand in for it.
var readScreenUnit = func() ([]byte, error) { return os.ReadFile(screenUnit) }

// updateScreenFiles is cyfr update's step for this machine's own screen,
// run by the cyfr the update installed, in CYFR's folder: where the
// installed screen unit names this folder, it writes the folder's screen
// files again (writeScreenFiles), naming the account the unit names. They
// are derived from the program, so the program that changes brings them
// along; they are the account's own, so it takes no sudo and asks
// nothing. One line says it, where a file changed; a write that failed
// says what rewrites them. The running screen keeps what it started with
// until its next start.
func updateScreenFiles(out io.Writer) {
	unit, err := readScreenUnit()
	if err != nil {
		return
	}
	dir, account := unitSetting(unit, "WorkingDirectory"), unitSetting(unit, "User")
	there, err := os.Stat(dir)
	here, hereErr := os.Stat(".")
	if dir == "" || account == "" || err != nil || hereErr != nil || !os.SameFile(there, here) {
		return
	}
	switch changed, err := writeScreenFiles(dir, account); {
	case err != nil:
		fmt.Fprintf(out, "What shows CYFR on this machine's screen could not be rewritten for release %s (%v); run 'cyfr access screen on' to rewrite it.\n", version.Version, err)
	case changed:
		fmt.Fprintf(out, "Rewrote what shows CYFR on this machine's screen for release %s; the screen takes it at its next start, which 'sudo systemctl restart cyfr-screen' makes now.\n", version.Version)
	}
}

// unitSetting is the value of the systemd unit's first line key=value, ""
// without one.
func unitSetting(unit []byte, key string) string {
	for _, line := range strings.Split(string(unit), "\n") {
		if value, ok := strings.CutPrefix(strings.TrimSpace(line), key+"="); ok {
			return value
		}
	}
	return ""
}

// screenIdle is how long the screen waits without local input before it
// locks. It is counted from input alone (internal/idle): a video that a
// tap or click started, with sound or without, in a page or in a frame of
// one, holds off the idle notification swayidle takes, so the time is not
// swayidle's to count. One that started by itself does not.
const screenIdle = 5 * time.Minute

const (
	idleLocked    = "Locked after five minutes without use."
	suspendLocked = "Locked as this device went to sleep."
)

// runScreenShell is the screen's session inside labwc, which the CYFR app
// started in the project's folder (desktop/src/app.js): what desktop-serve
// serves the app on a desktop (desktop.Service) on loopback (listen takes
// its address), the list of CYFRs, the rail, the chooser and the device's
// pages at the CYFR selected, with this folder's CYFR its This box; the
// on-screen keyboard and the watches that lock it (screenWatches); and
// the app as the browser on those pages (screenApp), reading its main
// process's messages from in and writing its own to out, told ready once
// the keyboard and the watches are up (screenWatches.watch). While the
// keyboard or those watches are not known to work no device's page there
// unlocks, saying why. main's end, which ends its pipe, locks and ends the
// shell; this process's own end (SIGTERM, SIGINT, SIGHUP) locks before it
// exits. Every lock, a CYFR open or none, hides what is on the screen
// first (the app's hide), then ends the sessions at that CYFR, so no page
// of an unlocked session outlives it. A CYFR elsewhere gets nothing of
// this folder: no work begun for it, no setup token and no reading of its
// data's disk; and only This box makes the machine's key.
func runScreenShell(ctx context.Context, listen func() (net.Listener, error), in io.Reader, out io.Writer) error {
	_ = holder.HardenProcess()
	dir, err := os.Getwd()
	if err != nil {
		return err
	}
	ctx, stop := signal.NotifyContext(ctx, syscall.SIGTERM, syscall.SIGINT, syscall.SIGHUP)
	defer stop()
	// The compositor's own list of windows confirms each hide (screenApp).
	windows := wayland.ListWindows(ctx)
	defer windows.Close()
	// A keyboard and a suspend watch a killed shell left, the watch
	// aimed at that shell's pid.
	_ = exec.Command("pkill", "-x", "wvkbd-mobintl").Run()
	_ = exec.Command("pkill", "-f", "--", "^swayidle -d -w -C /dev/null before-sleep kill -USR1 ").Run()
	// Only the process holding the listener writes the list of CYFRs, so it
	// is taken first.
	ln, err := listen()
	if err != nil {
		return fmt.Errorf("The screen cannot take %s, which another program holds (%v)", shell.Listen, err)
	}
	device, err := shell.DeviceDir()
	if err != nil {
		ln.Close()
		return fmt.Errorf("The screen cannot show the CYFR here: %v", err)
	}
	gone := make(chan struct{})
	app := &screenApp{to: desktop.NewWriter(out, func() { close(gone) }),
		hiding: func() func() error { return windows.Mark(screenHideWithin).Closed },
		endApp: func(why error) { endScreenApp(appProgram, ln, why) }}
	// A watch lost locks, and the lock hides the page shown then, which
	// gives way to the one that says why (shell.Shell.Lock).
	watches := newScreenWatches(screenIdle, nil)
	svc := newDesktopService(ctx, device, dir, app.say)
	svc.Docker, svc.Setup, svc.Ways = nil, nil, nil
	svc.Box, svc.Hide = dir, app.hide
	svc.Homes, svc.Record = shell.Homes(filepath.Join(device, "homes.json")), filepath.Join(device, "holder.json")
	svc.Shell = func(c *shell.Config) {
		c.Unwatched = watches.Unwatched
		// Read as each page is drawn: a `cyfr update` of the folder at the
		// same address leaves this shell running, and its next lock page
		// says so.
		c.Warning = func() string { return releaseApart(dir, version.Version) }
	}
	hs := &http.Server{Handler: svc, ReadHeaderTimeout: 10 * time.Second}
	served := make(chan error, 1)
	go func() { served <- hs.Serve(ln) }()
	defer func() {
		sctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = hs.Shutdown(sctx)
		// Shutdown closes only a listener Serve has begun with.
		_ = ln.Close()
	}()

	watches.lock = svc.Lock
	watching, stopWatching := context.WithCancel(ctx)
	kept := make(chan struct{})
	go func() {
		defer close(kept)
		watches.keep(watching)
	}()
	defer func() {
		stopWatching()
		<-kept
	}()
	// ready waits for the watches' first word, worked or failed.
	select {
	case <-watches.Settled():
	case <-ctx.Done():
	}
	ran := make(chan error, 1)
	if ctx.Err() == nil {
		app.show(svc.Ready())
		svc.BeginUpdates()
		go func() { ran <- svc.Run(in) }()
	}

	var ended error
	select {
	case <-ctx.Done():
	case ended = <-ran:
	case ended = <-served:
		if errors.Is(ended, http.ErrServerClosed) {
			ended = nil
		}
	case <-gone:
		ended = errors.New("the CYFR app has gone: a message to it could not be written")
	}
	// The last lock hides as the screen's end, saying ending, after which
	// nothing shows, and is confirmed or carried out before this returns.
	svc.End()
	app.finish()
	return ended
}

// screenHideWithin is how long a hide has to be confirmed by the
// compositor (screenApp): a hide takes 6 to 727 ms from its cause on the
// screen step (tests/desktop-proof/screen/app.sh), and 2 s is that step's
// bound too.
const screenHideWithin = 2 * time.Second

// endScreenApp carries out a hide the compositor did not confirm, why
// saying what it said instead. Where this process's parent is program, the
// installed app, it closes the shell's listener, so the app's next start,
// whose cyfr takes it, finds it free, ends the app by the kernel
// (screenEndParent), and only then says why (screenSay): before, the
// saying could wait on the stuck app, the reader of this process's
// standard error. Its own lock goes on meanwhile: the proofs to CYFR,
// the channel's close and the key's erase hold the shell, which this
// process's end waits for; the app's end ends its pipe, and so the shell
// (runScreenShell). Where the parent is not the app, nothing is ended,
// and that is said.
func endScreenApp(program string, ln net.Listener, why error) {
	if err := screenEndParent(program, func() { ln.Close() }); err != nil {
		fmt.Fprintf(os.Stderr, "The lock's hide was not confirmed within %v (%v), and the CYFR app was not ended: %v.\n", screenHideWithin, why, err)
		return
	}
	screenSay(fmt.Sprintf("The lock's hide was not confirmed within %v (%v), so the CYFR app was ended from outside, and its launcher starts it again, locked.", screenHideWithin, why))
}

// releaseApart is what the screen's page says where the app's cyfr, which
// runs this shell (release ours), is another release than the one the
// folder's compose file is set to, read there and not from a container.
// The instruction is cyfr update of exactly the folder's release in the
// folder, which brings the installed app there through the system's
// package tool and leaves a folder already at it as it is. "" where they
// agree, or where either is no release.
func releaseApart(dir, ours string) string {
	set := folderRelease(dir)
	if !release.IsVersion(ours) || set == "" || set == ours {
		return ""
	}
	return fmt.Sprintf("This screen's CYFR app is release %s and the CYFR in %s is set to release %s, so the screen may not work as it should. To bring the app to release %s, run 'cyfr update --version %s' in %s.", ours, dir, set, set, set, dir)
}

// folderRelease is the release the compose file in dir runs CYFR at
// (sharedRelease), "" without one.
func folderRelease(dir string) string {
	for _, name := range access.ComposeMainFiles {
		path := filepath.Join(dir, name)
		if !fileExists(path) {
			continue
		}
		return sharedRelease(func(yield func(string, string) bool) {
			for _, image := range imagesFromCompose(path, access.HeadProfiles()) {
				repository, tag, _ := splitImageReference(image)
				if !yield(repository, tag) {
					return
				}
			}
		})
	}
	return ""
}

// sigUSR1 is Linux's SIGUSR1, named by number so this file builds where
// the screen never runs: the screen runs on Ubuntu alone.
const sigUSR1 = syscall.Signal(10)
