// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"bufio"
	"context"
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
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/fakehome"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// This test's program is the fake home, and, started as `hostd`, what main
// is, but that whoever runs the test need not be root.
func TestMain(m *testing.M) {
	fakehome.Main()
	if len(os.Args) > 1 && os.Args[1] == "hostd" {
		o, err := read(os.Args[2:], os.Stderr)
		if err != nil {
			os.Exit(usage)
		}
		o.host.OneUser = os.Geteuid() != 0
		told, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM)
		defer stop()
		says := slog.New(slog.NewJSONHandler(os.Stderr, nil))
		if err := serve(told, o, says, func(at net.Addr) { says.Info("serving", "at", at.String()) }); err != nil {
			says.Error("stopped", "why", err)
			os.Exit(1)
		}
		os.Exit(0)
	}
	os.Exit(m.Run())
}

func TestWhatItIsStartedWith(t *testing.T) {
	least := []string{"serve", "--root", "/srv/cyfr/", "--cyfrd", "/usr/bin/cyfrd", "--directory", "https://accounts.example"}
	o, err := read(least, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	if o.root != "/srv/cyfr" || o.listen.String() != "127.0.0.1:4001" || o.quiet != 10*time.Minute || o.host.OneUser || o.host.Output != nil || o.users != (homes.Users{First: 20_000, Last: 59_999}) {
		t.Errorf("%+v", o)
	}
	with := func(more ...string) []string { return append(append([]string{}, least...), more...) }
	for _, args := range [][]string{
		with("--listen", "127.0.0.2:4001"), with("--listen", "[::1]:4001"), with("--listen", "[::ffff:127.0.0.1]:80"),
		with("--last-user", "4294967293"),
		with("--prism", "/usr/share/cyfr/prism", "--seed", "/usr/share/cyfr/seed", "--most-open", "1", "--quiet", "1s"),
	} {
		if _, err := read(args, io.Discard); err != nil {
			t.Errorf("%q: %v", args, err)
		}
	}
	for why, args := range map[string][]string{
		"nothing": nil, "no command": least[1:], "another command": {"home"}, "no root": {"serve", "--cyfrd", "/c", "--directory", "d"},
		"no program": {"serve", "--root", "/r", "--directory", "d"}, "no directory": least[:5],
		"a root from here": with("--root", "srv"), "a program from here": with("--cyfrd", "cyfrd"),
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
	own, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	for _, first := range []string{"4294967296", "4294987296"} {
		said, err := exec.Command(own, "hostd", "serve", "--root", root, "--cyfrd", own, "--directory", "https://accounts.example",
			"--listen", "127.0.0.1:0", "--first-user", first, "--last-user", "5000000000").CombinedOutput()
		var ended *exec.ExitError
		if !errors.As(err, &ended) || ended.ExitCode() != usage || !strings.Contains(string(said), "the homes' users") {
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
func starts(t *testing.T, root string) (*daemon, error) {
	t.Helper()
	own, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(own, "hostd", "serve", "--root", root, "--cyfrd", filepath.Join(root, "fakehome"),
		"--directory", "https://accounts.example", "--listen", "127.0.0.1:0")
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

func rows(t *testing.T, root string) *store.Store {
	t.Helper()
	all, err := store.New(filepath.Join(root, "hostd.db"))
	if err != nil {
		t.Fatal(err)
	}
	return all
}

// A cyfr-hostd that is stopped closes its homes. One that is killed leaves
// them to end by themselves, and the next one opens them again, but for
// those that are held.
func TestADaemonThatStopsAndOneThatIsKilledLeaveNoHomeBehind(t *testing.T) {
	root := hosttest.Root(t, "")
	if program := hosttest.Program(t, root); program != filepath.Join(root, "fakehome") {
		if err := os.Symlink(program, filepath.Join(root, "fakehome")); err != nil {
			t.Fatal(err)
		}
	}
	made := rows(t, root)
	node, err := homes.New(homes.Config{
		Root: root, Rows: made, Machine: &homes.Host{OneUser: os.Geteuid() != 0}, Users: homes.Users{First: 20_000, Last: 59_999},
		Known: homes.Known, MostOpen: 1, Log: slog.New(slog.DiscardHandler),
	})
	if err != nil {
		t.Fatal(err)
	}
	ids := map[string]string{}
	for _, host := range []string{"home.example", "barred.example", "moving.example", "refuses.example"} {
		if ids[host], err = node.Create(host); err != nil {
			t.Fatal(err)
		}
	}
	held := map[string]store.State{"barred.example": store.Barred, "moving.example": store.Moving}
	for host, state := range held {
		if err := made.Move(ids[host], state); err != nil {
			t.Fatal(err)
		}
	}
	if err := made.Close(); err != nil {
		t.Fatal(err)
	}

	d, err := starts(t, root)
	if err != nil {
		t.Fatal(err)
	}
	first, status := d.ask("home.example")
	if status != http.StatusOK || first.Home != ids["home.example"] || first.Generation != 1 {
		t.Errorf("it answered %d, %+v", status, first)
	}
	// One that ends with 78 is its operator's to see to, whoever serves it.
	fault := filepath.Join(root, "homes", ids["refuses.example"], "home", "fault")
	if err := os.WriteFile(fault, []byte("end rolled_back"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, status := d.ask("refuses.example"); status != http.StatusServiceUnavailable {
		t.Errorf("it answered %d", status)
	}
	if err := os.Remove(fault); err != nil {
		t.Fatal(err)
	}
	held["refuses.example"] = store.Closed
	// A home writes nothing in its daemon's name.
	const forged = `{"level":"ERROR","msg":"forged"}` + "\n"
	shout, err := http.NewRequest(http.MethodPost, "http://"+d.address+"/shout", strings.NewReader(forged))
	if err != nil {
		t.Fatal(err)
	}
	shout.Host = "home.example"
	if got, err := http.DefaultClient.Do(shout); err != nil || got.Body.Close() != nil || got.StatusCode != http.StatusOK {
		t.Errorf("it answered %v, %v", got, err)
	}
	for host := range held {
		if _, status := d.ask(host); status != http.StatusServiceUnavailable {
			t.Errorf("%s answered %d", host, status)
		}
	}
	// A second one beside it could start each home twice.
	if _, err := starts(t, root); err == nil || !strings.Contains(err.Error(), "locked") {
		t.Errorf("another serves the same root: %v", err)
	}
	if err := d.cmd.Process.Signal(syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	said := <-d.said
	if err := d.cmd.Wait(); err != nil {
		t.Errorf("it ended with %v", err)
	}
	if !hosttest.Gone(first.PID) {
		t.Error("it stopped, and its home is there still")
	}
	if strings.Contains(said, "secret") || strings.Contains(said, "forged") || strings.Contains(said, "fakehome") ||
		strings.Contains(said, "WARN") || strings.Count(said, `"msg":"request"`) != 6 {
		t.Errorf("it wrote down\n%s", said)
	}

	if d, err = starts(t, root); err != nil {
		t.Fatal(err)
	}
	second, _ := d.ask("home.example")
	if err := d.cmd.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	_ = d.cmd.Wait()
	gone(t, second.PID)
	left := rows(t, root)
	all, err := left.Homes()
	if err := errors.Join(err, left.Close()); err != nil {
		t.Fatal(err)
	}
	for _, row := range all {
		want := held[row.Host]
		if want == "" {
			want = store.Open // As it was, whatever has become of it.
		}
		if row.State != want || row.Reported != (row.Host == "refuses.example") {
			t.Errorf("%s is written down as %+v", row.Host, row)
		}
	}

	if d, err = starts(t, root); err != nil {
		t.Fatal(err)
	}
	if third, status := d.ask("home.example"); status != http.StatusOK || third.Generation != 3 || third.PID == second.PID {
		t.Errorf("it answered %d, %+v", status, third)
	}
	for host := range held {
		if _, status := d.ask(host); status != http.StatusServiceUnavailable {
			t.Errorf("%s answered %d", host, status)
		}
	}
	if err := d.cmd.Process.Signal(syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	<-d.said
	if err := d.cmd.Wait(); err != nil {
		t.Errorf("it ended with %v", err)
	}
}
