// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"context"
	"encoding/json"
	"net"
	"net/http"
	"os"
)

// HomeStatus is what an operator sees of a home. A process that is not
// running has no pid.
type HomeStatus struct {
	HomeID     string `json:"home_id"`
	Host       string `json:"host"`
	State      State  `json:"state"`
	Place      string `json:"place"`
	CyfrdUID   uint32 `json:"uid_cyfrd"`
	TellerUID  uint32 `json:"uid_teller"`
	GID        uint32 `json:"home_gid"`
	Cyfrd      int    `json:"cyfrd,omitempty"`
	Teller     int    `json:"teller,omitempty"`
	Activation string `json:"activation,omitempty"`
	Generation uint64 `json:"generation,omitempty"`
	LastExit   *int   `json:"last_exit,omitempty"`
}

type NodeStatus struct {
	PID   int          `json:"pid"`
	Homes []HomeStatus `json:"homes"`
}

func (h *Home) Status() HomeStatus {
	h.mu.Lock()
	defer h.mu.Unlock()
	s := HomeStatus{
		HomeID: h.ID, Host: h.Host, State: h.state, Place: h.Place,
		CyfrdUID: h.Users.Cyfrd, TellerUID: h.Users.Teller, GID: h.Users.Group,
		Activation: h.activation, Generation: h.generation, LastExit: h.lastExit,
	}
	if h.opening != nil && h.opening.cyfrd != nil {
		s.Cyfrd = h.opening.cyfrd.pid()
	}
	if h.opening != nil && h.opening.teller != nil {
		s.Teller = h.opening.teller.pid()
	}
	return s
}

func (n *Node) Status() NodeStatus {
	s := NodeStatus{PID: os.Getpid()}
	for _, home := range n.homes {
		s.Homes = append(s.Homes, home.Status())
	}
	return s
}

// Admin is the operator's door, served at the admin socket alone:
//
//	GET  /_admin/status            every home's state and processes
//	POST /_admin/open/{home_id}    answers once it is open
//	POST /_admin/close/{home_id}   answers once no process of it is left
//	POST /_admin/open-all          the same, of every home at once
//	POST /_admin/close-all
//
// Each answers the node's status, or 500 with what went wrong.
func (n *Node) Admin() http.Handler {
	mux := http.NewServeMux()
	answer := func(w http.ResponseWriter, err error) {
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(n.Status())
	}
	one := func(do func(*Home, context.Context) error) http.HandlerFunc {
		return func(w http.ResponseWriter, r *http.Request) {
			for _, home := range n.homes {
				if home.ID == r.PathValue("home") {
					answer(w, do(home, r.Context()))
					return
				}
			}
			http.NotFound(w, r)
		}
	}
	all := func(do func(*Home, context.Context) error) http.HandlerFunc {
		return func(w http.ResponseWriter, r *http.Request) {
			answer(w, n.each(func(home *Home) error { return do(home, r.Context()) }))
		}
	}
	mux.HandleFunc("GET /_admin/status", func(w http.ResponseWriter, _ *http.Request) { answer(w, nil) })
	mux.HandleFunc("POST /_admin/open/{home}", one((*Home).Open))
	mux.HandleFunc("POST /_admin/close/{home}", one((*Home).Close))
	mux.HandleFunc("POST /_admin/open-all", all((*Home).Open))
	mux.HandleFunc("POST /_admin/close-all", all((*Home).Close))
	return mux
}

// listenAdmin listens at path for this process's own user alone.
func listenAdmin(path string) (net.Listener, error) {
	listener, err := net.Listen("unix", path)
	if err != nil {
		return nil, err
	}
	if err := os.Chmod(path, 0o600); err != nil {
		listener.Close()
		return nil, err
	}
	return listener, nil
}
