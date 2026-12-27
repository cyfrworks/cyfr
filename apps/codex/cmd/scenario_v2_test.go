// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package cmd

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
)

// What the scenarios' cyfr asks a release, and the offline container a
// restore asks it in, its own bar lifted there.
const (
	testRoster  = "admin roster --description /srv/cyfr/home/home.json"
	testLive    = "admin holders --description /srv/cyfr/home/home.json"
	testSchema  = "admin schema"
	testMark    = "admin restore-declare --description /srv/cyfr/home/home.json"
	testOffline = "run --rm --no-deps -T -e CYFR_RESTORE_INCOMPLETE= cyfrd "
)

// databaseAt is the database's place in the project.
const databaseAt = "data/home/home.db"

// The images of the scenarios' stack: CYFR's own, and Locus's, through which
// a snapshot reads the home.
const (
	stackImage = "ghcr.io/cyfrworks/cyfr:0.8.0"
	locusImage = "ghcr.io/cyfrworks/cyfr-locus:0.8.0"
)

// scenarioKeys are the keys the scenarios' home and its neighbours know each
// other by.
const scenarioKeys = "CYFR_INSTANCE_ID=scenarioscenario\n" +
	"CYFR_LOCUS_RUNTIME_ROOT=0707070707070707070707070707070707070707070707070707070707070707\n"

// scenarioEnv is the .env of the scenarios' home: public at
// cyfr.example.com.
const scenarioEnv = "CYFR_BROWSER=domain\nCYFR_HOST=cyfr.example.com\nCYFR_PUBLIC_URL=https://cyfr.example.com\nCYFR_PORT=4000\n" + testLinkLine + scenarioKeys

// stackServices are the services the scenarios' stack runs.
var stackServices = []string{"caddy", "cyfrd", "locus", "locus-guard", "teller"}

// shippedCompose is the stack's file as a release's scaffold has it: Locus is
// part of every CYFR, and an image is named by its repository.
func shippedCompose(t *testing.T) []byte {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(packageDir, "..", "..", "..", "deploy", "v2", "docker-compose.yml"))
	if err != nil {
		t.Fatal(err)
	}
	text := string(data)
	for _, swap := range [][2]string{
		{"    profiles: [\"locus\"]\n", ""},
		{"${CYFRD_IMAGE:-ghcr.io/cyfrworks/cyfr:latest}", "ghcr.io/cyfrworks/cyfr:latest"},
		{"${CYFR_LOCUS_IMAGE:-ghcr.io/cyfrworks/cyfr-locus:latest}", "ghcr.io/cyfrworks/cyfr-locus:latest"},
		{"${CYFR_NET:-172.16.241}", "172.16.241"},
	} {
		if !strings.Contains(text, swap[0]) {
			t.Fatalf("deploy/v2/docker-compose.yml has no %q", swap[0])
		}
		text = strings.ReplaceAll(text, swap[0], swap[1])
	}
	return []byte(text)
}

// scenarioData writes a home's folders into the project: the database with
// its log, a blob, a link, the description, and the teller's files.
func scenarioData(write func(path, data string, mode os.FileMode)) {
	write(databaseAt, sqliteBytes, 0600)
	write(databaseAt+"-wal", "sqlite-wal", 0600)
	write("data/home/home.json", `{"version":1,"home_id":"scenarioscenario"}`, 0400)
	write("data/home/blobs/ab/x", "blob", 0600)
	write("data/teller/keyring.json", scenarioRing, 0600)
	write("data/teller/floor", "7\n", 0600)
	write("data/teller/policy.json", `{"private_hosts":[],"certificate_roots":[]}`, 0400)
	write("kept/person/work/file", "kept", 0600)
	if err := os.Symlink("blobs/ab", filepath.Join("data", "home", "current")); err != nil {
		panic(err)
	}
}

// scenarioRing is the scenarios' keyring, which nothing but the teller's
// folder and its part of a snapshot ever holds.
const scenarioRing = `{"primary":"k1","keys":{"k1":"keyring-secret-value"}}`

// scenarioConfig is what compose resolves the scenario's stack to, env in
// cyfrd's environment.
func scenarioConfig(s *updateScenario, env map[string]string) map[string]any {
	// The one variable of the service's own, and one a scenario's fake Docker
	// writes the bar beside.
	environment := map[string]any{"SCENARIO": "1"}
	for k, v := range env {
		environment[k] = v
	}
	bind := func(source, target string) map[string]any {
		return map[string]any{"type": "bind", "source": filepath.Join(s.project, source), "target": target}
	}
	return map[string]any{"services": map[string]any{
		"cyfrd":  map[string]any{"image": stackImage, "environment": environment, "volumes": []map[string]any{bind("data/home", access.HomeFolder), bind("data/run", "/run/cyfr")}},
		"teller": map[string]any{"image": stackImage, "volumes": []map[string]any{bind("data/teller", access.TellerFolder), bind("data/run", "/run/cyfr")}},
		"locus":  map[string]any{"image": locusImage, "volumes": []map[string]any{bind("kept", keptRoot)}},
	}}
}

// schemaRead is the docker calls the schema read makes: through the running
// cyfrd, or offline from the image the compose file names.
func (s *updateScenario) schemaRead(running bool) []string {
	reads := []string{"ps -q --filter label=com.docker.compose.project=" + access.ProjectName(s.project) +
		" --filter label=com.docker.compose.service=cyfrd --filter label=com.docker.compose.oneoff=False --filter status=running"}
	if running {
		return append(reads, "exec c0ffee /usr/local/bin/cyfrd "+testSchema)
	}
	return append(reads,
		"run --ulimit core=1:1 --rm --name "+testSchemaContainer+" --pull never --network none --read-only --cap-drop ALL --security-opt no-new-privileges --entrypoint /usr/local/bin/cyfrd ghcr.io/cyfrworks/cyfr:latest "+testSchema,
		"rm -f "+testSchemaContainer)
}

// testPrivateAt is a server's address on this computer, but for its port.
const testPrivateAt = "http://localhost:"

// aGuide is a file the scaffold manages beside the seccomp profiles.
const aGuide = "wit/host.wit"

// setupTokenOf is the setup token this run made, as the home answers it: 64
// lowercase hexadecimal characters, which no file here holds.
func setupTokenOf(t *testing.T) string {
	t.Helper()
	if !regexp.MustCompile(`^[0-9a-f]{64}$`).MatchString(setupMinted) {
		t.Fatalf("this run made the setup token %q, not 64 lowercase hexadecimal characters", setupMinted)
	}
	if env, err := os.ReadFile(".env"); err != nil || strings.Contains(string(env), setupMinted) {
		t.Errorf(".env holds the setup token (error %v)", err)
	}
	return setupMinted
}
