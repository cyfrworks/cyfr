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
	"maps"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strconv"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/link"
)

// A snapshot holds the home whole, and so does a restore put it back: the
// home's own folder (its database with whatever -wal and -shm lie beside it,
// its blobs and its description) and its teller's (the keyring, the floor and
// the policy), each a part of its own. They are other users' than the
// person's, so both are read and written through containers of the image the
// stack's Locus runs (snapshot_stack.go), data/ alone mounted.
const (
	homePart   = "home"
	tellerPart = "teller"
)

// owned is a folder of a home's and whose it is.
type owned struct {
	part, folder string
	uid, gid     int
	what         string
}

// ownedFolders are the home's folders in the order a restore writes them, the
// users docker-compose.yml runs its programs as.
var ownedFolders = []owned{
	{homePart, access.HomeFolder, 10001, 10001, "CYFR's folder"},
	{tellerPart, access.TellerFolder, 10002, 10001, "the keys' folder"},
}

// toldFiles are the files by which cyfr tells a program what it is started
// with, which it takes from one that not even it can write.
var toldFiles = []string{homePart + "/" + path.Base(access.HomeDescription), tellerPart + "/policy.json"}

// linkOwner is the link service's user, whose the relay region is.
const linkOwner = "10003:10001"

// placeDatabase reads, before anything stops, that the home and its teller
// have the files without which a snapshot of them would hold data nobody can
// read, or none, and refuses ones that have not, or whose certificates no
// restore would put back (rootsReady). What is in them is read once
// they are copied (checkTaken).
func (u *updater) placeDatabase() error {
	folders, err := u.listThroughStack(u.ctx, placeRoot, true)
	if err != nil {
		return u.unplaced(err)
	}
	for _, at := range []struct {
		folder string
		files  map[string]string
	}{
		{access.HomeFolder, map[string]string{path.Base(u.config.dbPath): "database", path.Base(access.HomeDescription): "description"}},
		{access.TellerFolder, map[string]string{keyringFile: "keyring", floorFile: "keyring's floor"}},
	} {
		var in []stackEntry
		if slices.ContainsFunc(folders, func(e stackEntry) bool { return e.path == at.folder && e.kind == 'd' }) {
			if in, err = u.listThroughStack(u.ctx, at.folder, true); err != nil {
				return u.unplaced(err)
			}
		}
		for _, name := range slices.Sorted(maps.Keys(at.files)) {
			if !slices.ContainsFunc(in, func(e stackEntry) bool { return e.path == path.Join(at.folder, name) && e.kind == 'f' && e.size > 0 }) {
				return fmt.Errorf("CYFR's %s is not at data/%s/%s, or there is nothing in it, so cyfr %s cannot snapshot it (it is there once CYFR has started); %s", at.files[name], path.Base(at.folder), name, u.command, u.unchanged(nothingWasChanged))
			}
		}
	}
	if err := u.rootsReady(); err != nil {
		return err
	}
	return u.operatorFilesReady()
}

// operatorParts are the operator-managed files in CYFR's folder backed up
// when present as regular files and restored with their modes.
const (
	caddyfilePart    = "Caddyfile"
	locusEnvPart     = ".env.locus"
	overrideFilePart = "docker-compose.override.yml"
)

var (
	operatorParts     = []string{caddyfilePart, locusEnvPart, overrideFilePart}
	operatorFileModes = map[string]os.FileMode{
		caddyfilePart:    0644,
		locusEnvPart:     0600,
		overrideFilePart: 0600,
	}
)

// operatorFilesReady refuses a backup or update before anything stops when an
// operator file in CYFR's folder exists as a symlink, directory or other
// non-regular entry that a snapshot cannot safely copy.
func (u *updater) operatorFilesReady() error {
	root, err := os.OpenRoot(".")
	if err != nil {
		return fmt.Errorf("cyfr %s could not open CYFR's folder (%v); %s", u.command, err, u.unchanged(nothingWasChanged))
	}
	defer root.Close()
	for _, name := range operatorParts {
		info, err := root.Lstat(name)
		switch {
		case errors.Is(err, fs.ErrNotExist):
		case err != nil:
			return fmt.Errorf("cyfr %s could not read %s (%v); %s", u.command, name, err, u.unchanged(nothingWasChanged))
		case !info.Mode().IsRegular():
			return fmt.Errorf("%s is not a regular file, so the snapshot cannot hold it; %s", name, u.unchanged(nothingWasChanged))
		}
	}
	return nil
}

// unplaced is the refusal of a home whose folders did not read.
func (u *updater) unplaced(err error) error {
	return fmt.Errorf("What is in data/ could not be read through the stack (%v), so cyfr %s cannot snapshot it; %s", err, u.command, u.unchanged(nothingWasChanged))
}

// fileThroughStack is the regular file name directly in the container folder
// folder, as the stack lists it; nil where the folder or the file is not
// there, or it is no file.
func (u *updater) fileThroughStack(base context.Context, folder, name string) (*stackEntry, error) {
	near, err := u.listThroughStack(base, path.Dir(folder), true)
	if err != nil || !slices.ContainsFunc(near, func(e stackEntry) bool { return e.path == folder && e.kind == 'd' }) {
		return nil, err
	}
	in, err := u.listThroughStack(base, folder, true)
	if err != nil {
		return nil, err
	}
	i := slices.IndexFunc(in, func(e stackEntry) bool { return e.path == path.Join(folder, name) && e.kind == 'f' })
	if i < 0 {
		return nil, nil
	}
	return &in[i], nil
}

// readStorage writes the home's folders into the new snapshot directory dir,
// with the file of certificates .env names, and answers the parts it wrote.
func (u *updater) readStorage(dir string) ([]string, error) {
	var parts []string
	for _, f := range ownedFolders {
		if err := u.readFolder(dir, f.part, f.folder, f.what); err != nil {
			return nil, err
		}
		parts = append(parts, f.part)
	}
	held, err := readRoots(dir)
	if held {
		parts = append(parts, rootsPart)
	}
	return parts, err
}

// storageAdapter is what snapshot.json says of where the home was kept: in
// CYFR's own folder.
const storageAdapter = "local"

// snapshotParts are the parts a snapshot holds, in the order it writes them.
// None is the tailnet's state volume or the access engine's .cyfr/: a node's
// keys stay out of every backup, and a restored home's node is held to its
// .env before Serve opens. The link's relay region is (linkRegionPart): it is
// part of the link every installation saved, as the tunnel key in .env is.
var snapshotParts = []string{homePart, tellerPart, "homes", linkRegionPart, rootsPart, "scaffold", ".env", "compose", caddyfilePart, locusEnvPart, overrideFilePart}

// folderParts are the parts of a snapshot that are folders.
var folderParts = []string{homePart, tellerPart, "scaffold"}

// checkParts refuses a snapshot that lacks a part: only the relay region, the
// file of certificates and the operator files are optional, and the file of
// certificates is required when .env names it.
func checkParts(s *snapshotFiles, values map[string]string) error {
	if s.manifest.StorageAdapter != storageAdapter {
		return fmt.Errorf("snapshot.json's storage adapter is %s, and this release keeps no home there", s.manifest.StorageAdapter)
	}
	for _, part := range snapshotParts {
		if part != linkRegionPart && part != rootsPart && !slices.Contains(operatorParts, part) && !s.parts[part] {
			return fmt.Errorf("snapshot.json does not list the part %s", part)
		}
	}
	s.roots, s.rootsNamed = rootsFile(values), values[access.RootsVar]
	switch {
	case s.roots != "" && !s.parts[rootsPart]:
		return fmt.Errorf("its .env names a file of certificates (%s), and snapshot.json does not list the part %s that holds it", access.RootsVar, rootsPart)
	case s.roots != "" && s.rootsHere() != "" && ownPlace(s.rootsHere()):
		return fmt.Errorf("its .env names a file of certificates (%s) that is a place of CYFR's own in its folder", access.RootsVar)
	case s.roots == "" && s.parts[rootsPart]:
		return fmt.Errorf("snapshot.json lists the part %s, and its .env names no file of certificates (%s)", rootsPart, access.RootsVar)
	}
	return nil
}

// checkContents refuses a snapshot whose home would not open: a database that
// is no SQLite file, a description of another home than .env's, or a teller's
// folder that no teller of that home reads (checkTeller).
func checkContents(s *snapshotFiles) error {
	if s.parts[rootsPart] {
		data, err := os.ReadFile(s.path(rootsPart))
		if err == nil {
			err = usableRoots(data)
		}
		if err != nil {
			return fmt.Errorf("its %s is no file of certificates: %v", rootsPart, err)
		}
	}
	home := s.path(homePart)
	dbPath := filepath.Join(home, "home.db")
	if info, err := os.Lstat(dbPath); err != nil {
		return fmt.Errorf("the database does not read (%v)", err)
	} else if !info.Mode().IsRegular() {
		return errors.New("the database is not a regular file")
	}
	head := make([]byte, len(sqliteMagic))
	f, err := os.Open(dbPath)
	if err != nil {
		return fmt.Errorf("the database does not read (%v)", err)
	}
	n, _ := io.ReadFull(f, head)
	f.Close()
	if !bytes.Equal(head[:n], sqliteMagic) {
		return errors.New("the database is not a SQLite file")
	}
	descPath := filepath.Join(home, path.Base(access.HomeDescription))
	if info, err := os.Lstat(descPath); err != nil {
		return fmt.Errorf("its home's description does not read (%v)", err)
	} else if !info.Mode().IsRegular() {
		return errors.New("its home's description is not a regular file")
	}
	var described struct {
		HomeID string `json:"home_id"`
	}
	data, err := os.ReadFile(descPath)
	if err == nil {
		err = json.Unmarshal(data, &described)
	}
	if err != nil {
		return fmt.Errorf("its home's description does not read (%v)", err)
	}
	values, err := access.ReadEnvValues(s.path(".env"))
	if err != nil {
		return fmt.Errorf("its .env does not read (%v)", err)
	}
	if described.HomeID == "" || described.HomeID != values[access.InstanceVar] {
		return fmt.Errorf("its home is CYFR %q, and its .env names CYFR %q (%s)", described.HomeID, values[access.InstanceVar], access.InstanceVar)
	}
	if err := checkTeller(s.path(tellerPart), described.HomeID); err != nil {
		return err
	}
	if s.parts["homes"] {
		if err := checkHomes(s); err != nil {
			return err
		}
	}
	return nil
}

// readRestoredConfig reads the configuration the snapshot's compose file and
// .env give, and checks that the snapshot fits it: a stack whose folders and
// kept homes cyfr can write (readStack), whose CYFR takes the bar.
func (r *restorer) readRestoredConfig() error {
	refuse := func(format string, args ...any) error {
		return fmt.Errorf("The snapshot does not fit the configuration its docker-compose.yml and .env give CYFR: %s", fmt.Sprintf(format, args...))
	}
	ctx, cancel := r.detached(composeRunTimeout)
	defer cancel()
	staged, err := r.stagedComposeArgs("config", "--format", "json")
	if err != nil {
		return refuse("%v", err)
	}
	raw, err := r.dockerOutput(ctx, staged...)
	if err != nil {
		return fmt.Errorf("docker compose could not read the snapshot's configuration (%v)", err)
	}
	c, barredBy, err := readStack(raw)
	switch {
	case err != nil:
		return refuse("%v", err)
	case barredBy != r.snap.dir:
		return refuse("the %s service does not take %s from .env, so nothing would bar it from starting before the restore is declared", access.CyfrService, restoreBarrier)
	case c.kept == nil:
		return refuse("it holds the folders programs keep, but its configuration runs no Locus service that mounts them")
	}
	r.config = c
	return nil
}

// checkLayout refuses a snapshot that lies in data/, whose folders the
// put-back empties, or that kept homes on a bind lie over.
func (r *restorer) checkLayout() error {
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
	if data := resolvedOr(r.config.mounts[0].Source); within(snapshot, data) || within(data, snapshot) {
		return fmt.Errorf("The snapshot is on the host in %s, whose folders are emptied before it is written back. Move it out of there", data)
	}
	// The folders programs keep are emptied whole before they are written
	// back: a bind that holds the project or the snapshot, or lies inside
	// the snapshot, would lose them.
	if k := r.config.kept; k.mount.Type == "bind" {
		if host := resolvedOr(k.mount.Source); within(project, host) || within(snapshot, host) || within(host, snapshot) {
			return fmt.Errorf("The snapshot does not fit the configuration its docker-compose.yml and .env give CYFR: the folders programs keep are on the host %s, which holds the project or the snapshot, so they cannot be emptied and written back", host)
		}
	}
	return nil
}

// placeRestoredDatabase makes the place the put-back writes through the stack
// ready: the snapshot's image on this machine, and data/ and the folder the
// folders programs keep are mounted from, made where they are not there. It
// reads whether there is a database, an empty file among them, whose holder
// has to be asked for, and whether the folders programs keep are there.
func (r *restorer) placeRestoredDatabase() error {
	if err := r.haveImage(); err != nil {
		return err
	}
	data := r.config.mounts[0].Source
	if _, err := os.Stat(data); errors.Is(err, fs.ErrNotExist) {
		if err := os.Mkdir(data, 0o755); err != nil {
			return fmt.Errorf("cyfr restore could not make %s (%v)", data, err)
		}
		r.made = append(r.made, data)
	}
	if err := r.makeKeptSource(); err != nil {
		return err
	}
	free := context.WithoutCancel(r.ctx)
	there, err := r.keptThere(free)
	if err != nil {
		return err
	}
	r.keptPresent = there
	db, err := r.fileThroughStack(free, access.HomeFolder, path.Base(r.config.dbPath))
	if err != nil {
		return fmt.Errorf("cyfr restore could not read what is in data/ through the stack: %v", err)
	}
	r.sqliteLive = db != nil
	return nil
}

// putParts puts the scaffold files back, then the home's folder and its
// teller's, then the folders programs keep, then the link's relay region when
// the snapshot holds one. Each part is replaced whole, so a restore run again
// after a failure puts every part back from the start.
func (r *restorer) putParts() error {
	fmt.Fprintln(r.out, "Putting the scaffold files back...")
	if err := putScaffoldBack(r.snap.dir, r.snap.manifest.Scaffold); err != nil {
		return err
	}
	for _, name := range []string{caddyfilePart, locusEnvPart} {
		if !r.snap.parts[name] {
			continue
		}
		data, err := os.ReadFile(r.snap.path(name))
		if err != nil {
			return fmt.Errorf("read %s from snapshot: %w", name, err)
		}
		if err := putProjectFile(name, data, operatorFileModes[name]); err != nil {
			return fmt.Errorf("put %s back: %w", name, err)
		}
	}
	if r.snap.parts[caddyfilePart] || r.snap.parts[locusEnvPart] {
		if err := access.SyncDir("."); err != nil {
			return err
		}
	}
	for _, f := range ownedFolders {
		fmt.Fprintf(r.out, "Putting %s back...\n", f.what)
		if err := r.writeOwned(f); err != nil {
			return err
		}
	}
	fmt.Fprintln(r.out, "Putting the folders programs keep back...")
	if err := r.writeHomes(); err != nil {
		return err
	}
	if r.snap.region == 0 {
		return nil
	}
	fmt.Fprintln(r.out, "Putting the link's relay region back...")
	return r.writeLinkRegion()
}

// ownedWrites are what a write of a home's folder holds: it writes past
// whose the files are, and gives each to its user.
var ownedWrites = []string{"DAC_OVERRIDE", "CHOWN", "FOWNER"}

// writeOwned puts the snapshot's part f back in place of its folder, through
// the stack: the folder removed whole, then the archive of the part extracted
// with its folder in it, everything its user's alone, so a database comes back
// with the -wal and -shm the part holds and none of another file's. A home
// whose database is damaged is moved aside whole, and nothing of it removed.
func (r *restorer) writeOwned(f owned) error {
	free := context.WithoutCancel(r.ctx)
	run := func(stdin io.Reader, program string, args ...string) error {
		return r.runStack(free, stackCall{stdin: stdin, writable: []string{placeRoot}, capabilities: ownedWrites}, program, args...)
	}
	clear := []string{"rm", "-rf", "--", f.folder}
	if r.aside != "" && f.part == homePart {
		clear = []string{"mv", "-T", "--", f.folder, r.aside}
	}
	if err := run(nil, clear[0], clear[1:]...); err != nil {
		return err
	}
	root, err := os.OpenRoot(r.snap.path(f.part))
	if err != nil {
		return err
	}
	defer root.Close()
	pr, pw := io.Pipe()
	go func() { pw.CloseWithError(ownedArchive(pw, root, f, r.out)) }()
	err = run(pr, "tar", "-x", "-f", "-", "-C", placeRoot, "--numeric-owner", "--same-owner", "--same-permissions")
	pr.CloseWithError(errors.New("the write ended"))
	if err == nil {
		err = run(nil, "sync", "-f", "--", placeRoot)
	}
	return err
}

// ownedArchive writes into out the archive of the snapshot's part root as the
// folder f: built by cyfr, since the person may have edited the snapshot, each
// name under the folder's own, never through a link, the folders 0700 and the
// files 0600 or, for what a program is started with, 0400 (toldFiles), all of
// f's user. What is neither a file, a folder nor a link is
// left out and said.
func ownedArchive(out io.Writer, root *os.Root, f owned, said io.Writer) error {
	tw := tar.NewWriter(out)
	err := fs.WalkDir(root.FS(), ".", func(rel string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		info, err := d.Info()
		if err != nil {
			return err
		}
		h := &tar.Header{Name: path.Join(path.Base(f.folder), rel), ModTime: info.ModTime(), Uid: f.uid, Gid: f.gid, Format: tar.FormatPAX}
		switch mode := d.Type(); {
		case d.IsDir():
			h.Typeflag, h.Name, h.Mode = tar.TypeDir, h.Name+"/", 0o700
		case mode&fs.ModeSymlink != 0:
			target, err := root.Readlink(filepath.FromSlash(rel))
			if err != nil {
				return err
			}
			h.Typeflag, h.Linkname, h.Mode = tar.TypeSymlink, target, 0o777
		case mode.IsRegular():
			h.Typeflag, h.Mode, h.Size = tar.TypeReg, 0o600, info.Size()
			if slices.Contains(toldFiles, path.Join(f.part, rel)) {
				h.Mode = 0o400
			}
		default:
			fmt.Fprintf(said, "Skipped %s, neither a file, a directory nor a link.\n", path.Join(f.part, rel))
			return nil
		}
		if err := tw.WriteHeader(h); err != nil || h.Typeflag != tar.TypeReg {
			return err
		}
		file, err := root.Open(filepath.FromSlash(rel))
		if err != nil {
			return err
		}
		defer file.Close()
		n, err := io.Copy(tw, file)
		if err == nil && n != h.Size {
			err = fmt.Errorf("the snapshot's %s/%s changed while it was read", f.part, rel)
		}
		return err
	})
	if err != nil {
		return err
	}
	return tw.Close()
}

// linkRegionScript writes the region it is given, its second argument, over
// the file it is given, its first, and gives it and its folder to the link
// service's user: a file beside it, synced, renamed into place, and the folder
// synced, so the region is the one before or the snapshot's whole. The folder
// is another user's to write in, so the file is made new and never through a
// link of theirs.
const linkRegionScript = `set -eC; umask 077; f="$1"; d="${f%/*}"; t="$d/.region-restore"; trap 'rm -f "$t"' EXIT; rm -f "$t"; chown ` + linkOwner + ` "$d"; chmod 0700 "$d"; printf '%s\n' "$2" >"$t"; chown -h ` + linkOwner + ` "$t"; sync "$t"; mv -f -T "$t" "$f"; sync "$d"`

// writeLinkRegion puts the snapshot's relay region where the restored link
// service reads it (link.RegionFile), in place of this machine's, in the
// volume compose would make for it, made here where it is not there. It is the
// last part put back and the stack is stopped, so the link service next starts
// on it, and a restore refused or cut short before it leaves the machine's
// region as it was.
func (r *restorer) writeLinkRegion() error {
	ctx, cancel := r.detached(composeRunTimeout)
	defer cancel()
	project := access.ProjectName(".")
	volume := project + "_" + linkStateVolume
	if _, err := r.dockerOutput(ctx, "volume", "create",
		"--label", "com.docker.compose.project="+project,
		"--label", "com.docker.compose.volume="+linkStateVolume, volume); err != nil {
		return fmt.Errorf("docker could not make the volume %s, where the link keeps its relay region (%v)", volume, err)
	}
	folder := path.Dir(link.RegionFile)
	err := r.runStack(context.WithoutCancel(r.ctx), stackCall{
		mounts: []composeMount{{Type: "volume", Source: volume, Target: folder}}, writable: []string{folder}, capabilities: ownedWrites,
	}, "sh", "-c", linkRegionScript, "sh", link.RegionFile, strconv.Itoa(r.snap.region))
	if err != nil {
		return fmt.Errorf("the link's relay region could not be written (%v)", err)
	}
	return nil
}

// readerService is the service through whose image a snapshot reads the home's
// folders and a restore writes them: cyfrd's holds no program for it.
const readerService = "locus"

// checkTaken verifies a snapshot before writing its record. An update's
// snapshot belongs to the release it is leaving, whose CLI still reads the
// settings the switch removes.
func checkTaken(dir string, record snapshotManifest, retired []string) error {
	if _, err := checkSnapshot(dir, record, retired...); err != nil {
		return keptRefused{fmt.Errorf("a restore would refuse what was copied, since %w", err)}
	}
	return nil
}

// checkDeclared holds the declaration to the one home there is, the one whose
// snapshot was put back: a restore declared for none, or for another, is not
// declared.
func (r *restorer) checkDeclared() error {
	values, err := access.ReadEnvValues(r.snap.path(".env"))
	if err != nil {
		return fmt.Errorf("the snapshot's .env does not read (%v)", err)
	}
	own := values[access.InstanceVar]
	if len(r.declared) != 1 || r.declared[0].instance != own {
		said := r.declaredWords()
		r.declared = nil
		return fmt.Errorf("%s declared the restore %s, and it is to be declared in the one CYFR of the snapshot, and no other", declareWords, said)
	}
	return nil
}
