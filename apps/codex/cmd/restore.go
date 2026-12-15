// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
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
)

var restoreNoStart bool

func init() {
	rootCmd.AddCommand(restoreCmd)
	restoreCmd.Flags().BoolVar(&restoreNoStart, "no-start", false, "Put the snapshot back and declare the restore, leaving the stack stopped")
}

var restoreCmd = &cobra.Command{
	Use:         "restore <snapshot>",
	Annotations: map[string]string{dockerAnnotation: "yes", folderAnnotation: folderNeeded, pathArgsAnnotation: "yes"},
	Short:       "Put a snapshot from backups/ back with the stack stopped, and declare the restore",
	Long: `Put back a snapshot 'cyfr update' or 'cyfr backup' took (backups/<timestamp>/ in CYFR's folder) and declare the restore, so the next start signs everyone out and turns off the API keys and webhooks the snapshot holds until a person re-enables them, but leaves each program's own sign-in, which comes back live with the folders programs keep.

It replaces everything this CYFR holds now: work made since the snapshot is gone, so run 'cyfr backup' first to keep it. At a terminal, cyfr restore says so and asks you to type the name of CYFR's folder before it stops anything; anything else typed changes nothing. A script, with no terminal, is asked nothing.

1. Read the snapshot: snapshot.json must be there and say complete, its parts must be exactly what the directory holds, a relay region it holds must be one the link runs on, and its .env must be one cyfr can start CYFR from (no COMPOSE_* setting, and access settings that agree); an incomplete snapshot, a layout cyfr restore cannot invert or a .env cyfr refuses refuses before anything stops. So does a folder of CYFR's or of its scaffold this account cannot write, and a scaffold file whose path leads outside CYFR's folder.
2. Take the stack's lock, finishing a change an interrupted command left; cancel a tailnet join that waits for approval; then stop this host's stack, timing each service.
3. Bar CYFR from starting: set CYFR_RESTORE_INCOMPLETE=<snapshot> in .env, synced, and remove the stopped cyfr container, so every start of the cyfr service until the restore is declared is a new container that reads the setting and refuses (the image's entrypoint), and 'cyfr up' and 'cyfr update' refuse it too.
4. Put the snapshot's .env (with the setting) back and its docker-compose.yml beside the project's, and read the configuration they give cyfr: the setting must reach the cyfr service, the database, the storage root and every bind mounted under it must be where the snapshot can be put back, the keyring must be the snapshot's (on a hosting machine, CYFR_ENTERPRISE=on, there is no one database or keyring: each CYFR's lie in its own folder under the storage root), and the snapshot must hold the folders programs keep exactly where its Locus service mounts them: a snapshot taken before a snapshot held them is refused here, since putting it back would leave every program's folder and its sign-in as they are now. Only then does the snapshot's docker-compose.yml replace the project's, the seccomp profiles the snapshot holds with it, since its services name them, so the compose file in place delivers the setting at every step and each one-off container it runs has its profile. A refusal here puts those files back as they were, which lifts the bar.
5. Read the database's live slots offline, in the snapshot's image (on a hosting machine, every CYFR's): a live server on any host refuses, naming the CYFR whose file it holds, whatever its release, since it could write the database being put back.
6. Put the scaffold files back as they stood before the update (the seccomp profiles among them), then the storage root, each bind mounted under it at its own source (on S3 storage, the host's state in data/host and a hosting machine's CYFRs in data/cyfrs, which the storage root holds otherwise; a hosting machine's CYFRs, each its database with its -wal and -shm, its storage and its secrets, come back with the storage root), then the folders programs keep and every person's /work (the homes volume emptied, then written back whole, its owners, modes and links as they were), then the database (the SQLite file; a hosting machine has none of its own), then the relay region the link ran on, when the snapshot holds one, in place of this machine's, so every link an installation saved stays good. The storage root, the folders programs keep and the SQLite file are written through the stack, as the snapshot read them: one-off containers of the snapshot's image (pulled first when this machine has none), the binds they replace writable and every other mount of the cyfr service read only, with no network, from what cyfr streams them of the snapshot; the declaration's run hands them to the image's user, as every start does. The relay region is written by a one-off container of the snapshot's link service, as that service's user, in the volume it alone mounts. cyfr itself runs as you, so the restore needs no sudo where the server's container owns ./data.
7. Declare the restore in every CYFR the machine holds: bin/cyfr eval 'Cyfr.Release.mark_restore()' in the snapshot's image, which prints a line for each CYFR it declared the restore in and then their count, then take CYFR_RESTORE_INCOMPLETE out of .env. A restore that is not declared in every CYFR never starts, and run again it puts every part back and declares every one again.
8. Forget the record of the machine's last tailnet join, since the snapshot's .env names its own tailnet machine, then start the stack as every cyfr start runs, waiting for cyfr's health, unless --no-start.

A snapshot's .env is the machine's it was taken on: the restored .env takes this machine's devices at each of CYFR_LOCUS_KVM and CYFR_LOCUS_TUN the snapshot's assigns, /dev/kvm and /dev/net/tun only where the .env before the restore named both and this machine still has both, both empty otherwise. A restore never first runs each person's programs in a computer of their own: before anything stops it says that 'cyfr update' turns that on, where this machine could, and that a program whose folder was made in a person's own computer does not start, where this machine no longer has the devices.

A restored .env names the AppArmor profile of the snapshot's release, which an update since may have taken off the machine; where this machine enforces AppArmor and has not loaded it, the restore says so before it starts the stack, with the command that loads it through that release's own cyfr ('cyfr apparmor-profile | sudo sh -c ...' run by the cyfr of the restored release, which the install script installs with CYFR_VERSION=<release>).

Exit status 3: the restore is declared and CYFR started, but on this machine only, because the tailnet machine is not ready to serve it (not the one the snapshot's .env names, not joined, or HTTPS off); the message says what to do. A failure leaves the stack stopped and says what to do; from step 3 until the declaration, a crash leaves it barred, and 'cyfr restore <snapshot>' run again puts every part back from the start. An object store (S3) is outside the snapshot: objects written since it was taken stay, and objects deleted since come back only from the bucket's own versioning.`,
	GroupID: "server",
	Example: "  cyfr restore ~/cyfr/backups/20261016T120000Z",
	Args:    cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		return runRestore(cmd.Context(), args[0], !restoreNoStart, cmd.OutOrStdout(), cmd.ErrOrStderr())
	},
}

const (
	// restoreDeclared begins each CYFR's line markRestoreExpr prints,
	// `<CYFR id>:<restore id>` after it, and restoreCount the last, the
	// number of those lines after it (readDeclaration).
	restoreDeclared = "CYFR_RESTORE_ID="
	restoreCount    = "CYFR_RESTORE_DECLARED="

	// markRestoreExpr declares the restore in every CYFR the restored
	// machine holds (Cyfr.Release.mark_restore/0), printing its lines.
	markRestoreExpr = `Cyfr.Release.mark_restore()`

	// restoreBarrier is the .env setting that bars the cell from starting
	// while a restore has not been declared, its value the snapshot being
	// put back. The cyfr service reads .env (env_file) on every start, and
	// docker-entrypoint.sh refuses to run while it is set, so it reaches
	// every start of a new container of any configuration; 'cyfr up' and
	// 'cyfr update' refuse it too. The restore's own offline runs set it
	// empty for their one-off container, which the server's settings
	// roster admits as a name the CLI and the entrypoint own. The name,
	// the entrypoint's exit and the declaration's wire are spelled once, in
	// tests/fixtures/restore_barrier.json, which restore_test.go holds
	// these constants to.
	restoreBarrier = "CYFR_RESTORE_INCOMPLETE"
)

// snapshotParts are the parts a snapshot may hold, in the order update
// writes them. None holds the tailnet's state volume (tailscale_state) or
// the access engine's .cyfr/: a node's keys stay out of every backup, and a
// restored home's node is validated against its .env before Serve opens.
// The link's relay region is held (linkRegionPart): it is part of the link
// every installation saved, as the tunnel key in .env is.
var snapshotParts = []string{"database", "database-wal", "storage", hostPart, cyfrsPart, "homes", linkRegionPart, "scaffold", "keyring", ".env", "compose"}

// restoredSignIns is the declared restore's one exception, said once: a
// program's own sign-in is no credential CYFR holds, so the restore cannot
// suspend it, and it comes back live with the folder that holds it.
const restoredSignIns = "Every program's sign-in in the folders programs keep is back as the snapshot held it, and works: one signed out since the snapshot is signed in again. Where a copy of the snapshot may be known, sign each program out at its provider and reset its folder (Reset folder on the program), then sign it in again."

// sayNext says, as a declared restore ends, what its people do next: their
// pages list what there is to do, where there is any
// (PrismWeb.SystemLayer.RestoreChecklist).
func (r *restorer) sayNext() {
	if len(r.declared) > 0 {
		fmt.Fprintln(r.out, "Once CYFR runs, everyone signs in again. Where the snapshot held API keys, webhooks or saved credentials of theirs, their pages say which to re-enable and which to enter again.")
	}
}

// restoreIDPattern is each id of a declaration's line, the CYFR's and the
// restore's.
var restoreIDPattern = regexp.MustCompile(`^[A-Za-z0-9_-]+$`)

var (
	sqliteMagic           = []byte("SQLite format 3\x00")
	errRestoreInterrupted = errors.New("cyfr restore was interrupted before anything stopped; nothing was changed")
)

// snapshotFiles is a snapshot directory read and checked.
type snapshotFiles struct {
	dir      string
	manifest snapshotManifest
	parts    map[string]bool
	// keyring are the keyring file's settings, read as .env is read; nil
	// for an enterprise one.
	keyring map[string]string
	// enterprise is a hosting machine's snapshot: its .env sets
	// release.EnterpriseVar on (release.Enterprise), the one truth of it.
	// It holds no database and no keyring, each CYFR's lying in its own
	// folder under the storage root, and on S3 storage the part cyfrsPart.
	enterprise bool
	// region is the relay region the snapshot's link-region holds, 0 for
	// a snapshot without the part.
	region int
}

func (s *snapshotFiles) path(part string) string { return filepath.Join(s.dir, part) }

// readSnapshot reads the snapshot at dir and refuses one it cannot put
// back: no snapshot.json or one not complete, a part listed twice, unknown
// or missing, an entry no part names, a database that is not a SQLite
// file, storage/ or host/ against the storage adapter, scaffold files
// snapshot.json does not list as managed ones, a keyring file with no
// key, a hosting machine's snapshot (its .env sets release.EnterpriseVar
// on) that holds a database or a keyring of its own, or on S3 storage no
// cyfrs part, an ordinary one that holds a cyfrs part, a link-region the link service would not start on (link.ReadRegion)
// or one beside a compose file that declares no link service, or a .env
// the engine refuses (access.CheckEnvFile). A snapshot
// without the scaffold part, which no released cyfr took, is refused as
// one it cannot put back whole.
func readSnapshot(dir string) (*snapshotFiles, error) {
	refuse := func(format string, args ...any) error {
		return fmt.Errorf("%s cannot be restored: %s; nothing was changed", dir, fmt.Sprintf(format, args...))
	}
	data, err := os.ReadFile(filepath.Join(dir, "snapshot.json"))
	if errors.Is(err, fs.ErrNotExist) {
		return nil, refuse("it has no snapshot.json, so it is an incomplete snapshot (update writes snapshot.json last)")
	}
	if err != nil {
		return nil, refuse("snapshot.json does not read (%v)", err)
	}
	s := &snapshotFiles{dir: dir, parts: map[string]bool{}}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&s.manifest); err != nil {
		return nil, refuse("snapshot.json is not a snapshot's (%v)", err)
	}
	m := s.manifest
	switch {
	case !m.Complete:
		return nil, refuse("snapshot.json does not say complete")
	case m.Version == "":
		return nil, refuse("snapshot.json names no release")
	case m.StorageAdapter != "local" && m.StorageAdapter != "s3":
		return nil, refuse("snapshot.json's storage adapter %q is neither local nor s3", m.StorageAdapter)
	}
	if _, err := time.Parse(time.RFC3339, m.TakenAt); err != nil {
		return nil, refuse("snapshot.json's taken_at %q is no time", m.TakenAt)
	}
	for _, part := range m.Parts {
		if !slices.Contains(snapshotParts, part) {
			return nil, refuse("snapshot.json lists %q, which is no part cyfr restore knows", part)
		}
		if s.parts[part] {
			return nil, refuse("snapshot.json lists %q twice", part)
		}
		s.parts[part] = true
	}
	if !s.parts[".env"] {
		return nil, refuse("snapshot.json does not list the part .env")
	}
	if info, err := os.Lstat(s.path(".env")); err != nil || !info.Mode().IsRegular() {
		return nil, refuse("its .env is not a regular file")
	}
	// Whether it is a hosting machine's is its .env's to say, which is
	// refused here as below where it does not read.
	values, err := access.ReadEnvValues(s.path(".env"))
	if err != nil {
		return nil, snapshotEnvRefused(dir, err)
	}
	if s.enterprise, err = release.Enterprise(values); err != nil {
		return nil, refuse("%v", err)
	}
	required, absent := []string{"database", "scaffold", "keyring", "compose"}, []string{cyfrsPart}
	if s.enterprise {
		required, absent = []string{"scaffold", "compose"}, []string{"database", "database-wal", "keyring"}
	}
	for _, part := range absent {
		if s.parts[part] && s.enterprise {
			return nil, refuse("it is a hosting machine's (its .env sets %s=on), whose CYFRs each keep their own database and keyring under the storage root, but snapshot.json lists %s", release.EnterpriseVar, part)
		}
		if s.parts[part] {
			return nil, refuse("it is no hosting machine's (its .env does not set %s=on), but snapshot.json lists %s", release.EnterpriseVar, part)
		}
	}
	for _, part := range required {
		if !s.parts[part] {
			return nil, refuse("snapshot.json does not list the part %s", part)
		}
	}
	byAdapter := []struct{ part, adapter string }{{"storage", "local"}, {hostPart, "s3"}}
	if s.enterprise {
		byAdapter = append(byAdapter, struct{ part, adapter string }{cyfrsPart, "s3"})
	}
	for _, p := range byAdapter {
		if s.parts[p.part] != (m.StorageAdapter == p.adapter) {
			return nil, refuse("its storage adapter is %s, but snapshot.json lists %s %v", m.StorageAdapter, p.part, s.parts[p.part])
		}
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil, refuse("the directory does not read (%v)", err)
	}
	for _, entry := range entries {
		if name := entry.Name(); name != "snapshot.json" && !s.parts[name] {
			return nil, refuse("it holds %s, which snapshot.json does not list", name)
		}
	}
	for part := range s.parts {
		info, err := os.Lstat(s.path(part))
		dir := part == "storage" || part == hostPart || part == cyfrsPart || part == "scaffold"
		switch {
		case err != nil:
			return nil, refuse("snapshot.json lists %s, which is not there", part)
		case dir && !info.IsDir():
			return nil, refuse("%s is not a directory", part)
		case !dir && !info.Mode().IsRegular():
			return nil, refuse("%s is not a regular file", part)
		}
	}
	if err := checkScaffoldPart(s); err != nil {
		return nil, refuse("%v", err)
	}
	if !s.enterprise {
		if err := readDatabaseAndKeyring(s); err != nil {
			return nil, refuse("%v", err)
		}
	}
	if s.parts[linkRegionPart] {
		// The link service's own reader: what it refuses, the restored
		// link service would not start on.
		region, err := link.ReadRegion(s.path(linkRegionPart))
		if err != nil {
			return nil, refuse("its %s does not hold a relay region's number, so the link could not run on it", linkRegionPart)
		}
		s.region = int(region)
		compose, err := os.ReadFile(s.path("compose"))
		if err != nil {
			return nil, refuse("its compose file does not read (%v)", err)
		}
		if !declaredServices(compose)[linkService] {
			return nil, refuse("it holds the link's relay region (%s), but its compose file declares no %s service to put it back for", linkRegionPart, linkService)
		}
	}
	// The snapshot's .env becomes the project's, so it is refused before
	// anything stops as the engine refuses a home's .env before anything
	// starts: a COMPOSE_* setting in any form, then a head that does not
	// boot.
	if err := access.CheckEnvFile(s.path(".env")); err != nil {
		return nil, snapshotEnvRefused(dir, err)
	}
	return s, nil
}

// snapshotEnvRefused is the refusal of the snapshot at dir whose .env the
// engine refuses (err).
func snapshotEnvRefused(dir string, err error) error {
	var r *access.Refusal
	if !errors.As(err, &r) {
		return fmt.Errorf("%s cannot be restored: its .env does not read (%v); nothing was changed", dir, err)
	}
	return fmt.Errorf("%s cannot be restored, and nothing was changed: its .env would become this CYFR's, and %w", dir, refusalError{r})
}

// readDatabaseAndKeyring checks an ordinary snapshot's database part is a
// SQLite file and reads its keyring part into s.keyring, refusing one that
// holds no key.
func readDatabaseAndKeyring(s *snapshotFiles) error {
	head := make([]byte, len(sqliteMagic))
	f, err := os.Open(s.path("database"))
	if err != nil {
		return fmt.Errorf("the database does not read (%v)", err)
	}
	n, _ := io.ReadFull(f, head)
	f.Close()
	if !bytes.HasPrefix(head[:n], sqliteMagic) {
		return errors.New("the database is not a SQLite file")
	}
	if s.keyring, err = access.ReadEnvValues(s.path("keyring")); err != nil {
		// The engine's sentence names .env; the keyring's line is said here.
		if r := (*access.Refusal)(nil); errors.As(err, &r) && r.Code == "compose_env_refused" && r.Payload["line"] != "" {
			return fmt.Errorf("line %s of its keyring does not read as Docker Compose reads it", r.Payload["line"])
		}
		return fmt.Errorf("the keyring does not read (%v)", err)
	}
	if strings.TrimSpace(s.keyring[keyringVar]) == "" {
		return fmt.Errorf("its keyring file holds no %s, the one key to its data. This release cannot restore it: restore a snapshot whose keyring file holds the CYFR's %s", keyringVar, keyringVar)
	}
	return nil
}

// checkScaffoldPart checks snapshot.json's scaffold list against the
// scaffold owner's policy and the scaffold/ directory: each name a local,
// clean path that scaffold.IsManaged admits, listed once, and every file
// under scaffold/ a regular file the list names.
func checkScaffoldPart(s *snapshotFiles) error {
	listed := map[string]bool{}
	for _, name := range s.manifest.Scaffold {
		switch {
		case !filepath.IsLocal(name) || filepath.Clean(name) != name:
			return fmt.Errorf("snapshot.json lists the scaffold file %q, which is no path in the project", name)
		case !scaffold.IsManaged(name):
			return fmt.Errorf("snapshot.json lists the scaffold file %s, which cyfr update does not manage", name)
		case listed[name]:
			return fmt.Errorf("snapshot.json lists the scaffold file %s twice", name)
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
		if !entry.Type().IsRegular() || !listed[rel] {
			return fmt.Errorf("scaffold/ holds %s, which snapshot.json does not list as a scaffold file", rel)
		}
		return nil
	})
}

// putScaffoldBack puts each of the scaffold files names back as the
// snapshot at dir holds it, as it stood before the update: the snapshot's
// bytes where scaffold/ holds the file, and no file where the update
// created it, each through the scaffold's own writer, an os.Root of the
// project, as cyfr update writes them.
func putScaffoldBack(dir string, names []string) error {
	for _, name := range names {
		data, err := os.ReadFile(filepath.Join(dir, "scaffold", name))
		if errors.Is(err, fs.ErrNotExist) {
			if err := removeProjectFile(name); err != nil {
				return fmt.Errorf("remove %s: %w", name, err)
			}
			continue
		}
		if err != nil {
			return err
		}
		if err := putProjectFile(name, data, 0644); err != nil {
			return fmt.Errorf("put %s back: %w", name, err)
		}
	}
	return nil
}

// putProjectFile writes data over the project's file name, mode, its
// directory made first, through the scaffold's writer (an os.Root of the
// project).
func putProjectFile(name string, data []byte, mode os.FileMode) error {
	if err := scaffold.MakeDir(filepath.Dir(name)); err != nil {
		return err
	}
	return scaffold.ReplaceFile(name, data, mode)
}

// removeProjectFile removes the project's file name through an os.Root of
// the project, as scaffold.ReplaceFile writes one, so no link carries the
// removal outside; one that is not there is no failure.
func removeProjectFile(name string) error {
	root, err := os.OpenRoot(".")
	if err != nil {
		return err
	}
	defer root.Close()
	if err := root.Remove(name); err != nil && !os.IsNotExist(err) {
		return err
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
			err = errors.New("not a directory")
		}
	}
	if err != nil {
		return fmt.Errorf("%s is no snapshot directory (%v).\nUsage: cyfr restore <snapshot>, a directory under backups/ in CYFR's folder that 'cyfr update' or 'cyfr backup' took, named by its full path", snapshot, err)
	}
	snap, err := readSnapshot(dir)
	if err != nil {
		return err
	}
	if err := refuseUnwritableProject(snap); err != nil {
		return err
	}
	if _, err := exec.LookPath("docker"); err != nil {
		return errors.New("cyfr restore needs docker on PATH to stop and start the stack; nothing was changed")
	}
	if err := confirmRestore(ctx, snap, errOut); err != nil {
		return err
	}
	// The lock an up, an update and an access change hold too, held from
	// before the first docker call to the restore's end; a change recovery
	// could not finish leaves the stack in no known state, and the restore
	// does nothing.
	e, unlock, receipts, err := openLocked(ctx, "restore", out)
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
	r := &restorer{updater: updater{ctx: ctx, command: "restore", out: out, errOut: errOut, engine: e, head: head}, snap: snap, start: start}
	// Beside the snapshot, not in it: a restore run again reads the
	// snapshot's folder, which holds only its parts. Its name does not
	// hold the snapshot's path, which .env's bar names and the redactor
	// so blanks.
	if abs, err := filepath.Abs(snap.dir); err == nil {
		r.toolLog = filepath.Join(filepath.Dir(abs), "restore-"+filepath.Base(abs)+".log")
	}
	return r.run()
}

// confirmRestore asks a person at a terminal (destroyTerminal, the rule of
// every call that destroys) for the name of CYFR's folder before snap
// replaces what that folder holds, as destroyAsk asks for the name of what
// goes: anything else typed, or the end of the input, changes nothing.
// Every restore at a terminal asks, one that goes on with a restore cut off
// half way included: no sign in the folder answers for a person. What needs
// no person is refused first, the lock taken only to see that it is free.
// The answer is one line read by ask, never by stdinLines, whose reader goes
// on and would take from sudo the password it asks for before the start.
func confirmRestore(ctx context.Context, snap *snapshotFiles, out io.Writer) error {
	if !destroyTerminal() {
		return nil
	}
	e, err := openEngine(".")
	if err != nil {
		return engineFailure(err)
	}
	unlock, err := e.Lock("restore")
	if err != nil {
		return engineFailure(err)
	}
	unlock()
	if _, err := e.Head(); err != nil {
		return engineFailure(err)
	}
	if _, err := e.Runs(ctx); err != nil {
		if ctx.Err() != nil {
			return interruption{errRestoreInterrupted}
		}
		return fmt.Errorf("cyfr restore could not ask Docker what runs (%v); nothing was changed", engineFailure(err))
	}
	folder, err := os.Getwd()
	if err != nil {
		return fmt.Errorf("cyfr restore cannot tell CYFR's folder (%v); nothing was changed", err)
	}
	name := filepath.Base(folder)
	barredBy, barred := restoreBarred(".env")
	if barred && sameFolder(barredBy, snap.dir) {
		fmt.Fprintln(out, "A restore of this snapshot was cut off half way. This one goes on with it: it puts every part back from the start.")
	}
	// readSnapshot read both.
	taken, _ := time.Parse(time.RFC3339, snap.manifest.TakenAt)
	fmt.Fprintf(out, "This puts back the snapshot of release %s taken at %s (%s).\n", snap.manifest.Version, localTime(taken), snap.dir)
	values, _ := access.ReadEnvValues(".env")
	holder := "this CYFR"
	if hosting, _ := release.Enterprise(values); hosting {
		holder = "each CYFR on this machine"
	}
	gone := "work made since that snapshot is gone"
	if snap.manifest.StorageAdapter == "s3" || strings.EqualFold(strings.TrimSpace(values["CYFR_STORAGE"]), "s3") {
		holder, gone = holder+" holds now but the files in the S3 bucket, which stay", "other "+gone
	} else {
		holder += " holds now"
	}
	fmt.Fprintf(out, "It replaces everything %s: %s.\n", holder, gone)
	// cyfr backup refuses while any restore is undeclared.
	if !barred {
		fmt.Fprintln(out, "To keep what it holds now, stop here and run cyfr backup first.")
	}
	typed, err := ask(ctx, bufio.NewReader(askInput), out, "  Type "+name+", the name of CYFR's folder, to go on", "")
	if err != nil {
		return interruption{errRestoreInterrupted}
	}
	if typed != name {
		return fmt.Errorf("Nothing was changed: %q is not %s.", typed, name)
	}
	return nil
}

// restorer carries one restore's state from step to step.
type restorer struct {
	updater
	snap  *snapshotFiles
	start bool
	// held are the bytes of each of restoreFiles before the restore put the
	// snapshot's back, nil for a file that was absent, and heldMode the
	// permissions of each that was there.
	held     map[string][]byte
	heldMode map[string]os.FileMode
	// sqliteLive reports whether the restored configuration's SQLite file
	// exists, so a server may hold its lease; a hosting machine's CYFRs'
	// are always read.
	sqliteLive bool
	// declared are the CYFRs the declaration declared the restore in,
	// each with its restore id, in the order it marked them.
	declared []declaredRestore
	// mounted are the cyfr service's mounts as the restored compose file
	// declares them, before they are resolved (readRestoredConfig).
	mounted []composeMount
	// write is what the put-back writes through the stack (planWrite).
	write *restoreWrite
	// barredBy is the snapshot the bar in .env named when this restore
	// began, empty for none: a restore of it cut short left the bar, and
	// may have left the SQLite file it wrote in place half written.
	barredBy string
	// made are the sources of binds, and their mount points, this restore
	// made as the person (makeSources), removed again on a refusal.
	made []string
	// devices are the device settings the restored .env takes in place of
	// the snapshot's, for each the snapshot's .env assigns (restoreDevices).
	devices map[string]string
}

// restoreFiles are the configuration files the restore replaces with the
// snapshot's, held to be put back on a refusal: docker-compose.yml, .env,
// and the seccomp profiles the compose file's services name, which go into
// place with it (publishCompose), since compose refuses to run a container
// of a service whose profile is not there.
var restoreFiles = append([]string{"docker-compose.yml", ".env"}, scaffold.SeccompProfiles...)

func (r *restorer) run() error {
	m := r.snap.manifest
	fmt.Fprintf(r.out, "Restoring the snapshot of release %s taken at %s (%s).\n", m.Version, m.TakenAt, r.snap.dir)
	if err := r.restoreDevices(); err != nil {
		return err
	}
	if m.StorageAdapter == "s3" {
		fmt.Fprintln(r.out, s3OutsideSnapshot+" Objects written since the snapshot stay in the bucket.")
	}
	ctx, cancel := context.WithTimeout(r.ctx, composeRunTimeout)
	err := r.listRunning(ctx)
	cancel()
	if r.ctx.Err() != nil {
		return errRestoreInterrupted
	}
	if err != nil {
		return err
	}
	if err := r.removeLeftWrites(); err != nil {
		return err
	}
	// A join waiting for approval would enrol the machine under the
	// configuration the restore replaces, so it is cancelled first.
	if err := r.engine.CancelWaitingJoin(r.ctx); err != nil {
		return fmt.Errorf("cyfr restore could not cancel the tailnet join waiting for approval (%v); nothing was changed", engineFailure(err))
	}

	// From the stop on every child runs detached from ctx, and an
	// interrupt ends the restore at the next step.
	if err := r.stop(); err != nil {
		return fmt.Errorf("%v.\nThe stack may be partly stopped and nothing was restored; stop it with 'cyfr down' and run 'cyfr restore %s' again", err, r.snap.dir)
	}
	if r.ctx.Err() != nil {
		return errors.New("cyfr restore was interrupted during the stop; the stack is left stopped and nothing was restored. Start it again with 'cyfr up'")
	}
	// What the put-back writes through the stack is read last, after the
	// live read, whose offline run may touch the database's files, and
	// nothing after it until the put-back runs a container.
	steps := []func() error{r.holdConfigFiles, r.freeNetworks, r.raiseBarrier, r.putConfigFiles, r.readRestoredConfig, r.publishCompose, r.placeRestoredDatabase, r.checkLayout, r.refuseLiveMembers, r.planWrite}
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
	// the cell is never left half-restored by an interrupt.
	if err := r.putParts(); err != nil {
		return fmt.Errorf("Putting the snapshot back failed: %v.\nThe stack is left stopped and is not declared restored, so it stays barred from starting (%s in .env); docker-compose.yml, .env and the seccomp profiles are the snapshot's. Fix the cause and run 'cyfr restore %s' again, which puts every part back from the start", r.redactor().Text(err.Error()), restoreBarrier, r.snap.dir)
	}
	if err := r.declare(); err != nil {
		return fmt.Errorf("Every part of the snapshot is back, but the restore could not be declared: %v.\nThe stack is left stopped and barred from starting undeclared (%s in .env). Fix the cause and run 'cyfr restore %s' again, or declare it by hand with:\n  docker compose run --rm --no-deps -T -e %s= cyfr bin/cyfr eval '%s'\nthen take the %s line out of .env", r.redactor().Text(err.Error()), restoreBarrier, r.snap.dir, restoreBarrier, markRestoreExpr, restoreBarrier)
	}
	if err := r.lowerBarrier(); err != nil {
		return fmt.Errorf("The restore %s is declared, but %s could not be taken out of .env (%v); take that line out of .env and start the stack with 'cyfr up'", r.declaredWords(), restoreBarrier, err)
	}
	if len(r.declared) == 0 {
		fmt.Fprintf(r.out, "Declared restore %s: this machine holds none.\n", r.declaredWords())
	} else {
		fmt.Fprintf(r.out, "Declared restore %s; the first start of each signs everyone out and turns off the API keys and webhooks the snapshot holds.\n", r.declaredWords())
	}
	if r.config.kept != nil {
		fmt.Fprintln(r.out, restoredSignIns)
	}
	// The record of the machine's last tailnet join is this home's before
	// the restore: the snapshot's .env names its own node, which the start
	// validates against the machine before Serve opens.
	if err := r.engine.ForgetJoin(); err != nil {
		fmt.Fprintf(r.errOut, "Warning: the record of this machine's last tailnet join could not be removed (%v); `cyfr access browser tailnet` may offer it again.\n", engineFailure(err))
	}
	if !r.start {
		r.sayNext()
		fmt.Fprintln(r.out, "The stack is left stopped (--no-start); start it with 'cyfr up'.")
		r.sayUnselected()
		return nil
	}
	if r.ctx.Err() != nil {
		return errors.New("cyfr restore was interrupted; every part is back and the restore is declared, and the stack is left stopped. Start it with 'cyfr up'")
	}
	if err := ensureAppArmor(r.ctx, r.out, "cyfr up"); err != nil {
		return fmt.Errorf("%s\nEvery part is back and the restore %s is declared, and the stack is left stopped", strings.TrimSuffix(err.Error(), "."), r.declaredWords())
	}
	restoredAppArmor(r.out, m.Version)
	fmt.Fprintf(r.out, "Starting release %s...\n", m.Version)
	err = r.updater.start("restore")
	if local := (startedLocally{}); errors.As(err, &local) {
		fmt.Fprintf(r.out, "\nRestored the snapshot of release %s taken at %s; restore %s. It runs on this machine alone.\n", m.Version, m.TakenAt, r.declaredWords())
		r.sayNext()
		r.sayUnselected()
		return err
	}
	if err != nil {
		ctx, cancel := r.detached(stopTimeout)
		defer cancel()
		message := fmt.Sprintf("The restored stack did not start (%v); it is left stopped", err)
		if stopErr := r.stopFailedStart(ctx); stopErr != nil {
			message = fmt.Sprintf("The restored stack did not start (%v), and %v; stop it with 'cyfr down'", err, stopErr)
		}
		return fmt.Errorf("%s.\nThe restore %s is declared and the next start takes it; read its log with 'docker compose logs cyfr', fix the cause and run 'cyfr up'", message, r.declaredWords())
	}
	fmt.Fprintf(r.out, "\nRestored the snapshot of release %s taken at %s; restore %s.\n", m.Version, m.TakenAt, r.declaredWords())
	r.sayNext()
	r.sayUnselected()
	return nil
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
	names, err := r.dockerOutput(ctx, "ps", "-a", "--filter", "label="+restoreWriteLabel+"="+access.ProjectName("."), "--format", "{{.Names}}")
	if err != nil {
		return fmt.Errorf("cyfr restore could not look for a container an earlier restore's write left (%v); nothing was changed", err)
	}
	for _, name := range strings.Fields(names) {
		if !leftWrite.MatchString(name) {
			continue
		}
		if err := r.docker(ctx, nil, nil, "rm", "--force", name); err != nil {
			return fmt.Errorf("cyfr restore could not remove %s, the container an earlier restore's write left (%v); nothing was changed", name, err)
		}
		fmt.Fprintf(r.out, "Removed %s, the container an earlier restore's write left.\n", name)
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

// refuseStopped puts docker-compose.yml, .env and the seccomp profiles back
// as they were and refuses with reason, the stack left stopped.
func (r *restorer) refuseStopped(reason error) error {
	for i := len(r.made) - 1; i >= 0; i-- {
		// Each is empty, made by this restore since the stop: a directory
		// something was put in since stays.
		os.Remove(r.made[i])
	}
	message := fmt.Sprintf("%v.\nThe stack is left stopped and nothing of the snapshot was put back", r.redactor().Text(reason.Error()))
	if err := r.putBackHeld(); err != nil {
		return fmt.Errorf("%s; docker-compose.yml, .env and the seccomp profiles could not be put back as they were (%v), so they may be the snapshot's, and the stack stays barred from starting until 'cyfr restore %s' runs again", message, err, r.snap.dir)
	}
	return fmt.Errorf("%s; docker-compose.yml, .env and the seccomp profiles are as they were. Start the stack again with 'cyfr up'", message)
}

// holdConfigFiles reads the project's docker-compose.yml, .env and seccomp
// profiles, for a refusal to put back.
func (r *restorer) holdConfigFiles() error {
	r.barredBy, _ = restoreBarred(".env")
	r.held, r.heldMode = map[string][]byte{}, map[string]os.FileMode{}
	for _, f := range restoreFiles {
		data, err := os.ReadFile(f)
		var info os.FileInfo
		if err == nil {
			info, err = os.Stat(f)
		}
		switch {
		case errors.Is(err, fs.ErrNotExist):
			r.held[f] = nil
		case err != nil:
			return fmt.Errorf("%s does not read (%v)", f, err)
		default:
			r.held[f], r.heldMode[f] = data, info.Mode().Perm()
		}
	}
	return nil
}

// freeNetworks removes this project's containers of services the
// snapshot's compose file does not declare (removeContainers) and its
// networks that file does not use (removeNetworks) before anything runs
// under it, so a network of its may take the address range one of them
// holds, as an update that failed after its switch leaves the new
// release's.
func (r *restorer) freeNetworks() error {
	snapshot, err := os.ReadFile(r.snap.path("compose"))
	if err != nil {
		return err
	}
	if err := r.removeContainers(snapshot, "the snapshot's docker-compose.yml"); err != nil {
		return err
	}
	return r.removeNetworks(snapshot, "the snapshot's docker-compose.yml")
}

// withBarrier answers the dotenv text env with restoreBarrier set to the
// snapshot through the engine's editor (access.EditEnv): its one
// assignment, every other taken out, so no other line can set it empty,
// and every other line, a quoted value's included, kept byte for byte. A
// .env the editor cannot change so is refused, and nothing is written.
func withBarrier(env []byte, snapshot string) ([]byte, error) {
	out, err := access.EditEnv(env, map[string]string{restoreBarrier: snapshot}, nil)
	return out, engineFailure(err)
}

// writeDurable writes data over the file at name as writeFileAtomic does,
// then syncs the directory (access.SyncDir, which Windows needs no handle
// for), so the rename survives a crash.
func writeDurable(name string, data []byte, mode os.FileMode) error {
	if err := writeFileAtomic(name, data, mode); err != nil {
		return err
	}
	return access.SyncDir(filepath.Dir(name))
}

// raiseBarrier sets restoreBarrier in the project's .env, durably, before
// any part lands, then removes the stopped cyfr container: a stopped
// container starts again with the environment it was created with, so
// only a new one, created from .env as it now stands, is barred.
func (r *restorer) raiseBarrier() error {
	r.offlineEnv = []string{restoreBarrier + "="}
	barred, err := withBarrier(r.held[".env"], r.snap.dir)
	if err == nil {
		err = writeDurable(".env", barred, 0600)
	}
	if err != nil {
		return fmt.Errorf("cyfr restore could not bar CYFR from starting (%v)", err)
	}
	ctx, cancel := r.detached(composeRunTimeout)
	defer cancel()
	if err := r.composeDocker(ctx, "rm", "--force", "cyfr"); err != nil {
		return fmt.Errorf("docker compose rm cyfr failed (%v), so the stopped cyfr container could start without the bar", err)
	}
	return nil
}

// lowerBarrier puts the snapshot's .env back as the snapshot holds it,
// with this machine's devices (restoredEnv) and without restoreBarrier,
// once the restore is declared.
func (r *restorer) lowerBarrier() error {
	data, err := r.restoredEnv()
	if err != nil {
		return err
	}
	return writeDurable(".env", data, 0600)
}

// stagedCompose is where the restore writes the snapshot's compose file
// until the configuration it gives cyfr is read and carries the bar; only
// then is it renamed over docker-compose.yml (publishCompose), so the
// compose file in place delivers the bar at every step.
const stagedCompose = ".docker-compose.yml.restore"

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
// (restoreDevices), every other line as the snapshot holds it.
func (r *restorer) restoredEnv() ([]byte, error) {
	env, err := os.ReadFile(r.snap.path(".env"))
	if err != nil {
		return nil, err
	}
	if len(r.devices) == 0 {
		return env, nil
	}
	out, err := access.EditEnv(env, r.devices, nil)
	return out, engineFailure(err)
}

// putConfigFiles writes the snapshot's .env over the project's, with this
// machine's devices and the barrier, and the snapshot's compose file at
// stagedCompose: the configuration they give cyfr is the one the snapshot
// was taken under, whose mounts the storage part follows. .env is 0600;
// the compose file keeps docker-compose.yml's mode.
func (r *restorer) putConfigFiles() error {
	env, err := r.restoredEnv()
	if err != nil {
		return err
	}
	barred, err := withBarrier(env, r.snap.dir)
	if err != nil {
		return err
	}
	if err := writeDurable(".env", barred, 0600); err != nil {
		return err
	}
	// From here every compose call runs under the snapshot's head alone:
	// the stopped stack's own profiles are its compose file's.
	r.own, r.beside = nil, nil
	if r.head, err = r.engine.Head(); err != nil {
		return engineFailure(err)
	}
	compose, err := os.ReadFile(r.snap.path("compose"))
	if err != nil {
		return err
	}
	mode := os.FileMode(0600)
	if info, err := os.Stat("docker-compose.yml"); err == nil {
		mode = info.Mode().Perm()
	}
	return writeDurable(stagedCompose, compose, mode)
}

// publishCompose puts each seccomp profile the snapshot holds in place,
// then renames the staged compose file, whose configuration
// readRestoredConfig read with the bar reaching cyfr, over
// docker-compose.yml: the first container run under it (refuseLiveMembers'
// offline read) is of a service that names one. A profile the snapshot
// does not hold is one its compose file does not name, and putParts
// removes it with the other scaffold files the snapshot lacks.
func (r *restorer) publishCompose() error {
	for _, name := range scaffold.SeccompProfiles {
		if !slices.Contains(r.snap.manifest.Scaffold, name) {
			continue
		}
		data, err := os.ReadFile(filepath.Join(r.snap.dir, "scaffold", name))
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return err
		}
		if err := putProjectFile(name, data, 0644); err != nil {
			return fmt.Errorf("put %s in place: %w", name, err)
		}
	}
	// The profiles first: the compose file in place never names one that
	// is not there yet.
	if err := access.ReplaceFile(stagedCompose, "docker-compose.yml"); err != nil {
		return err
	}
	return access.SyncDir(".")
}

// stagedComposeArgs are the compose arguments that read the configuration
// the staged compose file gives once it is docker-compose.yml: the file set
// compose loads by default (access.DefaultFiles), the staged file in
// docker-compose.yml's place, under the complete selection every compose
// call of the engine makes (the project, the directory and the snapshot's
// head's profiles). The set is refused when compose's default is not
// docker-compose.yml and at most one override file, the set the staged
// file is published into.
func (r *restorer) stagedComposeArgs(args ...string) ([]string, error) {
	main, override, err := access.DefaultFiles(".")
	if err != nil {
		return nil, errors.New(strings.TrimPrefix(err.Error(), "access: "))
	}
	if main != "docker-compose.yml" {
		return nil, fmt.Errorf("the project's compose file is %s, so docker compose would not load the docker-compose.yml cyfr restore puts back; rename it docker-compose.yml", main)
	}
	files := []string{"compose", "-p", access.ProjectName("."), "-f", stagedCompose}
	if override != "" {
		files = append(files, "-f", override)
	}
	files = append(files, "--project-directory", ".")
	for _, profile := range r.head.Profiles {
		files = append(files, "--profile", profile)
	}
	return slices.Concat(files, args), nil
}

// putBackHeld writes the held configuration files back, each with the
// permissions it had.
func (r *restorer) putBackHeld() error {
	var errs []error
	for _, f := range restoreFiles {
		data, held := r.held[f]
		switch {
		case !held:
		case data == nil:
			if err := os.Remove(f); err != nil && !errors.Is(err, fs.ErrNotExist) {
				errs = append(errs, err)
			} else {
				errs = append(errs, access.SyncDir("."))
			}
		default:
			errs = append(errs, writeDurable(f, data, r.heldMode[f]))
		}
	}
	if err := os.Remove(stagedCompose); err != nil && !errors.Is(err, fs.ErrNotExist) {
		errs = append(errs, err)
	}
	if head, err := r.engine.Head(); err == nil {
		r.head = head
	}
	return errors.Join(errs...)
}

// readRestoredConfig reads the configuration the snapshot's compose file and
// .env give cyfr and checks the snapshot fits it: a bind for the SQLite
// database, the storage adapter the snapshot was taken with, a bind
// for the storage root and one for each mount under it, each such mount's
// place in storage/ of its kind and none holding the project or the
// snapshot, and the snapshot's keyring.
func (r *restorer) readRestoredConfig() error {
	refuse := func(format string, args ...any) error {
		return fmt.Errorf("The snapshot does not fit the configuration its docker-compose.yml and .env give cyfr: %s", fmt.Sprintf(format, args...))
	}
	// No COMPOSE_FILE reaches this read or any other compose call: the
	// engine's runner takes every COMPOSE_* out of cyfr's environment, the
	// engine refuses one in the project's .env and readSnapshot one in the
	// snapshot's, so what is read is what starts.
	ctx, cancel := r.detached(composeRunTimeout)
	defer cancel()
	staged, err := r.stagedComposeArgs("config", "--format", "json")
	if err != nil {
		return refuse("%v", err)
	}
	raw, err := r.configOutput(ctx, staged...)
	if err != nil {
		return fmt.Errorf("docker compose could not read the snapshot's configuration (%v)", err)
	}
	var config composeConfig
	if err := json.Unmarshal([]byte(raw), &config); err != nil {
		return errors.New("docker compose's configuration did not read as JSON")
	}
	cyfr, ok := config.Services["cyfr"]
	if !ok {
		return refuse("it has no cyfr service")
	}
	if len(cyfr.VolumesFrom) > 0 {
		return refuse("the cyfr service mounts the volumes of %s (volumes_from), which cyfr restore cannot place", strings.Join(cyfr.VolumesFrom, ", "))
	}
	mounts, err := cyfr.mounts()
	if err != nil {
		return refuse("%v; nothing was changed", err)
	}
	env := func(name string) string { return serviceSetting(cyfr.Environment, name) }
	if env(restoreBarrier) != r.snap.dir {
		return refuse("the cyfr service does not take %s from .env (its env_file), so nothing would bar it from starting before the restore is declared", restoreBarrier)
	}
	settingPath := func(name, fallback string) (string, error) {
		value, ok := settingPathIn(cyfr.Environment, name, fallback)
		if !ok {
			return "", refuse("%s is set but blank", name)
		}
		return value, nil
	}

	// The snapshot's .env, the one the restore puts back, alone says
	// whether this is a hosting machine's (readSnapshot).
	c := &stackConfig{enterprise: r.snap.enterprise}
	dataPath, err := settingPath("CYFR_DATA_PATH", "data")
	if err != nil {
		return err
	}
	if !c.enterprise {
		dbPath, err := settingPath("CYFR_DATABASE_PATH", path.Join(dataPath, "cyfr.db"))
		if err != nil {
			return err
		}
		if _, ok := mountedHost(mounts, dbPath); !ok {
			return refuse("the SQLite database %s is on no bind mount of the cyfr service", dbPath)
		}
		c.dbPath = dbPath
	}

	switch storage := strings.ToLower(env("CYFR_STORAGE")); storage {
	case "", "local":
		c.storage = "local"
	case "s3":
		c.storage = "s3"
	default:
		return refuse("CYFR_STORAGE=%s is neither local nor s3", storage)
	}
	if c.storage != r.snap.manifest.StorageAdapter {
		return refuse("its storage is %s, but the snapshot was taken of %s storage", c.storage, r.snap.manifest.StorageAdapter)
	}
	c.image, c.mounts = cyfr.Image, config.resolve(mounts)
	kept, problem := keptIn(config)
	switch {
	case problem != "":
		return refuse("%s", problem)
	case kept != nil && !r.snap.parts["homes"]:
		return refuse("it holds none of the folders programs keep, which its Locus service mounts; it was taken before a snapshot held them, and putting it back would leave every program's folder and its sign-in as they are now")
	case kept == nil && r.snap.parts["homes"]:
		return refuse("it holds the folders programs keep, but its configuration runs no Locus service that mounts them")
	}
	c.kept = kept
	if project, err := os.Getwd(); err == nil {
		c.state = stateIn(c.mounts, resolvedOr(filepath.Join(project, ".cyfr")))
	}
	if c.storage == "local" {
		c.dataPath = dataPath
	} else {
		c.hostState = path.Join(dataPath, hostPart)
		if c.enterprise {
			c.cyfrs = path.Join(dataPath, cyfrsPart)
		}
	}
	r.mounted = mounts

	// A hosting machine's CYFRs each keep their keyring in their own
	// secrets folder, which the storage brings back.
	if !c.enterprise {
		want := r.snap.keyring[keyringVar]
		r.redactor().Hold(want)
		if got := cyfr.Environment[keyringVar]; got == nil || *got != want {
			return refuse("its %s is not the one the snapshot's keyring file (%s) holds; set it as that file holds it, so the restored data can be read: a new keyring cannot read it", keyringVar, r.snap.path("keyring"))
		}
	}
	if c.image == "" {
		return refuse("the cyfr service names no image, through which cyfr restore writes its storage")
	}
	r.config = c
	return nil
}

// checkLayout refuses, once the database's place is read
// (placeRestoredDatabase), as the backup's read reads it before it reads
// the storage, a snapshot whose storage does not fit the restored
// configuration's mounts under the storage root (storageMountsAt), a
// host's state or a hosting machine's CYFRs' folder on no bind mount, as
// the storage root's is refused, and a
// bind the put-back writes whose bytes it cannot replace whole: the
// storage's, holding the project or the snapshot or lying inside the
// snapshot, and the database's, holding the snapshot or lying inside it.
func (r *restorer) checkLayout() error {
	c := r.config
	refuse := func(format string, args ...any) error {
		return fmt.Errorf("The snapshot does not fit the configuration its docker-compose.yml and .env give cyfr: %s", fmt.Sprintf(format, args...))
	}
	project, err := os.Getwd()
	if err == nil {
		project, err = filepath.EvalSymlinks(project)
	}
	if err != nil {
		return fmt.Errorf("CYFR's folder does not read (%v)", err)
	}
	snapshot, err := filepath.EvalSymlinks(r.snap.dir)
	if err != nil {
		return fmt.Errorf("the snapshot directory does not read (%v)", err)
	}
	if c.storage == "local" {
		mounts, err := storageMountsAt(r.mounted, c.dataPath, r.snap, c.notStorage)
		if err != nil {
			return refuse("%v", err)
		}
		for _, m := range mounts {
			if within(project, m.host) || within(snapshot, m.host) || within(m.host, snapshot) {
				return refuse("the storage root or a mount under it is on the host %s, which holds the project or the snapshot, so its bytes cannot be replaced", m.host)
			}
		}
	}
	if c.hostState != "" {
		if _, ok := mountedHost(r.mounted, c.hostState); !ok {
			return refuse("the host's state %s is on no bind mount of the cyfr service", c.hostState)
		}
	}
	if c.cyfrs != "" {
		if _, ok := mountedHost(r.mounted, c.cyfrs); !ok {
			return refuse("the CYFRs' folder %s is on no bind mount of the cyfr service", c.cyfrs)
		}
	}
	_, database := c.writableMounts()
	for _, m := range database {
		if host := resolvedOr(m.Source); m.Type == "bind" && (within(snapshot, host) || within(host, snapshot)) {
			return refuse("the SQLite database's files are on the host %s, which holds the snapshot or lies inside it, so their bytes cannot be replaced", host)
		}
	}
	// The folders programs keep are emptied whole before they are written
	// back: a bind that holds the project or the snapshot, or lies inside
	// the snapshot, would lose them.
	if k := c.kept; k != nil && k.mount.Type == "bind" {
		if host := resolvedOr(k.mount.Source); within(project, host) || within(snapshot, host) || within(host, snapshot) {
			return refuse("the folders programs keep are on the host %s, which holds the project or the snapshot, so they cannot be emptied and written back", host)
		}
	}
	return nil
}

// hostPath resolves a host path the restore writes to: through its links
// when it exists, refusing one that is not of the kind the snapshot holds
// for it; else through the links of its parent, since the restore creates
// it. A path this account may not look into (a mount under a storage root
// the server's container owns) is answered as it is: the restore writes
// it through the stack, which reads its kind there (planWrite).
func hostPath(p string, dir bool) (string, error) {
	resolved, err := filepath.EvalSymlinks(p)
	if errors.Is(err, fs.ErrPermission) {
		return filepath.Clean(p), nil
	}
	if err == nil {
		info, err := os.Stat(resolved)
		switch {
		case err != nil:
			return "", err
		case dir && !info.IsDir():
			return "", errors.New("it is not a directory")
		case !dir && !info.Mode().IsRegular():
			return "", errors.New("it is not a regular file")
		}
		return resolved, nil
	}
	if !errors.Is(err, fs.ErrNotExist) {
		return "", err
	}
	if _, err := os.Lstat(p); err == nil {
		return "", errors.New("it is a link to nothing")
	}
	if parent, err := filepath.EvalSymlinks(filepath.Dir(p)); err == nil {
		return filepath.Join(parent, filepath.Base(p)), nil
	}
	return filepath.Clean(p), nil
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

// refuseUnwritableProject refuses, before anything stops, a restore this
// person could not write the project's places of (putBackPlaces), and a
// scaffold file whose directory leads outside the project, which the
// scaffold's writer refuses (an os.Root of the project). The storage and
// the database are written through the stack, which asks nothing of this
// person.
func refuseUnwritableProject(snap *snapshotFiles) error {
	root, err := os.OpenRoot(".")
	if err != nil {
		return err
	}
	defer root.Close()
	for _, name := range snap.manifest.Scaffold {
		if _, err := root.Stat(filepath.Dir(name)); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return fmt.Errorf("%s cannot be restored: the directory of its scaffold file %s does not lie in this project (%v); nothing was changed", snap.dir, name, err)
		}
	}
	if err := firstUnwritable(putBackPlaces(snap)); err != nil {
		return fmt.Errorf("cyfr restore cannot put the snapshot back: this account may not write %v; nothing was changed", strings.TrimPrefix(err.Error(), "write "))
	}
	return nil
}

// storageMountsAt are the storage root's mounts for the
// cyfr service's mounts and its storage root dataPath, a container path:
// the bind the root is on, then each mount under it at the place the
// snapshot holds for it, but those that are no part of the storage
// (notStorage: the database's files or the engine's state, which no
// snapshot's storage holds). A layout the snapshot cannot be put back
// into is refused.
func storageMountsAt(mounts []composeMount, dataPath string, snap *snapshotFiles, notStorage func(target string) bool) ([]storageMount, error) {
	host, ok := mountedHost(mounts, dataPath)
	if !ok {
		return nil, fmt.Errorf("the storage root %s is on no bind mount of the cyfr service", dataPath)
	}
	root, err := hostPath(host, true)
	if err != nil {
		return nil, fmt.Errorf("the storage root %s (on the host %s): %v", dataPath, host, err)
	}
	var nested []storageMount
	for _, n := range mountsUnder(mounts, dataPath) {
		v, target := n.mount, path.Clean(n.mount.Target)
		if notStorage(target) {
			continue
		}
		if v.Type != "bind" || v.Source == "" {
			return nil, fmt.Errorf("the storage root %s has a %s mount at %s, whose bytes no host path holds", dataPath, v.Type, target)
		}
		placed, err := os.Lstat(filepath.Join(snap.path("storage"), filepath.FromSlash(n.rel)))
		if err != nil || !placed.IsDir() && !placed.Mode().IsRegular() {
			return nil, fmt.Errorf("the mount at %s has no place storage/%s in the snapshot, which was taken under another layout of mounts and cannot be inverted", target, n.rel)
		}
		host, err := hostPath(v.Source, placed.IsDir())
		if err != nil {
			return nil, fmt.Errorf("the mount at %s (on the host %s): %v", target, v.Source, err)
		}
		nested = append(nested, storageMount{rel: n.rel, host: host})
	}
	return append([]storageMount{{host: root}}, nested...), nil
}

// putBackPlaces are the directories the put-back writes or removes in as
// this person: the project directory (publishCompose and the barrier's
// lowering) and each scaffold file's directory where the snapshot or the
// project holds the file.
func putBackPlaces(snap *snapshotFiles) []string {
	dirs := []string{"."}
	for _, name := range snap.manifest.Scaffold {
		_, err := os.Lstat(filepath.Join(snap.dir, "scaffold", name))
		if _, held := os.Lstat(name); errors.Is(err, fs.ErrNotExist) && errors.Is(held, fs.ErrNotExist) {
			continue
		}
		dirs = append(dirs, filepath.Dir(name))
	}
	return dirs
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

// refuseLiveMembers reads who holds the database the restore writes
// (Cyfr.Release.holders/0), offline in the snapshot's image, until no lease
// is live or the window closes; on a hosting machine, every CYFR's file
// it holds, each holder named by its CYFR. Any live holder refuses,
// whatever its release: the restore replaces the bytes it writes. A SQLite
// database that does not exist, or is an empty file, holds no slot; a
// hosting machine's are always read, a CYFR whose file is missing or whose
// secrets do not read refusing as the release says. A read that does not
// answer when this restore found its own bar up, this snapshot's, is one
// the same restore cut short may have left half written, which the bar
// has kept every server off, and is put back. Under another snapshot's bar
// it refuses: a restore of that snapshot was cut short, and only it puts
// back what it left.
func (r *restorer) refuseLiveMembers() error {
	c := r.config
	if !c.enterprise && !r.sqliteLive {
		fmt.Fprintf(r.out, "No database is at %s yet, so no server holds a slot in it.\n", c.dbPath)
		return nil
	}
	// The words of the one database, or of a hosting machine's many.
	what, its, it, back, database := "The SQLite database at "+c.dbPath+" does", "its", "it", "it is", "this database"
	if c.enterprise {
		what, its, it, back, database = "This machine's CYFRs' databases do", "their", "them", "they are", "a CYFR's database"
	}
	_, live, err := r.waitLiveSlots()
	if err != nil && r.barredBy != "" {
		if !sameFolder(r.barredBy, r.snap.dir) {
			return fmt.Errorf("%s not answer for %s live slots (%v), and the bar in .env is that of a restore of %s cut short, which may have left %s half written; run 'cyfr restore %s' again first, which puts every part of that snapshot back", what, its, err, r.barredBy, it, r.barredBy)
		}
		// This restore cut short may have left the file it wrote in place
		// half written, and its bar has kept every server off it since.
		fmt.Fprintf(r.out, "%s not answer for %s live slots (%v), and the bar this restore left in .env when it was cut short has kept every server off %s since; %s put back whole.\n", what, its, err, it, back)
		return nil
	}
	if err != nil {
		return err
	}
	if len(live) > 0 {
		return fmt.Errorf("A server is still live on %s %s after the stop: %s. A restore needs every server of the database stopped; stop it on its host with 'cyfr down', then run 'cyfr restore %s' again", database, liveSlotsWindow, slotNames(live), r.snap.dir)
	}
	return nil
}

// putParts puts the scaffold files back, then the storage root, each mount
// under it at its own source, or on S3 storage the host's state and a
// hosting machine's CYFRs, then the folders programs keep, then the
// database (a hosting machine has none of its own: each CYFR's comes back
// with the folder that holds it), then the link's relay region when the
// snapshot holds one. Each part is replaced whole, so a restore
// run again after a failure puts every part back from the start.
func (r *restorer) putParts() error {
	c := r.config
	fmt.Fprintln(r.out, "Putting the scaffold files back...")
	if err := putScaffoldBack(r.snap.dir, r.snap.manifest.Scaffold); err != nil {
		return err
	}
	if c.storage == "local" {
		fmt.Fprintln(r.out, "Putting the storage root back...")
		if err := r.writeStorage(); err != nil {
			return err
		}
	}
	if c.hostState != "" {
		fmt.Fprintln(r.out, "Putting the host's state back...")
		if err := r.writeFolder(hostPart, c.hostState); err != nil {
			return err
		}
	}
	if c.cyfrs != "" {
		fmt.Fprintln(r.out, "Putting the CYFRs back...")
		if err := r.writeFolder(cyfrsPart, c.cyfrs); err != nil {
			return err
		}
	}
	if c.kept != nil {
		fmt.Fprintln(r.out, "Putting the folders programs keep back...")
		if err := r.writeHomes(); err != nil {
			return err
		}
	}
	if !c.enterprise {
		fmt.Fprintln(r.out, "Putting the database back...")
		if err := r.writeDatabase(); err != nil {
			return err
		}
	}
	if r.snap.region == 0 {
		return nil
	}
	fmt.Fprintln(r.out, "Putting the link's relay region back...")
	return r.writeLinkRegion()
}

// linkService is the compose service that runs the link, cyfr-link.
const linkService = "link"

// linkRegionScript writes the region it is given, its second argument,
// over the file it is given, its first, as the link service writes its
// region (link's writeRegion): a file beside it, synced, renamed into
// place, and the folder synced, so the region is the one before or the
// snapshot's whole, never a part of it; a run that fails part-way removes
// the file beside it.
const linkRegionScript = `set -e; umask 077; f="$1"; t="${f%/*}/.region-restore"; trap 'rm -f "$t"' EXIT; printf '%s\n' "$2" >"$t"; sync "$t"; mv -f "$t" "$f"; sync "${f%/*}"`

// writeLinkRegion puts the snapshot's relay region where the restored
// link service reads it (link.RegionFile), in place of this machine's:
// through a one-off container of the restored compose file's link
// service, so the file is its user's in its own volume, which compose
// makes, as a start would, on a machine that has none. It is the last
// part put back and the stack is stopped, so the link service next starts
// on it, and a restore refused or cut short before it leaves the
// machine's region as it was.
func (r *restorer) writeLinkRegion() error {
	ctx, cancel := r.detached(composeRunTimeout)
	defer cancel()
	args, err := r.composeArgs(ctx, "run", "--rm", "--no-deps", "-T", "--entrypoint", "sh", linkService, "-c", linkRegionScript, "sh", link.RegionFile, strconv.Itoa(r.snap.region))
	if err != nil {
		return err
	}
	if err := r.docker(ctx, nil, nil, args...); err != nil {
		return fmt.Errorf("the link's relay region could not be written through the %s service (%v)", linkService, err)
	}
	return nil
}

// declare runs mark_restore in the snapshot's image against the restored
// storage and reads the CYFRs it declared the restore in
// (readDeclaration).
func (r *restorer) declare() error {
	ctx, cancel := r.detached(composeRunTimeout)
	defer cancel()
	output, err := r.offlineRead(ctx, markRestoreExpr)
	if err != nil {
		return fmt.Errorf("Cyfr.Release.mark_restore/0 failed in release %s's image (%v)", r.snap.manifest.Version, err)
	}
	if r.declared, err = readDeclaration(output); err != nil {
		return fmt.Errorf("Cyfr.Release.mark_restore/0 did not answer a declaration (%v)", err)
	}
	return nil
}

// declaredRestore is one CYFR the declaration declared the restore in.
type declaredRestore struct{ instance, restore string }

// readDeclaration reads what Cyfr.Release.mark_restore/0 printed, the
// declaration's wire (tests/fixtures/restore_barrier.json): any number of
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
				return nil, fmt.Errorf("the declaration %q does not read as <CYFR id>:<restore id>", pair)
			}
			if seen[instance] {
				return nil, fmt.Errorf("CYFR %s is declared twice", instance)
			}
			seen[instance] = true
			declared = append(declared, declaredRestore{instance, restore})
		case isCount:
			if strconv.Itoa(len(declared)) != n {
				return nil, fmt.Errorf("it counts %q declarations and printed %d", n, len(declared))
			}
			count = n
		}
	}
	if count == "" {
		return nil, fmt.Errorf("it printed %d declarations and no %s line, so not every CYFR was declared", len(declared), restoreCount)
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

// offlineRead runs expr through `bin/cyfr eval` offline (offlineEval) and
// answers what it printed, its own lines redacted on to errOut as
// dockerOutput writes them. A run that fails answers an error that carries
// the release's own refusal, the message of the raise eval printed
// (raisedMessage), redacted, so the command's refusal says what the
// release said and what to do, not only that it failed.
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
	if said := raisedMessage(res.Stderr, res.Stdout); said != "" {
		return string(res.Stdout), fmt.Errorf("%w: %s", failed, u.redactor().Text(said))
	}
	return string(res.Stdout), failed
}

// raisedMessage is the message of the first raise `bin/cyfr eval` printed
// in streams, the rest of its line "** (<kind>) <message>"; "" for none.
func raisedMessage(streams ...[]byte) string {
	for _, stream := range streams {
		for _, line := range strings.Split(string(stream), "\n") {
			if rest, ok := strings.CutPrefix(strings.TrimRight(line, "\r"), "** ("); ok {
				if _, message, ok := strings.Cut(rest, ") "); ok && strings.TrimSpace(message) != "" {
					return strings.TrimSpace(message)
				}
			}
		}
	}
	return ""
}

// restoredAppArmor says, on a machine that enforces AppArmor, when the
// restored .env names a profile the machine has not loaded: an update's
// start takes the profile it replaced off the machine, and only the
// restored release's own cyfr carries that profile to load again.
func restoredAppArmor(out io.Writer, version string) {
	values, err := access.ReadEnvValues(".env")
	name := values[appArmorEnv]
	if err != nil || name == "" || name == apparmor.ProfileName || machine.system() != "linux" || !machine.appArmor() {
		return
	}
	if loaded, visible := machine.appArmorLoaded(name); loaded || !visible {
		return
	}
	fmt.Fprintf(out, "The restored .env names the AppArmor profile %s, which this machine has not loaded: an update since the snapshot may have taken it off, and release %s's Locus services start only under it. Load it with release %s's cyfr (%s | CYFR_VERSION=%s sh installs it):\n  %s\n", name, version, version, installScript, version, fmt.Sprintf(loadAppArmorFormat, name))
}
