// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package checkpoint

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/mounttest"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
)

// block is one of a host's block devices, as the probe reads them: its
// device-mapper uuid and the numbers of what it stands on.
type block struct {
	uuid   string
	slaves []string
}

// host is a machine whose every folder is on the device dev, of blocks by their
// numbers.
func host(t *testing.T, dev uint64, blocks map[string]block) Host {
	t.Helper()
	dir := t.TempDir()
	for number, b := range blocks {
		at := filepath.Join(dir, "blocks", number)
		if err := os.MkdirAll(filepath.Join(at, "slaves"), 0o755); err != nil {
			t.Fatal(err)
		}
		if b.uuid != "" {
			if err := os.Mkdir(filepath.Join(at, "dm"), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(at, "dm", "uuid"), []byte(b.uuid+"\n"), 0o644); err != nil {
				t.Fatal(err)
			}
		}
		for _, s := range b.slaves {
			if err := os.Symlink(filepath.Join(dir, "blocks", s), filepath.Join(at, "slaves", "d"+s)); err != nil {
				t.Fatal(err)
			}
		}
	}
	return Host{Blocks: filepath.Join(dir, "blocks"), Device: func(*os.File) (uint64, error) { return dev, nil }}
}

// opened is the folder at path, open.
func opened(t *testing.T, path string) *os.File {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = f.Close() })
	return f
}

// A folder is taken where the device it is on is a dm-crypt one or stands on such
// alone, and nowhere else: a uuid cryptsetup gives a device that encrypts nothing,
// or one encrypted disk of two, is refused.
func TestOnlyAVolumeTheKernelEncryptsIsTaken(t *testing.T) {
	at, dir := unix.Mkdev(252, 3), opened(t, t.TempDir())
	for _, c := range []struct {
		name   string
		dev    uint64
		blocks map[string]block
		want   string // what the refusal says, "" for taken
	}{
		{"LUKS", at, map[string]block{"252:3": {uuid: "CRYPT-LUKS2-0a1b-ck", slaves: []string{"8:1"}}, "8:1": {}}, ""},
		{"a plain mapping with a key of this boot", at, map[string]block{"252:3": {uuid: "CRYPT-PLAIN-ck"}}, ""},
		{"a logical volume on LUKS", at,
			map[string]block{"252:3": {uuid: "LVM-abc", slaves: []string{"252:1"}}, "252:1": {uuid: "CRYPT-LUKS2-0a1b-pv"}}, ""},
		{"a disk", unix.Mkdev(8, 1), map[string]block{"8:1": {}}, "no device-mapper device"},
		{"a logical volume", at, map[string]block{"252:3": {uuid: "LVM-abc", slaves: []string{"259:3"}}, "259:3": {}}, "not encrypted"},
		{"a logical volume of two, one encrypted", at,
			map[string]block{"252:3": {uuid: "LVM-abc", slaves: []string{"252:1", "8:1"}}, "252:1": {uuid: "CRYPT-LUKS2-0-pv"}, "8:1": {}}, "not encrypted"},
		{"dm-verity", at, map[string]block{"252:3": {uuid: "CRYPT-VERITY-0a-ck"}}, "CRYPT-VERITY"},
		{"dm-integrity", at, map[string]block{"252:3": {uuid: "CRYPT-INTEGRITY-ck"}}, "CRYPT-INTEGRITY"},
		{"a name that only holds the word", at, map[string]block{"252:3": {uuid: "X-CRYPT-LUKS2-0"}}, "not encrypted"},
		{"an overlay, a tmpfs or a btrfs, whose number is its own", unix.Mkdev(0, 30), nil, "on no block device"},
		{"a device sysfs does not know", at, nil, "not encrypted"},
		{"devices that stand on each other", at, map[string]block{"252:3": {uuid: "LVM-a", slaves: []string{"252:3"}}}, "too deep"},
	} {
		err := host(t, c.dev, c.blocks).Encrypted(dir)
		switch {
		case c.want == "" && err != nil:
			t.Errorf("%s: %v", c.name, err)
		case c.want != "" && (!errors.Is(err, ErrNotEncrypted) || !strings.Contains(err.Error(), c.want)):
			t.Errorf("%s: %v, want a refusal that says %q", c.name, err, c.want)
		}
	}
}

// This machine's own folders are read as they are: a test's is on no volume
// known to be encrypted, or the machine's disk is.
func TestTheMachinesOwnFoldersRead(t *testing.T) {
	if err := System.Encrypted(opened(t, t.TempDir())); err != nil && !errors.Is(err, ErrNotEncrypted) {
		t.Fatal(err)
	}
	if err := System.Encrypted(opened(t, "/proc")); !errors.Is(err, ErrNotEncrypted) || !strings.Contains(err.Error(), "on no block device") {
		t.Fatalf("/proc: %v", err)
	}
}

// A volume that another is mounted over while the store opens is the one that was
// proved encrypted or none: whenever it comes, what the other holds is neither
// changed nor removed, and where it came before the store knew its own mount it
// is not opened.
func TestAVolumeMountedAsTheStoreOpensIsLeftAlone(t *testing.T) {
	if !mounttest.Own(t) {
		return
	}
	for n := 1; ; n++ {
		root, other := t.TempDir(), t.TempDir()
		for _, dir := range []string{root, other} {
			for _, name := range []string{machinesDir + "/1000-x", manifestsDir + "/p-1"} {
				if err := errors.Join(os.MkdirAll(filepath.Join(dir, name), 0o700), os.WriteFile(filepath.Join(dir, name, "sentinel"), nil, 0o600)); err != nil {
					t.Fatal(err)
				}
			}
		}
		h := host(t, unix.Mkdev(252, 3), map[string]block{"252:3": {uuid: "CRYPT-LUKS2-0-ck"}})
		before, asked, device := listed(t, other), 0, h.Device
		h.Device = func(f *os.File) (uint64, error) {
			if asked++; asked == n {
				mounttest.Over(t, other, root)
			}
			return device(f)
		}
		_, err := Open(root, "boot-1", h)
		if asked < n {
			if n < 5 {
				t.Fatalf("the device was asked for %d times, so little is proved", asked)
			}
			return
		}
		if n == 1 && !errors.Is(err, ErrNotEncrypted) {
			t.Errorf("mounted as it was proved, it is opened: %v", err)
		}
		if after := listed(t, other); !slices.Equal(before, after) {
			t.Errorf("mounted at the asking %d, the other was %q and is %q", n, before, after)
		}
	}
}

func fileOf(t *testing.T, size int64, at map[int64]string) *os.File {
	t.Helper()
	f, err := os.CreateTemp(t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = f.Close() })
	if err := f.Truncate(size); err != nil {
		t.Fatal(err)
	}
	for off, s := range at {
		if _, err := f.WriteAt([]byte(s), off); err != nil {
			t.Fatal(err)
		}
	}
	return f
}

func sum(t *testing.T, f *os.File, trim bool) string {
	t.Helper()
	d, err := Digest(context.Background(), f, 1<<40, trim)
	if err != nil {
		t.Fatal(err)
	}
	return d
}

// A digest is of what a file reads as: the same for a hole and for zeros
// written there, another for a byte moved, changed or added, or for one more
// byte of size; and trimming changes nothing of it, while the volume has the
// zeros back.
func TestADigestIsOfWhatAFileReadsAs(t *testing.T) {
	const size = 9*chunkBytes + 17
	base := map[int64]string{0: "a", 3*chunkBytes + 5: "b", size - 1: "c"}
	want := sum(t, fileOf(t, size, base), false)
	zeros := fileOf(t, size, base)
	if _, err := zeros.WriteAt(make([]byte, 2*chunkBytes), 5*chunkBytes); err != nil {
		t.Fatal(err)
	}
	if got := sum(t, zeros, false); got != want {
		t.Fatal("zeros written digest otherwise than a hole")
	}
	blocks := func(f *os.File) int64 {
		var st unix.Stat_t
		if err := unix.Fstat(int(f.Fd()), &st); err != nil {
			t.Fatal(err)
		}
		return st.Blocks
	}
	_ = zeros.Sync()
	before := blocks(zeros)
	if got := sum(t, zeros, true); got != want {
		t.Fatal("trimmed, the file digests otherwise")
	}
	_ = zeros.Sync()
	if after := blocks(zeros); before-after < chunkBytes/512 {
		t.Fatalf("trimmed of 2 MiB of zeros the file has %d blocks, of %d", after, before)
	}
	if got := sum(t, zeros, false); got != want {
		t.Fatal("once trimmed, the file digests otherwise")
	}
	for name, other := range map[string]*os.File{
		"a byte moved a chunk on": fileOf(t, size, map[int64]string{0: "a", 4*chunkBytes + 5: "b", size - 1: "c"}),
		"a byte moved in a chunk": fileOf(t, size, map[int64]string{0: "a", 3*chunkBytes + 6: "b", size - 1: "c"}),
		"another byte":            fileOf(t, size, map[int64]string{0: "a", 3*chunkBytes + 5: "B", size - 1: "c"}),
		"a byte less":             fileOf(t, size, map[int64]string{0: "a", 3*chunkBytes + 5: "b"}),
		"a longer file":           fileOf(t, size+1, base),
	} {
		if sum(t, other, false) == want {
			t.Errorf("%s digests the same", name)
		}
	}
	if sum(t, fileOf(t, 0, nil), false) == sum(t, fileOf(t, 1, nil), false) {
		t.Error("an empty file digests as one of a zero")
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := Digest(ctx, zeros, 1<<40, false); !errors.Is(err, context.Canceled) {
		t.Errorf("past its context's end: %v", err)
	}
}

// taken is a store on a folder of the test's, its volume said to be encrypted
// while plain is false.
func taken(t *testing.T, root string) (*Store, *bool) {
	t.Helper()
	plain := new(bool)
	h := host(t, unix.Mkdev(252, 3), map[string]block{"252:3": {uuid: "CRYPT-LUKS2-0-ck"}})
	device := h.Device
	h.Device = func(f *os.File) (uint64, error) {
		if *plain {
			return 0, nil
		}
		return device(f)
	}
	s, err := Open(root, "boot-1", h)
	if err != nil {
		t.Fatal(err)
	}
	return s, plain
}

// made is a VMM's folder of s with its two files, and its disk.
func made(t *testing.T, s *Store) (folder, image string, m Manifest) {
	t.Helper()
	folder, err := s.Folder(os.Getuid())
	if err != nil {
		t.Fatal(err)
	}
	for path, size := range map[string]int64{Memory(folder): 3 * chunkBytes, State(folder): 100} {
		body := make([]byte, size)
		body[50] = 7
		if err := os.WriteFile(path, body, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	image = filepath.Join(t.TempDir(), "disk.img")
	if err := os.WriteFile(image, []byte("a disk"), 0o600); err != nil {
		t.Fatal(err)
	}
	return folder, image, Manifest{Sequence: 3, Athanor: "ath_a", Homes: []string{"vlt_1"}, Incarnation: strings.Repeat("a", 32), VM: strings.Repeat("b", 32), GuestBoot: "g",
		Machine: Machine{Image: "i", Host: "h", VCPUs: 2, MemoryMiB: 4096, BootMiB: 1536}, Sessions: []Session{{Guest: "s1", Packs: "p"}}}
}

// A checkpoint is written nowhere but on an encrypted volume, one that stopped
// being so since the start included.
func TestNothingIsWrittenOffAnEncryptedVolume(t *testing.T) {
	root := t.TempDir()
	h := System
	h.Device = func(*os.File) (uint64, error) { return 0, nil }
	if _, err := Open(root, "boot", h); !errors.Is(err, ErrNotEncrypted) {
		t.Fatalf("opened off one: %v", err)
	}
	if left, _ := os.ReadDir(root); len(left) != 0 {
		t.Fatalf("a refused store left %v", left)
	}
	s, plain := taken(t, t.TempDir())
	folder, image, m := made(t, s)
	*plain = true
	if _, err := s.Folder(os.Getuid()); !errors.Is(err, ErrNotEncrypted) {
		t.Fatalf("a folder was made off one: %v", err)
	}
	if _, err := s.Publish(context.Background(), m, folder, image, os.Getuid()); !errors.Is(err, ErrNotEncrypted) {
		t.Fatalf("a checkpoint was written off one: %v", err)
	}
	if _, err := s.Verify(context.Background(), m, folder, image, os.Getuid()); !errors.Is(err, ErrNotEncrypted) {
		t.Fatalf("a checkpoint was read off one: %v", err)
	}
}

// A checkpoint verifies while every file, the disk, and everything its manifest
// says of the machine are what they were, and no longer once any one is not.
func TestACheckpointVerifiesAsItWasPublished(t *testing.T) {
	uid := os.Getuid()
	flip := func(path string, at int64) func(t *testing.T) {
		return func(t *testing.T) {
			f, err := os.OpenFile(path, os.O_RDWR, 0)
			if err != nil {
				t.Fatal(err)
			}
			defer f.Close()
			b := make([]byte, 1)
			_, _ = f.ReadAt(b, at)
			b[0] ^= 1
			if _, err := f.WriteAt(b, at); err != nil {
				t.Fatal(err)
			}
		}
	}
	for _, c := range []struct {
		name  string
		spoil func(s *Store, folder, image string, now *Manifest) func(t *testing.T)
		want  error
		says  string
	}{
		{"nothing", func(*Store, string, string, *Manifest) func(*testing.T) { return func(*testing.T) {} }, nil, ""},
		{"a byte of its memory", func(_ *Store, folder, _ string, _ *Manifest) func(*testing.T) {
			return flip(Memory(folder), 2*chunkBytes)
		}, ErrMismatch, "memory"},
		{"a byte of its vmstate", func(_ *Store, folder, _ string, _ *Manifest) func(*testing.T) { return flip(State(folder), 99) }, ErrMismatch, "vmstate"},
		{"a byte of its disk", func(_ *Store, _, image string, _ *Manifest) func(*testing.T) { return flip(image, 0) }, ErrMismatch, "disk"},
		{"a byte of its manifest", func(s *Store, _, _ string, m *Manifest) func(*testing.T) {
			return flip(filepath.Join(s.manifestDir(home.Person(m.Athanor), 3), manifestFile), 30)
		}, ErrTampered, ""},
		{"a byte of its code", func(s *Store, _, _ string, m *Manifest) func(*testing.T) {
			return flip(filepath.Join(s.manifestDir(home.Person(m.Athanor), 3), codeFile), 3)
		}, ErrTampered, ""},
		{"another disk", func(_ *Store, _, _ string, now *Manifest) func(*testing.T) {
			now.Incarnation = strings.Repeat("b", 32)
			return func(*testing.T) {}
		}, ErrMismatch, "disk_incarnation"},
		{"a session gone since", func(_ *Store, _, _ string, now *Manifest) func(*testing.T) {
			now.Sessions = nil
			return func(*testing.T) {}
		}, ErrMismatch, "sessions"},
		{"another generation of its packs", func(_ *Store, _, _ string, now *Manifest) func(*testing.T) {
			now.Sessions = []Session{{Guest: "s1", Packs: "q"}}
			return func(*testing.T) {}
		}, ErrMismatch, "sessions"},
		{"another image", func(_ *Store, _, _ string, now *Manifest) func(*testing.T) {
			now.Machine.Image = "j"
			return func(*testing.T) {}
		}, ErrMismatch, "machine"},
		{"a home more", func(_ *Store, _, _ string, now *Manifest) func(*testing.T) {
			now.Homes = append(now.Homes, "vlt_2")
			return func(*testing.T) {}
		}, ErrMismatch, "homes"},
		{"a later sequence", func(_ *Store, _, _ string, now *Manifest) func(*testing.T) {
			now.Sequence = 4
			return func(*testing.T) {}
		}, os.ErrNotExist, ""},
		{"a start of the keeper later", func(s *Store, _, _ string, _ *Manifest) func(*testing.T) {
			s.keeper = "boot-2"
			return func(*testing.T) {}
		}, ErrMismatch, "keeper"},
		{"its memory a link", func(_ *Store, folder, _ string, _ *Manifest) func(*testing.T) {
			return func(t *testing.T) {
				if err := errors.Join(os.Rename(Memory(folder), folder+"/m"), os.Symlink(folder+"/m", Memory(folder))); err != nil {
					t.Fatal(err)
				}
			}
		}, unix.ELOOP, ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			s, _ := taken(t, t.TempDir())
			folder, image, m := made(t, s)
			wrote, err := s.Publish(context.Background(), m, folder, image, uid)
			if err != nil {
				t.Fatal(err)
			}
			now := m
			now.Homes = slices.Clone(m.Homes)
			c.spoil(s, folder, image, &now)(t)
			got, err := s.Verify(context.Background(), now, folder, image, uid)
			if c.want == nil {
				if err != nil || got.Memory != wrote.Memory || got.Disk == "" || got.State == "" {
					t.Fatalf("%+v, %v", got, err)
				}
				return
			}
			if !errors.Is(err, c.want) || !strings.Contains(err.Error(), c.says) {
				t.Fatalf("verified as %v, want %v, saying %q", err, c.want, c.says)
			}
		})
	}
}

// What one start of the keeper wrote is nothing to the next: its key is gone,
// and its files are removed before anything else.
func TestAnotherStartFindsNothingToResume(t *testing.T) {
	root := t.TempDir()
	s, _ := taken(t, root)
	folder, image, m := made(t, s)
	if _, err := s.Publish(context.Background(), m, folder, image, os.Getuid()); err != nil {
		t.Fatal(err)
	}
	data, _ := os.ReadFile(filepath.Join(s.manifestDir(home.Person("ath_a"), 3), manifestFile))
	code, _ := os.ReadFile(filepath.Join(s.manifestDir(home.Person("ath_a"), 3), codeFile))
	next, _ := taken(t, root)
	if _, err := os.Lstat(folder); !os.IsNotExist(err) {
		t.Fatalf("the folder is there: %v", err)
	}
	if left, _ := os.ReadDir(filepath.Join(root, manifestsDir)); len(left) != 0 {
		t.Fatalf("manifests are left: %v", left)
	}
	if _, err := open(next.key[:], data, code); !errors.Is(err, ErrTampered) {
		t.Fatalf("the last start's manifest reads: %v", err)
	}
	if bytes.Equal(s.key[:], next.key[:]) {
		t.Fatal("two starts have one key")
	}
}

// A sequence is published once, and nothing half written is left of a refused
// one; the files a VMM has mapped are gone from their folder.
func TestASequenceIsPublishedOnceAndItsFilesGo(t *testing.T) {
	s, _ := taken(t, t.TempDir())
	folder, image, m := made(t, s)
	ctx, uid := context.Background(), os.Getuid()
	if _, err := s.Publish(ctx, m, folder, image, uid); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Publish(ctx, m, folder, image, uid); err == nil {
		t.Fatal("one sequence was published twice")
	}
	if left, _ := os.ReadDir(filepath.Join(s.root, manifestsDir)); len(left) != 1 {
		t.Fatalf("the manifests are %v", left)
	}
	if err := s.Empty(folder, uid); err != nil {
		t.Fatal(err)
	}
	if left, _ := os.ReadDir(folder); len(left) != 0 {
		t.Fatalf("the folder holds %v", left)
	}
	if _, err := s.Verify(ctx, m, folder, image, uid); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("emptied, it verifies as %v", err)
	}
	if release, err := s.Reserve(folder, uid, 1<<62); err == nil {
		release()
		t.Fatal("a volume has room for more than there is")
	}
	for range 2 {
		if err := errors.Join(s.Forget("ath_a", 3), s.Remove(folder)); err != nil {
			t.Fatal(err)
		}
	}
	if err := s.Remove(s.root); err == nil {
		t.Fatal("the store removed what is no folder of its own")
	}
}

func TestSecondCheckpointFitsAfterTheFirstHasWritten(t *testing.T) {
	s, _ := taken(t, t.TempDir())
	uid := os.Getuid()
	var st unix.Statfs_t
	if err := unix.Statfs(s.root, &st); err != nil {
		t.Fatal(err)
	}
	makeFolder := func() string {
		t.Helper()
		folder, err := s.Folder(uid)
		if err != nil {
			t.Fatal(err)
		}
		return folder
	}
	first, second, other := makeFolder(), makeFolder(), makeFolder()
	// Two VMs with an 8 GiB ceiling each have 1536 MiB of boot memory,
	// 1024 MiB plugged and an allowance of 256 MiB.
	const memory = (1536 + 1024 + 256) << 20
	const spare = 32 << 20
	block := uint64(st.Bsize)
	overhead := uint64(maxStateBytes+maxManifestBytes) + 2*block
	free, keep := st.Bavail*block, st.Blocks*block/8
	room := free - min(free, keep)
	want := 2*(memory+overhead) + spare
	if room <= want+overhead {
		t.Skip("the test volume has insufficient space above its reserve for two checkpoints")
	}
	// Fill most of the budget with a reservation, so that the fixture need
	// not write unrelated data to the disk to approach the storage reserve.
	releaseOther, err := s.Reserve(other, uid, room-want-overhead)
	if err != nil {
		t.Fatal(err)
	}
	defer releaseOther()
	releaseFirst, err := s.Reserve(first, uid, memory)
	if err != nil {
		t.Fatal(err)
	}
	defer releaseFirst()
	reserveSecond := func() {
		t.Helper()
		release, err := s.Reserve(second, uid, memory)
		if err != nil {
			t.Fatal(err)
		}
		release()
	}
	reserveSecond()
	f, err := os.Create(Memory(first))
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if err := f.Truncate(memory); err != nil {
		t.Fatal(err)
	}
	if release, err := s.Reserve(second, uid, memory+2*spare); err == nil {
		release()
		t.Fatal("the apparent size of the sparse file was credited as allocated space")
	}
	if err := unix.Fallocate(int(f.Fd()), 0, 0, 8*spare); err != nil {
		t.Fatal(err)
	}
	reserveSecond()
}

// Two homes' people of one athanor id and one sequence have a checkpoint each:
// neither verifies as the other's, and what goes of the one leaves the other's to
// be resumed.
func TestTwoHomesPeopleOfOneIDHaveACheckpointEach(t *testing.T) {
	s, _ := taken(t, t.TempDir())
	ctx, uid := context.Background(), os.Getuid()
	type kept struct {
		folder, image string
		m             Manifest
	}
	var all []kept
	for _, home := range []string{"abcdefghijklmnop", "qrstuvwxyz234567"} {
		folder, image, m := made(t, s)
		m.Athanor = locushomes.In(home, "ath_a")
		if _, err := s.Publish(ctx, m, folder, image, uid); err != nil {
			t.Fatal(err)
		}
		all = append(all, kept{folder, image, m})
	}
	one, other := all[0], all[1]
	// The two hold the same but for whose they are, which their manifests say.
	at := func(m Manifest) string { return s.manifestDir(home.Person(m.Athanor), m.Sequence) }
	aside := at(one.m) + "-aside"
	for _, move := range [][2]string{{at(one.m), aside}, {at(other.m), at(one.m)}} {
		if err := os.Rename(move[0], move[1]); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := s.Verify(ctx, one.m, one.folder, one.image, uid); err == nil || !strings.Contains(err.Error(), "athanor") {
		t.Errorf("the other's manifest, in the one's place, verifies as %v", err)
	}
	if err := os.Rename(at(one.m), at(other.m)); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(aside, at(one.m)); err != nil {
		t.Fatal(err)
	}
	if err := s.Forget(one.m.Athanor, 3); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Verify(ctx, other.m, other.folder, other.image, uid); err != nil {
		t.Errorf("once the one's is forgotten the other's does not verify: %v", err)
	}
}

// A machine's folder is removed whole, what a VMM made beside its two files
// among it, by a uid that may not list the folder every machine's is in.
func TestAFolderIsRemovedByAUIDThatMayNotListItsParent(t *testing.T) {
	if os.Getuid() == 0 {
		t.Skip("root lists every folder")
	}
	s, _ := taken(t, t.TempDir())
	folder, _, _ := made(t, s)
	if err := os.MkdirAll(filepath.Join(folder, "more", "below"), 0o700); err != nil {
		t.Fatal(err)
	}
	machines := filepath.Dir(folder)
	if err := os.Chmod(machines, 0o333); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(machines, 0o700) })
	if _, err := os.ReadDir(machines); err == nil {
		t.Fatal("the case's folder can be listed, so it proves nothing")
	}
	if err := s.Remove(folder); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(folder); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("it is still there: %v", err)
	}
	if err := s.Remove(folder); err != nil {
		t.Fatalf("removed twice: %v", err)
	}
}

// changing is a file whose size becomes to as it is first read, and then, where
// that is not 0, again.
type changing struct {
	*os.File
	to, then int64
	mu       sync.Mutex
	read     bool
}

func (c *changing) ReadAt(b []byte, at int64) (int, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if !c.read {
		c.read = true
		_ = c.Truncate(c.to)
		if c.then > 0 {
			defer func() { _ = c.Truncate(c.then) }()
		}
	}
	return c.File.ReadAt(b, at)
}

// A file that is shorter by the time it is read, or longer once it was, is no
// digest: what a buffer held of another chunk is never taken for its end.
func TestAFileThatChangesItsSizeHasNoDigest(t *testing.T) {
	full := strings.Repeat("x", 3*chunkBytes+100)
	for name, to := range map[string]int64{"cut in its last chunk": 3*chunkBytes + 50, "cut to nothing": 0, "grown": 4 * chunkBytes} {
		f := &changing{File: fileOf(t, int64(len(full)), map[int64]string{0: full}), to: to}
		if got, err := digestOf(context.Background(), f, 1<<40, false); err == nil {
			t.Errorf("%s: %s", name, got)
		}
	}
	f := &changing{File: fileOf(t, int64(len(full)), map[int64]string{0: full}), to: 10, then: int64(len(full))}
	if got, err := digestOf(context.Background(), f, 1<<40, false); err == nil {
		t.Errorf("cut as it was read and as long as before after: %s", got)
	}
}

// A file larger than it may be is refused before anything is held for it.
func TestAFileLargerThanItMayBeIsRefused(t *testing.T) {
	huge := fileOf(t, 1<<42, nil)
	if _, err := Digest(context.Background(), huge, 1<<42-1, false); err == nil || !strings.Contains(err.Error(), "more than") {
		t.Fatalf("one byte too large: %v", err)
	}
	for name, spoil := range map[string]struct {
		path func(folder, image string) string
		size int64
	}{
		"its memory": {func(folder, _ string) string { return Memory(folder) }, 4096<<20 + 1},
		"its state":  {func(folder, _ string) string { return State(folder) }, maxStateBytes + 1},
		"its disk":   {func(_, image string) string { return image }, home.ImageBytes + 1},
	} {
		s, _ := taken(t, t.TempDir())
		folder, image, m := made(t, s)
		if err := os.Truncate(spoil.path(folder, image), spoil.size); err != nil {
			t.Fatal(err)
		}
		if _, err := s.Publish(context.Background(), m, folder, image, os.Getuid()); err == nil || !strings.Contains(err.Error(), "more than") {
			t.Errorf("%s: %v", name, err)
		}
	}
}

// A device mounted below the volume is not the volume: a store with one at a
// folder of its own, or at a machine's, is not opened, gives no folder, and
// neither publishes nor verifies.
func TestWhatIsMountedBelowTheVolumeIsNotTheVolume(t *testing.T) {
	root := t.TempDir()
	below := map[string]bool{}
	h := host(t, unix.Mkdev(252, 3), map[string]block{"252:3": {uuid: "CRYPT-LUKS2-0-ck"}})
	h.Device = func(f *os.File) (uint64, error) {
		path := f.Name()
		if below[filepath.Base(path)] || below["a machine's"] && filepath.Base(filepath.Dir(path)) == machinesDir {
			return unix.Mkdev(8, 1), nil
		}
		return unix.Mkdev(252, 3), nil
	}
	for _, name := range []string{machinesDir, manifestsDir} {
		below = map[string]bool{name: true}
		if _, err := Open(root, "boot-1", h); !errors.Is(err, ErrNotEncrypted) || !strings.Contains(err.Error(), name) {
			t.Fatalf("with a disk at %s: %v", name, err)
		}
	}
	below = nil
	s, err := Open(root, "boot-1", h)
	if err != nil {
		t.Fatal(err)
	}
	folder, image, m := made(t, s)
	ctx, uid := context.Background(), os.Getuid()
	if m, err = s.Publish(ctx, m, folder, image, uid); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{machinesDir, manifestsDir, "a machine's"} {
		below = map[string]bool{name: true}
		if _, err := s.Folder(uid); !errors.Is(err, ErrNotEncrypted) {
			t.Errorf("%s: it gives a folder: %v", name, err)
		}
		next := m
		next.Sequence++
		if _, err := s.Publish(ctx, next, folder, image, uid); !errors.Is(err, ErrNotEncrypted) {
			t.Errorf("%s: it publishes: %v", name, err)
		}
		if _, err := s.Verify(ctx, m, folder, image, uid); !errors.Is(err, ErrNotEncrypted) {
			t.Errorf("%s: it verifies: %v", name, err)
		}
	}
	below = nil
	if left, _ := os.ReadDir(filepath.Join(root, machinesDir)); len(left) != 1 {
		t.Fatalf("a refused folder stays: %v", left)
	}
	if _, err := s.Verify(ctx, m, folder, image, uid); err != nil {
		t.Fatal(err)
	}
}

// Whatever a VMM leaves goes with its folder, and nothing else does: a link is
// removed and not followed, a file is no folder, and folders closed to their own
// uid, or nested past any path, are opened and emptied. A store opens past it.
func TestWhatAVMMLeavesIsRemovedAndNothingElse(t *testing.T) {
	root := t.TempDir()
	s, _ := taken(t, root)
	folder, _, _ := made(t, s)
	other := filepath.Join(t.TempDir(), "other")
	if err := os.MkdirAll(filepath.Join(other, "kept"), 0o700); err != nil {
		t.Fatal(err)
	}
	machines := filepath.Join(root, machinesDir)
	must := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	must(os.Symlink(other, filepath.Join(machines, "link")))
	must(os.Symlink(filepath.Join(root, "nowhere"), filepath.Join(machines, "dangling")))
	must(os.WriteFile(filepath.Join(machines, "file"), []byte("x"), 0o600))
	must(os.Symlink(other, filepath.Join(folder, "link")))
	for name, mode := range map[string]os.FileMode{"read only": 0o500, "closed": 0} {
		dir := filepath.Join(folder, name)
		must(os.MkdirAll(filepath.Join(dir, "below"), 0o700))
		must(os.WriteFile(filepath.Join(dir, "below", "f"), nil, 0o400))
		must(os.Chmod(filepath.Join(dir, "below"), mode))
		must(os.Chmod(dir, mode))
	}
	deep := folder
	for range 40 {
		deep = filepath.Join(deep, "deeper")
	}
	must(os.MkdirAll(deep, 0o700))
	if _, err := Open(root, "boot-2", s.host); err != nil {
		t.Fatalf("the next start: %v", err)
	}
	if left, _ := os.ReadDir(machines); len(left) != 0 {
		t.Fatalf("it left %v", left)
	}
	if _, err := os.Stat(filepath.Join(other, "kept")); err != nil {
		t.Fatalf("what a link led to is gone: %v", err)
	}
}

// A pipe where a file is to be is refused and waited for by no one.
func TestAPipeInAFilesPlaceIsRefusedAtOnce(t *testing.T) {
	ctx, uid := context.Background(), os.Getuid()
	for _, name := range []string{memoryFile, stateFile, "the disk", manifestFile} {
		s, _ := taken(t, t.TempDir())
		folder, image, m := made(t, s)
		m, err := s.Publish(ctx, m, folder, image, uid)
		if err != nil {
			t.Fatal(err)
		}
		path := filepath.Join(folder, name)
		switch name {
		case "the disk":
			path = image
		case manifestFile:
			path = filepath.Join(s.manifestDir(home.Person(m.Athanor), m.Sequence), manifestFile)
		}
		if err := errors.Join(os.Remove(path), unix.Mkfifo(path, 0o600)); err != nil {
			t.Fatal(err)
		}
		done := make(chan error, 1)
		go func() { _, err := s.Verify(ctx, m, folder, image, uid); done <- err }()
		select {
		case err := <-done:
			if err == nil {
				t.Errorf("%s: a pipe verifies", name)
			}
		case <-time.After(10 * time.Second):
			t.Fatalf("%s: a pipe is waited for", name)
		}
	}
}

// A store neither changes nor empties what is mounted in its volume: at one of
// its own folders it is not opened, and at an entry of one the entry stays, whole,
// and is said.
func TestAStoreLeavesWhatIsMountedInItsVolume(t *testing.T) {
	for _, at := range []string{machinesDir, manifestsDir, machinesDir + "/1000-x", manifestsDir + "/p-1"} {
		root := t.TempDir()
		s, _ := taken(t, root)
		dir := filepath.Join(root, at)
		if err := os.MkdirAll(filepath.Join(dir, "below"), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(dir, 0o750); err != nil {
			t.Fatal(err)
		}
		sentinel := filepath.Join(dir, "below", "sentinel")
		if err := os.WriteFile(sentinel, []byte("x"), 0o600); err != nil {
			t.Fatal(err)
		}
		h := s.host
		h.Device = func(f *os.File) (uint64, error) {
			path := f.Name()
			if path == dir || strings.HasPrefix(path, dir+"/") {
				return unix.Mkdev(8, 1), nil
			}
			return unix.Mkdev(252, 3), nil
		}
		if _, err := Open(root, "boot-2", h); !errors.Is(err, ErrNotEncrypted) || !strings.Contains(err.Error(), at) {
			t.Errorf("%s: %v", at, err)
		}
		if _, err := os.Stat(sentinel); err != nil {
			t.Errorf("%s: what is mounted was emptied: %v", at, err)
		}
		if info, err := os.Stat(dir); err != nil || info.Mode().Perm() != 0o750 {
			t.Errorf("%s: what is mounted was changed: %v, %v", at, info.Mode(), err)
		}
	}
}

// A manifest is read from the volume alone: its own folder on another device, or
// gone, verifies nothing, and what is there is not removed as a checkpoint's.
func TestAManifestOnAnotherDeviceVerifiesNothing(t *testing.T) {
	s, _ := taken(t, t.TempDir())
	folder, image, m := made(t, s)
	ctx, uid := context.Background(), os.Getuid()
	m, err := s.Publish(ctx, m, folder, image, uid)
	if err != nil {
		t.Fatal(err)
	}
	dir := s.manifestDir(home.Person(m.Athanor), m.Sequence)
	device := s.host.Device
	s.host.Device = func(f *os.File) (uint64, error) {
		path := f.Name()
		if path == dir {
			return unix.Mkdev(8, 1), nil
		}
		return device(f)
	}
	if _, err := s.Verify(ctx, m, folder, image, uid); !errors.Is(err, ErrNotEncrypted) || !strings.Contains(err.Error(), dir) {
		t.Fatalf("on another device: %v", err)
	}
	if err := s.Forget(m.Athanor, m.Sequence); !errors.Is(err, ErrNotEncrypted) {
		t.Fatalf("forgotten there: %v", err)
	}
	s.host.Device = device
	if _, err := s.Verify(ctx, m, folder, image, uid); err != nil {
		t.Fatalf("back on the volume: %v", err)
	}
	if err := s.Forget(m.Athanor, m.Sequence); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Verify(ctx, m, folder, image, uid); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("gone: %v", err)
	}
}

// growing is a file that something is written to far past its end as soon as its
// size was read.
type growing struct {
	*os.File
	at   int64
	once sync.Once
}

func (g *growing) Stat() (os.FileInfo, error) {
	info, err := g.File.Stat()
	g.once.Do(func() { _, _ = g.WriteAt([]byte("x"), g.at) })
	return info, err
}

// A file that grows once its size was read, its next bytes past that size, has no
// digest, and nothing is asked of the keeper past what it holds.
func TestAFileThatGrowsPastItsSizeHasNoDigest(t *testing.T) {
	for name, c := range map[string]struct{ size, at int64 }{
		"a hole, far past it":           {chunkBytes / 2, 9 * chunkBytes},
		"a hole, in its last chunk":     {100, chunkBytes / 2},
		"nothing, at its first":         {0, 0},
		"a hole of whole chunks, at it": {2 * chunkBytes, 2 * chunkBytes},
	} {
		g := &growing{File: fileOf(t, c.size, nil), at: c.at}
		if got, err := digestOf(context.Background(), g, 1<<40, false); err == nil {
			t.Errorf("%s: %s", name, got)
		}
	}
}

// A folder of the volume's own device mounted in it is no more the volume than
// another device is: at the store's folders, or at an entry of one, it is neither
// changed nor emptied, and the store is not opened.
func TestAStoreLeavesAFolderOfItsOwnDeviceMountedInIt(t *testing.T) {
	if !mounttest.Own(t) {
		return
	}
	for _, at := range []string{machinesDir, manifestsDir, machinesDir + "/1000-x", manifestsDir + "/p-1"} {
		t.Run(at, func(t *testing.T) {
			root, source := t.TempDir(), t.TempDir()
			s, _ := taken(t, root)
			sentinel := filepath.Join(source, "below", "sentinel")
			dir := filepath.Join(root, at)
			if err := errors.Join(os.MkdirAll(filepath.Dir(sentinel), 0o700), os.WriteFile(sentinel, []byte("x"), 0o600), os.Chmod(source, 0o750),
				os.MkdirAll(dir, 0o700)); err != nil {
				t.Fatal(err)
			}
			mounttest.Over(t, source, dir)
			if _, err := Open(root, "boot-2", s.host); !errors.Is(err, ErrNotEncrypted) || !strings.Contains(err.Error(), at) {
				t.Errorf("it is opened: %v", err)
			}
			if _, err := os.Stat(sentinel); err != nil {
				t.Errorf("what is mounted was emptied: %v", err)
			}
			if info, err := os.Stat(source); err != nil || info.Mode().Perm() != 0o750 {
				t.Errorf("what is mounted was changed: %v, %v", info.Mode(), err)
			}
		})
	}
}

// Of a store that is open, nothing mounted since is read, written, verified or
// emptied, though it holds the very files that were published.
func TestWhatIsMountedInAnOpenStoreIsNotItsOwn(t *testing.T) {
	if !mounttest.Own(t) {
		return
	}
	ctx, uid := context.Background(), os.Getuid()
	for name, c := range map[string]struct {
		// at is what is mounted over with a copy of itself.
		at func(s *Store, folder, manifest string) string
		// empties says that Empty is refused for it, gives that Folder is and
		// forgets that Forget is.
		empties, gives, forgets bool
	}{
		"a machine's folder":    {func(_ *Store, folder, _ string) string { return folder }, true, false, false},
		"every machine's":       {func(s *Store, _, _ string) string { return filepath.Join(s.root, machinesDir) }, true, true, false},
		"a manifest's folder":   {func(_ *Store, _, manifest string) string { return manifest }, false, false, true},
		"every manifest's":      {func(s *Store, _, _ string) string { return filepath.Join(s.root, manifestsDir) }, false, true, true},
		"a machine's memory":    {func(_ *Store, folder, _ string) string { return Memory(folder) }, true, false, false},
		"a machine's state":     {func(_ *Store, folder, _ string) string { return State(folder) }, true, false, false},
		"a manifest":            {func(_ *Store, _, manifest string) string { return filepath.Join(manifest, manifestFile) }, false, false, true},
		"a manifest's own code": {func(_ *Store, _, manifest string) string { return filepath.Join(manifest, codeFile) }, false, false, true},
	} {
		t.Run(name, func(t *testing.T) {
			s, _ := taken(t, t.TempDir())
			folder, image, m := made(t, s)
			m, err := s.Publish(ctx, m, folder, image, uid)
			if err != nil {
				t.Fatal(err)
			}
			at := c.at(s, folder, s.manifestDir(home.Person(m.Athanor), m.Sequence))
			source := filepath.Join(t.TempDir(), "copy")
			if out, err := exec.Command("cp", "-a", at, source).CombinedOutput(); err != nil {
				t.Fatalf("%v: %s", err, out)
			}
			before := listed(t, source)
			mounttest.Over(t, source, at)
			if _, err := s.Verify(ctx, m, folder, image, uid); !errors.Is(err, ErrNotEncrypted) {
				t.Errorf("it verifies: %v", err)
			}
			next := m
			next.Sequence++
			if _, err := s.Publish(ctx, next, folder, image, uid); (c.empties || c.gives) != errors.Is(err, ErrNotEncrypted) {
				t.Errorf("it publishes: %v", err)
			}
			if _, err := s.Folder(uid); c.gives != (err != nil) {
				t.Errorf("it gives a folder: %v", err)
			}
			if err := s.Empty(folder, uid); c.empties != (err != nil) {
				t.Errorf("it is emptied: %v", err)
			}
			if err := s.Forget(m.Athanor, m.Sequence); c.forgets != (err != nil) {
				t.Errorf("it is forgotten: %v", err)
			}
			if err := s.Remove(folder); c.empties != (err != nil) {
				t.Errorf("it is removed: %v", err)
			}
			if after := listed(t, source); !slices.Equal(before, after) {
				t.Errorf("what is mounted was %q and is %q", before, after)
			}
		})
	}
}

// listed is every path at and under path, with its mode and size.
func listed(t *testing.T, path string) (all []string) {
	t.Helper()
	if err := filepath.WalkDir(path, func(p string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		info, err := d.Info()
		if err == nil {
			size := info.Size()
			if d.IsDir() {
				size = 0
			}
			all = append(all, fmt.Sprintf("%s %s %d", p, info.Mode(), size))
		}
		return err
	}); err != nil {
		t.Fatal(err)
	}
	return all
}

// A store is of the mount it was opened on: another volume mounted there since,
// encrypted too, is given nothing, asked nothing and emptied of nothing.
func TestAnotherVolumeMountedSinceIsNotTheStores(t *testing.T) {
	s, _ := taken(t, t.TempDir())
	folder, image, m := made(t, s)
	ctx, uid := context.Background(), os.Getuid()
	m, err := s.Publish(ctx, m, folder, image, uid)
	if err != nil {
		t.Fatal(err)
	}
	before := listed(t, s.root)
	s.mount++
	next := m
	next.Sequence++
	_, publish := s.Publish(ctx, next, folder, image, uid)
	_, verify := s.Verify(ctx, m, folder, image, uid)
	_, given := s.Folder(uid)
	for what, err := range map[string]error{"publishes": publish, "verifies": verify, "gives a folder": given, "is emptied": s.Empty(folder, uid),
		"is removed": s.Remove(folder), "is forgotten": s.Forget(m.Athanor, m.Sequence), "is cleared": s.clear()} {
		if !errors.Is(err, ErrNotEncrypted) {
			t.Errorf("it %s: %v", what, err)
		}
	}
	if after := listed(t, s.root); !slices.Equal(before, after) {
		t.Errorf("it was %q and is %q", before, after)
	}
}

// What is mounted over a place in the store as soon as that place was opened is
// not met by what is done there: a machine's files, its folder and a manifest are
// emptied, removed and forgotten where they are, on the volume, and a manifest is
// written there and taken back, since it would not be found, whether its folder,
// its machine's or a file of either is what is mounted over; the mount stays as it
// was. That is so of the volume's own device as of another.
func TestWhatIsMountedMeanwhileIsNotMet(t *testing.T) {
	if !mounttest.Own(t) {
		return
	}
	ctx, uid := context.Background(), os.Getuid()
	type done struct {
		do func(s *Store, m Manifest, folder, image string) error
		// at is what is mounted over, once it, or by where that is said, was
		// opened for the nth time.
		at func(s *Store, folder, manifest string) string
		n  int
		by func(s *Store, folder, manifest string) string
		// refused says that it is an error, and gone what of the volume's own is
		// there no more after it.
		refused bool
		gone    func(folder, manifest string) []string
		// stays says that the manifest's own folder is held by what is mounted
		// in it, so it cannot be taken back either.
		stays bool
	}
	machine := func(_ *Store, folder, _ string) string { return folder }
	machines := func(s *Store, _, _ string) string { return filepath.Join(s.root, machinesDir) }
	manifests := func(s *Store, _, _ string) string { return filepath.Join(s.root, manifestsDir) }
	memory := func(_ *Store, folder, _ string) string { return Memory(folder) }
	state := func(_ *Store, folder, _ string) string { return State(folder) }
	// signed is a file of the manifest that publish writes.
	signed := func(name string) func(*Store, string, string) string {
		return func(_ *Store, _, manifest string) string {
			return filepath.Join(strings.TrimSuffix(manifest, "-3")+"-4", name)
		}
	}
	files := func(folder, _ string) []string { return []string{Memory(folder), State(folder)} }
	empty := func(s *Store, _ Manifest, folder, _ string) error { return s.Empty(folder, uid) }
	remove := func(s *Store, _ Manifest, folder, _ string) error { return s.Remove(folder) }
	forget := func(s *Store, m Manifest, _, _ string) error { return s.Forget(m.Athanor, m.Sequence) }
	publish := func(s *Store, m Manifest, folder, image string) error {
		m.Sequence++
		_, err := s.Publish(ctx, m, folder, image, uid)
		return err
	}
	for name, c := range map[string]done{
		"emptied, its folder":         {empty, machine, 1, nil, false, files, false},
		"emptied, every machine's":    {empty, machines, 1, nil, false, files, false},
		"removed, every machine's":    {remove, machines, 1, nil, false, func(folder, _ string) []string { return []string{folder} }, false},
		"forgotten, every manifest's": {forget, manifests, 1, nil, false, func(_, manifest string) []string { return []string{manifest} }, false},
		"published, every manifest's": {publish, manifests, 2, nil, true, nil, false},
		"published, the machine's":    {publish, machine, 2, nil, true, nil, false},
		"published, every machine's":  {publish, machines, 3, nil, true, nil, false},
		"published, its memory":       {publish, memory, 4, manifests, true, nil, false},
		"published, its state":        {publish, state, 4, manifests, true, nil, false},
		"published, its manifest":     {publish, signed(manifestFile), 4, manifests, true, nil, true},
		"published, its code":         {publish, signed(codeFile), 4, manifests, true, nil, true},
	} {
		for _, another := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s, another device %t", name, another), func(t *testing.T) {
				s, _ := taken(t, t.TempDir())
				folder, image, m := made(t, s)
				m, err := s.Publish(ctx, m, folder, image, uid)
				if err != nil {
					t.Fatal(err)
				}
				manifest := s.manifestDir(home.Person(m.Athanor), m.Sequence)
				at := c.at(s, folder, manifest)
				by := at
				if c.by != nil {
					by = c.by(s, folder, manifest)
				}
				// What stands in for it has the names of what is there.
				from := t.TempDir()
				if another {
					mounttest.Another(t, from)
				}
				source := filepath.Join(from, "copy")
				device, opened := s.host.Device, 0
				var before []string
				s.host.Device = func(f *os.File) (uint64, error) {
					if f.Name() == by {
						if opened++; opened == c.n {
							if out, err := exec.Command("cp", "-a", at, source).CombinedOutput(); err != nil {
								t.Errorf("%v: %s", err, out)
							}
							mounttest.Over(t, source, at)
							before = listed(t, at)
						}
					}
					return device(f)
				}
				err = c.do(s, m, folder, image)
				if before == nil {
					t.Fatalf("it was opened %d times, so nothing was mounted", opened)
				}
				if c.refused != (err != nil) {
					t.Errorf("it answers %v", err)
				}
				if after := listed(t, at); !slices.Equal(before, after) {
					t.Errorf("what is mounted was %q and is %q", before, after)
				}
				if err := unix.Unmount(at, unix.MNT_DETACH); err != nil {
					t.Fatal(err)
				}
				if c.gone != nil {
					for _, path := range c.gone(folder, manifest) {
						if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
							t.Errorf("%s of the volume stays: %v", path, err)
						}
					}
				}
				if left, err := os.ReadDir(filepath.Join(s.root, manifestsDir)); err != nil || c.refused && !c.stays && (len(left) != 1 || left[0].Name() != filepath.Base(manifest)) {
					t.Errorf("the volume's manifests are %v, %v", left, err)
				}
			})
		}
	}
}

// A folder is known by what it is and not where: another at its path is another.
func TestAFoldersIdentityIsItsOwn(t *testing.T) {
	s, _ := taken(t, t.TempDir())
	folder, err := s.Folder(os.Getuid())
	if err != nil {
		t.Fatal(err)
	}
	first, err := s.At(folder)
	if again, aerr := s.At(folder); err != nil || aerr != nil || first == "" || again != first {
		t.Fatalf("it is %q and %q, %v, %v", first, again, err, aerr)
	}
	if err := errors.Join(os.Rename(folder, folder+"0"), os.Mkdir(folder, 0o700)); err != nil {
		t.Fatal(err)
	}
	if other, err := s.At(folder); err != nil || other == first {
		t.Fatalf("another at its path is %q too, %v", other, err)
	}
}
