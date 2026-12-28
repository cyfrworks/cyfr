// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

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
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/release"
)

// placeDatabase reads, before anything stops, where the SQLite database
// the service opens is, its links resolved as the server resolves them
// (placeThroughStack), and refuses one that is not there or not a regular
// file. A hosting machine has no database of its own to place.
func (u *updater) placeDatabase() error {
	c := u.config
	if c.enterprise {
		return nil
	}
	real, there, entry, err := u.placeThroughStack(u.ctx, c.dbPath)
	switch {
	case err != nil || !there:
		return fmt.Errorf("The SQLite database %s is not there as the cyfr service sees it, so cyfr %s cannot snapshot it; %s", c.dbPath, u.command, u.unchanged(nothingWasChanged))
	case entry == nil || entry.kind != 'f':
		return fmt.Errorf("The SQLite database %s (%s as the cyfr service sees it) is not a regular file, so cyfr %s cannot snapshot it; %s", c.dbPath, real, u.command, u.unchanged(nothingWasChanged))
	}
	c.dbReal = real
	return nil
}

// placeThroughStack reads where the container path p is as the cyfr
// service sees it: real, its links resolved as the server resolves them
// (realpath -e), and there, whether it resolves; where it does not,
// real is its directory resolved with p's name in it. entry is what the
// stack lists at real (nil for nothing): the file, or the link to nothing
// that did not resolve.
func (u *updater) placeThroughStack(base context.Context, p string) (real string, there bool, entry *stackEntry, err error) {
	resolve := func(p string) (string, error) {
		var out strings.Builder
		err := u.runThroughStack(base, nil, func(r io.Reader) error {
			_, err := io.Copy(&out, io.LimitReader(r, 64<<10))
			return err
		}, "realpath", "-e", "--", p)
		real := strings.TrimSuffix(out.String(), "\n")
		if err == nil && (!path.IsAbs(real) || strings.Contains(real, "\n")) {
			err = fmt.Errorf("realpath answered %q", real)
		}
		return real, err
	}
	real, err = resolve(p)
	there = err == nil
	if !there {
		dir, err := resolve(path.Dir(p))
		if err != nil {
			return "", false, nil, fmt.Errorf("its directory %s is not there as the cyfr service sees it (%v)", path.Dir(p), err)
		}
		real = path.Join(dir, path.Base(p))
	}
	entries, err := u.listThroughStack(base, path.Dir(real), true)
	if err != nil {
		return "", false, nil, err
	}
	if i := slices.IndexFunc(entries, func(e stackEntry) bool { return e.path == real }); i >= 0 {
		entry = &entries[i]
	}
	return real, there, entry, nil
}

// storageEntries lists, with the stack stopped, what a snapshot reads
// and a restore replaces: the storage root, every entry under it, for
// local storage (listing); the SQLite database's own files that are there,
// by their path (trio: the database, its -wal and its -shm, and the names a
// restore stages the database and its log at, stagedNames); and left, the
// identities of the database's files and of the access engine's state,
// which no snapshot's storage holds and no restore's clear removes, by
// which file they are (device and inode), however a mount spells their
// paths. A hosting machine has no such database: its CYFRs' files are the
// storage's own, and trio is empty.
func (u *updater) storageEntries(base context.Context) (listing []stackEntry, trio map[string]stackEntry, left map[string]bool, err error) {
	c := u.config
	if c.storage == "local" {
		if listing, err = u.listThroughStack(base, c.dataPath, false); err != nil {
			return nil, nil, nil, err
		}
	}
	left, trio = map[string]bool{}, map[string]stackEntry{}
	var near []stackEntry
	switch {
	case c.enterprise:
	case c.storage != "local" || !underPath(c.dbReal, c.dataPath):
		if near, err = u.listThroughStack(base, path.Dir(c.dbReal), true); err != nil {
			return nil, nil, nil, err
		}
	default:
		near = listing
	}
	for _, e := range near {
		if e.path == c.dbReal || e.path == c.dbReal+"-wal" || e.path == c.dbReal+"-shm" || slices.Contains(stagedNames(c.dbReal), e.path) {
			trio[e.path] = e
			left[e.id] = true
		}
	}
	for _, e := range listing {
		if slices.Contains(c.state, e.path) {
			// The access engine's state is no part of any snapshot,
			// whatever mount reaches it.
			left[e.id] = true
		}
	}
	return listing, trio, left, nil
}

// readThroughStack writes what the snapshot holds of CYFR's storage into
// the new snapshot directory dir, read through the stack, and answers the
// parts it wrote: database and, when it holds anything, database-wal for
// SQLite, but on a hosting machine (readDatabase), then storage for local
// storage.
func (u *updater) readThroughStack(dir string) ([]string, error) {
	c := u.config
	free := context.WithoutCancel(u.ctx)
	listing, trio, left, err := u.storageEntries(free)
	if err != nil {
		return nil, err
	}
	var parts []string
	if !c.enterprise {
		if parts, err = u.readDatabase(free, dir, trio); err != nil {
			return nil, err
		}
	}
	if c.storage == "local" {
		var list bytes.Buffer
		var skipped []string
		for _, e := range listing {
			if left[e.id] || slices.ContainsFunc(skipped, func(s string) bool { return underPath(e.path, s) }) {
				skipped = append(skipped, e.path)
				continue
			}
			list.WriteString(rootRel(e.path))
			list.WriteByte(0)
		}
		if err := os.Mkdir(filepath.Join(dir, "storage"), 0700); err != nil {
			return nil, err
		}
		root, err := os.OpenRoot(filepath.Join(dir, "storage"))
		if err != nil {
			return nil, err
		}
		defer root.Close()
		w := &stackWriter{c: c, dir: dir, out: u.out, root: c.dataPath, storage: root, made: map[string]bool{".": true}}
		args := []string{"--hard-dereference", "--no-recursion", "--null", "--verbatim-files-from", "-C", "/", "-cf", "-", "-T", "-"}
		if err := u.runThroughStack(free, list.Bytes(), func(r io.Reader) error { return w.writeStorage(tar.NewReader(r)) }, "tar", args...); err != nil {
			return nil, err
		}
		if !w.rootSeen {
			return nil, fmt.Errorf("the stack's read of its storage holds no storage root at %s", c.dataPath)
		}
		parts = append(parts, "storage")
	}
	return parts, nil
}

// readDatabase writes an ordinary machine's SQLite database, and its
// write-ahead log when it holds anything, into the new snapshot directory
// dir, read through the stack from the files trio lists, and answers the
// parts it wrote.
func (u *updater) readDatabase(free context.Context, dir string, trio map[string]stackEntry) ([]string, error) {
	c := u.config
	var parts []string
	db, haveDB := trio[c.dbReal]
	wal, haveWAL := trio[c.dbReal+"-wal"]
	if !haveDB || db.kind != 'f' {
		return nil, fmt.Errorf("the SQLite database %s is no longer a regular file", c.dbReal)
	}
	members := []string{rootRel(c.dbReal)}
	switch {
	case !haveWAL:
		// No write-ahead log is there: none is the database's.
	case wal.kind == 'f' && wal.size == 0:
	case wal.kind == 'f' || wal.kind == 'l':
		// A log reached through a link is read where it leads.
		members = append(members, rootRel(c.dbReal+"-wal"))
	default:
		return nil, fmt.Errorf("the SQLite write-ahead log %s-wal is neither a file nor a link to one", c.dbReal)
	}
	w := &stackWriter{c: c, dir: dir, out: u.out}
	args := append([]string{"--dereference", "--hard-dereference", "-C", "/", "-cf", "-", "--"}, members...)
	if err := u.runThroughStack(free, nil, func(r io.Reader) error { return w.writeDatabase(tar.NewReader(r)) }, "tar", args...); err != nil {
		return nil, err
	}
	if !w.database {
		return nil, fmt.Errorf("the stack's read of its storage holds no SQLite database at %s", c.dbReal)
	}
	parts = append(parts, "database")
	if len(members) > 1 {
		if !w.wal {
			return nil, fmt.Errorf("the stack's read of its storage holds no write-ahead log at %s-wal, which is there", c.dbReal)
		}
		parts = append(parts, "database-wal")
	}
	return parts, nil
}

// readerService is the service through whose image a snapshot reads the
// storage.
const readerService = access.CyfrService

// hostPart is the snapshot's copy of the host's state on S3 storage
// (stackConfig.hostState), which on local storage the storage root holds.
const hostPart = "host"

// stateIn answers the container paths at which the service's binds show
// the project's access state, .cyfr/ (state, a host path with its links
// resolved): where a bind holds it, its place under the bind's target,
// and where a bind is part of it (a folder or a file of .cyfr/ bound on
// its own), the bind's target whole; each bind's source taken as written
// and resolved.
func stateIn(mounts []composeMount, state string) []string {
	var paths []string
	add := func(p string) {
		if !slices.Contains(paths, p) {
			paths = append(paths, p)
		}
	}
	for _, b := range mounts {
		if b.Type != "bind" || b.Source == "" {
			continue
		}
		for _, source := range []string{b.Source, resolvedOr(b.Source)} {
			if rel, err := filepath.Rel(source, state); err == nil && filepath.IsLocal(rel) {
				add(path.Join(b.Target, filepath.ToSlash(rel)))
			} else if rel, err := filepath.Rel(state, source); err == nil && filepath.IsLocal(rel) {
				add(path.Clean(b.Target))
			}
		}
	}
	return paths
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

// readStorage writes CYFR's storage into the new snapshot directory dir and
// answers the parts it wrote: what the server's storage is
// (readThroughStack), and on S3 storage the host's state and a hosting
// machine's CYFRs (readFolder).
func (u *updater) readStorage(dir string) ([]string, error) {
	c := u.config
	parts, err := u.readThroughStack(dir)
	if err != nil {
		return nil, err
	}
	if c.hostState != "" {
		if err := u.readFolder(dir, hostPart, c.hostState, "the host's state"); err != nil {
			return nil, err
		}
		parts = append(parts, hostPart)
	}
	if c.cyfrs != "" {
		if err := u.readFolder(dir, cyfrsPart, c.cyfrs, "the CYFRs' folder"); err != nil {
			return nil, err
		}
		parts = append(parts, cyfrsPart)
	}
	return parts, nil
}

// writeKeys writes the keys to the data the snapshot dir holds beside it, and
// answers the part it wrote, none on a hosting machine: its CYFRs each keep
// their keyring in their own secrets folder, which the storage, or the cyfrs
// part, holds.
func (u *updater) writeKeys(dir string) ([]string, error) {
	if u.config.enterprise {
		return nil, nil
	}
	return []string{"keyring"}, writeNewFile(filepath.Join(dir, "keyring"), []byte(u.config.keyring))
}

// folderParts are the parts of a snapshot that are folders.
var folderParts = []string{"storage", hostPart, cyfrsPart, "scaffold"}

// checkParts refuses a snapshot whose parts are not the ones its .env's
// values say it holds: an ordinary CYFR's, or a hosting machine's.
func checkParts(s *snapshotFiles, values map[string]string) (err error) {
	if s.enterprise, err = release.Enterprise(values); err != nil {
		return err
	}
	required, absent := []string{"database", "scaffold", "keyring", "compose"}, []string{cyfrsPart}
	if s.enterprise {
		required, absent = []string{"scaffold", "compose"}, []string{"database", "database-wal", "keyring"}
	}
	for _, part := range absent {
		if s.parts[part] && s.enterprise {
			return fmt.Errorf("it is a hosting machine's (its .env sets %s=on), whose CYFRs each keep their own database and keyring under the storage root, but snapshot.json lists %s", release.EnterpriseVar, part)
		}
		if s.parts[part] {
			return fmt.Errorf("it is no hosting machine's (its .env does not set %s=on), but snapshot.json lists %s", release.EnterpriseVar, part)
		}
	}
	for _, part := range required {
		if !s.parts[part] {
			return fmt.Errorf("snapshot.json does not list the part %s", part)
		}
	}
	byAdapter := []struct{ part, adapter string }{{"storage", "local"}, {hostPart, "s3"}}
	if s.enterprise {
		byAdapter = append(byAdapter, struct{ part, adapter string }{cyfrsPart, "s3"})
	}
	for _, p := range byAdapter {
		if s.parts[p.part] != (s.manifest.StorageAdapter == p.adapter) {
			return fmt.Errorf("its storage adapter is %s, but snapshot.json lists %s %v", s.manifest.StorageAdapter, p.part, s.parts[p.part])
		}
	}
	return nil
}

// checkContents refuses a snapshot whose database or keyring does not read
// (readDatabaseAndKeyring).
func checkContents(s *snapshotFiles) error {
	if s.enterprise {
		return nil
	}
	return readDatabaseAndKeyring(s)
}

// snapshotParts are the parts a snapshot may hold, in the order update
// writes them. None holds the tailnet's state volume (tailscale_state) or
// the access engine's .cyfr/: a node's keys stay out of every backup, and a
// restored home's node is validated against its .env before Serve opens.
// The link's relay region is held (linkRegionPart): it is part of the link
// every installation saved, as the tunnel key in .env is.
var snapshotParts = []string{"database", "database-wal", "storage", hostPart, cyfrsPart, "homes", linkRegionPart, "scaffold", "keyring", ".env", "compose"}

// checkTaken is asked of a snapshot in dir before record is written there: the
// server's own boot decides on what it holds.
func checkTaken(string, snapshotManifest) error { return nil }

// checkDeclared is asked of a declaration that reads: it names every CYFR the
// machine holds, none among them.
func (r *restorer) checkDeclared() error { return nil }

// This CYFR takes its certificates from no file of its own, and a restore reads
// no damage of its database apart from who has it open.

func (s *snapshotFiles) rootsHere() string { return "" }

func (s *snapshotFiles) rootsSaid(place string) string { return place }

func (s *snapshotFiles) rootsQuiet(err error) error { return err }

func plainPlace(string) error { return nil }

func refuseMissingRoots(*snapshotFiles) error { return nil }

func putMissingRoots(*snapshotFiles, io.Writer) error { return nil }

func putRoots(*snapshotFiles) error { return nil }

func databaseReads(context.Context, stackEngine) reading { return readsWell }

func unreadIn(error) bool { return false }

// halfWritten is how a release refuses a database that a restore cut short left
// half written. It tells SQLite's reason by its length alone: 22 bytes are "file
// is not a database" and 32 "database disk image is malformed", where one that
// is locked is told by 18.
var halfWritten = regexp.MustCompile(`^the database could not be read: binary/(22|32) bytes Nothing was changed\.$`)

// exitRaised is the status a release's offline read ends with where it raises.
const exitRaised = 1

// unansweredHolders is whether err, of a read of who holds the database, is of
// one this restore cut short may have left half written: any other read that
// failed is a refusal, under the restore's own bar too.
func (r *restorer) unansweredHolders(err error) bool {
	var failed offlineFailure
	return r.barredBy != "" && errors.As(err, &failed) && failed.status == exitRaised && halfWritten.MatchString(failed.said)
}

func (r *restorer) saySetAside() {}

func (r *restorer) startsAgain() string { return "Start the stack again with 'cyfr up'" }
