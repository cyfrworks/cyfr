// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"slices"

	"github.com/cyfr/locus/keeper/internal/drivers/keyrelay"
)

// A provider's key the person gave the program is never here. A command that
// runs the program names in `keys` the providers it has one for, and the
// driver then listens for what the program asks of them (package keyrelay),
// tells the program to ask there (Program.KeyEnv), and passes each request to
// the holder and its answer back. What is said of a request stands beside the
// one command at a time the rest of the wire is: it is read ahead of the
// driver's loop, so an answer goes on coming while the loop is at something
// else.

// relayed are the commands that are about a request of the program's.
var relayed = map[string]bool{"more": true, "response": true, "body": true, "over": true}

// Keys are how the program asks each provider it was given a key for, none
// where it was given none.
func (c *Conn) Keys() []keyrelay.Key {
	if relay := c.relay.Load(); relay != nil {
		return relay.Keys()
	}
	return nil
}

// takeKeys has the program ask with the keys a command names, before anything
// of it is run for that. What a driver is told once is told it for its whole
// life.
func (c *Conn) takeKeys(members map[string]json.RawMessage) error {
	var named, had []string
	_ = json.Unmarshal(members["keys"], &named)
	for _, k := range c.Keys() {
		had = append(had, k.Provider)
	}
	if slices.Equal(named, had) {
		return nil
	}
	if len(had) > 0 || c.program == nil || c.program.KeyEnv == nil {
		return Fail(2, WhyBroken, "keys the program is not given so")
	}
	relay, err := keyrelay.Listen(named, &toHolder{c}, keyrelay.Bounds{
		Request: MaxRequestBytes, Piece: MaxDataBytes, Requests: MaxRequests, Headers: HeadersFit})
	if err != nil {
		return Fail(1, WhyUnrunnable, "nowhere to ask a provider from: "+err.Error())
	}
	env, err := c.program.KeyEnv(relay.Keys())
	if err != nil {
		relay.Close()
		return Fail(2, WhyBroken, err.Error())
	}
	c.relay.Store(relay)
	c.Env = append(slices.Clone(c.Env), env...)
	return nil
}

// closeKeys lets go of every request: nothing of one is written after.
func (c *Conn) closeKeys() {
	c.writing.Lock()
	c.keysOver = true
	c.writing.Unlock()
	if relay := c.relay.Load(); relay != nil {
		relay.Close()
	}
}

// commands hands each line of `in` to the loop, but for what is about a
// request, which the relay takes at once. One it does not take goes to the
// loop too, which ends on it.
func (c *Conn) commands(in io.Reader, loop chan<- []byte) {
	lines := make(chan []byte)
	go readLines(in, MaxLineBytes, lines)
	defer func() {
		c.BeginClose()
		close(loop)
	}()
	for line := range lines {
		if relay := c.relay.Load(); relay == nil || line == nil || !c.relays(relay, line) {
			select {
			case loop <- line:
			case <-c.closing:
				return
			}
		}
	}
}

// relays says whether a line was one the relay took.
func (c *Conn) relays(relay *keyrelay.Relay, line []byte) bool {
	var of struct {
		T string `json:"t"`
	}
	if json.Unmarshal(line, &of) != nil || !relayed[of.T] {
		return false
	}
	t, members, err := ReadLine(line, Commands)
	if err != nil {
		return false
	}
	id := Str(members, "id")
	switch t {
	case "more":
		var bytes uint64
		_ = json.Unmarshal(members["bytes"], &bytes)
		err = relay.More(id, int(min(bytes, MaxRequestBytes)))
	case "response":
		var status int
		var headers []keyrelay.Header
		_ = json.Unmarshal(members["status"], &status)
		_ = json.Unmarshal(members["headers"], &headers)
		err = relay.Response(id, status, headers)
	case "body":
		data, _ := base64.StdEncoding.DecodeString(Str(members, "data"))
		err = relay.Body(id, data)
	case "over":
		err = relay.Over(id, Str(members, "why"))
	}
	return err == nil
}

// toHolder writes what is said of a request, from whichever goroutine is at it.
type toHolder struct{ c *Conn }

func (a *toHolder) write(e *Event) error {
	line, err := EncodeEvent(e)
	if err != nil {
		return err
	}
	a.c.writing.Lock()
	defer a.c.writing.Unlock()
	if a.c.keysOver {
		return io.ErrClosedPipe
	}
	_, err = a.c.out.Write(append(line, '\n'))
	return err
}

func (a *toHolder) Request(r keyrelay.Request) error {
	return a.write(NewEvent("request").Set("id", r.ID).Set("provider", r.Provider).Set("method", r.Method).
		Set("path", r.Path).Set("headers", r.Headers).Set("bytes", r.Bytes))
}

func (a *toHolder) Body(id string, data []byte) error {
	return a.write(NewEvent("body").Set("id", id).Set("data", base64.StdEncoding.EncodeToString(data)))
}

func (a *toHolder) More(id string, bytes int) error {
	return a.write(NewEvent("more").Set("id", id).Set("bytes", bytes))
}

func (a *toHolder) Dropped(id string) error { return a.write(NewEvent("dropped").Set("id", id)) }

// outranked asks a program that uses a sign-in of its own before any key
// whether it has one. A key beside it would be one the person thinks is used
// and is not, so nothing is run with it.
func (c *Conn) outranked(version string, stop <-chan struct{}) (bool, error) {
	if len(c.Keys()) == 0 || c.program.SignedIn == nil {
		return false, nil
	}
	return c.program.SignedIn(&Probe{c, version, c.home, stop})
}

// ownSignIn are the driver's words for one that has.
func (c *Conn) ownSignIn() string {
	return fmt.Sprintf("%s is signed in, and uses that before the key you gave it. Sign it out at its terminal, or take the key off the program.", c.program.Title)
}
