// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"os"
	"os/exec"
	"strings"

	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
)

// buildNames are the names of the role's environment a build is given,
// beside the keeper's own HOME, TMPDIR, USER, LOGNAME and PATH: the Rust
// toolchain's home and the locale. No proxy setting and no other name of
// the role's reaches a build. In the image these three are all a role is
// given of them (package serve), so the Elixir builder's longer list,
// LC_CTYPE and the six proxy names besides, passes no more there.
var buildNames = []string{"RUSTUP_HOME", "LANG", "LC_ALL"}

// environment is what a build takes of the role's environment, read
// through getenv: each of buildNames that is set and not empty, and
// RUSTUP_HOME, which a build's home of its own would otherwise move,
// as the role's own user's .rustup where it is unset (Locus.Builder's
// toolchain_env/0): under HOME, or under / where HOME is unset or empty.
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

// available is whether a build of language can run here
// (Locus.Builder.toolchain_available?/1). For Rust: cargo and rustc on
// the role's PATH, and the wasm32-wasip2 target in the toolchain a build
// takes, rustup's default: a build's home is under no directory that
// chooses its toolchain, and it gets no RUSTUP_TOOLCHAIN of the role's.
// The target is asked for from /, where no rust-toolchain.toml of a
// directory or its ancestors can choose another compiler, with the role's
// environment less RUSTUP_TOOLCHAIN and with a build's names (environment):
// the answer, trimmed, must be a directory. For JavaScript: node and npm
// on the PATH. Any other language has no toolchain here.
func available(language string) bool {
	switch language {
	case "rust":
		if _, err := exec.LookPath("cargo"); err != nil {
			return false
		}
		rustc, err := exec.LookPath("rustc")
		if err != nil {
			return false
		}
		cmd := exec.Command(rustc, "--print", "target-libdir", "--target", "wasm32-wasip2")
		cmd.Dir = "/"
		cmd.Env = probeEnvironment(os.Environ(), environment(os.Getenv))
		out, err := cmd.Output()
		if err != nil {
			return false
		}
		info, err := os.Stat(trimElixir(string(out)))
		return err == nil && info.IsDir()
	case "javascript":
		_, node := exec.LookPath("node")
		_, npm := exec.LookPath("npm")
		return node == nil && npm == nil
	}
	return false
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

// Toolchains is what each toolchain of the wire's languages reports on a
// health answer (Locus.Builder.available_toolchains/0).
func Toolchains() map[string]builderprotocol.Toolchain {
	return map[string]builderprotocol.Toolchain{
		"rust":       {Available: available("rust"), Command: "cargo", Description: "Rust -> WASM Component Model (cargo)"},
		"javascript": {Available: available("javascript"), Command: "npm", Description: "JavaScript/React -> static bundle (npm + Vite)"},
	}
}
