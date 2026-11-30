// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
	"os/user"
	"reflect"
	"strconv"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/pool"
)

// theRoles is the image's command line, before its pools.
const theRoles = "--role runtime:10011:4200:runner:private:floor --role builds:10012:4100:build --role backends:10013:4101:backends:kept " +
	"--pool runner:30101-30108:relay --pool build:30001-30016:routed --pool backends:20001-20032:routed " +
	"--home-root /var/lib/locus/homes --kept-homes /var/lib/locus/kept:40001-49999 --guard /run/g/guard.sock"

func TestParseArgs(t *testing.T) {
	cfg, err := ParseArgs(strings.Fields(theRoles + " -- /app/bin/locus start"))
	if err != nil {
		t.Fatal(err)
	}
	want := Config{
		Pools: []pool.Spec{
			{Name: "runner", First: 30101, Last: 30108, Reach: pool.ReachRelay},
			{Name: "build", First: 30001, Last: 30016, Reach: pool.ReachRouted},
			{Name: "backends", First: 20001, Last: 20032, Reach: pool.ReachRouted},
		},
		Roles: []RoleSpec{
			{Name: "runtime", UID: 10011, Port: 4200, Pool: "runner", Private: true, Floor: true},
			{Name: "builds", UID: 10012, Port: 4100, Pool: "build"},
			{Name: "backends", UID: 10013, Port: 4101, Pool: "backends", Kept: true},
		},
		HomeRoot: "/var/lib/locus/homes",
		Command:  []string{"/app/bin/locus", "start"},
		Kept:     &home.Kept{Root: "/var/lib/locus/kept", First: 40001, Last: 49999},
		Guard:    "/run/g/guard.sock",
	}
	if !reflect.DeepEqual(cfg, want) {
		t.Fatalf("config %+v", cfg)
	}
	if cfg.Roles[1].KeyEnv() != "LOCUS_BUILDS_KEY" || cfg.Roles[1].User() != "locus-builds" {
		t.Fatalf("role builds: key %s, user %s", cfg.Roles[1].KeyEnv(), cfg.Roles[1].User())
	}

	one, err := ParseArgs(strings.Fields("--role a:100:4000:p --pool p:200-299:relay --home-root /h --guard /g -- run --flag"))
	if err != nil || len(one.Roles) != 1 || one.Kept != nil || !reflect.DeepEqual(one.Command, []string{"run", "--flag"}) {
		t.Fatalf("one role: %+v %v", one, err)
	}
	if one.Routed() || !cfg.Routed() {
		t.Fatal("Routed does not say whether some pool is routed")
	}
}

// A role --self-role names runs the keeper's own executable as `role
// NAME`, and every other role the command after --; with every role named
// no command is needed, and a role left with neither is refused.
func TestASelfRoleRunsTheKeepersOwnExecutableAndTheOthersTheCommand(t *testing.T) {
	cfg, err := ParseArgs(strings.Fields(theRoles + " --self-role runtime -- /app/bin/locus start"))
	if err != nil {
		t.Fatal(err)
	}
	for i, want := range [][]string{
		{"/usr/local/bin/cyfr-locus", "role", "runtime"},
		{"/app/bin/locus", "start"},
		{"/app/bin/locus", "start"},
	} {
		if got := cfg.RoleArgv(cfg.Roles[i], "/usr/local/bin/cyfr-locus"); !reflect.DeepEqual(got, want) || cfg.Roles[i].Self != (i == 0) {
			t.Errorf("role %s (self %t) runs %q, want %q", cfg.Roles[i].Name, cfg.Roles[i].Self, got, want)
		}
	}

	all, err := ParseArgs(strings.Fields(theRoles + " --self-role runtime --self-role builds --self-role backends"))
	if err != nil {
		t.Fatal(err)
	}
	if all.Command != nil {
		t.Errorf("every role a self role, the command is %q", all.Command)
	}
	for _, r := range all.Roles {
		if got, want := all.RoleArgv(r, "/k"), []string{"/k", "role", r.Name}; !r.Self || !reflect.DeepEqual(got, want) {
			t.Errorf("role %s (self %t) runs %q, want %q", r.Name, r.Self, got, want)
		}
	}

	for args, why := range map[string]string{
		theRoles + " --self-role runtime":                                  "role builds is no --self-role, so it runs the roles' command, which must follow --",
		theRoles:                                                           "role runtime is no --self-role, so it runs the roles' command, which must follow --",
		theRoles + " --self-role runtime --":                               "the roles' command is required after --",
		theRoles + " --self-role runtime run":                              "the roles' command must follow --",
		theRoles + " --self-role guest -- run":                             "--self-role guest names no --role",
		theRoles + " --self-role runtime --self-role runtime -- run":       "--self-role runtime is named twice",
		theRoles + " --self-role runtime --self-role builds --self-role x": "--self-role x names no --role",
	} {
		if _, err := ParseArgs(strings.Fields(args)); err == nil || err.Error() != why {
			t.Errorf("%q: %v, want %q", args, err, why)
		}
	}
}

func TestParseRoleRefusals(t *testing.T) {
	for _, value := range []string{
		"a:100:4000", "a:100:4000:p:private:kept:x", "A:100:4000:p", "a_b:100:4000:p", "log:100:4000:p", "1a:100:4000:p",
		"a:0:4000:p", "a:-1:4000:p", "a:4294967295:4000:p", "a:x:4000:p", "a:100:0:p", "a:100:65536:p", "a:100:04000:p",
		"a:100:4000:", "a:100:4000:p:kept:private", "a:100:4000:p:private:private", "a:100:4000:p:kept:kept", "a:100:4000:p:shared",
		"keeper:100:4000:p", "rest:100:4000:p", "core:100:4000:p", "service:100:4000:p", "a:100:4000:p:floor:kept", "a:100:4000:p:floor:floor", "a:100:4000:p:floor:private",
		"a:100:4000:p:private:kept:floor:x", "a:100:4000:p:kept:floor", "a:100:4000:p:private:kept:floor",
	} {
		if r, err := ParseRole(value); err == nil {
			t.Errorf("role %q accepted as %+v", value, r)
		}
	}
}

func TestParseArgsRefusals(t *testing.T) {
	const pools = " --pool p:200-299:routed --pool q:300-399:relay --home-root /h --guard /g"
	for _, args := range []string{
		"--home-root /h --guard /g -- run",
		"--role a:100:4000:p --role b:101:4009:q --home-root /h --guard /g -- run",
		"--role a:100:4000:p --role b:101:4009:q --pool p:200-299:relay --pool q:300-399:relay --guard /g -- run",
		"--role a:100:4000:p --role b:101:4009:q --pool p:200-299:relay --pool q:300-399:relay --home-root h --guard /g -- run",
		"--role a:100:4000:p --role b:101:4009:q --pool p:200-299:relay --pool q:300-399:relay --home-root /h/ --guard /g -- run",
		"--role a:100:4000:p --role b:101:4009:q" + pools + " --",
		"--role a:100:4000:p --role b:101:4009:q" + pools + " run",
		"--role a:100:4000:p --role b:101:4009:q" + pools + " --unknown x -- run",
		"--role a:100:4000:p --role b:101:4009:q --pool p:200-299:relay --pool p:300-399:relay --home-root /h --guard /g -- run",
		"--role a:100:4000:p --role b:101:4009:q --pool p:200-299:relay --pool q:250-399:relay --home-root /h --guard /g -- run",
		"--role a:100:4000:p --role b:101:4009:q --pool p:0-199:relay --pool q:300-399:relay --home-root /h --guard /g -- run",
		"--role a:100:4000:p --role b:101:4009:q --pool p:200-299 --pool q:300-399:relay --home-root /h --guard /g -- run",
		// Every role's space is routed: the guard is required.
		"--role a:100:4000:p --role b:101:4009:q --pool p:200-299:routed --pool q:300-399:relay --home-root /h -- run",
		"--role a:100:4000:p --role b:101:4009:q --pool p:200-299:routed --pool q:300-399:relay --home-root /h --guard g -- run",
		// The roles are each their own.
		"--pool p:200-299:routed --home-root /h --guard /g -- run",
		"--role a:100:4000:p --role a:101:4009:q" + pools + " -- run",
		"--role a:100:4000:p --role b:100:4009:q" + pools + " -- run",
		"--role a:100:4000:p --role b:101:4000:q" + pools + " -- run",
		"--role a:100:4000:p --role b:101:4009:p" + pools + " -- run",
		"--role a:100:4000:p --role b:101:4009:r" + pools + " -- run",
		"--role a:100:4000:p" + pools + " -- run",
		"--role a:250:4000:p --role b:101:4009:q" + pools + " -- run",
		"--role a:100:4000:p --role b:301:4009:q" + pools + " -- run",
		// Kept on one role of a routed pool, with --kept-homes, and its
		// range holds no role's uid.
		"--role a:100:4000:p:kept --role b:101:4009:q:kept" + pools + " --kept-homes /k:400-499 -- run",
		"--role a:100:4000:p --role b:101:4009:q:kept" + pools + " --kept-homes /k:400-499 -- run",
		"--role a:100:4000:p:kept --role b:101:4009:q" + pools + " -- run",
		"--role a:100:4000:p --role b:101:4009:q" + pools + " --kept-homes /k:400-499 -- run",
		"--role a:450:4000:p:kept --role b:101:4009:q" + pools + " --kept-homes /k:400-499 -- run",
		// One role keeps the floor at most.
		"--role a:100:4000:p:floor --role b:101:4009:q:floor" + pools + " -- run",
	} {
		if _, err := ParseArgs(strings.Fields(args)); err == nil {
			t.Errorf("%q accepted", args)
		}
	}
}

func fakeLookup(users ...user.User) Lookup {
	return Lookup{
		ByName: func(name string) (*user.User, error) {
			for i := range users {
				if users[i].Username == name {
					return &users[i], nil
				}
			}
			return nil, user.UnknownUserError(name)
		},
		ByID: func(uid string) (*user.User, error) {
			for i := range users {
				if users[i].Uid == uid {
					return &users[i], nil
				}
			}
			n, _ := strconv.Atoi(uid)
			return nil, user.UnknownUserIdError(n)
		},
	}
}

func poolUser(uid int, gid int) user.User {
	name := "cyfr-b" + strconv.Itoa(uid)
	return user.User{Uid: strconv.Itoa(uid), Gid: strconv.Itoa(gid), Username: name, HomeDir: "/nonexistent"}
}

// roleUser is the image's user entry of a role.
func roleUser(name string, uid int) user.User {
	return user.User{Uid: strconv.Itoa(uid), Gid: strconv.Itoa(uid), Username: "locus-" + name, HomeDir: "/nonexistent"}
}

var twoRoles = []RoleSpec{{Name: "runtime", UID: 10011, Pool: "runner"}, {Name: "backends", UID: 10013, Pool: "backends"}}

func TestResolveAccounts(t *testing.T) {
	cfg := Config{Pools: []pool.Spec{{Name: "backends", First: 20001, Last: 20003}}, Roles: twoRoles}
	roles, accounts, err := ResolveAccounts(cfg, fakeLookup(roleUser("runtime", 10011), poolUser(20001, 20001), poolUser(20002, 20002)))
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(roles, []Account{{UID: 10011, GID: 10011, Name: "locus-runtime"}, {UID: 10013, GID: 10013, Name: "locus-backends"}}) {
		t.Fatalf("roles %+v", roles)
	}
	if accounts[20001].Name != "cyfr-b20001" || accounts[20002].GID != 20002 {
		t.Fatalf("named accounts %+v", accounts)
	}
	if accounts[20003] != (Account{UID: 20003, GID: 20003, Name: "20003"}) {
		t.Fatalf("an unnamed pool uid resolved to %+v", accounts[20003])
	}
}

func TestResolveAccountsRefusesSharedOrPrivilegedIdentities(t *testing.T) {
	cfg := Config{Pools: []pool.Spec{{Name: "backends", First: 20001, Last: 20002}}, Roles: twoRoles}
	cases := map[string][]user.User{
		"a role's uid under another name": {{Uid: "10011", Gid: "10011", Username: "locus"}},
		"a role's uid in another group":   {{Uid: "10011", Gid: "10001", Username: "locus-runtime"}},
		"pool uid in group 0":             {poolUser(20001, 0)},
		"pool uid in a role's group":      {poolUser(20001, 10013)},
		"two pool uids share a group":     {poolUser(20001, 20002)},
	}
	for name, users := range cases {
		if _, _, err := ResolveAccounts(cfg, fakeLookup(users...)); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

// A role's environment is built from nothing: its own variables but its
// processors, the log's, the image's locale and release variables, and what
// the keeper sets, its channel and run folder; never another role's.
func TestRoleEnvironHoldsTheRolesOwnAndNothingOfAnothers(t *testing.T) {
	environ := []string{
		"PATH=/usr/bin", "HOME=/root", "USER=root", "LANG=C.UTF-8", "LC_ALL=C.UTF-8", "LANGUAGE=en", "ELIXIR_ERL_OPTIONS=+fnu",
		"RELEASE_DISTRIBUTION=none", "RELEASE_TMP=/tmp", "HOSTNAME=locus", "CYFR_LOG_FORMAT=json",
		"RUSTUP_HOME=/usr/local/rustup", "CARGO_HOME=/usr/local/cargo",
		"LOCUS_RUNTIME_KEY=rk", "LOCUS_RUNTIME_PORT=4200", "LOCUS_RUNTIME_CPU_LIMIT=4",
		"LOCUS_BUILDS_KEY=bk", "LOCUS_BUILDS_CPU_LIMIT=2", "LOCUS_RUNTIMES_KEY=x", "LOCUS_LOG_LEVEL=info",
		"LOCUS_CORE_RESERVE_BYTES=2415919104", "LOCUS_SERVICE_BYTES=838860800",
		"KEEPER_CHANNEL=socket:[1]", "KEEPER_RUN_DIR=/elsewhere",
	}
	got := RoleEnviron(environ, RoleSpec{Name: "runtime"}, "/run/locus/runtime", "socket:[4242]")
	want := map[string]string{
		"PATH": "/usr/bin", "LANG": "C.UTF-8", "LC_ALL": "C.UTF-8", "LANGUAGE": "en", "ELIXIR_ERL_OPTIONS": "+fnu", "RELEASE_DISTRIBUTION": "none",
		"RUSTUP_HOME": "/usr/local/rustup", "CARGO_HOME": "/usr/local/cargo",
		"LOCUS_RUNTIME_KEY": "rk", "LOCUS_RUNTIME_PORT": "4200", "LOCUS_LOG_LEVEL": "info",
		"RELEASE_TMP": "/run/locus/runtime", "HOME": "/run/locus/runtime", "KEEPER_CHANNEL": "socket:[4242]", "KEEPER_RUN_DIR": "/run/locus/runtime",
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("environ %q", got)
	}
}

// A self role is no release: the BEAM's variables and RELEASE_TMP are
// only a role's that runs the roles' command, and the image's locale and
// toolchain variables every role's.
func TestASelfRolesEnvironHoldsNoneOfTheBEAMs(t *testing.T) {
	environ := []string{
		"PATH=/usr/bin", "LANG=C.UTF-8", "LC_ALL=C.UTF-8", "LANGUAGE=en", "ELIXIR_ERL_OPTIONS=+fnu", "RELEASE_DISTRIBUTION=none", "RELEASE_TMP=/tmp",
		"RUSTUP_HOME=/usr/local/rustup", "CARGO_HOME=/usr/local/cargo", "LOCUS_RUNTIME_KEY=rk", "LOCUS_LOG_LEVEL=info",
	}
	got := RoleEnviron(environ, RoleSpec{Name: "runtime", Self: true}, "/run/locus/runtime", "socket:[4242]")
	want := map[string]string{
		"PATH": "/usr/bin", "LANG": "C.UTF-8", "LC_ALL": "C.UTF-8", "LANGUAGE": "en",
		"RUSTUP_HOME": "/usr/local/rustup", "CARGO_HOME": "/usr/local/cargo",
		"LOCUS_RUNTIME_KEY": "rk", "LOCUS_LOG_LEVEL": "info",
		"HOME": "/run/locus/runtime", "KEEPER_CHANNEL": "socket:[4242]", "KEEPER_RUN_DIR": "/run/locus/runtime",
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("environ %q", got)
	}
}

// The floor's role's runners' processors and count are the keeper's alone
// too; any other role's variable of that name is its own, which its release
// refuses.
func TestRoleEnvironHoldsNoRunnersProcessorsOrCountOfTheFloorsRole(t *testing.T) {
	environ := []string{"LOCUS_RUNTIME_KEY=rk", "LOCUS_RUNTIME_RUNNER_PROCESSORS=2", "LOCUS_RUNTIME_RUNNERS=16", "LOCUS_RUNTIME_CPU_LIMIT=4",
		"LOCUS_BUILDS_RUNNER_PROCESSORS=2", "LOCUS_BUILDS_RUNNERS=16"}
	for _, c := range []struct {
		role RoleSpec
		want map[string]string
	}{
		{RoleSpec{Name: "runtime", Floor: true}, map[string]string{"LOCUS_RUNTIME_KEY": "rk"}},
		{RoleSpec{Name: "runtime"}, map[string]string{"LOCUS_RUNTIME_KEY": "rk", "LOCUS_RUNTIME_RUNNER_PROCESSORS": "2", "LOCUS_RUNTIME_RUNNERS": "16"}},
		{RoleSpec{Name: "builds"}, map[string]string{"LOCUS_BUILDS_RUNNER_PROCESSORS": "2", "LOCUS_BUILDS_RUNNERS": "16"}},
	} {
		got := RoleEnviron(environ, c.role, "/run/locus/r", "socket:[1]")
		for _, name := range []string{"RELEASE_TMP", "HOME", "KEEPER_CHANNEL", "KEEPER_RUN_DIR"} {
			delete(got, name)
		}
		if !reflect.DeepEqual(got, c.want) {
			t.Errorf("%+v: environ %q, want %q", c.role, got, c.want)
		}
	}
}

// A runner's processors are a whole number from 1 to the lesser of the
// machine's processors and its role's work's, rounded down, never under 1:
// absent or empty the class's 1, anything else refused by the name, the
// ceiling and its two terms, never the value.
func TestRunnerProcessorsAreAWholeNumberUpToTheCeiling(t *testing.T) {
	r := RoleSpec{Name: "runtime", Floor: true}
	read := func(value string, work uint64, machine int) (uint64, error) {
		return RunnerProcessors([]string{"LOCUS_RUNTIME_RUNNER_PROCESSORS=" + value, "LOCUS_BUILDS_RUNNER_PROCESSORS=nonsense"}, r, work, machine)
	}
	for _, c := range []struct {
		value   string
		work    uint64
		machine int
		want    uint64
	}{
		{"", 350_000, 16, 1}, {"1", 350_000, 16, 1}, {"2", 350_000, 16, 2}, {"3", 350_000, 16, 3},
		{"4", 400_000, 16, 4}, {"2", 350_000, 2, 2}, {"16", 0, 16, 16}, {"1", 50_000, 16, 1}, {"1", 0, 1, 1},
	} {
		if got, err := read(c.value, c.work, c.machine); err != nil || got != c.want {
			t.Errorf("%q at work %d on %d processors: %d, %v", c.value, c.work, c.machine, got, err)
		}
	}
	if got, err := RunnerProcessors(nil, r, 350_000, 16); err != nil || got != admission.Processors[admission.Runner] {
		t.Errorf("absent: %d, %v", got, err)
	}
	for _, c := range []struct {
		value, sentence string
		work            uint64
		machine         int
	}{
		{"4", "LOCUS_RUNTIME_RUNNER_PROCESSORS is not a whole number from 1 to 3, the processors a runner may have here: " +
			"the lesser of this machine's 16 processors and the 3.5 LOCUS_RUNTIME_CPU_LIMIT holds for runtime's work, rounded down, at least 1", 350_000, 16},
		{"3", "LOCUS_RUNTIME_RUNNER_PROCESSORS is not a whole number from 1 to 2, the processors a runner may have here: " +
			"the lesser of this machine's 2 processors and the 3.5 LOCUS_RUNTIME_CPU_LIMIT holds for runtime's work, rounded down, at least 1", 350_000, 2},
		{"2", "LOCUS_RUNTIME_RUNNER_PROCESSORS is not a whole number from 1 to 1, the processors a runner may have here: " +
			"the lesser of this machine's 16 processors and the 0.5 LOCUS_RUNTIME_CPU_LIMIT holds for runtime's work, rounded down, at least 1", 50_000, 16},
		{"17", "LOCUS_RUNTIME_RUNNER_PROCESSORS is not a whole number from 1 to 16, the processors a runner may have here: " +
			"this machine's 16 processors, since LOCUS_RUNTIME_CPU_LIMIT sets runtime's work no bound", 0, 16},
		{"2", "LOCUS_RUNTIME_RUNNER_PROCESSORS is not a whole number from 1 to 1, the processors a runner may have here: " +
			"the lesser of this machine's 1 processor and the 3.5 LOCUS_RUNTIME_CPU_LIMIT holds for runtime's work, rounded down, at least 1", 350_000, 1},
		{"2", "LOCUS_RUNTIME_RUNNER_PROCESSORS is not a whole number from 1 to 1, the processors a runner may have here: " +
			"this machine's 1 processor, since LOCUS_RUNTIME_CPU_LIMIT sets runtime's work no bound", 0, 1},
	} {
		if _, err := read(c.value, c.work, c.machine); err == nil || err.Error() != c.sentence {
			t.Errorf("%q at work %d on %d processors: %v", c.value, c.work, c.machine, err)
		}
	}
	for _, bad := range []string{"0", "-1", "1.5", "2.0", "02", "+2", " 2", "2 ", "two", "0x2", "1e1", "99999999999999999999"} {
		if _, err := read(bad, 350_000, 16); err == nil || !strings.HasPrefix(err.Error(), "LOCUS_RUNTIME_RUNNER_PROCESSORS is not a whole number from 1 to 3,") ||
			strings.Contains(err.Error(), strconv.Quote(bad)) {
			t.Errorf("%q: %v", bad, err)
		}
	}
}

// The floor's role's runners are the first LOCUS_<NAME>_RUNNERS uids of its
// pool's range, from 1 to the whole range: absent or empty the default, the
// pool the role asks then of that size, every other pool and role as
// given; anything else refused by the name and the range, never the value.
func TestTheRunnersAreTheFirstUidsOfTheFloorsPoolUpToItsRange(t *testing.T) {
	image := strings.Replace(theRoles, "runner:30101-30108:relay", "runner:30101-30164:relay", 1)
	cfg, err := ParseArgs(strings.Fields(image + " -- /app/bin/locus start"))
	if err != nil {
		t.Fatal(err)
	}
	read := func(environ ...string) (Config, error) {
		return cfg.Runners(append(environ, "LOCUS_BUILDS_RUNNERS=nonsense"))
	}
	for value, want := range map[string]int{"": admission.DefaultRunners, "1": 1, "8": 8, "33": 33, "64": 64} {
		got, err := read("LOCUS_RUNTIME_RUNNERS=" + value)
		if err != nil {
			t.Fatalf("%q: %v", value, err)
		}
		runner := pool.Spec{Name: "runner", First: 30101, Last: 30100 + want, Reach: pool.ReachRelay}
		wantCfg := cfg
		wantCfg.Pools = []pool.Spec{runner, cfg.Pools[1], cfg.Pools[2]}
		if !reflect.DeepEqual(got, wantCfg) {
			t.Errorf("%q: %+v", value, got.Pools)
		}
		if size := pool.New(got.Pools[0]).Stats().Size; size != want {
			t.Errorf("%q: the role's pool answers a size of %d", value, size)
		}
	}
	if got, err := read(); err != nil || got.Pools[0].Last != 30108 || cfg.Pools[0].Last != 30164 {
		t.Errorf("absent: %+v (the given %+v), %v", got.Pools, cfg.Pools, err)
	}
	sentence := "LOCUS_RUNTIME_RUNNERS is not a whole number from 1 to 64, the runners pool runner holds (uids 30101 to 30164)"
	for _, bad := range []string{"65", "0", "-1", "eight", "8.0", "08", "+8", " 8", "8 ", "0x8", "99999999999999999999"} {
		if _, err := read("LOCUS_RUNTIME_RUNNERS=" + bad); err == nil || err.Error() != sentence {
			t.Errorf("%q: %v", bad, err)
		}
	}
	// A range of fewer than the default is the default's ceiling.
	small, err := ParseArgs(strings.Fields(strings.Replace(theRoles, "runner:30101-30108:relay", "runner:30101-30104:relay", 1) + " -- run"))
	if err != nil {
		t.Fatal(err)
	}
	if got, err := small.Runners(nil); err != nil || got.Pools[0].Last != 30104 {
		t.Errorf("a range of 4: %+v, %v", got.Pools, err)
	}
	// No floor's role: nothing is narrowed and no variable is read.
	none, err := ParseArgs(strings.Fields("--role a:100:4000:p --pool p:200-299:relay --home-root /h --guard /g -- run"))
	if err != nil {
		t.Fatal(err)
	}
	if got, err := none.Runners([]string{"LOCUS_A_RUNNERS=eight"}); err != nil || !reflect.DeepEqual(got, none) {
		t.Errorf("no floor: %+v, %v", got, err)
	}
}

func TestKeyedNeedsTheRolesOwnKeyNotEmpty(t *testing.T) {
	r := RoleSpec{Name: "builds"}
	for environ, want := range map[string]bool{
		"LOCUS_BUILDS_KEY=k": true, "LOCUS_BUILDS_KEY=": false, "LOCUS_RUNTIME_KEY=k": false, "LOCUS_BUILDS_KEYS=k": false,
	} {
		if got := Keyed([]string{environ}, r); got != want {
			t.Errorf("Keyed(%q) = %t", environ, got)
		}
	}
}

// A role's processors are read as Compose reads a container's, and
// anything else refuses the boot by the variable's name.
func TestRoleCPUReadsComposesSyntaxStrictly(t *testing.T) {
	r := RoleSpec{Name: "runtime"}
	for cpu, want := range map[string]uint64{"4": 400_000, "0.5": 50_000, "1.25": 125_000, "0.02": 2_000, "0.025": 2_500, "": 0} {
		environ := []string{"LOCUS_RUNTIME_CPU_LIMIT=" + cpu, "LOCUS_BUILDS_CPU_LIMIT=nonsense"}
		if got, err := RoleCPU(environ, r); err != nil || got != want {
			t.Errorf("cpu %q: %d, %v", cpu, got, err)
		}
	}
	for _, bad := range []string{"0", "0.01", "0.015", "0.019", "0.009", "0.000001", "-1", "1e2", "two", "2 ", ".5", "0x2"} {
		if _, err := RoleCPU([]string{"LOCUS_RUNTIME_CPU_LIMIT=" + bad}, r); err == nil || !strings.Contains(err.Error(), "LOCUS_RUNTIME_CPU_LIMIT") {
			t.Errorf("cpu %q: %v", bad, err)
		}
	}
}

// The reserve and the share are counts of bytes, absent or empty 0, and
// anything else refuses the boot by the variable's name, never its value.
func TestPoolMemoryReadsTwoCountsOfBytes(t *testing.T) {
	reserve, share, err := PoolMemory([]string{"LOCUS_CORE_RESERVE_BYTES=2415919104", "LOCUS_SERVICE_BYTES=838860800", "LOCUS_RUNTIME_CPU_LIMIT=4"})
	if err != nil || reserve != 2304<<20 || share != 800<<20 {
		t.Fatalf("%d, %d, %v", reserve, share, err)
	}
	if reserve, share, err := PoolMemory([]string{"LOCUS_CORE_RESERVE_BYTES=", "PATH=/usr/bin"}); err != nil || reserve != 0 || share != 0 {
		t.Fatalf("absent: %d, %d, %v", reserve, share, err)
	}
	for _, name := range []string{ReserveEnv, ShareEnv} {
		for _, bad := range []string{"2G", "-1", "1e9", "0x10", "01", " 1", "1.5", "99999999999999999999"} {
			if _, _, err := PoolMemory([]string{name + "=" + bad}); err == nil || !strings.Contains(err.Error(), name) || strings.Contains(err.Error(), strconv.Quote(bad)) {
				t.Errorf("%s=%q: %v", name, bad, err)
			}
		}
	}
}

func TestParseArgsKeptHomes(t *testing.T) {
	for _, kept := range []string{
		"/var/lib/locus/kept:20030-20040",       // overlaps a pool
		"/var/lib/locus/homes/kept:40001-40002", // inside the home root
		"/var/lib/locus:40001-40002",            // holds the home root
		"kept:40001-40002",                      // relative
		"/var/lib/locus/kept:40002-40001",       // falling
		"/var/lib/locus/kept:1-70000",           // too many
		"/var/lib/locus/kept",                   // no range
		"/var/lib/locus/kept:10010-10020",       // holds a role's uid
		"/var/lib/locus/kept:30456-30500",       // overlaps the machines' uids
	} {
		args := strings.Replace(theRoles, "/var/lib/locus/kept:40001-49999", kept, 1) + " -- run"
		if _, err := ParseArgs(strings.Fields(args)); err == nil {
			t.Errorf("--kept-homes %s accepted", kept)
		}
	}
}

func TestResolveAccountsRefusesAKeptRangeSharingAnIdentity(t *testing.T) {
	pools := []pool.Spec{{Name: "backends", First: 20001, Last: 20002}}
	kept := func(first, last int) *home.Kept { return &home.Kept{Root: "/k", First: first, Last: last} }
	ok := Config{Pools: pools, Roles: twoRoles, Kept: kept(40001, 40010)}
	if _, _, err := ResolveAccounts(ok, fakeLookup()); err != nil {
		t.Fatalf("a kept range outside every identity: %v", err)
	}
	cases := map[string]struct {
		kept  *home.Kept
		users []user.User
	}{
		"a role's gid": {kept(10010, 10012), nil},
		"a pooled gid": {kept(40001, 40010), []user.User{poolUser(20001, 40005)}},
		"a user entry": {kept(40001, 40010), []user.User{poolUser(40007, 40007)}},
	}
	for name, c := range cases {
		cfg := Config{Pools: pools, Roles: twoRoles, Kept: c.kept}
		if _, _, err := ResolveAccounts(cfg, fakeLookup(c.users...)); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func TestCheckEnvironRefusesEveryUndeclaredKeeperVariableByName(t *testing.T) {
	accepted := []string{"PATH=/usr/bin", "CYFR_LOG_FORMAT=json", "LOCUS_BUILDS_KEY=secret", "KEEPERS=1", "KEEPER_CHANNEL=socket:[1]", "KEEPER_RUN_DIR=/run/locus/x"}
	if err := CheckEnviron(accepted); err != nil {
		t.Fatalf("refused %q: %v", accepted, err)
	}

	err := CheckEnviron(append(accepted, "KEEPER_POOL=build:1-2", "KEEPER_=x", "KEEPER_POOL=again"))
	if err == nil {
		t.Fatal("an undeclared KEEPER_ variable was accepted")
	}
	if !strings.HasPrefix(err.Error(), "KEEPER_, KEEPER_POOL: ") {
		t.Fatalf("error %q does not name each undeclared variable once, sorted", err)
	}
	for _, value := range []string{"build:1-2", "again", "socket:[1]", "secret"} {
		if strings.Contains(err.Error(), value) {
			t.Fatalf("error %q carries the value %q", err, value)
		}
	}
}

// A uid or gid outside 0..(uid_t)-2 is refused where the record is read,
// before any policy sees it: 4294967296 narrows to root in the launchers'
// uint32 credential, and 4294967295 is no id.
func TestResolveAccountsRefusesAnIdOutsideTheLinuxRange(t *testing.T) {
	pools := []pool.Spec{{Name: "backends", First: 20001, Last: 20001}}
	roles := []RoleSpec{{Name: "runtime", UID: 10011, Pool: "backends"}}
	for _, bad := range []string{"-1", "4294967295", "4294967296", "4294987297", "+10001"} {
		roleGroup := roleUser("runtime", 10011)
		roleGroup.Gid = bad
		pooled := poolUser(20001, 20001)
		pooled.Uid = bad
		pooledGroup := poolUser(20001, 20001)
		pooledGroup.Gid = bad
		cases := map[string]Lookup{
			"role gid":   fakeLookup(roleGroup),
			"pooled uid": recordFor(pooled),
			"pooled gid": fakeLookup(pooledGroup),
		}
		for name, lookup := range cases {
			_, _, err := ResolveAccounts(Config{Pools: pools, Roles: roles}, lookup)
			if err == nil || !strings.Contains(err.Error(), strconv.Quote(bad)+" is not an id from 0 to 4294967294") {
				t.Errorf("%s %s: error %v", name, bad, err)
			}
		}
	}
	top := poolUser(20001, 4294967294)
	_, accounts, err := ResolveAccounts(Config{Pools: pools, Roles: roles}, fakeLookup(top))
	if err != nil || accounts[20001].GID != 4294967294 {
		t.Fatalf("the highest gid: %+v, %v", accounts[20001], err)
	}
}

// recordFor answers every uid with record, whatever uid the record
// carries, but the role's, which has none.
func recordFor(record user.User) Lookup {
	return Lookup{
		ByName: fakeLookup().ByName,
		ByID: func(uid string) (*user.User, error) {
			if uid == "10011" {
				return nil, user.UnknownUserIdError(10011)
			}
			return &record, nil
		},
	}
}

func TestPoolAccountsNamesEveryPooledUidAndGid(t *testing.T) {
	got := PoolAccounts(map[int]Account{20001: {UID: 20001, GID: 20001}, 20002: {UID: 20002, GID: 30002}})
	if !got.UIDs[20001] || !got.UIDs[20002] || !got.GIDs[20001] || !got.GIDs[30002] || got.GIDs[20002] || len(got.UIDs) != 2 {
		t.Fatalf("accounts %+v", got)
	}
}

// --resolver names the resolver a routed spawn's hosts are asked of: an
// IPv4 address and port in their one form, or nothing, the namespace's own.
func TestParseArgsResolver(t *testing.T) {
	cfg, err := ParseArgs(strings.Fields(theRoles + " --resolver 169.254.0.53:53 -- run"))
	if err != nil || cfg.Resolver != "169.254.0.53:53" {
		t.Fatalf("%q, %v", cfg.Resolver, err)
	}
	if cfg, err := ParseArgs(strings.Fields(theRoles + " -- run")); err != nil || cfg.Resolver != "" {
		t.Fatalf("with none given: %q, %v", cfg.Resolver, err)
	}
	for _, bad := range []string{"169.254.0.53", "169.254.0.53:0", "[::1]:53", "169.254.000.53:53", "resolver:53"} {
		if _, err := ParseArgs(strings.Fields(theRoles + " --resolver " + bad + " -- run")); err == nil {
			t.Errorf("--resolver %s was taken", bad)
		}
	}
}
