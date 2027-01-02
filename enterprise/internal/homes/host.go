// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"math"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode"

	"golang.org/x/sys/unix"

	"github.com/cyfrworks/cyfr/enterprise/internal/cgroup"
	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/restored"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

const (
	// healthPath is where a home that is open answers whoever asks.
	healthPath = "/api/health/ready"
	// askAgainAfter is how long after a home did not answer it is asked again.
	askAgainAfter = 20 * time.Millisecond
	// lastSaidWithin is how long after a home's end what it said is read. It
	// is in the pipe by then, whose end comes with the home's own, unless
	// something that left the home's group holds the pipe too.
	lastSaidWithin = time.Second
	// emptyWithin is how long what was killed has to be gone: longer only
	// where the kernel cannot end it.
	emptyWithin = 5 * time.Second
	// mostSaid is how much is kept of what a program wrote last.
	mostSaid = 512
	// adminWithin is how long a home has for one thing its operator asks of
	// it, and mostAnswer how long its answer may be.
	adminWithin = 30 * time.Second
	mostAnswer  = 64 << 10
)

// Locus is the node's, which every home has its runs, its builds and its programs
// in, each by a credential of its own.
type Locus interface {
	// Admit gives a home that opens a credential there, and is what the home is
	// told: nothing where it has no Locus, and that is no reason for it not to
	// open. Dismiss takes the credential away, whoever gave it, and with it all
	// that the Locus has of the home. Neither waits for the Locus.
	Admit(store.Home) *control.Locus
	Dismiss(store.Home)
	// Kept is the folder of what the programs of a home that is closed keep,
	// once nothing can change it, or nothing where it has none. Keeps is whether
	// there is anything in it: now, whatever the home does, or of one that is
	// closed, once nothing can change it. Forget takes it away.
	Kept(context.Context, store.Home) (string, error)
	Keeps(ctx context.Context, home store.Home, closed bool) (bool, error)
	Forget(context.Context, store.Home) error
}

// Group is the object storage of the hosting group, in which a home may be kept
// as well.
type Group interface {
	// Ready fails unless it answers, and holds a write to its condition.
	Ready(context.Context) error
	// Relay answers the home at the socket, which is the user's and the group's
	// of those numbers, with what is its own there, until that is closed.
	Relay(home, socket string, user, group int) (io.Closer, error)
	// Claim is whose the home is by it, or nil where nobody claimed it.
	Claim(ctx context.Context, home string) (*replica.Claim, string, error)
	// Settled is whether the storage has all there is of a home by its claim.
	Settled(*replica.Claim) bool
	// Forget takes all there is of a home of this node's away.
	Forget(ctx context.Context, home string) error
}

// Witness keeps how far each home has come, where a home has no way to put that
// back with its files.
type Witness interface {
	// Answer answers the home at the socket, which is the user's and the group's of
	// those numbers, until that is closed.
	Answer(home, socket string, user, group int) (io.Closer, error)
}

// Pool has homes be placed on the nodes of the hosting group that run virtual machines.
type Pool interface {
	// Answer answers the home at the socket, which is the user's and the group's of
	// those numbers, until that is closed: it is on no node by it any more then. For as
	// long, LociFile in the home's folder says who its Loci are, and to begin with, that
	// it is none but the node's own.
	Answer(home, socket, folder string, user, group int) (io.Closer, error)
}

// Elsewhere is what the homes have on other nodes than this one, whether or not they
// may be placed there now.
type Elsewhere interface {
	// Forget has all that the programs of a home of this node's keep on others be
	// deleted there. It fails, naming the node, where one does not say that it is.
	Forget(ctx context.Context, home string) error
}

// errNoWitness is of a machine whose homes have nobody to tell how far they have
// come: none opens there.
var errNoWitness = errors.New("the home has no rollback witness, and does not open without one")

// errNoGroup is of a home that is kept in object storage, where this node was
// started with none.
var errNoGroup = errors.New("the home is kept in object storage as well, and this cyfr-hostd is started with none: `cyfr-hostd serve --replica-bucket` names it")

// Host is this machine: it makes the homes' folders and starts their
// processes.
type Host struct {
	// Cyfrd and CyfrTeller are the paths of the programs that are a home and its
	// teller.
	Cyfrd, CyfrTeller string
	// Directory is the account directory's address, which every home is told.
	Directory string
	// Prism and Seed are the folders of the built screen and of the release's
	// seed, or empty.
	Prism, Seed string
	// Groups are where the homes' processes are, each program's in a group of
	// its own, which has the limits of HomeLimits or TellerLimits. Without
	// them nothing is bounded, and nothing is found that an earlier node left:
	// that is for a test. Earlier are those that nodes before this one had
	// theirs in, where something may be left of a home.
	Groups                   *cgroup.Tree
	Earlier                  []*cgroup.Tree
	HomeLimits, TellerLimits cgroup.Limits
	// Locus is the node's, or nil for homes that run nothing. Identities is the
	// file in which it says who it is, or empty: each home's teller reads it there
	// itself, since a home cannot be believed about that. With a Pool it reads the home's
	// own (LociFile), which names those of other nodes too.
	Locus      Locus
	Identities string
	// Unplaced has do done unless the Locus knows the home of that id by the word of another
	// node, which has it: that is not this one's to end. It is nil where no other node places
	// any.
	Unplaced func(id string, do func()) error
	// Witness is this node's, which no home opens without.
	Witness Witness
	// Pool is where homes may be placed, or nil where they have the node's Locus alone,
	// and Elsewhere what they keep there, or nil where that is nothing.
	Pool      Pool
	Elsewhere Elsewhere
	// Group is the object storage, or nil where no home is kept in one, and
	// Node this node's id there.
	Group Group
	Node  string
	// OneUser has every folder and process be this process's own user's, for
	// a test that does not run as root. Nothing keeps homes apart then.
	OneUser bool
	// DrainWithin is how long what an earlier node left has to end by itself.
	DrainWithin time.Duration
}

// The limits a node has where nobody says otherwise.
var (
	HomeLimits   = cgroup.Limits{Memory: 2 << 30, Processes: 512, Weight: 100}
	TellerLimits = cgroup.Limits{Memory: 256 << 20, Processes: 64, Weight: 100}
)

// The names of the groups of a home's two programs.
const (
	cyfrdGroup  = "cyfrd"
	tellerGroup = "teller"
)

// Known is whether the machine has a user or a group of that number.
func Known(id int) bool {
	_, noUser := user.LookupId(strconv.Itoa(id))
	_, noGroup := user.LookupGroupId(strconv.Itoa(id))
	return !errors.As(noUser, new(user.UnknownUserIdError)) || !errors.As(noGroup, new(user.UnknownGroupIdError))
}

func (h *Host) owners(row store.Home) owners {
	uid, gid := os.Geteuid(), os.Getegid()
	if h.OneUser {
		return owners{uid, gid, uid, uid, gid}
	}
	return owners{uid, gid, row.UIDCyfrd, row.UIDTeller, row.UIDCyfrd}
}

// Make makes the home's folders. What it has made where it fails is for Unmake
// to take away.
func (h *Host) Make(_ context.Context, row store.Home) error {
	homes := filepath.Dir(row.Folder)
	if err := os.Mkdir(homes, 0o700); err != nil && !errors.Is(err, fs.ErrExist) {
		return err
	}
	// The homes' users pass through it.
	if err := os.Chmod(homes, 0o711); err != nil {
		return err
	}
	return place(row.Folder).make(h.owners(row))
}

// Mends has each of the home's folders be there that is not, and leaves those that are as they are.
// What its teller kept is no folder's to be made anew.
func (h *Host) Mends(row store.Home) error {
	at, by := place(row.Folder), h.owners(row)
	for _, one := range at.folders(by) {
		if one.path == at.teller() {
			continue
		}
		if err := os.Mkdir(one.path, 0o700); errors.Is(err, fs.ErrExist) {
			continue
		} else if err != nil {
			return err
		}
		if err := one.give(by.machine); err != nil {
			return err
		}
	}
	return nil
}

// Recall has what the home's programs keep on other nodes be deleted there. A home that
// is another node's by its claim has nothing there that is this one's to delete, and is not
// this one's.
func (h *Host) Recall(ctx context.Context, row store.Home) (own bool, err error) {
	if row.Replicated {
		if h.Group == nil {
			return false, errNoGroup
		}
		claim, _, err := h.Group.Claim(ctx, row.ID)
		if err != nil {
			return false, err
		}
		if claim != nil && (claim.Owner != h.Node || claim.OfferedTo != "") {
			return false, nil
		}
	}
	if h.Elsewhere == nil {
		return true, nil
	}
	return true, h.Elsewhere.Forget(ctx, row.ID)
}

// Unmake takes the home's groups and folders away with what is in them, what object
// storage has of it, and where disks says so what its programs keep in the node's Locus. Else
// that stays, and what the Locus has of the home unless it is Unplaced.
// Object storage is first: what is left of a home is found by its row, nobody opens one of
// which something is gone, and one that is not known to be removed there keeps its disks.
func (h *Host) Unmake(ctx context.Context, row store.Home, disks bool) error {
	if err := h.clearGroups(ctx, row.ID, true); err != nil {
		return err
	}
	if row.Replicated {
		if h.Group == nil {
			return errNoGroup
		}
		if err := h.Group.Forget(ctx, row.ID); err != nil {
			return err
		}
	}
	if disks && h.Locus != nil {
		if err := h.Locus.Forget(ctx, row); err != nil {
			return err
		}
	} else if err := h.dismisses(row); err != nil {
		return err
	}
	return os.RemoveAll(row.Folder)
}

// Clear ends what an earlier node left of the home. Its cyfrd has nobody to
// hear it any more, and ends by itself within the time any home has to drain;
// its teller would once it is idle, and has nobody to serve by then. What the node's
// Locus has of a home that is another node's was not left by this one.
func (h *Host) Clear(ctx context.Context, row store.Home) error {
	if err := h.clearGroups(ctx, row.ID, false); err != nil {
		return err
	}
	if err := h.dismisses(row); err != nil {
		return err
	}
	return place(row.Folder).forgets()
}

// dismisses has the Locus know the home no more, where it is Unplaced.
func (h *Host) dismisses(row store.Home) error {
	switch {
	case h.Locus == nil:
	case h.Unplaced == nil:
		h.Locus.Dismiss(row)
	default:
		return h.Unplaced(row.ID, func() { h.Locus.Dismiss(row) })
	}
	return nil
}

func (h *Host) clearGroups(ctx context.Context, id string, removing bool) error {
	trees := slices.Clone(h.Earlier)
	if h.Groups != nil {
		trees = append(trees, h.Groups)
	}
	for _, one := range []struct {
		program string
		within  time.Duration
		tell    bool
	}{{cyfrdGroup, h.DrainWithin, false}, {tellerGroup, tellerStopsWithin, true}, {custodyGroup, tellerStopsWithin, true}, {followGroup, tellerStopsWithin, true}} {
		// In whichever it is, it has as long.
		failed := make([]error, len(trees))
		var all sync.WaitGroup
		for i, tree := range trees {
			all.Go(func() { failed[i] = clearGroup(ctx, tree.Group(id, one.program), one.within, one.tell) })
		}
		all.Wait()
		if err := errors.Join(failed...); err != nil {
			return fmt.Errorf("its %s group: %w", one.program, err)
		}
	}
	if removing {
		for _, tree := range trees {
			if err := tree.RemoveHome(id); err != nil {
				return fmt.Errorf("the home's group: %w", err)
			}
		}
	}
	return nil
}

func clearGroup(ctx context.Context, group *cgroup.Group, within time.Duration, tell bool) error {
	if tell {
		if err := group.Terminate(); err != nil {
			return err
		}
	}
	itself, done := context.WithTimeout(ctx, within)
	defer done()
	if err := group.Wait(itself); err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if err := errors.Join(group.Kill(), group.Wait(ctx)); err != nil {
			return err
		}
	}
	return group.Remove()
}

// Lacks is whether the home's folder has no file of the home's, which is asked
// by its name alone.
func (h *Host) Lacks(row store.Home) bool {
	_, err := os.Lstat(filepath.Join(place(row.Folder).home(), "home.db"))
	return errors.Is(err, fs.ErrNotExist)
}

// Usage is what the home's two folders have on the disk.
func (h *Host) Usage(row store.Home) (bytes int64, err error) {
	for _, folder := range []string{place(row.Folder).home(), place(row.Folder).teller()} {
		has, err := usage(folder)
		if err != nil {
			return 0, err
		}
		bytes += has
	}
	return bytes, nil
}

// usage is what the folder has. Its own user may write in it meanwhile, so whoever walks it
// goes by no link out of it.
func usage(folder string) (bytes int64, err error) {
	root, err := os.OpenRoot(folder)
	if errors.Is(err, fs.ErrNotExist) {
		return 0, nil // The home was removed.
	}
	if err != nil {
		return 0, err
	}
	defer func() { err = errors.Join(err, root.Close()) }()
	err = fs.WalkDir(root.FS(), ".", func(_ string, entry fs.DirEntry, err error) error {
		var about fs.FileInfo
		if err == nil {
			about, err = entry.Info()
		}
		if errors.Is(err, fs.ErrNotExist) {
			return nil // It went meanwhile.
		}
		if err == nil {
			bytes += about.Sys().(*syscall.Stat_t).Blocks * 512
		}
		return err
	})
	return bytes, err
}

// Folders are the ids of the homes that have a folder under the hosting root, by what is on
// the disk alone: hostd.db may not read, or be gone.
func Folders(root string) (ids []string, err error) {
	all, err := os.ReadDir(filepath.Join(root, "homes"))
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	for _, one := range all {
		if one.IsDir() && IsID(one.Name()) {
			ids = append(ids, one.Name())
		}
	}
	return ids, err
}

// onDisk are the homes that have a folder under the hosting root (Folders), and these of the
// node's own beside them: there may be something of one whose folder was lost.
func onDisk(root string, own []string) (rows []store.Home, err error) {
	ids, err := Folders(root)
	for _, id := range own {
		if !slices.Contains(ids, id) {
			ids = append(ids, id)
		}
	}
	for _, id := range ids {
		rows = append(rows, store.Home{ID: id, Folder: filepath.Join(root, "homes", id)})
	}
	return rows, err
}

// Quiets ends what an earlier node left running of each home that has a folder under the
// hosting root, and of each of its own, as Clear does, with nothing of hostd.db. The caller
// knows that no node serves them, nor comes to.
func (h *Host) Quiets(ctx context.Context, root string, own []string) error {
	all, err := onDisk(root, own)
	for _, row := range all {
		err = errors.Join(err, h.clearGroups(ctx, row.ID, false))
	}
	return err
}

// OnDisk is where there is something of homes under the hosting root, by what is on the disk
// alone. Whatever else is beside a home's two folders is there too, as the one for their sockets:
// that is held against the users that the home has once another hostd.db is in the place of this one
// (check). kept is where a home keeps something in the node's Locus, or empty where it does
// not. That is the home's own where the home was ever open here, or is one of the node's own,
// whatever became of its folder. Of one that this node only stands by for, or only runs the
// programs of, it is for the other node to say.
func OnDisk(root string, own []string, kept func(store.Home) (string, error)) (parts []Part, err error) {
	all, err := onDisk(root, own)
	if err != nil {
		return nil, err
	}
	for _, row := range all {
		part := Part{ID: row.ID, Host: "-"}
		for path, is := range map[string]*string{place(row.Folder).home(): &part.Home, place(row.Folder).teller(): &part.Teller} {
			if _, err := os.Lstat(path); err == nil {
				*is = path
			} else if !errors.Is(err, fs.ErrNotExist) {
				return nil, err
			}
		}
		all, err := os.ReadDir(row.Folder)
		if err != nil && !errors.Is(err, fs.ErrNotExist) {
			return nil, err
		}
		for _, one := range all {
			if path := filepath.Join(row.Folder, one.Name()); path != part.Home && path != part.Teller {
				part.Rest = append(part.Rest, path)
			}
		}
		if slices.Contains(own, row.ID) || !(*Host)(nil).Lacks(row) {
			if part.Kept, err = kept(row); err != nil {
				return nil, err
			}
		}
		if part.Home != "" || part.Teller != "" || part.Kept != "" || part.Rest != nil {
			parts = append(parts, part)
		}
	}
	return parts, nil
}

// Part is where what is the home's is. What one that is another node's yet keeps in the
// node's Locus is no part of it: it was placed here, and is for the other node to say.
func (h *Host) Part(ctx context.Context, row store.Home) (Part, error) {
	at := place(row.Folder)
	part := Part{ID: row.ID, Host: row.Host, Home: at.home(), Teller: at.teller()}
	if _, err := os.Lstat(at.bundle()); err == nil {
		part.Bundle = at.bundle()
	} else if !errors.Is(err, fs.ErrNotExist) {
		return Part{}, err
	}
	if h.Locus != nil && !row.Theirs {
		kept, err := h.Locus.Kept(ctx, row)
		if err != nil {
			return Part{}, err
		}
		part.Kept = kept
	}
	return part, nil
}

// describe is the document that tells the home of itself, and of its Locus where
// it is given one. opens is whether it is to serve, and not to do one thing and end,
// for which it needs no place. takeover is as Start has it.
func (h *Host) describe(row store.Home, locus *control.Locus, opens bool, takeover string) ([]byte, error) {
	at := place(row.Folder)
	told := control.Hosted(row.ID, row.Host, at.home(), at.tellerSocket(), at.witnessSocket(), h.Directory)
	told.Prism, told.Seed, told.Locus = h.Prism, h.Seed, locus
	if row.Replicated {
		told.Replica = &control.Replica{Socket: at.replicaSocket(), Node: h.Node, Standby: row.Standby, Takeover: takeover}
	}
	if opens && h.Pool != nil {
		told.Place = at.placeSocket()
	}
	return told.Encode()
}

// attends has this node be at the sockets that a home asks it at, each of them the
// home's alone, until ends is called: as its witness, as its relay where it is kept in
// object storage, and where it opens, as what places it.
func (h *Host) attends(row store.Home, opens bool) (ends func(), err error) {
	if h.Witness == nil {
		return nil, errNoWitness
	}
	if row.Replicated && h.Group == nil {
		return nil, errNoGroup
	}
	var all []func()
	ends = func() {
		for _, end := range slices.Backward(all) {
			end()
		}
	}
	by := h.owners(row)
	is := func(what, at string, answers func(home, socket string, user, group int) (io.Closer, error)) {
		if err != nil {
			return
		}
		socket, failed := answers(row.ID, at, by.cyfrd, by.group)
		if failed != nil {
			err = fmt.Errorf("its %s: %w", what, failed)
			return
		}
		all = append(all, func() { _ = errors.Join(socket.Close(), os.Remove(at)) })
	}
	at := place(row.Folder)
	is("rollback witness", at.witnessSocket(), h.Witness.Answer)
	if row.Replicated {
		is("relay to the object storage", at.replicaSocket(), h.Group.Relay)
	}
	if opens && h.Pool != nil {
		is("place on other nodes", at.placeSocket(), func(home, socket string, user, group int) (io.Closer, error) {
			return h.Pool.Answer(home, socket, string(at), user, group)
		})
	}
	if err != nil {
		ends()
		return nil, err
	}
	return ends, nil
}

// Stored is what object storage has of the home: whether anybody claimed it
// there, whether a whole copy of it is there, and whether that is all of it.
func (h *Host) Stored(ctx context.Context, row store.Home) (is Stored, err error) {
	if h.Group == nil {
		return is, errNoGroup
	}
	if err := h.Group.Ready(ctx); err != nil {
		return is, err
	}
	claim, _, err := h.Group.Claim(ctx, row.ID)
	if err != nil || claim == nil {
		return is, err
	}
	return Stored{Claimed: true, Copied: claim.Base != nil, Settled: h.Group.Settled(claim)}, nil
}

// Whose asks the object storage for the home's claim: hostd.db may be from before the home was
// kept there, or went to another node, and says neither then.
func (h *Host) Whose(ctx context.Context, row store.Home) (is restored.Is, unasked bool, err error) {
	if h.Group == nil {
		if row.Replicated {
			return is, false, errNoGroup
		}
		return restored.Of(h.Node, restored.Alone, "", 0, nil, identity.Handover{}), true, nil
	}
	claim, _, err := h.Group.Claim(ctx, row.ID)
	if err != nil {
		return is, false, err
	}
	return restored.Of(h.Node, restored.Alone, "", 0, claim, identity.Handover{}), false, nil
}

// Empties has the folder of the home's own files be as it was made.
func (h *Host) Empties(row store.Home) error {
	at, by := place(row.Folder), h.owners(row)
	if err := os.RemoveAll(at.home()); err != nil {
		return err
	}
	if err := os.Mkdir(at.home(), 0o700); err != nil {
		return err
	}
	return errors.Join(at.own(by).give(by.machine), syncFolder(string(at)))
}

// ownFiles are the home's file and what SQLite has beside it, the file itself last, and asideAs is
// what each is called while it is set aside.
var ownFiles = []string{"home.db-wal", "home.db-shm", "home.db"}

const asideAs = ".aside"

// SetsAside has the home's file be out of the way, if one is here, and is whether one was. As long as
// that is in its place the rest is asked again.
func (h *Host) SetsAside(row store.Home) (bool, error) {
	at := place(row.Folder).home()
	if h.Lacks(row) {
		return false, nil
	}
	if _, err := os.Lstat(filepath.Join(at, "home.db"+asideAs)); err == nil {
		if err := h.Drops(row); err != nil { // It was set aside before this one came.
			return false, err
		}
	}
	return true, renames(at, "", asideAs)
}

// Returns has the file be in its place again that was set aside, unless one is there.
func (h *Host) Returns(row store.Home) error {
	at := place(row.Folder).home()
	if _, err := os.Lstat(filepath.Join(at, "home.db"+asideAs)); !h.Lacks(row) || errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	return renames(at, asideAs, "")
}

// Drops deletes the file that was set aside.
func (h *Host) Drops(row store.Home) error {
	var failed error
	for _, name := range ownFiles {
		if err := os.Remove(filepath.Join(place(row.Folder).home(), name+asideAs)); err != nil && !errors.Is(err, fs.ErrNotExist) {
			failed = errors.Join(failed, err)
		}
	}
	return failed
}

// renames has each of the home's files that is there be called by its name and the one ending in the
// place of the other.
func renames(folder, from, to string) error {
	for _, name := range ownFiles {
		if err := os.Rename(filepath.Join(folder, name+from), filepath.Join(folder, name+to)); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return err
		}
	}
	return syncFolder(folder)
}

// Teller starts the home's teller, as its own user.
func (h *Host) Teller(row store.Home) (Program, error) {
	at, by := place(row.Folder), h.owners(row)
	if err := at.check(by); err != nil {
		return nil, err
	}
	last := func() { _ = os.Remove(at.tellerSocket()) }
	options := []string{"--dir", at.teller(), "--socket", at.tellerSocket(), "--home-uid", strconv.Itoa(by.cyfrd)}
	identities := h.Identities
	if h.Pool != nil {
		identities = at.loci()
	}
	if identities != "" {
		options = append(options, "--locus-identities", identities)
	}
	return h.start(row, by.teller, tellerGroup, h.TellerLimits, last, exec.Command(h.CyfrTeller, options...))
}

// Start starts the home's cyfrd: as the home's user, with an empty
// environment, and with nothing open but its description, its listener, its
// status pipe and what it writes of itself to. takeover is the version of the home's
// claim in whose place this node takes the home over that it stands by for, or empty
// for a home that is this node's.
func (h *Host) Start(row store.Home, takeover string) (_ Process, err error) {
	at, by := place(row.Folder), h.owners(row)
	if err := at.check(by); err != nil {
		return nil, err
	}
	// Its Locus knows it before it dials, and no more before anybody hears that it
	// has ended: the next one's credential is there after that.
	var locus *control.Locus
	leaves := func() {}
	if h.Locus != nil {
		if locus = h.Locus.Admit(row); locus != nil {
			leaves = sync.OnceFunc(func() { h.Locus.Dismiss(row) })
		}
	}
	defer func() {
		if err != nil {
			leaves()
		}
	}()
	text, err := h.describe(row, locus, true, takeover)
	if err != nil {
		return nil, err
	}

	// The home's end of each is closed here once it has its own.
	description, tell, err := pipe(false, by)
	if err != nil {
		return nil, err
	}
	defer description.Close()
	said, status, err := pipe(true, by)
	if err != nil {
		return nil, errors.Join(err, tell.Close())
	}
	defer said.Close()
	listener, err := listen(at.httpSocket())
	if err != nil {
		return nil, errors.Join(err, tell.Close(), status.Close())
	}
	// This process keeps no listener: a home that is gone is found to be so
	// by whoever connects, who would wait for ever for one nobody serves.
	defer listener.Close()

	cmd := exec.Command(h.Cyfrd, control.Command()...)
	cmd.ExtraFiles = make([]*os.File, 3)
	for fd, file := range map[int]*os.File{control.DescriptionFD: description, control.ListenerFD: listener, control.StatusFD: said} {
		cmd.ExtraFiles[fd-3] = file
	}
	unattended, err := h.attends(row, true)
	if err != nil {
		return nil, errors.Join(err, tell.Close(), status.Close(), os.Remove(at.httpSocket()))
	}
	last := func() {
		_ = os.Remove(at.httpSocket())
		unattended()
		leaves()
	}
	program, err := h.start(row, by.cyfrd, cyfrdGroup, h.HomeLimits, last, cmd)
	if err != nil {
		last()
		return nil, errors.Join(err, tell.Close(), status.Close())
	}
	p := &process{program: program, host: row.Host, socket: at.httpSocket(), tell: tell, status: status, lines: make(chan control.Line)}
	go p.tells(text)
	go p.hear()
	go p.reaped()
	return p, nil
}

// admin has the home's cyfrd do one thing and end, while nobody has the home
// open, and is what it answers.
func (h *Host) admin(ctx context.Context, row store.Home, what string) ([]byte, error) {
	at, by := place(row.Folder), h.owners(row)
	if err := at.check(by); err != nil {
		return nil, err
	}
	text, err := h.describe(row, nil, false, "") // It runs nothing.
	if err != nil {
		return nil, err
	}
	description, tell, err := pipe(false, by)
	if err != nil {
		return nil, err
	}
	defer description.Close()
	theirs, answer, err := pipe(true, by)
	if err != nil {
		return nil, errors.Join(err, tell.Close())
	}
	defer answer.Close()
	defer theirs.Close()
	cmd := exec.Command(h.Cyfrd, "admin", what, "--description", fmt.Sprintf("fd:%d", control.DescriptionFD))
	cmd.ExtraFiles = []*os.File{description}
	cmd.Stdout = theirs
	unattended, err := h.attends(row, false)
	if err != nil {
		return nil, errors.Join(err, tell.Close())
	}
	program, err := h.start(row, by.cyfrd, cyfrdGroup, h.HomeLimits, unattended, cmd)
	if err != nil {
		unattended()
		return nil, errors.Join(err, tell.Close())
	}
	go func() {
		_, _ = tell.Write(text)
		_ = tell.Close()
	}()
	_ = theirs.Close()
	return answered(ctx, "`cyfrd admin "+what+"`", program, tell, answer, mostAnswer)
}

// ended is of a program that did not do the one thing it was started for: how it
// ended, and what it said.
type ended struct {
	what string
	exit control.Exit
	said string
}

func (e *ended) Error() string { return fmt.Sprintf("%s ended %s%s", e.what, e.exit, quoted(e.said)) }

// answered is what the program answers, of most bytes at the most, once it has
// done the one thing it was started for and nothing of it is left. tell is what
// it is told by, and answer what it answers by, each this process's end.
func answered(ctx context.Context, what string, program Program, tell, answer *os.File, most int) ([]byte, error) {
	type heard struct {
		said []byte
		err  error
	}
	read := make(chan heard, 1)
	go func() {
		said, err := io.ReadAll(io.LimitReader(answer, int64(most)+1))
		if err == nil && len(said) > most {
			// It may say all it has to, and end, and is not listened to.
			_, err = io.Copy(io.Discard, answer)
			err = errors.Join(fmt.Errorf("%s answered with more than %d bytes", what, most), err)
		}
		read <- heard{said, err}
	}()
	ctx, done := context.WithTimeout(ctx, adminWithin)
	defer done()
	select {
	case <-program.Ended():
	case <-ctx.Done():
		program.Kill()
		<-program.Ended()
		// It may have been done by then all the same.
		if program.Exit() != (control.Exit{}) {
			return nil, errors.Join(fmt.Errorf("%s was ended: %w", what, context.Cause(ctx)), program.Left())
		}
	}
	if left := program.Left(); left != nil {
		return nil, left
	}
	_ = tell.SetWriteDeadline(time.Now())
	_ = answer.SetReadDeadline(time.Now().Add(lastSaidWithin))
	answered := <-read
	if exit := program.Exit(); exit != (control.Exit{}) {
		return nil, &ended{what, exit, program.Said()}
	}
	// Half of an answer may read as another.
	return answered.said, answered.err
}

// SetupLink is what the home itself makes. What it answered is not repeated
// where it is no link.
//
// One that is kept in object storage as well is claimed for that, which would
// hide that its files are old. So its teller is there meanwhile, which knows.
func (h *Host) SetupLink(ctx context.Context, row store.Home) (_ string, err error) {
	if row.Replicated {
		teller, err := h.Teller(row)
		if err != nil {
			return "", fmt.Errorf("its teller did not start: %w", err)
		}
		// Nothing of the home is left once this is over, as whoever opens it
		// next counts on.
		defer func() {
			select {
			case <-teller.Ended():
				if err != nil {
					err = fmt.Errorf("%w; %w", err, endedAs(teller))
				}
			default:
				endTeller(teller)
			}
		}()
	}
	said, err := h.admin(ctx, row, "setup-link")
	if err != nil {
		return "", err
	}
	link := strings.TrimSuffix(string(said), "\n")
	if at, err := url.Parse(link); err != nil || at.Scheme != "https" || at.Host != row.Host || strings.ContainsFunc(link, unicode.IsSpace) {
		return "", errors.New("the home answered with what is no link of its own")
	}
	return link, nil
}

// Declare has the home say that it was restored, and is that restore's id.
func (h *Host) Declare(ctx context.Context, row store.Home) (string, error) {
	said, err := h.admin(ctx, row, "restore-declare")
	if err != nil {
		return "", err
	}
	declared, err := ReadDeclared(string(said))
	if err != nil {
		return "", err
	}
	if len(declared) != 1 || declared[0].Home != row.ID {
		return "", errors.New("the home declared the restore of another")
	}
	return declared[0].Restore, nil
}

// pipe is a pipe between a home and this process: the end that is handed to
// the home, which is the one written to if it writes, and this process's.
// The home's user has it, who may open it anew.
func pipe(homeWrites bool, by owners) (theirs, ours *os.File, err error) {
	var fds [2]int
	if err := unix.Pipe2(fds[:], unix.O_CLOEXEC); err != nil {
		return nil, nil, fmt.Errorf("a pipe: %w", err)
	}
	if !homeWrites {
		fds[0], fds[1] = fds[1], fds[0]
	}
	// This process's end has deadlines, which one that blocks has not.
	err = errors.Join(unix.SetNonblock(fds[0], true), unix.Fchown(fds[1], by.cyfrd, by.group))
	ours, theirs = os.NewFile(uintptr(fds[0]), "a home's pipe"), os.NewFile(uintptr(fds[1]), "a home's pipe")
	if err != nil {
		return nil, nil, errors.Join(err, ours.Close(), theirs.Close())
	}
	return theirs, ours, nil
}

// listen makes the socket the home's requests come by, in the place of one
// that a killed home left, and listens at it.
func listen(path string) (*os.File, error) {
	if err := os.Remove(path); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, err
	}
	fd, err := unix.Socket(unix.AF_UNIX, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		return nil, fmt.Errorf("a socket: %w", err)
	}
	socket := os.NewFile(uintptr(fd), path)
	// Bound, it has the mode it has now: the home's teller, which may enter
	// the folder, may at no moment connect.
	err = unix.Fchmod(fd, 0o600)
	if err == nil {
		err = unix.Bind(fd, &unix.SockaddrUnix{Name: path})
	}
	if err == nil {
		err = unix.Listen(fd, control.MaxConnections)
	}
	if err != nil {
		return nil, errors.Join(fmt.Errorf("%s: %w", path, err), socket.Close())
	}
	return socket, nil
}

// Go opens the file of this machine's time zone the first time it writes a
// local time, and leaves it open for whatever is started in that moment. Here
// that is before any home can be. It opens nothing else so.
func init() { _, _ = time.Now().Zone() }

// starting has one home be started at a time.
var starting sync.Mutex

// start starts cmd with no way to a privilege it is not given, and with
// nothing open that it is not handed.
func start(cmd *exec.Cmd) error {
	starting.Lock()
	defer starting.Unlock()
	started := make(chan error, 1)
	go func() {
		// A process has what the thread has that starts it. This one is given
		// up for that, and ends with the goroutine, which never unlocks it.
		runtime.LockOSThread()
		if err := unix.Prctl(unix.PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0); err != nil {
			started <- fmt.Errorf("refusing new privileges: %w", err)
			return
		}
		// What this process was itself started with may have been left open for
		// whatever it starts. Last, so that little can be opened after it.
		if err := unix.CloseRange(3, math.MaxUint32, unix.CLOSE_RANGE_CLOEXEC); err != nil {
			started <- fmt.Errorf("closing what a home is not handed: %w", err)
			return
		}
		started <- cmd.Start()
	}()
	return <-started
}

// start starts one of the home's programs: as user and in the home's group,
// with an empty environment, nothing to read and nowhere to write but what is
// kept of it here, and in its own group of the kernel's, where nothing is
// that was there before. last is done once it has ended, before anybody hears
// of that, who may have the next one be there.
func (h *Host) start(row store.Home, user int, name string, limits cgroup.Limits, last func(), cmd *exec.Cmd) (_ *program, err error) {
	cmd.Dir = "/"
	cmd.Env = []string{}
	// A session of its own, and with it a group: it has no terminal, whose
	// interrupt is cyfr-hostd's alone, which then closes the homes, and what
	// it leaves behind is found by its group.
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if !h.OneUser {
		cmd.SysProcAttr.Credential = &syscall.Credential{Uid: uint32(user), Gid: uint32(h.owners(row).group)}
	}
	p := &program{cmd: cmd, last: last, ended: make(chan struct{}), read: make(chan struct{})}
	if h.Groups != nil {
		p.group = h.Groups.Group(row.ID, name)
		if err := empties(p.group); err != nil {
			return nil, err
		}
		defer func() {
			if err != nil {
				err = errors.Join(err, p.group.Remove())
			}
		}()
		folder, err := p.group.Make(limits)
		if err != nil {
			return nil, err
		}
		defer folder.Close()
		cmd.SysProcAttr.UseCgroupFD, cmd.SysProcAttr.CgroupFD = true, int(folder.Fd())
	}
	words, theirs, err := os.Pipe()
	if err != nil {
		return nil, err
	}
	defer theirs.Close()
	cmd.Stderr = theirs
	if err := start(cmd); err != nil {
		return nil, errors.Join(err, words.Close())
	}
	p.words = words
	go p.listen()
	go p.reap()
	return p, nil
}

// program is one process of a home's.
type program struct {
	cmd *exec.Cmd
	// group is where it is with all it started, or nil where nothing is.
	group *cgroup.Group
	last  func()
	ended chan struct{}
	exit  control.Exit
	left  error

	// words is what it writes of itself, of which said is the last, once read
	// is closed.
	words *os.File
	said  []byte
	read  chan struct{}
}

func (p *program) Ended() <-chan struct{} { return p.ended }
func (p *program) Exit() control.Exit     { return p.exit }
func (p *program) Left() error            { return p.left }

// Neither does anything to one that has ended: it is reaped by then, and
// os.Process knows.
func (p *program) Terminate() { _ = p.cmd.Process.Signal(unix.SIGTERM) }
func (p *program) Kill()      { _ = p.cmd.Process.Kill() }

// Said is the last line it wrote of itself, as far as that can be shown.
func (p *program) Said() string {
	<-p.read
	lines := strings.Split(strings.TrimSpace(strings.ToValidUTF8(string(p.said), "")), "\n")
	last := strings.Map(func(r rune) rune {
		if unicode.IsPrint(r) {
			return r
		}
		return -1
	}, lines[len(lines)-1])
	if len(last) > mostSaid {
		last = strings.ToValidUTF8(last[len(last)-mostSaid:], "")
	}
	return last
}

// listen reads what it writes until it says no more, and keeps the end.
func (p *program) listen() {
	defer close(p.read)
	defer p.words.Close()
	piece := make([]byte, 4096)
	for {
		n, err := p.words.Read(piece)
		p.said = append(p.said, piece[:n]...)
		if more := len(p.said) - 2*mostSaid; more > 0 {
			p.said = append(p.said[:0], p.said[more:]...)
		}
		if err != nil {
			return
		}
	}
}

// reap waits for the process to end, and for nothing of it to be left.
func (p *program) reap() {
	// It is seen to have ended and left as it is for now: until it is reaped
	// its number, which is its group's, is nobody else's.
	pid := p.cmd.Process.Pid
	for errors.Is(unix.Waitid(unix.P_PID, pid, nil, unix.WEXITED|unix.WNOWAIT, nil), unix.EINTR) {
	}
	_ = unix.Kill(-pid, unix.SIGKILL)
	_ = p.cmd.Wait()
	ended := p.cmd.ProcessState.Sys().(syscall.WaitStatus)
	if p.exit.Code = ended.ExitStatus(); ended.Signaled() {
		p.exit.Signal = ended.Signal()
	}
	if p.group != nil {
		// With what has left its session.
		if p.left = empties(p.group); p.left == nil {
			p.left = p.group.Remove()
		}
	}
	_ = p.words.SetReadDeadline(time.Now().Add(lastSaidWithin))
	p.last()
	close(p.ended)
}

// empties ends whatever is in the group, and fails where something is there
// still.
func empties(group *cgroup.Group) error {
	within, done := context.WithTimeout(context.Background(), emptyWithin)
	defer done()
	if err := errors.Join(group.Kill(), group.Wait(within)); err != nil {
		return fmt.Errorf("what is left in its group does not end: %w", err)
	}
	return nil
}

// process is the cyfrd of one home.
type process struct {
	*program
	host, socket string
	// tell is the description's pipe and status the home's, each this
	// process's end.
	tell, status *os.File

	lines   chan control.Line
	unheard error
}

func (p *process) Lines() <-chan control.Line { return p.lines }
func (p *process) Unheard() error             { return p.unheard }

// tells writes the description while the home reads, since a pipe may hold
// less than all of it. A home that ends before it has read it is heard to end.
func (p *process) tells(text []byte) {
	_, _ = p.tell.Write(text)
	_ = p.tell.Close()
}

// hear reads the status pipe until it ends, or until what is said is no
// line. A home whose pipe is closed here has no supervisor any more, and
// ends by itself.
func (p *process) hear() {
	defer close(p.lines)
	defer p.status.Close()
	p.unheard = control.Hear(p.status, func(line control.Line) { p.lines <- line })
	if errors.Is(p.unheard, os.ErrDeadlineExceeded) {
		p.unheard = errors.New("what it left behind holds its status pipe")
	}
}

// reaped has neither pipe be waited for any longer once the home has ended,
// whoever else holds it.
func (p *process) reaped() {
	<-p.ended
	_ = p.tell.SetWriteDeadline(time.Now())
	_ = p.status.SetReadDeadline(time.Now().Add(lastSaidWithin))
}

func (p *process) Dial(ctx context.Context) (net.Conn, error) {
	return new(net.Dialer).DialContext(ctx, "unix", p.socket)
}

// answers is whether a home that answers so is open. 200 is what one says
// that is. 404 is what cyfrd says as long as it does not serve the path, and
// goes from here once it does. Any other answer is of a home that is not
// open, or that was not asked as it is to be.
func answers(status int) bool {
	return status == http.StatusOK || status == http.StatusNotFound
}

// Answers asks the home until it answers as one that is open.
func (p *process) Answers(ctx context.Context) error {
	asks := http.Client{
		Transport: &http.Transport{
			DialContext:       func(ctx context.Context, _, _ string) (net.Conn, error) { return p.Dial(ctx) },
			DisableKeepAlives: true,
		},
		// What it answers itself is asked, and not where it sends whom.
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	for {
		request, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://"+p.host+healthPath, nil)
		if err != nil {
			return err
		}
		if answer, err := asks.Do(request); err == nil {
			_ = answer.Body.Close()
			if answers(answer.StatusCode) {
				return nil
			}
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(askAgainAfter):
		}
	}
}
