// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"
)

// The three wall decisions a running Locus keeper reports through
// `cyfr-locus wall`, matching the keeper's protocol.
const (
	WallGiven   = "given"
	WallNoRoom  = "no_room"
	WallLacking = "lacking"

	// locusWallPending is the exit status `cyfr-locus wall` returns while the
	// running keeper has not yet written its startup decision to /run/locus/wall.
	locusWallPending = 2
)

var (
	locusWallTimeout = 5 * time.Second
	locusWallWait    = 5 * time.Second
	locusWallPoll    = 200 * time.Millisecond
)

// LocusWall asks the project's running Locus keeper container which wall it
// runs each person's programs behind (WallGiven, WallNoRoom, or WallLacking)
// via `cyfr-locus wall`. It returns an error when no running Locus container
// is observed, when the command fails, or when its output is not one of the
// three known words.
func (e *Engine) LocusWall(ctx context.Context) (string, error) {
	cs, err := e.Containers(ctx)
	if err != nil {
		return "", err
	}
	wall, err := QueryLocusWall(ctx, cs, e.Docker())
	return wall, e.redactor().err(err)
}

// QueryLocusWall runs `cyfr-locus wall` in the running Locus container found
// in cs through docker. When the keeper has just started and has not yet
// written its wall decision (exit 2), it retries briefly until locusWallWait
// elapses.
func QueryLocusWall(ctx context.Context, cs []Container, docker Docker) (string, error) {
	at := slices.IndexFunc(cs, func(c Container) bool { return c.Service == locusService && c.Running() })
	if at < 0 {
		return "", errors.New("no running locus container")
	}
	deadline := time.Now().Add(locusWallWait)
	for {
		callCtx, cancel := context.WithTimeout(ctx, locusWallTimeout)
		res, err := docker.Run(callCtx, Call{Args: []string{"exec", cs[at].Name, "cyfr-locus", "wall"}, Deadline: locusWallTimeout})
		cancel()
		if res.ExitCode == locusWallPending && time.Now().Before(deadline) {
			timer := time.NewTimer(locusWallPoll)
			select {
			case <-ctx.Done():
				timer.Stop()
				return "", ctx.Err()
			case <-timer.C:
				continue
			}
		}
		if err != nil {
			return "", err
		}
		if res.ExitCode != 0 {
			return "", fmt.Errorf("cyfr-locus wall exited %d", res.ExitCode)
		}
		switch wall := strings.TrimSpace(string(res.Stdout)); wall {
		case WallGiven, WallNoRoom, WallLacking:
			return wall, nil
		default:
			return "", fmt.Errorf("unexpected locus wall %q", wall)
		}
	}
}
