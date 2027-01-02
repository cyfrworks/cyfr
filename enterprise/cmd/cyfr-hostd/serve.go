// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"maps"
	"net"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/cgroup"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/locusdir"
	"github.com/cyfrworks/cyfr/enterprise/internal/operator"
	"github.com/cyfrworks/cyfr/enterprise/internal/place"
	"github.com/cyfrworks/cyfr/enterprise/internal/places"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/route"
	"github.com/cyfrworks/cyfr/enterprise/internal/standby"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
	"github.com/cyfrworks/cyfr/enterprise/internal/transfer"
	"github.com/cyfrworks/cyfr/enterprise/internal/witness"
)

// prepare makes the hosting root, and refuses one that somebody else could
// put something in. The homes' users pass through it.
func prepare(root string) error {
	if err := os.Mkdir(root, 0o700); err != nil && !errors.Is(err, fs.ErrExist) {
		return err
	}
	about, err := os.Lstat(root)
	if err != nil {
		return err
	}
	if is := about.Sys().(*syscall.Stat_t); !about.IsDir() || int(is.Uid) != os.Geteuid() {
		return fmt.Errorf("%s is no folder of this user's", root)
	}
	return os.Chmod(root, 0o711)
}

func databaseOf(root string) string { return filepath.Join(root, "hostd.db") }
func socketOf(root string) string   { return filepath.Join(root, "hostd.sock") }

// hosting is the homes under a root, whoever they are opened for.
type hosting struct {
	*homes.Node
	rows *store.Store
	// witness is what the homes tell how far they have come.
	witness *witness.Witness
	// made are the certificates that a CA makes, or made while this node's
	// homes had them by it.
	made *route.ACME
	// awake is how many homes had a process as the node was first told to
	// stop, whoever told it.
	stops sync.Once
	awake int
	// directory is whether the account directory answers, and seen what came
	// for no home: both are of a node that serves, and nil of a command's.
	directory *directory
	seen      *route.Seen
	// told is the account directory that every home is told of.
	told string
	// root is the hosting root, and group the object storage of a node that is
	// started with one. transfers are the homes that go from one node to another
	// by that, and standbys those that one stands by for: both are nil of a
	// command's, and of a node that started while a restore was under way.
	root  string
	group *replica.Group
	// book is where its homes keep something on other nodes, beside their claims in that.
	book *places.Book
	// waits is a node that would have to do with others, and does not: something was held for
	// a restore as it started.
	waits     bool
	ending    sync.Mutex
	transfers *transfer.Transfers
	standbys  *standby.Standbys
	// asks is transfers once they go on, by which other nodes are asked whether they have a home.
	asks atomic.Pointer[transfer.Transfers]
	// locus is the folder in which the node's Locus and the homes find each other, and
	// pool where homes are placed: on other nodes, or other nodes' on this one. That is
	// nil of a command's, and of a node that is started with neither.
	locus *locusdir.Locus
	pool  *place.Pool
	says  *slog.Logger
}

// opens is the homes under the root, once nothing is left running of them.
// alone is an operator's command, and not a node that serves.
func opens(ctx context.Context, o *options, alone bool, says *slog.Logger) (_ *hosting, err error) {
	h := &hosting{told: o.host.Directory, root: o.root}
	if h.rows, err = store.New(databaseOf(o.root)); err != nil {
		return nil, err
	}
	defer func() {
		if err != nil {
			err = errors.Join(err, h.rows.Close())
		}
	}()
	if found := h.rows.Found(); found != nil {
		says.Warn(found.String(), "homes", found.Homes, "nodes", found.Nodes)
	}
	h.witness = &witness.Witness{Rows: h.rows, Log: says}
	o.host.Witness = h.witness
	locus := &locusdir.Locus{At: o.locus, Folder: o.locusDir, Log: says}
	if locus.Folder == "" {
		locus.Folder = filepath.Join(o.root, "locus")
	}
	if locus.At != "" {
		if err := locus.Make(); err != nil {
			return nil, fmt.Errorf("--locus-dir: %w", err)
		}
		o.host.Identities = locus.Identities()
	}
	h.locus, h.says = locus, says
	h.rows.Unknown = locus.Take
	o.host.Elsewhere, o.host.Unplaced = h, h.unplaced
	// Before there is a home that wakes, which is given a credential then.
	if err := h.sweeps(o.kvm != ""); err != nil {
		return nil, err
	}
	if err := place.Hold(h.rows, locus); err != nil {
		return nil, err
	}
	if h.group, err = o.stores(ctx, alone, says); err != nil {
		return nil, err
	}
	if h.group != nil {
		own, err := identity.Load(o.root)
		if err != nil {
			return nil, err
		}
		h.book = &places.Book{Key: own, Group: h.group, Rows: h.rows, Log: says}
	}
	if err := h.joins(o, alone, says); err != nil {
		return nil, err
	}
	// Where homes have no Locus too: they may have had one before.
	o.host.Locus = locus
	h.made = &route.ACME{Folder: filepath.Join(o.root, "certs"), Directory: o.acme, Email: o.email, Names: h, Log: says}
	if err := o.finds(alone); err != nil {
		return nil, err
	}
	h.Node, err = homes.New(ctx, homes.Config{
		Root: o.root, Rows: h.rows, Machine: &o.host, Users: o.users, Known: homes.Known, MostOpen: o.open,
		WakeWithin: homes.WakeWithin, DrainWithin: homes.DrainWithin, Quiet: o.quiet,
		Alone: alone, Log: says, Has: h.has,
	})
	if err != nil {
		return nil, err
	}
	// Nothing is left where nodes before this one had it, and nobody is to
	// look there again.
	for _, tree := range o.host.Earlier {
		if err := tree.Discard(); err != nil {
			says.Error("a group that homes were in is there still", "group", tree.Base, "why", err)
		}
	}
	return h, nil
}

// sweeps has the node's Locus know no home that is neither this node's nor, where it
// runs their virtual machines, by the word of another node that is trusted.
func (h *hosting) sweeps(runs bool) error {
	var ids []string
	all, err := h.rows.Homes()
	for _, home := range all {
		if !home.Theirs {
			ids = append(ids, home.ID)
		}
	}
	if err == nil && runs {
		var own operator.Identity
		var others []store.Credential
		if own, err = h.Identity(); err == nil {
			others, err = h.rows.Credentials()
		}
		for _, one := range others {
			if one.Node == own.ID && one.Live {
				ids = append(ids, one.Home)
			}
		}
	}
	if err == nil {
		err = h.locus.Sweep(ids...)
	}
	if err != nil {
		return fmt.Errorf("what the node's Locus knows homes by that are not here: %w", err)
	}
	return nil
}

// kvm is what runs virtual machines on a machine that can, and proc where the kernel
// says what runs: each the machine's, or a test's.
var kvm, proc = "/dev/kvm", "/proc"

// joins has the node be one of those that place homes on each other, if it is started
// as such. None is while a restore is under way on this machine: what is written down
// of what other nodes heard may be put back.
func (h *hosting) joins(o *options, alone bool, says *slog.Logger) error {
	if alone || !o.places && o.kvm == "" {
		return nil
	}
	if is, err := h.rows.Restoring(); err != nil || is {
		h.waits = is
		return err
	}
	own, err := identity.Load(o.root)
	if err != nil {
		return err
	}
	config := place.Config{Key: own, Rows: h.rows, Locus: h.locus, Log: says, Places: o.places, Host: o.kvmHost, Book: h.pages()}
	if o.kvm != "" {
		machine := &place.Machine{Locus: h.locus, Memory: o.kvmMemory, Asleep: o.asleep, Device: kvm, Proc: proc}
		if err := machine.Sees(); err != nil {
			return fmt.Errorf("--kvm-listen: %w", err)
		}
		is, err := machine.Measure()
		if errors.Is(err, place.ErrNoLocus) {
			// Its Locus is started once what it is given is there, which this has made.
			says.Warn("no home is placed on this machine before its Locus runs", "why", err)
		} else if err != nil {
			return fmt.Errorf("--kvm-listen: what this machine has is not to be measured: %w", err)
		}
		if !is.KVM {
			says.Error("this machine has no KVM, and no home is placed on it", "device", kvm)
		}
		config.Gauge = machine
	}
	if h.pool, err = place.New(config); err != nil {
		return err
	}
	if o.places {
		o.host.Pool = h.pool
	}
	return nil
}

// unplaced has do done unless the node's Locus knows the home by the word of the node that has
// it.
func (h *hosting) unplaced(home string, do func()) error {
	own, err := h.Identity()
	if err != nil {
		return err
	}
	return h.rows.Unplaced(home, own.ID, do)
}

// pages is where the homes keep something, as it stands beside their claims, or nothing on a
// node that is started with no object storage.
func (h *hosting) pages() place.Book {
	if h.book == nil {
		return nil
	}
	return h.book
}

// Forget has what a home that is removed keeps on other nodes be deleted there, also by a
// cyfr-hostd that places no home any more, or a command while none serves: it may have
// been placed before.
func (h *hosting) Forget(ctx context.Context, home string) error {
	pool := h.pool
	if pool == nil {
		own, err := identity.Load(h.root)
		if err != nil {
			return err
		}
		if pool, err = place.New(place.Config{Key: own, Rows: h.rows, Locus: h.locus, Log: h.says, Book: h.pages()}); err != nil {
			return err
		}
	}
	return pool.Forget(ctx, home)
}

// stores has the homes be kept in the object storage that is named, if one is.
// One that does not hold a write to what is to be so for it is refused, before
// any home is served that is in it. One that does not answer now may later, and
// the homes that are in none are served meanwhile.
func (o *options) stores(ctx context.Context, alone bool, says *slog.Logger) (*replica.Group, error) {
	if o.bucket.Bucket == "" {
		return nil, nil
	}
	key, err := replica.ReadKey(o.credentials)
	if err != nil {
		return nil, fmt.Errorf("--replica-credentials: %w", err)
	}
	own, err := identity.Load(o.root)
	if err != nil {
		return nil, err
	}
	bucket := o.bucket
	bucket.Key, bucket.Client, bucket.Now = key, replica.NewClient(), time.Now
	group := &replica.Group{Storage: &bucket, Node: own.ID(), Prefix: o.prefix, Log: says}
	o.host.Group, o.host.Node = group, own.ID()
	if alone {
		return group, nil // It is asked where a home is in it, and by no other command.
	}
	if err := group.Ready(ctx); errors.Is(err, replica.ErrUnheld) {
		return nil, err
	} else if err != nil {
		says.Error("the object storage is not to be used yet, and no home opens that is kept there", "bucket", bucket.Bucket, "why", err.Error())
	}
	return group, nil
}

// finds has the homes' processes be in groups: of a node that serves in its
// own, and those that nodes before it had theirs in be looked at. All are
// written down before any home is there, and one that is gone is not again.
func (o *options) finds(alone bool) error {
	had := o.groups
	if !alone {
		before, err := last(o.root)
		if err != nil {
			return err
		}
		had, o.groups = before.Groups, nil
	}
	if !alone && !o.host.OneUser {
		own, err := cgroup.Open("")
		if err != nil {
			return fmt.Errorf("the homes' processes are to have groups of their own: %w", err)
		}
		o.host.Groups, o.groups = own, []string{own.Base}
	}
	for _, base := range had {
		if slices.Contains(o.groups, base) && !alone {
			continue
		}
		tree := cgroup.Find(base)
		if tree == nil {
			continue
		}
		if !alone {
			o.groups = append(o.groups, base)
		}
		// An operator's own group has nothing of a home's, nor is to have.
		if o.host.Groups == nil {
			o.host.Groups = tree
		} else {
			o.host.Earlier = append(o.host.Earlier, tree)
		}
	}
	if alone {
		return nil
	}
	return o.keep()
}

// Replicate has it stand beside the home's claim too where the home keeps something, which it
// may have been placed at before it had one.
func (h *hosting) Replicate(ctx context.Context, id string) error {
	if err := h.Node.Replicate(ctx, id); err != nil || h.book == nil {
		return err
	}
	if err := h.book.Adds(ctx, id); err != nil {
		return fmt.Errorf("the home is kept in object storage, and where it keeps something on other nodes is not written down there yet: %w", err)
	}
	return nil
}

// Remove takes the certificate of a home that is gone away with it. Of a home that went to
// another node what is here is all that goes, and at is that node.
func (h *hosting) Remove(ctx context.Context, id string, last bool) (at string, err error) {
	if h.going() == nil {
		if at, err = h.transfers.Removes(ctx, id); at != "" || err != nil {
			return at, err
		}
	}
	removes := h.Node.Remove
	if last {
		removes = h.Node.RemoveLast
	}
	if err := removes(ctx, id); err != nil {
		return "", err
	}
	return "", h.made.Forget()
}

// moves has the homes go on that go from one node to another, and those come
// that are sent here, and has each node stand by that does. None does while a restore
// is under way on this machine: what is written down of them may be put back.
func (h *hosting) moves(says *slog.Logger) error {
	held, err := h.rows.Restoring()
	if err != nil {
		return err
	}
	if h.waits = h.waits || h.group != nil && held; h.group == nil || held {
		rows, err := h.rows.Transfers()
		if waits := slices.ContainsFunc(rows, func(row store.Transfer) bool { return !row.State.Finished() }); waits {
			says.Error("homes are on their way between this node and another, and none goes on before cyfr-hostd is started with --replica-bucket and no restore is under way")
		}
		stands, failed := h.rows.Standbys()
		if waits := slices.ContainsFunc(stands, func(row store.Stand) bool { return !row.State.Finished() }); waits {
			says.Error("this node stands by for homes, or another does for its own, and neither is kept up before cyfr-hostd is started with --replica-bucket and no restore is under way")
		}
		return errors.Join(err, failed)
	}
	own, err := identity.Load(h.root)
	if err == nil {
		h.transfers, err = transfer.Start(h.transferring(own))
	}
	if err == nil {
		h.asks.Store(h.transfers)
	}
	if err == nil {
		h.standbys, err = standby.Start(h.standing(own))
	}
	return err
}

func (h *hosting) transferring(own *identity.Key) transfer.Config {
	return transfer.Config{Key: own, Homes: h, Rows: h.rows, Book: h.book, Witness: h.witness, Group: h.group, Log: h.says}
}

func (h *hosting) standing(own *identity.Key) standby.Config {
	return standby.Config{Key: own, Homes: h, Rows: h.rows, Book: h.book, Witness: h.witness, Group: h.group, Log: h.says}
}

// restoring has do be done with a home that another node has to do with, on a node that would and
// does not yet, since something is held for a restore. It is for what a home may have to be
// rid of before that can end, one at a time.
func (h *hosting) restoring(do func(own *identity.Key) error) error {
	h.ending.Lock()
	defer h.ending.Unlock()
	own, err := identity.Load(h.root)
	if err != nil {
		return err
	}
	return do(own)
}

// has is whether another node has just said that it has a home of which what is here is to go. Nobody
// is heard while this node has to do with no other.
func (h *hosting) has(ctx context.Context, home store.Home, had homes.Had) error {
	if asks := h.asks.Load(); asks != nil {
		return asks.Has(ctx, home, had)
	}
	return &homes.Unanswered{Node: had.Node, Why: "no other node is heard here before `cyfr-hostd node unbar` has ended the restore and cyfr-hostd is started again", Final: h.waits || h.group == nil}
}

// Withdraw and Depart take the certificate of a home that is gone away with it, as
// Remove does.
func (h *hosting) Withdraw(ctx context.Context, id string, had homes.Had) error {
	if err := h.Node.Withdraw(ctx, id, had); err != nil {
		return err
	}
	return h.made.Forget()
}

func (h *hosting) Depart(ctx context.Context, id string, disks bool, had homes.Had) error {
	if err := h.Node.Depart(ctx, id, disks, had); err != nil {
		return err
	}
	return h.made.Forget()
}

// Identity is what the other nodes of the group know this one by.
func (h *hosting) Identity() (operator.Identity, error) {
	own, err := identity.Load(h.root)
	if err != nil {
		return operator.Identity{}, err
	}
	return operator.Identity{ID: own.ID(), Key: identity.WritePublic(own.Public())}, nil
}

// Trusts has the other nodes be trusted again that are held for a restore.
func (h *hosting) Trusts() ([]string, error) { return h.rows.Trusts() }

// Unbar has the node be asked, too, that has a home by its claim which is here and is not declared
// for that. While a restore is under way nobody is: each is asked for once that is over.
func (h *hosting) Unbar(ctx context.Context, ids ...string) (is homes.Unbarred, err error) {
	if is, err = h.Node.Unbar(ctx, ids...); h.transfers == nil {
		return is, err
	}
	for _, one := range is.Elsewhere {
		if failed := h.transfers.Ask(one.Home); failed != nil {
			err = errors.Join(err, fmt.Errorf("%s: the node that has the home by its claim is not asked for it: %w", one.Home, failed))
		}
	}
	return is, err
}

func (h *hosting) Nodes() ([]place.Listed, error) {
	if h.pool != nil {
		return h.pool.List()
	}
	return place.List(h.rows)
}

// Untrust has no home of the node's be known to the Locus here either. kept are the homes of
// which something stays here that is nobody's before the operator says whose: it was there by
// that node's word, by which nothing is signed over any more. They are said as often as it is
// asked for, though the node is trusted no more by then.
func (h *hosting) Untrust(ctx context.Context, id string) (kept []string, err error) {
	own, err := h.Identity()
	if err != nil {
		return nil, err
	}
	if h.pool != nil {
		err = h.pool.Untrust(ctx, id)
	} else {
		err = place.Untrust(ctx, h.rows, h.pages(), h.locus, own.ID, id)
	}
	gone := errors.Is(err, store.ErrUntrusted)
	if err != nil && !gone {
		return nil, err
	}
	kept, failed := place.Kept(h.rows, h.locus, own.ID, id)
	switch {
	case failed != nil:
		return nil, fmt.Errorf("the node %s is trusted no more, and what homes of its keep here is not to be looked at. The same command, typed again, looks once more: %w", id, failed)
	case gone && len(kept) == 0:
		return nil, err
	}
	return kept, nil
}

func (h *hosting) Rebind(ctx context.Context, home, node string) error {
	if h.pool != nil {
		return h.pool.Rebind(ctx, home, node)
	}
	own, err := h.Identity()
	if err != nil {
		return err
	}
	return place.Rebind(ctx, h.rows, h.locus, own.ID, home, node)
}

// errNoPool is of a node that has nothing to do with those that run virtual machines.
var errNoPool = errors.New("no cyfr-hostd that places homes, or runs virtual machines for other nodes, serves here: `cyfr-hostd serve --place` does the one, and --kvm-listen the other")

func (h *hosting) Drain(ctx context.Context, is bool) error {
	switch {
	case h.pool != nil:
		return h.pool.Drain(ctx, is)
	case !is:
		return place.Undrain(h.rows, h.locus)
	}
	return errNoPool
}

func (h *hosting) Drained(ctx context.Context, id string) error {
	if h.pool == nil {
		return errNoPool
	}
	return h.pool.Drained(ctx, id)
}

func (h *hosting) Trust(id, key, at string) error {
	own, err := h.Identity()
	if err != nil {
		return err
	}
	if id == own.ID {
		return errors.New("that is this node itself: `node identity` is typed at the one that is to be trusted")
	}
	public, err := identity.ReadPublic(key)
	if err != nil {
		return err
	}
	if err := h.rows.Trust(id, public); err != nil || at == "" {
		return err
	}
	return h.rows.Dial(id, at)
}

// going is why this node has no home go from one node to another, and stands by for
// none, or nil where it does.
func (h *hosting) going() error {
	switch {
	case h.transfers != nil && h.standbys != nil:
		return nil
	case h.Alone:
		return errors.New("no cyfr-hostd serves the homes, and one that does has a home go from a node to another, or be stood by for: start cyfr-hostd first, and ask again")
	case h.group == nil:
		return errors.New("this cyfr-hostd is started with no object storage, by which two nodes have to do with one home: `cyfr-hostd serve --replica-bucket` names it")
	}
	return errWaits
}

// errWaits is of a node that has to do with no other yet.
var errWaits = errors.New("a restore was under way as this cyfr-hostd started, and no other node has to do with its homes before `cyfr-hostd node unbar` has ended that and it is started again")

func (h *hosting) Transfer(ctx context.Context, id, to string, without bool) (string, error) {
	if err := h.going(); err != nil {
		return "", err
	}
	return h.transfers.Begin(ctx, id, to, without)
}

func (h *hosting) Abandon(ctx context.Context, id string, meant bool) (is string, err error) {
	if err := h.going(); errors.Is(err, errWaits) {
		return is, h.restoring(func(own *identity.Key) error {
			is, err = transfer.Abandons(ctx, h.transferring(own), id, meant)
			return err
		})
	} else if err != nil {
		return "", err
	}
	return h.transfers.Abandon(ctx, id, meant)
}

func (h *hosting) Appoint(ctx context.Context, id, node string) error {
	if err := h.going(); err != nil {
		return err
	}
	return h.standbys.Appoint(ctx, id, node)
}

func (h *hosting) Clear(ctx context.Context, id string) (told string, err error) {
	if err := h.going(); errors.Is(err, errWaits) {
		return told, h.restoring(func(own *identity.Key) error {
			told, err = standby.Clears(ctx, h.standing(own), id)
			return err
		})
	} else if err != nil {
		return "", err
	}
	return h.standbys.Clear(ctx, id)
}

func (h *hosting) TakeOver(ctx context.Context, id string) error {
	if err := h.going(); err != nil {
		return err
	}
	return h.standbys.TakeOver(ctx, id)
}

func (h *hosting) Standbys() ([]standby.Listed, error) {
	if h.standbys != nil {
		return h.standbys.List()
	}
	return standby.List(h.rows)
}

func (h *hosting) Transfers() ([]transfer.Listed, error) {
	if h.transfers != nil {
		return h.transfers.List()
	}
	return transfer.List(h.rows)
}

// Status is what the node says of itself: whether it serves, its homes by
// the state each is in, and, of one that serves, whether the account
// directory answers it and how much came for no home.
func (h *hosting) Status() operator.Status {
	is := operator.Status{Serving: h.Serves(), Directory: operator.Directory{URL: h.told}}
	is.States, is.Reported = h.States()
	if held, err := h.rows.Held(); err == nil {
		is.Held, is.Again = held, h.waits && held == store.Found{}
	}
	if h.directory != nil {
		is.Directory, is.Unknown = h.directory.said(), h.seen.Unknown.Load()
	}
	if h.pool != nil {
		is.Runs, is.Unmeasured = h.pool.Own()
	}
	return is
}

// Stop stops the node.
func (h *hosting) Stop(ctx context.Context) error {
	h.stops.Do(func() {
		in, _ := h.States()
		h.awake = in[store.Waking] + in[store.Open] + in[store.Draining]
	})
	if h.transfers != nil {
		h.transfers.Stop()
	}
	if h.standbys != nil {
		h.standbys.Stop()
	}
	err := h.Node.Stop(ctx)
	// No home asks any more, and each is let go of where it was.
	if h.pool != nil {
		h.pool.Stop()
	}
	return err
}

// close is the end of it, once the node has stopped.
func (h *hosting) close() error { return h.rows.Close() }

// serve serves the homes under the root until it is told to stop, and then
// closes them all. listening is told where it does.
func serve(told context.Context, o options, says *slog.Logger, listening func(net.Addr)) (err error) {
	if err := prepare(o.root); err != nil {
		return err
	}
	var certificates route.Certificates
	if o.certificate != "" {
		files := &route.Files{Certificate: o.certificate, Key: o.key, Log: says}
		if err := files.Read(); err != nil {
			return err
		}
		certificates = files
	}
	h, err := opens(told, &o, false, says)
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, h.close()) }()
	// Homes may have been removed while nobody served them.
	if err := h.made.Forget(); err != nil {
		return errors.Join(err, h.Stop(context.Background()))
	}
	if o.mode == terminate && certificates == nil {
		certificates = h.made
	}
	if err := h.moves(says); err != nil {
		return errors.Join(err, h.Stop(context.Background()))
	}
	if h.pool != nil {
		var nodes net.Listener
		if o.kvm != "" {
			if nodes, err = net.Listen("tcp", o.kvm); err != nil {
				return errors.Join(fmt.Errorf("--kvm-listen: %w", err), h.Stop(context.Background()))
			}
			says.Info("runs virtual machines for other nodes", "at", nodes.Addr().String())
		}
		h.pool.Start(nodes)
	}
	commands, err := operator.Listen(socketOf(o.root))
	if err != nil {
		return errors.Join(err, h.Stop(context.Background()))
	}
	defer commands.Close()
	told, stop := context.WithCancel(told)
	defer stop()
	h.directory, h.seen = newDirectory(o.host.Directory, says), new(route.Seen)
	service := &operator.Service{Node: h, Database: databaseOf(o.root), Log: says, Stopped: stop}
	listener, err := net.Listen("tcp", o.listen)
	if err != nil {
		return errors.Join(err, h.Stop(context.Background()))
	}
	go service.Serve(commands)
	go h.directory.watch(told)
	server := route.NewServer(h, says, certificates, h.seen)
	served := make(chan error, 1)
	go func() { served <- route.Serve(server, listener) }()
	listening(listener.Addr())
	select {
	case <-told.Done():
	case err = <-served:
	}
	// Whatever ended it, nothing is asked on its behalf any more.
	stop()
	// No request comes from here on, and none wakes a home. What is being
	// answered has as long as its home gives it.
	_ = listener.Close()
	err = errors.Join(err, h.Stop(context.Background()))
	// Every home has answered by now, and what is left of that is on its way.
	// Shutdown would wait longer for a connection nobody has asked by yet.
	within, done := context.WithTimeout(context.Background(), time.Second)
	defer done()
	if server.Shutdown(within) != nil {
		_ = server.Close()
	}
	if err == nil {
		// How many requests came for no home, and never for which names.
		says.Info("stopped", "homes_closed", h.awake, "unknown_host_requests", h.seen.Unknown.Load())
	}
	return err
}

const (
	// busyFor is how long a command waits for a cyfr-hostd that begins or
	// ends, which has as long as the homes have to end, or for another
	// command.
	busyFor   = time.Minute
	busyAgain = 100 * time.Millisecond
)

// commands has the command done by the cyfr-hostd that serves the homes, or
// where none does by this process.
func commands(ctx context.Context, root string, c operator.Command, oneUser bool) operator.Answer {
	if os.Geteuid() != 0 && !oneUser {
		return operator.Refusal(errors.New("it is root's to do"))
	}
	for until := time.Now().Add(busyFor); ; {
		answer, err := operator.Ask(ctx, socketOf(root), c)
		if errors.Is(err, operator.ErrNobody) {
			answer, err = alone(ctx, root, c, oneUser)
		}
		if err == nil {
			return answer
		}
		if !errors.Is(err, store.ErrLocked) || time.Now().After(until) {
			return operator.Refusal(err)
		}
		select {
		case <-ctx.Done():
			return operator.Refusal(ctx.Err())
		case <-time.After(busyAgain):
		}
	}
}

// idle is the answer to what is asked where hostd.db may be damaged, or gone, once no
// cyfr-hostd has it open: one that begins or ends is waited for. Where the last was killed
// its homes may run still, and write where another file is put back by then. So whatever is
// left of them ends first, by the settings of that one and by what is on the disk.
func idle(ctx context.Context, root string, c operator.Command, oneUser bool) (operator.Answer, error) {
	database := databaseOf(root)
	var all []homes.Part
	var stays []string
	err := store.Idle(database, func() error {
		o := options{root: root}
		if had, err := last(root); err != nil {
			return err
		} else if had.Serve != nil {
			if o, err = kept(root); err != nil {
				return err
			}
		} else if isBare(root) {
			return nobodyServed(root)
		}
		o.host.OneUser = oneUser
		if err := o.finds(true); err != nil {
			return err
		}
		// One without its key finds no other node's word, and asks.
		node, _ := identity.IDAt(root)
		says, unsaid := store.OwnersIn(database, node)
		if err := o.host.Quiets(ctx, root, slices.AppendSeq(slices.Clone(says.Ours), maps.Keys(says.Open))); err != nil || !c.OnDisk {
			return err
		}
		locus := &locusdir.Locus{Folder: o.locusDir}
		if locus.Folder == "" {
			locus.Folder = filepath.Join(root, "locus")
		}
		kept, err := locus.AllKept()
		if err != nil {
			return err
		}
		if c.Stays {
			brings, err := inBackup(root, locus)
			if err != nil {
				return err
			}
			kept = append(kept, brings...)
		}
		var ours []string
		if ours, stays, err = operator.Settled(c, kept, locus.KeptAt, says, unsaid); err != nil || c.Stays {
			return err
		}
		all, err = homes.OnDisk(root, ours, func(row store.Home) (string, error) { return locus.Kept(ctx, row) })
		return err
	})
	if err != nil {
		return operator.Answer{}, err
	}
	return operator.Idle(c, database, store.Beside(database), all, stays), nil
}

// inBackup are the homes of which the backup of the root has something that programs kept. It is
// the one in the folder that the command is typed in, where whoever puts it back is, with each
// path as it is from the root of the machine.
func inBackup(root string, locus *locusdir.Locus) ([]string, error) {
	from, err := os.Getwd()
	if err != nil {
		return nil, err
	}
	database := databaseOf(filepath.Join(from, root))
	if _, err = os.Lstat(database); errors.Is(err, fs.ErrNotExist) || err == nil && database == databaseOf(root) {
		return nil, fmt.Errorf("--stays goes by the backup too, and %s is no folder with a backup of %s: type the command in the one that has it", from, root)
	}
	if err != nil {
		return nil, err
	}
	return locus.KeptIn(from)
}

// isBare is whether nothing at the root shows that a cyfr-hostd ever served homes there: a
// hostd.db with anything in it, or a home's folder (homes.Folders). One of the two is there
// where the other was lost. What does not read is not known to be nothing.
func isBare(root string) bool {
	database, err := os.Lstat(databaseOf(root))
	if err == nil && database.Size() > 0 || err != nil && !errors.Is(err, fs.ErrNotExist) {
		return false
	}
	all, err := homes.Folders(root)
	return len(all) == 0 && err == nil
}

// alone does the command in this process, while no cyfr-hostd serves the
// homes. What it cannot begin is the error.
func alone(ctx context.Context, root string, c operator.Command, oneUser bool) (operator.Answer, error) {
	if c.Unopened() {
		return idle(ctx, root, c, oneUser)
	}
	o, err := kept(root)
	if err != nil {
		return operator.Answer{}, err
	}
	o.host.OneUser = oneUser
	h, err := opens(ctx, &o, true, slog.New(slog.DiscardHandler))
	if err != nil {
		return operator.Answer{}, err
	}
	answer, of := operator.Run(ctx, h, databaseOf(root), c)
	if found := h.rows.Found(); found != nil {
		answer.Err = "cyfr-hostd: " + found.String() + "\n" + answer.Err
	}
	// What is done to a home while no cyfr-hostd serves is written down where
	// its operator has it: as that one writes it, and beside the answer.
	if c.Changes() {
		operator.Record(slog.New(slog.NewJSONHandler(os.Stderr, nil)), c, of, answer.Exit)
	}
	// What was done is, and is answered, whatever else goes wrong: a link is
	// made once.
	if err := h.Stop(ctx); err != nil && answer.Exit == operator.Done {
		answer.Err += operator.Refusal(err).Err
	}
	if err := h.close(); err != nil {
		answer.Err, answer.Exit = answer.Err+operator.Refusal(err).Err, operator.NotDone
	}
	return answer, nil
}
