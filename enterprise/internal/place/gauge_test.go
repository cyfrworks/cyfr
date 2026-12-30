// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package place

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"

	"golang.org/x/sys/unix"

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
	opens(t, m, 1, "/dev/null")
	return m, puts
}

// opens has the process have these open.
func opens(t *testing.T, m *Machine, pid int, what ...string) {
	t.Helper()
	at := filepath.Join(m.Proc, strconv.Itoa(pid), "fd")
	must(t, os.MkdirAll(at, 0o700))
	for i, one := range what {
		must(t, os.Symlink(one, filepath.Join(at, strconv.Itoa(i))))
	}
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
	opens(t, m, 200, "/dev/null", "/dev/kvm", hasOne, "anon_inode:kvm-vcpu:0")
	opens(t, m, 201, hasOne)
	puts("proc/202/comm", "firecracker-not\n")
	opens(t, m, 202, hasOne)
	// It calls itself so, and has the device open at the most.
	puts("proc/204/comm", "firecracker\n")
	puts("proc/204/statm", fmt.Sprintf("%d %d 1 1 0 1 0\n", 32*gib/page, 32*gib/page))
	opens(t, m, 204, "/dev/kvm", "/tmp/"+hasOne, "anon_inode:[eventfd]")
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
		"one that runs and has no number": func(m *Machine, puts func(string, string)) {
			puts("proc/9/comm", "firecracker\n")
			puts("proc/9/statm", "x")
			puts("proc/9/fd/3", "")
			must(t, errors.Join(os.Remove(filepath.Join(m.Proc, "9/fd/3")), os.Symlink(hasOne, filepath.Join(m.Proc, "9/fd/3"))))
		},
		"one that is not to be looked into": func(_ *Machine, puts func(string, string)) {
			puts("proc/9/comm", "firecracker\n")
			puts("proc/9/fd", "")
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
	// It sees them, and is not let look into any.
	must(t, errors.Join(os.Symlink(firstNamespace, at), os.RemoveAll(filepath.Join(m.Proc, "1/fd"))))
	if err := m.Sees(); err == nil || !strings.Contains(err.Error(), "SYS_PTRACE") {
		t.Errorf("it looks into none: %v", err)
	}
}

// On this very machine: a process that calls itself as those of virtual machines are is none,
// and takes nothing off the room for them. One that has a virtual machine of the kernel's is
// one, where this machine runs any.
func TestWhatOnlyCallsItselfAVirtualMachineIsNone(t *testing.T) {
	m := &Machine{Proc: "/proc"}
	own, err := os.Executable()
	must(t, err)
	program := filepath.Join(t.TempDir(), monitor)
	must(t, os.Symlink(own, program))
	for what, has := range map[string]bool{"it has the name alone": false, "it has one": true} {
		device, err := os.OpenFile("/dev/kvm", os.O_RDWR, 0)
		if has && err != nil {
			t.Logf("this machine runs no virtual machine: %v", err)
			continue
		} else if err == nil {
			_ = device.Close()
		}
		before, used, err := m.active()
		must(t, err)
		cmd := exec.Command(program)
		cmd.Env = append(os.Environ(), actsAs+"="+strconv.FormatBool(has))
		in, err := cmd.StdinPipe()
		must(t, err)
		out, err := cmd.StdoutPipe()
		must(t, errors.Join(err, cmd.Start()))
		if _, err := out.Read(make([]byte, 1)); err != nil {
			t.Fatalf("%s: %v", what, err)
		}
		after, by, err := m.active()
		must(t, err)
		if want := before + map[bool]int64{true: 1}[has]; after != want || !has && by != used {
			t.Errorf("%s: %d run and have %d bytes, after %d and %d", what, after, by, before, used)
		}
		must(t, errors.Join(in.Close(), cmd.Wait()))
	}
}

// actsAs has the test's own program be a process that has a virtual machine, or none, until
// its input ends.
const actsAs = "CYFR_ACTS_AS_MACHINE"

func TestMain(m *testing.M) {
	has, is := os.LookupEnv(actsAs)
	if !is {
		os.Exit(m.Run())
	}
	if has == "true" {
		device, err := os.OpenFile("/dev/kvm", os.O_RDWR, 0)
		if err != nil {
			os.Exit(1)
		}
		const create = 0xae01 // KVM_CREATE_VM
		if _, _, errno := unix.Syscall(unix.SYS_IOCTL, device.Fd(), create, 0); errno != 0 {
			os.Exit(1)
		}
	}
	_, _ = os.Stdout.Write([]byte("."))
	_, _ = io.ReadAll(os.Stdin)
}
