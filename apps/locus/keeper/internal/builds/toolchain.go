// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"time"

	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
)

// buildNames are the names of the role's environment a build is given,
// beside the keeper's own HOME, TMPDIR, USER, LOGNAME and PATH: the Rust
// toolchain's home and the locale. No proxy setting and no other name of
// the role's reaches a build. In the image these three are all a role is
// given of them (package serve).
var buildNames = []string{"RUSTUP_HOME", "LANG", "LC_ALL"}

// environment is what a build takes of the role's environment, read
// through getenv: each of buildNames that is set and not empty, and
// RUSTUP_HOME, which a build's home of its own would otherwise move,
// as the role's own user's .rustup where it is unset: under HOME, or
// under / where HOME is unset or empty.
func environment(getenv func(string) string) map[string]string {
	env := map[string]string{}
	for _, name := range buildNames {
		if v := getenv(name); v != "" {
			env[name] = v
		}
	}
	if _, set := env["RUSTUP_HOME"]; !set {
		home := getenv("HOME")
		if home == "" {
			home = "/"
		}
		env["RUSTUP_HOME"] = strings.TrimRight(home, "/") + "/.rustup"
	}
	return env
}

// probePipeWait is how long the rustc probe's pipes are waited for once
// the probe has ended or was ended: a child of the probe that holds its
// standard output does not hold the answer.
const probePipeWait = time.Second

// available is whether a build of language can run here. For Rust: cargo and
// rustc on the role's PATH, and the wasm32-wasip2 target in the toolchain a
// build takes, rustup's default: a build's home is under no directory that
// chooses its toolchain, and it gets no RUSTUP_TOOLCHAIN of the role's. The
// target is asked for from /, where no rust-toolchain.toml of a directory or
// its ancestors can choose another compiler, with the role's environment
// less RUSTUP_TOOLCHAIN and with a build's names (environment): the answer,
// trimmed, must be a directory. For JavaScript: node and npm on the PATH.
// Any other language has no toolchain here.
//
// The probe runs under ctx: once ctx ends, the probe's own process is
// ended (its exact pid, as exec.CommandContext ends one) and its pipes
// waited for probePipeWait at most, and the answer is ctx's error. Nothing
// but a probe that runs asks ctx: a toolchain that is not on the PATH is
// unavailable whatever ctx is. An ordinary nonzero compiler exit also means
// the toolchain is unavailable. A probe that cannot run to an exit answers
// its error.
func available(ctx context.Context, language string) (bool, error) {
	switch language {
	case "rust":
		if _, err := exec.LookPath("cargo"); err != nil {
			return false, nil
		}
		rustc, err := exec.LookPath("rustc")
		if err != nil {
			return false, nil
		}
		cmd := exec.CommandContext(ctx, rustc, "--print", "target-libdir", "--target", "wasm32-wasip2")
		cmd.Dir = "/"
		cmd.Env = probeEnvironment(os.Environ(), environment(os.Getenv))
		cmd.WaitDelay = probePipeWait
		out, err := cmd.Output()
		if err != nil {
			if ctx.Err() != nil {
				return false, ctx.Err()
			}
			var exited *exec.ExitError
			if errors.As(err, &exited) && exited.Exited() {
				return false, nil
			}
			return false, err
		}
		info, err := os.Stat(strings.TrimSpace(string(out)))
		if errors.Is(err, os.ErrNotExist) {
			return false, nil
		}
		return err == nil && info.IsDir(), err
	case "javascript":
		_, node := exec.LookPath("node")
		_, npm := exec.LookPath("npm")
		return node == nil && npm == nil, nil
	}
	return false, nil
}

// probeEnvironment is the role's environment less RUSTUP_TOOLCHAIN, with
// a build's names set over it, as System.cmd/3's env option sets them.
func probeEnvironment(role []string, build map[string]string) []string {
	env := make([]string, 0, len(role)+len(build))
	for _, kv := range role {
		name, _, _ := strings.Cut(kv, "=")
		if _, over := build[name]; name == "RUSTUP_TOOLCHAIN" || over {
			continue
		}
		env = append(env, kv)
	}
	for name, v := range build {
		env = append(env, name+"="+v)
	}
	return env
}

// noComposer is why a reagent that embeds libraries cannot be built here.
const noComposer = "wac is not installed in this image, and a reagent that embeds libraries is composed with it"

// composerAvailable is whether wac, which composes a reagent with the
// libraries it embeds, is on the role's PATH, where cargo is looked for.
func composerAvailable() bool {
	_, err := exec.LookPath("wac")
	return err == nil
}

// startupProbeTimeout bounds the startup probe before the wait for its pipes.
const startupProbeTimeout = 30 * time.Second

// probeToolchains reads the image's toolchains at startup. A probe that
// cannot determine Rust availability fails the start.
func probeToolchains(ctx context.Context) (map[string]builderprotocol.Toolchain, error) {
	ctx, cancel := context.WithTimeout(ctx, startupProbeTimeout)
	defer cancel()
	rust, err := available(ctx, "rust")
	if err != nil {
		return nil, fmt.Errorf("the Rust toolchain probe did not complete: %w", err)
	}
	javascript, _ := available(ctx, "javascript")
	return map[string]builderprotocol.Toolchain{
		"rust":       {Available: rust, Command: "cargo", Description: "Rust -> WASM Component Model (cargo)"},
		"javascript": {Available: javascript, Command: "npm", Description: "JavaScript/React -> static bundle (npm + Vite)"},
	}, nil
}
