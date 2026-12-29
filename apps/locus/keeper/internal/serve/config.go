// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package serve is `cyfr-locus serve`: it checks its own privileges, starts
// a process for each role whose key it is given, and for the one that serves
// homes where it is given their folder, each in a space of its own
// with a socketpair on fd 3, and answers each role's requests (package
// protocol) on that role's channel by starting, signalling and retiring
// processes under the uids of that role's pool.
package serve

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"math"
	"math/big"
	"net/netip"
	"os/user"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/cgroup"
	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/pool"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/residue"
	"github.com/cyfr/locus/keeper/internal/stage"
	"github.com/cyfr/locus/keeper/internal/vm"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
)

// Config is the parsed command line.
type Config struct {
	Pools []pool.Spec
	Roles []RoleSpec
	// HomeRoot holds a folder of each role's spawns' homes, named for the
	// role.
	HomeRoot string
	// Command is what every role process but a self role's runs, in its own
	// environment; nil when every role is a self role.
	Command []string
	// Kept is the kept-homes root and uid range, nil for a keeper that
	// keeps no homes.
	Kept *home.Kept
	// Locus is the folder this Locus has with the homes it runs for
	// (package locushomes), "" for a keeper none of whose roles serves
	// homes. The keeper alone reads it: no space has it.
	Locus locushomes.Folder
	// Guard is the socket of the island's egress guard's control (package
	// guard), which routes every role's space.
	Guard string
	// Resolver is the resolver a routed spawn's hosts are asked of, an
	// IPv4 address and port in their one form, "" for this network
	// namespace's own (Docker's in the container). A person's VM's keeper
	// is given the host's guard's (guard.MachineNames): its namespace has
	// none, and the 127.0.0.11 its spaces read is their own name sockets'.
	Resolver string
	// Memory is what the pool is sized from, in bytes, in place of the
	// machine's own MemTotal and limit; 0 is those. A person's VM's keeper
	// is given it: its machine grows to that memory, which is the one
	// person's, so any session of theirs may hold all its pool.
	Memory uint64
	// Checkpoints is the encrypted volume a person's VM left alone is saved on
	// (package checkpoint), "" for none.
	Checkpoints string
}

// RoleSpec is one --role: a process the keeper starts when its key is set,
// or, for the one that serves homes (Homes, from --homes), when the homes'
// folder is there, under its own uid, which is its gid, listening on its port in its space,
// whose spawns draw from its one pool. Private gives its route the guard's
// private reach; Kept makes it the one role whose sessions keep homes;
// Floor the one role whose runners the warm floor keeps, whose spawns'
// groups are in work beside rest (package cgroup). Self, from
// --self-role, makes its process the keeper's own executable as `role
// NAME` (RoleArgv).
type RoleSpec struct {
	Name    string
	UID     int
	Port    uint16
	Pool    string
	Private bool
	Kept    bool
	Floor   bool
	Self    bool
	Homes   bool
}

// KeyEnv is the variable of the key of a role that has one: the keeper
// starts it only when its environment holds it, not empty.
func (r RoleSpec) KeyEnv() string { return r.envPrefix() + "KEY" }

// envPrefix is the prefix of every variable of the role's.
func (r RoleSpec) envPrefix() string { return "LOCUS_" + strings.ToUpper(r.Name) + "_" }

// User is the role's user name.
func (r RoleSpec) User() string { return "locus-" + r.Name }

// ParseRole parses `<name>:<uid>:<port>:<pool>[:private][:kept|:floor]`.
// The name is a role's (cgroup.ValidRoleName) and none of `log`, whose
// variables are every role's, `core`, `service` and `checkpoint`, whose would be
// the keeper's LOCUS_CORE_RESERVE_BYTES, LOCUS_SERVICE_BYTES and
// LOCUS_CHECKPOINT_DIR; the uid is not
// root's and the port is 1..65535.
func ParseRole(value string) (RoleSpec, error) {
	fields := strings.Split(value, ":")
	bad := func(why string) (RoleSpec, error) {
		return RoleSpec{}, fmt.Errorf("role %q: %s; want <name>:<uid>:<port>:<pool>[:private][:kept|:floor]", value, why)
	}
	if len(fields) < 4 || len(fields) > 7 {
		return bad("four to seven fields")
	}
	r := RoleSpec{Name: fields[0], Pool: fields[3]}
	if !cgroup.ValidRoleName(r.Name) || r.Name == "log" || r.Name == "core" || r.Name == "service" || r.Name == "checkpoint" {
		return bad("its name is a lowercase letter, then lowercase letters and digits, and not log, core, service, checkpoint, keeper or rest")
	}
	uid, err := parseID(fields[1])
	if err != nil || uid == 0 {
		return bad("its uid is a non-root id")
	}
	r.UID = uid
	port, err := strconv.ParseUint(fields[2], 10, 16)
	if err != nil || port == 0 || fields[2] != strconv.FormatUint(port, 10) {
		return bad("its port is 1..65535")
	}
	r.Port = uint16(port)
	if r.Pool == "" {
		return bad("it names its pool")
	}
	flags := fields[4:]
	for i, f := range flags {
		switch {
		case f == "private" && i == 0 && !r.Private:
			r.Private = true
		// A role keeps homes or the floor, never both: only the floor's role
		// assigns, and only a kept role's spawns bind packs, so no assign
		// can move a place whose spawn binds them.
		case f == "kept" && !r.Kept && !r.Floor:
			r.Kept = true
		case f == "floor" && !r.Floor && !r.Kept:
			r.Floor = true
		default:
			return bad("its flags are private, then kept or floor")
		}
	}
	return r, nil
}

type poolFlags []pool.Spec

func (p *poolFlags) String() string { return fmt.Sprint(*p) }

func (p *poolFlags) Set(value string) error {
	spec, err := pool.ParseSpec(value)
	if err != nil {
		return err
	}
	*p = append(*p, spec)
	return nil
}

type roleFlags []RoleSpec

func (r *roleFlags) String() string { return fmt.Sprint(*r) }

func (r *roleFlags) Set(value string) error {
	spec, err := ParseRole(value)
	if err != nil {
		return err
	}
	*r = append(*r, spec)
	return nil
}

type nameFlags []string

func (n *nameFlags) String() string { return fmt.Sprint(*n) }

func (n *nameFlags) Set(value string) error {
	*n = append(*n, value)
	return nil
}

// Usage is the command line `serve` accepts.
const Usage = "cyfr-locus serve --role <name>:<uid>:<port>:<pool>[:private][:kept] [--role …] [--self-role <name> …] --pool <name>:<first>-<last>:<relay|routed> [--pool …] --home-root <dir> [--kept-homes <dir>:<first>-<last>] [--homes <role>:<dir>] --guard <socket> [--resolver <ipv4>:<port>] [--memory <bytes>] [-- <command> [args…]]"

// ParseArgs parses the arguments after `serve`. Pools and roles may repeat:
// pools with distinct names and disjoint ranges, roles with distinct names,
// uids and ports, each role's uid outside every pool and the kept range,
// and each pool named by exactly one role. At most one role is kept, and it
// names a routed pool; --kept-homes is given exactly when one is. At most
// one role keeps the floor. --homes names the one role that serves homes
// and the clean absolute path of their folder. Each --self-role names a role
// once, and the command after -- is required exactly while a role is no self role.
func ParseArgs(args []string) (Config, error) {
	fs := flag.NewFlagSet("serve", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	var cfg Config
	var pools poolFlags
	var roles roleFlags
	var selfRoles nameFlags
	fs.Var(&roles, "role", "a role process, <name>:<uid>:<port>:<pool>[:private][:kept]")
	fs.Var(&selfRoles, "self-role", "a role whose process is cyfr-locus's own `role <name>`")
	fs.Var(&pools, "pool", "a uid pool and its spaces' reach, <name>:<first>-<last>:<relay|routed>")
	fs.StringVar(&cfg.HomeRoot, "home-root", "", "directory holding a folder of each role's spawns' homes")
	var kept, homes string
	fs.StringVar(&homes, "homes", "", "the role that serves homes and the folder they have their files in, <role>:<dir>")
	fs.StringVar(&kept, "kept-homes", "", "the kept-homes root and the uids its homes own, <dir>:<first>-<last>")
	fs.StringVar(&cfg.Guard, "guard", "", "the socket of the island's egress guard's control")
	fs.StringVar(&cfg.Resolver, "resolver", "", "the resolver a routed spawn's hosts are asked of, <ipv4>:<port>")
	fs.Uint64Var(&cfg.Memory, "memory", 0, "the bytes the pool is sized from on a person's machine, which grows to them")
	if err := fs.Parse(args); err != nil {
		return Config{}, err
	}
	if r := cfg.Resolver; r != "" {
		if ap, err := netip.ParseAddrPort(r); err != nil || !ap.Addr().Is4() || ap.Port() == 0 || ap.String() != r {
			return Config{}, fmt.Errorf("--resolver %q is not <ipv4>:<port> in its one form", r)
		}
	}
	if kept != "" {
		k, err := home.ParseKept(kept)
		if err != nil {
			return Config{}, err
		}
		cfg.Kept = &k
	}
	cfg.Pools = pools
	cfg.Roles = roles
	cfg.Command = fs.Args()
	dashed := len(args) > len(cfg.Command) && args[len(args)-len(cfg.Command)-1] == "--"
	switch {
	case !dashed && len(cfg.Command) > 0:
		return Config{}, errors.New("the roles' command must follow --")
	case !dashed:
		cfg.Command = nil
	case len(cfg.Command) == 0 || cfg.Command[0] == "":
		return Config{}, errors.New("the roles' command is required after --")
	}
	for i, name := range selfRoles {
		at := slices.IndexFunc(cfg.Roles, func(r RoleSpec) bool { return r.Name == name })
		switch {
		case slices.Contains(selfRoles[:i], name):
			return Config{}, fmt.Errorf("--self-role %s is named twice", name)
		case at < 0:
			return Config{}, fmt.Errorf("--self-role %s names no --role", name)
		}
		cfg.Roles[at].Self = true
	}
	if homes != "" {
		name, dir, _ := strings.Cut(homes, ":")
		at := slices.IndexFunc(cfg.Roles, func(r RoleSpec) bool { return r.Name == name })
		switch {
		case at < 0:
			return Config{}, fmt.Errorf("--homes %q names no --role", homes)
		case !filepath.IsAbs(dir) || filepath.Clean(dir) != dir || dir == "/":
			return Config{}, fmt.Errorf("--homes %q names no folder by a clean absolute path", homes)
		}
		cfg.Roles[at].Homes, cfg.Locus = true, locushomes.Folder(dir)
	}

	if len(cfg.Pools) == 0 {
		return Config{}, errors.New("at least one --pool is required")
	}
	for i, a := range cfg.Pools {
		for _, b := range cfg.Pools[:i] {
			if a.Name == b.Name {
				return Config{}, fmt.Errorf("pool %s is named twice", a.Name)
			}
			if a.Overlaps(b) {
				return Config{}, fmt.Errorf("pools %s and %s overlap", b.Name, a.Name)
			}
		}
		// A spawn's uid is never a machine's: retiring one ends no other.
		if a.Overlaps(vm.MachineUIDs) {
			return Config{}, fmt.Errorf("pool %s's uids %d-%d overlap the machines' uids %d-%d", a.Name, a.First, a.Last, vm.MachineUIDs.First, vm.MachineUIDs.Last)
		}
	}
	if err := checkRoles(cfg); err != nil {
		return Config{}, err
	}
	if !filepath.IsAbs(cfg.HomeRoot) || filepath.Clean(cfg.HomeRoot) != cfg.HomeRoot {
		return Config{}, errors.New("--home-root must be a clean absolute path")
	}
	if k := cfg.Kept; k != nil {
		for _, p := range cfg.Pools {
			if k.First <= p.Last && p.First <= k.Last {
				return Config{}, fmt.Errorf("the kept-home uids %d-%d overlap pool %s", k.First, k.Last, p.Name)
			}
		}
		// A person's VM runs under their disk's uid, and guest-check's
		// machines under one of the machines' own: the two never meet.
		if m := vm.MachineUIDs; k.First <= m.Last && m.First <= k.Last {
			return Config{}, fmt.Errorf("the kept-home uids %d-%d overlap the machines' uids %d-%d", k.First, k.Last, m.First, m.Last)
		}
		if k.Root == cfg.HomeRoot || strings.HasPrefix(k.Root, cfg.HomeRoot+"/") || strings.HasPrefix(cfg.HomeRoot, k.Root+"/") {
			return Config{}, errors.New("--kept-homes and --home-root must not hold one another")
		}
	}
	if cfg.Guard == "" {
		return Config{}, errors.New("every role's space is routed through its island's guard: --guard is required")
	}
	if !filepath.IsAbs(cfg.Guard) || filepath.Clean(cfg.Guard) != cfg.Guard {
		return Config{}, errors.New("--guard must be a clean absolute path")
	}
	if cfg.Command == nil {
		for _, r := range cfg.Roles {
			if !r.Self {
				return Config{}, fmt.Errorf("role %s is no --self-role, so it runs the roles' command, which must follow --", r.Name)
			}
		}
	}
	return cfg, nil
}

// RoleArgv is the command r's process runs: self, the keeper's own
// executable, as `role NAME` for a self role, and the roles' command for
// any other.
func (c Config) RoleArgv(r RoleSpec, self string) []string {
	if r.Self {
		return []string{self, "role", r.Name}
	}
	return c.Command
}

// checkRoles refuses roles that are not each their own: see ParseArgs.
func checkRoles(cfg Config) error {
	if len(cfg.Roles) == 0 {
		return errors.New("at least one --role is required")
	}
	var kept *RoleSpec
	for i, r := range cfg.Roles {
		for _, other := range cfg.Roles[:i] {
			switch {
			case r.Name == other.Name:
				return fmt.Errorf("role %s is named twice", r.Name)
			case r.UID == other.UID:
				return fmt.Errorf("roles %s and %s share uid %d", other.Name, r.Name, r.UID)
			case r.Port == other.Port:
				return fmt.Errorf("roles %s and %s share port %d", other.Name, r.Name, r.Port)
			case r.Pool == other.Pool:
				return fmt.Errorf("roles %s and %s share pool %s", other.Name, r.Name, r.Pool)
			}
		}
		spec, known := poolOf(cfg.Pools, r.Pool)
		if !known {
			return fmt.Errorf("role %s names pool %s, which no --pool declares", r.Name, r.Pool)
		}
		for _, p := range cfg.Pools {
			if p.Contains(r.UID) {
				return fmt.Errorf("pool %s contains role %s's uid %d", p.Name, r.Name, r.UID)
			}
		}
		if k := cfg.Kept; k != nil && k.Contains(r.UID) {
			return fmt.Errorf("the kept-home uids %d-%d hold role %s's uid %d", k.First, k.Last, r.Name, r.UID)
		}
		if r.Floor {
			for _, other := range cfg.Roles[:i] {
				if other.Floor {
					return fmt.Errorf("roles %s and %s both keep the floor", other.Name, r.Name)
				}
			}
		}
		if r.Kept {
			if kept != nil {
				return fmt.Errorf("roles %s and %s are both kept", kept.Name, r.Name)
			}
			if !spec.Routed() {
				return fmt.Errorf("role %s is kept and its pool %s is not routed: a program's session leaves through its island's guard", r.Name, r.Pool)
			}
			kept = &cfg.Roles[i]
		}
	}
	for _, p := range cfg.Pools {
		if !slices.ContainsFunc(cfg.Roles, func(r RoleSpec) bool { return r.Pool == p.Name }) {
			return fmt.Errorf("pool %s is named by no --role", p.Name)
		}
	}
	switch {
	case kept != nil && cfg.Kept == nil:
		return fmt.Errorf("role %s is kept and no --kept-homes is given", kept.Name)
	case kept == nil && cfg.Kept != nil:
		return errors.New("--kept-homes is given and no role is kept")
	}
	return nil
}

// poolOf is the pool of pools named name.
func poolOf(pools []pool.Spec, name string) (pool.Spec, bool) {
	for _, spec := range pools {
		if spec.Name == name {
			return spec, true
		}
	}
	return pool.Spec{}, false
}

// Routed reports whether some pool is routed.
func (c Config) Routed() bool {
	for _, spec := range c.Pools {
		if spec.Routed() {
			return true
		}
	}
	return false
}

// Account is a resolved user.
type Account struct {
	UID  int
	GID  int
	Name string
	Home string
}

// Lookup resolves users; os/user in production.
type Lookup struct {
	ByName func(name string) (*user.User, error)
	ByID   func(uid string) (*user.User, error)
}

// SystemLookup reads the system user database.
var SystemLookup = Lookup{ByName: user.Lookup, ByID: user.LookupId}

// ResolveAccounts resolves each role's account and every pooled uid. A
// role's account is its uid, as its gid, under its user name (RoleSpec.User):
// a user entry of that uid must say the same. A pooled uid without a user
// entry is named by its number and takes its own number as gid. Every
// pooled gid must be distinct, non-root and no role's, so no spawned
// process shares a group with another or with a role.
func ResolveAccounts(cfg Config, lookup Lookup) ([]Account, map[int]Account, error) {
	roles := make([]Account, len(cfg.Roles))
	roleGIDs := map[int]string{}
	for i, r := range cfg.Roles {
		acct := Account{UID: r.UID, GID: r.UID, Name: r.User()}
		if u, err := lookup.ByID(strconv.Itoa(r.UID)); err == nil {
			found, err := toAccount(u)
			if err != nil {
				return nil, nil, fmt.Errorf("role %s's uid %d: %w", r.Name, r.UID, err)
			}
			if found.Name != acct.Name || found.GID != acct.GID {
				return nil, nil, fmt.Errorf("role %s's uid %d is the user %s of gid %d, not %s of gid %d", r.Name, r.UID, found.Name, found.GID, acct.Name, acct.GID)
			}
		}
		roles[i] = acct
		roleGIDs[acct.GID] = r.Name
	}

	accounts := map[int]Account{}
	gids := map[int]int{}
	for _, spec := range cfg.Pools {
		for uid := spec.First; uid <= spec.Last; uid++ {
			acct := Account{UID: uid, GID: uid, Name: strconv.Itoa(uid)}
			if u, err := lookup.ByID(strconv.Itoa(uid)); err == nil {
				if acct, err = toAccount(u); err != nil {
					return nil, nil, fmt.Errorf("uid %d: %w", uid, err)
				}
			}
			if role, taken := roleGIDs[acct.GID]; acct.GID == 0 || taken {
				return nil, nil, fmt.Errorf("uid %d has gid %d, which is root's or role %s's", uid, acct.GID, role)
			}
			if other, taken := gids[acct.GID]; taken {
				return nil, nil, fmt.Errorf("uids %d and %d share gid %d", other, uid, acct.GID)
			}
			gids[acct.GID] = uid
			accounts[uid] = acct
		}
	}
	if k := cfg.Kept; k != nil {
		if err := checkKeptUIDs(*k, roleGIDs, gids, lookup); err != nil {
			return nil, nil, err
		}
	}
	return roles, accounts, nil
}

// KeptAccount is the account a disk's uid runs as: no user entry, its own
// number as its name and as its gid.
func KeptAccount(uid int) Account {
	return Account{UID: uid, GID: uid, Name: strconv.Itoa(uid)}
}

// checkKeptUIDs refuses a kept-home range that holds a role's gid, a pooled
// gid, or a uid with a user entry: a disk's uid runs as KeptAccount, so
// its gid is its own number, which no other account may hold.
func checkKeptUIDs(k home.Kept, roleGIDs map[int]string, poolGIDs map[int]int, lookup Lookup) error {
	for gid, role := range roleGIDs {
		if k.Contains(gid) {
			return fmt.Errorf("the kept-home uids %d-%d hold role %s's gid %d", k.First, k.Last, role, gid)
		}
	}
	for gid := range poolGIDs {
		if k.Contains(gid) {
			return fmt.Errorf("the kept-home uids %d-%d hold the pooled gid %d", k.First, k.Last, gid)
		}
	}
	for uid := k.First; uid <= k.Last; uid++ {
		if _, err := lookup.ByID(strconv.Itoa(uid)); err == nil {
			return fmt.Errorf("kept-home uid %d has a user entry; the range must lie outside the user database", uid)
		}
	}
	return nil
}

// toAccount refuses a record whose uid or gid is not a Linux id, 0 to
// (uid_t)-2: the launchers narrow an Account's ids into a uint32 process
// credential, so a larger value would run as an id no policy here checked,
// and (uid_t)-1 means "unchanged" to setresuid and setresgid.
func toAccount(u *user.User) (Account, error) {
	uid, err := parseID(u.Uid)
	if err != nil {
		return Account{}, fmt.Errorf("uid %w", err)
	}
	gid, err := parseID(u.Gid)
	if err != nil {
		return Account{}, fmt.Errorf("gid %w", err)
	}
	return Account{UID: uid, GID: gid, Name: u.Username, Home: u.HomeDir}, nil
}

// int holds every id parseID answers: this constant does not compile where
// it cannot (a 32-bit build), so no build converts an id into a wrapped int.
const _ = uint(math.MaxInt - protocol.MaxUID)

func parseID(s string) (int, error) {
	n, err := strconv.ParseUint(s, 10, 32)
	if err != nil || n > protocol.MaxUID {
		return 0, fmt.Errorf("%q is not an id from 0 to %d", s, uint64(protocol.MaxUID))
	}
	// n is at most protocol.MaxUID, which int holds (the constant above).
	return int(n), nil
}

// EnvPrefix is the prefix of the keeper's own variable names.
const EnvPrefix = "KEEPER_"

// DeclaredEnv are the KEEPER_ names the keeper knows: ChannelEnv and
// RunDirEnv, which it sets for each role; an inherited value is replaced,
// never read (RoleEnviron).
var DeclaredEnv = []string{protocol.ChannelEnv, protocol.RunDirEnv}

// CheckEnviron is the one reader of the keeper's KEEPER_ environment: it
// refuses every KEEPER_ name DeclaredEnv does not hold, naming each, so a
// misspelled or retired setting stops the start instead of being ignored.
// The error never carries a value.
func CheckEnviron(environ []string) error {
	var unknown []string
	for _, kv := range environ {
		name, _, _ := strings.Cut(kv, "=")
		if strings.HasPrefix(name, EnvPrefix) && !slices.Contains(DeclaredEnv, name) {
			unknown = append(unknown, name)
		}
	}
	if len(unknown) == 0 {
		return nil
	}
	slices.Sort(unknown)
	return fmt.Errorf("%s: not a variable cyfr-locus reads (it knows %s)",
		strings.Join(slices.Compact(unknown), ", "), strings.Join(DeclaredEnv, ", "))
}

// imageEnv are the image's locale and toolchain variables every role
// process is given as the keeper has them: rustup and cargo find the
// image's toolchains by RUSTUP_HOME and CARGO_HOME, and a role's HOME is
// its run folder, which holds none.
var imageEnv = []string{"LANG", "LANGUAGE", "LC_ALL", "PATH", "RUSTUP_HOME", "CARGO_HOME"}

// cpuLimitEnv and runnerProcessorsEnv are the keeper's alone: a role's
// processors, and the floor's role's runners' each, which their groups hold
// and the role never reads.
const (
	cpuLimitEnv         = "CPU_LIMIT"
	runnerProcessorsEnv = "RUNNER_PROCESSORS"
)

// RoleEnviron is a role process's whole environment, built from nothing:
// imageEnv's variables as environ has them, every variable of the role's
// own (LOCUS_<NAME>_…, its key among them where it has one) but its processors and, for the
// floor's role, its runners', every LOCUS_LOG_ variable, HOME naming its
// run folder, ChannelEnv naming its channel socket and RunDirEnv its run
// folder. No other role's variable reaches it.
func RoleEnviron(environ []string, r RoleSpec, runDir, channel string) map[string]string {
	env := map[string]string{}
	for _, kv := range environ {
		name, value, _ := strings.Cut(kv, "=")
		own, isOwn := strings.CutPrefix(name, r.envPrefix())
		switch {
		case slices.Contains(imageEnv, name), strings.HasPrefix(name, "LOCUS_LOG_"):
		case isOwn && own != cpuLimitEnv && (own != runnerProcessorsEnv || !r.Floor):
		default:
			continue
		}
		env[name] = value
	}
	env["HOME"] = runDir
	env[protocol.ChannelEnv] = channel
	env[protocol.RunDirEnv] = runDir
	return env
}

// Starts reports whether the keeper starts r: the role that serves homes
// where their folder is there, and any other where environ holds its key,
// not empty.
func (c Config) Starts(environ []string, r RoleSpec) bool {
	if r.Homes {
		return c.Locus.Serves()
	}
	for _, kv := range environ {
		if name, value, _ := strings.Cut(kv, "="); name == r.KeyEnv() && value != "" {
			return true
		}
	}
	return false
}

var (
	cpusPattern = regexp.MustCompile(`^[0-9]+(?:\.[0-9]+)?$`)
)

// RoleCPU reads the role's processors from environ, as Compose reads a
// container's: LOCUS_<NAME>_CPU_LIMIT, a number of processors such as 2 or
// 0.5, at least two hundredths of one, answered in microseconds of every
// cgroup.CPUPeriod: the role's service and its work each take half of the
// least, and the kernel takes no cpu.max quota under 1000 microseconds. Absent or empty is no bound, zero; anything else is
// refused by its name, never its value.
func RoleCPU(environ []string, r RoleSpec) (uint64, error) {
	var quota uint64
	for _, kv := range environ {
		name, value, _ := strings.Cut(kv, "=")
		if value == "" || name != r.envPrefix()+cpuLimitEnv {
			continue
		}
		cpus, ok := new(big.Rat), cpusPattern.MatchString(value)
		if ok {
			_, ok = cpus.SetString(value)
		}
		q := new(big.Rat)
		if ok {
			q.Mul(cpus, new(big.Rat).SetInt64(cgroup.CPUPeriod))
			ok = q.IsInt() && q.Num().IsUint64() && q.Num().Uint64() >= 2*cgroup.CPUPeriod/100
		}
		if !ok {
			return 0, fmt.Errorf("%s is not a number of processors of at least 0.02 in hundred-thousandths, such as 2 or 0.5", name)
		}
		quota = q.Num().Uint64()
	}
	return quota, nil
}

// RunnerProcessors reads the processors of each runner of the floor's role
// r from environ: LOCUS_<NAME>_RUNNER_PROCESSORS, a whole number from 1 to
// the ceiling, the lesser of the machine's processors and those the role's
// work holds (workCPU, in microseconds of every cgroup.CPUPeriod, 0 for no
// bound) rounded down, never under 1. The runner's threads follow its
// quota, so a whole number is all it can use. Absent or empty is the
// class's own (admission.Processors). Anything else is refused by its name,
// the ceiling and its two terms, never its value.
func RunnerProcessors(environ []string, r RoleSpec, workCPU uint64, machine int) (uint64, error) {
	ceiling := uint64(max(machine, 1))
	if workCPU > 0 {
		ceiling = max(min(ceiling, workCPU/cgroup.CPUPeriod), 1)
	}
	name := r.envPrefix() + runnerProcessorsEnv
	processors := admission.Processors[admission.Runner]
	for _, kv := range environ {
		key, value, _ := strings.Cut(kv, "=")
		if value == "" || key != name {
			continue
		}
		n, err := strconv.ParseUint(value, 10, 64)
		if err != nil || value != strconv.FormatUint(n, 10) || n < 1 || n > ceiling {
			processors := fmt.Sprintf("%d processors", machine)
			if machine == 1 {
				processors = "1 processor"
			}
			terms := fmt.Sprintf("the lesser of this machine's %s and the %s %s holds for %s's work, rounded down, at least 1",
				processors, strconv.FormatFloat(float64(workCPU)/cgroup.CPUPeriod, 'f', -1, 64), r.envPrefix()+cpuLimitEnv, r.Name)
			if workCPU == 0 {
				terms = fmt.Sprintf("this machine's %s, since %s sets %s's work no bound", processors, r.envPrefix()+cpuLimitEnv, r.Name)
			}
			return 0, fmt.Errorf("%s is not a whole number from 1 to %d, the processors a runner may have here: %s", name, ceiling, terms)
		}
		processors = n
	}
	return processors, nil
}

// The pool's two numbers, the keeper's alone (no role reads them): the
// memory kept for core beside Locus, or for the host itself, and the
// services' share, each a count of bytes. Absent or empty is 0.
const (
	ReserveEnv = "LOCUS_CORE_RESERVE_BYTES"
	ShareEnv   = "LOCUS_SERVICE_BYTES"
)

// PoolMemory reads the reserve and the share from environ: each a decimal
// count of bytes, absent or empty 0, anything else refused by its name.
func PoolMemory(environ []string) (reserve, share uint64, err error) {
	for _, kv := range environ {
		name, value, _ := strings.Cut(kv, "=")
		if value == "" || (name != ReserveEnv && name != ShareEnv) {
			continue
		}
		bytes, perr := strconv.ParseUint(value, 10, 64)
		if perr != nil || value != strconv.FormatUint(bytes, 10) || bytes > 1<<50 {
			return 0, 0, fmt.Errorf("%s is not a count of bytes, such as 2415919104", name)
		}
		if name == ReserveEnv {
			reserve = bytes
		} else {
			share = bytes
		}
	}
	return reserve, share, nil
}

// CheckpointEnv names the folder the operator mounted an encrypted volume at,
// where a person's VM left alone is saved: the keeper's alone, as its two
// numbers are.
const CheckpointEnv = "LOCUS_CHECKPOINT_DIR"

// CheckpointDir reads it from environ: an absolute path in its one form, in a
// folder of the container that no space is given a part of (stage.Covered);
// absent or empty is none.
func CheckpointDir(environ []string) (string, error) {
	dir := ""
	for _, kv := range environ {
		if name, value, _ := strings.Cut(kv, "="); name == CheckpointEnv {
			dir = value
		}
	}
	if dir != "" && (filepath.Clean(dir) != dir || !stage.Covered(dir)) {
		return "", fmt.Errorf("%s is not the path of a folder no space sees, such as /var/lib/cyfr/checkpoints", CheckpointEnv)
	}
	return dir, nil
}

// PoolAccounts is the set of pooled uids and gids.
func PoolAccounts(accounts map[int]Account) residue.Accounts {
	set := residue.Accounts{UIDs: map[int]bool{}, GIDs: map[int]bool{}}
	for uid, acct := range accounts {
		set.UIDs[uid] = true
		set.GIDs[acct.GID] = true
	}
	return set
}
