// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package home

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/proc"
)

// An image's incarnation is the uuid its making drew, another for each image,
// and the same however it is read; what has none, or is no image of the uid's, is
// refused.
func TestAnImagesIncarnationIsItsFilesystems(t *testing.T) {
	needMke2fs(t)
	k := keptOfMine(t, 2)
	seen := map[string]bool{}
	for _, a := range []string{"ath_1", "ath_2"} {
		if err := k.EnsureImage(a, os.Getuid(), proc.Own); err != nil {
			t.Fatal(err)
		}
		is, err := ImageIncarnation(k.ImagePath(a), os.Getuid())
		if err != nil || !incarnationPattern.MatchString(is) || seen[is] {
			t.Fatalf("%s's is %q, %v", a, is, err)
		}
		seen[is] = true
		if again, err := ImageIncarnation(k.ImagePath(a), os.Getuid()); err != nil || again != is {
			t.Fatalf("read again it is %q, %v", again, err)
		}
	}
	f, err := os.OpenFile(k.ImagePath("ath_1"), os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if _, err := f.WriteAt(make([]byte, 16), superblockAt+uuidAt); err != nil {
		t.Fatal(err)
	}
	if _, err := ImageIncarnation(k.ImagePath("ath_1"), os.Getuid()); !errors.Is(err, ErrNoIncarnation) {
		t.Fatalf("one of no uuid: %v", err)
	}
	if _, err := f.WriteAt(make([]byte, 4096), 0); err != nil {
		t.Fatal(err)
	}
	if _, err := ImageIncarnation(k.ImagePath("ath_1"), os.Getuid()); !errors.Is(err, ErrNoIncarnation) {
		t.Fatalf("one of no filesystem: %v", err)
	}
	pipe := filepath.Join(t.TempDir(), "p.img")
	if err := unix.Mkfifo(pipe, 0o600); err != nil {
		t.Fatal(err)
	}
	read := make(chan error, 1)
	go func() { _, err := ImageIncarnation(pipe, os.Getuid()); read <- err }()
	select {
	case err := <-read:
		if !errors.Is(err, ErrNotImage) {
			t.Fatalf("a pipe: %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("a pipe is waited for")
	}
	link := filepath.Join(t.TempDir(), "x.img")
	if err := os.Symlink(k.ImagePath("ath_2"), link); err != nil {
		t.Fatal(err)
	}
	if _, err := ImageIncarnation(link, os.Getuid()); err == nil {
		t.Fatal("a link was followed")
	}
}

// needMke2fs skips where the host has no mke2fs (the real-kernel step's Go
// container); the runner's own step has it.
func needMke2fs(t *testing.T) {
	t.Helper()
	if _, err := os.Stat(Mke2fs); err != nil {
		t.Skipf("this host has no %s: %v", Mke2fs, err)
	}
}

// temporaries is every image temporary left under root.
func temporaries(t *testing.T, root string) []string {
	t.Helper()
	m, err := filepath.Glob(filepath.Join(root, ".*"+ImageSuffix+".*"))
	if err != nil {
		t.Fatal(err)
	}
	return m
}

// A person's disk image is one sparse ext4 file directly under the kept
// root, named by the person, of the disk's uid and its own group with
// ImageMode, the uid's alone, ImageBytes long though it holds far less, and
// made once: a second ensure changes nothing. Here the disk's uid is the
// test's own.
func TestADisksImageIsASparseExt4FileMadeOnce(t *testing.T) {
	needMke2fs(t)
	k := keptOfMine(t, 1)
	if err := k.EnsureImage("ath_1", os.Getuid(), proc.Own); err != nil {
		t.Fatal(err)
	}
	path := k.ImagePath("ath_1")
	if path != filepath.Join(k.Root, Person("ath_1")+".img") {
		t.Fatalf("the image is at %s", path)
	}
	info, err := os.Lstat(path)
	if err != nil {
		t.Fatal(err)
	}
	st := info.Sys().(*syscall.Stat_t)
	switch {
	case !info.Mode().IsRegular() || info.Mode().Perm() != ImageMode:
		t.Fatalf("the image is %s, not a regular file of %o", info.Mode(), ImageMode)
	case int(st.Uid) != os.Getuid() || int(st.Gid) != os.Getuid():
		t.Fatalf("the image is %d:%d", st.Uid, st.Gid)
	case info.Size() != ImageBytes:
		t.Fatalf("the image is %d bytes long, not %d", info.Size(), ImageBytes)
	case st.Blocks*512 > 256<<20:
		t.Fatalf("the image holds %d bytes of the volume: it is not sparse", st.Blocks*512)
	}
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	magic := make([]byte, 2)
	_, err = f.ReadAt(magic, 1024+56)
	f.Close()
	if err != nil || binary.LittleEndian.Uint16(magic) != 0xEF53 {
		t.Fatalf("the image holds no ext4 superblock: %x %v", magic, err)
	}
	before := st.Ino
	mtime := info.ModTime()
	if err := k.EnsureImage("ath_1", os.Getuid(), proc.Own); err != nil {
		t.Fatal(err)
	}
	again, err := os.Lstat(path)
	if err != nil || again.Sys().(*syscall.Stat_t).Ino != before || !again.ModTime().Equal(mtime) {
		t.Fatalf("a second ensure made the image again: %v", err)
	}
	if left := temporaries(t, k.Root); len(left) != 0 {
		t.Fatalf("the making left %v", left)
	}
}

// A new image tells its first mount that its inode tables are zero already,
// every group of them, so the guest writes none of them: they read as zero
// from a file that has never held anything, and stay out of it.
func TestANewImageLeavesTheGuestNothingToZero(t *testing.T) {
	needMke2fs(t)
	k := keptOfMine(t, 1)
	if err := k.EnsureImage("ath_1", os.Getuid(), proc.Own); err != nil {
		t.Fatal(err)
	}
	out, err := exec.Command(filepath.Join(filepath.Dir(Mke2fs), "dumpe2fs"), k.ImagePath("ath_1")).Output()
	if err != nil {
		t.Fatal(err)
	}
	groups, zeroed := 0, 0
	for _, line := range strings.Split(string(out), "\n") {
		if strings.HasPrefix(line, "Group ") && strings.Contains(line, ": (Blocks ") {
			groups++
			if strings.Contains(line, "ITABLE_ZEROED") {
				zeroed++
			}
		}
	}
	if groups == 0 || zeroed != groups {
		t.Fatalf("%d of the image's %d groups are left for the guest to zero", groups-zeroed, groups)
	}
}

// A making that fails, or outlives its bound, leaves no image and no
// temporary; one past its bound is killed with its process group.
func TestAFailedMakingLeavesNoImage(t *testing.T) {
	saved, savedWait := Mke2fs, MakeImageWait
	t.Cleanup(func() { Mke2fs, MakeImageWait = saved, savedWait })
	dir := t.TempDir()
	pidFile := filepath.Join(dir, "child")
	slow := filepath.Join(dir, "slow-mke2fs")
	// sleep-ok: the stand-in maker outlives the making's shortened bound,
	// which ends it with the child it started.
	script := "#!/bin/sh\nsleep 30 &\necho $! > " + pidFile + "\nwait\n"
	if err := os.WriteFile(slow, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct {
		maker string
		wait  time.Duration
		why   string
	}{{"/bin/false", time.Minute, "mke2fs: exit status 1"}, {slow, 300 * time.Millisecond, "did not finish within 300ms"}} {
		Mke2fs, MakeImageWait = c.maker, c.wait
		k := keptOfMine(t, 1)
		began := time.Now()
		err := k.EnsureImage("ath_1", os.Getuid(), proc.Own)
		if err == nil || !strings.Contains(err.Error(), c.why) {
			t.Fatalf("%s: the making answered %v", c.maker, err)
		}
		// Its bound holds whatever the maker started: a child left alive
		// would hold its output, and the making, open past it.
		if took := time.Since(began); took > c.wait+5*time.Second {
			t.Fatalf("%s: the making took %s, past its bound %s", c.maker, took, c.wait)
		}
		if _, err := os.Lstat(k.ImagePath("ath_1")); !os.IsNotExist(err) {
			t.Fatalf("%s: a failed making left an image: %v", c.maker, err)
		}
		if left := temporaries(t, k.Root); len(left) != 0 {
			t.Fatalf("%s: a failed making left %v", c.maker, left)
		}
	}
	raw, err := os.ReadFile(pidFile)
	if err != nil {
		t.Fatal(err)
	}
	pid, err := strconv.Atoi(strings.TrimSpace(string(raw)))
	if err != nil {
		t.Fatal(err)
	}
	// The child has ended once it is gone or a zombie: where nothing reaps
	// orphans (go test as a container's first process) it stays one.
	for deadline := time.Now().Add(5 * time.Second); !ended(pid); {
		if time.Now().After(deadline) {
			t.Fatalf("the maker's child %d outlived the making's bound", pid)
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded wait for the killed child's end
	}
}

// ended says the process pid has ended: it is gone, or a zombie, its state
// in /proc/<pid>/stat Z (the field after its command's closing parenthesis).
func ended(pid int) bool {
	stat, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/stat")
	if err != nil {
		return true
	}
	i := strings.LastIndexByte(string(stat), ')')
	return i < 0 || strings.HasPrefix(strings.TrimLeft(string(stat[i+1:]), " "), "Z")
}

// What stands at an image's path and is not a regular file, a link above
// all, is refused and left as it is: the making never follows it.
func TestAnImagesPathThatIsNoRegularFileIsRefused(t *testing.T) {
	k := keptOfMine(t, 1)
	target := filepath.Join(t.TempDir(), "elsewhere")
	if err := os.WriteFile(target, []byte("not an image"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, k.ImagePath("ath_1")); err != nil {
		t.Fatal(err)
	}
	err := k.EnsureImage("ath_1", os.Getuid(), proc.Own)
	if err == nil || !strings.Contains(err.Error(), "is not a regular file") {
		t.Fatalf("a link at the image's path answered %v", err)
	}
	if got, err := os.ReadFile(target); err != nil || string(got) != "not an image" {
		t.Fatalf("the link's target was touched: %q %v", got, err)
	}
	if err := os.Remove(k.ImagePath("ath_1")); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(k.ImagePath("ath_1"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := k.EnsureImage("ath_1", os.Getuid(), proc.Own); err == nil || !strings.Contains(err.Error(), "is not a regular file") {
		t.Fatalf("a folder at the image's path answered %v", err)
	}
}

// A number that is no uid makes nothing: the making runs as the uid it is
// given.
func TestAnImageOfNoUIDIsRefused(t *testing.T) {
	k := keptOfMine(t, 1)
	for _, uid := range []int{-1, 1 << 31, 1 << 32} {
		if err := k.EnsureImage("ath_1", uid, proc.Own); err == nil || !strings.Contains(err.Error(), "is not a uid") {
			t.Fatalf("uid %d answered %v", uid, err)
		}
		if _, err := os.Lstat(k.ImagePath("ath_1")); !os.IsNotExist(err) {
			t.Fatalf("uid %d made an image: %v", uid, err)
		}
		if left := temporaries(t, k.Root); len(left) != 0 {
			t.Fatalf("uid %d left %v", uid, left)
		}
	}
}

// LoadDisks takes a record of an image, removes what a dead making left,
// and still refuses a form it does not know.
func TestTheRecordsTakeAnImageAndRemoveADeadMakingsTemporary(t *testing.T) {
	k := keptOfMine(t, 2)
	if _, _, err := k.LoadDisks(); err != nil {
		t.Fatal(err)
	}
	d := Disk{Athanor: "ath_1", Form: FormImage, UID: os.Getuid(), Homes: []string{"vlt_a"}}
	if err := k.WriteDisk(d); err != nil {
		t.Fatal(err)
	}
	left := filepath.Join(k.Root, "."+Person("ath_1")+ImageSuffix+".123456")
	other := filepath.Join(k.Root, ".not-a-person.img.1")
	for _, f := range []string{left, other} {
		if err := os.WriteFile(f, nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	disks, _, err := k.LoadDisks()
	if err != nil {
		t.Fatal(err)
	}
	if got := disks["ath_1"]; got == nil || got.Form != FormImage || !got.Holds("vlt_a") {
		t.Fatalf("the image's record read %+v", got)
	}
	if _, err := os.Lstat(left); !os.IsNotExist(err) {
		t.Fatalf("a dead making's temporary stays: %v", err)
	}
	if _, err := os.Lstat(other); err != nil {
		t.Fatalf("a file not of a making was removed: %v", err)
	}
	// The keeper writes no record of an unknown form; one put there by
	// hand is refused at the next load.
	d.Form = "volume"
	if err := k.WriteDisk(d); !errors.Is(err, ErrBadRecord) {
		t.Fatalf("a record of an unknown form was written: %v", err)
	}
	data, err := json.Marshal(d)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(k.recordPath(Person(d.Athanor)), data, RecordMode); err != nil {
		t.Fatal(err)
	}
	if _, _, err := k.LoadDisks(); err == nil || !strings.Contains(err.Error(), `has form "volume"`) {
		t.Fatalf("a record of an unknown form answered %v", err)
	}
}

// An image is given its VM only as its disk's uid's alone: a regular file,
// not a link, of that uid and its group, mode 0600. Here the disk's uid is
// the test's own, whose group is its own uid's number only where they
// agree; a test run otherwise checks the refusals alone.
func TestAnImageIsCheckedAsItsUIDsAloneAtEachStart(t *testing.T) {
	k := keptOfMine(t, 1)
	uid := os.Getuid()
	path := k.ImagePath("ath_1")
	if err := CheckImage(path, uid); !os.IsNotExist(err) {
		t.Fatalf("an absent image answered %v", err)
	}
	if err := os.WriteFile(path, nil, ImageMode); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, ImageMode); err != nil {
		t.Fatal(err)
	}
	if uid == os.Getgid() {
		if err := CheckImage(path, uid); err != nil {
			t.Fatalf("the uid's own image answered %v", err)
		}
	}
	if err := CheckImage(path, uid+1); !errors.Is(err, ErrNotImage) {
		t.Fatalf("an image of another uid answered %v", err)
	}
	if err := os.Chmod(path, 0o640); err != nil {
		t.Fatal(err)
	}
	if err := CheckImage(path, uid); !errors.Is(err, ErrNotImage) {
		t.Fatalf("an image its group reads answered %v", err)
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	target := filepath.Join(t.TempDir(), "elsewhere")
	if err := os.WriteFile(target, nil, ImageMode); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, path); err != nil {
		t.Fatal(err)
	}
	if err := CheckImage(path, uid); !errors.Is(err, ErrNotImage) {
		t.Fatalf("a link at the image's path answered %v", err)
	}
}
