// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !directlaunch

package role

import (
	"bytes"
	"encoding/json"
	"net/http"
	"os"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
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
		"LOCUS_BUILDS_KEY": strings.Repeat("ab", 32), "LOCUS_BUILDS_PORT": "0", "LOCUS_BUILDS_BIND": "127.0.0.1",
		protocol.RunDirEnv: runDir, protocol.ChannelEnv: channel,
	}
	for name, value := range more {
		env[name] = value
	}
	return env
}

// The builds role boots under the keeper on a port of the system's
// choosing, its ready line naming it, answers health there without a key,
// and ends ExitLost at its channel's loss, saying so
// (application_test.exs:52, :194).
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
// at a setting it refuses, printing why (application_test.exs:84).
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
