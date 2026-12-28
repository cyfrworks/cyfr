// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/config"
)

// What the scenarios' cyfr asks a release, and the offline eval a restore
// asks it by, its own bar lifted in the one-off container.
const (
	testRoster = `IO.puts("CYFR_ROSTER=" <> JSON.encode!(%{owners: Enum.map(Cyfr.Instances.open_instances(), & &1.activation), release: Prima.Version.current(), slots: Cyfr.Release.holders()}))`
	testLive   = `IO.puts("CYFR_LIVE_SLOTS=" <> JSON.encode!(%{release: Prima.Version.current(), slots: Cyfr.Release.holders()}))`
	testSchema = `IO.puts("CYFR_SCHEMA=" <> Arca.SchemaFingerprint.current()); IO.puts("CYFR_RELEASE=" <> Prima.Version.current())`
	// testOffline is an offline eval the restore runs, its own bar lifted
	// in the one-off container.
	testOffline = "run --rm --no-deps -T -e CYFR_RESTORE_INCOMPLETE= cyfr bin/cyfr eval "
	testMark    = `Cyfr.Release.mark_restore()`
)

// databaseAt is the database's place in the project.
const databaseAt = "data/cyfr.db"

// scenarioData writes a SQLite cell's data into the project.
func scenarioData(write func(path, data string, mode os.FileMode)) {
	write("data/cyfr.db", "sqlite-main", 0644)
	write("data/cyfr.db-wal", "sqlite-wal", 0644)
	write("data/cyfr.db-shm", "sqlite-shm", 0644)
	write("data/compendium/acme/c.wasm", "reagent-bytes", 0644)
	write("data/blobs/x", "blob", 0600)
	if err := os.Symlink("compendium/acme", filepath.Join("data", "current")); err != nil {
		panic(err)
	}
}

// scenarioConfig is what compose resolves the scenario's stack to, env in
// cyfr's environment.
func scenarioConfig(s *updateScenario, env map[string]string) map[string]any {
	environment := map[string]any{"CYFR_SECRET_KEY_BASE": keyBase, "CYFR_CRYPTO_KEYRING": keyring, "CYFR_INSTANCE_ID": "scenarioscenario", "CYFR_HOST": "localhost"}
	for k, v := range env {
		environment[k] = v
	}
	return map[string]any{"services": map[string]any{"cyfr": map[string]any{
		"image":       stackImage,
		"environment": environment,
		"volumes": []map[string]any{
			{"type": "bind", "source": filepath.Join(s.project, "data"), "target": "/app/data", "bind": map[string]any{}},
			{"type": "bind", "source": filepath.Join(s.project, "aqua"), "target": "/app/seed/aqua"},
		},
	}}}
}

// schemaAsk is the program and its arguments by which the running cyfr is
// asked for its schema.
const schemaAsk = "bin/cyfr rpc " + testSchema

// schemaRead is the docker log of the schema read, which runs before the
// lock: the running cyfr found by its compose labels and asked, or, with
// none running, a one-off container of its image that mounts nothing,
// skips the entrypoint, has no network and never pulls.
func (s *updateScenario) schemaRead(running bool) []string {
	reads := []string{"ps -q --filter label=com.docker.compose.project=" + access.ProjectName(s.project) + " --filter label=com.docker.compose.service=cyfr --filter status=running"}
	if running {
		return append(reads, "exec c0ffee "+schemaAsk)
	}
	// The image the compose file named when the update read it.
	original := filepath.Join(s.t.TempDir(), "docker-compose.yml")
	if err := os.WriteFile(original, s.compose, 0600); err != nil {
		s.t.Fatal(err)
	}
	image := imagesFromCompose(original, nil)[0]
	return append(reads,
		"run --ulimit core=1:1 --rm --name "+testSchemaContainer+" --pull never --network none --read-only --user app --entrypoint /usr/bin/timeout -e CYFR_BROWSER=none -e CYFR_SECRET_KEY_BASE -e CYFR_CRYPTO_KEYRING -e CYFR_LINK_PUBLIC "+image+" 90 /app/bin/cyfr eval "+testSchema+" {env CYFR_SECRET_KEY_BASE set} {env CYFR_CRYPTO_KEYRING set} {env CYFR_LINK_PUBLIC set}",
		"rm -f "+testSchemaContainer)
}

// shippedCompose is the repository's docker-compose.yml.
func shippedCompose(t *testing.T) []byte {
	data, err := os.ReadFile(filepath.Join(packageDir, "..", "..", "..", "docker-compose.yml"))
	if err != nil {
		t.Fatal(err)
	}
	return data
}

// scenarioEnv is the .env of the scenarios' home: public at
// cyfr.example.com, builds on.
const scenarioEnv = "CYFR_BROWSER=domain\nCYFR_HOST=cyfr.example.com\nCYFR_PUBLIC_URL=https://cyfr.example.com\nCYFR_PORT=4000\n" + testLinkLine

// stackServices are the services the scenarios' started stack runs, as
// `docker compose config --services` names them under the head.
var stackServices = []string{"caddy", "cyfr", "locus", "locus-guard"}

// stackImage is the image the scenarios' cyfr service runs, through which
// a snapshot reads the storage.
const stackImage = "ghcr.io/cyfrworks/cyfr:0.8.0"

// testPrivateAt is a server's address on this computer, but for its port: its
// private name's.
const testPrivateAt = "http://h-xeypbemm44chehc5.localhost:"

// aGuide is a file the scaffold manages beside the seccomp profiles.
const aGuide = "configuration-guide.md"

// setupTokenOf is the setup token the working directory's .env holds,
// which must be 64 lowercase hexadecimal characters.
func setupTokenOf(t *testing.T) string {
	t.Helper()
	token, _ := projectEnv(t).value(setupTokenVar)
	if !regexp.MustCompile(`^[0-9a-f]{64}$`).MatchString(token) {
		t.Fatalf(".env's %s is %q, not 64 lowercase hexadecimal characters", setupTokenVar, token)
	}
	return token
}

// Where the scenarios' storage lies: its folder in the project, its place in
// a container with the way out of it, its part of a snapshot, and one file of
// its own that is no database.
const (
	dataFolder  = "data"
	storageAt   = "app/data"
	storageOut  = "/../.."
	storagePart = "storage"
	aBlob       = "data/compendium/acme/c.wasm"
)

// readerImage is the image through which a snapshot of a stack that runs
// Locus reads its storage, and snapshotImage of one of the scenarios' own.
const (
	readerImage   = stackImage
	snapshotImage = stackImage
)

// storageRead reports whether args are tar's of the storage's archive.
func storageRead(args []string) bool { return slices.Contains(args, "-T") }

// bootRead is the docker calls, under the selection given, by which cyfr
// reads whether anyone is set up on the CYFR it started, where compose
// answers no container of it.
func bootRead(selection string) []string { return []string{selection + "ps -q cyfr"} }

// bootLogRead is bootRead where compose answers its container c0ffee, started
// at startedAt.
func bootLogRead(selection, startedAt string) []string {
	return append(bootRead(selection), "inspect --format {{.State.StartedAt}} c0ffee",
		selection+"logs --no-color --no-log-prefix --since "+startedAt+" cyfr")
}

// writesRegion reports whether line is the restore's write of the link's
// relay region, through a one-off run of the link service.
func writesRegion(line string) bool {
	return strings.HasPrefix(line, profiles+"run --rm --no-deps -T --entrypoint sh link -c ")
}

// regionUnwritten is how the refusal of a region that could not be written
// goes on.
const regionUnwritten = " through the link service"

// readShippedTemplate reads the .env.example the first run downloads.
func readShippedTemplate(t *testing.T) string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(packageDir, "..", "..", "..", ".env.example"))
	if err != nil {
		t.Fatalf("read shipped .env.example: %v", err)
	}
	return string(raw)
}

// homeAddress is the address on this computer of the CYFR of the tunnel key
// public on port.
func homeAddress(public string, port int) (string, error) { return access.ResolveLink(public, port) }

// localContextIs fails unless the CLI's own context of this computer's CYFR
// is at url.
func localContextIs(t *testing.T, url string) {
	t.Helper()
	cfg, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	if local := cfg.Contexts["local"]; local == nil || local.URL != url {
		t.Errorf("the local context is %+v, want %s", local, url)
	}
}

// neverStarted is how a change of how a CYFR that never started is reached
// ends, once it is at address.
func neverStarted(t *testing.T, address string) string {
	return "Next: cyfr up. Then open " + address + "/setup#" + setupTokenOf(t) + " to set up its first person.\n"
}

// anotherCYFRs are the fixed networks of a CYFR, by their names.
var anotherCYFRs = [][2]string{{"default", "172.16.230.0/24"}, {"edge", "172.16.234.0/24"}, {"locus", "172.16.231.0/24"}}

// misfit gives the scenario's configuration something no snapshot is put back
// into, and answers what the refusal names.
func (r *restoreScenario) misfit() string {
	r.setService("volumes_from", []string{"service:other"})
	return "volumes_from"
}

// afterRestore is what a restore ends on.
const afterRestore = "Once CYFR runs, everyone signs in again. Where the snapshot held API keys, webhooks or saved credentials of theirs, their pages say which to re-enable and which to enter again.\n"

// proxyLimit is what cyfr says of a proxy on this machine at 127.0.0.1:4001.
const proxyLimit = "A stated limit: every program on this machine that can connect to 127.0.0.1:4001 counts as your proxy: CYFR sees Docker's gateway as the peer and cannot tell one local program from another. " +
	"With CYFR_TRUSTED_PROXY_HOPS=0 no forwarded address is believed, and every caller counts as one address. " +
	"With one hop or more, or a CYFR_TRUSTED_PROXY_CIDRS that covers Docker's gateway, any such program chooses the client address CYFR uses for its per-address limits and for an API key's address allowlist. " +
	"Credentials are still required either way, and the scheme is the listener's, not a header's.\n"

// dockerless are commands that ask nothing of Docker.
var dockerless = [][]string{{"log"}, {"status"}, {"internal", "docker-run"}}

// refusedLines are command lines of this cyfr's alone that are refused before
// CYFR's folder is looked for.
var refusedLines = []refusedLine{
	{[]string{"access", "browser", "proxy", "--domain", "cyfr.example.com", "--proxy-hops", "1", "--proxy-cidrs", "10.0.0.0/8"}, "are set none of the others can be"},
}

// shellLines are command lines of this cyfr's alone that a second run takes as
// the first had them.
var shellLines = [][]string{{"access", "status", "--json"}, {"backup", `--context=a\\b`}}

// settingsWritten fails unless env is the .env a first run wrote.
func settingsWritten(t *testing.T, env string) {
	t.Helper()
	if token, _ := parseEnvFile(env).value(setupTokenVar); len(token) != 64 {
		t.Fatal("the folder entered has no setup token")
	}
}

// templateKeys are the settings the shipped template assigns empty for a first
// run to write.
var templateKeys = []string{secretKeyBaseVar, keyringVar, instanceIDVar, backendsKeyVar, setupTokenVar, workerRootVar, serviceKeyVar, buildsKeyVar, corsOriginsVar, appArmorEnv}

// firstStart is what the engine's stand-in runs, under the selection given,
// between the stack's check and the start of a CYFR no one is set up on.
func firstStart(string) []string { return nil }

// homeAnswers is what the real engine's stand-ins answer a call that asks of
// the home itself, ok false for every other: this CYFR's health says all.
func homeAnswers(access.Call) (access.Result, bool) { return access.Result{}, false }

// privateStart is how the address on this computer of any CYFR starts.
const privateStart = "http://h-"

// forgetSetup ends what one run of cyfr knows of the setup link: nothing.
func forgetSetup(*testing.T) {}

// saysWhoIsSetUp is whether a running CYFR says whether anyone is set up on it.
const saysWhoIsSetUp = true

// readsBeforeStop is how many reads through the stack a snapshot takes before
// the stop: those that place the database, and the room's measure.
const readsBeforeStop = 3

// composedSecret is the .env line of a secret of the stack's own: none, since
// the key base reaches cyfr through the compose file.
const composedSecret = ""

// firstRuns are the ways a first run is asked for.
var firstRuns = [][]string{{"up", "--no-pull"}, {"up", "--no-pull", "--enterprise"}}

// buildsLocus has the scenario's compose file build Locus's image, as the
// shipped one does.
func (s *updateScenario) buildsLocus() {}

// cyfrServices are the services of the scenario's stack that run CYFR's image.
var cyfrServices = []string{"cyfr"}

// homeState is what a test says of the home itself: nothing, since this CYFR's
// log says it.
type homeState struct{}

// localKeys are the .env lines of a folder's CYFR on this computer that name
// what is its own: its setup token.
func localKeys() string { return setupTokenVar + "=" + testToken + "\n" }

// servedHome is the home Docker says a container was made for: none is said.
const servedHome = ""

// handedSetup has the setup token testToken be this program's to offer: it is
// in the folder's .env.
func handedSetup(*testing.T) {}

// tokenWork is the reading by which a first hello finds the setup token.
const tokenWork = workToken

// ownWork are the asks of setup's work this build alone has.
func ownWork(t *testing.T) [][]string { return [][]string{{workToken, t.TempDir(), "the test"}} }

// testHomeLine is the .env line that names a server by more than its tunnel
// key: none.
const testHomeLine = ""

// screenToken is the .env line of the setup token of the screen tests' folder.
const screenToken = "CYFR_SETUP_TOKEN=the-token\n"

// storageFiles are the files without which no snapshot of the storage stands,
// by their names in its archive: none.
var storageFiles map[string]string

// barless is the repository's compose file as a release before env_file had
// it, which gives cyfr no bar: the settings cyfr needs are written out, which
// is valid compose.
func barless(t *testing.T) string {
	t.Helper()
	compose := string(shippedCompose(t))
	const envFile = "    env_file:\n      - .env\n"
	if !strings.Contains(compose, envFile) {
		t.Fatal("fixture no longer contains cyfr env_file")
	}
	compose = strings.Replace(compose, envFile, "", 1)
	compose = strings.Replace(compose, "    environment:\n", "    environment:\n      - CYFR_SECRET_KEY_BASE="+keyBase+"\n      - 'CYFR_CRYPTO_KEYRING="+keyring+"'\n", 1)
	return compose
}
