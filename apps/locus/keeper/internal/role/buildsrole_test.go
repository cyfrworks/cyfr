// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !directlaunch

package role

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/backends/backendstest"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// buildsEnv is a builds role's environment as the keeper gives it, its
// run folder a private directory of the test's, listening on loopback on
// a port of the system's choosing, with more set over it.
func buildsEnv(t *testing.T, channel string, more map[string]string) map[string]string {
	t.Helper()
	runDir := t.TempDir()
	if err := os.Chmod(runDir, 0o700); err != nil {
		t.Fatal(err)
	}
	env := map[string]string{
		"LOCUS_BUILDS_PORT": "0", "LOCUS_BUILDS_BIND": "127.0.0.1",
		protocol.RunDirEnv: runDir, protocol.ChannelEnv: channel,
	}
	for name, value := range more {
		env[name] = value
	}
	return env
}

// The builds role boots under the keeper on a port of the system's
// choosing, its ready line naming it, answers health there without a key,
// and ends ExitLost at its channel's loss, saying so.
func TestTheBuildsRoleServesHealthOnThePortItTookAndEndsAtItsChannelsLoss(t *testing.T) {
	keeper, theirs, name := channelPair(t)
	role := start(t, buildsEnv(t, name, nil), "builds", theirs)
	address, ok := strings.CutPrefix(role.ready, "[Locus] builds ready on 127.0.0.1:")
	if !ok || address == "" || address == "0" {
		t.Fatalf("the ready line is %q", role.ready)
	}
	resp, err := http.Post("http://127.0.0.1:"+address+builderprotocol.HealthRoute, "application/json", bytes.NewReader([]byte(`{"version":4}`)))
	if err != nil {
		t.Fatal(err)
	}
	var health struct {
		Type string `json:"type"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&health); err != nil || resp.StatusCode != 200 || health.Type != "health" || resp.ProtoMajor != 1 {
		t.Fatalf("health was answered %d %+v, %v", resp.StatusCode, health, err)
	}
	resp.Body.Close()
	keeper.Close()
	if code := role.ended(t); code != ExitLost {
		t.Fatalf("the role ended %d on its channel's loss; its standard error: %s", code, role.stderr.String())
	}
	if want := "[Locus] error: the keeper's channel is lost (the keeper closed it); the builds role ends, and every spawn it held with it\n"; role.stderr.String() != want {
		t.Fatalf("the role's standard error is %q", role.stderr.String())
	}
}

// The builds role's boot ends ExitConfig without the keeper's channel, and
// at a setting it refuses, printing why.
func TestTheBuildsRolesBootEndsWithoutTheKeepersChannelOrAtARefusedSetting(t *testing.T) {
	_, theirs, name := channelPair(t)
	stdout, stderr, code := boot(t, buildsEnv(t, name, nil), "builds", nil)
	if code != ExitConfig || stdout != "" || !strings.HasPrefix(stderr, FatalPrefix+"a Locus role runs only under cyfr-locus") {
		t.Errorf("without its channel the boot ended %d, printing %q and %q", code, stdout, stderr)
	}
	stdout, stderr, code = boot(t, buildsEnv(t, name, map[string]string{"LOCUS_BUILDS_PORT": "-1"}), "builds", theirs)
	if code != ExitConfig || stdout != "" || stderr != FatalPrefix+`LOCUS_BUILDS_PORT="-1" is not a port from 0 to 65535.`+"\n" {
		t.Errorf("at a refused port the boot ended %d, printing %q and %q", code, stdout, stderr)
	}
	stdout, stderr, code = boot(t, buildsEnv(t, name, map[string]string{protocol.RunDirEnv: "run/locus"}), "builds", theirs)
	if code != ExitConfig || stdout != "" || stderr != FatalPrefix+protocol.RunDirEnv+" must be a clean absolute directory path\n" {
		t.Errorf("at a relative run folder the boot ended %d, printing %q and %q", code, stdout, stderr)
	}
}

// buildAnswer is the status and the answer of a build request of home's, signed
// under the key secret makes for the builds role, whose deadline is past: what a
// role that takes it answers without a build.
func buildAnswer(t *testing.T, address, home, secret string) (int, string) {
	t.Helper()
	root, ok := macenvelope.DecodeRoot(secret)
	if !ok {
		t.Fatal("the home's secret is no key")
	}
	body := []byte(`{"version":4,"athanor_id":"ath_a","language":"rust","target_type":"reagent","resolve":false,"deadline":1,` +
		`"sources":[{"path":"src/lib.rs","base64":""}]}`)
	e := macenvelope.Envelope{Prefix: builderprotocol.Label, Kind: "request", Fields: []macenvelope.Field{
		{Name: "home", Type: macenvelope.String}, {Name: "ts", Type: macenvelope.Integer}, {Name: "nonce", Type: macenvelope.String}}}
	header, err := e.Header(locushomes.RoleKey(root, "builds", ""), macenvelope.Message{"home": home, "ts": uint64(time.Now().UnixMilli()), "nonce": "n_1"}, body)
	if err != nil {
		t.Fatal(err)
	}
	req, err := http.NewRequest(http.MethodPost, "http://"+address+builderprotocol.BuildRoute, bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set(macenvelope.AuthHeader, header)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	answer, _ := io.ReadAll(resp.Body)
	return resp.StatusCode, string(answer)
}

// The builds role takes the requests of the homes its keeper knows, each under
// the key made for that role of its secret, and of no other.
func TestTheBuildsRoleServesTheHomesTheKeeperKnows(t *testing.T) {
	keeper, theirs, name := channelPair(t)
	folder := locushomes.Folder(t.TempDir())
	home, stranger := runtimetest.Start(t), runtimetest.Start(t)
	home.Known(folder)
	playKeeper(t, "builds", keeper, 2, folder)
	role := start(t, buildsEnv(t, name, nil), "builds", theirs)
	address := strings.TrimPrefix(role.ready, "[Locus] builds ready on ")
	if status, answer := buildAnswer(t, address, home.Home, home.Secret); status != 504 || !strings.Contains(answer, `"timeout"`) {
		t.Fatalf("a home's build was answered %d %s; the role's standard error: %s", status, answer, role.stderr.String())
	}
	if status, answer := buildAnswer(t, address, home.Home, stranger.Secret); status != 401 || !strings.Contains(answer, `"bad_mac"`) {
		t.Fatalf("a home's build under another's key was answered %d %s", status, answer)
	}
	if status, answer := buildAnswer(t, address, stranger.Home, stranger.Secret); status != 401 || !strings.Contains(answer, `"unknown_home"`) {
		t.Fatalf("a stranger's build was answered %d %s", status, answer)
	}
}

// So does the backends role.
func TestTheBackendsRoleServesTheHomesTheKeeperKnows(t *testing.T) {
	keeper, theirs, name := channelPair(t)
	folder := locushomes.Folder(t.TempDir())
	home, stranger := runtimetest.Start(t), runtimetest.Start(t)
	home.Known(folder)
	playKeeper(t, "backends", keeper, 2, folder)
	env := buildsEnv(t, name, map[string]string{"LOCUS_BACKENDS_PORT": "0", "LOCUS_BACKENDS_BIND": "127.0.0.1"})
	delete(env, "LOCUS_BUILDS_PORT")
	delete(env, "LOCUS_BUILDS_BIND")
	role := start(t, env, "backends", theirs)
	address := strings.TrimPrefix(role.ready, "[Locus] backends ready on ")
	hello := func(home, secret string) backendstest.Answer {
		root, _ := macenvelope.DecodeRoot(secret)
		c := &backendstest.Client{Home: home, Root: locushomes.RoleKey(root, "backends", ""), Base: "http://" + address, G: 1, CyfrBoot: "boot_1"}
		return c.Hello(t)
	}
	if a := hello(home.Home, home.Secret); a.Status != 200 || !strings.Contains(a.Raw, `"size":2`) {
		t.Fatalf("a home's hello was answered %d %s; the role's standard error: %s", a.Status, a.Raw, role.stderr.String())
	}
	for what, a := range map[string]backendstest.Answer{"a home's under another's key": hello(home.Home, stranger.Secret),
		"a stranger's": hello(stranger.Home, stranger.Secret)} {
		if a.Code() != "unauthorized" {
			t.Fatalf("%s hello was answered %d %s", what, a.Status, a.Raw)
		}
	}
}
