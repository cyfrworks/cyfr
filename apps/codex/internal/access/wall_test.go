// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"errors"
	"slices"
	"testing"
	"time"
)

type wallDockerFunc func(context.Context, Call) (Result, error)

func (f wallDockerFunc) Run(ctx context.Context, c Call) (Result, error) { return f(ctx, c) }

func TestQueryLocusWallAsksRunningKeeper(t *testing.T) {
	savedWait, savedPoll := locusWallWait, locusWallPoll
	t.Cleanup(func() { locusWallWait, locusWallPoll = savedWait, savedPoll })
	locusWallWait, locusWallPoll = 200*time.Millisecond, 5*time.Millisecond

	running := []Container{{Service: locusService, Name: "p-locus-1", State: "running"}}

	for _, want := range []string{WallGiven, WallNoRoom, WallLacking} {
		t.Run("accepts "+want, func(t *testing.T) {
			var gotArgs []string
			docker := wallDockerFunc(func(_ context.Context, c Call) (Result, error) {
				gotArgs = slices.Clone(c.Args)
				return Result{Stdout: []byte(want + "\n")}, nil
			})
			got, err := QueryLocusWall(context.Background(), running, docker)
			if err != nil || got != want {
				t.Fatalf("QueryLocusWall = (%q, %v), want (%q, nil)", got, err, want)
			}
			if wantArgs := []string{"exec", "p-locus-1", "cyfr-locus", "wall"}; !slices.Equal(gotArgs, wantArgs) {
				t.Errorf("docker args = %q, want %q", gotArgs, wantArgs)
			}
		})
	}

	t.Run("retries while keeper has not written wall yet", func(t *testing.T) {
		tries := 0
		docker := wallDockerFunc(func(_ context.Context, c Call) (Result, error) {
			tries++
			if tries < 3 {
				return Result{ExitCode: locusWallPending}, errors.New("exit status 2")
			}
			return Result{Stdout: []byte(WallNoRoom + "\n")}, nil
		})
		got, err := QueryLocusWall(context.Background(), running, docker)
		if err != nil || got != WallNoRoom || tries != 3 {
			t.Fatalf("QueryLocusWall = (%q, %v) after %d tries, want (%q, nil) after 3", got, err, tries, WallNoRoom)
		}
	})

	t.Run("fails immediately on older keeper without wall subcommand", func(t *testing.T) {
		tries := 0
		docker := wallDockerFunc(func(_ context.Context, c Call) (Result, error) {
			tries++
			return Result{ExitCode: 64}, errors.New("exit status 64")
		})
		if got, err := QueryLocusWall(context.Background(), running, docker); err == nil || got != "" || tries != 1 {
			t.Fatalf("QueryLocusWall = (%q, %v) after %d tries, want error after 1", got, err, tries)
		}
	})

	t.Run("rejects unexpected output", func(t *testing.T) {
		for _, bad := range []string{"", "unknown\n", `{"msg":"given"}` + "\n"} {
			docker := wallDockerFunc(func(_ context.Context, c Call) (Result, error) {
				return Result{Stdout: []byte(bad)}, nil
			})
			if got, err := QueryLocusWall(context.Background(), running, docker); err == nil || got != "" {
				t.Errorf("QueryLocusWall(%q) = (%q, %v), want error", bad, got, err)
			}
		}
	})

	t.Run("fails when locus container is absent or not running", func(t *testing.T) {
		for name, cs := range map[string][]Container{
			"absent": nil,
			"exited": {{Service: locusService, Name: "p-locus-1", State: "exited"}},
		} {
			called := false
			docker := wallDockerFunc(func(_ context.Context, c Call) (Result, error) {
				called = true
				return Result{Stdout: []byte(WallGiven + "\n")}, nil
			})
			if got, err := QueryLocusWall(context.Background(), cs, docker); err == nil || got != "" || called {
				t.Errorf("%s: QueryLocusWall = (%q, %v) called=%t, want error without exec", name, got, err, called)
			}
		}
	})
}

func TestEngineLocusWall(t *testing.T) {
	docker := wallDockerFunc(func(_ context.Context, c Call) (Result, error) {
		switch c.Args[0] {
		case "ps":
			return Result{Stdout: []byte(`{"name":"p-locus-1","service":"locus","state":"running"}` + "\n")}, nil
		case "exec":
			return Result{Stdout: []byte(WallNoRoom + "\n")}, nil
		default:
			return Result{}, errors.New("unexpected docker call")
		}
	})
	e, err := Open(t.TempDir(), docker)
	if err != nil {
		t.Fatal(err)
	}
	got, err := e.LocusWall(context.Background())
	if err != nil || got != WallNoRoom {
		t.Fatalf("Engine.LocusWall = (%q, %v), want (%q, nil)", got, err, WallNoRoom)
	}
}
