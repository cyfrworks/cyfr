// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package place

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/locusdir"
)

// machine is one whose /proc, device and folders are a test's.
func machine(t *testing.T) (*Machine, func(path, text string)) {
	t.Helper()
	root := t.TempDir()
	m := &Machine{Locus: &locusdir.Locus{At: "locus.example", Folder: filepath.Join(root, "locus")}, Proc: filepath.Join(root, "proc"), Device: filepath.Join(root, "kvm")}
	must(t, m.Locus.Make())
	puts := func(path, text string) {
		t.Helper()
		at := filepath.Join(root, path)
		must(t, errors.Join(os.MkdirAll(filepath.Dir(at), 0o700), os.WriteFile(at, []byte(text), 0o600)))
	}
	puts("proc/meminfo", "MemTotal:       67108864 kB\nMemFree:         1048576 kB\nMemAvailable:   41943040 kB\nBuffers:               0 kB\n")
	puts("proc/1/comm", "systemd\n")
	puts("proc/self/comm", "firecracker\n") // It is no process's number.
	return m, puts
}

func TestAMachineIsMeasuredByWhatIsOnIt(t *testing.T) {
	m, puts := machine(t)
	is := func(what string, want func(*Measured)) {
		t.Helper()
		got, err := m.Measure()
		must(t, err)
		if got.DiskFree <= 0 {
			t.Errorf("%s: it has no disk", what)
		}
		got.DiskFree = 0
		all := Measured{Capacity: 64 * gib, Available: 40 * gib, Processors: int64(runtime.NumCPU())}
		want(&all)
		if got != all {
			t.Errorf("%s: it is %+v, and not %+v", what, got, all)
		}
	}
	is("a machine with nothing", func(*Measured) {})
	puts("kvm", "")
	is("one that runs virtual machines", func(m *Measured) { m.KVM = true })
	page := int64(os.Getpagesize())
	puts("proc/200/comm", "firecracker\n")
	puts("proc/200/statm", fmt.Sprintf("%d %d 1 1 0 1 0\n", 8*gib/page, 2*gib/page))
	puts("proc/201/comm", "firecracker\n")
	puts("proc/201/statm", fmt.Sprintf("%d %d 1 1 0 1 0\n", 8*gib/page, gib/page))
	puts("proc/202/comm", "firecracker-not\n")
	must(t, os.MkdirAll(filepath.Join(m.Proc, "203"), 0o700)) // It has just ended.
	is("two run", func(m *Measured) { m.KVM, m.Active = true, 2 })
	m.Memory = 16 * gib
	is("a part of it is for them", func(m *Measured) { m.KVM, m.Active, m.Capacity, m.Available = true, 2, 16*gib, 13*gib })
	m.Memory = 50 * gib
	is("more than there is left", func(m *Measured) { m.KVM, m.Active, m.Capacity, m.Available = true, 2, 50*gib, 40*gib })
	m.Memory = gib
	is("less than they have by now", func(m *Measured) { m.KVM, m.Active, m.Capacity, m.Available = true, 2, gib, 0 })
	m.Memory = 0

	puts("locus/private/kept/"+home+"/0a.img", "")
	puts("locus/private/kept/"+home+"/0b.img", "")
	puts("locus/private/kept/"+home+"/.disks/0a.json", "")
	puts("locus/private/kept/"+home+"/.packs/one", "")
	puts("locus/private/kept/"+other+"/.disks/0c.json", "")
	puts("locus/private/kept/lost+found/x", "")
	is("disks are kept", func(m *Measured) { m.KVM, m.Active, m.KeptDisks = true, 2, 4 })

	m.Asleep = filepath.Join(filepath.Dir(m.Proc), "asleep")
	if _, err := m.Measure(); err == nil {
		t.Error("the folder of what sleeps is not there, and nothing sleeps")
	}
	must(t, os.Mkdir(m.Asleep, 0o700))
	is("none slept yet", func(m *Measured) { m.KVM, m.Active, m.KeptDisks = true, 2, 4 })
	puts("asleep/manifests/one/manifest.json", "{}")
	puts("asleep/manifests/two/manifest.json", "{}")
	puts("asleep/machines/10-a/memory", strings.Repeat("x", 1<<20))
	got, err := m.Measure()
	must(t, err)
	if got.Hibernated != 2 || got.HibernatedBytes < 1<<20 || got.HibernatedBytes > 1<<21 {
		t.Errorf("two are asleep: it is %+v", got)
	}
}

// What cannot be known is not taken for nothing.
func TestAMachineThatCannotBeMeasuredIsNot(t *testing.T) {
	for what, change := range map[string]func(m *Machine, puts func(string, string)){
		"no word of its memory": func(m *Machine, _ func(string, string)) { must(t, os.Remove(filepath.Join(m.Proc, "meminfo"))) },
		"half a word":           func(_ *Machine, puts func(string, string)) { puts("proc/meminfo", "MemTotal: 1 kB\n") },
		"no number": func(_ *Machine, puts func(string, string)) {
			puts("proc/meminfo", "MemTotal: lots\nMemAvailable: 1 kB\n")
		},
		"one that runs and has no number": func(_ *Machine, puts func(string, string)) {
			puts("proc/9/comm", "firecracker\n")
			puts("proc/9/statm", "x")
		},
		"a home's disks that are a link": func(m *Machine, _ func(string, string)) {
			must(t, os.Symlink(t.TempDir(), filepath.Join(m.Locus.Folder, "private/kept", home)))
		},
		"no Locus's folder": func(m *Machine, _ func(string, string)) { must(t, os.RemoveAll(m.Locus.Folder)) },
	} {
		m, puts := machine(t)
		change(m, puts)
		if is, err := m.Measure(); err == nil {
			t.Errorf("%s: it is %+v", what, is)
		}
	}
}

func TestAContainerThatDoesNotSeeTheMachineSaysSo(t *testing.T) {
	m, _ := machine(t)
	must(t, os.MkdirAll(filepath.Join(m.Proc, "self/ns"), 0o700))
	at := filepath.Join(m.Proc, "self/ns/pid")
	for to, sees := range map[string]bool{firstNamespace: true, "pid:[4026532999]": false} {
		must(t, os.Symlink(to, at))
		if err := m.Sees(); (err == nil) != sees {
			t.Errorf("in %s: %v", to, err)
		}
		must(t, os.Remove(at))
	}
	if m.Sees() == nil {
		t.Error("nobody knows, and it is taken to see")
	}
}
