// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package cmd

import (
	"crypto/ecdh"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/link"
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
const scenarioKeys = "CYFR_LOCUS_RUNTIME_ROOT=0707070707070707070707070707070707070707070707070707070707070707\n"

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
		{"${CYFRD_IMAGE:?names the image, which docker build -f Dockerfile.cyfrd makes}", "ghcr.io/cyfrworks/cyfr:latest"},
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
	write("data/home/home.json", scenarioDescription, 0400)
	write("data/home/blobs/ab/x", "blob", 0600)
	write("data/teller/keyring.json", scenarioRing, 0600)
	write("data/teller/floor", scenarioFloor, 0600)
	write("data/teller/policy.json", `{"private_hosts":[],"certificate_roots":[]}`, 0400)
	write("kept/person/work/file", "kept", 0600)
	if err := os.Symlink("blobs/ab", filepath.Join("data", "home", "current")); err != nil {
		panic(err)
	}
}

// scenarioRing is the scenarios' keyring as a teller writes one, whose master
// key scenarioMaster nothing but the teller's folder and its part of a snapshot
// ever holds, and scenarioFloor its floor.
var scenarioRing = tellerRing("k1", scenarioMaster, 1)

const (
	scenarioMaster = "a2V5cmluZy1zZWNyZXQtdmFsdWUtb2Ytc2NlbmFyaW8"
	scenarioFloor  = `{"home":"scenarioscenario","generation":7}`
	// scenarioDescription is as much of the home's description as cyfr reads.
	scenarioDescription = `{"version":1,"home_id":"scenarioscenario"}`
)

// tellerRing is a keyring of the one master key master, labelled label, whose
// intake key is the private key of the number scalar.
func tellerRing(label, master string, scalar byte) string {
	private := make([]byte, 32)
	private[31] = scalar
	key, err := ecdh.P256().NewPrivateKey(private)
	if err != nil {
		panic(err)
	}
	digest := sha256.Sum256(key.PublicKey().Bytes())
	text := base64.RawURLEncoding.EncodeToString
	return fmt.Sprintf(`{"primary":%q,"keys":{%q:%q},"intake":{%q:%q},"since":1798000000}`, label, label, master, text(digest[:9]), text(private))
}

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

// schemaAsk is the program and its arguments by which the running cyfrd is
// asked for its schema.
const schemaAsk = access.Cyfrd + " " + testSchema

// schemaRead is the docker calls the schema read makes: through the running
// cyfrd, or offline from the image the compose file names.
func (s *updateScenario) schemaRead(running bool) []string {
	reads := []string{"ps -q --filter label=com.docker.compose.project=" + access.ProjectName(s.project) +
		" --filter label=com.docker.compose.service=cyfrd --filter label=com.docker.compose.oneoff=False --filter status=running"}
	if running {
		return append(reads, "exec c0ffee "+schemaAsk)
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

// Where the scenarios' storage lies: its folder in the project, its place in
// a container with the way out of it, its part of a snapshot, and one file of
// its own that is no database.
const (
	dataFolder  = "data/home"
	storageAt   = "srv/cyfr/home"
	storageOut  = "/../../.."
	storagePart = "home"
	aBlob       = "data/home/blobs/ab/x"
)

// readerImage is the image through which a snapshot of a stack that runs
// the tests' own Locus reads its home, and snapshotImage of the scenarios'
// own.
const (
	readerImage   = "cyfr-locus:built-from-the-tree"
	snapshotImage = locusImage
)

// storageRead reports whether args are tar's of the home's archive.
func storageRead(args []string) bool { return args[len(args)-1] == storageAt }

// bootRead is the docker calls by which cyfr reads whether anyone is set up on
// the CYFR it started: none, since it knows of a first start alone.
func bootRead(string) []string { return nil }

// bootLogRead is bootRead where compose answers its container.
func bootLogRead(string, string) []string { return nil }

// writesRegion reports whether line is the restore's write of the link's
// relay region, through the stack.
func writesRegion(line string) bool {
	return strings.Contains(line, "cyfr-restore-write-") && strings.Contains(line, " --entrypoint sh ")
}

// regionUnwritten is how the refusal of a region that could not be written
// goes on.
const regionUnwritten = " ("

// readShippedTemplate is the .env.example a release's scaffold has.
func readShippedTemplate(t *testing.T) string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(packageDir, "..", "..", "..", "deploy", "v2", ".env.example"))
	if err != nil {
		t.Fatalf("read shipped .env.example: %v", err)
	}
	return string(raw)
}

// homeAddress is the address on this computer of a CYFR on port, whatever its
// tunnel key.
func homeAddress(_ string, port int) (string, error) {
	if port == 80 {
		return strings.TrimSuffix(testPrivateAt, ":"), nil
	}
	return testPrivateAt + strconv.Itoa(port), nil
}

// localContextIs fails where cyfr wrote a file of the person's own: it keeps
// no context.
func localContextIs(t *testing.T, _ string) {
	t.Helper()
	home, err := os.UserHomeDir()
	if err != nil {
		t.Fatal(err)
	}
	if entries, err := os.ReadDir(filepath.Join(home, ".cyfr")); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("cyfr wrote %v in the person's own .cyfr (%v)", entries, err)
	}
}

// neverStarted is how a change of how a CYFR that never started is reached
// ends.
func neverStarted(*testing.T, string) string {
	return "Next: cyfr up, which prints the link that sets up its first person.\n"
}

// anotherCYFRs are the fixed networks of a CYFR, by their names.
var anotherCYFRs = [][2]string{{"default", "172.16.241.128/25"}, {"locus", "172.16.241.0/25"}}

// misfit gives the scenario's configuration something no snapshot is put back
// into, and answers what the refusal names.
func (r *restoreScenario) misfit() string {
	r.setService("volumes", []map[string]any{{"type": "bind", "source": filepath.Join(r.project, "elsewhere"), "target": access.HomeFolder}})
	return "another folder at " + access.HomeFolder
}

// afterRestore is what a restore ends on.
const afterRestore = "Once CYFR runs, everyone signs in again. Their pages say what there is to set up anew, and an administrator's lists who is admitted: someone removed since the snapshot is admitted again until removed anew.\n"

// proxyLimit is what cyfr says of a proxy on this machine at 127.0.0.1:4001.
const proxyLimit = "A stated limit: every program on this machine that can connect to 127.0.0.1:4001 counts as your proxy, and CYFR believes it about who is calling, which it counts tries by. Everyone still has to sign in.\n"

// dockerless are commands that ask nothing of Docker.
var dockerless = [][]string{{"apparmor-profile"}, {"internal", "docker-run"}}

// refusedLines are command lines of this cyfr's alone that are refused before
// CYFR's folder is looked for.
var refusedLines = []refusedLine{
	{[]string{"setup-link", "now"}, `unknown command "now" for "cyfr setup-link"`},
}

// shellLines are command lines of this cyfr's alone that a second run takes as
// the first had them.
var shellLines = [][]string{{"setup-link", "--yes"}}

// settingsWritten fails unless env is the .env a first run wrote.
func settingsWritten(t *testing.T, env string) {
	t.Helper()
	if id, _ := parseEnvFile(env).value(instanceIDVar); len(id) != 16 {
		t.Fatal("the folder entered has no CYFR's id")
	}
	if token, ok := parseEnvFile(env).value(setupTokenVar); ok {
		t.Fatalf(".env holds a setup token, %q", token)
	}
}

// templateKeys are the settings the shipped template assigns empty for a first
// run to write.
var templateKeys = []string{instanceIDVar, link.KeyVar, link.PublicVar, link.SecretVar, backendsKeyVar, workerRootVar, serviceKeyVar, buildsKeyVar, appArmorEnv}

// firstStart is what the engine's stand-in runs, under the selection given,
// between the stack's check and the start of a CYFR no one is set up on: its
// setup link's making, with nobody serving it.
func firstStart(string) []string {
	return []string{mintCall}
}

// homeAnswers is what the real engine's stand-ins answer a call that asks of
// the home itself, ok false for every other: it is open, and its folders are
// written, a database among them.
func homeAnswers(c access.Call) (access.Result, bool) {
	line := strings.Join(c.Args, " ")
	switch {
	case strings.Contains(line, " admin roster "):
		return access.Result{Stdout: []byte(`CYFR_ROSTER={"state":"open","slots":[]}` + "\n")}, true
	case strings.HasPrefix(line, "run ") && strings.Contains(line, "target=/place "):
		return access.Result{}, true
	}
	return access.Result{}, false
}

// privateStart is how the address on this computer of any CYFR starts.
const privateStart = "http://localhost:"

// forgetSetup ends what one run of cyfr knows of the setup link it made.
func forgetSetup(t *testing.T) {
	setupMinted = ""
	t.Cleanup(func() { setupMinted = "" })
}

// saysWhoIsSetUp is whether a running CYFR says whether anyone is set up on it.
const saysWhoIsSetUp = false

// readsBeforeStop is how many reads through the stack a snapshot takes before
// the stop: the three that place what a home and its teller cannot be without,
// the look for names no restore writes back, and the room's two measures.
const readsBeforeStop = 6

// composedSecret is the .env line of a secret of the stack's own.
const composedSecret = "CYFR_LOCUS_BACKENDS_KEY=" + keyBase + "\n"

// firstRuns are the ways a first run is asked for.
var firstRuns = [][]string{{"up", "--no-pull"}}

// buildsLocus has the scenario's compose file build Locus's image, as a
// person's own may.
func (s *updateScenario) buildsLocus() {
	s.t.Helper()
	const pulled = "    image: ghcr.io/cyfrworks/cyfr-locus:latest\n"
	built := strings.ReplaceAll(string(s.compose), pulled, pulled+"    build: ./locus\n")
	if built == string(s.compose) {
		s.t.Fatal("the scenario's stack runs no " + pulled)
	}
	s.edit("docker-compose.yml", built)
}

// cyfrServices are the services of the scenario's stack that run CYFR's image.
var cyfrServices = []string{access.CyfrService, "teller"}

// localKeys are the .env lines of a folder's CYFR on this computer that name
// what is its own beside its home (testHomeLine): none.
func localKeys() string { return "" }

// testHomeLine is the .env line that names a server's home.
const testHomeLine = "CYFR_INSTANCE_ID=" + servedHome + "\n"

// servedHome is the home Docker says a container was made for.
const servedHome = "scenarioscenario"

// handedSetup has the setup token testToken be this program's to offer, as
// after a run of setup here that had the home servedHome make it.
func handedSetup(t *testing.T) {
	keepSetup(workMessage{Look: &folderLook{Bound: localBound{Home: servedHome}, Token: testToken}})
	t.Cleanup(func() { made.home, made.token, made.to = "", "", nil })
}

// tokenWork is the reading by which a first hello finds the setup token.
const tokenWork = workLook

// ownWork are the asks of setup's work this build alone has: none.
func ownWork(*testing.T) [][]string { return nil }

// screenToken is the .env line of the setup token of the screen tests' folder:
// none is kept there.
const screenToken = ""

// storageFiles are the files without which no snapshot of the home stands, by
// their names in its archive.
var storageFiles = map[string]string{storageAt + "/home.db": sqliteBytes, storageAt + "/home.json": scenarioDescription}

// barless is the shipped compose file with no bar for cyfrd, the one variable
// its service reads.
func barless(t *testing.T) string {
	t.Helper()
	compose := string(shippedCompose(t))
	const bar = "    environment:\n      - CYFR_RESTORE_INCOMPLETE=${CYFR_RESTORE_INCOMPLETE:-}\n"
	if strings.Count(compose, bar) != 1 {
		t.Fatal("deploy/v2/docker-compose.yml no longer gives cyfrd the bar alone")
	}
	return strings.Replace(compose, bar, "", 1)
}
