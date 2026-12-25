// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// cyfr-hostd is the scorecard's stand-in for the hosting daemon: many homes
// on one machine, each a cyfrd and a cyfr-teller under two users of its own,
// reached by the hostname of a request and by nothing else of it.
//
//	cyfr-hostd --root DIR --listen ADDRESS --admin SOCKET --cyfrd PROGRAM
//	    --teller PROGRAM [--homes N] [--domain NAME] [--first-id ID]
//	    [--prism DIR] [--directory URL]
//
// It makes N homes, home-01.NAME and on, all closed. A request for one opens
// it; an operator opens, closes and lists them over the admin socket
// (admin.go). It keeps no table, terminates no TLS, closes no home for being
// quiet and waits out no fault: a home that failed to open is tried again by
// the next request.
//
// It exits 0 once told to stop (SIGTERM, SIGINT) and every home has closed,
// 1 when it could not serve or a home did not close cleanly, and 64 on usage.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"
)

type options struct {
	root, listen, admin, domain string
	homes, firstID              int
	programs                    Programs
}

func read(args []string) (options, error) {
	o := options{programs: Programs{WakeWithin: 15 * time.Second, DrainWithin: 40 * time.Second, Log: os.Stderr}}
	flags := flag.NewFlagSet("cyfr-hostd", flag.ContinueOnError)
	flags.StringVar(&o.root, "root", "", "the `folder` the homes are under")
	flags.StringVar(&o.listen, "listen", "", "the `address` requests come in at")
	flags.StringVar(&o.admin, "admin", "", "the operator's `socket`")
	flags.StringVar(&o.programs.Cyfrd, "cyfrd", "", "the `program` that is a home")
	flags.StringVar(&o.programs.Teller, "teller", "", "the `program` that is a home's teller")
	flags.IntVar(&o.homes, "homes", 20, "how many homes")
	flags.StringVar(&o.domain, "domain", "cyfr.test", "the `name` the homes' hostnames end with")
	flags.IntVar(&o.firstID, "first-id", 20000, "the first user and group `id` of the homes', three for each")
	flags.StringVar(&o.programs.Prism, "prism", "", "the `folder` of the built Prism a home serves")
	flags.StringVar(&o.programs.Directory, "directory", "https://accounts.cyfr.test", "the account directory's `URL`")
	refuse := func(why string) error {
		fmt.Fprintln(flags.Output(), why)
		return errors.New(why)
	}
	if err := flags.Parse(args); err != nil {
		return o, err
	}
	for name, value := range map[string]string{
		"root": o.root, "listen": o.listen, "admin": o.admin, "cyfrd": o.programs.Cyfrd, "teller": o.programs.Teller,
	} {
		if value == "" {
			return o, refuse("--" + name + " is needed")
		}
	}
	if flags.NArg() > 0 || o.homes < 1 || o.homes > 99 || o.firstID < 1000 {
		return o, refuse("--homes is 1 to 99, --first-id 1000 or more, and nothing follows the options")
	}
	return o, nil
}

// harden keeps this process, and so every process it starts, from gaining a
// privilege by what it executes. It is set on every thread, since a child
// has it from the one that started it.
func harden() error {
	const setNoNewPrivs = 38 // PR_SET_NO_NEW_PRIVS
	if _, _, errno := syscall.AllThreadsSyscall6(syscall.SYS_PRCTL, setNoNewPrivs, 1, 0, 0, 0, 0); errno != 0 {
		return fmt.Errorf("refusing new privileges: %w", errno)
	}
	return nil
}

func serve(o options) error {
	if os.Geteuid() != 0 {
		return errors.New("it runs as root: every home has two users of its own")
	}
	if err := harden(); err != nil {
		return err
	}
	var homes []*Home
	for i := range o.homes {
		first := uint32(o.firstID + 3*i)
		host := fmt.Sprintf("home-%02d.%s", i+1, o.domain)
		home, err := NewHome(o.root, host, Users{Cyfrd: first, Teller: first + 1, Group: first + 2}, &o.programs)
		if err != nil {
			return err
		}
		homes = append(homes, home)
	}
	node := NewNode(homes)

	public, err := net.Listen("tcp", o.listen)
	if err != nil {
		return err
	}
	admin, err := listenAdmin(o.admin)
	if err != nil {
		return err
	}
	told, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	ended := make(chan error, 2)
	requests := &http.Server{Handler: node, ReadHeaderTimeout: 10 * time.Second}
	operator := &http.Server{Handler: node.Admin(), ReadHeaderTimeout: 10 * time.Second}
	go func() { ended <- requests.Serve(public) }()
	go func() { ended <- operator.Serve(admin) }()
	log.Printf("serving %d homes at %s", len(homes), public.Addr())

	select {
	case <-told.Done():
	case err = <-ended:
	}
	// No request opens a home from here on, and one that is being answered
	// has as long as its home gives it.
	public.Close()
	err = errors.Join(err, node.Stop())
	requests.Close()
	operator.Close()
	return err
}

func main() {
	log.SetFlags(0)
	log.SetPrefix("cyfr-hostd: ")
	o, err := read(os.Args[1:])
	if err != nil {
		os.Exit(64) // It is said by now.
	}
	if err := serve(o); err != nil {
		log.Fatal(err)
	}
}
