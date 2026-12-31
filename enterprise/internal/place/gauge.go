// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package place

import (
	"bufio"
	"errors"
	"fmt"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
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

// What a Locus has run is in groups of its own (contracts/vectors/locus_groups.json), each
// after the one that the Locus was given.
var (
	// isKeepers is the one that the Locus's keeper is in for as long as that runs, as root.
	isKeepers = regexp.MustCompile(`^(.*)/service/keeper$`)
	// isMachines is the one of a virtual machine, one for each, by its role and its user. The keeper
	// puts nothing else there, and nobody but root makes such a group or goes into one.
	isMachines = regexp.MustCompile(`^(.*)/work/(?:rest/)?([a-z][a-z0-9]{0,15})/machines/keeper-[1-9][0-9]{0,9}/bound$`)
)

// notRoles are names of the tree's own, which no role has.
var notRoles = []string{"keeper", "machines", "rest"}

// ErrNoLocus is of a machine on which no Locus is seen to run. How many virtual machines run
// is not known then: one that is not seen may have some.
var ErrNoLocus = errors.New("no Locus is seen to run on this machine, by whose groups its virtual machines are counted")

const (
	// firstNamespace is the kernel's number of the process namespace that all others
	// are in (PROC_PID_INIT_INO).
	firstNamespace = "pid:[4026531836]"
	// manifests is the folder of what is asleep in Machine.Asleep, one folder for each,
	// and machines that of their memory.
	manifests, machines = "manifests", "machines"
)

// Sees fails unless this process sees all that runs on the machine: one that does not would
// find no virtual machine where there are some.
func (m *Machine) Sees() error {
	is, err := os.Readlink(filepath.Join(m.Proc, "self/ns/pid"))
	if err != nil {
		return err
	}
	if is != firstNamespace {
		return errors.New("this cyfr-hostd is in a container that does not show it what runs on the machine: start that with the machine's own processes (--pid host)")
	}
	return nil
}

// Measure is what the machine has now. It is ErrNoLocus, and no more is known than whether it
// has KVM, where no Locus runs.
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

// active is how many virtual machines run that a Locus on this machine has run, and how much
// memory they have by now.
func (m *Machine) active() (count, bytes int64, err error) {
	loci, err := m.loci()
	if err == nil && len(loci) == 0 {
		err = ErrNoLocus
	}
	for _, machines := range loci {
		for _, pages := range machines {
			count++
			bytes += pages * int64(os.Getpagesize())
		}
	}
	return count, bytes, err
}

// loci are the virtual machines of each Locus that runs: which of the groups that are such a
// one's have a process, and how many pages of memory those have. The kernel says of each process
// where it is to whoever sees it, and it takes no right over any. What a process calls itself,
// and what else runs on the machine, says nothing.
func (m *Machine) loci() (map[string]map[string]int64, error) {
	proc, err := os.Open(m.Proc)
	if err != nil {
		return nil, err
	}
	defer proc.Close()
	all, err := proc.Readdirnames(-1)
	if err != nil {
		return nil, err
	}
	runs, loci := map[string]bool{}, map[string]map[string]int64{}
	for _, pid := range all {
		if _, err := strconv.ParseUint(pid, 10, 31); err != nil {
			continue
		}
		locus, group, pages, err := m.isIn(pid)
		if errors.Is(err, fs.ErrNotExist) || errors.Is(err, unix.ESRCH) {
			continue // It has ended meanwhile.
		}
		switch {
		case err != nil:
			return nil, fmt.Errorf("what the process %s is of: %w", pid, err)
		case locus == "":
			continue
		case loci[locus] == nil:
			loci[locus] = map[string]int64{}
		}
		if group == "" {
			runs[locus] = true
		} else {
			loci[locus][group] += pages
		}
	}
	maps.DeleteFunc(loci, func(locus string, _ map[string]int64) bool { return !runs[locus] })
	return loci, nil
}

// isIn is, of the keeper of a Locus, the group that the Locus was given, and of a process of a
// virtual machine that, the machine's own group, and how many pages of memory it has. It is
// nothing of any other process. A Locus's is said with a slash after it, and so is never empty.
func (m *Machine) isIn(pid string) (locus, group string, pages int64, err error) {
	reads := func(what string) (string, error) {
		text, err := os.ReadFile(filepath.Join(m.Proc, pid, what))
		return string(text), err
	}
	text, err := reads("cgroup")
	if err != nil {
		return "", "", 0, err
	}
	in := ""
	for line := range strings.Lines(text) {
		// The one that every process has of the hierarchy that all are in.
		if at, is := strings.CutPrefix(line, "0::"); is {
			in = strings.TrimSuffix(at, "\n")
		}
	}
	if of := isKeepers.FindStringSubmatch(in); of != nil {
		// Somebody else may have a group of that name be made for what is theirs.
		text, err := reads("status")
		if err != nil {
			return "", "", 0, err
		}
		for line := range strings.Lines(text) {
			if ids, is := strings.CutPrefix(line, "Uid:"); is {
				if as := strings.Fields(ids); len(as) == 4 && as[0] == "0" && as[1] == "0" {
					return of[1] + "/", "", 0, nil
				}
				return "", "", 0, nil
			}
		}
		return "", "", 0, errors.New("the kernel does not say whose it is")
	}
	of := isMachines.FindStringSubmatch(in)
	if of == nil || slices.Contains(notRoles, of[2]) {
		return "", "", 0, nil
	}
	if text, err = reads("statm"); err != nil {
		return "", "", 0, err
	}
	var size int64
	if _, err := fmt.Sscan(text, &size, &pages); err != nil {
		return "", "", 0, fmt.Errorf("its memory: %w", err)
	}
	return of[1] + "/", in, pages, nil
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
