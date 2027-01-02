// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package release

import (
	"archive/tar"
	"archive/zip"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sigstore/sigstore-go/pkg/root"
)

func tarGz(t *testing.T, name string, body []byte) []byte {
	t.Helper()
	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gz)
	for _, f := range []struct {
		name string
		body []byte
	}{{"README.md", []byte("# cyfr\n")}, {name, body}} {
		if err := tw.WriteHeader(&tar.Header{Name: f.name, Mode: 0o755, Size: int64(len(f.body)), Typeflag: tar.TypeReg}); err != nil {
			t.Fatal(err)
		}
		if _, err := tw.Write(f.body); err != nil {
			t.Fatal(err)
		}
	}
	if err := errors.Join(tw.Close(), gz.Close()); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func zipped(t *testing.T, name string, body []byte) []byte {
	t.Helper()
	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	w, err := zw.Create(name)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := w.Write(body); err != nil {
		t.Fatal(err)
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

// binaryRelease is one release's assets, signed by a test instance of its
// own as the release workflow signs them, served under /<version>/.
type binaryRelease struct {
	version string
	sig     *testSigstore
	trusted root.TrustedMaterial
	assets  map[string][]byte
}

func newBinaryRelease(t *testing.T, version string) *binaryRelease {
	t.Helper()
	sig, err := newTestSigstore(time.Now(), 24*time.Hour)
	if err != nil {
		t.Fatal(err)
	}
	trusted, err := sig.trustedRoot()
	if err != nil {
		t.Fatal(err)
	}
	r := &binaryRelease{version: version, sig: sig, trusted: trusted, assets: map[string][]byte{}}
	r.assets[ArchiveName(version, "linux", "amd64")] = tarGz(t, "cyfr", []byte("cyfr linux "+version))
	r.assets[ArchiveName(version, "windows", "arm64")] = zipped(t, "cyfr.exe", []byte("cyfr windows "+version))
	r.assets[ArchiveName(version, "darwin", "arm64")] = tarGz(t, "other", []byte("no cyfr here"))
	r.signChecksums(t, Identity(version), Issuer)
	return r
}

// signChecksums writes checksums.txt over every archive and signs it under
// identity and issuer.
func (r *binaryRelease) signChecksums(t *testing.T, identity, issuer string) {
	t.Helper()
	var lines []string
	for name, data := range r.assets {
		if strings.HasPrefix(name, "cyfr") {
			lines = append(lines, fmt.Sprintf("%x  %s", sha256.Sum256(data), name))
		}
	}
	checksums := []byte(strings.Join(lines, "\n") + "\n")
	bundle, err := r.sig.sign(identity, issuer, checksums)
	if err != nil {
		t.Fatal(err)
	}
	r.assets["checksums.txt"], r.assets["checksums.txt"+BundleSuffix] = checksums, bundle
}

// serve points FetchBinary at the release and its trust at the release's
// instance, restoring both when the test ends.
func (r *binaryRelease) serve(t *testing.T) {
	t.Helper()
	files := map[string][]byte{}
	for name, data := range r.assets {
		files["/"+r.version+"/"+name] = data
	}
	srv, _ := serveRelease(t, files)
	savedChecksums, savedDownload, savedTrust := checksumsURLTemplate, downloadURLTemplate, TrustMaterial
	t.Cleanup(func() {
		checksumsURLTemplate, downloadURLTemplate, TrustMaterial = savedChecksums, savedDownload, savedTrust
	})
	checksumsURLTemplate = srv.URL + "/%s/checksums.txt"
	downloadURLTemplate = srv.URL + "/%s/%s"
	TrustMaterial = func(context.Context) (root.TrustedMaterial, error) { return r.trusted, nil }
}

// The archive a signed checksums.txt names answers its binary, a gzipped
// tar's cyfr and a zip's cyfr.exe, for a release and a pre-release alike.
func TestFetchBinaryAnswersTheVerifiedBinary(t *testing.T) {
	for _, version := range []string{"0.9.0", "0.9.0-rc.1"} {
		r := newBinaryRelease(t, version)
		r.serve(t)
		for _, platform := range []struct{ goos, goarch, want string }{
			{"linux", "amd64", "cyfr linux " + version},
			{"windows", "arm64", "cyfr windows " + version},
		} {
			got, err := FetchBinary(context.Background(), version, platform.goos, platform.goarch)
			if err != nil {
				t.Fatalf("FetchBinary %s %s/%s: %v", version, platform.goos, platform.goarch, err)
			}
			if string(got) != platform.want {
				t.Errorf("FetchBinary %s %s/%s answered %q", version, platform.goos, platform.goarch, got)
			}
		}
	}
}

// Every way the archive is not the release workflow's for the version
// refuses with ErrUnverified, and answers no binary.
func TestFetchBinaryRefusesWhatDoesNotVerify(t *testing.T) {
	linux := ArchiveName("0.9.0", "linux", "amd64")
	cases := []struct {
		name    string
		version string
		goos    string
		edit    func(t *testing.T, r *binaryRelease)
	}{
		{"an archive changed after signing", "0.9.0", "linux", func(t *testing.T, r *binaryRelease) {
			r.assets[linux] = tarGz(t, "cyfr", []byte("attacker"))
		}},
		{"checksums.txt changed after signing", "0.9.0", "linux", func(t *testing.T, r *binaryRelease) {
			r.assets[linux] = tarGz(t, "cyfr", []byte("attacker"))
			sum := sha256.Sum256(r.assets[linux])
			lines := strings.Split(string(r.assets["checksums.txt"]), "\n")
			for i, line := range lines {
				if strings.HasSuffix(line, linux) {
					lines[i] = fmt.Sprintf("%x  %s", sum, linux)
				}
			}
			r.assets["checksums.txt"] = []byte(strings.Join(lines, "\n"))
		}},
		{"another workflow of the repository", "0.9.0", "linux", func(t *testing.T, r *binaryRelease) {
			r.signChecksums(t, "https://github.com/cyfrworks/cyfr/.github/workflows/test.yml@refs/tags/0.9.0", Issuer)
		}},
		{"the release workflow at another ref", "0.9.0", "linux", func(t *testing.T, r *binaryRelease) {
			r.signChecksums(t, "https://github.com/cyfrworks/cyfr/.github/workflows/release.yml@refs/heads/main", Issuer)
		}},
		{"another issuer", "0.9.0", "linux", func(t *testing.T, r *binaryRelease) {
			r.signChecksums(t, Identity("0.9.0"), "https://issuer.example")
		}},
		{"a bundle that is not a bundle", "0.9.0", "linux", func(t *testing.T, r *binaryRelease) {
			r.assets["checksums.txt"+BundleSuffix] = []byte("not a bundle")
		}},
		{"no line for the platform's archive", "0.9.0", "freebsd", func(*testing.T, *binaryRelease) {}},
		{"an archive without the binary", "0.9.0", "darwin", func(*testing.T, *binaryRelease) {}},
		{"a version that is not a release", "0.9", "linux", func(*testing.T, *binaryRelease) {}},
		{"a version with build metadata", "0.9.0+build.1", "linux", func(*testing.T, *binaryRelease) {}},
		// The pre-release's assets, their checksums.txt signed for the
		// release's tag.
		{"a pre-release signed for its release's tag", "0.9.0-rc.1", "linux", func(t *testing.T, r *binaryRelease) {
			r.signChecksums(t, Identity("0.9.0"), Issuer)
		}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			version := "0.9.0"
			if IsPrerelease(c.version) {
				version = c.version
			}
			r := newBinaryRelease(t, version)
			c.edit(t, r)
			r.serve(t)
			goarch := map[string]string{"linux": "amd64", "freebsd": "amd64", "darwin": "arm64"}[c.goos]
			got, err := FetchBinary(context.Background(), c.version, c.goos, goarch)
			if !errors.Is(err, ErrUnverified) {
				t.Errorf("FetchBinary = %v, want ErrUnverified", err)
			}
			if got != nil {
				t.Errorf("FetchBinary answered %d bytes", len(got))
			}
		})
	}

	// A missing signature is a transport failure, not a pass.
	r := newBinaryRelease(t, "0.9.0")
	delete(r.assets, "checksums.txt"+BundleSuffix)
	r.serve(t)
	if got, err := FetchBinary(context.Background(), "0.9.0", "linux", "amd64"); err == nil || got != nil || !strings.Contains(err.Error(), "404") {
		t.Errorf("FetchBinary without a bundle = %d bytes, %v; want a 404 refusal", len(got), err)
	}
}

// WriteAsset writes what the checksums signed for the very tag name, and
// nothing where they are another release's, whole and rightly signed as those
// are.
func TestWriteAssetWritesWhatIsSignedForTheTag(t *testing.T) {
	const asset = "cyfr-schema.tar.gz"
	cases := []struct {
		name string
		edit func(r *binaryRelease)
		want bool
	}{
		{"the release's own", func(*binaryRelease) {}, true},
		{"another release's, with its checksums and their signature", func(r *binaryRelease) {
			r.signChecksums(t, Identity("0.8.0"), Issuer)
		}, false},
		{"one changed after signing", func(r *binaryRelease) { r.assets[asset] = []byte("changed") }, false},
		{"one that checksums.txt does not name", func(r *binaryRelease) {
			data := r.assets[asset]
			delete(r.assets, asset)
			r.signChecksums(t, Identity("0.9.0"), Issuer)
			r.assets[asset] = data
		}, false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			r := newBinaryRelease(t, "0.9.0")
			r.assets[asset] = []byte("the schema")
			r.signChecksums(t, Identity("0.9.0"), Issuer)
			c.edit(r)
			r.serve(t)
			file := filepath.Join(t.TempDir(), "schema")
			err := WriteAsset(context.Background(), "0.9.0", asset, file)
			got, unread := os.ReadFile(file)
			if c.want && (err != nil || string(got) != "the schema") {
				t.Errorf("WriteAsset = %v, and wrote %q", err, got)
			}
			if !c.want && (!errors.Is(err, ErrUnverified) || !os.IsNotExist(unread)) {
				t.Errorf("WriteAsset = %v, want ErrUnverified, and wrote %q", err, got)
			}
		})
	}
}

// A file that is here is the release's by the signature beside it, and by no
// other tag's, nor by that of a run that had the tag before.
func TestVerifyFileHoldsAFileToTheTagAndItsCommit(t *testing.T) {
	for _, c := range []struct {
		name string
		edit func(r *binaryRelease)
		want bool
	}{
		{"the release's own", func(*binaryRelease) {}, true},
		{"signed for this tag by a run at another commit", func(r *binaryRelease) {
			r.sig.commit = strings.Repeat("b", 40)
			r.signChecksums(t, Identity("0.9.0"), Issuer)
		}, false},
		{"signed by a run that names no commit", func(r *binaryRelease) {
			r.sig.commit = ""
			r.signChecksums(t, Identity("0.9.0"), Issuer)
		}, false},
		{"signed for another tag", func(r *binaryRelease) { r.signChecksums(t, Identity("0.8.0"), Issuer) }, false},
		{"changed after signing", func(r *binaryRelease) {
			r.assets["checksums.txt"] = append(r.assets["checksums.txt"], '\n')
		}, false},
	} {
		t.Run(c.name, func(t *testing.T) {
			r := newBinaryRelease(t, "0.9.0")
			c.edit(r)
			r.serve(t)
			file := filepath.Join(t.TempDir(), "checksums.txt")
			for name, data := range map[string][]byte{file: r.assets["checksums.txt"], file + BundleSuffix: r.assets["checksums.txt"+BundleSuffix]} {
				if err := os.WriteFile(name, data, 0o600); err != nil {
					t.Fatal(err)
				}
			}
			err := VerifyFile(context.Background(), "0.9.0", testCommit, file)
			if c.want && err != nil || !c.want && !errors.Is(err, ErrUnverified) {
				t.Errorf("VerifyFile = %v", err)
			}
		})
	}
}

// A download ends once nothing of it came for a while, and when whoever asked for it
// gives up. One that is slow and goes on is read to its end.
func TestADownloadEndsWhereNothingComes(t *testing.T) {
	saved := fetchSilence
	t.Cleanup(func() { fetchSilence = saved })
	fetchSilence = 300 * time.Millisecond
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		pieces := 1
		if r.URL.Path == "/slow" {
			pieces = 10
		}
		for nth := range pieces {
			if nth > 0 {
				time.Sleep(60 * time.Millisecond)
			}
			_, _ = io.WriteString(w, "piece ")
			w.(http.Flusher).Flush()
		}
		if r.URL.Path == "/stands" {
			<-r.Context().Done()
		}
	}))
	t.Cleanup(srv.Close)
	if got, err := fetchBounded(t.Context(), srv.URL+"/slow", 1024); err != nil || string(got) != strings.Repeat("piece ", 10) {
		t.Errorf("a slow one is %q, %v", got, err)
	}
	if _, err := fetchBounded(t.Context(), srv.URL+"/stands", 1024); err == nil || errors.Is(err, ErrUnverified) || !strings.Contains(err.Error(), "nothing came for 300ms") {
		t.Errorf("one that stands still is %v", err)
	}
	ctx, gives := context.WithCancel(t.Context())
	time.AfterFunc(50*time.Millisecond, gives)
	if _, err := fetchBounded(ctx, srv.URL+"/stands", 1024); !errors.Is(err, context.Canceled) {
		t.Errorf("one that was given up is %v", err)
	}
}
