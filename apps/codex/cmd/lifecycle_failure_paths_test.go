// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"errors"
	"fmt"
	"io"
	"maps"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"

	"github.com/cyfr/codex/internal/release"
	"github.com/cyfr/codex/internal/scaffold"
)

// A start and an update never overlap: while cyfr up is inside its
// docker compose up, an update refuses at once on the lock the start
// holds, before it stops or snapshots anything, and the start then ends
// and releases it. The snapshot's listing of the link's volume is the
// blocked step an update that took the lock would reach.
func TestUpAndUpdateCannotOverlapTheirDockerOperations(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.answer("up.block", "")
	s.answer("link-volume.block", "")
	savedTransport := http.DefaultTransport
	t.Cleanup(func() { http.DefaultTransport = savedTransport })
	http.DefaultTransport = roundTripper(func(request *http.Request) (*http.Response, error) {
		return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader("{}")), Request: request}, nil
	})
	var work sync.WaitGroup
	t.Cleanup(func() {
		s.answer("up.release", "")
		s.answer("link-volume.release", "")
		work.Wait()
	})
	upResult := make(chan error, 1)
	work.Add(1)
	// A context an earlier test's run left cancelled would read as an
	// interrupt before the start: the start's own pull honours it.
	upCmd.SetContext(context.Background())
	go func() { defer work.Done(); upResult <- upCmd.RunE(upCmd, nil) }()
	deadline := time.Now().Add(5 * time.Second)
	for !s.hasCall(profiles + "up -d") {
		if time.Now().After(deadline) {
			t.Fatal("cyfr up never reached its blocked Docker operation")
		}
		time.Sleep(10 * time.Millisecond)
	}
	if holder := s.engine.held(); holder != "up" {
		t.Fatalf("cyfr up is inside its start without the lock (held by %q)", holder)
	}
	updateResult := make(chan error, 1)
	work.Add(1)
	go func() { defer work.Done(); updateResult <- homeStep(context.Background(), io.Discard, io.Discard) }()
	deadline = time.Now().Add(5 * time.Second)
	for !strings.Contains(strings.Join(s.log(), "\n"), "label=com.docker.compose.volume=") {
		select {
		case err := <-updateResult:
			if err == nil || !strings.Contains(err.Error(), "Another cyfr command is running (`up`)") {
				t.Fatalf("the competing update did not refuse the start's lock: %v", err)
			}
			if s.hasCall(profiles + "stop") {
				t.Fatalf("the refused update stopped the stack:\n%s", strings.Join(s.log(), "\n"))
			}
			s.answer("up.release", "")
			select {
			case err := <-upResult:
				if err != nil {
					t.Fatalf("cyfr up answered %v", err)
				}
			case <-time.After(5 * time.Second):
				t.Fatal("cyfr up did not finish its released Docker operation")
			}
			if holder := s.engine.held(); holder != "" {
				t.Errorf("cyfr up left the lock held, by %s", holder)
			}
			return
		default:
		}
		if time.Now().After(deadline) {
			t.Fatal("the competing update neither refused nor reached its snapshot")
		}
		time.Sleep(10 * time.Millisecond)
	}
	if !s.hasCall(profiles + "stop") {
		t.Fatal("the update reached its snapshot before stopping the stack")
	}
	s.answer("up.release", "")
	select {
	case err := <-upResult:
		if err == nil {
			t.Fatal("cyfr up completed successfully while the update held its lock after stopping the stack, while its snapshot was blocked")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("cyfr up did not finish its released Docker operation")
	}
}

// A compose file that changed while the stack was stopped is the person's:
// the update detects it, keeps it on disk, starts nothing under it, and
// says the stack is left stopped, never that the file is unchanged.
func TestUpdateRefusesRestartUnderAnUnreadComposeFile(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.answer("stop-"+access.CyfrService+".edit", "\nname: compose-changed-during-update\n")
	out, err := s.run(context.Background())
	if err == nil || !strings.Contains(err.Error(), "changed while cyfr update ran") {
		t.Fatalf("the update did not detect the changed compose file: %v\n%s", err, out)
	}
	data, readErr := os.ReadFile(filepath.Join(s.project, "docker-compose.yml"))
	if readErr != nil || !strings.Contains(string(data), "name: compose-changed-during-update") {
		t.Fatalf("the changed file was not left on disk: %v", readErr)
	}
	if s.hasCall("ENGINE start") || s.hasCall(profiles+"up") {
		t.Fatalf("the update detected an unread compose file but started a stack using it:\n%s", strings.Join(s.log(), "\n"))
	}
	if !strings.Contains(err.Error(), "left stopped") || strings.Contains(err.Error(), "is unchanged") {
		t.Errorf("the refusal does not say the stack is left stopped, or says the file is unchanged: %v", err)
	}
}

// An update that ends before the stop, by an interrupt, a failed pull or a
// failed scaffold fetch, reports the compose file as it is: an edit made
// while it fetched the scaffold is kept and named, never reported as
// unchanged.
func TestPreStopExitsReportTheComposeFileAsItIs(t *testing.T) {
	for _, phase := range []string{"interrupt", "pull failure", "scaffold fetch failure"} {
		t.Run(phase, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			if phase == "pull failure" {
				s.answer("pull.fail", "cyfr-locus")
			}
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			originalFetch := fetchScaffold
			t.Cleanup(func() { fetchScaffold = originalFetch })
			fetchScaffold = func(ctx context.Context, v string) (scaffoldRelease, error) {
				// The offer's read of the release being left is the
				// person's to pass; the edit lands at the new release's.
				if v != testVersion {
					return originalFetch(ctx, v)
				}
				edited := append(slices.Clone(s.compose), "\nname: person-edited-before-stop\n"...)
				if err := os.WriteFile(filepath.Join(s.project, "docker-compose.yml"), edited, 0640); err != nil {
					t.Fatal(err)
				}
				if phase == "scaffold fetch failure" {
					return nil, fmt.Errorf("scaffold unavailable")
				}
				got, err := originalFetch(ctx, v)
				if phase == "interrupt" {
					cancel()
				}
				return got, err
			}
			out, err := s.run(ctx)
			want := map[string]string{"interrupt": "interrupted before anything stopped", "pull failure": "docker pull", "scaffold fetch failure": "scaffold unavailable"}[phase]
			if err == nil || !strings.Contains(err.Error(), want) {
				t.Fatalf("update answered %v, want %q\n%s", err, want, out)
			}
			data, readErr := os.ReadFile(filepath.Join(s.project, "docker-compose.yml"))
			if readErr != nil || !strings.Contains(string(data), "person-edited-before-stop") {
				t.Fatalf("the edit is not on disk: %v", readErr)
			}
			s.nothingStopped()
			if strings.Contains(err.Error(), "unchanged") || !strings.Contains(err.Error(), "docker-compose.yml changed while cyfr update ran and is kept as it is") {
				t.Errorf("the refusal does not report the edited compose file as it is: %v", err)
			}
		})
	}
}

// cyfr up --force has the release's images here before it changes a file: where one
// cannot be pulled, the folder is as it was, and the CYFR of the release before, which
// runs, is said to. Once the registry answers, the files are laid and CYFR starts.
func TestUpForcePullsTheImagesBeforeItLaysTheFiles(t *testing.T) {
	s := olderFolder(t)
	s.engine.status = access.Status{Containers: []access.Container{{Service: access.CyfrService, Name: "p-cyfrd-1", State: "running"}}}
	s.answer("schema.out", "CYFR_SCHEMA="+schemaRelease+"\nCYFR_RELEASE=0.8.0\n")
	image := "ghcr.io/cyfrworks/cyfr:" + testVersion + "@" + digestCyfr
	s.answer("image.absent", image+"\n")
	s.answer("pull.err", "dial tcp: lookup ghcr.io: no such host\n")
	s.answer("pull.exit", "1")
	before := folderText(t)
	_, err := runCommand(t, t.Context(), "up", "--force")
	if want := "CYFR still runs as it was: the image " + shortDigest(image) + " could not be pulled (dial tcp: lookup ghcr.io: no such host), and this computer does not have it. docker-compose.yml is unchanged. Check that this computer is online, then run cyfr up --force again"; err == nil || err.Error() != want {
		t.Fatalf("up --force answered %v, want %q", err, want)
	}
	if after := folderText(t); !maps.Equal(before, after) || s.engine.starts != 0 {
		t.Errorf("it started CYFR %d times and left\n%v\nwhich held\n%v", s.engine.starts, after, before)
	}

	s.answer("pull.exit", "0")
	if _, err := runCommand(t, t.Context(), "up", "--force"); err != nil || s.engine.starts != 1 || !strings.Contains(read(t, composeName), image) {
		t.Errorf("with the registry back it answered %v after %d starts, and docker-compose.yml holds\n%s", err, s.engine.starts, read(t, composeName))
	}
}

// Whatever keeps up --force from laying the deploy files down again, the ones a running
// CYFR was started from are there as they were, each of them, so cyfr down finds it.
func TestUpForceThatFailsLeavesEveryFileAsItWas(t *testing.T) {
	refused := func(err error) func(*testing.T, *updateScenario) {
		return func(*testing.T, *updateScenario) {
			fetchScaffold = func(context.Context, string) (scaffoldRelease, error) { return nil, err }
		}
	}
	for name, c := range map[string]struct {
		when func(*testing.T, *updateScenario)
		says string
	}{
		"offline":                     {refused(errors.New("offline")), "could not be downloaded (offline), so nothing was started"},
		"a signature that is refused": {refused(fmt.Errorf("signature refused: %w", release.ErrUnverified)), "could not be verified"},
		"a file that is a folder": {func(t *testing.T, s *updateScenario) {
			s.lose("Caddyfile")
			if err := os.MkdirAll(filepath.Join("Caddyfile", "kept"), 0o755); err != nil {
				t.Fatal(err)
			}
		}, "Caddyfile is not a file"},
		"one that somebody saves at that moment": {func(t *testing.T, s *updateScenario) {
			savedAsLooked(t, scaffold.KeeperProfile, "mine\n")
		}, scaffold.KeeperProfile + " was changed a moment ago by someone else"},
	} {
		t.Run(name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.edit(scaffold.KeeperProfile, "older\n")
			s.edit(composeName, string(s.compose)+"# mine\n")
			c.when(t, s)
			before := folderText(t)
			err := upForced(t)
			if err == nil || !strings.Contains(err.Error(), c.says) || s.engine.starts != 0 {
				t.Fatalf("up --force answered %v with %d start(s), want none and %q", err, s.engine.starts, c.says)
			}
			after := folderText(t)
			if name == "one that somebody saves at that moment" {
				before[scaffold.KeeperProfile] = "mine\n"
			}
			for _, file := range append(slices.Clone(deployFiles), ".env") {
				if before[file] != after[file] {
					t.Errorf("%s holds %q, and held %q", file, after[file], before[file])
				}
			}
			if _, err := runCommand(t, t.Context(), "down"); err != nil {
				t.Errorf("down: %v", err)
			}
		})
	}
}

// folderText is what each of CYFR's files holds, "" for one that is not there or no file.
func folderText(t *testing.T) map[string]string {
	t.Helper()
	text := map[string]string{}
	for _, name := range append(slices.Clone(deployFiles), ".env") {
		data, _ := os.ReadFile(name)
		text[name] = string(data)
	}
	return text
}
