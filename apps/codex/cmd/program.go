// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/release"
	"github.com/cyfr/codex/internal/version"
)

// The release lookups, the install and the handover, each a package
// variable so tests substitute them.
var (
	latestRelease  = release.Latest
	fetchBinary    = release.FetchBinary
	selfExecutable = os.Executable
	// handOver runs the rest of `cyfr update` as the program at path
	// (continueAs, by platform).
	handOver = continueAs
)

// installScript is the install line's first half, which an exact release
// follows as `| CYFR_VERSION=<version> sh`.
const installScript = "curl -fsSL https://raw.githubusercontent.com/cyfrworks/cyfr/main/scripts/install.sh"

// fetchBinaryTimeout bounds the archive's download and verification.
const fetchBinaryTimeout = 10 * time.Minute

// releasesPage lists every published release, pre-releases included.
const releasesPage = "https://github.com/cyfrworks/cyfr/releases"

// updateOptions are `cyfr update`'s flags.
type updateOptions struct {
	// version is the exact release to install (--version); empty is the
	// newest release that is not a pre-release.
	version string
	// yes updates the home without asking (--yes).
	yes bool
	// continueAs is the release the program step installed and handed
	// over to (--continue-as): the new program skips the program step.
	continueAs string
	// noInteractive is the global --no-interactive, passed on at the
	// handover.
	noInteractive bool
	// emptied is whether this update has emptied a device setting already
	// (emptyStrayDevices), which its refusals say.
	emptied bool
	// again is the command as the person typed it (continued), which a
	// root step's sentence says to run again.
	again string
}

// handedOver is the status of an update whose outcome is written already, by
// the new program the program step ran to finish `cyfr update` as a child,
// where a running program cannot be replaced by exec (Windows).
type handedOver struct{ status int }

func (h handedOver) Error() string {
	return fmt.Sprintf("the update ended with status %d, its outcome written", h.status)
}

// updateProgram is `cyfr update`'s program step: it brings this program to
// the target release where it is not there, then hands the rest of the
// update over to the new program, answering finished once that program has
// run it (a child, on Windows); on Unix a handover that succeeds never
// returns. The target is --version's exact release, older or a pre-release
// included, else release.Latest's (the newest release that is not a
// pre-release, or while none is published the newest pre-release), taken
// only when release.IsNewer says it is newer than this program, so an older
// line's later patch never downgrades and a development build is never
// replaced.
//
// The download is verified before anything changes. Nothing is replaced
// where the CYFR here is to be updated too and nobody can be asked about it
// (unasked), nor where the CYFR here cannot go on to the target (goesOn).
func updateProgram(ctx context.Context, out io.Writer, o updateOptions) (bool, error) {
	current := version.Version
	if o.version != "" && !release.IsVersion(o.version) {
		return false, fmt.Errorf("--version %q is not a release version (MAJOR.MINOR.PATCH, or with a pre-release, such as 0.6.0 or 0.6.0-alpha.1); nothing was changed", o.version)
	}
	self, err := selfExecutable()
	if err == nil {
		self, err = filepath.EvalSymlinks(self)
	}
	if err != nil {
		return false, fmt.Errorf("cyfr update could not find its own program file (%v); nothing was changed", err)
	}

	target, latest, none, err := updateTarget(ctx, current, o.version)
	switch none {
	case devBuild:
		fmt.Fprintf(out, "This cyfr command is a development build (%s), which cyfr update does not replace.\n", current)
	case noReleaseYet:
		fmt.Fprintf(out, "There is no newer release, so the cyfr command stays at %s.\n", current)
	case onNewest:
		fmt.Fprintf(out, "The cyfr command is %s, the newest release.\n", current)
	case pastNewest:
		fmt.Fprintf(out, "The cyfr command is %s, which is newer than the newest release, %s, so it stays.\n", current, latest)
	case onExact:
		fmt.Fprintf(out, "The cyfr command is release %s already.\n", current)
	}
	if none != 0 || err != nil {
		return false, err
	}
	if err := unasked(ctx, o, target); err != nil {
		return false, err
	}
	if err := goesOn(ctx, out, target, o.emptied); err != nil {
		return false, err
	}
	if release.IsNewer(current, target) {
		fmt.Fprintf(out, "Installing the cyfr command %s, which is older than the %s you have, as --version asks...\n", target, current)
	} else {
		fmt.Fprintf(out, "Updating the cyfr command from %s to %s...\n", current, target)
	}

	unlock, err := lockUpdate()
	if err != nil {
		return false, err
	}
	defer unlock()
	binary, err := fetchSelf(ctx, out, self, target, o.version != "")
	if err != nil {
		return false, err
	}
	if err := replaceExecutable(self, binary); err != nil {
		return false, fmt.Errorf("Release %s is genuine but could not be installed at %s (%v). The cyfr command there is unchanged, and your CYFR was not touched. %s", target, self, err, elsewhere(self, target, o.version != ""))
	}
	fmt.Fprintf(out, "The cyfr command %s is installed at %s.\n", target, self)
	unlock()
	if ctx.Err() != nil {
		return false, fmt.Errorf("cyfr update was interrupted after the cyfr command %s was installed and before CYFR was updated. Run 'cyfr update' again to update CYFR", target)
	}

	// The release named is handed over too, so the new program's sentences
	// name the command as typed.
	args := []string{self, "update", "--continue-as", target}
	if o.version != "" {
		args = append(args, "--version", o.version)
	}
	if o.yes {
		args = append(args, "--yes")
	}
	if o.noInteractive {
		args = append(args, "--no-interactive")
	}
	status, err := handOver(self, args)
	switch {
	case err != nil:
		return false, fmt.Errorf("The cyfr command %s is installed at %s, but it could not be started (%v). Your CYFR was not touched. Run 'cyfr update' again", target, self, err)
	case status != 0:
		return false, handedOver{status}
	}
	return true, nil
}

// elsewhere is what to do where the folder of the program at self takes no newer
// one: the install script puts that release there, root alone by its own sudo,
// and the update goes on as the person, so nothing of CYFR's folder becomes
// root's. exact is whether the person named the release, which the update is then
// told again.
func elsewhere(self, target string, exact bool) string {
	if runtime.GOOS == "windows" {
		return fmt.Sprintf("Download it from %s/tag/%s, and put cyfr.exe where you want it", releasesPage, target)
	}
	again := "cyfr update"
	if exact {
		again += " --version " + target
	}
	return fmt.Sprintf("If your account may not write to that folder, install it there with this, which asks for your password:\n  %s | CYFR_INSTALL_DIR=%s CYFR_VERSION=%s sh\nThen run '%s', without sudo", installScript, shellQuote([]string{filepath.Dir(self)}), target, again)
}

// noTarget is why cyfr update has no release to go to: this program is a
// development build, no release is published, it is the newest release
// already, newer than the newest, or the exact release asked for.
type noTarget int

const (
	devBuild noTarget = iota + 1
	noReleaseYet
	onNewest
	pastNewest
	onExact
)

// updateTarget is the release cyfr update goes to from this program's
// release current: exact, --version's, else the newest (release.Latest),
// taken only when release.IsNewer says it is newer than current. none says
// why there is no target, and latest is the newest release where it was
// read; err is a newest that could not be looked up.
func updateTarget(ctx context.Context, current, exact string) (target, latest string, none noTarget, err error) {
	if exact != "" {
		if exact == current {
			return "", "", onExact, nil
		}
		return exact, "", 0, nil
	}
	if !release.IsVersion(current) {
		return "", "", devBuild, nil
	}
	lookup, cancel := context.WithTimeout(ctx, 30*time.Second)
	latest, err = latestRelease(lookup)
	cancel()
	switch {
	case errors.Is(err, release.ErrNoRelease):
		return "", "", noReleaseYet, nil
	case err != nil:
		return "", "", 0, fmt.Errorf("cyfr update could not look up the newest release (%w); nothing was changed", err)
	case latest == current:
		return "", latest, onNewest, nil
	case !release.IsNewer(latest, current):
		return "", latest, pastNewest, nil
	}
	return latest, latest, 0, nil
}

// samePath is whether a and b, their links resolved, are one file's
// path; one that does not resolve is no path.
func samePath(a, b string) bool {
	ra, err := filepath.EvalSymlinks(a)
	if err != nil {
		return false
	}
	rb, err := filepath.EvalSymlinks(b)
	return err == nil && ra == rb
}

// packageOf is the package of this system's that installed the program at
// path, its links resolved, as the system's package records say (dpkg's,
// on Linux), or "" when none did. Such a program never rewrites or removes
// itself: the package's tool does both. When the records cannot answer,
// it is an error, and the caller changes nothing. Where there are no dpkg
// records (a system without dpkg, macOS, Windows), no package of CYFR's
// installed it.
func packageOf(path string) (string, error) {
	real, err := filepath.EvalSymlinks(path)
	if err != nil {
		return "", err
	}
	if runtime.GOOS != "linux" {
		return "", nil
	}
	tool, err := exec.LookPath("dpkg-query")
	switch {
	case errors.Is(err, exec.ErrNotFound):
		return "", nil
	case err != nil:
		return "", err
	}
	var stdout, stderr strings.Builder
	query := exec.Command(tool, "--search", "--", real)
	// The words read below are dpkg's untranslated ones.
	query.Env = append(os.Environ(), "LC_ALL=C")
	query.Stdout, query.Stderr = &stdout, &stderr
	err = runWithin(10*time.Second, query)
	out := stdout.String()
	var exit *exec.ExitError
	if errors.As(err, &exit) && exit.ExitCode() == 1 && strings.Contains(stderr.String(), "no path found matching pattern") {
		return "", nil
	}
	if err != nil {
		return "", fmt.Errorf("dpkg-query --search %s: %v", real, err)
	}
	// Each line is "package[, package]: path"; a diversion's lines are not
	// an owner.
	for _, line := range strings.Split(out, "\n") {
		if owners, ok := strings.CutSuffix(line, ": "+real); ok && owners != "" && !strings.HasPrefix(line, "diversion by ") {
			return owners, nil
		}
	}
	return "", fmt.Errorf("dpkg-query --search %s named no package for it", real)
}

// fetchSelf downloads and verifies release target's binary for this
// platform, for the standalone program at self (its links resolved),
// writing nothing. A program a package installed (packageOf), or one
// whose package the records cannot tell, is refused before any download:
// its package's tool replaces it.
func fetchSelf(ctx context.Context, out io.Writer, self, target string, exact bool) ([]byte, error) {
	switch owner, err := packageOf(self); {
	case err != nil:
		return nil, fmt.Errorf("cyfr update could not ask this system's package records whether a package installed %s (%v); nothing was changed", self, err)
	case owner != "":
		again := self + " update"
		if exact {
			again += " --version " + target
		}
		return nil, fmt.Errorf("The cyfr command, %s, belongs to the package %s, which cyfr update does not change; nothing was changed. Update it with your system's package manager, then run '%s'", self, owner, again)
	}
	fmt.Fprintf(out, "Downloading release %s for %s/%s and checking its signature...\n", target, runtime.GOOS, runtime.GOARCH)
	fetch, cancel := context.WithTimeout(ctx, fetchBinaryTimeout)
	binary, err := fetchBinary(fetch, target, runtime.GOOS, runtime.GOARCH)
	cancel()
	switch {
	case errors.Is(err, release.ErrUnverified):
		return nil, fmt.Errorf("The signature of release %s could not be verified (%v). %s is unchanged, and your CYFR was not touched", target, err, self)
	case err != nil:
		return nil, fmt.Errorf("cyfr update could not download release %s (%v). %s is unchanged, and your CYFR was not touched. Download it from %s/tag/%s", target, err, self, releasesPage, target)
	}
	return binary, nil
}

// freeWithin bounds how long replaceExecutable waits on Windows for whoever reads the
// program that is there or the one it wrote: a virus scanner does, once one was written
// and as it has just run.
const freeWithin = 10 * time.Second

// replaceExecutable writes binary beside self, synced and with self's mode, and
// renames it over self in one step: whatever cuts it off, self is the old
// program or the new one, whole. Renaming over a running program is allowed
// where writing into it is not. Windows allows it only where the running one has
// another name too, so it is given one first, and while nobody reads either, for
// which it waits. A disk that gives no file two names keeps the old one. What one
// that was cut off had written goes with the next install, and so does the other
// name. One update runs at a time (lockUpdate).
func replaceExecutable(self string, binary []byte) error {
	begun := filepath.Join(filepath.Dir(self), "."+filepath.Base(self)+".update-")
	if left, err := filepath.Glob(begun + "*"); err == nil {
		for _, one := range left {
			os.Remove(one)
		}
	}
	mode := os.FileMode(0755)
	if info, err := os.Stat(self); err == nil {
		mode = info.Mode().Perm() | 0100
	}
	tmp, err := os.CreateTemp(filepath.Dir(self), filepath.Base(begun)+"*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	_, err = tmp.Write(binary)
	if err = errors.Join(err, tmp.Chmod(mode), tmp.Sync(), tmp.Close()); err != nil {
		return err
	}
	if runtime.GOOS == "windows" {
		if err := os.Link(self, tmp.Name()+".old"); err != nil {
			return fmt.Errorf("this disk cannot replace a program that runs: %w", err)
		}
	}
	return access.ReplaceFileWithin(tmp.Name(), self, freeWithin)
}
