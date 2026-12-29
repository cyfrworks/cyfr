// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"net"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"syscall"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/cgroup"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/locus"
	"github.com/cyfrworks/cyfr/enterprise/internal/operator"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/route"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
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
	// made are the certificates that a CA makes, or made while this node's
	// homes had them by it.
	made *route.ACME
	// loci are the homes' Loci, which end once, with the node.
	loci  *locus.Loci
	ends  sync.Once
	ended error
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
}

// opens is the homes under the root, once nothing is left running of them.
// alone is an operator's command, and not a node that serves.
func opens(ctx context.Context, o *options, alone bool, says *slog.Logger) (_ *hosting, err error) {
	h := &hosting{told: o.host.Directory}
	if h.rows, err = store.New(databaseOf(o.root)); err != nil {
		return nil, err
	}
	defer func() {
		if err != nil {
			err = errors.Join(err, h.rows.Close())
		}
	}()
	if o.locus.Image != "" {
		if err := o.locus.Read(o.profiles); err != nil {
			return nil, err
		}
	}
	// Without an image too: a home may have had a Locus before.
	o.locus.Log = says
	if h.loci, err = locus.New(o.locus); err != nil {
		return nil, err
	}
	o.host.Islands = h.loci
	if err := o.stores(ctx, alone, says); err != nil {
		return nil, err
	}
	h.made = &route.ACME{Folder: filepath.Join(o.root, "certs"), Directory: o.acme, Email: o.email, Names: h, Log: says}
	if err := o.finds(alone); err != nil {
		return nil, err
	}
	h.Node, err = homes.New(ctx, homes.Config{
		Root: o.root, Rows: h.rows, Machine: &o.host, Users: o.users, Known: homes.Known, Islands: h.loci.Islands(), MostOpen: o.open,
		WakeWithin: homes.WakeWithin, DrainWithin: homes.DrainWithin, Quiet: o.quiet,
		Barred: os.Getenv(homes.RestoreBar) != "", Alone: alone, Log: says,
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

// stores has the homes be kept in the object storage that is named, if one is.
// One that does not hold a write to what is to be so for it is refused, before
// any home is served that is in it. One that does not answer now may later, and
// the homes that are in none are served meanwhile.
func (o *options) stores(ctx context.Context, alone bool, says *slog.Logger) error {
	if o.bucket.Bucket == "" {
		return nil
	}
	key, err := replica.ReadKey(o.credentials)
	if err != nil {
		return fmt.Errorf("--replica-credentials: %w", err)
	}
	own, err := identity.Load(o.root)
	if err != nil {
		return err
	}
	bucket := o.bucket
	bucket.Key, bucket.Client, bucket.Now = key, replica.NewClient(), time.Now
	group := &replica.Group{Storage: &bucket, Node: own.ID(), Prefix: o.prefix, Log: says}
	o.host.Group, o.host.Node = group, own.ID()
	if alone {
		return nil // It is asked where a home is in it, and by no other command.
	}
	if err := group.Ready(ctx); errors.Is(err, replica.ErrUnheld) {
		return err
	} else if err != nil {
		says.Error("the object storage is not to be used yet, and no home opens that is kept there", "bucket", bucket.Bucket, "why", err.Error())
	}
	return nil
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

// Remove takes the certificate of a home that is gone away with it.
func (h *hosting) Remove(ctx context.Context, id string) error {
	if err := h.Node.Remove(ctx, id); err != nil {
		return err
	}
	return h.made.Forget()
}

// Status is what the node says of itself: whether it serves, its homes by
// the state each is in, and, of one that serves, whether the account
// directory answers it and how much came for no home.
func (h *hosting) Status() operator.Status {
	is := operator.Status{Serving: h.Serves(), Directory: operator.Directory{URL: h.told}}
	is.States, is.Reported = h.States()
	if h.directory != nil {
		is.Directory, is.Unknown = h.directory.said(), h.seen.Unknown.Load()
	}
	return is
}

// settleWithin is how long the homes' Loci have to end once every home has:
// as long as one of them may take, and a while.
const settleWithin = time.Minute

// Stop stops the node, and ends every home's Locus once the homes have. One
// that is there still is an error each time: the next node finds it.
func (h *hosting) Stop(ctx context.Context) error {
	h.stops.Do(func() {
		in, _ := h.States()
		h.awake = in[store.Waking] + in[store.Open] + in[store.Draining]
	})
	err := h.Node.Stop(ctx)
	h.ends.Do(func() {
		within, done := context.WithTimeout(ctx, settleWithin)
		defer done()
		h.ended = h.loci.Settle(within)
	})
	return errors.Join(err, h.ended)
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

// alone does the command in this process, while no cyfr-hostd serves the
// homes. What it cannot begin is the error.
func alone(ctx context.Context, root string, c operator.Command, oneUser bool) (operator.Answer, error) {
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
	// What is done to a home while no cyfr-hostd serves is written down where
	// its operator has it: as that one writes it, and beside the answer.
	if c.Changes() {
		operator.Record(slog.New(slog.NewJSONHandler(os.Stderr, nil)), c, of, answer.Exit)
	}
	// What was done is, and is answered, whatever else goes wrong: a link is
	// made once. That a Locus of a home's is there still is what is wrong of
	// ending the node, and of nothing else that is asked for.
	if err := h.Stop(ctx); err != nil && answer.Exit == operator.Done {
		answer.Err += operator.Refusal(err).Err
	}
	if err := h.close(); err != nil {
		answer.Err, answer.Exit = answer.Err+operator.Refusal(err).Err, operator.NotDone
	}
	return answer, nil
}
