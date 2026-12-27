// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package scaffold

import (
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"
)

// TestIsManaged pins down which scaffold entries `cyfr update` is allowed to
// overwrite. Managed = the guides, the WIT definitions, and the Aqua files
// the scaffold ships — the soul and every file of CYFR's own pack.
// Everything a member owns — config, the compose/proxy files, every crew
// member, their own scrolls, .env — must NOT be managed, or `cyfr update`
// would clobber them.
func TestIsManaged(t *testing.T) {
	managed := []string{
		"configuration-guide.md",
		"reagent-guide.md",
		"tincture-guide.md",
		"integration-guide.md",
		"identity-guide.md",
		"devices-guide.md",
		"keeper.seccomp.json",
		"container.seccomp.json",
		"wit",
		"wit/cyfr/oauth/token.wit",
		"aqua/aqua.md",
		"aqua/rules.md",
		"aqua/scrolls/cyfr/.cyfr-pack.json",
		"aqua/scrolls/cyfr/skills/builder/SKILL.md",
		"aqua/scrolls/cyfr/skills/canvas/SKILL.md",
		"aqua/scrolls/cyfr/skills/capability-acquisition/SKILL.md",
		"aqua/scrolls/cyfr/skills/capability-acquisition/references/notes.md",
	}
	for _, p := range managed {
		if !IsManaged(p) {
			t.Errorf("expected %q to be managed (overwritten on update)", p)
		}
	}

	notManaged := []string{
		"docker-compose.yml",
		"Caddyfile",
		".env",
		".env.example",
		".env.locus.example",
		"aqua",
		"aqua/README.md",           // only the soul and scrolls ship
		"aqua/crew/custom.md",      // a member's own crew file
		"aqua/crew/claude-code.md", // no crew member ships
		"aqua/roles/builder.md",    // the roles are gone
		"aqua/scrolls/mine/skills/custom/SKILL.md",   // a member's own pack
		"aqua/scrolls/taste-skill/skills/x/SKILL.md", // a pack a member brought in
		"aqua/scrolls/cyfr",                          // a pack is the files inside its folder
	}
	for _, p := range notManaged {
		if IsManaged(p) {
			t.Errorf("expected %q NOT to be managed (must be preserved on update)", p)
		}
	}
}

// TestShippedGuidesAreManaged binds the guides the scaffold tarball packs
// (scripts/scaffold-tarball.sh's items) to Guides and to the managed set: a
// guide shipped but not managed would never be refreshed by `cyfr update`,
// and one managed but not shipped would name nothing. Every guide at the
// repository's root ships, so a new root guide fails here until it is
// listed.
func TestShippedGuidesAreManaged(t *testing.T) {
	root := filepath.Join("..", "..", "..", "..")
	raw, err := os.ReadFile(filepath.Join(root, "scripts", "scaffold-tarball.sh"))
	if err != nil {
		t.Fatalf("read scaffold-tarball.sh: %v", err)
	}
	items := regexp.MustCompile(`(?s)\nITEMS=\((.*?)\n\)`).FindStringSubmatch(string(raw))
	if items == nil {
		t.Fatal("scaffold-tarball.sh has no ITEMS list")
	}
	var shipped []string
	for _, line := range strings.Split(items[1], "\n") {
		if strings.HasPrefix(strings.TrimSpace(line), "#") {
			continue
		}
		for _, item := range strings.Fields(line) {
			if strings.HasSuffix(item, "-guide.md") {
				shipped = append(shipped, item)
			}
		}
	}
	want := slices.Clone(Guides)
	slices.Sort(want)
	slices.Sort(shipped)
	if !slices.Equal(shipped, want) {
		t.Errorf("the tarball ships the guides %v, and Guides names %v", shipped, want)
	}
	for _, guide := range shipped {
		if !IsManaged(guide) {
			t.Errorf("the tarball ships %s, which `cyfr update` does not refresh", guide)
		}
	}
	paths, err := filepath.Glob(filepath.Join(root, "*-guide.md"))
	if err != nil {
		t.Fatalf("glob the root guides: %v", err)
	}
	var present []string
	for _, path := range paths {
		present = append(present, filepath.Base(path))
	}
	slices.Sort(present)
	if !slices.Equal(present, want) {
		t.Errorf("the repository's root guides are %v, and Guides names %v", present, want)
	}
}

// TestShippedProfilesAreManaged binds the seccomp profiles the scaffold
// tarball packs beside docker-compose.yml to the managed set and to the
// names the compose file gives them: a profile shipped but not managed
// would stay behind the images `cyfr update` pulls, and one named otherwise
// than the compose file names it would never be read.
func TestShippedProfilesAreManaged(t *testing.T) {
	root := filepath.Join("..", "..", "..", "..")
	raw, err := os.ReadFile(filepath.Join(root, "scripts", "scaffold-tarball.sh"))
	if err != nil {
		t.Fatalf("read scaffold-tarball.sh: %v", err)
	}
	script := string(raw)
	block := regexp.MustCompile(`(?m)^PROFILES=\(\n((?:  \S+\n)+)\)$`).FindStringSubmatch(script)
	if block == nil {
		t.Fatal("scaffold-tarball.sh names no PROFILES")
	}
	want := map[string]string{
		"keeper.seccomp.json":    "apps/locus/keeper/seccomp/keeper.json",
		"container.seccomp.json": "apps/locus/keeper/seccomp/container.json",
	}
	shipped := map[string]string{}
	for _, line := range strings.Fields(block[1]) {
		source, name, ok := strings.Cut(line, ":")
		if !ok {
			t.Fatalf("scaffold-tarball.sh's PROFILES entry %q is not SOURCE:NAME", line)
		}
		shipped[name] = source
		if _, err := os.Stat(filepath.Join(root, source)); err != nil {
			t.Errorf("the profile the tarball ships: %v", err)
		}
	}
	if !maps.Equal(shipped, want) {
		t.Errorf("the tarball ships %v, want %v", shipped, want)
	}
	if !strings.Contains(script, `-C "$STAGE" "${PROFILE_NAMES[@]}"`) {
		t.Error("scaffold-tarball.sh does not pack the staged profiles")
	}
	if got := slices.Sorted(maps.Keys(want)); !slices.Equal(got, slices.Sorted(slices.Values(SeccompProfiles))) {
		t.Errorf("SeccompProfiles is %v, want %v", SeccompProfiles, got)
	}
	compose, err := os.ReadFile(filepath.Join(root, "docker-compose.yml"))
	if err != nil {
		t.Fatalf("read docker-compose.yml: %v", err)
	}
	for _, name := range SeccompProfiles {
		if !IsManaged(name) {
			t.Errorf("the tarball ships %s, which `cyfr update` does not refresh", name)
		}
		if !strings.Contains(string(compose), "      - seccomp=./"+name+"\n") {
			t.Errorf("docker-compose.yml does not name ./%s", name)
		}
	}
}

// TestBundledPromptsMatchSeed binds the shipped roster to the seed tree the
// scaffold tarball is packed from (scripts/scaffold-tarball.sh packs
// `-C seed aqua`, so seed/aqua/<path> lands in the tarball as aqua/<path>).
// A scroll added to seed without a roster entry would never be refreshed by
// `cyfr update`; a roster entry the seed no longer ships would match
// nothing. The seed ships no crew member.
func TestBundledPromptsMatchSeed(t *testing.T) {
	seedAqua := filepath.Join("..", "..", "..", "..", "seed", "aqua")

	soulShipped, rulesShipped := false, false
	seedScrolls := map[string]bool{}

	err := filepath.WalkDir(seedAqua, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			return nil
		}
		rel, err := filepath.Rel(seedAqua, path)
		if err != nil {
			return err
		}
		rel = filepath.ToSlash(rel)
		tarPath := "aqua/" + rel

		switch {
		case rel == "aqua.md":
			soulShipped = true
			if !IsManaged(tarPath) {
				t.Errorf("the soul %q is not managed — `cyfr update` will never refresh it", tarPath)
			}
		case rel == "rules.md":
			rulesShipped = true
			if !IsManaged(tarPath) {
				t.Errorf("the rules default %q is not managed — `cyfr update` will never refresh it", tarPath)
			}
		case strings.HasPrefix(rel, "crew/"):
			t.Errorf("the seed ships the crew member %q: no crew member ships, each is the athanor's own", tarPath)
		case strings.HasPrefix(rel, "scrolls/"):
			pack, _, _ := strings.Cut(strings.TrimPrefix(rel, "scrolls/"), "/")
			if pack != "cyfr" {
				t.Errorf("the seed ships the pack %q: CYFR ships its own pack, cyfr, alone", pack)
			}
			if name, ok := strings.CutPrefix(rel, "scrolls/cyfr/skills/"); ok {
				if scroll, file, _ := strings.Cut(name, "/"); file == "SKILL.md" {
					seedScrolls[scroll] = true
				}
			}
			if !IsManaged(tarPath) {
				t.Errorf("CYFR's own pack's file %q is not managed — `cyfr update` will never refresh it", tarPath)
			}
		}
		return nil
	})
	if err != nil {
		t.Fatalf("cannot walk the shipped seed tree at %s: %v", seedAqua, err)
	}

	if !soulShipped {
		t.Fatalf("no soul found at %s", filepath.Join(seedAqua, "aqua.md"))
	}
	if !rulesShipped {
		t.Fatalf("no rules default found at %s", filepath.Join(seedAqua, "rules.md"))
	}
	if len(seedScrolls) == 0 {
		t.Fatalf("no shipped scrolls found under %s", filepath.Join(seedAqua, "skills"))
	}

	if len(seedScrolls) == 0 {
		t.Error("the seed ships no scroll in CYFR's own pack")
	}

	// A member's own crew file or scroll must survive `cyfr update`. Guard the
	// made-up name so the assertion stays honest if seed ever ships it.
	const custom = "custom"
	if seedScrolls[custom] {
		t.Fatalf("the seed tree ships a scroll named %q; pick another name for the member-owned check", custom)
	}
	for _, p := range []string{"aqua/crew/custom.md", "aqua/scrolls/mine/skills/custom/SKILL.md"} {
		if IsManaged(p) {
			t.Errorf("expected member-owned %q NOT to be managed (must be preserved on update)", p)
		}
	}
}

// Fetch verifies and reads the release, writing nothing; Managed names the
// managed files Write(true) then replaces, and a file the member owns is
// left as it is.
func TestFetchWritesNothingUntilWrite(t *testing.T) {
	sc := readSignedChecksums(t)
	serveScaffold(t, sc, sc.version, signedAssets(sc))
	for name, body := range map[string]string{"configuration-guide.md": "an older guide\n", "docker-compose.yml": "services: {mine: {}}\n"} {
		if err := os.WriteFile(name, []byte(body), 0644); err != nil {
			t.Fatal(err)
		}
	}
	r, err := Fetch(sc.version)
	if err != nil {
		t.Fatalf("Fetch: %v", err)
	}
	if got, _ := os.ReadFile("configuration-guide.md"); string(got) != "an older guide\n" {
		t.Errorf("Fetch wrote the guide: %q", got)
	}
	if got := r.Managed(); !slices.Equal(got, []string{"configuration-guide.md"}) {
		t.Errorf("Managed() = %v", got)
	}
	// File answers the release's own bytes, never the project's.
	if got, ok := r.File("docker-compose.yml"); !ok || len(got) == 0 || string(got) == "services: {mine: {}}\n" {
		t.Errorf("File(docker-compose.yml) = %q, %v", got, ok)
	}
	if _, ok := r.File("absent.txt"); ok {
		t.Error("File answers a file the release does not ship")
	}
	if err := r.Write(true); err != nil {
		t.Fatalf("Write: %v", err)
	}
	if got, _ := os.ReadFile("configuration-guide.md"); string(got) != "# Configuration\n" {
		t.Errorf("Write(true) left the guide %q", got)
	}
	if got, _ := os.ReadFile("docker-compose.yml"); string(got) != "services: {mine: {}}\n" {
		t.Errorf("Write(true) replaced the member's docker-compose.yml: %q", got)
	}
	if got := extracted(t); !slices.Equal(got, []string{"configuration-guide.md", "docker-compose.yml"}) {
		t.Errorf("Write left %v; a temporary file stayed behind", got)
	}
}

// TestUpdateRefreshesShippedAquaAndKeepsEveryOther is `cyfr update` over a
// project holding the rules default, CYFR's own pack and a member's: the
// release's aqua/rules.md and files of aqua/scrolls/cyfr/ replace the
// project's, so a new athanor is filled with the release's default, and
// aqua/scrolls/mine/ stays byte for byte, even where the release carries a
// file of that path.
func TestUpdateRefreshesShippedAquaAndKeepsEveryOther(t *testing.T) {
	t.Chdir(t.TempDir())
	for path, data := range map[string]string{
		"aqua/rules.md": "the release before's rules default",
		"aqua/scrolls/cyfr/skills/builder/SKILL.md": "the release before's builder",
		"aqua/scrolls/mine/skills/notes/SKILL.md":   "a member's own scroll",
	} {
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(data), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	r := &Release{entries: []entry{
		{name: "aqua/rules.md", mode: 0o644, data: []byte("this release's rules default")},
		{name: "aqua/scrolls/cyfr/.cyfr-pack.json", mode: 0o644, data: []byte("{}\n")},
		{name: "aqua/scrolls/cyfr/skills/builder/SKILL.md", mode: 0o644, data: []byte("this release's builder")},
		{name: "aqua/scrolls/mine/skills/notes/SKILL.md", mode: 0o644, data: []byte("a release's file of that path")},
	}}
	if err := r.Write(true); err != nil {
		t.Fatal(err)
	}
	for path, want := range map[string]string{
		"aqua/rules.md":                             "this release's rules default",
		"aqua/scrolls/cyfr/.cyfr-pack.json":         "{}\n",
		"aqua/scrolls/cyfr/skills/builder/SKILL.md": "this release's builder",
		"aqua/scrolls/mine/skills/notes/SKILL.md":   "a member's own scroll",
	} {
		got, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		if string(got) != want {
			t.Errorf("%s holds %q after the update, want %q", path, got, want)
		}
	}
}
