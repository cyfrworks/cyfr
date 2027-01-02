// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package identity is who a node is to the others of its hosting group: an
// Ed25519 key, by which they know what it says. The key is in a file of its
// own beside hostd.db and never in that: whoever has a copy of the database,
// as a snapshot is one, is not the node it was copied from.
package identity

import (
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"syscall"

	"golang.org/x/sys/unix"
)

const (
	// file is the key's, in the hosting root: the private key as Go has one,
	// whose last half is the public one, and nothing else.
	file = "node.key"
	// mode is the one the file has: its owner reads it, and nobody writes it.
	mode fs.FileMode = 0o400
)

// Key is a node's own.
type Key struct{ private ed25519.PrivateKey }

// Format has no verb print the key.
func (Key) Format(to fmt.State, _ rune) { _, _ = io.WriteString(to, "[secret]") }

// Public is what the others know the node by.
func (k *Key) Public() ed25519.PublicKey { return k.private.Public().(ed25519.PublicKey) }

// ID is what the node is called where it is named: in a home's claim, and by the
// others.
func (k *Key) ID() string { return IDOf(k.Public()) }

// IDOf is the id of the node that is known by the key. No two keys have one.
func IDOf(public ed25519.PublicKey) string {
	of := sha256.Sum256(append([]byte("cyfr-hostd/v1/node\n"), public...))
	return hex.EncodeToString(of[:16])
}

// WritePublic is the key as an operator is told it, and types it at another
// node: 64 digits, each from 0 to 9 or a letter from a to f. ReadPublic reads
// it, and takes no other spelling.
func WritePublic(public ed25519.PublicKey) string { return hex.EncodeToString(public) }

// ErrNoPublic is of a text that is no node's public key.
var ErrNoPublic = errors.New("a node's key is 64 digits, each from 0 to 9 or a letter from a to f, as `cyfr-hostd node identity` prints it there")

func ReadPublic(text string) (ed25519.PublicKey, error) {
	public, err := hex.DecodeString(text)
	if err != nil || len(public) != ed25519.PublicKeySize || WritePublic(public) != text {
		return nil, ErrNoPublic
	}
	return public, nil
}

// isID is a node's id, as IDOf writes one.
var isID = regexp.MustCompile(`^[0-9a-f]{32}$`)

// IsID is whether the text is written as a node's id is.
func IsID(text string) bool { return isID.MatchString(text) }

// Load is the key of the node whose hosting root is root. A node that has none
// gets one, which is on the disk by then. One that somebody else could have
// read or written, or that is damaged, is refused, and no other is made in its
// place: the others would not know the node by it.
func Load(root string) (*Key, error) {
	path := filepath.Join(root, file)
	key, err := read(path)
	if errors.Is(err, fs.ErrNotExist) {
		if err = create(path); err == nil || errors.Is(err, fs.ErrExist) {
			// The one that is there, whoever was first.
			key, err = read(path)
		}
	}
	if err != nil {
		return nil, fmt.Errorf("the node's key: %w", err)
	}
	return key, nil
}

// IDAt is the id of the node whose hosting root is root, by its key. It makes none.
func IDAt(root string) (string, error) {
	key, err := read(filepath.Join(root, file))
	if err != nil {
		return "", err
	}
	return key.ID(), nil
}

func read(path string) (_ *Key, err error) {
	// It is no link to another file, and nobody is waited for who would write
	// to a pipe in its place.
	from, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	defer from.Close()
	// What is looked at is what is read.
	about, err := from.Stat()
	if err != nil {
		return nil, err
	}
	if about.Mode() != mode {
		return nil, fmt.Errorf("%s has mode %v and not %v: somebody else may have it", path, about.Mode(), mode)
	}
	if of := about.Sys().(*syscall.Stat_t).Uid; int(of) != os.Geteuid() {
		return nil, fmt.Errorf("%s is of user %d, and not of %d", path, of, os.Geteuid())
	}
	text, err := io.ReadAll(io.LimitReader(from, ed25519.PrivateKeySize+1))
	defer func() {
		if err != nil {
			clear(text)
		}
	}()
	if err != nil {
		return nil, err
	}
	damaged := fmt.Errorf("%s is damaged: it holds no key", path)
	if len(text) != ed25519.PrivateKeySize {
		return nil, damaged
	}
	whole := ed25519.NewKeyFromSeed(text[:ed25519.SeedSize])
	defer clear(whole)
	if !whole.Equal(ed25519.PrivateKey(text)) {
		return nil, damaged
	}
	return &Key{text}, nil
}

// create makes a key, whole or not at all, and never in the place of another.
func create(path string) error {
	_, private, err := ed25519.GenerateKey(nil)
	if err != nil {
		return err
	}
	defer clear(private)
	folder := filepath.Dir(path)
	made, err := os.CreateTemp(folder, file+".*") // Its owner's alone, as it is made.
	if err != nil {
		return err
	}
	_, err = made.Write(private)
	err = errors.Join(err, made.Chmod(mode), made.Sync(), made.Close())
	if err == nil {
		err = unix.Renameat2(unix.AT_FDCWD, made.Name(), unix.AT_FDCWD, path, unix.RENAME_NOREPLACE)
	}
	if err != nil {
		return errors.Join(fmt.Errorf("%s is not made: %w", path, err), os.Remove(made.Name()))
	}
	within, err := os.Open(folder)
	if err != nil {
		return err
	}
	return errors.Join(within.Sync(), within.Close())
}
