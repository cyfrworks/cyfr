// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix

package cmd

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"maps"
	"net/http"
	"os"
	"os/user"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/release"
	"github.com/cyfr/codex/internal/shell"
	"github.com/cyfr/codex/internal/version"
	"github.com/spf13/cobra"
)

// screenProject is a project directory on a machine that can show it.
func screenProject(t *testing.T) *standIn {
	t.Helper()
	// The device folder is the account's own (shell.DeviceDir): each test
	// has a home of its own, which its subprocesses inherit.
	t.Setenv("HOME", t.TempDir())
	t.Setenv("USERPROFILE", os.Getenv("HOME"))
	s := standInMachine(t)
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Chdir(dir)
	// The CYFR app of this cyfr's version is installed, unless a test
	// says otherwise, so screen on fetches nothing.
	s.installed, s.app = []string{appPackage}, version.Version
	for name, body := range map[string]string{"docker-compose.yml": "services: {}\n", ".env": "CYFR_BROWSER=none\nCYFR_PORT=4321\nCYFR_SETUP_TOKEN=the-token\n" + testLinkLine} {
		if err := os.WriteFile(name, []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	return s
}

func screenCommandsIn(dir string, tail ...string) []string {
	files := shellQuote([]string{filepath.Join(dir, screenDir)})
	account, _ := user.Current()
	return append([]string{
		"{ ! getent group tss >/dev/null || usermod -aG tss " + shellQuote([]string{account.Username}) + "; }",
		"install -m 0644 " + files + "/cyfr-screen.service " + screenUnit,
		"systemctl daemon-reload",
		"systemctl disable getty@tty1",
		"systemctl enable cyfr-screen",
	}, tail...)
}

// appCommand is the command that installs the CYFR app's package fetched
// into dir, whose sha256 is sum: the bytes this account's own process
// reads, written into root's own folder and checked there, are what apt
// installs, in a folder the command's own exit removes.
func appCommand(dir, sum string) string {
	account, _ := user.Current()
	return `( trap 'rm -rf "$d"' EXIT && trap 'exit 1' INT TERM HUP && d=$(mktemp -d) && chmod 0700 "$d"` +
		" && runuser -u " + shellQuote([]string{account.Username}) + " -- cat -- " + shellQuote([]string{filepath.Join(dir, screenAppFile)}) + ` > "$d/cyfr-desktop.deb"` +
		" && echo '" + sum + `  '"$d/cyfr-desktop.deb" | sha256sum --check --strict --quiet` +
		` && apt-get install -y "$d/cyfr-desktop.deb" )`
}

// fetchesTheApp stands in for the release of version, its signed checksums
// naming the sum of "the app" for this machine's package, and its package
// being body, or err when downloaded; it answers how many downloads there
// were.
func fetchesTheApp(t *testing.T, release string, body []byte, err error) *int {
	t.Helper()
	savedVersion, savedSum, savedFetch := version.Version, appPackageSum, fetchAppPackage
	t.Cleanup(func() { version.Version, appPackageSum, fetchAppPackage = savedVersion, savedSum, savedFetch })
	version.Version = release
	named := sha256.Sum256([]byte("the app"))
	appPackageSum = func(_ context.Context, v, _, arch string) (string, error) {
		if v != release || arch != "amd64" {
			t.Errorf("read the sum of the app of %s for %s", v, arch)
		}
		return hex.EncodeToString(named[:]), nil
	}
	fetched := new(int)
	fetchAppPackage = func(_ context.Context, v, _, arch, want string) ([]byte, error) {
		*fetched++
		if v != release || arch != "amd64" || want != hex.EncodeToString(named[:]) {
			t.Errorf("fetched the app of %s for %s, its sum %s", v, arch, want)
		}
		return body, err
	}
	return fetched
}

// `cyfr access screen on` reads nothing: it says what it does, shows the
// plain commands and runs them through one sudo, starting nothing, then
// forgets the login and says what is next. Where the machine lacks the
// CYFR app of this cyfr's release the commands install root's copy of its
// package, checked against the sum the release's signed checksums name;
// first it downloads that package, says so, and the file is gone after.
// Packages it has are not installed again, and with none to install it
// reads no package lists.
func TestScreenOnRunsTheCommandsThroughOneSudo(t *testing.T) {
	s := screenProject(t)
	s.installed, s.app = []string{appPackage}, "0.5.0"
	fetched := fetchesTheApp(t, "0.6.0", []byte("the app"), nil)
	askInput = noInput{t}
	dir, _ := os.Getwd()
	var out bytes.Buffer
	if err := runScreenOn(context.Background(), &out); err != nil {
		t.Fatalf("%v\n%s", err, out.String())
	}
	sum := sha256.Sum256([]byte("the app"))
	want := append([]string{
		"apt-get update",
		appCommand(dir, hex.EncodeToString(sum[:])),
		"apt-get install -y --no-install-recommends labwc wvkbd swayidle",
	}, screenCommandsIn(dir)...)
	if len(s.applied) != 1 || !slices.Equal(s.applied[0], want) {
		t.Fatalf("applied %q, want one %q", s.applied, want)
	}
	notice := "Downloading the CYFR app, release 0.6.0 for amd64, and checking it against the release's signed checksums.\n" +
		"These commands show CYFR on this machine's own screen from its next power-on, as root:\n  " + strings.Join(want, "\n  ") + "\n" +
		passwordSentence + rootStepStop + "\n"
	if *fetched != 1 || !strings.HasPrefix(out.String(), notice) {
		t.Errorf("fetched %d times, saying:\n%s\nwant it to begin:\n%s", *fetched, out.String(), notice)
	}
	if fileExists(screenAppFile) {
		t.Error("the fetched package stayed in the project")
	}
	if s.forgotten != 1 {
		t.Errorf("sudo's login was forgotten %d times", s.forgotten)
	}
	if !strings.HasSuffix(out.String(), "The screen starts at the next boot. Run `cyfr up`, then `sudo reboot`.\n") {
		t.Errorf("the output does not end on the next step:\n%s", out.String())
	}
	for _, c := range want {
		if !strings.Contains(out.String(), "\n  "+c+"\n") {
			t.Errorf("the preview lacks %q:\n%s", c, out.String())
		}
	}

	s.applied = nil
	s.installed, s.app = []string{"labwc", "wvkbd", "swayidle", appPackage}, "0.6.0"
	if err := screenOn(context.Background(), &out); err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(s.applied[0], screenCommandsIn(dir)) || *fetched != 1 {
		t.Errorf("applied %q, fetched %d times", s.applied, *fetched)
	}
}

// An app whose own cyfr answers this release, a pre-release with two
// hyphens among them, is not fetched again.
func TestScreenOnTakesTheAppThatAnswersThisRelease(t *testing.T) {
	s := screenProject(t)
	s.installed, s.app = []string{"labwc", "wvkbd", "swayidle", appPackage}, "0.6.0-alpha-test.15"
	fetched := fetchesTheApp(t, "0.6.0-alpha-test.15", []byte("the app"), nil)
	askInput = noInput{t}
	var out bytes.Buffer
	if err := screenOn(context.Background(), &out); err != nil {
		t.Fatal(err)
	}
	if *fetched != 0 || strings.Contains(out.String(), "Downloading") {
		t.Fatalf("fetched the app %d times, saying:\n%s", *fetched, out.String())
	}
}

// On arm64 `screen on` runs as on amd64: it reads the sum of the app's
// package for arm64, which a release carries beside amd64's, and fetches
// that package.
func TestScreenOnRunsOnArm64(t *testing.T) {
	s := screenProject(t)
	s.arch, s.installed = "arm64", nil
	savedVersion, savedSum, savedFetch := version.Version, appPackageSum, fetchAppPackage
	t.Cleanup(func() { version.Version, appPackageSum, fetchAppPackage = savedVersion, savedSum, savedFetch })
	version.Version = "0.6.0"
	named := sha256.Sum256([]byte("the app"))
	var asked []string
	appPackageSum = func(_ context.Context, v, _, arch string) (string, error) {
		asked = append(asked, "sum "+v+" "+arch)
		return hex.EncodeToString(named[:]), nil
	}
	fetchAppPackage = func(_ context.Context, v, _, arch, want string) ([]byte, error) {
		asked = append(asked, "fetch "+v+" "+arch)
		return []byte("the app"), nil
	}
	askInput = noInput{t}
	var out bytes.Buffer
	if err := screenOn(context.Background(), &out); err != nil {
		t.Fatalf("%v\n%s", err, out.String())
	}
	if !slices.Equal(asked, []string{"sum 0.6.0 arm64", "fetch 0.6.0 arm64"}) || len(s.applied) != 1 {
		t.Fatalf("asked %q, applied %q:\n%s", asked, s.applied, out.String())
	}
}

// The app's package is fetched only from a release: signed checksums that
// cannot be read, and a development build with no app installed at it, are
// refused before anything is downloaded or written; a package that fails
// its check is refused before sudo or anything is installed, and leaves
// the project as it was.
func TestScreenOnInstallsOnlyAVerifiedApp(t *testing.T) {
	for name, c := range map[string]struct {
		release     string
		sumErr, err error
		fetches     bool
		want        string
	}{
		"checksums that do not verify": {"0.6.0", fmt.Errorf("%w: checksums.txt for 0.6.0: no signature", release.ErrUnverified), nil, false,
			"The signed checksums of release 0.6.0 could not be read for the CYFR app, so nothing was installed"},
		"a package that fails its check": {"0.6.0", nil, fmt.Errorf("%w: cyfr-desktop_0.6.0_linux_amd64.deb does not match the release's signed checksums.txt", release.ErrUnverified), true,
			"The CYFR app could not be downloaded, so nothing was installed"},
		"a development build": {"dev", nil, nil, false, "This cyfr is a development build (dev), so there is no release of the CYFR app to download for it"},
	} {
		t.Run(name, func(t *testing.T) {
			s := screenProject(t)
			s.installed, s.app = nil, ""
			fetched := fetchesTheApp(t, c.release, []byte("the app"), c.err)
			if c.sumErr != nil {
				appPackageSum = func(context.Context, string, string, string) (string, error) { return "", c.sumErr }
			}
			askInput = noInput{t}
			before := listing(t, ".")
			var out bytes.Buffer
			err := screenOn(context.Background(), &out)
			if err == nil || !strings.Contains(err.Error(), c.want) || s.applied != nil {
				t.Fatalf("screen on answered %v, applied %q:\n%s", err, s.applied, out.String())
			}
			if after := listing(t, "."); !maps.Equal(before, after) {
				t.Errorf("the project changed:\nbefore %v\nafter  %v", before, after)
			}
			if (*fetched != 0) != c.fetches {
				t.Errorf("downloaded the app %d times", *fetched)
			}
			if strings.Contains(out.String(), "as root:") || s.authenticated != 0 {
				t.Errorf("went on to sudo %d times:\n%s", s.authenticated, out.String())
			}
		})
	}
}

// An interrupt at sudo's prompt ends `cyfr access screen on` as an
// interrupt, exit 130, saying nothing was changed: the package it fetched
// is gone, no folder it made stays, nothing ran as root, and the commands
// shown were the ones that install the package the checksums name. An
// interrupt during the download, or during the read of the release's
// checksums, ends it the same way.
func TestScreenOnInterruptedChangesNothing(t *testing.T) {
	for _, at := range []string{"sudo's prompt", "the download", "the checksums' read"} {
		t.Run(at, func(t *testing.T) {
			s := screenProject(t)
			s.installed, s.app = []string{"labwc", "wvkbd", "swayidle"}, ""
			fetched := fetchesTheApp(t, "0.6.0", []byte("the app"), nil)
			askInput = noInput{t}
			dir, _ := os.Getwd()
			before := listing(t, ".")
			var ctx context.Context
			switch at {
			case "the checksums' read":
				var cancel context.CancelFunc
				ctx, cancel = context.WithCancel(context.Background())
				t.Cleanup(cancel)
				appPackageSum = func(c context.Context, _, _, _ string) (string, error) {
					cancel()
					return "", c.Err()
				}
			case "the download":
				var cancel context.CancelFunc
				ctx, cancel = context.WithCancel(context.Background())
				t.Cleanup(cancel)
				fetch := fetchAppPackage
				fetchAppPackage = func(c context.Context, v, system, arch, want string) ([]byte, error) {
					cancel()
					if _, err := fetch(c, v, system, arch, want); err != nil {
						return nil, err
					}
					return nil, c.Err()
				}
			default:
				ctx = interruptAtSudo(t, &machine.authenticate)
			}
			var out bytes.Buffer
			err := runScreenOn(ctx, &out)
			wantInterrupted(t, err, goOn("Interrupted; CYFR was not put on this machine's screen, so nothing was changed.", "cyfr access screen on"))
			if downloads := map[bool]int{true: 0, false: 1}[at == "the checksums' read"]; *fetched != downloads || s.applied != nil {
				t.Errorf("downloaded the app %d times, applied %q:\n%s", *fetched, s.applied, out.String())
			}
			if after := listing(t, "."); !maps.Equal(before, after) {
				t.Errorf("the interrupt changed the project:\nbefore %v\nafter  %v", before, after)
			}
			sum := sha256.Sum256([]byte("the app"))
			if shown := strings.Contains(out.String(), "\n  "+appCommand(dir, hex.EncodeToString(sum[:]))+"\n"); shown != (at == "sudo's prompt") {
				t.Errorf("the commands that install the package the checksums name shown %v:\n%s", shown, out.String())
			}
		})
	}
}

// The checksum read before anything is said writes nothing on the
// machine: the release's verifier keeps its trust in memory. From a home
// that starts empty, with the release's checksums answered and everything
// else offline, so that the real verifier cannot reach its trust root,
// screen on refuses before it shows a command, and the home is still
// empty.
func TestScreenOnReadsTheChecksumWritingNothing(t *testing.T) {
	s := screenProject(t)
	s.installed, s.app = nil, ""
	saved := version.Version
	t.Cleanup(func() { version.Version = saved })
	version.Version = "0.6.0"
	savedTransport := http.DefaultTransport
	t.Cleanup(func() { http.DefaultTransport = savedTransport })
	http.DefaultTransport = roundTripper(func(r *http.Request) (*http.Response, error) {
		body := ""
		switch {
		case strings.HasSuffix(r.URL.Path, "/checksums.txt"):
			body = strings.Repeat("a", 64) + "  cyfr-desktop_0.6.0_linux_amd64.deb\n"
		case strings.HasSuffix(r.URL.Path, "/checksums.txt"+release.BundleSuffix):
			body = "{}"
		default:
			return nil, errors.New("offline")
		}
		return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(body)), Request: r}, nil
	})
	home := os.Getenv("HOME")
	if held, _ := os.ReadDir(home); len(held) != 0 {
		t.Fatalf("the home holds %v before", held)
	}
	askInput = noInput{t}
	var out bytes.Buffer
	err := screenOn(context.Background(), &out)
	if err == nil || !strings.Contains(err.Error(), "The signed checksums of release 0.6.0 could not be read") || strings.Contains(out.String(), "as root:") {
		t.Fatalf("screen on answered %v:\n%s", err, out.String())
	}
	var held []string
	_ = filepath.WalkDir(home, func(path string, _ os.DirEntry, _ error) error {
		if path != home {
			held = append(held, path)
		}
		return nil
	})
	if held != nil {
		t.Errorf("the checksum read wrote into the home: %v", held)
	}
}

// The machine holds the CYFR app of a release when the app's own cyfr
// answers that release, as it spells it, and on Linux dpkg holds its
// package installed for this machine's architecture: a tag with two
// hyphens is answered as it is; an app that cannot run, one that answers
// no version and, on Linux, a package of another architecture or not
// installed hold none. Elsewhere no dpkg is asked.
func TestTheMachineHoldsTheAppItsOwnCyfrAnswers(t *testing.T) {
	// What a row wants where dpkg decides it, on Linux; elsewhere the
	// app's own cyfr answers.
	dpkgDecides := func(onLinux string) string {
		if runtime.GOOS == "linux" {
			return onLinux
		}
		return "0.6.0"
	}
	other := map[string]string{"amd64": "arm64"}[runtime.GOARCH]
	if other == "" {
		other = "amd64"
	}
	for _, c := range []struct{ name, dpkg, app, want string }{
		{"a tag with two hyphens", "printf 'installed " + runtime.GOARCH + "'", "echo 'cyfr version 0.6.0-alpha-test.15'", "0.6.0-alpha-test.15"},
		{"a package of another architecture", "printf 'installed " + other + "'", "echo 'cyfr version 0.6.0'", dpkgDecides("")},
		{"an app that cannot run", "printf 'installed " + runtime.GOARCH + "'", "exit 126", ""},
		{"an app that answers no version", "printf 'installed " + runtime.GOARCH + "'", "echo 'not cyfr'", ""},
		{"a package not installed", "echo 'dpkg-query: no packages found matching cyfr-desktop' >&2; exit 1", "echo 'cyfr version 0.6.0'", dpkgDecides("")},
	} {
		t.Run(c.name, func(t *testing.T) {
			bin := t.TempDir()
			t.Setenv("PATH", bin)
			if err := os.WriteFile(filepath.Join(bin, "dpkg-query"), []byte("#!/bin/sh\n"+c.dpkg+"\n"), 0o700); err != nil {
				t.Fatal(err)
			}
			saved := appCyfr
			t.Cleanup(func() { appCyfr = saved })
			cyfr := filepath.Join(t.TempDir(), "cyfr")
			appCyfr = func() (string, error) { return cyfr, nil }
			if err := os.WriteFile(cyfr, []byte("#!/bin/sh\n"+c.app+"\n"), 0o700); err != nil {
				t.Fatal(err)
			}
			if got := realMachine.appRelease(); got != c.want {
				t.Errorf("appRelease = %q, want %q", got, c.want)
			}
		})
	}
}

// systemctl printing the screen service's state is an answer, an absent
// unit's "inactive" among them, and every state but inactive and failed
// runs; a systemctl that prints none, or that cannot be run, gives no
// answer, which is never taken for a stopped screen.
func TestTheMachineTellsAnUnreadScreenFromAStoppedOne(t *testing.T) {
	for _, c := range []struct {
		name, systemctl string
		active, unread  bool
	}{
		{"it runs", "echo active", true, false},
		{"its launcher is between two starts", "echo activating; exit 3", true, false},
		{"it is stopping", "echo deactivating; exit 3", true, false},
		{"it failed", "echo failed; exit 3", false, false},
		{"it is stopped", "echo inactive; exit 3", false, false},
		{"no such unit", "echo inactive; exit 4", false, false},
		{"no bus to ask", "echo 'Failed to connect to system scope bus via local transport' >&2; exit 1", false, true},
		{"no systemctl", "", false, true},
	} {
		t.Run(c.name, func(t *testing.T) {
			bin := t.TempDir()
			t.Setenv("PATH", bin)
			if c.systemctl != "" {
				script := "#!/bin/sh\ncase \"$1\" in is-enabled) exit 1 ;; esac\n" + c.systemctl + "\n"
				if err := os.WriteFile(filepath.Join(bin, "systemctl"), []byte(script), 0o700); err != nil {
					t.Fatal(err)
				}
			}
			_, active, err := realMachine.screenService()
			if active != c.active || (err != nil) != c.unread {
				t.Errorf("screenService answered active %v, %v; want active %v, unread %v", active, err, c.active, c.unread)
			}
		})
	}
}

// What `cyfr access screen on` refuses, it refuses before it writes or runs
// anything.
func TestScreenOnRefuses(t *testing.T) {
	for name, c := range map[string]struct {
		set  func(s *standIn)
		want string
	}{
		"no terminal":     {func(*standIn) { askTerminal = func() bool { return false } }, "`cyfr access screen on` runs at a terminal"},
		"another system":  {func(s *standIn) { s.supported = false }, "`cyfr access screen on` runs at a terminal"},
		"riscv64":         {func(s *standIn) { s.arch = "riscv64" }, "`cyfr access screen on` runs at a terminal on Ubuntu 26.04 LTS on amd64 or arm64"},
		"a desktop":       {func(s *standIn) { s.displayManager = true }, "This machine's display manager has the screen."},
		"no project here": {func(*standIn) { _ = os.Remove("docker-compose.yml") }, "No CYFR is set up in the folder "},
		"no .env":         {func(*standIn) { _ = os.Remove(".env") }, "No CYFR is set up in the folder "},
	} {
		t.Run(name, func(t *testing.T) {
			s := screenProject(t)
			c.set(s)
			var out bytes.Buffer
			var err error
			if strings.HasPrefix(c.want, "No CYFR") {
				// A folder that holds no CYFR is refused at the
				// command's entry (enterFolder), before screen on.
				dir, _ := os.Getwd()
				t.Setenv(folderVar, dir)
				err = runCommandLine(t, "access", "screen", "on")
			} else {
				err = screenOn(context.Background(), &out)
			}
			if err == nil || !strings.HasPrefix(err.Error(), c.want) {
				t.Fatalf("err = %v, want %q", err, c.want)
			}
			if s.applied != nil || fileExists(screenDir) {
				t.Errorf("applied %v, wrote %v", s.applied, fileExists(screenDir))
			}
		})
	}
}

// A project path goes into the service's unit as it is, so one that could
// carry a directive of its own refuses before anything is written or said.
func TestScreenOnRefusesAPathTheUnitCouldNotHold(t *testing.T) {
	for name, dir := range map[string]string{
		"a line of its own": "project\nUser=root\n#",
		"a space":           "my project",
		"a percent":         "100%h",
	} {
		t.Run(name, func(t *testing.T) {
			s := screenProject(t)
			top, _ := os.Getwd()
			if err := os.Mkdir(dir, 0o755); err != nil {
				t.Fatal(err)
			}
			for _, f := range []string{"docker-compose.yml", ".env"} {
				if err := os.Rename(f, filepath.Join(dir, f)); err != nil {
					t.Fatal(err)
				}
			}
			t.Chdir(filepath.Join(top, dir))
			askInput = noInput{t}
			var out bytes.Buffer
			err := screenOn(context.Background(), &out)
			if err == nil || !strings.HasPrefix(err.Error(), "`cyfr access screen on` needs CYFR's folder at a path of letters, digits and / . _ - alone") {
				t.Fatalf("err = %v", err)
			}
			if s.applied != nil || fileExists(screenDir) || out.Len() != 0 {
				t.Errorf("applied %v, wrote %v, out %q", s.applied, fileExists(screenDir), out.String())
			}
		})
	}
}

// cyfr access screen on and off take the machine's one root step, reading
// nothing: the sentences right before sudo's own prompt.
func TestScreenSaysWhosePasswordBeforeSudoAsks(t *testing.T) {
	for name, run := range map[string]func(out io.Writer) error{
		"on":  func(out io.Writer) error { return screenOn(context.Background(), out) },
		"off": func(out io.Writer) error { return screenOff(context.Background(), out) },
	} {
		t.Run(name, func(t *testing.T) {
			s := screenProject(t)
			askInput = noInput{t}
			var out bytes.Buffer
			s.prompt = func() { out.WriteString("[sudo's prompt]\n") }
			if err := run(&out); err != nil {
				t.Fatalf("%v\n%s", err, out.String())
			}
			if !strings.Contains(out.String(), passwordSentence+rootStepStop+"\n[sudo's prompt]\n") || s.authenticated != 1 || len(s.applied) != 1 {
				t.Fatalf("authenticated %d, applied %d:\n%s", s.authenticated, len(s.applied), out.String())
			}
		})
	}
}

// A refusal of cyfr access screen on or off, for an account outside the
// sudo and admin groups or for a refused password, leaves the project as
// it was, the screen files it already has included, and runs nothing as
// root. The account outside the groups is refused before anything is
// said, in words alone: no command that grants it sudo is printed.
func TestScreenRefusalsChangeNothing(t *testing.T) {
	account := currentAccount(t)
	for _, c := range []struct {
		name, command string
		run           func(out io.Writer) error
		outside       bool
	}{
		{"on outside the groups", "on", func(out io.Writer) error { return screenOn(context.Background(), out) }, true},
		{"off outside the groups", "off", func(out io.Writer) error { return screenOff(context.Background(), out) }, true},
		{"on the password refused", "on", func(out io.Writer) error { return screenOn(context.Background(), out) }, false},
		{"off the password refused", "off", func(out io.Writer) error { return screenOff(context.Background(), out) }, false},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := screenProject(t)
			dir, _ := os.Getwd()
			// The screen files an earlier screen on wrote, one of them since
			// changed, so a rewrite shows.
			if _, err := writeScreenFiles(dir, account); err != nil {
				t.Fatal(err)
			}
			launcher := filepath.Join(screenDir, "launcher.sh")
			if err := os.WriteFile(launcher, []byte(read(t, launcher)+"# an earlier version\n"), 0o755); err != nil {
				t.Fatal(err)
			}
			before := folderState(t, dir)
			askInput = noInput{t}
			var out bytes.Buffer
			var want string
			if c.outside {
				s.administrator = nil
				want = "Your account, " + account + ", is not in the sudo or admin group, so CYFR does not run commands as root for it. Nothing was changed. Whoever administers this machine can add your account to the sudo group; then run `cyfr access screen " + c.command + "` again"
			} else {
				s.authErr = os.ErrPermission
				want = "The password was not accepted, so nothing was changed. Run `cyfr access screen " + c.command + "` again to try again"
			}
			if err := c.run(&out); err == nil || err.Error() != want {
				t.Fatalf("err = %v, want %q\n%s", err, want, out.String())
			}
			if after := folderState(t, dir); !maps.Equal(after, before) {
				t.Errorf("the project changed:\nbefore %v\nafter  %v", before, after)
			}
			if s.applied != nil {
				t.Errorf("applied %q", s.applied)
			}
			if c.outside && (out.Len() != 0 || s.authenticated != 0) {
				t.Errorf("authenticated %d; printed:\n%s", s.authenticated, out.String())
			}
			if !c.outside && (!strings.HasSuffix(out.String(), passwordSentence+rootStepStop+"\n") || s.authenticated != 1) {
				t.Errorf("authenticated %d:\n%s", s.authenticated, out.String())
			}
		})
	}
}

// A failed sudo says to run it again, and forgets the login.
func TestScreenOnFailed(t *testing.T) {
	s := screenProject(t)
	askInput = noInput{t}
	s.applyErr = os.ErrPermission
	var out bytes.Buffer
	err := screenOn(context.Background(), &out)
	if err == nil || !strings.Contains(err.Error(), "run `cyfr access screen on` again") || s.forgotten != 1 {
		t.Fatalf("err = %v, forgotten %d", err, s.forgotten)
	}
}

// The files name the account and the directory; the token
// stays in .env, which the shell reads itself; and the unit runs the
// session, which runs the launcher, both of which can run.
func TestScreenFilesAreFilledIn(t *testing.T) {
	screenProject(t)
	if _, err := writeScreenFiles("/home/alice/cyfr", "alice"); err != nil {
		t.Fatal(err)
	}
	launcher := read(t, filepath.Join(screenDir, "launcher.sh"))
	if !strings.Contains(launcher, "\n    /opt/cyfr/resources/cyfr internal screen-app /home/alice/cyfr\n") || strings.Contains(launcher, "@") {
		t.Errorf("launcher:\n%s", launcher)
	}
	session := read(t, filepath.Join(screenDir, "session.sh"))
	if !strings.Contains(session, "\ndbus-run-session labwc -C /home/alice/cyfr/.cyfr/screen -s /home/alice/cyfr/.cyfr/screen/launcher.sh ") || strings.Contains(session, "@") {
		t.Errorf("session:\n%s", session)
	}
	for _, name := range []string{"launcher.sh", "session.sh"} {
		info, err := os.Stat(filepath.Join(screenDir, name))
		if err != nil || info.Mode().Perm() != 0o755 {
			t.Errorf("%s mode %v (%v)", name, info.Mode(), err)
		}
	}
	unit := read(t, filepath.Join(screenDir, "cyfr-screen.service"))
	for _, want := range []string{"User=alice\n", "WorkingDirectory=/home/alice/cyfr\n", "Conflicts=getty@tty1.service\n", "TTYPath=/dev/tty1\n", "PAMName=login\n", "StandardInput=tty\n", "Restart=always\n", "ExecStart=/home/alice/cyfr/.cyfr/screen/session.sh\n"} {
		if !strings.Contains(unit, want) {
			t.Errorf("the unit lacks %q:\n%s", want, unit)
		}
	}
	entries, err := os.ReadDir(screenDir)
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range entries {
		if strings.Contains(read(t, filepath.Join(screenDir, e.Name())), "the-token") {
			t.Errorf("%s holds the setup token", e.Name())
		}
	}
}

// Off leaves packages and profile, and needs nothing to be on: its first
// command cannot stop the rest.
func TestScreenOffRunsTheCommandsThroughOneSudo(t *testing.T) {
	s := screenProject(t)
	var out bytes.Buffer
	for range 2 {
		if err := screenOff(context.Background(), &out); err != nil {
			t.Fatal(err)
		}
	}
	if len(s.applied) != 2 || !slices.Equal(s.applied[0], screenGivenBack) || s.forgotten != 2 {
		t.Fatalf("applied %q, forgotten %d", s.applied, s.forgotten)
	}
}

// An interrupt at sudo's prompt ends `cyfr access screen off` as an
// interrupt, exit 130, in a sentence true whatever the screen shows: it
// never looks, and here screen on never ran. Nothing ran as root.
func TestScreenOffInterruptedChangesNothing(t *testing.T) {
	s := screenProject(t)
	askInput = noInput{t}
	ctx := interruptAtSudo(t, &machine.authenticate)
	var out bytes.Buffer
	err := screenOff(ctx, &out)
	wantInterrupted(t, err, goOn("Interrupted; nothing was run as root, so nothing was changed.", "cyfr access screen off"))
	if s.applied != nil {
		t.Errorf("applied %q:\n%s", s.applied, out.String())
	}
}

// screenOnLine is the line of cyfr up's ending, among the other ways in
// after the browser's, that says how this machine's screen shows CYFR.
const screenOnLine = "\nOther ways in, any time:\n  cyfr access browser      use a web browser instead of the app\n" +
	"  cyfr access screen on    show CYFR on this computer's own screen\n"

// The first run asks nothing about this machine's screen: on a machine
// that can show CYFR, at a terminal, whose screen no display manager has
// and does not show CYFR, its ending names cyfr access screen on among the
// other ways in, after the browser's, as a later cyfr up's does; it runs nothing as
// root. A desktop, a screen that shows CYFR or is set to at the next boot,
// a run without a terminal, and an account cyfr access screen on refuses,
// outside the sudo and admin groups, get no such line.
func TestTheFirstRunNamesScreenOnAndAsksNothingOfTheScreen(t *testing.T) {
	for _, c := range []struct {
		name string
		set  func(s *standIn)
		line bool
	}{
		{"a machine that can show CYFR", func(*standIn) {}, true},
		{"a desktop", func(s *standIn) { s.displayManager = true }, false},
		{"the screen set to show CYFR", func(*standIn) {
			machine.screenService = func() (bool, bool, error) { return true, false, nil }
		}, false},
		{"the screen showing CYFR", func(*standIn) {
			machine.screenService = func() (bool, bool, error) { return true, true, nil }
		}, false},
		{"no terminal", func(*standIn) { askTerminal = func() bool { return false } }, false},
		{"an account outside the sudo and admin groups", func(s *standIn) { s.administrator, s.member = nil, []string{"users"} }, false},
	} {
		t.Run(c.name, func(t *testing.T) {
			s, _ := initProjectOnScreen(t)
			stubLauncher(t, true, nil)
			c.set(s)
			askInput = noInput{t}
			var out bytes.Buffer
			if err := firstRunHere(context.Background(), initOptions{noPull: true}, &out, &out); err != nil {
				t.Fatalf("the first run: %v\n%s", err, out.String())
			}
			if strings.Contains(out.String(), "Show CYFR on") || s.applied != nil || s.authenticated != 0 {
				t.Errorf("the first run asked about the screen, applied %q or asked sudo %d times:\n%s", s.applied, s.authenticated, out.String())
			}
			named := strings.Count(out.String(), "cyfr access screen on")
			if got := strings.Contains(out.String(), "  Prism on this computer: "+projectPrivate(t)+"/\n") && strings.Contains(out.String(), screenOnLine); got != c.line || named > 1 || named == 1 != c.line {
				t.Errorf("the ending names cyfr access screen on: %v, want %v:\n%s", got, c.line, out.String())
			}
			out.Reset()
			if err := runUp(context.Background(), &out, false); err != nil {
				t.Fatalf("a later cyfr up: %v\n%s", err, out.String())
			}
			if got := strings.Contains(out.String(), screenOnLine); got != c.line {
				t.Errorf("a later cyfr up's ending names cyfr access screen on: %v, want %v:\n%s", got, c.line, out.String())
			}
		})
	}
}

// The box's screen reads whether no one is set up from that container's log
// since its start, under the stack's lock, and brings the setup token on an
// added box's first hello only then: the boot's not-set-up line with no
// set-up line after it is open; a set-up line after it, a log with
// neither, one that cannot be read, or a lock another command holds is
// not.
func TestScreenSetupOpen_ReadsCyfrsLog(t *testing.T) {
	token := func(s localStack) string {
		dir, err := os.Getwd()
		if err != nil {
			t.Fatal(err)
		}
		local, err := readLocal(shell.NewWork(t.Context()), dir, "screen")
		if err != nil {
			t.Fatal(err)
		}
		got, _ := local.Shell.SetupToken(t.Context())
		return got
	}
	for _, c := range []struct {
		name, log, exit string
		want            bool
	}{
		{"no one set up", "booting\n" + logNotSetUp, "0", true},
		{"set up since the boot", logNotSetUp + logSetUp, "0", false},
		{"set up at the boot", "booting\n", "0", false},
		{"a log unread", logNotSetUp, "1", false},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newLocalStack(t)
			s.env(4000)
			s.runs("c0ffee", s.project, nil, 4000)
			s.answer("logs.out", c.log)
			s.answer("logs.exit", c.exit)
			if got := token(s); (got == testToken) != c.want || (got != "" && got != testToken) {
				t.Errorf("token %q, want it %v", got, c.want)
			}
		})
	}
	s := newLocalStack(t)
	s.env(4000)
	s.runs("c0ffee", s.project, nil, 4000)
	e, err := openEngine(".")
	if err != nil {
		t.Fatal(err)
	}
	unlock, err := e.Lock("access browser tailnet")
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	if token(s) != "" {
		t.Error("setup read as open under a lock another command holds")
	}
}

// The screen's page says where the app's cyfr, which runs the shell, is
// another release than the one the folder is set to, with the cyfr update
// in the folder that brings the app to the folder's release; it says
// nothing where they agree or where either is no release.
func TestScreenSaysWhereTheAppIsAnotherRelease(t *testing.T) {
	dir := t.TempDir()
	compose := func(tag string) {
		body := "services:\n  cyfr:\n    image: ghcr.io/cyfrworks/cyfr:" + tag + "\n  locus:\n    image: ghcr.io/cyfrworks/cyfr-locus:" + tag + "\n"
		if err := os.WriteFile(filepath.Join(dir, "docker-compose.yml"), []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	for _, c := range []struct{ folder, ours, want string }{
		{"0.6.0@sha256:" + strings.Repeat("a", 64), "0.6.0", ""},
		{"0.6.1@sha256:" + strings.Repeat("a", 64), "0.6.0", "This screen's CYFR app is release 0.6.0 and the CYFR in " + dir + " is set to release 0.6.1, so the screen may not work as it should. To bring the app to release 0.6.1, run 'cyfr update --version 0.6.1' in " + dir + "."},
		{"latest", "0.6.0", ""},
		{"0.6.1", "dev", ""},
	} {
		compose(c.folder)
		if got := releaseApart(dir, c.ours); got != c.want {
			t.Errorf("the folder at %s, the app at %s: %q, want %q", c.folder, c.ours, got, c.want)
		}
	}
}

// The screen's launcher starts the app on its folder alone, whatever the
// folder's browser address: the app opens the folder's CYFR at its private
// address, as on a desktop. A folder that cannot be read starts it the same way:
// there the shell fails before it shows anything, the reason goes to the
// app's error stream, the app ends itself and the launcher tries again.
func TestTheScreensAppStartsOnItsFolderAlone(t *testing.T) {
	for _, c := range []struct{ name, env string }{
		{"tailnet", "CYFR_BROWSER=tailnet\nCYFR_HOST=box.tail1234.ts.net\nCYFR_PUBLIC_URL=https://box.tail1234.ts.net\nCYFR_TAILNET_NODE_ID=nAAAAAAAAACNTRL\nCYFR_PORT=4000\n" + testLinkLine},
		{"local", "CYFR_BROWSER=none\nCYFR_PORT=4321\n" + testLinkLine},
		{"unreadable", ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			dir := t.TempDir()
			if c.env != "" {
				if err := os.WriteFile(filepath.Join(dir, ".env"), []byte(c.env), 0o600); err != nil {
					t.Fatal(err)
				}
				if _, err := readFolder(dir); err != nil {
					t.Fatalf("the folder is not read: %v", err)
				}
			}
			want := []string{"/opt/cyfr/CYFR", "--screen-project=" + dir}
			if got := screenAppArgs(dir); !slices.Equal(got, want) {
				t.Fatalf("the app starts as %q, want %q", got, want)
			}
		})
	}
}

// No person's command named screen remains: cyfr screen is unknown, and
// the screen's own two commands, which the CYFR app and the screen's
// launcher run, are cyfr internal's, which no help lists.
func TestTheScreenIsUnderAccessAndItsOwnCommandsAreInternal(t *testing.T) {
	for _, args := range [][]string{{"screen", "on"}, {"screen", "off"}, {"screen", "shell"}, {"screen", "app", "/home/alice/cyfr"}} {
		if _, err := runCommand(t, t.Context(), args...); err == nil || !strings.HasPrefix(err.Error(), `unknown command "screen" for "cyfr"`) {
			t.Errorf("cyfr %s answered %v", strings.Join(args, " "), err)
		}
	}
	for _, c := range []struct {
		args []string
		want *cobra.Command
		rest []string
	}{
		{[]string{"access", "screen", "on"}, accessScreenCmd, []string{"on"}},
		{[]string{"access", "screen", "off"}, accessScreenCmd, []string{"off"}},
		{[]string{"internal", "screen-shell"}, screenShellCmd, []string{}},
		{[]string{"internal", "screen-app", "/home/alice/cyfr"}, screenAppCmd, []string{"/home/alice/cyfr"}},
	} {
		found, rest, err := rootCmd.Find(c.args)
		if err != nil || found != c.want || !slices.Equal(rest, c.rest) {
			t.Errorf("cyfr %s resolves to %v %q (%v)", strings.Join(c.args, " "), found.CommandPath(), rest, err)
		}
	}
	help, err := runCommand(t, t.Context(), "--help")
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(help, "\n  screen ") || strings.Contains(help, "\n  internal ") {
		t.Errorf("cyfr's help lists the screen's own commands:\n%s", help)
	}
	access, err := runCommand(t, t.Context(), "access", "--help")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(access, "\n  screen      ") {
		t.Errorf("cyfr access's help does not list screen:\n%s", access)
	}
}
