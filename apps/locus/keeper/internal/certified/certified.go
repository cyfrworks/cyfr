// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package certified is how a role that has no key of its Locus's proves to a
// home that it is that Locus's role of that name. It draws a key of its own as it
// starts, and has the keeper certify it (locushomes.Identity.Certify), which does
// so for the role that asks and for no other. A home takes no connection by
// anything else, so nobody between the two reads what is said there, or says any
// of it (Dials).
//
// A certificate is good for a day, and is another once half of that is over. One
// whose time ran out ends no connection that stands, and no other is made by it:
// the role says so in its log, and asks on.
package certified

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

const (
	// looksEvery is how often the role looks whether its certificate is due to be
	// another, by the machine's clock: one that slept or was set shows by then.
	looksEvery = time.Minute
	// askedWithin is how long the keeper has to certify the key.
	askedWithin = 10 * time.Second
	// protocolName is the one protocol a role speaks.
	protocolName = "http/1.1"
)

// ErrRanOut is a certificate whose time is not now.
var ErrRanOut = errors.New("certified: the certificate's time is over")

// Keeper is what certifies the key: the role's client of its keeper.
type Keeper interface {
	Ask(ctx context.Context, req protocol.Request) (any, error)
}

// Log is where the role says what an operator is to know.
type Log interface {
	Error(format string, args ...any)
	Info(format string, args ...any)
}

// Own is a role's own key, and what the keeper last certified it by.
type Own struct {
	keeper Keeper
	log    Log
	key    ed25519.PrivateKey
	// now is the machine's clock, or a test's.
	now func() time.Time

	mu    sync.Mutex
	shown *tls.Certificate
}

// Draw draws the key and has keeper certify it, without which there is none.
func Draw(ctx context.Context, keeper Keeper, log Log) (*Own, error) {
	return draw(ctx, keeper, log, time.Now)
}

func draw(ctx context.Context, keeper Keeper, log Log, now func() time.Time) (*Own, error) {
	_, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return nil, fmt.Errorf("its key: %w", err)
	}
	o := &Own{keeper: keeper, log: log, key: key, now: now}
	if err := o.asks(ctx); err != nil {
		return nil, fmt.Errorf("the keeper did not certify its key: %w", err)
	}
	return o, nil
}

// asks has the keeper certify the key anew.
func (o *Own) asks(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, askedWithin)
	defer cancel()
	public := o.key.Public().(ed25519.PublicKey)
	reply, err := o.keeper.Ask(ctx, protocol.Request{Type: protocol.TypeCertify, PublicKey: macenvelope.EncodeURL(public)})
	if err != nil {
		return err
	}
	certified, ok := reply.(protocol.Certified)
	if !ok {
		return errors.New("it answered with another reply")
	}
	made, _ := macenvelope.DecodeURL(certified.Certificate)
	read, err := x509.ParseCertificate(made)
	if err != nil {
		return err
	}
	if !public.Equal(read.PublicKey) {
		return errors.New("its certificate is of another key")
	}
	o.mu.Lock()
	defer o.mu.Unlock()
	o.shown = &tls.Certificate{Certificate: [][]byte{made}, PrivateKey: o.key, Leaf: read}
	return nil
}

func (o *Own) certificate() *tls.Certificate {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.shown
}

// isGood is whether the time of c is now.
func (o *Own) isGood(c *x509.Certificate) bool {
	now := o.now()
	return !now.Before(c.NotBefore) && now.Before(c.NotAfter)
}

// isDue is whether half the time of c is over, or none of it has come.
func (o *Own) isDue(c *x509.Certificate) bool {
	return !o.isGood(c) || c.NotAfter.Sub(o.now()) <= c.NotAfter.Sub(c.NotBefore)/2
}

// Keep has the certificate be another whenever that is due, until ctx is over.
func (o *Own) Keep(ctx context.Context) {
	look := time.NewTicker(looksEvery)
	defer look.Stop()
	var said string
	for {
		select {
		case <-ctx.Done():
			return
		case <-look.C:
			said = o.looks(ctx, said)
		}
	}
}

// looks has the certificate be another where that is due. What it says of one that
// is not to be had, it says once for as long as it is the same, which is said.
func (o *Own) looks(ctx context.Context, said string) string {
	its := o.certificate().Leaf
	if !o.isDue(its) {
		return said
	}
	err := o.asks(ctx)
	if ctx.Err() != nil {
		return said
	}
	says := ""
	switch until := its.NotAfter.Format(time.RFC3339); {
	case err != nil && o.isGood(its):
		says = fmt.Sprintf("the role's certificate, good until %s, is not renewed: %v", until, err)
	case err != nil:
		says = fmt.Sprintf("no home can connect to the role: its certificate was good until %s and is not renewed: %v", until, err)
	}
	switch {
	case says == said:
	case says == "":
		o.log.Info("the role's certificate is renewed")
	default:
		o.log.Error("%s", says)
	}
	return says
}

// Config is how the role takes a home's connection: TLS 1.3 alone, under the
// certificate as it is then, and with no ticket, so that every connection is made
// anew. None is made by one whose time is over.
func (o *Own) Config() *tls.Config {
	return &tls.Config{
		MinVersion: tls.VersionTLS13, NextProtos: []string{protocolName}, SessionTicketsDisabled: true,
		GetCertificate: func(*tls.ClientHelloInfo) (*tls.Certificate, error) {
			shown := o.certificate()
			if !o.isGood(shown.Leaf) {
				return nil, ErrRanOut
			}
			return shown, nil
		},
	}
}

// Dials is how a home dials the role of that name of one of loci, each a Locus by
// its name and its key: whoever answers shows a certificate that one of them made
// for that role, and has its key.
func Dials(role string, loci map[string]ed25519.PublicKey) (*tls.Config, error) {
	roots := x509.NewCertPool()
	for name, key := range loci {
		anchor, err := locushomes.Anchor(name, key)
		if err != nil {
			return nil, err
		}
		roots.AddCert(anchor)
	}
	return &tls.Config{MinVersion: tls.VersionTLS13, NextProtos: []string{protocolName}, ServerName: role, RootCAs: roots}, nil
}
