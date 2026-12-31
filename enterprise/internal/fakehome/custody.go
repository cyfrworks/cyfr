// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package fakehome

import (
	"bytes"
	"crypto/ecdh"
	"crypto/hpke"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

// What the fake teller keeps in its folder, and how it goes to another one: by
// the commands of cyfr-teller, with its lines, its exits and the names of what it
// refuses (architecture/modules/teller.md §4.8).

const (
	// keyringFile holds the one secret there is, which begins with SecretBegins:
	// what it is known by where it is not to be. floorFile is the last generation
	// that asked, and pendingFile the key that a folder waits with.
	keyringFile = "keyring.json"
	floorFile   = "floor"
	pendingFile = "import.json"
	// SecretBegins is how every fake keyring's secret begins.
	SecretBegins = "teller-secret-"
	// custodyFault is what has a command misbehave: `end CODE WORDS` as a teller
	// has it, `floor`, which has an import end before the keyring is there, `half`,
	// which has it end once that is and the folder waits still, and `cut`, which has
	// it end once all is there and before it says so. follow has none.
	custodyFault = "custody-fault"
)

// Keyring is what the secret in the folder of a teller is known by, or nothing
// where there is none.
func Keyring(folder string) string {
	text, err := os.ReadFile(filepath.Join(folder, keyringFile))
	if err != nil {
		return ""
	}
	of := sha256.Sum256(text)
	return hex.EncodeToString(of[:8])
}

// Rotates has the teller of the folder keep another secret from now on, as one that
// makes a new key does.
func Rotates(folder string) error {
	path := filepath.Join(folder, keyringFile)
	about, err := os.Stat(path)
	if err != nil {
		return err
	}
	owner := about.Sys().(*syscall.Stat_t)
	next := path + ".new"
	return errors.Join(os.WriteFile(next, []byte(SecretBegins+rand.Text()), 0o400), os.Chown(next, int(owner.Uid), int(owner.Gid)), os.Rename(next, path))
}

// custodyOf is which files the folder holds, as a teller says it.
func custodyOf(folder string) map[string]any {
	keyring, _ := os.ReadFile(filepath.Join(folder, keyringFile))
	floor, _ := os.ReadFile(filepath.Join(folder, floorFile))
	of := sha256.Sum256(fmt.Appendf(nil, "%d %s%s", len(floor), floor, keyring))
	return map[string]any{"generation": floorOf(folder), "revision": hex.EncodeToString(of[:16])}
}

// refusal is what a teller does not do, by its name.
type refusal string

func (r refusal) Error() string { return string(r) + ": it is refused" }

// pendingKey is what a folder waits for.
type pendingKey struct {
	Home, Transfer string
	Private        []byte
}

type recipient struct {
	KID    string `json:"kid"`
	Public string `json:"public_key"`
}

type bundled struct {
	V          int    `json:"v"`
	Home       string `json:"home"`
	Transfer   string `json:"transfer"`
	KID        string `json:"kid"`
	Generation int64  `json:"generation"`
	Ciphertext string `json:"ciphertext"`
}

func (b bundled) info() []byte {
	return fmt.Appendf(nil, "%d %s %s %s %d", b.V, b.Home, b.Transfer, b.KID, b.Generation)
}

// waits is whether the folder waits for what is to come to it.
func waits(folder string) bool {
	_, err := os.Stat(filepath.Join(folder, pendingFile))
	return err == nil
}

// serves has the folder be one that a teller may begin in, with a keyring.
func serves(folder string) error {
	if waits(folder) {
		return refusal("import_pending")
	}
	path := filepath.Join(folder, keyringFile)
	if _, err := os.Stat(path); err == nil {
		return nil
	}
	return os.WriteFile(path, []byte(SecretBegins+rand.Text()), 0o400)
}

// floorOf is the last generation that the folder's teller served.
func floorOf(folder string) int64 {
	text, _ := os.ReadFile(filepath.Join(folder, floorFile))
	floor, _ := strconv.ParseInt(string(text), 10, 64)
	return floor
}

// raises has the floor be the generation, unless it is past that.
func raises(folder string, generation int64) error {
	if generation <= floorOf(folder) {
		return nil
	}
	path := filepath.Join(folder, floorFile)
	return errors.Join(os.WriteFile(path+".new", []byte(strconv.FormatInt(generation, 10)), 0o600), os.Rename(path+".new", path))
}

// moves is the fake teller as it is started to do one thing for a move.
func moves() (code int, err error) {
	what, options := os.Args[1], map[string]string{}
	args := os.Args[2:]
	for ; len(args) > 1; args = args[2:] {
		options[args[0]] = args[1]
	}
	folder, home, transfer := options["--dir"], options["--home"], options["--transfer"]
	if len(args) != 0 || folder == "" || home == "" || options["--home-uid"] == "" || (transfer == "") != (what == "custody" || what == "follow") {
		return tellerRefused, fmt.Errorf("it was started with %q", os.Args[1:])
	}
	if len(os.Environ()) != 0 {
		return tellerRefused, fmt.Errorf("its environment is %q", os.Environ())
	}
	if err := errors.Join(nothingAfter(2), ownFolder(folder)); err != nil {
		return tellerRefused, err
	}
	fault := ""
	if what != "follow" {
		fault = planted(filepath.Join(folder, custodyFault))
	}
	if words := strings.SplitN(fault, " ", 3); words[0] == "end" {
		code, _ := strconv.Atoi(words[1])
		return code, errors.New(strings.Join(words[2:], ""))
	}
	held, err := locks(folder)
	switch {
	case err == nil:
		defer held.Close()
	case what == "import" || what == "import-key":
		return tellerFailed, err
	}
	// Else a teller serves from the folder, and what it is asked is read here in its
	// place: it changes each file in one step.
	switch what {
	case "import-key":
		err = importKey(folder, home, transfer)
	case "export":
		err = export(folder, home, transfer)
	case "import":
		err = imports(folder, home, transfer, fault)
	case "custody":
		if err = kept(folder); err == nil {
			err = tells("CUSTODY", custodyOf(folder))
		}
	case "follow":
		err = follows(folder, held != nil)
	}
	if errors.As(err, new(refusal)) {
		return tellerRefused, err
	}
	if err != nil {
		return tellerFailed, err
	}
	return 0, nil
}

// follows says which files the folder holds, and again each time that is another,
// until no teller serves from it. once is where none does now.
func follows(folder string, once bool) error {
	by, _ := os.ReadFile(filepath.Join(folder, "pid"))
	for last := ""; ; time.Sleep(5 * time.Millisecond) {
		is := custodyOf(folder)
		if revision := is["revision"].(string); revision != last {
			if err := tells("CUSTODY", is); err != nil {
				return err
			}
			last = revision
		}
		if once {
			return nil
		}
		if pid, err := os.ReadFile(filepath.Join(folder, "pid")); err != nil || !bytes.Equal(pid, by) || errors.Is(unix.Kill(number(pid), 0), unix.ESRCH) {
			once = true
		}
	}
}

func number(text []byte) int {
	is, _ := strconv.Atoi(string(text))
	return is
}

func tells(name string, value any) error {
	text, err := json.Marshal(value)
	if err == nil {
		_, err = fmt.Printf("CYFR_%s=%s\n", name, text)
	}
	return err
}

// kept fails unless there is something to move.
func kept(folder string) error {
	switch {
	case floorOf(folder) == 0 || waits(folder) && Keyring(folder) == "":
		return refusal("never_served")
	case waits(folder):
		return refusal("import_pending")
	case Keyring(folder) == "":
		return refusal("custody_unreadable")
	}
	return nil
}

func pending(folder string) (is pendingKey, private *ecdh.PrivateKey, err error) {
	text, err := os.ReadFile(filepath.Join(folder, pendingFile))
	if err == nil {
		err = json.Unmarshal(text, &is)
	}
	if err == nil {
		private, err = ecdh.X25519().NewPrivateKey(is.Private)
	}
	return is, private, err
}

func recipientOf(public *ecdh.PublicKey) recipient {
	of := sha256.Sum256(public.Bytes())
	return recipient{hex.EncodeToString(of[:8]), base64.RawURLEncoding.EncodeToString(public.Bytes())}
}

func importKey(folder, home, transfer string) error {
	if Keyring(folder) != "" {
		return refusal("keyring_exists")
	}
	is, private, err := pending(folder)
	switch {
	case err == nil && is.Home != home:
		return refusal("other_home")
	case err == nil && is.Transfer != transfer:
		return refusal("other_transfer")
	case errors.Is(err, fs.ErrNotExist):
		there, err := os.ReadDir(folder)
		if err != nil {
			return err
		}
		if slices.ContainsFunc(there, func(one fs.DirEntry) bool { return one.Name() != "lock" }) {
			return refusal("folder_not_empty")
		}
		if private, err = ecdh.X25519().GenerateKey(rand.Reader); err != nil {
			return err
		}
		text, err := json.Marshal(pendingKey{home, transfer, private.Bytes()})
		if err != nil {
			return err
		}
		if err := os.WriteFile(filepath.Join(folder, pendingFile), text, 0o400); err != nil {
			return err
		}
	case err != nil:
		return err
	}
	return tells("IMPORT_KEY", recipientOf(private.PublicKey()))
}

func export(folder, home, transfer string) error {
	text, err := io.ReadAll(os.Stdin)
	if err != nil {
		return err
	}
	var to recipient
	if json.Unmarshal(text, &to) != nil || len(text) > 1024 {
		return refusal("recipient_refused")
	}
	bytes, _ := base64.RawURLEncoding.DecodeString(to.Public)
	public, err := ecdh.X25519().NewPublicKey(bytes)
	if err != nil || recipientOf(public) != to {
		return refusal("recipient_refused")
	}
	if err := kept(folder); err != nil {
		return err
	}
	key, err := hpke.NewDHKEMPublicKey(public)
	if err != nil {
		return err
	}
	secret, err := os.ReadFile(filepath.Join(folder, keyringFile))
	if err != nil {
		return err
	}
	b := bundled{V: 1, Home: home, Transfer: transfer, KID: to.KID, Generation: floorOf(folder)}
	sealed, err := hpke.Seal(key, hpke.HKDFSHA256(), hpke.AES256GCM(), b.info(), secret)
	if err != nil {
		return err
	}
	b.Ciphertext = base64.RawURLEncoding.EncodeToString(sealed)
	return errors.Join(tells("CUSTODY", custodyOf(folder)), tells("BUNDLE", b))
}

func imports(folder, home, transfer, fault string) error {
	text, err := io.ReadAll(os.Stdin)
	if err != nil {
		return err
	}
	is, private, err := pending(folder)
	if errors.Is(err, fs.ErrNotExist) {
		if Keyring(folder) != "" {
			return refusal("keyring_exists")
		}
		return refusal("no_import_key")
	}
	if err != nil {
		return err
	}
	switch {
	case is.Home != home:
		return refusal("other_home")
	case is.Transfer != transfer:
		return refusal("no_import_key")
	}
	var b bundled
	if json.Unmarshal(text, &b) != nil || b.Home != home || b.Transfer != transfer {
		return refusal("bundle_unopened")
	}
	key, err := hpke.NewDHKEMPrivateKey(private)
	if err != nil {
		return err
	}
	sealed, _ := base64.RawURLEncoding.DecodeString(b.Ciphertext)
	secret, err := hpke.Open(key, hpke.HKDFSHA256(), hpke.AES256GCM(), b.info(), sealed)
	if err != nil {
		return refusal("bundle_unopened")
	}
	if b.Generation < floorOf(folder) {
		return refusal("bundle_older")
	}
	// One that was cut off has a keyring there by now, which nobody writes to.
	if err := raises(folder, b.Generation); err != nil {
		return err
	}
	if fault == "floor" {
		leave(tellerFailed)
	}
	path := filepath.Join(folder, keyringFile)
	if err := errors.Join(os.WriteFile(path+".new", secret, 0o400), os.Rename(path+".new", path)); err != nil {
		return err
	}
	if fault == "half" {
		leave(tellerFailed)
	}
	if err := os.Remove(filepath.Join(folder, pendingFile)); err != nil {
		return err
	}
	if fault == "cut" {
		leave(tellerFailed)
	}
	return tells("IMPORTED", map[string]int64{"generation": b.Generation})
}
