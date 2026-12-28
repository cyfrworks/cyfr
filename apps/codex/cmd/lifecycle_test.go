// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/release"
	"github.com/cyfr/codex/internal/repotest"
	"github.com/cyfr/codex/internal/scaffold"
	"github.com/sigstore/sigstore-go/pkg/root"
)

// envFile is a dotenv file's lines as a test reads them: its values as
// access.ReadEnvValues reads them (value), and the lines that name a key
// (assignments), which a test counts on files with no value running
// across lines.
type envFile struct {
	lines []string
}

func parseEnvFile(text string) *envFile { return &envFile{lines: strings.Split(text, "\n")} }

func (f *envFile) String() string { return strings.Join(f.lines, "\n") }

// assignments are the indexes of the lines that assign key, in the forms
// access.ReadEnvValues reads: `key=…`, `export key=…`, `key: …` and a bare
// `key`.
func (f *envFile) assignments(key string) []int {
	var found []int
	for i, line := range f.lines {
		line = strings.TrimLeft(line, " \t")
		if rest, ok := strings.CutPrefix(line, "export"); ok && rest != "" && (rest[0] == ' ' || rest[0] == '\t') {
			line = strings.TrimLeft(rest, " \t")
		}
		if rest, ok := strings.CutPrefix(line, key); ok {
			if rest = strings.TrimLeft(strings.TrimRight(rest, "\r"), " \t"); rest == "" || rest[0] == '=' || rest[0] == ':' {
				found = append(found, i)
			}
		}
	}
	return found
}

// A generated key is 32 random bytes as 64 lowercase hexadecimal digits,
// the form cyfr, the worker and both Locus services all accept, and
// never repeats.
func TestGenerateHexKey(t *testing.T) {
	first, err := generateHexKey()
	if err != nil {
		t.Fatal(err)
	}
	second, err := generateHexKey()
	if err != nil {
		t.Fatal(err)
	}
	if !regexp.MustCompile(`^[0-9a-f]{64}$`).MatchString(first) {
		t.Errorf("key %q is not 64 hexadecimal digits", first)
	}
	if first == second {
		t.Error("two generated keys are equal")
	}
}

// workerAuthVectors is the part of contracts/vectors/worker_auth.json that
// the CLI's derivation consumes.
type workerAuthVectors struct {
	RootHex  string `json:"root_hex"`
	Service  string `json:"service"`
	RootText struct {
		Valid   []string `json:"valid"`
		Invalid []string `json:"invalid"`
	} `json:"root_text"`
	Keys struct {
		WorkerHex string `json:"worker_hex"`
	} `json:"keys"`
}

// The service key a first run writes is the value the vector file records for
// its root and service, and the root is read as CYFR reads
// CYFR_LOCUS_RUNTIME_ROOT.
func TestWorkerKeyReproducesTheVectorFile(t *testing.T) {
	raw := repotest.Vector(t, "worker_auth.json")
	var v workerAuthVectors
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	if v.RootHex == "" || v.Service == "" || v.Keys.WorkerHex == "" || len(v.RootText.Valid) == 0 || len(v.RootText.Invalid) == 0 {
		t.Fatalf("the vector file lacks what this test reads: %+v", v)
	}

	root, ok := decodeHexKey(v.RootHex)
	if !ok {
		t.Fatalf("root_hex %q does not decode", v.RootHex)
	}
	if got := hex.EncodeToString(workerKey(root, v.Service)); got != v.Keys.WorkerHex {
		t.Errorf("worker key for %s = %s, the vector file records %s", v.Service, got, v.Keys.WorkerHex)
	}

	for _, text := range v.RootText.Valid {
		if got, ok := decodeHexKey(text); !ok || hex.EncodeToString(got) != strings.ToLower(v.RootHex) {
			t.Errorf("valid root text %q decodes to %x, %v", text, got, ok)
		}
	}
	for _, text := range v.RootText.Invalid {
		if _, ok := decodeHexKey(text); ok {
			t.Errorf("invalid root text %q decodes", text)
		}
	}
}

// The shipped template documents every setting the first run writes: the local
// head's keys assigned once each, no key of another kind's head
// assigned. Each key stackKeys writes is assigned there once, empty, so
// the editor writes every one on its own line.
func TestShippedTemplateCarriesInitsAnchors(t *testing.T) {
	text := readShippedTemplate(t)
	f := parseEnvFile(text)
	for key, want := range map[string]string{"CYFR_BROWSER": "none", "CYFR_HOST": "localhost", "CYFR_PORT": "4000"} {
		if v, assigned := f.value(key); !assigned || v != want || len(f.assignments(key)) != 1 {
			t.Errorf("the shipped template's %s is %q (assigned: %v, on %d lines), want %s on one line", key, v, assigned, len(f.assignments(key)), want)
		}
	}
	for _, key := range []string{"CYFR_PUBLIC_URL", "CYFR_TAILNET_NODE_ID", "CADDY_ACME_EMAIL", "CYFR_PROXY_PUBLISH"} {
		if _, assigned := f.value(key); assigned {
			t.Errorf("the shipped template assigns %s, which none's head omits", key)
		}
	}
	for _, key := range templateKeys {
		if v, assigned := f.value(key); !assigned || v != "" || len(f.assignments(key)) != 1 {
			t.Errorf("the shipped template does not assign %s empty on one line (%q, assigned: %v)", key, v, assigned)
		}
	}
	if _, assigned := f.value(serviceIDVar); assigned {
		t.Errorf("the shipped template assigns %s; compose's default names the runtime role", serviceIDVar)
	}
}

// envValuesOf is the dotenv text's values as access.ReadEnvValues reads
// them, the one reader of .env values the CLI has.
func envValuesOf(text string) map[string]string {
	f, err := os.CreateTemp("", "cyfr-env-*")
	if err != nil {
		panic(err)
	}
	defer os.Remove(f.Name())
	if _, err := f.WriteString(text); err != nil {
		panic(err)
	}
	if err := f.Close(); err != nil {
		panic(err)
	}
	values, err := access.ReadEnvValues(f.Name())
	if err != nil {
		panic(err)
	}
	return values
}

// value reads key from the file's text as access.ReadEnvValues reads it,
// assigned whether any line assigns it.
func (f *envFile) value(key string) (value string, assigned bool) {
	value, assigned = envValuesOf(f.String())[key]
	return value, assigned
}

// withStackKeys is text with the stack keys it lacks (stackKeys) written
// through the engine's editor, as the first run writes an existing .env.
func withStackKeys(text string) (string, []envChange, error) {
	add, changes, err := stackKeys(envValuesOf(text), false)
	if err != nil {
		return "", nil, err
	}
	out, err := access.EditEnv([]byte(text), add, nil)
	return string(out), changes, err
}

// newEnvFromTemplate is the .env the first run writes from the shipped template: the
// keys minted, then the local head written.
func newEnvFromTemplate(t *testing.T) (string, []envChange) {
	t.Helper()
	text, changes, _, err := newEnv(writeTemp(t, ".env.example", readShippedTemplate(t)), noDevices())
	if err != nil {
		t.Fatal(err)
	}
	return string(text), changes
}

// writeTemp writes text to a file named name in a directory of the test's
// own and answers its path.
func writeTemp(t *testing.T, name, text string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), name)
	if err := os.WriteFile(path, []byte(text), 0600); err != nil {
		t.Fatal(err)
	}
	return path
}

// A new CYFR given a public address is answered at that address: the .env
// for a public name names the https origin the name implies. Through the first run
// itself, then the access engine's switch of the stopped stack.
func TestANewCYFRWritesThePublicURLItsAddressImplies(t *testing.T) {
	newInitProject(t)
	holdShippedCompose(t)
	useRealEngine(t, &stoppedDocker{})
	var out bytes.Buffer
	if err := initThenPublic(context.Background(), "", &out); err != nil {
		t.Fatalf("the first run's files, then cyfr access browser domain: %v\n%s", err, out.String())
	}
	got, err := os.ReadFile(".env")
	if err != nil {
		t.Fatal(err)
	}
	if url, assigned := parseEnvFile(string(got)).value("CYFR_PUBLIC_URL"); !assigned || url != "https://cyfr.example.com" {
		t.Errorf("init for cyfr.example.com writes CYFR_PUBLIC_URL %q (assigned: %v), want https://cyfr.example.com", url, assigned)
	}
}

// .env's replacement is written beside it as `..env.tmp-*` (writeFileAtomic,
// as the engine's durable write names it) and gone on every path a living
// process takes, a write that fails included; only a process that died
// inside the write leaves one, which the project's .gitignore ignores.
func TestEnvWritesLeaveNoTemporaryFile(t *testing.T) {
	dir := t.TempDir()
	if err := writeFileAtomic(filepath.Join(dir, ".env"), []byte("A=1\n"), 0600); err != nil {
		t.Fatal(err)
	}
	// A directory where .env goes: the rename fails after the temporary
	// file is written.
	if err := os.Mkdir(filepath.Join(dir, "sub"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(dir, "sub", ".env", "kept"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := writeFileAtomic(filepath.Join(dir, "sub", ".env"), []byte("A=1\n"), 0600); err == nil {
		t.Fatal("a write over a directory succeeded")
	}
	for _, d := range []string{dir, filepath.Join(dir, "sub")} {
		if left, _ := filepath.Glob(filepath.Join(d, "..env.tmp-*")); len(left) != 0 {
			t.Errorf("a write left %v", left)
		}
	}
}

func TestImagesFromCompose(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "docker-compose.yml")
	body := `services:
  cyfr:
    image: ghcr.io/cyfrworks/cyfr:latest
  caddy:
    image: caddy:2-alpine
    profiles: ["domain"]
  locus:
    image: ghcr.io/cyfrworks/cyfr-locus:latest
  locus-guard:
    image: ghcr.io/cyfrworks/cyfr-locus:latest
  source-built:
    build:
      context: .
`
	if err := os.WriteFile(path, []byte(body), 0644); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		profiles []string
		want     []string
	}{
		{nil, []string{"ghcr.io/cyfrworks/cyfr:latest", "ghcr.io/cyfrworks/cyfr-locus:latest"}},
		{[]string{"domain"}, []string{"ghcr.io/cyfrworks/cyfr:latest", "caddy:2-alpine", "ghcr.io/cyfrworks/cyfr-locus:latest"}},
		{[]string{"other"}, []string{"ghcr.io/cyfrworks/cyfr:latest", "ghcr.io/cyfrworks/cyfr-locus:latest"}},
	} {
		got := imagesFromCompose(path, tc.profiles)
		if strings.Join(got, ",") != strings.Join(tc.want, ",") {
			t.Errorf("profiles %v: images mismatch\n  got:  %v\n  want: %v", tc.profiles, got, tc.want)
		}
	}

	if imagesFromCompose(filepath.Join(dir, "missing.yml"), nil) != nil {
		t.Error("expected nil for a missing file")
	}
}

// Locus's image is pulled once for locus and locus-guard, which run it both:
// always in a release's stack, and in the repository's own file, which names
// it by a variable, only where the profile that starts them is.
func TestTheStackPullsTheLocusImageOnce(t *testing.T) {
	const image = "ghcr.io/cyfrworks/cyfr-locus:latest"
	released := filepath.Join(t.TempDir(), "docker-compose.yml")
	if err := os.WriteFile(released, repotest.Stack(t), 0o644); err != nil {
		t.Fatal(err)
	}
	checkout := repotest.Path("docker-compose.yml")
	for _, c := range []struct {
		name, file, image string
		profiles          []string
		want              int
	}{
		{"a release's", released, image, nil, 1},
		{"a release's, at a domain", released, image, []string{"domain"}, 1},
		{"the repository's", checkout, "${CYFR_LOCUS_IMAGE:-" + image + "}", nil, 0},
		{"the repository's with Locus", checkout, "${CYFR_LOCUS_IMAGE:-" + image + "}", []string{"locus"}, 1},
	} {
		images := imagesFromCompose(c.file, c.profiles)
		n := 0
		for _, img := range images {
			if strings.Contains(img, "cyfr-locus") {
				n++
				if img != c.image {
					t.Errorf("%s stack runs Locus as %s, want %s", c.name, img, c.image)
				}
			}
		}
		if n != c.want || len(images) == 0 {
			t.Errorf("%s stack pulls %v, Locus's image %d times, want %d", c.name, images, n, c.want)
		}
	}
}

// `cyfr up --force` lays the tarball's deploy files down again, the
// seccomp profiles among them as `cyfr update` refreshes them, so a forced
// start never keeps a profile older than the images it pulls; a dev
// build, whose tarball is a no-op, removes none.
func TestForceRefetchesTheSeccompProfiles(t *testing.T) {
	got := forceRefetched(true)
	for _, want := range append([]string{"docker-compose.yml", "Caddyfile"}, scaffold.SeccompProfiles...) {
		if !slices.Contains(got, want) {
			t.Errorf("cyfr up --force re-fetches %v, which lacks %s", got, want)
		}
	}
	for _, kept := range []string{".env", ".env.example"} {
		if slices.Contains(got, kept) {
			t.Errorf("cyfr up --force re-fetches %s, which it must keep", kept)
		}
	}
	if dev := forceRefetched(false); len(dev) != 0 {
		t.Errorf("a dev build's cyfr up --force removes %v, which its no-op tarball cannot replace", dev)
	}
}

// A first run stops when the scaffold of its release fails verification,
// naming the release and that nothing was extracted, and when the download
// itself fails, saying the network is the likely cause and what to run.
func TestScaffoldDownloadFailure(t *testing.T) {
	unverified := fmt.Errorf("checksums.txt for 1.2.3: %w: not signed by the release workflow", release.ErrUnverified)
	err := scaffoldDownloadFailure("1.2.3", unverified, "cyfr up")
	if !errors.Is(err, release.ErrUnverified) || !strings.Contains(err.Error(), "1.2.3") || !strings.Contains(err.Error(), "nothing was extracted") {
		t.Errorf("the refusal is %v", err)
	}

	transport := errors.New("checksums.txt: download https://example.invalid/checksums.txt: HTTP 503")
	want := "CYFR's files for release 1.2.3 could not be downloaded (checksums.txt: download https://example.invalid/checksums.txt: HTTP 503), so nothing was started. This is most often the network: check that this computer reaches github.com, then run `cyfr up` again"
	if err := scaffoldDownloadFailure("1.2.3", transport, "cyfr up"); err == nil || err.Error() != want {
		t.Errorf("a failed download ends with %v, want %q", err, want)
	}
}

func TestFileExists(t *testing.T) {
	dir := t.TempDir()
	if fileExists(dir + "/nope") {
		t.Error("fileExists returned true for a missing path")
	}
	if !fileExists(dir) {
		t.Error("fileExists returned false for an existing directory")
	}
}

type roundTripper func(*http.Request) (*http.Response, error)

func (f roundTripper) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

// The first run stops on a scaffold its release's signed checksums.txt does
// not name, rather than warn and go on to an unpinned warm pull: the real
// download path, under the vector file's test trust root, answers a
// verification failure, and the first run reads it as one.
func TestInitRefusesAlteredScaffold(t *testing.T) {
	raw := repotest.Vector(t, "release_manifest.json")
	var fixture struct {
		Signature struct {
			TrustedRoot json.RawMessage `json:"trusted_root"`
			Checksums   struct {
				Version   string          `json:"version"`
				Checksums string          `json:"checksums"`
				Bundle    json.RawMessage `json:"bundle"`
			} `json:"checksums"`
		} `json:"signature"`
	}
	if err := json.Unmarshal(raw, &fixture); err != nil {
		t.Fatal(err)
	}
	trusted, err := root.NewTrustedRootFromJSON(fixture.Signature.TrustedRoot)
	if err != nil {
		t.Fatal(err)
	}
	savedTrust, savedTransport := release.TrustMaterial, http.DefaultTransport
	t.Cleanup(func() { release.TrustMaterial, http.DefaultTransport = savedTrust, savedTransport })
	release.TrustMaterial = func(context.Context) (root.TrustedMaterial, error) { return trusted, nil }
	checksums := fixture.Signature.Checksums
	http.DefaultTransport = roundTripper(func(r *http.Request) (*http.Response, error) {
		var content string
		switch filepath.Base(r.URL.Path) {
		case "checksums.txt":
			content = checksums.Checksums
		case "checksums.txt.sigstore.json":
			content = string(checksums.Bundle)
		case "cyfr-scaffold.tar.gz":
			content = "tampered scaffold"
		default:
			return nil, fmt.Errorf("unexpected request: %s", r.URL)
		}
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(content)), Header: make(http.Header), Request: r}, nil
	})
	t.Chdir(t.TempDir())

	_, downloadErr := scaffold.Fetch(checksums.Version)
	if downloadErr == nil || !strings.Contains(downloadErr.Error(), "checksum mismatch") {
		t.Fatalf("expected the checksum mismatch, got %v", downloadErr)
	}
	if stop := scaffoldDownloadFailure(checksums.Version, downloadErr, "cyfr up"); !errors.Is(stop, release.ErrUnverified) {
		t.Fatalf("the refusal of a tarball the signed checksums.txt refused is %v", stop)
	}
}

// The first run's .gitignore ignores the snapshots `cyfr update` takes
// under backups/, each of which holds the keyring and the database, and
// the access engine's state under .cyfr/, beside the runtime state and the
// environment files.
func TestTheFirstRunIgnoresTheSnapshots(t *testing.T) {
	// The stand-in machine, at no terminal, its docker this test binary,
	// answering every call with success.
	standInMachine(t).reachable = true
	askTerminal = func() bool { return false }
	t.Chdir(t.TempDir())
	fake := os.Getenv("PATH")
	t.Setenv("FAKE_DOCKER_DIR", fake)
	dockerStandIn(t, fake)
	if err := firstRunHere(context.Background(), initOptions{}, io.Discard, io.Discard); err != nil {
		t.Fatalf("the first run: %v", err)
	}
	got, err := os.ReadFile(".gitignore")
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(string(got), "\n")
	for _, want := range []string{"/backups/", "/data/", "/.cyfr/", ".env", "..env.tmp-*"} {
		if !slices.Contains(lines, want) {
			t.Errorf(".gitignore lacks %s:\n%s", want, got)
		}
	}
}
