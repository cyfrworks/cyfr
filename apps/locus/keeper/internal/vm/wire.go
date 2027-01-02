// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package vm runs a person's machine: a Firecracker microVM whose root is
// the image's programs, read only, whose kernel is CYFR's guest kernel, and
// whose first process is the guest agent, cmd/cyfr-guest. Inside it the
// keeper's own code, `cyfr-locus serve` from that read-only root, makes
// each session's space exactly as it does in the Locus container; the guest
// agent is that keeper's client, and carries its channel, unchanged, over
// vsock to the host.
//
// What crosses between host and guest, and the only way it crosses: the
// host connects, the guest never does. Firecracker's vsock device turns a
// connection to its Unix socket, after "CONNECT <port>\n", into one to that
// port in the guest, and the guest's first process, which alone makes
// vsock sockets, answers only a peer whose CID is the host's. Nothing on
// the host listens for the guest, and no process under the guest's keeper
// may make a vsock socket (the keeper's own system-call policy, which the
// first process installs before the keeper starts), so no process in the
// guest, a session's included, has a way to the host but the connections
// the host opens:
//
//   - ControlPort, once for each start of the guest keeper's role: the
//     relay's Hello line, then the keeper protocol (package protocol)
//     between the host and the guest's keeper, line for line, each line
//     within protocol.MaxLineBytes. Its end, from either side, ends the
//     relay, and the guest's keeper retires every space the role held and
//     starts the role again, as it does any role.
//   - EndPort, once: the guest's first process answers it alone with
//     EndAck, stops the guest's keeper, which ends its role and every
//     space, and resets the machine, on which its VMM ends.
//   - MemoryPort, once: the first process and the host's keeper settle
//     what the machine may hold (MemoryLine).
//   - RestPort, as often as the machine is put to rest and woken: the host
//     asks the first process to hold every program where it is and to stand
//     ready to be saved, and, on a connection made after, to go on
//     (RestAsk). Between the two, and only then, the ends of the control,
//     memory and attach connections are not their ends: the machine is
//     saved and resumed, which resets every vsock connection, and the host
//     makes each again, where what it carried goes on.
//   - AttachPort, once for each spawn: the host's first frame is the
//     spawn's attach token (frame.StreamAttach), the relay pairs it with
//     the spawn's relay that presented the same token on GuestAttachPath,
//     and the two are joined byte for byte.
//
// The relay listens on ControlPort and AttachPort through listeners the
// first process made and hands it on GuestHandoffPath. A machine that
// serves has no serial console: its VMM's output goes nowhere, and the
// guest kernel is given no console (BootArgs). `cyfr-locus guest-check`
// alone boots with one and keeps a bounded tail of it for diagnosis.
//
// This file is the one definition both sides read; it builds everywhere
// so the guest agent's and the host's code agree by construction.
package vm

import (
	"bufio"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"regexp"
	"strconv"
	"strings"

	"github.com/cyfr/locus/keeper/internal/logx"
	"github.com/cyfr/locus/keeper/internal/pool"
)

// The vsock ports the guest agent listens on, and the CIDs of each end.
const (
	ControlPort uint32 = 1024
	AttachPort  uint32 = 1025
	EndPort     uint32 = 1026
	MemoryPort  uint32 = 1027
	RestPort    uint32 = 1028
	// EndAck is the first process's answer on EndPort, the machine's end
	// acknowledged: what follows is the VMM's exit.
	EndAck = "ending\n"
	// HostCID is the host's address on every vsock device.
	HostCID uint32 = 2
	// GuestCID is the guest's address on its machine's vsock device.
	GuestCID uint32 = 3
)

// The guest's side of its keeper, as cmd/cyfr-guest starts it: the Locus
// container's own keeper, guard and role, one role of it.
const (
	// GuestRole is the guest keeper's one role, whose process is the
	// guest agent's relay (`cyfr-guest relay`): the image's backends role,
	// its uid the image's locus-backends and its port the role table's.
	GuestRole = "backends"
	// GuestRoleSpec is that role on the guest keeper's command line. Its
	// space is routed by the guest's guard as every role's is; with no
	// network card in the guest the route leads nowhere.
	GuestRoleSpec = GuestRole + ":10013:4101:" + GuestPool
	// GuestPool is the role's one pool, which the host names in each
	// spawn. It is a relay pool, so a space in it has no route at all: the
	// routed sessions of a person are the host's guard's of their machine.
	GuestPool = "backends"
	// GuestPoolSpec is that pool on the guest keeper's command line: the
	// backend uids the image already defines.
	GuestPoolSpec = GuestPool + ":20001-20032:relay"
	// GuestHomeRoot is the guest keeper's home root; the role's homes are
	// a tmpfs of the guest's own at GuestHomeRoot/GuestRole.
	GuestHomeRoot = "/var/lib/locus/homes"
	// GuestPersonEnv, set in the guest keeper's step to the memory its
	// keeper sizes its pool from, in bytes, says the guest is a person's
	// VM: its first process found the person's disk, GuestDisk, and
	// mounted it at GuestKeptRoot, and its card set up (NetArg). Its
	// keeper's one role then keeps homes, its pool is routed
	// by the guest's guard, and its kept homes are the disk's, drawn from
	// GuestKeptUIDs (GuestPersonRoleSpec, GuestPersonPoolSpec).
	GuestPersonEnv = "CYFR_GUEST_PERSON"
	// GuestDisk is the person's disk image in the guest: the second drive,
	// after the image's programs.
	GuestDisk = "/dev/vdb"
	// GuestKeptRoot is the guest keeper's kept-homes root, where the disk
	// is mounted, and GuestKeptUIDs the uids it draws the disk's from.
	GuestKeptRoot = "/var/lib/locus/kept"
	GuestKeptUIDs = "40001-49999"
	// GuestPersonRoleSpec and GuestPersonPoolSpec are a person's VM's role
	// and pool on the guest keeper's command line.
	GuestPersonRoleSpec = GuestRoleSpec + ":kept"
	GuestPersonPoolSpec = GuestPool + ":20001-20032:routed"
	// NetArg names a person's VM's address and gateway on its kernel's
	// command line, NetArg=<inner>,<gateway>, which its first process sets
	// its card to (guard.GuestLink).
	NetArg = "cyfr.net"
	// PrivateArg names, on the same command line, the private hosts the
	// operator named, as the host's guard resolved them: IPv4 addresses and
	// CIDRs, a comma between two. The guest's guard passes what its spaces
	// ask of them on, and the host's judges it. MaxPrivateBytes bounds them,
	// well inside what a kernel's command line may be (2,048 bytes).
	PrivateArg      = "cyfr.private"
	MaxPrivateBytes = 1024
	// MemoryArg names the most memory a person's VM may have, in MiB, on
	// the same command line, which its boot's own does not say.
	MemoryArg = "cyfr.memory"
	// GuestRunDir is the role's run folder, its uid's own, 0700, where the
	// keeper's relays reach the attach socket it listens on.
	GuestRunDir = "/run/locus/" + GuestRole
	// GuestAttachPath is that socket: the host names it in each spawn it
	// asks the guest for.
	GuestAttachPath = GuestRunDir + "/attach.sock"
	// GuestHandoffPath is where the guest's first process hands the
	// relay the vsock listeners it made for ControlPort and AttachPort,
	// to the role's uid alone: no process under the keeper makes one.
	GuestHandoffPath = GuestRunDir + "/vsock.sock"
	// GuestPolicy is the keeper's own system-call policy, the Locus
	// container's seccomp profile as the image carries it, and
	// GuestSyscalls the guest kernel's system-call table, by which the
	// first process compiles it (package outer).
	GuestPolicy   = "/etc/cyfr/keeper.json"
	GuestSyscalls = "/usr/lib/cyfr/guest/syscall_64.tbl"
	// GuestGuardControl is the guest's guard's control socket, which the
	// keeper proves the guard by at its boot and routes every role by.
	GuestGuardControl = "/run/cyfr-guard-control/guard.sock"
	// GuestAgent is the guest agent's path in the image's programs, which
	// the kernel runs as the guest's first process.
	GuestAgent = "/usr/local/bin/cyfr-guest"
	// GuestKeeper is the keeper's path in the image's programs, which
	// runs the guest's guard as well (`cyfr-locus guard-control`).
	GuestKeeper = "/usr/local/bin/cyfr-locus"
)

// A person's VM's memory. It boots with little (BootMiB) and has the rest
// plugged as its programs come to need it (Machine.Plug).
const (
	// PlugMiB is the step memory is plugged by: the VMM's slot, which it
	// takes from the guest whole.
	PlugMiB = 128
	// plugBlockMiB is the guest's virtio-mem block size within a VMM slot.
	plugBlockMiB = 2
	// bootLeastMiB is the least a guest that grows boots with. The kernel's
	// own memory, the map of every plugged page among it, comes from the
	// boot's alone, so a guest that may grow far boots with an eighth of it.
	bootLeastMiB = 1536
	// GroupSlackBytes is a VMM's own memory beside its guest's.
	GroupSlackBytes = 64 << 20
)

// What a guest keeps of its memory from its programs, by which its first
// process holds them (cmd/cyfr-guest's memory) and the host's keeper knows how
// much a guest at rest can do without.
const (
	// GuestReserveBytes is kept outside the programs' group: the kernel's
	// own and the first process's.
	GuestReserveBytes = 64 << 20
	// GuestAlarmBytes is how far beyond what they hold its programs may take
	// more before they are slowed.
	GuestAlarmBytes = 192 << 20
)

// GuestPlugged is what programs may take of total, all the memory a guest has:
// near its last free page the kernel slows everyone, so they are stopped well
// before.
func GuestPlugged(total uint64) uint64 { return total - min(total, 2*GuestReserveBytes+total/32) }

// GuestFree is what is to be free of total for the guest's programs to go on
// unslowed: with less, what they hold and GuestAlarmBytes pass GuestPlugged.
func GuestFree(total uint64) uint64 { return total - GuestPlugged(total) + GuestAlarmBytes }

// BootMiB is what a guest that may have ceiling MiB boots with.
func BootMiB(ceiling int) int {
	boot := max(bootLeastMiB, ceiling/8)
	if ceiling-boot < PlugMiB {
		return ceiling
	}
	return ceiling - (ceiling-boot)/PlugMiB*PlugMiB
}

// The guest's files in the Locus image.
const (
	// Firecracker is the pinned VMM (Dockerfile.locus checks its digest).
	Firecracker = "/usr/lib/cyfr/guest/firecracker"
	// Kernel is the guest kernel, built in Dockerfile.locus from the
	// pinned source with apps/locus/guest/kernel.config.
	Kernel = "/usr/lib/cyfr/guest/vmlinux"
	// Root is the machines' folders' root, a home root (mode 1733,
	// root's) on the container's /run/locus tmpfs, which a restart of the
	// container clears: each machine's folder is its VMM's space's home,
	// made by the stage as the VMM's uid (Config.UID), 0700, holding its
	// API and vsock sockets.
	Root = "/run/locus/machines"
	// MachineUser names a machine's VMM's uid in its space.
	MachineUser = "locus-machine"
)

// MachineUIDs is the range a machine that is no person's, guest-check's,
// takes a uid of its own from while it runs, as a spawn takes one of its
// pool's: no pool, role or kept home has one of them, and no two machines
// share one, so retiring a machine's uid ends that machine alone and no VMM
// may signal another's. A person's VM runs under their disk's uid, which
// no other process of the host runs under.
var MachineUIDs = pool.Spec{Name: "machines", First: 30201, Last: 30456, Reach: pool.ReachRelay}

// HelloVersion is the version of the agent's Hello line, apart from the
// keeper protocol it precedes.
const HelloVersion = 1

// Hello is the guest agent's first line on the control connection: who
// answers, by the guest kernel's boot identity, which is new at every boot,
// so a reply from a guest that was replaced is told from its successor's.
type Hello struct {
	V      int    `json:"v"`
	Type   string `json:"type"`
	BootID string `json:"boot_id"`
}

// HelloType is Hello's type.
const HelloType = "hello"

var bootIDPattern = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

// NewHello is the Hello of the boot whose /proc/sys/kernel/random/boot_id
// reads raw.
func NewHello(raw string) (Hello, error) {
	id := strings.TrimSpace(raw)
	if !bootIDPattern.MatchString(id) {
		return Hello{}, fmt.Errorf("boot identity %q is not a UUID", id)
	}
	return Hello{V: HelloVersion, Type: HelloType, BootID: id}, nil
}

// ParseHello reads the agent's first line and refuses anything but a Hello
// of this version with a boot identity.
func ParseHello(line []byte) (Hello, error) {
	var h Hello
	if err := json.Unmarshal(line, &h); err != nil {
		// A decode error quotes the guest's own bytes, a number literal
		// among them: they reach a log line only quoted and cut.
		return Hello{}, fmt.Errorf("the guest agent's hello does not read: %s", logx.Untrusted(err.Error()))
	}
	if h.V != HelloVersion || h.Type != HelloType {
		return Hello{}, fmt.Errorf("the guest agent's hello is %s, not a version %d %s", logx.Untrusted(strings.TrimSpace(string(line))), HelloVersion, HelloType)
	}
	if !bootIDPattern.MatchString(h.BootID) {
		return Hello{}, fmt.Errorf("the guest agent's boot identity %s is not a UUID", logx.Untrusted(h.BootID))
	}
	return h, nil
}

// bootArgs are the guest kernel's command line. Firecracker adds the root
// device itself (root=/dev/vda ro) and pci=off.
//   - page_reporting.page_reporting_order=0: the balloon's free-page
//     reporting reports free blocks of every size, so what a finished
//     session freed goes back to the host while the guest runs (P12: 82.5%
//     within 60 s); the kernel's own order reports only 2 MiB blocks, and
//     a session's memory is freed in smaller pieces (P12: 0.1%). It returns
//     only freed pages: the page cache the guest's first process drops each
//     second (cmd/cyfr-guest's giveBackCache) comes back so, 1.2 GB of it
//     within 13 s.
//   - i8042.noaux i8042.nomux i8042.nopnp i8042.dumbkbd: no probe of a
//     legacy keyboard controller's extra ports, about 450 ms of a boot
//     (P12: ready in 0.67 s against 1.12). The controller itself stays:
//     reboot=k resets the machine through it, which is how Firecracker
//     learns the guest has ended.
//   - lsm=landlock,yama: no SELinux or AppArmor label in the guest. The
//     keeper refuses an AppArmor label that is not its own profile, and the
//     guest's wall is its own kernel. Yama is built in (apps/locus/guest).
//   - panic=-1: a guest whose first process dies resets at once, so its
//     machine ends rather than waits.
//   - memhp_default_state=online_movable: memory plugged while the guest
//     runs (Machine.Plug) is its programs' at once, and only what can be
//     moved is put there, so it can be taken back.
//   - console=ttyS0 only with console, for guest-check's diagnosis: a
//     machine that serves has none.
func bootArgs(reportFromOrder0, console bool) string {
	args := []string{"quiet", "reboot=k", "panic=-1", "lsm=landlock,yama",
		"i8042.noaux", "i8042.nomux", "i8042.nopnp", "i8042.dumbkbd", "memhp_default_state=online_movable"}
	if console {
		args = append([]string{"console=ttyS0"}, args...)
	}
	if reportFromOrder0 {
		args = append(args, "page_reporting.page_reporting_order=0")
	}
	return strings.Join(append(args, "init="+GuestAgent), " ")
}

// BootArgs is the guest kernel's command line, with a serial console only
// for a machine whose output is kept (Config.Console).
func BootArgs(console bool) string { return bootArgs(true, console) }

// MemoryLine is one line on MemoryPort: a count of MiB, in decimal. The
// guest's asks to hold that much; the host's says what it may hold, once
// before anything is asked and once for each ask, which is what it could
// hold before where there is no room for more.
func MemoryLine(mib int) []byte { return append(strconv.AppendInt(nil, int64(mib), 10), '\n') }

// MemoryLines reads lines of MemoryLine's form, each within what one may be.
type MemoryLines struct{ r *bufio.Reader }

// NewMemoryLines reads the lines of r.
func NewMemoryLines(r io.Reader) *MemoryLines { return &MemoryLines{bufio.NewReaderSize(r, 16)} }

// Next is the next line's MiB, never negative.
func (l *MemoryLines) Next() (int, error) {
	line, err := l.r.ReadSlice('\n')
	if err != nil {
		return 0, err
	}
	mib, err := strconv.ParseUint(string(line[:len(line)-1]), 10, 31)
	if err != nil {
		return 0, errors.New("a line that is no count of MiB")
	}
	return int(mib), nil
}

// What the host asks of the guest's first process over RestPort, in this order,
// each once and answered before the next, but AskStreams, asked until the two
// sides agree.
const (
	// AskHold holds every program of the guest where it is, its groups
	// frozen, and stops what they write from leaving: nothing the guest has
	// yet to send is on its way after.
	AskHold = "hold"
	// AskStreams asks what each connection carried, so the host knows that
	// all of it came.
	AskStreams = "streams"
	// AskStand syncs and freezes the person's disk and has the guest expect
	// its connections to end and be made again.
	AskStand = "stand"
	// AskSeed, the first after a resume, seeds the guest's generator anew,
	// sets its clock and gives its card its address, while its programs are
	// held still.
	AskSeed = "seed"
	// AskTell, after a seed, has the person's disk take writes and the guest's
	// keeper speak with the host again, the programs held still: one the host
	// has it end now never runs again. It ends the streams it names (Over), and
	// may be asked again for more of them.
	AskTell = "tell"
	// AskGo has everything go on, once every connection is made again. Asked
	// before the machine was saved it takes back what was asked of it.
	AskGo = "go"
)

// SeedBytes is how much entropy a seed is, and how much a guest draws to show
// it took it.
const SeedBytes = 64

// maxRestLine bounds a line on RestPort: each of the guest's streams is one
// entry of it.
const maxRestLine = 256 << 10

// RestAsk is one line of the host's on RestPort, and RestAnswer the guest's to
// it, naming the same. ID is this rest's own, in every line of it: a guest
// resumed answers for the rest it was saved in and no other.
type RestAsk struct {
	Ask string `json:"ask"`
	ID  string `json:"id"`
	// Again says, of AskGo, that every connection ended since AskStand and
	// is made again: the machine was saved, whether or not it was resumed.
	Again   bool   `json:"again,omitempty"`
	Entropy []byte `json:"entropy,omitempty"`
	Now     int64  `json:"now,omitempty"`
	Inner   string `json:"inner,omitempty"`
	Gateway string `json:"gateway,omitempty"`
	// Over are, of AskTell, the tokens of the streams the host has ended: no
	// connection comes for one, and what it still holds is let go, so whoever
	// writes to it is not held up by it.
	Over []string `json:"over,omitempty"`
}

type RestAnswer struct {
	Ask string `json:"ask"`
	ID  string `json:"id"`
	// Refused says why the guest did not, "" where it did, and None that it
	// refused because it knows of no rest ID: nothing of it is held for one.
	Refused string `json:"refused,omitempty"`
	None    bool   `json:"none,omitempty"`
	// Streams are what its connections carried (AskStreams), and Proof and
	// Drawn what shows that it was seeded (AskSeed).
	Streams []Stream `json:"streams,omitempty"`
	Proof   []byte   `json:"proof,omitempty"`
	Drawn   []byte   `json:"drawn,omitempty"`
}

// Stream is one connection to the host by its attach token, "" for the control
// connection: how many bytes the guest has read of it, and written to it.
type Stream struct {
	Token string `json:"token"`
	In    uint64 `json:"in"`
	Out   uint64 `json:"out"`
}

// SeedProof is what a guest shows for entropy taken in the rest id, over drawn,
// what its generator gave it after.
func SeedProof(entropy []byte, id string, drawn []byte) []byte {
	h := hmac.New(sha256.New, entropy)
	_, _ = h.Write([]byte("cyfr guest seeded 1\x00" + id + "\x00"))
	_, _ = h.Write(drawn)
	return h.Sum(nil)
}

// NewRestReader reads RestPort's lines of r, and ReadRestAsk the host's next of
// them, in the guest.
func NewRestReader(r io.Reader) *bufio.Reader { return bufio.NewReaderSize(r, maxRestLine) }

func ReadRestAsk(r *bufio.Reader) (RestAsk, error) {
	var q RestAsk
	line, err := r.ReadSlice('\n')
	if err == nil {
		err = json.Unmarshal(line, &q)
	}
	return q, err
}
