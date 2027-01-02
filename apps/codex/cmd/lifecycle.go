// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"bytes"
	"cmp"
	"context"
	"crypto/rand"
	"encoding/base32"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/apparmor"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/release"
	"github.com/cyfr/codex/internal/scaffold"
	"github.com/cyfr/codex/internal/version"
	"github.com/spf13/cobra"
	"golang.org/x/term"
	"gopkg.in/yaml.v3"
)

// scaffoldDownloadFailure is the refusal a failed scaffold download of
// release rel ends a first run (or cyfr up --force) with, before anything
// starts: the scaffold carries the compose file naming the images cyfr up
// runs, so no run goes on without it. A release file that fails
// verification (release.ErrUnverified) is refused before a byte is
// extracted, and a folder the scaffold writes in that is a link it does
// not follow (scaffold.ErrLinkNotFollowed) before a file is written; any
// other failure is the fetch's, most often the network's, and the person
// runs again, the command again names. A development build fetches no
// scaffold, so none of this is a source checkout's.
func scaffoldDownloadFailure(rel string, err error, again string) error {
	if errors.Is(err, release.ErrUnverified) {
		return fmt.Errorf("the files of release %s could not be verified, so none was written: %w", rel, err)
	}
	if errors.Is(err, scaffold.ErrLinkNotFollowed) {
		return fmt.Errorf("%w; none of the release's files was written", err)
	}
	return fmt.Errorf("CYFR's files for release %s could not be downloaded (%v), so nothing was started. This is usually the network: check that this computer can reach github.com, then run `%s` again", rel, err, again)
}

// generateInstanceID returns a new CYFR_INSTANCE_ID, the CYFR's id as cyfrd
// reads it (crates/prima's HomeId): 10 random bytes in base32,
// lowercase and unpadded, 16 characters of [a-z2-7]. It names the CYFR
// for good, through every opening and restore, and its database records
// it at the first opening, refusing one under another id.
func generateInstanceID() (string, error) {
	b := make([]byte, 10)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return strings.ToLower(base32.StdEncoding.EncodeToString(b)), nil
}

// instanceIDVar is the setting naming the CYFR this installation serves.
const instanceIDVar = "CYFR_INSTANCE_ID"

// generateHexKey returns 32 cryptographically random bytes as 64
// lowercase hexadecimal digits: the one form of CYFR_LOCUS_RUNTIME_ROOT and
// CYFR_LINK_SECRET that CYFR and each service accept.
func generateHexKey() (string, error) {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return hex.EncodeToString(b), nil
}

// The root CYFR and its Locus know each other by and the id of the runtime
// it pairs with, as .env names them.
const (
	workerRootVar = "CYFR_LOCUS_RUNTIME_ROOT"
	serviceIDVar  = "LOCUS_RUNTIME_SERVICE_ID"
)

// serviceIDPattern is the service id grammar the runtime role accepts.
var serviceIDPattern = regexp.MustCompile(`^wrk_[A-Za-z0-9_-]{1,64}$`)

// hexKey is a key as text spells it: exactly 64 hexadecimal digits, in either
// case, for 32 bytes.
var hexKey = regexp.MustCompile(`^[0-9A-Fa-f]{64}$`)

// envChange names a setting cyfr up wrote into .env. It never carries
// the value.
type envChange struct {
	key string
}

// refuseEnv is the error for a .env cyfr up will not complete: a sentence
// naming the mismatch and the fix. Nothing is written.
func refuseEnv(format string, args ...any) error {
	return fmt.Errorf(format+" .env is unchanged.", args...)
}

// envKeys are the assignments that give .env what the stack needs and it
// lacks (stackKeys), with the names in the order they were added.
type envKeys struct {
	add     map[string]string
	changes []envChange
}

func newKeys() *envKeys { return &envKeys{add: map[string]string{}} }

func (k *envKeys) set(key, value string) {
	k.add[key] = value
	k.changes = append(k.changes, envChange{key})
}

func (k *envKeys) mint(key string, generate func() (string, error)) error {
	v, err := generate()
	if err != nil {
		return fmt.Errorf("generate %s: %w", key, err)
	}
	k.set(key, v)
	return nil
}

// runtime adds the root by which CYFR and its Locus know each other where
// .env has none, and refuses a malformed one, and a service id that is none.
func (k *envKeys) runtime(values map[string]string) error {
	if id := values[serviceIDVar]; id != "" && !serviceIDPattern.MatchString(id) {
		return refuseEnv("%s in .env is %q, which is not `wrk_` followed by 1 to 64 letters, digits, `_` or `-`, so the part of CYFR that runs things would not start. Correct it and run cyfr up again.", serviceIDVar, id)
	}
	root := values[workerRootVar]
	if root == "" {
		return k.mint(workerRootVar, generateHexKey)
	}
	if !hexKey.MatchString(root) {
		return refuseEnv("%s in .env is not 64 hexadecimal digits, so CYFR's parts could not recognize each other by it. Replace it with the output of `openssl rand -hex 32`, or delete the line, and run cyfr up again.", workerRootVar)
	}
	return nil
}

// profile names the AppArmor profile the Locus services run under.
func (k *envKeys) profile(values map[string]string, fresh bool) {
	// The AppArmor profile the Locus services run under is cyfr's to name,
	// so a new .env, or one that names none, names the one built into this
	// cyfr. A name a .env holds is cyfr update's to change, with the
	// images it names: a start under another release's profile, by cyfr
	// up after the program alone was updated, would leave the keeper
	// refusing its boot.
	if (fresh && values[appArmorEnv] != apparmor.ProfileName) || values[appArmorEnv] == "" {
		k.set(appArmorEnv, apparmor.ProfileName)
	}
}

// newHome adds what a new .env alone is given: the id that names the CYFR,
// the tunnel key and the link service's.
func (k *envKeys) newHome(values map[string]string) error {
	if values[instanceIDVar] == "" {
		if err := k.mint(instanceIDVar, generateInstanceID); err != nil {
			return err
		}
	}

	// The tunnel key, minted once for a new .env: its private half and
	// pre-shared key, which only the link service reads.
	if values[link.KeyVar] == "" {
		key, err := link.Mint()
		if err != nil {
			return fmt.Errorf("generate %s: %w", link.KeyVar, err)
		}
		k.set(link.KeyVar, key)
	}
	// The link service's key to CYFR's control channel, which the two
	// alone read.
	if values[link.SecretVar] == "" {
		if err := k.mint(link.SecretVar, generateHexKey); err != nil {
			return err
		}
	}
	return nil
}

// ensureEnvKeys adds the stack keys that .env lacks (stackKeys), only when something
// was added (folderFile.edit). A refusal leaves the file as it was.
func ensureEnvKeys() ([]envChange, error) {
	env, values, err := readEnv()
	if err != nil {
		return nil, err
	}
	add, changes, err := stackKeys(values, false)
	if err != nil || len(changes) == 0 {
		return nil, err
	}
	if err := env.edit(add, nil); err != nil {
		return nil, err
	}
	return changes, nil
}

// newEnv is the .env the first run writes for a new home from the template at
// path, through the engine's editor (access.EditEnv): the stack's keys
// (stackKeys), project as the name of its stack, the device settings as devices gives them (deviceEdits) and
// the local head's access settings, every other line of the template kept.
func newEnv(path, project string, devices map[string]string) ([]byte, error) {
	tmpl, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("Failed to read %s: %w", path, err)
	}
	values, err := access.ReadEnvValues(path)
	if err != nil {
		return nil, fmt.Errorf("Failed to read %s: %w", path, engineFailure(err))
	}
	add, _, err := stackKeys(values, true)
	if err != nil {
		return nil, err
	}
	set := maps.Clone(add)
	set[access.ProjectVar] = project
	maps.Copy(set, deviceEdits(values, devices))
	maps.Copy(values, add)
	d, err := localHead(values)
	if err != nil {
		return nil, err
	}
	maps.Copy(set, d.Assignments)
	text, err := access.EditEnv(tmpl, set, d.Removals)
	if err != nil {
		return nil, engineFailure(err)
	}
	return text, nil
}

// writeFileAtomic replaces the file at path (through a symlink, the file it
// names) with data by renaming a complete temporary file over it, open to whom
// the file it replaces was and a new one to whom mode says, so a
// failed write never leaves a .env holding part of its keys.
func writeFileAtomic(path string, data []byte, mode os.FileMode) error {
	return writeFileFor(path, data, mode, func(tmp, target string) error { return access.SettleLike(tmp, target, mode) }, access.ReplaceFile)
}

// writeFileFor is writeFileAtomic of a file of which settle says on Windows who
// may open it: asked of the temporary file, before its first byte, and of the one
// it takes the place of. place gives the temporary file its name
// (access.ReplaceFile, access.PlaceFile).
func writeFileFor(path string, data []byte, mode os.FileMode, settle func(tmp, target string) error, place func(from, to string) error) error {
	target := path
	if resolved, err := filepath.EvalSymlinks(path); err == nil {
		target = resolved
	}
	tmp, err := access.CreatePrivate(filepath.Dir(target), "."+filepath.Base(target)+".tmp-*")
	if err != nil {
		return fmt.Errorf("write %s: %w", path, err)
	}
	defer os.Remove(tmp.Name())
	err = errors.Join(tmp.Chmod(mode), settle(tmp.Name(), target))
	if err == nil {
		err = writeAll(tmp, data)
	}
	err = errors.Join(err, tmp.Sync(), tmp.Close())
	if err == nil {
		err = place(tmp.Name(), target)
	}
	if err != nil {
		return fmt.Errorf("write %s: %w", path, err)
	}
	return nil
}

func writeAll(f *os.File, data []byte) error {
	_, err := f.Write(data)
	return err
}

// describeChanges names the settings cyfr up wrote, without their values.
func describeChanges(changes []envChange) string {
	parts := make([]string, len(changes))
	for i, c := range changes {
		parts[i] = c.key
	}
	return strings.Join(parts, ", ")
}

// deployFiles are the release's files that `cyfr up --force` lays down again: the ones
// `cyfr update` puts in place at its switch (scaffold.Switched) and the seccomp
// profiles.
var deployFiles = append([]string{composeName, caddyfile}, scaffold.SeccompProfiles...)

// forceDeployFiles is cyfr up --force on a CYFR that is set up: its deploy files
// (deployFiles) are this cyfr's release's again, in the folder that is held. The
// release's are fetched and verified, each that is there is read, and pull has the
// images that the release's compose file, its argument, names here, before the first
// is changed; and where one cannot be put in place the ones before it are put back. So
// whatever fails, the files a running CYFR was started from are there, and its images
// with them. A development build has none to lay down.
func forceDeployFiles(ctx context.Context, pull func(compose []byte) error) (err error) {
	if version.Version == "dev" || version.Version == "" {
		return nil
	}
	failed := func(err error) error {
		return fmt.Errorf("cyfr up --force could not put the release's files in place (%w), so nothing was started. Fix the cause and run 'cyfr up --force' again", err)
	}
	rel, err := fetchScaffold(ctx, version.Version)
	if err != nil {
		return scaffoldDownloadFailure(version.Version, err, "cyfr up --force")
	}
	if err := rel.Check(); err != nil {
		return failed(err)
	}
	var held, laid []folderFile
	for _, name := range deployFiles {
		data, ships := rel.File(name)
		if !ships {
			return failed(fmt.Errorf("release %s has no %s", version.Version, name))
		}
		now, err := folderFile{name: name, linked: slices.Contains(scaffold.Switched, name)}.read()
		if err != nil {
			return failed(err)
		}
		f := now
		f.data = data
		if now.gone {
			f.gone, f.mode, f.list = false, 0o644, access.ListFor(0o644)
		}
		held, laid = append(held, now), append(laid, f)
	}
	compose, _ := rel.File(composeName)
	if err := pull(compose); err != nil {
		return err
	}
	var changes []*fileChange
	defer func() {
		if err == nil {
			return
		}
		for _, change := range slices.Backward(changes) {
			if _, undone := change.undo(); undone != nil {
				err = errors.Join(err, undone)
			}
		}
	}()
	for i, f := range laid {
		change, err := f.replace(held[i])
		if change != nil {
			changes = append(changes, change)
		}
		if err != nil {
			return failed(err)
		}
	}
	// Whatever else the release ships and the folder lacks.
	if err := rel.Write(false); err != nil {
		return failed(err)
	}
	return nil
}

// joinNames spells names as a list a person reads: "a", "a and b",
// "a, b and c".
func joinNames(names []string) string {
	if len(names) < 2 {
		return strings.Join(names, "")
	}
	return strings.Join(names[:len(names)-1], ", ") + " and " + names[len(names)-1]
}

// plural answers one for a single name and many for several.
func plural(names []string, one, many string) string {
	if len(names) == 1 {
		return one
	}
	return many
}

// refuseUndeclaredRestore refuses a start while a restore that has not been
// declared bars it.
func refuseUndeclaredRestore() error {
	snapshot, in := standingBar(".env")
	switch {
	case in == "":
		return nil
	case snapshot == "":
		return errUnreadBar
	}
	return access.NewRedactor(".").Err(fmt.Errorf("A cyfr restore of %s was cut short (%s is set in %s), so CYFR does not start: it would use every credential from that backup as if nothing had happened. Run `%s` again, which starts the restore over", snapshot, restoreBarrier, in, restoreCommand(snapshot)))
}

func init() {
	upCmd.Flags().Bool("no-pull", false, "Do not pull CYFR's images")
	upCmd.Flags().Bool("enterprise", false, enterpriseUse)
	upCmd.Flags().Bool("force", false, "Replace docker-compose.yml, Caddyfile, keeper.seccomp.json and container.seccomp.json with the release's before starting. .env and .env.example stay")
	rootCmd.AddCommand(upCmd)
	rootCmd.AddCommand(downCmd)
}

// initOptions are cyfr up's flags, as its first run (initProject) takes
// them. continuation is the command as given, for the run that continues
// once the requirements are installed (prepareMachine).
type initOptions struct {
	force, noPull bool
	// enterprise is --enterprise, which sets nothing up (refuseEnterprise).
	enterprise   bool
	continuation continuation
}

// firstRun is cyfr up where CYFR's folder, dir, holds no CYFR yet, asking
// on the terminal: a folder that is the account's own refused
// (refuseOwnFolder), the machine's missing requirements first
// (prepareMachine), and a Docker of this computer's own (dockerAnswersHere),
// then its files, keys and images (initProject), unless
// the run continued in a process of its own. The requirements come before
// anything is written, so a run declined, refused or interrupted there
// leaves the folder as it was, and makes none where there was none. Then
// the start (runUp), reached from this computer alone, which ends on the
// setup link. An interrupt after the first write ends the run there
// (firstRunInterrupted). A folder with no compose file, which a development
// build downloads none of, is set up and not started.
func firstRun(ctx context.Context, dir string, o initOptions, out, errOut io.Writer) error {
	if err := refuseOwnFolder(dir); err != nil {
		return err
	}
	switch continued, err := prepareMachine(ctx, o.continuation, out, errOut); {
	case err != nil:
		return err
	case continued:
		return nil
	}
	if err := dockerAnswersHere(ctx); err != nil {
		return err
	}
	if err := refuseSELinux(ctx, o.continuation.typed()); err != nil {
		return err
	}
	if err := initProject(ctx, o, out, errOut); err != nil {
		return err
	}
	if !access.HasComposeFile(".") {
		fmt.Fprintln(out, "Next: get docker-compose.yml and Caddyfile (from a release of the cyfr command or a repo checkout), then run 'cyfr up'.")
		return nil
	}
	return runUp(ctx, out, !o.noPull)
}

// refuseOwnFolder refuses dir where it is the account's own folder, whose
// .cyfr is the account's.
func refuseOwnFolder(dir string) error {
	own, err := os.UserHomeDir()
	if err != nil {
		return fmt.Errorf("cyfr cannot find your home folder (%v), so CYFR was not set up", err)
	}
	ownInfo, err := os.Stat(own)
	if err != nil {
		return fmt.Errorf("cyfr cannot read your home folder %s (%v), so CYFR was not set up", own, err)
	}
	if info, err := os.Stat(dir); err != nil || !os.SameFile(info, ownInfo) {
		return nil
	}
	return fmt.Errorf("CYFR cannot be set up directly in your home folder, %s. Nothing was changed. Set %s to a folder inside it, or unset it to use the folder %s", dir, folderVar, filepath.Join(own, "cyfr"))
}

// firstRunInterrupted is how a first run interrupted after its first
// write, in CYFR's folder, the working directory, ends: nothing more is
// asked or started, and the setup is not finished (setupNotFinished):
// cyfr up run again takes the files, keys and images that are there.
//
// An interrupt once .env says how CYFR is reached, and before CYFR began
// to start, leaves CYFR set up and not started, and says that instead.
func firstRunInterrupted() interruption {
	dir, _ := os.Getwd()
	if state, err := folderHolds(dir); err == nil && state == folderSetUp {
		return interruption{errors.New("Interrupted. CYFR is set up in " + dir + " and has not started. Run 'cyfr up' to start it.")}
	}
	return interruption{errors.New("Interrupted. " + setupNotFinished(dir) + ".")}
}

// recordLocal answers how CYFR is reached with this computer only where
// .env does not say yet: a .env written by hand or edited since. The rest
// of the head is this computer only's already (newEnv).
func recordLocal() error {
	env, values, err := readEnv()
	if err != nil || strings.TrimSpace(values["CYFR_BROWSER"]) != "" {
		return err
	}
	return env.edit(map[string]string{"CYFR_BROWSER": access.BrowserNone}, nil)
}

// initProject is a first run's files, keys and images in CYFR's folder, which it
// makes where there is none.
//
// What changes nothing comes first: the release's files fetched and verified, wit/ and
// the deploy files (docker-compose.yml, Caddyfile, .env.example and the seccomp
// profiles), none for a dev build (version.Version "dev" or ""); and a computer that
// holds another CYFR, or that has not loaded the profile, refused or asked. Then the
// folder is made and held (openLocked), and what it holds is read: another first run
// may have finished there meanwhile, and a .env that is there is kept and completed,
// whoever wrote it.
func initProject(ctx context.Context, o initOptions, out, errOut io.Writer) error {
	if err := refuseEnterprise(o.enterprise); err != nil {
		return err
	}
	dir, err := cyfrFolder()
	if err != nil {
		return err
	}
	rel, err := fetchScaffold(ctx, version.Version)
	if err != nil {
		return scaffoldDownloadFailure(version.Version, err, "cyfr up")
	}
	// A folder that lost files of its CYFR may be one that was moved here.
	if fileExists(dir) {
		if err := enter(dir); err != nil {
			return err
		}
		if err := ownFolder(ctx, out); err != nil {
			return err
		}
	}
	// One computer holds one CYFR: where Docker holds another CYFR's
	// stack, by the networks the release's compose file fixes, the first
	// run is refused before anything is written (access HeldBy).
	if compose, ok := rel.File(composeName); ok {
		if err := oneCYFR(ctx, dir, compose); err != nil {
			return err
		}
	}
	if err := ensureAppArmor(ctx, out, o.continuation.typed()); err != nil {
		return err
	}
	changes, err := layProject(ctx, dir, rel, out)
	if err != nil {
		return err
	}

	// Asked before the images are pulled, while whoever typed the command is
	// there: what starts, and so what is pulled, goes by the answer.
	if err := askFirstWay(ctx, out, !o.noPull); err != nil {
		return err
	}
	if !o.noPull {
		images := imagesFromCompose(composeName, selectedProfiles())
		if err := warmPull(ctx, imageRefs(images), false, out, errOut); err != nil {
			// The one error a pull answers is an interrupt.
			return firstRunInterrupted()
		}
	}

	// The files and keys are in the directory and .env; what the run says of
	// them is what it added to an existing .env, the one change a re-run
	// makes.
	if len(changes) > 0 {
		fmt.Fprintf(out, "Added to .env: %s.\n", describeChanges(changes))
	}
	// Only cyfr update first gives the Locus services the devices, saying
	// what that removes; the run says so where this machine could run them
	// and .env does not pass them.
	if values, err := access.ReadEnvValues(".env"); err == nil && passes(machineDevices()) && !passes(values) {
		fmt.Fprintln(out, devicesUpdateGives)
	}
	if version.Version == "dev" || version.Version == "" {
		fmt.Fprint(out, devBuildNotice)
	}
	return nil
}

// layProject makes CYFR's folder dir where there is none, holds it, and lays down the
// release's files and .env, each file that exists kept. It answers what it added to a
// .env that was there. A run that fails before its first write takes away again the
// folder it made.
func layProject(ctx context.Context, dir string, rel scaffoldRelease, out io.Writer) (changes []envChange, err error) {
	made := !fileExists(dir)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, fmt.Errorf("cyfr cannot make CYFR's folder %s (%v), so nothing was changed", dir, err)
	}
	e, unlock, _, err := openLockedBy(ctx, "up", out, wayIn{first: notBarred})
	if err != nil {
		if made {
			// Gone only while it is empty.
			_ = os.Remove(dir)
		}
		return nil, err
	}
	defer unlock()
	defer func() {
		if err != nil && made {
			unmake(dir)
		}
	}()

	// What the first run cannot complete is refused before anything is
	// written: a .env every start refuses (envRefused). One that lacks keys
	// gains them before anything else happens.
	had := fileExists(".env")
	if had {
		if err := envRefused(".env"); err != nil {
			return nil, err
		}
		if changes, err = ensureEnvKeys(); err != nil {
			return nil, err
		}
	}
	if err := rel.Write(false); err != nil {
		return nil, scaffoldDownloadFailure(version.Version, err, "cyfr up")
	}

	// .env comes from the .env.example the scaffold laid down, for this computer
	// only, with the stack's keys minted into it. A dev build, whose scaffold is
	// none, has no template, and its notice says where to get one.
	if !had && fileExists(".env.example") {
		// The download takes no interrupt. One that came during it is
		// heeded here, before any key is minted.
		if ctx.Err() != nil {
			return nil, firstRunInterrupted()
		}
		// What Docker holds of the folder, asked before the project is taken,
		// whose mark is of it from then on.
		devices := newDevices(ctx, e)
		project, err := newProject(ctx, e)
		if err != nil {
			return nil, err
		}
		text, err := newEnv(".env.example", project, devices)
		if err != nil {
			return nil, err
		}
		// It takes the place of none: one that is there by now is somebody's.
		if _, err := (folderFile{name: ".env", data: text, mode: 0o600, linked: true}).replace(folderFile{name: ".env", gone: true}); err != nil {
			return nil, fmt.Errorf("CYFR was not set up: %w", err)
		}
	}
	// A .env that does not say how CYFR is reached is this computer
	// only, as a new one is.
	if fileExists(".env") {
		if err := recordLocal(); err != nil {
			return nil, err
		}
	}
	return changes, layGitignore()
}

// unmake takes away CYFR's folder dir, which this command made and holds, while there
// is nothing in it but what holding it made (access.Engine.Lock).
func unmake(dir string) {
	entries, err := os.ReadDir(dir)
	if err != nil || slices.ContainsFunc(entries, func(e fs.DirEntry) bool { return e.Name() != stateFolder }) {
		return
	}
	_ = os.RemoveAll(filepath.Join(dir, stateFolder))
	_ = os.Remove(dir)
}

// stateFolder is the engine's own in CYFR's folder.
const stateFolder = ".cyfr"

// oneCYFR refuses a first run, before it writes anything, where this
// computer already holds another CYFR, naming where, or where Docker
// cannot be asked whether it does (access HeldBy). dir is the folder it would
// be set up in.
func oneCYFR(ctx context.Context, dir string, compose []byte) error {
	held, err := access.HeldBy(ctx, dir, compose)
	if err != nil {
		return fmt.Errorf("%v, so CYFR was not set up in %s", err, dir)
	}
	if held == "" {
		return nil
	}
	return fmt.Errorf("CYFR was not set up in %s: %s", dir, held)
}

// envRefused refuses the existing .env at path where every command that
// runs compose refuses it: one naming a COMPOSE_* setting
// (compose_env_refused), or one that does not read.
func envRefused(path string) error {
	var r *access.Refusal
	if err := access.CheckEnvFile(path); errors.As(err, &r) && r.Code == "compose_env_refused" {
		return refusalError{r}
	}
	if _, err := access.ReadEnvValues(path); err != nil {
		return fmt.Errorf("read %s: %w", path, engineFailure(err))
	}
	return nil
}

// localHead is the head a new server's .env starts from, with no browser
// address and the link off, which nobody has decided yet, its port the one values hold.
func localHead(values map[string]string) (access.Derivation, error) {
	cur := access.Current{Port: 4000}
	if text := values["CYFR_PORT"]; text != "" {
		port, err := strconv.Atoi(text)
		if err != nil {
			return access.Derivation{}, refusalError{access.Refuse("access_setting_invalid", map[string]string{"key": "CYFR_PORT", "value": text})}
		}
		cur.Port = port
	}
	d, err := access.Derive(access.Target{Browser: access.BrowserNone}, cur, nil)
	return d, engineFailure(err)
}

// selectedProfiles are the compose profiles that .env's way of reaching CYFR selects,
// none where it does not say one.
func selectedProfiles() []string {
	values, err := access.ReadEnvValues(".env")
	if err != nil || values["CYFR_BROWSER"] == "" {
		return nil
	}
	return access.Profiles(values["CYFR_BROWSER"], values["CYFR_LINK"] == access.LinkOn)
}

// projectGitignore is the .gitignore the first run writes into a folder that
// has none: the runtime state under data/, the snapshots `cyfr update`
// takes under backups/ (each holds the keyring and the database), the
// access engine's state under .cyfr/ and the environment files.
const projectGitignore = `# CYFR's data: everyone's files and entries, the database and the keys.
/data/
# Backups: each holds CYFR's keys and its database.
/backups/
# What the cyfr command keeps about how CYFR is reached: its lock, a change
# under way, notes of earlier ones and the tailnet's configuration.
/.cyfr/
.env
# A new .env that was not written completely. It holds .env's secrets.
..env.tmp-*
`

// layGitignore lays down the .gitignore of CYFR's folder, the working
// directory, where there is none, before the engine makes .cyfr/. The first
// run lays it, and so does every start of a CYFR that is set up. The folders
// under data/ are other users', which each start makes (access.PlaceHome).
func layGitignore() error {
	if _, err := os.Stat(".gitignore"); errors.Is(err, fs.ErrNotExist) {
		if err := os.WriteFile(".gitignore", []byte(projectGitignore), 0644); err != nil {
			return fmt.Errorf("Failed to write .gitignore: %w", err)
		}
	}
	return nil
}

// fileExists reports whether path exists (file or directory).
func fileExists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

// warmPull pulls images: on a first run the ones
// docker-compose.yml starts with the head's profiles, or the published
// cyfr image on a dev build (no compose); on a start or a change of how
// CYFR is reached, the ones the engine's configuration of the head starts,
// its override included (access StartImages). A release's compose names
// each as <repository>:<version>@<digest>, and `docker pull` of such a
// reference pulls by the digest, so the warm pull fetches exactly the
// images the verified scaffold names. The pulls change nothing of the
// stack, so they are no call of the engine. Each is said in one line; at a
// terminal docker draws its progress on it below that line, and elsewhere
// its quiet pull prints only the reference, which the line names already,
// and its failures. An interrupt ends the pulls (errPullInterrupted).
//
// Without missing, the first run's pull, every image
// is pulled and a failed pull is warned of: the machine may have the
// image, and the start pulls what it lacks. With missing, a start's pull,
// an image this machine has is passed over, found by a local look that
// reaches no network, so every start pulls what it lacks, said, before the
// engine's start would pull it inside compose without a word. An image a
// service builds (Buildable) whose pull fails is warned of, Docker's words
// in the warning, since compose builds it; any other ends the pulls with
// pullFailed, Docker's words kept for it alone: cyfr up ends there (runUp); a
// change of how CYFR is reached warns and goes on (pullWarned).
// errPullInterrupted is a pull an interrupt ended: nothing of the stack
// has started or changed.
var errPullInterrupted = interruption{errors.New("Interrupted while pulling CYFR's images. Nothing was started or changed.")}

func warmPull(ctx context.Context, images []access.StartImage, missing bool, out, errOut io.Writer) error {
	docker := func(stdout, stderr io.Writer, args ...string) error {
		c := exec.CommandContext(ctx, "docker", args...)
		c.Stdout, c.Stderr, c.WaitDelay = stdout, stderr, dockerWaitDelay
		return c.Run()
	}
	for _, image := range images {
		img := image.Ref
		if missing && docker(io.Discard, io.Discard, "image", "inspect", "--format", "{{.Id}}", img) == nil {
			continue
		}
		if ctx.Err() != nil {
			return errPullInterrupted
		}
		fmt.Fprintf(out, "Pulling %s\n", shortDigest(img))
		args, stdout := []string{"pull", "--quiet", img}, io.Writer(io.Discard)
		if terminal := terminalOf(out); terminal != nil {
			args, stdout = []string{"pull", img}, terminal
		}
		var said bytes.Buffer
		stderr := errOut
		if missing {
			stderr = &said
		}
		err := docker(stdout, stderr, args...)
		if ctx.Err() != nil {
			return errPullInterrupted
		}
		if err == nil {
			continue
		}
		if !missing {
			fmt.Fprintf(errOut, "Warning: failed to pull %s: %v (continuing anyway)\n", shortDigest(img), err)
			continue
		}
		words := strings.Join(strings.Fields(said.String()), " ")
		if words == "" {
			words = err.Error()
		}
		failed := pullFailed{image: img, words: words}
		if !image.Buildable {
			return failed
		}
		fmt.Fprintf(out, "Warning: %v; the start builds it\n", failed)
	}
	return nil
}

// startEndedByPull is the pull of a start that ended in err (warmPull), nil for one
// that did not, as the command again that wanted the start says it: whether CYFR runs,
// which a pull leaves as it was, and what to check. unchanged is the file the command
// would have changed next, "" for none. A recovery under the lock may have started
// part of the stack, so what runs is asked of Docker.
func startEndedByPull(ctx context.Context, e stackEngine, err error, unchanged, again string) error {
	var failed pullFailed
	if !errors.As(err, &failed) {
		return err
	}
	said := fmt.Sprintf("CYFR did not start: %v.", failed)
	if runs, err := stackRuns(ctx, e, access.CyfrService); err == nil && runs {
		said = fmt.Sprintf("CYFR still runs as it was: %v.", failed)
	}
	if unchanged != "" {
		said += " " + unchanged + " is unchanged."
	}
	check := "Check that this computer is online"
	if failed.refused() {
		check = "The registry answered, so this is not the network. Check the image that docker-compose.yml names"
	}
	return fmt.Errorf("%s %s, then run %s again", said, check, again)
}

// imageRefs are references as warmPull takes them, none of them built.
func imageRefs(refs []string) []access.StartImage {
	images := make([]access.StartImage, len(refs))
	for i, ref := range refs {
		images[i] = access.StartImage{Ref: ref}
	}
	return images
}

// pullFailed is a pull of an image this machine lacks that failed, in
// Docker's own words.
type pullFailed struct{ image, words string }

func (p pullFailed) Error() string {
	return "the image " + shortDigest(p.image) + " could not be pulled (" + p.words + "), and this computer does not have it"
}

// refused is whether the registry answered the pull, in Docker's words: it
// holds no such image, or gives it to nobody who asks unnamed.
func (p pullFailed) refused() bool {
	return slices.ContainsFunc([]string{": not found", "manifest unknown", "does not exist", "access denied", ": denied", "unauthorized"}, func(said string) bool {
		return strings.Contains(p.words, said)
	})
}

// pullWarned is a change of how CYFR is reached going on past a pull that
// failed (pullFailed), warned of: the change's own start then fails, and
// the change answers that as it answers any start that fails. Any other
// error, an interrupt, is as it is.
func pullWarned(err error, out io.Writer) error {
	var failed pullFailed
	if !errors.As(err, &failed) {
		return err
	}
	fmt.Fprintf(out, "Warning: %v (continuing anyway)\n", failed)
	return nil
}

// imagesFromCompose is imagesIn of the compose file at path, nil where it can't be
// read.
func imagesFromCompose(path string, profiles []string) []string {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	return imagesIn(data, profiles)
}

// imagesIn returns every `image:` value referenced by the services of the
// compose file data that start with the given profiles active: a
// service with no `profiles:`, or one naming any of them. Images are in the
// order the services first name them, each once (locus and locus-guard
// run one image). A service with only `build:` is skipped.
// Returns nil if the file can't be parsed — callers should fall back to a
// sensible default.
func imagesIn(data []byte, profiles []string) []string {
	var root yaml.Node
	if err := yaml.Unmarshal(data, &root); err != nil || root.Kind != yaml.DocumentNode || len(root.Content) == 0 {
		return nil
	}
	services := mapValue(root.Content[0], "services")
	if services == nil || services.Kind != yaml.MappingNode {
		return nil
	}
	var images []string
	for i := 0; i+1 < len(services.Content); i += 2 {
		svc := services.Content[i+1]
		if svc.Kind != yaml.MappingNode || !startsWith(svc, profiles) {
			continue
		}
		if img := serviceImage(svc, 0); img != nil && img.Value != "" && !slices.Contains(images, img.Value) {
			images = append(images, img.Value)
		}
	}
	return images
}

// startsWith reports whether a compose service starts when the given
// profiles are active: it names no profile, or one of them.
func startsWith(svc *yaml.Node, profiles []string) bool {
	named := mapValue(svc, "profiles")
	if named == nil {
		return true
	}
	for _, p := range named.Content {
		if slices.Contains(profiles, p.Value) {
			return true
		}
	}
	return false
}

// ask prompts on out (askedAt) and reads a line from r: def answers an empty line,
// and a line that Enter does not end, cut off by the end of the input or a
// failed read, is no answer, "";
// ctx's error once ctx ends before a line arrives. Without Enter the question's
// line is ended here, so that what is said next begins one of its own. Main's
// handler catches Ctrl-C, so a read of the terminal never ends on it, nor can it be
// cancelled: the read runs in a goroutine of its own, which the process's
// exit ends, and the question ends with ctx.
func ask(ctx context.Context, r *bufio.Reader, out io.Writer, question, def string) (string, error) {
	at, done := askedAt(out)
	defer done()
	askQuestion(at, question, def)
	type reading struct {
		line string
		err  error
	}
	read := make(chan reading, 1)
	go func() {
		line, err := r.ReadString('\n')
		read <- reading{line, err}
	}()
	select {
	case it := <-read:
		if it.err != nil {
			fmt.Fprintln(at)
			return "", nil
		}
		return cmp.Or(strings.TrimSpace(it.line), def), nil
	case <-ctx.Done():
		fmt.Fprintln(at)
		return "", ctx.Err()
	}
}

// askedAt is where a question to the person at the terminal is written: out,
// and where out is no terminal the terminal itself too, since whether what
// reads a pipe shows it (tee) or hides it (a redirect after it) cannot be
// told. One that shows it does so after the text it is about, which may come
// after the terminal's own. done lets go of the terminal.
func askedAt(out io.Writer) (at io.Writer, done func()) {
	stay := func() {}
	f, ok := out.(*os.File)
	if !ok || term.IsTerminal(int(f.Fd())) {
		return out, stay
	}
	name := "/dev/tty"
	if runtime.GOOS == "windows" {
		name = "CONOUT$"
	}
	terminal, err := os.OpenFile(name, os.O_RDWR, 0)
	if err != nil {
		return out, stay
	}
	return io.MultiWriter(terminal, out), func() { terminal.Close() }
}

func askQuestion(out io.Writer, question, def string) {
	if def != "" {
		fmt.Fprintf(out, "%s [%s]: ", question, def)
	} else {
		fmt.Fprintf(out, "%s: ", question)
	}
}

var upCmd = &cobra.Command{
	Use:         "up",
	Annotations: map[string]string{dockerAnnotation: "yes", startsAnnotation: "yes", folderAnnotation: folderFirst},
	Short:       upShort,
	GroupID:     "server",
	Long:        upLong,
	Example:     upExample,
	Args:        cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		ctx := cmd.Context()
		if ctx == nil {
			ctx = context.Background()
		}
		var o initOptions
		o.force, _ = cmd.Flags().GetBool("force")
		o.noPull, _ = cmd.Flags().GetBool("no-pull")
		o.enterprise, _ = cmd.Flags().GetBool("enterprise")
		o.continuation = continued(cmd, nil)
		dir, err := cyfrFolder()
		if err != nil {
			return err
		}
		state, err := folderHolds(dir)
		if err != nil {
			return err
		}
		if state != folderSetUp {
			return firstRun(ctx, dir, o, cmd.OutOrStdout(), cmd.ErrOrStderr())
		}
		return upSetUp(ctx, o, cmd.OutOrStdout())
	},
}

// upSetUp is cyfr up where CYFR is set up, in its folder (folderHolds): --enterprise
// refused (refuseEnterprise), a folder that is a copy of another CYFR's refused
// (ownFolder), how it is reached asked where it never started (askFirstWay), then the
// start (startUp). That question's change holds the folder itself, so the folder is made
// ready before it (makeReady), let go of, and held and made ready anew for the start.
func upSetUp(ctx context.Context, o initOptions, out io.Writer) error {
	if err := refuseEnterprise(o.enterprise); err != nil {
		return err
	}
	if err := ownFolder(ctx, out); err != nil {
		return err
	}
	if askTerminal() && neverBooted() {
		// Before the lock, whose recovery may start the stack.
		if err := ensureAppArmor(ctx, out, "cyfr up"); err != nil {
			return err
		}
		e, unlock, _, err := openLockedBy(ctx, "up", out, wayIn{first: notBarred})
		if err != nil {
			return err
		}
		err = makeReady(ctx, e, o, out)
		unlock()
		if err != nil {
			return err
		}
		o.force = false
		if err := askFirstWay(ctx, out, !o.noPull); err != nil {
			return err
		}
	}
	return startUp(ctx, o, out)
}

// notBarred is refuseUndeclaredRestore as the first thing under the lock (wayIn),
// before a start that an interrupted command owes: a restore raises its bar only while
// it holds the lock, so the answer stands until this command lets go of it.
func notBarred(stackEngine) error { return refuseUndeclaredRestore() }

// makeReady brings the files of the CYFR in the folder that is held to what its start
// needs: a .env every start refuses refused (envRefused), with --force a CYFR another
// schema built refused as cyfr update refuses it (updater.readSchema) and the deploy
// files laid down again (forceDeployFiles), once the images they start are here, which
// --no-pull leaves to the start; the keys .env lacks added (ensureEnvKeys), and the
// .gitignore laid down where a person removed it (layGitignore). e is the engine that
// holds the folder.
func makeReady(ctx context.Context, e stackEngine, o initOptions, out io.Writer) error {
	if err := envRefused(".env"); err != nil {
		return err
	}
	if o.force {
		if release.IsVersion(version.Version) {
			u := &updater{ctx: ctx, command: "up --force", version: version.Version, out: io.Discard, errOut: io.Discard}
			if err := u.readSchema(composeCyfrImage(composeName)); err != nil {
				if ctx.Err() != nil {
					return interruption{errors.New("Interrupted. Nothing was started or changed.")}
				}
				return err
			}
		}
		err := forceDeployFiles(ctx, func(compose []byte) error {
			if o.noPull {
				return nil
			}
			images := imageRefs(imagesIn(compose, selectedProfiles()))
			return startEndedByPull(ctx, e, warmPull(ctx, images, true, out, out), composeName, "cyfr up --force")
		})
		if err != nil {
			return err
		}
	}
	changes, err := ensureEnvKeys()
	if err != nil {
		return err
	}
	if len(changes) > 0 {
		fmt.Fprintf(out, "Added to .env: %s.\n", describeChanges(changes))
	}
	return layGitignore()
}

// ownFolder refuses the working directory where its project is another folder's, or
// may be, before anything is written into it. Where Docker holds the project as of a
// folder that has it no more, it asks at a terminal whether that CYFR was moved here,
// and on a yes takes the project for this folder, the very one that was asked about;
// what runs is taken by no answer.
func ownFolder(ctx context.Context, out io.Writer) error {
	e, err := openEngine(".")
	if err != nil {
		return engineFailure(err)
	}
	err = e.CheckOwner(ctx)
	var moved *access.Moved
	if !errors.As(err, &moved) || !askTerminal() {
		return engineFailure(err)
	}
	fmt.Fprintf(out, "Docker already has a CYFR named %s. It belongs to the folder %s, which %s.\n"+
		"If you moved that folder to %s, answer yes: this folder then continues as that CYFR.\n"+
		"If this folder is a copy, or the other one is only missing for now, as on a disk that is not plugged in, answer no. After a yes, this folder has that CYFR's programs and their sign-ins, and the CYFR in the other folder can no longer start.\n", moved.Project, moved.From, moved.Why, moved.Dir)
	said, askErr := ask(ctx, bufio.NewReader(askInput), out, "Did you move that folder here? (yes/no)", "no")
	if askErr != nil {
		return interruption{errQuestionInterrupted}
	}
	if said = strings.ToLower(said); said != "yes" && said != "y" {
		return engineFailure(err)
	}
	e.SayMoved(moved)
	unlock, err := e.Lock("up")
	if err != nil {
		return engineFailure(err)
	}
	defer unlock()
	return engineFailure(e.Take(ctx))
}

// runUp is cyfr up's start of the CYFR in the working directory. A first
// start, no one set up yet, says the setup link (setupNext), and only after it
// CYFR's addresses, which let nobody in before that: for the CYFR app too, where
// the private link is on, and
// waits for the private link as a change of it does. Any other start with the
// link on looks for it a few seconds and prints it before them. With pull, under the lock and before
// anything starts, it pulls the images the head starts and this machine lacks
// (warmPull), each said, which the start would otherwise pull inside compose
// without a word; with every one there it reaches no network, and a pull that
// fails, of an image no service builds, ends it before the start. A CYFR
// whose Locus does not come up
// (awaitLocus) is said to run, and what can run in it, with its addresses and
// its setup link, and ends as withoutLocus.
func runUp(ctx context.Context, out io.Writer, pull bool) error {
	return startUp(ctx, initOptions{noPull: !pull}, out)
}

// startUp is runUp with cyfr up's own options: the folder is made ready (makeReady) in
// the same hold of it that starts the stack.
func startUp(ctx context.Context, o initOptions, out io.Writer) error {
	// Before the lock, whose recovery may start the stack.
	if err := ensureAppArmor(ctx, out, "cyfr up"); err != nil {
		return err
	}
	// The start holds the lock an update, a restore and an access change
	// hold while they stop the stack, so none of them runs inside a start,
	// nor a start inside them. An interrupt is noted, not acted on: the
	// start runs to its end under the lock, and the lock goes with it.
	e, unlock, _, err := openLockedBy(ctx, "up", out, wayIn{first: notBarred})
	if err != nil {
		return err
	}
	interrupts := make(chan os.Signal, 1)
	signal.Notify(interrupts, os.Interrupt, syscall.SIGTERM, syscall.SIGHUP)
	release := sync.OnceFunc(func() {
		signal.Stop(interrupts)
		unlock()
	})
	defer release()
	if err := makeReady(ctx, e, o, out); err != nil {
		return err
	}
	// .env's own coherence first, the boot's sentence for what it
	// contradicts, then the stack as compose resolves it: both before
	// anything starts.
	head, err := e.Head()
	if err != nil {
		return engineFailure(err)
	}
	words, err := e.Words()
	if err != nil {
		return engineFailure(err)
	}
	if err := e.CheckStack(ctx); err != nil {
		return engineFailure(err)
	}
	if !o.noPull {
		images, err := e.StartImages(ctx, head)
		if err != nil {
			return engineFailure(err)
		}
		if err := startEndedByPull(ctx, e, warmPull(ctx, images, true, out, out), "", "cyfr up"); err != nil {
			return err
		}
	}
	// A home started on this machine alone runs, and its sentence is the
	// whole answer; any other failed start may be the boot's refusal.
	if err := beforeStart(ctx, e); err != nil {
		return err
	}
	startErr := answerFailure(e.Start(context.WithoutCancel(ctx), "up"))
	if local := (startedLocally{}); startErr != nil && !errors.As(startErr, &local) {
		startErr = withBootFatal(ctx, e, head, startErr)
	}
	firstStart := startErr == nil && setupMinted != ""
	// CYFR is open before its Locus is, and stays open where that refuses to
	// start, so what is said of the start waits for it.
	var down *access.LocusDown
	interrupted := false
	if local := (startedLocally{}); startErr == nil || errors.As(startErr, &local) {
		down, interrupted = awaitLocus(ctx, e, out)
	}
	select {
	case <-interrupts:
		interrupted = true
	default:
	}
	if interrupted {
		release()
		if firstStart {
			// What a person needs next on a CYFR no one is set up on is
			// its setup link, which the interrupt kept from being said.
			return errors.New("cyfr up was interrupted after CYFR had begun to start. CYFR runs, and it has no administrator yet. Run `cyfr setup-link` to make its setup link")
		}
		return errors.New("cyfr up was interrupted after CYFR had begun to start. Run `cyfr access status` to see what runs")
	}
	if startErr != nil {
		if down != nil {
			fmt.Fprintln(out, withoutLocus{down}.Error()+".")
		} else if local := (startedLocally{}); errors.As(startErr, &local) {
			warnLocusWall(context.WithoutCancel(ctx), e, out)
		}
		app := appWay{}
		if local := (startedLocally{}); errors.As(startErr, &local) {
			// The private link leads to a CYFR whose tailnet does not serve it.
			app = startedLink(ctx, e, head, out)
		}
		sayUnusedSetup(out, head, words, app, startErr)
		return startErr
	}
	// Why Locus is down is the command's failure, its last words.
	var failed error
	if down != nil {
		fmt.Fprintln(out, down.Leaves()+".")
		failed = withoutLocus{down}
	} else {
		fmt.Fprintln(out, "CYFR is running.")
		warnLocusWall(context.WithoutCancel(ctx), e, out)
	}
	app := startedLink(ctx, e, head, out)
	release()
	// Then CYFR's addresses, the private one only on this machine's own
	// terminal, since over SSH it opens nothing where the person sits.
	var where []string
	if !machine.remote() {
		where = append(where, "  Open on this computer: "+hyperlink(out, words.Private+"/"))
	}
	if words.Browser != "" {
		where = append(where, "  Open in a browser:     "+hyperlink(out, words.Browser+"/"))
	}
	if firstStart {
		fmt.Fprintln(out, "\n"+setupNext(out, head, words, app))
	}
	if len(where) > 0 {
		fmt.Fprintln(out)
		if firstStart {
			fmt.Fprintln(out, "Once CYFR is set up:")
		}
		fmt.Fprintln(out, strings.Join(where, "\n"))
	}
	if firstStart && head.Browser == access.BrowserProxy {
		fmt.Fprintln(out, "\n"+proxyNext(head))
	}
	return failed
}

// startedLink is what a start of the CYFR at head, which runs, says of its
// private link, read under the lock from the stack it started; nothing where the
// link is off. At a first start it answers how the CYFR app sets up the first
// person by it (setupInApp), for what is said of that; at any other it prints
// the link. One that is not ready in its time is said, never a failed start,
// and an interrupt ends the wait at once, the stack left as started.
func startedLink(ctx context.Context, e stackEngine, head access.Head, out io.Writer) appWay {
	switch {
	case !head.Link():
		return appWay{}
	case setupMinted != "":
		l, err := readyLink(ctx, e, head, linkWait, out)
		return setupInApp(l, err, firstPerson)
	}
	l, err := readyLink(ctx, e, head, linkGrace, io.Discard)
	fmt.Fprintln(out)
	sayLink(out, l, err)
	return appWay{}
}

// withBootFatal is a failed start with the refusal a boot of the stack
// last logged (bootFatal), which a start that failed on a database that does
// not read says already.
func withBootFatal(ctx context.Context, e stackEngine, head access.Head, startErr error) error {
	if unreadIn(startErr) {
		return startErr
	}
	if fatal := bootFatal(ctx, e, head); fatal != "" {
		return fmt.Errorf("%w\n%s", startErr, fatal)
	}
	return startErr
}

// bootFatal is the refusal a boot of the stack last logged, said for a
// failed start, read from its services' logs: a description or a database
// CYFR does not open is refused there, and the start alone sees no more than
// an unhealthy container. It is "" when the log holds none or cannot be read.
func bootFatal(ctx context.Context, e stackEngine, head access.Head) string {
	res, err := stackLog(ctx, e, head)
	if err != nil {
		return ""
	}
	fatal := ""
	for _, line := range strings.Split(string(res.Stdout)+"\n"+string(res.Stderr), "\n") {
		if loc := bootFatalMarker.FindStringIndex(line); loc != nil && !access.SaysOfItsLocus(strings.TrimSpace(line)) {
			fatal = strings.TrimSpace(line[loc[0]:])
		}
	}
	if fatal == "" {
		return ""
	}
	return "A part of CYFR refused to start, and its log says why:\n  " + e.Redactor().Text(fatal)
}

// composeCyfrImage is the image the compose file at path names for its cyfr
// service, "" where the file or the image is missing or does not read.
func composeCyfrImage(path string) string {
	data, _ := os.ReadFile(path)
	var root yaml.Node
	if yaml.Unmarshal(data, &root) != nil || len(root.Content) == 0 {
		return ""
	}
	if node := serviceImage(mapValue(mapValue(root.Content[0], "services"), access.CyfrService), 0); node != nil {
		return node.Value
	}
	return ""
}

// stackLog is every service's last 200 log lines, read through the
// engine's compose selection and Docker runner: each program that refuses to
// start says so in its own container's log (bootFatalMarker).
func stackLog(ctx context.Context, e stackEngine, head access.Head) (access.Result, error) {
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), composeRunTimeout)
	defer cancel()
	args, err := e.ComposeArgs(ctx, head, "logs", "--no-color", "--no-log-prefix", "--tail", "200")
	if err != nil {
		return access.Result{}, err
	}
	return e.Docker().Run(ctx, access.Call{Args: args, Deadline: composeRunTimeout})
}

var downCmd = &cobra.Command{
	Use:         "down",
	Annotations: map[string]string{dockerAnnotation: "yes", folderAnnotation: folderStops},
	Short:       "Stop CYFR",
	GroupID:     "server",
	Long:        "Stop CYFR and remove its containers. Everything in your CYFR stays, and 'cyfr up' starts it again.\n\nIt stops the CYFR in CYFR's folder, ~/cyfr or the full path that CYFR_FOLDER names, and no other. If the setup there is not finished, it stops what the setup started. If another cyfr command was interrupted, it finishes that first.",
	Example:     "  cyfr down",
	Args:        cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		ctx := cmd.Context()
		if ctx == nil {
			ctx = context.Background()
		}
		return runDown(ctx, cmd.OutOrStdout())
	},
}

// runDown is `cyfr down` in the working directory: every service of the
// project stopped, removed and checked stopped, under the lock. The
// engine starts the stack from the directory's compose file under the name
// that is the directory's own, and finds nothing of a home started in another,
// so a directory that holds no compose file (access.HasComposeFile) is
// refused before the lock with nothing stopped, rather than a stop of
// nothing reported as "stopped". A home the first run wrote and a source
// checkout `cyfr up` started without it both hold one; a directory that
// holds two, which a start refuses to choose between, is stopped, since
// the stop reaches the project's containers by their label.
//
// It says that it stopped CYFR, or that nothing of CYFR runs, read under
// the lock before the stop (stopStack); where CYFR's setup is not finished
// (folderHolds), it then names the setup not finished.
func runDown(ctx context.Context, out io.Writer) error {
	_, unlock, ran, err := stopStack(ctx, "down", out)
	if err != nil {
		return err
	}
	dir, _ := os.Getwd()
	state, err := folderHolds(dir)
	unlock()
	if err != nil {
		return err
	}
	said := "Nothing of CYFR runs."
	if ran {
		said = "CYFR is stopped."
	}
	if state == folderUnfinished {
		said += " " + setupNotFinished(dir) + "."
	}
	fmt.Fprintln(out, said)
	return nil
}

// stopStack is cyfr down's stop, for command: the stack's lock, its
// recovery, then every service stopped, removed and checked stopped, Serve
// closed first, said before it begins, since a service may take its whole
// grace to stop. It answers the engine, the lock's release, still held,
// and whether a container of the stack ran before the stop, read after
// the recovery, which may start it; true where Docker does not answer,
// which says nothing of what runs.
func stopStack(ctx context.Context, command string, out io.Writer) (stackEngine, func(), bool, error) {
	e, unlock, _, err := openLocked(ctx, command, out)
	if err != nil {
		return nil, nil, false, err
	}
	runs, err := e.Runs(ctx)
	ran := err != nil || runs
	fmt.Fprintln(out, "Stopping CYFR...")
	if err := answerFailure(e.Stop(context.WithoutCancel(ctx), command, true)); err != nil {
		unlock()
		return nil, nil, false, err
	}
	return e, unlock, ran, nil
}
