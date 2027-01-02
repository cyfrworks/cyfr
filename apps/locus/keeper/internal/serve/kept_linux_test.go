// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/logx"
	"github.com/cyfr/locus/keeper/internal/pool"
	"github.com/cyfr/locus/keeper/internal/procfs"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

const (
	testKeptFirst = 39101
	testKeptLast  = 39104
)

// keptKeeper is a routed bounded keeper whose role is the kept one, keeping
// homes under a root it makes beside the scratch home root, as the shipped
// image does: owned by root and a group no role, pool or kept home holds,
// 1773.
func keptKeeper(t *testing.T) *keeper {
	t.Helper()
	k := routedKeeper(t)
	return k.keepHomesAt(t, filepath.Join(filepath.Dir(k.homes), "kept"))
}

// keepHomesAt makes the kept root at root, whose parent must exist, and
// makes k's role the kept one over it.
func (k *keeper) keepHomesAt(t *testing.T, root string) *keeper {
	t.Helper()
	if err := os.Mkdir(root, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(root, home.KeptRootMode.Perm()|os.ModeSticky); err != nil {
		t.Fatal(err)
	}
	k.s.cfg.Kept = &home.Kept{Root: root, First: testKeptFirst, Last: testKeptLast}
	// A kept role is a session's, not the floor's.
	k.c.role.spec.Kept, k.c.role.spec.Floor = true, false
	if err := home.CheckKeptRoot(root, heldGID(k.s.cfg, []Account{k.c.role.account}, k.s.accounts)); err != nil {
		t.Fatal(err)
	}
	if err := k.s.loadDisks(); err != nil {
		t.Fatal(err)
	}
	return k
}

// homeRequest sends a home request naming the kept home at path by its id
// and answers its reply. A successful home_make must name uid when uid is nonzero.
func (k *keeper) homeRequest(t *testing.T, typ, id, path string, uid int) map[string]any {
	t.Helper()
	req := &protocol.Request{V: protocol.Version, Type: typ, ID: id, Home: filepath.Base(path)}
	req.Athanor = k.athanorOf(req.Home)
	k.s.handle(k.c, req)
	reply := k.reply(t)
	if uid != 0 && typ == protocol.TypeHomeMake && reply["type"] == protocol.TypeHomeMade && reply["uid"] != float64(uid) {
		t.Fatalf("home_make %s of %s answered uid %v, want %d", id, path, reply["uid"], uid)
	}
	return reply
}

// keptRequest is the parsed request for a kept spawn of `/bin/sh -c script`
// in the kept home at path, in the place of its own id.
func keptRequest(t *testing.T, attach, id, script, path string, maxBytes *uint64) *protocol.Request {
	t.Helper()
	boundAt(t, 64<<20)
	message := map[string]any{
		"v": protocol.Version, "type": protocol.TypeSpawn, "id": id, "place": id, "pool": "runner",
		"argv": []string{"/bin/sh", "-c", script}, "env": map[string]string{},
		"attach":    map[string]string{"path": attach, "token": testToken},
		"home_mode": protocol.HomeKept, "home": filepath.Base(path),
	}
	if maxBytes != nil {
		message["home_max_bytes"] = *maxBytes
	}
	line, err := json.Marshal(message)
	if err != nil {
		t.Fatal(err)
	}
	req, rerr := protocol.ParseRequest(line)
	if rerr != nil {
		t.Fatal(rerr.Detail)
	}
	return req
}

// spawnKept starts a kept spawn and answers its spawn id and its relay.
func (k *keeper) spawnKept(t *testing.T, id, script, path string, uid int) (string, *relayConn) {
	t.Helper()
	k.handleSpawn(t, keptRequest(t, k.attach, id, script, path, nil))
	spawned := k.reply(t)
	if spawned["type"] != protocol.TypeSpawned || spawned["id"] != id || int(spawned["uid"].(float64)) != uid {
		t.Fatalf("kept spawn %s answered %v", id, spawned)
	}
	return spawned["spawn_id"].(string), k.accept(t)
}

func (k *keeper) accept(t *testing.T) *relayConn {
	t.Helper()
	if v, ok := k.ln.(interface{ SetDeadline(time.Time) error }); ok {
		_ = v.SetDeadline(time.Now().Add(10 * time.Second))
	}
	conn, err := k.ln.Accept()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	_ = conn.SetDeadline(time.Now().Add(20 * time.Second))
	rc := &relayConn{conn: conn, buf: make([]byte, frame.MaxPayload), got: map[byte][]byte{}}
	stream, payload, err := frame.Read(conn, rc.buf)
	if err != nil || stream != frame.StreamAttach || string(payload) != testToken {
		t.Fatalf("attach frame %d %q %v", stream, payload, err)
	}
	return rc
}

// releasedPair reads a spawn's exited and released replies.
func (k *keeper) releasedPair(t *testing.T, spawnID string) {
	t.Helper()
	got := map[string]bool{}
	for len(got) < 2 {
		m := k.reply(t)
		if m["spawn_id"] != spawnID {
			t.Fatalf("waiting for %s: %v", spawnID, m)
		}
		got[m["type"].(string)] = true
	}
	if !got[protocol.TypeExited] || !got[protocol.TypeReleased] {
		t.Fatalf("spawn %s: %v", spawnID, got)
	}
}

// A kept home is made by its disk's uid, 0700; two spawns of it share the
// uid and its files; releasing one leaves the other running; the home
// outlives both, is measured and refuses a spawn at its bound; home_retire
// removes it.
func TestAKeptHomeLivesUnderItsOwnUID(t *testing.T) {
	k := keptKeeper(t)
	uid := testKeptFirst
	path := k.keptPath("vlt_home-a")

	if made := k.homeRequest(t, protocol.TypeHomeMake, "m1", path, uid); made["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make: %v", made)
	}
	if err := home.CheckKeptHome(path, uid); err != nil {
		t.Fatal(err)
	}
	// Making it again is done: the home is already its uid's.
	if again := k.homeRequest(t, protocol.TypeHomeMake, "m2", path, uid); again["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make again: %v", again)
	}

	first, rcA := k.spawnKept(t, "k1", `echo "$HOME $(id -u)"; echo kept > "$HOME/notes"; echo ready; sleep 60`, path, uid)
	rcA.readUntil(t, func() bool { return strings.Contains(string(rcA.got[frame.StreamStdout]), "ready\n") })
	if out := string(rcA.got[frame.StreamStdout]); !strings.HasPrefix(out, path+" "+strconv.Itoa(uid)+"\n") {
		t.Fatalf("the first spawn ran as %q", out)
	}
	second, rcB := k.spawnKept(t, "k2", `cat "$HOME/notes"; sleep 60`, path, uid)
	rcB.readUntil(t, func() bool { return strings.Contains(string(rcB.got[frame.StreamStdout]), "kept\n") })

	// Releasing the first ends its group alone.
	k.release(t, first)
	k.releasedPair(t, first)
	if c, err := procfs.ScanUID("/proc", uid, 0); err != nil || c.Live == 0 {
		t.Fatalf("releasing one spawn ended its sibling: %+v %v", c, err)
	}
	k.release(t, second)
	k.releasedPair(t, second)
	if c, err := procfs.ScanUID("/proc", uid, 0); err != nil || c.Total() != 0 {
		t.Fatalf("processes of kept uid %d after its last spawn: %+v %v", uid, c, err)
	}
	if data, err := os.ReadFile(filepath.Join(path, "notes")); err != nil || string(data) != "kept\n" {
		t.Fatalf("the home did not outlive its spawns: %q %v", data, err)
	}
	k.s.mu.Lock()
	held, live := len(k.s.spawns), k.s.keptLive[uid]
	free := k.s.pools["runner"].Stats().Free
	k.s.mu.Unlock()
	if held != 0 || live != 0 || free != testPoolLast-testPoolFirst+1 {
		t.Fatalf("after the kept spawns: %d held, %d live, %d free pooled uids", held, live, free)
	}

	measured := k.homeRequest(t, protocol.TypeHomeMeasure, "s1", path, uid)
	bytes, _ := measured["bytes"].(float64)
	if measured["type"] != protocol.TypeHomeMeasured || bytes <= 0 {
		t.Fatalf("home_measure: %v", measured)
	}
	over := uint64(bytes)
	k.handleSpawn(t, keptRequest(t, k.attach, "k3", "true", path, &over))
	if refused := k.reply(t); refused["type"] != protocol.TypeError || refused["code"] != protocol.CodeHomeOverCap {
		t.Fatalf("a spawn at its home's bound: %v", refused)
	}

	if retired := k.homeRequest(t, protocol.TypeHomeRetire, "r1", path, uid); retired["type"] != protocol.TypeHomeRetired {
		t.Fatalf("home_retire: %v", retired)
	}
	if _, err := os.Lstat(path); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("the home outlived home_retire: %v", err)
	}
	// A home not made is absent to a measure, and retired already.
	if absent := k.homeRequest(t, protocol.TypeHomeMeasure, "s2", path, uid); absent["code"] != protocol.CodeHomeAbsent {
		t.Fatalf("home_measure of a retired home: %v", absent)
	}
	if retired := k.homeRequest(t, protocol.TypeHomeRetire, "r2", path, uid); retired["type"] != protocol.TypeHomeRetired {
		t.Fatalf("home_retire of a retired home: %v", retired)
	}
}

// A kept spawn's role hears what it was refused as any other's does, before the
// exit of one that ends at once.
func TestAKeptSpawnsRoleHearsWhatItWasRefusedBeforeItsExit(t *testing.T) {
	k := keptKeeper(t)
	path := k.keptPath("vlt_home-a")
	if made := k.homeRequest(t, protocol.TypeHomeMake, "m1", path, testKeptFirst); made["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make: %v", made)
	}
	k.guard.before = func(spawnID string) { k.s.hostRefused(spawnID, notNamed("raw.githubusercontent.com")) }
	id, _ := k.spawnKept(t, "k1", "true", path, testKeptFirst)
	if m := k.reply(t); m["type"] != protocol.TypeHostRefused || m["spawn_id"] != id || m["host"] != "raw.githubusercontent.com" {
		t.Fatalf("after its spawned comes %v", m)
	}
	k.releasedPair(t, id)
}

func TestAKeptHomeReopensAfterChmodWithASizeLimit(t *testing.T) {
	for _, mode := range []string{"0000", "0600"} {
		t.Run(mode, func(t *testing.T) {
			k := keptKeeper(t)
			path := k.keptPath("vlt_reopen")
			id := filepath.Base(path)
			k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeHomeMake, ID: "m1", Home: id, Athanor: k.athanorOf(id)})
			made := k.reply(t)
			madeUID, ok := made["uid"].(float64)
			if made["type"] != protocol.TypeHomeMade || !ok {
				t.Fatalf("home_make: %v", made)
			}
			uid := int(madeUID)
			readReady := func(rc *relayConn, want string) {
				t.Helper()
				rc.readUntil(t, func() bool { return string(rc.got[frame.StreamStdout]) == want })
				if got := string(rc.got[frame.StreamStdout]); got != want {
					t.Fatalf("program wrote %q, want %q. Stderr: %s", got, want, rc.got[frame.StreamStderr])
				}
			}
			lockHome := `chmod ` + mode + ` "$HOME" && echo ready && exec sleep 60`
			first, rc := k.spawnKept(t, "s1", `echo kept > "$HOME/signin" && `+lockHome, path, uid)
			readReady(rc, "ready\n")
			k.release(t, first)
			k.releasedPair(t, first)

			readHome := `test "$(stat -c %a "$HOME")" = 700 && cat "$HOME/signin" || exit 1; `
			max := uint64(64 << 20)
			k.handleSpawn(t, keptRequest(t, k.attach, "s2", readHome+lockHome, path, &max))
			started := k.reply(t)
			if started["type"] != protocol.TypeSpawned {
				t.Fatalf("capped reopen after chmod %s: %v", mode, started)
			}
			rc = k.accept(t)
			readReady(rc, "kept\nready\n")
			second := started["spawn_id"].(string)
			k.release(t, second)
			k.releasedPair(t, second)

			third, rc := k.spawnKept(t, "s3", readHome+`echo ready; exec sleep 60`, path, uid)
			readReady(rc, "kept\nready\n")
			k.release(t, third)
			k.releasedPair(t, third)
		})
	}
}

// A pooled uid's spawn is refused the kept home: the home is 0700 and its
// uid's.
func TestAPooledUIDCannotReadAKeptHome(t *testing.T) {
	k := keptKeeper(t)
	path := k.keptPath("vlt_home-b")
	made := k.homeRequest(t, protocol.TypeHomeMake, "m1", path, 0)
	assigned, ok := made["uid"].(float64)
	if made["type"] != protocol.TypeHomeMade || !ok || assigned < testKeptFirst || assigned > testKeptLast {
		t.Fatalf("home_make: %v", made)
	}
	uid := int(assigned)
	kept, rcK := k.spawnKept(t, "k1", `echo secret > "$HOME/notes" && echo done`, path, uid)
	rcK.readUntil(t, func() bool { return false })
	k.releasedPair(t, kept)
	if got := string(rcK.got[frame.StreamStdout]); got != "done\n" {
		t.Fatalf("the kept spawn did not write its notes: %q", got)
	}

	spawnID, _, rc := k.spawn(t, "p1", `if cat `+path+`/notes; then echo read; else echo refused; fi; ls `+k.s.cfg.Kept.Root+` || echo unlisted`, map[string]string{}, false)
	rc.readUntil(t, func() bool { return false })
	out := string(rc.got[frame.StreamStdout])
	if strings.Contains(out, "secret") || !strings.Contains(out, "refused") || !strings.Contains(out, "unlisted") {
		t.Fatalf("a pooled uid read the kept home or listed the root:\n%s", out)
	}
	k.releasedPair(t, spawnID)
	if retired := k.homeRequest(t, protocol.TypeHomeRetire, "r1", path, uid); retired["type"] != protocol.TypeHomeRetired {
		t.Fatalf("home_retire: %v", retired)
	}
}

// A kept spawn names a home a disk's record holds: one not made is absent,
// and so is an entry under the root that no record holds, a home of the
// layout before the disks among them, which is never moved, listed or
// used; a keeper that keeps no homes refuses it as unavailable.
func TestAKeptSpawnOfNoHomeIsRefused(t *testing.T) {
	k := keptKeeper(t)
	root := k.s.cfg.Kept.Root
	if err := os.WriteFile(filepath.Join(root, "vlt_file"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	old := filepath.Join(root, "vlt_old")
	if err := os.Mkdir(old, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Chown(old, testKeptFirst, testKeptFirst); err != nil {
		t.Fatal(err)
	}
	for name, c := range map[string]struct {
		req  *protocol.Request
		code string
	}{
		"a home not made":                       {keptRequest(t, k.attach, "1", "true", filepath.Join(root, "vlt_absent"), nil), protocol.CodeHomeAbsent},
		"a file":                                {keptRequest(t, k.attach, "2", "true", filepath.Join(root, "vlt_file"), nil), protocol.CodeHomeAbsent},
		"a home of the layout before the disks": {keptRequest(t, k.attach, "3", "true", old, nil), protocol.CodeHomeAbsent},
	} {
		k.handleSpawn(t, c.req)
		if refused := k.reply(t); refused["type"] != protocol.TypeError || refused["code"] != c.code {
			t.Errorf("%s: %v", name, refused)
		}
		// The refusal freed the place the spawn named.
		if placed := k.placeOf(t, c.req.Place, k.kind(), k.athanorOf(c.req.Home)); placed["type"] != protocol.TypePlaced {
			t.Errorf("%s: placing its place again answered %v", name, placed)
		}
	}
	// A home on a disk image runs in its person's VM alone: where none
	// runs it, its spawn is refused by name and nothing of it is touched.
	image := home.Disk{Athanor: "ath_image", Form: home.FormImage, UID: testKeptFirst, Homes: []string{"vlt_image"}}
	k.share(image.Athanor, "vlt_image")
	if err := k.s.putDisk(image); err != nil {
		t.Fatal(err)
	}
	k.handleSpawn(t, keptRequest(t, k.attach, "5", "true", filepath.Join(root, "vlt_image"), nil))
	if refused := k.reply(t); refused["code"] != protocol.CodeUnavailable {
		t.Fatalf("a kept spawn of a disk image with no VM: %v", refused)
	}
	if _, err := os.Lstat(k.s.cfg.Kept.DiskPath("ath_image")); !os.IsNotExist(err) {
		t.Fatalf("a refused spawn of a disk image made a folder for it: %v", err)
	}
	k.s.cfg.Kept = nil
	k.handleSpawn(t, keptRequest(t, k.attach, "4", "true", filepath.Join(root, "vlt_absent"), nil))
	if refused := k.reply(t); refused["code"] != protocol.CodeUnavailable {
		t.Fatalf("a kept spawn of a keeper that keeps no homes: %v", refused)
	}
}

// Each new disk takes the lowest uid of the range that nothing holds, a
// folder of the layout before the disks among what does; every home of a
// person is on their disk, under its uid; a retired home leaves its disk,
// so its uid is never drawn again, and a range every uid of which a disk
// or an old folder holds makes no new disk, though a new home on a disk
// that has one is made.
func TestAKeptHomeTakesTheLowestFreeUID(t *testing.T) {
	k := keptKeeper(t)
	root := k.s.cfg.Kept.Root
	old := filepath.Join(root, "vlt_old")
	if err := os.Mkdir(old, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Chown(old, testKeptFirst, testKeptFirst); err != nil {
		t.Fatal(err)
	}
	for uid := testKeptFirst + 1; uid <= testKeptLast; uid++ {
		path := k.keptPath("vlt_n" + strconv.Itoa(uid))
		if made := k.homeRequest(t, protocol.TypeHomeMake, "m"+strconv.Itoa(uid), path, uid); made["type"] != protocol.TypeHomeMade {
			t.Fatalf("home_make %s: %v", path, made)
		}
	}
	if full := k.homeRequest(t, protocol.TypeHomeMake, "full", k.keptPath("vlt_full"), 0); full["code"] != protocol.CodeCapacity {
		t.Fatalf("home_make of a new disk with every uid held: %v", full)
	}
	person := k.athanorOf("vlt_n" + strconv.Itoa(testKeptFirst+2))
	k.share(person, "vlt_second", "vlt_back")
	if made := k.homeRequest(t, protocol.TypeHomeMake, "second", k.keptPath("vlt_second"), testKeptFirst+2); made["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make of a second home of a person: %v", made)
	}
	first := k.keptPath("vlt_n" + strconv.Itoa(testKeptFirst+2))
	if made := k.homeRequest(t, protocol.TypeHomeMake, "again", first, testKeptFirst+2); made["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make of a made home: %v", made)
	}
	if retired := k.homeRequest(t, protocol.TypeHomeRetire, "r", first, 0); retired["type"] != protocol.TypeHomeRetired {
		t.Fatalf("home_retire: %v", retired)
	}
	if full := k.homeRequest(t, protocol.TypeHomeMake, "freed", k.keptPath("vlt_freed"), 0); full["code"] != protocol.CodeCapacity {
		t.Fatalf("home_make of a new disk after a home's retirement: %v", full)
	}
	if made := k.homeRequest(t, protocol.TypeHomeMake, "back", k.keptPath("vlt_back"), testKeptFirst+2); made["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make on the disk of a retired home: %v", made)
	}
	list := k.homeRequest(t, protocol.TypeDiskList, "l", "", 0)
	if disks, _ := json.Marshal(list["disks"]); list["type"] != protocol.TypeDisks || list["more"] != nil ||
		string(disks) != `[{"athanor":"ath_vlt_n39102","homes":["vlt_n39102"]},{"athanor":"ath_vlt_n39103","homes":["vlt_back","vlt_second"]},`+
			`{"athanor":"ath_vlt_n39104","homes":["vlt_n39104"]}]` {
		t.Fatalf("disk_list: %v", list)
	}
	if info, err := os.Lstat(old); err != nil || info.Sys().(*syscall.Stat_t).Uid != testKeptFirst {
		t.Fatalf("the folder of the layout before the disks: %v %v", info, err)
	}
}

// A home's lock is held in the keeper only while a request holds or
// waits for it: homes made and retired many times, and ids never made,
// leave the keeper's map of home locks empty.
func TestAHomesLockGoesWithItsLastRequest(t *testing.T) {
	k := keptKeeper(t)
	for i := 0; i < 20; i++ {
		k.share("ath_c", "vlt_c"+strconv.Itoa(i))
		path := k.keptPath("vlt_c" + strconv.Itoa(i))
		if made := k.homeRequest(t, protocol.TypeHomeMake, "m", path, testKeptFirst); made["type"] != protocol.TypeHomeMade {
			t.Fatalf("home_make %s: %v", path, made)
		}
		if retired := k.homeRequest(t, protocol.TypeHomeRetire, "r", path, 0); retired["type"] != protocol.TypeHomeRetired {
			t.Fatalf("home_retire %s: %v", path, retired)
		}
		k.handleSpawn(t, keptRequest(t, k.attach, "s"+strconv.Itoa(i), "true", path, nil))
		if absent := k.reply(t); absent["code"] != protocol.CodeHomeAbsent {
			t.Fatalf("a spawn of the retired home %s: %v", path, absent)
		}
	}
	k.s.mu.Lock()
	left, disks := len(k.s.homeOps), len(k.s.diskOps)
	k.s.mu.Unlock()
	if left != 0 || disks != 0 {
		t.Fatalf("%d home locks and %d disk locks are left after every home was retired", left, disks)
	}
}

// Requests of ids never made leave no home lock behind, nor do two
// requests of one home at once once both have answered. None needs root.
func TestAHomeNeverMadeLeavesNoLock(t *testing.T) {
	kept := &home.Kept{Root: t.TempDir(), First: 15, Last: 16}
	s, c, replies := channelServer(t, kept)
	for i := 0; i < 100; i++ {
		for _, typ := range []string{protocol.TypeHomeRetire, protocol.TypeHomeMeasure} {
			s.handle(c, &protocol.Request{V: protocol.Version, Type: typ, ID: "h", Home: "vlt_" + strconv.Itoa(i), Athanor: "ath_1"})
			if _, _, err := replies.Next(); err != nil {
				t.Fatal(err)
			}
		}
	}
	held := s.lockHome("ath_1", "vlt_both")
	waited := make(chan struct{})
	go func() {
		s.lockHome("ath_1", "vlt_both")()
		close(waited)
	}()
	for deadline := time.Now().Add(10 * time.Second); ; {
		s.mu.Lock()
		refs := s.homeOps["vlt_both"].refs
		s.mu.Unlock()
		if refs == 2 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the second request of the home did not wait for its lock")
		}
		time.Sleep(time.Millisecond) // sleep-ok: a bounded poll for the second request to wait
	}
	held()
	<-waited
	s.mu.Lock()
	left := len(s.homeOps)
	s.mu.Unlock()
	if left != 0 {
		t.Fatalf("%d home locks are left", left)
	}
}

// A retirement ends the home's sessions and removes the home; one of a home not
// made is answered alike and makes nothing.
func TestAKeptHomesRetirementEndsItsSessionsAndRemovesIt(t *testing.T) {
	k := keptKeeper(t)
	uid := testKeptFirst
	path := k.keptPath("vlt_home-retired")
	if made := k.homeRequest(t, protocol.TypeHomeMake, "m1", path, uid); made["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make: %v", made)
	}
	spawned, rc := k.spawnKept(t, "k1", `echo kept > "$HOME/notes"; echo ready; sleep 600`, path, uid)
	rc.readUntil(t, func() bool { return strings.Contains(string(rc.got[frame.StreamStdout]), "ready\n") })
	// The retirement's answer and its spawn's end, killed by it, come in either
	// order.
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeHomeRetire, ID: "x1", Home: filepath.Base(path), Athanor: k.athanorOf(filepath.Base(path))})
	got := map[string]map[string]any{}
	for len(got) < 3 {
		m := k.reply(t)
		got[m["type"].(string)] = m
	}
	if retired := got[protocol.TypeHomeRetired]; retired["id"] != "x1" ||
		got[protocol.TypeExited]["spawn_id"] != spawned || got[protocol.TypeReleased]["spawn_id"] != spawned {
		t.Fatalf("home_retire beside its spawn's end: %v", got)
	}
	if c, err := procfs.ScanUID("/proc", uid, 0); err != nil || c.Total() != 0 {
		t.Fatalf("processes of kept uid %d after its home's retirement: %+v %v", uid, c, err)
	}
	if _, err := os.Lstat(path); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("the home after its retirement: %v", err)
	}

	absent := k.keptPath("vlt_home-never")
	if retired := k.homeRequest(t, protocol.TypeHomeRetire, "x2", absent, 0); retired["type"] != protocol.TypeHomeRetired {
		t.Fatalf("home_retire of a home not made: %v", retired)
	}
	if _, err := os.Lstat(absent); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("a retirement made a home not made: %v", err)
	}
}

// ptySize is a spawn's pty of rows by cols.
func ptySize(rows, cols uint64) *protocol.PtySize {
	return &protocol.PtySize{Rows: &rows, Cols: &cols}
}

// A pty spawn's stdin, stdout and stderr are a terminal of the rows and
// columns it asked for, its controlling terminal; its stdout frames carry
// the terminal, and its stderr ends at once.
func TestAPtySpawnRunsOnATerminal(t *testing.T) {
	k := routedKeeper(t)
	req := spawnRequest(t, k.attach, "t1", `tty; [ -t 0 ] && [ -t 2 ] && echo isatty; stty size; IFS= read -r line; echo "got:$line"`, map[string]string{}, false, 64<<20)
	req.Pty = ptySize(40, 120)
	k.handleSpawn(t, req)
	spawned := k.reply(t)
	if spawned["type"] != protocol.TypeSpawned {
		t.Fatalf("pty spawn: %v", spawned)
	}
	rc := k.accept(t)
	rc.readUntil(t, func() bool { return strings.Contains(string(rc.got[frame.StreamStdout]), "40 120") })
	rc.send(t, frame.StreamStdin, []byte("hello\n"))
	rc.readUntil(t, func() bool { return false })
	out := string(rc.got[frame.StreamStdout])
	for _, want := range []string{"/dev/pts/", "isatty", "40 120", "got:hello"} {
		if !strings.Contains(out, want) {
			t.Errorf("the terminal lacks %q:\n%s", want, out)
		}
	}
	if len(rc.got[frame.StreamStderr]) != 0 || !rc.ended[frame.StreamStderr] {
		t.Fatalf("a pty spawn's stderr: %q ended %t", rc.got[frame.StreamStderr], rc.ended[frame.StreamStderr])
	}
	k.releasedPair(t, spawned["spawn_id"].(string))
}

// A resize reaches a pty spawn's terminal: the command reads the new size,
// and the keeper answers nothing.
func TestAResizeReachesAPtySpawnsTerminal(t *testing.T) {
	k := routedKeeper(t)
	req := spawnRequest(t, k.attach, "t2", `stty size; read x; stty size`, map[string]string{}, false, 64<<20)
	req.Pty = ptySize(24, 80)
	k.handleSpawn(t, req)
	spawned := k.reply(t)
	if spawned["type"] != protocol.TypeSpawned {
		t.Fatalf("pty spawn: %v", spawned)
	}
	spawnID := spawned["spawn_id"].(string)
	rc := k.accept(t)
	rc.readUntil(t, func() bool { return strings.Contains(string(rc.got[frame.StreamStdout]), "24 80") })
	resize, rerr := protocol.ParseRequest([]byte(`{"v":22,"type":"resize","spawn_id":"` + spawnID + `","rows":50,"cols":132}`))
	if rerr != nil {
		t.Fatal(rerr.Detail)
	}
	k.s.handle(k.c, resize)
	rc.send(t, frame.StreamStdin, []byte("\n"))
	rc.readUntil(t, func() bool { return false })
	if out := string(rc.got[frame.StreamStdout]); !strings.Contains(out, "24 80") || !strings.Contains(out, "50 132") {
		t.Fatalf("the terminal before and after the resize:\n%s", out)
	}
	k.releasedPair(t, spawnID)
}

// A kept spawn takes no file-size limit of its own (protocol.ResolveKept):
// its home grows past the 256 MiB ceiling, which a pooled spawn still has.
// The file is made sparse, so neither spawn's memory bound is reached.
func TestAKeptSpawnWritesPastTheFileSizeCeilingAndAPooledOneCannot(t *testing.T) {
	k := keptKeeper(t)
	uid := testKeptFirst
	path := k.keptPath("vlt_home-big")
	if made := k.homeRequest(t, protocol.TypeHomeMake, "m1", path, uid); made["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make: %v", made)
	}
	grow := `truncate -s 300M "$HOME/big" && echo grew || echo refused; sleep 60`

	kept, rc := k.spawnKept(t, "big", grow, path, uid)
	rc.readUntil(t, func() bool { return strings.Contains(string(rc.got[frame.StreamStdout]), "\n") })
	if out := string(rc.got[frame.StreamStdout]); out != "grew\n" {
		t.Fatalf("a kept spawn growing a file past 256 MiB printed %q", out)
	}
	k.release(t, kept)
	k.releasedPair(t, kept)

	pooled, _, rcP := k.spawn(t, "small", grow, map[string]string{}, false)
	rcP.readUntil(t, func() bool { return strings.Contains(string(rcP.got[frame.StreamStdout]), "\n") })
	if out := string(rcP.got[frame.StreamStdout]); out != "refused\n" {
		t.Fatalf("a pooled spawn growing a file past 256 MiB printed %q", out)
	}
	k.release(t, pooled)
	k.releasedPair(t, pooled)

	if retired := k.homeRequest(t, protocol.TypeHomeRetire, "r1", path, uid); retired["type"] != protocol.TypeHomeRetired {
		t.Fatalf("home_retire: %v", retired)
	}
}

// A disk's uid follows a pooled uid's discipline, for the person at once:
// from the release of their last spawn it is retiring until every process
// of it is gone, a child that ignores SIGTERM included; then a new home of
// theirs is made on their disk under it again.
func TestAKeptUIDIsRetiringUntilEveryProcessOfItIsGone(t *testing.T) {
	k := keptKeeper(t)
	uid := testKeptFirst
	k.share("ath_turn", "vlt_home-turn-a", "vlt_home-turn-d")
	a := k.keptPath("vlt_home-turn-a")
	b := k.keptPath("vlt_home-turn-b")
	c := k.keptPath("vlt_home-turn-c")
	d := k.keptPath("vlt_home-turn-d")
	if made := k.homeRequest(t, protocol.TypeHomeMake, "m1", a, uid); made["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make: %v", made)
	}

	// The uid runs a's spawn, whose child ignores SIGTERM.
	spawned, rc := k.spawnKept(t, "turn", `(trap "" TERM; exec sleep 600) & echo forked; sleep 600`, a, uid)
	rc.readUntil(t, func() bool { return strings.Contains(string(rc.got[frame.StreamStdout]), "forked\n") })
	if made := k.homeRequest(t, protocol.TypeHomeMake, "m2", b, uid+1); made["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make of another home beside a live uid: %v", made)
	}

	// Released, it is retiring at once: its child outlives the grace of a
	// SIGTERM it ignores, and the uid is no new home's until it is killed.
	grace := int64(2000)
	k.s.handleRelease(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeRelease, SpawnID: spawned, GraceMs: &grace})
	if made := k.homeRequest(t, protocol.TypeHomeMake, "m3", c, uid+2); made["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make beside a retiring uid: %v", made)
	}
	k.releasedPair(t, spawned)
	deadline := time.Now().Add(30 * time.Second)
	for {
		k.s.mu.Lock()
		retiring := k.s.keptRetiring[uid]
		k.s.mu.Unlock()
		if retiring == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the uid is still retiring")
		}
		time.Sleep(20 * time.Millisecond)
	}
	if c, err := procfs.ScanUID("/proc", uid, 0); err != nil || c.Total() != 0 {
		t.Fatalf("processes of kept uid %d once it retired: %+v %v", uid, c, err)
	}
	if made := k.homeRequest(t, protocol.TypeHomeMake, "m4", d, uid); made["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make of the person's next home on the retired uid: %v", made)
	}
	for i, path := range []string{a, b, c, d} {
		if retired := k.homeRequest(t, protocol.TypeHomeRetire, "r"+strconv.Itoa(i), path, uid); retired["type"] != protocol.TypeHomeRetired {
			t.Fatalf("home_retire: %v", retired)
		}
	}
}

// A process of the person that takes seconds to end once killed, as one
// that deletes a large file does, holds their next start up for as long and
// refuses it nothing.
func TestAPersonsNextStartWaitsForAProcessSlowToEnd(t *testing.T) {
	k := keptKeeper(t)
	uid := testKeptFirst
	path := k.keptPath("vlt_slow")
	if made := k.homeRequest(t, protocol.TypeHomeMake, "m1", path, uid); made["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make: %v", made)
	}
	first, rc := k.spawnKept(t, "first", `echo started; sleep 600`, path, uid)
	rc.readUntil(t, func() bool { return strings.Contains(string(rc.got[frame.StreamStdout]), "started\n") })
	next := keptRequest(t, k.attach, "next", "true", path, nil)
	if placed := k.placeOf(t, next.Place, k.kind(), k.athanorOf("vlt_slow")); placed["type"] != protocol.TypePlaced {
		t.Fatalf("the place answered %v", placed)
	}
	letEnd := slowToEnd(t, uid)
	k.release(t, first)
	go k.s.handleSpawn(k.c, next)
	time.Sleep(3 * time.Second) // sleep-ok: how long the killed process takes to end
	letEnd()
	for {
		switch m := k.reply(t); {
		case m["type"] == protocol.TypeSpawned:
			k.accept(t)
			return
		case m["type"] == protocol.TypeError:
			t.Fatalf("the person's next start answered %v", m)
		}
	}
}

// slowToEnd starts a process of uid that, once killed, ends only when what
// is answered is called: this test's thread traces it and is told of its
// exit before it is through.
func slowToEnd(t *testing.T, uid int) func() {
	t.Helper()
	pid, err := syscall.ForkExec("/bin/sleep", []string{"sleep", "600"}, &syscall.ProcAttr{Dir: "/",
		Sys: &syscall.SysProcAttr{Ptrace: true, Credential: &syscall.Credential{Uid: uint32(uid), Gid: uint32(uid), Groups: []uint32{}}}})
	if err != nil {
		t.Fatal(err)
	}
	eventually(t, "the traced process to stop at its start", func() bool {
		return unix.PtraceSetOptions(pid, unix.PTRACE_O_TRACEEXIT|unix.PTRACE_O_EXITKILL) == nil
	})
	if err := unix.PtraceCont(pid, 0); err != nil {
		t.Fatal(err)
	}
	return func() {
		if err := unix.PtraceCont(pid, 0); err != nil {
			t.Fatalf("the process was not at its exit: %v", err)
		}
	}
}

// A disk's uid whose retirement cannot finish (something of it outside its
// disk that it cannot remove) is quarantined: no spawn of any of the
// person's programs takes it, until the sweeper's retry finds nothing
// left. A space sees no
// writable place outside its home, so the test leaves the entry itself.
func TestAKeptUIDWhoseRetirementCannotFinishIsQuarantined(t *testing.T) {
	k := keptKeeper(t)
	uid := testKeptFirst
	path := k.keptPath("vlt_home-quarantine")
	if made := k.homeRequest(t, protocol.TypeHomeMake, "m1", path, uid); made["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make: %v", made)
	}
	pinned := filepath.Join(k.s.roots.Dirs[0], "pinned")
	if err := os.Mkdir(pinned, 0o777); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(pinned, 0o777); err != nil {
		t.Fatal(err)
	}
	leaveOwned(t, filepath.Join(pinned, "left"), uid)
	spawned, rc := k.spawnKept(t, "left", `echo started; sleep 600`, path, uid)
	rc.readUntil(t, func() bool { return strings.Contains(string(rc.got[frame.StreamStdout]), "started\n") })
	// The uid can no longer remove what it left there.
	if err := os.Chmod(pinned, 0o555); err != nil {
		t.Fatal(err)
	}
	k.release(t, spawned)
	k.releasedPair(t, spawned)
	deadline := time.Now().Add(60 * time.Second)
	for {
		k.s.mu.Lock()
		_, quarantined := k.s.keptQuarantined[uid]
		k.s.mu.Unlock()
		if quarantined {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the uid was not quarantined")
		}
		time.Sleep(20 * time.Millisecond)
	}
	if made := k.homeRequest(t, protocol.TypeHomeMake, "m2", k.keptPath("vlt_home-other"), uid+1); made["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make beside a quarantined uid: %v", made)
	}
	k.handleSpawn(t, keptRequest(t, k.attach, "again", "true", path, nil))
	if busy := k.reply(t); busy["code"] != protocol.CodeUIDBusy {
		t.Fatalf("a spawn on a quarantined uid: %v", busy)
	}
	k.share(k.athanorOf("vlt_home-quarantine"), "vlt_home-sibling")
	sibling := k.keptPath("vlt_home-sibling")
	if made := k.homeRequest(t, protocol.TypeHomeMake, "m3", sibling, uid); made["type"] != protocol.TypeHomeMade {
		t.Fatalf("home_make of the person's other program beside the quarantine: %v", made)
	}
	k.handleSpawn(t, keptRequest(t, k.attach, "sibling", "true", sibling, nil))
	if busy := k.reply(t); busy["code"] != protocol.CodeUIDBusy {
		t.Fatalf("a spawn of the person's other program on the quarantined uid: %v", busy)
	}

	if err := os.Chmod(pinned, 0o777); err != nil {
		t.Fatal(err)
	}
	k.s.sweepKept()
	k.s.mu.Lock()
	_, quarantined := k.s.keptQuarantined[uid]
	k.s.mu.Unlock()
	if quarantined {
		t.Fatal("the sweeper's retry left the uid quarantined")
	}
	if retired := k.homeRequest(t, protocol.TypeHomeRetire, "r1", path, uid); retired["type"] != protocol.TypeHomeRetired {
		t.Fatalf("home_retire: %v", retired)
	}
}

// A new disk's uid is the lowest that nothing takes: no folder or process
// (home.Kept.Taken), no make in flight, and no state of the keeper's own,
// retiring, quarantined or live; the uid drawn is held until its make ends,
// and a reading after that sees its disk. None needs root.
func TestANewHomesUIDIsTheLowestNothingHolds(t *testing.T) {
	s := &server{cfg: Config{Kept: &home.Kept{Root: "/k", First: 10, Last: 16}}}
	s.keptMaps()
	s.keptLive[10] = 1
	s.keptRetiring[11] = make(chan struct{})
	s.keptQuarantined[12] = "/k/q"
	s.keptMaking[13] = true
	folders := map[int]bool{14: true}
	reading := func() (map[int]bool, error) { return maps.Clone(folders), nil }
	var drawn []int
	for {
		uid, ok, err := s.drawKept(reading)
		if err != nil {
			t.Fatal(err)
		}
		if !ok {
			break
		}
		drawn = append(drawn, uid)
	}
	if !reflect.DeepEqual(drawn, []int{15, 16}) {
		t.Fatalf("drew %v", drawn)
	}
	// 15's make made its home and ended: the next reading holds it.
	folders[15] = true
	s.unmakeKept(15)
	if uid, ok, _ := s.drawKept(reading); ok {
		t.Fatalf("after 15's home was made, drew %d", uid)
	}
	// 16's make failed and left no folder: 16 is free again.
	s.unmakeKept(16)
	if uid, ok, _ := s.drawKept(reading); !ok || uid != 16 {
		t.Fatalf("after 16's make failed, drew %d %t", uid, ok)
	}
	if _, _, err := s.drawKept(func() (map[int]bool, error) { return nil, errors.New("unreadable") }); err == nil {
		t.Fatal("a reading that fails drew a uid")
	}
}

// Two homes never get one uid: a make that ends while another draw's
// reading is under way, which saw no folder of the first home's uid, does
// not free that uid to the draw. The second draw's reading is held while
// the first make ends; the end waits for the draw, which takes the next
// uid. None needs root.
func TestAMakeEndingDuringAnotherDrawsReadingKeepsItsUID(t *testing.T) {
	s := &server{cfg: Config{Kept: &home.Kept{Root: "/k", First: 15, Last: 16}}}
	var mu sync.Mutex
	folders := map[int]bool{}
	reading := func() (map[int]bool, error) {
		mu.Lock()
		defer mu.Unlock()
		return maps.Clone(folders), nil
	}
	first, ok, err := s.drawKept(reading)
	if err != nil || !ok || first != 15 {
		t.Fatalf("the first draw: %d %t %v", first, ok, err)
	}
	read, release := make(chan struct{}), make(chan struct{})
	second := make(chan int, 1)
	go func() {
		uid, _, _ := s.drawKept(func() (map[int]bool, error) {
			stale, err := reading()
			close(read)
			<-release
			return stale, err
		})
		second <- uid
	}()
	<-read
	// The first home is made and its make ends while the second reading,
	// which saw no folder of 15, is still answering.
	ended := make(chan struct{})
	go func() {
		mu.Lock()
		folders[first] = true
		mu.Unlock()
		s.unmakeKept(first)
		close(ended)
	}()
	select {
	case <-ended:
	case <-time.After(200 * time.Millisecond): // sleep-ok: the make's end waits for the draw, so it is given time to come first
	}
	close(release)
	if uid := <-second; uid == first {
		t.Fatalf("the second home drew uid %d, the first home's", uid)
	}
	<-ended
}

// channelServer is a server on one end of a socketpair, keeping homes under
// kept, and a reader of what it sends.
func channelServer(t *testing.T, kept *home.Kept) (*server, *client, *protocol.LineReader) {
	t.Helper()
	fds, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	ours, theirs := os.NewFile(uintptr(fds[0]), "channel"), os.NewFile(uintptr(fds[1]), "client-channel")
	t.Cleanup(func() { ours.Close(); theirs.Close() })
	s := &server{cfg: Config{Kept: kept}, log: logx.NewWriter(io.Discard, "cyfr-locus", false), ledger: admission.New(testWork, false),
		keptOps: map[int]*sync.Mutex{}, waiters: map[int]*child{}}
	reaping(t, s)
	c := testClient(ours, pool.Spec{Name: "backends", Reach: pool.ReachRouted}, Account{})
	c.role.spec.Kept = true
	return s, c, protocol.NewLineReader(theirs)
}

// A disk that holds its most homes refuses another as capacity, writing no
// record past what a keeper's boot reads, and still answers a make of a home
// it holds. None needs root.
func TestADiskAtItsMostHomesRefusesAnother(t *testing.T) {
	me := os.Getuid()
	kept := &home.Kept{Root: t.TempDir(), First: me, Last: me}
	if err := os.Mkdir(filepath.Join(kept.Root, home.DisksDir), 0o700); err != nil {
		t.Fatal(err)
	}
	s, c, replies := channelServer(t, kept)
	full := home.Disk{Athanor: "ath_full", Form: home.FormDirectory, UID: me, Homes: []string{}}
	for i := 0; i < home.MaxDiskHomes; i++ {
		full = full.With(fmt.Sprintf("vlt_%05d", i))
	}
	if err := s.putDisk(full); err != nil {
		t.Fatal(err)
	}
	s.handle(c, &protocol.Request{V: protocol.Version, Type: protocol.TypeHomeMake, ID: "m", Home: "vlt_more", Athanor: "ath_full"})
	line, _, err := replies.Next()
	if err != nil {
		t.Fatal(err)
	}
	if want := `{"v":22,"type":"error","id":"m","code":"capacity"}`; string(line) != want {
		t.Fatalf("a make past the disk's most homes answered %s", line)
	}
	s.mu.Lock()
	held := len(s.disks["ath_full"].Homes)
	s.mu.Unlock()
	if held != home.MaxDiskHomes {
		t.Fatalf("the disk records %d homes", held)
	}
}

// A disk_list pages every disk that has a record, in byte order of their athanors,
// each with its homes in order: a disk that holds none is listed too, and one whose
// homes end a page goes on in the next. A folder under the root no record holds is
// not listed. None needs root.
func TestDiskListPagesTheDisksInOrder(t *testing.T) {
	me := os.Getuid()
	kept := &home.Kept{Root: t.TempDir(), First: me, Last: me + 2}
	if err := os.Mkdir(filepath.Join(kept.Root, home.DisksDir), 0o700); err != nil {
		t.Fatal(err)
	}
	s, c, replies := channelServer(t, kept)
	disks := []home.Disk{{Athanor: "ath_a", Form: home.FormDirectory, UID: me}, {Athanor: "ath_b", Form: home.FormDirectory, UID: me + 1}, {Athanor: "ath_c", Form: home.FormDirectory, UID: me + 2}}
	for i := 0; i < protocol.MaxDiskList+1; i++ {
		of := 0
		if i > 1 {
			of = 2
		}
		disks[of] = disks[of].With(fmt.Sprintf("vlt_%04d", i))
	}
	for _, d := range disks {
		if err := s.putDisk(d); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Mkdir(filepath.Join(kept.Root, "vlt_old"), 0o700); err != nil {
		t.Fatal(err)
	}
	list := func(after *protocol.Cursor) protocol.Disks {
		t.Helper()
		s.handle(c, &protocol.Request{V: protocol.Version, Type: protocol.TypeDiskList, ID: "l", After: after})
		line, _, err := replies.Next()
		if err != nil {
			t.Fatal(err)
		}
		reply, err := protocol.ParseReply(line)
		page, is := reply.(protocol.Disks)
		if err != nil || !is {
			t.Fatalf("disk_list answered %s: %v", line, err)
		}
		return page
	}
	of := func(i int, homes []string) protocol.Disk {
		return protocol.Disk{Athanor: disks[i].Athanor, Homes: homes}
	}
	// Two homes, the disk that holds none, and as many of the last disk's as the
	// page has left.
	split := protocol.MaxDiskList - 3
	first := list(nil)
	if want := []protocol.Disk{of(0, disks[0].Homes), of(1, []string{}), of(2, disks[2].Homes[:split])}; !first.More || !reflect.DeepEqual(first.Disks, want) {
		t.Fatalf("the first page: %+v", first)
	}
	second := list(first.Last())
	if want := []protocol.Disk{of(2, disks[2].Homes[split:])}; second.More || !reflect.DeepEqual(second.Disks, want) {
		t.Fatalf("the second page: %+v", second)
	}
	if last := list(second.Last()); len(last.Disks) != 0 || last.More {
		t.Fatalf("the page after the last home: %+v", last)
	}
	// After a disk with none, what follows is the next disk, or a home made on it
	// since.
	after := protocol.AfterDisk(protocol.DiskEntry{Athanor: "ath_b"})
	if next := list(after); next.Disks[0].Athanor != "ath_c" {
		t.Fatalf("after a disk with no home: %+v", next.Disks[0])
	}
	if err := s.putDisk(disks[1].With("vlt_new")); err != nil {
		t.Fatal(err)
	}
	if next := list(after); !reflect.DeepEqual(next.Disks[0], of(1, []string{"vlt_new"})) {
		t.Fatalf("after a disk that has one since: %+v", next.Disks[0])
	}
}

// Where the machine's disks take the image form, a person's first home makes
// their disk's record and then its image, with no folder: the homes are made
// inside it, by their VM's keeper. A second home is recorded on the same
// image, which stands as it was. A home of an image is measured, reset and
// retired by its person's VM alone: here, with none, each is refused. The
// image is its disk's uid's, which the keeper makes it as: root alone does.
func TestAnImageDiskIsRecordedAndMadeWithNoFolder(t *testing.T) {
	if _, err := os.Stat(home.Mke2fs); err != nil {
		t.Skipf("this host has no %s: %v", home.Mke2fs, err)
	}
	if os.Getuid() != 0 {
		t.Skip("making an image as its disk's uid needs root")
	}
	// The disk's uid is one no process holds: no folder of it is made.
	const free = 59999
	kept := &home.Kept{Root: t.TempDir(), First: free, Last: free}
	if err := os.Mkdir(filepath.Join(kept.Root, home.DisksDir), 0o700); err != nil {
		t.Fatal(err)
	}
	// The root as the shipped one is, so its disk's uid makes its image in it.
	for path, mode := range map[string]os.FileMode{filepath.Dir(kept.Root): 0o711, kept.Root: os.ModeSticky | 0o773} {
		if err := os.Chmod(path, mode); err != nil {
			t.Fatal(err)
		}
	}
	s, c, replies := channelServer(t, kept)
	s.imageDisks = true
	recorded := func() home.Disk {
		s.mu.Lock()
		defer s.mu.Unlock()
		if d := s.disks["ath_1"]; d != nil {
			return *d
		}
		return home.Disk{}
	}
	next := func() string {
		line, _, err := replies.Next()
		if err != nil {
			t.Fatal(err)
		}
		return string(line)
	}
	s.handle(c, &protocol.Request{V: protocol.Version, Type: protocol.TypeHomeMake, ID: "m1", Home: "vlt_a", Athanor: "ath_1"})
	if got, want := next(), fmt.Sprintf(`{"v":22,"type":"home_made","id":"m1","uid":%d}`, free); got != want {
		t.Fatalf("the first make answered %s, want %s", got, want)
	}
	if d := recorded(); d.Form != home.FormImage || !d.Holds("vlt_a") {
		t.Fatalf("the record reads %+v", d)
	}
	img, err := os.Lstat(kept.ImagePath("ath_1"))
	if err != nil || img.Size() != home.ImageBytes {
		t.Fatalf("the image: %v %v", img, err)
	}
	if st := img.Sys().(*syscall.Stat_t); st.Uid != free || st.Gid != free || img.Mode().Perm() != 0o600 {
		t.Fatalf("the image is %d:%d %s, not its disk's uid's alone", st.Uid, st.Gid, img.Mode())
	}
	if _, err := os.Lstat(kept.DiskPath("ath_1")); !os.IsNotExist(err) {
		t.Fatalf("an image's disk has a folder: %v", err)
	}
	s.handle(c, &protocol.Request{V: protocol.Version, Type: protocol.TypeHomeMake, ID: "m2", Home: "vlt_b", Athanor: "ath_1"})
	if got := next(); !strings.Contains(got, `"type":"home_made"`) {
		t.Fatalf("the second make answered %s", got)
	}
	if d := recorded(); !d.Holds("vlt_a") || !d.Holds("vlt_b") {
		t.Fatalf("the record reads %+v", d)
	}
	again, err := os.Lstat(kept.ImagePath("ath_1"))
	if err != nil || !os.SameFile(img, again) || !again.ModTime().Equal(img.ModTime()) {
		t.Fatalf("the second home made the image again: %v", err)
	}
	for _, typ := range []string{protocol.TypeHomeMeasure, protocol.TypeHomeRetire} {
		s.handle(c, &protocol.Request{V: protocol.Version, Type: typ, ID: "r", Home: "vlt_a", Athanor: "ath_1"})
		if got := next(); got != `{"v":22,"type":"error","id":"r","code":"unavailable"}` {
			t.Errorf("a %s of an image's home with no VM answered %s", typ, got)
		}
	}
	if d := recorded(); !d.Holds("vlt_a") {
		t.Fatalf("a refused retirement changed the record: %+v", d)
	}
}

// A disk's image is made by mke2fs as the keeper's own child: started by
// the keeper's start and reaped by its reaper, which takes every child of
// the keeper's that exits and hands the maker its end, so the making's wait
// is never taken from it (startTool). None needs root.
func TestAnImagesMakerIsTheKeepersOwnChild(t *testing.T) {
	me := os.Getuid()
	if me != os.Getgid() {
		t.Skipf("a disk's image is its uid's and its group's, and this test's uid %d is not its gid %d", me, os.Getgid())
	}
	kept := &home.Kept{Root: t.TempDir(), First: me, Last: me}
	if err := os.Mkdir(filepath.Join(kept.Root, home.DisksDir), 0o700); err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	pidFile, goFile := filepath.Join(dir, "pid"), filepath.Join(dir, "go")
	maker := filepath.Join(dir, "mke2fs")
	script := "#!/bin/sh\necho $$ > " + pidFile + "\nwhile [ ! -e " + goFile + " ]; do sleep 0.01; done # sleep-ok: the stand-in maker waits for the test's look at it\n"
	if err := os.WriteFile(maker, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	saved := home.Mke2fs
	home.Mke2fs = maker
	t.Cleanup(func() { home.Mke2fs = saved })
	s, c, replies := channelServer(t, kept)
	s.imageDisks = true
	// The person's disk is recorded as this test's uid's: no uid is allotted
	// to it, which runs the test.
	if err := s.putDisk(home.Disk{Athanor: "ath_1", Form: home.FormImage, UID: me, Homes: []string{}}); err != nil {
		t.Fatal(err)
	}
	go s.handle(c, &protocol.Request{V: protocol.Version, Type: protocol.TypeHomeMake, ID: "m1", Home: "vlt_a", Athanor: "ath_1"})
	pid := 0
	eventually(t, "the maker's start", func() bool {
		raw, err := os.ReadFile(pidFile)
		if err == nil {
			pid, err = strconv.Atoi(strings.TrimSpace(string(raw)))
		}
		return err == nil
	})
	s.mu.Lock()
	ours := s.waiters[pid] != nil
	s.mu.Unlock()
	if err := os.WriteFile(goFile, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	line, _, err := replies.Next()
	if err != nil {
		t.Fatal(err)
	}
	if !ours {
		t.Fatalf("the image's maker %d is no child the keeper's reaper hands its end to", pid)
	}
	if want := fmt.Sprintf(`{"v":22,"type":"home_made","id":"m1","uid":%d}`, me); string(line) != want {
		t.Fatalf("the make answered %s, want %s", line, want)
	}
	if _, err := os.Lstat(kept.ImagePath("ath_1")); err != nil {
		t.Fatalf("the image: %v", err)
	}
}
