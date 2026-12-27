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
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/cyfr/codex/internal/release"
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
