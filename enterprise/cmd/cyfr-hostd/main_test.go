// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/cgroup"
	"github.com/cyfrworks/cyfr/enterprise/internal/fakehome"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/locus/locustest"
	"github.com/cyfrworks/cyfr/enterprise/internal/operator"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// This test's program is the fake home, and, started as `hostd`, what main
// is, but that whoever runs the test need not be root.
func TestMain(m *testing.M) {
	fakehome.Main()
	if len(os.Args) > 1 && os.Args[1] == "hostd" {
		os.Exit(run(os.Args[2:], os.Geteuid() != 0))
	}
	os.Exit(m.Run())
}

// hostd is a cyfr-hostd to be started as a process of its own, with what
// follows its name.
func hostd(t *testing.T, args ...string) *exec.Cmd {
	t.Helper()
	own, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(own, append([]string{"hostd"}, args...)...)
	// One that is built to find races waits a second as it ends, for each
	// command, where a moment is enough to say what it found.
	cmd.Env = append(os.Environ(), "GORACE=atexit_sleep_ms=20")
	return cmd
}

func TestWhatItIsStartedWith(t *testing.T) {
	least := []string{"--directory", "https://accounts.example", "--root", "/srv/cyfr/", "--cyfrd", "/usr/bin/cyfrd"}
	o, err := read(least, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	if o.root != "/srv/cyfr" || o.listen != "127.0.0.1:4001" || o.quiet != 10*time.Minute || o.host.OneUser || o.users != homes.DefaultUsers || o.host.HomeLimits != homes.HomeLimits {
		t.Errorf("%+v", o)
	}
	if o, err := read(append(least[:2:2], "--mode", "terminate", "--home-memory", "512"), io.Discard); err != nil || o.root != "/var/lib/cyfr-hostd" || o.listen != ":443" || o.host.HomeLimits.Memory != 512<<20 {
		t.Errorf("%+v, %v", o, err)
	}
	with := func(more ...string) []string { return append(append([]string{}, least...), more...) }
	files := []string{"--tls-certificate", "/etc/cyfr/certificate.pem", "--tls-key", "/etc/cyfr/key.pem"}
	for _, args := range [][]string{
		with("--listen", "127.0.0.2:4001"), with("--listen", "[::1]:4001"), with("--listen", "[::ffff:127.0.0.1]:80"),
		with("--last-user", "4294967293"),
		with("--prism", "/usr/share/cyfr/prism", "--seed", "/usr/share/cyfr/seed", "--most-open", "1", "--quiet", "1s"),
		with("--mode", "terminate", "--listen", "0.0.0.0:8443"), with("--mode", "terminate", "--listen", ":443"),
		with("--mode", "terminate", "--acme-directory", "https://ca.example/directory", "--acme-email", "operator@home.example"),
		with(append(files, "--mode", "terminate")...),
	} {
		if _, err := read(args, io.Discard); err != nil {
			t.Errorf("%q: %v", args, err)
		}
	}
	for why, args := range map[string][]string{
		"nothing": nil, "no directory": least[2:], "a mode there is not": with("--mode", "splice"),
		"a teller from here": with("--cyfr-teller", "teller"), "too little memory": with("--home-memory", "1"),
		"a certificate behind a proxy": with(files...), "half of one": with(append(files[:2:2], "--mode", "terminate")...),
		"one from here":              with("--mode", "terminate", "--tls-certificate", "c", "--tls-key", "k"),
		"two ways to one":            with(append(files, "--mode", "terminate", "--acme-email", "a@b.example")...),
		"every address in the clear": with("--listen", ":4001"),
		"a root from here":           with("--root", "srv"), "a program from here": with("--cyfrd", "cyfrd"),
		"every address": with("--listen", "0.0.0.0:4001"), "every IPv6 address": with("--listen", "[::]:4001"),
		"an address of a network": with("--listen", "10.0.0.2:4001"), "one of IPv6": with("--listen", "[fd00::1]:4001"),
		"a public address": with("--listen", "9.9.9.9:4001"), "a name": with("--listen", "localhost:4001"),
		"no home": with("--most-open", "0"), "no quiet": with("--quiet", "0s"), "less than none": with("--quiet", "-1s"),
		"the machine's own users": with("--first-user", "0"), "no users": with("--last-user", "20000"),
		"a user that would be root":    with("--first-user", "4294967296", "--last-user", "4294987296"),
		"a user that would be another": with("--first-user", "4294987296", "--last-user", "4295027295"),
		"a last user past the last":    with("--last-user", "4294967294"), "one that does not fit at all": with("--last-user", "99999999999999999999"),
		"something more": with("home"), "an option there is not": with("--home", "x"),
	} {
		var said strings.Builder
		if _, err := read(args, &said); err == nil || errors.Is(err, flag.ErrHelp) || said.Len() == 0 {
			t.Errorf("%s: %v, and it said %q", why, err, said.String())
		}
	}
}

func TestARootThatIsNotThisUsersAloneIsRefused(t *testing.T) {
	folder := t.TempDir()
	if err := prepare(filepath.Join(folder, "root")); err != nil {
		t.Error(err)
	}
	if about, err := os.Stat(filepath.Join(folder, "root")); err != nil || about.Mode().Perm() != 0o711 {
		t.Errorf("it has mode %v, %v", about.Mode(), err)
	}
	if err := os.Symlink(folder, filepath.Join(folder, "link")); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(folder, "file"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	refused := []string{filepath.Join(folder, "link"), filepath.Join(folder, "file"), filepath.Join(folder, "none", "root")}
	if os.Geteuid() != 0 {
		refused = append(refused, "/")
	}
	for _, path := range refused {
		if prepare(path) == nil {
			t.Errorf("%s was taken", path)
		}
	}
}

// Numbers that are no user's are refused before there is anything of theirs.
func TestUsersThatWouldBeOthersLeaveNothingBehind(t *testing.T) {
	root := filepath.Join(hosttest.Root(t, ""), "root")
	for _, first := range []string{"4294967296", "4294987296"} {
		said, err := hostd(t, "serve", "--root", root, "--directory", "https://accounts.example",
			"--listen", "127.0.0.1:0", "--first-user", first, "--last-user", "5000000000").CombinedOutput()
		var ended *exec.ExitError
		if !errors.As(err, &ended) || ended.ExitCode() != operator.Misused || !strings.Contains(string(said), "the homes' users") {
			t.Errorf("%s: %v, %s", first, err, said)
		}
		if _, err := os.Lstat(root); !os.IsNotExist(err) {
			t.Errorf("%s: it made something: %v", first, err)
		}
	}
}

// daemon is a cyfr-hostd that runs as a process of its own.
type daemon struct {
	*testing.T
	cmd     *exec.Cmd
	address string
	// said is what it wrote down after it served, once it has ended.
	said chan string
}

// starts starts one, and answers once it serves, or with how it ended.
func starts(t *testing.T, root string, more ...string) (*daemon, error) {
	t.Helper()
	program := filepath.Join(root, "fakehome")
	cmd := hostd(t, append([]string{"serve", "--root", root, "--cyfrd", program, "--cyfr-teller", program,
		"--directory", "https://accounts.example", "--listen", "127.0.0.1:0"}, more...)...)
	stderr, err := cmd.StderrPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	d := &daemon{T: t, cmd: cmd, said: make(chan string, 1)}
	t.Cleanup(func() { _ = cmd.Process.Kill() })
	lines := bufio.NewReader(stderr)
	first, err := lines.ReadBytes('\n')
	var line struct{ Msg, At string }
	if err := errors.Join(err, json.Unmarshal(first, &line)); err != nil || line.Msg != "serving" {
		return nil, fmt.Errorf("it said %s, %w", first, errors.Join(err, cmd.Wait()))
	}
	d.address = line.At
	go func() {
		rest, _ := io.ReadAll(lines)
		d.said <- string(rest)
	}()
	return d, nil
}

func (d *daemon) ask(host string) (answer fakehome.Answer, status int) {
	d.Helper()
	request, err := http.NewRequest(http.MethodGet, "http://"+d.address+"/path-secret?query-secret", nil)
	if err != nil {
		d.Fatal(err)
	}
	request.Host = host
	request.Header.Set("Cookie", "header-secret")
	got, err := http.DefaultClient.Do(request)
	if err != nil {
		d.Fatal(err)
	}
	defer got.Body.Close()
	if got.StatusCode == http.StatusOK {
		if err := json.NewDecoder(got.Body).Decode(&answer); err != nil {
			d.Error(err)
		}
	}
	return answer, got.StatusCode
}

func gone(t *testing.T, pid int) {
	t.Helper()
	for deadline := time.Now().Add(15 * time.Second); !hosttest.Gone(pid); time.Sleep(5 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("process %d is there still", pid)
		}
	}
}

func rows(t *testing.T, root string) map[string]store.Home {
	t.Helper()
	all, err := store.New(filepath.Join(root, "hostd.db"))
	if err != nil {
		t.Fatal(err)
	}
	rows, err := all.Homes()
	if err := errors.Join(err, all.Close()); err != nil {
		t.Fatal(err)
	}
	byHost := map[string]store.Home{}
	for _, row := range rows {
		byHost[row.Host] = row
	}
	return byHost
}

// types has the command done as its operator does it, by a process of its
// own, and is what that prints.
func types(t *testing.T, root string, args ...string) (out, said string, exit int) {
	t.Helper()
	cmd := hostd(t, append(slices.Clone(args), "--root", root)...)
	var stdout, stderr strings.Builder
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	if err := cmd.Run(); err != nil && !errors.As(err, new(*exec.ExitError)) {
		t.Fatal(err)
	}
	return stdout.String(), stderr.String(), cmd.ProcessState.ExitCode()
}

// does is types, of a command that is done.
func does(t *testing.T, root string, args ...string) string {
	t.Helper()
	out, said, exit := types(t, root, args...)
	if exit != operator.Done || said != "" {
		t.Errorf("%q ended with %d: %s", args, exit, said)
	}
	return out
}

// creates makes a home by its operator's command, and is its id and its link.
func creates(t *testing.T, root, host string) (id, link string) {
	t.Helper()
	out := does(t, root, "home", "create", "--address", "https://"+host)
	if _, err := fmt.Sscanf(out, "CYFR_HOME_ID=%s\nCYFR_SETUP_LINK=%s\n", &id, &link); err != nil || !strings.HasPrefix(link, "https://"+host+"/") {
		t.Fatalf("it printed %q, %v", out, err)
	}
	return id, link
}

// ends stops the daemon, and is what it wrote down.
func (d *daemon) ends(how func() error) string {
	d.Helper()
	if err := how(); err != nil {
		d.Fatal(err)
	}
	said := <-d.said
	if err := d.cmd.Wait(); err != nil {
		d.Errorf("it ended with %v, and wrote down\n%s", err, said)
	}
	return said
}

func (d *daemon) terminate() error { return d.cmd.Process.Signal(syscall.SIGTERM) }

// kill ends the daemon where it stands.
func (d *daemon) kill() {
	d.Helper()
	if err := d.cmd.Process.Kill(); err != nil {
		d.Fatal(err)
	}
	_ = d.cmd.Wait()
}

// daemons is a hosting root with the homes' program in it.
func daemons(t *testing.T) string {
	t.Helper()
	root := hosttest.Root(t, "")
	if program := hosttest.Program(t, root); program != filepath.Join(root, "fakehome") {
		if err := os.Symlink(program, filepath.Join(root, "fakehome")); err != nil {
			t.Fatal(err)
		}
	}
	return root
}

// must starts a daemon that serves.
func must(t *testing.T, root string, more ...string) *daemon {
	t.Helper()
	d, err := starts(t, root, more...)
	if err != nil {
		t.Fatal(err)
	}
	return d
}

func plant(t *testing.T, row store.Home, fault string) {
	t.Helper()
	path := filepath.Join(row.Folder, "home", "fault")
	if err := os.WriteFile(path, []byte(fault), 0o644); err != nil {
		t.Fatal(err)
	}
	if os.Geteuid() == 0 {
		if err := os.Chown(path, row.UIDCyfrd, row.UIDCyfrd); err != nil {
			t.Fatal(err)
		}
	}
}

// An operator does all there is to do with a home while it is served, and
// what they are told of it is in no log.
func TestAnOperatorManagesHomesThatAreServed(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	d := must(t, root)
	id, first := creates(t, root, "home.example")
	if is, status := d.ask("home.example"); status != http.StatusOK || is.Home != id {
		t.Errorf("it answered %d, %+v", status, is)
	}
	second := strings.TrimPrefix(strings.TrimSpace(does(t, root, "home", "setup-link", id)), "CYFR_SETUP_LINK=")
	if second == first || !strings.HasPrefix(second, "https://home.example/") {
		t.Errorf("the next link is %q", second)
	}
	does(t, root, "home", "open", id)
	if list := does(t, root, "home", "list"); !strings.Contains(list, id+"  home.example  open") {
		t.Errorf("it lists\n%s", list)
	}
	if _, said, exit := types(t, root, "home", "remove", id); exit != operator.NotDone || !strings.Contains(said, "not closed") {
		t.Errorf("one that is open is removed with %d: %s", exit, said)
	}
	if _, said, exit := types(t, root, "home", "create", "--address", "https://home.example"); exit != operator.NotDone || !strings.Contains(said, "another home has") {
		t.Errorf("another at its name is made with %d: %s", exit, said)
	}
	// Its operator is told why one does not open.
	other, _ := creates(t, root, "refuses.example")
	plant(t, store.Home{Folder: filepath.Join(root, "homes", other), UIDCyfrd: homes.DefaultUsers.First + 2}, "end rolled_back")
	if _, said, exit := types(t, root, "home", "open", other); exit != operator.NotDone || !strings.Contains(said, "it ended with 78") || !strings.Contains(said, "rolled_back") {
		t.Errorf("one that refuses is opened with %d: %s", exit, said)
	}
	var listed []struct {
		Host     string
		Reported bool
	}
	if err := json.Unmarshal([]byte(does(t, root, "home", "list", "--json")), &listed); err != nil || len(listed) != 2 || !listed[1].Reported || listed[0].Reported {
		t.Errorf("it lists %+v, %v", listed, err)
	}
	does(t, root, "home", "close", id)
	does(t, root, "home", "remove", id)
	if _, status := d.ask("home.example"); status != http.StatusMisdirectedRequest {
		t.Errorf("one that is removed answers %d", status)
	}
	// The node ends before the command does.
	said := d.ends(func() error {
		does(t, root, "node", "stop")
		if conn, err := net.Dial("tcp", d.address); err == nil {
			conn.Close()
			t.Error("it serves still")
		}
		return nil
	})
	for _, secret := range []string{first, second, "/setup"} {
		if strings.Contains(said, secret) {
			t.Errorf("%q is in\n%s", secret, said)
		}
	}
	if !strings.Contains(said, `"do":"home setup-link"`) {
		t.Errorf("it wrote down\n%s", said)
	}
}

// Whoever has a home open while its operator is at it by themselves would
// have it open twice: so there is one at a time.
func TestAnOperatorManagesHomesThatNobodyServes(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	if _, said, exit := types(t, root, "home", "list"); exit != operator.NotDone || !strings.Contains(said, "has served homes") {
		t.Errorf("where none was ever served it ends with %d: %s", exit, said)
	}
	d := must(t, root)
	id, _ := creates(t, root, "home.example")
	d.ends(d.terminate)

	other, _ := creates(t, root, "other.example")
	if link := does(t, root, "home", "setup-link", id); !strings.HasPrefix(link, "CYFR_SETUP_LINK=https://home.example/") {
		t.Errorf("it printed %q", link)
	}
	if _, said, exit := types(t, root, "home", "open", id); exit != operator.NotDone || !strings.Contains(said, "no cyfr-hostd serves") {
		t.Errorf("it is opened with %d: %s", exit, said)
	}
	does(t, root, "home", "close", id)
	does(t, root, "node", "stop")
	var parts struct {
		Database string
		Homes    []struct{ ID, Home, Teller string }
	}
	if err := json.Unmarshal([]byte(does(t, root, "node", "parts", "--json")), &parts); err != nil || len(parts.Homes) != 2 || parts.Database != filepath.Join(root, "hostd.db") {
		t.Errorf("a snapshot is of %+v, %v", parts, err)
	}
	for _, one := range parts.Homes {
		if one.Home != filepath.Join(root, "homes", one.ID, "home") || one.Teller != filepath.Join(root, "homes", one.ID, "teller") {
			t.Errorf("it is of %+v", one)
		}
	}
	does(t, root, "home", "remove", other)
	if list := does(t, root, "home", "list"); strings.Contains(list, "other.example") || !strings.Contains(list, "home.example") {
		t.Errorf("it lists\n%s", list)
	}
	// Two at once are one after the other.
	var both sync.WaitGroup
	for range 2 {
		both.Go(func() { does(t, root, "home", "setup-link", id) })
	}
	both.Wait()
	d = must(t, root)
	if is, status := d.ask("home.example"); status != http.StatusOK || is.Home != id {
		t.Errorf("it answered %d, %+v", status, is)
	}
	d.ends(d.terminate)
}

// A restore holds every home until its own is declared, whichever way the
// node is told of it.
func TestARestoreHoldsEveryHome(t *testing.T) {
	root := daemons(t)
	d := must(t, root)
	first, _ := creates(t, root, "first.example")
	second, _ := creates(t, root, "second.example")
	if _, status := d.ask("first.example"); status != http.StatusOK {
		t.Errorf("it answered %d", status)
	}
	does(t, root, "node", "bar")
	for _, host := range []string{"first.example", "second.example"} {
		if _, status := d.ask(host); status != http.StatusServiceUnavailable {
			t.Errorf("%s answered %d", host, status)
		}
	}
	does(t, root, "node", "parts")
	d.ends(d.terminate)
	if out := does(t, root, "node", "unbar"); strings.Count(out, "CYFR_RESTORE_ID=") != 2 || !strings.HasSuffix(out, "CYFR_RESTORE_DECLARED=2\n") {
		t.Errorf("it printed %q", out)
	}
	// The next node is told of another one by its environment.
	t.Setenv("CYFR_RESTORE_INCOMPLETE", "2026-12-26T02-10-44Z")
	d = must(t, root)
	if _, status := d.ask("first.example"); status != http.StatusServiceUnavailable {
		t.Errorf("it answered %d", status)
	}
	if out := does(t, root, "node", "unbar", first); !strings.HasPrefix(out, "CYFR_RESTORE_ID="+first+":rst_2\n") {
		t.Errorf("it printed %q", out)
	}
	if _, status := d.ask("first.example"); status != http.StatusOK {
		t.Errorf("it answered %d", status)
	}
	if _, status := d.ask("second.example"); status != http.StatusServiceUnavailable {
		t.Errorf("%s answered %d", second, status)
	}
	d.ends(d.terminate)
}

// A cyfr-hostd that is killed leaves its homes to end by themselves. The next
// one, whatever each home was, finds none of them left, opens those again
// that ran, and leaves those as they are that are held.
func TestADaemonIsKilledInEveryStateOfItsHomes(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	d := must(t, root)
	ids := map[string]string{}
	for _, host := range []string{"closed", "waking", "open", "draining", "barred", "moving", "removed", "reported"} {
		ids[host], _ = creates(t, root, host+".example")
	}
	d.ends(d.terminate)
	// No command has a home be on its way to another node, or be removed in part.
	held, err := store.New(filepath.Join(root, "hostd.db"))
	if err != nil {
		t.Fatal(err)
	}
	if err := errors.Join(held.Move(ids["moving"], store.Moving), held.Move(ids["removed"], store.Removed), held.Close()); err != nil {
		t.Fatal(err)
	}
	was := rows(t, root)
	d = must(t, root)
	open, _ := d.ask("open.example")
	draining, _ := d.ask("draining.example")
	does(t, root, "node", "bar", ids["barred"])
	plant(t, was["reported.example"], "once end rolled_back")
	d.ask("reported.example")
	plant(t, was["waking.example"], "once silent")
	// What is under way as the daemon is killed ends with it.
	var asks sync.WaitGroup
	quietly := func(host, path string) {
		asks.Go(func() {
			request, err := http.NewRequest(http.MethodGet, "http://"+d.address+path, nil)
			if err != nil {
				t.Error(err)
				return
			}
			request.Host = host
			if got, err := http.DefaultClient.Do(request); err == nil {
				got.Body.Close()
			}
		})
	}
	quietly("waking.example", "/")
	quietly("draining.example", "/hold?ms=1500")
	time.Sleep(300 * time.Millisecond)
	asks.Go(func() { types(t, root, "home", "close", ids["draining"]) })
	time.Sleep(300 * time.Millisecond)
	if list := does(t, root, "home", "list"); !strings.Contains(list, "waking.example    waking") || !strings.Contains(list, "draining.example  draining") {
		t.Errorf("they are\n%s", list)
	}
	d.kill()
	asks.Wait()

	left := rows(t, root)
	want := map[string]store.State{
		"closed": store.Closed, "waking": store.Waking, "open": store.Open, "draining": store.Draining,
		"barred": store.Barred, "moving": store.Moving, "removed": store.Removed, "reported": store.Closed,
	}
	for host, state := range want {
		if row := left[host+".example"]; row.State != state || row.Reported != (host == "reported") {
			t.Errorf("%s is left as %+v", host, row)
		}
	}
	if os.Geteuid() != 0 {
		// Without a group nothing finds them, nor their tellers, and they are
		// to be gone by themselves.
		gone(t, open.PID)
		gone(t, draining.PID)
		for _, row := range left {
			if text, err := os.ReadFile(filepath.Join(row.Folder, "teller", "pid")); err == nil {
				pid, _ := strconv.Atoi(string(text))
				gone(t, pid)
			}
		}
	}
	d = must(t, root)
	if !hosttest.Gone(open.PID) || !hosttest.Gone(draining.PID) {
		t.Error("it serves, and what the last one left is there still")
	}
	for host, status := range map[string]int{
		"closed": 200, "waking": 200, "open": 200, "draining": 200, "barred": 503, "moving": 503, "reported": 503, "removed": 421,
	} {
		is, got := d.ask(host + ".example")
		if got != status {
			t.Errorf("%s answered %d", host, got)
		}
		if again := map[string]int64{"open": 2, "draining": 2, "waking": 1, "closed": 1}[host]; is.Generation != again {
			t.Errorf("%s opened as %+v", host, is)
		}
	}
	d.ends(d.terminate)
	for host, row := range rows(t, root) {
		if state := Restarted(want[strings.TrimSuffix(host, ".example")]); row.State != state || row.Reported != (host == "reported.example") {
			t.Errorf("%s is written down as %+v", host, row)
		}
	}
}

// Restarted is what the state of a home is once it has closed.
var Restarted = homes.Restarted

// A home writes nothing in its daemon's name, and nothing of what it is asked
// is written down.
func TestWhatIsWrittenDownIsTheDaemonsOwn(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	d := must(t, root)
	creates(t, root, "home.example")
	is, status := d.ask("home.example")
	if status != http.StatusOK || is.Generation != 1 {
		t.Errorf("it answered %d, %+v", status, is)
	}
	const forged = `{"level":"ERROR","msg":"forged"}` + "\n"
	for _, path := range []string{"/shout", "/end?why=stalled"} {
		shout, err := http.NewRequest(http.MethodPost, "http://"+d.address+path, strings.NewReader(forged))
		if err != nil {
			t.Fatal(err)
		}
		shout.Host = "home.example"
		got, err := http.DefaultClient.Do(shout)
		if err != nil {
			t.Fatal(err)
		}
		got.Body.Close()
	}
	// A second one beside it could start each home twice.
	if _, err := starts(t, root); err == nil || !strings.Contains(err.Error(), "locked") {
		t.Errorf("another serves the same root: %v", err)
	}
	said := d.ends(d.terminate)
	if strings.Contains(said, "secret") || strings.Contains(said, "forged") || strings.Contains(said, "fakehome") ||
		!strings.Contains(said, "it ended with 70") || strings.Count(said, `"msg":"request"`) != 3 {
		t.Errorf("it wrote down\n%s", said)
	}
	if !hosttest.Gone(is.PID) {
		t.Error("it stopped, and its home is there still")
	}
}

// Each home's Locus is made with it, runs beside it, and goes with it.
func TestEachHomeHasALocusWhereTheNodeHasAnImage(t *testing.T) {
	t.Parallel()
	root, engine := daemons(t), locustest.New(t)
	profiles := t.TempDir()
	for _, name := range []string{"guard.json", "keeper.json"} {
		if err := os.WriteFile(filepath.Join(profiles, name), []byte("{}"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	d := must(t, root, "--locus", "cyfr-locus", "--locus-profiles", profiles, "--engine", engine.Socket)
	id, _ := creates(t, root, "home.example")
	if networks, volumes := engine.Kept(); networks != 1 || volumes != 3 {
		t.Errorf("there are %d networks and %d volumes", networks, volumes)
	}
	key, err := os.ReadFile(filepath.Join(root, "homes", id, "locus.keys"))
	if err != nil {
		t.Fatal(err)
	}
	if _, status := d.ask("home.example"); status != http.StatusOK {
		t.Errorf("it answered %d", status)
	}
	eventually(t, "its Locus runs", func() bool { return len(engine.Containers()) == 2 })
	// It ends with the node, and before it.
	said := d.ends(d.terminate)
	if left := engine.Containers(); len(left) != 0 {
		t.Errorf("there is %v", left)
	}
	if secret := strings.TrimSpace(string(key)); strings.Contains(said, secret) {
		t.Errorf("its key is in\n%s", said)
	}
	if parts := does(t, root, "node", "parts"); !strings.Contains(parts, "programs  /var/lib/volumes/cyfr-"+id+"-homes") {
		t.Errorf("a snapshot is of\n%s", parts)
	}
	does(t, root, "home", "remove", id)
	if networks, volumes := engine.Kept(); networks != 0 || volumes != 0 {
		t.Errorf("there are %d networks and %d volumes", networks, volumes)
	}
	// An engine that is not there is in no home's way.
	engine.Hang(true)
	d = must(t, root, "--engine", "/none", "--locus", "cyfr-locus", "--locus-profiles", profiles)
	if _, said, exit := types(t, root, "home", "create", "--address", "https://home.example"); exit != operator.NotDone || !strings.Contains(said, "Locus") {
		t.Errorf("a home is made without its Locus with %d: %s", exit, said)
	}
	d.ends(d.terminate)
}

// A command is done by a process that is in another group than the daemon
// was, and finds what that left all the same.
func TestACommandFindsWhatAKilledDaemonLeft(t *testing.T) {
	t.Parallel()
	groups := hosttest.Groups(t)
	if groups == nil || groups.Base != "/" {
		t.Skip("it takes root, and a container whose groups are all this test's")
	}
	root := daemons(t)
	d := must(t, root)
	id, _ := creates(t, root, "home.example")
	d.ends(d.terminate)
	// That daemon was in a group of its own, and left one that does not end.
	base := filepath.Join(groups.Base, "another-daemon")
	if err := os.Mkdir(filepath.Join("/sys/fs/cgroup", base), 0o755); err != nil {
		t.Fatal(err)
	}
	another, err := cgroup.Open(base)
	if err != nil {
		t.Fatal(err)
	}
	folder, err := another.Group(id, "cyfrd").Make(homes.HomeLimits)
	if err != nil {
		t.Fatal(err)
	}
	defer folder.Close()
	left := exec.Command("/bin/sleep", "60")
	left.SysProcAttr = &syscall.SysProcAttr{UseCgroupFD: true, CgroupFD: int(folder.Fd())}
	if err := left.Start(); err != nil {
		t.Fatal(err)
	}
	ended := make(chan struct{})
	go func() {
		_ = left.Wait()
		close(ended)
	}()
	o, err := kept(root)
	if err != nil || o.base != groups.Base {
		t.Fatalf("the daemon's group is written down as %q, %v", o.base, err)
	}
	o.base = base
	if err := o.keep(); err != nil {
		t.Fatal(err)
	}
	if o, err = kept(root); err != nil {
		t.Fatal(err)
	}
	o.host.DrainWithin = 300 * time.Millisecond
	h, err := opens(t.Context(), &o, true, slog.New(slog.DiscardHandler))
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-ended:
	default:
		t.Error("it is there still")
		_ = left.Process.Kill()
	}
	if link, err := h.SetupLink(t.Context(), id); err != nil || link == "" {
		t.Errorf("%q, %v", link, err)
	}
	if err := errors.Join(h.Stop(t.Context()), h.close()); err != nil {
		t.Error(err)
	}
	// Where the group has gone with the daemon, nothing is left to be found.
	if cgroup.Find("/none") != nil {
		t.Error("there is a tree where there is no group")
	}
}

// What a CA made for a home's name goes with the home, whoever removes it.
func TestAHomesCertificateGoesWithIt(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	keep := func(host string) (gone func() bool) {
		path := filepath.Join(root, "certs", host)
		if err := errors.Join(os.MkdirAll(filepath.Dir(path), 0o700), os.WriteFile(path, nil, 0o600)); err != nil {
			t.Fatal(err)
		}
		return func() bool {
			_, err := os.Lstat(path)
			return os.IsNotExist(err)
		}
	}
	before := keep("gone.example")
	d := must(t, root, "--mode", "terminate", "--acme-directory", "http://127.0.0.1:1/directory")
	if !before() {
		t.Error("one is kept that no home has the name of")
	}
	var ids []string
	var gones []func() bool
	for _, host := range []string{"first.example", "second.example"} {
		id, _ := creates(t, root, host)
		ids, gones = append(ids, id), append(gones, keep(host))
	}
	does(t, root, "home", "remove", ids[0])
	if !gones[0]() || gones[1]() {
		t.Error("it was served, and its certificate is not gone alone")
	}
	d.ends(d.terminate)
	does(t, root, "home", "remove", ids[1])
	if !gones[1]() {
		t.Error("it was not served, and its certificate is there still")
	}
}

func eventually(t *testing.T, what string, is func() bool) {
	t.Helper()
	for deadline := time.Now().Add(15 * time.Second); !is(); time.Sleep(5 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("never: " + what)
		}
	}
}
