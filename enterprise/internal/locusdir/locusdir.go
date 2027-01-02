// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package locusdir is the one folder in which the node's Locus and the node's
// homes find each other. The Locus is every home's, and it is no part of
// cyfr-hostd: whoever runs the machine runs it, and gives it this folder.
//
//	homes/<id>.json     what the Locus knows a home by, while the home is open:
//	                    root's alone, and written by cyfr-hostd alone
//	public/locus.json   who the Locus is, which it alone writes, and each home's
//	                    cyfrd and teller reads
//	identity/           the Locus's own
//	private/kept/<id>/  what the home's programs keep, which the Locus has and
//	                    which goes with the home
//
// A home's processes are users of this very machine, and public/ is all of the
// folder that is for them. The users that programs run as make their own disks in
// kept/, which anybody could write in for that: so it is behind private/, which
// root alone enters. The Locus is given each part by itself, homes/ to read alone
// (locus.compose.yml), and never the folder that they are in.
//
// Whatever is in kept/ is the Locus's doing, and it runs what nobody trusts. So
// cyfr-hostd, which is root, opens each folder as one it knows (enter) and what is
// in it by that, and follows no link here.
//
// A home that opens is given a credential drawn for that opening, and one that
// has closed has none, so nothing of it is in the Locus then: that ends whatever
// it has of a home within GoneWithin of the credential's end, and nothing of any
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
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

const (
	// service is what the Locus's runtime calls itself to every home.
	service = "wrk_locus"
	// The Locus's three roles, each at its own port, as its image has them
	// (contracts/vectors/locus_roles.json).
	runtimePort, buildsPort, backendsPort = 4200, 4100, 4101
	// GoneWithin is how long the Locus takes at the most to end all it has of a
	// home that it knows no more.
	GoneWithin = 5 * time.Second
)

// What a Locus makes in the folder of what a home's programs keep before there is
// any of it: the records of their people's disks, and the packs they are given.
const records, packs = ".disks", ".packs"

// Locus is the node's.
type Locus struct {
	// At is the host that the homes dial it at, or empty where they have none:
	// what programs of theirs kept before is found all the same.
	At string
	// Folder is the one the two find each other in, which --locus-dir names.
	Folder string
	Log    *slog.Logger

	// ended is when each home's credential was taken away here, for as long as
	// its Locus may have something of it (over).
	mu    sync.Mutex
	ended map[string]time.Time

	// gate is held while a home is let in, and shut is that none is (Shut).
	gate sync.RWMutex
	shut bool
}

// identities is the name of the file in public/ that says who the Locus is.
const identities = "locus.json"

// Identities is the file in which the Locus says who it is.
func (l *Locus) Identities() string { return filepath.Join(l.Folder, publicPart.name, identities) }

func (l *Locus) dials(port int) string { return net.JoinHostPort(l.At, strconv.Itoa(port)) }

func credential(id string) string { return id + ".json" }

// IsHost is whether the text is a host that a home could dial: an address by its
// number, or a name, with no port.
func IsHost(text string) bool {
	at, err := netip.ParseAddr(text)
	return err == nil && !at.IsUnspecified() && at.Zone() == "" || err != nil && homes.IsName(text)
}

// part is a folder here: its name in the one it is in, and the mode it has.
type part struct {
	name string
	mode fs.FileMode
}

var (
	homesPart    = part{"homes", 0o700}
	publicPart   = part{"public", 0o755}
	identityPart = part{"identity", 0o700}
	privatePart  = part{"private", 0o700}
	// Each person's programs make their own disk in a home's folder in it, which
	// is like it, and list nobody's.
	keptPart = part{"kept", fs.ModeSticky | 0o773}
)

// Make makes the folder and those in it, and refuses one that somebody else could
// put something in. The homes' users pass through it to who their Locus is, and
// find nothing else there.
func (l *Locus) Make() error {
	if err := os.Mkdir(l.Folder, 0o700); err != nil && !errors.Is(err, fs.ErrExist) {
		return err
	}
	folder, err := l.enter()
	if err != nil {
		return err
	}
	defer folder.Close()
	// Whatever this process's own mask is.
	if err := folder.Chmod(".", 0o711); err != nil {
		return err
	}
	for _, one := range []part{homesPart, publicPart, identityPart, privatePart} {
		if err := made(folder, one); err != nil {
			return err
		}
	}
	private, err := enter(folder, privatePart.name)
	if err != nil {
		return err
	}
	defer private.Close()
	return made(private, keptPart)
}

// made has the part be in the folder.
func made(in *os.Root, one part) error {
	if err := in.Mkdir(one.name, 0o700); err != nil && !errors.Is(err, fs.ErrExist) {
		return err
	}
	folder, err := enter(in, one.name)
	if err != nil {
		return err
	}
	return errors.Join(folder.Chmod(".", one.mode), folder.Close())
}

// enter is the folder that is at the path of names in this one, or in the Locus's
// own where there is none.
func (l *Locus) enter(names ...string) (*os.Root, error) {
	about, err := os.Lstat(l.Folder)
	if err != nil {
		return nil, err
	}
	folder, err := os.OpenRoot(l.Folder)
	if err != nil {
		return nil, err
	}
	if err := same(folder, about); err != nil {
		return nil, err
	}
	for _, name := range names {
		in, err := enter(folder, name)
		if err = errors.Join(err, folder.Close()); err != nil {
			return nil, err
		}
		folder = in
	}
	return folder, nil
}

// enter is the folder of that name in this one: a folder itself and no link to
// one, and this process's own user's, who is root. What is at its name afterwards
// is nothing to whoever has it.
func enter(in *os.Root, name string) (*os.Root, error) {
	about, err := in.Lstat(name)
	if err != nil {
		return nil, err
	}
	if !about.IsDir() {
		return nil, fmt.Errorf("%s is no folder of this user's", filepath.Join(in.Name(), name))
	}
	folder, err := in.OpenRoot(name)
	if err != nil {
		return nil, err
	}
	return folder, same(folder, about)
}

// same fails, and lets go of the folder, unless it is what was looked at, and is
// this user's.
func same(folder *os.Root, about fs.FileInfo) error {
	is, err := folder.Stat(".")
	if err == nil {
		of, _ := is.Sys().(*syscall.Stat_t)
		if about.IsDir() && os.SameFile(is, about) && of != nil && int(of.Uid) == os.Geteuid() {
			return nil
		}
		err = fmt.Errorf("%s is no folder of this user's", folder.Name())
	}
	return errors.Join(err, folder.Close())
}

// names are what is in the folder.
func names(folder *os.Root) ([]string, error) {
	in, err := folder.Open(".")
	if err != nil {
		return nil, err
	}
	defer in.Close()
	return in.Readdirnames(-1)
}

// Sweep takes away the credential of every home whose id is none of these: what is
// here is this node's to write, and a home that it does not have, and that no other
// node has it know, is in the Locus with none. No home may open while it does: what
// is half written is taken away too, and what is half deleted (Erase).
func (l *Locus) Sweep(ids ...string) error {
	if err := l.sweepsKept(); err != nil {
		return err
	}
	homes, err := l.enter(homesPart.name)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	defer homes.Close()
	all, err := names(homes)
	if err != nil {
		return err
	}
	has := map[string]bool{}
	for _, id := range ids {
		has[credential(id)] = true
	}
	went := false
	for _, name := range all {
		if !has[name] {
			err, went = errors.Join(err, removed(homes, name)), true
		}
	}
	if went {
		err = errors.Join(err, synced(homes))
	}
	return err
}

// sweepsKept takes away what Erase was ended over.
func (l *Locus) sweepsKept() error {
	kept, err := l.enter(privatePart.name, keptPart.name)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	defer kept.Close()
	all, err := names(kept)
	if err != nil {
		return err
	}
	went := false
	for _, name := range all {
		if id, is := strings.CutPrefix(name, gone); is && homes.IsID(id) {
			err, went = errors.Join(err, kept.RemoveAll(name)), true
		}
	}
	if went {
		err = errors.Join(err, synced(kept))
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
	l.gate.RLock()
	defer l.gate.RUnlock()
	if l.shut {
		l.Log.Warn("a home opens without a Locus", "home", home.ID, "why", ErrShut)
		return nil
	}
	var drawn [32]byte
	_, _ = rand.Read(drawn[:]) // It never fails.
	secret := hex.EncodeToString(drawn[:])
	text, _ := json.Marshal(known{Secret: secret, Version: 1}) // Of what it is made of, none fails.
	if err := l.admit(home, text); err != nil {
		l.Log.Error("a home opens without a Locus", "home", home.ID, "why", err)
		return nil
	}
	return At(l.At, l.Identities(), secret)
}

func (l *Locus) admit(home store.Home, text []byte) error {
	homes, err := l.enter(homesPart.name)
	if err != nil {
		return err
	}
	defer homes.Close()
	return place(homes, credential(home.ID), text)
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
	homes, err := l.enter(homesPart.name)
	if errors.Is(err, fs.ErrNotExist) {
		return nil // No home was ever known here.
	}
	if err != nil {
		return err
	}
	defer homes.Close()
	if err := homes.Remove(credential(home.ID)); errors.Is(err, fs.ErrNotExist) {
		return nil
	} else if err != nil {
		return err
	}
	l.endsNow(home)
	return synced(homes)
}

// endsNow writes down that the home's credential went at this moment, and forgets
// each that went so long ago that nothing of its home is left.
func (l *Locus) endsNow(home store.Home) {
	l.mu.Lock()
	defer l.mu.Unlock()
	for id, at := range l.ended {
		if time.Since(at) > GoneWithin {
			delete(l.ended, id)
		}
	}
	if l.ended == nil {
		l.ended = map[string]time.Time{}
	}
	l.ended[home.ID] = time.Now()
}

// left is how long the Locus may have something of these homes from now on, that it
// knows no more. Where a credential went while this process was there, that is told by
// how long ago it was, which no clock that is set changes. Where it was another process
// before this one, the folder of the credentials alone says since when it has none: no
// later than something in that was changed last. The longest of these holds.
func (l *Locus) left(changed time.Time, of func(id string) bool) time.Duration {
	// A clock that was put back says nothing of how long ago that was.
	left := min(GoneWithin-time.Since(changed), GoneWithin)
	l.mu.Lock()
	defer l.mu.Unlock()
	for id, at := range l.ended {
		if of(id) {
			left = max(left, GoneWithin-time.Since(at))
		}
	}
	return left
}

// over waits until the Locus has nothing of the home that could change what its
// programs keep.
func (l *Locus) over(ctx context.Context, home store.Home) error {
	if err := l.dismiss(home); err != nil {
		return fmt.Errorf("its Locus knows it still: %w", err)
	}
	return l.ends(ctx, home)
}

// ends is over of one that is known no more.
func (l *Locus) ends(ctx context.Context, home store.Home) error {
	homes, err := l.enter(homesPart.name)
	if errors.Is(err, fs.ErrNotExist) {
		return nil // No home was ever known here.
	}
	if err != nil {
		return err
	}
	about, err := homes.Stat(".")
	if err = errors.Join(err, homes.Close()); err != nil {
		return err
	}
	select {
	case <-time.After(l.left(about.ModTime(), func(id string) bool { return id == home.ID })):
		return nil
	case <-ctx.Done():
		return fmt.Errorf("its Locus is ending what it has of it: %w", context.Cause(ctx))
	}
}

// Kept is the folder of what the programs of a home that is closed keep, once
// nothing can change it, or nothing where there is none. One that is a link, or
// anybody else's than the Locus's, is refused.
func (l *Locus) Kept(ctx context.Context, home store.Home) (string, error) {
	if err := l.over(ctx, home); err != nil {
		return "", err
	}
	kept, err := l.enter(privatePart.name, keptPart.name, home.ID)
	if errors.Is(err, fs.ErrNotExist) {
		return "", nil
	}
	if err != nil {
		return "", fmt.Errorf("what the home's programs keep: %w", err)
	}
	return l.KeptAt(home.ID), kept.Close()
}

// KeptAt is where the programs of the home keep what they do, whether or not it is there.
func (l *Locus) KeptAt(id string) string {
	return filepath.Join(l.Folder, privatePart.name, keptPart.name, id)
}

// AllKept are the homes whose programs keep something here, whosever the home is and whether
// or not they write there now.
func (l *Locus) AllKept() (ids []string, err error) {
	kept, err := l.enter(privatePart.name, keptPart.name)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("what the homes' programs keep: %w", err)
	}
	defer kept.Close()
	all, err := names(kept)
	return slices.DeleteFunc(all, func(name string) bool { return !homes.IsID(name) }), err
}

// KeptIn are the homes of which a backup of this folder, as it is under that one, has
// something that their programs kept.
func (l *Locus) KeptIn(backup string) (ids []string, err error) {
	all, err := os.ReadDir(filepath.Join(backup, l.KeptAt("")))
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	for _, one := range all {
		if homes.IsID(one.Name()) {
			ids = append(ids, one.Name())
		}
	}
	return ids, err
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
	kept, err := l.enter(privatePart.name, keptPart.name, home.ID)
	if errors.Is(err, fs.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	defer kept.Close()
	all, err := names(kept)
	if err != nil {
		return false, err
	}
	for _, name := range all {
		if name != records && name != packs {
			return true, nil
		}
		folder, err := enter(kept, name)
		if err != nil {
			return false, err
		}
		in, err := names(folder)
		if err = errors.Join(err, folder.Close()); err != nil || len(in) > 0 {
			return len(in) > 0, err
		}
	}
	return false, nil
}

// Forget takes away what the programs of a home that is removed kept, and what
// the Locus knew the home by, once it has ended all it had of it. Whatever is at
// the home's name goes, and nothing that it may lead to.
func (l *Locus) Forget(ctx context.Context, home store.Home) error {
	if err := l.over(ctx, home); err != nil {
		return err
	}
	if err := l.Erase(home.ID, func(do func() error) error { return do() }); err != nil {
		return fmt.Errorf("what the home's programs keep: %w", err)
	}
	return nil
}

// place has the file be there whole, or not at all, and be there after a power
// cut: whoever reads it reads it again while it is written. One that may not be
// there after that is not left: nobody is told of it.
func place(folder *os.Root, name string, text []byte) error {
	next := name + ".new"
	if err := removed(folder, next); err != nil {
		return err
	}
	file, err := folder.OpenFile(next, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o400)
	if err != nil {
		return err
	}
	_, err = file.Write(text)
	if err = errors.Join(err, file.Sync(), file.Close()); err == nil {
		err = folder.Rename(next, name)
	}
	if err != nil {
		return errors.Join(err, removed(folder, next))
	}
	if err := synced(folder); err != nil {
		return errors.Join(err, removed(folder, name))
	}
	return nil
}

// synced has what is in the folder be what is there after a power cut, or a
// test's that fails.
var synced = func(folder *os.Root) error {
	in, err := folder.Open(".")
	if err != nil {
		return err
	}
	return errors.Join(in.Sync(), in.Close())
}

// removed has nothing be at the name, where there may be nothing.
func removed(folder *os.Root, name string) error {
	if err := folder.Remove(name); !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	return nil
}
