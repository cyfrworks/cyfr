// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"context"
	"errors"
	"fmt"
	"net/netip"
	"net/url"
	"reflect"
	"strings"
	"time"

	"github.com/tailscale/tailcat"
	"tailscale.com/tailcfg"
	"tailscale.com/tsd"
	"tailscale.com/types/key"
	"tailscale.com/types/logger"
)

// namesStep: whoever is let in is told, sealed to its key, where the CYFR's end
// is for a direct path. That is AT, as the relay sees it, and no address the
// end has on its own networks. cyfr-dial keeps it to itself, so this comes by
// the library it is made of, under a key of its own that nothing else uses.
func (h *holder) namesStep(q url.Values, say sayer) error {
	at, err := netip.ParseAddr(q.Get("at"))
	if err != nil {
		return err
	}
	address, err := h.address()
	if err != nil {
		return err
	}
	ci, err := tailcat.ParseAddr(address)
	if err != nil {
		return fmt.Errorf("the link's address does not read: %v", err)
	}
	c := &tailcat.Client{Server: address, Key: key.NewNode(), Logf: logger.Discard}
	defer c.Close()
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	for {
		if _, err := c.Ping(ctx); err == nil {
			break
		} else if ctx.Err() != nil {
			return fmt.Errorf("a new key was not let through: %v", err)
		}
	}
	// Tailcat has no word for what it was told, which its engine keeps.
	sys := reflect.ValueOf(c).Elem().FieldByName("lb").Elem().FieldByName("sys")
	told := func() (all []netip.AddrPort, err error) {
		server := (&tailcfg.Node{Key: ci.ServerPublic.NodePublic}).View()
		changes, err := (*tsd.System)(sys.Addr().UnsafePointer()).MagicSock.Get().GetEndpointChanges(server)
		for _, change := range changes {
			if to, is := change.To.([]netip.AddrPort); is && strings.HasPrefix(change.What, "handleCallMeMaybe") {
				all = append(all, to...)
			}
		}
		return all, err
	}
	// It says so again as it learns of another, for some seconds after the first.
	var all []netip.AddrPort
	for heard := (time.Time{}); heard.IsZero() || time.Since(heard) < 5*time.Second; time.Sleep(250 * time.Millisecond) {
		if all, err = told(); err != nil {
			return fmt.Errorf("the library does not say what it was told: %v", err)
		}
		if heard.IsZero() && len(all) > 0 {
			heard = time.Now()
		}
		if ctx.Err() != nil && heard.IsZero() {
			return errors.New("the CYFR's end named no address in a minute")
		}
	}
	for _, is := range all {
		if is.Addr().Unmap() != at {
			return fmt.Errorf("the CYFR's end names %s, which is not where the relay sees it, %s: %v", is.Addr(), at, all)
		}
	}
	say("the CYFR's end names %v, where the relay sees it, and no address of its own networks", all)
	return nil
}

// address is the tunnel's, as the link has it between its port and the home's key
// (apps/codex/internal/link's grammar, contracts/vectors/link.json).
func (h *holder) address() (tailcat.Addr, error) {
	text, err := h.link()
	if err != nil {
		return "", err
	}
	rest, ok := strings.CutPrefix(text, "cyfr://link/1/")
	parts := strings.Split(rest, "/")
	if !ok || len(parts) != 3 {
		return "", errors.New("the link is not a port, an address and the home's key after cyfr://link/1/")
	}
	return tailcat.Addr(parts[1]), nil
}
