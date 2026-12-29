// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package checkpoint keeps the state of a person's machine while it runs
// nowhere: the guest's memory and its VMM's state, as Firecracker writes them,
// and a manifest that says whose they are, of what disk, and that this start of
// the keeper wrote them. The memory holds whatever the person's programs held,
// their keys among it, in the clear, since the VMM maps the file as it is; so a
// store is opened on no volume but one the kernel encrypts (Host.Encrypted), and
// there is no way to write one elsewhere.
//
// A checkpoint is good for one resume. Its disk's record gives it a sequence no
// other has (home.Disk.Checkpoint) and is made to say that it is spent before
// anything of it runs again; its files are gone from their folder once the VMM
// has mapped them; and its manifest is under a key drawn at the keeper's start
// and kept nowhere, so none outlives the keeper that wrote it.
package checkpoint

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"

	"golang.org/x/sys/unix"
)

// ErrNotEncrypted is a folder no checkpoint is written to: what holds it is not
// known to be encrypted by the kernel.
var ErrNotEncrypted = errors.New("not on a volume the kernel encrypts (dm-crypt)")

// cryptKinds are the beginnings of the uuid that whoever sets a dm-crypt device
// up gives it. cryptsetup names its other devices alike, CRYPT-VERITY and
// CRYPT-INTEGRITY among them, which encrypt nothing: only these are taken.
var cryptKinds = []string{"CRYPT-LUKS1-", "CRYPT-LUKS2-", "CRYPT-PLAIN-", "CRYPT-LOOPAES-", "CRYPT-TCRYPT-", "CRYPT-BITLK-", "CRYPT-FVAULT2-"}

// deepest bounds how many devices may be stacked under a volume.
const deepest = 16

// Host is where the probe reads what is mounted and what it is on.
type Host struct {
	// Mounts is the mount table in /proc/PID/mountinfo's form, and Blocks
	// the block devices by their numbers, /sys/dev/block.
	Mounts, Blocks string
	// Device is the device a path is on.
	Device func(path string) (uint64, error)
}

// System is the machine's own.
var System = Host{Mounts: "/proc/self/mountinfo", Blocks: "/sys/dev/block", Device: func(path string) (uint64, error) {
	info, err := os.Lstat(path)
	if err != nil {
		return 0, err
	}
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok || !info.IsDir() {
		return 0, fmt.Errorf("%s is not a folder", path)
	}
	return uint64(st.Dev), nil
}}

// Encrypted answers nil where everything written under dir, a folder, reaches
// no disk but through dm-crypt: the volume mounted there is a block device that
// is a dm-crypt one, or is made of such devices alone. Anything else, or that
// cannot be read, is ErrNotEncrypted, saying what was found.
func (h Host) Encrypted(dir string) error {
	no := func(why string, args ...any) error {
		return fmt.Errorf("%s: %w: %s", dir, ErrNotEncrypted, fmt.Sprintf(why, args...))
	}
	dev, err := h.Device(dir)
	if err != nil {
		return no("%v", err)
	}
	number := fmt.Sprintf("%d:%d", unix.Major(dev), unix.Minor(dev))
	table, err := os.ReadFile(h.Mounts)
	if err != nil {
		return no("%v", err)
	}
	at, err := mountOf(string(table), dir)
	if err != nil {
		return no("%v", err)
	}
	// A filesystem with no one device under it (an overlay, a tmpfs, a
	// btrfs) has a number of its own that names no block device.
	if at.number != number {
		return no("%s is mounted there and the folder is on device %s", at.number, number)
	}
	if unix.Major(dev) == 0 {
		return no("%s, mounted at %s, is on no block device", at.kind, at.point)
	}
	if err := h.encrypts(filepath.Join(h.Blocks, number), 0); err != nil {
		return no("%s, mounted at %s from %s: %v", at.kind, at.point, number, err)
	}
	return nil
}

// encrypts answers nil where the block device at path, a folder of sysfs, is a
// dm-crypt device or stands on such devices alone (a logical volume on them).
func (h Host) encrypts(path string, depth int) error {
	if depth >= deepest {
		return errors.New("its devices are stacked too deep")
	}
	uuid, err := os.ReadFile(filepath.Join(path, "dm", "uuid"))
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	said := strings.TrimSpace(string(uuid))
	if slices.ContainsFunc(cryptKinds, func(kind string) bool { return strings.HasPrefix(said, kind) }) {
		return nil
	}
	under, err := os.ReadDir(filepath.Join(path, "slaves"))
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	if len(under) == 0 {
		if said == "" {
			said = "no device-mapper device"
		}
		return fmt.Errorf("it is on a device that is not encrypted (%s)", said)
	}
	for _, d := range under {
		if err := h.encrypts(filepath.Join(path, "slaves", d.Name()), depth+1); err != nil {
			return err
		}
	}
	return nil
}

// mounted is one line of the mount table.
type mounted struct{ number, point, kind string }

// mountOf is what is mounted at path: the last line of table whose mount point
// is path or the nearest folder above it.
func mountOf(table, path string) (mounted, error) {
	var found mounted
	for line := range strings.SplitSeq(table, "\n") {
		if line == "" {
			continue
		}
		fields := strings.Fields(line)
		dash := slices.Index(fields, "-")
		if len(fields) < 5 || dash < 6 || dash+1 >= len(fields) {
			return mounted{}, fmt.Errorf("the mount table's line %q", line)
		}
		point := unescape(fields[4])
		if point != path && point != "/" && !strings.HasPrefix(path, point+"/") {
			continue
		}
		if len(point) >= len(found.point) {
			found = mounted{number: fields[2], point: point, kind: fields[dash+1]}
		}
	}
	if found.point == "" {
		return mounted{}, errors.New("nothing is mounted there")
	}
	return found, nil
}

// unescape decodes the octal escapes of a mount table's path.
func unescape(s string) string {
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		if s[i] == '\\' && i+4 <= len(s) {
			if c, err := strconv.ParseUint(s[i+1:i+4], 8, 8); err == nil {
				b.WriteByte(byte(c))
				i += 3
				continue
			}
		}
		b.WriteByte(s[i])
	}
	return b.String()
}
