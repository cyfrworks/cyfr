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
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/cyfr/codex/internal/release"
	"github.com/cyfr/codex/internal/repotest"
	"github.com/sigstore/sigstore-go/pkg/root"
)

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
	raw := repotest.Vector(t, "release_manifest.json")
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

type roundTripper func(*http.Request) (*http.Response, error)

func (f roundTripper) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

// serveScaffold answers for a release's scaffold assets where the release has
// them, in a fresh working directory, with the vector file's test instance as the
// trust root, and counts the tarball's downloads.
func serveScaffold(t *testing.T, sc signedChecksums, version string, assets map[string][]byte) *atomic.Int64 {
	t.Helper()
	var tarballGets atomic.Int64
	savedTransport, savedTrust := http.DefaultTransport, release.TrustMaterial
	t.Cleanup(func() { http.DefaultTransport, release.TrustMaterial = savedTransport, savedTrust })
	http.DefaultTransport = roundTripper(func(r *http.Request) (*http.Response, error) {
		name, is := strings.CutPrefix(r.URL.String(), "https://github.com/cyfrworks/cyfr/releases/download/"+version+"/")
		if name == "cyfr-scaffold.tar.gz" {
			tarballGets.Add(1)
		}
		status, body := http.StatusOK, assets[name]
		if !is || body == nil {
			status = http.StatusNotFound
		}
		return &http.Response{StatusCode: status, Body: io.NopCloser(bytes.NewReader(body)), Header: http.Header{}, Request: r}, nil
	})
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
	r, err := Fetch(t.Context(), sc.version)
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
			_, err := Fetch(t.Context(), c.version)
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
		_, err := Fetch(t.Context(), sc.version)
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

	_, err := Fetch(t.Context(), sc.version)
	if !errors.Is(err, release.ErrUnverified) {
		t.Fatalf("a signed checksums.txt beside an altered tarball answered %v, not ErrUnverified", err)
	}
	if got := extracted(t); len(got) != 0 {
		t.Fatalf("extracted %v from a tarball the signed checksums.txt does not name", got)
	}
}

// `cyfr update` refreshes the seccomp profiles and the WIT definitions, which
// are CYFR's, and writes over nothing else that is in a folder: neither what
// a person may have edited, nor what CYFR's image has itself.
func TestIsManaged(t *testing.T) {
	for _, p := range []string{"keeper.seccomp.json", "container.seccomp.json", "wit", "wit/host.wit", "wit/cyfr/oauth/token.wit"} {
		if !IsManaged(p) {
			t.Errorf("an update does not refresh %s", p)
		}
	}
	for _, p := range []string{
		"docker-compose.yml", "docker-compose.override.yml", "Caddyfile", ".env", ".env.example", ".env.locus.example",
		"data", "data/home/home.db", "data/teller/keyring.json", "notes", "notes/mine.md",
	} {
		if IsManaged(p) {
			t.Errorf("an update writes over %s", p)
		}
	}
}

// What a release packs (scripts/release/scaffold.sh) is either refreshed by
// each update or one of the few files that are a person's own once they are
// there, and the stack it packs names each profile it packs.
func TestWhatAReleasePacksIsAccountedFor(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the release is packed by a Bash script")
	}
	packed := filepath.Join(t.TempDir(), "cyfr-scaffold.tar.gz")
	if out, err := exec.Command(repotest.Path("scripts/release/scaffold.sh"), packed).CombinedOutput(); err != nil {
		t.Fatalf("scaffold.sh: %v\n%s", err, out)
	}
	f, err := os.Open(packed)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	gz, err := gzip.NewReader(f)
	if err != nil {
		t.Fatal(err)
	}
	var theirs, managed []string
	stack := ""
	for tr := tar.NewReader(gz); ; {
		h, err := tr.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			t.Fatal(err)
		}
		name := strings.TrimPrefix(h.Name, "./")
		if name == "docker-compose.yml" {
			data, err := io.ReadAll(tr)
			if err != nil {
				t.Fatal(err)
			}
			stack = string(data)
		}
		switch {
		case h.Typeflag == tar.TypeDir || strings.HasPrefix(name, "LICENSE"):
		case IsManaged(name):
			managed = append(managed, name)
		default:
			theirs = append(theirs, name)
		}
	}
	slices.Sort(theirs)
	if want := []string{".env.example", ".env.locus.example", "Caddyfile", "docker-compose.yml"}; !slices.Equal(theirs, want) {
		t.Errorf("a release packs %v that no update refreshes, want %v", theirs, want)
	}
	if !slices.ContainsFunc(managed, func(name string) bool { return strings.HasPrefix(name, "wit/") }) {
		t.Errorf("a release packs no WIT definition: %v", managed)
	}
	for _, name := range SeccompProfiles {
		if !slices.Contains(managed, name) || !strings.Contains(stack, "seccomp=./"+name+"\n") {
			t.Errorf("a release does not pack %s, or its stack does not name it", name)
		}
	}
}

// An update puts this release's profiles and definitions in the place of the
// one's before, and leaves the person's own files as they are; a first run
// lays down what is not there and replaces nothing.
func TestAnUpdateRefreshesCYFRsOwnFilesAlone(t *testing.T) {
	release := &Release{entries: []entry{
		{name: "keeper.seccomp.json", mode: 0o644, data: []byte("this release's profile")},
		{name: "wit/host.wit", mode: 0o644, data: []byte("this release's definition")},
		{name: "Caddyfile", mode: 0o644, data: []byte("this release's Caddyfile")},
		{name: ".env.example", mode: 0o644, data: []byte("this release's template")},
	}}
	for update, want := range map[bool]map[string]string{
		true:  {"keeper.seccomp.json": "this release's profile", "wit/host.wit": "this release's definition", "Caddyfile": "mine", ".env.example": "this release's template"},
		false: {"keeper.seccomp.json": "the one before", "wit/host.wit": "the one before", "Caddyfile": "mine", ".env.example": "this release's template"},
	} {
		t.Chdir(t.TempDir())
		if err := os.Mkdir("wit", 0o755); err != nil {
			t.Fatal(err)
		}
		for name, content := range map[string]string{"keeper.seccomp.json": "the one before", "wit/host.wit": "the one before", "Caddyfile": "mine"} {
			if err := os.WriteFile(name, []byte(content), 0o644); err != nil {
				t.Fatal(err)
			}
		}
		if err := release.Write(update); err != nil {
			t.Fatal(err)
		}
		for name, content := range want {
			if got, err := os.ReadFile(name); err != nil || string(got) != content {
				t.Errorf("Write(%t) left %s as %q (%v), want %q", update, name, got, err, content)
			}
		}
	}
}

// Parse normalises archive names with slash paths on every platform, skips
// entries that climb out, are absolute or carry backslashes, and keeps every
// managed file under wit/ recognisable to Managed, File and Write.
func TestParseKeepsManagedSlashPathsOnEveryPlatform(t *testing.T) {
	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gz)
	entries := []struct {
		name string
		dir  bool
		body string
	}{
		{name: "./", dir: true},
		{name: "wit/", dir: true},
		{name: "./wit/host.wit", body: "package cyfr:host;\n"},
		{name: "wit/cyfr/", dir: true},
		{name: "wit/cyfr/added.wit", body: "package cyfr:added;\n"},
		{name: "keeper.seccomp.json", body: `{"defaultAction":"SCMP_ACT_ERRNO"}` + "\n"},
		{name: "container.seccomp.json", body: `{"defaultAction":"SCMP_ACT_ERRNO"}` + "\n"},
		{name: "Caddyfile", body: ":80 {}\n"},
		{name: "../escaped.wit", body: "nope"},
		{name: "/abs.wit", body: "nope"},
		{name: `wit\backslash.wit`, body: "nope"},
	}
	for _, e := range entries {
		h := &tar.Header{Name: e.name, Mode: 0o644, Size: int64(len(e.body)), Typeflag: tar.TypeReg}
		if e.dir {
			h.Mode, h.Size, h.Typeflag = 0o755, 0, tar.TypeDir
		}
		if err := tw.WriteHeader(h); err != nil {
			t.Fatal(err)
		}
		if !e.dir {
			if _, err := tw.Write([]byte(e.body)); err != nil {
				t.Fatal(err)
			}
		}
	}
	if err := errors.Join(tw.Close(), gz.Close()); err != nil {
		t.Fatal(err)
	}

	r, err := Parse(buf.Bytes())
	if err != nil {
		t.Fatalf("Parse: %v", err)
	}
	wantManaged := []string{"wit/host.wit", "wit/cyfr/added.wit", "keeper.seccomp.json", "container.seccomp.json"}
	if got := r.Managed(); !slices.Equal(got, wantManaged) {
		t.Fatalf("Managed() = %v, want %v", got, wantManaged)
	}
	if data, ok := r.File("wit/host.wit"); !ok || string(data) != "package cyfr:host;\n" {
		t.Errorf("File(wit/host.wit) = %q, %v", data, ok)
	}
	if _, ok := r.File(`wit\backslash.wit`); ok {
		t.Error("Parse kept an archive entry containing a backslash")
	}

	t.Chdir(t.TempDir())
	if err := os.MkdirAll(filepath.Join("wit", "cyfr"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join("wit", "host.wit"), []byte("old host\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile("Caddyfile", []byte("custom caddy\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := r.Write(true); err != nil {
		t.Fatalf("Write(true): %v", err)
	}
	if got, err := os.ReadFile(filepath.Join("wit", "host.wit")); err != nil || string(got) != "package cyfr:host;\n" {
		t.Errorf("wit/host.wit = %q (%v), want updated bytes", got, err)
	}
	if got, err := os.ReadFile(filepath.Join("wit", "cyfr", "added.wit")); err != nil || string(got) != "package cyfr:added;\n" {
		t.Errorf("wit/cyfr/added.wit = %q (%v), want new bytes", got, err)
	}
	if got, err := os.ReadFile("Caddyfile"); err != nil || string(got) != "custom caddy\n" {
		t.Errorf("Caddyfile = %q (%v), want existing operator file untouched", got, err)
	}
	if _, err := os.Lstat(`wit\backslash.wit`); err == nil {
		t.Error("Write created a file from an entry containing a backslash")
	}

	// Where there is none, an update leaves it to its switch, and a first run
	// lays it.
	for _, update := range []bool{true, false} {
		if err := os.RemoveAll("Caddyfile"); err != nil {
			t.Fatal(err)
		}
		if err := r.Write(update); err != nil {
			t.Fatalf("Write(%t): %v", update, err)
		}
		if _, err := os.Lstat("Caddyfile"); (err == nil) == update {
			t.Errorf("Write(%t) laid Caddyfile: %t", update, err == nil)
		}
	}
}
