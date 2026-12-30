// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package stage

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/pool"
	"github.com/cyfr/locus/keeper/internal/residue"
	"github.com/cyfr/locus/keeper/internal/scrolls"
)

// A space's processes and files. The stage, in the space's user, network
// and IPC namespace, clones the space's first process into a pid, mount and
// cgroup namespace of its own, once the keeper has placed the stage in its
// group: that group is the cgroup namespace's root. The first process
// builds the space's files under Root, pivots into them, drops every
// capability, installs the space's filter and executes itself again as the
// space's init, which holds nothing: it starts the command, passes it the
// signals the stage passes down, reaps every process left to it, and ends
// with the command, which ends every process of the space.

// Root is where a space's first process builds its files, in its own mount
// namespace. The container's AppArmor profile (cyfr-locus) allows a mount
// there and nowhere else, and the image makes the directory.
const Root = "/var/lib/locus/space"

// The arguments after `stage` that start a space's first process, the same
// for the keeper's start-time proof, the space's init, and the stage's
// waiter.
const (
	FirstArg      = "first"
	FirstProbeArg = "first-probe"
	InitArg       = "init"
	WaitArg       = "wait"
)

// waitExitFD is the waiter's end of the init's exit pipe.
const waitExitFD = 3

// Descriptors of a space's first process and its init besides the
// command's stdio: the spec, in a memory file read from its start; the
// status pipe, which closes when the command has executed; the control
// channel, the relay and a pty spawn's terminal socket at the stage's own
// numbers; and the pipe on which the init says how the command ended.
const (
	spaceSpecFD   = 3
	spaceStatusFD = 4
	spaceExitFD   = 8
)

// passedSignals are the signals the keeper may send a spawn: the stage's
// waiter and the init pass each down to the command alone, so a program
// that ends its own children first, as a driver ends its harness before it
// ends, is not overtaken. A SIGKILL ends the waiter, and the space
// with it.
var passedSignals = []os.Signal{unix.SIGTERM, unix.SIGINT, unix.SIGHUP, unix.SIGQUIT, unix.SIGUSR1, unix.SIGUSR2}

// devices are the nodes bound from the container's /dev into a space's.
var devices = []string{"null", "zero", "full", "random", "urandom", "tty"}

// tunDevice is the node a person's machine's space, a routed one, is given
// beside machineDevice, which its VMM attaches to its tap through: at its
// own path, by a recursive bind, which the profile allows into the space
// (apps/codex/internal/apparmor) where it refuses a plain one.
const tunDevice = "net/tun"

// machineDevice is the node a machine's space is given beside devices,
// for its VMM alone (Spec.Machine).
const machineDevice = "kvm"

// enter is the stage's last part: it clones the space's first process,
// which runs the command, drops every capability of its own, installs the
// space's filter and executes itself as the space's waiter (Wait). It
// returns only when a step fails. home is the spec's home, bound into the space, or "" for
// the keeper's start-time proof, which executes nothing. status is the
// stage's status pipe: the first process and the init write a reason there
// and the init closes it once the command has executed.
func enter(spec []byte, home string, control, relay, terminal bool, uid, gid int, status *os.File) error {
	memfd, err := unix.MemfdCreate("space-spec", unix.MFD_CLOEXEC)
	if err != nil {
		return fmt.Errorf("the spec's memory file: %w", err)
	}
	specFile := os.NewFile(uintptr(memfd), "space-spec")
	defer specFile.Close()
	if _, err := specFile.Write(spec); err != nil {
		return fmt.Errorf("the spec's memory file: %w", err)
	}
	exitR, exitW, err := os.Pipe()
	if err != nil {
		return err
	}
	defer exitR.Close()
	self, err := os.Readlink("/proc/self/exe")
	if err != nil {
		return fmt.Errorf("the stage's binary: %w", err)
	}
	files := []uintptr{0, 1, 2, specFile.Fd(), status.Fd(), ^uintptr(0), ^uintptr(0), ^uintptr(0), exitW.Fd()}
	if control {
		files[ControlFD] = ControlFD
	}
	if relay {
		files[RelayFD] = RelayFD
	}
	if terminal {
		files[TerminalFD] = TerminalFD
	}
	arg := FirstArg
	if home == "" {
		arg = FirstProbeArg
	}
	pid, err := syscall.ForkExec("/proc/self/exe", []string{"cyfr-locus", "stage", arg}, &syscall.ProcAttr{
		Dir:   "/",
		Env:   []string{},
		Files: files,
		Sys: &syscall.SysProcAttr{
			Pdeathsig:  syscall.SIGKILL,
			Cloneflags: unix.CLONE_NEWPID | unix.CLONE_NEWNS | unix.CLONE_NEWCGROUP,
		},
	})
	_ = exitW.Close()
	if err != nil {
		return fmt.Errorf("cloning the space's first process: %w", err)
	}
	// From here only the space holds the command's stdio and channels.
	if err := leaveToSpace(control, relay, terminal); err != nil {
		_ = unix.Kill(pid, unix.SIGKILL)
		return err
	}
	if err := dropCapabilities(); err != nil {
		_ = unix.Kill(pid, unix.SIGKILL)
		return fmt.Errorf("capabilities: %w", err)
	}
	if err := checkCredentials(uid, gid); err != nil {
		_ = unix.Kill(pid, unix.SIGKILL)
		return fmt.Errorf("credentials: %w", err)
	}
	if err := installSpaceFilter(); err != nil {
		_ = unix.Kill(pid, unix.SIGKILL)
		return fmt.Errorf("seccomp: %w", err)
	}
	// Capabilities belong to a thread, and only this one has dropped its
	// own: the stage executes itself again as the space's waiter, which
	// takes this thread's credentials and filter alone. The status pipe,
	// close-on-exec here, is the first process's and the init's from here.
	if err := unix.Dup3(int(exitR.Fd()), waitExitFD, 0); err != nil {
		_ = unix.Kill(pid, unix.SIGKILL)
		return fmt.Errorf("the exit pipe: %w", err)
	}
	err = syscall.Exec(self, []string{"cyfr-locus", "stage", WaitArg, strconv.Itoa(pid)}, []string{})
	_ = unix.Kill(pid, unix.SIGKILL)
	return fmt.Errorf("executing the space's waiter %s: %w", self, err)
}

// Wait runs `cyfr-locus stage wait <pid>`: the stage once it holds nothing,
// outside the space's processes, the parent of the space's first process
// <pid>. It passes the keeper's signals down to it, waits for it, and ends
// as the command ended, as the init says on the exit pipe at waitExitFD.
func Wait() int {
	if len(os.Args) != 4 {
		return ExitFailed
	}
	pid, err := strconv.Atoi(os.Args[3])
	if err != nil || pid <= 0 {
		return ExitFailed
	}
	// The init is the waiter's child and unreaped, so its pid names it
	// alone here; its descriptor names it alone after the reap too, when
	// the pid may be another space's.
	pidfd, err := unix.PidfdOpen(pid, 0)
	if err != nil {
		return ExitFailed
	}
	passSignals(pidfd)
	var ws unix.WaitStatus
	for {
		_, err := unix.Wait4(pid, &ws, 0, nil)
		if errors.Is(err, unix.EINTR) {
			continue
		}
		if err != nil {
			return ExitFailed
		}
		break
	}
	word, _ := io.ReadAll(io.LimitReader(os.NewFile(waitExitFD, "exit"), 64))
	return endAs(string(word), ws)
}

// passSignals passes every signal the waiter is sent to the process pidfd
// is a descriptor of, which a reaped process's pid, given to another,
// cannot redirect.
func passSignals(pidfd int) {
	signals := make(chan os.Signal, 8)
	signal.Notify(signals, passedSignals...)
	go func() {
		for s := range signals {
			_ = unix.PidfdSendSignal(pidfd, s.(syscall.Signal), nil, 0)
		}
	}()
}

// leaveToSpace gives the stage's own stdio up for /dev/null and closes its
// control channel, relay and terminal socket, which the space's first
// process now holds.
func leaveToSpace(control, relay, terminal bool) error {
	null, err := unix.Open(os.DevNull, unix.O_RDWR|unix.O_CLOEXEC, 0)
	if err != nil {
		return fmt.Errorf("%s: %w", os.DevNull, err)
	}
	defer unix.Close(null)
	for fd := 0; fd <= 2; fd++ {
		if err := unix.Dup3(null, fd, 0); err != nil {
			return fmt.Errorf("stdio: %w", err)
		}
	}
	if control {
		_ = unix.Close(ControlFD)
	}
	if relay {
		_ = unix.Close(RelayFD)
	}
	if terminal {
		_ = unix.Close(TerminalFD)
	}
	return nil
}

// endAs ends the stage as the command ended, so the keeper reaps the stage
// with the command's status: the init's word when it said one, otherwise
// the first process's own end. It returns only an exit code.
func endAs(word string, first unix.WaitStatus) int {
	var kind string
	var n int
	if _, err := fmt.Sscanf(word, "%s %d", &kind, &n); err == nil {
		switch kind {
		case "exit":
			return n
		case "signal":
			raise(unix.Signal(n))
			return 128 + n
		}
	}
	if first.Signaled() {
		raise(first.Signal())
		return 128 + int(first.Signal())
	}
	return first.ExitStatus()
}

// kernelSigaction is the kernel's struct sigaction on the 64-bit
// architectures the space's filter describes (amd64, arm64 and s390x).
type kernelSigaction struct {
	handler  uintptr
	flags    uint64
	restorer uintptr
	mask     uint64
}

// raise ends this process by sig, as the command was ended: the signal's
// disposition is set to the kernel's default, which the Go runtime's own
// handler would not give a crash signal, it is unblocked, and the core
// limit is NoCoreDump, so neither a core file nor a piped core_pattern's
// collector is given the stage's memory.
func raise(sig unix.Signal) {
	_ = ForbidCoreDumps()
	var act kernelSigaction
	_, _, _ = unix.RawSyscall6(unix.SYS_RT_SIGACTION, uintptr(sig), uintptr(unsafe.Pointer(&act)), 0, 8, 0, 0)
	var set unix.Sigset_t
	set.Val[0] = 1 << (uint(sig) - 1)
	_ = unix.PthreadSigmask(unix.SIG_UNBLOCK, &set, nil)
	_ = unix.Kill(os.Getpid(), sig)
}

// First runs `cyfr-locus stage first` and `cyfr-locus stage first-probe`:
// the space's first process, pid 1 of its pid namespace, holding the
// stage's capabilities inside the space's user namespace alone. It leaves
// the keeper's process group, builds the space's files and pivots into
// them, drops every capability set, installs the space's filter, and
// executes itself again as the init. The probe stops before that, with 0.
func First(probe bool) int {
	runtime.LockOSThread()
	status := os.NewFile(spaceStatusFD, "status")
	fail := func(format string, args ...any) int {
		fmt.Fprintf(status, format, args...)
		return ExitFailed
	}
	var spec Spec
	if !probe {
		var err error
		if spec, err = readSpaceSpec(); err != nil {
			return fail("%v", err)
		}
	}
	if _, err := unix.Setsid(); err != nil {
		return fail("the space's session: %v", err)
	}
	// The init is this binary at its own path, which the space sees, so
	// the space's process list names it.
	self, err := os.Readlink("/proc/self/exe")
	if err != nil {
		return fail("the stage's binary: %v", err)
	}
	if err := buildFiles(spec); err != nil {
		return fail("the space's files: %v", err)
	}
	if spec.Terminal {
		if err := openTerminal(); err != nil {
			return fail("the space's terminal: %v", err)
		}
	}
	if err := dropCapabilities(); err != nil {
		return fail("capabilities: %v", err)
	}
	if err := installSpaceFilter(); err != nil {
		return fail("seccomp: %v", err)
	}
	if probe {
		return 0
	}
	err = syscall.Exec(self, []string{"cyfr-locus", "stage", InitArg}, []string{})
	return fail("executing the space's init %s: %v", self, err)
}

// readSpaceSpec reads the spec the stage wrote to the space's memory file,
// from its start, on the descriptor itself: no *os.File owns it, whose
// collection would close it before the init reads it again.
func readSpaceSpec() (Spec, error) {
	data := make([]byte, 0, 4096)
	buf := make([]byte, 64<<10)
	for {
		n, err := unix.Pread(spaceSpecFD, buf, int64(len(data)))
		if errors.Is(err, unix.EINTR) {
			continue
		}
		if err != nil {
			return Spec{}, fmt.Errorf("spec: %w", err)
		}
		if n == 0 {
			break
		}
		data = append(data, buf[:n]...)
		if len(data) > 4*MaxSpecBytes {
			return Spec{}, errors.New("spec: too long")
		}
	}
	spec, err := decodeSpec(data)
	if err != nil {
		return Spec{}, err
	}
	return spec, nil
}

// mount mounts as unix.Mount does, naming what failed.
func mount(source, target, fstype string, flags uintptr, data string) error {
	if err := unix.Mount(source, target, fstype, flags, data); err != nil {
		return fmt.Errorf("mount %s on %s (%s): %w", source, target, fstype, err)
	}
	return nil
}

// setAttr sets mount attributes on the mount at path, and with recursive on
// every mount below it.
func setAttr(path string, set uint64, recursive bool) error {
	flags := 0
	if recursive {
		flags = unix.AT_RECURSIVE
	}
	if err := unix.MountSetattr(unix.AT_FDCWD, path, uint(flags), &unix.MountAttr{Attr_set: set}); err != nil {
		return fmt.Errorf("mount_setattr %s: %w", path, err)
	}
	return nil
}

// bind binds source and every mount below it at the same path under Root,
// read-only unless writable, and never with setuid.
func bind(source string, writable bool) error {
	return bindAt(source, filepath.Join(Root, source), writable)
}

// bindOne is bind of the one folder that at names (FolderAt), with nothing
// mounted in it: what was bound is looked at, not what stands at the path, so
// nothing mounted there, or over a file of it, since the keeper looked is in the
// space. The bind brings what is mounted below its source with it, as the
// profile allows no other onto the space, and takes nothing up after.
func bindOne(source, at string, writable bool) error {
	if err := bind(source, writable); err != nil {
		return err
	}
	var st unix.Stat_t
	if err := unix.Stat(filepath.Join(Root, source), &st); err != nil {
		return err
	}
	if is := FolderAt(uint64(st.Dev), st.Ino); is != at {
		return fmt.Errorf("%s is another folder than the keeper gave the space: %s, not %s", source, is, at)
	}
	mounts, _, err := residue.ReadRoots()
	if err != nil {
		return err
	}
	for _, m := range mounts {
		if strings.HasPrefix(m.Point, filepath.Join(Root, source)+"/") {
			return fmt.Errorf("something is mounted in %s, at %s", source, strings.TrimPrefix(m.Point, Root))
		}
	}
	return nil
}

// bindAt binds source and every mount below it at target, read-only unless
// writable, and never with setuid: a recursive bind, as the profile allows
// one onto the space (apps/codex/internal/apparmor/cyfr-locus), made read
// only by mount_setattr.
func bindAt(source, target string, writable bool) error {
	var set uint64
	if !writable {
		set = unix.MOUNT_ATTR_RDONLY
	}
	return bindWith(source, target, set)
}

// bindWith is bindAt with the attributes set, beside nosuid.
func bindWith(source, target string, set uint64) error {
	if err := os.MkdirAll(target, 0o755); err != nil {
		return err
	}
	if err := mount(source, target, "", unix.MS_BIND|unix.MS_REC, ""); err != nil {
		return err
	}
	return setAttr(target, set|unix.MOUNT_ATTR_NOSUID, true)
}

// buildFiles builds the space's files under Root and pivots into them: the
// container's root, its directories bound read-only but for those it never
// gives a space; a fresh /proc of the space's processes; a read-only sysfs
// and, read-only, the cgroup tree whose root is the space's own group; its
// own /dev with the container's few device nodes, its own terminals and
// /dev/shm; its own /tmp, /var/tmp and /run, the first two, and the sysfs,
// those of its person's network where it shares them; its home, writable, where
// it sees it (Spec.SeenHome), the only home it sees, and a kept home's work folder, writable, at
// home.WorkPath, but for one that is Apart: nothing else of the kept homes' root, so no other home,
// no other disk and no record; given packs, its person's pack generation
// read only at scrolls.Path in its own /run; and a machine's space also its
// device, read only at its path, /dev/kvm and the folders of its own
// checkpoints (Spec.Save, Spec.Resume). The root itself is read-only once
// pivoted. The kept homes' root is a folder of the
// container's wherever its operator put it: where the container's
// directories would bind it (outside keptOut), an empty read-only tmpfs
// covers it before the home and /work are bound, so whatever its location
// the space holds of it only the path to its own home.
func buildFiles(spec Spec) error {
	own, work, packs, machine := spec.Home, spec.Work, spec.Packs, spec.Machine
	if spec.Apart {
		work = ""
	}
	covered := spec.KeptRoot != "" && !Covered(spec.KeptRoot)
	sys := -1
	steps := []func() error{
		func() error { return mount("", "/", "", unix.MS_REC|unix.MS_PRIVATE, "") },
		func() (err error) {
			if spec.Shared != "" {
				if sys, err = unix.Open(sysMount, unix.O_PATH|unix.O_CLOEXEC, 0); err != nil {
					return fmt.Errorf("the network's /sys: %w", err)
				}
			}
			return mount("space", Root, "tmpfs", unix.MS_NOSUID|unix.MS_NODEV, "mode=0755,size=4m")
		},
		bindContainerRoot,
		func() error {
			if !covered {
				return nil
			}
			return mount("space-kept", filepath.Join(Root, spec.KeptRoot), "tmpfs",
				unix.MS_NOSUID|unix.MS_NODEV|unix.MS_NOEXEC, "mode=0755,size=64k")
		},
		func() error {
			for _, dir := range []string{"proc", "sys", "dev", "tmp", "run", "var/tmp", ".old"} {
				if err := os.MkdirAll(filepath.Join(Root, dir), 0o755); err != nil {
					return err
				}
			}
			return nil
		},
		func() error { return spaceProc(machine != "") },
		func() error {
			if spec.FirstPID == 0 {
				return nil
			}
			return os.WriteFile(Root+"/proc/sys/kernel/ns_last_pid", []byte(strconv.Itoa(spec.FirstPID)), 0)
		},
		func() error {
			if sys >= 0 {
				if err := bindAt("/proc/self/fd/"+strconv.Itoa(sys), Root+"/sys", false); err != nil {
					return err
				}
				_ = unix.Close(sys)
			} else if err := mount("sysfs", Root+"/sys", "sysfs", unix.MS_NOSUID|unix.MS_NODEV|unix.MS_NOEXEC|unix.MS_RDONLY, ""); err != nil {
				return err
			}
			if err := mount("cgroup2", Root+"/sys/fs/cgroup", "cgroup2", unix.MS_NOSUID|unix.MS_NODEV|unix.MS_NOEXEC, ""); err != nil {
				return err
			}
			return setAttr(Root+"/sys/fs/cgroup", unix.MOUNT_ATTR_RDONLY, false)
		},
		func() error {
			for _, t := range []struct{ dir, opts string }{
				{"tmp", scratchOpts(spec.Memory)}, {"var/tmp", scratchOpts(spec.Memory)}, {"run", "mode=0755,size=16m"}, {"dev", "mode=0755,size=64k"},
			} {
				if from, ok := home.SharedAt(spec.Shared, t.dir); ok {
					if err := bindWith(from, filepath.Join(Root, t.dir), unix.MOUNT_ATTR_NODEV); err != nil {
						return err
					}
					continue
				}
				flags := uintptr(unix.MS_NOSUID | unix.MS_NODEV)
				if t.dir == "dev" {
					flags = unix.MS_NOSUID
				}
				if err := mount("space-"+strings.ReplaceAll(t.dir, "/", "-"), filepath.Join(Root, t.dir), "tmpfs", flags, t.opts); err != nil {
					return err
				}
			}
			return nil
		},
		func() error {
			return buildDev(machine != "", machine != "" && spec.Reach == pool.ReachRouted, spec.Memory)
		},
		func() error {
			if own == "" {
				return nil
			}
			return bindAt(own, filepath.Join(Root, spec.SeenHome()), true)
		},
		func() error {
			if work == "" {
				return nil
			}
			return bindAt(work, filepath.Join(Root, home.WorkPath), true)
		},
		func() error {
			if packs == "" {
				return nil
			}
			return bindAt(packs, filepath.Join(Root, scrolls.Path), false)
		},
		func() error {
			if machine == "" {
				return nil
			}
			return bindFile(machine, false)
		},
		func() error {
			if spec.Disk == "" {
				return nil
			}
			return bindFile(spec.Disk, true)
		},
		func() error {
			if spec.Save == "" {
				return nil
			}
			return bindOne(spec.Save, spec.SaveAt, true)
		},
		func() error {
			if spec.Resume == "" {
				return nil
			}
			return bindOne(spec.Resume, spec.ResumeAt, false)
		},
		func() error {
			if !covered {
				return nil
			}
			return setAttr(filepath.Join(Root, spec.KeptRoot), unix.MOUNT_ATTR_RDONLY, false)
		},
		func() error {
			if err := unix.PivotRoot(Root, Root+"/.old"); err != nil {
				return fmt.Errorf("pivot_root: %w", err)
			}
			if err := os.Chdir("/"); err != nil {
				return err
			}
			if err := unix.Unmount("/.old", unix.MNT_DETACH); err != nil {
				return fmt.Errorf("unmounting the container's root: %w", err)
			}
			if err := os.Remove("/.old"); err != nil {
				return err
			}
			return setAttr("/", unix.MOUNT_ATTR_RDONLY, false)
		},
	}
	for _, step := range steps {
		if err := step(); err != nil {
			return err
		}
	}
	return nil
}

// spaceProc mounts the space's own proc at Root/proc and, in a person's
// machine's space, turns IPv6 off there (NoIPv6) and IPv4's reassembly
// (noReassembly) before the space's command, the VMM, starts.
func spaceProc(machine bool) error {
	if err := mount("proc", Root+"/proc", "proc", unix.MS_NOSUID|unix.MS_NODEV|unix.MS_NOEXEC, ""); err != nil {
		return err
	}
	if !machine {
		return nil
	}
	if err := NoIPv6(Root + "/proc"); err != nil {
		return err
	}
	return noReassembly(Root + "/proc")
}

// noReassembly gives a person's machine's namespace no memory to
// reassemble IPv4 fragments in, so each is dropped: a guest's datagram to
// an address of that namespace's own, its name sockets' or a group's, is
// delivered there, and an unfinished one would be held for 30 seconds.
// Only a whole IPv4 packet leaves through the guard's end too (package
// guard's ingress). The low mark goes first, as the kernel holds the high
// one above it. Each value is read back.
func noReassembly(proc string) error {
	for _, mark := range []string{"ipfrag_low_thresh", "ipfrag_high_thresh"} {
		path := proc + "/sys/net/ipv4/" + mark
		if err := os.WriteFile(path, []byte("0\n"), 0); err != nil {
			return fmt.Errorf("turning IPv4 reassembly off in the machine's namespace: %w", err)
		}
		if v, err := os.ReadFile(path); err != nil || strings.TrimSpace(string(v)) != "0" {
			return fmt.Errorf("%s reads %q, not 0 (%v)", path, strings.TrimSpace(string(v)), err)
		}
	}
	return nil
}

// NoIPv6 turns IPv6 off on every link of the calling process's network
// namespace and on every link it gets later, through proc, a proc mounted
// for it: a person's machine's namespace holds the route's bridge, which
// a guest's router advertisements would give addresses, routes and
// neighbours, and needs no IPv6 at all. The guard has moved the route's
// two ends in and made the bridge before the space is built, so "all"
// reaches them. Netlink sets no disable_ipv6, and the Locus profile
// refuses writes under /proc/sys by that path, so the stage writes through
// the space's own proc before it pivots, while it still holds its
// capabilities in its own user namespace; nothing of the space can after.
// Each value is read back.
func NoIPv6(proc string) error {
	for _, conf := range []string{"all", "default"} {
		path := proc + "/sys/net/ipv6/conf/" + conf + "/disable_ipv6"
		if err := os.WriteFile(path, []byte("1\n"), 0); err != nil {
			return fmt.Errorf("turning IPv6 off in the machine's namespace: %w", err)
		}
		if v, err := os.ReadFile(path); err != nil || strings.TrimSpace(string(v)) != "1" {
			return fmt.Errorf("%s reads %q, not 1 (%v)", path, strings.TrimSpace(string(v)), err)
		}
	}
	return nil
}

// bindContainerRoot gives the space the container's root: each directory
// but those in keptOut bound read-only at its path, each symbolic link
// made again. Its other entries are left out.
func bindContainerRoot() error {
	entries, err := os.ReadDir("/")
	if err != nil {
		return err
	}
	for _, e := range entries {
		name := e.Name()
		if keptOut[name] {
			continue
		}
		if e.Type()&os.ModeSymlink != 0 {
			to, err := os.Readlink("/" + name)
			if err == nil {
				err = os.Symlink(to, filepath.Join(Root, name))
			}
			if err != nil {
				return err
			}
			continue
		}
		if !e.IsDir() {
			continue
		}
		if err := bind("/"+name, false); err != nil {
			return err
		}
	}
	return nil
}

// bindFile binds the file source at the same path under Root, read only
// unless writable, without setuid or devices.
func bindFile(source string, writable bool) error {
	target := filepath.Join(Root, source)
	if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
		return err
	}
	f, err := os.OpenFile(target, os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	_ = f.Close()
	if err := mount(source, target, "", unix.MS_BIND|unix.MS_REC, ""); err != nil {
		return err
	}
	set := uint64(unix.MOUNT_ATTR_NOSUID | unix.MOUNT_ATTR_NODEV)
	if !writable {
		set |= unix.MOUNT_ATTR_RDONLY
	}
	return setAttr(target, set, false)
}

// scratchOpts are the options of a tmpfs of the space's own, on a machine of
// memory bytes (Spec.Memory).
func scratchOpts(memory uint64) string {
	opts := "mode=1777"
	if memory > 0 {
		opts += ",size=" + strconv.FormatUint(memory/2, 10)
	}
	return opts
}

// buildDev fills the space's /dev: the container's null, zero, full,
// random, urandom and tty nodes, a machine's kvm and a person's machine's
// net/tun, a terminal instance of its own with its ptmx, its own /dev/shm,
// and the usual links into /proc.
func buildDev(machine, tun bool, memory uint64) error {
	nodes := devices
	if machine {
		nodes = append(append([]string{}, devices...), machineDevice)
	}
	for _, node := range nodes {
		target := Root + "/dev/" + node
		f, err := os.OpenFile(target, os.O_CREATE|os.O_WRONLY, 0o666)
		if err != nil {
			return err
		}
		_ = f.Close()
		if err := mount("/dev/"+node, target, "", unix.MS_BIND, ""); err != nil {
			return err
		}
	}
	if tun {
		target := Root + "/dev/" + tunDevice
		if err := os.Mkdir(filepath.Dir(target), 0o755); err != nil {
			return err
		}
		f, err := os.OpenFile(target, os.O_CREATE|os.O_WRONLY, 0o666)
		if err != nil {
			return err
		}
		_ = f.Close()
		if err := mount("/dev/"+tunDevice, target, "", unix.MS_BIND|unix.MS_REC, ""); err != nil {
			return err
		}
	}
	for _, dir := range []string{"pts", "shm"} {
		if err := os.Mkdir(Root+"/dev/"+dir, 0o755); err != nil {
			return err
		}
	}
	if err := mount("devpts", Root+"/dev/pts", "devpts", unix.MS_NOSUID|unix.MS_NOEXEC, "newinstance,ptmxmode=0666,mode=0620"); err != nil {
		return err
	}
	if err := mount("space-shm", Root+"/dev/shm", "tmpfs", unix.MS_NOSUID|unix.MS_NODEV, scratchOpts(memory)); err != nil {
		return err
	}
	for name, to := range map[string]string{"ptmx": "pts/ptmx", "fd": "/proc/self/fd", "stdin": "/proc/self/fd/0",
		"stdout": "/proc/self/fd/1", "stderr": "/proc/self/fd/2"} {
		if err := os.Symlink(to, Root+"/dev/"+name); err != nil {
			return err
		}
	}
	return nil
}

// openTerminal opens a terminal of the space's own, in its devpts: its
// slave becomes this process's stdin, stdout and stderr, which the init
// gives the command, and its master is handed up over TerminalFD to the
// keeper, which sets its size and gives it to the relay.
func openTerminal() error {
	master, err := unix.Open("/dev/ptmx", unix.O_RDWR|unix.O_NOCTTY|unix.O_CLOEXEC, 0)
	if err != nil {
		return fmt.Errorf("ptmx: %w", err)
	}
	defer unix.Close(master)
	unlock := 0
	if _, _, errno := unix.Syscall(unix.SYS_IOCTL, uintptr(master), unix.TIOCSPTLCK, uintptr(unsafe.Pointer(&unlock))); errno != 0 {
		return fmt.Errorf("unlocking it: %w", errno)
	}
	n, err := unix.IoctlGetUint32(master, unix.TIOCGPTN)
	if err != nil {
		return fmt.Errorf("its number: %w", err)
	}
	slave, err := unix.Open("/dev/pts/"+strconv.FormatUint(uint64(n), 10), unix.O_RDWR|unix.O_NOCTTY|unix.O_CLOEXEC, 0)
	if err != nil {
		return fmt.Errorf("its slave: %w", err)
	}
	defer unix.Close(slave)
	for fd := 0; fd <= 2; fd++ {
		if err := unix.Dup3(slave, fd, 0); err != nil {
			return fmt.Errorf("stdio: %w", err)
		}
	}
	if err := unix.Sendmsg(TerminalFD, []byte{'t'}, unix.UnixRights(master), nil, 0); err != nil {
		return fmt.Errorf("handing its master up: %w", err)
	}
	return unix.Close(TerminalFD)
}

// Init runs `cyfr-locus stage init`: the space's pid 1 once it holds
// nothing. It sets the umask and a spawn's limits, starts the command in a
// session of its own, which takes its terminal as its controlling one when
// it has one, with its control channel on fd 3 and a relay space's relay on
// fd 4, and closes the status pipe once the command has executed. It then
// passes the signals it is sent to the command, reaps every
// process left to it, and when the command ends says how on its exit pipe
// and ends, which ends every process of the space: at once, or, when the
// command ended after a signal that asks an end, once the processes it
// left have ended in their turn (endTheRest).
func Init() int {
	status := os.NewFile(spaceStatusFD, "status")
	fail := func(format string, args ...any) int {
		fmt.Fprintf(status, format, args...)
		return ExitFailed
	}
	// Every descriptor of the init's own is close-on-exec: the command is
	// given its stdio and, at 3 and 4, its control channel and relay alone.
	for _, fd := range []int{spaceStatusFD, spaceExitFD, ControlFD, RelayFD, TerminalFD} {
		if _, err := unix.FcntlInt(uintptr(fd), unix.F_SETFD, unix.FD_CLOEXEC); err != nil && !errors.Is(err, unix.EBADF) {
			return fail("descriptors: %v", err)
		}
	}
	spec, err := readSpaceSpec()
	if err != nil {
		return fail("%v", err)
	}
	_ = unix.Close(spaceSpecFD)
	signals := make(chan os.Signal, 8)
	signal.Notify(signals, passedSignals...)

	syscall.Umask(0o077)
	// A role keeps the keeper's own limits, as its process had them before
	// it had a space: its core limit is the keeper's NoCoreDump.
	if spec.Role == "" {
		if err := setLimits(spec.Limits); err != nil {
			return fail("rlimits: %v", err)
		}
	}
	path, err := spec.LookPath(spec.Argv[0])
	if err != nil {
		return fail("exec: %v", err)
	}
	files := []uintptr{0, 1, 2}
	if spec.Control {
		files = append(files, ControlFD)
	}
	if spec.Reach == pool.ReachRelay {
		if err := checkSocket(RelayFD); err != nil {
			return fail("relay: %v", err)
		}
		if !spec.Control {
			files = append(files, ^uintptr(0))
		}
		files = append(files, RelayFD)
	}
	_, terminal := unix.IoctlGetTermios(0, unix.TCGETS)
	command, err := syscall.ForkExec(path, spec.Argv, &syscall.ProcAttr{
		Dir:   spec.SeenHome(),
		Env:   spec.Environ(),
		Files: files,
		Sys:   &syscall.SysProcAttr{Setsid: true, Setctty: terminal == nil, Ctty: 0},
	})
	if err != nil {
		return fail("exec %s: %v", path, err)
	}
	_ = status.Close()
	for _, fd := range []int{ControlFD, RelayFD} {
		_ = unix.Close(fd)
	}
	// The first signal that ends the command begins the end by levels
	// (Ender): the command's children of that moment are held before it is
	// passed on, and asked once the command has ended. A scan the command's
	// reaping overtook holds nothing, as the keeper's does.
	var ending, reaped atomic.Bool
	children := make(chan []Held, 1)
	e := spaceEnder()
	go func() {
		for s := range signals {
			if s != unix.SIGUSR1 && s != unix.SIGUSR2 && !ending.Swap(true) {
				held, _, _ := e.Children([]int{command}, noDeadline)
				if reaped.Load() {
					e.Release(held)
					held = nil
				}
				children <- held
			}
			_ = unix.Kill(command, s.(syscall.Signal))
		}
	}()
	exit := os.NewFile(spaceExitFD, "exit")
	var ws unix.WaitStatus
	for {
		got, err := unix.Wait4(-1, &ws, 0, nil)
		if errors.Is(err, unix.EINTR) {
			continue
		}
		if err != nil {
			return ExitFailed
		}
		if got == command {
			reaped.Store(true)
			break
		}
	}
	// A command ended for a signal it was passed, as a close ends it,
	// leaves the processes it left to end in their turn, by the levels a
	// kept session ends by (Ender.InTurn), and then the rest of the space,
	// each process asked once, within the keeper's own bound on the group.
	// A command that ended of its own accord ends the space at once.
	if ending.Load() {
		e.InTurn(<-children, noDeadline)
		endTheRest()
	}
	if ws.Signaled() {
		fmt.Fprintf(exit, "signal %d", int(ws.Signal()))
		return 128 + int(ws.Signal())
	}
	fmt.Fprintf(exit, "exit %s", strconv.Itoa(ws.ExitStatus()))
	return ws.ExitStatus()
}

// endTheRest asks every process left in the space to end, once each: the
// init is its pid namespace's first process, so its /proc lists every one.
// A process is asked once with SIGTERM and given the rest of the keeper's
// bound to end in its own turn, never asked again, since a second ask can
// cut short the orderly end the first began (a program writing what it
// keeps). Every endAgain it asks each process it has not yet asked, one
// started or reparented since included, and it reaps what ends, until none
// is left or the keeper's own bound on the group ends them all.
func endTheRest() {
	asked := map[string]bool{}
	for {
		askTheUnasked(asked)
		deadline := time.Now().Add(endAgain)
		for time.Now().Before(deadline) {
			pid, err := unix.Wait4(-1, nil, unix.WNOHANG, nil)
			switch {
			case errors.Is(err, unix.EINTR):
			case err != nil:
				return
			case pid == 0:
				time.Sleep(10 * time.Millisecond) // sleep-ok: polls the reaping of what the signal ended
			}
		}
	}
}

// noDeadline is the init's bound on an end by levels: none of its own, the
// keeper's bound on the group being the one that ends it.
var noDeadline = time.Now().Add(100 * 365 * 24 * time.Hour)

// spaceHeld is how many pidfds an end in a space holds at once.
const spaceHeld = 64

// spaceEnder is the end by levels as the init runs it: the space's /proc
// lists its processes, the init holds at most spaceHeld pidfds at once.
func spaceEnder() Ender {
	held := 0
	return Ender{
		Procs: func() ([]int, error) {
			entries, err := os.ReadDir("/proc")
			var pids []int
			for _, e := range entries {
				if pid, err := strconv.Atoi(e.Name()); err == nil && pid != 1 {
					pids = append(pids, pid)
				}
			}
			return pids, err
		},
		Reserve: func() bool {
			if held >= spaceHeld {
				return false
			}
			held++
			return true
		},
		Unreserve:    func(n int) { held -= n },
		Poll:         unix.Poll,
		Probe:        func(fd int) error { return unix.PidfdSendSignal(fd, 0, nil, 0) },
		PollInterval: 20 * time.Millisecond,
	}
}

// endAgain is how often endTheRest asks the processes it has not asked.
const endAgain = 200 * time.Millisecond

// askTheUnasked sends SIGTERM to each process of the space it has not
// asked, which it knows by its pid and start time, through a pidfd: a pid
// given to another process is that process's to be asked, once.
func askTheUnasked(asked map[string]bool) {
	entries, _ := os.ReadDir("/proc")
	for _, e := range entries {
		pid, err := strconv.Atoi(e.Name())
		if err != nil || pid == 1 {
			continue
		}
		fd, err := unix.PidfdOpen(pid, 0)
		if err != nil {
			continue
		}
		if start := startTime(pid); start != "" && !asked[e.Name()+" "+start] {
			asked[e.Name()+" "+start] = true
			_ = unix.PidfdSendSignal(fd, unix.SIGTERM, nil, 0)
		}
		_ = unix.Close(fd)
	}
}

// startTime is the start time /proc gives the process pid, "" when it has
// none to read.
func startTime(pid int) string {
	stat, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/stat")
	if err != nil {
		return ""
	}
	// The fields after the command's name, which ends at the last
	// parenthesis, begin with the third; the start time is the 22nd.
	fields := strings.Fields(string(stat[bytes.LastIndexByte(stat, ')')+1:]))
	if len(fields) < 20 {
		return ""
	}
	return fields[19]
}
