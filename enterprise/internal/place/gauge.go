// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package place

import (
	"bufio"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"

	"golang.org/x/sys/unix"

	"github.com/cyfrworks/cyfr/enterprise/internal/locusdir"
)

// Measured is what a machine has for virtual machines, and how many it has: totals,
// and nothing of what any of it is for.
type Measured struct {
	KVM                                            bool
	Capacity, Available, Processors, DiskFree      int64
	Active, Hibernated, HibernatedBytes, KeptDisks int64
}

// Gauge measures the machine.
type Gauge interface{ Measure() (Measured, error) }

// Machine is this one, as root on it finds it: the Locus says nothing of all this.
type Machine struct {
	Locus *locusdir.Locus
	// Memory is how much of the machine's is for virtual machines, or 0 for all.
	Memory int64
	// Asleep is the folder on this machine that the Locus has virtual machines asleep
	// in, or empty where it has none sleep.
	Asleep string
	// Device is what runs virtual machines, where the machine has it, and Proc where the
	// kernel says what runs: /dev/kvm and /proc.
	Device, Proc string
}

const (
	// monitor is what the process of each virtual machine is called. Any process may call
	// itself so, and hasOne is what the kernel calls what each has open that has a virtual
	// machine: no process has that but by the device that runs them.
	monitor = "firecracker"
	hasOne  = "anon_inode:kvm-vm"
	// firstNamespace is the kernel's number of the process namespace that all others
	// are in (PROC_PID_INIT_INO).
	firstNamespace = "pid:[4026531836]"
	// manifests is the folder of what is asleep in Machine.Asleep, one folder for each,
	// and machines that of their memory.
	manifests, machines = "manifests", "machines"
)

// Sees fails unless this process sees all that runs on the machine, and what each has open:
// one that does not would find no virtual machine where there are some.
func (m *Machine) Sees() error {
	is, err := os.Readlink(filepath.Join(m.Proc, "self/ns/pid"))
	if err != nil {
		return err
	}
	if is != firstNamespace {
		return errors.New("this cyfr-hostd is in a container that does not show it what runs on the machine: start that with the machine's own processes (--pid host)")
	}
	// The first process of the machine is nobody's to look into but who may into each.
	if _, err := os.ReadDir(filepath.Join(m.Proc, "1/fd")); err != nil {
		return fmt.Errorf("this cyfr-hostd is not let see what the processes of the machine have open, by which a virtual machine is known: start its container with --cap-add SYS_PTRACE, and with --security-opt apparmor=unconfined where the machine has AppArmor: %w", err)
	}
	return nil
}

func (m *Machine) Measure() (is Measured, err error) {
	total, free, err := m.memory()
	if err != nil {
		return is, err
	}
	is.Capacity, is.Available, is.Processors = total, free, int64(runtime.NumCPU())
	device, err := os.OpenFile(m.Device, os.O_RDWR|syscall.O_CLOEXEC, 0)
	if err == nil {
		is.KVM = true
		_ = device.Close()
	} else if !errors.Is(err, fs.ErrNotExist) && !errors.Is(err, unix.ENXIO) && !errors.Is(err, unix.ENODEV) && !errors.Is(err, fs.ErrPermission) {
		return is, err
	}
	active, used, err := m.active()
	if err != nil {
		return is, err
	}
	is.Active = active
	if m.Memory > 0 {
		// What else runs on the machine has the rest of it.
		is.Capacity = min(total, m.Memory)
		is.Available = max(0, min(free, is.Capacity-used))
	}
	if is.Hibernated, is.HibernatedBytes, err = m.asleep(); err != nil {
		return is, err
	}
	if is.KeptDisks, err = m.Locus.Disks(); err != nil {
		return is, fmt.Errorf("the disks it keeps: %w", err)
	}
	is.DiskFree, err = m.Locus.Free()
	return is, err
}

// memory is how much the machine has, and how much of that is free or would be.
func (m *Machine) memory() (total, free int64, err error) {
	from, err := os.Open(filepath.Join(m.Proc, "meminfo"))
	if err != nil {
		return 0, 0, err
	}
	defer from.Close()
	total, free = -1, -1
	lines := bufio.NewScanner(from)
	for lines.Scan() {
		name, value, _ := strings.Cut(lines.Text(), ":")
		into := map[string]*int64{"MemTotal": &total, "MemAvailable": &free}[name]
		if into == nil {
			continue
		}
		kib, err := strconv.ParseInt(strings.TrimSuffix(strings.TrimSpace(value), " kB"), 10, 64)
		if err != nil {
			return 0, 0, fmt.Errorf("%s: %w", name, err)
		}
		*into = kib << 10
	}
	if err := lines.Err(); err != nil {
		return 0, 0, err
	}
	if total < 0 || free < 0 {
		return 0, 0, errors.New("the kernel does not say how much memory there is")
	}
	return total, free, nil
}

// active is how many virtual machines run, whoever started them, and how much memory
// they have by now.
func (m *Machine) active() (count, bytes int64, err error) {
	proc, err := os.Open(m.Proc)
	if err != nil {
		return 0, 0, err
	}
	defer proc.Close()
	all, err := proc.Readdirnames(-1)
	if err != nil {
		return 0, 0, err
	}
	gone := func(err error) bool { return errors.Is(err, fs.ErrNotExist) || errors.Is(err, unix.ESRCH) }
	for _, name := range all {
		if _, err := strconv.ParseUint(name, 10, 31); err != nil {
			continue
		}
		called, err := os.ReadFile(filepath.Join(proc.Name(), name, "comm"))
		if gone(err) {
			continue // It has ended meanwhile.
		}
		if err != nil {
			return 0, 0, err
		}
		if strings.TrimSpace(string(called)) != monitor {
			continue
		}
		is, err := isMachine(filepath.Join(proc.Name(), name, "fd"))
		if gone(err) || err == nil && !is {
			continue
		}
		if err != nil {
			return 0, 0, fmt.Errorf("whether a process that is called %s has a virtual machine: %w", monitor, err)
		}
		has, err := os.ReadFile(filepath.Join(proc.Name(), name, "statm"))
		if gone(err) {
			continue
		}
		var size, resident int64
		if err == nil {
			_, err = fmt.Sscan(string(has), &size, &resident)
		}
		if err != nil {
			return 0, 0, fmt.Errorf("the memory of a virtual machine: %w", err)
		}
		count++
		bytes += resident * int64(os.Getpagesize())
	}
	return count, bytes, nil
}

// isMachine is whether a process has a virtual machine, by the folder of what it has open. One
// that has none yet, or no more, has the memory of any other process, and counts as that.
func isMachine(open string) (bool, error) {
	all, err := os.ReadDir(open)
	for _, one := range all {
		to, err := os.Readlink(filepath.Join(open, one.Name()))
		if errors.Is(err, fs.ErrNotExist) {
			continue // It is open no more.
		}
		if err != nil {
			return false, err
		}
		if to == hasOne {
			return true, nil
		}
	}
	return false, err
}

// asleep is how many virtual machines are on the disk alone, and how much they have
// there. What goes meanwhile is not counted.
func (m *Machine) asleep() (count, bytes int64, err error) {
	if m.Asleep == "" {
		return 0, 0, nil
	}
	in, err := os.Open(filepath.Join(m.Asleep, manifests))
	if errors.Is(err, fs.ErrNotExist) {
		// None ever slept there, if that is where they do.
		_, err := os.Stat(m.Asleep)
		return 0, 0, err
	}
	if err != nil {
		return 0, 0, err
	}
	defer in.Close()
	all, err := in.Readdirnames(-1)
	if err != nil {
		return 0, 0, err
	}
	err = filepath.WalkDir(filepath.Join(m.Asleep, machines), func(_ string, entry fs.DirEntry, err error) error {
		if errors.Is(err, fs.ErrNotExist) {
			return nil
		}
		if err != nil {
			return err
		}
		if about, err := entry.Info(); err == nil && about.Mode().IsRegular() {
			bytes += about.Sys().(*syscall.Stat_t).Blocks * 512
		}
		return nil
	})
	return int64(len(all)), bytes, err
}
