// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Command link-proof is the link proof's own program (run.sh), run in
// containers of the app image on the compose project's link network:
//
//	link-proof relay --out DIR --names MAP,RELAY --region N --next M
//	    tailcat.dev as the link service meets it, and the relay its map
//	    names (relay.go)
//	link-proof router --house ADDRESS/BITS --ports anew|kept
//	    the router of one house, between its network and the street
//	    (router.go)
//	link-proof hold --link FILE
//	    one computer with the CYFR application: its installations, each
//	    with the real cyfr-dial (app.go), held across the proof's steps
//	    (hold.go)
//	link-proof ask OP [NAME=VALUE...]
//	    one step of the running hold, its lines printed; exit 1 when the
//	    step fails
//	link-proof through NAME
//	    a connection of the running hold's installation NAME to the CYFR, on
//	    the standard input and output
//	link-proof dial PATH
//	    opens the Unix socket PATH: exit 0 once it opens, 3 when it is
//	    refused for permission, 1 for any other failure
//	link-proof probe --socket PATH --host HOST --path URLPATH [--peer KEY...]
//	    sends GET URLPATH with Host: HOST and one X-Cyfr-Link-Peer per --peer
//	    over the Unix socket PATH, printing the HTTP status code
//
// Its tailcat and tailscale.com are the versions apps/codex/go.mod pins,
// which run.sh holds before it builds.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"syscall"
	"time"
)

func main() {
	if len(os.Args) < 2 {
		usage()
	}
	var err error
	switch os.Args[1] {
	case "relay":
		err = relay(os.Args[2:])
	case "hold":
		err = hold(os.Args[2:])
	case "ask":
		err = ask(os.Args[2:])
	case "dial":
		err = dial(os.Args[2:])
	case "through":
		err = carries(os.Args[2:])
	case "router":
		err = router(os.Args[2:])
	case "probe":
		err = probe(os.Args[2:])
	default:
		usage()
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "link-proof:", err)
		os.Exit(1)
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, "usage: link-proof relay|router|hold|ask|through|dial|probe ...")
	os.Exit(2)
}

type multiFlag []string

func (m *multiFlag) String() string { return fmt.Sprint([]string(*m)) }
func (m *multiFlag) Set(v string) error {
	*m = append(*m, v)
	return nil
}

// probe sends GET path with Host host and one X-Cyfr-Link-Peer header per
// --peer over the Unix socket at --socket, printing the HTTP status code.
func probe(args []string) error {
	fs := flag.NewFlagSet("probe", flag.ContinueOnError)
	sock := fs.String("socket", "", "the Unix socket path")
	host := fs.String("host", "", "the Host header")
	urlPath := fs.String("path", "/", "the request path")
	var peers multiFlag
	fs.Var(&peers, "peer", "an X-Cyfr-Link-Peer header value (repeatable)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *sock == "" || *host == "" {
		return errors.New("usage: link-proof probe --socket PATH --host HOST --path URLPATH [--peer KEY...]")
	}
	client := &http.Client{
		Timeout: 10 * time.Second,
		Transport: &http.Transport{
			DisableKeepAlives: true,
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, "unix", *sock)
			},
		},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	req, err := http.NewRequest(http.MethodGet, "http://"+*host+*urlPath, nil)
	if err != nil {
		return err
	}
	req.Host = *host
	for _, p := range peers {
		req.Header.Add(peerHeader, p)
	}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	io.Copy(io.Discard, resp.Body)
	resp.Body.Close()
	fmt.Printf("%d\n", resp.StatusCode)
	return nil
}

// dial opens the Unix socket at its one argument and closes it again.
func dial(args []string) error {
	if len(args) != 1 {
		usage()
	}
	c, err := net.Dial("unix", args[0])
	if err == nil {
		c.Close()
		fmt.Println("opened")
		return nil
	}
	if errors.Is(err, syscall.EACCES) {
		fmt.Println("refused: permission denied")
		os.Exit(3)
	}
	return err
}
