// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/link"
	"gopkg.in/yaml.v3"
)

func TestRestoreReplacesLiveEnvWithUnknownSettings(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.edit(".env", string(r.live)+"CYFR_FUTURE_KEY=1\n")
	config := scenarioConfig(r.updateScenario, nil)
	config["networks"] = map[string]any{"default": map[string]any{
		"ipam": map[string]any{"config": []map[string]string{{"gateway": "172.16.241.129"}}},
	}}
	cyfr := config["services"].(map[string]any)[access.CyfrService].(map[string]any)
	cyfr["networks"] = map[string]any{
		"default": map[string]string{"ipv4_address": "172.16.241.130"},
		"locus":   map[string]string{"ipv4_address": "172.16.241.2"},
	}
	cyfr["ports"] = []map[string]any{{"host_ip": "127.0.0.1", "published": "4000", "target": 4000, "protocol": "tcp"}}
	content, err := json.Marshal(config)
	if err != nil {
		t.Fatal(err)
	}
	r.answer("config.out", string(content))
	useRealEngine(t, observedDocker(func(ctx context.Context, call access.Call) (access.Result, error) {
		if slices.Contains(call.Args, "config") && slices.Contains(call.Args, "--profiles") {
			return access.Result{Stdout: []byte("domain\n")}, nil
		}
		return (fakeRunner{}).Run(ctx, call)
	}))
	askWith(t, true, strings.NewReader(filepath.Base(r.project)+"\n"))
	out, err := r.restore(false)
	if err != nil || !strings.Contains(out, "Declared restore") {
		t.Fatalf("restore answered %v\n%s\n%v", err, out, r.log())
	}
	path := filepath.Join(r.project, ".env")
	if got := read(t, path); got != ofFolder(r.project, string(r.env)) {
		t.Fatalf("restore put back %q, want the snapshot's .env, of this folder's project", got)
	}
	if err := access.CheckEnvFile(path); err != nil {
		t.Fatalf("the restored .env does not pass a normal boot check: %v", err)
	}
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
	project := projectName(r.project)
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

// A live slot on any host, of any release, the snapshot's own included,
// refuses once the window closes: the stack stays stopped, nothing is put
// back and docker-compose.yml and .env are as they were.
func TestRestoreRefusesALiveMemberOfAnyRelease(t *testing.T) {
	compose := shippedCompose(t)
	for name, release := range map[string]string{"the snapshot's": `"0.8.0"`, "the running": `"0.9.0"`, "another": `"0.7.0"`} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, compose, nil, nil)
			r.edit(".env", editedEnv)
			r.edit("data/home/blobs/ab/x", "rewritten")
			r.answer("eval.out", "CYFR_LIVE_SLOTS="+`{"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@other-host","owner":"o2","release":`+release+`,"lease_until":"2026-10-16T12:00:12Z"}]}`+"\n")
			before := read(t, filepath.Join(r.project, "docker-compose.yml"))
			out, err := r.restore(true)
			if err == nil || !strings.Contains(err.Error(), "cyfr@other-host") || !strings.Contains(err.Error(), "every server of the database stopped") || !strings.Contains(err.Error(), "left stopped") {
				t.Fatalf("restore answered %v\n%s", err, out)
			}
			r.stoppedUndeclared()
			r.configAsBefore(before, editedEnv)
			if got := read(t, filepath.Join(r.project, "data", "home", "blobs", "ab", "x")); got != "rewritten" {
				t.Errorf("a part was put back before the refusal: the blob holds %q", got)
			}
		})
	}

	// A read that errs or does not answer refuses the same way; it never
	// reads as no slot.
	r := newRestoreScenario(t, compose, nil, nil)
	r.answer("eval.out", "cyfrd: no such command\n")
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
				if err == nil || !strings.Contains(err.Error(), "cyfr@other-host") || !strings.Contains(err.Error(), "every file it had changed in CYFR's folder is as it was") {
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
		if strings.HasPrefix(name, filepath.ToSlash(link)+"/") {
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
	want := "The restored stack did not start (cyfr did not become healthy (docker compose up: exit status 1)), and Tailscale Serve could not be closed (no space left on device), so nothing was stopped and the stack may still be running with Serve open; stop it with 'cyfr down'.\nThe restore " + testDeclared + " is declared and the next start takes it; read its log with `" + composeSaid("logs cyfrd") + "`, fix the cause and run 'cyfr up'"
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

// `cyfr restore` takes exactly one argument, a snapshot directory; anything
// else is a usage error before anything is read or stopped.
func TestRestoreUsage(t *testing.T) {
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

// A snapshot's compose file that gives cyfrd the bar from nowhere is refused
// before any part lands: nothing would bar a start. The files go back as they
// were, and the bar with them.
func TestRestoreRefusesAConfigurationTheBarCannotReach(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.edit(".env", editedEnv)
	r.edit("data/home/blobs/ab/x", "rewritten")
	r.answer("config.nobar", "")
	before := read(t, filepath.Join(r.project, "docker-compose.yml"))
	out, err := r.restore(true)
	if err == nil || !strings.Contains(err.Error(), "takes CYFR_RESTORE_INCOMPLETE neither from .cyfr/restore.env nor from .env") || !strings.Contains(err.Error(), "nothing of the snapshot was put back") {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
	r.stoppedUndeclared()
	r.configAsBefore(before, editedEnv)
	if got := read(t, filepath.Join(r.project, "data", "home", "blobs", "ab", "x")); got != "rewritten" {
		t.Errorf("a part was put back: the blob holds %q", got)
	}
}

// A snapshot's .env becomes the project's, so the restore refuses it as
// the engine refuses a home's .env (access.CheckEnvFile), with its
// sentence, before anything stops: a COMPOSE_* setting in any form but a
// project's name that Docker takes, and a
// head that does not boot, its CYFR_PUBLIC_URL not its host's, or no
// CYFR_BROWSER at all.
func TestRestoreRefusesASnapshotEnvTheEngineRefusesBeforeAnythingStops(t *testing.T) {
	compose := shippedCompose(t)
	for name, edit := range map[string]func(env string) string{
		"COMPOSE_FILE":                func(env string) string { return env + "COMPOSE_FILE=other.yml\n" },
		"export COMPOSE_PROFILES":     func(env string) string { return env + "export COMPOSE_PROFILES=domain\n" },
		"COMPOSE_PROJECT_NAME: Other": func(env string) string { return env + "COMPOSE_PROJECT_NAME: Other\n" },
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
			r.edit("data/home/blobs/ab/x", "rewritten")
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

// A file set compose would not load as the restore reads it refuses before
// anything stops: another main file name beside docker-compose.yml, or more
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
			r.edit("data/home/blobs/ab/x", "rewritten")
			before := read(t, filepath.Join(r.project, "docker-compose.yml"))
			out, err := r.restore(true)
			if err == nil || !strings.Contains(err.Error(), files[0]) || !strings.HasSuffix(err.Error(), "; nothing was changed") {
				t.Fatalf("restore answered %v\n%s", err, out)
			}
			r.nothingStopped()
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
	if err == nil || !strings.Contains(err.Error(), "the project's compose file is compose.yaml") || !strings.HasSuffix(err.Error(), "; nothing was changed") {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
	r.nothingStopped()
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
	said := "\nThese services are not started, since .env selects none of their profiles: builder, builder-guard; `" + composeSaid("--profile builds up -d builder builder-guard") + "` starts them.\n"
	if !strings.HasSuffix(out, said) || strings.Count(out, said) != 1 {
		t.Errorf("the restore did not end saying once %q:\n%s", said, out)
	}
	for _, line := range r.log() {
		if strings.Contains(line, " up ") && strings.Contains(line, "builder") {
			t.Errorf("the restore ran %q", line)
		}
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
	said := "The stack is left stopped (--no-start); start it with 'cyfr up'.\nThese services are not started, since .env selects none of their profiles: builder, builder-guard; `" + composeSaid("--profile builds up -d builder builder-guard") + "` starts them.\n"
	if !strings.HasSuffix(out, said) || strings.Count(out, said) != 1 {
		t.Errorf("the restore did not end saying once %q:\n%s", said, out)
	}
}

// restoreBarred reads .env's bar as compose gives it to cyfrd: the last assignment, in any form, quoted or not; withBarrier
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
	got := string(barredText(t, []byte("A=1\nexport CYFR_RESTORE_INCOMPLETE='old'\nB=2\nCYFR_RESTORE_INCOMPLETE: \n"), "/p/backups/x"))
	if want := "A=1\nB=2\nCYFR_RESTORE_INCOMPLETE=/p/backups/x\n"; got != want {
		t.Errorf("withBarrier answered %q, want %q", got, want)
	}
	if got := string(barredText(t, nil, "/p/b")); got != "CYFR_RESTORE_INCOMPLETE=/p/b\n" {
		t.Errorf("withBarrier of no .env answered %q", got)
	}
}

// barredText is env with the bar of a restore of snapshot (withBarrier).
func barredText(t *testing.T, env []byte, snapshot string) []byte {
	t.Helper()
	text, err := withBarrier(env, snapshot)
	if err != nil {
		t.Fatal(err)
	}
	return text
}

// A restore leaves CYFR's private link as it is now: one that was given up since the
// snapshot may be in somebody's hands, and the computers that are let in have the
// one that took its place. The relay it goes through is half of it. A folder of another CYFR's, or of none, takes the
// snapshot's, and hears that there is one of that CYFR from then on.
func TestARestoreKeepsTheLinkThatIsThere(t *testing.T) {
	before, since := "privkey:"+strings.Repeat("1", 64)+",psk:"+strings.Repeat("2", 64), "privkey:"+strings.Repeat("3", 64)+",psk:"+strings.Repeat("4", 64)
	set := func(env, name, value string) string {
		return regexp.MustCompile(`(?m)^`+name+`=.*\n`).ReplaceAllString(env, "") + name + "=" + value + "\n"
	}
	for name, c := range map[string]struct {
		here         func(env string) string
		key, relay   string
		stays, moved bool
	}{
		"as it was": {func(env string) string { return env }, before, "before.example.com", false, false},
		"changed":   {func(env string) string { return set(env, link.KeyVar, since) }, since, "before.example.com", true, false},
		"on another relay": {func(env string) string {
			return set(env, link.RelayVar, "since.example.com")
		}, before, "since.example.com", true, false},
		"on Tailscale's": {func(env string) string {
			return strings.Replace(env, link.RelayVar+"=before.example.com\n", "", 1)
		}, before, "", true, false},
		"another CYFR": {func(env string) string {
			return set(set(set(env, link.KeyVar, since), link.RelayVar, "since.example.com"), access.InstanceVar, "anotheranotheran")
		}, before, "before.example.com", false, true},
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
				s.edit(".env", set(set(read(t, ".env"), link.KeyVar, before), link.RelayVar, "before.example.com")+"CYFR_LINK=on\nCYFR_LINK_SECRET="+linkSecret+"\n")
				s.linkRegion("7\n")
			})
			r.edit(".env", c.here(string(r.live)))
			askWith(t, true, strings.NewReader(filepath.Base(r.project)+"\n"))
			out, err := r.restore(false)
			if err != nil {
				t.Fatalf("%v\n%s", err, out)
			}
			env := envAssignments(filepath.Join(r.project, ".env"))
			if env[link.KeyVar] != c.key || env[link.RelayVar] != c.relay {
				t.Errorf("the restore left another tunnel key, or the relay %q, want %q", env[link.RelayVar], c.relay)
			}
			if strings.Contains(out, restoredLinkStays) != c.stays || strings.Contains(out, restoredElsewhere) != c.moved {
				t.Errorf("the restore said\n%s", out)
			}
		})
	}
}
