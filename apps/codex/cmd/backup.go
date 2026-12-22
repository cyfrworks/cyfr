// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"archive/tar"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path"
	"path/filepath"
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
	Long: `Take a snapshot of CYFR into backups/<UTC timestamp>/ in CYFR's folder, ~/cyfr or the absolute path CYFR_FOLDER names, the one cyfr update takes before it changes anything, which 'cyfr restore ~/cyfr/backups/<timestamp>' puts back, the snapshot named by its full path.

The snapshot holds the database, the local storage root (on S3 storage, the host's state in data/host, which the storage root holds otherwise; on a hosting machine, CYFR_ENTERPRISE=on, every CYFR's folder under it, each its database, storage and secrets with its keyring, and on S3 storage data/cyfrs, in place of one database and keyring), the folders programs keep and every person's /work with each program's sign-in (the Locus service's homes volume, whole), the relay region the link runs on when the link has ever started, the managed scaffold files CYFR's folder holds (the guides, the WIT definitions, the seccomp profiles and the shipped Aqua files), the keyring, .env and docker-compose.yml, then snapshot.json, written last. A snapshot holds the keyring, the database and every program's sign-in: keep it as you keep the data. Storage on S3 is not in it. It stays until you remove it: cyfr update removes only the copies this CYFR's earlier updates took.

It takes the stack's lock first, and refuses before anything stops a snapshot the disk that holds backups/ has not the room for, saying what it needs and what is free. A running CYFR is stopped for the snapshot, as cyfr update stops it, and started again afterwards, also when the snapshot fails; a stopped one stays stopped. A backup killed while it holds CYFR stopped leaves the start to the next cyfr command that takes the lock, which says so.`,
	Example: "  cyfr backup",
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
// step runs detached from it, so a stopped stack is always started again.
func runBackup(ctx context.Context, out, errOut io.Writer) error {
	original, err := os.ReadFile("docker-compose.yml")
	if err != nil {
		return errors.New("CYFR's folder holds no docker-compose.yml to back up, so nothing was done")
	}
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
	head, err := e.Head()
	if err != nil {
		return engineFailure(err)
	}
	u := &updater{ctx: ctx, command: "backup", out: out, errOut: errOut, engine: e, head: head,
		compose: &composePlan{path: "docker-compose.yml", original: original}}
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
	fmt.Fprintf(out, "The snapshot of release %s is in %s; 'cyfr restore %s' puts it back.\n", release, u.snapshot, u.snapshot)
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
			fmt.Fprintf(out, "The stack runs again, on this machine alone: %v\n", err)
			return nil
		}
		return fmt.Errorf("The snapshot is whole, but the stack did not start again (%v); 'cyfr up' starts it.%s", err, u.besideLine())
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
		return fmt.Errorf("%s.\nThe stack was started again, on this machine alone. %v", text, err)
	}
	if err != nil {
		return fmt.Errorf("%s.\nThe stack did not start again (%v); 'cyfr up' starts it.%s", text, err, u.besideLine())
	}
	return fmt.Errorf("%s.\nThe stack was started again", text)
}

// managedPresent answers the managed scaffold files (scaffold.IsManaged)
// the working directory holds, sorted: the guides, the seccomp
// profiles and what is managed under wit/ and aqua/. A backup holds every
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
	for _, name := range append(slices.Clone(scaffold.Guides), scaffold.SeccompProfiles...) {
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
	for _, root := range []string{"wit", "aqua"} {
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
	// TakenBy is the command that took the snapshot: takenByUpdate for an
	// update's own, which the next update removes where it can prove it is
	// one (provenCopy), and backup for a person's. Installation is the
	// installation it was taken in (installationOf), and Contents the sum
	// of what the folder holds beside this record (contentsOf). A cyfr
	// before 0.6.0-alpha.24 wrote none of the three.
	TakenBy      string `json:"taken_by"`
	Installation string `json:"installation"`
	Contents     string `json:"contents"`
	Complete     bool   `json:"complete"`
}

const (
	// recordFile is the snapshot's own record (snapshotManifest).
	recordFile = "snapshot.json"
	// takenByUpdate and takenByBackup are who a snapshot's record says took
	// it, each its command's name (updater.command).
	takenByUpdate = "update"
	takenByBackup = "backup"
)

// readRecord reads the record of the snapshot at dir, refusing one that is
// not a snapshot's: a link or anything else than a file, and one that holds
// more than the record or something the record does not have.
func readRecord(dir string) (snapshotManifest, error) {
	var m snapshotManifest
	path := filepath.Join(dir, recordFile)
	info, err := os.Lstat(path)
	if err != nil {
		return m, err
	}
	if !info.Mode().IsRegular() {
		return m, notARecord{errors.New("it is not a regular file")}
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return m, err
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&m); err != nil {
		return m, notARecord{err}
	}
	if _, err := decoder.Token(); err != io.EOF {
		return m, notARecord{errors.New("it goes on after the record")}
	}
	return m, nil
}

// contentsOf is what the snapshot at dir holds beside its record: every path
// in it, a folder before what it holds, the size of its files, and sum, the
// SHA-256 of that list, each path with its kind and a file's size. A path
// that cannot be read is an error, so a list is always whole.
func contentsOf(dir string) (paths []string, size uint64, sum string, err error) {
	listed := sha256.New()
	err = filepath.WalkDir(dir, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(dir, path)
		if err != nil {
			return err
		}
		if rel == "." || rel == recordFile {
			return nil
		}
		var bytes int64
		if entry.Type().IsRegular() {
			info, err := entry.Info()
			if err != nil {
				return err
			}
			bytes = info.Size()
		}
		paths = append(paths, rel)
		size += uint64(bytes)
		fmt.Fprintf(listed, "%q %v %d\n", filepath.ToSlash(rel), entry.Type(), bytes)
		return nil
	})
	return paths, size, hex.EncodeToString(listed.Sum(nil)), err
}

// notARecord is a snapshot.json that is no snapshot's.
type notARecord struct{ error }

// writeRecord writes the record of the snapshot at dir: to a temporary
// name, synced and renamed, so it is there only whole.
func writeRecord(dir string, m snapshotManifest) error {
	data, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return err
	}
	tmp := filepath.Join(dir, "."+recordFile+".tmp")
	if err := writeNewFile(tmp, append(data, '\n')); err != nil {
		return err
	}
	if err := os.Rename(tmp, filepath.Join(dir, recordFile)); err != nil {
		return err
	}
	if d, err := os.Open(dir); err == nil {
		d.Sync()
		d.Close()
	}
	return nil
}

// taken is when the snapshot was taken, as every sentence of cyfr restore
// says it. readSnapshot has read it as a time.
func (m snapshotManifest) taken() string {
	at, _ := time.Parse(time.RFC3339, m.TakenAt)
	return localTime(at)
}

// folderName is the name takeSnapshot gave the snapshot's folder.
func (m snapshotManifest) folderName() string {
	at, _ := time.Parse(time.RFC3339, m.TakenAt)
	return at.UTC().Format(snapshotFolder)
}

// snapshotFolder is how a snapshot's folder is named, by when it was taken.
const snapshotFolder = "20060102T150405Z"

// takeSnapshot copies the stopped CYFR of release into
// backups/<UTC timestamp>/: the database, the local storage root or, on
// S3 storage, the host's state and a hosting machine's CYFRs (readFolder),
// the folders programs keep
// (readHomes), the link service's relay region when it keeps one
// (readLinkRegion), the scaffold files managed names (scaffold.IsManaged)
// as they stand, the keyring, .env and the compose file as the command
// read it, then snapshot.json, which `cyfr restore` reads. A hosting
// machine's (CYFR_ENTERPRISE=on) has no database or keyring part: each of
// its CYFRs' database, with whatever -wal and -shm lie beside it, storage
// and secrets lie in its folder under the storage root, and come with it.
// Directories are
// 0700 and files 0600. backups/ holds a .gitignore ignoring all of it,
// since a snapshot holds the keyring. cyfr update and cyfr backup both
// take it.
func (u *updater) takeSnapshot(release string, managed []string) error {
	now := updateNow().UTC()
	// The folders programs keep are read for what no restore could put
	// back before any part is, so a refusal leaves no partial snapshot.
	if err := u.keptReady(context.WithoutCancel(u.ctx)); err != nil {
		return err
	}
	if err := os.Mkdir("backups", 0700); err != nil && !errors.Is(err, fs.ErrExist) {
		return err
	}
	if err := writeNewFile(filepath.Join("backups", ".gitignore"), []byte(backupsIgnore)); err != nil && !errors.Is(err, fs.ErrExist) {
		return err
	}
	dir := filepath.Join("backups", now.Format(snapshotFolder))
	if err := os.Mkdir(dir, 0700); err != nil {
		return err
	}
	if abs, err := filepath.Abs(dir); err == nil {
		dir = abs
	}
	u.snapshot = dir
	u.toolLog = dir + ".log"
	fmt.Fprintf(u.out, "Taking a snapshot into %s...\n", dir)
	c := u.config
	var parts []string

	// The storage is read through the stack (readThroughStack).
	read, err := u.readThroughStack(dir)
	if err != nil {
		return err
	}
	parts = append(parts, read...)
	if c.hostState != "" {
		if err := u.readFolder(dir, hostPart, c.hostState, "the host's state"); err != nil {
			return err
		}
		parts = append(parts, hostPart)
	}
	if c.cyfrs != "" {
		if err := u.readFolder(dir, cyfrsPart, c.cyfrs, "the CYFRs' folder"); err != nil {
			return err
		}
		parts = append(parts, cyfrsPart)
	}
	if c.kept != nil {
		if err := u.readHomes(dir); err != nil {
			return keptRefused{err}
		}
		parts = append(parts, "homes")
	}
	if c.storage != "local" {
		fmt.Fprintln(u.out, s3OutsideSnapshot)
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

	// A hosting machine's CYFRs each keep their keyring in their own
	// secrets folder, which the storage, or the cyfrs part, holds.
	if !c.enterprise {
		if err := writeNewFile(filepath.Join(dir, "keyring"), []byte(c.keyring)); err != nil {
			return err
		}
		parts = append(parts, "keyring")
	}
	if err := copyFile(".env", filepath.Join(dir, ".env")); err != nil {
		return err
	}
	parts = append(parts, ".env")
	// The compose file as the command read it, so a restore puts the
	// release's image lines back with the rest.
	if err := writeNewFile(filepath.Join(dir, "compose"), u.compose.original); err != nil {
		return err
	}
	parts = append(parts, "compose")

	_, _, contents, err := contentsOf(dir)
	if err != nil {
		return err
	}
	// Written only after every part is.
	return writeRecord(dir, snapshotManifest{
		Version:        release,
		TakenAt:        now.Format(time.RFC3339),
		Parts:          parts,
		StorageAdapter: c.storage,
		Scaffold:       managed,
		TakenBy:        u.command,
		Installation:   c.installation,
		Contents:       contents,
		Complete:       true,
	})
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
		info, err := root.Lstat(name)
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() {
			return fmt.Errorf("%s is not a regular file", name)
		}
		target := filepath.Join(dst, name)
		if err := os.MkdirAll(filepath.Dir(target), 0700); err != nil {
			return err
		}
		in, err := root.Open(name)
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
		"--filter", "label=com.docker.compose.project="+access.ProjectName("."),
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
