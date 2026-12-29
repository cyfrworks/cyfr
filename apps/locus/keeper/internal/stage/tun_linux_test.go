// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package stage

import (
	"errors"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"testing"
	"unsafe"

	"golang.org/x/sys/unix"
)

// A person's machine's space is given the tun device at its own path,
// /dev/net/tun, where the VMM opens it, by the recursive bind the Locus
// profile allows into the space (a plain one it refuses), and nothing else
// of /dev/net. As root in a user and mount namespace of the test's own, as
// a stage builds its space: keeper-ci's real-kernel step, under the
// profile, given /dev/net/tun.
func TestAPersonsMachineSpaceHasTheTunDeviceAtItsOwnPath(t *testing.T) {
	if os.Getenv("CYFR_STAGE_TUN") == "1" {
		tunSpace(t)
		return
	}
	if os.Getuid() != 0 {
		t.Skip("building a space's /dev at its root needs root")
	}
	if _, err := os.Stat("/dev/net/tun"); err != nil {
		t.Skipf("this host has no /dev/net/tun: %v", err)
	}
	cmd := exec.Command(os.Args[0], "-test.run=^TestAPersonsMachineSpaceHasTheTunDeviceAtItsOwnPath$", "-test.count=1", "-test.v")
	cmd.Env = append(os.Environ(), "CYFR_STAGE_TUN=1")
	cmd.SysProcAttr = &syscall.SysProcAttr{
		Cloneflags:  syscall.CLONE_NEWUSER | syscall.CLONE_NEWNS,
		UidMappings: []syscall.SysProcIDMap{{ContainerID: 0, HostID: 0, Size: 1}},
		GidMappings: []syscall.SysProcIDMap{{ContainerID: 0, HostID: 0, Size: 1}},
	}
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("%s (%v)", out, err)
	}
	if !strings.Contains(string(out), "--- PASS") {
		t.Fatalf("the space's side did not pass:\n%s", out)
	}
}

func tunSpace(t *testing.T) {
	if err := unix.Mount("", "/", "", unix.MS_REC|unix.MS_PRIVATE, ""); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(Root, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := unix.Mount("space", Root, "tmpfs", unix.MS_NOSUID|unix.MS_NODEV, "mode=0755,size=4m"); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(Root+"/dev", 0o755); err != nil {
		t.Fatal(err)
	}
	if err := unix.Mount("space-dev", Root+"/dev", "tmpfs", unix.MS_NOSUID, "mode=0755,size=64k"); err != nil {
		t.Fatal(err)
	}
	if err := buildDev(false, true, 0); err != nil {
		t.Fatalf("the space's /dev: %v", err)
	}
	info, err := os.Lstat(Root + "/dev/net/tun")
	if err != nil || info.Mode()&os.ModeCharDevice == 0 {
		t.Fatalf("the space's /dev/net/tun is %v (%v), not the device", info, err)
	}
	fd, err := unix.Open(Root+"/dev/net/tun", unix.O_RDWR|unix.O_CLOEXEC, 0)
	if err != nil {
		t.Fatalf("opening the space's /dev/net/tun: %v", err)
	}
	defer unix.Close(fd)
	var features uint32
	if _, _, errno := unix.Syscall(unix.SYS_IOCTL, uintptr(fd), unix.TUNGETFEATURES, uintptr(unsafe.Pointer(&features))); errno != 0 || features&unix.IFF_TAP == 0 {
		t.Fatalf("the space's /dev/net/tun is no tun device: %v, features %#x", errno, features)
	}
	entries, err := os.ReadDir(Root + "/dev/net")
	if err != nil || len(entries) != 1 || entries[0].Name() != "tun" {
		t.Fatalf("the space's /dev/net holds %v (%v), not tun alone", entries, err)
	}
	if _, err := os.Lstat(Root + "/dev/tun"); !os.IsNotExist(err) {
		t.Fatalf("the space holds a /dev/tun: %v", err)
	}
}

// A scratch folder on a machine that grows holds half of what the machine
// may grow to, as one on any other holds half the machine's memory.
func TestAScratchFolderIsSizedByWhatTheMachineMayGrowTo(t *testing.T) {
	if got := scratchOpts(8 << 30); got != "mode=1777,size=4294967296" {
		t.Fatal(got)
	}
	if got := scratchOpts(0); got != "mode=1777" {
		t.Fatal(got)
	}
}

// A machine's checkpoint folder is in its space where it is the very one the
// keeper gave, with nothing mounted in it: another mounted at its path since, or
// something over one of its files, of the same device too, builds no space.
func TestAMachineSpaceHasTheCheckpointFolderItWasGiven(t *testing.T) {
	if os.Getenv("CYFR_STAGE_SAVE") == "1" {
		savedSpace(t)
		return
	}
	if os.Getuid() != 0 {
		t.Skip("binding into a space's root needs root")
	}
	cmd := exec.Command(os.Args[0], "-test.run=^TestAMachineSpaceHasTheCheckpointFolderItWasGiven$", "-test.count=1", "-test.v")
	cmd.Env = append(os.Environ(), "CYFR_STAGE_SAVE=1")
	cmd.SysProcAttr = &syscall.SysProcAttr{
		Cloneflags:  syscall.CLONE_NEWUSER | syscall.CLONE_NEWNS,
		UidMappings: []syscall.SysProcIDMap{{ContainerID: 0, HostID: 0, Size: 1}},
		GidMappings: []syscall.SysProcIDMap{{ContainerID: 0, HostID: 0, Size: 1}},
	}
	out, err := cmd.CombinedOutput()
	if err != nil || !strings.Contains(string(out), "--- PASS") {
		t.Fatalf("the space's side did not pass (%v):\n%s", err, out)
	}
}

func savedSpace(t *testing.T) {
	if err := unix.Mount("", "/", "", unix.MS_REC|unix.MS_PRIVATE, ""); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(Root, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := unix.Mount("space", Root, "tmpfs", unix.MS_NOSUID|unix.MS_NODEV, "mode=0755,size=4m"); err != nil {
		t.Fatal(err)
	}
	// The profile lets nothing be mounted but below the space's root.
	given, other := Root+"/ck/given", Root+"/ck/other"
	for _, dir := range []string{given, other} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	var st unix.Stat_t
	if err := unix.Stat(given, &st); err != nil {
		t.Fatal(err)
	}
	at := FolderAt(uint64(st.Dev), st.Ino)
	if err := bindOne(given, at, true); err != nil {
		t.Fatalf("the folder it was given: %v", err)
	}
	if err := os.WriteFile(Root+given+"/f", nil, 0o600); err != nil {
		t.Fatalf("the space may not write there: %v", err)
	}
	if err := unix.Unmount(Root+given, unix.MNT_DETACH); err != nil {
		t.Fatal(err)
	}
	if err := unix.Mount(other, given, "", unix.MS_BIND|unix.MS_REC, ""); err != nil {
		t.Fatal(err)
	}
	if err := bindOne(given, at, true); err == nil || !strings.Contains(err.Error(), "another folder") {
		t.Fatalf("another mounted at its path: %v", err)
	}
	for _, at := range []string{Root + given, given} {
		if err := unix.Unmount(at, unix.MNT_DETACH); err != nil {
			t.Fatal(err)
		}
	}
	// Something mounted in it, over a file or a folder of its own.
	if err := errors.Join(os.WriteFile(given+"/memory", nil, 0o600), os.WriteFile(other+"/memory", nil, 0o600),
		os.Mkdir(given+"/below", 0o700)); err != nil {
		t.Fatal(err)
	}
	for in, from := range map[string]string{given + "/memory": other + "/memory", given + "/below": other} {
		if err := unix.Mount(from, in, "", unix.MS_BIND|unix.MS_REC, ""); err != nil {
			t.Fatal(err)
		}
		for _, writable := range []bool{true, false} {
			if err := bindOne(given, at, writable); err == nil || !strings.Contains(err.Error(), "something is mounted in") {
				t.Errorf("with %s mounted over, writable %t: %v", in, writable, err)
			}
			if err := unix.Unmount(Root+given, unix.MNT_DETACH); err != nil {
				t.Fatal(err)
			}
		}
		if err := unix.Unmount(in, unix.MNT_DETACH); err != nil {
			t.Fatal(err)
		}
	}
	if err := bindOne(given, at, false); err != nil {
		t.Errorf("with nothing mounted in it any more: %v", err)
	}
}
