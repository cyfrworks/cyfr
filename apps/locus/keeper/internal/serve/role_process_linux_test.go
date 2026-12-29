// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/cgroup"
	"github.com/cyfr/locus/keeper/internal/logx"
	"github.com/cyfr/locus/keeper/internal/pool"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runtime"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
)

// A Go role's process (package role), `cyfr-locus role runtime` from the
// keeper's own build, run by the keeper's own server as serve runs a
// role: started in its space by startRole and kept by keepRole.

// keeperLog keeps the keeper's lines beside writing them.
type keeperLog struct {
	mu  sync.Mutex
	buf strings.Builder
}

func (l *keeperLog) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.buf.Write(p)
}

func (l *keeperLog) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.buf.String()
}

// runtimeRole is a keeper whose one role is a Go role, the runtime's by
// default, its command cyfr-locus's own `role NAME`, its spawns' pool of
// reach.
type runtimeRole struct {
	*keeper
	r       *role
	log     *keeperLog
	running chan struct{}
}

func newRuntimeRole(t *testing.T, reach string) *runtimeRole {
	t.Helper()
	// The runtime role's pool is the keeper's runner pool, whose size its
	// service asks for as it boots.
	return newGoRole(t, RoleSpec{Name: "runtime", UID: testRoleUID, Port: 4200, Floor: true, Self: true, Homes: true},
		pool.Spec{Name: runtime.RunnerPool, First: 39011, Last: 39012, Reach: reach}, nil)
}

// newGoRole is a keeper whose one role is rs, a self role, its spawns'
// pool spec, its environment env and the role's key, or, for one that serves
// homes, the keeper's Locus a folder of the test's.
func newGoRole(t *testing.T, rs RoleSpec, spec pool.Spec, env map[string]string) *runtimeRole {
	t.Helper()
	k := newKeeper(t)
	boundAt(t, 64<<20)
	restart := restartAfter
	restartAfter = 200 * time.Millisecond
	t.Cleanup(func() { restartAfter = restart })
	k.guard = &fakeRouteGuard{conn: 1}
	k.s.guard = k.guard
	k.s.cfg.Guard = "/run/test/guard.sock"
	log := &keeperLog{}
	k.s.log = logx.NewWriter(io.MultiWriter(os.Stderr, log), "cyfr-locus", false)
	k.s.runRoot = filepath.Join(filepath.Dir(k.homes), "run")
	if err := os.Mkdir(k.s.runRoot, 0o711); err != nil {
		t.Fatal(err)
	}
	self, err := os.ReadFile(cgroup.SelfPath)
	if err != nil {
		t.Fatal(err)
	}
	root, err := cgroup.Delegate(cgroup.Root, self)
	if err != nil {
		t.Skipf("no memory bound can be enforced here: %v", err)
	}
	tree, err := root.NewTree()
	if err != nil {
		t.Fatal(err)
	}
	k.s.pools[spec.Name] = pool.New(spec)
	for uid := spec.First; uid <= spec.Last; uid++ {
		k.s.accounts[uid] = Account{UID: uid, GID: uid, Name: strconv.Itoa(uid)}
	}
	k.s.cfg.Pools = append(k.s.cfg.Pools, spec)
	// A self role, as the image's command line makes it: the keeper's own
	// executable runs it as `role NAME`, with no command after --.
	rs.Pool = spec.Name
	r := &role{spec: rs, pool: spec, account: Account{UID: rs.UID, GID: rs.UID, Name: rs.User()},
		runDir: filepath.Join(k.s.runRoot, rs.Name), homeRoot: k.homes}
	if r.groups, r.leaf, err = tree.Role(rs.Name, 0, rs.Floor); err != nil {
		t.Fatal(err)
	}
	k.s.roles = []*role{r}
	if err := makeRunDirs(k.s.runRoot, k.s.roles); err != nil {
		t.Fatal(err)
	}
	if rs.Homes {
		k.s.cfg.Locus = locushomes.Folder(t.TempDir())
		if k.s.locus, err = k.s.cfg.Locus.Identity(); err != nil {
			t.Fatal(err)
		}
	} else {
		t.Setenv(rs.KeyEnv(), strings.Repeat("ab", 32))
	}
	for name, value := range env {
		t.Setenv(name, value)
	}
	k.s.cfg.Command = nil
	rr := &runtimeRole{keeper: k, r: r, log: log, running: make(chan struct{})}
	c, err := k.s.startRole(r)
	if err != nil {
		t.Fatalf("the %s role: %v", rs.Name, err)
	}
	k.s.publishRole(r, c)
	go func() {
		k.s.keepRole(r)
		close(rr.running)
	}()
	t.Cleanup(func() {
		k.s.end(ExitLost)
		k.s.endRoles()
		select {
		case <-rr.running:
		case <-time.After(30 * time.Second):
			t.Errorf("the %s role did not end", rs.Name)
		}
		r.leaf.KillBy(time.Now())
		_ = r.leaf.Remove()
		_ = os.Remove(r.groups.Dir())
	})
	return rr
}

// standing is the role's process standing.
func (rr *runtimeRole) standing() *client {
	rr.s.mu.Lock()
	defer rr.s.mu.Unlock()
	return rr.r.client
}

// ask has c's role ask the keeper for req, as its process would.
func (rr *runtimeRole) ask(t *testing.T, c *client, line string) {
	t.Helper()
	rr.s.handle(c, parsed(t, line))
}

// spawnLine is a spawn of `/bin/sh -c script` in the role's pool at the
// place of its own id, attaching in the role's run folder.
func (rr *runtimeRole) spawnLine(id, script string) string {
	return `{"v":15,"type":"spawn","id":"` + id + `","place":"` + id + `","pool":"` + rr.r.pool.Name + `","argv":["/bin/sh","-c","` + script + `"],"attach":{"path":"` +
		filepath.Join(rr.r.runDir, "attach.sock") + `","token":"` + testToken + `"}}`
}

// shutKeepersSide ends the keeper's writing side of c's channel, as the
// keeper's own end would to its role: the role reads its channel's end,
// while the keeper still reads what the role sends.
func shutKeepersSide(t *testing.T, c *client) {
	t.Helper()
	raw, err := c.channel.SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	var serr error
	if err := raw.Control(func(fd uintptr) { serr = unix.Shutdown(int(fd), unix.SHUT_WR) }); err != nil || serr != nil {
		t.Fatalf("shutting the keeper's side: %v %v", err, serr)
	}
}

// ended waits for c's process to end: the keeper does nothing to a role
// whose channel's keeper side is shut until the role closes its own side or
// ends, and the role does both (package role's tests hold its exit code).
func ended(t *testing.T, c *client) {
	t.Helper()
	select {
	case <-c.proc.done:
	case <-time.After(30 * time.Second):
		t.Fatal("the role's process did not end on its channel's loss")
	}
}

// A Go role whose channel to the keeper is lost ends; the keeper retires
// every spawn it held and starts it again alone, a new process with a new
// channel.
func TestAGoRoleThatLosesItsChannelEndsAndStartsAgainAlone(t *testing.T) {
	rr := newRuntimeRole(t, pool.ReachRelay)
	first := rr.standing()
	rr.ask(t, first, `{"v":15,"type":"place","id":"s1","kind":"`+protocol.KindRun+`"}`)
	rr.s.handleSpawn(first, parsed(t, rr.spawnLine("s1", "exec sleep 600")))
	var held *spawn
	rr.s.mu.Lock()
	for _, sp := range rr.s.spawns {
		if sp.client == first {
			held = sp
		}
	}
	rr.s.mu.Unlock()
	if held == nil {
		t.Fatal("the role holds no spawn")
	}
	shutKeepersSide(t, first)
	ended(t, first)
	select {
	case <-held.retired:
	case <-time.After(30 * time.Second):
		t.Fatal("the spawn the role held was not retired")
	}
	for deadline := time.Now().Add(30 * time.Second); ; {
		if again := rr.standing(); again != nil && again != first && !again.proc.reaped() {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("the role did not start again; the keeper's log:\n%s", rr.log)
		}
		time.Sleep(20 * time.Millisecond) // sleep-ok: a bounded poll for the role's start again
	}
	if !strings.Contains(rr.log.String(), "role runtime: ") || !strings.Contains(rr.log.String(), "every spawn it held is retired, and it starts again alone") {
		t.Fatalf("the keeper's log:\n%s", rr.log)
	}
}

// A Go role whose channel is lost while a spawn's start it asked for is
// held past its role's end's bound ends, and the keeper ends: a role does
// not start again beside what its last start left.
func TestAGoRoleThatLosesItsChannelPastItsEndsBoundEndsTheKeeper(t *testing.T) {
	bound := startsTimeout
	startsTimeout = time.Second
	t.Cleanup(func() { startsTimeout = bound })
	rr := newRuntimeRole(t, pool.ReachRouted)
	first := rr.standing()
	hold := make(chan struct{})
	rr.guard.mu.Lock()
	rr.guard.hold = hold
	rr.guard.mu.Unlock()
	var once sync.Once
	release := func() { once.Do(func() { close(hold) }) }
	t.Cleanup(release)
	rr.ask(t, first, `{"v":15,"type":"place","id":"s1","kind":"`+protocol.KindRun+`"}`)
	go rr.s.handleSpawn(first, parsed(t, rr.spawnLine("s1", "exec sleep 600")))
	for deadline := time.Now().Add(20 * time.Second); !admitted(rr.guard); {
		if time.Now().After(deadline) {
			t.Fatal("the spawn's admit did not arrive")
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded poll for the spawn's admit
	}
	shutKeepersSide(t, first)
	ended(t, first)
	select {
	case <-rr.s.ended:
	case <-time.After(60 * time.Second):
		t.Fatalf("the keeper did not end; its log:\n%s", rr.log)
	}
	if rr.s.endCode != ExitLost || !strings.Contains(rr.log.String(), "role runtime: its spawns' starts did not end within") {
		t.Fatalf("the keeper ended %d; its log:\n%s", rr.s.endCode, rr.log)
	}
	release()
}

// The builds role runs under the keeper as its own `role builds`, its
// channel on fd 3 and its attach socket in the keeper's run folder, and
// ends at its channel's loss, which may cut a build's unavailable line
// (stated difference S2): the keeper retires every spawn it held and
// starts it again alone (plan 17.2). Its
// health over HTTP is the role package's test.
func TestTheBuildsRoleUnderTheKeeperEndsAtItsChannelsLossAndStartsAgainAlone(t *testing.T) {
	br := newGoRole(t, RoleSpec{Name: "builds", UID: testRoleUID, Port: 4100, Self: true},
		pool.Spec{Name: "build", First: 39011, Last: 39012, Reach: pool.ReachRouted},
		map[string]string{"LOCUS_BUILDS_PORT": "0", "LOCUS_BUILDS_BIND": "127.0.0.1"})
	var first *client
	for deadline := time.Now().Add(30 * time.Second); first == nil; first = br.standing() {
		if time.Now().After(deadline) {
			t.Fatalf("the builds role did not stand; the keeper's log:\n%s", br.log)
		}
		time.Sleep(20 * time.Millisecond) // sleep-ok: a bounded poll for the role's channel
	}
	shutKeepersSide(t, first)
	ended(t, first)
	for deadline := time.Now().Add(30 * time.Second); ; {
		if again := br.standing(); again != nil && again != first && !again.proc.reaped() {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("the role did not start again; the keeper's log:\n%s", br.log)
		}
		time.Sleep(20 * time.Millisecond) // sleep-ok: a bounded poll for the role's start again
	}
	if !strings.Contains(br.log.String(), "role builds: ") || !strings.Contains(br.log.String(), "every spawn it held is retired, and it starts again alone") {
		t.Fatalf("the keeper's log:\n%s", br.log)
	}
}
