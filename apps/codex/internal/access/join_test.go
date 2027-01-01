// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"
)

const testKey = "tskey-auth-kTESTKEY1CNTRL-0123456789abcdefSECRET"

const stateVolume = "home_tailscale_state"

// join runs a join with key and answers its receipt, failing the test on
// anything but a joined machine.
func (h *testHome) join(n int, key string, newNode bool) Receipt {
	h.t.Helper()
	r := JoinRequest{ID: id(n), NewNode: newNode}
	if key != "" {
		r.AuthKey = strings.NewReader(key + "\n")
	}
	rc, err := h.e.Join(bg, r)
	if err != nil || rc.State != "completed" || rc.Payload["join_id"] == "" {
		h.t.Fatalf("join answered %+v, %v", rc, err)
	}
	return rc
}

// toTailnet joins and switches the running home to tailnet.
func (h *testHome) toTailnet(n int, key string, newNode bool) Receipt {
	h.t.Helper()
	rc := h.join(n, key, newNode)
	r := h.request(id(n+1), Target{Browser: BrowserTailnet}, rc.Payload["join_id"])
	if sw, err := h.e.Switch(bg, r); err != nil || sw.Outcome != "ok" {
		h.t.Fatalf("switch to tailnet answered %+v, %v", sw, err)
	}
	return rc
}

// A join with an auth key: its container runs the tailscale service's
// image on its own network with the state volume, labelled with its join
// id and deadline, its own deadline in its command; the key reaches it on
// standard input alone; the machine's name and id are frozen and the
// container is removed.
func TestJoinWithAKeyEnrolsTheMachine(t *testing.T) {
	h := newHome(t)
	rc := h.join(1, testKey, false)
	if rc.Payload["name"] != "cyfr.tail1234.ts.net" || rc.Payload["node_id"] != "n0001CNTRL" {
		t.Errorf("the receipt names %v", rc.Payload)
	}
	rec, _ := h.e.readJoin()
	if rec == nil || rec.State != "joined" || rec.Name != "cyfr.tail1234.ts.net" || rec.NodeID != "n0001CNTRL" || rec.JoinID != rc.Payload["join_id"] {
		t.Errorf("join.json is %+v", rec)
	}
	calls := h.fake.calls()
	run := slices.IndexFunc(calls, func(c fakeCall) bool { return c.Args[0] == "run" })
	if run < 0 {
		t.Fatal("no join container ran")
	}
	args := strings.Join(calls[run].Args, " ")
	for _, want := range []string{
		"-d -i --rm --name home-tailnet-join-" + rec.JoinID[:12] + " --security-opt seccomp=" + filepath.Join(h.dir, "container.seccomp.json") + " ", "--label com.cyfr.access.project=home", "--label com.cyfr.access.join-id=" + rec.JoinID,
		"--label com.cyfr.access.join-deadline=2026-10-19T12:", "--network home_tailnet-join", "-v home_tailscale_state:/var/lib/tailscale",
		"-e TS_USERSPACE=true -e TS_STATE_DIR=/var/lib/tailscale -e TS_AUTH_ONCE=true -e TS_ACCEPT_DNS=false -e TS_SOCKET=/var/run/tailscale/tailscaled.sock -e TS_HOSTNAME=cyfr",
		"tailscale/tailscale:v1.106.4@sha256:f35eb2bb8142b452a8f3bd04b163406200c3a28cb11437b539efdec9bad23a9c timeout -s TERM 600 sh -c IFS= read -r TS_AUTHKEY && export TS_AUTHKEY && exec containerboot",
	} {
		if !strings.Contains(args, want) {
			t.Errorf("the join container's run lacks %q:\n%s", want, args)
		}
	}
	if strings.Contains(args, "TS_SERVE_CONFIG") {
		t.Error("the join container is given a Serve configuration")
	}
	if net := slices.IndexFunc(calls, func(c fakeCall) bool { return c.Args[0] == "network" && c.Args[1] == "create" }); net < 0 || net > run {
		t.Error("the join's network was not created before its container")
	}
	attach := slices.IndexFunc(calls, func(c fakeCall) bool { return c.Args[0] == "attach" })
	if attach < 0 || calls[attach].Stdin != testKey+"\n" {
		t.Errorf("the key did not reach the container's standard input: %v", calls[attach])
	}
	if slices.ContainsFunc(h.fake.runningServices(), func(s string) bool { return s == "join" }) {
		t.Error("the join container still runs")
	}
	assertNoKey(t, h, testKey)
}

// homeState is what a refused join must leave as it was: every file under
// .cyfr/ with its bytes, the engine's lock file by its presence alone (on
// Windows the engine's own lock makes its bytes unreadable while it is
// held), the fake daemon's containers, volumes (each node's identity among
// them) and networks, and the number of docker calls made.
func homeState(t *testing.T, h *testHome) string {
	t.Helper()
	files := map[string]string{}
	root := filepath.Join(h.dir, stateDir)
	err := filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		if p == filepath.Join(root, lockFile) {
			files[p] = "<present>"
			return nil
		}
		data, err := os.ReadFile(p)
		files[p] = string(data)
		return err
	})
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		t.Fatal(err)
	}
	h.fake.mu.Lock()
	daemon, err := json.Marshal(map[string]any{"containers": h.fake.st.Containers, "volumes": h.fake.st.Volumes, "networks": h.fake.st.Networks, "calls": len(h.fake.st.Calls)})
	h.fake.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	state, err := json.Marshal(map[string]any{"files": files, "daemon": string(daemon)})
	if err != nil {
		t.Fatal(err)
	}
	return string(state)
}

// refusedForTheProfile fails unless the join was refused before it was
// accepted, naming the profile and what lays it down, and changed nothing.
func refusedForTheProfile(t *testing.T, h *testHome, before string, rc Receipt, err error) {
	t.Helper()
	profile := filepath.Join(h.dir, "container.seccomp.json")
	if err == nil || !strings.Contains(err.Error(), profile) || !strings.Contains(err.Error(), "Nothing was changed") ||
		!strings.Contains(err.Error(), "'cyfr update' puts it beside docker-compose.yml, and so does 'cyfr up --force', which then starts CYFR") || rc.Code != "" {
		t.Errorf("the join answered %+v, %v", rc, err)
	}
	if after := homeState(t, h); after != before {
		t.Errorf("the refused join changed the home:\nbefore %s\nafter  %s", before, after)
	}
}

// A home without the container profile refuses a join before it accepts
// it, with or without an auth key: no journal, no join record, no docker
// call, no network or volume made, and the reason names the file and what
// lays it down, never an outcome to resume.
func TestAJoinWithoutTheContainerProfileChangesNothing(t *testing.T) {
	for name, key := range map[string]string{"with an auth key": testKey, "with an approval link": ""} {
		t.Run(name, func(t *testing.T) {
			h := newHome(t)
			if err := os.Remove(filepath.Join(h.dir, "container.seccomp.json")); err != nil {
				t.Fatal(err)
			}
			before := homeState(t, h)
			r := JoinRequest{ID: id(1)}
			if key != "" {
				r.AuthKey = strings.NewReader(key + "\n")
			}
			rc, err := h.e.Join(bg, r)
			refusedForTheProfile(t, h, before, rc, err)
			// Nothing was accepted, so a resume finds nothing to finish.
			if rcs, err := h.e.Resume(bg); err != nil || len(rcs) != 0 {
				t.Errorf("a resume after the refusal answered %+v, %v", rcs, err)
			}
		})
	}
}

// A new node asked of an enrolled home whose container profile is gone
// keeps the node: its identity, its state volume and its join record stay.
func TestANewNodeWithoutTheContainerProfileKeepsTheEnrolledNode(t *testing.T) {
	h := newHome(t)
	h.join(1, testKey, false)
	if err := os.Remove(filepath.Join(h.dir, "container.seccomp.json")); err != nil {
		t.Fatal(err)
	}
	before := homeState(t, h)
	rc, err := h.e.Join(bg, JoinRequest{ID: id(2), NewNode: true, AuthKey: strings.NewReader(testKey + "\n")})
	refusedForTheProfile(t, h, before, rc, err)
	if rec, _ := h.e.readJoin(); rec == nil || rec.State != "joined" || rec.NodeID != "n0001CNTRL" {
		t.Errorf("join.json is %+v after the refusal", rec)
	}
}

// A profile docker could not read is refused as a missing one: a directory
// in its place, and a file this account cannot read.
func TestAJoinRefusesAProfileItCannotRead(t *testing.T) {
	for name, place := range map[string]func(path string) error{
		"a directory": func(path string) error {
			if err := os.Remove(path); err != nil {
				return err
			}
			return os.Mkdir(path, 0o755)
		},
		"a file of mode 0000": func(path string) error { return os.Chmod(path, 0) },
	} {
		t.Run(name, func(t *testing.T) {
			if name == "a file of mode 0000" && (runtime.GOOS == "windows" || os.Geteuid() == 0) {
				t.Skip("root reads every file, and Windows has no such mode")
			}
			h := newHome(t)
			path := filepath.Join(h.dir, "container.seccomp.json")
			if err := place(path); err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { os.Chmod(path, 0o644) })
			before := homeState(t, h)
			rc, err := h.e.Join(bg, JoinRequest{ID: id(1), AuthKey: strings.NewReader(testKey + "\n")})
			refusedForTheProfile(t, h, before, rc, err)
		})
	}
}

// assertNoKey checks the raw key is nowhere but on a call's standard
// input: no argument, no environment, no file under .cyfr/, no receipt.
func assertNoKey(t *testing.T, h *testHome, key string) {
	t.Helper()
	for _, c := range h.fake.calls() {
		if strings.Contains(strings.Join(c.Args, " "), key) || strings.Contains(strings.Join(c.Env, " "), key) {
			t.Errorf("a docker call carries the key in its arguments or environment: %s", c)
		}
	}
	h.fake.mu.Lock()
	for _, ct := range h.fake.st.Containers {
		for k, v := range ct.Env {
			if strings.Contains(v, key) {
				t.Errorf("container %s holds the key in %s", ct.Name, k)
			}
		}
	}
	h.fake.mu.Unlock()
	filepath.WalkDir(filepath.Join(h.dir, stateDir), func(path string, d fs.DirEntry, err error) error {
		if err == nil && !d.IsDir() {
			if data, _ := os.ReadFile(path); strings.Contains(string(data), key) || strings.Contains(string(data), "SECRET") {
				t.Errorf("%s holds the key", path)
			}
		}
		return nil
	})
	if strings.Contains(h.env(), key) {
		t.Error(".env holds the key")
	}
}

// A join with no key waits for its approval, showing the link once, and
// joins when the machine is approved.
func TestJoinWaitsForItsApproval(t *testing.T) {
	h := newHome(t)
	sleeps := 0
	h.clock.onSleep = func(time.Time) {
		if sleeps++; sleeps == 5 {
			h.fake.approve(stateVolume, "cyfr")
		}
	}
	var links []string
	rc, err := h.e.Join(bg, JoinRequest{ID: id(1), OnAuthURL: func(u string) { links = append(links, u) }})
	if err != nil || rc.Payload["name"] != "cyfr.tail1234.ts.net" {
		t.Fatalf("join answered %+v, %v", rc, err)
	}
	if len(links) != 1 || !strings.HasPrefix(links[0], "https://login.tailscale.com/a/") {
		t.Errorf("the link was shown as %v", links)
	}
}

// The join hands the image its container runs to OnImage before the
// attempt is accepted: nothing is recorded yet, and the join's deadline
// begins once OnImage returns, so a slow pull of the image keeps none of
// the approval's time.
func TestAJoinHandsOverItsImageBeforeItIsAccepted(t *testing.T) {
	h := newHome(t)
	want, err := h.e.serveImage(bg)
	if err != nil {
		t.Fatal(err)
	}
	var images []string
	var pulled time.Time
	sleeps := 0
	h.clock.onSleep = func(time.Time) {
		if sleeps++; sleeps == 5 {
			h.fake.approve(stateVolume, "cyfr")
		}
	}
	rc, err := h.e.Join(bg, JoinRequest{ID: id(1), OnImage: func(image string) {
		images = append(images, image)
		if rec, err := h.e.readJoin(); rec != nil || err != nil {
			t.Errorf("the join was recorded before its image was handed over: %+v, %v", rec, err)
		}
		h.clock.advance(4 * time.Minute)
		pulled = h.clock.Now()
	}})
	if err != nil || rc.Payload["name"] != "cyfr.tail1234.ts.net" {
		t.Fatalf("join answered %+v, %v", rc, err)
	}
	rec, err := h.e.readJoin()
	if err != nil || !slices.Equal(images, []string{want}) || rec.Deadline.Before(pulled.Add(JoinDeadline).Truncate(time.Second)) {
		t.Errorf("OnImage was given %q, want %q once, and the deadline is %v, want from %v on (%v)", images, want, rec.Deadline, pulled.Add(JoinDeadline), err)
	}
}

// A person who takes minutes to sign in to Tailscale and approve the
// machine still joins it: the join container waits for the approval
// until the join's own deadline, past containerboot's default boot
// deadline of 60 seconds.
func TestAJoinWaitsMinutesForItsApproval(t *testing.T) {
	h := newHome(t)
	start := h.clock.Now()
	approved := false
	h.clock.onSleep = func(now time.Time) {
		if !approved && now.Sub(start) >= JoinDeadline-time.Minute {
			approved = true
			h.fake.approve(stateVolume, "cyfr")
		}
	}
	rc, err := h.e.Join(bg, JoinRequest{ID: id(1)})
	if err != nil || rc.Payload["name"] != "cyfr.tail1234.ts.net" {
		t.Fatalf("a join approved %v after it began answered %+v, %v", JoinDeadline-time.Minute, rc, err)
	}
}

// HTTPS certificates off: the machine is enrolled and the receipt says
// so, naming its join; a switch to it starts nothing it cannot serve,
// since the start checks HTTPS before Serve opens, and rolls back. Once
// HTTPS is on, `cyfr access browser tailnet` again uses the machine as it is,
// with no second join.
func TestJoinWithHTTPSOffIsEnrolled(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	h.fake.st.NoHTTPS = true
	rc, err := h.e.Join(bg, JoinRequest{ID: id(1), AuthKey: strings.NewReader(testKey)})
	if refusalCode(err) != "tailnet_https_off" || rc.State != "completed" || rc.Outcome != "ok" || rc.Payload["name"] != "cyfr.tail1234.ts.net" || rc.Payload["join_id"] == "" {
		t.Fatalf("join answered %+v, %v", rc, err)
	}
	if !strings.Contains(err.(*Refusal).Message(), "This machine joined your tailnet as `cyfr.tail1234.ts.net`") || rc.Refusal().Message() != err.(*Refusal).Message() {
		t.Errorf("the sentence reads %q", err.(*Refusal).Message())
	}
	p := h.preview(Target{Browser: BrowserTailnet}, rc.Payload["join_id"])
	sw, err := h.e.Switch(bg, SwitchRequest{ID: id(2), Target: Target{Browser: BrowserTailnet}, JoinID: rc.Payload["join_id"], OldDigest: p.OldDigest, NewDigest: p.NewDigest})
	if refusalCode(err) != "access_rolled_back" || !strings.Contains(sw.Payload["reason"], "HTTPS certificates turned off") {
		t.Fatalf("the switch to an HTTPS-off machine answered %+v, %v", sw, err)
	}
	if got, _ := os.ReadFile(h.e.servePath()); string(got) != serveClosed {
		t.Errorf("Serve's configuration is %s", got)
	}
	h.assertConverged(baseStack...)

	// Turn on HTTPS on the DNS page, then run `cyfr access browser tailnet` again.
	h.fake.st.Volumes[stateVolume].HTTPS = true
	runs := len(slices.DeleteFunc(h.fake.calls(), func(c fakeCall) bool { return c.Args[0] != "run" || !slices.Contains(c.Args, "-d") }))
	again := h.request(id(3), Target{Browser: BrowserTailnet}, "")
	if sw, err := h.e.Switch(bg, again); err != nil || sw.Outcome != "ok" {
		t.Fatalf("cyfr access browser tailnet again answered %+v, %v", sw, err)
	}
	if h.head().NodeID != "n0001CNTRL" || len(slices.DeleteFunc(h.fake.calls(), func(c fakeCall) bool { return c.Args[0] != "run" || !slices.Contains(c.Args, "-d") })) != runs {
		t.Errorf("the machine was not used as it is: %+v", h.head())
	}
	if got, _ := os.ReadFile(h.e.servePath()); string(got) != serveOpen(4001) {
		t.Errorf("Serve's configuration is %s", got)
	}
}

// A joined machine is switched to: the start writes Serve's empty
// configuration before every start, reads the machine twice in agreement,
// compares its name and id with the head, and only then opens Serve.
func TestJoinThenSwitchOpensServeAfterValidation(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	h.toTailnet(1, testKey, false)
	if got, _ := os.ReadFile(h.e.servePath()); string(got) != serveOpen(4001) {
		t.Errorf("Serve's configuration is %s", got)
	}
	h.assertConverged(tailnetStack...)
	calls := h.fake.calls()
	opened := slices.IndexFunc(calls, func(c fakeCall) bool { return c.Serve == serveOpen(4001) })
	if opened < 0 {
		opened = len(calls)
	}
	reads := 0
	for _, c := range calls[:opened] {
		if slices.Contains(c.Args, "up") && c.Serve != serveClosed {
			t.Errorf("compose up while Serve held %q", c.Serve)
		}
		if c.Args[0] == "compose" && slices.Contains(c.Args, "status") {
			reads++
		}
	}
	if reads < 2 {
		t.Errorf("Serve opened after %d status reads", reads)
	}
	assertNoKey(t, h, testKey)
}

// tailnet_active: a home served on its tailnet refuses a join, and its
// sentence's procedure works: `cyfr access browser none`, then `cyfr access
// tailnet --new-node` gives the home a new machine.
func TestJoinRefusedWhileTailnetIsActive(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	first := h.toTailnet(1, testKey, false)
	if _, err := h.e.Preview(bg, Target{Browser: BrowserTailnet}, ""); refusalCode(err) != "tailnet_active" {
		t.Errorf("preview of a join answered %v", err)
	}
	rc, err := h.e.Join(bg, JoinRequest{ID: id(5), AuthKey: strings.NewReader(testKey)})
	if refusalCode(err) != "tailnet_active" || rc.State != "rejected" || rc.Payload["name"] != "cyfr.tail1234.ts.net" {
		t.Fatalf("join answered %+v, %v", rc, err)
	}
	mark := len(h.fake.calls())
	if sw, err := h.e.Switch(bg, h.request(id(6), Target{Browser: BrowserNone}, "")); err != nil || sw.Outcome != "ok" {
		t.Fatalf("cyfr access browser none answered %+v, %v", sw, err)
	}
	if stop := slices.IndexFunc(h.fake.calls()[mark:], func(c fakeCall) bool { return c.Args[0] == "stop" }); stop < 0 || h.fake.calls()[mark+stop].Serve != serveClosed {
		t.Error("leaving tailnet did not close Serve before the stop")
	}
	second := h.toTailnet(7, testKey, true)
	if second.Payload["node_id"] == first.Payload["node_id"] {
		t.Error("--new-node kept the machine's identity")
	}
	calls := h.fake.calls()
	rm := slices.IndexFunc(calls, func(c fakeCall) bool { return c.Args[0] == "volume" && c.Args[1] == "rm" })
	if rm < 0 || slices.IndexFunc(calls[rm:], func(c fakeCall) bool { return c.Args[0] == "run" }) < 0 {
		t.Error("--new-node did not remove the state before its join container ran")
	}
	if stop := slices.IndexFunc(calls[:max(rm, 0)], func(c fakeCall) bool {
		return c.Args[0] == "rm" && slices.Contains(c.Args, "home-tailscale-1")
	}); stop < 0 {
		t.Error("the tailscale service was not removed before its state")
	}
	h.assertConverged(tailnetStack...)
}

// A change of the link alone on a home served on its tailnet is no
// tailnet_active refusal: it keeps the machine, writes CYFR_LINK, and
// starts the link service beside the tailnet's, which turning it off
// stops again.
func TestTheLinkTurnsOnAndOffOnAServedTailnet(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	h.toTailnet(1, testKey, false)
	served := h.head()
	if served.Link() {
		t.Fatal("the home's link is on before the change")
	}
	for i, c := range []struct {
		link    string
		running []string
	}{
		{LinkOn, append(slices.Clone(tailnetStack), "link")},
		{LinkOff, tailnetStack},
	} {
		sw, err := h.e.Switch(bg, h.request(id(10+i), LinkTarget(c.link), ""))
		if err != nil || sw.Outcome != "ok" {
			t.Fatalf("the link %s answered %+v, %v", c.link, sw, err)
		}
		want := served
		want.Profiles = Profiles(BrowserTailnet, c.link == LinkOn)
		if got := h.head(); !reflect.DeepEqual(got, want) {
			t.Errorf("the link %s left the head\n %+v\nwant %+v", c.link, got, want)
		}
		if on := strings.Contains(h.env(), "\nCYFR_LINK=on\n"); on != (c.link == LinkOn) {
			t.Errorf("the link %s left .env with CYFR_LINK=on %v", c.link, on)
		}
		h.assertConverged(c.running...)
	}
}

// What was decided of the link stays in .env through every change of the browser
// address, off as well as on, and turning it off writes that down; of a link that
// nobody has decided, nothing is written.
func TestASwitchKeepsWhatWasDecidedOfTheLink(t *testing.T) {
	h := newHome(t)
	said := func() string {
		t.Helper()
		values, err := ReadEnvValues(filepath.Join(h.dir, ".env"))
		if err != nil {
			t.Fatal(err)
		}
		return values["CYFR_LINK"]
	}
	for i, c := range []struct {
		target Target
		want   string
	}{
		{Target{Browser: BrowserDomain, Domain: "first.example.com"}, ""},
		{Target{Browser: BrowserNone, Link: LinkOn}, LinkOn},
		{LinkTarget(LinkOff), LinkOff},
		{Target{Browser: BrowserDomain, Domain: "second.example.com"}, LinkOff},
		{Target{Browser: BrowserNone}, LinkOff},
		{LinkTarget(LinkOn), LinkOn},
	} {
		if sw, err := h.e.Switch(bg, h.request(id(i+1), c.target, "")); err != nil || sw.Outcome != "ok" {
			t.Fatalf("the change to %+v answered %+v, %v", c.target, sw, err)
		}
		if got := said(); got != c.want {
			t.Errorf("after the change to %+v .env says %q of the link, want %q", c.target, got, c.want)
		}
	}
}

// A change of the link alone keeps the browser address that .env holds, whatever
// Tailscale says of this machine by then: that it is called something else, or that
// no join of it is recorded, as after a restore. A CYFR that runs takes the change,
// and is no more served by its tailnet than before.
func TestTheLinkAloneKeepsTheTailnetAddress(t *testing.T) {
	stopped := func(t *testing.T) *testHome {
		h := newHome(t)
		h.fake.startStack(t, h.head())
		h.toTailnet(1, testKey, false)
		if _, err := h.e.Stop(bg, "down", false); err != nil {
			t.Fatal(err)
		}
		return h
	}
	turnsOn := func(t *testing.T, h *testHome, want string) {
		t.Helper()
		before := h.head()
		sw, err := h.e.Switch(bg, h.request(id(10), LinkTarget(LinkOn), ""))
		if sw.Outcome != want || want == "ok" && err != nil {
			t.Fatalf("turning the link on answered %+v, %v, want the outcome %s", sw, err, want)
		}
		after := before
		after.Profiles = Profiles(BrowserTailnet, true)
		if got := h.head(); !reflect.DeepEqual(got, after) {
			t.Errorf("turning the link on left the head\n %+v\nwant %+v", got, after)
		}
	}
	t.Run("renamed", func(t *testing.T) {
		h := stopped(t)
		h.fake.st.Volumes[stateVolume].Name = "renamed.tail1234.ts.net"
		if _, err := h.e.Start(bg, "up"); refusalCode(err) != "tailnet_node_mismatch" {
			t.Fatalf("a start of a renamed machine answered %v", err)
		}
		turnsOn(t, h, "started_local")
	})
	t.Run("HTTPS off", func(t *testing.T) {
		h := stopped(t)
		h.fake.st.Volumes[stateVolume].HTTPS = false
		if _, err := h.e.Start(bg, "up"); refusalCode(err) != "tailnet_https_off" {
			t.Fatalf("a start with HTTPS off answered %v", err)
		}
		turnsOn(t, h, "started_local")
	})
	t.Run("no join recorded", func(t *testing.T) {
		h := stopped(t)
		if err := h.e.ForgetJoin(); err != nil {
			t.Fatal(err)
		}
		turnsOn(t, h, "ok")
	})
}

// An approval left waiting by a killed owner: its container keeps
// waiting until its own deadline; meanwhile another join and a switch
// are refused with access_busy naming it; once its deadline passes, the
// next command's recovery removes it and records it expired.
func TestAbandonedJoinExpiresAtItsOwnDeadline(t *testing.T) {
	h := newHome(t)
	h.killAt("journal:join:waiting", func(e *Engine) { e.Join(bg, JoinRequest{ID: id(1)}) })
	rec, _ := h.e.readJoin()
	if rec == nil || rec.State != "waiting" {
		t.Fatalf("join.json is %+v", rec)
	}
	if receipts, err := h.e.Resume(bg); err != nil || len(receipts) != 0 {
		t.Errorf("recovery of a waiting join answered %+v, %v", receipts, err)
	}
	if !slices.Contains(h.fake.runningServices(), "join") {
		t.Fatal("recovery removed a join still within its deadline")
	}
	until := rec.Deadline.UTC().Format(time.RFC3339)
	busy := "A tailnet join (`" + rec.JoinID + "`) is still waiting for this machine's approval, until `" + until + "` at the latest. Nothing was changed. Approve the machine with the link that the join printed, or wait until then, and run this command again."
	rc, err := h.e.Join(bg, JoinRequest{ID: id(2), AuthKey: strings.NewReader(testKey)})
	if refusalCode(err) != "access_busy" || rc.State != "rejected" || !mapsEqual(rc.Payload, map[string]string{"join_id": rec.JoinID, "until": until}) || err.(*Refusal).Message() != busy {
		t.Errorf("a second join answered %+v, %v", rc, err)
	}
	if rc, err := h.e.Switch(bg, h.request(id(3), domainTarget, "")); refusalCode(err) != "access_busy" || rc.State != "rejected" || err.(*Refusal).Message() != busy {
		t.Errorf("a switch answered %+v, %v", rc, err)
	}

	h.clock.advance(JoinDeadline + time.Second)
	receipts, err := h.e.Resume(bg)
	if err != nil || len(receipts) != 1 || receipts[0].Code != "tailnet_join_expired" || receipts[0].RequestID != id(1) || receipts[0].Payload["join_id"] != rec.JoinID {
		t.Fatalf("recovery after the deadline answered %+v, %v", receipts, err)
	}
	if msg := receipts[0].Refusal().Message(); !strings.HasPrefix(msg, "The approval link expired") {
		t.Errorf("the expiry reads %q", msg)
	}
	if rec, _ := h.e.readJoin(); rec.State != "expired" {
		t.Errorf("join.json is %+v", rec)
	}
	if slices.Contains(h.fake.runningServices(), "join") {
		t.Error("the join container outlived its deadline")
	}
	h.assertConverged()
}

// An owner death for a join: approved while its owner is dead, the next
// recovery freezes the machine and writes the receipt; a keyed join
// stores no key.
func TestJoinReceiptsSurviveTheirOwner(t *testing.T) {
	h := newHome(t)
	h.killAt("journal:join:waiting", func(e *Engine) { e.Join(bg, JoinRequest{ID: id(1), Hostname: "home"}) })
	h.fake.approve(stateVolume, "home")
	receipts, err := h.e.Resume(bg)
	if err != nil || len(receipts) != 1 || receipts[0].Payload["name"] != "home.tail1234.ts.net" {
		t.Fatalf("recovery answered %+v, %v", receipts, err)
	}
	if rc, ok, err := h.e.Receipt(id(1)); err != nil || !ok || rc.Payload["join_id"] != receipts[0].Payload["join_id"] {
		t.Errorf("the join's receipt is %+v, %v, %v", rc, ok, err)
	}
	h.join(2, testKey, false)
	assertNoKey(t, h, testKey)
}

// A cancel of the waiting join whose owner died after its acceptance is
// completed by the next command's recovery.
func TestCancelJoin(t *testing.T) {
	h := newHome(t)
	h.join(1, testKey, false)
	h.killAt("journal:join:waiting", func(e *Engine) { e.Join(bg, JoinRequest{ID: id(2), NewNode: true}) })
	h.killAt("journal:cancel:accepted", func(e *Engine) { e.CancelWaitingJoin(bg) })
	receipts, err := h.e.Resume(bg)
	if err != nil || len(receipts) != 1 || receipts[0].Op != "cancel" || receipts[0].Outcome != "ok" {
		t.Fatalf("recovery of the cancel answered %+v, %v", receipts, err)
	}
	if rc, _, _ := h.e.Receipt(id(2)); rc.Code != "tailnet_join_cancelled" {
		t.Errorf("the join's receipt is %+v", rc)
	}
	if slices.Contains(h.fake.runningServices(), "join") {
		t.Error("the cancelled join's container runs")
	}
	h.assertJoinMachineryGone()
	h.assertConverged()
}

// assertJoinMachineryGone checks that a join that ended left none of its
// own machinery, its network included, and kept the state volume a retry
// and the tailscale service take the machine's state from.
func (h *testHome) assertJoinMachineryGone() {
	h.t.Helper()
	h.fake.mu.Lock()
	defer h.fake.mu.Unlock()
	if h.fake.st.Networks[h.e.joinNetwork()] {
		h.t.Errorf("the ended join left its network %s", h.e.joinNetwork())
	}
	if h.fake.st.Volumes[h.e.stateVolume()] == nil {
		h.t.Errorf("the ended join removed the state volume %s", h.e.stateVolume())
	}
}

// update and restore cancel a waiting join under the lock before they
// stop the stack, and restore forgets join.json.
func TestCancelWaitingJoinForUpdateAndRestore(t *testing.T) {
	h := newHome(t)
	h.killAt("journal:join:waiting", func(e *Engine) { e.Join(bg, JoinRequest{ID: id(1)}) })
	h.e.Resume(bg)
	if err := h.e.CancelWaitingJoin(bg); err != nil {
		t.Fatal(err)
	}
	if rc, _, _ := h.e.Receipt(id(1)); rc.Code != "tailnet_join_cancelled" {
		t.Errorf("the join's receipt is %+v", rc)
	}
	if err := h.e.ForgetJoin(); err != nil {
		t.Fatal(err)
	}
	if rec, _ := h.e.readJoin(); rec != nil {
		t.Errorf("join.json is %+v", rec)
	}
	h.assertConverged()
}

// A node id outside the grammar this home stores refuses the join; the
// machine is enrolled, but no switch can take it.
func TestJoinRefusesAnUnsupportedNodeID(t *testing.T) {
	h := newHome(t)
	h.fake.hook = func(_ context.Context, c *fakeCall) *fakeAnswer {
		if c.Args[0] == "exec" && slices.Contains(c.Args, "status") {
			return &fakeAnswer{Stdout: `{"BackendState":"Running","Self":{"DNSName":"cyfr.tail1234.ts.net.","ID":"n0001 CNTRL"},"CertDomains":["cyfr.tail1234.ts.net"]}`}
		}
		return nil
	}
	rc, err := h.e.Join(bg, JoinRequest{ID: id(1)})
	if refusalCode(err) != "tailnet_node_id_unsupported" || rc.Payload["value"] != "n0001 CNTRL" {
		t.Fatalf("join answered %+v, %v", rc, err)
	}
	rec, _ := h.e.readJoin()
	if _, err := h.e.Preview(bg, Target{Browser: BrowserTailnet}, rec.JoinID); refusalCode(err) != "tailnet_node_id_unsupported" {
		t.Errorf("a switch to it previews as %v", err)
	}
}

// Two commands joining at once: the second cannot take the lock while
// the first waits; once the first's owner is gone its attempt still
// waits, and the second's join is refused naming it.
func TestConcurrentJoins(t *testing.T) {
	h := newHome(t)
	second, err := Open(h.dir, h.fake)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := second.Lock("second"); err == nil {
		t.Fatal("a second command took the lock")
	} else if b, ok := err.(*ErrBusy); !ok || !strings.Contains(b.Refusal().Message(), "cyfr test") {
		t.Errorf("the second command was refused with %v", err)
	}
	h.killAt("journal:join:waiting", func(e *Engine) { e.Join(bg, JoinRequest{ID: id(1)}) })
	rec, _ := h.e.readJoin()
	if rc, err := h.e.Join(bg, JoinRequest{ID: id(2)}); refusalCode(err) != "access_busy" || !strings.Contains(err.(*Refusal).Message(), rec.JoinID) {
		t.Errorf("the second join answered %+v, %v", rc, err)
	}
}

// A join killed at any phase is finished by the next command's
// recovery: one whose container never ran, or is gone, before its
// deadline, as ended; once its machine is frozen, as joined.
func TestJoinKilledAtEveryPhaseRecovers(t *testing.T) {
	for _, c := range []struct{ point, code string }{
		{"journal:join:accepted", "tailnet_join_ended"},
		{"journal:join:new_node", "tailnet_join_ended"},
		{"journal:join:frozen", ""},
	} {
		t.Run(c.point, func(t *testing.T) {
			h := newHome(t)
			if !h.killAt(c.point, func(e *Engine) {
				e.Join(bg, JoinRequest{ID: id(1), NewNode: true, AuthKey: strings.NewReader(testKey)})
			}) {
				t.Fatalf("the join never reached %s", c.point)
			}
			receipts, err := h.e.Resume(bg)
			if err != nil || len(receipts) != 1 || receipts[0].Code != c.code || receipts[0].RequestID != id(1) {
				t.Fatalf("recovery answered %+v, %v", receipts, err)
			}
			if c.code == "" && receipts[0].Payload["name"] != "cyfr.tail1234.ts.net" {
				t.Errorf("the join's receipt is %+v", receipts[0])
			}
			if c.code != "" && receipts[0].Refusal().Message() != joinEndedKey {
				t.Errorf("the sentence reads %q", receipts[0].Refusal().Message())
			}
			if slices.Contains(h.fake.runningServices(), "join") {
				t.Error("a join container is left")
			}
			h.assertConverged()
		})
	}
}

// A join while the tailscale service runs, as it does with Serve closed
// after a mismatch, stops and removes the service first: two tailscaleds
// never share the state volume.
func TestJoinStopsTheTailscaleServiceFirst(t *testing.T) {
	h := newHome(t)
	h.fake.startStack(t, h.head())
	h.toTailnet(1, testKey, false)
	h.e.Stop(bg, "down", false)
	h.fake.st.Volumes[stateVolume].Name = "renamed.tail1234.ts.net"
	if _, err := h.e.Start(bg, "up"); refusalCode(err) != "tailnet_node_mismatch" {
		t.Fatalf("start answered %v", err)
	}
	if !slices.Contains(h.fake.runningServices(), "tailscale") {
		t.Fatal("the tailscale service is not running")
	}
	rc := h.join(3, "", false)
	if rc.Payload["name"] != "renamed.tail1234.ts.net" {
		t.Errorf("the join found %v", rc.Payload)
	}
	if slices.Contains(h.fake.runningServices(), "tailscale") {
		t.Error("the tailscale service runs beside the join")
	}
}

// The sentences of a join that ended before its machine joined: given an
// auth key, and without one.
const (
	joinEndedKey   = "Tailscale did not accept the auth key: it may be wrong, already used or expired. How CYFR is reached was not changed. Check the key, then run `cyfr access browser tailnet` again."
	joinEndedNoKey = "The join ended before this machine was approved on your tailnet. How CYFR is reached was not changed. Run `cyfr access browser tailnet` again and approve the machine with the link it prints."
)

// A join container that ends before its deadline without joining answers
// tailnet_join_ended when it was given an auth key, which Tailscale
// refused, and tailnet_join_unapproved when it was given none; one still
// waiting when its deadline passes answers tailnet_join_expired.
func TestJoinEndsOrExpires(t *testing.T) {
	ends := func(h *testHome, n int) {
		if n == 3 {
			h.fake.mu.Lock()
			for name, ct := range h.fake.st.Containers {
				if ct.Join {
					delete(h.fake.st.Containers, name)
				}
			}
			h.fake.mu.Unlock()
		}
	}
	for _, c := range []struct {
		name, key, code, sentence string
		at                        func(h *testHome, n int)
	}{
		{"refused key", refusedKey, "tailnet_join_ended", joinEndedKey, ends},
		{"no key", "", "tailnet_join_unapproved", joinEndedNoKey, ends},
		{"deadline", "", "tailnet_join_expired", "The approval link expired before the machine was approved. How CYFR is reached was not changed. Run `cyfr access browser tailnet` for a new link.", func(h *testHome, n int) {
			if n == 3 {
				h.clock.advance(JoinDeadline)
			}
		}},
	} {
		t.Run(c.name, func(t *testing.T) {
			h := newHome(t)
			sleeps := 0
			h.clock.onSleep = func(time.Time) { sleeps++; c.at(h, sleeps) }
			req := JoinRequest{ID: id(1)}
			if c.key != "" {
				req.AuthKey = strings.NewReader(c.key)
			}
			rc, err := h.e.Join(bg, req)
			rec, _ := h.e.readJoin()
			if refusalCode(err) != c.code || rc.State != "completed" || rc.Outcome != "failed" || !mapsEqual(rc.Payload, map[string]string{"join_id": rec.JoinID}) {
				t.Fatalf("join answered %+v, %v", rc, err)
			}
			if got := err.(*Refusal).Message(); got != c.sentence || rc.Refusal().Message() != c.sentence {
				t.Errorf("the sentence reads %q", got)
			}
			if _, err := h.e.Preview(bg, Target{Browser: BrowserTailnet}, rec.JoinID); refusalCode(err) != c.code {
				t.Errorf("a switch to it previews as %v", err)
			}
			h.assertJoinMachineryGone()
			h.assertConverged()
		})
	}
}

// A join container still within its deadline refuses another join with
// access_busy naming it, even with no journal naming it.
func TestJoinRefusedBesideARunningJoinContainer(t *testing.T) {
	h := newHome(t)
	until := h.clock.Now().Add(5 * time.Minute).UTC().Format(time.RFC3339)
	h.fake.st.Containers["home-tailnet-join-x"] = &fakeContainer{Name: "home-tailnet-join-x", State: "running", Join: true, JoinID: id(9), Deadline: until, Volume: stateVolume}
	rc, err := h.e.Join(bg, JoinRequest{ID: id(1)})
	want := "A tailnet join (`" + id(9) + "`) is still waiting for this machine's approval, until `" + until + "` at the latest. Nothing was changed. Approve the machine with the link that the join printed, or wait until then, and run this command again."
	if refusalCode(err) != "access_busy" || rc.State != "rejected" || err.(*Refusal).Message() != want {
		t.Errorf("join answered %+v, %v", rc, err)
	}
}

// A join reads the machine name it asks for as cyfr when none is given,
// trimmed and lowercased, and refuses a name outside the grammar as
// access_invalid before any docker call.
func TestAJoinReadsAndRefusesTheName(t *testing.T) {
	for name, want := range map[string]string{"": "cyfr", " Home ": "home", "home-2": "home-2"} {
		if got := joinHostname(name); got != want || !hostnameGrammar.MatchString(got) {
			t.Errorf("joinHostname(%q) = %q, want %q", name, got, want)
		}
	}
	h := newHome(t)
	for _, name := range []string{"home_1", "-home", strings.Repeat("a", 64)} {
		before := len(h.fake.calls())
		if _, err := h.e.Join(bg, JoinRequest{ID: id(len(name)), Hostname: name}); refusalCode(err) != "access_invalid" {
			t.Errorf("the join of %q answered %v", name, err)
		}
		if after := h.fake.calls()[before:]; len(after) != 0 {
			t.Errorf("the refused join of %q ran docker: %v", name, after)
		}
	}
}
