// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package locusdir is the one folder in which the node's Locus and the node's
// homes find each other. The Locus is every home's, and it is no part of
// cyfr-hostd: whoever runs the machine runs it, and gives it this folder.
//
//	homes/<id>.json    what the Locus knows a home by, while the home is open:
//	                   root's alone, and written by cyfr-hostd alone
//	public/locus.json  who the Locus is, which it alone writes
//	identity/          the Locus's own
//	kept/<id>/         what the home's programs keep, which the Locus has and
//	                   which goes with the home
//
// A home that opens is given a credential drawn for that opening, and one that
// has closed has none, so nothing of it is in the Locus then: that ends whatever
// it has of a home within goneWithin of the credential's end, and nothing of any
// other home's. The files are as contracts/vectors/locus_homes.json has them.
package locusdir

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"syscall"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

const (
	// service is what the Locus's runtime calls itself to every home.
	service = "wrk_locus"
	// The Locus's three roles, each at its own port, as its image has them.
	runtimePort, buildsPort, backendsPort = 4200, 4100, 4101
	// goneWithin is how long the Locus takes at the most to end all it has of a
	// home that it knows no more.
	goneWithin = 5 * time.Second
)

// What a Locus makes in the folder of what a home's programs keep before there is
// any of it: the records of their people's disks, and the packs they are given.
const records, packs = ".disks", ".packs"

// Locus is the node's.
type Locus struct {
	// At is the host that the homes dial it at, or empty where they have none:
	// what programs of theirs kept before is found all the same.
	At string
	// Folder is what it is given, which --locus-dir names.
	Folder string
	Log    *slog.Logger
}

func (l *Locus) homes() string               { return filepath.Join(l.Folder, "homes") }
func (l *Locus) programs() string            { return filepath.Join(l.Folder, "kept") }
func (l *Locus) credential(id string) string { return filepath.Join(l.homes(), id+".json") }
func (l *Locus) identities() string          { return filepath.Join(l.Folder, "public", "locus.json") }
func (l *Locus) kept(home store.Home) string { return filepath.Join(l.programs(), home.ID) }
func (l *Locus) dials(port int) string       { return net.JoinHostPort(l.At, strconv.Itoa(port)) }

var isName = regexp.MustCompile(`^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)*[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$`)

// IsHost is whether the text is a host that a home could dial: an address by its
// number, or a name, with no port.
func IsHost(text string) bool {
	at, err := netip.ParseAddr(text)
	return err == nil && !at.IsUnspecified() && at.Zone() == "" || err != nil && len(text) <= 253 && isName.MatchString(text)
}

// Make makes the folder and those in it that are cyfr-hostd's to make, and refuses
// one that somebody else could put something in. The homes' users pass through it
// to who their Locus is, and find nothing else there.
func (l *Locus) Make() error {
	for _, one := range []struct {
		path string
		mode fs.FileMode
	}{
		{l.Folder, 0o711}, {l.homes(), 0o700}, {filepath.Dir(l.identities()), 0o755},
		// Each person's programs make their own disk in it, and list nobody's.
		{l.programs(), fs.ModeSticky | 0o773},
	} {
		if err := os.Mkdir(one.path, 0o700); err != nil && !errors.Is(err, fs.ErrExist) {
			return err
		}
		about, err := os.Lstat(one.path)
		if err != nil {
			return err
		}
		if is := about.Sys().(*syscall.Stat_t); !about.IsDir() || int(is.Uid) != os.Geteuid() {
			return fmt.Errorf("%s is no folder of this user's", one.path)
		}
		// Whatever this process's own mask is.
		if err := os.Chmod(one.path, one.mode); err != nil {
			return err
		}
	}
	return nil
}

// Sweep takes away the credential of every home that is none of these: what is
// here is this node's to write, and a home that it does not have opens nowhere
// with one.
func (l *Locus) Sweep(rows []store.Home) error {
	all, err := os.ReadDir(l.homes())
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	has := map[string]bool{}
	for _, row := range rows {
		has[filepath.Base(l.credential(row.ID))] = true
	}
	for _, one := range all {
		if !has[one.Name()] {
			err = errors.Join(err, removed(filepath.Join(l.homes(), one.Name())))
		}
	}
	return err
}

// known is what a Locus knows a home by, homes/<its id>.json: the secret that
// the two have. It bounds no home by itself.
type known struct {
	MemoryBytes *int64 `json:"memory_bytes"`
	Processors  *int64 `json:"processors"`
	Secret      string `json:"secret"`
	Version     int    `json:"v"`
}

// Admit gives the home a credential for the opening it begins, and is what the
// home is told of its Locus. It is nothing where the node has none, and where the
// Locus would not know the home, which opens all the same.
func (l *Locus) Admit(home store.Home) *control.Locus {
	if l.At == "" {
		return nil
	}
	var drawn [32]byte
	_, _ = rand.Read(drawn[:]) // It never fails.
	secret := hex.EncodeToString(drawn[:])
	text, _ := json.Marshal(known{Secret: secret, Version: 1}) // Of what it is made of, none fails.
	if err := place(l.credential(home.ID), text); err != nil {
		l.Log.Error("a home opens without a Locus", "home", home.ID, "why", err)
		return nil
	}
	return &control.Locus{
		Address: l.dials(runtimePort), Builds: l.dials(buildsPort), Backends: l.dials(backendsPort),
		Service: service, Identities: l.identities(), Secret: control.Secret(secret),
	}
}

// Dismiss takes the home's credential away, and with it all that the Locus has of
// the home. One that stays is said: it is taken away again before anything counts
// on that, and is another one's by the home's next opening.
func (l *Locus) Dismiss(home store.Home) {
	if err := l.dismiss(home); err != nil {
		l.Log.Error("a home that has closed is known to its Locus still", "home", home.ID, "why", err)
	}
}

func (l *Locus) dismiss(home store.Home) error {
	if err := os.Remove(l.credential(home.ID)); errors.Is(err, fs.ErrNotExist) {
		return nil
	} else if err != nil {
		return err
	}
	return synced(l.homes())
}

// over waits until the Locus has nothing of the home that could change what its
// programs keep. The folder of the credentials says since when it has none: no
// later than something in that was changed last.
func (l *Locus) over(ctx context.Context, home store.Home) error {
	if err := l.dismiss(home); err != nil {
		return fmt.Errorf("its Locus knows it still: %w", err)
	}
	about, err := os.Stat(l.homes())
	if errors.Is(err, fs.ErrNotExist) {
		return nil // No home was ever known here.
	}
	if err != nil {
		return err
	}
	// A clock that was put back says nothing of how long ago that was.
	left := min(goneWithin-time.Since(about.ModTime()), goneWithin)
	select {
	case <-time.After(left):
		return nil
	case <-ctx.Done():
		return fmt.Errorf("its Locus is ending what it has of it: %w", context.Cause(ctx))
	}
}

// Kept is the folder of what the programs of a home that is closed keep, once
// nothing can change it, or nothing where there is none.
func (l *Locus) Kept(ctx context.Context, home store.Home) (string, error) {
	if err := l.over(ctx, home); err != nil {
		return "", err
	}
	if _, err := os.Lstat(l.kept(home)); errors.Is(err, fs.ErrNotExist) {
		return "", nil
	} else if err != nil {
		return "", fmt.Errorf("what the home's programs keep: %w", err)
	}
	return l.kept(home), nil
}

// Keeps is whether the home's programs keep anything: a disk, or the record of
// one, or packs. It is asked of the disk. Of a home that is closed that is once
// nothing can change it; of any other it is now, and there may be something a
// moment later.
func (l *Locus) Keeps(ctx context.Context, home store.Home, closed bool) (bool, error) {
	if closed {
		if err := l.over(ctx, home); err != nil {
			return false, err
		}
	}
	keeps, err := l.keeps(home)
	if err != nil {
		return false, fmt.Errorf("what the home's programs keep is not to be looked at: %w", err)
	}
	return keeps, nil
}

func (l *Locus) keeps(home store.Home) (bool, error) {
	all, err := os.ReadDir(l.kept(home))
	if errors.Is(err, fs.ErrNotExist) {
		return false, nil
	}
	for _, one := range all {
		if one.Name() != records && one.Name() != packs || !one.IsDir() {
			return true, nil
		}
		in, err := os.ReadDir(filepath.Join(l.kept(home), one.Name()))
		if len(in) > 0 || err != nil {
			return true, err
		}
	}
	return false, err
}

// Forget takes away what the programs of a home that is removed kept, and what
// the Locus knew the home by, once it has ended all it had of it.
func (l *Locus) Forget(ctx context.Context, home store.Home) error {
	if err := l.over(ctx, home); err != nil {
		return err
	}
	if err := os.RemoveAll(l.kept(home)); err != nil {
		return fmt.Errorf("what the home's programs keep: %w", err)
	}
	return nil
}

// place has the file be there whole, or not at all, and be there after a power
// cut: whoever reads it reads it again while it is written.
func place(path string, text []byte) error {
	next := path + ".new"
	if err := removed(next); err != nil {
		return err
	}
	file, err := os.OpenFile(next, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o400)
	if err != nil {
		return err
	}
	_, err = file.Write(text)
	if err = errors.Join(err, file.Sync(), file.Close()); err == nil {
		err = os.Rename(next, path)
	}
	if err != nil {
		return errors.Join(err, removed(next))
	}
	return synced(filepath.Dir(path))
}

func synced(folder string) error {
	in, err := os.Open(folder)
	if err != nil {
		return err
	}
	return errors.Join(in.Sync(), in.Close())
}

// removed has nothing be at the path, where there may be nothing.
func removed(path string) error {
	if err := os.Remove(path); !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	return nil
}
