// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"cmp"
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
	for part, list := range s.manifest.Lists {
		if _, has := s.modes[part]; !s.parts[part] || !has && part != ".env" && part != rootsPart || !strings.HasPrefix(list, "D:P(") {
			return fmt.Errorf("snapshot.json records an access list of %q that it can hold none of (lists)", part)
		}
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
// gone, and else data with the permissions mode and on Windows the access list:
// the very one that was read from it, or, where saved, that of another place or
// time (access.KeepList). One of the person's own may be a link (readOwned), and
// the release's may not.
type folderFile struct {
	name   string
	data   []byte
	mode   os.FileMode
	list   string
	saved  bool
	gone   bool
	linked bool
	// only is, of a file that is to be gone, what has to be so of the one there
	// last thing before it is taken away; nil for nothing.
	only func() bool
	// plain is of the file of certificates, which goes to no place of CYFR's own
	// and through no link (plainPlace), and said how it is named to a person where
	// that is not by its name.
	plain bool
	said  string
}

// settle says on Windows who may open the file's temporary one.
func (f folderFile) settle(tmp string) error {
	switch {
	case f.list == "":
		return access.Settle(tmp, f.mode)
	case f.saved:
		return access.KeepList(tmp, f.list)
	}
	return access.GiveList(tmp, f.list)
}

// savedLists are the access lists, as snapshot.json records them (Lists), of the
// files of CYFR's folder that parts names, each by its part. Of one that holds
// settings it is told only where somebody shut the file: it is this account's
// alone otherwise. One that cannot be read is left out, and so is one there is
// none for: its permissions say it.
func savedLists(parts map[string]string) map[string]string {
	lists := map[string]string{}
	for part, name := range parts {
		list, err := access.ListOf(resolvedOr(name))
		if err != nil || part != composePart && part != caddyfile && !access.Shut(list) {
			continue
		}
		if list = access.Effective(list); list != "" {
			lists[part] = list
		}
	}
	return lists
}

// list is the access list a restore gives the snapshot's file part with the
// permissions mode, "" where they say it: one recorded that Windows does not read
// lets this account alone.
func (s *snapshotFiles) list(part string, mode os.FileMode) string {
	recorded, has := s.manifest.Lists[part]
	if !has {
		return access.ListFor(mode)
	}
	return cmp.Or(access.Effective(recorded), access.ListFor(0600))
}

// envFile is .env as a restore puts it in place with the text data.
func (s *snapshotFiles) envFile(data []byte) folderFile {
	return folderFile{name: ".env", data: data, mode: 0600, list: s.list(".env", 0600), saved: true, linked: true}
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
		if name == caddyfile && s.laidStill() {
			files = append(files, folderFile{name: name, gone: true, linked: true, only: s.laidStill})
		}
		if !s.parts[name] {
			continue
		}
		data, err := os.ReadFile(s.path(name))
		if err != nil {
			return nil, err
		}
		f := folderFile{name: name, data: data, mode: s.modes[name], list: s.list(name, s.modes[name]), saved: true, linked: true}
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
	now := folderFile{name: f.name, linked: f.linked, plain: f.plain, said: f.said}
	var err error
	if f.plain {
		if err = plainPlace(f.name); err != nil {
			return now, err
		}
	}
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
	list := now.list
	if f.saved {
		list = access.Effective(list)
	}
	return f.mode == now.mode && bytes.Equal(f.data, now.data) && (f.list == "" || f.list == list)
}

// same reports whether now, the file as it was read, is still what f says is there:
// its bytes and its permissions, or no file.
func (f folderFile) same(now folderFile) bool {
	return f.gone == now.gone && (f.gone || f.mode == now.mode && bytes.Equal(f.data, now.data))
}

// says is how the file is named to a person.
func (f folderFile) says() string { return cmp.Or(f.said, f.name) }

// at is where the file is: where a link at the name of one of the person's own
// leads.
func (f folderFile) at() string {
	if f.linked {
		return resolvedOr(f.name)
	}
	return f.name
}

// put is replace of the file as it stands, whatever it is, and answers whether it
// changed it.
func (f folderFile) put() (made bool, err error) {
	now, err := f.read()
	if err != nil {
		return false, err
	}
	change, err := f.replace(now)
	return change != nil, err
}

// lay gives the file's name to a file with what f is, written whole and on the disk
// beside it first, where held is there still as that is ready, and answers the file
// it made, as it was before it had the name.
func (f folderFile) lay(held folderFile) (folderFile, error) {
	left := folderFile{name: f.name, data: f.data, linked: f.linked, plain: f.plain, said: f.said}
	if !f.linked {
		if err := scaffold.MakeDir(filepath.ToSlash(filepath.Dir(f.name))); err != nil {
			return left, err
		}
	}
	at := f.at()
	settle := func(tmp, _ string) error { return f.settle(tmp) }
	err := writeFileFor(at, f.data, f.mode, settle, func(tmp, target string) error {
		info, err := os.Stat(tmp)
		if err != nil {
			return err
		}
		left.mode = access.ModeOf(tmp, info)
		if left.list, err = access.ListOf(tmp); err != nil {
			return err
		}
		looking(f.name)
		if now, err := f.read(); err != nil {
			return err
		} else if !held.same(now) || f.at() != at {
			return errAnother
		}
		return f.give(tmp, target, held.gone)
	})
	if errors.Is(err, errAnother) || errors.Is(err, fs.ErrExist) {
		err = f.another()
	}
	return left, err
}

// replaceFile gives one file the name of another (access.ReplaceFile). Tests stand in
// a disk that fails it.
var replaceFile = access.ReplaceFile

// give gives the file tmp the name target, in the place of the one there, and where
// fresh only while nothing is. One that is not the person's own goes to its name in
// CYFR's folder through an os.Root of it, so no link leads it elsewhere.
func (f folderFile) give(tmp, target string, fresh bool) error {
	switch {
	case f.linked && fresh:
		return access.PlaceFile(tmp, target)
	case f.linked:
		return replaceFile(tmp, target)
	}
	root, err := os.OpenRoot(".")
	if err != nil {
		return err
	}
	defer root.Close()
	beside := filepath.Join(filepath.Dir(f.name), filepath.Base(tmp))
	made, err := os.Stat(tmp)
	if err != nil {
		return err
	}
	if inside, err := root.Stat(beside); err != nil {
		return err
	} else if !os.SameFile(made, inside) {
		return fmt.Errorf("%s does not lie in this project", f.says())
	}
	if fresh {
		return root.Link(beside, f.name)
	}
	return root.Rename(beside, f.name)
}

// remove takes the file away where held is there still.
func (f folderFile) remove(held folderFile) error {
	root, err := os.OpenRoot(".")
	if err != nil {
		return err
	}
	defer root.Close()
	looking(f.name)
	if now, err := f.read(); err != nil {
		return err
	} else if !held.same(now) || f.only != nil && !f.only() {
		return f.another()
	}
	return root.Remove(f.name)
}

// sync makes what was done of the file durable.
func (f folderFile) sync() error {
	dir := filepath.Dir(f.at())
	if !fileExists(dir) {
		return nil
	}
	return syncDir(dir)
}

// refuseFolder refuses, before anything stops, a restore that could not give
// CYFR's folder the files of snap: it holds one of ownerFiles that snap does
// not, which would go on configuring what is put back, unless the update that took
// snap put it there (laidStill); what is at the name of one
// that is replaced is no file; or this account may not write where one goes. A
// file the person has made since is theirs, so it is named and not removed.
func refuseFolder(snap *snapshotFiles) error {
	refuse := func(format string, args ...any) error {
		return fmt.Errorf("%s cannot be restored: %s; nothing was changed", snap.dir, fmt.Sprintf(format, args...))
	}
	if err := refuseBeside(snap); err != nil {
		return err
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

// refuseBeside refuses where CYFR's folder holds a file that would go on
// configuring what is put back and that snap has not: one of ownerFiles, or another
// compose file than the ones compose is to read.
func refuseBeside(snap *snapshotFiles) error {
	if access.HasComposeFile(".") {
		if _, _, err := composeSet(); err != nil {
			return fmt.Errorf("%s cannot be restored: %v; nothing was changed", snap.dir, err)
		}
	}
	for _, name := range ownerFiles {
		if _, err := os.Lstat(name); err == nil && !snap.parts[name] && !(name == caddyfile && snap.laidStill()) {
			return fmt.Errorf("%s cannot be restored yet: CYFR's folder holds %s and the snapshot has none, so what is put back would run with it. Nothing was changed. Give it another name or move it out of the folder, then run `%s` again", snap.dir, name, restoreCommand(snap.dir))
		}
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

// holdFolder reads the files of CYFR's folder that the restore changes, which it
// does only while they are so, and that those the snapshot has not are not there,
// and refuses what refuseFolder does once more, since the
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
	r.files, r.held = files, map[string]folderFile{}
	all := append(slices.Clone(files), folderFile{name: ".env", linked: true})
	for _, name := range ownerFiles {
		if !r.snap.parts[name] {
			all = append(all, folderFile{name: name, linked: true})
		}
	}
	for _, f := range all {
		if r.held[f.name], err = f.read(); err != nil {
			return fmt.Errorf("%s does not read (%v)", f.name, err)
		}
	}
	if roots, err := r.snap.rootsFile(); err != nil {
		return err
	} else if roots != nil {
		if r.held[roots.name], err = roots.read(); err != nil {
			return fmt.Errorf("%s does not read (%v)", roots.says(), r.snap.rootsQuiet(err))
		}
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
		if err := r.change(f); err != nil {
			return fmt.Errorf("put %s in place: %w", f.name, err)
		}
	}
	return nil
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
