// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"errors"
	"flag"
	"fmt"
	"net"
	"net/netip"
	"os"
	"os/signal"
	"syscall"

	"github.com/google/nftables"
	"github.com/google/nftables/binaryutil"
	"github.com/google/nftables/expr"
	"github.com/jsimonetti/rtnetlink"
	"golang.org/x/sys/unix"
)

// router is the router of one house, a container on the house's network and
// on the street: it takes the address the house's computers go out by, gives
// what goes out its own address on the street, and lets nothing in that
// nobody in the house asked for. With --ports anew each connection out has a
// port drawn for it, so no computer outside can guess the way in and no direct
// path opens; with --ports kept it has the port it left the house by, as most
// routers at home do. It prints "routing" once it does, and ends with a signal.
func router(args []string) error {
	fs := flag.NewFlagSet("router", flag.ContinueOnError)
	house := fs.String("house", "", "the house's network, by the address its computers go out by: 192.0.2.1/26")
	ports := fs.String("ports", "", "anew or kept")
	if err := fs.Parse(args); err != nil {
		return err
	}
	inside, err := netip.ParsePrefix(*house)
	if err != nil || *ports != "anew" && *ports != "kept" {
		return errors.New("usage: link-proof router --house ADDRESS/BITS --ports anew|kept")
	}
	in, out, err := cards(inside)
	if err != nil {
		return err
	}
	if err := takes(in, inside); err != nil {
		return fmt.Errorf("take the address %s: %w", inside.Addr(), err)
	}
	if err := translates(in.Name, out.Name, *ports == "anew"); err != nil {
		return fmt.Errorf("translate: %w", err)
	}
	fmt.Println("routing")
	ended := make(chan os.Signal, 1)
	signal.Notify(ended, syscall.SIGTERM, syscall.SIGINT)
	<-ended
	return nil
}

// cards is the router's card in the house and its one on the street.
func cards(inside netip.Prefix) (in, out *net.Interface, err error) {
	all, err := net.Interfaces()
	if err != nil {
		return nil, nil, err
	}
	for _, card := range all {
		addresses, err := card.Addrs()
		if err != nil {
			return nil, nil, err
		}
		for _, address := range addresses {
			at, err := netip.ParsePrefix(address.String())
			switch {
			case err != nil || !at.Addr().Is4() || at.Addr().IsLoopback():
			case inside.Contains(at.Addr()):
				in = &card
			default:
				out = &card
			}
		}
	}
	if in == nil || out == nil {
		return nil, nil, fmt.Errorf("it is not on %s and one other network", inside.Masked())
	}
	return in, out, nil
}

func takes(card *net.Interface, inside netip.Prefix) error {
	conn, err := rtnetlink.Dial(nil)
	if err != nil {
		return err
	}
	defer conn.Close()
	at := net.IP(inside.Addr().AsSlice())
	err = conn.Address.New(&rtnetlink.AddressMessage{
		Family: unix.AF_INET, PrefixLength: uint8(inside.Bits()), Index: uint32(card.Index),
		Attributes: &rtnetlink.AddressAttributes{Address: at, Local: at},
	})
	if errors.Is(err, unix.EEXIST) {
		return nil
	}
	return err
}

// translates gives what goes from the card in to the card out the router's own
// address, and drops what comes the other way unasked, to the router itself too:
// one that answered it would hold that pair of addresses for its own, and give
// the house another port for it than the one the other side was told.
func translates(in, out string, anew bool) error {
	conn, err := nftables.New()
	if err != nil {
		return err
	}
	table := conn.AddTable(&nftables.Table{Family: nftables.TableFamilyIPv4, Name: "house"})
	drop := nftables.ChainPolicyDrop
	forward := conn.AddChain(&nftables.Chain{
		Name: "forward", Table: table, Type: nftables.ChainTypeFilter,
		Hooknum: nftables.ChainHookForward, Priority: nftables.ChainPriorityFilter, Policy: &drop,
	})
	itself := conn.AddChain(&nftables.Chain{
		Name: "itself", Table: table, Type: nftables.ChainTypeFilter,
		Hooknum: nftables.ChainHookInput, Priority: nftables.ChainPriorityFilter, Policy: &drop,
	})
	outward := conn.AddChain(&nftables.Chain{
		Name: "outward", Table: table, Type: nftables.ChainTypeNAT,
		Hooknum: nftables.ChainHookPostrouting, Priority: nftables.ChainPriorityNATSource,
	})
	conn.AddRule(&nftables.Rule{Table: table, Chain: forward, Exprs: append(by(expr.MetaKeyIIFNAME, in), append(by(expr.MetaKeyOIFNAME, out), &expr.Verdict{Kind: expr.VerdictAccept})...)})
	answers := binaryutil.NativeEndian.PutUint32(expr.CtStateBitESTABLISHED | expr.CtStateBitRELATED)
	for _, chain := range []*nftables.Chain{forward, itself} {
		conn.AddRule(&nftables.Rule{Table: table, Chain: chain, Exprs: []expr.Any{
			&expr.Ct{Register: 1, Key: expr.CtKeySTATE},
			&expr.Bitwise{SourceRegister: 1, DestRegister: 1, Len: 4, Mask: answers, Xor: make([]byte, 4)},
			&expr.Cmp{Op: expr.CmpOpNeq, Register: 1, Data: make([]byte, 4)},
			&expr.Verdict{Kind: expr.VerdictAccept},
		}})
	}
	conn.AddRule(&nftables.Rule{Table: table, Chain: outward, Exprs: append(by(expr.MetaKeyOIFNAME, out), &expr.Masq{FullyRandom: anew})})
	return conn.Flush()
}

// by is a match of a card by its name.
func by(key expr.MetaKey, card string) []expr.Any {
	name := make([]byte, unix.IFNAMSIZ)
	copy(name, card)
	return []expr.Any{&expr.Meta{Key: key, Register: 1}, &expr.Cmp{Op: expr.CmpOpEq, Register: 1, Data: name}}
}
