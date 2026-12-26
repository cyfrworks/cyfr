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
	"syscall"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/cgroup"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/locus"
	"github.com/cyfrworks/cyfr/enterprise/internal/operator"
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
	// made are the certificates that a CA made, or nil.
	made *route.ACME
	// loci are the homes' Loci, or nil.
	loci *locus.Loci
	says *slog.Logger
}

// opens is the homes under the root, once nothing is left running of them.
// alone is an operator's command, and not a node that serves.
func opens(ctx context.Context, o *options, alone bool, says *slog.Logger) (h *hosting, err error) {
	h = &hosting{says: says}
	if h.rows, err = store.New(databaseOf(o.root)); err != nil {
		return nil, err
	}
	defer func() {
		if err != nil {
			err = errors.Join(err, h.rows.Close())
		}
	}()
	switch {
	case o.host.OneUser:
	case alone:
		// The group this process is in is its operator's, and nothing of a
		// home's is there, nor is to be.
		o.host.Groups = cgroup.Find(o.base)
	default:
		if o.host.Groups, err = cgroup.Open(""); err != nil {
			return nil, fmt.Errorf("the homes' processes are to have groups of their own: %w", err)
		}
		o.base = o.host.Groups.Base
	}
	if o.locus.Image != "" {
		o.locus.Log = says
		if err := o.locus.Read(o.profiles); err != nil {
			return nil, err
		}
		if h.loci, err = locus.New(o.locus); err != nil {
			return nil, err
		}
		o.host.Islands = h.loci
	}
	if o.mode == terminate && o.certificate == "" {
		h.made = &route.ACME{
			Folder: filepath.Join(o.root, "certs"), Directory: o.acme, Email: o.email,
			Known: func(host string) bool { return h.Node.Has(host) },
		}
	}
	h.Node, err = homes.New(ctx, homes.Config{
		Root: o.root, Rows: h.rows, Machine: &o.host, Users: o.users, Known: homes.Known, MostOpen: o.open,
		WakeWithin: homes.WakeWithin, DrainWithin: homes.DrainWithin, Quiet: o.quiet,
		Barred: os.Getenv(homes.RestoreBar) != "", Alone: alone, Log: says,
	})
	return h, err
}

// Remove takes the certificate of a home that is gone away with it.
func (h *hosting) Remove(ctx context.Context, id string) error {
	if err := h.Node.Remove(ctx, id); err != nil {
		return err
	}
	if h.made != nil {
		return h.made.Forget()
	}
	return nil
}

// settleWithin is how long the homes' Loci have to end once every home has:
// as long as one of them may take, and a while.
const settleWithin = time.Minute

// close is the end of it, once the node has stopped. A Locus that is there
// still is the next node's to end, which finds it.
func (h *hosting) close() error {
	if h.loci != nil {
		within, done := context.WithTimeout(context.Background(), settleWithin)
		defer done()
		if err := h.loci.Settle(within); err != nil {
			h.says.Error("the homes have closed", "why", err)
		}
	}
	return h.rows.Close()
}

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
	if h.made != nil {
		// Homes may have been removed while nobody served them.
		if err := h.made.Forget(); err != nil {
			return errors.Join(err, h.Stop(context.Background()))
		}
		certificates = h.made
	}
	if err := o.keep(); err != nil {
		return errors.Join(err, h.Stop(context.Background()))
	}
	commands, err := operator.Listen(socketOf(o.root))
	if err != nil {
		return errors.Join(err, h.Stop(context.Background()))
	}
	defer commands.Close()
	told, stop := context.WithCancel(told)
	defer stop()
	service := &operator.Service{Node: h, Database: databaseOf(o.root), Log: says, Stopped: stop}
	listener, err := net.Listen("tcp", o.listen)
	if err != nil {
		return errors.Join(err, h.Stop(context.Background()))
	}
	go service.Serve(commands)
	server := route.NewServer(h, says, certificates)
	served := make(chan error, 1)
	go func() { served <- route.Serve(server, listener) }()
	listening(listener.Addr())
	select {
	case <-told.Done():
	case err = <-served:
	}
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
	answer := operator.Run(ctx, h, databaseOf(root), c)
	if err := errors.Join(h.Stop(ctx), h.close()); err != nil && answer.Exit == operator.Done {
		return operator.Answer{}, err
	}
	return answer, nil
}
