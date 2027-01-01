// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"crypto/x509"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/scaffold"
)

// rootsPart is the snapshot's copy of the file of certificates .env names
// (access.RootsVar), without which CYFR does not start: a CYFR whose .env names
// none has no such part.
const rootsPart = "certificate-roots"

// rootsFile is the file of certificates that the .env values of the CYFR in the
// working directory name, "" for none.
func rootsFile(values map[string]string) string { return access.RootsFile(".", values) }

// rootsHere is where in CYFR's folder, the working directory, the snapshot's
// file of certificates lies, by its path there: "" where it holds none, or its
// .env names one outside of the folder (rootsOutside).
func (s *snapshotFiles) rootsHere() string { return folderPath(s.roots) }

// rootsOutside is where the snapshot's .env names its file of certificates
// outside of CYFR's folder, where a restore writes nothing: "" for one in it,
// or none.
func (s *snapshotFiles) rootsOutside() string {
	if s.roots == "" || s.rootsHere() != "" {
		return ""
	}
	return s.roots
}

// rootsFault is a rule that a file of certificates breaks, at the path it is broken
// at, "" for the file's own bytes.
type rootsFault struct{ at, rule string }

func (f rootsFault) Error() string { return strings.TrimSpace(f.at + " " + f.rule) }

// quietly is err, of the file of certificates that a .env names. Of a value that is
// not said as it is (plain, access.SaysRoots) it says the rule broken alone, with no
// path that was made of it, whole or in part.
func quietly(plain bool, err error) error {
	if err == nil || plain {
		return err
	}
	var fault rootsFault
	var at *fs.PathError
	var link *os.LinkError
	switch {
	case errors.As(err, &fault) && fault.at == "":
		return fault
	case errors.As(err, &fault):
		return rootsFault{"what it names", fault.rule}
	case errors.As(err, &at):
		return at.Err
	case errors.As(err, &link):
		return link.Err
	}
	return errors.New("it cannot be used")
}

// rootsQuiet is err as quietly says it of the snapshot's certificates, and
// rootsSaid place, a path made of what its .env names, as it is said: not at all
// where that is none.
func (s *snapshotFiles) rootsQuiet(err error) error { return quietly(s.rootsPlain, err) }

func (s *snapshotFiles) rootsSaid(place string) string {
	if s.rootsPlain {
		return place
	}
	return "the place it names"
}

// folderPath is the path in the working directory of the file name, "" for one
// that is not in it. A name from the root of the disk is in it by the folder's
// own path too, where a link leads there.
func folderPath(name string) string {
	if name == "" {
		return ""
	}
	if !filepath.IsAbs(name) {
		if name = filepath.Clean(name); filepath.IsLocal(name) {
			return name
		}
		return ""
	}
	folder, err := os.Getwd()
	if err != nil {
		return ""
	}
	for _, at := range []string{folder, resolvedOr(folder)} {
		if rel, err := filepath.Rel(at, name); err == nil && filepath.IsLocal(rel) {
			return rel
		}
	}
	return ""
}

// ownPlaces are the folders of CYFR's folder that hold what CYFR itself keeps,
// and ownFiles the files in it that cyfr writes: no file of certificates is
// one of them (ownPlace).
var (
	ownPlaces = []string{".cyfr", "data", snapshotsFolder}
	ownFiles  = slices.Concat(restoreFiles, access.ComposeMainFiles, ownerFiles, []string{".env.example", ".gitignore", nginxSiteFile})
)

// ownPlace is whether here, a path in CYFR's folder, is the folder itself, or a
// place of CYFR's own in it or below one, which a restore of certificates would
// write over or make a folder of. Names are held alike whatever their case, as a
// disk may hold them.
func ownPlace(here string) bool {
	name := strings.ToLower(filepath.ToSlash(here))
	if name == "." || scaffold.HoldsManaged(name) {
		return true
	}
	for at := name; at != "."; at = path.Dir(at) {
		if slices.Contains(ownPlaces, at) || scaffold.IsManaged(at) || slices.ContainsFunc(ownFiles, func(own string) bool { return strings.EqualFold(own, at) }) {
			return true
		}
	}
	return false
}

// plainPlace is why here, a path in CYFR's folder, is no place of a file of
// certificates: it is CYFR's own (ownPlace), or a link lies on the way to it or
// at it, which could lead anywhere, or it is no file. A place where nothing is
// yet is one.
func plainPlace(here string) error {
	if ownPlace(here) {
		return rootsFault{here, "is a place that CYFR uses itself"}
	}
	root, err := os.OpenRoot(".")
	if err != nil {
		return err
	}
	defer root.Close()
	parts := strings.Split(here, string(filepath.Separator))
	for i := range parts {
		at := filepath.Join(parts[:i+1]...)
		info, err := root.Lstat(at)
		switch last := i == len(parts)-1; {
		case errors.Is(err, fs.ErrNotExist):
			return nil
		case err != nil:
			return err
		case info.Mode()&fs.ModeSymlink != 0:
			return rootsFault{at, "is a link, which is not followed there: put the file itself there, or have " + access.RootsVar + " name the file it leads to by its full path"}
		case last && !info.Mode().IsRegular():
			return rootsFault{at, "is not a file"}
		case !last && !info.IsDir():
			return rootsFault{at, "is not a folder"}
		}
	}
	return nil
}

// usableRoots is why data is no file of certificates: it holds none, or one
// that does not read.
func usableRoots(data []byte) error {
	read := 0
	for rest := data; ; {
		var block *pem.Block
		if block, rest = pem.Decode(rest); block == nil {
			break
		}
		if block.Type != "CERTIFICATE" {
			continue
		}
		if _, err := x509.ParseCertificate(block.Bytes); err != nil {
			return rootsFault{rule: fmt.Sprintf("a certificate in it could not be read (%v)", err)}
		}
		read++
	}
	switch begun := strings.Count(string(data), "-----BEGIN CERTIFICATE-----"); {
	case begun == 0:
		return rootsFault{rule: "it holds no certificate (PEM)"}
	case begun != read:
		return rootsFault{rule: "a certificate in it is not complete"}
	}
	return nil
}

// theRoots are the certificates in the file name, as the .env of the CYFR in the
// working directory names it: in CYFR's folder a file itself (plainPlace), read
// through an os.Root of it.
func theRoots(name string) ([]byte, error) {
	var data []byte
	var err error
	if here := folderPath(name); here == "" {
		data, err = os.ReadFile(name)
	} else if err = plainPlace(here); err == nil {
		data, _, err = readProjectFile(here)
	}
	if err == nil {
		err = usableRoots(data)
	}
	return data, err
}

// rootsReady refuses, before anything stops, a snapshot of a CYFR whose file of
// certificates no restore would put back, or that does not read.
func (u *updater) rootsReady() error {
	values, err := access.ReadEnvValues(".env")
	if err != nil {
		return err
	}
	if name := rootsFile(values); name != "" {
		if _, err := theRoots(name); err != nil {
			return u.redactor().Err(fmt.Errorf("The certificates that %s names in .env cannot go into a backup (%v), so cyfr %s cannot make one; %s", access.RootsVar, quietly(access.SaysRoots(".", values[access.RootsVar]), err), u.command, u.unchanged(nothingWasChanged)))
		}
	}
	return nil
}

// readRoots copies the file of certificates into the new snapshot directory
// dir, and answers whether there is one.
func readRoots(dir string) (bool, error) {
	values, err := access.ReadEnvValues(".env")
	if err != nil {
		return false, err
	}
	name := rootsFile(values)
	if name == "" {
		return false, nil
	}
	data, err := theRoots(name)
	if err == nil {
		err = writeNewFile(filepath.Join(dir, rootsPart), data)
	}
	if err != nil {
		return false, fmt.Errorf("the certificates %s names could not be copied (%w)", access.RootsVar, quietly(access.SaysRoots(".", values[access.RootsVar]), err))
	}
	return true, nil
}

// refuseMissingRoots is missingRoots, redacted as the snapshot's .env has it.
func refuseMissingRoots(snap *snapshotFiles) error {
	return access.NewRedactor(snap.at).Err(missingRoots(snap))
}

// missingRoots refuses, before anything stops, a snapshot whose file of
// certificates could not be where its .env names it: one outside of CYFR's
// folder that is not there, or is none, since a restore writes nothing outside,
// or one in it that is no plain file there (plainPlace), or that this account
// may not write.
func missingRoots(snap *snapshotFiles) error {
	if outside := snap.rootsOutside(); outside != "" {
		_, err := theRoots(outside)
		if err != nil && !snap.rootsPlain {
			return fmt.Errorf("%s cannot be restored yet: its .env names certificates in a file outside CYFR's folder (%s), which could not be read there (%v). Nothing was changed. Copy them there from the backup first, %s", snap.dir, access.RootsVar, snap.rootsQuiet(err), filepath.Join(snap.dir, rootsPart))
		}
		if err != nil {
			return fmt.Errorf("%s cannot be restored yet: its .env names certificates in %s (%s), outside CYFR's folder, which could not be read there (%v). Nothing was changed. Copy them there from the backup first:\n  %s", snap.dir, outside, access.RootsVar, err, shellQuote([]string{"cp", filepath.Join(snap.dir, rootsPart), outside}))
		}
		return nil
	}
	here := snap.rootsHere()
	if here == "" {
		return nil
	}
	if err := plainPlace(here); err != nil {
		return fmt.Errorf("%s cannot be restored yet: its certificates cannot go to %s, where its .env names them (%s): %v. Nothing was changed", snap.dir, snap.rootsSaid(here), access.RootsVar, snap.rootsQuiet(err))
	}
	if err := firstUnwritable([]string{filepath.Dir(here)}); err != nil {
		return fmt.Errorf("cyfr restore cannot restore the certificates, because this account does not have permission to write %s (%s); nothing was changed", snap.rootsSaid(filepath.Dir(here)), access.RootsVar)
	}
	return nil
}

// earlyRoots is the snapshot's file of certificates put in its place before the
// stop, where CYFR's own .env names the very file and it is gone: nothing of the
// stack is asked, so not even stopped, while .env names a file that is not there.
// It holds until the restore puts the parts back (stay), and a restore that ends
// before that takes it away again, with the folders made for it.
type earlyRoots struct {
	out, errOut io.Writer
	snap        *snapshotFiles
	made        []string
	change      *fileChange
}

// put puts the file there. The caller holds the stack's lock.
func (e *earlyRoots) put(snap *snapshotFiles) error {
	here := snap.rootsHere()
	values, err := access.ReadEnvValues(".env")
	if here == "" || err != nil || folderPath(rootsFile(values)) != here {
		return nil
	}
	if _, _, err := readProjectFile(here); !errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	e.snap, e.made = snap, absentDirs(filepath.Dir(here))
	if e.change, err = putRoots(snap, folderFile{gone: true}); err != nil {
		return access.NewRedactor(snap.at).Err(fmt.Errorf("%v; nothing else was changed", err))
	}
	if snap.rootsPlain {
		fmt.Fprintf(e.out, "Restored %s, the certificates that %s names, which were missing.\n", here, access.RootsVar)
	} else {
		fmt.Fprintf(e.out, "Restored the certificates that %s names, which were missing.\n", access.RootsVar)
	}
	return nil
}

func (e *earlyRoots) stay() { e.change, e.made = nil, nil }

// takeBack takes the file away again where it stays no longer, once, and leaves
// one that somebody changed since.
func (e *earlyRoots) takeBack() {
	if e.change != nil {
		undone, err := e.change.undo()
		switch {
		case err != nil:
			fmt.Fprintf(e.errOut, "Warning: the certificates that %s names, which were missing before the restore, could not be removed again (%v).\n", access.RootsVar, e.snap.rootsQuiet(err))
		case undone:
			fmt.Fprintf(e.out, "Removed the certificates that %s names again, because they were missing before.\n", access.RootsVar)
		default:
			fmt.Fprintf(e.out, "The certificates that %s names, which were missing before, stay as they are, because someone changed them since.\n", access.RootsVar)
		}
	}
	for _, dir := range slices.Backward(e.made) {
		os.Remove(dir)
	}
	e.stay()
}

// rootsFile is the snapshot's file of certificates as a restore puts it where its
// .env names it in CYFR's folder, nil for none there: this account's alone unless
// somebody had shut it to others than that.
func (s *snapshotFiles) rootsFile() (*folderFile, error) {
	here := s.rootsHere()
	if here == "" {
		return nil, nil
	}
	data, err := os.ReadFile(s.path(rootsPart))
	if err != nil {
		return nil, fmt.Errorf("its %s could not be read (%w)", rootsPart, err)
	}
	return &folderFile{name: here, data: data, mode: 0o600, list: s.list(rootsPart, 0o600), saved: true, plain: true, said: s.rootsSaid(here)}, nil
}

// putRoots puts that file in the place of the one that is held, and answers the
// change (replace).
func putRoots(snap *snapshotFiles, held folderFile) (*fileChange, error) {
	f, err := snap.rootsFile()
	if err != nil || f == nil {
		return nil, err
	}
	change, err := f.replace(held)
	if err != nil {
		err = fmt.Errorf("put the certificates %s names in %s: %w", access.RootsVar, f.says(), snap.rootsQuiet(err))
	}
	return change, err
}
