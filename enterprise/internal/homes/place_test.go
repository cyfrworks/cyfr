// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"context"
	"errors"
	"io/fs"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// here is a host whose homes are this user's, and one new home of it. Its
// path is short, whatever the test is called: a socket's may not be long.
func here(t *testing.T) (*Host, store.Home) {
	t.Helper()
	root, err := os.MkdirTemp("", "homes.")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := os.RemoveAll(root); err != nil {
			t.Error(err)
		}
	})
	return &Host{OneUser: true}, store.Home{ID: "one", Folder: filepath.Join(root, "homes", "one"), UIDCyfrd: 50000, UIDTeller: 50001}
}

func TestAHomesFoldersAreEachItsUsersAlone(t *testing.T) {
	h, home := here(t)
	// Whatever this process takes away of a mode, they have the whole of it.
	defer syscall.Umask(syscall.Umask(0o077))
	if err := h.Make(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	for path, mode := range map[string]fs.FileMode{
		"..": 0o711, ".": 0o711, "home": 0o700, "teller": 0o700, "run": 0o770 | fs.ModeSticky,
	} {
		about, err := os.Lstat(filepath.Join(home.Folder, path))
		if err != nil {
			t.Fatal(err)
		}
		if about.Mode() != mode|fs.ModeDir {
			t.Errorf("%s has mode %v", path, about.Mode())
		}
	}
	if err := place(home.Folder).check(h.owners(home)); err != nil {
		t.Error(err)
	}
	if err := h.Make(t.Context(), home); err == nil {
		t.Error("it was made over another")
	}
	if err := h.Unmake(t.Context(), home, true); err != nil {
		t.Error(err)
	}
	if _, err := os.Lstat(home.Folder); !os.IsNotExist(err) {
		t.Errorf("it is there still: %v", err)
	}
}

// A home of a machine that has no witness is not started, for whatever it is, and has
// nothing left of it. Its program is not even looked for.
func TestNoHomeStartsWithoutAWitness(t *testing.T) {
	h, home := here(t)
	h.Cyfrd = filepath.Join(home.Folder, "none")
	if err := h.Make(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	if _, err := h.Start(home, ""); !errors.Is(err, errNoWitness) {
		t.Errorf("it starts: %v", err)
	}
	if _, err := h.SetupLink(t.Context(), home); !errors.Is(err, errNoWitness) {
		t.Errorf("it is asked for a link: %v", err)
	}
	if left, err := os.ReadDir(filepath.Join(home.Folder, "run")); err != nil || len(left) != 0 {
		t.Errorf("there is %v, %v", left, err)
	}
}

func TestEachFolderIsItsOwnersByNumber(t *testing.T) {
	home := store.Home{UIDCyfrd: 50000, UIDTeller: 50001}
	uid, gid := os.Geteuid(), os.Getegid()
	want := map[string][2]int{
		"/srv/homes/one": {uid, gid}, "/srv/homes/one/home": {50000, 50000},
		"/srv/homes/one/teller": {50001, 50000}, "/srv/homes/one/run": {uid, 50000},
	}
	for _, one := range place("/srv/homes/one").folders((&Host{}).owners(home)) {
		if got := [2]int{one.uid, one.group}; got != want[one.path] {
			t.Errorf("%s is of %v", one.path, got)
		}
		delete(want, one.path)
	}
	if len(want) != 0 {
		t.Errorf("there is no %v", want)
	}
}

// A home had other users here as the backup was made than it has now. Once what is on the disk is
// deleted, and what a snapshot has of the home is put back, nothing is left of the later ones: it
// is started as it was then.
func TestAHomeThatIsPutBackIsAsItWasByItsUsersThen(t *testing.T) {
	h, was := here(t)
	h.OneUser = os.Geteuid() != 0 // Only root has users to give.
	now := was
	now.ID, now.Folder = "abcdefghijklmnop", filepath.Join(filepath.Dir(was.Folder), "abcdefghijklmnop")
	was.ID, was.Folder = now.ID, now.Folder
	now.UIDCyfrd, now.UIDTeller = 50002, 50003
	if err := h.Make(t.Context(), now); err != nil {
		t.Fatal(err)
	}
	at := place(now.Folder)
	// What this user alone can have be another's is the mode.
	if err := errors.Join(os.Chmod(at.run(), 0o700), os.Mkdir(at.incoming(), 0o700)); err != nil {
		t.Fatal(err)
	}
	parts, err := OnDisk(filepath.Dir(filepath.Dir(now.Folder)), nil, func(store.Home) (string, error) { return "", nil })
	if err != nil || len(parts) != 1 {
		t.Fatalf("there is %+v, %v", parts, err)
	}
	for _, path := range append(parts[0].Rest, parts[0].Home, parts[0].Teller) {
		if err := os.RemoveAll(path); err != nil {
			t.Fatal(err)
		}
	}
	// What a snapshot has are the home's and its teller's.
	by := h.owners(was)
	for _, one := range at.folders(by) {
		if one.path == at.run() || one.path == now.Folder {
			continue
		}
		if err := os.MkdirAll(one.path, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := one.give(by.machine); err != nil {
			t.Fatal(err)
		}
	}
	if err := at.check(by); err != nil {
		t.Error(err)
	}
	if left, err := os.ReadDir(now.Folder); err != nil || len(left) != 3 {
		t.Errorf("there is %v, %v", left, err)
	}
	if about, err := os.Lstat(now.Folder); err != nil || about.Mode().Perm() != 0o711 {
		t.Errorf("the folder that they are in is %v, %v", about, err)
	}
}

func TestAHomeWhoseFoldersAreNotAsTheyWereMadeIsNotStarted(t *testing.T) {
	for what, change := range map[string]func(place) error{
		"open to another user":     func(p place) error { return os.Chmod(p.home(), 0o750) },
		"the teller's open too":    func(p place) error { return os.Chmod(p.teller(), 0o711) },
		"sockets anybody can take": func(p place) error { return os.Chmod(p.run(), 0o770) },
		"one that is gone":         func(p place) error { return os.Remove(p.teller()) },
		"a link in the place of one": func(p place) error {
			if err := os.Remove(p.home()); err != nil {
				return err
			}
			return os.Symlink(p.teller(), p.home())
		},
	} {
		h, home := here(t)
		h.Cyfrd, h.CyfrTeller = "/bin/true", "/bin/true"
		if err := h.Make(t.Context(), home); err != nil {
			t.Fatal(err)
		}
		if err := change(place(home.Folder)); err != nil {
			t.Fatal(err)
		}
		if p, err := h.Start(home, ""); err == nil {
			t.Errorf("%s: it started: %v", what, p)
		}
		if p, err := h.Teller(home); err == nil {
			t.Errorf("%s: its teller started: %v", what, p)
		}
		if link, err := h.SetupLink(t.Context(), home); err == nil {
			t.Errorf("%s: it made %s", what, link)
		}
	}
	// But the one for their sockets is made where there is none, as it was.
	h, home := here(t)
	h.CyfrTeller = "/bin/true"
	if err := h.Make(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(place(home.Folder).run()); err != nil {
		t.Fatal(err)
	}
	teller, err := h.Teller(home)
	if err != nil {
		t.Fatal(err)
	}
	<-teller.Ended()
	if about, err := os.Lstat(place(home.Folder).run()); err != nil || about.Mode() != fs.ModeDir|fs.ModeSticky|0o770 {
		t.Errorf("it is made as %v, %v", about.Mode(), err)
	}
	// And one that is another user's.
	h, home = here(t)
	if err := h.Make(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	by := h.owners(home)
	by.teller++
	if err := place(home.Folder).check(by); err == nil || !strings.Contains(err.Error(), "is of user") {
		t.Errorf("one that is another user's: %v", err)
	}
}

// What is kept of it is a line that an operator reads, whatever a program
// writes and however much.
func TestTheLastAProgramSaidIsALine(t *testing.T) {
	h, home := here(t)
	for what, one := range map[string]struct{ script, said string }{
		"nothing":              {`exit 1`, ""},
		"the last of three":    {`printf 'first\nsecond\nthird\n\n' >&2`, "third"},
		"what moves a cursor":  {`printf 'one \033[31mred\033[0m\007 \377two\r\n' >&2`, "one [31mred[0m two"},
		"its output":           {`echo it; echo said >&2`, "said"},
		"very much":            {`head -c 3000000 /dev/zero | tr '\0' 'a' >&2; echo b >&2`, strings.Repeat("a", mostSaid-1) + "b"},
		"in another's letters": {`head -c 3001 /dev/zero | sed 's/\x00/é/g' >&2`, strings.Repeat("é", mostSaid/2)},
	} {
		p, err := h.start(home, os.Geteuid(), "", HomeLimits, func() {}, exec.Command("/bin/sh", "-c", one.script))
		if err != nil {
			t.Fatal(err)
		}
		<-p.Ended()
		if said := p.Said(); said != one.said {
			t.Errorf("%s: it said %q", what, said)
		}
		if len(p.said) > 2*mostSaid {
			t.Errorf("%s: %d bytes are kept", what, len(p.said))
		}
	}
}

// The longest is the rollback witness's, a byte longer than the teller's.
func TestAHomeThatCannotHaveItsSocketsIsNotMade(t *testing.T) {
	for bytes, made := range map[int]bool{control.MaxSocketPath: true, control.MaxSocketPath + 1: false} {
		h, home := here(t)
		root, err := os.MkdirTemp("", "")
		if err != nil {
			t.Fatal(err)
		}
		defer os.RemoveAll(root)
		folder := filepath.Join(root, "homes") + "/"
		home.Folder = folder + strings.Repeat("a", bytes-len(folder)-len("/run/witness.sock"))
		if err := h.Make(t.Context(), home); (err == nil) != made || err != nil && !strings.Contains(err.Error(), "longer") {
			t.Errorf("a path of %d bytes: %v", bytes, err)
		}
		if _, err := os.Lstat(home.Folder); os.IsNotExist(err) == made {
			t.Errorf("a path of %d bytes: its folder: %v", bytes, err)
		}
	}
}

// What a home answers of its health is what it is, and where it sends whoever
// asks is not gone to.
func TestAHomeIsOpenWhereItAnswersAsOne(t *testing.T) {
	path := filepath.Join(t.TempDir(), "http.sock")
	listener, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	// It answers what it is asked by, and `later` is 503 at first.
	var asked atomic.Int64
	server := http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != healthPath || r.Method != http.MethodGet {
			t.Errorf("it was asked for %s %s", r.Method, r.URL.Path)
			return // 200: where a redirect leads, all is well.
		}
		code, err := strconv.Atoi(r.Host)
		if err != nil {
			code = map[bool]int{true: 503, false: 200}[asked.Add(1) < 3]
		}
		w.Header().Set("Location", "/login")
		w.WriteHeader(code)
	})}
	go func() { _ = server.Serve(listener) }()
	defer server.Close()
	var all sync.WaitGroup
	for code, open := range map[string]bool{
		"200": true, "404": true, "later": true, "204": false, "301": false, "302": false, "307": false, "400": false,
		"401": false, "403": false, "405": false, "421": false, "426": false, "429": false, "500": false, "502": false, "503": false,
	} {
		all.Go(func() {
			within, done := context.WithTimeout(t.Context(), 100*time.Millisecond)
			defer done()
			if err := (&process{socket: path, host: code}).Answers(within); (err == nil) != open {
				t.Errorf("%s: %v", code, err)
			}
		})
	}
	all.Wait()
}

func TestAHomesSocketIsThisUsersAloneAndListensBeforeAnybodyServesIt(t *testing.T) {
	defer syscall.Umask(syscall.Umask(0))
	path := filepath.Join(t.TempDir(), "http.sock")
	// One that a killed home left is in nobody's way.
	left, err := listen(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := left.Close(); err != nil {
		t.Fatal(err)
	}
	socket, err := listen(path)
	if err != nil {
		t.Fatal(err)
	}
	about, err := os.Lstat(path)
	if err != nil || about.Mode() != fs.ModeSocket|0o600 {
		t.Errorf("it has mode %v, %v", about.Mode(), err)
	}
	// Whoever comes waits, and is there once somebody serves it.
	early, err := net.Dial("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	defer early.Close()
	if _, err := early.Write([]byte("early")); err != nil {
		t.Fatal(err)
	}
	served, err := net.FileListener(socket)
	if err != nil {
		t.Fatal(err)
	}
	conn, err := served.Accept()
	if err != nil {
		t.Fatal(err)
	}
	said := make([]byte, 5)
	if _, err := conn.Read(said); err != nil || string(said) != "early" {
		t.Errorf("it had said %q, %v", said, err)
	}
	conn.Close()
	// With nobody left who listens, nobody is let wait.
	if served.Close(); socket.Close() != nil {
		t.Error("it did not close")
	}
	if conn, err := net.Dial("unix", path); err == nil {
		conn.Close()
		t.Error("it is listened at still")
	}
	if _, err := listen(filepath.Dir(path)); err == nil {
		t.Error("it took the place of a folder with something in it")
	}
}

// claims is an object storage that has one claim of a home.
type claims struct {
	Group
	is    *replica.Claim
	fails error
}

func (c claims) Claim(context.Context, string) (*replica.Claim, string, error) {
	return c.is, "", c.fails
}

// elsewhere counts what is asked of other nodes.
type elsewhere int

func (e *elsewhere) Forget(context.Context, string) error { *e++; return nil }

// What a home keeps on other nodes is deleted by the node that has the home alone.
func TestWhatAHomeKeepsElsewhereIsItsOwnNodesToDelete(t *testing.T) {
	silent := errors.New("the storage does not answer")
	for what, one := range map[string]struct {
		group      Group
		replicated bool
		asked      elsewhere
		err        error
	}{
		"kept here alone":               {nil, false, 1, nil},
		"this node's":                   {claims{is: &replica.Claim{Owner: "here"}}, true, 1, nil},
		"removed from the storage":      {claims{}, true, 1, nil},
		"another's":                     {claims{is: &replica.Claim{Owner: "there"}}, true, 0, nil},
		"on its way to another":         {claims{is: &replica.Claim{Owner: "here", OfferedTo: "there"}}, true, 0, nil},
		"nobody knows whose":            {claims{fails: silent}, true, 0, silent},
		"in a storage that is not here": {nil, true, 0, errNoGroup},
	} {
		asked := new(elsewhere)
		h := &Host{Group: one.group, Node: "here", Elsewhere: asked}
		own, err := h.Recall(t.Context(), store.Home{ID: "one", Replicated: one.replicated})
		if !errors.Is(err, one.err) || *asked != one.asked || own != (one.asked == 1) {
			t.Errorf("%s: it was asked for %d times, and is this node's own: %v, %v", what, *asked, own, err)
		}
	}
}

// Neither of a home's users has a hand in who its teller takes for its Loci: while there
// is such a file, and while there is none.
func TestNoUserOfAHomeSaysWhoItsLociAre(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("only root runs something as another user")
	}
	h, home := here(t)
	h.OneUser = false
	if err := errors.Join(h.Make(t.Context(), home), os.Chmod(filepath.Dir(filepath.Dir(home.Folder)), 0o711)); err != nil {
		t.Fatal(err)
	}
	at := place(home.Folder)
	as := func(user int, script string) error {
		cmd := exec.Command("/bin/sh", "-c", script)
		cmd.Dir, cmd.Env = "/", []string{"PATH=/usr/bin:/bin", "AT=" + at.loci(), "RUN=" + at.run()}
		cmd.SysProcAttr = &syscall.SysProcAttr{Credential: &syscall.Credential{Uid: uint32(user), Gid: uint32(home.UIDCyfrd)}}
		return cmd.Run()
	}
	for _, there := range []bool{false, true} {
		if there {
			if err := errors.Join(os.WriteFile(at.loci(), []byte("{}"), 0o444), os.Chmod(at.loci(), 0o444)); err != nil {
				t.Fatal(err)
			}
		}
		for _, user := range []int{home.UIDCyfrd, home.UIDTeller} {
			if err := as(user, `: > "$RUN/x" && mv "$RUN/x" "$RUN/y" && rm "$RUN/y"`); err != nil {
				t.Fatalf("user %d does nothing at all: %v", user, err)
			}
			if err := as(user, `cat "$AT"`); (err == nil) != there {
				t.Errorf("user %d reads it: %v", user, err)
			}
			for _, script := range []string{`echo x > "$AT"`, `rm "$AT"`, `: > "$RUN/z"; mv -f "$RUN/z" "$AT"`, `ln -s /etc/passwd "$AT"`, `mkdir "$AT.0"`, `chmod 0666 "$AT"`} {
				if as(user, script) == nil {
					t.Errorf("user %d: %s", user, script)
				}
			}
		}
		if text, err := os.ReadFile(at.loci()); there != (err == nil) || there && string(text) != "{}" {
			t.Errorf("it is %q, %v", text, err)
		}
	}
	if err := h.Clear(t.Context(), home); err != nil {
		t.Error(err)
	}
	if _, err := os.Lstat(at.loci()); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("a node that starts leaves it: %v", err)
	}
}

// What an earlier node said of a home's Loci is gone before anything of the home starts.
func TestWhoAHomesLociWereIsGoneAsANodeStarts(t *testing.T) {
	h, home := here(t)
	if err := h.Clear(t.Context(), home); err != nil {
		t.Errorf("of a home that has no folder: %v", err)
	}
	if err := h.Make(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	at := place(home.Folder)
	for _, name := range []string{at.loci(), at.loci() + ".0011223344556677"} {
		if err := os.WriteFile(name, []byte("{}"), 0o444); err != nil {
			t.Fatal(err)
		}
	}
	if err := h.Clear(t.Context(), home); err != nil {
		t.Error(err)
	}
	left, err := os.ReadDir(home.Folder)
	if err != nil || len(left) != 3 {
		t.Errorf("there is %v, %v", left, err)
	}
}

// What a home has on the disk is counted in its own two folders: a link in them leads nowhere
// else, and one that cannot be read is no small home.
func TestTheSizeOfAHomeIsItsOwn(t *testing.T) {
	folder := t.TempDir()
	row := store.Home{ID: "aaaaaaaaaaaaaaaa", Folder: folder}
	elsewhere := t.TempDir()
	in := func(parts ...string) string {
		return filepath.Join(append([]string{place(folder).home()}, parts...)...)
	}
	fills := func(path string, bytes int) {
		t.Helper()
		if err := errors.Join(os.MkdirAll(filepath.Dir(path), 0o700), os.WriteFile(path, make([]byte, bytes), 0o600)); err != nil {
			t.Fatal(err)
		}
	}
	fills(in("home.db"), 1<<16)
	fills(filepath.Join(place(folder).teller(), "keyring"), 1<<12)
	fills(filepath.Join(elsewhere, "others"), 1<<24)
	host := &Host{}
	own, err := host.Usage(row)
	if err != nil || own < 1<<16+1<<12 || own > 1<<20 {
		t.Fatalf("it has %d bytes, %v", own, err)
	}
	if err := os.Symlink(elsewhere, in("link")); err != nil {
		t.Fatal(err)
	}
	if with, err := host.Usage(row); err != nil || with > own+1<<16 {
		t.Errorf("with a link to others it has %d bytes, and had %d: %v", with, own, err)
	}
	if os.Geteuid() != 0 { // Root reads everything.
		fills(in("closed", "file"), 1)
		if err := os.Chmod(in("closed"), 0); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = os.Chmod(in("closed"), 0o700) })
		if bytes, err := host.Usage(row); !errors.Is(err, fs.ErrPermission) || bytes != 0 {
			t.Errorf("one that cannot be read has %d bytes: %v", bytes, err)
		}
	}
	if bytes, err := host.Usage(store.Home{Folder: filepath.Join(folder, "gone")}); err != nil || bytes != 0 {
		t.Errorf("one that is gone has %d bytes: %v", bytes, err)
	}
}
