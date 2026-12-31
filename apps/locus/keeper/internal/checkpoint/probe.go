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
	"strings"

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

// Host is where the probe reads what an open folder is on.
type Host struct {
	// Blocks are the block devices by their numbers, /sys/dev/block.
	Blocks string
	// Device is the device an open folder is on.
	Device func(f *os.File) (uint64, error)
}

// System is the machine's own.
var System = Host{Blocks: "/sys/dev/block", Device: func(f *os.File) (uint64, error) {
	var st unix.Stat_t
	if err := unix.Fstat(int(f.Fd()), &st); err != nil {
		return 0, err
	}
	return uint64(st.Dev), nil
}}

// Encrypted answers nil where everything written under the open folder f reaches
// no disk but through dm-crypt: the device its filesystem is on is a dm-crypt
// one, or is made of such devices alone. Anything else, or that cannot be read,
// is ErrNotEncrypted, saying what was found. It is of f itself, whatever stands
// at its path by now.
func (h Host) Encrypted(f *os.File) error {
	no := func(why string, args ...any) error {
		return fmt.Errorf("%s: %w: %s", f.Name(), ErrNotEncrypted, fmt.Sprintf(why, args...))
	}
	dev, err := h.Device(f)
	if err != nil {
		return no("%v", err)
	}
	// A filesystem with no one device under it (an overlay, a tmpfs, a
	// btrfs) has a number of its own that names no block device.
	if unix.Major(dev) == 0 {
		return no("it is on no block device (%d:%d)", unix.Major(dev), unix.Minor(dev))
	}
	number := fmt.Sprintf("%d:%d", unix.Major(dev), unix.Minor(dev))
	if err := h.encrypts(filepath.Join(h.Blocks, number), 0); err != nil {
		return no("%s: %v", number, err)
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
