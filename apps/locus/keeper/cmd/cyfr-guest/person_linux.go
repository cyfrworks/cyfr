// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"errors"
	"fmt"
	"io/fs"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/guard"
	"github.com/cyfr/locus/keeper/internal/vm"
)

// A person's VM is told so by what its host attached: their disk, the
// second drive (vm.GuestDisk), and their card, whose address the kernel's
// command line names (vm.NetArg) beside the most memory the machine may
// have (vm.MemoryArg). The first process mounts the disk as the
// guest keeper's kept homes' root and sets the card up before the guard
// starts, so the guard reads its island from it and asks its names of the
// host's guard; its keeper's one role then keeps the person's homes on that
// disk. A guest with none is guest-check's; one with some alone is a host
// that attached half a person, and the guest does not start.

// person is what a person's VM's first process knows of it.
type person struct {
	network vm.Network
	// ceiling is the most memory the machine may have, booted what it
	// booted with and total what the kernel made of that, all in bytes.
	ceiling, booted, total uint64
	// memory listens on vm.MemoryPort, and rest on vm.RestPort.
	memory, rest int
}

// pool is the memory the guest's keeper sizes its pool from: what MemTotal
// is once the machine has all it may have, less the map of what was plugged
// (a page's 64 bytes), and less guestReserve, the kernel's own and the
// keeper's: with less off, a program alone in the machine would meet the
// machine's bound before its own, and its end would be told as other
// work's doing.
func (p *person) pool() uint64 {
	plugged := p.ceiling - p.booted
	all := p.total + plugged - plugged/64
	return all - min(384<<20, 96<<20+all/16)
}

// argOf is the value of name on the kernel's command line, false for none.
func argOf(cmdline, name string) (string, bool) {
	for _, arg := range strings.Fields(cmdline) {
		if value, ok := strings.CutPrefix(arg, name+"="); ok {
			return value, true
		}
	}
	return "", false
}

// netOf is the address and gateway cmdline's vm.NetArg names, and whether
// it names them: <inner>,<gateway>, two IPv4 addresses (netip takes each in
// its one form alone). With them come the private hosts vm.PrivateArg names,
// which the guest's guard reads.
func netOf(cmdline string) (vm.Network, bool, error) {
	value, ok := argOf(cmdline, vm.NetArg)
	if !ok {
		return vm.Network{}, false, nil
	}
	in, gw, ok := strings.Cut(value, ",")
	inner, ierr := netip.ParseAddr(in)
	gateway, gerr := netip.ParseAddr(gw)
	if !ok || ierr != nil || gerr != nil || !inner.Is4() || !gateway.Is4() {
		return vm.Network{}, false, fmt.Errorf("%s is %q, not <inner>,<gateway>", vm.NetArg, value)
	}
	private, _ := argOf(cmdline, vm.PrivateArg)
	return vm.Network{Inner: inner, Gateway: gateway, PrivateHosts: private}, true, nil
}

// personOf reads what the host attached: the card's address and the
// machine's memory on the kernel's command line and the disk's device, all
// or none. It is nil for a guest that is no person's.
func personOf() (*person, error) {
	raw, err := os.ReadFile("/proc/cmdline")
	if err != nil {
		return nil, err
	}
	cmdline := string(raw)
	n, card, err := netOf(cmdline)
	if err != nil {
		return nil, err
	}
	memory, sized := argOf(cmdline, vm.MemoryArg)
	_, derr := os.Stat(vm.GuestDisk)
	disk := derr == nil
	if derr != nil && !errors.Is(derr, fs.ErrNotExist) {
		return nil, derr
	}
	if card != disk || sized != disk {
		return nil, fmt.Errorf("the host attached a card (%t), a disk (%t) and a size (%t): a person's VM has each, guest-check's none", card, disk, sized)
	}
	if !disk {
		return nil, nil
	}
	mib, err := strconv.ParseUint(memory, 10, 31)
	if err != nil {
		return nil, fmt.Errorf("%s is %q, no count of MiB", vm.MemoryArg, memory)
	}
	info, err := meminfo("MemTotal")
	if err != nil {
		return nil, err
	}
	p := &person{network: n, ceiling: mib << 20, booted: uint64(vm.BootMiB(int(mib))) << 20, total: info["MemTotal"]}
	if p.total >= p.booted || p.total <= 4*guestReserve {
		return nil, fmt.Errorf("the guest has %d bytes of memory of the %d it booted with", p.total, p.booted)
	}
	return p, nil
}

// startPerson mounts the person's disk at vm.GuestKeptRoot, the guest
// keeper's kept homes' root, root's with home.KeptRootMode's bits, sets
// the card up (guard.GuestLink), and has the kernel and the role's homes
// sized by the memory the machine may have, not what it booted with.
func startPerson(p *person) error {
	if err := unix.Mount(vm.GuestDisk, vm.GuestKeptRoot, "ext4", unix.MS_NOSUID|unix.MS_NODEV, ""); err != nil {
		return fmt.Errorf("mounting the person's disk %s at %s: %w", vm.GuestDisk, vm.GuestKeptRoot, err)
	}
	if err := os.Chown(vm.GuestKeptRoot, 0, 0); err != nil {
		return err
	}
	if err := os.Chmod(vm.GuestKeptRoot, os.ModeSticky|0o773); err != nil {
		return err
	}
	if err := guard.GuestLink(p.network.Inner, p.network.Gateway); err != nil {
		return fmt.Errorf("the person's card: %w", err)
	}
	homes := filepath.Join(vm.GuestHomeRoot, vm.GuestRole)
	if err := unix.Mount("homes", homes, "tmpfs", unix.MS_REMOUNT|unix.MS_NOSUID|unix.MS_NODEV,
		"mode=1733,size="+strconv.FormatUint(p.pool()/2, 10)); err != nil {
		return fmt.Errorf("sizing %s: %w", homes, err)
	}
	if err := sizeToCeiling(p.total, p.ceiling); err != nil {
		return fmt.Errorf("sizing the kernel by the machine's memory: %w", err)
	}
	return nil
}

// keeperArgs are the guest keeper's command line: a person's VM's, whose
// pool is sized from memory bytes, keeps the person's homes on their disk,
// its pool routed by the guest's guard. memory is "" for a guest that is no
// person's.
func keeperArgs(memory string) []string {
	person := memory != ""
	role, pool := vm.GuestRoleSpec, vm.GuestPoolSpec
	argv := []string{vm.GuestKeeper, "serve"}
	if person {
		role, pool = vm.GuestPersonRoleSpec, vm.GuestPersonPoolSpec
	}
	argv = append(argv, "--role", role, "--pool", pool, "--home-root", vm.GuestHomeRoot)
	if person {
		argv = append(argv, "--kept-homes", vm.GuestKeptRoot+":"+vm.GuestKeptUIDs, "--memory", memory)
	}
	argv = append(argv, "--guard", vm.GuestGuardControl)
	if person {
		// The guest's root has no resolver of its own: its /etc/resolv.conf
		// names 127.0.0.11, its spaces' own name sockets (vm's guestFiles).
		argv = append(argv, "--resolver", netip.AddrPortFrom(guard.MachineNames, 53).String())
	}
	return append(argv, "--", vm.GuestAgent, "relay")
}

// guardEnv is the guest guard's environment: that of p's VM asks its routes'
// names of the host's guard, and passes on what they ask of the private hosts the
// host's guard lets them reach. p is nil for a guest that is no person's.
func guardEnv(p *person) []string {
	env := []string{path, "CYFR_GUARD_CONTROL=" + vm.GuestGuardControl, "CYFR_GUARD_CONTROL_PLANE=192.0.2.1"}
	if p == nil {
		return append(env, "CYFR_PRIVATE_EGRESS_TARGETS=")
	}
	return append(env, "CYFR_PRIVATE_EGRESS_TARGETS="+p.network.PrivateHosts,
		"CYFR_GUARD_RESOLVER="+netip.AddrPortFrom(guard.MachineNames, 53).String())
}
