// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"crypto/ecdh"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"unicode/utf8"
)

// The teller's files without which nothing its home keeps is read again, as
// crates/teller writes them (keyring.rs, floor.rs): the home's keys, and which
// home it serves with the last opening of it, how often authority was taken away
// in it and which key answered for the home.
const (
	keyringFile = "keyring.json"
	floorFile   = "floor"
)

// maxTellerFile is the most a teller reads of a file (folder.rs).
const maxTellerFile = 1 << 20

// checkTeller refuses a teller's folder at dir that no teller of the home
// would start on: its keyring or its floor missing, not as the teller writes
// it, or of another home. It is asked before a snapshot is one and before
// anything is replaced by it. Its refusals say nothing of what a file holds.
func checkTeller(dir, home string) error {
	for _, file := range []struct {
		name  string
		check func(text []byte, home string) error
	}{{keyringFile, checkKeyring}, {floorFile, checkFloor}} {
		at := filepath.Join(dir, file.name)
		info, err := os.Lstat(at)
		if err != nil || !info.Mode().IsRegular() || info.Size() == 0 {
			return fmt.Errorf("its %s folder holds no %s, without which nothing in its database is read again", tellerPart, file.name)
		}
		if info.Size() > maxTellerFile {
			return fmt.Errorf("its %s/%s is larger than any the teller writes", tellerPart, file.name)
		}
		text, err := os.ReadFile(at)
		if err != nil {
			return fmt.Errorf("its %s/%s does not read (%v)", tellerPart, file.name, err)
		}
		if err := file.check(text, home); err != nil {
			return fmt.Errorf("its %s/%s %w", tellerPart, file.name, err)
		}
	}
	return nil
}

var errNoKeyring = errors.New("is no keyring the teller reads, and nothing in its database is read again without it")

// checkKeyring refuses a text that is no keyring: the label of the master key
// in use, the master keys by their labels, the one intake key and the one
// before it by their names, since when, and the key the home is known by, which
// is left out until it was first asked for.
func checkKeyring(text []byte, _ string) error {
	stored, ok := members(text)
	if !ok || !only(stored, "primary", "keys", "intake", "since", "previous", "home_key") {
		return errNoKeyring
	}
	primary, ok := said(stored["primary"])
	keys, isKeys := members(stored["keys"])
	if _, held := keys[primary]; !ok || !isKeys || !held {
		return errNoKeyring
	}
	for _, key := range keys {
		if _, ok := key32(key); !ok {
			return errNoKeyring
		}
	}
	if since, there := stored["since"]; there {
		if _, err := strconv.ParseUint(string(since), 10, 64); err != nil {
			return errNoKeyring
		}
	}
	if !isIntake(stored["intake"]) {
		return errNoKeyring
	}
	if previous, there := stored["previous"]; there && string(previous) != "null" && !isIntake(previous) {
		return errNoKeyring
	}
	if home, there := stored["home_key"]; there && string(home) != "null" {
		if _, ok := key32(home); !ok {
			return errNoKeyring
		}
	}
	return nil
}

// kidBytes is how much of the digest of an intake key's public half its name
// is made of.
const kidBytes = 9

// isIntake is whether text is one intake key, under its own name.
func isIntake(text json.RawMessage) bool {
	pair, ok := members(text)
	if !ok || len(pair) != 1 {
		return false
	}
	for kid, private := range pair {
		scalar, ok := key32(private)
		if !ok {
			return false
		}
		key, err := ecdh.P256().NewPrivateKey(scalar)
		if err != nil {
			return false
		}
		digest := sha256.Sum256(key.PublicKey().Bytes())
		return kid == base64.RawURLEncoding.EncodeToString(digest[:kidBytes])
	}
	return false
}

var homeIDPattern = regexp.MustCompile(`^[a-z2-7]{16}$`)

// checkFloor refuses a text that is no floor, and the floor of another home
// than home. How often authority was taken away is left out while it never was,
// and the key that answers for the home until one was vouched for.
func checkFloor(text []byte, home string) error {
	served, ok := members(text)
	if !ok || !only(served, "home", "generation", "authority_rev", "vouched") {
		return errNoFloor
	}
	if reduced, there := served["authority_rev"]; there {
		if _, err := strconv.ParseUint(string(reduced), 10, 64); err != nil {
			return errNoFloor
		}
	}
	if vouched, there := served["vouched"]; there && string(vouched) != "null" {
		if _, ok := said(vouched); !ok {
			return errNoFloor
		}
	}
	id, ok := said(served["home"])
	generation, err := strconv.ParseUint(string(served["generation"]), 10, 64)
	if !ok || !homeIDPattern.MatchString(id) || err != nil || generation == 0 {
		return errNoFloor
	}
	if id != home {
		return fmt.Errorf("is of another CYFR, %q, and a teller refuses every home but its own", id)
	}
	return nil
}

var errNoFloor = errors.New("is no floor the teller reads, and it refuses its home without one")

// members are the members of text, one JSON object and nothing after it, each
// named once. A teller reads its texts where they lie, so one with an escape in
// it is none of its own, and neither is one that is not UTF-8, whose bad bytes
// encoding/json would put others in the place of.
func members(text []byte) (map[string]json.RawMessage, bool) {
	if !utf8.Valid(text) || bytes.ContainsRune(text, '\\') {
		return nil, false
	}
	dec := json.NewDecoder(bytes.NewReader(text))
	if open, err := dec.Token(); err != nil || open != json.Delim('{') {
		return nil, false
	}
	out := map[string]json.RawMessage{}
	for dec.More() {
		name, err := dec.Token()
		if err != nil {
			return nil, false
		}
		key, _ := name.(string)
		var value json.RawMessage
		if _, twice := out[key]; twice || dec.Decode(&value) != nil {
			return nil, false
		}
		out[key] = value
	}
	if _, err := dec.Token(); err != nil {
		return nil, false
	}
	if _, err := dec.Token(); !errors.Is(err, io.EOF) {
		return nil, false
	}
	return out, true
}

// only is whether nothing in held has another name than names.
func only(held map[string]json.RawMessage, names ...string) bool {
	left := len(held)
	for _, name := range names {
		if _, there := held[name]; there {
			left--
		}
	}
	return left == 0
}

// said is the string text is.
func said(text json.RawMessage) (string, bool) {
	var s string
	if len(text) == 0 || text[0] != '"' || json.Unmarshal(text, &s) != nil {
		return "", false
	}
	return s, true
}

// key32 are the 32 bytes text is in unpadded base64url.
func key32(text json.RawMessage) ([]byte, bool) {
	s, ok := said(text)
	if !ok {
		return nil, false
	}
	key, err := base64.RawURLEncoding.Strict().DecodeString(s)
	return key, err == nil && len(key) == 32
}
