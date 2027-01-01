// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"archive/tar"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/scaffold"
	"github.com/spf13/cobra"
)

func init() {
	rootCmd.AddCommand(backupCmd)
}

var backupCmd = &cobra.Command{
	Use:         "backup",
	Annotations: map[string]string{dockerAnnotation: "yes", startsAnnotation: "yes", folderAnnotation: folderNeeded},
	Short:       "Take a snapshot of CYFR into backups/ in its folder, which cyfr restore puts back",
	GroupID:     "server",
	Long:        backupLong,
	Example:     "  cyfr backup",
	Args:        cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		ctx := cmd.Context()
		if ctx == nil {
			ctx = context.Background()
		}
		return runBackup(ctx, cmd.OutOrStdout(), cmd.ErrOrStderr())
	},
}

// errBackupInterrupted is the refusal of a backup a signal ended before
// anything stopped.
var errBackupInterrupted = errors.New("cyfr backup was interrupted before anything stopped; it changed nothing and the running stack was not touched")

// runBackup is `cyfr backup` in the working directory: under the stack's
// lock and after recovery, cyfr update's reads of the configuration and
// the running services, its stop when anything runs, the offline read of
// the release the stack's image runs, the snapshot, then the start of what
// ran. ctx is cancelled by SIGINT, SIGTERM or SIGHUP (Main): before the
// stop it ends the backup with nothing changed; from the stop on every
// step runs detached from it, so a stopped stack is always started again, but
// the wait for the started stack to open, which it ends (backupLeft).
func runBackup(ctx context.Context, out, errOut io.Writer) error {
	if _, err := exec.LookPath("docker"); err != nil {
		return errors.New("cyfr backup needs docker on PATH to read the stack; nothing was done")
	}
	e, unlock, receipts, err := openLocked(ctx, "backup", out)
	if err != nil {
		return err
	}
	defer unlock()
	if err := refuseUnfinished(receipts); err != nil {
		return err
	}
	compose, err := readCompose()
	if err != nil {
		return fmt.Errorf("cyfr backup could not read CYFR's docker-compose.yml (%v), so nothing was done", err)
	}
	env, _, err := readEnv()
	if err != nil {
		return fmt.Errorf("cyfr backup could not %w, so nothing was done", err)
	}
	head, err := e.Head()
	if err != nil {
		return engineFailure(err)
	}
	u := &updater{ctx: ctx, command: "backup", out: out, errOut: errOut, engine: e, head: head,
		compose: &composePlan{file: compose}, envSeen: env}
	listRunning := func() error {
		ctx, cancel := context.WithTimeout(ctx, composeRunTimeout)
		defer cancel()
		return u.listRunning(ctx)
	}
	for _, step := range []func() error{u.readConfig, u.placeDatabase, listRunning, u.checkKept, u.checkRoom} {
		if err := step(); err != nil {
			if ctx.Err() != nil {
				return errBackupInterrupted
			}
			return err
		}
		if ctx.Err() != nil {
			return errBackupInterrupted
		}
	}
	managed, err := managedPresent()
	if err != nil {
		return err
	}
	if err := u.take(); err != nil {
		return err
	}
	if len(u.running) > 0 {
		// A join waiting for approval would enrol the machine while the
		// stack is down for the snapshot, as in an update.
		if err := u.engine.CancelWaitingJoin(ctx); err != nil {
			return fmt.Errorf("cyfr backup could not cancel the tailnet join waiting for approval (%v); the running stack was not touched", engineFailure(err))
		}
		// Recorded first, so a backup killed from here on leaves the next
		// cyfr command the start it owes; its own start closes the hold.
		if err := u.engine.Hold("backup"); err != nil {
			return fmt.Errorf("cyfr backup could not record that it stops the running stack (%v); the running stack was not touched", engineFailure(err))
		}
		if err := u.stop(); err != nil {
			return u.startAgain(err)
		}
	}
	release, others, err := u.waitLiveSlots()
	if err != nil && unreadIn(err) {
		err = fmt.Errorf("No snapshot was taken: CYFR's database does not read, so what a copy of it held could not be put back. %v", err)
	}
	if err == nil && len(others) > 0 {
		err = fmt.Errorf("A slot is still live %s after the stop: %s. A server outside this stack holds it and may write the database; stop that server first", liveSlotsWindow, slotNames(others))
	}
	if err == nil {
		if err = u.takeSnapshot(release, managed); err != nil {
			where := "no snapshot directory was made"
			if u.snapshot != "" {
				where = "the partial snapshot " + u.snapshot + " lacks snapshot.json, so cyfr restore refuses it"
			}
			err = fmt.Errorf("The snapshot failed: %v; %s", u.redactor().Text(err.Error()), where)
		}
	}
	if err != nil {
		return u.startAgain(err)
	}
	fmt.Fprintf(out, "The snapshot of release %s is in %s. This puts it back:\n  %s\n", release, u.snapshot, restoreCommand(u.snapshot))
	fmt.Fprintln(out, snapshotSecret)
	if len(u.running) == 0 {
		fmt.Fprintln(out, "The stack was not running, so it stays stopped.")
		return nil
	}
	fmt.Fprintln(out, "Starting the stack again...")
	if err := u.start("backup"); err != nil {
		if beside := (besideFailed{}); errors.As(err, &beside) {
			return fmt.Errorf("The snapshot is whole and the stack runs again, but %v", err)
		}
		if local := (startedLocally{}); errors.As(err, &local) {
			fmt.Fprintf(out, "The stack runs again, but Tailscale does not serve it: %v\n", err)
			return nil
		}
		if errors.Is(err, access.ErrWaitStopped) {
			return u.backupLeft("The snapshot is whole.")
		}
		return fmt.Errorf("The snapshot is whole, but the stack did not start again (%v)%s%s", err, startsOnceMended(err), u.besideLine())
	}
	fmt.Fprintln(out, "The stack runs again.")
	return nil
}

// startAgain answers a backup's failure after the reads: the stack started
// again when it ran before, and reason with what became of it.
func (u *updater) startAgain(reason error) error {
	text := u.redactor().Text(reason.Error())
	if len(u.running) == 0 {
		return fmt.Errorf("%s.\nThe stack was not running before the backup and stays stopped", text)
	}
	fmt.Fprintln(u.out, "Starting the stack again...")
	err := u.start("backup")
	if beside := (besideFailed{}); errors.As(err, &beside) {
		return fmt.Errorf("%s.\nThe stack was started again, but %v", text, err)
	}
	if local := (startedLocally{}); errors.As(err, &local) {
		return fmt.Errorf("%s.\nThe stack was started again, but Tailscale does not serve it. %v", text, err)
	}
	if errors.Is(err, access.ErrWaitStopped) {
		return u.backupLeft(text + ".")
	}
	if err != nil {
		return fmt.Errorf("%s.\nThe stack did not start again (%v)%s%s", text, err, startsOnceMended(err), u.besideLine())
	}
	return fmt.Errorf("%s.\nThe stack was started again", text)
}

// snapshotSecret is what a person does with a snapshot, said as one is taken.
const snapshotSecret = "It holds everything of CYFR, every key among it: keep it as you keep CYFR itself, and keep a copy of it on another machine too."

// startsOnceMended goes on from a start that failed with err: 'cyfr up' starts
// the stack, but not on a database that does not read, whose own advice err
// holds.
func startsOnceMended(err error) string {
	if unreadIn(err) {
		return "."
	}
	return "; 'cyfr up' starts it."
}

// leftWithin bounds the look at what runs after an interrupt. A variable so a
// test waits less.
var leftWithin = 5 * time.Second

// backupLeft is a backup whose wait for the stack it started again was
// interrupted: what came of the backup, that the start goes on without cyfr,
// and what runs by now, where Docker says it at once: the lock is held until
// it has.
func (u *updater) backupLeft(came string) error {
	ctx, cancel := u.detached(leftWithin)
	defer cancel()
	said := "`cyfr access status` shows what runs"
	if cs, err := u.engine.Containers(ctx); err == nil {
		var runs []string
		for _, c := range cs {
			if c.Running() {
				runs = append(runs, c.Service+" ("+c.State+")")
			}
		}
		if len(runs) > 0 {
			said = "What runs now: " + strings.Join(runs, ", ") + ". `cyfr access status` shows it again"
		}
	}
	return interruption{fmt.Errorf("Interrupted. %s The stack was started again, and cyfr waits no more for it to open. %s, and `cyfr up` waits for it.", came, said)}
}

// managedPresent answers the managed scaffold files (scaffold.IsManaged)
// the working directory holds, sorted: the seccomp profiles and what is
// managed under scaffold.Folders. A backup holds every
// one or is not made, so a managed name that is there as something other
// than a regular file refuses as update's fetchScaffold refuses one, and a
// directory managed files may lie under (scaffold.HoldsManaged) that is
// there as a link or a file refuses too, its link not followed; both
// before anything is stopped.
func managedPresent() ([]string, error) {
	notRegular := func(name string) error {
		return fmt.Errorf("%s, a scaffold file cyfr backup holds, is not a regular file, so the snapshot cannot hold it; nothing was changed", name)
	}
	var names []string
	for _, name := range scaffold.SeccompProfiles {
		info, err := os.Lstat(name)
		switch {
		case errors.Is(err, fs.ErrNotExist):
		case err != nil:
			return nil, fmt.Errorf("cyfr backup could not read %s (%v); nothing was changed", name, err)
		case !info.Mode().IsRegular():
			return nil, notRegular(name)
		default:
			names = append(names, name)
		}
	}
	for _, root := range scaffold.Folders {
		err := filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
			if err != nil {
				if p == root && errors.Is(err, fs.ErrNotExist) {
					return nil
				}
				return fmt.Errorf("cyfr backup could not read %s (%v); nothing was changed", p, err)
			}
			name := filepath.ToSlash(p)
			switch {
			case d.IsDir():
			case scaffold.HoldsManaged(name):
				return fmt.Errorf("%s, which holds scaffold files cyfr backup holds, is not a directory, so the snapshot cannot hold them; nothing was changed", name)
			case !scaffold.IsManaged(name):
			case !d.Type().IsRegular():
				return notRegular(name)
			default:
				names = append(names, name)
			}
			return nil
		})
		if err != nil {
			return nil, err
		}
	}
	slices.Sort(names)
	return names, nil
}

// snapshotManifest is snapshot.json, written last: its presence marks a
// complete snapshot.
type snapshotManifest struct {
	Version        string   `json:"version"`
	TakenAt        string   `json:"taken_at"`
	Parts          []string `json:"parts"`
	StorageAdapter string   `json:"storage_adapter"`
	// Scaffold names every scaffold file the snapshot answers for
	// (scaffold.IsManaged): an update's, the files the release replaces,
	// each held under scaffold/ when it was there before the update and
	// absent from it when the update created it; a backup's, the managed
	// files the directory holds.
	Scaffold []string `json:"scaffold"`
	// TakenBy is the command that took the snapshot, update or backup
	// (updater.command).
	TakenBy string `json:"taken_by"`
	// HomesSize and HomesSHA256 are the size and the SHA-256 digest of the
	// archive of the folders programs keep, which a restore holds it to
	// before anything stops (checkHomes).
	HomesSize   *int64 `json:"homes_size"`
	HomesSHA256 string `json:"homes_sha256"`
	// Modes are the permissions of docker-compose.yml, as the part compose,
	// and of each of ownerFiles the snapshot holds, "0" and three octal
	// digits: the snapshot's own files are 0600 each.
	Modes map[string]string `json:"modes"`
	// Lists are, where the snapshot was taken on Windows, who may open them and
	// .env and the file of certificates there (savedLists), by their parts.
	Lists    map[string]string `json:"lists,omitempty"`
	Complete bool              `json:"complete"`
}

// notARecord is a snapshot.json that is no snapshot's.
type notARecord struct{ error }

// readRecord reads the record of the snapshot at dir, snapshot.json: one
// object, which holds each of its fields once at most, by its exact name, and
// nothing else (notARecord), so no reader can take another meaning from it.
func readRecord(dir string) (snapshotManifest, error) {
	var m snapshotManifest
	data, err := os.ReadFile(filepath.Join(dir, "snapshot.json"))
	if err != nil {
		return m, err
	}
	fields := map[string]any{}
	record := reflect.ValueOf(&m).Elem()
	for i := range record.NumField() {
		name, _, _ := strings.Cut(record.Type().Field(i).Tag.Get("json"), ",")
		fields[name] = record.Field(i).Addr().Interface()
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	if open, err := decoder.Token(); err != nil || open != json.Delim('{') {
		return m, notARecord{errors.New("it is not one object")}
	}
	for decoder.More() {
		name, err := decoder.Token()
		if err != nil {
			return m, notARecord{err}
		}
		field, ok := fields[name.(string)]
		if !ok {
			return m, notARecord{fmt.Errorf("%q is no field of it, or stands in it twice", name)}
		}
		delete(fields, name.(string))
		if err := decoder.Decode(field); err != nil {
			return m, notARecord{err}
		}
	}
	if _, err := decoder.Token(); err != nil {
		return m, notARecord{err}
	}
	if _, err := decoder.Token(); err != io.EOF {
		return m, notARecord{errors.New("it goes on after the record")}
	}
	return m, nil
}

// copiesHeld says how many copies the folder backups holds, each a folder
// with a snapshot's record, and how much room they take; "" for none.
func copiesHeld(backups string) string {
	entries, _ := os.ReadDir(backups)
	var copies int
	var size uint64
	for _, entry := range entries {
		dir := filepath.Join(backups, entry.Name())
		if !entry.IsDir() {
			continue
		}
		if _, err := readRecord(dir); err == nil {
			copies++
			size += folderBytes(dir)
		}
	}
	switch copies {
	case 0:
		return ""
	case 1:
		return fmt.Sprintf("%s holds 1 copy (%s). No update removes it, so remove it once you do not need it.", backups, sizeWords(size))
	}
	return fmt.Sprintf("%s holds %d copies (%s). No update removes them, so remove the ones you do not need.", backups, copies, sizeWords(size))
}

// folderBytes is the size of the files under dir, those that read.
func folderBytes(dir string) uint64 {
	var total uint64
	_ = filepath.WalkDir(dir, func(_ string, d fs.DirEntry, err error) error {
		if err != nil || !d.Type().IsRegular() {
			return nil
		}
		if info, err := d.Info(); err == nil {
			total += uint64(info.Size())
		}
		return nil
	})
	return total
}

// taken is when the snapshot was taken, as every sentence of cyfr restore
// says it. readSnapshot has read it as a time.
func (m snapshotManifest) taken() string {
	at, _ := time.Parse(time.RFC3339, m.TakenAt)
	return localTime(at)
}

// takeSnapshot copies the stopped CYFR of release into
// backups/<UTC timestamp>/: the home's folder and its teller's with the file
// of certificates .env names (readStorage), the folders programs keep
// (readHomes), the link service's relay region when it keeps one
// (readLinkRegion), the scaffold files managed names (scaffold.IsManaged)
// as they stand, .env, the compose file as the command read it and the
// person's files beside it (readOwnerFiles), then snapshot.json, which
// `cyfr restore` reads. Its folder is this account's alone (access.MkdirPrivate),
// directories in it 0700 and files 0600. backups/ holds a .gitignore ignoring all of it,
// since a snapshot holds the keyring. cyfr update and cyfr backup both
// take it.
func (u *updater) takeSnapshot(release string, managed []string) error {
	now := updateNow().UTC()
	// The folders programs keep are read for what no restore could put
	// back before any part is, so a refusal leaves no partial snapshot.
	if err := u.keptReady(context.WithoutCancel(u.ctx)); err != nil {
		return err
	}
	if err := access.MkdirPrivate(snapshotsFolder); err != nil && !errors.Is(err, fs.ErrExist) {
		return err
	}
	if err := writeNewFile(filepath.Join(snapshotsFolder, ".gitignore"), []byte(backupsIgnore)); err != nil && !errors.Is(err, fs.ErrExist) {
		return err
	}
	dir := filepath.Join(snapshotsFolder, now.Format("20060102T150405Z"))
	if err := access.MkdirPrivate(dir); err != nil {
		return err
	}
	if abs, err := filepath.Abs(dir); err == nil {
		dir = abs
	}
	u.snapshot = dir
	u.toolLog = dir + ".log"
	fmt.Fprintf(u.out, "Taking a snapshot into %s...\n", dir)
	c := u.config
	parts, err := u.readStorage(dir)
	if err != nil {
		return err
	}
	record := snapshotManifest{
		Version:        release,
		TakenAt:        now.Format(time.RFC3339),
		StorageAdapter: storageAdapter,
		Scaffold:       managed,
		TakenBy:        u.command,
		Complete:       true,
	}
	if c.kept != nil {
		size, sum, err := u.readHomes(dir)
		if err != nil {
			return keptRefused{err}
		}
		record.HomesSize, record.HomesSHA256 = &size, sum
		parts = append(parts, "homes")
	}
	held, err := u.readLinkRegion(dir)
	if err != nil {
		return err
	}
	if held {
		parts = append(parts, linkRegionPart)
	}

	if err := copyScaffold(managed, filepath.Join(dir, "scaffold")); err != nil {
		return err
	}
	parts = append(parts, "scaffold")

	// Both as the command read them under the lock: the ones of the stack that it
	// stopped.
	if err := writeNewFile(filepath.Join(dir, ".env"), u.envSeen.data); err != nil {
		return err
	}
	parts = append(parts, ".env")
	if err := writeNewFile(filepath.Join(dir, composePart), u.compose.file.data); err != nil {
		return err
	}
	parts = append(parts, composePart)
	owned, modes, err := readOwnerFiles(dir)
	if err != nil {
		return err
	}
	parts = append(parts, owned...)

	record.Parts, record.Modes = parts, modes
	files := map[string]string{".env": ".env", composePart: composeName}
	for _, name := range owned {
		files[name] = name
	}
	if values, err := access.ReadEnvValues(".env"); err == nil && slices.Contains(parts, rootsPart) {
		files[rootsPart] = rootsFile(values)
	}
	record.Lists = savedLists(files)
	if err := u.keepNamed(checkTaken(dir, record, u.retired)); err != nil {
		return err
	}
	if len(u.retired) > 0 {
		var unknown *access.UnknownSettingsError
		u.snapshotNeedsOldCyfr = errors.As(access.CheckEnvFile(filepath.Join(dir, ".env")), &unknown)
	}
	// A file saved since is of no stack that ran: an update's switch refuses it, with
	// what is there left as it is, and a backup is of none.
	if saved := savedSince(u.compose.file, u.envSeen); u.command == "backup" && len(saved) > 0 {
		return fmt.Errorf("%s was saved while cyfr backup worked. Run it again", strings.Join(saved, " and "))
	}
	data, err := json.MarshalIndent(record, "", "  ")
	if err != nil {
		return err
	}
	// Written to a temporary name, synced and renamed, so snapshot.json
	// exists only whole and only after every part is.
	tmp := filepath.Join(dir, ".snapshot.json.tmp")
	if err := writeNewFile(tmp, append(data, '\n')); err != nil {
		return err
	}
	if err := os.Rename(tmp, filepath.Join(dir, "snapshot.json")); err != nil {
		return err
	}
	if d, err := os.Open(dir); err == nil {
		d.Sync()
		d.Close()
	}
	return nil
}

// backupsIgnore is backups/.gitignore: nothing under backups/ is tracked.
const backupsIgnore = "# Snapshots hold the keyring, the database and every program's sign-in; never commit them.\n*\n"

// copyScaffold copies each of the scaffold files names that is there into
// dst at its own relative path, the absent ones left out.
func copyScaffold(names []string, dst string) error {
	if err := os.Mkdir(dst, 0700); err != nil {
		return err
	}
	// Read through one os.Root of the project, so a folder linked outside
	// it carries no other directory's file into the snapshot.
	root, err := os.OpenRoot(".")
	if err != nil {
		return err
	}
	defer root.Close()
	for _, name := range names {
		osName := filepath.FromSlash(name)
		info, err := root.Lstat(osName)
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() {
			return fmt.Errorf("%s is not a regular file", name)
		}
		target := filepath.Join(dst, osName)
		if err := os.MkdirAll(filepath.Dir(target), 0700); err != nil {
			return err
		}
		in, err := root.Open(osName)
		if err != nil {
			return err
		}
		err = copyTo(in, target)
		if err = errors.Join(err, in.Close()); err != nil {
			return err
		}
	}
	return nil
}

const (
	// linkRegionPart is the snapshot's copy of the link service's region
	// file (link.RegionFile): the relay region every link an installation
	// saved names, which a restore puts back.
	linkRegionPart = "link-region"

	// linkStateVolume is the compose volume the link service keeps that
	// file in, docker-compose.yml's link-state, which it alone mounts, at
	// the file's folder.
	linkStateVolume = "link-state"
)

// readLinkRegion copies the link service's region file into the new
// snapshot directory dir as linkRegionPart, and answers whether there was
// one: none where the project has no link-state volume (the link never
// started) or the volume holds no region. The file is read as the
// snapshot reads the storage, through the stack, the volume alone mounted,
// read only, where the link service mounts it. A region the link service
// itself would not start on (link.ReadRegion), or one that is no regular
// file, is left out and said: a backup is never refused over that one
// file, and a restore would refuse a snapshot that held it.
func (u *updater) readLinkRegion(dir string) (bool, error) {
	ctx, cancel := u.detached(composeRunTimeout)
	defer cancel()
	listed, err := u.dockerOutput(ctx, "volume", "ls", "-q",
		"--filter", "label=com.docker.compose.project="+u.engine.Project(),
		"--filter", "label=com.docker.compose.volume="+linkStateVolume)
	if err != nil {
		return false, fmt.Errorf("docker could not list the volume the link keeps its relay region in (%v)", err)
	}
	volumes := strings.Fields(listed)
	if len(volumes) == 0 {
		return false, nil
	}
	folder := path.Dir(link.RegionFile)
	mounts := []composeMount{{Type: "volume", Source: volumes[0], Target: folder}}
	held, regular := false, true
	err = u.runStack(context.WithoutCancel(u.ctx), stackCall{mounts: mounts, consume: func(r io.Reader) error {
		tr := tar.NewReader(r)
		for {
			h, p, err := nextEntry(tr)
			if errors.Is(err, io.EOF) {
				return nil
			}
			if err != nil {
				return err
			}
			if p != link.RegionFile {
				continue
			}
			held = true
			if regular = h.Typeflag == tar.TypeReg; !regular {
				continue
			}
			// A region is a few digits: what a larger file holds past
			// them does not read as one either.
			if err := copyTo(io.LimitReader(tr, 64), filepath.Join(dir, linkRegionPart)); err != nil {
				return err
			}
		}
	}}, "tar", "-C", "/", "-cf", "-", "--", rootRel(folder))
	if err != nil || !held {
		return false, err
	}
	if regular {
		if _, err = link.ReadRegion(filepath.Join(dir, linkRegionPart)); err == nil {
			return true, nil
		}
		if err := os.Remove(filepath.Join(dir, linkRegionPart)); err != nil {
			return false, err
		}
	}
	fmt.Fprintf(u.out, "%s, where the link keeps its relay region, does not read as a region's number: the link service will not start until it is removed, and this snapshot restores no region.\n", link.RegionFile)
	return false, nil
}
