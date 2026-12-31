// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
)

// endsStalls has each run through the stack that begins from here on be ended
// once it has made no progress within stall. It is called right before the run
// that makes none: one that does its work may take a while to begin.
func endsStalls(t *testing.T, stall time.Duration) {
	saved := stackReadStall
	stackReadStall = stall
	t.Cleanup(func() { stackReadStall = saved })
}

// writesStall has the stack's writes take nothing, and be ended for that, from
// where the restore looks a last time before the first of them.
func (r *restoreScenario) writesStall() {
	r.answer("write.stall", "")
	endsStalls(r.t, 300*time.Millisecond)
}

// A write that takes nothing for the stall bound is ended, its container
// removed, and the restore fails with the stack stopped and barred.
func TestARestoreWhoseWriteStallsIsEnded(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.engine.owner = func() error { r.writesStall(); return nil }
	out, err := r.restore(true)
	if err == nil || !strings.Contains(err.Error(), "the stack's write of its storage made no progress for 300ms, so it was ended") {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
	r.barred()
	if !slices.Contains(r.namedLog(), "rm --force NAME") {
		t.Errorf("the stalled helper's container was not removed:\n%s", strings.Join(r.namedLog(), "\n"))
	}
}

// A restore onto a machine without the snapshot's image says so and pulls
// it before anything is put back; a pull that fails refuses with nothing
// of the snapshot put back and the two files as they were.
func TestRestorePullsTheSnapshotsImageWhenItIsNotThere(t *testing.T) {
	t.Run("pulled", func(t *testing.T) {
		r := newRestoreScenario(t, shippedCompose(t), nil, nil)
		r.answer("image.exit", "1")
		out, err := r.restore(true)
		if err != nil {
			t.Fatalf("restore: %v\n%s", err, out)
		}
		if !strings.Contains(out, "The snapshot's image "+locusImage+" is not on this machine; pulling it...") {
			t.Errorf("the restore did not say it pulls:\n%s", out)
		}
		log := r.namedLog()
		pulled, wrote := slices.Index(log, "pull "+locusImage), slices.IndexFunc(log, func(l string) bool { return strings.HasPrefix(l, "run ") })
		if pulled < 0 || wrote < pulled {
			t.Errorf("the image was not pulled before the stack ran:\n%s", strings.Join(log, "\n"))
		}
	})
	t.Run("refused", func(t *testing.T) {
		r := newRestoreScenario(t, shippedCompose(t), nil, nil)
		r.edit("data/home/blobs/ab/x", "rewritten")
		r.answer("image.exit", "1")
		r.answer("pull.exit", "1")
		before := read(t, filepath.Join(r.project, "docker-compose.yml"))
		out, err := r.restore(true)
		if err == nil || !strings.Contains(err.Error(), "docker pull "+locusImage+" failed") || !strings.Contains(err.Error(), "nothing of the snapshot was put back") {
			t.Fatalf("restore answered %v\n%s", err, out)
		}
		r.stoppedUndeclared()
		r.configAsBefore(before, string(r.live))
		if got := read(t, filepath.Join(r.project, "data", "home", "blobs", "ab", "x")); got != "rewritten" {
			t.Errorf("a part was put back: the blob holds %q", got)
		}
	})
}

// trickle gives n bytes, one every d.
type trickle struct {
	n int
	d time.Duration
}

func (t *trickle) Read(b []byte) (int, error) {
	if t.n == 0 {
		return 0, io.EOF
	}
	time.Sleep(t.d) // sleep-ok: a standard input that comes slowly is what the test is of
	t.n--
	b[0] = 'x'
	return 1, nil
}

// A write that keeps taking its standard input but gives nothing back, as
// tar writing the storage does, is not ended as stalled: the bytes it
// takes are its progress. All of them take half as long again as the bound.
func TestAWriteThatTakesItsInputIsNotStalled(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	endsStalls(t, time.Second)
	e, err := openEngine(r.project)
	if err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	u := &updater{ctx: context.Background(), command: "restore", out: &out, errOut: &out, engine: e, config: &stackConfig{
		image: stackImage, mounts: []composeMount{{Type: "bind", Source: filepath.Join(r.project, "data", "home"), Target: access.HomeFolder}},
	}}
	err = u.runStack(context.Background(), stackCall{stdin: &trickle{n: 30, d: 50 * time.Millisecond}, writable: []string{access.HomeFolder}}, "dd", "of="+access.HomeFolder+"/slow", "bs=1M", "conv=fsync", "status=none")
	if err != nil {
		t.Fatalf("the slow write: %v\n%s", err, out.String())
	}
	if got := read(t, filepath.Join(r.project, "data", "home", "slow")); got != strings.Repeat("x", 30) {
		t.Errorf("wrote %q", got)
	}
}

// A write whose standard input stops coming, its producer stalled, is
// ended as stalled within its bound: ending the run closes the pipe the
// docker call is blocked reading.
func TestAWriteWhoseProducerStopsIsEnded(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	endsStalls(t, 300*time.Millisecond)
	e, err := openEngine(r.project)
	if err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	u := &updater{ctx: context.Background(), command: "restore", out: &out, errOut: &out, engine: e, config: &stackConfig{
		image: stackImage, mounts: []composeMount{{Type: "bind", Source: filepath.Join(r.project, "data", "home"), Target: access.HomeFolder}},
	}}
	pr, pw := io.Pipe()
	defer pw.Close()
	done := make(chan error, 1)
	go func() {
		done <- u.runStack(context.Background(), stackCall{stdin: pr, writable: []string{access.HomeFolder}}, "dd", "of="+access.HomeFolder+"/slow", "bs=1M", "conv=fsync", "status=none")
	}()
	select {
	case err := <-done:
		if err == nil || !strings.Contains(err.Error(), "made no progress for 300ms, so it was ended") {
			t.Errorf("the stalled write answered %v\n%s", err, out.String())
		}
	case <-time.After(10 * time.Second):
		pr.Close()
		<-done
		t.Fatal("the write whose producer stopped was not ended")
	}
}

// A container an earlier restore's write of this project left, as cyfr
// killed on Windows leaves one running, is removed before anything stops
// and before the first write; a container of another name is not.
func TestARestoreRemovesTheWriteAnEarlierOneLeft(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.answer("writes-left.out", "cyfr-restore-write-0123456789ab\ncyfr-restore-writer\n")
	out, err := r.restore(true)
	if err != nil {
		t.Fatalf("restore: %v\n%s", err, out)
	}
	if !strings.Contains(out, "Removed cyfr-restore-write-0123456789ab, the container an earlier restore's write left.") {
		t.Errorf("the restore did not say it removed the container:\n%s", out)
	}
	log := r.log()
	removed := slices.Index(log, "rm --force cyfr-restore-write-0123456789ab")
	stop := slices.IndexFunc(log, func(l string) bool { return strings.HasSuffix(l, "stop caddy") })
	write := slices.IndexFunc(log, func(l string) bool { return strings.Contains(l, "--cap-add DAC_OVERRIDE") })
	if removed < 0 || stop < removed || write < removed {
		t.Errorf("the left container was not removed before the stop and the first write (at %d, %d, %d):\n%s", removed, stop, write, strings.Join(log, "\n"))
	}
	for _, line := range log {
		if strings.Contains(line, "cyfr-restore-writer") {
			t.Errorf("the restore touched a container of another name: %s", line)
		}
	}
}

// The bar's snapshot and the snapshot restored are one folder however
// either is spelled: a bar naming the snapshot through a link to it is
// this restore's own, and a damaged database passes under it unasked.
func TestTheBarNamesThisSnapshotThroughALink(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	link := filepath.Join(t.TempDir(), "snapshot-link")
	if err := os.Symlink(r.dir, link); err != nil {
		t.Fatal(err)
	}
	env, err := withBarrier(r.live, link)
	if err != nil {
		t.Fatal(err)
	}
	r.edit(".env", string(env))
	r.damage()
	askWith(t, false, strings.NewReader(""))
	if out, err := r.restore(true); err != nil {
		t.Errorf("the restore did not take the bar for its own: %v\n%s", err, out)
	}
}
