// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Command home is a home's end of the stream to its Locus, for the image
// suites, whose Python says what the home asks and answers
// (tests/locus-runtime-image/control_plane.py). No image carries it.
//
// It reads one JSON value a line. The first is who the home is and where its
// Locus is (config); every other one is something to say (order). It dials
// until it is welcomed, and again whenever its stream is over, always as the
// one opening it was given, until its standard input ends. What comes of it is
// one JSON value a line on standard output (news).
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/locusstream"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// again is how long it waits before it dials again.
const again = 100 * time.Millisecond

// config is who the home is, and where its Locus is.
type config struct {
	Address    string `json:"address"`
	Public     string `json:"public"` // the Locus's public file, as text
	Home       string `json:"home"`
	Activation string `json:"activation"`
	Generation uint64 `json:"generation"`
	Secret     string `json:"secret"`
	Service    string `json:"service"`
}

// order is one thing to say: a question of the home's own (Ask), or the
// answer to one of Locus's (Answer), whole (Body), in pieces of no length
// said before (Pieces), or none at all (Lost).
type order struct {
	Ask    uint64 `json:"ask"`
	Op     string `json:"op"`
	Within uint64 `json:"within_ms"`

	Answer uint64   `json:"answer"`
	Status int      `json:"status"`
	Pieces [][]byte `json:"pieces"`
	Lost   bool     `json:"lost"`

	Body []byte `json:"body"`
}

// news is one thing that came: the stream is up or down, a hello was refused,
// Locus asks, whoever asked was answered or waits no more, or a question of
// the home's own was answered.
type news struct {
	Up      *welcome `json:"up,omitempty"`
	Down    string   `json:"down,omitempty"`
	Refused string   `json:"refused,omitempty"`

	Asked  uint64 `json:"asked,omitempty"`
	Op     string `json:"op,omitempty"`
	Header string `json:"header,omitempty"`

	Answered uint64 `json:"answered,omitempty"`
	Reply    uint64 `json:"reply,omitempty"`
	Status   int    `json:"status,omitempty"`
	Error    string `json:"error,omitempty"`

	Body []byte `json:"body,omitempty"`
}

// welcome is a stream's locusstream.Welcome.
type welcome struct {
	Service  string   `json:"service"`
	Boot     string   `json:"boot"`
	Attempts []string `json:"attempts"`
}

type home struct {
	config
	worker macenvelope.Key
	out    *json.Encoder

	mu      sync.Mutex
	live    *stream.Stream
	asked   uint64
	waiting map[uint64]chan order // by asked, each for its one answer
}

func main() {
	if err := run(os.Stdin, os.Stdout); err != nil {
		fmt.Fprintln(os.Stderr, "home:", err)
		os.Exit(1)
	}
}

func run(in io.Reader, out io.Writer) error {
	orders := json.NewDecoder(bufio.NewReader(in))
	h := &home{out: json.NewEncoder(out), waiting: map[uint64]chan order{}}
	if err := orders.Decode(&h.config); err != nil {
		return fmt.Errorf("who it is: %w", err)
	}
	root, ok := macenvelope.DecodeRoot(h.Secret)
	if !ok {
		return errors.New("its secret does not read")
	}
	h.worker = locushomes.RoleKey(root, "runtime", h.Service)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go h.dials(ctx)
	for {
		var o order
		if err := orders.Decode(&o); errors.Is(err, io.EOF) {
			return nil
		} else if err != nil {
			return fmt.Errorf("what to say: %w", err)
		}
		if o.Ask != 0 {
			go h.asks(o)
			continue
		}
		h.mu.Lock()
		waits := h.waiting[o.Answer]
		delete(h.waiting, o.Answer)
		h.mu.Unlock()
		if waits != nil {
			waits <- o
		}
	}
}

func (h *home) tell(n news) {
	h.mu.Lock()
	defer h.mu.Unlock()
	_ = h.out.Encode(n)
}

// dials keeps the home on a stream until ctx ends.
func (h *home) dials(ctx context.Context) {
	loci, err := locushomes.ReadPublic([]byte(h.Public))
	if err != nil {
		h.tell(news{Down: "its Locus's public file: " + err.Error()})
		return
	}
	said := ""
	for ctx.Err() == nil {
		conn, err := stream.Connect(ctx, h.Address, loci)
		var welcomed locusstream.Welcome
		if err == nil {
			welcomed, err = stream.Greet(conn, h.worker, h.Home, locusstream.Opening{Generation: h.Generation, Activation: h.Activation})
		}
		var refused stream.Refused
		switch {
		case err == nil:
			said = ""
			s := stream.New(conn, stream.Options{Own: locusstream.Home, Heard: func() bool { return true }, Serve: h.serve})
			h.mu.Lock()
			h.live = s
			h.mu.Unlock()
			h.tell(news{Up: (*welcome)(&welcomed)})
			err = s.Run()
			h.mu.Lock()
			h.live = nil
			h.mu.Unlock()
			h.tell(news{Down: err.Error()})
		case errors.As(err, &refused) && said != string(refused.Why):
			said = string(refused.Why)
			h.tell(news{Refused: said})
		}
		select {
		case <-time.After(again):
		case <-ctx.Done():
		}
	}
}

// asks asks o of Locus and tells its answer, or why it has none.
func (h *home) asks(o order) {
	h.mu.Lock()
	s := h.live
	h.mu.Unlock()
	if s == nil {
		h.tell(news{Reply: o.Ask, Error: "the home has no stream"})
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(o.Within)*time.Millisecond)
	defer cancel()
	reply, err := s.Ask(ctx, o.Op, "", o.Body)
	if err != nil {
		h.tell(news{Reply: o.Ask, Error: err.Error()})
		return
	}
	defer reply.Close()
	body, err := io.ReadAll(reply.Body)
	if err != nil {
		h.tell(news{Reply: o.Ask, Error: err.Error()})
		return
	}
	h.tell(news{Reply: o.Ask, Status: reply.Status, Body: body})
}

// serve tells what Locus asks and answers it as it is told to, unless whoever
// asked has gone by then.
func (h *home) serve(a *stream.Asked) {
	ctx := context.Background()
	question, _, err := a.Question(ctx, int(a.Bytes))
	if err != nil {
		return
	}
	waits := make(chan order, 1)
	h.mu.Lock()
	h.asked++
	number := h.asked
	h.waiting[number] = waits
	h.mu.Unlock()
	h.tell(news{Asked: number, Op: a.Op, Header: a.Header, Body: question})
	said := news{Answered: number}
	select {
	case <-a.Gone():
		h.mu.Lock()
		delete(h.waiting, number)
		h.mu.Unlock()
		err = stream.ErrOver
	case o := <-waits:
		err = answer(ctx, a, o)
	}
	if err != nil {
		said.Error = err.Error()
	}
	h.tell(said)
}

func answer(ctx context.Context, a *stream.Asked, o order) error {
	switch {
	case o.Lost:
		return nil // its exchange is cancelled as serve returns
	case o.Pieces == nil:
		return a.Answer(ctx, o.Status, o.Body)
	}
	if err := a.Begin(o.Status, nil); err != nil {
		return err
	}
	for _, piece := range o.Pieces {
		if err := a.Write(ctx, piece); err != nil {
			return err
		}
	}
	return a.End()
}
