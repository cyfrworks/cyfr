// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strconv"
	"strings"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/scaffold"
)

// The files of CYFR's folder that say how it runs are parts of a snapshot
// beside its data, and a restore gives the folder the same set of them: those
// the snapshot holds as they were, and none that it does not. One of them may be
// a link that the person made to where they keep it: what it leads to is read,
// and written, and the link stays one.

const (
	composeName  = "docker-compose.yml"
	composePart  = "compose"
	caddyfile    = "Caddyfile"
	locusEnvFile = ".env.locus"
)

// ownerFiles are the files the person has beside docker-compose.yml and .env,
// or has not, each a part of a snapshot by its own name: what Caddy and Locus are
// configured by, and the override that compose reads after docker-compose.yml, by
// any of the names it takes one by.
var ownerFiles = append([]string{caddyfile, locusEnvFile}, access.ComposeOverrideFiles...)

// restoreFiles are the files of CYFR's folder that every restore replaces: its
// docker-compose.yml, its .env, and the seccomp profiles the compose file's
// services name, without which compose runs none of them.
var restoreFiles = append([]string{composeName, ".env"}, scaffold.SeccompProfiles...)

// readOwned is the file name of CYFR's folder, or the one a link there leads
// to, and its permissions. Only a name with nothing at it is fs.ErrNotExist.
func readOwned(name string) ([]byte, os.FileMode, error) {
	if _, err := os.Lstat(name); err != nil {
		return nil, 0, err
	}
	info, err := os.Stat(name)
	switch {
	case errors.Is(err, fs.ErrNotExist):
		return nil, 0, fmt.Errorf("%s is a link to a file that is not there", name)
	case err != nil:
		return nil, 0, err
	case !info.Mode().IsRegular():
		return nil, 0, fmt.Errorf("%s is not a file", name)
	}
	data, err := os.ReadFile(name)
	return data, access.ModeOf(name, info), err
}

// ownerFilesReady refuses, before anything stops, a CYFR whose files a snapshot
// could not hold: one of ownerFiles that does not read, or more than one
// override, of which compose would read one.
func (u *updater) ownerFilesReady() error {
	if _, _, err := composeSet(); err != nil {
		return fmt.Errorf("%v; %s", err, u.unchanged(nothingWasChanged))
	}
	for _, name := range ownerFiles {
		if _, _, err := readOwned(name); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return fmt.Errorf("A snapshot cannot hold %s, which does not read (%v); %s", name, err, u.unchanged(nothingWasChanged))
		}
	}
	return nil
}

// readOwnerFiles writes each of ownerFiles that is there into the new snapshot
// directory dir, and answers which, with the permissions a restore gives them and
// docker-compose.yml.
func readOwnerFiles(dir string) (parts []string, modes map[string]string, err error) {
	info, err := os.Stat(composeName)
	if err != nil {
		return nil, nil, err
	}
	modes = map[string]string{composePart: modeOf(composePart, access.ModeOf(composeName, info))}
	for _, name := range ownerFiles {
		data, mode, err := readOwned(name)
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err == nil {
			err = writeNewFile(filepath.Join(dir, name), data)
		}
		if err != nil {
			return nil, nil, fmt.Errorf("copy %s: %w", name, err)
		}
		parts, modes[name] = append(parts, name), modeOf(name, mode)
	}
	return parts, modes, nil
}

// modeOf is how snapshot.json records the permissions mode of part. On Windows,
// where a file is open to whoever its folder is unless somebody shut it, the ones
// that hold settings are recorded as this account's alone all the same.
func modeOf(part string, mode os.FileMode) string {
	if runtime.GOOS == "windows" && part != composePart && part != caddyfile {
		mode = 0o600
	}
	return fmt.Sprintf("%04o", mode.Perm())
}

var modePattern = regexp.MustCompile(`^0[0-7]{3}$`)

// checkModes refuses a record that does not say the permissions of exactly the
// files a restore gives back with the ones they had, and reads them.
func checkModes(s *snapshotFiles) error {
	s.modes = map[string]os.FileMode{}
	for _, part := range append([]string{composePart}, ownerFiles...) {
		mode, recorded := s.manifest.Modes[part]
		switch {
		case recorded != s.parts[part]:
			return fmt.Errorf("snapshot.json does not record the permissions of the files it lists (modes, %s)", part)
		case !recorded:
			continue
		case !modePattern.MatchString(mode):
			return fmt.Errorf("snapshot.json records %q as the permissions of %s", mode, part)
		}
		bits, _ := strconv.ParseUint(mode, 8, 32)
		s.modes[part] = os.FileMode(bits)
	}
	if len(s.modes) != len(s.manifest.Modes) {
		return errors.New("snapshot.json records permissions of what is no file of CYFR's folder in it (modes)")
	}
	return nil
}

// override is the snapshot's override file, "" for none.
func (s *snapshotFiles) override() string {
	for _, name := range access.ComposeOverrideFiles {
		if s.parts[name] {
			return name
		}
	}
	return ""
}

// folderFile is a file of CYFR's folder as a restore leaves it: no file where
// gone, and else data with the permissions mode and, where it was read from a
// Windows disk, the access list. One of the person's own may be a link
// (readOwned), and the release's may not.
type folderFile struct {
	name   string
	data   []byte
	mode   os.FileMode
	list   string
	gone   bool
	linked bool
}

// folderFiles are the files of CYFR's folder the snapshot gives it but .env,
// which the restore's bar is in, and the certificates (putRoots), in the order
// they are put in place: the ones compose reads last, so
// none of them names a file that is not there yet.
func (s *snapshotFiles) folderFiles() ([]folderFile, error) {
	var files []folderFile
	for _, name := range s.manifest.Scaffold {
		data, err := os.ReadFile(filepath.Join(s.path("scaffold"), filepath.FromSlash(name)))
		gone := errors.Is(err, fs.ErrNotExist)
		if err != nil && !gone {
			return nil, err
		}
		files = append(files, folderFile{name: filepath.FromSlash(name), data: data, mode: 0644, gone: gone})
	}
	for _, name := range append(slices.Clone(ownerFiles), composePart) {
		if _, laid := s.manifest.Laid[name]; laid {
			files = append(files, folderFile{name: name, gone: true, linked: true})
		}
		if !s.parts[name] {
			continue
		}
		data, err := os.ReadFile(s.path(name))
		if err != nil {
			return nil, err
		}
		f := folderFile{name: name, data: data, mode: s.modes[name], linked: true}
		if name == composePart {
			f.name = composeName
		}
		files = append(files, f)
	}
	return files, nil
}

// read is the file as it is now: gone where nothing is at its name.
func (f folderFile) read() (folderFile, error) {
	read := readProjectFile
	if f.linked {
		read = readOwned
	}
	now := folderFile{name: f.name, linked: f.linked}
	var err error
	if now.data, now.mode, err = read(f.name); errors.Is(err, fs.ErrNotExist) {
		now.gone = true
		return now, nil
	}
	if err == nil {
		now.list, err = access.ListOf(resolvedOr(f.name))
	}
	return now, err
}

// is reports whether now, the file as it was read, is what f is.
func (f folderFile) is(now folderFile) bool {
	if f.gone || now.gone {
		return f.gone == now.gone
	}
	return f.mode == now.mode && bytes.Equal(f.data, now.data) && (f.list == "" || f.list == now.list)
}

// put makes the file what f is, durably, and leaves one that is so already
// alone, so whatever else is true of it stays.
func (f folderFile) put() error {
	if now, err := f.read(); err == nil && f.is(now) {
		return nil
	}
	var err error
	switch {
	case f.gone:
		err = removeProjectFile(f.name)
	case f.linked:
		return f.write(access.ReplaceFile)
	default:
		if err = putProjectFile(f.name, f.data, f.mode); err == nil && f.list != "" {
			err = access.GiveList(f.name, f.list)
		}
	}
	if err != nil || !fileExists(filepath.Dir(f.name)) {
		return err
	}
	return syncDir(filepath.Dir(f.name))
}

// lay makes the file, one of the person's own, where nothing is at its name:
// whole or not at all, and fs.ErrExist where something is by then.
func (f folderFile) lay() error { return f.write(access.PlaceFile) }

// write writes the file whole beside its name, or the one a link there leads to,
// and has place give it that name, durably.
func (f folderFile) write(place func(from, to string) error) error {
	at := resolvedOr(f.name)
	if err := writeFileFor(at, f.data, f.mode, f.list, place); err != nil {
		return err
	}
	return access.SyncDir(filepath.Dir(at))
}

// digest is the file's bytes as snapshot.json names those the update laid.
func (f folderFile) digest() string {
	sum := sha256.Sum256(f.data)
	return hex.EncodeToString(sum[:])
}

// laidSince reports whether the file name of CYFR's folder is the one the update
// that took the snapshot laid where there was none: a file itself and not a link,
// which nobody has changed since.
func (s *snapshotFiles) laidSince(name string) bool {
	digest, laid := s.manifest.Laid[name]
	if info, err := os.Lstat(name); !laid || err != nil || !info.Mode().IsRegular() {
		return false
	}
	now, err := folderFile{name: name, linked: true}.read()
	return err == nil && now.digest() == digest
}

// refuseFolder refuses, before anything stops, a restore that could not give
// CYFR's folder the files of snap: it holds one of ownerFiles that snap does
// not, which would go on configuring what is put back, unless the update that took
// snap laid it (laidSince); what is at the name of one
// that is replaced is no file; or this account may not write where one goes. A
// file the person has made since is theirs, so it is named and not removed.
func refuseFolder(snap *snapshotFiles) error {
	refuse := func(format string, args ...any) error {
		return fmt.Errorf("%s cannot be restored: %s; nothing was changed", snap.dir, fmt.Sprintf(format, args...))
	}
	if access.HasComposeFile(".") {
		if _, _, err := composeSet(); err != nil {
			return refuse("%v", err)
		}
	}
	for _, name := range ownerFiles {
		if _, err := os.Lstat(name); err == nil && !snap.parts[name] && !snap.laidSince(name) {
			return fmt.Errorf("%s cannot be restored yet: CYFR's folder holds %s and the snapshot has none, so what is put back would run with it. Nothing was changed. Give it another name or move it out of the folder, then run 'cyfr restore %s' again", snap.dir, name, snap.dir)
		}
	}
	root, err := os.OpenRoot(".")
	if err != nil {
		return err
	}
	defer root.Close()
	for _, name := range snap.manifest.Scaffold {
		if _, err := root.Stat(filepath.FromSlash(path.Dir(name))); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return refuse("the directory of its scaffold file %s does not lie in this project (%v)", name, err)
		}
	}
	files, err := snap.folderFiles()
	if err != nil {
		return refuse("%v", err)
	}
	places := []string{"."}
	for _, f := range append(files, folderFile{name: ".env", linked: true}) {
		now, err := f.read()
		if err != nil {
			return refuse("%s in CYFR's folder cannot be replaced (%v)", f.name, err)
		}
		if f.gone && now.gone {
			continue
		}
		at := f.name
		if f.linked {
			at = resolvedOr(at)
		}
		places = append(places, filepath.Dir(at))
	}
	if err := firstUnwritable(places); err != nil {
		return fmt.Errorf("cyfr restore cannot put the snapshot back: this account may not write %v; nothing was changed", strings.TrimPrefix(err.Error(), "write "))
	}
	return nil
}

// composeSet is the compose files of CYFR's folder: docker-compose.yml, which is
// the one that a snapshot holds and a restore puts back, and the override compose
// reads after it, "" for none. It is refused where compose would read another
// or would have to pick one.
func composeSet() (main, override string, err error) {
	main, override, err = access.DefaultFiles(".")
	if err != nil {
		return "", "", errors.New(strings.TrimPrefix(err.Error(), "access: "))
	}
	if main != composeName {
		return "", "", fmt.Errorf("the project's compose file is %s, and cyfr keeps a snapshot's as %s; rename it %s", main, composeName, composeName)
	}
	return main, override, nil
}

// holdFolder reads the files of CYFR's folder that the restore replaces, for a
// refusal to put back, and refuses what refuseFolder does once more, since the
// folder may have changed until the stop was through.
func (r *restorer) holdFolder() error {
	r.barredBy, _ = restoreBarred(".env")
	if err := refuseFolder(r.snap); err != nil {
		return err
	}
	files, err := r.snap.folderFiles()
	if err != nil {
		return err
	}
	r.files = files
	for _, f := range files {
		now, err := f.read()
		if err != nil {
			return fmt.Errorf("%s does not read (%v)", f.name, err)
		}
		r.held = append(r.held, now)
	}
	env, err := folderFile{name: ".env", linked: true}.read()
	if err != nil {
		return fmt.Errorf(".env does not read (%v)", err)
	}
	r.heldEnv = &env
	if roots := r.snap.rootsHere(); roots != "" {
		now, err := folderFile{name: roots}.read()
		if err != nil {
			return fmt.Errorf("%s does not read (%v)", r.snap.rootsSaid(roots), r.snap.rootsQuiet(err))
		}
		r.heldRoots = &now
	}
	return nil
}

// putFolderFiles puts the snapshot's files of CYFR's folder in place, but the
// ones compose reads where composed is not, and those alone where it is.
func (r *restorer) putFolderFiles(composed bool) error {
	for _, f := range r.files {
		if composed != (f.name == composeName || slices.Contains(access.ComposeOverrideFiles, f.name)) {
			continue
		}
		r.made = append(r.made, absentDirs(filepath.Dir(f.name))...)
		if err := f.put(); err != nil {
			return fmt.Errorf("put %s in place: %w", f.name, err)
		}
	}
	return nil
}

// putBackHeld gives every file of CYFR's folder that the restore replaced back
// as it was, each with the permissions it had, .env and the bar in it last; and
// the one of certificates through an os.Root of the folder and no link
// (plainPlace).
func (r *restorer) putBackHeld() error {
	var errs []error
	if f := r.heldRoots; f != nil {
		err := plainPlace(f.name)
		if err == nil {
			err = f.put()
		}
		errs = append(errs, r.snap.rootsQuiet(err))
	}
	for _, f := range slices.Backward(r.held) {
		errs = append(errs, f.put())
	}
	err := errors.Join(errs...)
	if err == nil && r.heldEnv != nil {
		err = r.heldEnv.put()
	}
	if head, headErr := r.engine.Head(); headErr == nil {
		r.head = head
	}
	return err
}

// absentDirs are the folder p and those above it that are not there, the topmost
// first.
func absentDirs(p string) []string {
	var absent []string
	for q := p; ; q = filepath.Dir(q) {
		if _, err := os.Lstat(q); !errors.Is(err, fs.ErrNotExist) || filepath.Dir(q) == q {
			return absent
		}
		absent = append([]string{q}, absent...)
	}
}
