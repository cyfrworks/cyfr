// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package place

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/cgroup"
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
	stands(t, m, 1, "/init.scope", 0, 0)
	stands(t, m, 100, given+"/service/keeper", 0, 0)
	stands(t, m, 101, given+"/service/backends", 31000, 0)
	puts("proc/self/cgroup", "0::"+given+"/work/rest/backends/machines/keeper-40009/bound\n") // It is no process's number.
	return m, puts
}

// given is the group that a Locus's container was given on its machine.
const given = "/system.slice/docker-1f.scope"

// stands has a process of the user's be in the group, and have that much memory.
func stands(t *testing.T, m *Machine, pid int, group string, user, bytes int64) {
	t.Helper()
	at, page := filepath.Join(m.Proc, strconv.Itoa(pid)), int64(os.Getpagesize())
	must(t, os.MkdirAll(at, 0o700))
	for name, text := range map[string]string{
		"comm": "firecracker\n", "cgroup": "0::" + group + "\n", "statm": fmt.Sprintf("%d %d 1 1 0 1 0\n", 4*bytes/page, bytes/page),
		"status": fmt.Sprintf("Name:\tfirecracker\nUmask:\t0022\nUid:\t%d\t%d\t%d\t%d\nGid:\t0\t0\t0\t0\n", user, user, user, user),
	} {
		must(t, os.WriteFile(filepath.Join(at, name), []byte(text), 0o600))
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
	stands(t, m, 200, given+"/work/rest/backends/machines/keeper-40001/bound", 40001, 2*gib)
	stands(t, m, 201, given+"/work/rest/backends/machines/keeper-40002/bound", 40002, gib/2)
	stands(t, m, 202, given+"/work/rest/backends/machines/keeper-40002/bound", 40002, gib/2)
	// Each of these calls itself what the process of a virtual machine is called.
	stands(t, m, 204, given+"/work/rest/backends/keeper-30001/bound", 30001, 32*gib)
	stands(t, m, 205, "/user.slice/user-1000.slice", 1000, 32*gib)
	// Somebody else's groups have such names, and no Locus runs there.
	stands(t, m, 206, "/user.slice/mine/service/keeper", 1000, 32*gib)
	stands(t, m, 207, "/user.slice/mine/work/rest/backends/machines/keeper-40001/bound", 1000, 32*gib)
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
			stands(t, m, 9, given+"/work/rest/backends/machines/keeper-40001/bound", 40001, gib)
			puts("proc/9/statm", "x")
		},
		"one that says nothing of its memory": func(m *Machine, _ func(string, string)) {
			stands(t, m, 9, given+"/work/rest/backends/machines/keeper-40001/bound", 40001, gib)
			must(t, errors.Join(os.Remove(filepath.Join(m.Proc, "9/statm")), os.Mkdir(filepath.Join(m.Proc, "9/statm"), 0o700)))
		},
		"a process of which nothing says where it is": func(m *Machine, _ func(string, string)) {
			must(t, os.MkdirAll(filepath.Join(m.Proc, "9/cgroup"), 0o700))
		},
		"a keeper of which nothing says whose it is": func(_ *Machine, puts func(string, string)) { puts("proc/100/status", "Name:\tlocus\n") },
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

// No Locus is seen to run, or one that is not root's: how many virtual machines there are is
// not known, and that is no none. That the machine could run some is.
func TestAMachineWithNoLocusIsNotKnownToRunNone(t *testing.T) {
	for what, change := range map[string]func(m *Machine){
		"none runs":                     func(m *Machine) { must(t, os.RemoveAll(filepath.Join(m.Proc, "100"))) },
		"one is another user's":         func(m *Machine) { stands(t, m, 100, given+"/service/keeper", 1000, 0) },
		"something else is called that": func(m *Machine) { stands(t, m, 100, given+"/service/keeper/x", 0, 0) },
	} {
		m, puts := machine(t)
		puts("kvm", "")
		stands(t, m, 9, given+"/work/rest/backends/machines/keeper-40001/bound", 40001, gib)
		change(m)
		if is, err := m.Measure(); !errors.Is(err, ErrNoLocus) || !is.KVM {
			t.Errorf("%s: it is %+v, %v", what, is, err)
		}
	}
}

// The keeper has each virtual machine be in a group that is counted here, and nothing else
// (contracts/vectors/locus_groups.json): whatever its Locus was given, as a cyfr-hostd that runs
// in a container of its own is told of it too.
func TestAVirtualMachineIsCountedByTheGroupThatItsKeeperPutsItIn(t *testing.T) {
	text, err := os.ReadFile("../../../contracts/vectors/locus_groups.json")
	must(t, err)
	var is struct {
		Keeper           string
		Machines, Others []struct{ Why, Group string }
	}
	must(t, json.Unmarshal(text, &is))
	if len(is.Machines) == 0 || len(is.Others) == 0 {
		t.Fatal("it says of none")
	}
	for _, given := range []string{given, "/docker/1f", "/../docker-1f.scope", "/../../system.slice/docker-1f.scope", ""} {
		for counts, all := range map[int64][]struct{ Why, Group string }{1: is.Machines, 0: is.Others} {
			for _, one := range all {
				m, _ := machine(t)
				must(t, os.RemoveAll(filepath.Join(m.Proc, "100")))
				stands(t, m, 7, given+is.Keeper, 0, 0)
				stands(t, m, 8, given+one.Group, 0, 3*gib)
				if count, bytes, err := m.active(); err != nil || count != counts || bytes != counts*3*gib {
					t.Errorf("%s%s: %d run and have %d bytes, %v: %s", given, one.Group, count, bytes, err, one.Why)
				}
			}
		}
	}
}

// By the kernel of this very machine, where the test may make groups on it: what is in a virtual
// machine's group is one, whoever it runs as and whatever it is called, for as long as it runs. What only bears
// the name is none.
func TestTheKernelSaysWhatIsAVirtualMachine(t *testing.T) {
	at, err := cgroup.Own()
	if err != nil || os.Geteuid() != 0 {
		t.Skip("it takes root, and a group: ", err)
	}
	const root = "/sys/fs/cgroup"
	base := filepath.Join(at, "cyfr-gauge-"+strconv.Itoa(os.Getpid()))
	if err := os.Mkdir(root+base, 0o755); err != nil {
		t.Skip("no group is this test's to make: ", err)
	}
	t.Cleanup(func() {
		// From the innermost out: each takes a moment to be empty.
		var made []string
		must(t, filepath.WalkDir(root+base, func(path string, entry fs.DirEntry, err error) error {
			if err == nil && entry.IsDir() {
				made = append(made, path)
			}
			return err
		}))
		for _, path := range slices.Backward(made) {
			eventually(t, path+" goes", func() bool { return os.Remove(path) == nil })
		}
	})
	own, err := os.Executable()
	must(t, err)
	program := filepath.Join(t.TempDir(), "firecracker")
	must(t, os.Symlink(own, program))
	starts := func(group string) (ends func()) {
		t.Helper()
		must(t, os.MkdirAll(root+base+group, 0o755))
		cmd := exec.Command(program)
		cmd.Env = append(os.Environ(), waits+"=1")
		in, err := cmd.StdinPipe()
		must(t, err)
		must(t, cmd.Start())
		must(t, os.WriteFile(root+base+group+"/cgroup.procs", []byte(strconv.Itoa(cmd.Process.Pid)), 0o644))
		return func() { must(t, errors.Join(in.Close(), cmd.Wait())) }
	}
	m := &Machine{Proc: "/proc"}
	has := func(what string, want int) {
		t.Helper()
		loci, err := m.loci()
		must(t, err)
		machines, runs := loci[base+"/"]
		if runs != (want >= 0) || len(machines) != max(want, 0) {
			t.Errorf("%s: its Locus runs: %v, with %v", what, runs, machines)
		}
		for group, pages := range machines {
			if pages <= 0 {
				t.Errorf("%s: %s has no memory", what, group)
			}
		}
	}
	one := starts("/work/rest/backends/machines/keeper-40001/bound")
	has("before its keeper is seen", -1)
	keeper := starts("/service/keeper")
	has("one", 1)
	alike := starts("/work/rest/backends/keeper-30001/bound")
	has("beside one that has the name alone", 1)
	two := starts("/work/rest/backends/machines/keeper-40002/bound")
	has("two", 2)
	one()
	has("once the first has ended", 1)
	keeper()
	has("once its keeper has", -1)
	two()
	alike()
}

// waits has the test's own program be a process that does nothing until its input ends.
const waits = "CYFR_TEST_WAITS"

func TestMain(m *testing.M) {
	if _, is := os.LookupEnv(waits); !is {
		os.Exit(m.Run())
	}
	_, _ = io.ReadAll(os.Stdin)
}
