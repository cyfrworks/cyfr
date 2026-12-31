// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package stage

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"strconv"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

// A person's network. The spaces of one person's sessions share a
// network namespace, which outlives each of them: a process of the keeper's
// holds it, `cyfr-locus stage network`, cloned as a space's stage is, with
// its ids mapped the same way. It hands its route up as a routed stage does,
// drops every capability once the guard made it, and then does one thing:
// at the keeper's word it starts a stage in its network namespace, in a new
// user and IPC namespace, as the keeper's own child, which goes on as any
// stage does but for the route. No process may enter a namespace
// (seccomp/keeper.json), so a stage that is to be in this one is started
// from inside it. It is outside every space, so no person's process sees it,
// and it ends when the keeper closes its socket.

// NetworkArg, after `stage`, makes the stage the holder of a person's
// network: it reads a Network instead of a Spec.
const NetworkArg = "network"

// HoldArg is the holder once it has executed itself again, holding nothing.
const HoldArg = "hold"

// Network is what the keeper hands it over its spec pipe.
type Network struct {
	UID int `json:"uid"`
	GID int `json:"gid"`
}

// NetworkAttr is how the keeper starts a holder: as a space's stage, and in
// a mount namespace of its own, where it keeps the network's /sys.
func NetworkAttr() *syscall.SysProcAttr {
	attr := SpaceAttr()
	attr.Cloneflags |= unix.CLONE_NEWNS
	return attr
}

// StartFD is the holder's end of the keeper's socket, on which each start
// is asked: at ControlFD's place, since it has no control channel.
const StartFD = ControlFD

// stageDescriptors is how many descriptors a stage may be given: the
// highest is TerminalFD.
const stageDescriptors = TerminalFD + 1

// network makes the person's network and executes the holder of it: it
// returns only an error.
func network(parent int) error {
	specFile := os.NewFile(SpecFD, "spec")
	data, err := io.ReadAll(io.LimitReader(specFile, 4096))
	_ = specFile.Close()
	if err != nil {
		return fmt.Errorf("network: %w", err)
	}
	var n Network
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&n); err != nil || n.UID <= 0 || n.GID <= 0 {
		return errors.New("network: undecodable")
	}
	if err := ownNamespace(n.UID, n.GID); err != nil {
		return fmt.Errorf("namespace: %w", err)
	}
	if err := become(n.UID, n.GID, parent); err != nil {
		return fmt.Errorf("credentials: %w", err)
	}
	if err := handRouteUp(RouteFD, spaceNames); err != nil {
		return fmt.Errorf("route: %w", err)
	}
	if err := networkFiles(); err != nil {
		return err
	}
	if err := dropCapabilities(); err != nil {
		return fmt.Errorf("capabilities: %w", err)
	}
	// Capabilities belong to a thread, and only this one has dropped its own:
	// the holder executes itself again, as the space's waiter does (enter).
	return syscall.Exec("/proc/self/exe", []string{"cyfr-locus", "stage", HoldArg}, []string{})
}

// Hold runs `cyfr-locus stage hold`: the holder once it holds nothing. It
// ends at its socket's end.
func Hold() int {
	uid, gid := os.Getuid(), os.Getgid()
	if err := checkCredentials(uid, gid); err != nil {
		return ExitFailed
	}
	unix.CloseOnExec(StartFD)
	sys := SpaceAttr()
	// The stage's parent is the keeper, whose death it arms itself against
	// (become).
	sys.Pdeathsig = 0
	sys.Cloneflags = unix.CLONE_NEWUSER | unix.CLONE_NEWIPC | unix.CLONE_PARENT
	sys.UidMappings = []syscall.SysProcIDMap{{ContainerID: uid, HostID: uid, Size: 1}}
	sys.GidMappings = []syscall.SysProcIDMap{{ContainerID: gid, HostID: gid, Size: 1}}
	for {
		files, err := receiveStart()
		if err != nil {
			return ExitFailed
		}
		if files == nil {
			return 0
		}
		// ForkExec runs on this thread, the one that holds no capability.
		pid, err := syscall.ForkExec("/proc/self/exe", []string{"cyfr-locus", "stage"}, &syscall.ProcAttr{Dir: "/", Env: []string{}, Files: files, Sys: sys})
		for _, fd := range files {
			if fd != ^uintptr(0) {
				_ = unix.Close(int(fd))
			}
		}
		answer := strconv.Itoa(pid)
		if err != nil {
			answer = err.Error()
		}
		if _, err := unix.Write(StartFD, []byte(answer)); err != nil {
			return ExitFailed
		}
	}
}

// sysMount is where the holder keeps the network's /sys, in a mount
// namespace of its own, which every stage it starts is in.
const sysMount = Root + "/sys"

// networkFiles mounts the network's /sys. The kernel lets only one who has
// power over the network do it, which a space in it has not: each binds
// this one (buildFiles).
func networkFiles() error {
	if err := unix.Mount("", "/", "", unix.MS_REC|unix.MS_PRIVATE, ""); err != nil {
		return fmt.Errorf("making the network's mounts private: %w", err)
	}
	if err := mount("tmpfs", Root, "tmpfs", unix.MS_NOSUID|unix.MS_NODEV, "mode=0755,size=64k"); err != nil {
		return err
	}
	if err := os.Mkdir(sysMount, 0o755); err != nil {
		return err
	}
	return mount("sysfs", sysMount, "sysfs", unix.MS_NOSUID|unix.MS_NODEV|unix.MS_NOEXEC|unix.MS_RDONLY, "")
}

// receiveStart reads one start: a byte for each descriptor it carries, the
// number the stage is to find it at. It is nil at the socket's end.
func receiveStart() ([]uintptr, error) {
	at, oob := make([]byte, stageDescriptors), make([]byte, unix.CmsgSpace(4*stageDescriptors))
	for {
		n, oobn, _, _, err := unix.Recvmsg(StartFD, at, oob, unix.MSG_CMSG_CLOEXEC)
		if errors.Is(err, unix.EINTR) {
			continue
		}
		if err != nil || n == 0 {
			return nil, err
		}
		msgs, err := unix.ParseSocketControlMessage(oob[:oobn])
		if err != nil || len(msgs) != 1 {
			return nil, errors.New("a start without descriptors")
		}
		fds, err := unix.ParseUnixRights(&msgs[0])
		if err != nil || len(fds) != n {
			return nil, fmt.Errorf("a start of %d numbers and %d descriptors", n, len(fds))
		}
		files := make([]uintptr, stageDescriptors)
		for i := range files {
			files[i] = ^uintptr(0)
		}
		for i, fd := range fds {
			files[at[i]] = uintptr(fd)
		}
		return files, nil
	}
}

// Refused is a holder's word that it could not start a stage: that start is
// refused, and the holder waits for the next.
type Refused string

func (r Refused) Error() string { return "no stage was started: " + string(r) }

// AskStart asks the holder at the keeper's end of its socket for a stage
// with files, the stage's descriptors by their numbers, ^0 for none, and
// answers its pid, by deadline. After any error but a Refused the holder may
// still answer, so it is to be asked nothing more.
func AskStart(holder *os.File, files []uintptr, deadline time.Time) (int, error) {
	if err := holder.SetDeadline(deadline); err != nil {
		return 0, err
	}
	var at []byte
	var fds []int
	for i, fd := range files {
		if fd != ^uintptr(0) {
			at, fds = append(at, byte(i)), append(fds, int(fd))
		}
	}
	conn, err := holder.SyscallConn()
	if err != nil {
		return 0, err
	}
	var serr error
	if err := conn.Write(func(fd uintptr) bool {
		serr = unix.Sendmsg(int(fd), at, unix.UnixRights(fds...), nil, 0)
		return !errors.Is(serr, unix.EAGAIN)
	}); err == nil {
		err = serr
	}
	if err != nil {
		return 0, err
	}
	answer := make([]byte, 256)
	n, err := holder.Read(answer)
	if err != nil {
		return 0, err
	}
	pid, err := strconv.Atoi(string(answer[:n]))
	if err != nil {
		return 0, Refused(answer[:n])
	}
	return pid, nil
}
