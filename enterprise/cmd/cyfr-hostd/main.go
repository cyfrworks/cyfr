// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// cyfr-hostd runs many homes on one machine: each its own process, user and
// folders, woken by a request for its hostname and drained when it is quiet.
//
//	cyfr-hostd serve --root DIR --cyfrd PROGRAM --directory URL
//	    [--listen 127.0.0.1:4001] [--prism DIR] [--seed DIR]
//	    [--most-open N] [--quiet DURATION] [--first-user N] [--last-user N]
//
// It listens over plain HTTP, at an address of this machine or of a network
// of its own, for the operator's proxy, which has the certificates and
// forwards each request with its Host as it came. It runs as root, since
// every home has two users of its own, whose numbers are of the given range.
//
// It exits 0 once told to stop (SIGTERM, SIGINT) and every home has closed,
// 1 when it could not serve or a home did not close cleanly, and 64 on usage.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"log"
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/route"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

const usage = 64

type options struct {
	root   string
	listen netip.AddrPort
	quiet  time.Duration
	open   int
	users  homes.Users
	host   homes.Host
}

func read(args []string, says io.Writer) (options, error) {
	o := options{host: homes.Host{Output: os.Stderr}}
	flags := flag.NewFlagSet("cyfr-hostd serve", flag.ContinueOnError)
	flags.SetOutput(says)
	flags.StringVar(&o.root, "root", "", "the `folder` of hostd.db and of the homes")
	flags.TextVar(&o.listen, "listen", netip.MustParseAddrPort("127.0.0.1:4001"), "the `address` the proxy forwards to")
	flags.StringVar(&o.host.Cyfrd, "cyfrd", "", "the `program` that is a home")
	flags.StringVar(&o.host.Directory, "directory", "", "the account directory's `URL`")
	flags.StringVar(&o.host.Prism, "prism", "", "the `folder` of the built screen")
	flags.StringVar(&o.host.Seed, "seed", "", "the `folder` of the release's seed")
	flags.IntVar(&o.open, "most-open", 100, "how many homes are open at once at the most")
	flags.DurationVar(&o.quiet, "quiet", homes.Quiet, "how long a home rests before it is closed")
	flags.IntVar(&o.users.First, "first-user", 20_000, "the first `number` of the homes' users")
	flags.IntVar(&o.users.Last, "last-user", 59_999, "the last `number` of the homes' users")
	refuse := func(why string) (options, error) {
		fmt.Fprintln(says, "cyfr-hostd: "+why)
		return o, errors.New(why)
	}
	if len(args) == 0 || args[0] != "serve" {
		return refuse("it is started as `cyfr-hostd serve`")
	}
	if err := flags.Parse(args[1:]); err != nil {
		return o, err
	}
	switch at := o.listen.Addr().Unmap(); {
	case flags.NArg() > 0:
		return refuse("nothing follows the options")
	case !filepath.IsAbs(o.root) || !filepath.IsAbs(o.host.Cyfrd):
		return refuse("--root and --cyfrd are paths from the root")
	case o.host.Directory == "":
		return refuse("--directory is needed")
	// What is said there is said in the clear.
	case !at.IsLoopback() && !at.IsPrivate():
		return refuse("--listen is an address of this machine alone, or of a private network")
	case o.open < 1 || o.quiet <= 0:
		return refuse("--most-open and --quiet are more than nothing")
	case o.users.First < 1_000 || o.users.Last <= o.users.First:
		return refuse("--first-user is 1000 or more, and --last-user more than that")
	}
	o.root = filepath.Clean(o.root)
	return o, nil
}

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

// serve serves the homes under the root until it is told to stop, and then
// closes them all. listening is told where it does.
func serve(told context.Context, o options, says *slog.Logger, listening func(net.Addr)) (err error) {
	if err := prepare(o.root); err != nil {
		return err
	}
	rows, err := store.New(filepath.Join(o.root, "hostd.db"))
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, rows.Close()) }()
	node, err := homes.New(homes.Config{
		Root: o.root, Rows: rows, Machine: &o.host, Users: o.users, Known: homes.Known, MostOpen: o.open,
		WakeWithin: homes.WakeWithin, DrainWithin: homes.DrainWithin, Quiet: o.quiet, Log: says,
	})
	if err != nil {
		return err
	}
	listener, err := net.Listen("tcp", o.listen.String())
	if err != nil {
		return err
	}
	server := http.Server{
		Handler: route.New(node, says),
		// Longer than a proxy keeps a connection it may use again, which is
		// the one to close it. A stream may take as long as it does.
		ReadHeaderTimeout: 10 * time.Second, IdleTimeout: 5 * time.Minute,
		// As much as a home reads of a request's head.
		MaxHeaderBytes: 64 << 10,
	}
	served := make(chan error, 1)
	go func() { served <- server.Serve(listener) }()
	listening(listener.Addr())
	select {
	case <-told.Done():
	case err = <-served:
	}
	// No request comes from here on, and none wakes a home. What is being
	// answered has as long as its home gives it.
	_ = listener.Close()
	err = errors.Join(err, node.Stop(context.Background()))
	// Every home has answered by now, and what is left of that is on its way.
	// Shutdown would wait longer for a connection nobody has asked by yet.
	within, done := context.WithTimeout(context.Background(), time.Second)
	defer done()
	if server.Shutdown(within) != nil {
		_ = server.Close()
	}
	return err
}

func main() {
	o, err := read(os.Args[1:], os.Stderr)
	if errors.Is(err, flag.ErrHelp) {
		return
	}
	if err != nil {
		os.Exit(usage) // It is said by now.
	}
	// What Go's libraries write by themselves may have in it what a request
	// or an answer had. What is to be known here is said by this program.
	log.SetOutput(io.Discard)
	says := slog.New(slog.NewJSONHandler(os.Stderr, nil))
	if os.Geteuid() != 0 {
		says.Error("it runs as root: every home has two users of its own")
		os.Exit(1)
	}
	told, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	err = serve(told, o, says, func(at net.Addr) { says.Info("serving", "at", at.String()) })
	if err != nil {
		says.Error("stopped", "why", err.Error())
		os.Exit(1)
	}
}
