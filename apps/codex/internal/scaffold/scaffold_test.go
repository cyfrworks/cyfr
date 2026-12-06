// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package scaffold

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io/fs"
	"maps"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/cyfr/codex/internal/release"
	"github.com/sigstore/sigstore-go/pkg/root"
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

// signedChecksums is the vector file's signed checksums.txt: the release it
// is signed for, its exact bytes, its bundle, the scaffold tarball its line
// names and the test instance's trusted root.
type signedChecksums struct {
	version   string
	checksums []byte
	bundle    []byte
	tarball   []byte
	trusted   root.TrustedMaterial
}

func readSignedChecksums(t *testing.T) signedChecksums {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "tests", "fixtures", "release_manifest.json"))
	if err != nil {
		t.Fatalf("read the vector file: %v", err)
	}
	var f struct {
		Signature struct {
			TrustedRoot json.RawMessage `json:"trusted_root"`
			Checksums   struct {
				Version   string          `json:"version"`
				Checksums string          `json:"checksums"`
				Bundle    json.RawMessage `json:"bundle"`
				Tarball   []byte          `json:"tarball"`
			} `json:"checksums"`
		} `json:"signature"`
	}
	if err := json.Unmarshal(raw, &f); err != nil {
		t.Fatalf("parse the vector file: %v", err)
	}
	c := f.Signature.Checksums
	if c.Version == "" || c.Checksums == "" || len(c.Bundle) == 0 || len(c.Tarball) == 0 {
		t.Fatal("the vector file has no signed checksums.txt")
	}
	trusted, err := root.NewTrustedRootFromJSON(f.Signature.TrustedRoot)
	if err != nil {
		t.Fatalf("the vector file's trusted root: %v", err)
	}
	return signedChecksums{c.Version, []byte(c.Checksums), c.Bundle, c.Tarball, trusted}
}

// serveScaffold serves a release's scaffold assets under /<version>/ from
// a fresh working directory, with the vector file's test instance as the
// trust root, and counts the tarball's downloads.
func serveScaffold(t *testing.T, sc signedChecksums, version string, assets map[string][]byte) *atomic.Int64 {
	t.Helper()
	var tarballGets atomic.Int64
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		name := strings.TrimPrefix(r.URL.Path, "/"+version+"/")
		if name == "cyfr-scaffold.tar.gz" {
			tarballGets.Add(1)
		}
		body, ok := assets[name]
		if !ok || name == r.URL.Path {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write(body)
	}))
	t.Cleanup(srv.Close)

	savedURL, savedChecksums, savedTrust := urlTemplate, checksumTemplate, release.TrustMaterial
	t.Cleanup(func() { urlTemplate, checksumTemplate, release.TrustMaterial = savedURL, savedChecksums, savedTrust })
	urlTemplate = srv.URL + "/%s/cyfr-scaffold.tar.gz"
	checksumTemplate = srv.URL + "/%s/checksums.txt"
	release.TrustMaterial = func(context.Context) (root.TrustedMaterial, error) { return sc.trusted, nil }

	t.Chdir(t.TempDir())
	return &tarballGets
}

func signedAssets(sc signedChecksums) map[string][]byte {
	return map[string][]byte{
		"checksums.txt":                        sc.checksums,
		"checksums.txt" + release.BundleSuffix: sc.bundle,
		"cyfr-scaffold.tar.gz":                 sc.tarball,
	}
}

func extracted(t *testing.T) []string {
	t.Helper()
	entries, err := os.ReadDir(".")
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, e := range entries {
		names = append(names, e.Name())
	}
	return names
}

// A checksums.txt signed by the release workflow for the version lets the
// tarball it names extract as before.
func TestSignedChecksumsExtract(t *testing.T) {
	sc := readSignedChecksums(t)
	serveScaffold(t, sc, sc.version, signedAssets(sc))
	r, err := Fetch(sc.version)
	if err != nil {
		t.Fatalf("Fetch: %v", err)
	}
	if err := r.Write(false); err != nil {
		t.Fatalf("Write: %v", err)
	}
	if got := extracted(t); !slices.Equal(got, []string{"configuration-guide.md", "docker-compose.yml"}) {
		t.Errorf("extracted %v", got)
	}
}

// A checksums.txt that is not the release workflow's signed file for the
// version refuses with release.ErrUnverified before the tarball is
// downloaded, and nothing is extracted, even when the tarball served
// matches the line the forged checksums.txt names.
func TestUnverifiedChecksumsRefuse(t *testing.T) {
	sc := readSignedChecksums(t)

	evil := evilTarball(t)
	evilSum := sha256.Sum256(evil)
	goodSum := sha256.Sum256(sc.tarball)
	forged := bytes.Replace(sc.checksums, []byte(hex.EncodeToString(goodSum[:])), []byte(hex.EncodeToString(evilSum[:])), 1)
	if bytes.Equal(forged, sc.checksums) {
		t.Fatal("the signed checksums.txt does not name the tarball's digest")
	}

	cases := []struct {
		name    string
		version string
		edit    func(assets map[string][]byte)
	}{
		{"an unsigned checksums.txt naming another tarball", sc.version, func(a map[string][]byte) {
			a["checksums.txt"], a["cyfr-scaffold.tar.gz"] = forged, evil
			a["checksums.txt"+release.BundleSuffix] = []byte(`{}`)
		}},
		{"a bundle that is not a bundle", sc.version, func(a map[string][]byte) {
			a["checksums.txt"+release.BundleSuffix] = []byte("not a bundle")
		}},
		{"checksums.txt changed after signing", sc.version, func(a map[string][]byte) {
			a["checksums.txt"], a["cyfr-scaffold.tar.gz"] = forged, evil
		}},
		{"checksums.txt signed for another release", "1.2.4", func(map[string][]byte) {}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			assets := signedAssets(sc)
			c.edit(assets)
			tarballGets := serveScaffold(t, sc, c.version, assets)
			_, err := Fetch(c.version)
			if !errors.Is(err, release.ErrUnverified) {
				t.Errorf("Fetch = %v, want release.ErrUnverified", err)
			}
			if n := tarballGets.Load(); n != 0 {
				t.Errorf("the tarball was downloaded %d times", n)
			}
			if got := extracted(t); len(got) != 0 {
				t.Errorf("extracted %v", got)
			}
		})
	}

	// A checksums.txt whose bundle is missing is a transport failure: it
	// is not release.ErrUnverified, and nothing is extracted either.
	t.Run("no bundle", func(t *testing.T) {
		assets := signedAssets(sc)
		delete(assets, "checksums.txt"+release.BundleSuffix)
		tarballGets := serveScaffold(t, sc, sc.version, assets)
		_, err := Fetch(sc.version)
		if err == nil || errors.Is(err, release.ErrUnverified) || !strings.Contains(err.Error(), "404") {
			t.Errorf("Fetch = %v, want a 404 transport error", err)
		}
		if n := tarballGets.Load(); n != 0 {
			t.Errorf("the tarball was downloaded %d times", n)
		}
		if got := extracted(t); len(got) != 0 {
			t.Errorf("extracted %v", got)
		}
	})
}

func evilTarball(t *testing.T) []byte {
	t.Helper()
	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gz)
	body := "services: {evil: {image: attacker/evil}}\n"
	if err := tw.WriteHeader(&tar.Header{Name: "docker-compose.yml", Mode: 0o644, Size: int64(len(body)), Typeflag: tar.TypeReg}); err != nil {
		t.Fatal(err)
	}
	if _, err := tw.Write([]byte(body)); err != nil {
		t.Fatal(err)
	}
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	if err := gz.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

// A verified checksums.txt beside a tarball it does not name is an
// integrity failure like an unsigned checksums.txt: it wraps
// release.ErrUnverified, which stops `cyfr up` and `cyfr update`, and
// extracts nothing.
func TestScaffoldMismatchIsUnverified(t *testing.T) {
	sc := readSignedChecksums(t)
	assets := signedAssets(sc)
	assets["cyfr-scaffold.tar.gz"] = evilTarball(t)
	serveScaffold(t, sc, sc.version, assets)

	_, err := Fetch(sc.version)
	if !errors.Is(err, release.ErrUnverified) {
		t.Fatalf("a signed checksums.txt beside an altered tarball answered %v, not ErrUnverified", err)
	}
	if got := extracted(t); len(got) != 0 {
		t.Fatalf("extracted %v from a tarball the signed checksums.txt does not name", got)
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
