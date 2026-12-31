// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"context"
	"errors"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"strings"
)

// wakeError is why a home could not be opened for a request.
type wakeError struct{ why error }

func (e wakeError) Error() string { return "it was not opened: " + e.why.Error() }
func (e wakeError) Unwrap() error { return e.why }

// Node is the homes of this machine, each behind its own hostname. Of a
// request it reads the hostname, and neither looks at nor writes down
// anything else.
type Node struct {
	homes  []*Home
	byHost map[string]http.Handler
}

func NewNode(homes []*Home) *Node {
	n := &Node{homes: homes, byHost: map[string]http.Handler{}}
	for _, home := range homes {
		n.byHost[home.Host] = forward(home)
	}
	return n
}

func (n *Node) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	host := r.Host
	if name, _, err := net.SplitHostPort(host); err == nil {
		host = name
	}
	home, ok := n.byHost[strings.ToLower(host)]
	if !ok {
		http.Error(w, "no home is at this name", http.StatusMisdirectedRequest)
		return
	}
	home.ServeHTTP(w, r)
}

// forward hands requests to the home as they came, but for the headers that
// say what a proxy saw, which are this one's own to say.
func forward(home *Home) http.Handler {
	return &httputil.ReverseProxy{
		Rewrite: func(p *httputil.ProxyRequest) {
			p.Out.URL.Scheme, p.Out.URL.Host = "http", home.Host
			// ReverseProxy drops what it cannot parse of a query.
			p.Out.URL.RawQuery = p.In.URL.RawQuery
			for name := range p.Out.Header {
				if name == "Forwarded" || strings.HasPrefix(name, "X-Forwarded-") {
					delete(p.Out.Header, name)
				}
			}
			p.Out.Header.Set("X-Forwarded-Host", p.In.Host)
			p.Out.Header.Set("X-Forwarded-Proto", "http")
		},
		// A connection for each request: one that was kept would outlive the
		// opening it is to.
		Transport: &http.Transport{
			DialContext:        func(ctx context.Context, _, _ string) (net.Conn, error) { return home.Dial(ctx) },
			DisableKeepAlives:  true,
			DisableCompression: true,
		},
		FlushInterval: -1,
		ErrorHandler: func(w http.ResponseWriter, _ *http.Request, err error) {
			var wake wakeError
			switch {
			case errors.Is(err, context.Canceled):
				// Whoever asked is gone.
			case errors.As(err, &wake):
				w.Header().Set("Retry-After", "1")
				http.Error(w, "the home is not open", http.StatusServiceUnavailable)
				return
			default:
				log.Printf("%s: a request was not answered: %v", home.ID, err)
			}
			w.WriteHeader(http.StatusBadGateway)
		},
	}
}

// each does something to every home at once, and is every error of it.
func (n *Node) each(do func(*Home) error) error {
	failed := make(chan error, len(n.homes))
	for _, home := range n.homes {
		go func() {
			err := do(home)
			if err != nil {
				err = errors.New(home.ID + ": " + err.Error())
			}
			failed <- err
		}()
	}
	var all error
	for range n.homes {
		all = errors.Join(all, <-failed)
	}
	return all
}

// Stop closes every home for good. Each has as long as its programs bound:
// to finish waking, to drain, and for its teller to end.
func (n *Node) Stop() error {
	return n.each(func(home *Home) error {
		within := home.programs.WakeWithin + home.programs.DrainWithin + 2*tellerStopWithin
		ctx, done := context.WithTimeout(context.Background(), within)
		defer done()
		return home.Hold(ctx)
	})
}
