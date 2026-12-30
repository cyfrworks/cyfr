// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package stage prepares and executes one spawned process, or one role's
// process (Spec.Role), in a space of its own: a user, network and IPC
// namespace the keeper cloned the stage into,
// and a pid, mount and cgroup namespace the stage clones the space's first
// process into. The stage keeps the keeper's ids until the keeper maps its
// namespace; after reading its Spec from fd 3 it becomes the allocated ids,
// makes a routed space's loopback and name sockets and hands them up, and
// creates the home. The space's first process builds the space's files and
// drops every capability, and the space's init applies the limits, builds
// the environment from nothing and executes the command with stdio on fds
// 0-2, its control channel on fd 3 when requested, and a relay space's
// relay on fd 4 (space_linux.go).
package stage

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"

	"github.com/cyfr/locus/keeper/internal/cgroup"
	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/pool"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

// Path is the system's PATH: a build's and a pooled program's, the end of
// a kept program's, and the keeper's own.
const Path = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

// CyfrBin holds CYFR's drivers and the stub alone (Dockerfile.locus). It
// is first on a kept program's PATH, so nothing a person installs is
// found in their place.
const CyfrBin = "/opt/cyfr/bin"

// Spec is what the keeper hands a stage process over its spec pipe.
type Spec struct {
	UID      int    `json:"uid"`
	GID      int    `json:"gid"`
	User     string `json:"user"`
	HomeRoot string `json:"home_root"`
	Home     string `json:"home"`
	// Kept says Home is a kept home, made by its uid before the spawn and
	// kept after it: a home on a person's disk under HomeRoot, their own home's
	// kept root (home.Kept.Of), which the stage uses as it is, and Work is that
	// disk's work folder, which the space sees at home.WorkPath. The space sees
	// Home as if HomeRoot were KeptRoot (SeenHome).
	Kept bool   `json:"kept"`
	Work string `json:"work,omitempty"`
	// Shared is the folder of the person's temporary files, on their disk,
	// where the space is one of those that share them and a network: it is
	// started in that network, whose route is made (network_linux.go), and
	// sees the folder's two at /tmp and /var/tmp. FirstPID is the number the
	// space's processes start past, 0 for the kernel's own start: files under
	// one /tmp are named by process numbers, which each such space's then
	// begin with apart from the others'.
	Shared   string `json:"shared,omitempty"`
	FirstPID int    `json:"first_pid,omitempty"`
	// Apart has a kept spawn see its home alone of its person's disk: its Work
	// is not bound, nothing of it is on its PATH, and what it installs lands in
	// its own home. It shares nothing and has no packs.
	Apart bool `json:"apart,omitempty"`
	// Role names the role whose process this space runs, "" for a spawn's:
	// its Home is the role's run folder, HomeRoot/Role, the keeper made for
	// its uid; its Env is its whole environment, which the keeper built;
	// its control channel is its channel to the keeper; it keeps the
	// keeper's own resource limits, so Limits is zero; and its group is its
	// role's leaf.
	Role   string            `json:"role,omitempty"`
	Argv   []string          `json:"argv"`
	Env    map[string]string `json:"env"`
	Limits protocol.Limits   `json:"limits"`
	// Control says the keeper handed the control channel's socket on
	// ControlFD, to become the command's fd 3.
	Control bool `json:"control"`
	// Terminal says the keeper handed a socket on TerminalFD: the space's
	// first process opens a terminal of the space's own, makes its slave the
	// command's stdin, stdout and stderr, and hands its master up there.
	Terminal bool `json:"terminal"`
	// Reach is the space's (package pool): ReachRelay, whose relay the
	// keeper handed on RelayFD, or ReachRouted, whose route socket the
	// keeper handed on RouteFD.
	Reach string `json:"reach"`
	// Cgroup is the memory-bounded group the keeper moved this process
	// into before it sent the spec, as cgroup.Own reads /proc/self/cgroup:
	// a spawn's bound by the spawn's name. The stage executes the command
	// only from inside it: a spec naming none is refused, so no command runs
	// outside a bound.
	Cgroup string `json:"cgroup"`
	// Packs is the pack generation (package packview) the space binds read
	// only at scrolls.Path, "" for none: .packs/<a>/<d> of its person's home's
	// kept root.
	Packs string `json:"packs,omitempty"`
	// Machine names the image's programs' device a person's machine boots
	// from (package vm), "" for every other space. A machine's space holds
	// its VMM alone: its home is the machine's folder, and beside the
	// container's directories it is given this device, read only at its
	// path, and /dev/kvm in its /dev, which no other space is. A relay
	// machine's relay leads nowhere and it has no network (guest-check's);
	// a routed one is a person's VM, whose route the guard makes as a
	// machine's (package guard): it is given /dev/net/tun too, its name
	// sockets are bound at pool.MachineNames, and its Disk.
	Machine string `json:"machine,omitempty"`
	// Disk is a person's VM's one writable drive, its disk image
	// (home.FormImage) directly in their home's kept root, which its machine's
	// space is given read and write at its path: the one file of the keeper's
	// kept root it holds.
	Disk string `json:"disk,omitempty"`
	// Save and Resume are folders of its machine's checkpoints (package
	// checkpoint), its uid's own and named for it: what its VMM writes one
	// into, given it read and write, and what it is resumed from, read only.
	// "" for a machine that is never checkpointed and one that is booted.
	// SaveAt and ResumeAt are which folder each is (FolderAt): the space is not
	// built on another that stands at its path by then.
	Save     string `json:"save,omitempty"`
	SaveAt   string `json:"save_at,omitempty"`
	Resume   string `json:"resume,omitempty"`
	ResumeAt string `json:"resume_at,omitempty"`
	// KeptRoot is the keeper's whole kept-homes root, every home's folder with
	// it, "" for a keeper that keeps none: every space is given it covered, as an empty folder of its own,
	// wherever the container's directories would otherwise bind it, so no
	// space sees a disk, a record or a home but its own (buildFiles).
	KeptRoot string `json:"kept_root,omitempty"`
	// Memory is what the machine's memory grows to, in bytes, where that is
	// not what the kernel sees now (a person's VM): the space's /tmp,
	// /var/tmp and /dev/shm each hold half of it, as each holds half of the
	// machine's own where it is 0.
	Memory uint64 `json:"memory,omitempty"`
}

var generationName = regexp.MustCompile(`^[0-9a-f]{64}$`)

// sharedName is the name of a folder of temporary files: 16 random bytes.
var sharedName = regexp.MustCompile(`^[0-9a-f]{32}$`)

// validPacks reports whether the spec's Packs is a pack generation: the clean
// absolute path .packs/<64 hex>/<64 hex> of a kept root of the keeper's, and for
// a kept spawn of its own disk's person, in the kept root that disk is in.
func (s Spec) validPacks() bool {
	person := filepath.Dir(s.Packs)
	root := filepath.Dir(filepath.Dir(person))
	if filepath.Join(root, home.PacksDir, filepath.Base(person), filepath.Base(s.Packs)) != s.Packs ||
		!generationName.MatchString(filepath.Base(s.Packs)) || !generationName.MatchString(filepath.Base(person)) {
		return false
	}
	if s.Kept {
		return root == s.HomeRoot && filepath.Base(person) == filepath.Base(filepath.Dir(s.Work))
	}
	return home.Kept{Root: s.KeptRoot}.Holds(root)
}

// keptOut are the root's entries a space is never given from its
// container: each is made fresh, or left out. /var holds every home and
// kept home, and a space's own is bound back alone.
var keptOut = map[string]bool{"proc": true, "sys": true, "dev": true, "tmp": true, "run": true, "var": true,
	"mnt": true, "root": true, "home": true, "media": true, "srv": true, "boot": true, "lost+found": true}

// FolderAt is which folder one is, by its device and its inode there.
func FolderAt(dev, inode uint64) string { return fmt.Sprintf("%d:%d", dev, inode) }

// Covered says that what is at path is given no space with its container's
// directories: only what its spec names of it is.
func Covered(path string) bool {
	return filepath.IsAbs(path) && keptOut[strings.SplitN(strings.TrimPrefix(filepath.Clean(path), "/"), "/", 2)[0]]
}

// Validate checks the spec independently of the keeper: a non-root uid
// and gid, a user name, a home named for the uid under the home root, a
// valid command, and limits within the ceilings.
func (s Spec) Validate() error {
	if s.UID <= 0 || s.GID <= 0 {
		return errors.New("uid and gid must be non-zero")
	}
	if s.FirstPID < 0 || s.FirstPID > 0 && s.Shared == "" {
		return errors.New("only a space that shares its person's temporary files starts its numbers elsewhere")
	}
	if s.User == "" || strings.ContainsAny(s.User, "\x00\n=") {
		return errors.New("user must be a plain name")
	}
	if s.Role != "" {
		return s.validateRole()
	}
	if s.KeptRoot != "" && (!filepath.IsAbs(s.KeptRoot) || filepath.Clean(s.KeptRoot) != s.KeptRoot || s.KeptRoot == "/") {
		return fmt.Errorf("kept root %q is not a clean absolute path other than /", s.KeptRoot)
	}
	kept := home.Kept{Root: s.KeptRoot}
	if s.Kept && (s.KeptRoot == "" || !kept.Holds(s.HomeRoot)) {
		return fmt.Errorf("a kept spawn's home root %q is not the kept root %q or a home's folder in it", s.HomeRoot, s.KeptRoot)
	}
	if s.Packs != "" && !s.validPacks() {
		return fmt.Errorf("packs %q is not a pack generation of its person's", s.Packs)
	}
	if s.Machine != "" {
		if !filepath.IsAbs(s.Machine) || filepath.Clean(s.Machine) != s.Machine || !strings.HasSuffix(s.Machine, ".sqfs") {
			return fmt.Errorf("machine device %q is not a clean absolute path to a .sqfs", s.Machine)
		}
		if s.Kept || s.Control || s.Terminal {
			return errors.New("a machine's space has no kept home, control channel or terminal")
		}
		// Every machine's space covers the kept root, whoever starts it: a
		// VMM holds KVM's group, and reads no person's disk but its own.
		if s.KeptRoot == "" {
			return errors.New("a machine's space covers the kept root, and names none")
		}
	}
	if s.Disk != "" {
		name := strings.TrimSuffix(filepath.Base(s.Disk), home.ImageSuffix)
		switch {
		case s.Machine == "" || s.Reach != pool.ReachRouted:
			return errors.New("only a person's machine, a routed one, is given a disk")
		case s.KeptRoot == "" || filepath.Clean(s.Disk) != s.Disk || !kept.Holds(filepath.Dir(s.Disk)) ||
			!strings.HasSuffix(s.Disk, home.ImageSuffix) || !generationName.MatchString(name):
			return fmt.Errorf("disk %q is not an image directly in the kept root %q or a home's folder in it", s.Disk, s.KeptRoot)
		}
	}
	for _, one := range [][2]string{{s.Save, s.SaveAt}, {s.Resume, s.ResumeAt}} {
		dir, at := one[0], one[1]
		switch {
		case (dir == "") != (at == ""):
			return fmt.Errorf("the checkpoint folder %q is known as %q: each names the other", dir, at)
		case dir == "":
		case s.Disk == "" || s.Save == s.Resume:
			return errors.New("only a person's machine is given folders for its checkpoints, each its own")
		case !Covered(dir):
			return fmt.Errorf("the checkpoint folder %q is where every space sees its container's files", dir)
		default:
			if err := home.Validate(filepath.Dir(dir), dir, s.UID); err != nil {
				return fmt.Errorf("the checkpoint folder: %w", err)
			}
		}
	}
	if s.Kept {
		if err := (home.Kept{Root: s.HomeRoot}).ValidateHome(s.Home, s.Work); err != nil {
			return err
		}
		if s.Shared != "" && (s.Reach != pool.ReachRouted || filepath.Dir(s.Shared) != filepath.Join(filepath.Dir(s.Work), home.SharedDir) ||
			!sharedName.MatchString(filepath.Base(s.Shared))) {
			return fmt.Errorf("shared %q is not a folder of temporary files on the disk of %s, for a routed space", s.Shared, s.Work)
		}
		if s.Apart && (s.Shared != "" || s.Packs != "") {
			return errors.New("a spawn that is apart shares nothing and has no packs")
		}
	} else if s.Apart {
		return errors.New("only a kept spawn is apart")
	} else if s.Shared != "" {
		return errors.New("only a kept spawn shares its person's network and temporary files")
	} else if s.Work != "" {
		return errors.New("only a kept spawn has a work folder")
	} else if err := home.Validate(s.HomeRoot, s.Home, s.UID); err != nil {
		return err
	}
	if s.Reach != pool.ReachRelay && s.Reach != pool.ReachRouted {
		return errors.New("reach must be relay or routed")
	}
	if err := protocol.ValidateCommand(s.Argv, s.Env); err != nil {
		return err
	}
	c := protocol.Ceilings()
	l := s.Limits
	// A kept spawn's file size may be unlimited (protocol.ResolveKept),
	// and a person's VMM's is its disk's image's own size.
	fsizeOK := l.Fsize != 0 && (l.Fsize <= c.Fsize || (s.Kept && l.Fsize == protocol.Unlimited) ||
		(s.Disk != "" && l.Fsize == home.ImageBytes))
	if l.Nofile == 0 || l.Nofile > c.Nofile || l.Nproc == 0 || l.Nproc > c.Nproc || l.Core > c.Core || !fsizeOK {
		return fmt.Errorf("limits %+v are outside the ceilings %+v", l, c)
	}
	// A pooled uid's group is named for its uid; a kept spawn's for the
	// spawn, since the spawns of one kept home share its uid. Either is in
	// its role's group in work, or at the namespace root. A person's VMM's is
	// in its role's group for VMs, and nothing else's is.
	role, name, ok := cgroup.SplitPath(s.Cgroup)
	if !ok || (name != cgroup.Name(s.UID) && !(s.Kept && strings.HasPrefix(name, cgroup.SpawnName("")))) {
		return fmt.Errorf("cgroup %q is not the group of uid %d", s.Cgroup, s.UID)
	}
	if role != "" && cgroup.OfMachine(s.Cgroup) != (s.Machine != "") {
		return fmt.Errorf("cgroup %q is not one for what runs in it: a VM's is its role's for VMs, and no spawn's is", s.Cgroup)
	}
	return nil
}

// validateRole checks a role's spec: its run folder under the run root, a
// routed space with its channel and nothing a spawn or a machine is given, a command
// and an environment of plain names and values, and its role's leaf.
func (s Spec) validateRole() error {
	if !cgroup.ValidRoleName(s.Role) {
		return fmt.Errorf("role %q", s.Role)
	}
	if !filepath.IsAbs(s.HomeRoot) || filepath.Clean(s.HomeRoot) != s.HomeRoot || s.Home != filepath.Join(s.HomeRoot, s.Role) {
		return fmt.Errorf("the run folder %q is not %s under the run root %q", s.Home, s.Role, s.HomeRoot)
	}
	if s.Kept || s.Terminal || !s.Control || s.Reach != pool.ReachRouted || s.Limits != (protocol.Limits{}) || s.Packs != "" {
		return errors.New("a role's space is routed, holds its channel, and has no kept home, terminal, limits or packs of its own")
	}
	if s.Machine != "" || s.Disk != "" || s.Save+s.SaveAt+s.Resume+s.ResumeAt != "" {
		return errors.New("a role's space is given nothing of a machine's: no device, disk or checkpoint folder")
	}
	if err := protocol.ValidateCommand(s.Argv, nil); err != nil {
		return err
	}
	for name, value := range s.Env {
		if name == "" || strings.ContainsAny(name, "=\x00") || strings.ContainsRune(value, 0) {
			return fmt.Errorf("env %q is not a plain name and value", name)
		}
	}
	if s.Cgroup != cgroup.RoleLeaf(s.Role) {
		return fmt.Errorf("cgroup %q is not role %s's leaf", s.Cgroup, s.Role)
	}
	return nil
}

// SeenHome is where the space sees Home. A kept one is on its person's disk
// directly under the kept root there, <kept root>/<a>/programs/<id>, whichever
// home's folder the host has the disk in: what a program wrote down of where it
// lives names no home, and stays true wherever that is.
func (s Spec) SeenHome() string {
	if !s.Kept {
		return s.Home
	}
	return filepath.Join(s.KeptRoot, strings.TrimPrefix(s.Home, s.HomeRoot))
}

// SearchPath is the spawn's PATH. A kept program's is CyfrBin, then its
// home's .local/bin, then the work folder's, where what the person installs
// goes for every program of theirs, then Path; one that is Apart has no work
// folder. A role's is its own environment's; every other spawn's is Path.
func (s Spec) SearchPath() string {
	if s.Role != "" {
		return s.Env["PATH"]
	}
	if !s.Kept {
		return Path
	}
	dirs := []string{CyfrBin, filepath.Join(s.SeenHome(), ".local", "bin")}
	if !s.Apart {
		dirs = append(dirs, filepath.Join(home.WorkPath, ".local", "bin"))
	}
	return strings.Join(append(dirs, Path), ":")
}

// Environ is the complete environment of the spawned process: HOME, USER,
// LOGNAME, TMPDIR (the space's /tmp) and PATH (SearchPath), then the spec's
// own variables, sorted by name. A kept program is also given npm's prefix
// and XDG_BIN_HOME in the work folder's .local, so what it installs lands
// on the PATH of every program of the person, unless its own variables name
// them. For one that is Apart both are in its own home. Nothing is inherited.
func (s Spec) Environ() []string {
	var env []string
	if s.Role == "" {
		env = []string{
			"HOME=" + s.SeenHome(),
			"LOGNAME=" + s.User,
			"PATH=" + s.SearchPath(),
			"TMPDIR=/tmp",
			"USER=" + s.User,
		}
	}
	own := make(map[string]string, len(s.Env)+2)
	if s.Kept {
		local := filepath.Join(home.WorkPath, ".local")
		if s.Apart {
			local = filepath.Join(s.SeenHome(), ".local")
		}
		own["NPM_CONFIG_PREFIX"] = local
		own["XDG_BIN_HOME"] = filepath.Join(local, "bin")
	}
	for name, value := range s.Env {
		own[name] = value
	}
	names := make([]string, 0, len(own))
	for name := range own {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		env = append(env, name+"="+own[name])
	}
	return env
}

// LookPath resolves the command's name the way a shell would with the
// spawn's SearchPath: a name containing a slash is used as given,
// otherwise the first executable regular file named file in one of its
// directories.
func (s Spec) LookPath(file string) (string, error) {
	if strings.Contains(file, "/") {
		return file, nil
	}
	for _, dir := range filepath.SplitList(s.SearchPath()) {
		candidate := filepath.Join(dir, file)
		info, err := os.Stat(candidate)
		if err == nil && info.Mode().IsRegular() && info.Mode()&0o111 != 0 {
			return candidate, nil
		}
	}
	return "", fmt.Errorf("%s: %w", file, fs.ErrNotExist)
}
