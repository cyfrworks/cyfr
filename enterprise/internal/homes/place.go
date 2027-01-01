// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
)

// place is the parent of a home's three folders. Its two users have a folder
// each that the other cannot enter, and one between them for their sockets.
type place string

func (p place) home() string   { return filepath.Join(string(p), "home") }
func (p place) teller() string { return filepath.Join(string(p), "teller") }
func (p place) run() string    { return filepath.Join(string(p), "run") }

// bundle is what the teller of a home keeps as it came here, sealed to the key in that one's folder, for as
// long as it has not said that all of it is in its place there. It opens by that key alone, and is beside the
// folder, whose files are the teller's own: a backup that has the one has the other.
func (p place) bundle() string { return filepath.Join(string(p), "import.bundle") }

// incoming is where what the teller of a home that this node stands by for keeps
// comes to, and takes the place of the teller's folder from, once all of it is there.
func (p place) incoming() string { return filepath.Join(string(p), "incoming") }

func (p place) httpSocket() string   { return filepath.Join(p.run(), "http.sock") }
func (p place) tellerSocket() string { return filepath.Join(p.run(), "teller.sock") }

// replicaSocket is where a home that is kept in object storage as well is
// relayed to that.
func (p place) replicaSocket() string { return filepath.Join(p.run(), "replica.sock") }

// witnessSocket is where a home is told how far it had come, and says that it has
// come further. No socket there has a longer name.
func (p place) witnessSocket() string { return filepath.Join(p.run(), "witness.sock") }

// placeSocket is where a home asks for a place on another node.
func (p place) placeSocket() string { return filepath.Join(p.run(), "place.sock") }

// LociFile is the name of the file that says to a home's teller who the home's Loci are,
// where the home may be placed on other nodes than its own. It is in the home's folder
// itself, which is root's: in the one for their sockets either of the home's two users
// could make it first, and a home would say itself who its Locus is.
const LociFile = "loci.json"

func (p place) loci() string { return filepath.Join(string(p), LociFile) }

// forgets takes away what an opening of the home before this process said of its Loci,
// and what was half written of it.
func (p place) forgets() error {
	all, err := os.ReadDir(string(p))
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	for _, one := range all {
		if strings.HasPrefix(one.Name(), LociFile) {
			err = errors.Join(err, os.Remove(filepath.Join(string(p), one.Name())))
		}
	}
	return err
}

// owners are whose a home's folders are: the machine's own user, the home's
// two and the group they share, which has the number of cyfrd's user.
type owners struct{ machine, machineGroup, cyfrd, teller, group int }

// folder is one of them as it is to be.
type folder struct {
	path       string
	mode       fs.FileMode
	uid, group int
}

func (p place) folders(by owners) []folder {
	return []folder{
		// Its users pass through it, and do not list it.
		{string(p), 0o711, by.machine, by.machineGroup},
		p.own(by),
		tellers(p.teller(), by),
		// Each makes its own socket there, and takes nobody else's away.
		{p.run(), fs.ModeSticky | 0o770, by.machine, by.group},
	}
}

// own is the folder that the home's cyfrd alone enters.
func (p place) own(by owners) folder { return folder{p.home(), 0o700, by.cyfrd, by.group} }

// tellers is a folder at the path that the home's teller alone enters.
func tellers(path string, by owners) folder { return folder{path, 0o700, by.teller, by.group} }

// make makes the folders, of which there is none yet. It leaves nothing
// behind when it fails.
func (p place) make(by owners) (err error) {
	if longest := p.witnessSocket(); len(longest) > control.MaxSocketPath {
		return fmt.Errorf("%s is longer than the path of a socket may be", longest)
	}
	if err := os.Mkdir(string(p), 0o700); err != nil {
		return err
	}
	defer func() {
		if err != nil {
			err = errors.Join(err, os.RemoveAll(string(p)))
		}
	}()
	for _, one := range p.folders(by) {
		if one.path != string(p) {
			if err := os.Mkdir(one.path, 0o700); err != nil {
				return err
			}
		}
		if err := one.give(by.machine); err != nil {
			return err
		}
	}
	return errors.Join(syncFolder(string(p)), syncFolder(filepath.Dir(string(p))))
}

// give has the folder, which is the machine's own user's, be as it is to be.
// It is given away last: another user's folder is not this one's to change
// without a right that nothing else here needs.
func (f folder) give(machine int) error {
	return errors.Join(os.Lchown(f.path, machine, f.group), os.Chmod(f.path, f.mode), os.Lchown(f.path, f.uid, f.group))
}

// check fails unless every folder is there, and is as make left it: a home
// is not started over one that another user could have been in. The one for
// their sockets has nothing that is kept, and is no part of a snapshot: it is
// made where there is none.
func (p place) check(by owners) error {
	for _, one := range p.folders(by) {
		if one.path == p.run() {
			if err := os.Mkdir(one.path, 0o700); err == nil {
				err = one.give(by.machine)
				if err != nil {
					return err
				}
			} else if !errors.Is(err, fs.ErrExist) {
				return err
			}
		}
		if err := one.check(); err != nil {
			return err
		}
	}
	return nil
}

// check fails unless the folder is there, and as it is to be.
func (f folder) check() error {
	about, err := os.Lstat(f.path)
	if err != nil {
		return err
	}
	if about.Mode() != fs.ModeDir|f.mode {
		return fmt.Errorf("%s has mode %v and not %v", f.path, about.Mode(), fs.ModeDir|f.mode)
	}
	if is := about.Sys().(*syscall.Stat_t); int(is.Uid) != f.uid || int(is.Gid) != f.group {
		return fmt.Errorf("%s is of user %d and group %d, and not of %d and %d", f.path, is.Uid, is.Gid, f.uid, f.group)
	}
	return nil
}

// writes has the file be what the text is, whole or not at all, and survive a power cut.
func writes(path string, text []byte) error {
	file, err := os.OpenFile(path+".new", os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	_, err = file.Write(text)
	if err := errors.Join(err, file.Sync(), file.Close()); err != nil {
		return err
	}
	if err := os.Rename(path+".new", path); err != nil {
		return err
	}
	return syncFolder(filepath.Dir(path))
}

func syncFolder(path string) error {
	folder, err := os.Open(path)
	if err != nil {
		return err
	}
	return errors.Join(folder.Sync(), folder.Close())
}
