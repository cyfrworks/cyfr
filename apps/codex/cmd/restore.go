// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/apparmor"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/release"
	"github.com/cyfr/codex/internal/scaffold"
	"github.com/spf13/cobra"
	"gopkg.in/yaml.v3"
)

var restoreNoStart, restoreForce bool

func init() {
	rootCmd.AddCommand(restoreCmd)
	restoreCmd.Flags().BoolVar(&restoreNoStart, "no-start", false, "Restore the backup and leave CYFR stopped")
}

var restoreCmd = &cobra.Command{
	Use:         "restore <backup>",
	Annotations: map[string]string{dockerAnnotation: "yes", folderAnnotation: folderRestores, pathArgsAnnotation: snapshotArgs},
	Short:       "Restore CYFR from a backup",
	Long:        restoreLong,
	GroupID:     "server",
	Example:     "  cyfr restore\n  cyfr restore 20261016T120000Z\n  cyfr restore ~/cyfr/backups/20261016T120000Z",
	Args:        cobra.MaximumNArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		if len(args) == 0 {
			fmt.Fprintln(cmd.OutOrStdout(), snapshotsToName())
			return nil
		}
		return runRestore(cmd.Context(), args[0], !restoreNoStart, cmd.OutOrStdout(), cmd.ErrOrStderr())
	},
}

const (
	// restoreDeclared begins each CYFR's line markRestoreExpr prints,
	// `<CYFR id>:<restore id>` after it, and restoreCount the last, the
	// number of those lines after it (readDeclaration).
	restoreDeclared = "CYFR_RESTORE_ID="
	restoreCount    = "CYFR_RESTORE_DECLARED="

	// restoreBarrier is the setting that bars CYFR from starting while a
	// restore has not been declared, its value the snapshot being put
	// back (standingBar). docker-compose.yml gives it to cyfrd, which opens no
	// home while it is set, so it reaches every start of a new container; 'cyfr
	// up' and 'cyfr update' refuse it too. The restore's own offline runs set it
	// empty for their one-off container. The name and the declaration's wire
	// are spelled once, in contracts/vectors/restore_barrier.json
	// (restore_declaration_test.go).
	restoreBarrier = "CYFR_RESTORE_INCOMPLETE"
)

// restoredPrograms is the declared restore's one exception: a program's own
// sign-in is no credential CYFR holds, so the restore cannot suspend it, and it
// comes back live with the folder that holds it.
const restoredPrograms = "Each program is signed in as it was when the backup was made, also one that was signed out since."

// restoredSignIns is that exception with what to do about it, said once as the
// restore is declared.
const restoredSignIns = restoredPrograms + " If someone else may have a copy of this backup, each person has to do this for their programs: sign each one out at its provider, then " + emptyTheFolder + " Then set it up again."

// emptyTheFolder is how a person empties the folder a program keeps, by the names
// its page has for it, and what goes with that.
const emptyTheFolder = "open Settings → Programs, press Settings on the program's row, then Its folder and Empty its folder. That deletes everything in the folder, the installed program included."

// sayNext says, as a declared restore ends, what its people do next: their
// pages list what there is to do, where there is any.
func (r *restorer) sayNext() {
	fmt.Fprintln(r.out, restoreNext)
	// A restore that was cut short had replaced what would say which CYFR the
	// folder held before it.
	if r.moved || r.barredBy != "" {
		fmt.Fprintln(r.out, restoredElsewhere)
	}
}

// sayReached says what a declared restore comes to for how CYFR is reached, as
// every other change of that does: nginx's site (settleSite), and, of the CYFR
// this folder held before, whether the private link is turned off or on, and
// where it is on whether the computers have it still.
func (r *restorer) sayReached() {
	head, err := r.engine.Head()
	if err != nil {
		return
	}
	settleSite(r.out, head, false)
	if r.moved {
		return
	}
	switch is := head.Link(); {
	case !is && r.link.wasOn:
		fmt.Fprintln(r.out, "CYFR's private link is off, as in the backup, so nothing reaches CYFR through it. `cyfr access link on` turns it on.")
	case is && !r.link.wasOn:
		fmt.Fprintln(r.out, "CYFR's private link is on, as in the backup. `cyfr access link off` turns it off.")
	}
	switch {
	case !head.Link():
	case !r.link.stays || !r.link.leads:
		fmt.Fprintln(r.out, linkAgain)
	case r.link.isOther:
		fmt.Fprintln(r.out, restoredLinkStays)
	}
}

const (
	// restoredElsewhere is what a folder is told that held another CYFR than the
	// snapshot's, or none: two of one CYFR have one key and one link.
	restoredElsewhere = "From now on, the CYFR in this backup must not run on any other computer. If it does, stop it there with 'cyfr down'."
	// restoredLinkStays is said of a link that is on, where the snapshot has a
	// tunnel key or a relay of before.
	restoredLinkStays = "CYFR keeps the private link it has now. The one in the backup was replaced since."
)

// restoreIDPattern is each id of a declaration's line, the CYFR's and the
// restore's.
var restoreIDPattern = regexp.MustCompile(`^[A-Za-z0-9_-]+$`)

var (
	sqliteMagic           = []byte("SQLite format 3\x00")
	errRestoreInterrupted = errors.New("cyfr restore was interrupted before anything stopped; nothing was changed")
)

// snapshotFiles is a snapshot directory read and checked.
type snapshotFiles struct {
	// dir is the snapshot as it is named, and at where its parts are read: the
	// same, or the copy that a restore works from (stageSnapshot).
	dir, at  string
	manifest snapshotManifest
	parts    map[string]bool
	// roots is the file of certificates its .env names, "" for none,
	// rootsNamed the value that names it, and rootsPlain whether that is said
	// as it is (access.SaysRoots).
	roots, rootsNamed string
	rootsPlain        bool
	// region is the relay region the snapshot's link-region holds, 0 for
	// a snapshot without the part.
	region int
	// modes are the permissions a restore gives its files of CYFR's folder
	// (checkModes).
	modes map[string]os.FileMode
	// own is the restore's own copy, nil for a snapshot read where it lies.
	own *ownCopy
}

func (s *snapshotFiles) path(part string) string { return filepath.Join(s.at, part) }

// readSnapshot reads the snapshot at dir and refuses one it cannot put
// back: no snapshot.json or one not complete, a part listed twice, unknown
// or missing (checkParts), an entry no part names, a home or a teller's
// folder that would not open (checkContents), scaffold files snapshot.json
// does not list as managed ones (checkScaffoldPart), a link-region the link
// service would not start on (link.ReadRegion) or one beside a compose file
// that declares no link service, or a .env the engine refuses
// (access.CheckEnvFile). The archive of the folders programs keep is read as
// the restore's copy of it is (stageSnapshot).
func readSnapshot(dir string) (*snapshotFiles, error) {
	refuse := func(format string, args ...any) error {
		return fmt.Errorf("%s cannot be restored: %s; nothing was changed", dir, fmt.Sprintf(format, args...))
	}
	m, err := readRecord(dir)
	switch {
	case errors.Is(err, fs.ErrNotExist):
		return nil, refuse("it has no snapshot.json, so the backup is not complete")
	case errors.As(err, new(notARecord)):
		return nil, refuse("snapshot.json is not a backup's (%v)", err)
	case err != nil:
		return nil, refuse("snapshot.json could not be read (%v)", err)
	}
	s, err := checkSnapshot(dir, dir, m)
	var env badEnv
	switch {
	case errors.As(err, &env):
		return nil, snapshotEnvRefused(dir, m.Version, env.error)
	case err != nil:
		return nil, refuse("%v", err)
	}
	return s, nil
}

// badEnv is a snapshot's .env that does not read, or that the engine
// refuses.
type badEnv struct{ error }

// checkSnapshot is readSnapshot of the parts at at as the record m names them,
// whether or not it is written there yet: those of the snapshot named dir.
func checkSnapshot(dir, at string, m snapshotManifest, retired ...string) (*snapshotFiles, error) {
	s := &snapshotFiles{dir: dir, at: at, manifest: m, parts: map[string]bool{}}
	switch {
	case !m.Complete:
		return nil, errors.New("snapshot.json does not say that the backup is complete")
	case m.Version == "":
		return nil, errors.New("snapshot.json names no release")
	}
	if _, err := time.Parse(time.RFC3339, m.TakenAt); err != nil {
		return nil, fmt.Errorf("snapshot.json's taken_at, %q, is not a time", m.TakenAt)
	}
	for _, part := range m.Parts {
		if !slices.Contains(snapshotParts, part) {
			return nil, fmt.Errorf("snapshot.json lists %q, which cyfr restore does not know", part)
		}
		if s.parts[part] {
			return nil, fmt.Errorf("snapshot.json lists %q twice", part)
		}
		s.parts[part] = true
	}
	if !s.parts[".env"] {
		return nil, errors.New("snapshot.json does not list .env")
	}
	if info, err := os.Lstat(s.path(".env")); err != nil || !info.Mode().IsRegular() {
		return nil, errors.New("its .env is not a regular file")
	}
	// Which parts it is to hold is its .env's to say, which is refused here
	// as below where it does not read.
	env, err := os.ReadFile(s.path(".env"))
	if err != nil {
		return nil, badEnv{err}
	}
	values, err := access.EnvValues(env)
	if err != nil {
		return nil, badEnv{err}
	}
	if err := checkParts(s, values); err != nil {
		return nil, err
	}
	entries, err := os.ReadDir(at)
	if err != nil {
		return nil, fmt.Errorf("the folder could not be read (%v)", err)
	}
	for _, entry := range entries {
		if name := entry.Name(); name != "snapshot.json" && name != laidRecord && !s.parts[name] {
			return nil, fmt.Errorf("it holds %s, which snapshot.json does not list", name)
		}
	}
	for part := range s.parts {
		info, err := os.Lstat(s.path(part))
		dir := slices.Contains(folderParts, part)
		switch {
		case err != nil:
			return nil, fmt.Errorf("snapshot.json lists %s, which is not there", part)
		case dir && !info.IsDir():
			return nil, fmt.Errorf("%s is not a folder", part)
		case !dir && !info.Mode().IsRegular():
			return nil, fmt.Errorf("%s is not a regular file", part)
		}
	}
	if err := checkScaffoldPart(s); err != nil {
		return nil, err
	}
	if err := checkContents(s); err != nil {
		return nil, err
	}
	if s.parts[linkRegionPart] {
		// The link service's own reader: what it refuses, the restored
		// link service would not start on.
		region, err := link.ReadRegion(s.path(linkRegionPart))
		if err != nil {
			return nil, fmt.Errorf("its %s does not hold the number of a relay region, so the private link could not use it", linkRegionPart)
		}
		s.region = int(region)
		compose, err := os.ReadFile(s.path(composePart))
		if err != nil {
			return nil, fmt.Errorf("its compose file could not be read (%v)", err)
		}
		if !declaredServices(compose)[linkService] {
			return nil, fmt.Errorf("it holds the relay region of the private link (%s), but its compose file has no %s service for it", linkRegionPart, linkService)
		}
	}
	// The snapshot's .env becomes the project's, so it is refused before
	// anything stops as the engine refuses a home's .env before anything
	// starts. While taking an update's snapshot, verified retirements are
	// still valid for the old release's CLI.
	if err := access.CheckUpdateEnv(env, retired); err != nil {
		return nil, badEnv{err}
	}
	return s, nil
}

// snapshotEnvRefused is the refusal of the snapshot at dir whose .env the
// engine refuses (err).
func snapshotEnvRefused(dir, version string, err error) error {
	var unknown *access.UnknownSettingsError
	if errors.As(err, &unknown) && release.IsVersion(version) {
		return fmt.Errorf("%s cannot be restored with this release of the cyfr command, because its .env sets %s. Nothing was changed.\n  %s", dir, strings.Join(unknown.Names(), ", "), restoreWithRelease(dir, version))
	}
	var r *access.Refusal
	if !errors.As(err, &r) {
		return fmt.Errorf("%s cannot be restored: its .env could not be read (%v); nothing was changed", dir, err)
	}
	return fmt.Errorf("%s cannot be restored, and nothing was changed: its .env would become this CYFR's, and %w", dir, refusalError{r})
}

// restoreWithRelease gives the same recovery instructions at update and restore.
func restoreWithRelease(dir, version string) string {
	install := putBack(version)
	from := ""
	if strings.HasPrefix(install, "cyfr update ") {
		from = " For that command, set CYFR_FOLDER to an empty folder, so that it changes the cyfr command alone. Set it back to CYFR's folder before you restore."
	}
	return fmt.Sprintf("Use the cyfr command of release %s, which can read that .env. Install it with '%s'.%s Then run:\n  %s", version, install, from, restoreCommand(dir))
}

// validProjectPath reports whether name is a canonical forward-slash relative
// path inside the project on every platform.
func validProjectPath(name string) bool {
	return name != "." && fs.ValidPath(name) && path.Clean(name) == name && !strings.ContainsRune(name, '\\') && filepath.IsLocal(filepath.FromSlash(name))
}

// checkScaffoldPart checks snapshot.json's scaffold list against the
// scaffold owner's policy and the scaffold/ directory: each name a local,
// clean path that scaffold.IsManaged admits, listed once, and every file
// under scaffold/ a regular file the list names.
func checkScaffoldPart(s *snapshotFiles) error {
	listed := map[string]bool{}
	for _, name := range s.manifest.Scaffold {
		switch {
		case !validProjectPath(name):
			return fmt.Errorf("snapshot.json lists the release file %q, which is not inside CYFR's folder", name)
		case !scaffold.IsManaged(name):
			return fmt.Errorf("snapshot.json lists %s as a release file, which it is not", name)
		case listed[name]:
			return fmt.Errorf("snapshot.json lists the release file %s twice", name)
		}
		listed[name] = true
	}
	root := s.path("scaffold")
	return filepath.WalkDir(root, func(p string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if entry.IsDir() {
			return nil
		}
		rel, err := filepath.Rel(root, p)
		if err != nil {
			return err
		}
		rel = filepath.ToSlash(rel)
		if !entry.Type().IsRegular() || !listed[rel] {
			return fmt.Errorf("scaffold/ holds %s, which snapshot.json does not list", rel)
		}
		return nil
	})
}

// putScaffoldBack puts each of the scaffold files names back as the
// snapshot at dir holds it, as it stood before the update: the snapshot's
// bytes where scaffold/ holds the file, and no file where the update
// created it.
func putScaffoldBack(dir string, names []string) error {
	for _, name := range names {
		data, err := os.ReadFile(filepath.Join(dir, "scaffold", filepath.FromSlash(name)))
		gone := errors.Is(err, fs.ErrNotExist)
		if err != nil && !gone {
			return err
		}
		if _, err := (folderFile{name: filepath.FromSlash(name), data: data, mode: 0644, gone: gone}).put(); err != nil {
			return fmt.Errorf("put %s back: %w", name, err)
		}
	}
	return nil
}

// readProjectFile is the project's file name, a plain file, and its
// permissions, read through an os.Root of the project, so no link leads
// elsewhere.
func readProjectFile(name string) ([]byte, os.FileMode, error) {
	root, err := os.OpenRoot(".")
	if err != nil {
		return nil, 0, err
	}
	defer root.Close()
	osName := filepath.FromSlash(name)
	info, err := root.Lstat(osName)
	if err != nil {
		return nil, 0, err
	}
	if !info.Mode().IsRegular() {
		return nil, 0, fmt.Errorf("%s is not a file", name)
	}
	data, err := root.ReadFile(osName)
	return data, access.ModeOf(osName, info), err
}

// refuseOtherBar refuses the restore of snap while CYFR is barred for another's
// that was cut short: only that snapshot puts back whole what it left half
// written, whoever holds the database.
func refuseOtherBar(snap *snapshotFiles) error {
	barredBy, in := standingBar(".env")
	switch {
	case in == "" || barredBy != "" && sameFolder(barredBy, snap.dir):
		return nil
	case barredBy == "":
		return errUnreadBar
	}
	return access.NewRedactor(".").Err(fmt.Errorf("A cyfr restore of %s was cut short (%s is set in %s), so CYFR may be half restored, and no other backup can be restored over it. Nothing was changed. Run `%s` again, which starts that restore over", barredBy, restoreBarrier, in, restoreCommand(barredBy)))
}

// refuseSecond refuses the restore of snap into a folder that holds no CYFR where
// this computer already has one, as a first run there is refused (oneCYFR): the
// snapshot's stack would take the networks of the one that is here. One cut short
// before is such a restore until it is declared.
func refuseSecond(ctx context.Context, snap *snapshotFiles) error {
	if _, barred := restoreBarred(".env"); !barred && fileExists(".env") && access.HasComposeFile(".") {
		return nil
	}
	return refuseBesideAnother(ctx, snap)
}

// refuseBesideAnother is refuseSecond's refusal where this computer has another
// CYFR.
func refuseBesideAnother(ctx context.Context, snap *snapshotFiles) error {
	compose, err := os.ReadFile(snap.path(composePart))
	if err != nil {
		return err
	}
	held, err := access.HeldBy(ctx, ".", compose)
	if err == nil && held != "" {
		err = errors.New(held)
	}
	if err != nil {
		return fmt.Errorf("%s was not restored, and nothing was changed: %w", snap.dir, err)
	}
	return nil
}

// runRestore is `cyfr restore <snapshot>` in the working directory. ctx is
// cancelled by SIGINT, SIGTERM or SIGHUP (Main): before the stop the
// cancellation ends the restore with nothing changed; from the stop until
// the parts are put back it ends the restore at the next step with the
// stack stopped and the configuration files as they were; putting the
// parts back and declaring the restore run to their end, and an interrupt
// then only keeps the stack from starting.
func runRestore(ctx context.Context, snapshot string, start bool, out, errOut io.Writer) error {
	if ctx == nil {
		ctx = context.Background()
	}
	dir, err := filepath.Abs(snapshot)
	if err == nil {
		var info os.FileInfo
		if info, err = os.Stat(dir); err == nil && !info.IsDir() {
			err = errors.New("not a folder")
		}
	}
	if err != nil {
		return fmt.Errorf("%s is not a backup's folder (%v).\nUsage: cyfr restore <backup>. Give the name of a folder in backups/, where 'cyfr backup' and 'cyfr update' put them, or the path of one.\n%s", snapshot, err, snapshotsSaid(false))
	}
	snap, err := readSnapshot(dir)
	if err != nil {
		return err
	}
	refused := func() error {
		if err := refuseFolder(snap); err != nil {
			return err
		}
		if err := refuseOtherBar(snap); err != nil {
			return err
		}
		if err := refuseSecond(ctx, snap); err != nil {
			return err
		}
		return refuseMissingRoots(snap)
	}
	if err := refused(); err != nil {
		return err
	}
	if _, err := exec.LookPath("docker"); err != nil {
		return errors.New("cyfr restore needs the docker command, which was not found; nothing was changed")
	}
	if err := refuseSELinux(ctx, "cyfr restore "+shellQuote([]string{snapshot})); err != nil {
		return err
	}
	// Beside the snapshot, not in it: a restore run again reads the
	// snapshot's folder, which holds only its parts.
	log := filepath.Join(filepath.Dir(snap.dir), "restore-"+filepath.Base(snap.dir)+".log")
	if snap, err = stageSnapshot(ctx, snap, errOut); err != nil {
		return (&updater{command: "restore", toolLog: log}).keepNamed(err)
	}
	defer snap.own.drop(errOut)
	shown, err := confirmRestore(ctx, snap, errOut)
	if err != nil {
		return err
	}
	// The lock an up, an update and an access change hold too, held from
	// before the first docker call to the restore's end; a change recovery
	// could not finish leaves the stack in no known state, and the restore
	// does nothing. A start that an interrupted command owes is not made: the
	// restore stops the stack, and releases it (releaseHold). What was refused
	// before the question is asked again first, since the folder may have
	// changed until the lock was held. The project is made this folder's then,
	// before anything stops, .env as it was: a restore cut off from here on
	// finds it again. Certificates that are gone are put
	// back too, without which nothing of the stack is asked: for as long as the
	// restore goes on, and taken away again where it is refused.
	early := &earlyRoots{out: out, errOut: errOut}
	e, unlock, receipts, err := openLockedBy(ctx, "restore", out, wayIn{owing: true, back: early.takeBack, first: func(e stackEngine) error {
		if saved := savedSince(shown...); len(saved) > 0 {
			return fmt.Errorf("%s changed after cyfr restore showed what it replaces; nothing was changed. Run `%s` again", strings.Join(saved, " and "), restoreCommand(snap.dir))
		}
		if err := refused(); err != nil {
			return err
		}
		if err := e.Reserve(ctx); err != nil {
			return err
		}
		return early.put(snap)
	}})
	if err != nil {
		return err
	}
	defer unlock()
	defer early.takeBack()
	if err := refuseUnfinished(receipts); err != nil {
		return err
	}
	head, err := e.HeadForRestore()
	if err != nil {
		return engineFailure(err)
	}
	r := &restorer{updater: updater{ctx: ctx, command: "restore", out: out, errOut: errOut, engine: e, head: head, toolLog: log}, snap: snap, start: start, force: restoreForce, headless: isHeadless(head), early: early}
	return r.run()
}

// isHeadless is whether the folder has no stack that Compose can read, head being
// its .env's: no way CYFR is reached, as where there is no .env, or no compose
// file, as a restore into an empty folder leaves it that is cut off before the
// last of its files.
func isHeadless(head access.Head) bool { return head.Browser == "" || !access.HasComposeFile(".") }

// reading is whether CYFR's database is known to read, before anything stops.
type reading int

const (
	readsUnsaid reading = iota
	readsWell
	readsNot
)

// replacesAll is what a restore over a CYFR does to it, said before the question.
const replacesAll = "It replaces everything in this CYFR: what was made since that backup is gone."

// confirmRestore tells a person at a terminal (personAtTerminal, the rule of
// every call that destroys) what snap replaces and whom and what it lets in
// again, and asks them for the name of CYFR's folder before it
// replaces what that folder holds, as destroyAsk asks for the name of what
// goes: anything else typed, or the end of the input, changes nothing.
// Every restore at a terminal asks, one that goes on with a restore cut off
// half way included: no sign in the folder answers for a person. What needs
// no person is refused first, the lock taken only to see that it is free.
// The answer is one line read by ask, whose reader takes no more, so that
// sudo has the password it asks for before the start.
//
// It answers the files that say what CYFR was there as it asked, none where it asked
// nothing: the lock is not held meanwhile, and the restore goes on only over the CYFR
// the person was told of.
func confirmRestore(ctx context.Context, snap *snapshotFiles, out io.Writer) ([]folderFile, error) {
	if !personAtTerminal() {
		return nil, nil
	}
	e, err := openEngine(".")
	if err != nil {
		return nil, engineFailure(err)
	}
	unlock, err := e.Lock("restore")
	if err != nil {
		return nil, engineFailure(err)
	}
	var shown []folderFile
	for _, name := range []string{composeName, ".env"} {
		f, readErr := folderFile{name: name, linked: true}.read()
		shown, err = append(shown, f), errors.Join(err, readErr)
	}
	head, headErr := e.HeadForRestore()
	unlock()
	if headErr != nil {
		return nil, engineFailure(headErr)
	}
	if err != nil {
		return nil, fmt.Errorf("cyfr restore could not read CYFR's folder (%v); nothing was changed", err)
	}
	if _, err := e.Runs(ctx); err != nil {
		if ctx.Err() != nil {
			return nil, interruption{errRestoreInterrupted}
		}
		return nil, fmt.Errorf("cyfr restore could not ask Docker what runs (%v); nothing was changed", engineFailure(err))
	}
	folder, err := os.Getwd()
	if err != nil {
		return nil, fmt.Errorf("cyfr restore cannot tell CYFR's folder (%v); nothing was changed", err)
	}
	name := filepath.Base(folder)
	barredBy, barred := restoreBarred(".env")
	if barred && sameFolder(barredBy, snap.dir) {
		fmt.Fprintln(out, "A restore of this backup was cut short. This one starts it over.")
	}
	// readSnapshot read both.
	fmt.Fprintf(out, "This restores the backup of release %s from %s (%s).\n", snap.manifest.Version, snap.manifest.taken(), snap.dir)
	// cyfr backup refuses while any restore is undeclared, and copies no
	// database that does not read.
	switch reads := databaseReads(ctx, e); {
	case isHeadless(head) && !barred && neverBooted():
		fmt.Fprintln(out, "There is no CYFR in this folder now. Afterwards it holds the one from the backup.")
	case reads == readsNot:
		fmt.Fprintln(out, replacesAll)
		fmt.Fprintln(out, "Its database is damaged, so 'cyfr backup' cannot copy it. The restore keeps the damaged files in data/, beside the restored ones.")
	case barred:
		fmt.Fprintln(out, replacesAll)
	case reads == readsWell:
		fmt.Fprintln(out, replacesAll)
		fmt.Fprintln(out, "To keep what is in it now, stop here and run 'cyfr backup' first.")
	default:
		fmt.Fprintln(out, replacesAll)
		fmt.Fprintln(out, "To keep what is in it now, stop here and run 'cyfr backup' first. That works only if the database can be read, which cyfr cannot tell from here.")
	}
	fmt.Fprintln(out, restoreLoses)
	fmt.Fprintln(out, restoreAdmits+".")
	if snap.parts["homes"] {
		fmt.Fprintln(out, restoredPrograms)
	}
	typed, err := ask(ctx, bufio.NewReader(askInput), out, "  Type "+name+", the name of CYFR's folder, to continue", "")
	if err != nil {
		return nil, interruption{errRestoreInterrupted}
	}
	if typed != name {
		return nil, fmt.Errorf("Nothing was changed: %q is not %s.", typed, name)
	}
	return shown, nil
}

// restorer carries one restore's state from step to step.
type restorer struct {
	updater
	snap  *snapshotFiles
	start bool
	// force is --force: the answer of a person who is not there to be asked
	// whether a database that does not read may be replaced.
	force bool
	// files are the snapshot's files of CYFR's folder (folderFiles), held what is
	// at each name the restore changes there, .env's and the certificates' among
	// them, as it last looked or left it, and changes what it has changed (note).
	files   []folderFile
	held    map[string]folderFile
	changes []*fileChange
	// sqliteLive reports whether the restored configuration's SQLite file
	// exists, so a server may hold its lease.
	sqliteLive bool
	// declared are the CYFRs the declaration declared the restore in,
	// each with its restore id, in the order it marked them.
	declared []declaredRestore
	// aside is where the home's own folder goes, unchanged, where its
	// database is damaged (refuseLiveHome), as a container has it, and damage
	// what cyfrd says of it then.
	aside, damage string
	// headless is whether Compose could read no configuration of what was there
	// when this restore began (isHeadless): the stack is then stopped by what
	// Docker holds of the folder's project alone.
	headless bool
	// barredBy is the snapshot the bar named when this restore
	// began, empty for none: a restore of it cut short left the bar, and
	// may have left the SQLite file it wrote in place half written.
	barredBy string
	// early is what of the certificates was put back before the stop.
	early *earlyRoots
	// made are the folders this restore made as the person, removed again on a
	// refusal.
	made []string
	// devices are the device settings the restored .env takes in place of
	// the snapshot's, for each the snapshot's .env assigns (restoreDevices).
	devices map[string]string
	// moved is whether the folder held another CYFR than the snapshot's before
	// this restore, or none.
	moved bool
	// link is how the private link of this folder's CYFR stood before this
	// restore.
	link linkBefore
}

// linkBefore is the private link of a folder that a restore gives a snapshot.
type linkBefore struct {
	wasOn bool
	// stays is that its tunnel key and its relay are kept (keepsLink), and isOther
	// that they are not the snapshot's.
	stays, isOther bool
	// leads is that it leads where it did: through a relay of the operator's own,
	// or through the region this machine keeps.
	leads bool
}

// releaseHold gives up the start that an interrupted command owes: from here on
// what it would start is the snapshot's, which the restore starts itself.
func (r *restorer) releaseHold() error {
	if err := r.engine.Release(); err != nil {
		return fmt.Errorf("cyfr restore could not clear the note of a start that an interrupted command still had to make (%v)", engineFailure(err))
	}
	return nil
}

func (r *restorer) run() error {
	m := r.snap.manifest
	fmt.Fprintf(r.out, "Restoring the backup of release %s from %s (%s).\n", m.Version, m.taken(), r.snap.dir)
	if err := r.restoreDevices(); err != nil {
		return err
	}
	if !r.headless {
		ctx, cancel := context.WithTimeout(r.ctx, composeRunTimeout)
		err := r.listRunning(ctx)
		cancel()
		if r.ctx.Err() != nil {
			return errRestoreInterrupted
		}
		if err != nil {
			return err
		}
	}
	if err := r.removeLeftWrites(); err != nil {
		return err
	}
	// A join waiting for approval would enrol the machine under the
	// configuration the restore replaces, so it is cancelled first.
	if err := r.engine.CancelWaitingJoin(r.ctx); err != nil {
		return fmt.Errorf("cyfr restore could not cancel the tailnet join waiting for approval (%v); nothing was changed", engineFailure(err))
	}

	return sinceTheStop(r.stopAndPutBack())
}

// assurance is what a refusal says that comes before anything stopped, as most do
// that a restore meets again later: whose the stack is, what the folder holds, what
// .env says, and what CYFR's own programs answer.
var assurance = regexp.MustCompile(` ?Nothing was (?:started or )?changed\.?|(?:;|,? and|,? so|,)? nothing was (?:started or )?changed`)

// sinceTheStop is err as a restore says it that has stopped the stack: without the
// assurance that nothing was changed. What became of the stack and of CYFR's folder
// is said by the restore itself.
func sinceTheStop(err error) error {
	if err == nil || !assurance.MatchString(err.Error()) {
		return err
	}
	return stoppedFailure{err}
}

type stoppedFailure struct{ error }

func (e stoppedFailure) Error() string {
	return strings.TrimSpace(assurance.ReplaceAllString(e.error.Error(), ""))
}

func (e stoppedFailure) Unwrap() error { return e.error }

// stopAndPutBack is the restore from the stop on.
func (r *restorer) stopAndPutBack() error {
	m := r.snap.manifest
	// Every child runs detached from ctx from here, and an interrupt ends the
	// restore at the next step.
	stop := r.stop
	if r.headless {
		stop = r.stopHeadless
	}
	if err := stop(); err != nil {
		return fmt.Errorf("%v.\nCYFR may be partly stopped, and nothing was restored. Stop it with 'cyfr down', then run `%s` again", err, restoreCommand(r.snap.dir))
	}
	if r.ctx.Err() != nil {
		return errors.New("cyfr restore was interrupted during the stop. CYFR is left stopped, and nothing was restored. Start it again with 'cyfr up'")
	}
	// What the put-back writes through the stack is read last, after the
	// live read, whose offline run may touch the database's files, and
	// nothing after it until the put-back runs a container.
	steps := []func() error{r.holdFolder, r.freeNetworks, r.releaseHold, r.raiseBarrier, r.putConfigFiles, r.readRestoredConfig, r.publishCompose,
		r.checkLayout, r.placeRestoredDatabase, r.refuseLiveHome, r.lastLook}
	for _, step := range steps {
		err := step()
		if err == nil && r.ctx.Err() != nil {
			err = errors.New("cyfr restore was interrupted")
		}
		if err != nil {
			return r.refuseStopped(err)
		}
	}

	// Putting the parts back and declaring the restore run to their end, so
	// CYFR is never left half-restored by an interrupt. Nothing is taken back
	// from here on.
	r.early.stay()
	if err := r.putParts(); err != nil {
		return fmt.Errorf("The restore failed: %v.\nCYFR is left stopped, and %s. The files in CYFR's folder are the backup's%s. Fix the cause and run `%s` again, which starts the restore over", r.redactor().Text(err.Error()), r.barSaid(), r.butTheirs(), restoreCommand(r.snap.dir))
	}
	if err := r.declare(); err != nil {
		return fmt.Errorf("Everything in the backup is back, but CYFR could not be told that it was restored: %v.\nCYFR is left stopped, and %s. Fix the cause and run `%s` again, or tell it by hand with:\n  %s\nthen %s", r.redactor().Text(err.Error()), r.barSaid(), restoreCommand(r.snap.dir), composeSaid("run --rm --no-deps -T -e "+restoreBarrier+"= "+declareByHand), barFrom())
	}
	theirs := r.theirs()
	if err := r.lowerBarrier(); err != nil {
		return fmt.Errorf("The restore is done (%s), but CYFR is still blocked from starting (%v): %s, and start CYFR with 'cyfr up'", r.declaredWords(), err, barFrom())
	}
	if len(theirs) > 0 {
		fmt.Fprintf(r.out, "Someone saved %s during the restore. It stays as they saved it, and not as in the backup.\n", strings.Join(theirs, " and "))
	}
	// Nothing more is read of it, and it can be large.
	r.snap.own.drop(r.errOut)
	fmt.Fprintf(r.out, "Restored (%s). CYFR's %s.\n", r.declaredWords(), restoreTakesAway)
	if r.config.kept != nil {
		fmt.Fprintln(r.out, restoredSignIns)
	}
	// The record of the machine's last tailnet join is this home's before
	// the restore: the snapshot's .env names its own node, which the start
	// validates against the machine before Serve opens.
	if err := r.engine.ForgetJoin(); err != nil {
		fmt.Fprintf(r.errOut, "Warning: the record of this machine's last tailnet join could not be removed (%v); `cyfr access browser tailnet` may offer it again.\n", engineFailure(err))
	}
	r.saySetAside()
	r.sayReached()
	if !r.start {
		r.sayNext()
		fmt.Fprintln(r.out, "CYFR is left stopped (--no-start). Start it with 'cyfr up'.")
		r.sayUnselected()
		return nil
	}
	if r.ctx.Err() != nil {
		return errors.New("cyfr restore was interrupted after everything was restored. CYFR is left stopped. Start it with 'cyfr up'")
	}
	if err := ensureAppArmor(r.ctx, r.out, "cyfr up"); err != nil {
		return fmt.Errorf("%s\nEverything is restored (%s), and CYFR is left stopped", strings.TrimSuffix(err.Error(), "."), r.declaredWords())
	}
	restoredAppArmor(r.out, m.Version)
	fmt.Fprintf(r.out, "Starting release %s...\n", m.Version)
	err := r.updater.start("restore")
	if local := (startedLocally{}); errors.As(err, &local) {
		fmt.Fprintf(r.out, "\nRestored the backup of release %s from %s (%s). CYFR runs, but Tailscale does not serve it.\n", m.Version, m.taken(), r.declaredWords())
		r.sayNext()
		r.sayUnselected()
		return err
	}
	if err != nil {
		ctx, cancel := r.detached(stopTimeout)
		defer cancel()
		message := fmt.Sprintf("The restored CYFR did not start (%v). It is left stopped", err)
		if stopErr := r.stopFailedStart(ctx); stopErr != nil {
			message = fmt.Sprintf("The restored CYFR did not start (%v), and %v. Stop it with 'cyfr down'", err, stopErr)
		}
		return fmt.Errorf("%s.\nThe restore itself is done (%s). Read CYFR's log with `%s`, fix the cause and run 'cyfr up'", message, r.declaredWords(), composeSaid("logs "+access.CyfrService))
	}
	down, interrupted := awaitLocus(r.ctx, r.engine, r.out)
	fmt.Fprintf(r.out, "\nRestored the backup of release %s from %s (%s).\n", m.Version, m.taken(), r.declaredWords())
	r.sayNext()
	r.sayUnselected()
	if interrupted {
		return errors.New("cyfr restore was interrupted after CYFR had started again. The restore is done. Run `cyfr access status` to see what runs")
	}
	if down != nil {
		return withoutLocus{down}
	}
	return nil
}

// stopHeadless stops and removes every container of the folder's project
// (Engine.Stop).
func (r *restorer) stopHeadless() error {
	return answerFailure(r.engine.Stop(context.WithoutCancel(r.ctx), "restore", true))
}

// removeLeftWrites removes, before anything stops, every container of a
// write through the stack this project's earlier restore left: one whose
// client died with cyfr, where no watchdog removed it (Windows), runs on
// until its program ends, and a clear still deleting must never delete
// what this restore puts back. Only this project's (restoreWriteLabel)
// are asked for, and only by the names a write takes (stackRunName).
func (r *restorer) removeLeftWrites() error {
	ctx, cancel := r.detached(composeRunTimeout)
	defer cancel()
	names, err := r.dockerOutput(ctx, "ps", "-a", "--filter", "label="+restoreWriteLabel+"="+r.engine.Project(), "--format", "{{.Names}}")
	if err != nil {
		return fmt.Errorf("cyfr restore could not look for containers that an earlier restore left (%v); nothing was changed", err)
	}
	for _, name := range strings.Fields(names) {
		if !leftWrite.MatchString(name) {
			continue
		}
		if err := r.docker(ctx, nil, nil, "rm", "--force", name); err != nil {
			return fmt.Errorf("cyfr restore could not remove %s, a container that an earlier restore left (%v); nothing was changed", name, err)
		}
		fmt.Fprintf(r.out, "Removed %s, a container that an earlier restore left.\n", name)
	}
	return nil
}

// leftWrite is the name a write through the stack takes (stackRunName).
var leftWrite = regexp.MustCompile(`^cyfr-restore-write-[0-9a-f]{12}$`)

// sayUnselected says, after the restored stack's start under the
// snapshot's head alone, which services of the restored compose file's own
// that start left stopped and how to start them (unselectedLine), as the
// snapshot holds no record of which of them ran.
func (r *restorer) sayUnselected() {
	if line := r.unselectedLine(); line != "" {
		fmt.Fprintln(r.out, line)
	}
}

// refuseStopped undoes what the restore changed in CYFR's folder (undoChanges) and
// refuses with reason, the stack left stopped. The restore's own copy goes first: a disk that is full
// has room for the files again.
func (r *restorer) refuseStopped(reason error) error {
	message := fmt.Sprintf("%v.\nCYFR is left stopped, and nothing was restored", r.redactor().Text(strings.TrimSuffix(reason.Error(), ".")))
	r.snap.own.drop(r.errOut)
	theirs, err := r.undoChanges()
	if err != nil {
		return fmt.Errorf("%s. Not all files in CYFR's folder could be put back as they were (%v), so some may be the backup's, and %s. Run `%s` again", message, err, r.barSaid(), restoreCommand(r.snap.dir))
	}
	// Nothing of CYFR's is changed: the bar goes with the rest, unless an earlier
	// restore's stood, which may have left CYFR half written.
	again := r.startsAgain()
	if r.barredBy != "" {
		again = "CYFR is as the earlier restore left it, which was cut short, and " + r.barSaid() + ". Run `" + restoreCommand(r.barredBy) + "` again"
	} else if err := r.lowerBarrier(); err != nil {
		again = fmt.Sprintf("CYFR is still blocked from starting (%v): %s, and start CYFR again with 'cyfr up'", r.redactor().Text(err.Error()), barFrom())
	}
	for _, dir := range slices.Backward(r.made) {
		// Each is empty, made by this restore since the stop: a directory
		// something was put in since stays.
		os.Remove(dir)
	}
	but := ""
	if len(theirs) > 0 {
		but = fmt.Sprintf(", except for %s, which someone changed since and which stays so", strings.Join(theirs, " and "))
	}
	return fmt.Errorf("%s. Every file it had changed in CYFR's folder is as it was%s. %s", message, but, again)
}

// freeNetworks removes this project's containers of services the
// snapshot's compose file does not declare, or its .env does not start
// (unselectedServices), whose containers compose would name orphans and
// advise to remove (removeContainers), and its
// networks that file does not use (removeNetworks) before anything runs
// under it, so a network of its may take the address range one of them
// holds, as an update that failed after its switch leaves the new
// release's.
func (r *restorer) freeNetworks() error {
	snapshot, err := os.ReadFile(r.snap.path(composePart))
	if err != nil {
		return err
	}
	if err := r.removeContainers(snapshot, "the backup", r.unselectedServices(snapshot)...); err != nil {
		return err
	}
	return r.removeNetworks(snapshot, "the backup's docker-compose.yml")
}

// unselectedServices are the services of the compose file data, one way of
// reaching CYFR each (access.HeadProfiles), that the snapshot's .env does not
// start.
func (r *restorer) unselectedServices(data []byte) []string {
	values, err := access.ReadEnvValues(r.snap.path(".env"))
	if err != nil {
		return nil
	}
	selected := access.Profiles(values["CYFR_BROWSER"], values["CYFR_LINK"] == access.LinkOn)
	var root yaml.Node
	if yaml.Unmarshal(data, &root) != nil || len(root.Content) == 0 {
		return nil
	}
	services := mapValue(root.Content[0], "services")
	if services == nil || services.Kind != yaml.MappingNode {
		return nil
	}
	var names []string
	for i := 0; i+1 < len(services.Content); i += 2 {
		service := services.Content[i+1]
		if mapValue(service, "profiles") != nil && startsWith(service, access.HeadProfiles()) && !startsWith(service, selected) {
			names = append(names, services.Content[i].Value)
		}
	}
	return names
}

// syncDir makes a write or a removal in a folder durable (access.SyncDir). Tests
// stand in for a disk that fails it.
var syncDir = access.SyncDir

// raiseBarrier sets the bar (record, barEnv) before anything of the snapshot lands, then
// removes the stopped cyfr container: a stopped container starts again with the
// environment it was created with, so only a new one is barred.
func (r *restorer) raiseBarrier() error {
	r.offlineEnv = []string{restoreBarrier + "="}
	err := r.record()
	if err == nil {
		err = r.barEnv()
	}
	if err != nil {
		return fmt.Errorf("cyfr restore could not block CYFR from starting (%v)", err)
	}
	if r.headless {
		// The stop left no container (stopHeadless).
		return nil
	}
	ctx, cancel := r.detached(composeRunTimeout)
	defer cancel()
	if err := r.composeDocker(ctx, "rm", "--force", access.CyfrService); err != nil {
		return fmt.Errorf("docker compose rm cyfr failed (%v), so the stopped container could still start", err)
	}
	return nil
}

// restoreDevices settles the device settings the restored .env holds and
// says, before anything stops, what they do here. A snapshot's .env is the
// machine's it was taken on, so each device line it assigns takes this
// machine's as its stack ran before the restore: the device's path where
// the .env before passed both and this machine still has both, empty
// otherwise. A line the snapshot's .env does not assign stays unassigned,
// as a release before them declares none and its boot refuses a setting it
// does not declare. A restore never first gives the devices: it asks no
// question, and only cyfr update, which asks, removes the folders that
// does; where this machine could run them, it says so.
func (r *restorer) restoreDevices() error {
	snapshot, err := os.ReadFile(r.snap.path(".env"))
	if err != nil {
		return err
	}
	restored, err := access.EnvValues(snapshot)
	if err != nil {
		return engineFailure(err)
	}
	before, err := access.ReadEnvValues(".env")
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return engineFailure(err)
	}
	have := machineDevices()
	want := noDevices()
	if passes(before) && passes(have) {
		want = have
	}
	r.devices = map[string]string{}
	for _, d := range vmDevices {
		if _, assigned := restored[d.env]; assigned {
			r.devices[d.env], restored[d.env] = want[d.env], want[d.env]
		}
	}
	switch {
	case passes(have) && !passes(restored):
		fmt.Fprintln(r.out, devicesUpdateGives)
	case passes(before) && !passes(have):
		fmt.Fprintln(r.out, devicesGone("restore"))
	}
	return nil
}

// restoredEnv is the snapshot's .env with this machine's device settings
// (restoreDevices) and this folder's own project, never the snapshot's, which is
// the stack's it was taken of, every other line as the snapshot holds it. Where
// the folder holds the same CYFR its tunnel key stays too, and the relay of the
// operator's own, or none: one that was given up since the snapshot (`cyfr access
// link rotate`) may be in somebody's hands, and the computers that are let in have
// the link that took its place, which is of both.
func (r *restorer) restoredEnv() ([]byte, error) {
	env, err := os.ReadFile(r.snap.path(".env"))
	if err != nil {
		return nil, err
	}
	set := map[string]string{access.ProjectVar: r.engine.Project()}
	maps.Copy(set, r.devices)
	here, there, err := r.bothEnvs(env)
	if err != nil {
		return nil, err
	}
	var removed []string
	if keepsLink(here, there) {
		set[link.KeyVar] = here[link.KeyVar]
		if relay := here[link.RelayVar]; relay != "" {
			set[link.RelayVar] = relay
		} else {
			removed = append(removed, link.RelayVar)
		}
	}
	out, err := access.EditEnv(env, set, removed)
	return out, engineFailure(err)
}

// keepsLink is whether a restore into the folder whose .env is here leaves its
// link the tunnel key and the relay it has: it has them, and is the CYFR of the
// snapshot, whose .env is there.
func keepsLink(here, there map[string]string) bool {
	_, _, err := link.ParseKey(here[link.KeyVar])
	return err == nil && isSameCYFR(here, there)
}

// bothEnvs are what this folder's .env names now, nothing where there is none,
// and what env does, the snapshot's.
func (r *restorer) bothEnvs(env []byte) (here, there map[string]string, err error) {
	if there, err = access.EnvValues(env); err != nil {
		return nil, nil, engineFailure(err)
	}
	if here, err = access.ReadEnvValues(".env"); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, nil, engineFailure(err)
	}
	return here, there, nil
}

// isSameCYFR is whether two .env files name one CYFR.
func isSameCYFR(one, other map[string]string) bool {
	return one[access.InstanceVar] != "" && one[access.InstanceVar] == other[access.InstanceVar]
}

// putConfigFiles writes the snapshot's .env over the project's, with this
// machine's devices and the bar's line in it, and its other files of CYFR's folder in
// place but the ones compose reads. Those stay in the restore's own copy until
// the configuration they give cyfrd is read there, with what they name in place,
// and carries the bar (readRestoredConfig, publishCompose): so the compose
// files in place deliver the bar at every step. .env is 0600.
func (r *restorer) putConfigFiles() error {
	env, err := r.restoredEnv()
	if err != nil {
		return err
	}
	taken, err := os.ReadFile(r.snap.path(".env"))
	if err != nil {
		return err
	}
	here, there, err := r.bothEnvs(taken)
	if err != nil {
		return err
	}
	r.moved = !isSameCYFR(here, there)
	r.link = linkBefore{
		wasOn: here["CYFR_LINK"] == access.LinkOn, stays: keepsLink(here, there), leads: here[link.RelayVar] != "",
		isOther: here[link.KeyVar] != there[link.KeyVar] || here[link.RelayVar] != there[link.RelayVar],
	}
	barred, err := r.barred(r.snap.envFile(env))
	if err != nil {
		return err
	}
	if err := r.change(barred); err != nil {
		return err
	}
	// From here every compose call runs under the snapshot's head alone:
	// the stopped stack's own profiles are its compose file's.
	r.own, r.beside = nil, nil
	if r.head, err = r.engine.Head(); err != nil {
		return engineFailure(err)
	}
	fmt.Fprintln(r.out, "Restoring the files in CYFR's folder...")
	if here := r.snap.rootsHere(); here != "" {
		r.made = append(r.made, absentDirs(filepath.Dir(here))...)
	}
	if err := r.note(putRoots(r.snap, r.held[r.snap.rootsHere()])); err != nil {
		return err
	}
	return r.putFolderFiles(false)
}

// publishCompose puts the snapshot's compose files in place, the override
// first, once readRestoredConfig has read what they give: the first container
// run under them (refuseLiveHome's offline read) is of a service that names a
// seccomp profile, which is there by now.
func (r *restorer) publishCompose() error { return r.putFolderFiles(true) }

// stagedComposeArgs are the compose arguments that read the configuration the
// snapshot's compose files give once they are in place: they, where the
// restore's own copy has them, as compose finds them by their names
// (access.DefaultFiles), under the complete selection every compose call of the
// engine makes (the project, the directory and the snapshot's head's profiles).
// A path in them is the project directory's, wherever they lie.
func (r *restorer) stagedComposeArgs(args ...string) []string {
	files := []string{"compose", "-p", r.engine.Project(), "-f", r.snap.path(composePart)}
	if override := r.snap.override(); override != "" {
		files = append(files, "-f", r.snap.path(override))
	}
	files = append(files, "--project-directory", ".")
	for _, profile := range r.head.Profiles {
		files = append(files, "--profile", profile)
	}
	return slices.Concat(files, args)
}

// sameFolder reports whether a and b name one folder, each made absolute
// (from the project) and its links resolved where it resolves: 'snap',
// './snap', its absolute path and a link to it are one snapshot.
func sameFolder(a, b string) bool {
	resolved := func(p string) string {
		if abs, err := filepath.Abs(p); err == nil {
			p = abs
		}
		return resolvedOr(p)
	}
	return resolved(a) == resolved(b)
}

// within reports whether p is root or lies under it.
func within(p, root string) bool {
	return p == root || strings.HasPrefix(p, strings.TrimSuffix(root, string(filepath.Separator))+string(filepath.Separator))
}

// firstUnwritable answers the first of dirs this process cannot create,
// rename and remove entries in, a place that does not exist yet judged by
// its nearest existing parent, as the put-back would make it there.
func firstUnwritable(dirs []string) error {
	for _, dir := range dirs {
		for {
			if _, err := os.Stat(dir); !errors.Is(err, fs.ErrNotExist) || filepath.Dir(dir) == dir {
				break
			}
			dir = filepath.Dir(dir)
		}
		if err := canReplaceIn(dir); err != nil {
			return &fs.PathError{Op: "write", Path: dir, Err: err}
		}
	}
	return nil
}

// refuseLiveMembers reads who holds the database the restore writes, offline
// in the snapshot's image, until no lease is live or the window closes. Any
// live holder refuses, whatever its release: the restore replaces the bytes
// it writes. A database that does not exist holds no slot (sqliteLive). A
// read that does not answer as one the same restore cut short left half
// written does, under its own bar, which has kept every server off, is put
// back (unansweredHolders); any other read that fails refuses, and another's
// bar is refused before anything stops (refuseOtherBar).
func (r *restorer) refuseLiveMembers() error {
	at := r.config.dbPath
	if !r.sqliteLive {
		fmt.Fprintf(r.out, "There is no database at %s yet, so no server uses it.\n", at)
		return nil
	}
	_, live, err := r.waitLiveSlots()
	if err != nil && r.unansweredHolders(err) {
		// Its bar has kept every server off it since.
		fmt.Fprintf(r.out, "The database at %s cannot say who uses it (%v). No server has started on it since this restore was cut short, so it is replaced.\n", at, err)
		return nil
	}
	if err != nil {
		return err
	}
	if len(live) > 0 {
		return fmt.Errorf("A server still uses this database %s after the stop: %s. Stop it on its computer with 'cyfr down', then run `%s` again", liveSlotsWindow, slotNames(live), restoreCommand(r.snap.dir))
	}
	return nil
}

// linkService is the compose service that runs the link, cyfr-link.
const linkService = "link"

// declare asks the snapshot's image to declare the restore over the restored
// storage (markRestoreExpr) and reads the CYFRs it declared it in
// (readDeclaration).
func (r *restorer) declare() error {
	ctx, cancel := r.detached(composeRunTimeout)
	defer cancel()
	output, err := r.offlineRead(ctx, markRestoreExpr)
	if err != nil {
		return fmt.Errorf("%s failed in release %s's image (%v)", declareWords, r.snap.manifest.Version, err)
	}
	if r.declared, err = readDeclaration(output); err != nil {
		return fmt.Errorf("%s gave an answer that cyfr does not understand (%v)", declareWords, err)
	}
	return r.checkDeclared()
}

// declaredRestore is one CYFR the declaration declared the restore in.
type declaredRestore struct{ instance, restore string }

// readDeclaration reads what the declaration (declareWords) printed, its
// wire (contracts/vectors/restore_barrier.json): any number of
// lines restoreDeclared<CYFR id>:<restore id>, each id restoreIDPattern's
// and no CYFR twice, then exactly one restoreCount<n>, n their number
// written as a number is, and none of either after it; other lines are
// the release's own. Anything else is no declaration: a run that failed
// after it declared some CYFRs printed no count.
func readDeclaration(output string) ([]declaredRestore, error) {
	var declared []declaredRestore
	count := ""
	seen := map[string]bool{}
	for _, line := range strings.Split(output, "\n") {
		line = strings.TrimRight(line, "\r")
		pair, isPair := strings.CutPrefix(line, restoreDeclared)
		n, isCount := strings.CutPrefix(line, restoreCount)
		if (isPair || isCount) && count != "" {
			return nil, fmt.Errorf("a line follows %s%s", restoreCount, count)
		}
		switch {
		case isPair:
			instance, restore, _ := strings.Cut(pair, ":")
			if !restoreIDPattern.MatchString(instance) || !restoreIDPattern.MatchString(restore) {
				return nil, fmt.Errorf("%q is not of the form <CYFR id>:<restore id>", pair)
			}
			if seen[instance] {
				return nil, fmt.Errorf("CYFR %s is there twice", instance)
			}
			seen[instance] = true
			declared = append(declared, declaredRestore{instance, restore})
		case isCount:
			if strconv.Itoa(len(declared)) != n {
				return nil, fmt.Errorf("it reported %q restored CYFRs, but printed %d", n, len(declared))
			}
			count = n
		}
	}
	if count == "" {
		return nil, fmt.Errorf("it printed %d restored CYFRs and no %s line, so the restore may not be complete", len(declared), restoreCount)
	}
	return declared, nil
}

// declaredWords names the restore as declared, each CYFR's by its
// restore id and the CYFR's.
func (r *restorer) declaredWords() string {
	if len(r.declared) == 0 {
		return "of no CYFR"
	}
	var names []string
	for _, d := range r.declared {
		names = append(names, d.restore+" in CYFR "+d.instance)
	}
	return strings.Join(names, ", ")
}

// offlineRead asks expr offline (offlineEval) and answers what it printed,
// its own lines redacted on to errOut as dockerOutput writes them. A run that
// fails answers an error that carries the release's own refusal, the message
// it ended with (raisedMessage), redacted, so the command's refusal says what the
// release said and what to do, not only that it failed, with the status it ended
// with (offlineFailure).
func (u *updater) offlineRead(ctx context.Context, expr string) (string, error) {
	args, err := u.offlineEval(ctx, expr)
	if err != nil {
		return "", err
	}
	res, err := u.engine.Docker().Run(ctx, access.Call{Args: args, Deadline: callDeadline(ctx)})
	if len(res.Stderr) > 0 {
		io.WriteString(u.errOut, u.redactor().Text(string(res.Stderr)))
	}
	failed := callFailure(u.redactor(), res, err)
	if failed == nil {
		return string(res.Stdout), nil
	}
	said := raisedMessage(res.Stderr, res.Stdout)
	if said != "" {
		failed = fmt.Errorf("%w: %s", failed, u.redactor().Text(said))
	}
	return string(res.Stdout), offlineFailure{failed, res.ExitCode, said}
}

// offlineFailure is an offline read that failed: the status its container ended
// with, and what the release said of it as it said it, which is matched and never
// printed.
type offlineFailure struct {
	error
	status int
	said   string
}

func (f offlineFailure) Unwrap() error { return f.error }

// restoredAppArmor says, on a machine that enforces AppArmor, when the
// restored .env names a profile of CYFR's the machine has not loaded: it may have
// been removed since the backup, and only the restored release's own cyfr carries
// it to load again. A profile of the person's own (apparmor.IsName) is not CYFR's to
// write.
func restoredAppArmor(out io.Writer, version string) {
	values, err := access.ReadEnvValues(".env")
	name := values[appArmorEnv]
	if err != nil || !apparmor.IsName(name) || name == apparmor.ProfileName || machine.system() != "linux" || !machine.appArmor() {
		return
	}
	if loaded, visible := machine.appArmorLoaded(name); loaded || !visible {
		return
	}
	fmt.Fprintf(out, "The restored .env names the AppArmor profile %s, which is not loaded on this machine: it may have been removed since the backup. Without it, release %s cannot run reagents and programs. Load it with the cyfr command of release %s (%s | CYFR_VERSION=%s sh installs it):\n  %s\n", name, version, version, installScript, version, fmt.Sprintf(loadAppArmorFormat, name))
}
