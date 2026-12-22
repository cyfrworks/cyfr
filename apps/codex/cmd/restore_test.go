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
	"io/fs"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/release"
	"gopkg.in/yaml.v3"
)

// restoreFakeDocker is fakeDocker with the two offline evals told apart:
// the declaration answers from mark.*, the live read as fakeDocker's eval
// once it has opened the database (eval.db names its host path, else
// data/cyfr.db): one that is there and is not a SQLite file fails it;
// an image's inspection answers from image.*; <key>.kill kills the calling process with SIGKILL, as a
// crash would. A network's read and removal answer as fakeDocker's do. A
// call naming the staged compose file sees that file, every other
// docker-compose.yml. With compose.profiles, a compose run refuses, as
// compose does, a seccomp profile its file names that the project lacks.
// A one-off run of the link service with sh runs its script for real, on
// the project's link-state volume as the scenario keeps it
// (volumes/<project>_link-state, made as compose makes a volume that is
// not there) in the place of the container path it names, unless
// link-write.exit fails it first, and answers from link-write.*. A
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
    if [ "$1" = -f ] && [ "$2" = .docker-compose.yml.restore ]; then file="$2"; fi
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
      # compose merges .env (env_file) into the service's environment, so
      # the restore's bar reaches the answer as .env sets it.
      # The engine's editor writes the bar bare, or single-quoted when it
      # needs quoting.
      v="$(sed -n -e "s/^CYFR_RESTORE_INCOMPLETE='\(.*\)'\$/\1/p" -e "t" -e "s/^CYFR_RESTORE_INCOMPLETE=\([^'].*\)\$/\1/p" .env 2>/dev/null | tail -n 1)"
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
      case "$*" in *mark_restore*) answer mark ;; esac
      # The live read opens the database, as the release does: a file that
      # is not one, an empty one among them, does not answer.
      db="$(cat "$d/eval.db" 2>/dev/null || echo data/cyfr.db)"
      if [ -f "$db" ] && [ "$(head -c 15 "$db" 2>/dev/null)" != "SQLite format 3" ]; then
        echo "** (Exqlite.Error) file is not a database: $db"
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
  volume) answer volume ;;
  image) answer image ;;
  pull) answer pull ;;
esac
exit 0
`

const (
	// testOffline is an offline eval the restore runs, its own bar lifted
	// in the one-off container.
	testOffline  = "run --rm --no-deps -T -e CYFR_RESTORE_INCOMPLETE= cyfr bin/cyfr eval "
	testMark     = `Cyfr.Release.mark_restore()`
	testRestored = "rst_0192f0a1-7c4e-7d2a-9b1e-3f5a6b7c8d9e"
	// testMarked is the declaration in the scenario's one CYFR, as
	// Cyfr.Release.mark_restore/0 prints it, and testDeclared the
	// restore's words for it.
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

// stagedConfig is the restore's read of the configuration the snapshot's
// compose file gives, staged beside docker-compose.yml, override files
// after it: under the snapshot's head's profiles, the project named.
func (r *restoreScenario) stagedConfig(overrides ...string) string {
	files := "-f " + stagedCompose
	for _, o := range overrides {
		files += " -f " + o
	}
	return "compose -p " + access.ProjectName(r.project) + " " + files + " --project-directory . --profile domain config --format json"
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
	for name, data := range map[string]string{"data/cyfr.db": sqliteBytes, "data/cyfr.db-wal": "sqlite-wal"} {
		if err := os.WriteFile(filepath.Join(s.project, name), []byte(data), 0644); err != nil {
			t.Fatal(err)
		}
	}
	if prepare != nil {
		prepare(s)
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
	for _, svc := range []string{"caddy", "cyfr", "locus-guard"} {
		if !slices.Contains(log, profiles+"stop "+svc) {
			r.t.Errorf("the restore did not stop %s:\n%s", svc, strings.Join(log, "\n"))
		}
	}
	for _, line := range log {
		if strings.Contains(line, "mark_restore") || strings.Contains(line, " up ") || strings.HasPrefix(line, "ENGINE start") || strings.HasPrefix(line, "ENGINE forget-join") {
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

// The ceremony in order on a cell whose storage root has a bind mounted
// under it: the stop, the configuration read with the snapshot's
// docker-compose.yml back, the live read, the parts put back, the
// declaration and then the start. Every byte cyfr sees comes back to the
// host path it sees it through, the nested bind's at its own source; what
// was written since is gone, and the host bytes a nested bind covers are
// left alone.
func TestRestorePutsEveryPartBackAndDeclaresBeforeTheStart(t *testing.T) {
	nested := t.TempDir()
	for name, content := range map[string]string{"acme/c.wasm": "nested reagent", "kept": "kept bytes"} {
		if err := os.MkdirAll(filepath.Dir(filepath.Join(nested, name)), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(nested, name), []byte(content), 0600); err != nil {
			t.Fatal(err)
		}
	}
	compose := strings.Replace(string(shippedCompose(t)), "      - ./data:/app/data\n", "      - ./data:/app/data\n      - "+nested+":/app/data/compendium\n", 1)
	r := newRestoreScenario(t, []byte(compose), nil, func(s *updateScenario) {
		s.addVolume(map[string]any{"type": "bind", "source": nested, "target": "/app/data/compendium"})
		if err := os.WriteFile(filepath.Join(s.project, "data", "compendium", "covered"), []byte("covered"), 0600); err != nil {
			t.Fatal(err)
		}
	})

	// The cell moves on after the snapshot: the switch rewrote the image
	// lines, .env and every part change, and a migration left a -shm.
	r.edit(".env", editedEnv)
	r.edit("data/cyfr.db", migratedDatabase)
	r.edit("data/cyfr.db-wal", "migrated wal")
	r.edit("data/cyfr.db-shm", "migrated shm")
	r.edit("data/blobs/x", "rewritten")
	r.edit("data/blobs/new", "written after the snapshot")
	r.edit("data/compendium/covered", "covered, edited")
	if err := os.Remove(filepath.Join(nested, "acme", "c.wasm")); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(nested, "after"), []byte("after"), 0600); err != nil {
		t.Fatal(err)
	}

	out, err := r.restore(true)
	if err != nil {
		t.Fatalf("restore: %v\n%s", err, out)
	}
	want := []string{
		"ENGINE lock restore",
		"ENGINE resume",
		profiles + "ps --services --status running",
		"ps -a --filter label=cyfr.restore-write=" + access.ProjectName(r.project) + " --format {{.Names}}",
		"ENGINE cancel-waiting-join",
		"ENGINE close-serve",
		profiles + "stop caddy",
		profiles + "stop tailscale",
		profiles + "stop cyfr",
		profiles + "stop locus",
		profiles + "stop locus-guard",
		profiles + "stop",
		containerList(access.ProjectName(r.project)),
		networkList(access.ProjectName(r.project)),
		profiles + "rm --force cyfr",
		r.stagedConfig(),
		"image inspect --format {{.Id}} " + stackImage,
		"STACK read realpath -e -- /app/data/cyfr.db",
		`STACK read find /app/data -maxdepth 1 -printf %D %i %y %s %p\0`,
		profiles + testOffline + testLive,
		`STACK read find /app/data -printf %D %i %y %s %p\0`,
		"STACK write xargs -0 -r rm -rf --",
		"STACK write tar -x -f - -C /app/data --no-same-owner --no-overwrite-dir",
		"STACK write tar -x -f - -C /app/data --no-same-owner --no-overwrite-dir",
		"STACK write sync -- /app/data/.cyfr.db.restore /app/data/.cyfr.db-wal.restore",
		"STACK write rm -f -- /app/data/cyfr.db-shm /app/data/cyfr.db-wal",
		"STACK write mv -f -T -- /app/data/.cyfr.db.restore /app/data/cyfr.db",
		"STACK write mv -f -T -- /app/data/.cyfr.db-wal.restore /app/data/cyfr.db-wal",
		"STACK write sync -- /app/data",
		profiles + testOffline + testMark,
		"ENGINE forget-join",
		"ENGINE start restore",
		profiles + "up -d",
	}
	if got := r.shortLog(); !slices.Equal(got, want) {
		t.Fatalf("docker ran\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
	// The look for a write an earlier restore left, the stop, the list of
	// the project's networks and the removal of the stopped cyfr container
	// saw the switched compose file; from the
	// configuration read on, every call saw the snapshot's.
	sum := func(data []byte) string { return fmt.Sprintf("%x", md5.Sum(data)) }
	for _, line := range strings.Split(strings.TrimSpace(read(t, filepath.Join(r.fake, "state"))), "\n") {
		fields := strings.Fields(line)
		wantSum := sum([]byte(compose))
		if fields[0] == "ps" || fields[0] == "writes-left" || fields[0] == "rm" || strings.HasPrefix(fields[0], "stop-") || strings.HasPrefix(fields[0], "network-ls-") || strings.HasPrefix(fields[0], "containers-") {
			wantSum = sum(switched([]byte(compose)))
		}
		if fields[1] != wantSum {
			t.Errorf("docker %s saw another compose file than the one it should", fields[0])
		}
	}

	// The host bytes the nested bind covers are cyfr's to see through no
	// path, so they stay as they are.
	for rel, content := range map[string]string{
		"docker-compose.yml":          compose,
		".env":                        string(r.env),
		"data/cyfr.db":                sqliteBytes,
		"data/cyfr.db-wal":            "sqlite-wal",
		"data/cyfr.db-shm":            "<absent>",
		"data/blobs/x":                "blob",
		"data/blobs/new":              "<absent>",
		"data/compendium/covered":     "covered, edited",
		"data/compendium/acme/c.wasm": "reagent-bytes",
		"data/compendium/kept":        "<absent>",
		// The scaffold files as they stood before the update, the keeper's
		// seccomp profile among them; the one the update created is gone.
		"keeper.seccomp.json":    oldScaffold["keeper.seccomp.json"],
		"configuration-guide.md": oldScaffold["configuration-guide.md"],
		"wit/cyfr/added.wit":     "<absent>",
	} {
		if got := read(t, filepath.Join(r.project, rel)); got != content {
			t.Errorf("%s holds %q, want %q", rel, got, content)
		}
	}
	if link, err := os.Readlink(filepath.Join(r.project, "data", "current")); err != nil || link != "compendium/acme" {
		t.Errorf("data/current is %q (error %v), want the link compendium/acme", link, err)
	}
	for rel, content := range map[string]string{"acme/c.wasm": "nested reagent", "kept": "kept bytes", "after": "<absent>"} {
		if got := read(t, filepath.Join(nested, rel)); got != content {
			t.Errorf("the nested bind's %s holds %q, want %q", rel, got, content)
		}
	}
	if info, err := os.Stat(filepath.Join(r.project, ".env")); err != nil || info.Mode().Perm() != 0600 {
		t.Errorf(".env's mode is %v (error %v), want 0600", info.Mode().Perm(), err)
	}
	if info, err := os.Stat(filepath.Join(r.project, "docker-compose.yml")); err != nil || info.Mode().Perm() != 0640 {
		t.Errorf("docker-compose.yml's mode is %v (error %v), want 0640 kept", info.Mode().Perm(), err)
	}
	if !strings.Contains(out, "Declared restore "+testDeclared+";") {
		t.Errorf("the output does not name the restore id:\n%s", out)
	}
	for _, secret := range []string{keyBase, "keyring-secret-value"} {
		if strings.Contains(out, secret) || strings.Contains(strings.Join(r.log(), "\n"), secret) {
			t.Errorf("a secret reached the output or a docker argv")
		}
	}
	// The snapshot is left as it was, for another restore.
	if _, err := readSnapshot(r.dir); err != nil {
		t.Errorf("the snapshot no longer reads: %v", err)
	}
}

// failedSwitchSnapshot is an update from the three-container release that
// failed after its switch, its snapshot of that release to restore, with
// the fake docker swapped for restoreFakeDocker and its log cleared.
func failedSwitchSnapshot(t *testing.T) *restoreScenario {
	s := newThreeContainerScenario(t)
	s.edit("data/cyfr.db", sqliteBytes)
	s.answer("up.exit", "1")
	if out, err := s.run(context.Background()); err == nil || !strings.Contains(err.Error(), "cyfr restore "+s.snapshotDir()) {
		t.Fatalf("update answered %v\n%s", err, out)
	}
	if err := os.WriteFile(filepath.Join(s.fake, "docker"), []byte(restoreFakeDocker), 0755); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"log", "state", "up.exit"} {
		if err := os.Remove(filepath.Join(s.fake, name)); err != nil {
			t.Fatal(err)
		}
	}
	s.answer("mark.out", testMarked)
	return &restoreScenario{updateScenario: s, dir: s.snapshotDir()}
}

// What a restore removes is this project's networks, listed by its compose
// label, that the snapshot's docker-compose.yml does not use, where one
// with no networks key uses the default network alone: the project's
// explicit network locus goes after the stop and before the start, its
// default network stays, and another project's network is never listed or
// touched.
func TestRestoreOfASnapshotOnTheDefaultNetworkRemovesTheProjectsOthers(t *testing.T) {
	r := newRestoreScenario(t, withoutNetworks(t, shippedCompose(t)), nil, nil)
	r.edit("docker-compose.yml", string(shippedCompose(t)))
	project := access.ProjectName(r.project)
	r.answerNetworks("netd default", "net9 locus")
	r.answer("network-ours-net9.out", "ctrlocus\n")
	r.answer("network-all-net9.out", "ctrlocus\n")
	r.answer("network-ls-other.out", "net7 locus\n")
	out, err := r.restore(true)
	if err != nil {
		t.Fatalf("restore: %v\n%s", err, out)
	}
	removal := []string{
		networkList(project),
		"ps -a -q --no-trunc --filter network=net9 --filter label=com.docker.compose.project=" + project,
		"ps -a -q --no-trunc --filter network=net9",
		"rm ctrlocus",
		"network rm net9",
	}
	log := r.log()
	first := slices.Index(log, removal[0])
	if first < 0 || first+len(removal) > len(log) || !slices.Equal(log[first:first+len(removal)], removal) {
		t.Fatalf("the restore did not remove the network locus alone:\n%s", strings.Join(log, "\n"))
	}
	if stopped, start := slices.Index(log, profiles+"stop"), slices.Index(log, "ENGINE start restore"); first < stopped || start < first+len(removal) {
		t.Errorf("the network locus was not removed between the stop and the start:\n%s", strings.Join(log, "\n"))
	}
	for _, line := range log {
		if strings.Contains(line, "net7") || strings.Contains(line, "netd") || (strings.HasPrefix(line, "network ") && line != removal[0] && line != removal[4]) {
			t.Errorf("the restore ran %q", line)
		}
	}
	if said := "Removed this project's networks the snapshot's docker-compose.yml does not use: locus.\n"; strings.Count(out, said) != 1 {
		t.Errorf("the restore did not say once %q:\n%s", said, out)
	}
}

// withoutNetworks is the compose file data with no networks key, at the top
// level or in a service: every service on the default network.
func withoutNetworks(t *testing.T, data []byte) []byte {
	t.Helper()
	var root yaml.Node
	if err := yaml.Unmarshal(data, &root); err != nil {
		t.Fatal(err)
	}
	drop := func(m *yaml.Node) {
		for i := 0; i+1 < len(m.Content); i += 2 {
			if m.Content[i].Value == "networks" {
				m.Content = slices.Delete(m.Content, i, i+2)
				return
			}
		}
	}
	doc := root.Content[0]
	drop(doc)
	services := mapValue(doc, "services")
	for i := 1; i < len(services.Content); i += 2 {
		drop(services.Content[i])
	}
	out, err := yaml.Marshal(&root)
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Contains(out, []byte("networks:")) {
		t.Fatal("the compose file still holds a networks key")
	}
	return out
}

// An update from the three-container release that fails after its switch
// leaves the new release's network locus holding the address range the
// old release's locus-runtime takes; the restore of its snapshot removes
// the project's networks the snapshot's docker-compose.yml does not use,
// after the stop and before anything runs under the snapshot's file, and
// the old stack starts.
func TestRestoreAfterAFailedSwitchRemovesTheNewReleasesNetworks(t *testing.T) {
	r := failedSwitchSnapshot(t)
	r.answerNetworks("netd default", "nete edge", "net9 locus", "net0 locus-backends")
	r.answerContainers("cc cyfr", "cl locus", "cg locus-guard")
	r.answer("network-ours-net9.out", "ctrlocus\n")
	r.answer("network-all-net9.out", "ctrlocus\n")
	out, err := r.restore(true)
	if err != nil {
		t.Fatalf("restore: %v\n%s", err, out)
	}
	project := access.ProjectName(r.project)
	removal := []string{
		containerList(project),
		"rm cl cg",
		networkList(project),
		"ps -a -q --no-trunc --filter network=net9 --filter label=com.docker.compose.project=" + project,
		"ps -a -q --no-trunc --filter network=net9",
		"rm ctrlocus",
		"network rm net9",
	}
	log := r.log()
	first := slices.Index(log, removal[0])
	if first < 0 || !slices.Equal(log[first:first+len(removal)], removal) {
		t.Fatalf("the restore did not remove the network locus:\n%s", strings.Join(log, "\n"))
	}
	if stopped, staged := slices.Index(log, profiles+"stop"), slices.Index(log, r.stagedConfig()); first < stopped || staged < first {
		t.Errorf("the network locus was not removed between the stop and the first read of the snapshot's file:\n%s", strings.Join(log, "\n"))
	}
	// After the start, the read of the restored file's own services.
	if !slices.Equal(log[len(log)-3:len(log)-1], started("restore")) {
		t.Errorf("the old stack was not started:\n%s", strings.Join(log, "\n"))
	}
	if got := read(t, filepath.Join(r.project, "docker-compose.yml")); got != lastReleaseCompose(t) {
		t.Error("docker-compose.yml is not the snapshot's")
	}
	for _, said := range []string{
		"Removed this project's containers of services the snapshot's docker-compose.yml does not run: locus, locus-guard.\n",
		"Removed this project's networks the snapshot's docker-compose.yml does not use: locus.\n",
	} {
		if strings.Count(out, said) != 1 {
			t.Errorf("the restore did not say once %q:\n%s", said, out)
		}
	}
}

// A snapshot taken with no WAL leaves none beside the restored file.
func TestRestoreRemovesAWALTheSnapshotDoesNotHold(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
		if err := os.Remove(filepath.Join(s.project, "data", "cyfr.db-wal")); err != nil {
			t.Fatal(err)
		}
	})
	r.edit("data/cyfr.db-wal", "a later WAL")
	if out, err := r.restore(false); err != nil {
		t.Fatalf("restore: %v\n%s", err, out)
	}
	if got := read(t, filepath.Join(r.project, "data", "cyfr.db-wal")); got != "<absent>" {
		t.Errorf("the restored database has the WAL %q beside it", got)
	}
}

// A live slot on any host, of any release, the snapshot's own included,
// refuses once the window closes: the stack stays stopped, nothing is put
// back and docker-compose.yml and .env are as they were.
func TestRestoreRefusesALiveMemberOfAnyRelease(t *testing.T) {
	compose := shippedCompose(t)
	for name, release := range map[string]string{"the snapshot's": `"0.8.0"`, "the running": `"0.9.0"`, "another": `"0.7.0"`} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, compose, nil, nil)
			r.edit(".env", editedEnv)
			r.edit("data/blobs/x", "rewritten")
			r.answer("eval.out", "CYFR_LIVE_SLOTS="+`{"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@other-host","owner":"o2","release":`+release+`,"lease_until":"2026-10-16T12:00:12Z"}]}`+"\n")
			before := read(t, filepath.Join(r.project, "docker-compose.yml"))
			out, err := r.restore(true)
			if err == nil || !strings.Contains(err.Error(), "cyfr@other-host") || !strings.Contains(err.Error(), "every server of the database stopped") || !strings.Contains(err.Error(), "left stopped") {
				t.Fatalf("restore answered %v\n%s", err, out)
			}
			r.stoppedUndeclared()
			r.configAsBefore(before, editedEnv)
			if got := read(t, filepath.Join(r.project, "data", "blobs", "x")); got != "rewritten" {
				t.Errorf("a part was put back before the refusal: blobs/x holds %q", got)
			}
		})
	}

	// A read that errs or does not answer refuses the same way; it never
	// reads as no slot.
	r := newRestoreScenario(t, compose, nil, nil)
	r.answer("eval.out", "** (UndefinedFunctionError) function Cyfr.Release.holders/0 is undefined\n")
	before := read(t, filepath.Join(r.project, "docker-compose.yml"))
	if out, err := r.restore(true); err == nil || !strings.Contains(err.Error(), "offline roster read") {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
	r.stoppedUndeclared()
	r.configAsBefore(before, string(r.live))
}

// A restore puts the seccomp profiles the snapshot holds in place with its
// compose file, before it runs a container under that file: a project that
// lacks one, as a restore of a snapshot taken before the release shipped it
// leaves the project, is restored from a snapshot that holds it, where
// compose would refuse the live read's container of the cyfr service, which
// names it. A refusal after that leaves the profile as the project held it:
// absent where it was absent, and where the project had one the snapshot
// does not hold, the project's, with its permissions.
func TestARestorePutsTheSnapshotsProfilesInPlaceWithItsComposeFile(t *testing.T) {
	const profile = `{"defaultAction":"SCMP_ACT_ERRNO","container":"0.8.0"}` + "\n"
	const kept = `{"defaultAction":"SCMP_ACT_ERRNO","container":"the project's"}` + "\n"
	for name, c := range map[string]struct{ refused, snapshotHolds, projectHas bool }{
		"restored":                 {false, true, false},
		"refused by a live member": {true, true, false},
		"a snapshot without it, refused, the project's kept":                 {true, false, true},
		"a snapshot with another, refused, the project's kept with its mode": {true, true, true},
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, nil)
			own := filepath.Join(r.project, "container.seccomp.json")
			if c.snapshotHolds {
				if err := os.WriteFile(filepath.Join(r.dir, "scaffold", "container.seccomp.json"), []byte(profile), 0600); err != nil {
					t.Fatal(err)
				}
				manifest := filepath.Join(r.dir, "snapshot.json")
				var m snapshotManifest
				if err := json.Unmarshal([]byte(read(t, manifest)), &m); err != nil {
					t.Fatal(err)
				}
				m.Scaffold = append(m.Scaffold, "container.seccomp.json")
				data, err := json.Marshal(m)
				if err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(manifest, data, 0600); err != nil {
					t.Fatal(err)
				}
			}
			if err := os.Remove(own); err != nil && !errors.Is(err, fs.ErrNotExist) {
				t.Fatal(err)
			}
			if c.projectHas {
				if err := os.WriteFile(own, []byte(kept), 0640); err != nil {
					t.Fatal(err)
				}
				if err := os.Chmod(own, 0640); err != nil {
					t.Fatal(err)
				}
			}
			r.answer("compose.profiles", "")
			if c.refused {
				r.answer("eval.out", "CYFR_LIVE_SLOTS="+`{"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@other-host","owner":"o2","release":"0.8.0","lease_until":"2026-10-16T12:00:12Z"}]}`+"\n")
			}
			out, err := r.restore(false)
			got := read(t, own)
			if c.refused {
				if err == nil || !strings.Contains(err.Error(), "cyfr@other-host") || !strings.Contains(err.Error(), "the seccomp profiles are as they were") {
					t.Fatalf("restore answered %v\n%s", err, out)
				}
				if !c.projectHas && got != "<absent>" {
					t.Errorf("the refused restore left container.seccomp.json holding %q, which the project did not hold", got)
				}
				if c.projectHas {
					if got != kept {
						t.Errorf("the refused restore left container.seccomp.json holding %q, not the project's %q", got, kept)
					}
					if info, err := os.Stat(own); err != nil || runtime.GOOS != "windows" && info.Mode().Perm() != 0640 {
						t.Errorf("the refused restore left container.seccomp.json as %v (%v), not 0640", info.Mode(), err)
					}
				}
				return
			}
			if err != nil {
				t.Fatalf("restore answered %v\n%s", err, out)
			}
			if got != profile {
				t.Errorf("container.seccomp.json holds %q after the restore, not the snapshot's %q", got, profile)
			}
		})
	}
}

// A scaffold directory this person cannot write refuses the same way, at
// the start.
func TestRestoreRefusesAScaffoldDirectoryItCannotWrite(t *testing.T) {
	if runtime.GOOS == "windows" || os.Geteuid() == 0 {
		t.Skip("every directory is writable to root, and Windows has no such mode")
	}
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	keeper := read(t, filepath.Join(r.project, "keeper.seccomp.json"))
	wit := filepath.Join(r.project, "wit", "cyfr")
	if err := os.Chmod(wit, 0o555); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(wit, 0o755) })
	r.refusedAtTheStart(filepath.Join("wit", "cyfr"))
	if got := read(t, filepath.Join(r.project, "keeper.seccomp.json")); got != keeper {
		t.Error("a scaffold file was put back before the refusal")
	}
}

// A restore whose local storage is bound to another directory puts the
// storage back there, the database among it, what was written there since
// gone, and leaves an unused ./data this person cannot write as it is.
func TestRestorePutsTheStorageBackAtTheBindTheServiceUses(t *testing.T) {
	store := t.TempDir()
	for name, data := range map[string]string{"kept": "snapshot data", "cyfr.db": sqliteBytes} {
		if err := os.WriteFile(filepath.Join(store, name), []byte(data), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	shipped := string(shippedCompose(t))
	compose := strings.Replace(shipped, "      - ./data:/app/data\n", "      - "+store+":/app/data\n", 1)
	if compose == shipped {
		t.Fatal("default bind not replaced")
	}
	r := newRestoreScenario(t, []byte(compose), nil, func(s *updateScenario) {
		raw := read(t, filepath.Join(s.fake, "config.out"))
		old := filepath.Join(s.project, "data")
		if !strings.Contains(raw, old) {
			t.Fatal("default mount missing")
		}
		s.answer("config.out", strings.Replace(raw, old, store, 1))
	})
	if err := os.WriteFile(filepath.Join(store, "since"), []byte("written since"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(store, "kept"), []byte("rewritten"), 0o600); err != nil {
		t.Fatal(err)
	}
	unused := read(t, filepath.Join(r.project, "data", "blobs", "x"))
	if err := os.Chmod("data", 0o500); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod("data", 0o755)
	if out, err := r.restore(true); err != nil {
		t.Fatalf("restore with external local-storage bind rejected by unused ./data: %v\n%s", err, out)
	}
	if got := read(t, filepath.Join(store, "kept")); got != "snapshot data" {
		t.Errorf("the store's kept holds %q", got)
	}
	if got := read(t, filepath.Join(store, "since")); got != "<absent>" {
		t.Errorf("the store's since holds %q", got)
	}
	if got := read(t, filepath.Join(r.project, "data", "blobs", "x")); got != unused {
		t.Errorf("the unused ./data changed: blobs/x holds %q", got)
	}
}

// A scaffold file whose directory leads outside the project through a
// link is refused at the start, naming it, before anything stops, as the
// scaffold's writer (an os.Root of the project) would refuse it, and
// nothing behind the link changes.
func TestRestoreRefusesAScaffoldPathThroughALink(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("a link needs a privilege on Windows")
	}
	// wit, one level above every scaffold name under it, and wit/cyfr,
	// the folder of the scaffold files itself.
	for _, link := range []string{"wit", filepath.Join("wit", "cyfr")} {
		t.Run(link, func(t *testing.T) { scaffoldLinkRefused(t, link) })
	}
}

func scaffoldLinkRefused(t *testing.T, link string) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	outside := t.TempDir()
	wit := filepath.Join(r.project, link)
	if err := os.Rename(wit, filepath.Join(outside, "wit")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(outside, "wit"), wit); err != nil {
		t.Fatal(err)
	}
	before := map[string]string{}
	filepath.WalkDir(outside, func(p string, d fs.DirEntry, err error) error {
		if err == nil && !d.IsDir() {
			before[p] = read(t, p)
		}
		return nil
	})
	snap, err := readSnapshot(r.dir)
	if err != nil {
		t.Fatal(err)
	}
	first := ""
	for _, name := range snap.manifest.Scaffold {
		if strings.HasPrefix(name, "wit/") {
			first = name
			break
		}
	}
	compose := read(t, filepath.Join(r.project, "docker-compose.yml"))
	out, err := r.restore(true)
	want := r.dir + " cannot be restored: the directory of its scaffold file " + first + " does not lie in this project ("
	if first == "" || err == nil || !strings.HasPrefix(err.Error(), want) || !strings.HasSuffix(err.Error(), "path escapes from parent); nothing was changed") || out != "" {
		t.Fatalf("restore answered %v and printed %q, want %q…", err, out, want)
	}
	if log := r.log(); log != nil {
		t.Errorf("docker or the engine ran before the refusal:\n%s", strings.Join(log, "\n"))
	}
	r.configAsBefore(compose, string(r.live))
	after := map[string]string{}
	filepath.WalkDir(outside, func(p string, d fs.DirEntry, err error) error {
		if err == nil && !d.IsDir() {
			after[p] = read(t, p)
		}
		return nil
	})
	if !maps.Equal(before, after) {
		t.Errorf("behind the link %v became %v", before, after)
	}
}

// refusedAtTheStart fails unless the restore refuses as this person, for
// the place dir, with nothing changed: no docker call or engine step, and
// docker-compose.yml and .env as they were.
func (r *restoreScenario) refusedAtTheStart(dir string) {
	r.t.Helper()
	before := read(r.t, filepath.Join(r.project, "docker-compose.yml"))
	out, err := r.restore(true)
	want := "cyfr restore cannot put the snapshot back: this account may not write " + dir + ": permission denied; nothing was changed"
	if err == nil || err.Error() != want || out != "" {
		r.t.Fatalf("restore answered %v and printed %q, want %q and nothing printed", err, out, want)
	}
	if log := r.log(); log != nil {
		r.t.Errorf("docker or the engine ran before the refusal:\n%s", strings.Join(log, "\n"))
	}
	r.configAsBefore(before, string(r.live))
}

// A declaration that fails, or prints what does not read as one in every
// CYFR (each of the shared fixture's refused outputs, a run that failed
// after it declared some CYFRs among them), leaves the stack stopped and
// never starts it, the parts being back; the bar stays in .env, so a
// later 'cyfr up' refuses too.
func TestRestoreNeverStartsAnUndeclaredRestore(t *testing.T) {
	compose := shippedCompose(t)
	answers := map[string]struct{ out, exit string }{"error": {testMarked, "1"}}
	for _, v := range readRestoreBarrierFixture(t).Outputs.Refused {
		answers[v.Why] = struct{ out, exit string }{v.Output, "0"}
	}
	for name, answer := range answers {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, compose, nil, nil)
			r.edit("data/blobs/x", "rewritten")
			r.answer("mark.out", answer.out)
			r.answer("mark.exit", answer.exit)
			out, err := r.restore(true)
			if err == nil || !strings.Contains(err.Error(), "could not be declared") || !strings.Contains(err.Error(), "barred from starting undeclared") || !strings.Contains(err.Error(), testMark) {
				t.Fatalf("restore answered %v\n%s", err, out)
			}
			log := r.log()
			if last := log[len(log)-1]; last != profiles+testOffline+testMark {
				t.Errorf("the restore went on past the failed declaration to %q", last)
			}
			if slices.ContainsFunc(log, func(line string) bool { return strings.Contains(line, " up ") || strings.HasSuffix(line, " start") }) {
				t.Errorf("the restore started the stack:\n%s", strings.Join(log, "\n"))
			}
			if got := read(t, filepath.Join(r.project, "data", "blobs", "x")); got != "blob" {
				t.Errorf("blobs/x holds %q, want the snapshot's", got)
			}
			r.barred()
			if got, want := read(t, filepath.Join(r.project, ".env")), string(barredEnv(t, r.env, r.dir)); got != want {
				t.Errorf(".env holds %q, want the snapshot's with the bar, %q", got, want)
			}
		})
	}
}

// barred fails unless .env bars the snapshot's restore and 'cyfr up'
// refuses before any docker call.
func (r *restoreScenario) barred() {
	r.t.Helper()
	if snapshot, ok := restoreBarred(filepath.Join(r.project, ".env")); !ok || snapshot != r.dir {
		r.t.Errorf(".env bars %q (%v), want the restore of %s barred", snapshot, ok, r.dir)
	}
	calls := len(r.log())
	err := upCmd.RunE(upCmd, nil)
	if err == nil || !strings.Contains(err.Error(), "has not been declared") || !strings.Contains(err.Error(), "cyfr restore "+r.dir) {
		r.t.Errorf("cyfr up answered %v, want the refusal of an undeclared restore", err)
	}
	if got := r.log(); len(got) != calls {
		r.t.Errorf("cyfr up ran docker on a barred cell: %s", strings.Join(got[calls:], "\n"))
	}
}

// --no-start declares the restore and starts nothing.
func TestRestoreNoStartDeclaresAndLeavesTheStackStopped(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	out, err := r.restore(false)
	if err != nil {
		t.Fatalf("restore: %v\n%s", err, out)
	}
	log := r.log()
	if last := log[len(log)-2:]; !slices.Equal(last, []string{profiles + testOffline + testMark, "ENGINE forget-join"}) {
		t.Errorf("the restore ended with %q, want the declaration, then the join's record forgotten", last)
	}
	if !strings.Contains(out, "Declared restore "+testRestored) || !strings.Contains(out, "left stopped (--no-start)") {
		t.Errorf("the output is\n%s", out)
	}
}

// A start that fails after the declaration stops the stack again and says
// the restore is declared.
func TestRestoreStopsAStackThatDoesNotStart(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.answer("up.exit", "1")
	out, err := r.restore(true)
	if err == nil || !strings.Contains(err.Error(), "left stopped") || !strings.Contains(err.Error(), testDeclared+" is declared") {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
	if log := r.log(); log[len(log)-1] != profiles+"stop" {
		t.Errorf("the restore did not stop the stack after the failed start:\n%s", strings.Join(log, "\n"))
	}
}

// A failed start can leave Serve's open configuration published (written,
// then its directory sync failed), so the stop after a restored stack does
// not start closes Serve first, as every other stop does: at each docker
// compose stop of the restore Serve's configuration is the empty one.
func TestRestoreClosesServeBeforeTheStopAfterAFailedStart(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.answer("up.exit", "1")
	serve := filepath.Join(r.project, ".cyfr", "tailscale-serve", "serve.json")
	stops := 0
	opened := openEngine
	t.Cleanup(func() { openEngine = opened })
	openEngine = func(dir string) (stackEngine, error) {
		e, err := opened(dir)
		if err != nil {
			return nil, err
		}
		docker := observedDocker(func(ctx context.Context, c access.Call) (access.Result, error) {
			if slices.Contains(c.Args, "stop") {
				stops++
				if got, err := os.ReadFile(serve); err != nil || strings.TrimSpace(string(got)) != "{}" {
					t.Errorf("at the restore's docker compose stop #%d Serve was %q (%v), want {}", stops, got, err)
				}
			}
			return e.Docker().Run(ctx, c)
		})
		return failedStartOpensServe{e, serve, docker}, nil
	}
	out, err := r.restore(true)
	if err == nil || !strings.Contains(err.Error(), "; it is left stopped.\nThe restore "+testDeclared+" is declared") {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
	if log := r.log(); !slices.Equal(log[len(log)-2:], []string{"ENGINE close-serve", profiles + "stop"}) {
		t.Errorf("the restore did not close Serve, then stop the stack, after the failed start:\n%s", strings.Join(log, "\n"))
	}
}

// A restored stack that does not start, whose Serve then does not close,
// is left as it is: nothing is stopped, and the restore says the stack may
// still be running with Serve open.
func TestRestoreStopsNothingAfterAFailedStartWhileServeDoesNotClose(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.answer("up.exit", "1")
	opened := openEngine
	t.Cleanup(func() { openEngine = opened })
	openEngine = func(dir string) (stackEngine, error) {
		e, err := opened(dir)
		if err != nil {
			return nil, err
		}
		return &closeServeFailsAfterStart{stackEngine: e, err: errors.New("no space left on device")}, nil
	}
	out, err := r.restore(true)
	log := r.log()
	want := "The restored stack did not start (cyfr did not become healthy (docker compose up: exit status 1)), and Tailscale Serve could not be closed (no space left on device), so nothing was stopped and the stack may still be running with Serve open; stop it with 'cyfr down'.\nThe restore " + testDeclared + " is declared and the next start takes it; read its log with 'docker compose logs cyfr', fix the cause and run 'cyfr up'"
	if err == nil || err.Error() != want {
		t.Fatalf("restore answered %v, want %q\n%s\n%s", err, want, out, strings.Join(log, "\n"))
	}
	if last := log[len(log)-1]; strings.Contains(last, "stop") {
		t.Errorf("the restore stopped the stack with Serve not closed:\n%s", strings.Join(log, "\n"))
	}
}

// closeServeFailsAfterStart is an engine whose CloseServe fails with err
// once a start has been asked of it.
type closeServeFailsAfterStart struct {
	stackEngine
	started bool
	err     error
}

func (e *closeServeFailsAfterStart) StartWithin(ctx context.Context, cause string, health time.Duration) (access.Receipt, error) {
	e.started = true
	return e.stackEngine.StartWithin(ctx, cause, health)
}

func (e *closeServeFailsAfterStart) CloseServe(ctx context.Context) error {
	if e.started {
		return e.err
	}
	return e.stackEngine.CloseServe(ctx)
}

// failedStartOpensServe is an engine whose failed start leaves Serve's open
// configuration at serve, as the engine's start does when Serve's
// directory sync fails after the configuration was written; its docker
// calls run through docker.
type failedStartOpensServe struct {
	stackEngine
	serve  string
	docker access.Docker
}

func (e failedStartOpensServe) StartWithin(ctx context.Context, cause string, health time.Duration) (access.Receipt, error) {
	rec, err := e.stackEngine.StartWithin(ctx, cause, health)
	if err == nil {
		return rec, errors.New("the start this engine fails succeeded")
	}
	if werr := os.WriteFile(e.serve, []byte(`{"TCP":{"443":{"HTTPS":true}},"Web":{"${TS_CERT_DOMAIN}:443":{"Handlers":{"/":{"Proxy":"http://cyfr:4401"}}}}}`), 0644); werr != nil {
		return rec, werr
	}
	return rec, err
}

func (e failedStartOpensServe) Docker() access.Docker { return e.docker }

// With an S3 store the restore says the object store is outside the
// snapshot and puts back the rest.
func TestRestoreStatesTheS3Limit(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), map[string]string{"CYFR_STORAGE": "s3"}, nil)
	out, err := r.restore(true)
	if err != nil {
		t.Fatalf("restore: %v\n%s", err, out)
	}
	if !strings.Contains(out, s3OutsideSnapshot) {
		t.Errorf("the output lacks the S3 limit:\n%s", out)
	}
}

// On local storage the storage root holds the host's state: the snapshot
// carries it under storage/host, has no host part, and cyfr restore puts
// it back with the storage root.
func TestLocalStorageCarriesTheHostsState(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
		for rel, content := range hostState {
			if content != "" {
				s.edit(filepath.Join("data", "host", rel), content)
			}
		}
	})
	if got := folderOf(t, filepath.Join(r.dir, "storage", "host")); !maps.Equal(got, hostState) {
		t.Errorf("the snapshot's storage/host holds %q, want %q", got, hostState)
	}
	if snap, err := readSnapshot(r.dir); err != nil || snap.parts[hostPart] {
		t.Errorf("the snapshot of local storage reads as %v (%v), want one with no host part", snap, err)
	}
	r.edit("data/host/controller.generation", "9\n")
	r.edit("data/host/controller/athanors/a2", "written since")
	if out, err := r.restore(true); err != nil {
		t.Fatalf("restore: %v\n%s", err, out)
	}
	if got := folderOf(t, filepath.Join(r.project, "data", "host")); !maps.Equal(got, hostState) {
		t.Errorf("data/host holds %q after the restore, want %q", got, hostState)
	}
}

// On S3 storage cyfr restore puts the host's state back, through the bind
// the service keeps it on and that one alone writable, before the folders
// programs keep, which it puts back beside it: in place of the folder as it
// stands, so what was written since is gone and what was removed is back,
// also where this machine has no folder yet, and a snapshot of no folder
// leaves an empty one.
func TestRestoreOnS3PutsTheHostsStateBack(t *testing.T) {
	for _, c := range []struct {
		name  string
		state map[string]string
		since func(r *restoreScenario)
	}{
		{"over the folder as it stands", hostState, func(r *restoreScenario) {
			r.edit("data/host/controller.generation", "9\n")
			r.edit("data/host/controller/athanors/a2", "written since")
			if err := os.Remove(filepath.Join(r.project, "data", "host", "controller", "athanors", "a1")); err != nil {
				t.Fatal(err)
			}
		}},
		{"onto no folder", hostState, func(r *restoreScenario) {
			if err := os.RemoveAll(filepath.Join(r.project, "data", "host")); err != nil {
				t.Fatal(err)
			}
		}},
		{"of no folder", map[string]string{}, func(r *restoreScenario) {
			r.edit("data/host/controller.generation", "1\n")
		}},
	} {
		t.Run(c.name, func(t *testing.T) {
			var volume string
			r := newRestoreScenario(t, shippedCompose(t), map[string]string{"CYFR_STORAGE": "s3"}, func(s *updateScenario) {
				volume = s.addLocus()
				keptFile(t, volume, signIn, "token-of-the-program")
				for rel, content := range c.state {
					if content != "" {
						s.edit(filepath.Join("data", "host", rel), content)
					}
				}
			})
			c.since(r)
			keptFile(t, volume, "since/written", "after the snapshot")
			out, err := r.restore(true)
			if err != nil {
				t.Fatalf("restore: %v\n%s", err, out)
			}
			if info, err := os.Lstat(filepath.Join(r.project, "data", "host")); err != nil || !info.IsDir() {
				t.Errorf("data/host is %v (%v) after the restore, want a folder", info, err)
			}
			if got := folderOf(t, filepath.Join(r.project, "data", "host")); !maps.Equal(got, c.state) {
				t.Errorf("data/host holds %q after the restore, want %q", got, c.state)
			}
			if got := read(t, filepath.Join(volume, filepath.FromSlash(signIn))); got != "token-of-the-program" {
				t.Errorf("the program's sign-in reads %q after the restore", got)
			}
			if _, err := os.Lstat(filepath.Join(volume, "since")); !errors.Is(err, fs.ErrNotExist) {
				t.Errorf("what was written in the folders programs keep since the snapshot is still there (%v)", err)
			}
			var writes []string
			for _, line := range r.shortLog() {
				if strings.HasPrefix(line, "STACK write ") && (strings.Contains(line, "/app/data/host") || strings.Contains(line, keptRoot)) {
					writes = append(writes, line)
				}
			}
			want := []string{
				"STACK write rm -rf -- /app/data/host",
				"STACK write mkdir -m 0700 -- /app/data/host",
				"STACK write tar -x -f - -C /app/data/host --no-same-owner --no-overwrite-dir",
				"STACK write find " + keptRoot + " -mindepth 1 -delete",
				"STACK write tar -x -f - -C " + keptRoot + " --numeric-owner --same-owner --same-permissions",
			}
			if !slices.Equal(writes, want) {
				t.Errorf("the restore wrote\n%s\nwant\n%s", strings.Join(writes, "\n"), strings.Join(want, "\n"))
			}
			for _, line := range r.stackWrites() {
				if got := writableIn(line); strings.Contains(line, "/app/data/host") && !slices.Equal(got, []string{"/app/data"}) {
					t.Errorf("a write of the host's state mounts %v writable", got)
				}
			}
		})
	}
}

// A restore on S3 storage of a configuration whose host's state is on no
// bind mount refuses once the stack is stopped, before any part is put
// back, and puts docker-compose.yml and .env back as they were, as it
// refuses a storage root on none.
func TestRestoreOnS3RefusesAHostsStateOnNoBind(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), map[string]string{"CYFR_STORAGE": "s3"}, nil)
	r.setService("environment", map[string]any{"CYFR_SECRET_KEY_BASE": keyBase, "CYFR_CRYPTO_KEYRING": keyring, "CYFR_STORAGE": "s3", "CYFR_DATA_PATH": "/srv/cyfr", "CYFR_DATABASE_PATH": "/app/data/cyfr.db"})
	r.edit(".env", editedEnv)
	r.edit("data/host/controller.generation", "9\n")
	before := read(t, filepath.Join(r.project, "docker-compose.yml"))
	out, err := r.restore(true)
	if err == nil || !strings.Contains(err.Error(), "the host's state /srv/cyfr/host is on no bind mount of the cyfr service") || !strings.Contains(err.Error(), "left stopped") || !strings.Contains(err.Error(), "as they were") {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
	r.stoppedUndeclared()
	r.configAsBefore(before, editedEnv)
	if got := read(t, filepath.Join(r.project, "data", "host", "controller.generation")); got != "9\n" {
		t.Errorf("a part was put back before the refusal: data/host/controller.generation reads %q", got)
	}
}

// A snapshot that is incomplete or whose layout cyfr restore cannot invert
// refuses before any docker call, the project unchanged.
func TestRestoreRefusesASnapshotItCannotInvert(t *testing.T) {
	compose := shippedCompose(t)
	manifest := func(edit func(m map[string]any)) func(r *restoreScenario) {
		return func(r *restoreScenario) {
			var m map[string]any
			if err := json.Unmarshal([]byte(read(t, filepath.Join(r.dir, "snapshot.json"))), &m); err != nil {
				t.Fatal(err)
			}
			edit(m)
			data, _ := json.Marshal(m)
			if err := os.WriteFile(filepath.Join(r.dir, "snapshot.json"), data, 0600); err != nil {
				t.Fatal(err)
			}
		}
	}
	file := func(name, content string) func(r *restoreScenario) {
		return func(r *restoreScenario) {
			if err := os.WriteFile(filepath.Join(r.dir, name), []byte(content), 0600); err != nil {
				t.Fatal(err)
			}
		}
	}
	remove := func(name string) func(r *restoreScenario) {
		return func(r *restoreScenario) {
			if err := os.RemoveAll(filepath.Join(r.dir, name)); err != nil {
				t.Fatal(err)
			}
		}
	}
	cases := []struct {
		name    string
		breakIt func(r *restoreScenario)
		want    string
	}{
		{"no snapshot.json", remove("snapshot.json"), "incomplete snapshot"},
		{"not complete", manifest(func(m map[string]any) { m["complete"] = false }), "does not say complete"},
		{"no release", manifest(func(m map[string]any) { m["version"] = "" }), "names no release"},
		{"unknown adapter", manifest(func(m map[string]any) { m["storage_adapter"] = "gcs" }), "neither local nor s3"},
		{"unknown field", manifest(func(m map[string]any) { m["mounts"] = []string{"compendium"} }), "not a snapshot's"},
		{"unknown part", manifest(func(m map[string]any) { m["parts"] = append(m["parts"].([]any), "caddy") }), `lists "caddy"`},
		{"part twice", manifest(func(m map[string]any) { m["parts"] = append(m["parts"].([]any), "keyring") }), "twice"},
		{"part unlisted", manifest(func(m map[string]any) {
			m["parts"] = []any{"database", "database-wal", "storage", "scaffold", ".env", "compose"}
		}), "does not list the part keyring"},
		{"storage against s3", manifest(func(m map[string]any) { m["storage_adapter"] = "s3" }), "lists storage true"},
		{"host on local storage", func(r *restoreScenario) {
			manifest(func(m map[string]any) { m["parts"] = append(m["parts"].([]any), hostPart) })(r)
			if err := os.Mkdir(filepath.Join(r.dir, hostPart), 0700); err != nil {
				t.Fatal(err)
			}
		}, "lists host true"},
		{"no host part on s3", func(r *restoreScenario) {
			remove("storage")(r)
			manifest(func(m map[string]any) {
				m["storage_adapter"] = "s3"
				m["parts"] = []any{"database", "database-wal", "scaffold", "keyring", ".env", "compose"}
			})(r)
		}, "its storage adapter is s3, but snapshot.json lists host false"},
		{"host not a directory", func(r *restoreScenario) {
			remove("storage")(r)
			file(hostPart, "a file")(r)
			manifest(func(m map[string]any) {
				m["storage_adapter"] = "s3"
				m["parts"] = []any{"database", "database-wal", hostPart, "scaffold", "keyring", ".env", "compose"}
			})(r)
		}, "host is not a directory"},
		{"part missing", remove("database-wal"), "lists database-wal, which is not there"},
		{"entry unlisted", file("notes", "mine"), "holds notes"},
		{"database not a SQLite file", file("database", "not a database"), "the database is not a SQLite file"},
		{"keyring with no key", file("keyring", "OTHER='x'\n"), "its keyring file holds no CYFR_CRYPTO_KEYRING"},
		// An earlier release's snapshot held the key base its keyring was
		// derived from; nothing derives one now.
		{"keyring holding the key base alone", file("keyring", "CYFR_SECRET_KEY_BASE='"+keyBase+"'\n"), "its keyring file holds no CYFR_CRYPTO_KEYRING, the one key to its data. This release cannot restore it: restore a snapshot whose keyring file holds the CYFR's CYFR_CRYPTO_KEYRING"},
		{"no scaffold part", manifest(func(m map[string]any) {
			m["parts"] = []any{"database", "database-wal", "storage", "keyring", ".env", "compose"}
		}), "does not list the part scaffold"},
		{"scaffold file not managed", manifest(func(m map[string]any) { m["scaffold"] = []any{"docker-compose.yml"} }), "which cyfr update does not manage"},
		{"scaffold path outside", manifest(func(m map[string]any) { m["scaffold"] = []any{"../keeper.seccomp.json"} }), "which is no path in the project"},
		{"scaffold file twice", manifest(func(m map[string]any) { m["scaffold"] = append(m["scaffold"].([]any), "keeper.seccomp.json") }), "scaffold file keeper.seccomp.json twice"},
		{"scaffold file unlisted", file("scaffold/notes.md", "mine"), "scaffold/ holds notes.md"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			r := newRestoreScenario(t, compose, nil, nil)
			c.breakIt(r)
			before := read(t, filepath.Join(r.project, "docker-compose.yml"))
			out, err := r.restore(true)
			if err == nil || !strings.Contains(err.Error(), c.want) || !strings.Contains(err.Error(), "nothing was changed") {
				t.Fatalf("restore answered %v, want a refusal naming %q\n%s", err, c.want, out)
			}
			if log := r.log(); log != nil {
				t.Errorf("docker or the engine ran before the refusal:\n%s", strings.Join(log, "\n"))
			}
			r.configAsBefore(before, string(r.live))
		})
	}
}

// A configuration the snapshot does not fit refuses once the stack is
// stopped, before the live read and before any part is put back, and puts
// docker-compose.yml and .env back as they were: a mount under the storage
// root with no place in the snapshot, a mount that is no bind, a storage
// root holding the project, a keyring other than the snapshot's or another
// storage adapter.
func TestRestoreRefusesAConfigurationTheSnapshotDoesNotFit(t *testing.T) {
	compose := shippedCompose(t)
	nested := t.TempDir()
	cases := []struct {
		name    string
		breakIt func(r *restoreScenario)
		want    string
	}{
		{"unplaced mount", func(r *restoreScenario) {
			r.addVolume(map[string]any{"type": "bind", "source": nested, "target": "/app/data/elsewhere"})
		}, "no place storage/elsewhere"},
		{"mount of the wrong kind", func(r *restoreScenario) {
			r.addVolume(map[string]any{"type": "bind", "source": nested, "target": "/app/data/blobs/x"})
		}, "not a regular file"},
		{"no bind", func(r *restoreScenario) {
			r.addVolume(map[string]any{"type": "volume", "source": "cyfr-blobs", "target": "/app/data/blobs"})
		}, "volume mount at /app/data/blobs"},
		{"volumes_from", func(r *restoreScenario) { r.setService("volumes_from", []string{"service:other"}) }, "volumes_from"},
		{"a storage root holding the project", func(r *restoreScenario) {
			r.setService("volumes", []map[string]any{{"type": "bind", "source": r.project, "target": "/app/data"}})
		}, "holds the project or the snapshot"},
		{"another keyring", func(r *restoreScenario) {
			env := map[string]any{"CYFR_SECRET_KEY_BASE": keyBase, "CYFR_CRYPTO_KEYRING": `{"keys":[]}`}
			r.setService("environment", env)
		}, "its CYFR_CRYPTO_KEYRING is not the one"},
		{"a keyring setting missing", func(r *restoreScenario) {
			r.setService("environment", map[string]any{"CYFR_SECRET_KEY_BASE": keyBase})
		}, "holds; set it as that file holds it, so the restored data can be read: a new keyring cannot read it"},
		{"another storage", func(r *restoreScenario) {
			r.setService("environment", map[string]any{"CYFR_SECRET_KEY_BASE": keyBase, "CYFR_CRYPTO_KEYRING": keyring, "CYFR_STORAGE": "s3"})
		}, "its storage is s3"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			r := newRestoreScenario(t, compose, nil, nil)
			c.breakIt(r)
			r.edit(".env", editedEnv)
			r.edit("data/blobs/new", "written after the snapshot")
			before := read(t, filepath.Join(r.project, "docker-compose.yml"))
			out, err := r.restore(true)
			if err == nil || !strings.Contains(err.Error(), c.want) || !strings.Contains(err.Error(), "left stopped") || !strings.Contains(err.Error(), "as they were") {
				t.Fatalf("restore answered %v, want a refusal naming %q\n%s", err, c.want, out)
			}
			if strings.Contains(err.Error()+out, "keyring-secret-value") {
				t.Errorf("the refusal holds a secret")
			}
			r.stoppedUndeclared()
			if slices.Contains(r.log(), profiles+testOffline+testLive) {
				t.Errorf("the restore read the live slots of a configuration it refuses")
			}
			r.configAsBefore(before, editedEnv)
			if got := read(t, filepath.Join(r.project, "data", "blobs", "new")); got != "written after the snapshot" {
				t.Errorf("a part was put back before the refusal")
			}
		})
	}
}

// `cyfr restore` takes exactly one argument, a snapshot directory; anything
// else is a usage error before anything is read or stopped.
func TestRestoreUsage(t *testing.T) {
	if err := restoreCmd.Args(restoreCmd, nil); err == nil {
		t.Error("cyfr restore with no argument was accepted")
	}
	if err := restoreCmd.Args(restoreCmd, []string{"a", "b"}); err == nil {
		t.Error("cyfr restore with two arguments was accepted")
	}
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	for _, bad := range []string{filepath.Join(r.project, "backups", "missing"), filepath.Join(r.project, "docker-compose.yml")} {
		err := runRestore(context.Background(), bad, true, &bytes.Buffer{}, &bytes.Buffer{})
		if err == nil || !strings.Contains(err.Error(), "Usage: cyfr restore <snapshot>") {
			t.Errorf("cyfr restore %s answered %v", bad, err)
		}
	}
	if log := r.log(); log != nil {
		t.Errorf("docker ran:\n%s", strings.Join(log, "\n"))
	}
}

// A folder that holds no compose file is no CYFR's: the restore refuses
// before anything is read or stopped, as no CYFR set up on this computer.
func TestRestoreRefusesAFolderWithNoComposeFile(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	if err := os.Remove(filepath.Join(r.project, "docker-compose.yml")); err != nil {
		t.Fatal(err)
	}
	t.Setenv(folderVar, r.project)
	err := runCommandLine(t, "restore", r.dir)
	if want := noCYFR(r.project); err == nil || err.Error() != want.Error() {
		t.Errorf("cyfr restore with no compose file answered %v, want %q", err, want)
	}
	if log := r.log(); log != nil {
		t.Errorf("docker ran:\n%s", strings.Join(log, "\n"))
	}
}

// A restore refuses while another command holds the stack's lock, naming
// it, before any docker call; and does nothing while recovery leaves a
// change unfinished.
func TestRestoreSharesTheStacksLock(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.engine.holder = "update"
	err := runRestore(context.Background(), r.dir, true, &bytes.Buffer{}, &bytes.Buffer{})
	if err == nil || !strings.Contains(err.Error(), "Another cyfr command holds CYFR's lock (`update`)") {
		t.Errorf("a restore beside a held lock answered %v", err)
	}
	if log := r.log(); log != nil {
		t.Errorf("docker ran:\n%s", strings.Join(log, "\n"))
	}
	r.engine.holder = ""

	r.engine.resume = []access.Receipt{{RequestID: strings.Repeat("e", 32), Op: "switch", State: "accepted", Phase: "uncertain", Code: "access_uncertain", Payload: map[string]string{"observed": "caddy"}}}
	err = runRestore(context.Background(), r.dir, true, &bytes.Buffer{}, &bytes.Buffer{})
	if want := access.Refuse("access_uncertain", map[string]string{"observed": "caddy"}).Message(); err == nil || err.Error() != want {
		t.Errorf("a restore after an unfinished recovery answered %v, want %q", err, want)
	}
	if calls := r.dockerLog(); calls != nil {
		t.Errorf("docker ran:\n%s", strings.Join(calls, "\n"))
	}
}

// TestRestoreProcessHelper is `cyfr restore` in a process of its own, for
// TestRestoreCrashLeavesTheCellBarredOrUntouched to kill; it runs only
// under that test.
func TestRestoreProcessHelper(t *testing.T) {
	snapshot := os.Getenv("CYFR_TEST_RESTORE_SNAPSHOT")
	if snapshot == "" {
		t.Skip("run by TestRestoreCrashLeavesTheCellBarredOrUntouched")
	}
	useFakeEngine(t)
	if err := runRestore(context.Background(), snapshot, true, os.Stdout, os.Stderr); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	os.Exit(0)
}

// A restore killed at any step leaves a cell that either is untouched
// (killed before the bar) or is barred from starting: .env carries the bar,
// so 'cyfr up' refuses and the image's entrypoint refuses every new
// container, and the stopped cyfr container that predates the bar is gone
// before anything of the snapshot lands. Killed once the restore is
// declared, the bar is down. Run again, the restore puts every part back
// and declares it.
func TestRestoreCrashLeavesTheCellBarredOrUntouched(t *testing.T) {
	compose := shippedCompose(t)
	for _, c := range []struct {
		kill string
		// barred: the bar is up; landed: the parts are back.
		barred, landed bool
	}{
		{"stop-cyfr", false, false},
		{"rm", true, false},
		{"config", true, false},
		{"eval", true, false},
		{"mark", true, true},
		{"up", false, true},
	} {
		t.Run(c.kill, func(t *testing.T) {
			r := newRestoreScenario(t, compose, nil, nil)
			r.edit(".env", editedEnv)
			r.edit("data/blobs/x", "rewritten")
			r.answer(c.kill+".kill", "")
			cmd := exec.Command(os.Args[0], "-test.run=^TestRestoreProcessHelper$", "-test.count=1")
			cmd.Env = append(os.Environ(), "CYFR_TEST_RESTORE_SNAPSHOT="+r.dir)
			out, err := cmd.CombinedOutput()
			var exit *exec.ExitError
			if !errors.As(err, &exit) || exit.Sys().(syscall.WaitStatus).Signal() != syscall.SIGKILL {
				t.Fatalf("the restore was not killed at %s (%v):\n%s", c.kill, err, out)
			}

			log := r.log()
			rm := slices.Index(log, profiles+"rm --force cyfr")
			if c.kill != "stop-cyfr" && (rm < 0 || slices.Index(log, r.stagedConfig()) >= 0 && slices.Index(log, r.stagedConfig()) < rm) {
				t.Errorf("the stopped cyfr container was not removed before the configuration read:\n%s", strings.Join(log, "\n"))
			}
			snapshot, barred := restoreBarred(filepath.Join(r.project, ".env"))
			if barred != c.barred || barred && snapshot != r.dir {
				t.Errorf("killed at %s, .env bars %q (%v), want barred %v", c.kill, snapshot, barred, c.barred)
			}
			if got, want := read(t, filepath.Join(r.project, "data", "blobs", "x")), map[bool]string{true: "blob", false: "rewritten"}[c.landed]; got != want {
				t.Errorf("killed at %s, blobs/x holds %q, want %q", c.kill, got, want)
			}
			switch {
			case c.barred:
				r.barred()
			case !c.landed:
				if got := read(t, filepath.Join(r.project, ".env")); got != editedEnv {
					t.Errorf("killed before the bar, .env holds %q, want it as it was", got)
				}
			default:
				if got := read(t, filepath.Join(r.project, ".env")); got != string(r.env) {
					t.Errorf("killed after the declaration, .env holds %q, want the snapshot's", got)
				}
			}

			// The lock dies with the restore that held it; the restore runs
			// again from the start and lowers the bar.
			if err := os.Remove(filepath.Join(r.fake, c.kill+".kill")); err != nil {
				t.Fatal(err)
			}
			if out, err := r.restore(true); err != nil {
				t.Fatalf("the restore run again: %v\n%s", err, out)
			}
			if _, barred := restoreBarred(filepath.Join(r.project, ".env")); barred {
				t.Errorf("the restore run again left the bar up")
			}
			if got := read(t, filepath.Join(r.project, "data", "blobs", "x")); got != "blob" {
				t.Errorf("the restore run again left blobs/x %q", got)
			}
		})
	}
}

// A snapshot's compose file that does not give the cyfr service .env
// refuses before any part lands: nothing would bar a start. The two files
// go back as they were, which lowers the bar.
func TestRestoreRefusesAConfigurationTheBarCannotReach(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.edit(".env", editedEnv)
	r.edit("data/blobs/x", "rewritten")
	r.answer("config.nobar", "")
	before := read(t, filepath.Join(r.project, "docker-compose.yml"))
	out, err := r.restore(true)
	if err == nil || !strings.Contains(err.Error(), "does not take CYFR_RESTORE_INCOMPLETE from .env") || !strings.Contains(err.Error(), "nothing of the snapshot was put back") {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
	r.stoppedUndeclared()
	r.configAsBefore(before, editedEnv)
	if got := read(t, filepath.Join(r.project, "data", "blobs", "x")); got != "rewritten" {
		t.Errorf("a part was put back: blobs/x holds %q", got)
	}
}

// A legitimate snapshot can predate env_file: the update adds that field
// only after taking its snapshot. Kill restore at its read of the
// snapshot's configuration, before it can validate and reject that config.
// The compose file in place must still carry the durable bar to boot: the
// snapshot's, which would not, is staged beside it and never in place.
func TestRestoreKilledAtItsConfigurationReadLeavesComposeBarred(t *testing.T) {
	requireCompose(t)
	realDocker, err := exec.LookPath("docker")
	if err != nil {
		t.Fatal(err)
	}
	compose := string(shippedCompose(t))
	const envFile = "    env_file:\n      - .env\n"
	if !strings.Contains(compose, envFile) {
		t.Fatal("fixture no longer contains cyfr env_file")
	}
	compose = strings.Replace(compose, envFile, "", 1)
	// The old deployment can supply its settings explicitly rather than
	// loading the whole .env into the container; that is valid Compose.
	compose = strings.Replace(compose, "    environment:\n", "    environment:\n      - CYFR_SECRET_KEY_BASE="+keyBase+"\n      - 'CYFR_CRYPTO_KEYRING="+keyring+"'\n", 1)
	// The new release ships the repository's compose file, which loads .env.
	r := newRestoreScenario(t, []byte(compose), nil, func(s *updateScenario) { s.composes = map[string]string{"0.8.0": compose} })
	before := read(t, filepath.Join(r.project, "docker-compose.yml"))
	if before == compose {
		t.Fatal("update did not install its new compose configuration")
	}
	r.edit("data/blobs/x", "post-update bytes")
	r.answer("config.kill", "")
	cmd := exec.Command(os.Args[0], "-test.run=^TestRestoreProcessHelper$", "-test.count=1")
	cmd.Env = append(os.Environ(), "CYFR_TEST_RESTORE_SNAPSHOT="+r.dir)
	out, err := cmd.CombinedOutput()
	var exit *exec.ExitError
	if !errors.As(err, &exit) || exit.Sys().(syscall.WaitStatus).Signal() != syscall.SIGKILL {
		t.Fatalf("restore was not killed at config: %v\n%s", err, out)
	}
	if got := read(t, filepath.Join(r.project, "docker-compose.yml")); got == compose {
		t.Fatal("the snapshot's compose, which gives cyfr no bar, was put in place before its configuration was read")
	}
	if got := read(t, filepath.Join(r.project, stagedCompose)); got != compose {
		t.Fatal("the snapshot's compose was not staged beside docker-compose.yml")
	}
	if got := read(t, filepath.Join(r.project, "data/blobs/x")); got != "post-update bytes" {
		t.Fatalf("unexpected data replacement before config: %q", got)
	}
	if snapshot, barred := restoreBarred(filepath.Join(r.project, ".env")); !barred || snapshot != r.dir {
		t.Fatalf("host marker missing: %q, %v", snapshot, barred)
	}
	r.barred() // The CLI refuses; verify the independent container route.
	cmd = exec.Command(realDocker, "compose", "--project-directory", r.project, "-f", filepath.Join(r.project, "docker-compose.yml"), "config", "--format", "json")
	var stderr strings.Builder
	cmd.Stderr = &stderr
	out, err = cmd.Output()
	if err != nil {
		t.Fatalf("real compose config: %v\n%s", err, &stderr)
	}
	var config composeConfig
	if err := json.Unmarshal(out, &config); err != nil {
		t.Fatal(err)
	}
	got := serviceSetting(config.Services["cyfr"].Environment, restoreBarrier)
	if got != r.dir {
		t.Fatalf("snapshot compose is live over post-update data, but real Compose gives boot %s=%q; host .env is barred and declaration never ran", restoreBarrier, got)
	}

	// Run to its end, the restore refuses the snapshot whose compose file
	// gives cyfr no bar, and puts the configuration back as it was.
	if err := os.Remove(filepath.Join(r.fake, "config.kill")); err != nil {
		t.Fatal(err)
	}
	r.answer("config.nobar", "")
	if out, err := r.restore(true); err == nil || !strings.Contains(err.Error(), "does not take CYFR_RESTORE_INCOMPLETE from .env") {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
	if got := read(t, filepath.Join(r.project, "docker-compose.yml")); got != before {
		t.Error("the refused restore left another compose file in place")
	}
	if got := read(t, filepath.Join(r.project, stagedCompose)); got != "<absent>" {
		t.Error("the refused restore left its staged compose file")
	}
}

// restoreBarred reads the bar as compose gives it to the cyfr service's
// entrypoint: the last assignment, in any form, quoted or not; withBarrier
// takes every earlier assignment out, in any form, so the one it writes is
// the only one.
func TestRestoreBarReadsEveryAssignment(t *testing.T) {
	for text, want := range map[string]string{
		"A=1\n":                      "",
		"CYFR_RESTORE_INCOMPLETE=\n": "",
		"CYFR_RESTORE_INCOMPLETE='/p/backups/x'\n":                 "/p/backups/x",
		"CYFR_RESTORE_INCOMPLETE=\nCYFR_RESTORE_INCOMPLETE=/p/b\n": "/p/b",
		"CYFR_RESTORE_INCOMPLETE=/p/b\nCYFR_RESTORE_INCOMPLETE=\n": "",
		"export CYFR_RESTORE_INCOMPLETE=/p/b\n":                    "/p/b",
		"CYFR_RESTORE_INCOMPLETE: /p/b\n":                          "/p/b",
		"# CYFR_RESTORE_INCOMPLETE=/p/b\n":                         "",
	} {
		path := filepath.Join(t.TempDir(), ".env")
		if err := os.WriteFile(path, []byte(text), 0600); err != nil {
			t.Fatal(err)
		}
		if got, barred := restoreBarred(path); got != want || barred != (want != "") {
			t.Errorf("restoreBarred(%q) = %q, %v; want %q", text, got, barred, want)
		}
	}
	got := string(barredEnv(t, []byte("A=1\nexport CYFR_RESTORE_INCOMPLETE='old'\nB=2\nCYFR_RESTORE_INCOMPLETE: \n"), "/p/backups/x"))
	if want := "A=1\nB=2\nCYFR_RESTORE_INCOMPLETE=/p/backups/x\n"; got != want {
		t.Errorf("withBarrier answered %q, want %q", got, want)
	}
	if got := string(barredEnv(t, nil, "/p/b")); got != "CYFR_RESTORE_INCOMPLETE=/p/b\n" {
		t.Errorf("withBarrier of no .env answered %q", got)
	}
}

// restoreBarrierFixture is tests/fixtures/restore_barrier.json, the one
// definition of the restore's bar and its declaration the CLI, the
// release, the server's settings roster and the image's entrypoint each
// hold their side to.
type restoreBarrierFixture struct {
	Name           string `json:"name"`
	BarredExit     int    `json:"barred_exit"`
	DeclareExpr    string `json:"declare_expr"`
	DeclaredPrefix string `json:"declared_prefix"`
	CountPrefix    string `json:"count_prefix"`
	IDPattern      string `json:"id_pattern"`
	Outputs        struct {
		Accepted []struct {
			Why      string     `json:"why"`
			Output   string     `json:"output"`
			Declared [][]string `json:"declared"`
		} `json:"accepted"`
		Refused []struct {
			Why    string `json:"why"`
			Output string `json:"output"`
		} `json:"refused"`
	} `json:"outputs"`
}

func readRestoreBarrierFixture(t *testing.T) restoreBarrierFixture {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "tests", "fixtures", "restore_barrier.json"))
	if err != nil {
		t.Fatalf("read the fixture: %v", err)
	}
	var f restoreBarrierFixture
	if err := json.Unmarshal(raw, &f); err != nil {
		t.Fatal(err)
	}
	if f.Name == "" || f.BarredExit == 0 || f.DeclareExpr == "" || f.DeclaredPrefix == "" || f.CountPrefix == "" || f.IDPattern == "" || len(f.Outputs.Accepted) == 0 || len(f.Outputs.Refused) == 0 {
		t.Fatalf("the fixture lacks what this test reads: %+v", f)
	}
	return f
}

// The bar's name, the declaration the restore runs, the lines it reads
// back and the offline eval's form are the shared fixture's: the
// scenario tests hold every offline eval to testOffline and the
// declaration to testMark and testMarked, and this holds them to the
// fixture.
func TestRestoreBarrierIsTheSharedFixture(t *testing.T) {
	f := readRestoreBarrierFixture(t)
	for _, c := range []struct{ what, got, want string }{
		{"restoreBarrier", restoreBarrier, f.Name},
		{"markRestoreExpr", markRestoreExpr, f.DeclareExpr},
		{"restoreDeclared", restoreDeclared, f.DeclaredPrefix},
		{"restoreCount", restoreCount, f.CountPrefix},
		{"restoreIDPattern", restoreIDPattern.String(), f.IDPattern},
		{"testMark", testMark, f.DeclareExpr},
		{"testMarked", testMarked, f.DeclaredPrefix + "scenarioscenario:" + testRestored + "\n" + f.CountPrefix + "1\n"},
		{"testOffline", testOffline, "run --rm --no-deps -T -e " + f.Name + "= cyfr bin/cyfr eval "},
	} {
		if c.got != c.want {
			t.Errorf("%s is %q; the fixture gives %q", c.what, c.got, c.want)
		}
	}
}

// The restore reads each of the shared fixture's accepted outputs as the
// CYFRs it declares, in order, and refuses each refused one: a count
// that is not the number of lines before it, a run that declared some
// CYFRs and printed no count, one id alone or ids joined by commas (the
// form before every CYFR was named), and a CYFR declared twice.
func TestReadDeclarationReadsTheSharedVectors(t *testing.T) {
	f := readRestoreBarrierFixture(t)
	for _, v := range f.Outputs.Accepted {
		got, err := readDeclaration(v.Output)
		if err != nil {
			t.Errorf("%s: %q refused (%v)", v.Why, v.Output, err)
			continue
		}
		want := []declaredRestore{}
		for _, pair := range v.Declared {
			want = append(want, declaredRestore{pair[0], pair[1]})
		}
		if !slices.Equal(append([]declaredRestore{}, got...), want) {
			t.Errorf("%s: %q read as %v, want %v", v.Why, v.Output, got, want)
		}
	}
	for _, v := range f.Outputs.Refused {
		if got, err := readDeclaration(v.Output); err == nil {
			t.Errorf("%s: %q read as %v, want it refused", v.Why, v.Output, got)
		}
	}
}

// The image's entrypoint refuses to run anything while the bar is set,
// exiting as the shared fixture says, and runs the command when it is
// unset or empty, as the restore's own offline evals set it; it spells the
// fixture's name.
func TestEntrypointRefusesWhileTheRestoreIsBarred(t *testing.T) {
	f := readRestoreBarrierFixture(t)
	entrypoint := filepath.Join("..", "..", "..", "docker-entrypoint.sh")
	source, err := os.ReadFile(entrypoint)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(source), `[ -n "${`+f.Name+`:-}" ]`) {
		t.Fatalf("docker-entrypoint.sh does not test %s", f.Name)
	}
	bin := t.TempDir()
	ran := filepath.Join(bin, "ran")
	for name, body := range map[string]string{
		"setpriv": "#!/bin/sh\necho \"$@\" > " + ran + "\n",
		"chown":   "#!/bin/sh\nexit 0\n",
	} {
		if err := os.WriteFile(filepath.Join(bin, name), []byte(body), 0755); err != nil {
			t.Fatal(err)
		}
	}
	run := func(env ...string) (string, error) {
		os.Remove(ran)
		cmd := exec.Command("sh", entrypoint, "bin/cyfr", "start")
		cmd.Env = append([]string{"PATH=" + bin + string(os.PathListSeparator) + os.Getenv("PATH")}, env...)
		out, err := cmd.CombinedOutput()
		return string(out), err
	}
	out, err := run(f.Name + "=/p/backups/20261016T120000Z")
	var exit *exec.ExitError
	if !errors.As(err, &exit) || exit.ExitCode() != f.BarredExit || !strings.Contains(out, "has not been declared") || !strings.Contains(out, "cyfr restore /p/backups/20261016T120000Z") {
		t.Errorf("the barred entrypoint answered %v:\n%s", err, out)
	}
	if _, err := os.Stat(ran); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("the barred entrypoint ran its command")
	}
	for _, env := range [][]string{nil, {f.Name + "="}} {
		if out, err := run(env...); err != nil {
			t.Errorf("the entrypoint with %v answered %v:\n%s", env, err, out)
		}
		if got := read(t, ran); !strings.Contains(got, "bin/cyfr start") {
			t.Errorf("the entrypoint with %v ran %q, want the command", env, got)
		}
	}
}

// The image's entrypoint chowns the data mount and no other: ./aqua is
// the operator's to edit and cyfr update's to write, and the server only
// reads it.
func TestEntrypointLeavesTheAquaMountToItsOwner(t *testing.T) {
	bin := t.TempDir()
	chowned := filepath.Join(bin, "chowned")
	for name, body := range map[string]string{
		"setpriv": "#!/bin/sh\nexit 0\n",
		"chown":   "#!/bin/sh\necho \"$@\" >> " + chowned + "\n",
	} {
		if err := os.WriteFile(filepath.Join(bin, name), []byte(body), 0755); err != nil {
			t.Fatal(err)
		}
	}
	cmd := exec.Command("sh", filepath.Join("..", "..", "..", "docker-entrypoint.sh"), "bin/cyfr", "start")
	cmd.Env = []string{"PATH=" + bin + string(os.PathListSeparator) + os.Getenv("PATH")}
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("the entrypoint answered %v:\n%s", err, out)
	}
	if got, want := read(t, chowned), "-R app:app /app/data\n"; got != want {
		t.Errorf("the entrypoint chowned %q, want %q", got, want)
	}
}

// The image's entrypoint closes the data mount to every other account
// before the server starts, whatever modes the mount and what it holds
// have (a standing CYFR's, or a copy moved in), and as the server's user,
// once the mount is its own: only a folder's owner may set its mode. A
// mode refused is said in CYFR's words, and the server starts.
func TestEntrypointClosesTheDataMountToOtherAccounts(t *testing.T) {
	source, err := os.ReadFile(filepath.Join("..", "..", "..", "docker-entrypoint.sh"))
	if err != nil {
		t.Fatal(err)
	}
	const open = "cyfr: other accounts of this machine may be able to read CYFR's data/, because this disk or its owner does not let CYFR close it.\n"
	for _, c := range []struct{ name, chmod, mode, said string }{
		{"closed", `"$@"`, "drwx------", ""},
		{"refused", `echo "chmod: refused" >&2; exit 1`, "drwxr-xr-x", open},
	} {
		t.Run(c.name, func(t *testing.T) {
			bin, data := t.TempDir(), filepath.Join(t.TempDir(), "data")
			if err := os.Mkdir(data, 0755); err != nil {
				t.Fatal(err)
			}
			// The umask narrows Mkdir's mode, never Chmod's.
			if err := os.Chmod(data, 0755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(data, "cyfr.db"), []byte("words"), 0644); err != nil {
				t.Fatal(err)
			}
			ran := filepath.Join(bin, "ran")
			for name, body := range map[string]string{
				"chown": `echo "chown $*" >>"$RAN"`,
				"setpriv": `echo "setpriv $*" >>"$RAN"
shift 3
if [ "$1" = chmod ]; then ` + c.chmod + `; else ls -ld "$DATA" >>"$RAN"; fi`,
			} {
				if err := os.WriteFile(filepath.Join(bin, name), []byte("#!/bin/sh\n"+body+"\n"), 0755); err != nil {
					t.Fatal(err)
				}
			}
			cmd := exec.Command("sh", "-c", strings.ReplaceAll(string(source), "/app/data", data), "docker-entrypoint.sh", "bin/cyfr", "start")
			cmd.Env = []string{"PATH=" + bin + string(os.PathListSeparator) + os.Getenv("PATH"), "RAN=" + ran, "DATA=" + data}
			out, err := cmd.CombinedOutput()
			if err != nil || string(out) != c.said {
				t.Errorf("the entrypoint answered %v and said %q, want %q", err, out, c.said)
			}
			as := "setpriv --reuid=app --regid=app --init-groups "
			want := "chown -R app:app " + data + "\n" + as + "chmod 0700 " + data + "\n" + as + "bin/cyfr start\n" + c.mode
			if got := read(t, ran); !strings.HasPrefix(got, want) {
				t.Errorf("the entrypoint ran\n%s\nwant the mount given to the server's user, closed by it, then the server on it at %s:\n%s", got, c.mode, want)
			}
		})
	}
}

// The staged configuration is read as compose will read it in place: with
// the project's override file after it. COMPOSE_FILE in cyfr's environment
// names nothing, since the engine's runner takes every COMPOSE_* out of a
// docker call's.
func TestRestoreReadsTheStagedConfigurationAsComposeWill(t *testing.T) {
	compose := shippedCompose(t)
	r := newRestoreScenario(t, compose, nil, nil)
	r.edit("docker-compose.override.yml", "services: {}\n")
	t.Setenv("COMPOSE_FILE", "other.yml")
	if out, err := r.restore(false); err != nil {
		t.Fatalf("restore: %v\n%s", err, out)
	}
	if !slices.Contains(r.log(), r.stagedConfig("docker-compose.override.yml")) {
		t.Errorf("the staged configuration was read without the override file:\n%s", strings.Join(r.log(), "\n"))
	}
}

// A snapshot's .env becomes the project's, so the restore refuses it as
// the engine refuses a home's .env (access.CheckEnvFile), with its
// sentence, before anything stops: a COMPOSE_* setting in any form, and a
// head that does not boot, its CYFR_PUBLIC_URL not its host's, or no
// CYFR_BROWSER at all.
func TestRestoreRefusesASnapshotEnvTheEngineRefusesBeforeAnythingStops(t *testing.T) {
	compose := shippedCompose(t)
	for name, edit := range map[string]func(env string) string{
		"COMPOSE_FILE":                func(env string) string { return env + "COMPOSE_FILE=other.yml\n" },
		"export COMPOSE_PROFILES":     func(env string) string { return env + "export COMPOSE_PROFILES=domain\n" },
		"COMPOSE_PROJECT_NAME: other": func(env string) string { return env + "COMPOSE_PROJECT_NAME: other\n" },
		"a public URL not the host's": func(env string) string {
			return strings.Replace(env, "CYFR_PUBLIC_URL=https://cyfr.example.com\n", "CYFR_PUBLIC_URL=https://elsewhere.example.com\n", 1)
		},
		"no CYFR_BROWSER": func(env string) string { return strings.Replace(env, "CYFR_BROWSER=domain\n", "", 1) },
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, compose, nil, nil)
			snapshotEnv := filepath.Join(r.dir, ".env")
			edited := edit(string(r.env))
			if edited == string(r.env) {
				t.Fatalf("the edit changed nothing in %q", r.env)
			}
			if err := os.WriteFile(snapshotEnv, []byte(edited), 0600); err != nil {
				t.Fatal(err)
			}
			var refusal *access.Refusal
			if !errors.As(access.CheckEnvFile(snapshotEnv), &refusal) {
				t.Fatalf("the engine does not refuse the snapshot's .env:\n%s", edited)
			}
			r.edit("data/blobs/x", "rewritten")
			before := read(t, filepath.Join(r.project, "docker-compose.yml"))
			out, err := r.restore(true)
			if err == nil || !strings.Contains(err.Error(), refusal.Message()) || !strings.Contains(err.Error(), "nothing was changed") {
				t.Fatalf("restore answered %v, want the refusal %q\n%s", err, refusal.Message(), out)
			}
			if log := r.log(); log != nil {
				t.Errorf("docker or the engine ran before the refusal:\n%s", strings.Join(log, "\n"))
			}
			r.configAsBefore(before, string(r.live))
		})
	}
}

// All four default override filenames are tested with docker-compose.yml
// as the sole base file. Explicit -f selection must resolve the same
// configuration that a normal compose invocation sees after publication.
func TestRestoreStagedComposeResolvesAsTheDefaultOverrideSet(t *testing.T) {
	requireCompose(t)
	for _, override := range []string{"compose.override.yml", "compose.override.yaml", "docker-compose.override.yml", "docker-compose.override.yaml"} {
		t.Run(override, func(t *testing.T) {
			t.Chdir(t.TempDir())
			const base = "services:\n  cyfr:\n    image: alpine:3.22\n    env_file: [.env]\n"
			for name, content := range map[string]string{
				"docker-compose.yml": base,
				stagedCompose:        base,
				".env":               restoreBarrier + "=/snapshot\n",
				override:             "services:\n  cyfr:\n    environment:\n      " + restoreBarrier + ": ''\n      CYFR_DATA_PATH: /custom-data\n",
			} {
				if err := os.WriteFile(name, []byte(content), 0600); err != nil {
					t.Fatal(err)
				}
			}
			// A snapshot that holds no seccomp profile: publishCompose puts
			// none in place.
			r := &restorer{snap: &snapshotFiles{dir: t.TempDir()}}
			args, err := r.stagedComposeArgs("config", "--format", "json")
			if err != nil {
				t.Fatal(err)
			}
			staged := composeConfigOf(t, args...).Services["cyfr"]
			if err := r.publishCompose(); err != nil {
				t.Fatal(err)
			}
			active := composeConfigOf(t, "compose", "config", "--format", "json").Services["cyfr"]
			if !reflect.DeepEqual(staged.Environment, active.Environment) {
				t.Fatalf("staged resolution differs from default Compose with %s: barrier staged=%q active=%q; data path staged=%q active=%q", override,
					serviceSetting(staged.Environment, restoreBarrier), serviceSetting(active.Environment, restoreBarrier),
					serviceSetting(staged.Environment, "CYFR_DATA_PATH"), serviceSetting(active.Environment, "CYFR_DATA_PATH"))
			}
		})
	}
}

// The restore's staged read selects what the engine's own compose calls
// select but the file: the same project and the same profiles of the
// head, through the real engine and Docker Compose.
func TestRestoreStagedReadSelectsAsTheEngine(t *testing.T) {
	requireCompose(t)
	dir := filepath.Join(t.TempDir(), "_My.Home-1")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	t.Chdir(dir)
	for name, content := range map[string]string{
		"docker-compose.yml": "services:\n  cyfr:\n    image: alpine:3.22\n    env_file: [.env]\n  caddy:\n    image: alpine:3.22\n    profiles: [domain]\n",
		".env":               "CYFR_BROWSER=domain\nCYFR_HOST=cyfr.example.com\nCYFR_PUBLIC_URL=https://cyfr.example.com\n" + testLinkLine,
	} {
		if err := os.WriteFile(name, []byte(content), 0600); err != nil {
			t.Fatal(err)
		}
	}
	useRealEngine(t, nil)
	e, err := openEngine(".")
	if err != nil {
		t.Fatal(err)
	}
	unlock, err := e.Lock("test")
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	head, err := e.Head()
	if err != nil {
		t.Fatal(err)
	}
	engine, err := e.ComposeArgs(context.Background(), head, "ps")
	if err != nil {
		t.Fatal(err)
	}
	r := &restorer{updater: updater{head: head}}
	staged, err := r.stagedComposeArgs("ps")
	if err != nil {
		t.Fatal(err)
	}
	selection := func(args []string) []string {
		var kept []string
		for i := 0; i+1 < len(args); i++ {
			if args[i] == "-p" || args[i] == "--profile" || args[i] == "--project-directory" {
				kept = append(kept, args[i], args[i+1])
			}
		}
		return kept
	}
	if got, want := selection(staged), selection(engine); !slices.Equal(got, want) || !slices.Contains(want, "domain") {
		t.Errorf("the staged read selects %v, the engine's compose calls %v", got, want)
	}
}

// A file set compose would not load as the restore reads it refuses before
// anything lands: another main file name beside docker-compose.yml, or more
// than one override file.
func TestRestoreRefusesAComposeFileSetItCannotStage(t *testing.T) {
	compose := shippedCompose(t)
	for name, files := range map[string][]string{
		"another main file":  {"compose.yaml"},
		"two override files": {"compose.override.yml", "docker-compose.override.yml"},
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, compose, nil, nil)
			for _, file := range files {
				r.edit(file, "services: {}\n")
			}
			r.edit("data/blobs/x", "rewritten")
			before := read(t, filepath.Join(r.project, "docker-compose.yml"))
			out, err := r.restore(true)
			if err == nil || !strings.Contains(err.Error(), files[0]) || !strings.Contains(err.Error(), "nothing of the snapshot was put back") {
				t.Fatalf("restore answered %v\n%s", err, out)
			}
			r.stoppedUndeclared()
			r.configAsBefore(before, string(r.live))
			if slices.ContainsFunc(r.log(), func(line string) bool { return strings.Contains(line, " config ") }) {
				t.Errorf("the restore read a configuration it cannot stage:\n%s", strings.Join(r.log(), "\n"))
			}
		})
	}

	// A project whose one compose file has another name would not load
	// the docker-compose.yml the restore puts back beside it.
	r := newRestoreScenario(t, compose, nil, nil)
	if err := os.Rename(filepath.Join(r.project, "docker-compose.yml"), filepath.Join(r.project, "compose.yaml")); err != nil {
		t.Fatal(err)
	}
	out, err := r.restore(true)
	if err == nil || !strings.Contains(err.Error(), "the project's compose file is compose.yaml") || !strings.Contains(err.Error(), "nothing of the snapshot was put back") {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
	if slices.ContainsFunc(r.log(), func(line string) bool { return strings.Contains(line, " config ") }) {
		t.Errorf("the restore read a configuration it cannot stage:\n%s", strings.Join(r.log(), "\n"))
	}
}

// ownerFailedSwitchSnapshot is an update of the owner-profile stack
// (newOwnerProfileScenario) that failed after its switch, its snapshot to
// restore, with the fake docker swapped for restoreFakeDocker and its log
// cleared.
func ownerFailedSwitchSnapshot(t *testing.T) *restoreScenario {
	s := newOwnerProfileScenario(t)
	s.edit("data/cyfr.db", sqliteBytes)
	s.answer("up.exit", "1")
	if out, err := s.run(context.Background()); err == nil || !strings.Contains(err.Error(), "cyfr restore "+s.snapshotDir()) {
		t.Fatalf("update answered %v\n%s", err, out)
	}
	if err := os.WriteFile(filepath.Join(s.fake, "docker"), []byte(restoreFakeDocker), 0755); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"log", "state", "up.exit"} {
		if err := os.Remove(filepath.Join(s.fake, name)); err != nil {
			t.Fatal(err)
		}
	}
	s.answer("mark.out", testMarked)
	// The restore is a script's, which is asked nothing.
	askedOf(t, false, strings.NewReader(""))
	return &restoreScenario{updateScenario: s, dir: s.snapshotDir()}
}

// The restore of a snapshot of the owner-profile stack, whose builder
// and its guard run under a profile of their own, starts the snapshot's
// head alone and then says that the two are not started and the command
// that starts them.
func TestRestoreOfABuildsSnapshotSaysTheBuildsAreNotStarted(t *testing.T) {
	r := ownerFailedSwitchSnapshot(t)
	r.withProfiles(ownerProfiles)
	out, err := r.restore(true)
	if err != nil {
		t.Fatalf("restore: %v\n%s", err, out)
	}
	said := "\nThese services are not started, since .env selects none of their profiles: builder, builder-guard; 'docker compose --profile builds up -d builder builder-guard' starts them.\n"
	if !strings.HasSuffix(out, said) || strings.Count(out, said) != 1 {
		t.Errorf("the restore did not end saying once %q:\n%s", said, out)
	}
	for _, line := range r.log() {
		if strings.Contains(line, " up ") && strings.Contains(line, "builder") {
			t.Errorf("the restore ran %q", line)
		}
	}
}

// Every read of the stack's configuration holds the keys it yields before
// anything of it is echoed: the owner-profile stack's own services are read
// before the stop, and a Compose warning there that quotes the key base,
// which only the project's compose file supplies, not the snapshot's, shows
// it nowhere.
func TestRestoreShowsNoKeyComposeSuppliesInItsWarnings(t *testing.T) {
	const projectKeyBase = "kb-project-only-fedcba9876543210"
	r := ownerFailedSwitchSnapshot(t)
	r.withProfiles(ownerProfiles)
	snapshot := read(t, filepath.Join(r.fake, "config.out"))
	project := strings.Replace(snapshot, keyBase, projectKeyBase, 1)
	if project == snapshot {
		t.Fatal("the configuration answer holds no key base to replace")
	}
	r.answer("config-project.out", project)
	r.answer("config-project.err", "warning: a value beside "+projectKeyBase+" is not used\n")
	out, err := r.restore(true)
	if err != nil {
		t.Fatalf("restore: %v\n%s", err, out)
	}
	if strings.Contains(out, projectKeyBase) {
		t.Errorf("the restore showed the key base the project's Compose supplies:\n%s", out)
	}
	if !strings.Contains(out, "warning: a value beside <redacted> is not used") {
		t.Errorf("the restore did not show Compose's warning, redacted:\n%s", out)
	}
}

// A restore left stopped says 'cyfr up' starts it and, since that starts
// none of the services under the stack's own profiles, which they are and
// what starts them.
func TestARestoreLeftStoppedSaysTheBuildsAreNotStarted(t *testing.T) {
	r := ownerFailedSwitchSnapshot(t)
	r.withProfiles(ownerProfiles)
	out, err := r.restore(false)
	if err != nil {
		t.Fatalf("restore: %v\n%s", err, out)
	}
	said := "The stack is left stopped (--no-start); start it with 'cyfr up'.\nThese services are not started, since .env selects none of their profiles: builder, builder-guard; 'docker compose --profile builds up -d builder builder-guard' starts them.\n"
	if !strings.HasSuffix(out, said) || strings.Count(out, said) != 1 {
		t.Errorf("the restore did not end saying once %q:\n%s", said, out)
	}
}

// hostingMarked is the declaration in hostingData's two CYFRs, as
// Cyfr.Release.mark_restore/0 prints it, each line right after its mark.
const hostingMarked = "CYFR_RESTORE_ID=aaaaaaaaaaaaaaaa:rst_a\nCYFR_RESTORE_ID=bbbbbbbbbbbbbbbb:rst_b\nCYFR_RESTORE_DECLARED=2\n"

// newHostingRestore takes a hosting machine's backup (newHostingScenario,
// env set on the service) and answers it as a restore scenario, its fake
// docker restoreFakeDocker with its log cleared, the declaration answering
// hostingMarked.
func newHostingRestore(t *testing.T, env map[string]string) *restoreScenario {
	t.Helper()
	s := newHostingScenario(t, env)
	if out, err := s.backup(); err != nil {
		t.Fatalf("backup: %v\n%s", err, out)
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
		if err := os.Remove(filepath.Join(s.fake, name)); err != nil && !errors.Is(err, fs.ErrNotExist) {
			t.Fatal(err)
		}
	}
	s.answer("mark.out", hostingMarked)
	return r
}

// hostingMovedOn changes the machine's storage after the snapshot: A's
// database and its secrets rewritten and its -shm gone, a log beside B's
// database it did not have, a CYFR made since, the index moved on, and
// the secrets folders opened to every reader.
func (r *restoreScenario) hostingMovedOn() {
	r.t.Helper()
	data := filepath.Join(r.project, "data")
	r.edit("data/cyfrs/aaaaaaaaaaaaaaaa/cyfr.db", sqliteDatabase+" of A, moved on")
	r.edit("data/cyfrs/aaaaaaaaaaaaaaaa/secrets/keyring.json", `{"primary":"k","keys":{"k":"since"}}`)
	r.edit("data/cyfrs/bbbbbbbbbbbbbbbb/cyfr.db-wal", "a log of B's written since")
	r.edit("data/cyfrs/cccccccccccccccc/cyfr.db", sqliteDatabase+" of a CYFR made since")
	r.edit("data/host/index.db", sqliteDatabase+" the index, moved on")
	if err := os.Remove(filepath.Join(data, "cyfrs", "aaaaaaaaaaaaaaaa", "cyfr.db-shm")); err != nil {
		r.t.Fatal(err)
	}
	hostingModes(r.t, data, 0755, 0644)
}

// hostingAsTaken fails unless data/ holds the hosting machine as the
// snapshot took it: every CYFR's database with its -wal and -shm as they
// were, nothing of a CYFR made since, and each secrets folder 0700 with
// its files 0600.
func (r *restoreScenario) hostingAsTaken() {
	r.t.Helper()
	data := filepath.Join(r.project, "data")
	got := folderOf(r.t, data)
	for rel, content := range hostingData {
		if got[rel] != content {
			r.t.Errorf("data/%s holds %q after the restore, want %q", rel, got[rel], content)
		}
	}
	for _, rel := range []string{"cyfrs/bbbbbbbbbbbbbbbb/cyfr.db-wal", "cyfrs/bbbbbbbbbbbbbbbb/cyfr.db-shm", "cyfrs/cccccccccccccccc"} {
		if _, there := got[rel]; there {
			r.t.Errorf("data/%s is still there after the restore", rel)
		}
	}
	for _, secrets := range hostingSecrets {
		info, err := os.Stat(filepath.Join(data, secrets))
		if err != nil || info.Mode().Perm() != 0700 {
			r.t.Errorf("data/%s is %v (%v) after the restore, want 0700", secrets, info.Mode().Perm(), err)
		}
		entries, _ := os.ReadDir(filepath.Join(data, secrets))
		for _, e := range entries {
			if info, err := e.Info(); err != nil || info.Mode().Perm() != 0600 {
				r.t.Errorf("data/%s/%s is %v (%v) after the restore, want 0600", secrets, e.Name(), info.Mode().Perm(), err)
			}
		}
	}
}

// A hosting machine's restore puts every CYFR and the host's state back
// as the snapshot took them, each CYFR's database with its -wal and -shm
// together and its secrets 0700 with their files 0600, on local storage
// with the storage root and on S3 storage as the parts host and cyfrs;
// reads the live holders of every CYFR's file, never skipped for want of
// one database; places, moves and writes no CYFR's database alone; and
// declares the restore in each CYFR, naming each, before the start.
func TestRestoreOfAHostingMachinePutsEveryCYFRBackAndDeclaresEach(t *testing.T) {
	for _, storage := range []string{"local", "s3"} {
		t.Run(storage, func(t *testing.T) {
			r := newHostingRestore(t, map[string]string{"CYFR_STORAGE": storage})
			r.hostingMovedOn()
			out, err := r.restore(true)
			if err != nil {
				t.Fatalf("restore: %v\n%s", err, out)
			}
			r.hostingAsTaken()
			if !strings.Contains(out, "Declared restore rst_a in CYFR aaaaaaaaaaaaaaaa, rst_b in CYFR bbbbbbbbbbbbbbbb; the first start of each") {
				t.Errorf("the output does not name each CYFR's restore:\n%s", out)
			}
			log := r.shortLog()
			live, mark, up := slices.Index(log, profiles+testOffline+testLive), slices.Index(log, profiles+testOffline+testMark), slices.Index(log, profiles+"up -d")
			if live < 0 || mark < live || up < mark {
				t.Errorf("the live read, the declaration and the start did not run in that order:\n%s", strings.Join(log, "\n"))
			}
			for _, line := range log {
				if strings.Contains(line, "cyfr.db") {
					t.Errorf("a CYFR's database was placed or written on its own: %s", line)
				}
			}
			if read(t, filepath.Join(r.project, ".env")) != string(r.env) {
				t.Errorf(".env is not the snapshot's after the restore")
			}
		})
	}
}

// With no CYFR held, the declaration declares none, and that is a declared
// restore: the bar is lowered and the stack starts.
func TestRestoreOfAHostingMachineHoldingNoCYFRDeclaresNone(t *testing.T) {
	r := newHostingRestore(t, nil)
	r.answer("mark.out", "CYFR_RESTORE_DECLARED=0\n")
	out, err := r.restore(true)
	if err != nil {
		t.Fatalf("restore: %v\n%s", err, out)
	}
	if !strings.Contains(out, "Declared restore of no CYFR: this machine holds none.\n") {
		t.Errorf("the output does not say the restore was declared in no CYFR:\n%s", out)
	}
	if _, barred := restoreBarred(filepath.Join(r.project, ".env")); barred {
		t.Errorf(".env still bars the restore")
	}
	if !slices.Contains(r.log(), profiles+"up -d") {
		t.Errorf("the stack was not started:\n%s", strings.Join(r.log(), "\n"))
	}
}

// A declaration killed after it declared A, B undeclared, leaves the bar,
// so no CYFR starts; the same restore run again puts every part back and
// declares both.
func TestRestoreOfAHostingMachineKilledAfterAsMarkStaysBarredAndDeclaresBothWhenRunAgain(t *testing.T) {
	r := newHostingRestore(t, nil)
	r.answer("mark.out", "CYFR_RESTORE_ID=aaaaaaaaaaaaaaaa:rst_a\n")
	r.answer("mark.exit", "137")
	out, err := r.restore(true)
	if err == nil || !strings.Contains(err.Error(), "could not be declared") || !strings.Contains(err.Error(), "barred from starting undeclared") {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
	r.barred()
	if slices.ContainsFunc(r.log(), func(line string) bool { return strings.Contains(line, " up ") }) {
		t.Fatalf("the undeclared restore started the stack")
	}

	r.hostingMovedOn()
	r.answer("mark.out", hostingMarked)
	r.answer("mark.exit", "0")
	out, err = r.restore(true)
	if err != nil {
		t.Fatalf("the restore run again: %v\n%s", err, out)
	}
	r.hostingAsTaken()
	if !strings.Contains(out, "Declared restore rst_a in CYFR aaaaaaaaaaaaaaaa, rst_b in CYFR bbbbbbbbbbbbbbbb;") {
		t.Errorf("the restore run again does not declare both:\n%s", out)
	}
	if _, barred := restoreBarred(filepath.Join(r.project, ".env")); barred {
		t.Errorf(".env still bars the restore run again")
	}
}

// A hosting machine's restore refuses while a server holds any CYFR's
// file, naming that CYFR, before any part is put back.
func TestRestoreOfAHostingMachineRefusesALiveHolderNamingItsCYFR(t *testing.T) {
	r := newHostingRestore(t, nil)
	r.hostingMovedOn()
	r.answer("eval.live", "1000")
	r.answer("eval-live.out", "CYFR_LIVE_SLOTS="+`{"release":"0.8.0","slots":[{"instance":"bbbbbbbbbbbbbbbb","node":"cyfr@elsewhere","owner":"o9","release":"0.8.0","lease_until":"2026-10-16T12:00:10Z"}]}`+"\n")
	out, err := r.restore(true)
	if err == nil || !strings.Contains(err.Error(), "A server is still live on a CYFR's database") || !strings.Contains(err.Error(), "CYFR bbbbbbbbbbbbbbbb (held by cyfr@elsewhere, release 0.8.0)") {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
	r.stoppedUndeclared()
	if got := read(t, filepath.Join(r.project, "data", "cyfrs", "aaaaaaaaaaaaaaaa", "cyfr.db")); got != sqliteDatabase+" of A, moved on" {
		t.Errorf("a part was put back before the refusal: A's database reads %q", got)
	}
}

// A declaration the release refuses, as Cyfr.Release.mark_restore/0
// refuses a machine one of whose CYFRs' secrets do not read, is said in
// the restore's refusal in the release's own words, redacted, not only as
// a failed exit; the restore stays barred.
func TestRestoreSaysTheReleasesRefusalOfTheDeclaration(t *testing.T) {
	r := newHostingRestore(t, nil)
	said := "The hosted CYFR bbbbbbbbbbbbbbbb's secrets at /app/data/cyfrs/bbbbbbbbbbbbbbbb/secrets do not read (keyring: The CYFR's secrets/keyring.json cannot be read (eacces).), so this machine's CYFRs cannot be listed for a backup, an update or a restore; nothing was changed. Put that folder back from a backup, or remove the CYFR with Enterprise.Hosting.Operator.remove(\"bbbbbbbbbbbbbbbb\") while the stack runs, then run this again."
	r.answer("mark.out", "")
	r.answer("mark.err", "** (RuntimeError) "+said+"\n    (cyfr 0.8.0) lib/cyfr/release.ex:170: Cyfr.Release.mark_restore/0\n")
	r.answer("mark.exit", "1")
	out, err := r.restore(true)
	if err == nil || !strings.Contains(err.Error(), "could not be declared") || !strings.Contains(err.Error(), said) {
		t.Fatalf("restore answered %v, want the release's sentence in it\n%s", err, out)
	}
	r.barred()
}

// What a hosting machine's snapshot holds is its .env's to say: one whose
// .env sets CYFR_ENTERPRISE=on holds no database or keyring of its own
// and, on S3 storage, the part cyfrs; an ordinary one holds no cyfrs
// part.
func TestRestoreRefusesAHostingSnapshotItCannotInvert(t *testing.T) {
	manifest := func(r *restoreScenario, edit func(m map[string]any)) {
		var m map[string]any
		if err := json.Unmarshal([]byte(read(t, filepath.Join(r.dir, "snapshot.json"))), &m); err != nil {
			t.Fatal(err)
		}
		edit(m)
		data, _ := json.Marshal(m)
		if err := os.WriteFile(filepath.Join(r.dir, "snapshot.json"), data, 0600); err != nil {
			t.Fatal(err)
		}
	}
	add := func(r *restoreScenario, part, content string) {
		if err := os.WriteFile(filepath.Join(r.dir, part), []byte(content), 0600); err != nil {
			t.Fatal(err)
		}
		manifest(r, func(m map[string]any) { m["parts"] = append(m["parts"].([]any), part) })
	}
	for _, c := range []struct {
		name    string
		storage string
		breakIt func(r *restoreScenario)
		want    string
	}{
		{"a database of its own", "local", func(r *restoreScenario) { add(r, "database", sqliteBytes) }, "it is a hosting machine's (its .env sets CYFR_ENTERPRISE=on), whose CYFRs each keep their own database and keyring under the storage root, but snapshot.json lists database"},
		{"a keyring of its own", "local", func(r *restoreScenario) { add(r, "keyring", "CYFR_CRYPTO_KEYRING='x'\n") }, "but snapshot.json lists keyring"},
		{"no cyfrs part on s3", "s3", func(r *restoreScenario) {
			if err := os.RemoveAll(filepath.Join(r.dir, cyfrsPart)); err != nil {
				t.Fatal(err)
			}
			manifest(r, func(m map[string]any) {
				m["parts"] = slices.DeleteFunc(m["parts"].([]any), func(p any) bool { return p == cyfrsPart })
			})
		}, "its storage adapter is s3, but snapshot.json lists cyfrs false"},
		{"an ordinary .env", "s3", func(r *restoreScenario) {
			if err := os.WriteFile(filepath.Join(r.dir, ".env"), []byte(scenarioEnv), 0600); err != nil {
				t.Fatal(err)
			}
		}, "it is no hosting machine's (its .env does not set CYFR_ENTERPRISE=on), but snapshot.json lists cyfrs"},
		{"a setting it refuses", "local", func(r *restoreScenario) {
			if err := os.WriteFile(filepath.Join(r.dir, ".env"), []byte(scenarioEnv+"CYFR_ENTERPRISE=yes\n"), 0600); err != nil {
				t.Fatal(err)
			}
		}, "CYFR_ENTERPRISE"},
	} {
		t.Run(c.name, func(t *testing.T) {
			r := newHostingRestore(t, map[string]string{"CYFR_STORAGE": c.storage})
			c.breakIt(r)
			out, err := r.restore(true)
			if err == nil || !strings.Contains(err.Error(), c.want) || !strings.Contains(err.Error(), "nothing was changed") {
				t.Fatalf("restore answered %v, want a refusal naming %q\n%s", err, c.want, out)
			}
			if log := r.log(); log != nil {
				t.Errorf("docker or the engine ran before the refusal:\n%s", strings.Join(log, "\n"))
			}
		})
	}
}

// The snapshot's .env alone says a machine is a hosting one: a cyfr
// service whose configuration gives it no CYFR_ENTERPRISE still has every
// CYFR and the host's state put back.
func TestRestoreOfAHostingMachineTakesItsKindFromTheSnapshotAlone(t *testing.T) {
	for _, storage := range []string{"local", "s3"} {
		t.Run(storage, func(t *testing.T) {
			r := newHostingRestore(t, map[string]string{"CYFR_STORAGE": storage})
			r.editCyfr(func(cyfr map[string]any) { delete(cyfr["environment"].(map[string]any), release.EnterpriseVar) })
			r.hostingMovedOn()
			out, err := r.restore(true)
			if err != nil {
				t.Fatalf("restore: %v\n%s", err, out)
			}
			r.hostingAsTaken()
		})
	}
}
