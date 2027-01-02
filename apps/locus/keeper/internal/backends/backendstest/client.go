// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package backendstest is a client of the backends wire for tests, one home's,
// signing as a home signs (crates/opus/src/locus/backends): control messages
// under the control key, session messages and closes under their owner
// version's key; and of its teller, which seals a sync's environment to the key
// the service's hello named.
package backendstest

import (
	"bytes"
	"cmp"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"sync/atomic"
	"testing"
	"time"

	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/recipient"
	"github.com/cyfr/locus/keeper/internal/wire/recipient/recipienttest"
)

var (
	ownerFields = []macenvelope.Field{
		{Name: "athanor", Type: macenvelope.String}, {Name: "server", Type: macenvelope.String},
		{Name: "generation", Type: macenvelope.Integer}, {Name: "epoch", Type: macenvelope.Integer},
	}
	homeField      = macenvelope.Field{Name: "home", Type: macenvelope.String}
	invokeEnvelope = macenvelope.Envelope{Prefix: lb.Label, Kind: "invoke", Fields: []macenvelope.Field{
		homeField, ownerFields[0], ownerFields[1], {Name: "generation", Type: macenvelope.Integer, Header: "gen"}, ownerFields[3],
		{Name: "boot", Type: macenvelope.String}, {Name: "ts", Type: macenvelope.Integer}, {Name: "nonce", Type: macenvelope.String},
	}}
	controlEnvelope = macenvelope.Envelope{Prefix: lb.Label, Kind: "control", Fields: []macenvelope.Field{
		homeField, {Name: "generation", Type: macenvelope.Integer, Header: "gen"}, {Name: "seq", Type: macenvelope.Integer},
		{Name: "cyfr_boot", Type: macenvelope.String}, {Name: "boot", Type: macenvelope.String}, {Name: "ts", Type: macenvelope.Integer},
	}}
)

// Client speaks to one backends service at Base, as generation G of the CYFR of
// Home whose boot is CyfrBoot, its instants from Now (Unix ms). Root is what the
// service is given of the home (locushomes.RoleKey of backends).
type Client struct {
	// Speaks is the version of the wire the home writes, lb.Version where it is 0.
	Speaks int
	Home   string
	Root   macenvelope.Key
	Base   string
	// HTTP is what asks there, http.DefaultClient where it is nil.
	HTTP     *http.Client
	G        uint64
	CyfrBoot string
	Boot     string // the service's, once a hello named it
	// Reads is who the service's environments are sealed to, as its hello says.
	Reads lb.Recipient
	Now   func() int64

	seq   atomic.Uint64
	nonce atomic.Uint64
}

// Answer is a request's answer.
type Answer struct {
	Status int
	Body   map[string]any
	Raw    string
	Boot   string
}

// Code is the refusal an answer carries, "" for none.
func (a Answer) Code() string {
	code, _ := a.Body["error"].(string)
	return code
}

func (c *Client) now() int64 {
	if c.Now != nil {
		return c.Now()
	}
	return time.Now().UnixMilli()
}

// Post sends body under header on route, as it was signed.
func (c *Client) Post(t testing.TB, route, header string, body []byte) Answer {
	t.Helper()
	req, err := http.NewRequest(http.MethodPost, c.Base+route, bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set(macenvelope.AuthHeader, header)
	client := c.HTTP
	if client == nil {
		client = http.DefaultClient
	}
	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("%s: %v", route, err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(resp.Body)
	a := Answer{Status: resp.StatusCode, Raw: string(raw), Boot: resp.Header.Get(lb.BootHeader)}
	_ = json.Unmarshal(raw, &a.Body)
	return a
}

// draws has a message that is answered with what is said of a VM carry a nonce, one
// of its own where its caller gave none.
func draws(members map[string]any) {
	if typ := members["type"]; members["nonce"] == nil && (typ == "open" || typ == "status") {
		members["nonce"] = fmt.Sprintf("%032x", drawn.Add(1))
	}
}

var drawn atomic.Uint64

// Control signs and sends a control message of type typ with members,
// under the service's boot, or "-" for a hello.
func (c *Client) Control(t testing.TB, typ string, members map[string]any) Answer {
	t.Helper()
	members["version"], members["type"] = cmp.Or(c.Speaks, lb.Version), typ
	draws(members)
	body, err := json.Marshal(members)
	if err != nil {
		t.Fatal(err)
	}
	boot := c.Boot
	if typ == "hello" {
		boot = "-"
	}
	m := macenvelope.Message{"home": c.Home, "generation": c.G, "seq": c.seq.Add(1), "cyfr_boot": c.CyfrBoot, "boot": boot, "ts": uint64(c.now())}
	header, err := controlEnvelope.Header(lb.NewKeys(c.Root).Control(), m, body)
	if err != nil {
		t.Fatal(err)
	}
	return c.Post(t, lb.ControlRoute, header, body)
}

// Hello says hello and takes the service's boot, and the key it reads by.
func (c *Client) Hello(t testing.TB) Answer {
	t.Helper()
	a := c.Control(t, "hello", map[string]any{"g": c.G, "cyfr_boot": c.CyfrBoot})
	if boot, ok := a.Body["boot"].(string); ok {
		c.Boot = boot
		reads, _ := a.Body["recipient"].(map[string]any)
		text := func(name string) string { s, _ := reads[name].(string); return s }
		c.Reads = lb.Recipient{PublicKey: text("public_key"), Service: text("service"), Signature: text("signature")}
	}
	return a
}

// Owner is an owner version of this client's generation.
func (c *Client) Owner(athanor, server string, e uint64) lb.Owner {
	return lb.Owner{Athanor: athanor, Server: server, Generation: c.G, Epoch: e}
}

// Sync syncs o with programs, each a program's members, its environment
// env sealed to o and the service's boot.
func (c *Client) Sync(t testing.TB, o lb.Owner, leaseMs, idleMs uint64, programs []map[string]any, env map[string]map[string]string) Answer {
	t.Helper()
	plain, err := json.Marshal(env)
	if err != nil {
		t.Fatal(err)
	}
	sealed := recipienttest.Seal(t, c.Reads.PublicKey, recipienttest.Session, recipienttest.Context(recipient.Environment{Home: c.Home,
		Athanor: o.Athanor, Server: o.Server, Generation: o.Generation, Epoch: o.Epoch, Service: c.Reads.Service, Boot: c.Boot}), plain)
	return c.Control(t, "sync", map[string]any{"owner": map[string]any{"athanor": o.Athanor, "server": o.Server},
		"e": o.Epoch, "lease_ms": leaseMs, "idle_ms": idleMs, "programs": programs,
		"sealed": map[string]any{"enc": sealed.Enc, "ciphertext": sealed.Ciphertext}})
}

// Session signs and sends a session message of type typ of o with members.
func (c *Client) Session(t testing.TB, o lb.Owner, typ string, members map[string]any) Answer {
	t.Helper()
	members["type"] = typ
	return c.invoke(t, lb.SessionRoute, o, members)
}

// Close signs and sends a close of o naming members (program, home_id,
// key, mode, lifetime).
func (c *Client) Close(t testing.TB, o lb.Owner, members map[string]any) Answer {
	t.Helper()
	return c.invoke(t, lb.CloseRoute, o, members)
}

func (c *Client) invoke(t testing.TB, route string, o lb.Owner, members map[string]any) Answer {
	t.Helper()
	header, body := c.Signed(t, o, members)
	return c.Post(t, route, header, body)
}

// Signed is a session message's or a close's header and body, members
// signed now under o's key with a nonce of its own, for Post to send.
func (c *Client) Signed(t testing.TB, o lb.Owner, members map[string]any) (string, []byte) {
	t.Helper()
	members["version"], members["e"] = lb.Version, o.Epoch
	members["owner"] = map[string]any{"athanor": o.Athanor, "server": o.Server}
	draws(members)
	body, err := json.Marshal(members)
	if err != nil {
		t.Fatal(err)
	}
	key, err := lb.NewKeys(c.Root).Owner(o)
	if err != nil {
		t.Fatal(err)
	}
	m := macenvelope.Message{"home": c.Home, "athanor": o.Athanor, "server": o.Server, "generation": o.Generation, "epoch": o.Epoch,
		"boot": c.Boot, "ts": uint64(c.now()), "nonce": "n" + strconv.FormatUint(c.nonce.Add(1), 10)}
	header, err := invokeEnvelope.Header(key, m, body)
	if err != nil {
		t.Fatal(err)
	}
	return header, body
}

// Lifetime is the n-th lifetime of this client for the service's boot.
func (c *Client) Lifetime(n int) string {
	sum := sha256.Sum256([]byte(c.Boot))
	return "lt_" + hex.EncodeToString(sum[:])[:32] + "_" + fmt.Sprintf("%032x", n)
}
