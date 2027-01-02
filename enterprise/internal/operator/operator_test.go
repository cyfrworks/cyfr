// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package operator

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"syscall"
	"testing"
	"testing/iotest"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/place"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/standby"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
	"github.com/cyfrworks/cyfr/enterprise/internal/transfer"
)

const (
	one, two = "abcdefghijklmnop", "qrstuvwxyz234567"
	database = "/var/lib/cyfr-hostd/hostd.db"
	secret   = "https://home.example/setup#secret"
)

// node is a node of two homes, of which each command does what the tests'
// fixture has it do: the second refuses all that is asked of it.
type node struct {
	did chan string
	// waits has every close wait until whoever asked is gone.
	waits bool
	// is is how the node stands, where that is not as the fixture has it.
	is *Status
	// held are the other nodes that are held for a restore.
	held []string
	// elsewhere are the homes that are other nodes' by their claims, and unasked is whether
	// there is nobody to ask.
	elsewhere []homes.Another
	keyless   []string
	fetched   []string
	cutOff    []homes.Another
	unasked   bool
	// lasts is whether the keyring of what is removed here may be the last that opens it.
	lasts bool
	// at is the node that has the home which is removed here, or taken from it.
	at string
}

var errDamaged = errors.New("its files are damaged\nand it cannot be opened")

func (n *node) do(what, id string) error {
	if n.did != nil {
		n.did <- strings.TrimSpace(what + " " + id)
	}
	if strings.HasSuffix(id, two) {
		return errDamaged
	}
	return nil
}

func (n *node) Find(named string) (homes.Found, error) {
	switch {
	case named == one || named == "home.example":
		return homes.Found{ID: one, Host: "home.example"}, nil
	case named == two || named == "refuses.example":
		return homes.Found{ID: two, Host: "refuses.example"}, nil
	case homes.IsID(named):
		return homes.Found{}, homes.ErrNoID
	}
	return homes.Found{}, homes.ErrUnknown
}

// since is when the fixture's account directory began to answer.
var since = time.Date(2027, 1, 1, 0, 0, 0, 0, time.UTC)

func (n *node) Status() Status {
	if n.is != nil {
		return *n.is
	}
	return Status{
		Serving: true, States: map[store.State]int{store.Open: 1, store.Closed: 1}, Reported: 1, Unknown: 7,
		Directory: Directory{URL: "https://accounts.example", Asked: true, Answers: true, Since: since},
	}
}

func (n *node) Create(_ context.Context, host string) (string, error) {
	switch host {
	case "taken.example":
		return "", fmt.Errorf("taken.example: %w", homes.ErrNameTaken)
	case "damaged.example":
		return two, nil
	}
	return one, n.do("create "+host, "")
}

func (n *node) SetupLink(_ context.Context, id string) (string, error) {
	return secret, n.do("setup-link", id)
}
func (n *node) Open(_ context.Context, id string) error { return n.do("open", id) }
func (n *node) Close(ctx context.Context, id string) error {
	if n.waits {
		<-ctx.Done()
	}
	return n.do("close", id)
}
func (n *node) Replicate(_ context.Context, id string) error { return n.do("replicate", id) }
func (n *node) Remove(_ context.Context, id string, last bool) (string, error) {
	if n.lasts && !last {
		return "", homes.ErrLast
	}
	return n.at, n.do("remove", id)
}
func (n *node) Stop(context.Context) error { return n.do("stop", "") }

func (n *node) List() []homes.Listed {
	due := int64(1798761600000)
	return []homes.Listed{
		{ID: one, Host: "home.example", State: store.Open, NextWake: &due, Bytes: 5 << 30},
		{ID: two, Host: "refuses.example", State: store.Closed, Reported: true, Bytes: 4096},
	}
}

// Bar holds every home it is asked for but the second, each by itself.
func (n *node) Bar(_ context.Context, ids ...string) ([]string, error) {
	held := slices.DeleteFunc(slices.Clone(ids), func(id string) bool { return id == two })
	return held, n.do("bar", strings.Join(ids, " "))
}

func (n *node) Unbar(_ context.Context, ids ...string) (homes.Unbarred, error) {
	is := homes.Unbarred{Declared: []homes.Declared{{Home: one, Restore: "rst_one"}}, Elsewhere: n.elsewhere, Fetched: n.fetched, Keyless: n.keyless, CutOff: n.cutOff, Unasked: n.unasked}
	if len(ids) == 0 {
		is.Skipped = []string{two}
		return is, nil
	}
	return is, n.do("unbar", strings.Join(ids, " "))
}

// Trusts has the one that is held be trusted again.
func (n *node) Trusts() ([]string, error) { return n.held, nil }

func (n *node) Parts(context.Context) ([]homes.Part, error) {
	return []homes.Part{
		{ID: one, Host: "home.example", Home: "/srv/homes/one/home", Teller: "/srv/homes/one/teller", Kept: "/srv/volumes/one"},
		{ID: two, Host: "refuses.example", Home: "/srv/homes/two/home", Teller: "/srv/homes/two/teller", Bundle: "/srv/homes/two/import.bundle"},
	}, nil
}

// The fixture's own nodes and transfers.
const (
	otherNode   = "0123456789abcdef0123456789abcdef"
	unknownNode = "ffffffffffffffffffffffffffffffff"
	otherKey    = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"
	underWay    = "11111111111111111111111111111111"
	handedOver  = "22222222222222222222222222222222"
)

func (n *node) Identity() (Identity, error) { return Identity{otherNode, otherKey}, nil }

func (n *node) Nodes() ([]place.Listed, error) {
	key, err := identity.ReadPublic(otherKey)
	ago := 3456 * time.Millisecond
	return []place.Listed{
		{Node: store.Node{ID: otherNode, Public: key, State: store.NodeOffline}},
		{Node: store.Node{
			ID: unknownNode, Public: key, Dials: "10.0.0.2:7443", State: store.NodeReady, At: since.UnixMilli(), KVM: true, Capacity: 64 << 30, Available: 40 << 30, Reserved: 2 << 30,
			Processors: 16, Active: 5, Hibernated: 9, HibernatedBytes: 3 << 30, KeptDisks: 11, DiskFree: 1 << 40,
		}, Heard: &ago},
	}, err
}

func (n *node) Trust(id, _, at string) error {
	if id == unknownNode {
		return errors.New("the key is not that of the node")
	}
	return n.do(strings.TrimSpace("trust "+at), id)
}

func (n *node) Untrust(_ context.Context, id string) ([]string, error) {
	if id == unknownNode {
		return nil, store.ErrMoves
	}
	if id == handedOver {
		return []string{one, two}, n.do("untrust", id)
	}
	return nil, n.do("untrust", id)
}

func (n *node) Rebind(_ context.Context, home, node string) error {
	if node == unknownNode {
		return fmt.Errorf("the node %s: %w", node, store.ErrUntrusted)
	}
	return n.do("rebind to "+node, home)
}

func (n *node) Drain(_ context.Context, is bool) error {
	return n.do(map[bool]string{true: "drain", false: "undrain"}[is], "")
}

func (n *node) Drained(_ context.Context, id string) error {
	if id == unknownNode {
		return errors.New("the node " + id + ": 2 disks are kept")
	}
	return n.do("drained", id)
}

func (n *node) Transfer(_ context.Context, id, to string, without bool) (string, error) {
	switch {
	case to == unknownNode:
		return "", fmt.Errorf("the node %s: %w", to, store.ErrUntrusted)
	case !without:
		return "", homes.ErrPrograms
	}
	return underWay, n.do("transfer "+to, id)
}

func (n *node) Transfers() ([]transfer.Listed, error) {
	row := func(id, home, host string, state store.TransferState, why string) transfer.Listed {
		return transfer.Listed{Transfer: store.Transfer{ID: id, Home: home, Host: host, From: otherNode, To: unknownNode, State: state, Started: since.UnixMilli()}, Why: why}
	}
	return []transfer.Listed{
		row(underWay, one, "home.example", store.TransferPreparing, "the object storage does not answer"), row(handedOver, two, "refuses.example", store.TransferHandedOff, ""),
	}, nil
}

func (n *node) Abandon(_ context.Context, id string, meant bool) (string, error) {
	if id == handedOver {
		return "", replica.ErrHanded
	}
	if n.at != "" && !meant {
		return "", &transfer.Unmeant{Node: n.at}
	}
	return transfer.Stays, n.do("abandon", id)
}

func (n *node) Appoint(_ context.Context, id, node string) error {
	if node == unknownNode {
		return fmt.Errorf("the node %s: %w", node, store.ErrUntrusted)
	}
	return n.do("appoint "+node, id)
}

func (n *node) Clear(_ context.Context, id string) (string, error) { return "", n.do("clear", id) }
func (n *node) TakeOver(_ context.Context, id string) error        { return n.do("take over", id) }

func (n *node) Standbys() ([]standby.Listed, error) {
	first, second := store.Custody{Generation: 7, Revision: "first"}, store.Custody{Generation: 8, Revision: "second"}
	row := func(home, host, primary, node string, state store.StandbyState, holds, now store.Custody, stood time.Duration, why string) standby.Listed {
		return standby.Listed{Stand: store.Stand{ID: underWay, Home: home, Host: host, Primary: primary, Node: node, State: state, Holds: holds, Now: now, Started: since.UnixMilli()}, Stood: stood, Why: why}
	}
	return []standby.Listed{
		row(one, "home.example", otherNode, unknownNode, store.StandbyNamed, first, second, 0, ""),
		row(two, "refuses.example", unknownNode, otherNode, store.StandbyStanding, second, second, 12345*time.Millisecond, ""),
		row(two, "refuses.example", unknownNode, otherNode, store.StandbyCleared, store.Custody{}, store.Custody{}, 0, "no room"),
		// Its home has no row any more, and it is not over.
		row("cdefghijklmnopqr", "leaves.example", unknownNode, otherNode, store.StandbyLeaving, second, second, 0, "a folder is not to be deleted"),
	}, nil
}

// pinned is a case of testdata/commands.json: what is typed after
// `cyfr-hostd`, and what comes of it.
type pinned struct {
	Why    string   `json:"why"`
	Args   []string `json:"args"`
	Exit   int      `json:"exit"`
	Stdout string   `json:"stdout"`
	Stderr string   `json:"stderr"`
}

// types is what the program does with what is typed where no terminal asks
// anything, but for the homes.
func types(args []string, does func(Command) (Answer, error)) Answer {
	c, _, err := Read(args)
	if help := Help(""); errors.As(err, &help) {
		return Answer{Out: string(help)}
	}
	if errors.Is(err, ErrVersion) {
		return Answer{Out: "cyfr-hostd of the fixture's build\n"}
	}
	if err == nil {
		err = c.Confirmed(context.Background(), false, strings.NewReader(""), io.Discard)
	}
	if err != nil {
		return Misuse(err)
	}
	answer, err := does(c)
	if err != nil {
		return Refusal(err)
	}
	return answer
}

// itself is the command as a node does it that no other is asked.
func itself(t *testing.T, n *node, c Command) Answer {
	answer, _ := Run(t.Context(), n, database, c)
	return answer
}

func TestEveryCommandIsAsItIsPinned(t *testing.T) {
	text, err := os.ReadFile("testdata/commands.json")
	if err != nil {
		t.Fatal(err)
	}
	var file struct {
		Comment string   `json:"comment"`
		Cases   []pinned `json:"cases"`
	}
	from := json.NewDecoder(strings.NewReader(string(text)))
	from.DisallowUnknownFields()
	if err := from.Decode(&file); err != nil {
		t.Fatal(err)
	}
	// Each by the node itself, and each by its socket.
	path := filepath.Join(t.TempDir(), "hostd.sock")
	listener, err := Listen(path)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	service := &Service{Node: &node{}, Database: database, Log: slog.New(slog.DiscardHandler), Stopped: func() {}}
	go service.Serve(listener)
	ways := map[string]func(Command) (Answer, error){
		"itself": func(c Command) (Answer, error) { return itself(t, &node{}, c), nil },
		"asked": func(c Command) (Answer, error) {
			if c.Do == "node stop" { // Which waits for the end of a process.
				return itself(t, &node{}, c), nil
			}
			return Ask(t.Context(), path, c)
		},
	}
	done := map[string]bool{}
	for i, one := range file.Cases {
		for by, does := range ways {
			got := types(one.Args, func(c Command) (Answer, error) {
				done[c.Do] = true
				return does(c)
			})
			if os.Getenv("CYFR_PIN") != "" {
				file.Cases[i].Exit, file.Cases[i].Stdout, file.Cases[i].Stderr = got.Exit, got.Out, got.Err
			} else if got != (Answer{Out: one.Stdout, Err: one.Stderr, Exit: one.Exit}) {
				t.Errorf("%s, by %s: %q\nis answered %+v\nand not      %+v", one.Why, by, one.Args, got, one)
			}
		}
	}
	for command := range commands {
		if !done[command] {
			t.Errorf("nothing pins `%s`", command)
		}
		// And what is said of each, as it is asked for either way.
		words := strings.Fields(command)
		for _, args := range [][]string{append(slices.Clone(words), "--help"), append([]string{"help"}, words...), {"version", "--help"}, {"help", "version"}} {
			if !slices.ContainsFunc(file.Cases, func(one pinned) bool { return slices.Equal(one.Args, args) }) {
				t.Errorf("nothing pins %q", args)
			}
		}
	}
	if os.Getenv("CYFR_PIN") != "" {
		var out strings.Builder
		into := json.NewEncoder(&out)
		into.SetEscapeHTML(false)
		into.SetIndent("", "  ")
		if err := errors.Join(into.Encode(file), os.WriteFile("testdata/commands.json", []byte(out.String()), 0o644)); err != nil {
			t.Fatal(err)
		}
	}
}

func TestTheRootIsNamedOrTheUsualOne(t *testing.T) {
	for want, args := range map[string][]string{
		DefaultRoot:  {"home", "list"},
		"/srv/cyfr":  {"home", "list", "--root", "/srv/cyfr/", "--json"},
		"/srv/other": {"home", "open", "--root=/srv/other", one},
		"/srv/after": {"home", "open", one, "--root", "/srv/after"},
	} {
		if _, root, err := Read(args); err != nil || root != want {
			t.Errorf("%q: %s, %v", args, root, err)
		}
	}
}

// Whoever serves writes down the command, and never what it was answered.
func TestALinkIsToldToWhoAskedAlone(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.sock")
	listener, err := Listen(path)
	if err != nil {
		t.Fatal(err)
	}
	about, err := os.Stat(path)
	if err != nil || about.Mode() != os.ModeSocket|0o600 {
		t.Errorf("its socket has mode %v, %v", about.Mode(), err)
	}
	var log strings.Builder
	service := &Service{Node: &node{}, Log: slog.New(slog.NewJSONHandler(&log, nil))}
	served := make(chan struct{})
	go func() {
		service.Serve(listener)
		close(served)
	}()
	answer, err := Ask(t.Context(), path, Command{Do: "home setup-link", Homes: []string{one}})
	if err != nil || !strings.Contains(answer.Out, secret) {
		t.Errorf("%+v, %v", answer, err)
	}
	if text := log.String(); strings.Contains(text, "setup#") || !strings.Contains(text, `"do":"home setup-link"`) || !strings.Contains(text, one) {
		t.Errorf("it wrote down %s", text)
	}
	// What is no command is let go, and nothing is done.
	conn, err := net.Dial("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := io.WriteString(conn, "GET / HTTP/1.1\r\n\r\n"); err != nil {
		t.Error(err)
	}
	if said, _ := io.ReadAll(conn); len(said) != 0 {
		t.Errorf("it answered %q", said)
	}
	conn.Close()
	listener.Close()
	<-served
	if _, err := Ask(t.Context(), path, Command{Do: "home list"}); !errors.Is(err, ErrNobody) {
		t.Errorf("with nobody there: %v", err)
	}
	// One that was killed has left its socket.
	if listener, err = Listen(path); err != nil {
		t.Fatal(err)
	}
	listener.(*net.UnixListener).SetUnlinkOnClose(false)
	listener.Close()
	if _, err := Ask(t.Context(), path, Command{Do: "home list"}); !errors.Is(err, ErrNobody) {
		t.Errorf("with nobody there any more: %v", err)
	}
}

// What is sent is held to what may be typed, whoever has sent it: a command
// that is none is an answer, and not the end of every home.
func TestWhatIsNoCommandIsRefused(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.sock")
	listener, err := Listen(path)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	did := make(chan string, 100)
	go (&Service{Node: &node{did: did}, Log: slog.New(slog.DiscardHandler)}).Serve(listener)
	for _, c := range []Command{
		{}, {Do: "home"}, {Do: "home open"}, {Do: "home close", Homes: []string{one, two}}, {Do: "home remove", Homes: []string{"../.."}, Yes: true},
		{Do: "home setup-link", Homes: []string{""}}, {Do: "home create"}, {Do: "node stop", Homes: []string{one}},
		{Do: "node bar", Homes: []string{one, "x"}}, {Do: "node bar", Homes: []string{one, "Home.Example"}}, {Do: "home list", Host: "home.example"},
		{Do: "node stop", JSON: true}, {Do: "home open", Homes: []string{one}, JSON: true}, {Do: "home create", Host: "home.example", JSON: true},
		// A home is deleted by nobody who does not say that it is meant, and by its own name alone.
		{Do: "home remove", Homes: []string{one}}, {Do: "home remove", Homes: []string{one}, Confirm: "refuses.example"},
		{Do: "home open", Homes: []string{one}, Node: otherNode}, {Do: "home close", Homes: []string{one}, Without: true}, {Do: "home transfer", Homes: []string{one}, Transfer: underWay},
		{Do: "home transfer", Homes: []string{one}}, {Do: "node trust", Node: otherNode}, {Do: "node trust", Node: otherNode, Key: "../" + otherKey},
		{Do: "node trust", Node: otherNode, Key: otherKey, At: "10.0.0.2"}, {Do: "node trust", Node: otherNode, Key: otherKey, At: "10.0.0.2:0"}, {Do: "node trust", Node: otherNode, Key: otherKey, At: "https://10.0.0.2:7443"}, {Do: "node trust", Node: otherNode, Key: otherKey, At: ":7443"},
		{Do: "node drain", Node: otherNode}, {Do: "node undrain", Node: otherNode}, {Do: "node drained"}, {Do: "node drained", Node: "../.."}, {Do: "node drained", Node: otherNode, At: "10.0.0.2:7443"}, {Do: "node drained", Node: unknownNode}, {Do: "node undrain", Homes: []string{one}},
		{Do: "transfer abandon", Transfer: "../../claim"}, {Do: "transfer abandon", Transfer: unknownNode},
		{Do: "standby set", Homes: []string{one}}, {Do: "standby set", Homes: []string{one}, Node: otherNode, Without: true}, {Do: "standby clear"}, {Do: "standby takeover", Homes: []string{one}, Node: otherNode}, {Do: "standby list", Homes: []string{one}},
		{Do: "home open", Homes: []string{one}, Yes: true}, {Do: "home close", Homes: []string{one}, Confirm: "home.example"},
		{Do: "home create", Host: "home"}, {Do: "home open", Homes: []string{"aaaaaaaaaaaaaaaa"}}, {Do: "home open", Homes: []string{"nobody.example"}},
	} {
		if answer, err := Ask(t.Context(), path, c); err != nil || answer.Exit != NotDone || !strings.HasPrefix(answer.Err, "cyfr-hostd: ") || answer.Out != "" {
			t.Errorf("%+v is answered %+v, %v", c, answer, err)
		}
	}
	if len(did) != 0 {
		t.Errorf("it did %s", <-did)
	}
}

// The socket's mode has nobody else connect. Where it is let slip, whoever
// connects is told nothing.
func TestAnotherUserIsToldNothing(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("it takes root to be another user")
	}
	folder, err := os.MkdirTemp("", "hostd.")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(folder)
	path := filepath.Join(folder, "hostd.sock")
	listener, err := Listen(path)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	did := make(chan string, 1)
	go (&Service{Node: &node{did: did}, Log: slog.New(slog.DiscardHandler)}).Serve(listener)
	asks := func() string {
		cmd := exec.Command("/proc/self/exe", "-test.run", "^$")
		cmd.Env = []string{"ASKS=" + path}
		cmd.SysProcAttr = &syscall.SysProcAttr{Credential: &syscall.Credential{Uid: 50_001, Gid: 50_001}}
		said, _ := cmd.CombinedOutput()
		return string(said)
	}
	if err := os.Chmod(folder, 0o755); err != nil {
		t.Fatal(err)
	}
	if said := asks(); !strings.Contains(said, "permission denied") {
		t.Errorf("it is told %s", said)
	}
	if err := os.Chmod(path, 0o666); err != nil {
		t.Fatal(err)
	}
	if said := asks(); !strings.Contains(said, "ended before it answered") || len(did) != 0 {
		t.Errorf("it is told %s", said)
	}
}

// TestMain is another user's who asks, where that is what it is started for.
func TestMain(m *testing.M) {
	if path := os.Getenv("ASKS"); path != "" {
		answer, err := Ask(context.Background(), path, Command{Do: "home setup-link", Homes: []string{one}})
		fmt.Println(answer, err)
		os.Exit(0)
	}
	os.Exit(m.Run())
}

// Whoever asks and is gone waits for nothing, and nor does the node.
func TestWhoeverIsGoneIsNotWaitedFor(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.sock")
	listener, err := Listen(path)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	did := make(chan string, 1)
	go (&Service{Node: &node{did: did, waits: true}, Log: slog.New(slog.DiscardHandler)}).Serve(listener)
	within, done := context.WithTimeout(t.Context(), 50*time.Millisecond)
	defer done()
	if _, err := Ask(within, path, Command{Do: "home close", Homes: []string{one}}); !errors.Is(err, context.DeadlineExceeded) {
		t.Errorf("it answered %v", err)
	}
	select {
	case <-did:
	case <-time.After(5 * time.Second):
		t.Error("it is waited for still")
	}
}

// Whoever has the node stop is answered, and told by the end of the process
// that it is gone.
func TestWhoStopsTheNodeWaitsForItsEnd(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hostd.sock")
	listener, err := Listen(path)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	stopped := make(chan struct{})
	service := &Service{Node: &node{}, Log: slog.New(slog.DiscardHandler), Stopped: func() { close(stopped) }}
	go service.Serve(listener)
	answered := make(chan Answer)
	go func() {
		answer, err := Ask(t.Context(), path, Command{Do: "node stop"})
		if err != nil {
			t.Error(err)
		}
		answered <- answer
	}()
	<-stopped
	select {
	case <-answered:
		t.Error("it is told that the process has ended")
	case <-time.After(50 * time.Millisecond):
	}
	service.mu.Lock()
	service.until[0].Close() // As the end of the process does.
	service.mu.Unlock()
	if answer := <-answered; answer.Exit != Done {
		t.Errorf("%+v", answer)
	}
}

// A home is deleted by whoever says that it is meant: by --yes, or at a
// terminal by its hostname, which the node holds to the home's own.
func TestAHomeIsDeletedByWhoMeansItAlone(t *testing.T) {
	asks := func(args []string, terminal bool, typed string) (Command, string, error) {
		c, _, err := Read(args)
		if err != nil {
			t.Fatal(err)
		}
		var asked strings.Builder
		err = c.Confirmed(t.Context(), terminal, strings.NewReader(typed), &asked)
		return c, asked.String(), err
	}
	did := make(chan string, 8)
	removes := func(c Command) Answer { return itself(t, &node{did: did}, c) }

	// Where no terminal asks, it is no command without the word.
	c, asked, err := asks([]string{"home", "remove", one}, false, "home.example\n")
	if answer := Misuse(err); err == nil || asked != "" || answer.Exit != Misused || !strings.Contains(answer.Err, "--yes") || !strings.Contains(answer.Err, "usage: cyfr-hostd home remove HOME [--yes [--last-keyring]]") {
		t.Errorf("%+v, %q, %v", answer, asked, err)
	}
	if answer := removes(c); answer.Exit != NotDone || !strings.Contains(answer.Err, "--yes") || len(did) != 0 {
		t.Errorf("a node that is asked all the same answers %+v", answer)
	}
	// With it nobody is asked.
	c, _, err = asks([]string{"home", "remove", "--yes", "home.example"}, true, "")
	if answer := removes(c); err != nil || answer != (Answer{Out: "removed " + one + " home.example\n"}) || <-did != "remove "+one {
		t.Errorf("%+v, %v", answer, err)
	}
	// At a terminal the hostname is asked for, and is the home's own or nothing is removed.
	for typed, want := range map[string]Answer{
		"home.example\n":       {Out: "removed " + one + " home.example\n"},
		"  home.example  \r\n": {Out: "removed " + one + " home.example\n"},
		"refuses.example\n":    {Err: "cyfr-hostd: \"refuses.example\" is not the hostname of the home " + one + ", and nothing is removed\n", Exit: NotDone},
		one + "\n":             {Err: "cyfr-hostd: \"" + one + "\" is not the hostname of the home " + one + ", and nothing is removed\n", Exit: NotDone},
		"yes\n":                {Err: "cyfr-hostd: \"yes\" is not the hostname of the home " + one + ", and nothing is removed\n", Exit: NotDone},
	} {
		c, _, err := asks([]string{"home", "remove", one}, true, typed)
		if answer := removes(c); err != nil || answer != want || (want.Exit == Done) != (len(did) == 1) {
			t.Errorf("%q: %+v, %v", typed, answer, err)
		}
		for len(did) > 0 {
			<-did
		}
	}
	// What is typed counts once its line is ended: a line that is cut short
	// is no answer, though it is the home's own name as far as it goes.
	for typed, why := range map[string]string{
		"\n": "no hostname was typed, and nothing is removed", "  \n": "no hostname was typed, and nothing is removed",
		"":             "no hostname was typed to the end of its line, and nothing is removed",
		"home.example": "no hostname was typed to the end of its line, and nothing is removed",
	} {
		c, _, err := asks([]string{"home", "remove", one}, true, typed)
		if !errors.Is(err, ErrNotMeant) || err.Error() != why || c.Confirm != "" && typed == "home.example" {
			t.Errorf("%q: %v, with %q to send", typed, err, c.Confirm)
		}
	}
	c, _, _ = Read([]string{"home", "remove", one})
	if err := c.Confirmed(t.Context(), true, iotest.ErrReader(errors.New("the terminal is gone")), io.Discard); !errors.Is(err, ErrNotMeant) || c.Confirm != "" {
		t.Errorf("of a terminal that fails: %v", err)
	}
	// Whoever is interrupted as they are asked has typed nothing, and is not
	// waited for.
	over, end := context.WithCancel(t.Context())
	never, typing := io.Pipe()
	defer typing.Close()
	interrupted := make(chan error, 1)
	go func() { interrupted <- c.Confirmed(over, true, never, io.Discard) }()
	end()
	select {
	case err := <-interrupted:
		if !errors.Is(err, ErrNotMeant) || !strings.Contains(err.Error(), "interrupted") || c.Confirm != "" {
			t.Errorf("interrupted: %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Error("whoever was interrupted is waited for still")
	}
	// What is asked says what is at stake, and no other command asks.
	var asked2 strings.Builder
	c, _, _ = Read([]string{"home", "remove", "home.example"})
	if err := c.Confirmed(t.Context(), true, strings.NewReader("home.example\n"), &asked2); err != nil || !strings.Contains(asked2.String(), "deletes the home and all it has") || !strings.Contains(asked2.String(), "hostname") {
		t.Errorf("it asked %q, %v", asked2.String(), err)
	}
	for _, args := range [][]string{{"home", "close", one}, {"node", "bar", one}, {"node", "unbar", one}, {"home", "list"}} {
		if _, asked, err := asks(args, false, ""); err != nil || asked != "" {
			t.Errorf("%q asks %q, %v", args, asked, err)
		}
	}
}

// Each command is done with the home's id, whichever of its two names it was
// typed by, and what is written down of it is the id too: of a new home, and
// of each whose restore was declared, which nobody typed.
func TestWhatIsDoneIsWrittenDownByTheHomesIDs(t *testing.T) {
	did := make(chan string, 8)
	for typed, want := range map[string]string{
		"home open home.example": "open " + one, "home close home.example": "close " + one, "home setup-link home.example": "setup-link " + one,
		"home remove home.example --yes": "remove " + one, "node bar home.example " + one: "bar " + one + " " + one,
		"home transfer --without-programs home.example --to " + otherNode: "transfer " + otherNode + " " + one, "node unbar home.example": "unbar " + one,
		"standby set home.example --to " + otherNode: "appoint " + otherNode + " " + one, "standby clear home.example": "clear " + one, "standby takeover home.example": "take over " + one,
	} {
		c, _, err := Read(strings.Fields(typed))
		if err != nil {
			t.Fatal(err)
		}
		if answer, of := Run(t.Context(), &node{did: did}, database, c); answer.Exit != Done || <-did != want || !slices.Contains(of, one) || slices.Contains(of, "home.example") {
			t.Errorf("%s: %+v, of %v", typed, answer, of)
		}
	}
	path := filepath.Join(t.TempDir(), "hostd.sock")
	listener, err := Listen(path)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	var log written
	go (&Service{Node: &node{}, Database: database, Log: slog.New(slog.NewJSONHandler(&log, nil))}).Serve(listener)
	for _, c := range []Command{
		{Do: "home create", Host: "home.example"}, {Do: "home create", Host: "damaged.example"}, {Do: "node unbar"},
		{Do: "home open", Homes: []string{"refuses.example"}}, {Do: "home open", Homes: []string{"nobody.example"}}, {Do: "node status"},
	} {
		if _, err := Ask(t.Context(), path, c); err != nil {
			t.Fatal(err)
		}
	}
	for _, line := range []string{
		`"do":"home create","homes":["` + one + `"],"exit":0`, `"do":"home create","homes":["` + two + `"],"exit":1`,
		`"do":"node unbar","homes":["` + one + `"],"exit":0`, `"do":"home open","homes":["` + two + `"],"exit":1`,
		`"do":"home open","homes":null,"exit":1`, `"do":"node status","homes":null,"exit":0`,
	} {
		if !strings.Contains(log.String(), line) {
			t.Errorf("%s is not in\n%s", line, log.String())
		}
	}
	for _, never := range []string{"setup#", "refuses.example", "nobody.example", "rst_one"} {
		if strings.Contains(log.String(), never) {
			t.Errorf("%q is in\n%s", never, log.String())
		}
	}
	for command, changes := range map[string]bool{"home create": true, "home setup-link": true, "home open": true, "home close": true, "home remove": true,
		"home transfer": true, "node trust": true, "node untrust": true, "transfer abandon": true, "transfer list": false, "node identity": false, "node list": false,
		"standby set": true, "standby clear": true, "standby takeover": true, "standby list": false,
		"node bar": true, "node unbar": true, "home list": false, "node status": false, "node parts": false, "node stop": false} {
		if (Command{Do: command}).Changes() != changes {
			t.Errorf("`%s` changes something: %v", command, !changes)
		}
	}
}

// written is what a service wrote down, by more than one goroutine.
type written struct {
	mu   sync.Mutex
	text strings.Builder
}

func (l *written) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.text.Write(p)
}

func (l *written) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.text.String()
}

// A node says how it stands whether or not it serves, and of the account
// directory what it knows: that it answers, that it does not and why, or that
// nobody asked.
func TestANodeSaysHowItStands(t *testing.T) {
	stands := func(is Status, asJSON bool) string {
		return itself(t, &node{is: &is}, Command{Do: "node status", JSON: asJSON}).Out
	}
	stopped := Status{States: map[store.State]int{store.Closed: 2, store.Barred: 1}, Directory: Directory{URL: "https://accounts.example"}}
	if out := stands(stopped, false); out != "CYFR-HOSTD             stopped: no cyfr-hostd serves these homes\n"+
		"HOMES                  3: 2 closed, 1 barred\n"+
		"DIRECTORY              https://accounts.example not asked: a cyfr-hostd that serves the homes asks it\n"+
		"UNKNOWN-HOST REQUESTS  -\n" {
		t.Errorf("it printed\n%s", out)
	}
	var read struct {
		Serving   bool
		Homes     map[string]int
		Directory struct {
			URL     string
			Answers *bool
			Since   *int64
			Why     string
		}
		Unknown *int64 `json:"unknown_host_requests"`
	}
	if err := json.Unmarshal([]byte(stands(stopped, true)), &read); err != nil || read.Serving || read.Homes["closed"] != 2 || len(read.Homes) != 8 ||
		read.Directory.Answers != nil || read.Directory.Since != nil || read.Unknown == nil || *read.Unknown != 0 {
		t.Errorf("%+v, %v", read, err)
	}
	down := Status{Serving: true, States: map[store.State]int{}, Unknown: 3,
		Directory: Directory{URL: "https://accounts.example", Asked: true, Since: since, Why: "it answered HTTP 503"}}
	if out := stands(down, false); out != "CYFR-HOSTD             serving\n"+
		"HOMES                  0\n"+
		"DIRECTORY              https://accounts.example does not answer, since 2027-01-01T00:00:00Z: it answered HTTP 503\n"+
		"UNKNOWN-HOST REQUESTS  3\n" {
		t.Errorf("it printed\n%s", out)
	}
	if err := json.Unmarshal([]byte(stands(down, true)), &read); err != nil || !read.Serving || read.Directory.Answers == nil || *read.Directory.Answers ||
		*read.Directory.Since != since.UnixMilli() || read.Directory.Why == "" || *read.Unknown != 3 {
		t.Errorf("%+v, %v", read, err)
	}
	runs := down
	runs.Runs = &store.Node{State: store.NodeDraining, KVM: true, Capacity: 64 << 30, Available: 40 << 30, Reserved: 2 << 30, Active: 5, Hibernated: 9, KeptDisks: 11}
	if out := stands(runs, false); !strings.HasSuffix(out, "\nVIRTUAL MACHINES       draining: 5 run, 9 asleep, 11 disks kept, 38.0 GiB of 64.0 GiB left\n") {
		t.Errorf("it printed\n%s", out)
	}
	if out := stands(runs, true); !strings.Contains(out, `"active_vms": 5`) || !strings.Contains(out, `"state": "draining"`) {
		t.Errorf("it printed\n%s", out)
	}
	runs.Runs.KVM = false
	if out := stands(runs, false); !strings.HasSuffix(out, "11 disks kept, no KVM\n") {
		t.Errorf("it printed\n%s", out)
	}
	runs.Runs, runs.Unmeasured = nil, errors.New("the machine\ndoes not say")
	if out := stands(runs, false); !strings.HasSuffix(out, "\nVIRTUAL MACHINES       not to be measured: the machine does not say\n") {
		t.Errorf("it printed\n%s", out)
	}
	// Whoever has the node stop is told whether one was there to.
	if out := Idle(Command{Do: "node stop"}, "/srv/hostd.db", nil, nil, nil).Out; out != "nothing to stop: no cyfr-hostd serves these homes\n" {
		t.Errorf("it printed %q", out)
	}
	if out := itself(t, &node{is: &down}, Command{Do: "node stop"}).Out; !strings.HasPrefix(out, "stopped: ") {
		t.Errorf("it printed %q", out)
	}
}

// A home that nothing here opens is told of beside those that were declared, with what leads out. The
// command did what it is for.
func TestAHomeWithoutKeysIsToldOfBesideTheOthers(t *testing.T) {
	answer, _ := Run(t.Context(), &node{keyless: []string{two}}, database, Command{Do: "node unbar"})
	if answer.Exit != Done || !strings.HasSuffix(answer.Out, "CYFR_RESTORE_DECLARED=1\n") {
		t.Errorf("%+v", answer)
	}
	for _, what := range []string{"the home " + two + " stays barred", "nothing is here that opens it", "cyfr-hostd node unbar " + two, "a later backup", "cyfr-hostd home remove " + two} {
		if !strings.Contains(answer.Err, what) {
			t.Errorf("it says %q, and nothing of %q", answer.Err, what)
		}
	}
}

// A home whose keyring is here, and that no teller serves by, is told as that, and never as one that nothing
// here opens. Nor is anybody sent to `home remove` for it without being told what that deletes. One that opens
// by what object storage has of it is told as that, and is no restore.
func TestAHomeWhoseImportWasCutOffIsToldAsThat(t *testing.T) {
	answer, of := Run(t.Context(), &node{cutOff: []homes.Another{{Home: two, Why: (&homes.CutOff{Why: "it is lost"}).Error()}}, fetched: []string{two}}, database, Command{Do: "node unbar"})
	if answer.Exit != Done || !strings.HasSuffix(answer.Out, "CYFR_RESTORE_DECLARED=1\n") || strings.Contains(answer.Out, two) || !slices.Equal(of, []string{one, two}) {
		t.Errorf("%+v, of %q", answer, of)
	}
	for _, what := range []string{
		"the home " + two + " stays barred", "the keyring of the home is here, and may be the last", "it is lost", "cyfr-hostd node unbar " + two, "`cyfr-hostd home remove` would delete that keyring",
		"the home " + two + " opens here again", "No restore of it is declared", "`cyfr-hostd node bar " + two + "`",
	} {
		if !strings.Contains(answer.Err, what) {
			t.Errorf("it says %q, and nothing of %q", answer.Err, what)
		}
	}
	if strings.Contains(answer.Err, "nothing is here that opens it") || strings.Contains(answer.Err, "takes it away for good") {
		t.Errorf("it says %q", answer.Err)
	}
}

// Whoever removes a home whose keyring may be the last that opens it says so twice: first that the home is to
// go, as of any, and then, once they were told what goes with it, that this is meant too: at a terminal by its
// hostname each time, and where a program asks by a word for each.
func TestAKeyringThatMayBeTheLastIsDeletedByWhoMeansThatToo(t *testing.T) {
	did := make(chan string, 1)
	removes := func(c Command) Answer { return itself(t, &node{did: did, lasts: true}, c) }
	typed := func(first, second string) Answer {
		c, _, err := Read([]string{"home", "remove", "home.example"})
		if err == nil {
			err = c.Confirmed(t.Context(), true, strings.NewReader(first), io.Discard)
		}
		if err != nil {
			t.Fatal(err)
		}
		answer := removes(c)
		if answer.Exit != NotDone || answer.Asks != homes.ErrLast.Error() || !strings.Contains(answer.Err, "--last-keyring") || len(did) != 0 {
			t.Errorf("%+v", answer)
		}
		if err := c.Meant(t.Context(), answer, strings.NewReader(second), io.Discard); err != nil {
			return Refusal(err)
		}
		return removes(c)
	}
	if is := typed("home.example\n", "home.example\n"); is.Exit != Done || <-did != "remove "+one {
		t.Errorf("%+v", is)
	}
	for second, want := range map[string]string{"\n": "nothing is done", "refuses.example\n": "nothing is removed", "": "nothing is done"} {
		if is := typed("home.example\n", second); is.Exit != NotDone || !strings.Contains(is.Err, want) || len(did) != 0 {
			t.Errorf("%q: %+v", second, is)
		}
	}
	for _, args := range [][]string{{"--yes"}, {"--yes", "--last-keyring"}} {
		c, _, err := Read(append([]string{"home", "remove", one}, args...))
		if is, last := removes(c), len(args) == 2; err != nil || (is.Exit == Done) != last || len(did) == 1 != last {
			t.Errorf("%q: %+v, %v", args, is, err)
		}
	}
	<-did
	if _, _, err := Read([]string{"transfer", "abandon", underWay, "--last-keyring"}); err == nil {
		t.Error("another command has the word too")
	}
}

// What a restore waits for yet is said by the command that is typed last before that ends: first
// whom this node is to trust again, and then that it is to be started again. The trust is given
// by the command that is of no home by name alone.
func TestARestoreEndsWithWhomTheNodeTrusts(t *testing.T) {
	is := Status{Serving: true, Held: store.Found{Nodes: 1}}
	n := &node{is: &is, held: []string{otherNode}}
	for _, c := range []Command{{Do: "node unbar", Homes: []string{one}}, {Do: "home remove", Homes: []string{one}, Yes: true}} {
		if answer, _ := Run(t.Context(), n, database, c); answer.Exit != Done || !strings.Contains(answer.Err, "no other node is trusted yet") || strings.Contains(answer.Err, "trusted again, as") {
			t.Errorf("%s: %+v", c.Do, answer)
		}
	}
	if answer, _ := Run(t.Context(), n, database, Command{Do: "node unbar"}); answer.Exit != Done || !strings.Contains(answer.Err, "trusted again, as when the backup was made: "+otherNode+".") || !strings.HasSuffix(answer.Out, "CYFR_RESTORE_DECLARED=1\n") {
		t.Errorf("%+v", answer)
	}
	if answer, _ := Run(t.Context(), n, database, Command{Do: "node status"}); !strings.Contains(answer.Out, "HELD FOR A RESTORE     0 homes and the trust in 1 other node: ") {
		t.Errorf("it printed\n%s", answer.Out)
	}
	is.Held.Homes = 1
	if answer, _ := Run(t.Context(), n, database, Command{Do: "home remove", Homes: []string{one}, Yes: true}); answer.Err != "" {
		t.Errorf("while homes are held: %+v", answer)
	}
	is.Held, is.Again = store.Found{}, true
	if answer, _ := Run(t.Context(), n, database, Command{Do: "home remove", Homes: []string{one}, Yes: true}); !strings.Contains(answer.Err, "before it is started again") {
		t.Errorf("once it is over: %+v", answer)
	}
}

// Where a home is on another node, what is here of it is all that goes, and that is said, with which
// node has it.
func TestAHomeThatIsOnAnotherNodeIsRemovedHereAlone(t *testing.T) {
	c := Command{Do: "home remove", Homes: []string{one}, Confirm: "home.example"}
	if answer, _ := Run(t.Context(), &node{at: otherNode}, database, c); answer.Exit != Done || answer.Out != "removed "+one+" home.example\n" || !strings.Contains(answer.Err, "is on the node "+otherNode+" by its claim: only what was here of it is deleted") {
		t.Errorf("%+v", answer)
	}
	if answer, _ := Run(t.Context(), new(node), database, c); answer.Exit != Done || answer.Err != "" {
		t.Errorf("of one that is this node's alone: %+v", answer)
	}
}

// A home is taken from a node that says nothing by whoever says that it is meant: by --yes, or at a
// terminal by its hostname, once the node that is asked has said what that comes to.
func TestAHomeIsTakenFromANodeByWhoMeansItAlone(t *testing.T) {
	did := make(chan string, 1)
	takes := func(c Command) Answer { return itself(t, &node{did: did, at: otherNode}, c) }
	c, _, err := Read([]string{"transfer", "abandon", underWay})
	if err != nil {
		t.Fatal(err)
	}
	if err := c.Confirmed(t.Context(), true, strings.NewReader(""), io.Discard); err != nil {
		t.Errorf("it is asked for before it comes to that: %v", err)
	}
	answer := takes(c)
	if answer.Exit != NotDone || answer.Out != "" || !strings.Contains(answer.Err, "from the node "+otherNode) || !strings.Contains(answer.Err, "Nothing is done: --yes says") || !strings.Contains(answer.Err, answer.Asks) || answer.Asks == "" || len(did) != 0 {
		t.Errorf("%+v", answer)
	}
	for typed, want := range map[string]string{"home.example\n": "", "refuses.example\n": "is not the hostname of the home " + one + ", and nothing is done", "\n": "no hostname was typed, and nothing is done", "home.example": "to the end of its line, and nothing is done"} {
		c, _, _ := Read([]string{"transfer", "abandon", underWay})
		var asked strings.Builder
		is := Answer{}
		if err := c.Meant(t.Context(), answer, strings.NewReader(typed), &asked); err != nil {
			is = Refusal(err)
		} else {
			is = takes(c)
		}
		if !strings.Contains(asked.String(), answer.Asks) || !strings.Contains(asked.String(), "Type the home's hostname") {
			t.Errorf("it asked %q", asked.String())
		}
		if (want == "") != (is.Exit == Done && len(did) == 1) || !strings.Contains(is.Err, want) {
			t.Errorf("%q: %+v", typed, is)
		}
		for len(did) > 0 {
			<-did
		}
	}
	c, _, err = Read([]string{"transfer", "abandon", underWay, "--yes"})
	if is := takes(c); err != nil || is.Exit != Done || <-did != "abandon "+underWay {
		t.Errorf("%+v, %v", is, err)
	}
}

// Whoever clears a standby may clear the last copy: the home's own node says that it has the home, and
// is lost, or put back, before the copy at the other one is deleted. That is said before anything is done, and not after it.
func TestAClearSaysBeforeItIsDoneWhatItMayCost(t *testing.T) {
	var said strings.Builder
	c, _, err := Read([]string{"standby", "clear", "home.example"})
	if err != nil {
		t.Fatal(err)
	}
	if err := c.Confirmed(t.Context(), false, strings.NewReader(""), &said); err != nil {
		t.Fatal(err)
	}
	for _, what := range []string{"home.example", "deletes its copy by this", "keys too", "If that node is lost or put back before the copy is deleted, nothing opens the home any more"} {
		if !strings.Contains(said.String(), what) {
			t.Errorf("it says %q, and nothing of %q", said.String(), what)
		}
	}
}

// Each path is there whole for whatever reads it, and nothing else is.
func TestThePathsOfASnapshotAreThereWhole(t *testing.T) {
	c, _, err := Read([]string{"node", "parts", "--null"})
	if err != nil {
		t.Fatal(err)
	}
	answer, _ := Run(t.Context(), &node{}, "/srv/hosting folder/hostd.db", c)
	want := "/srv/hosting folder/hostd.db\x00/srv/homes/one/home\x00/srv/homes/one/teller\x00/srv/volumes/one\x00/srv/homes/two/home\x00/srv/homes/two/teller\x00/srv/homes/two/import.bundle\x00"
	if answer != (Answer{Out: want}) {
		t.Errorf("it printed %+v", answer)
	}
	for _, args := range [][]string{{"node", "parts", "--null", "--json"}, {"home", "list", "--null"}} {
		if c, _, err := Read(args); err == nil && ran(t, c).Exit != NotDone {
			t.Errorf("%q is a command", args)
		}
	}
}

func ran(t *testing.T, c Command) Answer {
	t.Helper()
	answer, _ := Run(t.Context(), &node{}, database, c)
	return answer
}

// What was typed wrong is answered with why and with how that one command is
// typed, and with nothing else: the whole of the help is for who asks for it.
func TestAMistakeIsToldInTwoLines(t *testing.T) {
	for _, args := range [][]string{
		nil, {"home"}, {"nodes"}, {"home", "rename"}, {"home", "open"}, {"home", "open", "a b"}, {"home", "create", "--address", "home.example"},
		{"home", "list", "-all"}, {"node", "parts", "--json=maybe"}, {"home", "list", "--root"}, {"help", "home", "rename"}, {"node", "bar", "--yes"},
		{"home", "transfer", one}, {"home", "transfer", "--to", otherNode}, {"home", "transfer", one, "--to", "node-2"}, {"home", "transfer", one, "--to", otherNode, "--yes"}, {"home", "open", one, "--without-programs"},
		{"node", "trust", otherNode}, {"node", "trust", otherNode, otherKey, otherKey}, {"node", "trust", otherKey, otherNode}, {"node", "trust", otherNode, strings.ToUpper(otherKey)}, {"node", "untrust"},
		{"transfer"}, {"transfer", "abandon"}, {"transfer", "abandon", one}, {"transfer", "list", one},
		{"standby"}, {"standby", "set", one}, {"standby", "set", one, "--to", otherNode, "--without-programs"}, {"standby", "clear"}, {"standby", "takeover", one, "--yes"}, {"standby", "list", one},
	} {
		_, _, err := Read(args)
		answer := Misuse(err)
		if err == nil || answer.Exit != Misused || answer.Out != "" || strings.Count(answer.Err, "\n") != 2 || !strings.HasPrefix(answer.Err, "cyfr-hostd: ") {
			t.Errorf("%q: %+v", args, answer)
		}
		// Every flag is spelled as the help spells it.
		if strings.Contains(answer.Err, " -a") || strings.Contains(answer.Err, " -j") || strings.Contains(answer.Err, " -r") || strings.Contains(answer.Err, "flag") {
			t.Errorf("%q: %s", args, answer.Err)
		}
	}
	// Every command is listed once, and each is told of in full.
	for _, one := range all {
		if strings.Count(Usage, "  "+one.typed+" ") != 1 || !strings.Contains(string(one.help()), one.more) || one.does == "" || len(one.more) < 60 {
			t.Errorf("`%s` is told as %q", one.name, one.help())
		}
	}
	for _, said := range []string{"--root FOLDER", DefaultRoot, "serve --directory URL", "version", "help [COMMAND]"} {
		if !strings.Contains(Usage, said) {
			t.Errorf("%q is not in\n%s", said, Usage)
		}
	}
	if strings.Contains(Usage, "\n  -") || strings.Contains(Usage, " -root") {
		t.Errorf("a flag has one dash in\n%s", Usage)
	}
}

// A home whose size cannot be had is printed with the others: for a person by the reason in its
// place, and for a program as none, which is not a home of nothing.
func TestAHomeThatCannotBeMeasuredIsListed(t *testing.T) {
	all := []homes.Listed{
		{ID: one, Host: "damaged.example", State: store.Closed, Unmeasured: errors.New("read home.db:\ninput/output error")},
		{ID: two, Host: "home.example", State: store.Closed},
	}
	if out := list(all, false).Out; !strings.Contains(out, "closed  not to be measured: read home.db: input/output error  -\n") || !strings.Contains(out, "home.example     closed  0 B ") {
		t.Errorf("it printed\n%s", out)
	}
	var read []struct {
		ID    string
		Bytes *int64 `json:"disk_bytes"`
		Why   string `json:"disk_why"`
	}
	if err := json.Unmarshal([]byte(list(all, true).Out), &read); err != nil || len(read) != 2 || read[0].Bytes != nil || read[0].Why != "read home.db: input/output error" ||
		read[1].Bytes == nil || *read[1].Bytes != 0 || read[1].Why != "" {
		t.Errorf("%+v, %v", read, err)
	}
}

// Whose a home is an operator is asked with all that they need to find it out and to answer.
func TestAnOperatorIsAskedWhoseAHomeIs(t *testing.T) {
	const one, two, three = "abcdefghijklmnop", "bcdefghijklmnopq", "cdefghijklmnopqr"
	at := func(id string) string { return "/l/" + id }
	_, _, err := Settled(Command{Ours: []string{three}}, []string{two, three, one, two}, at, store.Owners{Open: map[string]string{one: "it is removed, and something of it is still here"}}, nil)
	const asks = `cyfr-hostd: nothing is listed, and nothing is to be deleted or put back yet. There are files of programs, here or in the backup, whose homes may be another node's by now:
  abcdefghijklmnop  /l/abcdefghijklmnop: it is removed, and something of it is still here
  bcdefghijklmnopq  /l/bcdefghijklmnopq: hostd.db does not say whose it is
Look for each id in ` + "`cyfr-hostd home list`" + ` on each of your other nodes, and type this command again with the answer:
  --theirs ID  where another node lists the home, and not as standby, moving or removed: nothing in the folder changes
  --ours ID    for every other home: the folder is deleted, and the backup has what comes back
A comma stands between two ids. If you have no other node, all of them are yours: --ours abcdefghijklmnop,bcdefghijklmnopq
`
	if err == nil {
		t.Fatal("nobody is asked")
	}
	if is := Refusal(err); is.Err != asks || is.Out != "" || is.Exit != NotDone {
		t.Errorf("it is asked by\n%s", is.Err)
	}
}

// What is another node's is so by the record and by the answer, whether or not anything of it is
// there, and an answer against the record is none.
func TestWhoseAHomeIsIsSoWithNothingOfItThere(t *testing.T) {
	const own, others, said = "abcdefghijklmnop", "bcdefghijklmnopq", "cdefghijklmnopqr"
	at := func(id string) string { return "/l/" + id }
	says := store.Owners{Ours: []string{own}, Theirs: []string{others}}
	ours, stays, err := Settled(Command{Theirs: []string{said}}, nil, at, says, nil)
	if err != nil || !slices.Equal(ours, []string{own}) || !slices.Equal(stays, []string{at(others), at(said)}) {
		t.Errorf("this node's are %q, and it stays at %q, %v", ours, stays, err)
	}
	for _, c := range []Command{{Ours: []string{others}}, {Theirs: []string{own}}} {
		if ours, stays, err := Settled(c, nil, at, says, nil); err == nil || ours != nil || stays != nil {
			t.Errorf("%+v is heeded: %q, %q", c, ours, stays)
		}
	}
}
