// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/packview"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
)

// Homes of one keeper apart: two of them, whose people have the same ids and
// call their kept homes the same.

// rootEntries are the names of what is in dir.
func rootEntries(t *testing.T, dir string) []string {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	names := make([]string, len(entries))
	for i, e := range entries {
		names[i] = e.Name()
	}
	return names
}

// ask has the keeper answer line, and answers its reply.
func (k *keeper) ask(t *testing.T, line string) map[string]any {
	t.Helper()
	k.s.handle(k.c, parsed(t, line))
	return k.reply(t)
}

func homeAsk(typ, athanor, id string) string {
	return `{"v":18,"type":"` + typ + `","id":"h","home":"` + id + `","athanor":"` + athanor + `"}`
}

// On the real kernel, two homes' people of one id have a disk each, of a uid of
// its own, in their own home's folder, and a program of each sees its home where
// a home of nobody's folder would be, with what it wrote and nothing of the
// other's. A reset, a retirement, a measure, a list and a removal of the one's
// find the one's alone, and what only the other has is absent to them.
func TestTwoHomesPeopleOfOneIDHaveADiskEach(t *testing.T) {
	k := keptKeeper(t)
	k.s.packs = packview.New(*k.s.cfg.Kept)
	folder := runsForHomes(t, k.s, k.c.role)
	knows(t, folder, aHome, "a")
	knows(t, folder, otherHome, "b")
	kept := k.s.cfg.Kept
	const one, other = aHome + "/ath_1", otherHome + "/ath_1"
	uids := map[string]int{}
	for i, athanor := range []string{one, other} {
		m := k.ask(t, homeAsk("home_make", athanor, "vlt_a"))
		if m["type"] != protocol.TypeHomeMade {
			t.Fatalf("%s's make answered %v", athanor, m)
		}
		uids[athanor] = int(m["uid"].(float64))
		if uids[athanor] != testKeptFirst+i {
			t.Errorf("%s's disk is of uid %d", athanor, uids[athanor])
		}
		if err := home.CheckKeptHome(kept.HomePath(athanor, "vlt_a"), uids[athanor]); err != nil {
			t.Error(err)
		}
	}
	if got := rootEntries(t, kept.Root); !slices.Equal(got, []string{aHome, otherHome}) {
		t.Errorf("the kept root holds %v", got)
	}
	for _, home := range []string{aHome, otherHome} {
		if got := rootEntries(t, kept.Of(home).Root); len(got) != 2 || got[0] != ".disks" {
			t.Errorf("%s's folder holds %v", home, got)
		}
	}

	// Each program writes to its home, by the path it is told, which says nothing
	// of the home's; the other's is nowhere in its space.
	seen := kept.HomePath("ath_1", "vlt_a")
	run := func(id, athanor, script string) string {
		t.Helper()
		k.share(athanor, "vlt_a")
		spawnID, rc := k.spawnKept(t, id, script+"; echo done", seen, uids[athanor])
		rc.readUntil(t, func() bool { return strings.Contains(string(rc.got[frame.StreamStdout]), "done\n") })
		out := string(rc.got[frame.StreamStdout])
		k.release(t, spawnID)
		for m := k.reply(t); m["type"] != "released"; m = k.reply(t) {
		}
		return strings.TrimSuffix(out, "done\n")
	}
	for i, athanor := range []string{one, other} {
		out := run(fmt.Sprint("s", i), athanor, `echo "$HOME"; pwd; echo "${PATH#/opt/cyfr/bin:}" | cut -d: -f1; echo of-`+athanor+` > note; ls `+kept.Root)
		if want := strings.Join([]string{seen, seen, seen + "/.local/bin", filepath.Base(kept.DiskPath("ath_1")), ""}, "\n"); out != want {
			t.Errorf("%s's program saw\n%s, want\n%s", athanor, out, want)
		}
		raw := ""
		if err := home.AsFileIDs(uids[athanor], uids[athanor], func() error {
			text, err := os.ReadFile(filepath.Join(kept.HomePath(athanor, "vlt_a"), "note"))
			raw = string(text)
			return err
		}); err != nil || raw != "of-"+athanor+"\n" {
			t.Errorf("%s's home holds %q, %v", athanor, raw, err)
		}
	}

	lists := func(home string) string {
		t.Helper()
		m := k.ask(t, `{"v":18,"type":"home_list","id":"l","home_id":"`+home+`"}`)
		return fmt.Sprint(m["homes"], m["next"])
	}
	list := func(athanor string, ids ...string) string {
		all := make([]any, len(ids))
		for i, id := range ids {
			all[i] = map[string]any{"home": id, "athanor": athanor}
		}
		return fmt.Sprint(all, any(nil))
	}
	if m := k.ask(t, homeAsk("home_make", other, "vlt_theirs")); m["type"] != protocol.TypeHomeMade {
		t.Fatalf("a make answered %v", m)
	}
	if got, want := lists(aHome), list(one, "vlt_a"); got != want {
		t.Errorf("the one home's list is %s, want %s", got, want)
	}
	if got, want := lists(otherHome), list(other, "vlt_a", "vlt_theirs"); got != want {
		t.Errorf("the other's is %s, want %s", got, want)
	}
	// What the other has by an id is nothing to the one: absent, and its own to
	// make.
	if m := k.ask(t, homeAsk("home_measure", one, "vlt_theirs")); m["code"] != protocol.CodeHomeAbsent {
		t.Errorf("a measure of what only the other has answered %v", m)
	}
	if m := k.ask(t, homeAsk("home_retire", one, "vlt_theirs")); m["type"] != protocol.TypeHomeRetired {
		t.Errorf("a retirement of what only the other has answered %v", m)
	}
	if m := k.ask(t, homeAsk("home_make", one, "vlt_theirs")); m["type"] != protocol.TypeHomeMade || int(m["uid"].(float64)) != uids[one] {
		t.Errorf("a make of what the other has too answered %v", m)
	}
	// Within one home it is as ever another person's.
	if m := k.ask(t, homeAsk("home_make", aHome+"/ath_2", "vlt_a")); m["code"] != protocol.CodeBadRequest {
		t.Errorf("a make of another person's in one home answered %v", m)
	}

	// A session of the other's is in its home of that id through all of it.
	k.share(other, "vlt_a")
	_, stays := k.spawnKept(t, "stays", "cat", seen, uids[other])
	intact := func(what string) {
		t.Helper()
		stays.send(t, frame.StreamStdin, []byte("after the "+what+"\n"))
		stays.readUntil(t, func() bool { return strings.Contains(string(stays.got[frame.StreamStdout]), "after the "+what+"\n") })
		if stays.eof {
			t.Fatalf("the one's %s ended the other's session", what)
		}
		if out := run("i-"+what, other, "cat note"); out != "of-"+other+"\n" {
			t.Errorf("after the one's %s the other's program reads %q", what, out)
		}
	}
	if m := k.ask(t, homeAsk("home_reset", one, "vlt_a")); m["type"] != protocol.TypeHomeMade {
		t.Errorf("a reset answered %v", m)
	}
	if out := run("s2", one, "ls"); strings.Contains(out, "note") {
		t.Errorf("after its reset the one's home holds %q", out)
	}
	intact("reset")
	if m := k.ask(t, homeAsk("home_retire", one, "vlt_a")); m["type"] != protocol.TypeHomeRetired {
		t.Errorf("a retirement answered %v", m)
	}
	intact("retirement")
	if m := k.ask(t, `{"v":18,"type":"disk_remove","id":"r","athanor":"`+one+`"}`); m["state"] != protocol.DiskRemoved {
		t.Errorf("a removal answered %v", m)
	}
	if _, err := os.Lstat(kept.DiskPath(one)); !os.IsNotExist(err) {
		t.Errorf("the one's disk after its removal: %v", err)
	}
	intact("removal")
	if got, want := lists(aHome), fmt.Sprint([]any{}, any(nil)); got != want {
		t.Errorf("after its removal the one home's list is %s", got)
	}
	if got, want := lists(otherHome), list(other, "vlt_a", "vlt_theirs"); got != want {
		t.Errorf("after the one's removal the other's is %s, want %s", got, want)
	}
}

// Each home is told what its own people used, and what is nobody's, and nothing
// of another's.
func TestAReportIsOfOneHome(t *testing.T) {
	k := newVMKeeper(t)
	folder := runsForHomes(t, k.s, k.c.role)
	knows(t, folder, aHome, "a")
	knows(t, folder, otherHome, "b")
	for _, athanor := range []string{mine, theirs, otherHome + "/ath_b"} {
		k.disk(t, athanor, folderOf(athanor))
		_, conn := k.session(t, "s-"+nameOf(athanor), athanor, folderOf(athanor), nil)
		t.Cleanup(func() { _ = conn.Close() })
	}
	nobodys := &admission.Entry{Role: "backends", Kind: protocol.KindProgram, Ref: placeRef{c: k.c, id: "nobodys"}}
	k.s.mu.Lock()
	k.s.admit(k.s.ledger.Place(nobodys, now()))
	k.s.ledger.Read(nobodys, 1<<20, false, 0, now())
	k.s.mu.Unlock()
	k.expect(t, protocol.TypePlaced)
	for home, want := range map[string][]string{aHome: {"", mine}, otherHome: {"", theirs, otherHome + "/ath_b"}} {
		k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeReport, ID: "r", HomeID: home})
		m := k.next(t)
		report, is := m["report"].(map[string]any)
		if !is {
			t.Fatalf("the report answered %v", m)
		}
		whose := map[string]bool{}
		for _, c := range report["counters"].([]any) {
			athanor, _ := c.(map[string]any)["athanor"].(string)
			whose[athanor] = true
		}
		var got []string
		for athanor := range whose {
			got = append(got, athanor)
		}
		slices.Sort(got)
		if !slices.Equal(got, want) {
			t.Errorf("%s is told of %q, want %q", home, got, want)
		}
	}
}

// Whatever is asked for a home that is not known here is refused as that,
// whoever's else is known, and so is what names no home; nothing is made of it.
func TestWhatIsAskedForAHomeThatIsNotKnownIsRefused(t *testing.T) {
	k := newVMKeeper(t)
	folder := runsForHomes(t, k.s, k.c.role)
	knows(t, folder, aHome, "a")
	digest := "sha256:" + testGeneration
	asks := func(athanor string) []string {
		return []string{
			placeOf("x", protocol.KindProgram, athanor),
			strings.Replace(homeAsk("home_make", athanor, "vlt_a"), `"h"`, `"x"`, 1),
			strings.Replace(homeAsk("home_measure", athanor, "vlt_a"), `"h"`, `"x"`, 1),
			strings.Replace(homeAsk("home_reset", athanor, "vlt_a"), `"h"`, `"x"`, 1),
			strings.Replace(homeAsk("home_retire", athanor, "vlt_a"), `"h"`, `"x"`, 1),
			`{"v":18,"type":"disk_remove","id":"x","athanor":"` + athanor + `"}`,
			`{"v":18,"type":"packs_hold","id":"x","athanor":"` + athanor + `","lifetime":"l","digest":"` + digest + `"}`,
			`{"v":18,"type":"packs_put","id":"x","athanor":"` + athanor + `","lifetime":"l","digest":"` + digest + `","seq":0,"last":false,"data":""}`,
		}
	}
	lines := append(asks(theirs), asks("ath_a")...)
	lines = append(lines, asks("nobodyshomeisthis/ath_a")...)
	for _, ask := range []string{`"type":"home_list"`, `"type":"report","after":0`} {
		lines = append(lines, `{"v":18,`+ask+`,"id":"x","home_id":"`+otherHome+`"}`, `{"v":18,`+ask+`,"id":"x"}`)
	}
	lines = append(lines, `{"v":18,"type":"home_key","id":"x","home_id":"`+otherHome+`"}`)
	for _, line := range lines {
		k.s.handle(k.c, parsed(t, line))
		if m := k.next(t); m["type"] != protocol.TypeError || m["id"] != "x" || m["code"] != protocol.CodeUnknownHome {
			t.Errorf("%s\nanswered %v", line, m)
		}
	}
	if got := rootEntries(t, k.kept.Root); !slices.Equal(got, []string{".disks"}) {
		t.Errorf("the kept root holds %v", got)
	}
	k.s.mu.Lock()
	if len(k.s.disks)+len(k.s.vms)+len(k.c.places) != 0 {
		t.Errorf("it holds %d disks, %d VMs and %d places", len(k.s.disks), len(k.s.vms), len(k.c.places))
	}
	k.s.mu.Unlock()
	// The known home's are answered as ever.
	for _, line := range []string{placeOf("ok", protocol.KindProgram, mine), `{"v":18,"type":"home_list","id":"ok","home_id":"` + aHome + `"}`,
		`{"v":18,"type":"report","after":0,"id":"ok","home_id":"` + aHome + `"}`, `{"v":18,"type":"disk_remove","id":"ok","athanor":"` + aHome + `/ath_9"}`} {
		k.s.handle(k.c, parsed(t, line))
		if m := k.next(t); m["type"] == protocol.TypeError {
			t.Errorf("%s\nanswered %v", line, m)
		}
	}
}

// A keeper that runs for no home, as a person's VM's, is asked for people whose
// home nobody names, and refuses none for it.
func TestAKeeperThatRunsForNoHomeAsksForNone(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	for _, line := range []string{placeOf("ok", protocol.KindProgram, "ath_a"), `{"v":18,"type":"home_list","id":"ok"}`, `{"v":18,"type":"report","after":0,"id":"ok"}`} {
		k.s.handle(k.c, parsed(t, line))
		if m := k.next(t); m["type"] == protocol.TypeError || strings.Contains(line, "home_list") && fmt.Sprint(m["homes"]) != "[map[athanor:ath_a home:vlt_a1]]" {
			t.Errorf("%s\nanswered %v", line, m)
		}
	}
}

// Two homes' people of one id have a VM each, on an image, a record and packs of
// their own home's, and the keeper of each VM is asked for its person as their
// home knows them, their packs' too: so an image is the same whoever keeps it.
func TestTwoHomesPeopleOfOneIDHaveAVMEach(t *testing.T) {
	k := newVMKeeper(t)
	folder := runsForHomes(t, k.s, k.c.role)
	knows(t, folder, aHome, "a")
	knows(t, folder, otherHome, "b")
	digest := "sha256:" + testGeneration
	for _, athanor := range []string{mine, theirs} {
		k.disk(t, athanor, folderOf(athanor))
		givePacks(t, k.kept, athanor)
		id := nameOf(athanor)
		k.place(t, "p-"+id, athanor)
		req := k.spawnReq(id, "p-"+id, folderOf(athanor), nil)
		req.Packs = &protocol.SpawnPacks{Athanor: athanor, Digest: digest}
		k.s.handleSpawn(k.c, req)
		k.expect(t, "spawned")
	}
	one, other := k.machineOfAthanor(mine), k.machineOfAthanor(theirs)
	vms := k.guest.booted()
	if one == nil || other == nil || one == other || len(vms) != 2 {
		t.Fatalf("%d VMs run, the one's %p and the other's %p", len(vms), one, other)
	}
	for i, athanor := range []string{mine, theirs} {
		of, local := locushomes.Of(athanor)
		root := filepath.Join(k.kept.Root, of)
		if vms[i].boot.Disk != filepath.Join(root, home.Person(local)+".img") || vms[i].boot.KeptRoot != k.kept.Root {
			t.Errorf("%s's VM is on %s, under %s", athanor, vms[i].boot.Disk, vms[i].boot.KeptRoot)
		}
		if got := rootEntries(t, root); len(got) != 3 {
			t.Errorf("%s's home's folder holds %v", athanor, got)
		}
	}
	k.guest.mu.Lock()
	named := map[string]int{}
	for _, req := range k.guest.seen {
		if athanor, is := req["athanor"]; is {
			named[fmt.Sprint(req["type"], " ", athanor)]++
		}
		if packs, is := req["packs"].(map[string]any); is {
			named[fmt.Sprint("packs ", packs["athanor"])]++
		}
	}
	k.guest.mu.Unlock()
	for what, n := range named {
		if !strings.HasSuffix(what, " ath_a") {
			t.Errorf("a guest was asked %d times for %s", n, what)
		}
	}
	for _, what := range []string{"place ath_a", "home_make ath_a", "packs_hold ath_a", "packs_put ath_a", "packs ath_a"} {
		if named[what] == 0 {
			t.Errorf("no guest was asked for %s: %v", what, named)
		}
	}
	// The one's reset, retirement and removal are the one's VM's, and its
	// removal takes nothing of the other's.
	image, record := k.kept.ImagePath(theirs), string(recordOf(k.kept, theirs))
	if m := k.homeOp(t, protocol.TypeHomeRetire, "r", mine, "vlt_none"); m["type"] != protocol.TypeHomeRetired {
		t.Errorf("the retirement of a home nobody has answered %v", m)
	}
	if m, _ := k.removal(t, "gone", mine); m["state"] != protocol.DiskRemoved {
		t.Fatalf("the one's removal answered %v", m)
	}
	k.removedWhole(t, mine, folderOf(mine))
	if gone(image) || string(recordOf(k.kept, theirs)) != record || gone(filepath.Join(packsOf(k.kept, theirs), testGeneration)) {
		t.Error("the one's removal took of the other's")
	}
	if m := k.machineOfAthanor(theirs); m != other || k.ending(m) {
		t.Error("the one's removal ended the other's VM")
	}
}

// A home's file that is gone, is another's or may be read by others ends that
// home's sessions and VMs within 5 seconds, wherever a VM of it is: running,
// asleep, booting, on its way to sleep or back. A person of another home who has
// the same id sleeps on, and wakes as their work comes, and one whose session runs
// is not disturbed.
func TestAHomesEndIsItsOwnWithinFiveSeconds(t *testing.T) {
	ends := map[string]func(t *testing.T, folder locushomes.Folder){
		"gone":        unknowns["taken away"],
		"another":     unknowns["another secret"],
		"open to all": func(t *testing.T, folder locushomes.Folder) { chmod(t, homeFile(folder, aHome), 0o644) },
	}
	for _, c := range []struct {
		vm, how string
		// vms is how many VMMs of mine are ever started.
		vms int
	}{
		{"running", "gone", 1}, {"asleep", "gone", 1}, {"asleep", "open to all", 1}, {"booting", "another", 1},
		{"saved", "open to all", 1}, {"waking", "gone", 2}, {"stalled", "another", 1},
	} {
		t.Run(c.vm+", "+c.how, func(t *testing.T) {
			k, folder := homedSleepKeeper(t)
			knows(t, folder, otherHome, "e")
			_, asleep := k.waits(t, theirs)
			k.sleeps(t, theirs)
			const third = otherHome + "/ath_c"
			k.disk(t, third, folderOf(third))
			k.formatted(t, third, 'c')
			_, runs := k.session(t, "s-c", third, folderOf(third), nil)
			t.Cleanup(func() { _ = runs.Close() })
			before := len(k.guest.booted())

			goOn := k.inPhase(t, c.vm)
			stop := make(chan struct{})
			watched := make(chan struct{})
			go func() { k.s.watchHomes(stop); close(watched) }()
			t.Cleanup(func() { close(stop); <-watched })
			ends[c.how](t, folder)
			began := time.Now()
			if goOn != nil {
				time.AfterFunc(homesEvery+200*time.Millisecond, goOn)
			}
			vmEventually(t, "the end of what the home had", func() bool {
				k.s.mu.Lock()
				defer k.s.mu.Unlock()
				for _, sp := range k.s.spawns {
					if sp.machine.athanor == mine {
						return false
					}
				}
				return k.s.vms[mine] == nil
			})
			if took := time.Since(began); took > 5*time.Second {
				t.Errorf("it was over after %s", took)
			}
			if n := len(k.guest.booted()) - before; n != c.vms {
				t.Errorf("%d VMMs were started for it, want %d", n, c.vms)
			}
			if d := k.written(t, mine); d.Resumable {
				t.Error("its disk's record says that its checkpoint may be resumed")
			}
			for _, file := range k.onVolume(t) {
				if strings.HasPrefix(file, "manifests/"+home.Person(mine)) {
					t.Errorf("its checkpoint is there still: %s", file)
				}
			}
			// The other home's: one asleep sleeps on, and wakes; one that runs is
			// spoken to.
			if !k.asleep(theirs) {
				t.Error("the other home's VM sleeps no more")
			}
			if _, resumable := k.record(t, theirs); !resumable {
				t.Error("the other home's checkpoint may not be resumed")
			}
			k.reaches(t, runs, "to the one that runs")
			k.reaches(t, asleep, "to the one that sleeps")
			if k.asleep(theirs) {
				t.Error("the other home's VM did not wake")
			}
			if m := k.machineOfAthanor(third); m == nil || k.ending(m) {
				t.Error("the other home's VM that ran ends")
			}
		})
	}
}

func chmod(t *testing.T, path string, mode os.FileMode) {
	t.Helper()
	if err := os.Chmod(path, mode); err != nil {
		t.Fatal(err)
	}
}

// inPhase brings mine's VM to phase, and answers what lets it go on from there,
// nil where nothing holds it.
func (k *sleepKeeper) inPhase(t *testing.T, phase string) (goOn func()) {
	t.Helper()
	var conn net.Conn
	switch phase {
	case "booting":
		k.disk(t, mine, folderOf(mine))
		k.formatted(t, mine, 'a')
		k.place(t, "p-1", mine)
		booted := k.boots(t)
		go k.s.handleSpawn(k.c, k.spawnReq("1", "p-1", folderOf(mine), nil))
		return booted()
	case "running":
		k.waits(t, mine)
	case "stalled":
		f, _ := k.waits(t, mine)
		f.set(func(f *fakeVM) { f.silent = true })
		k.guest.mu.Lock()
		k.guest.answer = func(of *fakeVM, req map[string]any) ([]any, bool) {
			return nil, of == f && req["type"] == protocol.TypeRelease
		}
		k.guest.mu.Unlock()
	case "asleep":
		k.waits(t, mine)
		k.sleeps(t, mine)
	case "saved":
		f, _ := k.waits(t, mine)
		writes, held := make(chan struct{}), make(chan struct{})
		f.set(func(f *fakeVM) {
			f.on = func(what string) error {
				if what == "snapshot" {
					close(writes)
					select {
					case <-f.done:
					case <-held:
					}
				}
				return nil
			}
		})
		moveClock(t, admission.SleepAfter)
		k.s.admitTick()
		<-writes
		return func() { close(held) }
	case "waking":
		_, conn = k.waits(t, mine)
		k.sleeps(t, mine)
		booted := k.boots(t)
		if _, err := conn.Write([]byte("work\n")); err != nil {
			t.Fatal(err)
		}
		return booted()
	default:
		t.Fatalf("no phase %s", phase)
	}
	return nil
}

// A disk's removal that has begun is finished though its home is known no more
// by then, by what it waited for or by the keeper's next start: nothing of it is
// left half done. An ask of such a home begins none, and what the home keeps
// stays for when it is known again.
func TestARemovalThatHasBegunIsFinishedThoughItsHomeIsGone(t *testing.T) {
	for _, ended := range []string{"as its work ends", "at the next start"} {
		t.Run(ended, func(t *testing.T) {
			k, folder := homedSleepKeeper(t)
			k.waits(t, mine)
			givePacks(t, k.kept, mine)
			// Another person's of the home, who has a uid of their own.
			k.kept.Last++
			stays := home.Disk{Athanor: aHome + "/ath_kept", Form: home.FormImage, UID: k.kept.Last, Homes: []string{"vlt_kept"}}
			if err := k.s.putDisk(stays); err != nil {
				t.Fatal(err)
			}
			reached := make(chan struct{})
			k.s.mu.Lock()
			k.s.onStep = func(step string) {
				if step == "marked" {
					close(reached)
					if ended == "at the next start" {
						// The keeper is killed here: this removal does no more.
						select {}
					}
					unknowns["taken away"](t, folder)
					k.s.endUnknown()
				}
			}
			k.s.mu.Unlock()
			if ended == "as its work ends" {
				if m, _ := k.removal(t, "r", mine); m["state"] != protocol.DiskRemoved {
					t.Errorf("the removal answered %v", m)
				}
			} else {
				go k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeDiskRemove, ID: "r", Athanor: mine})
				<-reached
				unknowns["taken away"](t, folder)
				k.s.endUnknown()
				vmEventually(t, "the end of its VM", func() bool { return k.machineOfAthanor(mine) == nil })
				// The next start: what the records say, and no lock of the last's.
				k.s.mu.Lock()
				k.s.disks, k.s.homeDisk, k.s.removals, k.s.onStep = nil, nil, nil, nil
				k.s.mu.Unlock()
				k.s.packs = packview.New(*k.kept)
				if err := k.s.loadDisks(); err != nil {
					t.Fatal(err)
				}
				k.s.finishRemovals()
			}
			k.removedWhole(t, mine, folderOf(mine))
			k.s.mu.Lock()
			k.s.onStep = nil
			k.s.mu.Unlock()
			m := k.homeOp(t, protocol.TypeDiskRemove, "x", stays.Athanor, "")
			for m["id"] != "x" {
				m = k.next(t)
			}
			if m["code"] != protocol.CodeUnknownHome || recordOf(k.kept, stays.Athanor) == nil || !k.recorded(stays.Athanor, "vlt_kept") {
				t.Errorf("a removal for a home that is not known answered %v", m)
			}
		})
	}
}

// A home that leaves while a removal of its is under way is forgotten once that is
// done, and not before: its next disk would be the removal's to retire.
func TestAHomeIsNotForgottenUnderWhatIsUnderWay(t *testing.T) {
	k, folder := homedSleepKeeper(t)
	k.waits(t, mine)
	held := map[string]bool{}
	k.s.mu.Lock()
	k.s.onStep = func(step string) {
		if step == "marked" {
			unknowns["taken away"](t, folder)
			if err := os.RemoveAll(k.kept.Of(aHome).Root); err != nil {
				t.Error(err)
			}
		}
		if step == "marked" || step == "ended" {
			k.s.forgetHomesGone()
			k.s.mu.Lock()
			held[step] = k.s.disks[mine] != nil
			k.s.mu.Unlock()
		}
	}
	k.s.mu.Unlock()
	if m, _ := k.removal(t, "r", mine); m["state"] != protocol.DiskRemoved {
		t.Errorf("the removal answered %v", m)
	}
	if !held["marked"] || !held["ended"] {
		t.Errorf("the disk was known at each step of its removal: %v", held)
	}
	k.s.forgetHomesGone()
	k.s.mu.Lock()
	left := k.s.disks[mine]
	k.s.mu.Unlock()
	if left != nil {
		t.Errorf("once it is done %+v is known", left)
	}
	for what, lock := range map[string]func() func(){
		"a kept home's change": func() func() { return k.s.lockHome(mine, "vlt_other") },
		"a removal":            func() func() { return k.s.lockIn(&k.s.removals, mine) },
		"a record's change":    func() func() { return k.s.lockDisk(mine) },
	} {
		uses := func(home string) bool {
			k.s.mu.Lock()
			defer k.s.mu.Unlock()
			return k.s.uses(home)
		}
		vmEventually(t, "the end of what the last left", func() bool { return !uses(aHome) })
		unlock := lock()
		if !uses(aHome) || uses(otherHome) {
			t.Errorf("%s under way is not its home's, or is another's too", what)
		}
		unlock()
		vmEventually(t, "the end of "+what, func() bool { return !uses(aHome) })
	}
}

// A removal retires the disk that it marked. One that is not marked is the
// person's next, however it came to be there meanwhile.
func TestARemovalLeavesThePersonsNextDisk(t *testing.T) {
	k, _ := homedSleepKeeper(t)
	k.waits(t, mine)
	disk := func() home.Disk {
		k.s.mu.Lock()
		defer k.s.mu.Unlock()
		if d := k.s.disks[mine]; d != nil {
			return *d
		}
		return home.Disk{}
	}
	var next home.Disk
	k.s.mu.Lock()
	k.s.onStep = func(step string) {
		if step != "ended" {
			return
		}
		next = disk()
		next.Removing = false
		if err := errors.Join(k.kept.RemoveDisk(mine), k.s.putDisk(next)); err != nil {
			t.Error(err)
		}
	}
	k.s.mu.Unlock()
	if m, _ := k.removal(t, "r", mine); m["state"] != protocol.DiskRemoved {
		t.Errorf("the removal answered %v", m)
	}
	if is := disk(); next.Athanor != mine || is.Removing || is.UID != next.UID || recordOf(k.kept, mine) == nil || gone(k.kept.ImagePath(mine)) {
		t.Errorf("the person's next disk is %+v, its record %s, its image gone: %t", is, recordOf(k.kept, mine), gone(k.kept.ImagePath(mine)))
	}
}

// A home whose folder is not as the keeper makes it has its disks refused, for
// the keeper's life, and none written over what may be there; another home's are
// as ever.
func TestAHomeWhoseFolderIsNotTheKeepersHasNoDisks(t *testing.T) {
	k := newVMKeeper(t)
	folder := runsForHomes(t, k.s, k.c.role)
	knows(t, folder, aHome, "a")
	knows(t, folder, otherHome, "b")
	k.disk(t, mine, folderOf(mine))
	k.disk(t, theirs, folderOf(theirs))
	// One uid is every disk's here, which a start refuses: the two are read apart.
	was := recordOf(k.kept, mine)
	chmod(t, k.kept.Of(aHome).Root, 0o755)
	k.s.disks, k.s.homeDisk = nil, nil
	if err := k.s.loadDisks(); err != nil {
		t.Fatal(err)
	}
	chmod(t, k.kept.Of(aHome).Root, home.KeptRootMode)
	if m := k.homeOp(t, protocol.TypeHomeMeasure, "m", mine, folderOf(mine)); m["code"] != protocol.CodeHomeAbsent {
		t.Errorf("a measure answered %v", m)
	}
	saved := keptTaken
	keptTaken = func(*home.Kept) (map[int]bool, error) { return map[int]bool{}, nil }
	t.Cleanup(func() { keptTaken = saved })
	k.kept.Last++
	if m := k.homeOp(t, protocol.TypeHomeMake, "k", mine, folderOf(mine)); m["code"] != protocol.CodeInternal {
		t.Errorf("a make answered %v", m)
	}
	if got := recordOf(k.kept, mine); string(got) != string(was) {
		t.Errorf("its record was written over: %s", got)
	}
	if !k.recorded(theirs, folderOf(theirs)) {
		t.Error("the other home's disk is not known")
	}
}

// noError fails t where the keeper logged an error.
func (k *sleepKeeper) noError(t *testing.T) {
	t.Helper()
	for _, line := range strings.Split(k.log.String(), "\n") {
		if strings.Contains(line, "] error: ") {
			t.Errorf("the keeper logged %s", line)
		}
	}
}

// opensOne has the keeper draw the uids of new disks as if no process held one:
// here the test's own is every VM's.
func opensOne(t *testing.T) {
	t.Helper()
	saved := keptTaken
	keptTaken = func(*home.Kept) (map[int]bool, error) { return map[int]bool{}, nil }
	t.Cleanup(func() { keptTaken = saved })
}

// starts places and spawns a session of athanor's, whatever the keeper says of
// others meanwhile, and answers the VM it runs in.
func (k *sleepKeeper) starts(t *testing.T, id, athanor string) *fakeVM {
	t.Helper()
	k.s.handle(k.c, parsed(t, placeOf("p-"+id, protocol.KindProgram, athanor)))
	k.s.handle(k.c, k.spawnReq(id, "p-"+id, folderOf(athanor), nil))
	for {
		m := k.next(t)
		if m["type"] == protocol.TypeError {
			t.Fatalf("%s's session answered %v", athanor, m)
		}
		if m["type"] == protocol.TypeSpawned && m["id"] == id {
			break
		}
	}
	vms := k.guest.booted()
	return vms[len(vms)-1]
}

// A home that is known no more is closed, not gone: however often it is looked
// at, its folder, its records and what the keeper knows of its disks stay as they
// are, and nothing of that is an error. It opens again under another secret, and
// its person has the disk, the kept homes and the uid they had.
func TestAClosedHomeFindsItsDisksAsTheyWere(t *testing.T) {
	k, folder := homedSleepKeeper(t)
	f, _ := k.waits(t, mine)
	if _, err := k.s.changeDisk(mine, func(d *home.Disk) error { *d = d.With("vlt_more"); return nil }); err != nil {
		t.Fatal(err)
	}
	kept := func() (d home.Disk, record string) {
		k.s.mu.Lock()
		if is := k.s.disks[mine]; is != nil {
			d = *is
		}
		k.s.mu.Unlock()
		return d, string(recordOf(k.kept, mine))
	}
	unknowns["taken away"](t, folder)
	k.s.endUnknown()
	k.forgotten(t, 1)
	was, record := kept()
	if was.Incarnation == "" {
		t.Fatalf("its disk is %+v", was)
	}
	for range 3 {
		k.s.endUnknown()
		k.s.forgetHomesGone()
	}
	k.s.handle(k.c, parsed(t, homeAsk("home_measure", mine, "vlt_more")))
	if m := k.errorOf(t, "h"); m["code"] != protocol.CodeUnknownHome {
		t.Errorf("a measure of a closed home's answered %v", m)
	}
	if is, on := kept(); is.UID != os.Getuid() || fmt.Sprint(is) != fmt.Sprint(was) || on != record || record == "" || !k.recorded(mine, "vlt_more") {
		t.Errorf("closed, its disk is %+v and its record %s; it was %+v and %s", is, on, was, record)
	}
	knows(t, folder, aHome, "c")
	g := k.starts(t, "again", mine)
	if g == f || g.boot.Disk != f.boot.Disk || g.boot.UID != f.boot.UID || g.boot.Resume != "" {
		t.Errorf("open again its VM is on %s of uid %d, was on %s of %d", g.boot.Disk, g.boot.UID, f.boot.Disk, f.boot.UID)
	}
	if is, _ := kept(); is.UID != was.UID || is.Incarnation != was.Incarnation || !slices.Equal(is.Homes, was.Homes) {
		t.Errorf("open again its disk is %+v, was %+v", is, was)
	}
	k.noError(t)
}

// A home that has left, its folder taken away once nothing of it ran, has no
// disks here: their uids are drawn again, and the same home and person come back
// to a disk of their own that boots, however soon that is. A folder that goes
// while anything of the home is left is not made again by that, and another
// home's disks are as ever.
func TestAHomeWhoseFolderIsGoneBeginsAnew(t *testing.T) {
	if _, err := os.Stat(home.Mke2fs); err != nil {
		t.Skipf("this host has no %s for the person's image: %v", home.Mke2fs, err)
	}
	for _, back := range []string{"after a look", "at once"} {
		t.Run(back, func(t *testing.T) {
			opensOne(t)
			k, folder := homedSleepKeeper(t)
			knows(t, folder, otherHome, "e")
			me := os.Getuid()
			k.kept.Last = me + 2
			// Another home's, and another person's of the home, have uids of their
			// own.
			for athanor, uid := range map[string]int{theirs: me + 1, aHome + "/ath_b": me + 2} {
				if err := k.s.putDisk(home.Disk{Athanor: athanor, Form: home.FormImage, UID: uid, Homes: []string{folderOf(athanor)}}); err != nil {
					t.Fatal(err)
				}
			}
			k.waits(t, mine)
			unknowns["taken away"](t, folder)
			// It is not gone while its VM ends, whose disk's record is written once
			// more by then or not at all.
			if err := os.RemoveAll(k.kept.Of(aHome).Root); err != nil {
				t.Fatal(err)
			}
			k.s.forgetHomesGone()
			k.s.mu.Lock()
			held := k.s.disks[mine] != nil
			k.s.mu.Unlock()
			if !held {
				t.Error("its disk is forgotten under its VM")
			}
			k.s.endUnknown()
			vmEventually(t, "the end of its VM", func() bool { return k.machineOfAthanor(mine) == nil })
			if _, err := k.s.changeDisk(aHome+"/ath_b", func(d *home.Disk) error { d.Homes = nil; return nil }); err == nil || !gone(k.kept.Of(aHome).Root) {
				t.Errorf("a record is written in a folder that was gone: %v", err)
			}
			if back == "after a look" {
				k.s.forgetHomesGone()
				k.s.mu.Lock()
				left := len(k.s.disks)
				for id := range k.s.homeDisk {
					if strings.HasPrefix(id, aHome) {
						t.Errorf("the kept home %s is known still", id)
					}
				}
				k.s.mu.Unlock()
				if left != 1 || !k.recorded(theirs, folderOf(theirs)) {
					t.Errorf("%d disks are known, the other home's %t", left, k.recorded(theirs, folderOf(theirs)))
				}
			}
			knows(t, folder, aHome, "c")
			k.s.handle(k.c, parsed(t, homeAsk("home_make", mine, folderOf(mine))))
			m := k.next(t)
			for m["id"] != "h" {
				m = k.next(t)
			}
			if m["type"] != protocol.TypeHomeMade || m["uid"] != float64(me) {
				t.Fatalf("back again its make answered %v", m)
			}
			g := k.starts(t, "again", mine)
			if g.boot.UID != me || g.boot.Resume != "" || g.boot.Disk != k.kept.ImagePath(mine) {
				t.Errorf("back again its VM is on %s of uid %d", g.boot.Disk, g.boot.UID)
			}
			is, err := home.ImageIncarnation(k.kept.ImagePath(mine), me)
			if d := k.written(t, mine); err != nil || d.Incarnation != is || !slices.Equal(d.Homes, []string{folderOf(mine)}) {
				t.Errorf("its record is %+v of an image that is %s, %v", d, is, err)
			}
			if got := rootEntries(t, k.kept.Of(aHome).Root); len(got) != 2 {
				t.Errorf("its folder holds %v", got)
			}
			k.noError(t)
		})
	}
}

// On the real kernel, the uid of a home that has left is another home's next
// person's, and that of one that is only closed nobody's but its own.
func TestTheUIDOfAHomeThatHasLeftIsDrawnAgain(t *testing.T) {
	k := keptKeeper(t)
	folder := runsForHomes(t, k.s, k.c.role)
	knows(t, folder, aHome, "a")
	knows(t, folder, otherHome, "b")
	made := func(athanor string) int {
		t.Helper()
		m := k.ask(t, homeAsk("home_make", athanor, folderOf(athanor)))
		if m["type"] != protocol.TypeHomeMade {
			t.Fatalf("%s's make answered %v", athanor, m)
		}
		return int(m["uid"].(float64))
	}
	if uid := made(aHome + "/ath_1"); uid != testKeptFirst {
		t.Fatalf("the first disk is of uid %d", uid)
	}
	if err := os.Remove(homeFile(folder, aHome)); err != nil {
		t.Fatal(err)
	}
	k.s.endUnknown()
	k.s.forgetHomesGone()
	if uid := made(otherHome + "/ath_1"); uid != testKeptFirst+1 {
		t.Fatalf("beside a closed home's the next disk is of uid %d", uid)
	}
	if err := os.RemoveAll(k.s.cfg.Kept.Of(aHome).Root); err != nil {
		t.Fatal(err)
	}
	k.s.forgetHomesGone()
	if uid := made(otherHome + "/ath_2"); uid != testKeptFirst {
		t.Fatalf("once that home has left the next disk is of uid %d", uid)
	}
	knows(t, folder, aHome, "c")
	if uid := made(aHome + "/ath_1"); uid != testKeptFirst+2 {
		t.Fatalf("back again its disk is of uid %d", uid)
	}
}
