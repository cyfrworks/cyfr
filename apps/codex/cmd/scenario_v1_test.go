// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"os"
	"path/filepath"
	"regexp"
	"testing"

	"github.com/cyfr/codex/internal/access"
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

// schemaRead is the docker log of the schema read, which runs before the
// lock: the running cyfr found by its compose labels and asked, or, with
// none running, a one-off container of its image that mounts nothing,
// skips the entrypoint, has no network and never pulls.
func (s *updateScenario) schemaRead(running bool) []string {
	reads := []string{"ps -q --filter label=com.docker.compose.project=" + access.ProjectName(s.project) + " --filter label=com.docker.compose.service=cyfr --filter status=running"}
	if running {
		return append(reads, "exec c0ffee bin/cyfr rpc "+testSchema)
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
