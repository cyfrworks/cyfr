// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"crypto/md5"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/release"
	"github.com/cyfr/codex/internal/scaffold"
	"github.com/cyfr/codex/internal/version"
)

// ---- the update ceremony, against a fake docker ---------------------------

// fakeDocker stands in for docker on PATH. It appends each invocation's
// argv to $FAKE_DOCKER_DIR/log, noting for every `-e NAME` whether NAME was
// in its environment (never the value) and whether it runs in a process
// group of its own; it appends the compose file's hash and the count of
// complete snapshots at the call to state. It answers each call from the
// scenario's files: <key>.out on stdout and <key>.exit as its status;
// <key>.edit is appended to docker-compose.yml, as an edit made while the
// update runs; the schema read finds the running cyfr from cyfrps.* and
// answers from schema.*, through it or offline; the list of a project's
// networks answers from network-ls-<project>.*, a line of id and compose
// network name each, the containers attached to network id from
// network-ours-<id>.* (this project's) and network-all-<id>.*, and its
// removal from network-rm-<id>.*; an `up -d --no-deps`, the start of the
// services beside the head's, answers from up-no-deps.*; the listing of
// the containers by folder and project answers from projects.*, and by folder
// alone from working-dir.*; the listing of
// the link service's volume answers from link-volume.*, every other
// volume call from volume.*; <key>.signal
// sends SIGTERM to the updating process first and <key>.block waits for
// <key>.release. eval.live answers that many live reads first.
const fakeDocker = `#!/bin/bash
d="$FAKE_DOCKER_DIR"
note=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  if [ "${args[i]}" = -e ]; then
    name="${args[i+1]}"
    case "$name" in
      *=*) ;;
      *) if [ -n "${!name+x}" ]; then note+=" {env $name set}"; else note+=" {env $name unset}"; fi ;;
    esac
  fi
done
# The group from /proc/$$/stat where there is one, read by the shell
# itself, and from ps where there is none (macOS): ps reads every process
# on the machine, and cost most of a call. An empty answer reads as a
# shared group, so a failed lookup never passes the check.
pgrp=
if [ -r /proc/$$/stat ]; then read -r _ _ _ _ pgrp _ < /proc/$$/stat; else pgrp="$(ps -o pgid= -p $$ 2>/dev/null)"; fi
pgrp="${pgrp//[[:space:]]/}"
[ "$pgrp" = "$$" ] || note+=" {shared process group}"
[ -t 1 ] && note+=" {terminal}"
printf '%s%s\n' "$*" "$note" >> "$d/log"
# digest sets sum to the bare hex digest of the file $1, empty where there
# is none: md5sum where it exists, BSD md5 otherwise. It and the rest set
# variables and read files in this shell, so a call begins no program but
# md5sum.
digest() {
  sum=
  [ -f "$1" ] || return 0
  if command -v md5sum >/dev/null; then sum="$(md5sum < "$1")"; sum="${sum:0:32}"; else sum="$(md5 -q < "$1")"; fi
}
# put writes the file $1 out as cat does, read by this shell.
put() { local text; IFS= read -r -d '' text < "$1"; printf '%s' "$text"; }
answer() {
  digest docker-compose.yml
  shopt -s nullglob
  snapshots=(backups/*/snapshot.json)
  shopt -u nullglob
  printf '%s %s %s\n' "$1" "$sum" "${#snapshots[@]}" >> "$d/state"
  [ -f "$d/$1.edit" ] && put "$d/$1.edit" >> docker-compose.yml
  [ -f "$d/$1.signal" ] && kill -TERM "$PPID"
  if [ -f "$d/$1.block" ]; then while [ ! -f "$d/$1.release" ]; do sleep 0.02; done; fi
  [ -f "$d/$1.out" ] && put "$d/$1.out"
  [ -f "$d/$1.err" ] && put "$d/$1.err" >&2
  status=0
  [ -f "$d/$1.exit" ] && read -r status < "$d/$1.exit"
  exit "${status:-0}"
}
if [ "$1" = compose ]; then
  shift
  while [ "$1" = -p ] || [ "$1" = -f ] || [ "$1" = --project-directory ] || [ "$1" = --profile ]; do shift 2; done
  sub="$1"
  shift
  case "$sub" in
    exec)
      # What is told by standard input is kept, a line for each call.
      case "$*" in *" link-moves "*) IFS= read -r told; printf '%s\n' "$told" >> "$d/told" ;; esac
      answer rpc ;;
    stop) answer "stop-${1:-all}" ;;
    up) case "$*" in *--no-deps*) answer up-no-deps ;; *) answer up ;; esac ;;
    ps) case "$*" in *--format*) answer stack ;; *) answer ps ;; esac ;;
    config) case "$*" in *--services*) answer services ;; *) answer config ;; esac ;;
    run)
      case "$*" in *" link region") answer link-region ;; esac
      n="$(cat "$d/eval.live" 2>/dev/null || echo 0)"
      if [ "$n" -gt 0 ]; then
        echo $((n - 1)) > "$d/eval.live"
        cat "$d/eval-live.out"
        exit 0
      fi
      answer eval ;;
    *) answer "$sub" ;;
  esac
fi
case "$1" in
  inspect) answer inspect ;;
  volume) case "$*" in *compose.volume=*) answer link-volume ;; *) answer volume ;; esac ;;
  network)
    last="${@: -1}"
    case "$2" in
      ls) answer "network-ls-${last##*=}" ;;
      inspect) answer network-inspect ;;
      rm) answer "network-rm-$3" ;;
    esac ;;
  ps)
    case "$*" in
      *'.Label "com.docker.compose.service"'*) last="${@: -1}"; answer "containers-${last##*=}" ;;
      *'.Label "com.docker.compose.project"'*) answer projects ;;
      *'.Label "com.docker.compose.project.working_dir"'*) answer working-dir ;;
      *network=*)
        n="$*"
        n="${n##*network=}"
        n="${n%% *}"
        case "$*" in *compose.project=*) answer "network-ours-$n" ;; *) answer "network-all-$n" ;; esac ;;
      *) answer cyfrps ;;
    esac ;;
  rm) answer rm ;;
  image)
    # An image named in image.absent is not on this machine.
    if [ -f "$d/image.absent" ] && grep -qxF -- "${@: -1}" "$d/image.absent"; then exit 1; fi ;;
  logs) answer container-logs ;;
  exec)
    case " $* " in
      *" cyfr-locus wall "*) answer wall ;;
      *) answer schema ;;
    esac ;;
  pull)
    if [ -f "$d/pull.fail" ] && [[ "$2" == *"$(cat "$d/pull.fail")"* ]]; then exit 1; fi
    answer pull ;;
  run)
    case "$*" in
      *CYFR_SCHEMA*|*" admin schema") answer schema ;;
      *" admin setup-link "*) answer setup-link ;;
    esac ;;
esac
exit 0
`

const (
	testVersion = "0.9.0"
	// testSchemaContainer names the scenarios' offline read's container.
	testSchemaContainer = "cyfr-schema-read-test"
	keyBase             = "kb-secret-0123456789abcdef"
	keyring             = `{"keys":[{"id":"k1","key":"keyring-secret-value"}]}`
)

var (
	digestCyfr      = "sha256:" + strings.Repeat("a", 64)
	digestLocus     = "sha256:" + strings.Repeat("b", 64)
	digestCaddy     = "sha256:" + strings.Repeat("c", 64)
	digestTailscale = "sha256:" + strings.Repeat("d", 64)
	digestHostd     = "sha256:" + strings.Repeat("e", 64)
	takenAt         = time.Date(2026, 10, 16, 12, 0, 0, 0, time.UTC)
	// schemaRelease is the release's schema fingerprint, which the
	// scenarios' running cyfr answers too; schemaOther is another schema's.
	schemaRelease = strings.Repeat("5e", 32)
	schemaOther   = strings.Repeat("a0", 32)
	testImages    = release.Images{Cyfr: digestCyfr, CyfrEnterprise: digestHostd, CyfrLocus: digestLocus, Caddy: digestCaddy, Tailscale: digestTailscale}
)

// updateScenario is one update's project directory, fake docker and fake
// engine.
type updateScenario struct {
	t        *testing.T
	project  string
	fake     string
	compose  []byte
	engine   *fakeStack
	scaffold int
	// scaffoldFail names the scaffold file whose write fails, the files
	// before it written.
	scaffoldFail string
	// examples are the .env.example each release's scaffold ships, by
	// version; a release with none ships none.
	examples map[string]string
	// composes are the docker-compose.yml each release's scaffold ships,
	// by version; a release with none ships the repository's.
	composes map[string]string
	// caddyfiles are the Caddyfile each release's scaffold ships, by
	// version: theCaddyfile for a release with none, and none for "".
	caddyfiles map[string]string
	// onScaffold runs before the scaffold is written, as the switch begins.
	onScaffold func()
}

// The scaffold files the scenarios' release manages: two the project
// holds before the update, at oldScaffold, and one the update creates.
var (
	newScaffold = []struct{ name, content string }{
		{"keeper.seccomp.json", `{"defaultAction":"SCMP_ACT_ERRNO","release":"0.9.0"}` + "\n"},
		{aGuide, "# Configuration 0.9.0\n"},
		{"wit/cyfr/added.wit", "package cyfr:added;\n"},
	}
	oldScaffold = map[string]string{
		"keeper.seccomp.json": `{"defaultAction":"SCMP_ACT_ERRNO","release":"0.8.0"}` + "\n",
		aGuide:                "# Configuration 0.8.0\n",
	}
)

// theCaddyfile is the Caddyfile the scenarios' releases ship and a CYFR of one has.
const theCaddyfile = "{$CYFR_HOST:localhost} {\n\treverse_proxy unix//run/cyfr-edge/http.sock\n}\n"

// fakeScaffold is the scenarios' scaffold of release v: Write writes
// newScaffold into the project for real, logging SCAFFOLD WRITE, and File
// answers the .env.example the scenario gives v.
type fakeScaffold struct {
	s *updateScenario
	v string
}

func (f fakeScaffold) File(name string) ([]byte, bool) {
	if name == "docker-compose.yml" {
		if compose, ok := f.s.composes[f.v]; ok {
			return []byte(compose), true
		}
		return shippedCompose(f.s.t), true
	}
	if name == "Caddyfile" {
		if caddy, ok := f.s.caddyfiles[f.v]; ok {
			return []byte(caddy), caddy != ""
		}
		return []byte(theCaddyfile), true
	}
	if slices.Contains(scaffold.SeccompProfiles, name) {
		return []byte("{}\n"), true
	}
	example, ok := f.s.examples[f.v]
	if name != ".env.example" || !ok {
		return nil, false
	}
	return []byte(example), true
}

func (f fakeScaffold) Managed() []string {
	var names []string
	for _, file := range newScaffold {
		names = append(names, file.name)
	}
	return names
}

func (f fakeScaffold) Check() error { return nil }

func (f fakeScaffold) Write(overwriteManaged bool) error {
	f.s.logLine("SCAFFOLD WRITE")
	if f.s.onScaffold != nil {
		f.s.onScaffold()
	}
	for _, file := range newScaffold {
		if file.name == f.s.scaffoldFail {
			return errors.New("no space left on device")
		}
		if err := os.MkdirAll(filepath.Dir(filepath.Join(f.s.project, file.name)), 0755); err != nil {
			return err
		}
		if err := os.WriteFile(filepath.Join(f.s.project, file.name), []byte(file.content), 0644); err != nil {
			return err
		}
	}
	return nil
}

// logLine appends line to the fake docker's log.
func (s *updateScenario) logLine(line string) {
	f, err := os.OpenFile(filepath.Join(s.fake, "log"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0644)
	if err != nil {
		s.t.Fatal(err)
	}
	fmt.Fprintln(f, line)
	if err := f.Close(); err != nil {
		s.t.Fatal(err)
	}
}

// namedFolder has dir be CYFR's folder, named and the working directory, as every command
// that acts on it has it.
func namedFolder(t *testing.T, dir string) {
	t.Helper()
	t.Chdir(dir)
	t.Setenv(folderVar, dir)
}

// newUpdateScenario makes a project directory holding compose, a SQLite
// cell's data and its .env, and a fake docker answering a running stack of
// every service with an empty offline roster.
func newUpdateScenario(t *testing.T, compose []byte, env map[string]string) *updateScenario {
	s := &updateScenario{t: t, project: t.TempDir(), fake: t.TempDir(), compose: compose}
	namedFolder(t, s.project)
	write := func(path, data string, mode os.FileMode) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(path), 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(data), mode); err != nil {
			t.Fatal(err)
		}
	}
	write(".env", scenarioEnv, 0600)
	write("docker-compose.yml", string(compose), 0640)
	write("Caddyfile", theCaddyfile, 0644)
	// Set apart from the umask, so the switch is seen to keep the mode.
	if err := os.Chmod("docker-compose.yml", 0640); err != nil {
		t.Fatal(err)
	}
	scenarioData(write)
	for name, content := range oldScaffold {
		write(name, content, 0644)
	}
	write(filepath.Join(s.fake, "docker"), fakeDocker, 0755)
	t.Setenv("PATH", s.fake+string(os.PathListSeparator)+os.Getenv("PATH"))
	t.Setenv("FAKE_DOCKER_DIR", s.fake)
	// Every container cyfr starts outside compose runs under the core
	// limit of 1 (access.ContainerRun): a scenario fails on a run that
	// lacks it, whichever of cyfr's runs it is.
	t.Cleanup(func() {
		for _, call := range s.dockerLog() {
			if strings.HasPrefix(call, "run ") && !strings.Contains(call, " --ulimit core=1:1 ") {
				t.Errorf("a container ran without the core limit of 1: docker %s", call)
			}
		}
	})
	s.engine = useFakeEngine(t)
	saved := profiles
	t.Cleanup(func() { profiles = saved })
	profiles = strings.Join(composePrefixArgs(projectName(s.project), scenarioHead), " ") + " "

	config, _ := json.Marshal(scenarioConfig(s, env))
	s.answer("config.out", string(config))
	s.answer("ps.out", "locus-guard\n"+access.CyfrService+"\ncaddy\ntailscale\nlocus\nsidecar\n")
	s.answer("rpc.out", "warming up\nCYFR_ROSTER="+`{"owners":["o1"],"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@abc","owner":"o1","release":"0.8.0","lease_until":"2026-10-16T12:00:10Z"}]}`+"\n")
	s.answer("eval.out", "booting\nCYFR_LIVE_SLOTS="+`{"release":"0.8.0","slots":[]}`+"\n")
	s.answer("eval-live.out", "CYFR_LIVE_SLOTS="+`{"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@abc","owner":"o1","release":"0.8.0","lease_until":"2026-10-16T12:00:10Z"}]}`+"\n")
	s.answer("cyfrps.out", "c0ffee\n")
	s.answer("services.out", strings.Join(stackServices, "\n")+"\n")
	s.stackAnswer(nil)
	s.answer("schema.out", "booting\nCYFR_SCHEMA="+schemaRelease+"\nCYFR_RELEASE=0.8.0\n")

	savedVersion, savedFetch, savedScaffold, savedNow := version.Version, fetchManifest, fetchScaffold, updateNow
	savedLatest := latestRelease
	savedWindow, savedPoll := liveSlotsWindow, liveSlotsPoll
	savedName := schemaContainerName
	schemaContainerName = func() string { return testSchemaContainer }
	t.Cleanup(func() {
		schemaContainerName = savedName
		version.Version, fetchManifest, fetchScaffold, updateNow = savedVersion, savedFetch, savedScaffold, savedNow
		latestRelease = savedLatest
		liveSlotsWindow, liveSlotsPoll = savedWindow, savedPoll
	})
	version.Version = testVersion
	latestRelease = func(context.Context) (string, error) { return testVersion, nil }
	fetchManifest = func(ctx context.Context, v string) (*release.Manifest, error) {
		return &release.Manifest{Version: v, Images: testImages, SchemaFingerprint: schemaRelease}, nil
	}
	fetchScaffold = func(_ context.Context, v string) (scaffoldRelease, error) {
		s.scaffold++
		s.logLine("SCAFFOLD FETCH " + v)
		return fakeScaffold{s, v}, nil
	}
	updateNow = func() time.Time { return takenAt }
	liveSlotsWindow, liveSlotsPoll = 400*time.Millisecond, 20*time.Millisecond
	return s
}

// edit writes content at the project path rel.
func (s *updateScenario) edit(rel, content string) {
	s.t.Helper()
	p := filepath.Join(s.project, rel)
	if err := os.MkdirAll(filepath.Dir(p), 0755); err != nil {
		s.t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(content), 0644); err != nil {
		s.t.Fatal(err)
	}
}

// editCyfr changes CYFR's own service of the configuration compose answers.
func (s *updateScenario) editCyfr(edit func(cyfr map[string]any)) {
	s.t.Helper()
	raw, err := os.ReadFile(filepath.Join(s.fake, "config.out"))
	if err != nil {
		s.t.Fatal(err)
	}
	var config map[string]any
	if err := json.Unmarshal(raw, &config); err != nil {
		s.t.Fatal(err)
	}
	edit(config["services"].(map[string]any)[access.CyfrService].(map[string]any))
	if raw, err = json.Marshal(config); err != nil {
		s.t.Fatal(err)
	}
	s.answer("config.out", string(raw))
}

// linkVolume is the scenario's link-state volume as the fake docker keeps
// it: a folder, which the stand-in's runs through the stack mount where a
// call names the volume (parseStackRun).
func (s *updateScenario) linkVolume() string {
	return filepath.Join(s.fake, "volumes", projectName(s.project)+"_"+linkStateVolume)
}

// linkRegion gives the scenario a link-state volume holding the link
// service's region file with content, or no file when content is empty.
func (s *updateScenario) linkRegion(content string) {
	s.t.Helper()
	if err := os.MkdirAll(s.linkVolume(), 0700); err != nil {
		s.t.Fatal(err)
	}
	s.answer("link-volume.out", filepath.Base(s.linkVolume())+"\n")
	if content == "" {
		return
	}
	if err := os.WriteFile(filepath.Join(s.linkVolume(), filepath.Base(link.RegionFile)), []byte(content), 0600); err != nil {
		s.t.Fatal(err)
	}
}

func (s *updateScenario) answer(name, content string) {
	s.t.Helper()
	if err := os.WriteFile(filepath.Join(s.fake, name), []byte(content), 0644); err != nil {
		s.t.Fatal(err)
	}
}

// signalDuring has the stand-in's step key send SIGTERM to the update and
// answer only once ctx, the update's signal context, has heard it, so the
// signal lands in that step and no later one. The signal reaches ctx
// through the runtime's signal goroutine and the context's own, which the
// scheduler runs when it will: a step that answered at once could be past
// the update's look at ctx before they ran. The release after ten seconds
// only ends a stand-in whose signal never arrived; the test says so. The
// test's end waits for the release, which its own stop of ctx brings, so
// nothing writes to the scenario's folder once it is gone.
func (s *updateScenario) signalDuring(ctx context.Context, key string) {
	s.t.Helper()
	s.answer(key+".signal", "")
	s.answer(key+".block", "")
	released := make(chan struct{})
	s.t.Cleanup(func() { <-released })
	go func() {
		defer close(released)
		select {
		case <-ctx.Done():
		case <-time.After(10 * time.Second):
		}
		if err := os.WriteFile(filepath.Join(s.fake, key+".release"), nil, 0644); err != nil {
			s.t.Error(err)
		}
	}()
}

// stackAnswer sets the started stack's containers, as `docker compose ps
// --format json` writes them, one line each: every service of
// stackServices running and healthy, but those states names, each as
// "state" or "state/health".
func (s *updateScenario) stackAnswer(states map[string]string) {
	s.t.Helper()
	var lines []string
	for _, svc := range stackServices {
		state, health := "running", "healthy"
		if given, ok := states[svc]; ok {
			state, health, _ = strings.Cut(given, "/")
		}
		line, _ := json.Marshal(map[string]string{"Name": "p-" + svc + "-1", "Service": svc, "State": state, "Health": health})
		lines = append(lines, string(line))
	}
	s.answer("stack.out", strings.Join(lines, "\n")+"\n")
}

// homeStep is `cyfr update`'s home step, the change confirmed.
func homeStep(ctx context.Context, out, errOut io.Writer) error {
	return runHomeUpdate(ctx, out, errOut, updateOptions{yes: true})
}

// run runs `cyfr update` and answers its error and its output; the lock is
// released after it and no docker child shared cyfr's process group.
func (s *updateScenario) run(ctx context.Context) (string, error) {
	s.t.Helper()
	var out bytes.Buffer
	err := homeStep(ctx, &out, &out)
	if holder := s.engine.held(); holder != "" {
		s.t.Errorf("the lock is still held, by %s", holder)
	}
	for _, line := range s.log() {
		if strings.Contains(line, "{shared process group}") {
			s.t.Errorf("a docker child ran in cyfr's process group: %s", line)
		}
	}
	return out.String(), err
}

// log answers the fake docker's invocations, one per line.
func (s *updateScenario) log() []string {
	data, err := os.ReadFile(filepath.Join(s.fake, "log"))
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		s.t.Fatal(err)
	}
	return strings.Split(strings.TrimSuffix(string(data), "\n"), "\n")
}

// md5Hex is data's md5, as the fake docker records a compose file's.
func md5Hex(data []byte) string { return fmt.Sprintf("%x", md5.Sum(data)) }

// dockerLog is the log's docker calls alone, the engine's left out; nil
// when docker never ran.
func (s *updateScenario) dockerLog() []string {
	var calls []string
	for _, line := range s.log() {
		if !strings.HasPrefix(line, "ENGINE ") {
			calls = append(calls, line)
		}
	}
	return calls
}

// hasCall reports whether the log holds a call starting with prefix.
func (s *updateScenario) hasCall(prefix string) bool {
	return slices.ContainsFunc(s.log(), func(line string) bool { return strings.HasPrefix(line, prefix) })
}

// composeUnchanged fails unless docker-compose.yml is the scenario's bytes.
func (s *updateScenario) composeUnchanged() {
	s.t.Helper()
	if got, err := os.ReadFile(filepath.Join(s.project, "docker-compose.yml")); err != nil || !bytes.Equal(got, s.compose) {
		s.t.Errorf("docker-compose.yml changed (error %v)", err)
	}
}

// noBackups fails if the update made a backups directory.
func (s *updateScenario) noBackups() {
	s.t.Helper()
	if _, err := os.Lstat(filepath.Join(s.project, "backups")); !errors.Is(err, fs.ErrNotExist) {
		s.t.Errorf("the update made backups/ (%v)", err)
	}
}

func (s *updateScenario) snapshotDir() string {
	return filepath.Join(s.project, "backups", "20261016T120000Z")
}

// nothingStopped fails if any service was stopped, started or brought up.
func (s *updateScenario) nothingStopped() {
	s.t.Helper()
	for _, sub := range []string{profiles + "stop", profiles + "start", profiles + "up", "ENGINE start", "ENGINE stop"} {
		if s.hasCall(sub) {
			s.t.Errorf("the update ran %q:\n%s", sub, strings.Join(s.log(), "\n"))
		}
	}
}

// switched spells compose with every managed image line as the switch
// writes it: cyfr and cyfr-locus at the version and digest, the bundled
// Caddy and Tailscale at their own tags and the digest; every other line as
// it is.
func switched(compose []byte) []byte {
	lines := strings.SplitAfter(string(compose), "\n")
	for i, line := range lines {
		indent, value, ok := strings.Cut(line, "image: ")
		if !ok || strings.TrimSpace(indent) != "" {
			continue
		}
		value = strings.TrimRight(value, "\n")
		switch {
		case strings.HasPrefix(value, "ghcr.io/cyfrworks/cyfr:"):
			value = "ghcr.io/cyfrworks/cyfr:" + testVersion + "@" + digestCyfr
		case strings.HasPrefix(value, "ghcr.io/cyfrworks/cyfr-locus:"):
			value = "ghcr.io/cyfrworks/cyfr-locus:" + testVersion + "@" + digestLocus
		case strings.HasPrefix(value, "caddy:"):
			tag, _, _ := strings.Cut(strings.TrimPrefix(value, "caddy:"), "@")
			value = "caddy:" + tag + "@" + digestCaddy
		case strings.HasPrefix(value, "tailscale/tailscale:"):
			tag, _, _ := strings.Cut(strings.TrimPrefix(value, "tailscale/tailscale:"), "@")
			value = "tailscale/tailscale:" + tag + "@" + digestTailscale
		}
		lines[i] = indent + "image: " + value + "\n"
	}
	return []byte(strings.Join(lines, ""))
}

// scenarioHead is the access head scenarioEnv holds.
var scenarioHead = access.Head{Browser: access.BrowserDomain, Host: "cyfr.example.com", PublicURL: "https://cyfr.example.com", Port: 4000, Profiles: []string{"domain"}}

// profiles is the engine's compose selection for the scenario's head and
// project, as the fake docker logs it (newUpdateScenario sets it).
var profiles string

// started is the engine's start, as the fake engine logs it and the fake
// docker logs the compose call it runs.
func started(cause string) []string {
	return []string{"ENGINE start " + cause, profiles + "up -d"}
}

// backup runs `cyfr backup` in the scenario's project, and fails if the
// lock is still held afterwards.
func (s *updateScenario) backup() (string, error) {
	s.t.Helper()
	var out bytes.Buffer
	err := runBackup(context.Background(), &out, &out)
	if holder := s.engine.held(); holder != "" {
		s.t.Errorf("the lock is still held, by %s", holder)
	}
	return out.String(), err
}

// at answers the index of the first log line starting with prefix, -1 when
// none does.
func at(log []string, prefix string) int {
	return slices.IndexFunc(log, func(line string) bool { return strings.HasPrefix(line, prefix) })
}

// folderOf is every entry under dir by its path there: a file's bytes, a
// link as "-> " and its target, a directory empty; nil where dir is not
// there.
func folderOf(t *testing.T, dir string) map[string]string {
	t.Helper()
	if _, err := os.Lstat(dir); errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	got := map[string]string{}
	err := filepath.WalkDir(dir, func(p string, d fs.DirEntry, err error) error {
		if err != nil || p == dir {
			return err
		}
		rel, _ := filepath.Rel(dir, p)
		switch {
		case d.IsDir():
			got[filepath.ToSlash(rel)] = ""
		case d.Type()&fs.ModeSymlink != 0:
			link, _ := os.Readlink(p)
			got[filepath.ToSlash(rel)] = "-> " + link
		default:
			data, _ := os.ReadFile(p)
			got[filepath.ToSlash(rel)] = string(data)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return got
}

// restoreScenario is an update scenario whose update has taken a snapshot,
// with the fake docker swapped for restoreFakeDocker and its log cleared.
type restoreScenario struct {
	*updateScenario
	dir string
	// env is .env as the snapshot holds it, and live as the update left it
	// in the project, the release's AppArmor profile named.
	env, live []byte
}

// newRestoreScenario runs `cyfr update` over a SQLite cell, prepare given
// the scenario first to shape it, and answers the scenario with the
// snapshot taken and every docker call of the update forgotten.
func newRestoreScenario(t *testing.T, compose []byte, env map[string]string, prepare func(*updateScenario)) *restoreScenario {
	s := newUpdateScenario(t, compose, env)
	// Both releases ship the scenario's compose file, so the update leaves
	// it switched as the restore's cases hold it.
	s.composes = map[string]string{"0.8.0": string(compose), testVersion: string(compose)}
	for name, data := range map[string]string{databaseAt: sqliteBytes, databaseAt + "-wal": "sqlite-wal"} {
		if err := os.WriteFile(filepath.Join(s.project, name), []byte(data), 0644); err != nil {
			t.Fatal(err)
		}
	}
	s.answer("eval.db", databaseAt)
	if prepare != nil {
		prepare(s)
	}
	// The Caddyfile the scenario starts with is its release's own, which the
	// update asks nothing about.
	if data, err := os.ReadFile(filepath.Join(s.project, "Caddyfile")); err == nil {
		s.caddyfiles = map[string]string{"0.8.0": string(data)}
	}
	if out, err := s.run(context.Background()); err != nil {
		t.Fatalf("update: %v\n%s", err, out)
	}
	r := &restoreScenario{updateScenario: s, dir: s.snapshotDir()}
	var err error
	if r.env, err = os.ReadFile(filepath.Join(r.dir, ".env")); err != nil {
		t.Fatal(err)
	}
	if r.live, err = os.ReadFile(filepath.Join(s.project, ".env")); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(s.fake, "docker"), []byte(restoreFakeDocker), 0755); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"log", "state"} {
		if err := os.Remove(filepath.Join(s.fake, name)); err != nil {
			t.Fatal(err)
		}
	}
	s.answer("mark.out", "starting the repo\n"+testMarked)
	return r
}

// restore runs `cyfr restore` of the scenario's snapshot; the lock is
// released after it and no docker child shared cyfr's process group.
func (r *restoreScenario) restore(start bool) (string, error) {
	r.t.Helper()
	var out bytes.Buffer
	err := runRestore(context.Background(), r.dir, start, &out, &out)
	if holder := r.engine.held(); holder != "" {
		r.t.Errorf("the lock is still held, by %s", holder)
	}
	for _, line := range r.log() {
		if strings.Contains(line, "{shared process group}") {
			r.t.Errorf("a docker child ran in cyfr's process group: %s", line)
		}
	}
	return out.String(), err
}

// read answers the bytes at path, "<absent>" when there are none.
func read(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if errors.Is(err, fs.ErrNotExist) {
		return "<absent>"
	}
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

// stoppedUndeclared fails unless the restore stopped every running service and
// neither declared the restore nor started anything.
func (r *restoreScenario) stoppedUndeclared() {
	r.t.Helper()
	log := r.log()
	for _, svc := range []string{"caddy", access.CyfrService, "locus-guard"} {
		if !slices.Contains(log, profiles+"stop "+svc) {
			r.t.Errorf("the restore did not stop %s:\n%s", svc, strings.Join(log, "\n"))
		}
	}
	for _, line := range log {
		if strings.Contains(line, testMark) || strings.Contains(line, " up ") || strings.HasPrefix(line, "ENGINE start") || strings.HasPrefix(line, "ENGINE forget-join") {
			r.t.Errorf("the restore ran %q", line)
		}
	}
}

// configAsBefore fails unless docker-compose.yml and .env hold before.
func (r *restoreScenario) configAsBefore(compose, env string) {
	r.t.Helper()
	if got := read(r.t, filepath.Join(r.project, "docker-compose.yml")); got != compose {
		r.t.Errorf("docker-compose.yml is not as it was before the restore")
	}
	if got := read(r.t, filepath.Join(r.project, ".env")); got != env {
		r.t.Errorf(".env holds %q, want it as it was, %q", got, env)
	}
}

// restoreFakeDocker is fakeDocker with the two offline evals told apart:
// the declaration answers from mark.*, the check of the home from check.*, once
// check.held says no more that another process has it, a
// container's own log from container-logs.*, the live read as fakeDocker's eval
// once it has opened the database (eval.db names its host path): one
// that is there and is not a SQLite file fails it;
// an image's inspection answers from image.*; <key>.kill kills the calling process with SIGKILL, as a
// crash would. A network's read and removal answer as fakeDocker's do. A
// call naming the compose file in the restore's own copy sees that file, every other
// docker-compose.yml. With compose.profiles, a compose run refuses, as
// compose does, a seccomp profile its file names that the project lacks.
// A one-off run of the link service with sh runs its script for real, on
// the project's link-state volume as the scenario keeps it
// (volumes/<project>_link-state, made as compose makes a volume that is
// not there) in the place of the container path it names, unless
// link-write.exit fails it first, and answers from link-write.*. That volume is
// listed where it is there. A
// configuration read of docker-compose.yml answers from config-project.*
// when config-project.out is there, as the project's compose can give what
// the snapshot's does not.
const restoreFakeDocker = `#!/bin/bash
d="$FAKE_DOCKER_DIR"
file=docker-compose.yml
note=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  if [ "${args[i]}" = -e ]; then
    name="${args[i+1]}"
    case "$name" in
      *=*) ;;
      *) if [ -n "${!name+x}" ]; then note+=" {env $name set}"; else note+=" {env $name unset}"; fi ;;
    esac
  fi
done
# The group from /proc/$$/stat where there is one, read by the shell
# itself, and from ps where there is none (macOS): ps reads every process
# on the machine, and cost most of a call. An empty answer reads as a
# shared group, so a failed lookup never passes the check.
pgrp=
if [ -r /proc/$$/stat ]; then read -r _ _ _ _ pgrp _ < /proc/$$/stat; else pgrp="$(ps -o pgid= -p $$ 2>/dev/null)"; fi
pgrp="${pgrp//[[:space:]]/}"
[ "$pgrp" = "$$" ] || note+=" {shared process group}"
[ -t 1 ] && note+=" {terminal}"
printf '%s%s\n' "$*" "$note" >> "$d/log"
# digest sets sum to the bare hex digest of the file $1, empty where there
# is none: md5sum where it exists, BSD md5 otherwise. It and the rest set
# variables and read files in this shell, so a call begins no program but
# md5sum.
digest() {
  sum=
  [ -f "$1" ] || return 0
  if command -v md5sum >/dev/null; then sum="$(md5sum < "$1")"; sum="${sum:0:32}"; else sum="$(md5 -q < "$1")"; fi
}
# put writes the file $1 out as cat does, read by this shell.
put() { local text; IFS= read -r -d '' text < "$1"; printf '%s' "$text"; }
answer() {
  digest "$file"
  printf '%s %s\n' "$1" "$sum" >> "$d/state"
  if [ -f "$d/$1.kill" ]; then kill -KILL "$PPID"; exit 0; fi
  [ -f "$d/$1.signal" ] && kill -TERM "$PPID"
  [ -f "$d/$1.out" ] && put "$d/$1.out"
  [ -f "$d/$1.err" ] && put "$d/$1.err" >&2
  status=0
  [ -f "$d/$1.exit" ] && read -r status < "$d/$1.exit"
  exit "${status:-0}"
}
if [ "$1" = compose ]; then
  shift
  while [ "$1" = -p ] || [ "$1" = -f ] || [ "$1" = --project-directory ] || [ "$1" = --profile ]; do
    if [ "$1" = -f ]; then case "$2" in */snapshot/compose) file="$2" ;; esac; fi
    if [ "$1" = -p ]; then project="$2"; fi
    shift 2
  done
  sub="$1"
  shift
  case "$sub" in
    exec) answer rpc ;;
    stop) answer "stop-${1:-all}" ;;
    config)
      [ "$file" = docker-compose.yml ] && [ -f "$d/config-project.out" ] && answer config-project
      # compose gives cyfrd the restore's bar, so it reaches the answer as the
      # restore's record says it, or .env where the compose file asks that.
      bar=/dev/null
      case "$(< "$file")" in
        *"path: .cyfr/restore.env"*) bar=.cyfr/restore.env ;;
        *'CYFR_RESTORE_INCOMPLETE=${CYFR_RESTORE_INCOMPLETE:-}'*) bar=.env ;;
      esac
      # The engine's editor writes the bar bare, or single-quoted when it
      # needs quoting.
      v="$(sed -n -e "s/^CYFR_RESTORE_INCOMPLETE='\(.*\)'\$/\1/p" -e "t" -e "s/^CYFR_RESTORE_INCOMPLETE=\([^'].*\)\$/\1/p" "$bar" 2>/dev/null | tail -n 1)"
      if [ -n "$v" ] && [ ! -f "$d/config.nobar" ]; then
        digest "$file"
        printf 'config %s\n' "$sum" >> "$d/state"
        if [ -f "$d/config.kill" ]; then kill -KILL "$PPID"; exit 0; fi
        sed "s|\"environment\":{|\"environment\":{\"CYFR_RESTORE_INCOMPLETE\":\"$v\",|" "$d/config.out"
        [ -f "$d/config.err" ] && cat "$d/config.err" >&2
        exit "$(cat "$d/config.exit" 2>/dev/null || echo 0)"
      fi
      answer config ;;
    run)
      if [ -f "$d/compose.profiles" ]; then
        for p in $(sed -n 's|^ *- seccomp=\./\(.*\)$|\1|p' "$file"); do
          [ -f "$p" ] || { echo "opening seccomp profile (./$p) failed: open $PWD/$p: no such file or directory"; exit 1; }
        done
      fi
      case "$*" in
        *"--entrypoint sh link -c "*)
          if [ ! -f "$d/link-write.exit" ]; then
            volume="$d/volumes/${project}_link-state"
            mkdir -p "$volume"
            path="${@: -2:1}"
            sh -c "${@: -4:1}" sh "$volume/${path##*/}" "${@: -1}" || exit 1
          fi
          answer link-write ;;
      esac
      case "$*" in *mark_restore* | *" admin restore-declare "*) answer mark ;; *" admin check "*)
        n="$(cat "$d/check.held" 2>/dev/null || echo 0)"
        if [ "$n" -gt 0 ]; then
          echo $((n - 1)) > "$d/check.held"
          echo "cyfrd: another process holds this home" >&2
          exit 75
        fi
        answer check ;;
      esac
      # The live read opens the database, as the release does: a file that
      # is not one, an empty one among them, does not answer.
      db="$(cat "$d/eval.db")"
      if [ -f "$db" ] && [ "$(head -c 15 "$db" 2>/dev/null)" != "SQLite format 3" ]; then
        echo "** (RuntimeError) the database could not be read: binary/22 bytes Nothing was changed."
        exit 1
      fi
      n="$(cat "$d/eval.live" 2>/dev/null || echo 0)"
      if [ "$n" -gt 0 ]; then
        echo $((n - 1)) > "$d/eval.live"
        cat "$d/eval-live.out"
        exit 0
      fi
      answer eval ;;
    *) answer "$sub" ;;
  esac
fi
case "$1" in
  network)
    last="${@: -1}"
    case "$2" in
      ls) answer "network-ls-${last##*=}" ;;
      rm) answer "network-rm-$3" ;;
    esac ;;
  ps)
    case "$*" in
      *label=cyfr.restore-write=*) answer writes-left ;;
      *'.Label "com.docker.compose.service"'*) last="${@: -1}"; answer "containers-${last##*=}" ;;
      *network=*)
        n="$*"
        n="${n##*network=}"
        n="${n%% *}"
        case "$*" in *compose.project=*) answer "network-ours-$n" ;; *) answer "network-all-$n" ;; esac ;;
    esac ;;
  rm) answer rm ;;
  volume)
    case "$*" in "volume ls "*compose.volume=*)
      for v in "$d"/volumes/*; do [ ! -d "$v" ] || printf '%s\n' "${v##*/}"; done
      exit 0 ;;
    esac
    answer volume ;;
  image) answer image ;;
  pull) answer pull ;;
  logs) answer container-logs ;;
esac
exit 0
`

const (
	testRestored = "rst_0192f0a1-7c4e-7d2a-9b1e-3f5a6b7c8d9e"
	// testMarked is the declaration in the scenario's one CYFR, as `cyfrd
	// admin restore-declare` prints it, and testDeclared the restore's words
	// for it.
	testMarked   = "CYFR_RESTORE_ID=scenarioscenario:" + testRestored + "\nCYFR_RESTORE_DECLARED=1\n"
	testDeclared = testRestored + " in CYFR scenarioscenario"
	sqliteBytes  = "SQLite format 3\x00main"
	// migratedDatabase is the database as the home holds it after the
	// snapshot.
	migratedDatabase = "SQLite format 3\x00migrated"
	// editedEnv is .env as the home holds it after the snapshot: another
	// line beside the same access settings.
	editedEnv = scenarioEnv + "CYFR_CPU_LIMIT=2\n"
)

// backupScaffold gives the scenario a SQLite database restore recognises,
// managed scaffold files beside its own, and a person's own notes, which are
// no managed file.
func (s *updateScenario) backupScaffold() {
	s.edit(databaseAt, sqliteDatabase)
	s.edit("wit/cyfr/a.wit", "package cyfr:a;\n")
	s.edit("notes/mine.md", "# the person's own\n")
}

// askWith answers the home step's question from answer on a terminal, or
// with no terminal when terminal is false, for the test.
func askWith(t *testing.T, terminal bool, answer io.Reader) {
	t.Helper()
	keepTerminal(t)
	atTerminal(terminal)
	askInput = answer
}

// atTerminal has a person at the terminal that cyfr runs on, or none.
func atTerminal(person bool) {
	personAtTerminal = func() bool { return person }
	drawsAtTerminal, ownTerminal = personAtTerminal, personAtTerminal
}

// keepTerminal puts the terminal and its input back as they are once t ends.
func keepTerminal(t *testing.T) {
	t.Helper()
	person, draws, own, input := personAtTerminal, drawsAtTerminal, ownTerminal, askInput
	t.Cleanup(func() { personAtTerminal, drawsAtTerminal, ownTerminal, askInput = person, draws, own, input })
}

// treeOf is every path under dir with its bytes, mode and owner, so a test
// sees any write, chmod or chown beneath it.
func treeOf(t *testing.T, dir string) map[string]string {
	t.Helper()
	tree := map[string]string{}
	err := filepath.WalkDir(dir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		info, err := os.Lstat(path)
		if err != nil {
			return err
		}
		entry := fmt.Sprintf("%v %v", info.Mode(), fileOwner(info))
		if info.Mode().IsRegular() {
			data, err := os.ReadFile(path)
			if err != nil {
				return err
			}
			entry += " " + md5Hex(data)
		}
		tree[path] = entry
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return tree
}

// requireCompose skips t, naming why, where `docker compose version` fails:
// t asks real Docker Compose how it resolves the files the CLI writes or
// stages. The macOS runner has no Docker; codex-ci.yml's Linux job has it
// and requires every test that calls this to pass.
func requireCompose(t *testing.T) {
	t.Helper()
	if out, err := exec.Command("docker", "compose", "version").CombinedOutput(); err != nil {
		t.Skipf("needs real Docker Compose, and `docker compose version` failed: %v\n%s", err, out)
	}
	// The runs of this binary the test starts keep the product's bounds
	// against real Docker. Here the test keeps the short ones: no test
	// writes a bound once the tests have begun, since a reading is not
	// waited for past its context and one a test left still reads them.
	t.Setenv(realBounds, "1")
}

// stackWrites are the scenario's runs through the stack that write, in
// order, each container's name as NAME.
func (r *restoreScenario) stackWrites() []string {
	var writes []string
	for _, line := range r.namedLog() {
		if strings.HasPrefix(line, "run ") && strings.Contains(line, " --name NAME ") && strings.Contains(line, " --label "+restoreWriteLabel+"=") {
			writes = append(writes, line)
		}
	}
	return writes
}

// barred fails unless the snapshot's restore bars CYFR and 'cyfr up'
// refuses before any docker call.
func (r *restoreScenario) barred() {
	r.t.Helper()
	if snapshot, ok := restoreBarred(filepath.Join(r.project, ".env")); !ok || snapshot != r.dir {
		r.t.Errorf("the bar is of %q (%v), want the restore of %s barred", snapshot, ok, r.dir)
	}
	calls := len(r.log())
	err := upCmd.RunE(upCmd, nil)
	if err == nil || !strings.Contains(err.Error(), "was cut short") || !strings.Contains(err.Error(), "cyfr restore "+r.dir) {
		r.t.Errorf("cyfr up answered %v, want the refusal of an undeclared restore", err)
	}
	// The bar is read under the stack's lock, and nothing is asked or started.
	if got := r.log()[calls:]; len(got) > 1 || len(got) == 1 && got[0] != "ENGINE lock up" {
		r.t.Errorf("cyfr up ran docker on a barred cell: %s", strings.Join(got, "\n"))
	}
}

// setService sets key on CYFR's own service in the scenario's `compose
// config` answer.
func (s *updateScenario) setService(key string, value any) {
	s.t.Helper()
	raw, err := os.ReadFile(filepath.Join(s.fake, "config.out"))
	if err != nil {
		s.t.Fatal(err)
	}
	var config map[string]any
	if err := json.Unmarshal(raw, &config); err != nil {
		s.t.Fatal(err)
	}
	config["services"].(map[string]any)[access.CyfrService].(map[string]any)[key] = value
	if raw, err = json.Marshal(config); err != nil {
		s.t.Fatal(err)
	}
	s.answer("config.out", string(raw))
}

// onlyReadTheSchema fails unless the update ran only the offer's reads
// (offerReads), with no engine call, the lock among them, and changed no
// file.
func (s *updateScenario) onlyReadTheSchema() {
	s.t.Helper()
	if log := s.log(); !slices.Equal(log, s.offerReads()) {
		s.t.Errorf("the update ran:\n%s", strings.Join(log, "\n"))
	}
	s.composeUnchanged()
	s.noBackups()
}

// offerReads are what the offer reads before the lock: the schema read
// through the running cyfr, then the scaffold of the release it answers,
// whose compose file tells a person's changes apart.
func (s *updateScenario) offerReads() []string {
	return append(s.schemaRead(true), "SCAFFOLD FETCH 0.8.0")
}

// digestOld is an older release's cyfr digest.
var digestOld = "sha256:" + strings.Repeat("c", 64)

// sqliteDatabase is a database file as restore recognises SQLite's: its
// header first.
const sqliteDatabase = "SQLite format 3\x00 the scenario's database"

// fresh makes the scenario's home one that never opened: it has no database.
func (s *updateScenario) fresh() { s.lose(databaseAt) }

// bootedHere leaves a database where a CYFR that has started here has its own.
func bootedHere(t *testing.T) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(databaseAt), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(databaseAt, nil, 0o600); err != nil {
		t.Fatal(err)
	}
}
