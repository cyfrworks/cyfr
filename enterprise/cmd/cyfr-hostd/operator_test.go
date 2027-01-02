// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfrworks/cyfr/enterprise/internal/hosttest"
	"github.com/cyfrworks/cyfr/enterprise/internal/operator"
)

// says is what a visitor of the home at the name is answered, and with what.
func (d *daemon) says(host string) (status int, text string) {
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
	defer got.Body.Close()
	body, _ := io.ReadAll(got.Body)
	return got.StatusCode, string(body)
}

// What a command does that nothing undoes is said beside what it prints, and
// what it prints is for a program still. A barred home is refused in one
// wording whatever is asked of it but its removal, and its visitors are told to
// come later.
func TestAnOperatorIsToldWhatCannotBeUndone(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	d := must(t, root)
	id, _ := creates(t, root, "home.example")
	out, said, exit := types(t, root, "node", "bar", "home.example")
	if exit != operator.Done || out != "" || strings.Count(said, "\n") != 1 {
		t.Errorf("it ended with %d, and printed %q: %s", exit, out, said)
	}
	for _, consequence := range []string{"`cyfr-hostd node unbar` alone", "signs every person of the home out", "credentials, paired chats, schedules, webhooks and feeds"} {
		if !strings.Contains(said, consequence) {
			t.Errorf("%q is not in what it says: %s", consequence, said)
		}
	}
	const barred = "cyfr-hostd: the home is barred: `cyfr-hostd node unbar` ends that\n"
	for _, args := range [][]string{{"home", "open", id}, {"home", "setup-link", "home.example"}} {
		if out, said, exit := types(t, root, args...); exit != operator.NotDone || out != "" || said != barred {
			t.Errorf("%q ended with %d, and printed %q: %s", args, exit, out, said)
		}
	}
	if status, text := d.says("home.example"); status != http.StatusServiceUnavailable || !strings.HasSuffix(text, "Try again later.\n") {
		t.Errorf("its visitors are answered %d, %q", status, text)
	}
	if out := does(t, root, "node", "unbar", "home.example"); !strings.HasPrefix(out, "CYFR_RESTORE_ID="+id+":") {
		t.Errorf("it printed %q", out)
	}
	// The restore has not run yet, and what is made before it runs it takes
	// away: the home is opened for it first, and the link is made then.
	out, said, exit = types(t, root, "home", "setup-link", id)
	if exit != operator.Done || !strings.HasPrefix(out, "CYFR_SETUP_LINK=https://home.example/setup#") || strings.Count(out, "\n") != 1 {
		t.Errorf("it ended with %d, and printed %q: %s", exit, out, said)
	}
	if said != "cyfr-hostd: whoever opens this link administers the home "+id+" (home.example): give it to them alone. The link before it is void\n" {
		t.Errorf("it said %s", said)
	}
	if log := d.ends(d.terminate); !strings.Contains(log, `"msg":"opened","home":"`+id+`"`) || strings.Contains(log, "setup#") {
		t.Errorf("it wrote down\n%s", log)
	}
}

// With no cyfr-hostd to open it, a home whose restore is declared has no
// link, and what to do about that is said in the place of its own refusal.
func TestALinkAfterARestoreTakesACyfrHostdThatServes(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	d := must(t, root)
	id, _ := creates(t, root, "home.example")
	does(t, root, "node", "bar", id)
	d.ends(d.terminate)
	does(t, root, "node", "unbar")
	if row := rows(t, root)["home.example"]; !row.Declared {
		t.Errorf("a home whose restore is declared is written down as %+v", row)
	}
	out, said, exit := types(t, root, "home", "setup-link", id)
	if exit != operator.NotDone || out != "" || !strings.Contains(said, "cyfr-hostd: a restore of the home is declared") || !strings.Contains(said, "start cyfr-hostd first") || strings.Contains(said, "ended with 78") || strings.Contains(said, "cyfrd admin") {
		t.Errorf("it ended with %d, and printed %q: %s", exit, out, said)
	}
	d = must(t, root)
	if out := does(t, root, "home", "setup-link", id); !strings.HasPrefix(out, "CYFR_SETUP_LINK=https://home.example/setup#") {
		t.Errorf("it printed %q", out)
	}
	d.ends(d.terminate)
	if row := rows(t, root)["home.example"]; row.Declared {
		t.Errorf("a home that has opened since is written down as %+v", row)
	}
}

// A home is named by its id or by its hostname, and told of by both. What no
// home has is said by which of the two it would be.
func TestAHomeIsNamedByItsHostnameOrItsID(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	d := must(t, root)
	id, _ := creates(t, root, "home.example")
	for _, named := range []string{"home.example", id} {
		if out := does(t, root, "home", "open", named); out != "opened "+id+" home.example\n" {
			t.Errorf("it printed %q", out)
		}
		if out := does(t, root, "home", "close", named); out != "closed "+id+" home.example\n" {
			t.Errorf("it printed %q", out)
		}
	}
	refuses(t, root, "cyfr-hostd: no home has this name\n", "home", "open", "other.example")
	refuses(t, root, "cyfr-hostd: no home has this id\n", "home", "close", "aaaaaaaaaaaaaaaa")
	refuses(t, root, "cyfr-hostd: other.example: no home has this name\n", "node", "bar", id, "other.example")
	if out, said, exit := types(t, root, "home", "open", "Home.Example"); exit != operator.Misused || out != "" || !strings.Contains(said, "neither a home's id") || !strings.HasSuffix(said, "usage: cyfr-hostd home open HOME [--root FOLDER]\n") {
		t.Errorf("it ended with %d, and printed %q: %s", exit, out, said)
	}
	// What a new home may be named by is told by the rule that another breaks.
	for address, rule := range map[string]string{
		"https://127.0.0.1": "no IP address", "https://[::1]": "no IP address", "https://localhost": "neither localhost nor under it",
		"https://home.localhost": "neither localhost nor under it", "https://home": "has a dot in it", "http://new.example": "begins with https://",
		"https://new.example:8443": "no port", "https://new.example/": "has a path after it",
	} {
		if out, said, exit := types(t, root, "home", "create", "--address", address); exit != operator.Misused || out != "" || !strings.Contains(said, rule) {
			t.Errorf("%s is made with %d, %q: %s", address, exit, out, said)
		}
	}
	if _, said, exit := types(t, root, "home", "create", "--address", "https://home.example"); exit != operator.NotDone || said != "cyfr-hostd: home.example: another home has this name\n" {
		t.Errorf("another at its name is made with %d: %s", exit, said)
	}
	if list := does(t, root, "home", "list"); strings.Count(list, "\n") != 2 {
		t.Errorf("it lists\n%s", list)
	}
	d.ends(d.terminate)
	if parts := does(t, root, "node", "parts"); !strings.HasPrefix(parts, "HOME              HOST          PART") || !strings.Contains(parts, id+"  home.example  home ") {
		t.Errorf("a snapshot is of\n%s", parts)
	}
	// By its hostname while nobody serves, too.
	if out := does(t, root, "home", "remove", "home.example", "--yes"); out != "removed "+id+" home.example\n" {
		t.Errorf("it printed %q", out)
	}
}

// terminal is a terminal for a command to be typed at: the end that a
// person has, and the one that the command reads.
func terminal(t *testing.T) (person, theirs *os.File) {
	t.Helper()
	person, err := os.OpenFile("/dev/ptmx", os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		t.Skipf("this machine gives no terminal: %v", err)
	}
	t.Cleanup(func() { person.Close() })
	if err := unix.IoctlSetPointerInt(int(person.Fd()), unix.TIOCSPTLCK, 0); err != nil {
		t.Fatal(err)
	}
	number, err := unix.IoctlGetInt(int(person.Fd()), unix.TIOCGPTN)
	if err != nil {
		t.Fatal(err)
	}
	if theirs, err = os.OpenFile(fmt.Sprintf("/dev/pts/%d", number), os.O_RDWR|syscall.O_NOCTTY, 0); err != nil {
		t.Skipf("this machine gives no terminal: %v", err)
	}
	t.Cleanup(func() { theirs.Close() })
	return person, theirs
}

// typesAt has the command typed at a terminal of its own, which it is the session of, and
// answers what it asks, which ends so, by typing that, or with a signal.
func typesAt(t *testing.T, root, asks string, answer any, args ...string) (out, said string, exit int) {
	t.Helper()
	person, theirs := terminal(t)
	cmd := hostd(t, append(slices.Clone(args), "--root", root)...)
	var stdout strings.Builder
	var stderr hosttest.Log
	cmd.Stdin, cmd.Stdout, cmd.Stderr = theirs, &stdout, &stderr
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Setctty: true}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	if !slices.Contains(args, "--yes") {
		eventually(t, "it asks for the hostname", func() bool { return strings.Contains(stderr.String(), asks) })
	}
	switch answer := answer.(type) {
	case string:
		if _, err := io.WriteString(person, answer); err != nil {
			t.Fatal(err)
		}
	case syscall.Signal:
		if err := cmd.Process.Signal(answer); err != nil {
			t.Fatal(err)
		}
	}
	ended := make(chan struct{})
	go func() {
		_ = cmd.Wait()
		close(ended)
	}()
	select {
	case <-ended:
	case <-time.After(10 * time.Second):
		_ = cmd.Process.Kill()
		<-ended
		t.Errorf("answered %q, %q did not end: %s", answer, args, stderr.String())
	}
	return stdout.String(), stderr.String(), cmd.ProcessState.ExitCode()
}

// At a terminal whoever removes a home is asked for its hostname, and it is
// removed for that alone.
func TestAHomeIsRemovedAtATerminalByItsHostname(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	d := must(t, root)
	id, _ := creates(t, root, "home.example")
	const asks = "Type the home's hostname to delete it: "
	const cut, interrupted = "cyfr-hostd: no hostname was typed to the end of its line, and nothing is removed\n", "cyfr-hostd: it was interrupted before a hostname was typed, and nothing is removed\n"
	for answer, refusal := range map[any]string{
		"\n":              "cyfr-hostd: no hostname was typed, and nothing is removed\n",
		"other.example\n": "cyfr-hostd: \"other.example\" is not the hostname of the home " + id + ", and nothing is removed\n",
		"yes\n":           "cyfr-hostd: \"yes\" is not the hostname of the home " + id + ", and nothing is removed\n",
		// Its own name, and the line is ended by nobody: Ctrl-D, twice.
		"home.example\x04\x04": cut, "\x04": cut,
		// Ctrl-C, as the terminal sends it to who is typed at, and what ends a program.
		"\x03": interrupted, "home.example\x03": interrupted, syscall.SIGINT: interrupted, syscall.SIGTERM: interrupted,
	} {
		out, said, exit := typesAt(t, root, asks, answer, "home", "remove", id)
		if exit != operator.NotDone || out != "" || !strings.Contains(said, "Type the home's hostname to delete it: ") || !strings.HasSuffix(said, refusal) {
			t.Errorf("answered %q it ended with %d, and printed %q: %s", answer, exit, out, said)
		}
		if is, status := d.ask("home.example"); status != http.StatusOK || is.Home != id {
			t.Errorf("answered %q, it answers %d, %+v", answer, status, is)
		}
	}
	if is, status := d.ask("home.example"); status != http.StatusOK || is.Home != id {
		t.Errorf("it answered %d, %+v", status, is)
	}
	out, said, exit := typesAt(t, root, asks, "home.example\n", "home", "remove", id)
	if exit != operator.Done || out != "removed "+id+" home.example\n" || !strings.Contains(said, "deletes the home and all it has") {
		t.Errorf("it ended with %d, and printed %q: %s", exit, out, said)
	}
	if _, status := d.ask("home.example"); status != http.StatusMisdirectedRequest {
		t.Errorf("one that is removed answers %d", status)
	}
	// With --yes nobody is asked, at a terminal or not.
	other, _ := creates(t, root, "other.example")
	if out, said, exit := typesAt(t, root, asks, "", "home", "remove", other, "--yes"); exit != operator.Done || out != "removed "+other+" other.example\n" || said != "" {
		t.Errorf("it ended with %d, and printed %q: %s", exit, out, said)
	}
	d.ends(d.terminate)
}

// standing is `node status --json`, read.
type standing struct {
	Serving   bool
	Homes     map[string]int
	Reported  int
	Directory struct {
		URL     string
		Answers *bool
		Since   *int64
		Why     string
	}
	Unknown int64 `json:"unknown_host_requests"`
}

func stands(t *testing.T, root string) (is standing) {
	t.Helper()
	if err := json.Unmarshal([]byte(does(t, root, "node", "status", "--json")), &is); err != nil {
		t.Fatal(err)
	}
	return is
}

// A node says how it stands: whether it serves, its homes by state, whether
// the account directory answers, and how much came for a name no home has,
// of which it keeps the number alone. That it stopped is written down.
func TestANodeSaysHowItStandsAndWhatCameForNoHome(t *testing.T) {
	t.Parallel()
	var asked atomic.Int64
	accounts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		asked.Add(1)
		if r.URL.Path != "/account/config.json" || r.Method != http.MethodGet || len(r.Cookies()) != 0 || r.URL.RawQuery != "" {
			t.Errorf("it was asked %s %s", r.Method, r.URL)
		}
	}))
	defer accounts.Close()
	root := daemons(t)
	d := must(t, root, "--directory", accounts.URL)
	first, _ := creates(t, root, "first.example")
	creates(t, root, "second.example")
	does(t, root, "home", "open", first)
	for _, name := range []string{"nobody.example", "mistyped.example", "nobody.example"} {
		if _, status := d.ask(name); status != http.StatusMisdirectedRequest {
			t.Errorf("%s answered %d", name, status)
		}
	}
	eventually(t, "the account directory is asked", func() bool { return stands(t, root).Directory.Answers != nil })
	is := stands(t, root)
	if !is.Serving || is.Homes["open"] != 1 || is.Homes["closed"] != 1 || len(is.Homes) != 8 || is.Reported != 0 || is.Unknown != 3 ||
		is.Directory.URL != accounts.URL || !*is.Directory.Answers || is.Directory.Why != "" || asked.Load() != 1 {
		t.Errorf("it stands as %+v, having asked %d times", is, asked.Load())
	}
	if table := does(t, root, "node", "status"); !strings.Contains(table, "CYFR-HOSTD             serving\n") || !strings.Contains(table, "HOMES                  2: 1 closed, 1 open\n") ||
		!strings.Contains(table, accounts.URL+" answers, since ") || !strings.Contains(table, "UNKNOWN-HOST REQUESTS  3\n") {
		t.Errorf("it stands as\n%s", table)
	}
	log := d.ends(func() error {
		if out := does(t, root, "node", "stop"); !strings.HasPrefix(out, "stopped: ") {
			t.Errorf("it printed %q", out)
		}
		return nil
	})
	for _, line := range []string{`"msg":"the account directory answers","directory":"` + accounts.URL + `"`, `"msg":"stopped","homes_closed":1,"unknown_host_requests":3`} {
		if !strings.Contains(log, line) {
			t.Errorf("%s is not in\n%s", line, log)
		}
	}
	for _, never := range []string{"nobody.example", "mistyped.example"} {
		if strings.Contains(log, never) {
			t.Errorf("%q is in\n%s", never, log)
		}
	}
	// With nobody serving, that is said, and nothing is there to stop.
	if is := stands(t, root); is.Serving || is.Homes["closed"] != 2 || is.Directory.Answers != nil || is.Directory.URL != accounts.URL || is.Unknown != 0 {
		t.Errorf("it stands as %+v", is)
	}
	if table := does(t, root, "node", "status"); !strings.Contains(table, "stopped: no cyfr-hostd serves these homes") || !strings.Contains(table, "not asked") {
		t.Errorf("it stands as\n%s", table)
	}
	if out, said, exit := types(t, root, "node", "stop"); exit != operator.Done || out != "nothing to stop: no cyfr-hostd serves these homes\n" || said != "" {
		t.Errorf("it ended with %d, and printed %q: %s", exit, out, said)
	}
}

// Where nothing was ever served there is nobody to stop and nothing to list, and that is no
// success: a hosting that is elsewhere would run on while its backup is put over it.
func TestACommandOfAnotherRootThanTheHostingsIsRefused(t *testing.T) {
	t.Parallel()
	here := daemons(t)
	// What somebody made by hand, or a start that failed, is no hosting either.
	emptied, zeroed := filepath.Join(here, "emptied"), filepath.Join(here, "zeroed")
	if err := errors.Join(os.MkdirAll(filepath.Join(emptied, "homes"), 0o700), os.WriteFile(filepath.Join(emptied, "homes", ".keep"), nil, 0o600), os.Mkdir(zeroed, 0o700), os.WriteFile(databaseOf(zeroed), nil, 0o600)); err != nil {
		t.Fatal(err)
	}
	for _, root := range []string{here, filepath.Join(here, "nowhere"), emptied, zeroed} {
		for _, typed := range [][]string{{"node", "stop"}, {"node", "parts", "--on-disk", "--null"}, {"node", "status"}} {
			out, said, exit := types(t, root, typed...)
			if exit != operator.NotDone || out != "" || !strings.Contains(said, "no cyfr-hostd has served homes at "+root+" yet: --root says where yours are") {
				t.Errorf("%q of %s ended with %d, and printed %q: %s", typed, root, exit, out, said)
			}
		}
	}
}

// A directory that does not answer is said by the node, to its log and to
// whoever asks how it stands: no home says so to its operator.
func TestANodeSaysThatTheAccountDirectoryDoesNotAnswer(t *testing.T) {
	t.Parallel()
	nobody, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	address := "http://" + nobody.Addr().String()
	nobody.Close()
	root := daemons(t)
	d := must(t, root, "--directory", address)
	eventually(t, "the account directory is asked", func() bool { return stands(t, root).Directory.Answers != nil })
	if is := stands(t, root); *is.Directory.Answers || is.Directory.Why != "no connection to it was made" || is.Directory.Since == nil {
		t.Errorf("it stands as %+v", is)
	}
	if table := does(t, root, "node", "status"); !strings.Contains(table, address+" does not answer, since ") {
		t.Errorf("it stands as\n%s", table)
	}
	if log := d.ends(d.terminate); !strings.Contains(log, `"level":"WARN","msg":"the account directory does not answer","directory":"`+address+`"`) {
		t.Errorf("it wrote down\n%s", log)
	}
}

// The directory is asked for its own configuration, with nothing of a home.
// It answers where anything comes back that is no fault of its own, and each
// change of that is written down once.
func TestTheAccountDirectoryAnswersOrDoesNot(t *testing.T) {
	var status atomic.Int64
	var asked []string
	accounts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		asked = append(asked, r.Method+" "+r.URL.String())
		for name := range r.Header {
			if !slices.Contains([]string{"User-Agent", "Accept-Encoding"}, name) {
				t.Errorf("it was sent %s", name)
			}
		}
		if status.Load() == http.StatusFound {
			w.Header().Set("Location", "/elsewhere")
		}
		w.WriteHeader(int(status.Load()))
	}))
	defer accounts.Close()
	var log hosttest.Log
	d := newDirectory(accounts.URL, slog.New(slog.NewJSONHandler(&log, nil)))
	if is := d.said(); is.Asked || is.URL != accounts.URL {
		t.Errorf("before it is asked: %+v", is)
	}
	var since time.Time
	for i, one := range []struct {
		status  int
		answers bool
	}{{200, true}, {404, true}, {302, true}, {503, false}, {500, false}, {200, true}} {
		status.Store(int64(one.status))
		d.ask(t.Context())
		is := d.said()
		if !is.Asked || is.Answers != one.answers || (is.Why == "") != one.answers || !one.answers && is.Why != fmt.Sprintf("it answered HTTP %d", one.status) {
			t.Errorf("answered %d: %+v", one.status, is)
		}
		// It is so since it began to be, and not since it was asked last.
		if changed := i == 0 || i == 3 || i == 5; changed == is.Since.Equal(since) {
			t.Errorf("answered %d, it is so since %s, and was since %s", one.status, is.Since, since)
		}
		since = is.Since
	}
	accounts.Close()
	d.ask(t.Context())
	// Why is said without what was asked: that is said beside it.
	if is := d.said(); is.Answers || is.Why != "no connection to it was made" {
		t.Errorf("of one that is gone: %+v", is)
	}
	if want := slices.Repeat([]string{"GET /account/config.json"}, 6); !slices.Equal(asked, want) {
		t.Errorf("it was asked %q", asked)
	}
	if text := log.String(); strings.Count(text, "the account directory answers") != 2 || strings.Count(text, "the account directory does not answer") != 2 {
		t.Errorf("it wrote down\n%s", text)
	}
	// A node that ends says nothing of the directory by that.
	over, end := context.WithCancel(t.Context())
	end()
	d.ask(over)
	if text := log.String(); strings.Count(text, "\n") != 4 {
		t.Errorf("it wrote down\n%s", text)
	}
}

// What is done to a home is written down by whoever does it: the cyfr-hostd
// that serves, or the command itself where none does, beside its answer. A
// command that changes nothing says nothing there.
func TestWhatIsDoneToAHomeIsWrittenDownWhoeverDoesIt(t *testing.T) {
	t.Parallel()
	root := daemons(t)
	d := must(t, root)
	id, _ := creates(t, root, "home.example")
	does(t, root, "node", "bar", id)
	log := d.ends(d.terminate)
	if !strings.Contains(log, `"msg":"command","do":"home create","homes":["`+id+`"],"exit":0`) {
		t.Errorf("it wrote down\n%s", log)
	}
	type record struct {
		Level, Msg, Do string
		Homes          []string
		Exit           int
	}
	written := func(args ...string) (out string, wrote record, rest string) {
		t.Helper()
		out, said, _ := types(t, root, args...)
		line, rest, _ := strings.Cut(said, "\n")
		if err := json.Unmarshal([]byte(line), &wrote); err != nil {
			t.Fatalf("%q said %s", args, said)
		}
		return out, wrote, rest
	}
	out, wrote, _ := written("node", "unbar")
	if !strings.HasPrefix(out, "CYFR_RESTORE_ID="+id+":") || !slices.Equal(wrote.Homes, []string{id}) || wrote.Do != "node unbar" || wrote.Msg != "command" || wrote.Exit != operator.Done {
		t.Errorf("it printed %q, and wrote down %+v", out, wrote)
	}
	out, wrote, _ = written("home", "create", "--address", "https://other.example")
	other, _, _ := strings.Cut(strings.TrimPrefix(out, "CYFR_HOME_ID="), "\n")
	if len(other) != 16 || !slices.Equal(wrote.Homes, []string{other}) || wrote.Do != "home create" || strings.Contains(fmt.Sprint(wrote), "setup#") {
		t.Errorf("it printed %q, and wrote down %+v", out, wrote)
	}
	// One that is refused is written down as that.
	if _, wrote, rest := written("home", "open", "other.example"); !slices.Equal(wrote.Homes, []string{other}) || wrote.Exit != operator.NotDone || !strings.Contains(rest, "no cyfr-hostd serves") {
		t.Errorf("it wrote down %+v, and said %s", wrote, rest)
	}
	if _, wrote, _ := written("home", "remove", "other.example", "--yes"); !slices.Equal(wrote.Homes, []string{other}) || wrote.Do != "home remove" || wrote.Exit != operator.Done {
		t.Errorf("it wrote down %+v", wrote)
	}
	for _, args := range [][]string{{"home", "list"}, {"home", "list", "--json"}, {"node", "status"}, {"node", "parts", "--json"}, {"node", "stop"}} {
		if _, said, exit := types(t, root, args...); exit != operator.Done || said != "" {
			t.Errorf("%q ended with %d: %s", args, exit, said)
		}
	}
}

// What there is to type is printed for who asks, of every command or of one,
// and is no failure.
func TestItSaysWhatThereIsToType(t *testing.T) {
	for _, args := range [][]string{{"help"}, {"--help"}, {"-h"}} {
		if out, err := hostd(t, args...).Output(); err != nil || string(out) != operator.Usage {
			t.Errorf("%q printed %q, %v", args, out, err)
		}
	}
	for _, args := range [][]string{{"help", "home", "remove"}, {"home", "remove", "--help"}, {"home", "remove", "abcdefghijklmnop", "-h"}} {
		out, err := hostd(t, args...).Output()
		if err != nil || !strings.HasPrefix(string(out), "usage: cyfr-hostd home remove HOME [--yes [--last-keyring]] [--root FOLDER]\n\nDeletes the home with all it has") {
			t.Errorf("%q printed %q, %v", args, out, err)
		}
	}
	for _, args := range [][]string{{"help", "node"}, {"node", "--help"}} {
		if out, err := hostd(t, args...).Output(); err != nil || !strings.HasPrefix(string(out), "usage: cyfr-hostd node <status|stop|bar|unbar|parts|identity|trust|untrust|rebind|list|drain|undrain|drained>") {
			t.Errorf("%q printed %q, %v", args, out, err)
		}
	}
}

// An answer that does not come whole is none: one that is cut off before its
// end, and one that says how it begins and then nothing in time.
func TestAnAnswerOfTheDirectoryThatIsNotWholeIsNone(t *testing.T) {
	stalls := make(chan struct{})
	defer close(stalls)
	var asked atomic.Int64
	for why, answers := range map[string]http.HandlerFunc{
		"its answer did not come whole": func(w http.ResponseWriter, _ *http.Request) {
			conn, _, err := http.NewResponseController(w).Hijack()
			if err != nil {
				t.Error(err)
				return
			}
			defer conn.Close()
			_, _ = io.WriteString(conn, "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n{\"directory\":")
		},
		"it did not answer in time": func(w http.ResponseWriter, r *http.Request) {
			// Its beginning and nothing more, or nothing at all.
			if r.Header.Get("User-Agent") != "" && asked.Add(1)%2 == 0 {
				w.Header().Set("Content-Length", "100")
				_, _ = io.WriteString(w, "{\"directory\":")
				_ = http.NewResponseController(w).Flush()
			}
			<-stalls
		},
	} {
		accounts := httptest.NewServer(answers)
		var log hosttest.Log
		d := newDirectory(accounts.URL, slog.New(slog.NewJSONHandler(&log, nil)))
		d.client.Timeout = 200 * time.Millisecond
		for range 2 {
			d.ask(t.Context())
			if is := d.said(); !is.Asked || is.Answers || is.Why != why {
				t.Errorf("it stands as %+v, and not as one of which %s", is, why)
			}
		}
		if text := log.String(); strings.Count(text, "the account directory does not answer") != 1 {
			t.Errorf("it wrote down\n%s", text)
		}
		accounts.CloseClientConnections()
	}
}

// sends is a directory that answers with these bytes, whatever is asked.
func sends(t *testing.T, bytes ...string) *httptest.Server {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		conn, _, err := http.NewResponseController(w).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer conn.Close()
		for _, part := range bytes {
			if _, err := io.WriteString(conn, part); err != nil {
				return // Whoever asked has read enough.
			}
		}
	}))
	t.Cleanup(server.Close)
	return server
}

// An answer is as large as one may be at the most, and all of what it says
// it is: one of more is none, and nor is one that ends at the most where it
// said it would go on.
func TestAnAnswerOfTheDirectoryIsNoLargerThanOneIs(t *testing.T) {
	most := strings.Repeat("a", mostAnswered)
	head := func(length int) string { return fmt.Sprintf("HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n", length) }
	for why, accounts := range map[string]*httptest.Server{
		"":                                 sends(t, head(mostAnswered), most),
		"its answer did not come whole":    sends(t, head(mostAnswered+12), most),
		"its answer is larger than one is": sends(t, head(mostAnswered+1), most, "a"),
	} {
		d := newDirectory(accounts.URL, slog.New(slog.DiscardHandler))
		d.ask(t.Context())
		if is := d.said(); !is.Asked || is.Answers != (why == "") || is.Why != why {
			t.Errorf("it stands as {Answers:%v Why:%q}, and not as one of which %q", is.Answers, is.Why, why)
		}
	}
	// One that says no length is held to the most all the same.
	endless := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		for range 2 {
			_, _ = io.WriteString(w, most)
			_ = http.NewResponseController(w).Flush()
		}
	}))
	defer endless.Close()
	d := newDirectory(endless.URL, slog.New(slog.DiscardHandler))
	d.ask(t.Context())
	if is := d.said(); is.Answers || is.Why != "its answer is larger than one is" {
		t.Errorf("of one with no end it stands as {Answers:%v Why:%q}", is.Answers, is.Why)
	}
}

// Why a directory does not answer is said in this program's own words: what
// the directory says of itself, and what is said of what it sent, is neither
// written down nor shown to whoever asks how the node stands.
func TestWhatTheDirectorySendsIsNeverSaidAgain(t *testing.T) {
	t.Parallel()
	const leaked = "leaked-by-the-directory"
	for why, accounts := range map[string]*httptest.Server{
		"it answered HTTP 503":      sends(t, "HTTP/1.1 503 "+leaked+"\r\nContent-Length: 0\r\nX-Why: "+leaked+"\r\n\r\n"),
		"what it sent is no answer": sends(t, "HTTP/1.1 302 Found\r\nLocation: http://"+leaked+".example/%zz?token="+leaked+"\r\nContent-Length: 0\r\n\r\n"),
	} {
		var log hosttest.Log
		d := newDirectory(accounts.URL, slog.New(slog.NewJSONHandler(&log, nil)))
		d.ask(t.Context())
		if is := d.said(); is.Answers || is.Why != why || strings.Contains(log.String(), leaked) || !strings.Contains(log.String(), `"why":"`+why+`"`) {
			t.Errorf("it stands as %+v, and wrote down\n%s", is, log.String())
		}
		// And so by the program itself, to its log and to its operator.
		root := daemons(t)
		served := must(t, root, "--directory", accounts.URL)
		eventually(t, "the account directory is asked", func() bool { return stands(t, root).Directory.Answers != nil })
		if is := stands(t, root); *is.Directory.Answers || is.Directory.Why != why {
			t.Errorf("it stands as %+v", is)
		}
		table := does(t, root, "node", "status")
		whole := does(t, root, "node", "status", "--json")
		if log := served.ends(served.terminate); strings.Contains(log+table+whole, leaked) || !strings.Contains(table, "does not answer, since ") || !strings.Contains(log, `"why":"`+why+`"`) {
			t.Errorf("it stands as\n%s%s\nand wrote down\n%s", table, whole, log)
		}
	}
}

func TestItSaysWhichCyfrHostdItIs(t *testing.T) {
	for _, word := range []string{"version", "--version"} {
		out, err := hostd(t, word).Output()
		if err != nil || !strings.HasPrefix(string(out), "cyfr-hostd ") || !strings.Contains(string(out), runtime.Version()+", "+runtime.GOOS+"/"+runtime.GOARCH) || strings.Count(string(out), "\n") != 1 {
			t.Errorf("%s: %q, %v", word, out, err)
		}
	}
	if said, err := hostd(t, "version", "now").CombinedOutput(); err == nil || string(said) != "cyfr-hostd: `version` is followed by nothing\nusage: cyfr-hostd version\n" {
		t.Errorf("%q, %v", said, err)
	}
	for _, args := range [][]string{{"version", "--help"}, {"help", "version"}, {"--version", "-h"}} {
		if out, err := hostd(t, args...).Output(); err != nil || !strings.HasPrefix(string(out), "usage: cyfr-hostd version\n\nPrints which cyfr-hostd this is") {
			t.Errorf("%q printed %q, %v", args, out, err)
		}
	}
	version = "0.6.0-alpha.26"
	defer func() { version = "" }()
	if is := which(); !strings.HasPrefix(is, "cyfr-hostd 0.6.0-alpha.26 (") {
		t.Errorf("of a release it says %q", is)
	}
}

// serve says what each of its options is for, spelled as it is typed, and a
// mistake in them is told in two lines.
func TestServeSaysWhatItIsStartedWith(t *testing.T) {
	text := explains()
	defined := 0
	takes(nil).VisitAll(func(one *flag.Flag) {
		defined++
		if !slices.Contains(asks, one.Name) || strings.Count(text, "\n  --"+one.Name+" ")+strings.Count(text, "\n  --"+one.Name+"\n") != 1 || len(one.Usage) < 20 {
			t.Errorf("--%s is not explained: %q", one.Name, one.Usage)
		}
	})
	if defined != len(asks) || strings.Contains(text, "\n  -r") || strings.Contains(text, " -directory") {
		t.Errorf("%d options are explained, of %d:\n%s", len(asks), defined, text)
	}
	for _, said := range []string{"usage: cyfr-hostd serve --directory URL", "--directory URL\n        needed: ", "(default /var/lib/cyfr-hostd)", "(default 10m0s)",
		"/usr/share/cyfr/prism", "/usr/share/cyfr/seed", "(default 127.0.0.1:4001, or :443 with --mode terminate)", "--quiet DURATION"} {
		if !strings.Contains(text, said) {
			t.Errorf("%q is not in\n%s", said, text)
		}
	}
	for _, args := range [][]string{{"serve", "--help"}, {"help", "serve"}, {"serve", "-h"}} {
		if out, err := hostd(t, args...).Output(); err != nil || string(out) != text {
			t.Errorf("%q printed %q, %v", args, out, err)
		}
	}
	for why, args := range map[string][]string{
		"--directory is needed": {"serve"}, "there is no option --home here": {"serve", "--home", "x"}, "--mode is followed by its value": {"serve", "--directory", "https://accounts.example", "--mode"},
		`--most-open is not "many"`: {"serve", "--directory", "https://accounts.example", "-most-open", "many"}, "nothing follows the options": {"serve", "--directory", "https://accounts.example", "home"},
	} {
		cmd := hostd(t, args...)
		var said strings.Builder
		cmd.Stderr = &said
		out, err := cmd.Output()
		if err == nil || cmd.ProcessState.ExitCode() != operator.Misused || len(out) != 0 || strings.Count(said.String(), "\n") != 2 ||
			!strings.HasPrefix(said.String(), "cyfr-hostd: "+why) || !strings.Contains(said.String(), "\nusage: cyfr-hostd serve --directory URL [OPTION ...]: `cyfr-hostd serve --help`") {
			t.Errorf("%q ended with %v, and printed %q: %s", args, err, out, said.String())
		}
	}
}
