// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/locusdir/locustest"
	"github.com/cyfrworks/cyfr/enterprise/internal/operator"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// real is a daemon whose homes are cyfrd's, and their tellers cyfr-teller's,
// of the folder that CYFR_PROGRAMS names. test/boot.sh has the two be there,
// and this be root.
func real(t *testing.T, root string, more ...string) *daemon {
	t.Helper()
	return realIn(t, "", root, more...)
}

// realIn is real, in a cgroup of its own where one is named.
func realIn(t *testing.T, group, root string, more ...string) *daemon {
	t.Helper()
	programs := os.Getenv("CYFR_PROGRAMS")
	if programs == "" {
		t.Skip("CYFR_PROGRAMS names no folder of the real programs: test/boot.sh does")
	}
	d, err := startsIn(t, group, root, append([]string{"--cyfrd", filepath.Join(programs, "cyfrd"), "--cyfr-teller", filepath.Join(programs, "cyfr-teller")}, more...)...)
	if err != nil {
		t.Fatal(err)
	}
	return d
}

// setupLink is the one line that says the link by which a home of the real
// cyfrd is set up: at its own address, with a token of 32 bytes.
var setupLink = regexp.MustCompile(`(?m)^CYFR_SETUP_LINK=https://([^/]+)/setup#[0-9a-f]{64}$`)

// makes a home of the real cyfrd, whose operator is given its setup link.
func makes(t *testing.T, root, host string) (id string) {
	t.Helper()
	out, said, exit := types(t, root, "home", "create", "--address", "https://"+host)
	id, _, found := strings.Cut(strings.TrimPrefix(out, "CYFR_HOME_ID="), "\n")
	if !found || len(id) != 16 {
		t.Fatalf("it printed %q, and %q", out, said)
	}
	links := setupLink.FindAllStringSubmatch(out, -1)
	if exit != operator.Done || len(links) != 1 || links[0][1] != host {
		t.Errorf("it ended with %d, and made %d links: %s", exit, len(links), said)
	}
	return id
}

// reaches is whether the home answers, whatever it answers.
func (d *daemon) reaches(host string) bool {
	d.Helper()
	request, err := http.NewRequest(http.MethodGet, "http://"+d.address+"/", nil)
	if err != nil {
		d.Fatal(err)
	}
	request.Host = host
	got, err := http.DefaultClient.Do(request)
	if err != nil {
		d.Fatal(err)
	}
	got.Body.Close()
	return got.StatusCode < 500 && got.StatusCode != http.StatusMisdirectedRequest
}

// listed is how the home at host is listed, and whether it is reported.
func listed(t *testing.T, root, host string) (state string, reported bool) {
	t.Helper()
	for line := range strings.Lines(does(t, root, "home", "list")) {
		if words := strings.Fields(line); len(words) > 3 && words[1] == host {
			return strings.TrimSuffix(words[2], ","), words[3] == "reported"
		}
	}
	t.Fatalf("%s is not listed", host)
	return "", false
}

func TestTheRealProgramsAreAHome(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	d := real(t, root)
	id := makes(t, root, "home.example")
	began := time.Now()
	if !d.reaches("home.example") {
		t.Fatalf("it does not open; the daemon wrote down\n%s", d.ends(d.terminate))
	}
	t.Logf("it answers %s after it was asked for", time.Since(began).Round(time.Millisecond))
	cyfrd, teller := hosttest.Running(id, "cyfrd"), hosttest.Running(id, "teller")
	if cyfrd == 0 || teller == 0 {
		t.Fatalf("its processes are %d and %d", cyfrd, teller)
	}
	for pid, want := range map[int]int{cyfrd: homes.DefaultUsers.First, teller: homes.DefaultUsers.First + 1} {
		text, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/status")
		if err != nil || !strings.Contains(string(text), "\nUid:\t"+strconv.Itoa(want)+"\t") {
			t.Errorf("process %d is not of user %d: %v", pid, want, err)
		}
	}
	// It drains and closes, and says what it held.
	does(t, root, "home", "close", id)
	if state, _ := listed(t, root, "home.example"); !hosttest.Gone(cyfrd) || !hosttest.Gone(teller) || state != "closed" {
		t.Error("it is closed, and is there")
	}
	if !d.reaches("home.example") {
		t.Error("it does not open again")
	}
	// Killed, its lease is there until it lapses, and it opens by itself then.
	killed := hosttest.Running(id, "cyfrd")
	if killed <= 1 {
		t.Fatal("there is nothing to kill")
	}
	if err := syscall.Kill(killed, syscall.SIGKILL); err != nil {
		t.Fatal(err)
	}
	began = time.Now()
	eventually(t, "it is gone", func() bool { return hosttest.Running(id, "cyfrd") != killed })
	for !d.reaches("home.example") {
		if time.Since(began) > 90*time.Second {
			t.Fatalf("it does not open after it was killed; the daemon wrote down\n%s", d.ends(d.terminate))
		}
		time.Sleep(250 * time.Millisecond)
	}
	t.Logf("it answers %s after it was killed", time.Since(began).Round(time.Millisecond))
	said := d.ends(func() error {
		does(t, root, "node", "stop")
		return nil
	})
	if strings.Count(said, `"msg":"closed"`) < 3 || strings.Contains(said, "home.example") {
		t.Errorf("it wrote down\n%s", said)
	}
	all := rows(t, root)
	if is := all["home.example"]; is.State != store.Closed || is.Generation < 3 || !strings.HasPrefix(is.Activation, "act_") {
		t.Errorf("it is written down as %+v", is)
	}
}

// A real home hears that its daemon is gone, and ends by itself.
func TestTheRealProgramsEndWithTheirDaemon(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	d := real(t, root)
	id := makes(t, root, "home.example")
	if !d.reaches("home.example") {
		t.Fatalf("it does not open; the daemon wrote down\n%s", d.ends(d.terminate))
	}
	cyfrd := hosttest.Running(id, "cyfrd")
	d.kill()
	began := time.Now()
	gone(t, cyfrd)
	t.Logf("cyfrd is gone %s after its daemon", time.Since(began).Round(time.Millisecond))
	teller := hosttest.Running(id, "teller")
	began = time.Now()
	d = real(t, root)
	t.Logf("the next daemon serves after %s", time.Since(began).Round(time.Millisecond))
	if teller != 0 && !hosttest.Gone(teller) {
		t.Error("the teller of the last one is there still")
	}
	if !d.reaches("home.example") {
		t.Error("it does not open again")
	}
	d.ends(d.terminate)
}

// Two real homes and the one Locus of their machine, which test/boot.sh runs and
// names by CYFR_LOCUS and CYFR_LOCUS_DIR: each has its own stream there and does
// not wait for it, and what ends of the one ends nothing of the other.
func TestRealHomesShareOneRealLocus(t *testing.T) {
	at, folder := os.Getenv("CYFR_LOCUS"), os.Getenv("CYFR_LOCUS_DIR")
	if at == "" {
		t.Skip("CYFR_LOCUS names none: test/boot.sh --locus does")
	}
	root := daemons(t)
	d := real(t, root, "--locus", at, "--locus-dir", folder)
	ids := map[string]string{}
	began := time.Now()
	for _, host := range []string{"first.example", "second.example"} {
		ids[host] = makes(t, root, host)
		if !d.reaches(host) {
			t.Fatalf("%s does not open; the daemon wrote down\n%s", host, d.ends(d.terminate))
		}
	}
	t.Logf("both answer %s after the first was asked for", time.Since(began).Round(time.Millisecond))
	runtime := net.JoinHostPort(at, "4200")
	// One whose hello was refused would have hung up, and dialled again.
	var had []string
	eventually(t, "each home has a stream to the Locus", func() bool {
		had = dialled(t, runtime)
		time.Sleep(time.Second)
		return len(had) == 2 && slices.Equal(dialled(t, runtime), had)
	})
	t.Logf("their streams are there %s after the first was asked for", time.Since(began).Round(time.Millisecond))
	// Nobody else is a home there, and neither is the other.
	told := func(id string) control.Locus {
		t.Helper()
		var known struct{ Secret control.Secret }
		text, err := os.ReadFile(filepath.Join(folder, "homes", id+".json"))
		if err := errors.Join(err, json.Unmarshal(text, &known)); err != nil {
			t.Fatal(err)
		}
		return control.Locus{Address: runtime, Service: "wrk_locus", Identities: filepath.Join(folder, "public", "locus.json"), Secret: known.Secret}
	}
	first, second := ids["first.example"], ids["second.example"]
	if err := locustest.Welcomes(first, told(second)); err == nil || !strings.Contains(err.Error(), "bad_mac") {
		t.Errorf("one home by the other's credential is answered with %v", err)
	}
	if err := locustest.Welcomes("smoke33333333333", told(first)); err == nil || !strings.Contains(err.Error(), "unknown_home") {
		t.Errorf("another home is answered with %v", err)
	}
	does(t, root, "home", "close", first)
	eventually(t, "the first home's stream is over", func() bool { return len(dialled(t, runtime)) == 1 })
	if left := dialled(t, runtime); len(left) != 1 || !slices.Contains(had, left[0]) {
		t.Errorf("the second home's stream was %v, and is %v", had, left)
	}
	if known, err := os.ReadDir(filepath.Join(folder, "homes")); err != nil || len(known) != 1 || known[0].Name() != second+".json" {
		t.Errorf("the Locus knows %v, %v", known, err)
	}
	for _, id := range []string{first, second} {
		does(t, root, "home", "remove", id, "--yes")
	}
	if left := dialled(t, runtime); len(left) != 0 {
		t.Errorf("there is %v still", left)
	}
	if said := d.ends(d.terminate); strings.Contains(said, "ERROR") {
		t.Errorf("it wrote down\n%s", said)
	}
}

// dialled is where this machine's connections to the address are from, as the
// kernel writes it.
func dialled(t *testing.T, at string) (from []string) {
	t.Helper()
	to := netip.MustParseAddrPort(at)
	four := to.Addr().As4()
	slices.Reverse(four[:])
	wanted := fmt.Sprintf("%X:%04X", four, to.Port())
	table, err := os.ReadFile("/proc/net/tcp")
	if err != nil {
		t.Fatal(err)
	}
	const established = "01"
	for line := range strings.Lines(string(table)) {
		if of := strings.Fields(line); len(of) > 3 && of[2] == wanted && of[3] == established {
			from = append(from, of[1])
		}
	}
	slices.Sort(from)
	return from
}

// What the real programs refuse is their operator's to see to, who is told
// why, and is nobody else's to try again.
func TestWhatTheRealProgramsRefuseIsReported(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	d := real(t, root)
	first, second := makes(t, root, "first.example"), makes(t, root, "second.example")
	third, fourth := makes(t, root, "third.example"), makes(t, root, "fourth.example")
	for _, host := range []string{"first.example", "second.example", "third.example", "fourth.example"} {
		if !d.reaches(host) {
			t.Fatalf("%s does not open; the daemon wrote down\n%s", host, d.ends(d.terminate))
		}
	}
	folder := func(id, what string) string { return filepath.Join(root, "homes", id, what) }
	for _, id := range []string{first, second, third, fourth} {
		does(t, root, "home", "close", id)
	}
	// The first has the files of the second, the third a policy that is none,
	// and the fourth one that its teller may not read.
	if err := errors.Join(os.RemoveAll(folder(first, "home")), os.CopyFS(folder(first, "home"), os.DirFS(folder(second, "home"))),
		chowns(folder(first, "home"), homes.DefaultUsers.First)); err != nil {
		t.Fatal(err)
	}
	for id, uid := range map[string]int{third: homes.DefaultUsers.First + 5, fourth: 0} {
		path := folder(id, "teller/policy.json")
		if err := errors.Join(os.WriteFile(path, []byte("{"), 0o600), os.Chown(path, uid, uid)); err != nil {
			t.Fatal(err)
		}
	}
	var all sync.WaitGroup
	for id, one := range map[string]struct {
		host, says string
		reported   bool
	}{
		first:  {"first.example", `it ended with 78, and said "cyfrd: `, true},
		third:  {"third.example", `its teller ended with 78, and said "cyfr-teller: `, true},
		fourth: {"fourth.example", `its teller ended with 1, and said "cyfr-teller: `, false},
	} {
		all.Go(func() {
			_, said, exit := types(t, root, "home", "open", id)
			t.Logf("%s ends with %d: %s", one.host, exit, strings.TrimSpace(said))
			if exit != operator.NotDone || !strings.Contains(said, one.says) {
				t.Errorf("its operator is told %d, %s", exit, said)
			}
			if state, reported := listed(t, root, one.host); state != "closed" || reported != one.reported {
				t.Errorf("%s is listed as %s, reported: %v", one.host, state, reported)
			}
		})
	}
	all.Wait()
	if !d.reaches("second.example") {
		t.Error("the one that is well does not open")
	}
	d.ends(d.terminate)
}

// chowns has the folder and all that is in it be the user's alone.
func chowns(folder string, uid int) error {
	return filepath.WalkDir(folder, func(path string, entry os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		mode := os.FileMode(0o600)
		if entry.IsDir() {
			mode = 0o700
		}
		return errors.Join(os.Lchown(path, uid, uid), os.Chmod(path, mode))
	})
}
