// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package locushomes is the files a Locus has with the homes it runs for,
// in the one folder it is given (Folder): a file for each home, which
// whoever makes the home writes; the seed the Locus draws once, for itself;
// and the file that says who it is, which it alone writes.
// contracts/vectors/locus_homes.json holds it to them. The keeper alone reads
// a home's file and the seed.
//
// It is also how what is of a home is named here: an athanor by its home's id
// before its own (In), so that no two homes have one athanor.
package locushomes

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/asn1"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"math/big"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"syscall"
	"time"

	"github.com/cyfr/locus/keeper/internal/wire/locusstream"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
)

const (
	// version is each file's version.
	version = 1
	// maxHomeBytes is the most a home's file spans, and MaxPublicBytes the
	// most the public one does.
	maxHomeBytes   = 4096
	MaxPublicBytes = 64 * 1024
	// maxLoci is how many Loci the public file may name.
	maxLoci = 64

	tlsLabel = "cyfr-locus/v1/identity/tls"
	idLabel  = "cyfr-locus/v1/identity/id"
)

var (
	// ErrUnknownHome is a home that has no file here.
	ErrUnknownHome = errors.New("unknown_home")
	// ErrUnread is a file that is not as its kind is.
	ErrUnread = errors.New("the file does not read")
)

// ReadHome is the secret a home's file gives, the root every key of the
// home's here comes from. A file that names a bound of its own is not read:
// a home is bounded by its container alone.
func ReadHome(text []byte) (macenvelope.Key, error) {
	o, ok := readCanonical(text)
	if !ok || len(o) != 4 || !isVersion(o["v"]) {
		return macenvelope.Key{}, ErrUnread
	}
	for _, bound := range []string{"memory_bytes", "processors"} {
		if value, has := o[bound]; !has || value != nil {
			return macenvelope.Key{}, ErrUnread
		}
	}
	secret, _ := o["secret"].(string)
	root, ok := readHex(secret)
	if !ok {
		return macenvelope.Key{}, ErrUnread
	}
	return root, nil
}

// readCanonical is the object text is in its canonical form, which names no
// member twice.
func readCanonical(text []byte) (map[string]any, bool) {
	o, err := wirejson.Object(text)
	if err != nil {
		return nil, false
	}
	again, err := wirejson.Canonical(o)
	return o, err == nil && bytes.Equal(again, text)
}

func isVersion(v any) bool {
	n, ok := wirejson.Uint(v, version)
	return ok && n == version
}

var lowerHex = regexp.MustCompile(`\A[0-9a-f]{64}\z`)

// readHex is the key 64 lowercase hexadecimal digits write.
func readHex(text string) (macenvelope.Key, bool) {
	if !lowerHex.MatchString(text) {
		return macenvelope.Key{}, false
	}
	return macenvelope.DecodeRoot(text)
}

// RoleKey is what the role of that name knows the home whose secret is root
// by, and the one thing made of the secret that it is given: no role's is
// another's, and none says anything of the secret. A role that is told apart
// from others of its name by an id of its own has it over that too: the
// runtime's is worker_auth.json's worker key. It is the zero Key for an id no
// service has.
func RoleKey(root macenvelope.Key, role, service string) macenvelope.Key {
	if service == "" {
		return macenvelope.Derive(root, macenvelope.Label(role))
	}
	key, err := macenvelope.DeriveFields(root, macenvelope.Label(role),
		[]macenvelope.Field{{Name: "service", Type: macenvelope.String}}, macenvelope.Message{"service": service})
	if err != nil {
		return macenvelope.Key{}
	}
	return key
}

// In is what the athanor that home knows as local is called here.
func In(home, local string) string { return home + "/" + local }

// Of is the home that athanor is of, by what it is called here, and what that
// home knows it as: "" and all of it for one that no home's id begins.
func Of(athanor string) (home, local string) {
	home, local, is := strings.Cut(athanor, "/")
	if !is || local == "" || !locusstream.HomeID(home) {
		return "", athanor
	}
	return home, local
}

// Identity is who a Locus is to its homes: its name, and the seed of the
// key its TLS certificate is of, which signs for whom a home's teller may seal
// to as well (Sign).
type Identity struct {
	Name string
	seed [ed25519.SeedSize]byte
}

// NewIdentity is the identity whose TLS key's seed is seed, as the keeper
// gives its role one.
func NewIdentity(name string, seed [ed25519.SeedSize]byte) Identity {
	return Identity{Name: name, seed: seed}
}

// identityOf is what a Locus makes of the seed it drew.
func identityOf(seed macenvelope.Key) Identity {
	id := Identity{Name: "loc_" + string(macenvelope.Derive(seed, idLabel).AppendHex(nil)[:32])}
	key := macenvelope.Derive(seed, tlsLabel).AppendHex(nil)
	_, _ = hex.Decode(id.seed[:], key)
	clear(key)
	return id
}

// Seed is the seed of its TLS key.
func (i Identity) Seed() [ed25519.SeedSize]byte { return i.seed }

// Key is its TLS key.
func (i Identity) Key() ed25519.PrivateKey { return ed25519.NewKeyFromSeed(i.seed[:]) }

// Sign is this Locus's word for a statement of package recipient, in base64url,
// under the key its homes know it by. What TLS signs with that key begins with 64
// spaces (RFC 8446, 4.4.3), and no statement begins with one: neither is ever
// taken for the other.
func (i Identity) Sign(statement string) string {
	return macenvelope.EncodeURL(ed25519.Sign(i.Key(), []byte(statement)))
}

// How long a role's certificate is good, and how much earlier than it was made:
// as far apart as the clocks of a home and its Locus may be for any request.
const (
	certifiedFor    = 24 * time.Hour
	certifiedBefore = time.Minute
)

// Certify is this Locus's certificate, made at now, that whoever has the private
// half of key is its role of that name, for a day. A home takes a connection of
// the role by it (Anchor). It begins with the byte that every certificate does,
// which begins neither a statement that Sign signs nor what TLS signs.
func (i Identity) Certify(role string, key ed25519.PublicKey, now time.Time) ([]byte, error) {
	now = now.UTC().Truncate(time.Second)
	// Nobody reads the number, which every certificate has to have.
	number := sha256.Sum256(fmt.Appendf(nil, "%s %x %d", role, key, now.Unix()))
	number[0] &= 0x7f
	return x509.CreateCertificate(nil, &x509.Certificate{
		SerialNumber: new(big.Int).SetBytes(number[:16]), Subject: pkix.Name{CommonName: role}, DNSNames: []string{role},
		NotBefore: now.Add(-certifiedBefore), NotAfter: now.Add(certifiedFor),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}, BasicConstraintsValid: true,
	}, &x509.Certificate{Subject: pkix.Name{CommonName: i.Name}}, key, i.Key())
}

// Anchor is what a certificate of the Locus name, whose key is key, is checked
// against: a name and a key are all there is of a trust anchor (RFC 5280, 6.1.1),
// and it is no certificate of the Locus's.
func Anchor(name string, key ed25519.PublicKey) (*x509.Certificate, error) {
	subject, err := asn1.Marshal(pkix.Name{CommonName: name}.ToRDNSequence())
	if err != nil {
		return nil, err
	}
	return &x509.Certificate{
		// A pool of them tells one from another by this.
		Raw:     append(slices.Clone(subject), key...),
		Version: 3, RawSubject: subject, PublicKeyAlgorithm: x509.Ed25519, PublicKey: key,
		BasicConstraintsValid: true, IsCA: true, NotBefore: time.Unix(0, 0), NotAfter: time.Date(9999, 12, 31, 23, 59, 59, 0, time.UTC),
	}, nil
}

// String is its name: no format shows the seed.
func (i Identity) String() string { return i.Name }

// Format is String under every verb.
func (i Identity) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, i.Name) }

var locusName = regexp.MustCompile(`\Aloc_[a-z0-9_-]{1,64}\z`)

// WritePublic is the file that says who loci are, by their names.
func WritePublic(loci map[string]ed25519.PublicKey) ([]byte, error) {
	named := map[string]any{}
	for name, key := range loci {
		named[name] = map[string]any{"tls_key": macenvelope.EncodeURL(key)}
	}
	return wirejson.Canonical(map[string]any{"v": version, "loci": named})
}

// ReadPublic is the Loci the file names, each with its key.
func ReadPublic(text []byte) (map[string]ed25519.PublicKey, error) {
	o, ok := readCanonical(text)
	loci, isObject := o["loci"].(map[string]any)
	if !ok || len(o) != 2 || !isVersion(o["v"]) || !isObject || len(loci) < 1 || len(loci) > maxLoci {
		return nil, ErrUnread
	}
	out := map[string]ed25519.PublicKey{}
	for name, value := range loci {
		its, _ := value.(map[string]any)
		text, isText := its["tls_key"].(string)
		key, ok := macenvelope.DecodeURL(text)
		if !locusName.MatchString(name) || len(its) != 1 || !isText || !ok || len(key) != ed25519.PublicKeySize {
			return nil, ErrUnread
		}
		out[name] = key
	}
	// The same Loci are written one way: another spelling is not the file's.
	if again, err := WritePublic(out); err != nil || !bytes.Equal(again, text) {
		return nil, ErrUnread
	}
	return out, nil
}

// Folder is the folder a Locus has with its homes.
type Folder string

func (f Folder) homes() string    { return filepath.Join(string(f), "homes") }
func (f Folder) identity() string { return filepath.Join(string(f), "identity") }

// Public is where this Locus says who it is, in a file that it alone writes. A
// home that has one Locus reads it there. One that may have another node's too
// is given a file that names each, by whoever makes the home, who alone writes
// that.
func (f Folder) Public() string { return filepath.Join(string(f), "public", "locus.json") }

// Serves is whether the folder is one homes have their files in, which is
// what starts the role that serves them.
func (f Folder) Serves() bool {
	info, err := os.Stat(f.homes())
	return err == nil && info.IsDir()
}

// Home is the secret of home, or ErrUnknownHome for one without a file.
func (f Folder) Home(home string) (macenvelope.Key, error) {
	if !locusstream.HomeID(home) {
		return macenvelope.Key{}, ErrUnknownHome
	}
	text, err := readFile(filepath.Join(f.homes(), home+".json"), maxHomeBytes)
	if errors.Is(err, fs.ErrNotExist) {
		return macenvelope.Key{}, ErrUnknownHome
	}
	if err != nil {
		return macenvelope.Key{}, err
	}
	defer clear(text)
	return ReadHome(text)
}

// Homes are the homes that have a file here, whether or not it reads.
func (f Folder) Homes() ([]string, error) {
	entries, err := os.ReadDir(f.homes())
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, err
	}
	var homes []string
	for _, entry := range entries {
		if home, is := strings.CutSuffix(entry.Name(), ".json"); is && locusstream.HomeID(home) {
			homes = append(homes, home)
		}
	}
	return homes, nil
}

// Loci are the Loci that the public file names, each with its key.
func (f Folder) Loci() (map[string]ed25519.PublicKey, error) {
	text, err := readRegular(f.Public(), MaxPublicBytes, func(fs.FileInfo) error { return nil })
	if err != nil {
		return nil, err
	}
	return ReadPublic(text)
}

// readFile is the bytes of a file that is this process's user's alone, of which
// there are max at the most.
func readFile(path string, max int64) ([]byte, error) {
	return readRegular(path, max, func(info fs.FileInfo) error {
		if !isOurs(info) {
			return fmt.Errorf("it is another user's: %w", ErrUnread)
		}
		if info.Mode().Perm()&0o077 != 0 {
			return fmt.Errorf("others than its owner may open it (%04o): %w", info.Mode().Perm(), ErrUnread)
		}
		return nil
	})
}

// isOurs is whether what info is of is this process's user's.
func isOurs(info fs.FileInfo) bool {
	of, _ := info.Sys().(*syscall.Stat_t)
	return of != nil && int(of.Uid) == os.Geteuid()
}

// readRegular is the bytes of a regular file, of which there are max at the most,
// unless refuses says why not. What path names is opened as itself, and only looked
// at until it is known for one: a link there is not followed, and nothing that is
// no regular file is waited for.
func readRegular(path string, max int64, refuses func(fs.FileInfo) error) ([]byte, error) {
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if errors.Is(err, syscall.ELOOP) || errors.Is(err, syscall.ENXIO) {
		return nil, fmt.Errorf("it is no regular file: %w", ErrUnread)
	}
	if err != nil {
		return nil, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, fmt.Errorf("it is no regular file: %w", ErrUnread)
	}
	if err := refuses(info); err != nil {
		return nil, err
	}
	text, err := io.ReadAll(io.LimitReader(file, max+1))
	if err != nil {
		return nil, err
	}
	if int64(len(text)) > max {
		return nil, ErrUnread
	}
	return text, nil
}

// Identity is who the Locus of this folder is, and Public says so once it is
// asked for. The first time its seed is drawn and kept in the folder. A seed
// that is there and does not read is not drawn again: the homes know the Locus
// by it.
func (f Folder) Identity() (Identity, error) {
	if err := makeOwn(f.identity(), 0o700); err != nil {
		return Identity{}, fmt.Errorf("the identity's folder: %w", err)
	}
	path := filepath.Join(f.identity(), "seed")
	text, err := readFile(path, 64)
	if errors.Is(err, fs.ErrNotExist) {
		drawn := make([]byte, 32)
		if _, err := rand.Read(drawn); err != nil {
			return Identity{}, err
		}
		text = hex.AppendEncode(nil, drawn)
		clear(drawn)
		err = WriteFile(path, text, 0o400)
	}
	if err != nil {
		return Identity{}, fmt.Errorf("the identity's seed: %w", err)
	}
	seed, ok := readHex(string(text))
	clear(text)
	if !ok {
		return Identity{}, fmt.Errorf("the identity's seed: %w", ErrUnread)
	}
	id := identityOf(seed)
	public, err := WritePublic(map[string]ed25519.PublicKey{id.Name: id.Key().Public().(ed25519.PublicKey)})
	if err != nil {
		return Identity{}, err
	}
	if err := makeOwn(filepath.Dir(f.Public()), 0o755); err != nil {
		return Identity{}, fmt.Errorf("the public folder: %w", err)
	}
	if err := WriteFile(f.Public(), public, 0o444); err != nil {
		return Identity{}, fmt.Errorf("the public file: %w", err)
	}
	return id, nil
}

// makeOwn has the folder at path be there, made with mode where nothing is, and
// refuses what is a link, another user's, or anybody else's to write in: what is
// written there would be somewhere else, or could be another's.
func makeOwn(path string, mode fs.FileMode) error {
	if err := os.Mkdir(path, mode); err != nil && !errors.Is(err, fs.ErrExist) {
		return err
	}
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	if !info.IsDir() || !isOurs(info) || info.Mode().Perm()&0o022 != 0 {
		return fmt.Errorf("%s is no folder of this user's alone: %w", path, ErrUnread)
	}
	return nil
}

// WriteFile writes text whole or not at all, whatever is at path until then:
// beside it, synced, renamed over it, and its folder synced.
func WriteFile(path string, text []byte, mode fs.FileMode) (err error) {
	dir := filepath.Dir(path)
	file, err := os.CreateTemp(dir, ".new-")
	if err != nil {
		return err
	}
	defer func() {
		if err != nil {
			_ = file.Close()
			_ = os.Remove(file.Name())
		}
	}()
	if _, err = file.Write(text); err != nil {
		return err
	}
	if err = file.Chmod(mode); err != nil {
		return err
	}
	if err = file.Sync(); err != nil {
		return err
	}
	if err = file.Close(); err != nil {
		return err
	}
	if err = os.Rename(file.Name(), path); err != nil {
		return err
	}
	folder, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer folder.Close()
	return folder.Sync()
}
