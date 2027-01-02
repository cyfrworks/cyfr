// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"bufio"
	"database/sql"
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
	"reflect"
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
	"github.com/cyfrworks/cyfr/enterprise/internal/operator"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// This test's program is the fake home, and, started as `hostd`, what main
// is, but that whoever runs the test need not be root.
// procOf names the /proc that a test has its cyfr-hostd find.
const procOf = "CYFR_TEST_PROC"

func TestMain(m *testing.M) {
	fakehome.Main()
	if len(os.Args) > 1 && os.Args[1] == "hostd" {
		// What it has for virtual machines is not what this machine happens to have.
		kvm, proc = os.DevNull, os.Getenv(procOf)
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
	bucket := []string{"--replica-bucket", "cyfr-homes", "--replica-region", "eu-west-1", "--replica-credentials", "/etc/cyfr/bucket.env"}
	for _, args := range [][]string{
		with("--listen", "127.0.0.2:4002"), with("--listen", "[::1]:4002"), with("--listen", "[::ffff:127.0.0.1]:80"),
		with("--last-user", "4294967293"),
		with("--prism", "/usr/share/cyfr/prism", "--seed", "/usr/share/cyfr/seed", "--most-open", "1", "--quiet", "1s"),
		with("--mode", "terminate", "--listen", "0.0.0.0:8443"), with("--mode", "terminate", "--listen", ":443"),
		with("--mode", "terminate", "--acme-directory", "https://ca.example/directory", "--acme-email", "operator@home.example"),
		with(append(files, "--mode", "terminate")...),
		with(bucket...), with(append(bucket, "--replica-endpoint", "https://s3.example:9000", "--replica-prefix", "cyfr/eu-1")...),
		with("--place"), with("--place", "--locus", "10.0.0.2", "--kvm-listen", "10.0.0.2:7443", "--kvm-host", "kvm-1.example", "--kvm-memory", "65536", "--kvm-asleep", "/srv/asleep"),
		with(append(bucket, "--replica-endpoint", "http://127.0.0.1:9000")...), with(append(bucket, "--replica-endpoint", "http://[::1]:9000")...),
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
		"every address in the clear": with("--listen", ":4002"),
		"a root from here":           with("--root", "srv"), "a program from here": with("--cyfrd", "cyfrd"),
		"every address": with("--listen", "0.0.0.0:4002"), "every IPv6 address": with("--listen", "[::]:4002"),
		"an address of a network": with("--listen", "10.0.0.2:4002"), "one of IPv6": with("--listen", "[fd00::1]:4002"),
		"a public address": with("--listen", "9.9.9.9:4002"), "a name": with("--listen", "localhost:4002"),
		"no home": with("--most-open", "0"), "no quiet": with("--quiet", "0s"), "less than none": with("--quiet", "-1s"),
		"the machine's own users": with("--first-user", "0"), "no users": with("--last-user", "20000"),
		"a user that would be root":    with("--first-user", "4294967296", "--last-user", "4294987296"),
		"a user that would be another": with("--first-user", "4294987296", "--last-user", "4295027295"),
		"users that are a Locus's":     with("--first-user", "40001", "--last-user", "49999"), "one of a Locus's": with("--first-user", "49999"),
		"users around a Locus's":    with("--first-user", "1000"),
		"a last user past the last": with("--last-user", "4294967294"), "one that does not fit at all": with("--last-user", "99999999999999999999"),
		"a bucket of no region": with(bucket[:2:2]...), "one with no key": with(bucket[:4:4]...), "a key and no bucket": with(bucket[4:]...),
		"a key from here": with(append(bucket[:4:4], "--replica-credentials", "bucket.env")...), "a bucket that is none": with(append(bucket[2:6:6], "--replica-bucket", "a/b")...),
		"a storage that is reached in the clear": with(append(bucket, "--replica-endpoint", "http://s3.example")...), "one with a path": with(append(bucket, "--replica-endpoint", "https://s3.example/homes")...),
		"a storage that names a user":   with(append(bucket, "--replica-endpoint", "https://operator:directory-secret@s3.example")...),
		"a prefix that leads elsewhere": with(append(bucket, "--replica-prefix", "a/../b")...), "one with a slash at its end ": with(append(bucket, "--replica-prefix", "a/")...),
		"virtual machines for nobody": with("--kvm-host", "10.0.0.2"), "as many for nobody": with("--kvm-memory", "1024"), "some that sleep for nobody": with("--kvm-asleep", "/srv/asleep"),
		"virtual machines and no Locus": with("--kvm-listen", "10.0.0.2:7443", "--kvm-host", "10.0.0.2"), "a Locus that nobody is told of": with("--locus", "10.0.0.2", "--kvm-listen", "10.0.0.2:7443"),
		"a Locus's host with a port": with("--locus", "10.0.0.2", "--kvm-listen", "10.0.0.2:7443", "--kvm-host", "10.0.0.2:4200"), "a name to listen at": with("--locus", "10.0.0.2", "--kvm-listen", "kvm-1.example:7443", "--kvm-host", "10.0.0.2"),
		"less than no memory": with("--locus", "10.0.0.2", "--kvm-listen", "10.0.0.2:7443", "--kvm-host", "10.0.0.2", "--kvm-memory", "-1"), "a folder from here": with("--locus", "10.0.0.2", "--kvm-listen", "10.0.0.2:7443", "--kvm-host", "10.0.0.2", "--kvm-asleep", "asleep"),
		"something more": with("home"), "an option there is not": with("--home", "x"),
		// The last that is named holds: an address that is no directory's, and
		// one that a secret may be in.
		"a directory by no scheme": with("--directory", "accounts.example"), "one of another": with("--directory", "ftp://accounts.example"),
		"one with a slash at its end": with("--directory", "https://accounts.example/"), "one in capitals": with("--directory", "https://Accounts.example"),
		"one with the scheme's own port": with("--directory", "https://accounts.example:443"),
		"one that names a user":          with("--directory", "https://operator:directory-secret@accounts.example"),
		"one with a query":               with("--directory", "https://accounts.example/a?key=directory-secret"),
		"one with a fragment":            with("--directory", "https://accounts.example#directory-secret"),
		// Each time it is named, whichever comes last: all that is typed is kept.
		"one that names a user, and another after it": with("--directory", "https://operator:directory-secret@accounts.example", "--directory", "https://accounts.example"),
		"one with a query, by one dash and an equals": with("-directory=https://accounts.example?key=directory-secret", "--directory", "https://accounts.example"),
		"one that is none after one that is":          with("--directory", "https://accounts.example", "--directory", "accounts.example"),
		"none at all, and one after it":               with("--directory", "", "--directory", "https://accounts.example"),
	} {
		var said strings.Builder
		if _, err := read(args, &said); err == nil || errors.Is(err, flag.ErrHelp) || said.Len() == 0 {
			t.Errorf("%s: %v, and it said %q", why, err, said.String())
		}
		// What is refused is not said again, where it was typed or by the error.
		if _, err := read(args, &said); strings.Contains(said.String(), "directory-secret") || strings.Contains(fmt.Sprint(err), "directory-secret") {
			t.Errorf("%s: it said %q, %v", why, said.String(), err)
		}
	}
	for _, directory := range []string{"http://127.0.0.1:4000", "http://localhost:4000", "https://accounts.example:8443", "https://cyfr.run/accounts"} {
		if o, err := read(with("--directory", directory), io.Discard); err != nil || o.host.Directory != directory {
			t.Errorf("%s: %+v, %v", directory, o.host.Directory, err)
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

// An address that is no directory's is refused before anything is kept of
// what serve was started with, another after it or not: what was typed is
// kept as it was typed, and a secret may be in it.
func TestADirectoryThatIsNoneIsKeptNowhere(t *testing.T) {
	root := filepath.Join(hosttest.Root(t, ""), "root")
	for _, named := range [][]string{
		{"--directory", "https://operator:directory-secret@accounts.example", "--directory", "https://accounts.example"},
		{"--directory", "https://accounts.example", "--directory=https://accounts.example?key=directory-secret"},
	} {
		cmd := hostd(t, append([]string{"serve", "--root", root, "--listen", "127.0.0.1:0"}, named...)...)
		// One that serves after all is ended, and has failed by then.
		serves := time.AfterFunc(10*time.Second, func() { _ = cmd.Process.Kill() })
		said, err := cmd.CombinedOutput()
		serves.Stop()
		var ended *exec.ExitError
		if !errors.As(err, &ended) || ended.ExitCode() != operator.Misused || !strings.Contains(string(said), "--directory is the account directory's address") || strings.Contains(string(said), "directory-secret") {
			t.Errorf("%q: %v, %s", named, err, said)
		}
		if _, err := os.Lstat(root); !os.IsNotExist(err) {
			t.Errorf("%q: it made something: %v", named, err)
		}
	}
	// Named twice as one, it is the last, and that is what is kept.
	if o, err := read([]string{"--directory", "https://first.example", "--directory", "https://accounts.example"}, io.Discard); err != nil || o.host.Directory != "https://accounts.example" {
		t.Errorf("%+v, %v", o.host.Directory, err)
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
	// kvm is where other nodes ask it, if they do.
	kvm string
	// said is what it wrote down, once it has ended.
	said chan string
}

// starts starts one, and answers once it serves, or with how it ended.
func starts(t *testing.T, root string, more ...string) (*daemon, error) {
	t.Helper()
	return startsIn(t, "", root, more...)
}

// startsIn is starts, in a cgroup of its own where one is named.
func startsIn(t *testing.T, group, root string, more ...string) (*daemon, error) {
	t.Helper()
	program := filepath.Join(root, "fakehome")
	cmd := hostd(t, append([]string{"serve", "--root", root, "--cyfrd", program, "--cyfr-teller", program,
		"--directory", "https://accounts.example", "--listen", "127.0.0.1:0"}, more...)...)
	if group != "" {
		folder, err := os.Open("/sys/fs/cgroup" + group)
		if err != nil {
			t.Fatal(err)
		}
		defer folder.Close()
		cmd.SysProcAttr = &syscall.SysProcAttr{UseCgroupFD: true, CgroupFD: int(folder.Fd())}
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	d := &daemon{T: t, cmd: cmd, said: make(chan string, 1)}
	t.Cleanup(func() { _ = cmd.Process.Kill() })
	// It may have something else to say first.
	var before strings.Builder
	lines := bufio.NewReader(stderr)
	for d.address == "" {
		text, err := lines.ReadString('\n')
		before.WriteString(text)
		if err != nil {
			return nil, fmt.Errorf("it said %s, %w", before.String(), cmd.Wait())
		}
		var line struct{ Msg, At string }
		if json.Unmarshal([]byte(text), &line) != nil {
			continue
		}
		switch line.Msg {
		case "serving":
			d.address = line.At
		case "runs virtual machines for other nodes":
			d.kvm = line.At
		}
	}
	go func() {
		rest, _ := io.ReadAll(lines)
		d.said <- before.String() + string(rest)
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

// beside is what a command says beside what it prints, where it is done: the
// line that writes it down, where no cyfr-hostd serves that would, and what
// it tells its operator of what cannot be undone.
var beside = []string{`"msg":"command"`, "cyfr-hostd: a barred home opens again by", "cyfr-hostd: whoever opens this link administers", "is deleted here once it is open there",
	"cyfr-hostd: hostd.db was put back", "cyfr-hostd: trusted again", "cyfr-hostd: no other node is trusted yet", "has to do with no other node before it is started again",
	"cyfr-hostd: this cyfr-hostd has no object storage to ask", "and no restore of it is declared", "deletes its copy by this", "has not deleted its copy yet", "nothing more is heard here of its copy", "is for a home that another node has"}

// does is types, of a command that is done, and that says nothing else.
func does(t *testing.T, root string, args ...string) string {
	t.Helper()
	out, said, exit := types(t, root, args...)
	for line := range strings.Lines(said) {
		if !slices.ContainsFunc(beside, func(known string) bool { return strings.Contains(line, known) }) {
			t.Errorf("%q said %s", args, line)
		}
	}
	if exit != operator.Done {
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
	// Nobody deletes it who does not say that it is meant.
	if out, said, exit := types(t, root, "home", "remove", id); exit != operator.Misused || !strings.Contains(said, "--yes") || out != "" {
		t.Errorf("it is removed with %d, %q: %s", exit, out, said)
	}
	if is, status := d.ask("home.example"); status != http.StatusOK || is.Home != id {
		t.Errorf("it answered %d, %+v", status, is)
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
	if out := does(t, root, "home", "close", id); out != "closed "+id+" home.example\n" {
		t.Errorf("it printed %q", out)
	}
	// One that is open is closed for it, and what was removed is said.
	open, _ := d.ask("home.example")
	if out := does(t, root, "home", "remove", id, "--yes"); out != "removed "+id+" home.example\n" {
		t.Errorf("it printed %q", out)
	}
	gone(t, open.PID)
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
	does(t, root, "home", "remove", other, "--yes")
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

// refuses is types, of a command that is not done, which says so.
func refuses(t *testing.T, root, says string, args ...string) {
	t.Helper()
	if out, said, exit := types(t, root, args...); exit != operator.NotDone || !strings.Contains(said, says) || out != "" {
		t.Errorf("%q ended with %d, and printed %q: %s", args, exit, out, said)
	}
}

// A restore holds every home until its own is declared, whichever way the
// node is told of it.
func TestARestoreHoldsEveryHome(t *testing.T) {
	root := daemons(t)
	d := must(t, root)
	if out := does(t, root, "node", "unbar"); out != "CYFR_RESTORE_DECLARED=0\n" {
		t.Errorf("of a machine that has no home it printed %q", out)
	}
	first, _ := creates(t, root, "first.example")
	second, _ := creates(t, root, "second.example")
	// Homes that nobody holds were not restored, by this command's word, which
	// names them.
	refuses(t, root, "no home is held", "node", "unbar")
	for _, id := range []string{first, second} {
		refuses(t, root, id, "node", "unbar")
	}
	if _, status := d.ask("first.example"); status != http.StatusOK {
		t.Errorf("it answered %d", status)
	}
	does(t, root, "node", "bar", first, "second.example")
	for _, host := range []string{"first.example", "second.example"} {
		if _, status := d.ask(host); status != http.StatusServiceUnavailable {
			t.Errorf("%s answered %d", host, status)
		}
	}
	d.ends(d.terminate)
	if out := does(t, root, "node", "unbar"); strings.Count(out, "CYFR_RESTORE_ID=") != 2 || !strings.HasSuffix(out, "CYFR_RESTORE_DECLARED=2\n") {
		t.Errorf("it printed %q", out)
	}
	refuses(t, root, "no home is held", "node", "unbar")
	holds := func(when string, held ...string) {
		t.Helper()
		for _, host := range []string{"first.example", "second.example"} {
			want := http.StatusOK
			if slices.Contains(held, host) {
				want = http.StatusServiceUnavailable
			}
			if _, status := d.ask(host); status != want {
				t.Errorf("%s: %s answered %d", when, host, status)
			}
		}
	}
	database := filepath.Join(root, "hostd.db")
	backup, err := os.ReadFile(database)
	if err != nil {
		t.Fatal(err)
	}
	puts := func() {
		if err := os.WriteFile(database, backup, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	// Where nothing has run since, it is what was left here.
	puts()
	d = must(t, root)
	holds("put where it was")
	d.ends(d.terminate)
	// It says that nobody is held, and nobody types anything: each home is held all the same,
	// by every node from then on. So it is by the same backup once more, whatever was declared.
	for _, when := range []string{"put back", "put back again"} {
		puts()
		for range 2 {
			d = must(t, root)
			holds(when, "first.example", "second.example")
			d.ends(d.terminate)
		}
		d = must(t, root)
		// No home is made that would open with nothing declared of it.
		refuses(t, root, "a restore is under way", "home", "create", "--address", "https://new.example")
		if _, status := d.ask("new.example"); status != http.StatusMisdirectedRequest {
			t.Errorf("a home that was not made answered %d", status)
		}
		if out := does(t, root, "node", "unbar", first); !strings.HasPrefix(out, "CYFR_RESTORE_ID="+first+":rst_") || !strings.HasSuffix(out, "CYFR_RESTORE_DECLARED=1\n") {
			t.Errorf("it printed %q", out)
		}
		holds(when+", the first declared", "second.example")
		d.ends(d.terminate)
		d = must(t, root)
		holds(when+", the first declared, and started again", "second.example")
		d.ends(d.terminate)
	}
	// It is over with the last of them, whoever is named, and wherever the node ends then.
	d = must(t, root)
	does(t, root, "node", "unbar", second)
	d.kill()
	d = must(t, root)
	holds("both declared, and started again")
	creates(t, root, "new.example")
	d.ends(d.terminate)
}

// A snapshot is of what `node parts` lists, and nothing else is needed: on a
// machine that has that alone every home is there, and opens as it was once its restore is
// declared, and no sooner.
func TestASnapshotIsWhole(t *testing.T) {
	root := daemons(t)
	d := must(t, root)
	ids := map[string]string{}
	for _, host := range []string{"open.example", "barred.example", "new.example"} {
		ids[host], _ = creates(t, root, host)
	}
	if is, _ := d.ask("open.example"); is.Generation != 1 {
		t.Errorf("it opened as %+v", is)
	}
	does(t, root, "node", "bar", ids["barred.example"])
	// What is written meanwhile would not be in it.
	refuses(t, root, "a cyfr-hostd serves the homes", "node", "parts")
	d.ends(d.terminate)
	var parts struct {
		Database string
		Homes    []struct{ ID, Home, Teller string }
	}
	if err := json.Unmarshal([]byte(does(t, root, "node", "parts", "--json")), &parts); err != nil || len(parts.Homes) != 3 {
		t.Fatalf("a snapshot is of %+v, %v", parts, err)
	}
	was := rows(t, root)
	copies := func(from, to string) {
		t.Helper()
		if said, err := exec.Command("cp", "-a", from, to).CombinedOutput(); err != nil {
			t.Fatalf("%v: %s", err, said)
		}
	}
	snapshot := t.TempDir()
	copies(parts.Database, filepath.Join(snapshot, "database"))
	for _, one := range parts.Homes {
		copies(one.Home, filepath.Join(snapshot, one.ID+"-home"))
		copies(one.Teller, filepath.Join(snapshot, one.ID+"-teller"))
	}
	for _, name := range []string{"homes", "hostd.db", "hostd.run", "settings.json", "node.key", "certs", "locus"} {
		if err := os.RemoveAll(filepath.Join(root, name)); err != nil {
			t.Fatal(err)
		}
	}
	for _, folder := range append([]string{filepath.Join(root, "homes")}, func() (all []string) {
		for _, one := range parts.Homes {
			all = append(all, filepath.Dir(one.Home))
		}
		return all
	}()...) {
		if err := errors.Join(os.Mkdir(folder, 0o711), os.Chmod(folder, 0o711)); err != nil {
			t.Fatal(err)
		}
	}
	copies(filepath.Join(snapshot, "database"), parts.Database)
	for _, one := range parts.Homes {
		copies(filepath.Join(snapshot, one.ID+"-home"), one.Home)
		copies(filepath.Join(snapshot, one.ID+"-teller"), one.Teller)
	}
	for host, row := range was {
		row.State, row.Held = store.Barred, true
		was[host] = row
	}
	if is := rows(t, root); !reflect.DeepEqual(is, was) {
		t.Errorf("there is %+v, and was %+v", is, was)
	}
	d = must(t, root)
	for host := range ids {
		if _, status := d.ask(host); status != http.StatusServiceUnavailable {
			t.Errorf("%s answered %d before its restore is declared", host, status)
		}
	}
	if out := does(t, root, "node", "unbar"); !strings.HasSuffix(out, "CYFR_RESTORE_DECLARED=3\n") {
		t.Errorf("it printed %q", out)
	}
	for host, generation := range map[string]int64{"open.example": 2, "barred.example": 1, "new.example": 1} {
		if is, status := d.ask(host); status != http.StatusOK || is.Generation != generation || is.Home != ids[host] {
			t.Errorf("%s answered %d, %+v", host, status, is)
		}
	}
	d.ends(d.terminate)
}

// A snapshot has nothing that a Locus knows a home by, and the node that it is
// put back on may give its homes none: what a home's programs keep is a part of
// the next snapshot all the same, and goes with the home.
func TestWhatAHomeKeptInALocusIsKnownAfterARestore(t *testing.T) {
	root := daemons(t)
	d := must(t, root, "--locus", "locus.example")
	id, _ := creates(t, root, "home.example")
	d.ends(d.terminate)
	kept := programsKept(t, root, id)
	// All that no path of `node parts` is of.
	for _, name := range []string{"locus/homes", "locus/public", filepath.Join("homes", id, "run"), "settings.json", "hostd.run"} {
		if err := os.RemoveAll(filepath.Join(root, name)); err != nil {
			t.Fatal(err)
		}
	}
	d = must(t, root)
	d.ends(d.terminate)
	parts := func() {
		t.Helper()
		if parts := does(t, root, "node", "parts"); !strings.Contains(parts, "programs  "+kept) {
			t.Errorf("a snapshot is of\n%s", parts)
		}
	}
	parts()
	does(t, root, "node", "unbar")
	parts()
	d = must(t, root)
	creates(t, root, "never.example")
	does(t, root, "home", "remove", id, "--yes")
	if _, err := os.Lstat(kept); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("what its programs kept: %v", err)
	}
	d.ends(d.terminate)
}

// programsKept has the home's programs have kept something, and is the folder of it.
func programsKept(t *testing.T, root, id string) string {
	t.Helper()
	kept := filepath.Join(root, "locus", "private", "kept", id)
	disk := filepath.Join(kept, strings.Repeat("0a", 32))
	if err := errors.Join(os.MkdirAll(disk, 0o700), os.WriteFile(filepath.Join(disk, "note"), []byte("kept"), 0o600)); err != nil {
		t.Fatal(err)
	}
	return kept
}

// A lease that another opening may have is not forgotten by a node that ends,
// nor by what the home ends with next.
func TestALeaseThatMayStandOutlivesTheDaemon(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	d := must(t, root)
	id, _ := creates(t, root, "home.example")
	row := store.Home{Folder: filepath.Join(root, "homes", id), UIDCyfrd: homes.DefaultUsers.First}
	plant(t, row, "end held")
	if _, status := d.ask("home.example"); status != http.StatusServiceUnavailable {
		t.Errorf("it answered %d", status)
	}
	refuses(t, root, "lease", "home", "remove", id, "--yes")
	d.ends(d.terminate)
	refuses(t, root, "lease", "home", "remove", id, "--yes")
	d = must(t, root)
	refuses(t, root, "lease", "home", "remove", id, "--yes")
	plant(t, row, "end rolled_back")
	refuses(t, root, "78", "home", "open", id)
	refuses(t, root, "lease", "home", "remove", id, "--yes")
	d.ends(d.terminate)
}

// What a home says of when it is due is there though its daemon is killed as
// it says so.
func TestWhenAHomeIsDueOutlivesTheDaemon(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	d := must(t, root)
	creates(t, root, "home.example")
	at := time.Now().Add(time.Hour).UnixMilli()
	request, err := http.NewRequest(http.MethodGet, fmt.Sprintf("http://%s/rest?next_wake=%d", d.address, at), nil)
	if err != nil {
		t.Fatal(err)
	}
	request.Host, request.Close = "home.example", true
	got, err := http.DefaultClient.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	got.Body.Close()
	listed := func() int64 {
		var all []struct {
			NextWake int64 `json:"next_wake"`
		}
		if err := json.Unmarshal([]byte(does(t, root, "home", "list", "--json")), &all); err != nil || len(all) != 1 {
			t.Fatalf("%+v, %v", all, err)
		}
		return all[0].NextWake
	}
	eventually(t, "it is listed", func() bool { return listed() == at })
	d.kill()
	if is := rows(t, root)["home.example"]; is.State != store.Open || is.NextWake.V != at {
		t.Errorf("it is left as %+v", is)
	}
	d = must(t, root)
	if due := listed(); due != at {
		t.Errorf("it is due at %d, and not at %d", due, at)
	}
	d.ends(d.terminate)
}

// However fast a home says anew when it is due, whoever was told has that be
// so, or later, though the daemon is killed at once.
func TestWhatWasToldOfWhenAHomeIsDueIsSo(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	d := must(t, root)
	creates(t, root, "home.example")
	home, _ := d.ask("home.example")
	began := time.Now().Add(time.Hour).UnixMilli()
	const many = 25
	for i := range many {
		request, err := http.NewRequest(http.MethodGet, fmt.Sprintf("http://%s/rest?next_wake=%d", d.address, began+int64(i)*60_000), nil)
		if err != nil {
			t.Fatal(err)
		}
		request.Host, request.Close = "home.example", true
		got, err := http.DefaultClient.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		got.Body.Close()
	}
	var told []struct {
		NextWake int64 `json:"next_wake"`
	}
	// A home rests once nobody is connected to it, and says when it is due
	// then: its answer may be here before that is.
	eventually(t, "it is listed as due", func() bool {
		told = nil
		if err := json.Unmarshal([]byte(does(t, root, "home", "list", "--json")), &told); err != nil || len(told) != 1 {
			t.Fatalf("it is listed as %+v, %v", told, err)
		}
		return told[0].NextWake != 0
	})
	d.kill()
	if told[0].NextWake < began {
		t.Fatalf("it is listed as %+v", told)
	}
	if is := rows(t, root)["home.example"].NextWake; is.V < told[0].NextWake {
		t.Errorf("it is due at %d, and whoever asked was told %d", is.V, told[0].NextWake)
	}
	gone(t, home.PID) // As it is once nobody hears it.
}

// What a daemon cannot begin with is said, and is the end of it.
func TestADaemonThatCannotBeginSaysWhy(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	for what, one := range map[string]struct {
		args []string
		says string
	}{
		"no such folder": {[]string{"--locus", "10.0.0.2", "--locus-dir", "/none/locus"}, "/none/locus"},
		"no certificate": {[]string{"--mode", "terminate", "--tls-certificate", "/none/c", "--tls-key", "/none/k"}, "/none/c"},
	} {
		_, err := starts(t, root, one.args...)
		var ended *exec.ExitError
		if !errors.As(err, &ended) || ended.ExitCode() != operator.NotDone || !strings.Contains(err.Error(), one.says) || strings.Contains(err.Error(), "panic") {
			t.Errorf("%s: %v", what, err)
		}
	}
	d := must(t, root)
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
	for _, host := range []string{"closed", "waking", "open", "draining", "barred", "moving", "standby", "removed", "reported"} {
		ids[host], _ = creates(t, root, host+".example")
	}
	d.ends(d.terminate)
	// No command has a home be on its way to another node, stand by for one, or
	// be removed in part.
	held, err := store.New(filepath.Join(root, "hostd.db"))
	if err != nil {
		t.Fatal(err)
	}
	if err := errors.Join(held.Move(ids["moving"], store.Moving), held.Move(ids["standby"], store.Standby), held.Move(ids["removed"], store.Removed), held.Close()); err != nil {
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
		"barred": store.Barred, "moving": store.Moving, "standby": store.Standby, "removed": store.Removed, "reported": store.Closed,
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
		"closed": 200, "waking": 200, "open": 200, "draining": 200, "barred": 503, "moving": 503, "standby": 503, "reported": 503, "removed": 421,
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
	// Its end is its own, and over before the daemon's begins.
	eventually(t, "it has ended", func() bool { return strings.Contains(does(t, root, "home", "list"), "home.example  closed") })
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

// The node's Locus knows a home by a credential of that opening's own, for as long
// as the home is open, and by nothing that is written down elsewhere. What an
// earlier node left it to know, it knows no more. test/boot.sh --locus has a real
// one.
func TestTheNodesLocusKnowsAHomeWhileItIsOpen(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	with := []string{"--locus", "locus.example"}
	d := must(t, root, with...)
	id, _ := creates(t, root, "home.example")
	knows := func(id string) (secret string) {
		t.Helper()
		text, err := os.ReadFile(filepath.Join(root, "locus", "homes", id+".json"))
		if errors.Is(err, os.ErrNotExist) {
			return ""
		}
		var known struct{ Secret string }
		if err := errors.Join(err, json.Unmarshal(text, &known)); err != nil || known.Secret == "" {
			t.Fatalf("its Locus knows it by %q, %v", text, err)
		}
		return known.Secret
	}
	if knows(id) != "" {
		t.Error("a home that was never open is known")
	}
	var had []string
	for range 2 {
		is, status := d.ask("home.example")
		if status != http.StatusOK || is.Locus != "locus.example:4200" || is.Builds != "locus.example:4100" || is.Backends != "locus.example:4101" {
			t.Errorf("it answered %d, and is told of %q, %q and %q", status, is.Locus, is.Builds, is.Backends)
		}
		had = append(had, knows(id))
		does(t, root, "home", "close", id)
		if knows(id) != "" {
			t.Error("a home that has closed is known still")
		}
	}
	if had[0] == "" || had[0] == had[1] {
		t.Error("two openings are known by one credential")
	}
	d.ask("home.example")
	had = append(had, knows(id))
	d.kill()
	if knows(id) != had[2] {
		t.Error("a daemon that is killed took it away")
	}
	const other = "qrstuvwxyz234567"
	if err := os.WriteFile(filepath.Join(root, "locus", "homes", other+".json"), []byte("{}"), 0o400); err != nil {
		t.Fatal(err)
	}
	// Whether its homes have one or not.
	next := must(t, root)
	if knows(id) != "" || knows(other) != "" {
		t.Error("the next node leaves homes known that are not open")
	}
	if is, _ := next.ask("home.example"); is.Locus != "" || knows(id) != "" {
		t.Errorf("it is told that its Locus is at %q", is.Locus)
	}
	for _, said := range []string{next.ends(next.terminate), <-d.said} {
		for _, secret := range had {
			if strings.Contains(said, secret) {
				t.Errorf("it wrote down\n%s", said)
			}
		}
	}
}

// A home that is due wakes as its node begins, and is given its credential then.
// What an earlier node left is swept before that, half written ones among it, or
// the home's own may go with it.
func TestNoHomeWakesBeforeItsLocusIsSwept(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	with := []string{"--locus", "locus.example"}
	d := must(t, root, with...)
	id, _ := creates(t, root, "home.example")
	if _, status := d.ask("home.example"); status != http.StatusOK {
		t.Fatalf("it answered %d", status)
	}
	does(t, root, "home", "close", id)
	d.kill()
	was := rows(t, root)["home.example"]
	if was.State != store.Closed {
		t.Fatalf("it is left as %+v", was)
	}
	// Make the home due while the node is stopped, so only its next start can wake it.
	db, err := store.New(databaseOf(root))
	if err != nil {
		t.Fatal(err)
	}
	due := sql.Null[int64]{V: time.Now().UnixMilli(), Valid: true}
	if err := errors.Join(db.Due(id, due), db.Close()); err != nil {
		t.Fatal(err)
	}
	was.NextWake = due
	// What cannot be swept ends the node as it begins.
	stays := filepath.Join(root, "locus", "homes", "qrstuvwxyz234567.json.new")
	if err := os.MkdirAll(filepath.Join(stays, "x"), 0o700); err != nil {
		t.Fatal(err)
	}
	if next, err := starts(t, root, with...); err == nil {
		t.Errorf("it serves:\n%s", next.ends(next.terminate))
	} else if !strings.Contains(err.Error(), "what the node's Locus knows homes by that are not here") {
		t.Errorf("it could not start: %v", err)
	}
	if is := rows(t, root)["home.example"]; is.State != store.Closed || is.Activation != was.Activation || is.NextWake != was.NextWake {
		t.Errorf("after the failed sweep it is %+v, and was %+v", is, was)
	}
	if err := os.RemoveAll(stays); err != nil {
		t.Fatal(err)
	}
	next := must(t, root, with...)
	eventually(t, "it wakes", func() bool { return strings.Contains(does(t, root, "home", "list"), "home.example  open") })
	if _, err := os.Lstat(filepath.Join(root, "locus", "homes", id+".json")); err != nil {
		t.Errorf("its Locus does not know it: %v", err)
	}
	next.ends(next.terminate)
}

// Whether homes have a Locus may change with each start of the node: what the
// programs of one have kept is found all the same, and what one never had is not
// missed.
func TestWhatAHomeKeepsIsFoundHoweverTheNodeIsStarted(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	d := must(t, root)
	never, _ := creates(t, root, "never.example")
	id, _ := creates(t, root, "with.example")
	d.ends(d.terminate)
	kept := programsKept(t, root, id)
	for _, args := range [][]string{{"--locus", "10.0.0.2"}, nil} {
		d = must(t, root, args...)
		d.ends(d.terminate)
		if parts := does(t, root, "node", "parts"); strings.Count(parts, "programs") != 1 || !strings.Contains(parts, kept) {
			t.Errorf("with %q a snapshot is of\n%s", args, parts)
		}
	}
	for _, id := range []string{never, id} {
		does(t, root, "home", "remove", id, "--yes")
	}
	if left, err := os.ReadDir(filepath.Dir(kept)); err != nil || len(left) != 0 {
		t.Errorf("there is %v, %v", left, err)
	}
}

// The next daemon may be in another group than the last, by whoever starts it,
// and what that left is where that was. A teller that has read no key does not
// end by itself, and has the folder that the next one needs.
func TestADaemonFindsWhatOneInAnotherGroupLeft(t *testing.T) {
	t.Parallel()
	groups := hosttest.Groups(t)
	if groups == nil || groups.Base != "/" {
		t.Skip("it takes root, and a container whose groups are all this test's")
	}
	root := daemons(t)
	// Each is started in the group beside its homes', as systemd does by
	// DelegateSubgroup: the kernel has no process in one that is shared out.
	first, second := "/first-"+filepath.Base(root), "/second-"+filepath.Base(root)
	for _, name := range []string{first, first + "/daemon", second, second + "/daemon"} {
		if err := os.Mkdir("/sys/fs/cgroup"+name, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	d, err := startsIn(t, first+"/daemon", root)
	if err != nil {
		t.Fatal(err)
	}
	id, _ := creates(t, root, "home.example")
	fault := filepath.Join(root, "homes", id, "teller", "fault")
	if err := os.WriteFile(fault, []byte("cold"), 0o644); err != nil {
		t.Fatal(err)
	}
	if is, status := d.ask("home.example"); status != http.StatusOK {
		t.Errorf("it answered %d, %+v", status, is)
	}
	teller := hosttest.Running(id, "teller")
	d.kill()
	if teller <= 0 || hosttest.Gone(teller) {
		t.Fatalf("its teller is %d, and is not there: nothing is tested", teller)
	}
	if d, err = startsIn(t, second+"/daemon", root); err != nil {
		t.Fatal(err)
	}
	if !hosttest.Gone(teller) {
		t.Error("it serves, and the teller of the last one is there still")
	}
	if is, status := d.ask("home.example"); status != http.StatusOK || is.Generation != 2 {
		t.Errorf("it answered %d, %+v", status, is)
	}
	if _, err := os.Stat("/sys/fs/cgroup" + first + "/homes"); !os.IsNotExist(err) {
		t.Errorf("the last one's groups are there still: %v", err)
	}
	d.ends(d.terminate)
	// One that is gone is not looked for for ever.
	if d, err = startsIn(t, second+"/daemon", root); err != nil {
		t.Fatal(err)
	}
	if o, err := kept(root); err != nil || !slices.Equal(o.groups, []string{second}) {
		t.Errorf("it looks in %q, %v", o.groups, err)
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
	base := filepath.Join(groups.Base, "another-"+filepath.Base(root))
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
	if err != nil || !slices.Equal(o.groups, []string{groups.Base}) {
		t.Fatalf("the daemon's group is written down as %q, %v", o.groups, err)
	}
	o.groups = append(o.groups, base)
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
	does(t, root, "home", "remove", ids[0], "--yes")
	if !gones[0]() || gones[1]() {
		t.Error("it was served, and its certificate is not gone alone")
	}
	d.ends(d.terminate)
	does(t, root, "home", "remove", ids[1], "--yes")
	if !gones[1]() {
		t.Error("it was not served, and its certificate is there still")
	}
	// Nor is it kept by a node that has a proxy end TLS now.
	d = must(t, root)
	third, _ := creates(t, root, "third.example")
	left := keep("third.example")
	does(t, root, "home", "remove", third, "--yes")
	if !left() {
		t.Error("it was served behind a proxy, and its certificate is there still")
	}
	left = keep("gone.example")
	d.ends(d.terminate)
	d = must(t, root)
	if !left() {
		t.Error("one is kept behind a proxy that no home has the name of")
	}
	d.ends(d.terminate)
}

func eventually(t *testing.T, what string, is func() bool) {
	t.Helper()
	for deadline := time.Now().Add(15 * time.Second); !is(); time.Sleep(5 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("never: " + what)
		}
	}
}
