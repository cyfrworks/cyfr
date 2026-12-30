// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package place

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io/fs"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

func TestAHomeIsPlacedWhereThereIsMostRoom(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 3)
	asks := a.opened(home)
	asks.is("before any node said what it has", asks.place(question{}), unavailable, nil)
	a.sees()
	asks.is("three with room", asks.place(question{}), placed, k[2])
	if k[0].knows(home)+k[1].knows(home) != "" {
		t.Error("it is known where it is not")
	}
	// What was promised counts as gone, and what somebody else took does.
	k[2].gauge.is(func(m *Measured) { m.Available = 20 * gib })
	asks.place(question{memory: 6 * gib})
	a.sees()
	asks.is("the last has less left than the second", asks.place(question{}), placed, k[1])
	k[0].gauge.is(func(m *Measured) { m.Available = 0 })
	for what, change := range map[string]func(*Measured){
		"has no KVM":            func(m *Measured) { m.KVM = false },
		"has little memory":     func(m *Measured) { m.Available = gib - 1 },
		"has too few of them":   func(m *Measured) { m.Processors = 1 },
		"is not to be measured": nil,
	} {
		was := k[1].gauge.has
		if change == nil {
			k[1].gauge.fails = errors.New("the machine does not say")
			a.clock.goes(FreshFor + time.Second)
		} else {
			k[1].gauge.is(change)
		}
		a.sees()
		asks.is("the second "+what, asks.place(question{processors: 2}), placed, k[2])
		k[1].gauge.has, k[1].gauge.fails = was, nil
	}
	a.sees()
	asks.is("more than any has", asks.place(question{memory: 1 << 40}), full, nil)
	asks.is("more of them than any has", asks.place(question{processors: 9}), full, nil)
	if strings.Contains(a.log.String(), "h_1") || strings.Contains(k[2].log.String(), "h_1") {
		t.Error("what a home calls what it asks for is written down")
	}
}

// A node may have less by the time it is asked than it said: it has the last word, and
// then the next one is asked.
func TestANodeThatFilledUpMeanwhileIsPassedOver(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 2)
	a.sees()
	k[1].gauge.is(func(m *Measured) { m.Available = 0 })
	asks := a.opened(home)
	asks.is("the fuller filled up", asks.place(question{}), placed, k[0])
	if k[1].knows(home) != "" {
		t.Error("it is known where there was no room")
	}
	k[0].gauge.is(func(m *Measured) { m.Available = 0 })
	asks.is("both did", asks.place(question{}), full, nil)
	// What one home is promised another does not get.
	k[0].gauge.is(func(m *Measured) { m.Available = 4 * gib })
	k[1].gauge.is(func(m *Measured) { m.KVM = false })
	a.sees()
	asks.is("half of it", asks.place(question{memory: 3 * gib}), placed, k[0])
	next := a.opened(other)
	next.is("as much for another", next.place(question{memory: 3 * gib}), full, nil)
	// It is given back, or runs out.
	asks.is("it is not to come", asks.place(question{releases: true, node: k[0].self, memory: 3 * gib}), released, nil)
	next.is("then", next.place(question{memory: 3 * gib}), placed, k[0])
	asks.is("again", asks.place(question{memory: 3 * gib}), full, nil)
	k[0].clock.goes(promisedFor)
	asks.is("once that is over", asks.place(question{memory: 3 * gib}), placed, k[0])
}

// A person's disk is on one node. Whatever is wrong with that one, no other is taken,
// however much room it has: a new disk would be made there, and the one be lost.
func TestAHomeThatNamesANodeIsPlacedThereOrNowhere(t *testing.T) {
	t.Parallel()
	for what, one := range map[string]struct {
		is    string
		wrong func(a, owner *node)
	}{
		"it is well":                 {placed, func(_, _ *node) {}},
		"nobody trusts it any more":  {unavailable, func(a, owner *node) { must(t, a.Pool.Untrust(t.Context(), owner.self)) }},
		"it trusts this one no more": {unavailable, func(a, owner *node) { must(t, owner.Pool.Untrust(t.Context(), a.self)) }},
		"it is gone":                 {unavailable, func(_, owner *node) { owner.ends() }},
		"it was silent for too long": {unavailable, func(a, owner *node) { a.clock.goes(FreshFor + time.Millisecond); owner.ends(); a.sees() }},
		"it says that it is offline": {unavailable, func(a, owner *node) { says(a, owner, func(n *store.Node) { n.State = store.NodeOffline }) }},
		"it has no KVM any more":     {unavailable, func(a, owner *node) { says(a, owner, func(n *store.Node) { n.KVM = false }) }},
		"it has no room":             {full, func(_, owner *node) { owner.gauge.is(func(m *Measured) { m.Available = 0 }) }},
		"it cannot be measured":      {unavailable, func(_, owner *node) { owner.gauge.fails = errors.New("no") }},
		"it has the home itself":     {unavailable, func(_, owner *node) { owner.has(home) }},
		"its Locus never started":    {unavailable, func(_, owner *node) { must(t, os.Remove(filepath.Join(owner.locus.Folder, "public/locus.json"))) }},
		"its Locus's folder is a link": {unavailable, func(_, owner *node) {
			at := filepath.Join(owner.locus.Folder, "homes")
			must(t, errors.Join(os.Remove(at), os.Symlink(t.TempDir(), at)))
		}},
		"another is at its address": {unavailable, func(a, owner *node) {
			owner.ends()
			impostor := begins(t, "impostor", 64*gib)
			trust(t, a, impostor)
			must(t, a.rows.Dial(owner.self, impostor.dials))
		}},
		"it runs nothing any more": {unavailable, func(_, owner *node) { owner.ends(); owner.gauge = nil; owner.opens() }},
	} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			a := begins(t, "a", 0)
			a.has(home)
			owner, roomy := begins(t, "owner", 16*gib), begins(t, "roomy", 1024*gib)
			trust(t, a, owner)
			trust(t, a, roomy)
			a.sees()
			one.wrong(a, owner)
			asks, at := a.opened(home), (*node)(nil)
			if one.is == placed {
				at = owner
			}
			asks.is(what, asks.place(question{node: owner.self}), one.is, at)
			if roomy.knows(home) != "" || a.credential(home, roomy) != (store.Credential{}) {
				t.Error("it is known at another node than the one with its disk")
			}
		})
	}
	a, _ := pair(t, 1)
	a.sees()
	asks := a.opened(home)
	asks.is("a node that nobody ever heard of", asks.place(question{node: strings.Repeat("0", 32)}), unavailable, nil)
	asks.is("this very node, which runs nothing", asks.place(question{node: a.self}), unavailable, nil)
}

// says has the one know the other as change has it, by a report as late as any.
func says(a, of *node, change func(*store.Node)) {
	a.Helper()
	all, err := a.rows.Nodes()
	must(a.T, err)
	for _, n := range all {
		if n.ID == of.self {
			n.At += 1000
			change(&n)
			if written, err := a.rows.Report(n); err != nil || !written {
				a.Fatal(written, err)
			}
		}
	}
}

// What a node said counts for 15 seconds, by the clock of the one that heard it and
// from before it asked. What time of day it is anywhere has nothing to do with it.
func TestWhatANodeSaidCountsForFifteenSeconds(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	// Its own clock is years ahead.
	k[0].ends()
	k[0].clock.goes(5 * 365 * 24 * time.Hour)
	k[0].opens()
	asks := a.opened(home)
	a.sees()
	asks.is("just now", asks.place(question{}), placed, k[0])
	a.clock.goes(FreshFor - time.Second)
	asks.is("within that", asks.place(question{}), placed, k[0])
	a.clock.goes(time.Second + time.Millisecond)
	asks.is("after it", asks.place(question{}), unavailable, nil)
	asks.is("after it, where the home names it", asks.place(question{node: k[0].self}), unavailable, nil)
	a.sees()
	asks.is("asked again", asks.place(question{}), placed, k[0])
	// It took that long to answer: what it says is as old as the question.
	k[0].gauge.asked = func() { a.clock.goes(FreshFor + time.Millisecond) }
	a.sees()
	k[0].gauge.asked = nil
	asks.is("an answer that was on its way for too long", asks.place(question{}), unavailable, nil)
	// A cyfr-hostd that is started again has heard nothing yet, whatever is written down.
	a.sees()
	a.ends()
	a.opens()
	asks = a.opened(home)
	asks.is("after a restart", asks.place(question{}), unavailable, nil)
	a.sees()
	asks.is("once it has asked", asks.place(question{}), placed, k[0])
}

func TestAReportThatIsOlderThanTheLastDoesNotCount(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	a.sees()
	k[0].runs.epoch--
	a.clock.goes(FreshFor + time.Millisecond)
	a.sees()
	asks := a.opened(home)
	asks.is("of an epoch before", asks.place(question{}), unavailable, nil)
	if !strings.Contains(a.log.String(), "older than it did before") {
		t.Errorf("it wrote down %s", a.log)
	}
	// Started again it is of a later one, also where its hostd.db was put back.
	k[0].ends()
	for _, file := range []string{"hostd.db", "hostd.db-wal", "hostd.db-shm"} {
		if err := os.Remove(filepath.Join(k[0].root, file)); err != nil && !errors.Is(err, fs.ErrNotExist) {
			t.Fatal(err)
		}
	}
	k[0].clock.goes(2 * time.Second)
	k[0].opens()
	must(t, k[0].rows.Trust(a.self, a.key.Public()))
	a.sees()
	asks.is("of the next", asks.place(question{}), placed, k[0])
}

// Whoever is not trusted by the very key that is pinned is told nothing, on either end,
// and that is written down once.
func TestANodeThatIsNotTrustedIsNotHeard(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	stranger := begins(t, "stranger", 1024*gib)
	// It trusts them both, and they do not trust it.
	must(t, errors.Join(stranger.rows.Trust(k[0].self, k[0].key.Public()), stranger.rows.Dial(k[0].self, k[0].dials)))
	for range 3 {
		if err := stranger.Drained(t.Context(), k[0].self); err == nil {
			t.Error("it is heeded")
		}
		if is, err := stranger.asks(t.Context(), k[0].self, asksReport, k[0].self, ask{}); err == nil || is.Report != nil {
			t.Errorf("it is told %+v", is.Report)
		}
	}
	if count := lines(k[0].log.String(), stranger.self); count != 1 {
		t.Errorf("it is written down %d times\n%s", count, k[0].log)
	}
	if is, err := k[0].rows.Drain(); err != nil || is != store.DrainReady {
		t.Errorf("it is %s, %v", is, err)
	}
	// However many of them there are, they do not fill what is written down, and nothing
	// else goes unsaid for them.
	for i := range 3 * mostStrangers {
		k[0].stranger(strings.Repeat("0", 28) + string([]rune("0123456789abcdef")[i>>4&15]) + string([]rune("0123456789abcdef")[i&15]))
	}
	k[0].once("something else", "something else is said")
	if text := k[0].log.String(); lines(text, "does not trust") != mostStrangers || lines(text, "something else is said") != 1 {
		t.Errorf("it wrote down %d of them", lines(text, "does not trust"))
	}
	if nodes, err := k[0].rows.Nodes(); err != nil || len(nodes) != 1 {
		t.Errorf("it knows %+v, %v", nodes, err)
	}
	// One that is not trusted here has no row, whatever is at its address, and one that
	// is another than it is said to be is not heard.
	must(t, a.rows.Dial(k[0].self, stranger.dials))
	a.sees()
	a.sees()
	asks := a.opened(home)
	asks.is("where a stranger answers", asks.place(question{}), unavailable, nil)
	if stranger.knows(home) != "" {
		t.Error("the stranger was told of the home")
	}
	if count := lines(a.log.String(), "a node that this one does not trust"); count != 1 {
		t.Errorf("it is written down %d times\n%s", count, a.log)
	}
}

// Another node that is trusted as well is not the one that is asked: where it has come to
// be at that one's address, it is not told what a home is known by there.
func TestWhatIsForOneNodeIsNotSentToAnother(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 2)
	a.sees()
	must(t, a.rows.Dial(k[0].self, k[1].dials))
	asks := a.opened(home)
	asks.is("the other is there", asks.place(question{node: k[0].self}), unavailable, nil)
	// A question that came to it is one it could not read, which it would say.
	if said := k[1].log.String(); said != "" {
		t.Errorf("it came to the other, which wrote down\n%s", said)
	}
	must(t, a.rows.Dial(k[0].self, k[0].dials))
	asks.is("it is itself again", asks.place(question{node: k[0].self}), placed, k[0])
}

// certified is a node's key as somebody shows it who is not that node.
func certified(t *testing.T, shown ed25519.PublicKey, signer ed25519.PrivateKey) tls.Certificate {
	t.Helper()
	about := &x509.Certificate{SerialNumber: big.NewInt(1), NotAfter: time.Now().Add(time.Hour)}
	text, err := x509.CreateCertificate(nil, about, about, shown, signer)
	must(t, err)
	return tls.Certificate{Certificate: [][]byte{text}, PrivateKey: signer}
}

func TestNobodyIsConnectedWhoDoesNotShowThePinnedKeyByTLS13(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	_, private, err := ed25519.GenerateKey(nil)
	must(t, err)
	well := func() *tls.Config { return a.secured(func(string) error { return nil }) }
	for what, change := range map[string]func(*tls.Config){
		"it is well":     func(*tls.Config) {},
		"no certificate": func(c *tls.Config) { c.Certificates = nil },
		"another key": func(c *tls.Config) {
			c.Certificates = []tls.Certificate{certified(t, private.Public().(ed25519.PublicKey), private)}
		},
		"the node's key, which it has not": func(c *tls.Config) { c.Certificates = []tls.Certificate{certified(t, a.key.Public(), private)} },
		"two of them": func(c *tls.Config) {
			c.Certificates[0].Certificate = append(c.Certificates[0].Certificate, c.Certificates[0].Certificate[0])
		},
		"TLS 1.2":                    func(c *tls.Config) { c.MinVersion, c.MaxVersion = tls.VersionTLS12, tls.VersionTLS12 },
		"to speak of something else": func(c *tls.Config) { c.NextProtos = []string{"h2"} },
		"to speak of nothing":        func(c *tls.Config) { c.NextProtos = nil; c.VerifyConnection = nil },
	} {
		config := well()
		config.Certificates = []tls.Certificate{{Certificate: [][]byte{a.shows.Certificate[0]}, PrivateKey: a.shows.PrivateKey}}
		change(config)
		text, err := a.says(k[0].self, asksReport, k[0].self, ask{Once: "x"})
		must(t, err)
		said := func() error {
			conn, err := tls.Dial("tcp", k[0].dials, config)
			if err != nil {
				return err
			}
			defer conn.Close()
			_ = conn.SetDeadline(time.Now().Add(asksWithin))
			if _, err := conn.Write(append([]byte{0, 0, byte(len(text) >> 8), byte(len(text))}, text...)); err != nil {
				return err
			}
			_, err = conn.Read(make([]byte, 1))
			return err
		}()
		if (said == nil) != (what == "it is well") {
			t.Errorf("%s: %v", what, said)
		}
	}
	// And nothing of a connection is taken up by the next.
	if config := well(); !config.SessionTicketsDisabled || config.ClientSessionCache != nil || config.MinVersion != tls.VersionTLS13 {
		t.Error("a connection may be the one before")
	}
}

// What a node says is for one node, and is heeded once: nobody makes anything of having
// it, not even another node that is trusted.
func TestWhatIsSaidOfACredentialCountsOnceAndForOneNode(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 2)
	b := begins(t, "b", 0)
	trust(t, b, k[0])
	provision := func(to *node, epoch int64, secret string) []byte {
		text, err := a.says(to.self, asksProvision, home, ask{Once: "x", Epoch: epoch, Secret: control.Secret(secret), Memory: gib, Processors: 1})
		must(t, err)
		return text
	}
	first, second := strings.Repeat("01", 32), strings.Repeat("02", 32)
	old := provision(k[0], 7, first)
	// To another node than it is for, and from another than it is by.
	if is, err := a.sent(k[1], old); err == nil {
		t.Errorf("what is for another is answered %+v", is)
	}
	if is, err := b.sent(k[0], old); err == nil {
		t.Errorf("what is another's is answered %+v", is)
	}
	if k[0].knows(home)+k[1].knows(home) != "" {
		t.Fatal("it is known already")
	}
	is := func(what string, text []byte, want string, knows string) {
		t.Helper()
		got, err := a.sent(k[0], text)
		if err != nil || got.Is != want || k[0].knows(home) != knows {
			t.Errorf("%s: it is %+v, %v, and is known by %q", what, got, err, k[0].knows(home))
		}
	}
	is("the first time", old, done, first)
	is("again", old, behind, first)
	is("a later one", provision(k[0], 8, second), done, second)
	is("the one before", old, behind, second)
	is("another of the same", provision(k[0], 8, first), behind, second)
	k[0].ends()
	k[0].opens()
	is("the one before, after a restart", old, behind, second)
	revoke := func(epoch int64) []byte {
		text, err := a.says(k[0].self, asksRevoke, home, ask{Once: "x", Epoch: epoch})
		must(t, err)
		return text
	}
	is("an end that is old", revoke(8), behind, second)
	is("an end", revoke(9), done, "")
	is("the one before that", provision(k[0], 8, second), behind, "")
	is("the first", old, behind, "")
	k[0].ends()
	k[0].opens()
	is("the first, after a restart", old, behind, "")
	is("a new one", provision(k[0], 10, first), done, first)
	// What is no credential is not heeded, and takes no epoch.
	for _, secret := range []string{"", "00", strings.Repeat("AB", 32)} {
		is("a credential "+secret, provision(k[0], 11, secret), failed, first)
	}
	is("one that is", provision(k[0], 11, second), done, second)
	text, err := a.says(k[0].self, asksProvision, "../../../etc/cron", ask{Once: "x", Epoch: 20, Secret: control.Secret(first), Memory: 1, Processors: 1})
	must(t, err)
	is("a home that is a path", text, failed, second)
}

// What a node answers is to the question it was asked, and signed by it.
func TestAnAnswerToAnotherQuestionIsNone(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	k[0].ends()
	listener, err := net.Listen("tcp", k[0].dials)
	must(t, err)
	defer listener.Close()
	k[0].opensRows()
	var replying func(question []byte) []byte
	go func() {
		for {
			raw, err := listener.Accept()
			if err != nil {
				return
			}
			conn := tls.Server(raw, k[0].secured(func(string) error { return nil }))
			length := make([]byte, 4)
			if _, err := conn.Read(length); err == nil {
				text := make([]byte, int(length[2])<<8|int(length[3]))
				_, _ = conn.Read(text)
				said := replying(text)
				_, _ = conn.Write(append([]byte{0, 0, byte(len(said) >> 8), byte(len(said))}, said...))
			}
			_ = conn.Close()
		}
	}()
	says := func(by *node, to, kind string, is reply) []byte {
		text, err := by.says(to, kind, k[0].self, is)
		must(t, err)
		return text
	}
	drained := func(asked string) reply {
		return reply{Asked: asked, Is: done, Report: &report{State: store.NodeDraining, Epoch: 1, At: 1}}
	}
	for what, one := range map[string]func([]byte) []byte{
		"it is well":          func(q []byte) []byte { return says(k[0], a.self, answers(asksDrained), drained(digest(q))) },
		"to another question": func([]byte) []byte { return says(k[0], a.self, answers(asksDrained), drained(digest([]byte("old")))) },
		"of another kind":     func(q []byte) []byte { return says(k[0], a.self, answers(asksReport), drained(digest(q))) },
		"to another node":     func(q []byte) []byte { return says(k[0], k[0].self, answers(asksDrained), drained(digest(q))) },
		"by the one who asks": func(q []byte) []byte { return says(a, a.self, answers(asksDrained), drained(digest(q))) },
		"the question":        func(q []byte) []byte { return q },
		"nothing":             func([]byte) []byte { return nil },
		"a bit is another": func(q []byte) []byte {
			t := says(k[0], a.self, answers(asksDrained), drained(digest(q)))
			t[len(t)/2] ^= 1
			return t
		},
		"it does not drain": func(q []byte) []byte {
			is := drained(digest(q))
			is.Report.State = store.NodeReady
			return says(k[0], a.self, answers(asksDrained), is)
		},
		"it says nothing more": func(q []byte) []byte {
			return says(k[0], a.self, answers(asksDrained), reply{Asked: digest(q), Is: done})
		},
		"it keeps a disk": func(q []byte) []byte {
			is := drained(digest(q))
			is.Report.KeptDisks = 1
			return says(k[0], a.self, answers(asksDrained), is)
		},
	} {
		replying = one
		if err := a.Drained(t.Context(), k[0].self); (err == nil) != (what == "it is well") {
			t.Errorf("%s: %v", what, err)
		}
	}
}

func TestTheCredentialIsInOneFileAndNowhereElse(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	a.sees()
	at := filepath.Join(k[0].locus.Folder, "homes", home+".json")
	// Whatever somebody has put there is not written through.
	elsewhere := filepath.Join(t.TempDir(), "victim")
	must(t, errors.Join(os.WriteFile(elsewhere, []byte("as it was"), 0o600), os.Symlink(elsewhere, at), os.Symlink(elsewhere, at+".new")))
	asks := a.opened(home)
	got := asks.place(question{})
	asks.is("a place", got, placed, k[0])
	about, err := os.Lstat(at)
	must(t, err)
	if about.Mode() != 0o400 {
		t.Errorf("it has mode %v", about.Mode())
	}
	if text, err := os.ReadFile(elsewhere); err != nil || string(text) != "as it was" {
		t.Errorf("it was written elsewhere: %s, %v", text, err)
	}
	// As the Locus reads it.
	if text, err := os.ReadFile(at); err != nil || string(text) != `{"memory_bytes":null,"processors":null,"secret":"`+got.Credential+`","v":1}` {
		t.Errorf("it is %s, %v", text, err)
	}
	// The same for all of the home there, and another for the next home.
	again, next := asks.place(question{}), a.opened(other)
	if of := next.place(question{}); again.Credential != got.Credential || of.Credential == got.Credential || of.Credential == "" {
		t.Error("two homes have one, or one has two")
	}
	for _, n := range []*node{a, k[0]} {
		if strings.Contains(n.log.String(), got.Credential) {
			t.Errorf("it is written down by %s", n.name)
		}
		n.ends()
		text, err := os.ReadFile(filepath.Join(n.root, "hostd.db"))
		must(t, err)
		if bytes.Contains(text, []byte(got.Credential)) || bytes.Contains(text, []byte("h_1")) {
			t.Errorf("it is in the hostd.db of %s", n.name)
		}
	}
}

// Nothing of a home is let go of at one node before it is known at the next, and all of
// it is after that.
func TestAHomeIsKnownAtTheNextNodeBeforeItLeavesTheLast(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 2)
	a.sees()
	asks := a.opened(home)
	asks.is("the first place", asks.place(question{node: k[0].self}), placed, k[0])
	first := k[0].knows(home)
	seen := ""
	k[1].gauge.asked = func() { seen = k[0].knows(home) }
	asks.is("another", asks.place(question{leaves: k[0].self}), placed, k[1])
	k[1].gauge.asked = nil
	if seen != first {
		t.Error("it had left already while the next was asked")
	}
	if is := a.credential(home, k[0]); !is.Live {
		t.Errorf("it is written down as gone before it is: %+v", is)
	}
	a.settle(t.Context())
	if k[0].knows(home) != "" || k[1].knows(home) == "" || a.credential(home, k[0]).Live || k[0].credential(home, k[0]).Live {
		t.Error("it did not leave, or left the next")
	}
	// Where no other takes it, it stays where it is.
	k[0].gauge.is(func(m *Measured) { m.Available = 0 })
	asks.is("nowhere to go", asks.place(question{leaves: k[1].self}), full, nil)
	k[0].ends()
	asks.is("nobody to ask", asks.place(question{leaves: k[1].self}), unavailable, nil)
	a.settle(t.Context())
	if k[1].knows(home) == "" {
		t.Error("it left, and has nowhere to be")
	}
}

// Once a home has closed no other node knows it, whatever was in the way.
func TestAHomeThatHasClosedIsKnownNowhere(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 2)
	a.sees()
	asks, next := a.opened(home), a.opened(other)
	for _, at := range k {
		asks.is("a place", asks.place(question{node: at.self}), placed, at)
	}
	next.is("another home's", next.place(question{node: k[0].self}), placed, k[0])
	asks.is("nothing of it is there any more", asks.place(question{releases: true, node: k[0].self, last: true}), released, nil)
	a.settle(t.Context())
	if k[0].knows(home) != "" || k[1].knows(home) == "" {
		t.Error("it is known where it left, or not where it is")
	}
	k[1].ends()
	a.over(asks.opening)
	a.settle(t.Context())
	a.settle(t.Context())
	if !a.credential(home, k[1]).Live || lines(a.log.String(), "told so again") != 1 {
		t.Errorf("it is taken for gone, or that is not said once:\n%s", a.log)
	}
	// It is told so by the next cyfr-hostd as well, and by an epoch after all before.
	a.ends()
	a.opens()
	k[1].opens()
	a.settle(t.Context())
	if k[1].knows(home) != "" || a.credential(home, k[1]).Live {
		t.Error("it is known still")
	}
	// The other home's opening is over with the process that had it.
	if k[0].knows(other) != "" {
		t.Error("what a cyfr-hostd before this one had is known still")
	}
	a.sees()
	asks = a.opened(home)
	asks.is("the next opening", asks.place(question{node: k[1].self}), placed, k[1])
}

// That a node is trusted where virtual machines run has it say nothing of a home that is
// another's: what the home keeps there would be that node's then. It is so while the home
// is open and once it has closed, whatever that node has written down.
func TestNoOtherNodeSaysWhatAHomeIsKnownBy(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	c := begins(t, "c", 0)
	trust(t, c, k[0])
	c.has(home)
	a.sees()
	c.sees()
	asks, takes := a.opened(home), c.opened(home)
	asks.is("whose it is", asks.place(question{}), placed, k[0])
	k[0].keeps(home, 1)
	now := k[0].knows(home)
	tries := func(when string) {
		t.Helper()
		before := k[0].credential(home, k[0])
		for _, q := range []question{{}, {node: k[0].self}} {
			takes.is(when+", for another", takes.place(q), unavailable, nil)
		}
		for _, kind := range []string{asksProvision, asksReserve, asksRevoke, asksRelease} {
			for _, epoch := range []int64{before.Epoch, before.Epoch + 1, 1 << 40} {
				text, err := c.says(k[0].self, kind, home, ask{Once: "x", Epoch: epoch, Secret: control.Secret(strings.Repeat("0c", 32)), Memory: gib, Processors: 1})
				must(t, err)
				is, err := c.sent(k[0], text)
				if err != nil || is.Is == done && kind != asksRevoke || is.Host != "" {
					t.Errorf("%s, %s of %d: %+v, %v", when, kind, epoch, is, err)
				}
			}
		}
		c.over(takes.opening)
		c.settle(t.Context())
		if c.credential(home, k[0]).Live {
			t.Errorf("%s: it goes on asking", when)
		}
		if k[0].knows(home) != now || k[0].credential(home, k[0]) != before {
			t.Errorf("%s: it is known by %q, of %+v", when, k[0].knows(home), k[0].credential(home, k[0]))
		}
	}
	tries("while it is open")
	if all, _, _ := k[0].runs.reserved(""); all != gib {
		t.Errorf("%d bytes are held", all)
	}
	a.over(asks.opening)
	a.settle(t.Context())
	now = ""
	tries("once it has closed")
	k[0].ends()
	k[0].opens()
	tries("after a restart")
	must(t, k[0].Pool.Untrust(t.Context(), a.self))
	tries("once its node is not trusted")
	must(t, k[0].rows.Trust(a.self, a.key.Public()))
	asks = a.opened(home)
	a.sees()
	asks.is("whose it is, again", asks.place(question{node: k[0].self}), placed, k[0])
}

// What is kept for a home that is known by nobody's word is nobody's to have.
func TestWhatIsKeptForNobodyIsGivenToNobody(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	a.sees()
	k[0].keeps(home, 1)
	asks := a.opened(home)
	asks.is("a disk is there", asks.place(question{node: k[0].self}), unavailable, nil)
	a.settle(t.Context())
	asks.is("once more", asks.place(question{node: k[0].self}), unavailable, nil)
	if got := k[0].credential(home, k[0]); got != (store.Credential{}) {
		t.Errorf("it is written down as %+v", got)
	}
	k[0].keeps(home, 0)
	asks.is("nothing is there", asks.place(question{node: k[0].self}), placed, k[0])
}

// The node that has the home by now is one that runs virtual machines: it is known there
// by its own, which no other node gives or takes.
func TestAHomeThatCameToTheNodeItWasPlacedOnIsItsOwn(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	a.sees()
	asks := a.opened(home)
	asks.is("where it was", asks.place(question{}), placed, k[0])
	k[0].has(home)
	mine := k[0].locus.Admit(store.Home{ID: home})
	asks.is("where it is", asks.place(question{node: k[0].self}), unavailable, nil)
	a.over(asks.opening)
	a.settle(t.Context())
	if k[0].knows(home) != string(mine.Secret) || k[0].credential(home, k[0]).Live || a.credential(home, k[0]).Live {
		t.Error("what a home is known by on its own node was taken away by another, or is tried still")
	}
}

// Where hostd.db was put back, this node counts on from what the other one heard.
func TestANodeThatWasPutBackIsHeededAgain(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	a.sees()
	asks := a.opened(home)
	for range 5 {
		asks.is("a place", asks.place(question{}), placed, k[0])
	}
	last := k[0].credential(home, k[0]).Epoch
	a.ends()
	must(t, os.Remove(filepath.Join(a.root, "hostd.db")))
	a.opens()
	a.has(home)
	trust(t, a, k[0])
	a.sees()
	asks = a.opened(home)
	asks.is("put back", asks.place(question{}), placed, k[0])
	if is := k[0].credential(home, k[0]); is.Epoch <= last || is.Epoch != a.credential(home, k[0]).Epoch {
		t.Errorf("it is of %d, after %d", is.Epoch, last)
	}
}

func TestANodeThatIsTrustedNoMoreHasNoHomeHere(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	b := begins(t, "b", 0)
	trust(t, b, k[0])
	b.has(other)
	a.sees()
	b.sees()
	asks, next := a.opened(home), b.opened(other)
	asks.is("one's", asks.place(question{}), placed, k[0])
	next.is("another's", next.place(question{}), placed, k[0])
	must(t, k[0].Pool.Untrust(t.Context(), a.self))
	if k[0].knows(home) != "" || k[0].knows(other) == "" || k[0].credential(home, k[0]).Live {
		t.Error("its home is known still, or another's is not")
	}
	if err := k[0].Pool.Untrust(t.Context(), a.self); !errors.Is(err, store.ErrUntrusted) {
		t.Errorf("it went twice: %v", err)
	}
	// The other way around, nothing is owed to a node that is gone for good.
	must(t, b.Pool.Untrust(t.Context(), k[0].self))
	b.over(next.opening)
	if b.credential(other, k[0]).Live {
		t.Error("it is owed to a node that nobody asks")
	}
}

// What cannot be taken from the Locus is said home by home, and all else is done: the
// command goes on with it when it is typed again, though the node is trusted no more.
func TestANodeIsTrustedNoMoreUntilAllOfItIsGone(t *testing.T) {
	t.Parallel()
	const another, third = "bcdefghijklmnopq", "cdefghijklmnopqr"
	k, a, b := begins(t, "k", 32*gib), begins(t, "a", 32*gib), begins(t, "b", 0)
	trust(t, a, k)
	trust(t, b, k)
	k.has(third)
	a.has(home, other)
	b.has(another)
	for _, one := range []*node{k, a, b} {
		one.sees()
	}
	for _, one := range []struct {
		of   *node
		home string
	}{{a, home}, {a, other}, {b, another}} {
		asks := one.of.opened(one.home)
		asks.is(one.home, asks.place(question{node: k.self}), placed, k)
	}
	own := k.opened(third)
	a.speaks(whose("a", "a"))
	if got := own.place(question{node: a.self}); got.Is != placed || !strings.Contains(k.lociOf(third), "loc_a") {
		t.Fatalf("its own is told %+v, and its teller knows %q", got, k.lociOf(third))
	}
	mends := k.stuck(home)
	for range 2 {
		var left *Left
		if err := k.Pool.Untrust(t.Context(), a.self); !errors.As(err, &left) || !slices.Equal(left.Homes, []string{home}) || !strings.Contains(err.Error(), home+" (") {
			t.Fatalf("it is answered %v", err)
		}
		if _, err := k.rows.Trusted(a.self); !errors.Is(err, store.ErrUntrusted) {
			t.Errorf("it is trusted: %v", err)
		}
		if k.knows(other) != "" || k.knows(another) == "" {
			t.Error("the other of its homes is known still, or another node's is not")
		}
		if is := k.lociOf(third); strings.Contains(is, "loc_a") || k.at(seat{third, a.self}) != nil {
			t.Errorf("a home of this node's own is there still: %s", is)
		}
	}
	mends()
	must(t, k.Pool.Untrust(t.Context(), a.self))
	if k.knows(home) != "" || k.knows(another) == "" {
		t.Error("its home is known still, or another node's is not")
	}
	for _, folder := range []string{"there", "gone"} {
		if folder == "gone" {
			must(t, os.RemoveAll(filepath.Join(k.locus.Folder, "homes")))
		}
		if err := k.Pool.Untrust(t.Context(), a.self); !errors.Is(err, store.ErrUntrusted) {
			t.Errorf("once nothing is left, with the Locus's folder %s, it is answered %v", folder, err)
		}
	}
}

// A node that has homes and runs virtual machines places them on itself as well, by the
// credential that each has for its opening.
func TestAHomeMayBePlacedOnItsOwnNode(t *testing.T) {
	t.Parallel()
	a := begins(t, "a", 64*gib)
	a.has(home, other)
	asks := a.opened(home)
	asks.is("one that has no Locus by its opening", asks.place(question{}), unavailable, nil)
	mine := a.locus.Admit(store.Home{ID: home})
	for _, q := range []question{{}, {node: a.self}} {
		got := asks.place(q)
		if asks.is("on its own", got, placed, a); got.Credential != string(mine.Secret) || got.Address != mine.Address || got.Identities != whom {
			t.Errorf("it is told %+v, and by its description %+v", got, mine)
		}
	}
	asks.is("more than one home may have", asks.place(question{memory: 31 * gib}), full, nil)
	asks.is("it is not to come", asks.place(question{releases: true, node: a.self, memory: gib}), released, nil)
	asks.is("nor the other", asks.place(question{releases: true, node: a.self, memory: gib, last: true}), released, nil)
	asks.is("then", asks.place(question{memory: 31 * gib}), placed, a)
	if a.knows(home) != string(mine.Secret) || a.credential(home, a) != (store.Credential{}) {
		t.Error("what its opening has is another by now")
	}
	k := begins(t, "k", 128*gib)
	trust(t, a, k)
	a.sees()
	asks.is("where another has more", asks.place(question{}), placed, k)
}

func TestANodeThatDrainsHasNothingNewComeToIt(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 2)
	a.sees()
	asks := a.opened(home)
	asks.is("before it drains", asks.place(question{node: k[1].self}), placed, k[1])
	k[1].keeps(home, 1)
	must(t, k[1].Drain(t.Context(), true))
	// By what it said last it is ready still: it has the last word.
	asks.is("a place", asks.place(question{}), placed, k[0])
	a.sees()
	if nodes, err := a.rows.Nodes(); err != nil || !func() bool {
		for _, n := range nodes {
			if n.ID == k[1].self {
				return n.State == store.NodeDraining
			}
		}
		return false
	}() {
		t.Errorf("it is not known to drain: %v", err)
	}
	k[0].gauge.is(func(m *Measured) { m.Available = 0 })
	a.sees()
	asks.is("where it alone has room", asks.place(question{}), full, nil)
	asks.is("where the disk is", asks.place(question{node: k[1].self}), placed, k[1])
	next := a.opened(other)
	next.is("where another home names it and keeps nothing there", next.place(question{node: k[1].self}), unavailable, nil)
	// It drains after a restart too, until it is told otherwise.
	k[1].ends()
	k[1].opens()
	next.is("after a restart", next.place(question{node: k[1].self}), unavailable, nil)
	must(t, k[1].Drain(t.Context(), false))
	a.sees()
	next.is("drained no more", next.place(question{}), placed, k[1])
	if err := a.Drain(t.Context(), true); !errors.Is(err, errRunsNone) {
		t.Errorf("a node that runs nothing drains: %v", err)
	}
}

// A machine is taken away on its own word alone, and it says so only once nothing of
// anybody's is on it, and nothing can come.
func TestANodeSaysThatItIsDrainedOnlyWhenItIs(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	n := k[0]
	own := store.Home{ID: "qrstuvwxyz234567"}
	n.has(own.ID)
	a.sees()
	refused := func(what, why string) {
		t.Helper()
		if err := n.Drained(t.Context(), n.self); err == nil || !strings.Contains(err.Error(), why) {
			t.Errorf("%s: %v", what, err)
		}
		if err := a.Drained(t.Context(), n.self); err == nil {
			t.Errorf("%s: another node takes it for drained", what)
		}
	}
	// Whatever is in the way, a home of another node is known as it was.
	stays := func(what string) {
		t.Helper()
		if n.knows(home) == "" || !n.credential(home, n).Live {
			t.Errorf("%s: another node's home was let go of", what)
		}
	}
	refused("nobody drains it", "is not draining")
	asks := a.opened(home)
	asks.is("a place", asks.place(question{}), placed, n)
	must(t, n.Drain(t.Context(), true))
	refused("room is promised", "bytes are promised")
	stays("room is promised")
	n.clock.goes(promisedFor)
	for why, change := range map[string]func(*Measured, int64){
		"virtual machines run": func(m *Measured, is int64) { m.Active = is },
		"are asleep":           func(m *Measured, is int64) { m.Hibernated = is },
		"disks are kept":       func(m *Measured, is int64) { m.KeptDisks = is },
	} {
		n.gauge.is(func(m *Measured) { change(m, 1) })
		refused(why, why)
		stays(why)
		n.gauge.is(func(m *Measured) { change(m, 0) })
	}
	n.gauge.fails = errors.New("the machine does not say")
	refused("nobody knows", "cannot be measured")
	n.gauge.fails = nil
	// A home of its own is known to its Locus, and may begin something at any time.
	if n.locus.Admit(own) == nil {
		t.Fatal("it has no Locus")
	}
	refused("a home of its own is open", "known to its Locus still")
	stays("a home of its own is open")
	if n.locus.Dismiss(own); n.locus.Admit(own) == nil {
		t.Error("a node that is not drained lets no home in")
	}
	n.locus.Dismiss(own)
	// What begins in the last moment is seen: it is measured once nothing can begin.
	measured := 0
	n.gauge.asked = func() {
		if measured++; measured == 2 {
			n.gauge.is(func(m *Measured) { m.Active = 1 })
		}
	}
	if err := n.Drained(t.Context(), n.self); err == nil || !strings.Contains(err.Error(), "virtual machines run") {
		t.Errorf("one that began meanwhile: %v", err)
	}
	n.gauge.asked = nil
	n.gauge.is(func(m *Measured) { m.Active = 0 })
	if is, err := n.rows.Drain(); err != nil || is != store.DrainDraining {
		t.Errorf("it is %s, %v", is, err)
	}
	// What was left of a home where a disk failed in the middle is taken away as well.
	must(t, n.locus.Give(other, strings.Repeat("0b", 32)))

	must(t, n.Drained(t.Context(), n.self))
	must(t, a.Drained(t.Context(), n.self))
	if n.knows(home)+n.knows(other) != "" || n.credential(home, n).Live {
		t.Error("a home is known there still")
	}
	// It stays so: nothing comes, by whatever way, also after a restart.
	for range 2 {
		if n.locus.Admit(own) != nil {
			t.Error("a home of its own has its Locus")
		}
		n.keeps(home, 1)
		asks.is("where a disk would be", asks.place(question{node: n.self}), unavailable, nil)
		if n.credential(home, n).Live {
			t.Error("a home is written down as known to a Locus that is shut")
		}
		refused("a disk is there after all", "disks are kept")
		drainedStill(t, n, own)
		n.keeps(home, 0)
		// Whoever asks again in vain has it be no less than it was.
		over, stop := context.WithCancel(t.Context())
		stop()
		if n.Drained(over, n.self) == nil {
			t.Error("it is said to one who is gone")
		}
		n.gauge.fails = errors.New("the machine does not say")
		refused("it is not to be measured", "cannot be measured")
		n.gauge.fails = nil
		drainedStill(t, n, own)
		// A file is there that nobody of this node's put there.
		at := filepath.Join(n.locus.Folder, "homes", own.ID+".json")
		must(t, os.WriteFile(at, nil, 0o400))
		refused("a home of its own is known", "known to its Locus still")
		must(t, os.Remove(at))
		drainedStill(t, n, own)
		must(t, a.Drained(t.Context(), n.self))
		n.ends()
		n.opens()
	}
	// Started as one that runs nothing for others it is shut as well.
	n.ends()
	gauge := n.gauge
	n.gauge = nil
	n.opens()
	drainedStill(t, n, own)
	n.ends()
	n.gauge = gauge
	n.opens()
	must(t, n.Drain(t.Context(), true))
	drainedStill(t, n, own)
	must(t, n.Drain(t.Context(), false))
	refused("drained no more", "is not draining")
	a.sees()
	asks.is("then", asks.place(question{}), placed, n)
	if n.locus.Admit(own) == nil {
		t.Error("a home of its own has no Locus")
	}
}

// drainedStill fails unless the node is drained, and lets no home in.
func drainedStill(t *testing.T, n *node, own store.Home) {
	t.Helper()
	if is, err := n.rows.Drain(); err != nil || is != store.Drained || n.locus.Admit(own) != nil {
		t.Errorf("it is %s, %v, or lets a home in", is, err)
	}
}

// Another node, trusted as it is, has no node drain, be drained or be as any other again,
// and lets no home go there. It hears of one that is drained that it is.
func TestNoOtherNodeDrainsOne(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	n := k[0]
	c := begins(t, "c", 0)
	trust(t, c, n)
	a.sees()
	asks := a.opened(home)
	asks.is("a place", asks.place(question{}), placed, n)
	n.clock.goes(promisedFor)
	tries := func(is store.Drain) {
		t.Helper()
		for _, kind := range []string{"drain", "undrain", "seal", asksDrained} {
			got, err := c.asks(t.Context(), n.self, kind, n.self, ask{})
			if err != nil || (got.Is == done) != (kind == asksDrained && is == store.Drained) {
				t.Errorf("%s of one that is %s: %+v, %v", kind, is, got, err)
			}
		}
		if now, err := n.rows.Drain(); err != nil || now != is {
			t.Errorf("it is %s, %v, and was %s", now, err, is)
		}
		if live := n.credential(home, n).Live; live != (is != store.Drained) || (n.knows(home) != "") != live {
			t.Errorf("while it is %s the home is known: %v", is, live)
		}
	}
	tries(store.DrainReady)
	must(t, n.Drain(t.Context(), true))
	tries(store.DrainDraining)
	// It is empty, and nothing is known there: that is not for another node to find.
	a.leaves(asks.opening, n.self)
	a.settle(t.Context())
	for _, by := range []*node{a, c} {
		if err := by.Drained(t.Context(), n.self); err == nil || !strings.Contains(err.Error(), errNotDrained.Error()) {
			t.Errorf("one that drains and is empty: %v", err)
		}
	}
	must(t, n.Drained(t.Context(), n.self))
	tries(store.Drained)
}

// By itself, with nothing that a test does: nodes ask each other, and a home that
// closes is known nowhere soon after.
func TestTheNodesGoOnByThemselves(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	a.Start(nil)
	defer a.Stop()
	at, c := a.socket(home, user()), wire(t)
	eventually(t, "it is placed", func() bool {
		said, err := asksAt(at, user(), unhex(t, c.Asks[0].Bytes))
		return err == nil && bytes.Contains(said, []byte(`"is":"placed"`)) && bytes.Contains(said, []byte(k[0].knows(home)))
	})
	must(t, a.ending())
	eventually(t, "it is known no more", func() bool { return k[0].knows(home) == "" })
}

func eventually(t *testing.T, what string, is func() bool) {
	t.Helper()
	for deadline := time.Now().Add(20 * time.Second); !is(); time.Sleep(5 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("never: %s", what)
		}
	}
}

// A node that another's home is to come to, or that stands by for it, runs its virtual
// machines as before, and ends them as that one says. Once the home is this node's, and for
// as long as something of it is left where it goes from here, no other has it be here.
func TestAHomeIsPlacedOnTheNodeThatStandsByForIt(t *testing.T) {
	t.Parallel()
	by := store.Stand{ID: strings.Repeat("0", 32), Home: home, Host: home + ".example", State: store.StandbyStanding, Started: 1}
	moves := store.Transfer{ID: strings.Repeat("0", 32), Home: home, Host: home + ".example", State: store.TransferPreparing, Started: 1}
	row := store.Home{ID: home, Host: home + ".example", UIDCyfrd: 50_000, UIDTeller: 50_001, Folder: "/srv/" + home, Replicated: true}
	for what, one := range map[string]struct {
		comes, then func(a, k *node) error
		// gives is whether it is that node's by then, in one step.
		gives bool
	}{
		"it stands by": {
			func(a, k *node) error {
				by, row := by, row
				by.Primary, by.Node, row.State = a.self, k.self, store.Standby
				return k.rows.StandBy(row, true, nil, by, a.key.Public())
			}, func(a, k *node) error {
				by := by
				by.State, by.Pinned = store.StandbyTaking, "v1"
				return k.rows.MoveStand(by)
			}, true,
		},
		"it is to have it": {
			func(a, k *node) error {
				moves, row := moves, row
				moves.From, moves.To, row.State = a.self, k.self, store.Moving
				return k.rows.Expect(row, true, nil, moves, a.key.Public())
			}, func(a, k *node) error {
				moves := moves
				moves.State = store.TransferHandedOff
				return k.rows.MoveTransfer(moves)
			}, true,
		},
		"it was to have it, and not all is gone": {
			func(a, k *node) error {
				moves, row := moves, row
				moves.From, moves.To, row.State = a.self, k.self, store.Moving
				return errors.Join(k.rows.Expect(row, true, nil, moves, a.key.Public()), k.rows.Move(home, store.Removed))
			}, func(a, k *node) error {
				// It had it since, and has yet to delete what it kept.
				moves, row := moves, row
				moves.State, row.State = store.TransferAbandoned, store.Removed
				return errors.Join(k.rows.Remove(home), k.rows.MoveTransfer(moves), k.rows.Add(row))
			}, false,
		},
	} {
		t.Run(what, func(t *testing.T) {
			t.Parallel()
			a, runs := pair(t, 1)
			k := runs[0]
			a.sees()
			asks := a.opened(home)
			asks.is("before", asks.place(question{}), placed, k)
			k.keeps(home, 1)
			must(t, one.comes(a, k))
			asks.is("more of it", asks.place(question{node: k.self}), placed, k)
			// Nobody else's word counts for it meanwhile, whatever that one shows.
			c := begins(t, "c", 0)
			trust(t, c, k)
			before := k.credential(home, k)
			for _, kind := range []string{asksProvision, asksForget, asksRevoke} {
				text, err := c.says(k.self, kind, home, ask{Once: "x", Epoch: 99, Handovers: [][]byte{signs(t, a, home, c.self, 9)}, Secret: control.Secret(strings.Repeat("0a", 32)), Memory: gib, Processors: 1})
				must(t, err)
				if is, err := c.sent(k, text); err != nil || is.Is != others || k.credential(home, k) != before {
					t.Errorf("a third node's %s is answered %+v, %v", kind, is, err)
				}
			}
			k.ends()
			k.opens()
			a.sees()
			asks.is("by the next cyfr-hostd", asks.place(question{node: k.self}), placed, k)
			// What it is known by goes as its own node says, and comes again so.
			a.over(asks.opening)
			a.settle(t.Context())
			if k.knows(home) != "" || a.credential(home, k).Live {
				t.Error("it has closed, and is known there still")
			}
			asks = a.opened(home)
			asks.is("opened again", asks.place(question{node: k.self}), placed, k)
			was := k.knows(home)
			if one.gives {
				// It is that node's from the step on by which what it is known by goes, and not
				// where that does not go.
				k.rows.Unknown = func(string) error { return errors.New("the disk says no") }
				if err := one.then(a, k); err == nil || k.knows(home) != was || !k.credential(home, k).Live {
					t.Errorf("it is that node's: %v, and known by %q", err, k.knows(home))
				}
				asks.is("it is not that node's", asks.place(question{node: k.self}), placed, k)
				k.rows.Unknown = k.locus.Take
				must(t, one.then(a, k))
				if k.knows(home) != "" || k.credential(home, k).Live {
					t.Errorf("once it is that node's it is known by %q, and as %+v", k.knows(home), k.credential(home, k))
				}
			} else {
				must(t, one.then(a, k))
			}
			asks.is("once it is that node's", asks.place(question{node: k.self}), unavailable, nil)
			// It is withdrawn then, before the home opens here or after.
			own := k.locus.Admit(store.Home{ID: home})
			if own == nil {
				t.Fatal("it does not open here")
			}
			a.over(asks.opening)
			a.settle(t.Context())
			if a.credential(home, k).Live || k.knows(home) != string(own.Secret) {
				t.Errorf("it is withdrawn, and known by %q", k.knows(home))
			}
			if !k.isKept(home) {
				t.Error("what it keeps there went")
			}
		})
	}
}

// The home was once placed here by a node that is trusted no more, and nothing of it was kept.
// That node is trusted again, and the home is another's since, which signed nothing of that:
// it is placed here by the word of the one that has it, and by its operator's too.
func TestAnOldWordKeepsAHomeFromNoNodeThatHasIt(t *testing.T) {
	t.Parallel()
	for what, stands := range map[string]bool{"it stands by": true, "it is to have it": false} {
		for _, rebinds := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s, and its operator says so: %v", what, rebinds), func(t *testing.T) {
				t.Parallel()
				before, runs := pair(t, 1)
				k := runs[0]
				before.claims(home, 3, "")
				before.sees()
				was := before.opened(home)
				was.is("before", was.place(question{node: k.self}), placed, k)
				before.over(was.opening)
				before.settle(t.Context())
				must(t, k.Untrust(t.Context(), before.self))
				a := begins(t, "a2", 0)
				trust(t, k, a)
				taken(t, home, before, a)
				row := store.Home{ID: home, Host: home + ".example", State: store.Moving, UIDCyfrd: 50_000, UIDTeller: 50_001, Folder: "/srv/" + home, Replicated: true}
				if stands {
					row.State = store.Standby
					must(t, k.rows.StandBy(row, false, nil, store.Stand{ID: strings.Repeat("0", 32), Home: home, Host: row.Host, Primary: a.self, Node: k.self, State: store.StandbyStanding, Started: 1}, a.key.Public()))
				} else {
					must(t, k.rows.Expect(row, false, nil, store.Transfer{ID: strings.Repeat("0", 32), Home: home, Host: row.Host, From: a.self, To: k.self, State: store.TransferPreparing, Started: 1}, a.key.Public()))
				}
				trust(t, k, before)
				if rebinds {
					must(t, k.Rebind(t.Context(), home, a.self))
					if is := k.credential(home, k); is.By != a.self || is.Live {
						t.Errorf("it is written down as %+v", is)
					}
				}
				a.sees()
				now := a.opened(home)
				now.is("by the node that has it", now.place(question{node: k.self}), placed, k)
				// It is nobody else's to have here, and why is said, and what ends that.
				is, known := k.credential(home, k), k.knows(home)
				says := "`cyfr-hostd standby clear " + home + "`"
				if !stands {
					says = "`cyfr-hostd transfer abandon " + strings.Repeat("0", 32) + "`, typed here or there"
				}
				if err := k.Rebind(t.Context(), home, before.self); err == nil || !strings.Contains(err.Error(), says) || !strings.Contains(err.Error(), a.self) || strings.Contains(err.Error(), "node rebind") {
					t.Errorf("it is another's by its operator's word: %v", err)
				}
				if k.credential(home, k) != is || k.knows(home) != known {
					t.Errorf("it is written down as %+v, known by %q", k.credential(home, k), k.knows(home))
				}
			})
		}
	}
}
