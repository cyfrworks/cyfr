// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"os"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/config"
)

// A new .env gets a setup token of 32 random bytes in 64 lowercase
// hexadecimal characters, on one line, and the first run ends on the setup
// link at the new CYFR's address; cyfr up run again keeps the token as it
// is.
func TestTheFirstRunWritesTheSetupTokenAndPrintsTheSetupLink(t *testing.T) {
	newFirstRunScenario(t)
	out, err := firstUp(t, false)
	if err != nil {
		t.Fatalf("cyfr up: %v\n%s", err, out)
	}
	token := setupTokenOf(t)
	if n := len(projectEnv(t).assignments(setupTokenVar)); n != 1 {
		t.Errorf(".env assigns %s on %d lines, want one", setupTokenVar, n)
	}
	if !strings.Contains(out, setHere(projectPrivate(t), setupTokenOf(t))) {
		t.Errorf("the first run printed:\n%s\nwant the setup link", out)
	}
	if out, err := firstUp(t, false); err != nil {
		t.Fatalf("cyfr up again: %v\n%s", err, out)
	}
	if again, _ := projectEnv(t).value(setupTokenVar); again != token {
		t.Errorf("cyfr up run again changed the setup token from %q to %q", token, again)
	}
}

// cyfr up where CYFR is set up adds the keys .env lacks, saying which,
// before it starts, and leaves a key .env holds as it is: a setup token
// taken out of .env is written anew, as the boot's notice of a spent
// setup link says.
func TestUpWhereCYFRIsSetUpAddsTheKeysEnvLacks(t *testing.T) {
	s := newFirstRunScenario(t)
	if out, err := firstUp(t, false); err != nil {
		t.Fatalf("the first run: %v\n%s", err, out)
	}
	token := setupTokenOf(t)
	base, _ := projectEnv(t).value(secretKeyBaseVar)
	if err := access.EditEnvFile(".env", nil, []string{setupTokenVar}); err != nil {
		t.Fatal(err)
	}
	out, err := firstUp(t, false)
	if err != nil {
		t.Fatalf("cyfr up: %v\n%s", err, out)
	}
	if again := setupTokenOf(t); again == token || !strings.HasPrefix(out, "Added to .env: "+setupTokenVar+".\n") {
		t.Errorf("cyfr up wrote the setup token %q (was %q) and printed:\n%s", again, token, out)
	}
	if kept, _ := projectEnv(t).value(secretKeyBaseVar); kept != base {
		t.Errorf("cyfr up rewrote %s", secretKeyBaseVar)
	}
	if s.engine.starts != 2 {
		t.Errorf("cyfr up started %d times in all:\n%s", s.engine.starts, out)
	}
}

// What of CYFR's folder and the CLI a person can remove is laid down again
// by cyfr up where CYFR is set up: .gitignore, data/ and aqua/, and the
// CLI's local context at the port .env names, made the current one where
// the current names none.
func TestUpLaysDownWhatAPersonRemovedOfTheFolder(t *testing.T) {
	newFirstRunScenario(t)
	if _, err := firstUp(t, false); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{".gitignore", "data", "aqua"} {
		if err := os.RemoveAll(name); err != nil {
			t.Fatal(err)
		}
	}
	cfg, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	cfg.Contexts = map[string]*config.Context{"elsewhere": {URL: "https://cyfr.example.com"}}
	cfg.CurrentContext = "gone"
	if err := cfg.Save(); err != nil {
		t.Fatal(err)
	}
	if out, err := firstUp(t, false); err != nil {
		t.Fatalf("cyfr up: %v\n%s", err, out)
	}
	if got := read(t, ".gitignore"); got != projectGitignore {
		t.Errorf(".gitignore holds %q", got)
	}
	for _, name := range []string{"data", "aqua"} {
		if info, err := os.Stat(name); err != nil || !info.IsDir() {
			t.Errorf("cyfr up did not lay %s/ down again: %v", name, err)
		}
	}
	cfg, err = config.Load()
	if err != nil {
		t.Fatal(err)
	}
	if local := cfg.Contexts["local"]; local == nil || local.URL != "http://127.0.0.1:4000" || cfg.CurrentContext != "local" || cfg.Contexts["elsewhere"] == nil {
		t.Errorf("the CLI's contexts are %v, current %q, want local at http://127.0.0.1:4000 current and elsewhere kept", cfg.Contexts, cfg.CurrentContext)
	}
}
