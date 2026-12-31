// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/operator"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// These are of the real cyfrd and cyfr-teller, and of cyfr-hostd as the witness of
// their home: a home whose files are from before what that knows does not open, and
// nothing of it is written.

// tells is how far the home's witness has it that the home has come, once it has that
// it came as far as told where that is not nil: asked at the home's own socket and by
// its own user, as cyfrd does, while the home is open.
func tells(t *testing.T, root, id string, user int, told *store.Mark) (is store.Mark) {
	t.Helper()
	asked := map[string]any{"v": "cyfr-witness/v1", "home": id, "op": "read"}
	if told != nil {
		asked["op"], asked["generation"], asked["authority_rev"] = "report", told.Generation, told.AuthorityRev
	}
	text, err := json.Marshal(asked)
	if err != nil {
		t.Fatal(err)
	}
	said := make(chan []byte, 1)
	failed := make(chan error, 1)
	go func() {
		// The thread is the home's user from here on, and ends with this.
		runtime.LockOSThread()
		for _, call := range [][4]uintptr{{unix.SYS_SETGROUPS}, {unix.SYS_SETRESGID, uintptr(user), uintptr(user), uintptr(user)}, {unix.SYS_SETRESUID, uintptr(user), uintptr(user), uintptr(user)}} {
			if _, _, errno := unix.RawSyscall(call[0], call[1], call[2], call[3]); errno != 0 {
				failed <- errno
				return
			}
		}
		fd, err := unix.Socket(unix.AF_UNIX, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
		if err != nil {
			failed <- err
			return
		}
		file := os.NewFile(uintptr(fd), "witness.sock")
		defer file.Close()
		if err := unix.Connect(fd, &unix.SockaddrUnix{Name: filepath.Join(root, "homes", id, "run", "witness.sock")}); err != nil {
			failed <- err
			return
		}
		conn, err := net.FileConn(file)
		if err != nil {
			failed <- err
			return
		}
		defer conn.Close()
		_, err = conn.Write(append(binary.BigEndian.AppendUint32(nil, uint32(len(text))), text...))
		answer, unread := io.ReadAll(conn)
		if err := errors.Join(err, unread); err != nil {
			failed <- err
			return
		}
		said <- answer
	}()
	select {
	case err := <-failed:
		t.Fatal(err)
	case answer := <-said:
		var kept struct {
			Is           string
			Generation   int64 `json:"generation"`
			AuthorityRev int64 `json:"authority_rev"`
		}
		if len(answer) < 4 || json.Unmarshal(answer[4:], &kept) != nil || kept.Is != "kept" {
			t.Fatalf("its witness answers %q", answer)
		}
		is = store.Mark{Generation: kept.Generation, AuthorityRev: kept.AuthorityRev}
	}
	return is
}

// reduces has the witness of a home that is open know that one thing more was taken
// away in it, as cyfrd tells it, and is how far that is.
func reduces(t *testing.T, root, id string, user int) store.Mark {
	t.Helper()
	is := tells(t, root, id, user, nil)
	is.AuthorityRev++
	if kept := tells(t, root, id, user, &is); kept != is {
		t.Fatalf("it has %+v, and was told %+v", kept, is)
	}
	return is
}

// files are what the home's folder has of its database, by what each hashes to.
func files(t *testing.T, root, id string) string {
	t.Helper()
	all, err := filepath.Glob(filepath.Join(root, "homes", id, "home", "home.db*"))
	if err != nil {
		t.Fatal(err)
	}
	var are strings.Builder
	for _, path := range all {
		// What SQLite has in memory it may map anew.
		if strings.HasSuffix(path, "-shm") {
			continue
		}
		text, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		of := sha256.Sum256(text)
		fmt.Fprintf(&are, "%s %s\n", filepath.Base(path), hex.EncodeToString(of[:]))
	}
	return are.String()
}

// moves has the home's two folders, whole and each file whose it is, be at to as they
// are at from.
func moves(t *testing.T, to, from string) {
	t.Helper()
	for _, folder := range []string{"home", "teller"} {
		if err := os.RemoveAll(filepath.Join(to, folder)); err != nil {
			t.Fatal(err)
		}
		if said, err := exec.Command("cp", "-a", filepath.Join(from, folder), filepath.Join(to, folder)).CombinedOutput(); err != nil {
			t.Fatalf("%v: %s", err, said)
		}
	}
}

func TestAHomeOfTheRealProgramsIsHeldToItsWitness(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	d := real(t, root)
	id, user := makes(t, root, "home.example"), homes.DefaultUsers.First
	at, first, during := filepath.Join(root, "homes", id), t.TempDir(), t.TempDir()
	opens := func() store.Mark {
		t.Helper()
		if !d.reaches("home.example") {
			t.Fatalf("it does not open; the daemon wrote down\n%s", d.ends(d.terminate))
		}
		return tells(t, root, id, user, nil)
	}
	closes := func() { t.Helper(); does(t, root, "home", "close", id) }
	refused := func(what, says string) {
		t.Helper()
		before := files(t, root, id)
		_, said, exit := types(t, root, "home", "open", id)
		t.Logf("%s, its operator is told: %s", what, strings.TrimSpace(said))
		if exit != operator.NotDone || !strings.Contains(said, "ended with 78") || !strings.Contains(said, says) {
			t.Errorf("%s: it ended with %d: %s", what, exit, said)
		}
		if after := files(t, root, id); after != before || before == "" {
			t.Errorf("%s: its file is\n%s and was\n%s", what, after, before)
		}
		if state, reported := listed(t, root, "home.example"); state != "closed" || !reported {
			t.Errorf("%s: it is %s, reported: %v", what, state, reported)
		}
	}

	one := opens()
	closes()
	moves(t, first, at)
	two := opens()
	if two.Generation <= one.Generation || two.AuthorityRev < one.AuthorityRev {
		t.Errorf("it came to %+v, and to %+v before", two, one)
	}
	// As it stands within this opening, and before something is taken away in it.
	cyfrd := hosttest.Running(id, "cyfrd")
	if cyfrd == 0 {
		t.Fatal("no process of it runs")
	}
	thaw := frozen(t, cyfrd)
	moves(t, during, at)
	thaw()
	three := reduces(t, root, id, user)
	closes()

	moves(t, at, first)
	refused("both folders from before the last opening", "was already served")
	moves(t, at, during)
	refused("both folders from within the last opening", "before somebody's rights were taken away")

	// It is put back by its operator, who says so: cyfrd takes away what a restore does,
	// comes past both numbers by that, and tells its witness of it.
	moves(t, at, first)
	does(t, root, "node", "bar", id)
	does(t, root, "node", "unbar", id)
	does(t, root, "home", "open", id) // It was refused, and is nobody else's to open.
	four := opens()
	if four.Generation <= three.Generation || four.AuthorityRev <= three.AuthorityRev {
		t.Errorf("it came to %+v by its restore, and to %+v before", four, three)
	}
	closes()
	restored := t.TempDir()
	moves(t, restored, at)
	moves(t, at, during)
	refused("both folders from before the restore", "was already served")
	moves(t, at, restored)
	does(t, root, "home", "open", id)
	d.ends(d.terminate)
	if is := rows(t, root)["home.example"].Mark; is.Generation <= four.Generation || is.AuthorityRev < four.AuthorityRev {
		t.Errorf("it is written down as %+v, after %+v", is, four)
	}
}

// A home that goes to another node is held there to what this one's witness knew: what
// came of its files lacks something that was taken away, and they are not opened.
func TestAHomeOfTheRealProgramsTakesItsWitnessAlong(t *testing.T) {
	t.Parallel()
	bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
	args, _ := keeps(t, first, bucket)
	others, _ := keeps(t, second, bucket)
	a := realIn(t, apart(t, first), first, args...)
	b := realIn(t, apart(t, second), second, append(others, "--first-user", "52000", "--last-user", "52999")...)
	home := makes(t, first, "home.example")
	if !a.reaches("home.example") {
		t.Fatalf("it does not open; the daemon wrote down\n%s", a.ends(a.terminate))
	}
	does(t, first, "home", "replicate", home)
	to := knows(t, first, second)
	knows(t, second, first)
	// The bucket has nothing of this.
	was := reduces(t, first, home, homes.DefaultUsers.First)
	id := transfers(t, first, home, to)
	comes(t, second, id, "handed_off")
	eventually(t, "it is refused there", func() bool {
		_, why := state(t, second, id)
		return strings.Contains(why, "ended with 78") && strings.Contains(why, "before somebody's rights were taken away")
	})
	_, why := state(t, second, id)
	t.Logf("its operator is told: %s", why)
	if _, err := os.Lstat(filepath.Join(second, "homes", home, "home", "home.db")); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("its file is there: %v", err)
	}
	if claim := claimOf(t, bucket, home); claim.OfferedTo != to || claim.Owner == to {
		t.Errorf("its claim is %+v", claim)
	}
	for _, one := range []*daemon{a, b} {
		if one.reaches("home.example") {
			t.Error("somebody reaches it")
		}
		one.ends(one.terminate)
	}
	if is := rows(t, second)["home.example"]; is.State != store.Moving || is.AuthorityRev != was.AuthorityRev || is.Generation < was.Generation {
		t.Errorf("it is %+v there, and was %+v", is, was)
	}
}

// So is one that is taken over: the last that its own node's witness knew is known to
// the other as soon as it is, and the home is not opened with less, whoever asks.
func TestAHomeOfTheRealProgramsIsNotTakenOverWithLess(t *testing.T) {
	t.Parallel()
	bucket, first, second := replicatest.New(t), daemons(t), daemons(t)
	args, _ := keeps(t, first, bucket)
	others, _ := keeps(t, second, bucket)
	a := realIn(t, apart(t, first), first, args...)
	b := realIn(t, apart(t, second), second, append(others, "--first-user", "52000", "--last-user", "52999")...)
	home := makes(t, first, "home.example")
	if !a.reaches("home.example") {
		t.Fatalf("it does not open; the daemon wrote down\n%s", a.ends(a.terminate))
	}
	does(t, first, "home", "replicate", home)
	to := knows(t, first, second)
	knows(t, second, first)
	does(t, first, "standby", "set", home, "--to", to)
	if !a.reaches("home.example") {
		t.Fatal("it does not open")
	}
	last := claimOf(t, bucket, home)
	began := time.Now()
	was := reduces(t, first, home, homes.DefaultUsers.First) // Of which the bucket has nothing.
	said := func(kind string) (body struct {
		Generation   int64  `json:"generation"`
		AuthorityRev *int64 `json:"authority_rev"`
		Covers       int64  `json:"covers"`
		Seq          int64  `json:"seq"`
		WitnessSeq   int64  `json:"witness_seq"`
	}) {
		for _, key := range bucket.Keys() {
			var whole struct {
				Message struct{ Body []byte } `json:"message"`
			}
			if strings.HasPrefix(key, "group/standby/") && strings.HasSuffix(key, "/"+kind) && json.Unmarshal(bucket.Get(key), &whole) == nil {
				_ = json.Unmarshal(whole.Message.Body, &body)
			}
		}
		return body
	}
	eventually(t, "it is said", func() bool {
		is := said("witness")
		return is.AuthorityRev != nil && *is.AuthorityRev == was.AuthorityRev && is.Generation == was.Generation
	})
	t.Logf("it is said %s after it was kept", time.Since(began).Round(time.Millisecond))
	eventually(t, "it is heard, and what the teller keeps since", func() bool {
		return said("import_key").WitnessSeq == said("witness").Seq && said("current").Covers == last.Generation
	})
	current(t, first, second)

	a.kill()
	gone, refused := time.Now(), ""
	for refused == "" {
		_, said, exit := types(t, second, "standby", "takeover", home)
		switch {
		case exit != operator.NotDone || time.Since(gone) > 60*time.Second:
			t.Fatalf("it ended with %d: %s", exit, said)
		case strings.Contains(said, "may be at work on the home still"):
			time.Sleep(500 * time.Millisecond)
		default:
			refused = said
		}
	}
	const why = "before somebody's rights were taken away"
	t.Logf("its operator is told: %s", strings.TrimSpace(refused))
	if !strings.Contains(refused, "ended with 78") || !strings.Contains(refused, why) {
		t.Errorf("it is refused with %s", refused)
	}
	if is := standsBy(t, second); is.State != "taking" || !strings.Contains(is.Why, why) {
		t.Errorf("it is listed as %+v", is)
	}
	if _, err := os.Lstat(filepath.Join(second, "homes", home, "home", "home.db")); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("its file is there: %v", err)
	}
	if claim := claimOf(t, bucket, home); claim.Owner == to || claim.Generation != last.Generation {
		t.Errorf("its claim is %+v, and was %+v", claim, last)
	}
	if b.reaches("home.example") {
		t.Error("somebody reaches it")
	}
	if wrote := b.ends(b.terminate); strings.Contains(wrote, "authority_rev") {
		t.Errorf("it wrote down\n%s", wrote)
	}
	if is := rows(t, second)["home.example"]; is.State != store.Standby || is.Mark != was {
		t.Errorf("it is %+v there, and was %+v", is, was)
	}
}
