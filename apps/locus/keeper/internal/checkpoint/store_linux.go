// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package checkpoint

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"syscall"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/residue"
)

// A store's folder on its encrypted volume, both of its folders the keeper's:
//
//	machines/<uid>-<random>/   one for each VMM that may be checkpointed, made
//	    memory                 by its uid as its home is, 0700 and that uid's:
//	    vmstate                the VMM writes the two files itself, so they are
//	                           its uid's, 0600. The uid is its person's disk's,
//	                           which runs nothing else, and the VMM's space is
//	                           given this one folder of the store.
//	manifests/<person>-<sequence>/   the keeper's alone, 0700
//	    manifest.json, manifest.mac  0600
//
// The keeper holds no capability over files, so it can neither hand the VMM a
// file of its own nor take the VMM's: what the VMM wrote is trusted by the
// manifest's digests of it, taken once the machine is paused.
const (
	machinesDir  = "machines"
	manifestsDir = "manifests"
	memoryFile   = "memory"
	stateFile    = "vmstate"
	manifestFile = "manifest.json"
	codeFile     = "manifest.mac"
)

// Store is this start of the keeper's checkpoints.
type Store struct {
	root string
	// mount is the volume's own mount, which nothing mounted at a place in it
	// is on, its own device's folders among that.
	mount  uint64
	keeper string
	host   Host
	key    [32]byte
}

// Open opens the store on the volume mounted at root, for the start keeper of
// the keeper, once host finds it encrypted, and removes everything an earlier
// start left there: none of it can be resumed.
func Open(root, keeper string, host Host) (*Store, error) {
	s := &Store{root: root, keeper: keeper, host: host}
	if err := s.host.Encrypted(root); err != nil {
		return nil, err
	}
	var err error
	if s.mount, err = residue.MountOf(unix.AT_FDCWD, root); err != nil {
		return nil, fmt.Errorf("%s: %w: %w", root, ErrNotEncrypted, err)
	}
	// Read returns no error: it ends the process first.
	_, _ = rand.Read(s.key[:])
	// The volume's own folder is passed through by every machine's uid, and
	// named by none.
	modes := map[string]fs.FileMode{root: fs.ModeDir | 0o711, filepath.Join(root, machinesDir): home.RootMode, filepath.Join(root, manifestsDir): fs.ModeDir | 0o700}
	for dir, mode := range modes {
		if err := os.Mkdir(dir, mode.Perm()); err != nil && !errors.Is(err, fs.ErrExist) {
			return nil, err
		}
		info, err := os.Lstat(dir)
		if err != nil {
			return nil, err
		}
		if st, ok := info.Sys().(*syscall.Stat_t); !ok || !info.IsDir() || int(st.Uid) != os.Getuid() {
			return nil, fmt.Errorf("%s is not the keeper's folder", dir)
		}
	}
	// Nothing there is changed before all of it is known to be the volume's.
	if err := s.Check(); err != nil {
		return nil, err
	}
	for dir, mode := range modes {
		if err := s.chmod(dir, mode); err != nil {
			return nil, err
		}
	}
	return s, s.clear()
}

// chmod gives the store's folder dir mode, once what was opened there is known to
// be the volume's.
func (s *Store) chmod(dir string, mode fs.FileMode) error {
	f, err := os.OpenFile(dir, os.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW, 0)
	if err != nil {
		return err
	}
	defer f.Close()
	if err := s.isOnVolume(f); err != nil {
		return err
	}
	return f.Chmod(mode)
}

// clear removes everything in the store, and nothing that is mounted in it.
func (s *Store) clear() error {
	left, err := os.ReadDir(filepath.Join(s.root, manifestsDir))
	if err != nil {
		return err
	}
	var errs []error
	for _, e := range left {
		errs = append(errs, s.removeManifest(filepath.Join(s.root, manifestsDir, e.Name())))
	}
	if left, err = os.ReadDir(filepath.Join(s.root, machinesDir)); err != nil {
		return err
	}
	for _, e := range left {
		errs = append(errs, s.Remove(filepath.Join(s.root, machinesDir, e.Name())))
	}
	return errors.Join(errs...)
}

// Check answers nil while the store is on an encrypted volume, and each of its
// own folders and of folders, a VMM's, on that very device and mount: nothing
// mounted below it is it, a folder of the same device neither. It is asked at the start and again before anything is written or
// resumed, so a volume unmounted since is never written past.
func (s *Store) Check(folders ...string) error {
	if err := s.host.Encrypted(s.root); err != nil {
		return err
	}
	return s.onVolume(append([]string{filepath.Join(s.root, machinesDir), filepath.Join(s.root, manifestsDir)}, folders...)...)
}

// onVolume answers nil where the volume is the one the store was opened on and
// each of folders is on its own device and mount.
func (s *Store) onVolume(folders ...string) error {
	volume, err := s.host.Device(s.root)
	if err != nil {
		return fmt.Errorf("%s: %w: %w", s.root, ErrNotEncrypted, err)
	}
	for _, path := range append([]string{s.root}, folders...) {
		on, err := residue.MountOf(unix.AT_FDCWD, path)
		if err != nil {
			return fmt.Errorf("%s: %w: %w", path, ErrNotEncrypted, err)
		}
		if on != s.mount {
			return fmt.Errorf("%s: %w: something is mounted there that is not the volume", path, ErrNotEncrypted)
		}
	}
	for _, dir := range folders {
		on, err := s.host.Device(dir)
		switch {
		case err != nil:
			return fmt.Errorf("%s: %w: %w", dir, ErrNotEncrypted, err)
		case on != volume:
			return fmt.Errorf("%s: %w: it is on device %d:%d, not the volume's %d:%d", dir, ErrNotEncrypted,
				unix.Major(on), unix.Minor(on), unix.Major(volume), unix.Minor(volume))
		}
	}
	return nil
}

// isOnVolume answers nil where the open file f is on the volume's own mount.
func (s *Store) isOnVolume(f *os.File) error {
	on, err := residue.MountOf(int(f.Fd()), "")
	if err != nil {
		return fmt.Errorf("%s: %w: %w", f.Name(), ErrNotEncrypted, err)
	}
	if on != s.mount {
		return fmt.Errorf("%s: %w: it is mounted there, and is not the volume's", f.Name(), ErrNotEncrypted)
	}
	return nil
}

// Room answers nil where the volume has bytes free, and an eighth of itself
// beside them.
func (s *Store) Room(bytes uint64) error {
	var st unix.Statfs_t
	if err := unix.Statfs(s.root, &st); err != nil {
		return err
	}
	block := uint64(st.Bsize)
	if free, keep := st.Bavail*block, st.Blocks*block/8; free < bytes+keep {
		return fmt.Errorf("%d MiB are free on it, and a checkpoint of %d MiB leaves less than an eighth of it", free>>20, bytes>>20)
	}
	return nil
}

// Folder makes a folder for one VMM of uid's.
func (s *Store) Folder(uid int) (string, error) {
	if err := s.Check(); err != nil {
		return "", err
	}
	name, err := home.NewName(uid)
	if err != nil {
		return "", err
	}
	dir := filepath.Join(s.root, machinesDir, name)
	if err := home.AsFileIDs(uid, uid, func() error { return os.Mkdir(dir, 0o700) }); err != nil {
		return "", err
	}
	if err := s.Check(dir); err != nil {
		// Only as the empty folder it was made.
		return "", errors.Join(err, home.AsFileIDs(uid, uid, func() error { return os.Remove(dir) }))
	}
	return dir, nil
}

// Memory and State are the paths of a folder's two files.
func Memory(folder string) string { return filepath.Join(folder, memoryFile) }
func State(folder string) string  { return filepath.Join(folder, stateFile) }

// Remove removes a VMM's folder and what is in it, as whoever owns it, whatever
// a VMM made of it: no link is followed, and a folder closed to its own uid is
// opened. What is mounted there, or below it, stays and is an error. One already
// gone is no error.
func (s *Store) Remove(folder string) error {
	if filepath.Dir(folder) != filepath.Join(s.root, machinesDir) {
		return fmt.Errorf("%s is no folder of the store", folder)
	}
	info, err := s.entry(folder)
	if info == nil {
		return err
	}
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return fmt.Errorf("%s: no ownership information", folder)
	}
	return home.AsFileIDs(int(st.Uid), int(st.Gid), func() error { return residue.RemovePath(folder, int(st.Uid)) })
}

// entry is the entry at path, of one of the store's two folders, once that folder
// and the entry, where it is one too, are known to be the volume's; nil for none.
func (s *Store) entry(path string) (os.FileInfo, error) {
	info, err := os.Lstat(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	folders := []string{filepath.Dir(path)}
	if info.IsDir() {
		folders = append(folders, path)
	}
	if err := s.onVolume(folders...); err != nil {
		return nil, err
	}
	return info, nil
}

// Empty removes a folder's two files, whose VMM has mapped what it needs of
// them: no other can be given them.
func (s *Store) Empty(folder string, uid int) error {
	if err := s.onVolume(filepath.Dir(folder), folder); err != nil {
		return err
	}
	return home.AsFileIDs(uid, uid, func() error {
		for _, path := range []string{Memory(folder), State(folder)} {
			if err := residue.RemovePath(path, uid); err != nil {
				return err
			}
		}
		return syncDir(folder)
	})
}

// maxStateBytes is far past what a VMM's state takes, some hundred KiB and a few
// for each processor.
const maxStateBytes = 16 << 20

// digests are what the folder's two files and the disk at image hold, of a
// machine of memoryMiB. The files are uid's own regular ones, of no other link,
// no one else's and no larger than each may be, and the two are the volume's.
func (s *Store) digests(ctx context.Context, folder, image string, uid, memoryMiB int, trim bool) (memory, state, disk string, err error) {
	digest := func(path string, flags int, most int64, trim bool) (string, error) {
		var f *os.File
		if err := home.AsFileIDs(uid, uid, func() (err error) {
			// What stands there may be a pipe, whose open would wait.
			f, err = os.OpenFile(path, flags|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
			return err
		}); err != nil {
			return "", err
		}
		defer f.Close()
		info, err := f.Stat()
		if err != nil {
			return "", err
		}
		st, ok := info.Sys().(*syscall.Stat_t)
		if !ok || !info.Mode().IsRegular() || int(st.Uid) != uid || st.Nlink != 1 || info.Mode().Perm()&0o077 != 0 {
			return "", fmt.Errorf("%s is not a file of uid %d's alone", path, uid)
		}
		if path != image {
			if err := s.isOnVolume(f); err != nil {
				return "", err
			}
		}
		sum, err := Digest(ctx, f, most, trim)
		if err == nil && trim {
			err = f.Sync()
		}
		return sum, err
	}
	mode := os.O_RDONLY
	if trim {
		mode = os.O_RDWR
	}
	if memory, err = digest(Memory(folder), mode, int64(memoryMiB)<<20, trim); err != nil {
		return "", "", "", err
	}
	if state, err = digest(State(folder), os.O_RDONLY, maxStateBytes, false); err != nil {
		return "", "", "", err
	}
	disk, err = digest(image, os.O_RDONLY, home.ImageBytes, false)
	return memory, state, disk, err
}

// manifestDir is where person's checkpoint of sequence has its manifest.
func (s *Store) manifestDir(person string, sequence uint64) string {
	return filepath.Join(s.root, manifestsDir, person+"-"+strconv.FormatUint(sequence, 10))
}

// Publish writes the manifest of the checkpoint in folder, of the machine m
// describes and its disk at image, both uid's and still: the digests taken here,
// then the manifest and its code, whole or not at all, synced with its folder.
func (s *Store) Publish(ctx context.Context, m Manifest, folder, image string, uid int) (Manifest, error) {
	if err := s.Check(folder); err != nil {
		return m, err
	}
	var err error
	m.Keeper = s.keeper
	if m.Memory, m.State, m.Disk, err = s.digests(ctx, folder, image, uid, m.Machine.MemoryMiB, true); err != nil {
		return m, err
	}
	if err := home.AsFileIDs(uid, uid, func() error { return syncDir(folder) }); err != nil {
		return m, err
	}
	data, code, err := m.seal(s.key[:])
	if err != nil {
		return m, err
	}
	if len(data) > maxManifestBytes {
		return m, fmt.Errorf("a manifest of %d bytes", len(data))
	}
	dir := s.manifestDir(home.Person(m.Athanor), m.Sequence)
	if _, err := os.Lstat(dir); !errors.Is(err, fs.ErrNotExist) {
		return m, fmt.Errorf("%s is there already (%v)", dir, err)
	}
	tmp, err := os.MkdirTemp(filepath.Dir(dir), ".new-*")
	if err != nil {
		return m, err
	}
	defer os.RemoveAll(tmp)
	for name, body := range map[string][]byte{manifestFile: data, codeFile: code} {
		if err := writeSynced(filepath.Join(tmp, name), body); err != nil {
			return m, err
		}
	}
	if err := syncDir(tmp); err != nil {
		return m, err
	}
	if err := os.Rename(tmp, dir); err != nil {
		return m, err
	}
	return m, syncDir(filepath.Dir(dir))
}

// Verify answers the manifest of the checkpoint in folder once it is what now
// says is there and its files and the disk at image hold what it says. Its
// code is checked before anything of it is read, and every digest before
// anything is given to a VMM.
func (s *Store) Verify(ctx context.Context, now Manifest, folder, image string, uid int) (Manifest, error) {
	dir := s.manifestDir(home.Person(now.Athanor), now.Sequence)
	if err := s.Check(folder, dir); err != nil {
		return Manifest{}, err
	}
	now.Keeper = s.keeper
	data, err := s.read(filepath.Join(dir, manifestFile), maxManifestBytes)
	if err != nil {
		return Manifest{}, err
	}
	code, err := s.read(filepath.Join(dir, codeFile), 1<<10)
	if err != nil {
		return Manifest{}, err
	}
	m, err := open(s.key[:], data, code)
	if err != nil {
		return Manifest{}, err
	}
	if err := m.Matches(now); err != nil {
		return Manifest{}, err
	}
	memory, state, disk, err := s.digests(ctx, folder, image, uid, m.Machine.MemoryMiB, false)
	switch {
	case err != nil:
		return Manifest{}, err
	case memory != m.Memory:
		return Manifest{}, fmt.Errorf("%w: its memory differs", ErrMismatch)
	case state != m.State:
		return Manifest{}, fmt.Errorf("%w: its vmstate differs", ErrMismatch)
	case disk != m.Disk:
		return Manifest{}, fmt.Errorf("%w: its disk differs", ErrMismatch)
	}
	return m, nil
}

// Forget removes the manifest of athanor's checkpoint of sequence; one already
// gone is no error.
func (s *Store) Forget(athanor string, sequence uint64) error {
	if err := s.removeManifest(s.manifestDir(home.Person(athanor), sequence)); err != nil {
		return err
	}
	return syncDir(filepath.Join(s.root, manifestsDir))
}

// removeManifest removes the entry at path of the manifests, as Remove does one
// of the machines.
func (s *Store) removeManifest(path string) error {
	info, err := s.entry(path)
	if info == nil {
		return err
	}
	return residue.RemovePath(path, os.Getuid())
}

func writeSynced(path string, body []byte) error {
	f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	_, err = f.Write(body)
	if err == nil {
		err = f.Sync()
	}
	return errors.Join(err, f.Close())
}

func syncDir(dir string) error {
	f, err := os.Open(dir)
	if err != nil {
		return err
	}
	return errors.Join(f.Sync(), f.Close())
}

// read reads the volume's file at path, of at most most bytes.
func (s *Store) read(path string, most int64) ([]byte, error) {
	f, err := os.OpenFile(path, os.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	if info, err := f.Stat(); err != nil || !info.Mode().IsRegular() {
		return nil, fmt.Errorf("%s is no regular file (%v)", path, err)
	}
	if err := s.isOnVolume(f); err != nil {
		return nil, err
	}
	data, err := io.ReadAll(io.LimitReader(f, most+1))
	if err == nil && int64(len(data)) > most {
		err = fmt.Errorf("%s is past %d bytes", path, most)
	}
	return data, err
}
