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
	"strings"
	"sync"
	"syscall"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/residue"
	"github.com/cyfr/locus/keeper/internal/stage"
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
	// is on, its own device's folders among that. Whatever is done in the volume
	// is done from its folder and down, each opened below the last and known to
	// be of that mount (open): what is mounted at a path meanwhile is not met.
	mount uint64
	// volume is that folder, open from before it was found encrypted for as long
	// as the store is: what is found of it is of it, and no other is given its
	// mount's number meanwhile.
	volume *os.File
	keeper string
	host   Host
	key    [32]byte
	// room guards the promises to saves in progress, by their folders.
	room     sync.Mutex
	reserved map[string]reservation
}

type reservation struct {
	uid     int
	bytes   uint64
	initial uint64 // bytes already allocated to the checkpoint files at admission
}

// Open opens the store on the volume mounted at root, for the start keeper of
// the keeper, once host finds it encrypted, and removes everything an earlier
// start left there: none of it can be resumed.
func Open(root, keeper string, host Host) (*Store, error) {
	fd, err := unix.Open(root, unix.O_PATH|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, fmt.Errorf("%s: %w: %w", root, ErrNotEncrypted, err)
	}
	s := &Store{root: root, keeper: keeper, host: host, volume: os.NewFile(uintptr(fd), root)}
	if err := s.opens(); err != nil {
		_ = s.volume.Close()
		return nil, err
	}
	return s, nil
}

// opens is Open's, of the open volume.
func (s *Store) opens() error {
	if err := s.host.Encrypted(s.volume); err != nil {
		return err
	}
	var err error
	if s.mount, err = residue.MountOf(int(s.volume.Fd()), ""); err != nil {
		return fmt.Errorf("%s: %w: %w", s.root, ErrNotEncrypted, err)
	}
	if err := s.stands(); err != nil {
		return err
	}
	// Read returns no error: it ends the process first.
	_, _ = rand.Read(s.key[:])
	// Nothing there is changed before all of it is known to be the volume's. The
	// volume's own folder is passed through by every machine's uid, and named by
	// none.
	var folders []*os.File
	defer func() {
		for _, f := range folders {
			_ = f.Close()
		}
	}()
	modes := []struct {
		dir  string
		mode fs.FileMode
	}{{s.root, 0o711}, {filepath.Join(s.root, machinesDir), home.RootMode}, {filepath.Join(s.root, manifestsDir), 0o700}}
	for _, m := range modes {
		if len(folders) > 0 {
			if err := unix.Mkdirat(int(folders[0].Fd()), filepath.Base(m.dir), 0o700); err != nil && !errors.Is(err, fs.ErrExist) {
				return fmt.Errorf("%s: %w", m.dir, err)
			}
		}
		f, err := s.open(m.dir, unix.O_RDONLY)
		if err != nil {
			return err
		}
		folders = append(folders, f)
		info, err := f.Stat()
		if err != nil {
			return err
		}
		if st, ok := info.Sys().(*syscall.Stat_t); !ok || int(st.Uid) != os.Getuid() {
			return fmt.Errorf("%s is not the keeper's folder", m.dir)
		}
	}
	for i, m := range modes {
		if err := folders[i].Chmod(m.mode); err != nil {
			return err
		}
	}
	return s.clear()
}

// stands answers nil where the volume is what is at the store's path still, by
// which a VMM's space is given its folder of it.
func (s *Store) stands() error {
	on, err := residue.MountOf(unix.AT_FDCWD, s.root)
	if err != nil {
		return fmt.Errorf("%s: %w: %w", s.root, ErrNotEncrypted, err)
	}
	if on != s.mount {
		return fmt.Errorf("%s: %w: something is mounted there that is not the volume", s.root, ErrNotEncrypted)
	}
	return nil
}

// open opens the folder at path, the volume's own or one below it, going down
// from the volume's by each name: every one on the way is the volume's own, on
// its device and mount, and no link is followed. flags are how the last is
// opened; the others, and one opened O_PATH, take no more than their search.
func (s *Store) open(path string, flags int) (*os.File, error) {
	below, err := filepath.Rel(s.root, path)
	if err != nil {
		return nil, err
	}
	names := strings.Split(below, "/")
	if below == "." {
		names = nil
	}
	how := func(last bool) int {
		if last {
			return flags
		}
		return unix.O_PATH
	}
	fd, err := unix.Openat(int(s.volume.Fd()), ".", how(len(names) == 0)|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	f, err := s.own(fd, err, s.root)
	for i, name := range names {
		if err != nil {
			return nil, err
		}
		next, nerr := s.folder(f, name, how(i == len(names)-1))
		_ = f.Close()
		f, err = next, nerr
	}
	return f, err
}

// folder opens the folder name of the open folder in.
func (s *Store) folder(in *os.File, name string, flags int) (*os.File, error) {
	fd, err := unix.Openat(int(in.Fd()), name, flags|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	return s.own(fd, err, filepath.Join(in.Name(), name))
}

// own is the folder open as fd, or err, once it is known to be the volume's.
func (s *Store) own(fd int, err error, path string) (*os.File, error) {
	if err != nil {
		return nil, fmt.Errorf("%s: %w: %w", path, ErrNotEncrypted, err)
	}
	f := os.NewFile(uintptr(fd), path)
	volume, err := s.host.Device(s.volume)
	var on uint64
	if err == nil {
		on, err = s.host.Device(f)
	}
	switch {
	case err != nil:
		err = fmt.Errorf("%s: %w: %w", path, ErrNotEncrypted, err)
	case on != volume:
		err = fmt.Errorf("%s: %w: it is on device %d:%d, not the volume's %d:%d", path, ErrNotEncrypted,
			unix.Major(on), unix.Minor(on), unix.Major(volume), unix.Minor(volume))
	default:
		err = s.isOnVolume(f)
	}
	if err != nil {
		_ = f.Close()
		return nil, err
	}
	return f, nil
}

// isOnVolume answers nil where the open file f is on the volume's own mount.
func (s *Store) isOnVolume(f *os.File) error {
	on, err := residue.MountOf(int(f.Fd()), "")
	if err != nil {
		return fmt.Errorf("%s: %w: %w", f.Name(), ErrNotEncrypted, err)
	}
	if on != s.mount {
		return fmt.Errorf("%s: %w: something is mounted there that is not the volume", f.Name(), ErrNotEncrypted)
	}
	return nil
}

// file opens the file name of the open folder in, the volume's own. What stands
// there may be a pipe, whose open would wait.
func (s *Store) file(in *os.File, name string, flags int) (*os.File, error) {
	fd, err := unix.Openat(int(in.Fd()), name, flags|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0o600)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", filepath.Join(in.Name(), name), err)
	}
	f := os.NewFile(uintptr(fd), filepath.Join(in.Name(), name))
	if err := s.isOnVolume(f); err != nil {
		_ = f.Close()
		return nil, err
	}
	return f, nil
}

// clear removes everything in the store, and nothing that is mounted in it.
func (s *Store) clear() error {
	var errs []error
	for _, name := range []string{manifestsDir, machinesDir} {
		in, err := s.open(filepath.Join(s.root, name), unix.O_RDONLY)
		if err != nil {
			return err
		}
		left, err := in.Readdirnames(-1)
		errs = append(errs, err)
		for _, one := range left {
			errs = append(errs, s.remove(in, one))
		}
		_ = in.Close()
	}
	return errors.Join(errs...)
}

// remove removes the entry name of the open folder in, of the store's two, as
// whoever owns it; one already gone is no error.
func (s *Store) remove(in *os.File, name string) error {
	var st unix.Stat_t
	err := unix.Fstatat(int(in.Fd()), name, &st, unix.AT_SYMLINK_NOFOLLOW)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("%s: %w", filepath.Join(in.Name(), name), err)
	}
	if st.Mode&unix.S_IFMT == unix.S_IFDIR {
		f, err := s.folder(in, name, unix.O_PATH)
		if err != nil {
			return err
		}
		_ = f.Close()
	}
	return home.AsFileIDs(int(st.Uid), int(st.Gid), func() error { return residue.RemoveIn(in, name, int(st.Uid)) })
}

// Check answers nil while the store is on an encrypted volume, and each of its
// own folders and of folders, a VMM's, on that very device and mount: nothing
// mounted below it is it, a folder of the same device neither. It is asked
// at the start and again before anything is written or
// resumed, so a volume unmounted since is never written past.
func (s *Store) Check(folders ...string) error {
	if err := s.host.Encrypted(s.volume); err != nil {
		return err
	}
	if err := s.stands(); err != nil {
		return err
	}
	for _, dir := range append([]string{filepath.Join(s.root, machinesDir), filepath.Join(s.root, manifestsDir)}, folders...) {
		f, err := s.open(dir, unix.O_PATH)
		if err != nil {
			return err
		}
		_ = f.Close()
	}
	return nil
}

// Reserve promises space for bytes of guest memory, the VMM state and the
// manifest while leaving an eighth of the volume free. The caller releases
// the promise once the save has completed or its partial files have been
// discarded. Blocks the save has allocated are already reflected in the
// volume's free space, so only the rest of each promise is subtracted.
func (s *Store) Reserve(folder string, uid int, bytes uint64) (release func(), err error) {
	if filepath.Dir(folder) != filepath.Join(s.root, machinesDir) {
		return nil, fmt.Errorf("%s is no folder of the store", folder)
	}
	f, err := s.open(s.root, unix.O_PATH)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	s.room.Lock()
	defer s.room.Unlock()
	if _, held := s.reserved[folder]; held {
		return nil, fmt.Errorf("%s already has a checkpoint reservation", folder)
	}
	initial, err := s.allocated(folder, uid)
	if err != nil {
		return nil, err
	}
	var pending uint64
	for path, hold := range s.reserved {
		allocated, err := s.allocated(path, hold.uid)
		var written uint64
		if err == nil {
			written = allocated - min(allocated, hold.initial)
		}
		pending += hold.bytes - min(hold.bytes, written)
	}
	// Read free space after sampling the other saves. New writes after a
	// sample still count against the reservation as well as the free space.
	var st unix.Statfs_t
	if err := unix.Fstatfs(int(f.Fd()), &st); err != nil {
		return nil, err
	}
	block := uint64(st.Bsize)
	free, keep := st.Bavail*block, st.Blocks*block/8
	available := free - min(free, keep)
	available -= min(available, pending)
	// The manifest's MAC and its directory also take filesystem blocks.
	overhead := uint64(maxStateBytes+maxManifestBytes) + 2*block
	if bytes > available || overhead > available-bytes {
		return nil, fmt.Errorf("a checkpoint with %d MiB of memory does not fit in the %d MiB available above the volume reserve", bytes>>20, available>>20)
	}
	if s.reserved == nil {
		s.reserved = make(map[string]reservation)
	}
	s.reserved[folder] = reservation{uid: uid, bytes: bytes + overhead, initial: initial}
	return sync.OnceFunc(func() {
		s.room.Lock()
		defer s.room.Unlock()
		delete(s.reserved, folder)
	}), nil
}

// allocated counts the physical blocks in what the VMM writes, without
// following links or crossing a mount. The memory file may be sparse.
func (s *Store) allocated(folder string, uid int) (bytes uint64, err error) {
	err = home.AsFileIDs(uid, uid, func() error {
		dir, err := s.open(folder, unix.O_PATH)
		if err != nil {
			return err
		}
		defer dir.Close()
		for _, name := range []string{memoryFile, stateFile} {
			f, err := s.file(dir, name, unix.O_PATH)
			if errors.Is(err, fs.ErrNotExist) {
				continue
			}
			if err != nil {
				return err
			}
			var st unix.Stat_t
			err = unix.Fstat(int(f.Fd()), &st)
			_ = f.Close()
			if err != nil {
				return err
			}
			if st.Mode&unix.S_IFMT != unix.S_IFREG || int(st.Uid) != uid || st.Nlink != 1 {
				return fmt.Errorf("%s is not a checkpoint file of uid %d's alone", f.Name(), uid)
			}
			bytes += uint64(st.Blocks) * 512
		}
		return nil
	})
	return bytes, err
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
	in, err := s.open(filepath.Join(s.root, machinesDir), unix.O_PATH)
	if err != nil {
		return "", err
	}
	defer in.Close()
	at := int(in.Fd())
	if err := home.AsFileIDs(uid, uid, func() error { return unix.Mkdirat(at, name, 0o700) }); err != nil {
		return "", fmt.Errorf("%s: %w", filepath.Join(in.Name(), name), err)
	}
	dir := filepath.Join(in.Name(), name)
	if err := s.Check(dir); err != nil {
		// Only as the empty folder it was made.
		return "", errors.Join(err, home.AsFileIDs(uid, uid, func() error { return unix.Unlinkat(at, name, unix.AT_REMOVEDIR) }))
	}
	return dir, nil
}

// At is the identity of a VMM's folder, by which the VMM's space knows that what
// it was given at the folder's path is that very one (stage.Spec).
func (s *Store) At(folder string) (string, error) {
	f, err := s.open(folder, unix.O_PATH)
	if err != nil {
		return "", err
	}
	defer f.Close()
	var st unix.Stat_t
	if err := unix.Fstat(int(f.Fd()), &st); err != nil {
		return "", err
	}
	return stage.FolderAt(uint64(st.Dev), st.Ino), nil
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
	in, err := s.open(filepath.Dir(folder), unix.O_PATH)
	if err != nil {
		return err
	}
	defer in.Close()
	return s.remove(in, filepath.Base(folder))
}

// Empty removes a folder's two files, whose VMM has mapped what it needs of
// them: no other can be given them.
func (s *Store) Empty(folder string, uid int) error {
	return home.AsFileIDs(uid, uid, func() error {
		f, err := s.open(folder, unix.O_RDONLY)
		if err != nil {
			return err
		}
		defer f.Close()
		for _, name := range []string{memoryFile, stateFile} {
			if err := residue.RemoveIn(f, name, uid); err != nil {
				return err
			}
		}
		return f.Sync()
	})
}

// maxStateBytes is far past what a VMM's state takes, some hundred KiB and a few
// for each processor.
const maxStateBytes = 16 << 20

// digests are what the folder's two files and the disk at image hold, of a
// machine of memoryMiB. The files are uid's own regular ones, of no other link,
// no one else's and no larger than each may be, and the two are the volume's.
func (s *Store) digests(ctx context.Context, folder *os.File, image string, uid, memoryMiB int, trim bool) (memory, state, disk string, err error) {
	// open opens the file name of the machine's folder, or the image for "", as
	// its uid.
	open := func(name string, flags int) (f *os.File, err error) {
		err = home.AsFileIDs(uid, uid, func() (err error) {
			if name != "" {
				f, err = s.file(folder, name, flags)
				return err
			}
			// What stands there may be a pipe, whose open would wait.
			f, err = os.OpenFile(image, flags|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
			return err
		})
		return f, err
	}
	digest := func(name string, flags int, most int64, trim bool) (string, error) {
		f, err := open(name, flags)
		if err != nil {
			return "", err
		}
		defer f.Close()
		info, err := f.Stat()
		if err != nil {
			return "", err
		}
		st, ok := info.Sys().(*syscall.Stat_t)
		if !ok || !info.Mode().IsRegular() || int(st.Uid) != uid || st.Nlink != 1 || info.Mode().Perm()&0o077 != 0 {
			return "", fmt.Errorf("%s is not a file of uid %d's alone", f.Name(), uid)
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
	if memory, err = digest(memoryFile, mode, int64(memoryMiB)<<20, trim); err != nil {
		return "", "", "", err
	}
	if state, err = digest(stateFile, os.O_RDONLY, maxStateBytes, false); err != nil {
		return "", "", "", err
	}
	disk, err = digest("", os.O_RDONLY, home.ImageBytes, false)
	return memory, state, disk, err
}

// manifestDir is where person's checkpoint of sequence has its manifest: by what
// they are called here, their home with them, so no two homes' meet.
func (s *Store) manifestDir(person string, sequence uint64) string {
	return filepath.Join(s.root, manifestsDir, person+"-"+strconv.FormatUint(sequence, 10))
}

// asUID opens a VMM's folder, to be read and synced, as its uid.
func (s *Store) asUID(folder string, uid int) (f *os.File, err error) {
	err = home.AsFileIDs(uid, uid, func() (err error) {
		f, err = s.open(folder, unix.O_RDONLY)
		return err
	})
	return f, err
}

// Publish writes the manifest of the checkpoint in folder, of the machine m
// describes and its disk at image, both uid's and still: the digests taken here,
// then the manifest and its code, whole or not at all, synced with its folder.
// One that would not be found again, something mounted over where it is
// meanwhile, is taken back.
func (s *Store) Publish(ctx context.Context, m Manifest, folder, image string, uid int) (Manifest, error) {
	if err := s.Check(folder); err != nil {
		return m, err
	}
	of, err := s.asUID(folder, uid)
	if err != nil {
		return m, err
	}
	defer of.Close()
	in, err := s.open(filepath.Join(s.root, manifestsDir), unix.O_RDONLY)
	if err != nil {
		return m, err
	}
	defer in.Close()
	m.Keeper = s.keeper
	if m.Memory, m.State, m.Disk, err = s.digests(ctx, of, image, uid, m.Machine.MemoryMiB, true); err != nil {
		return m, err
	}
	if err := of.Sync(); err != nil {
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
	name, made := filepath.Base(dir), ".new-"+rand.Text()
	var st unix.Stat_t
	if err := unix.Fstatat(int(in.Fd()), name, &st, unix.AT_SYMLINK_NOFOLLOW); !errors.Is(err, fs.ErrNotExist) {
		return m, fmt.Errorf("%s is there already (%v)", dir, err)
	}
	if err := s.write(in, made, map[string][]byte{manifestFile: data, codeFile: code}); err != nil {
		return m, errors.Join(err, s.remove(in, made))
	}
	if err := unix.Renameat(int(in.Fd()), made, int(in.Fd()), name); err != nil {
		return m, errors.Join(fmt.Errorf("%s: %w", dir, err), s.remove(in, made))
	}
	err = in.Sync()
	if err == nil {
		err = s.found(folder, dir, uid)
	}
	if err != nil {
		return m, errors.Join(err, s.remove(in, name), in.Sync())
	}
	return m, nil
}

// found answers nil where a checkpoint is what is found of it at its paths: its
// VMM's folder and its manifest's, and each file of the two, is the volume's own
// and nothing mounted over it.
func (s *Store) found(folder, manifest string, uid int) error {
	if err := s.Check(folder, manifest); err != nil {
		return err
	}
	of, err := s.asUID(folder, uid)
	if err != nil {
		return err
	}
	defer of.Close()
	in, err := s.open(manifest, unix.O_PATH)
	if err != nil {
		return err
	}
	defer in.Close()
	for _, one := range []struct {
		in   *os.File
		name string
		uid  int
	}{{of, memoryFile, uid}, {of, stateFile, uid}, {in, manifestFile, os.Getuid()}, {in, codeFile, os.Getuid()}} {
		if err := home.AsFileIDs(one.uid, one.uid, func() error {
			f, err := s.file(one.in, one.name, unix.O_RDONLY)
			if err != nil {
				return err
			}
			defer f.Close()
			info, err := f.Stat()
			if err == nil && !info.Mode().IsRegular() {
				err = fmt.Errorf("%s is no regular file", f.Name())
			}
			return err
		}); err != nil {
			return err
		}
	}
	return nil
}

// write makes the folder name in the open folder in, with files, each and the
// folder synced.
func (s *Store) write(in *os.File, name string, files map[string][]byte) error {
	if err := unix.Mkdirat(int(in.Fd()), name, 0o700); err != nil {
		return fmt.Errorf("%s: %w", filepath.Join(in.Name(), name), err)
	}
	dir, err := s.folder(in, name, unix.O_RDONLY)
	if err != nil {
		return err
	}
	defer dir.Close()
	for name, body := range files {
		f, err := s.file(dir, name, unix.O_CREAT|unix.O_EXCL|unix.O_WRONLY)
		if err != nil {
			return err
		}
		_, err = f.Write(body)
		if err == nil {
			err = f.Sync()
		}
		if err = errors.Join(err, f.Close()); err != nil {
			return err
		}
	}
	return dir.Sync()
}

// Verify answers the manifest of the checkpoint in folder once it is what now
// says is there and its files and the disk at image hold what it says. Its
// code is checked before anything of it is read, and every digest before
// anything is given to a VMM.
func (s *Store) Verify(ctx context.Context, now Manifest, folder, image string, uid int) (Manifest, error) {
	if err := ctx.Err(); err != nil {
		return Manifest{}, err
	}
	dir := s.manifestDir(home.Person(now.Athanor), now.Sequence)
	if err := s.Check(folder, dir); err != nil {
		return Manifest{}, err
	}
	if err := ctx.Err(); err != nil {
		return Manifest{}, err
	}
	in, err := s.open(dir, unix.O_PATH)
	if err != nil {
		return Manifest{}, err
	}
	defer in.Close()
	of, err := s.asUID(folder, uid)
	if err != nil {
		return Manifest{}, err
	}
	defer of.Close()
	now.Keeper = s.keeper
	data, err := s.read(in, manifestFile, maxManifestBytes)
	if err != nil {
		return Manifest{}, err
	}
	code, err := s.read(in, codeFile, 1<<10)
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
	memory, state, disk, err := s.digests(ctx, of, image, uid, m.Machine.MemoryMiB, false)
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
	in, err := s.open(filepath.Join(s.root, manifestsDir), unix.O_RDONLY)
	if err != nil {
		return err
	}
	defer in.Close()
	if err := s.remove(in, filepath.Base(s.manifestDir(home.Person(athanor), sequence))); err != nil {
		return err
	}
	return in.Sync()
}

// read reads the file name of the open folder in, of at most most bytes.
func (s *Store) read(in *os.File, name string, most int64) ([]byte, error) {
	f, err := s.file(in, name, unix.O_RDONLY)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	if info, err := f.Stat(); err != nil || !info.Mode().IsRegular() {
		return nil, fmt.Errorf("%s is no regular file (%v)", f.Name(), err)
	}
	data, err := io.ReadAll(io.LimitReader(f, most+1))
	if err == nil && int64(len(data)) > most {
		err = fmt.Errorf("%s is past %d bytes", f.Name(), most)
	}
	return data, err
}
