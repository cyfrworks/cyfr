// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package locus gives each home of a node a Locus of its own: a keeper and
// its egress guard, on a network that nobody else is on, with the volume of
// what the home's programs keep. A Locus takes one key and calls one home
// back, so that two homes of one could each act for the other.
//
// The network, the volume and the key are the home's for as long as it is
// there. The two containers are there while it is open, and it waits for
// neither: they are started and ended beside it.
package locus

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

const (
	// service is what the runtime calls itself to its home, and roleKey what
	// its key is derived by, as tests/fixtures/worker_auth.json has it.
	service = "wrk_locus"
	roleKey = "cyfr-locus/v1/runtime"
	// The ports the home is called back at, and its Locus is asked at.
	homePort, workerPort = 4300, 4200
	// keysFile is where the home's key is, beside its folders, for root alone.
	keysFile = "locus.keys"
	// label is what a container, a network and a volume of a home's has the
	// home's id by.
	label = "run.cyfr.home"
)

const (
	// islandSize is how much of a network's address is an island's: eight
	// addresses, of which the machine has one and the guard another.
	islandSize = 29
	// findWithin is how long a home that wakes waits for a network that is
	// not there any more, once.
	findWithin = 500 * time.Millisecond
	// healthyWithin is how long a guard has to have every rule in place.
	healthyWithin = time.Minute
	lookAgain     = 100 * time.Millisecond
	// keeperStopsWithin is how long a keeper has to end what it runs, and
	// guardStopsWithin its guard after it.
	keeperStopsWithin, guardStopsWithin = 40 * time.Second, 5 * time.Second
	// tryAgain is how long after the engine did not do what it was asked it
	// is asked again, and longest how long at the most: twice as long each
	// time.
	tryAgain, longest = time.Second, time.Minute
)

// Config is what every home's Locus is.
type Config struct {
	Engine Engine
	// Image is the Locus image.
	Image string
	// Net is where the islands are: a private network that is nothing else's.
	Net netip.Prefix
	// Guard and Keeper are the seccomp profiles of the two, and AppArmor the
	// name of the keeper's profile, or empty where the machine enforces none.
	Guard, Keeper json.RawMessage
	AppArmor      string
	// Memory is the most that one home's Locus may have, and Processors how
	// many of the machine's it may keep busy.
	Memory     int64
	Processors int
	Log        *slog.Logger
}

// Read reads the profiles from the folder that the image's release has them
// in: guard.json, keeper.json and apparmor-profile, which names the profile
// that is loaded, and is not there where the machine enforces none.
func (c *Config) Read(folder string) error {
	for name, into := range map[string]*json.RawMessage{"guard.json": &c.Guard, "keeper.json": &c.Keeper} {
		text, err := os.ReadFile(filepath.Join(folder, name))
		if err != nil {
			return err
		}
		if !json.Valid(text) {
			return fmt.Errorf("%s is no seccomp profile", filepath.Join(folder, name))
		}
		*into = text
	}
	name, err := os.ReadFile(filepath.Join(folder, "apparmor-profile"))
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	c.AppArmor = strings.TrimSpace(string(name))
	return err
}

// Loci are the homes' Loci.
type Loci struct {
	Config

	mu  sync.Mutex
	all map[string]*island
	// turning are the islands that are not as they are to be yet, and left
	// how many are not to be. last is closed once each is tried once more and
	// no more than that, and ended once none is.
	turning sync.WaitGroup
	left    int
	last    chan struct{}
	ended   context.Context
	end     context.CancelFunc
	// has is whether an address is this machine's.
	has func(netip.Addr) bool
}

// island is one home's.
type island struct {
	store.Home
	// at is one at a time: whoever starts, ends or takes away.
	at sync.Mutex

	// These are the Loci's mu's: whether it is to be there, how often that
	// was said, whether somebody sees to it, and whoever does is told by turned.
	there  bool
	turns  int
	busy   bool
	turned chan struct{}
}

// New is the Loci of a node.
func New(config Config) (*Loci, error) {
	if !config.Net.IsValid() || !config.Net.Addr().Is4() || !config.Net.Addr().IsPrivate() || config.Net.Bits() > 24 || config.Net != config.Net.Masked() {
		return nil, fmt.Errorf("the homes' Loci are in a private IPv4 network of 256 addresses at the least, and not in %s", config.Net)
	}
	l := &Loci{Config: config, all: map[string]*island{}, last: make(chan struct{}), has: has}
	l.ended, l.end = context.WithCancel(context.Background())
	return l, nil
}

func (l *Loci) of(home store.Home) *island {
	l.mu.Lock()
	defer l.mu.Unlock()
	one := l.all[home.ID]
	if one == nil {
		one = &island{Home: home, turned: make(chan struct{}, 1)}
		l.all[home.ID] = one
	}
	return one
}

// addresses are the home's island, the machine's own address on it, which
// the home is called back at, and the guard's.
func (l *Loci) addresses(home store.Home) (island netip.Prefix, machine, guard netip.Addr) {
	// Its users are two numbers that no other home has, and so is the half of
	// them, up to as many homes as there are islands.
	islands := uint32(1) << (islandSize - l.Net.Bits())
	first := l.Net.Addr().As4()
	number := uint32(first[0])<<24 | uint32(first[1])<<16 | uint32(first[2])<<8 | uint32(first[3])
	number += uint32(home.UIDCyfrd/2) % islands << (32 - islandSize)
	at := netip.AddrFrom4([4]byte{byte(number >> 24), byte(number >> 16), byte(number >> 8), byte(number)})
	return netip.PrefixFrom(at, islandSize), at.Next(), at.Next().Next()
}

func name(home store.Home, what string) string { return "cyfr-" + home.ID + "-" + what }

// The volumes of a home's Locus: what its programs keep, which is its own
// for good, the guard's socket, and what the keeper makes of its image.
const (
	kept   = "homes"
	socket = "guard-control"
	guest  = "guest"
)

// Make makes the home's network, its volumes and its key.
func (l *Loci) Make(ctx context.Context, home store.Home) error {
	if _, err := l.secret(home, true); err != nil {
		return err
	}
	if err := l.network(ctx, home); err != nil {
		return err
	}
	for _, volume := range []string{kept, socket, guest} {
		if err := l.Engine.call(ctx, http.MethodPost, "/volumes/create", nil, map[string]any{
			"Name": name(home, volume), "Labels": map[string]string{label: home.ID},
		}, nil); err != nil {
			return fmt.Errorf("the volume of its Locus: %w", err)
		}
	}
	return nil
}

func (l *Loci) network(ctx context.Context, home store.Home) error {
	at, machine, _ := l.addresses(home)
	err := l.Engine.call(ctx, http.MethodPost, "/networks/create", nil, map[string]any{
		"Name": name(home, "locus"), "Driver": "bridge", "Labels": map[string]string{label: home.ID},
		"IPAM": map[string]any{"Config": []any{map[string]string{"Subnet": at.String(), "Gateway": machine.String()}}},
	}, nil)
	if err != nil {
		return fmt.Errorf("the network of its Locus: %w", err)
	}
	return nil
}

// Unmake takes all of it away, what the home's programs kept with it. The
// key goes with the home's folder.
func (l *Loci) Unmake(ctx context.Context, home store.Home) error {
	one := l.of(home)
	one.at.Lock()
	defer one.at.Unlock()
	if err := l.stop(ctx, home); err != nil {
		return err
	}
	err := gone(l.Engine.call(ctx, http.MethodDelete, "/networks/"+name(home, "locus"), nil, nil, nil))
	for _, volume := range []string{kept, socket, guest} {
		err = errors.Join(err, gone(l.Engine.call(ctx, http.MethodDelete, "/volumes/"+name(home, volume), nil, nil, nil)))
	}
	if err != nil {
		return fmt.Errorf("what is left of its Locus: %w", err)
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	delete(l.all, home.ID)
	return nil
}

// secret is the home's own, that its Locus's key comes from. One that is not
// there is made, where that is asked for.
func (l *Loci) secret(home store.Home, makes bool) (string, error) {
	path := filepath.Join(home.Folder, keysFile)
	text, err := os.ReadFile(path)
	if errors.Is(err, fs.ErrNotExist) && makes {
		var drawn [32]byte
		_, _ = rand.Read(drawn[:]) // It never fails.
		text = []byte(hex.EncodeToString(drawn[:]) + "\n")
		err = os.WriteFile(path, text, 0o400)
	}
	if err != nil {
		return "", err
	}
	secret := strings.TrimSpace(string(text))
	if drawn, err := hex.DecodeString(secret); err != nil || len(drawn) != 32 {
		return "", fmt.Errorf("%s holds no key", path)
	}
	return secret, nil
}

// derived is the key of the service, which the home derives from its secret
// as well and never says.
func derived(secret, service string) string {
	root, _ := hex.DecodeString(secret)
	by := hmac.New(sha256.New, root)
	_, _ = by.Write([]byte(roleKey + "\n" + service))
	return hex.EncodeToString(by.Sum(nil))
}

// Endpoint is what the home is told of its Locus. A home whose network is
// not to be had is told of none, and opens all the same: at an address that
// the machine does not have it could not listen, and would not open.
func (l *Loci) Endpoint(home store.Home) (*control.Locus, error) {
	_, machine, guard := l.addresses(home)
	secret, err := l.secret(home, true)
	if err == nil && !l.has(machine) {
		ctx, done := context.WithTimeout(l.ended, findWithin)
		defer done()
		err = l.network(ctx, home)
		if err == nil && !l.has(machine) {
			err = fmt.Errorf("this machine has no address %s", machine)
		}
	}
	if err != nil {
		l.Log.Error("a home opens without a Locus", "home", home.ID, "why", err)
		return nil, nil
	}
	return &control.Locus{
		Worker: fmt.Sprintf("http://%s:%d", guard, workerPort), Service: service, Secret: control.Secret(secret),
		HostAPI: fmt.Sprintf("http://%s:%d", machine, homePort), HostBind: fmt.Sprintf("%s:%d", machine, homePort),
	}, nil
}

// has is whether the address is one of this machine's.
func has(at netip.Addr) bool {
	all, err := net.InterfaceAddrs()
	if err != nil {
		return false
	}
	for _, one := range all {
		if of, is := one.(*net.IPNet); is && of.IP.Equal(at.AsSlice()) {
			return true
		}
	}
	return false
}

// Begin has the home's Locus be there, and End has it be there no more.
func (l *Loci) Begin(home store.Home) { l.turn(home, true) }
func (l *Loci) End(home store.Home)   { l.turn(home, false) }

func (l *Loci) turn(home store.Home, there bool) {
	one := l.of(home)
	l.mu.Lock()
	defer l.mu.Unlock()
	one.there = there
	one.turns++
	if one.busy {
		select {
		case one.turned <- struct{}{}:
		default: // It is to look already.
		}
		return
	}
	one.busy = true
	l.turning.Go(func() { l.sees(one) })
}

// sees to the island until it is as it was said last that it is to be.
func (l *Loci) sees(one *island) {
	for wait := tryAgain; ; {
		l.mu.Lock()
		there, turns := one.there, one.turns
		l.mu.Unlock()
		last := l.isLast()
		err := l.be(one, there)
		l.mu.Lock()
		turned := one.turns != turns
		if !turned && (err == nil || last) {
			one.busy = false
			if err != nil {
				l.left++
				l.Log.Error("a home's Locus is left as it is", "home", one.ID, "why", err)
			}
			l.mu.Unlock()
			return
		}
		l.mu.Unlock()
		if turned {
			wait = tryAgain
			continue
		}
		l.Log.Error("a home's Locus is not as it is to be", "home", one.ID, "to_run", there, "why", err)
		select {
		case <-one.turned:
			wait = tryAgain
		case <-l.last:
		case <-time.After(wait):
			wait = min(2*wait, longest)
		}
	}
}

func (l *Loci) isLast() bool {
	select {
	case <-l.last:
		return true
	default:
		return false
	}
}

func (l *Loci) be(one *island, there bool) error {
	one.at.Lock()
	defer one.at.Unlock()
	if there {
		return l.start(l.ended, one.Home)
	}
	return l.stop(l.ended, one.Home)
}

// Settle is the end of a node that has stopped: it waits until every Locus is
// gone, and leaves those to the next node that the engine does not end now,
// or not before ctx ends.
func (l *Loci) Settle(ctx context.Context) error {
	defer l.end()
	close(l.last)
	defer context.AfterFunc(ctx, l.end)()
	l.turning.Wait()
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.left > 0 {
		return fmt.Errorf("the Loci of %d homes were not ended", l.left)
	}
	return nil
}

// Kept is the folder of what the home's programs keep. Nothing of its Locus
// is there any more that could change it.
func (l *Loci) Kept(ctx context.Context, home store.Home) (string, error) {
	one := l.of(home)
	one.at.Lock()
	defer one.at.Unlock()
	if err := l.stop(ctx, home); err != nil {
		return "", err
	}
	var volume struct{ Mountpoint string }
	if err := l.Engine.call(ctx, http.MethodGet, "/volumes/"+name(home, kept), nil, nil, &volume); err != nil {
		return "", fmt.Errorf("what the home's programs keep: %w", err)
	}
	return volume.Mountpoint, nil
}

// found is a container of a home's.
type found struct {
	ID    string
	Names []string
	State string
	// Image is what it was made of, by its name.
	Image string
}

func (l *Loci) find(ctx context.Context, home store.Home) (all []found, err error) {
	filters, err := json.Marshal(map[string][]string{"label": {label + "=" + home.ID}})
	if err != nil {
		return nil, err
	}
	err = l.Engine.call(ctx, http.MethodGet, "/containers/json", url.Values{"all": {"1"}, "filters": {string(filters)}}, nil, &all)
	return all, err
}

// start has the guard and the keeper run. Where they do already, of this
// image, they are as they are to be. Else what is there makes room for them.
func (l *Loci) start(ctx context.Context, home store.Home) error {
	all, err := l.find(ctx, home)
	if err != nil {
		return err
	}
	runs := 0
	for _, one := range all {
		if one.State == "running" && one.Image == l.Image {
			runs++
		}
	}
	if runs == 2 && len(all) == 2 {
		return nil
	}
	if err := l.stop(ctx, home); err != nil {
		return err
	}
	secret, err := l.secret(home, false)
	if err != nil {
		return err
	}
	guard, err := l.run(ctx, home, "guard", l.guard(home))
	if err != nil {
		return err
	}
	// The keeper starts no role before the guard has every rule in place.
	if err := l.healthy(ctx, guard); err != nil {
		return err
	}
	_, err = l.run(ctx, home, "keeper", l.keeper(home, guard, derived(secret, service)))
	return err
}

// run makes a container and starts it, and is its id.
func (l *Loci) run(ctx context.Context, home store.Home, what string, as map[string]any) (string, error) {
	var made struct{ ID string }
	if err := l.Engine.call(ctx, http.MethodPost, "/containers/create", url.Values{"name": {name(home, what)}}, as, &made); err != nil {
		return "", fmt.Errorf("its %s: %w", what, err)
	}
	if err := l.Engine.call(ctx, http.MethodPost, "/containers/"+made.ID+"/start", nil, nil, nil); err != nil {
		return "", fmt.Errorf("its %s: %w", what, err)
	}
	return made.ID, nil
}

func (l *Loci) healthy(ctx context.Context, id string) error {
	ctx, done := context.WithTimeout(ctx, healthyWithin)
	defer done()
	for {
		var is struct {
			State struct {
				Running bool
				Health  struct{ Status string }
			}
		}
		if err := l.Engine.call(ctx, http.MethodGet, "/containers/"+id+"/json", nil, nil, &is); err != nil {
			return fmt.Errorf("its guard: %w", err)
		}
		if is.State.Health.Status == "healthy" {
			return nil
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("its guard is not healthy after %s", healthyWithin)
		case <-time.After(lookAgain):
		}
	}
}

// stop ends the keeper and then its guard, without whom it is nothing, and
// takes both away.
func (l *Loci) stop(ctx context.Context, home store.Home) error {
	all, err := l.find(ctx, home)
	if err != nil {
		return err
	}
	for _, what := range []struct {
		name   string
		within time.Duration
	}{{"keeper", keeperStopsWithin}, {"guard", guardStopsWithin}} {
		for _, one := range all {
			if len(one.Names) == 0 || one.Names[0] != "/"+name(home, what.name) {
				continue
			}
			within := url.Values{"t": {fmt.Sprint(int(what.within.Seconds()))}}
			if err := gone(l.Engine.call(ctx, http.MethodPost, "/containers/"+one.ID+"/stop", within, nil, nil)); err != nil {
				return fmt.Errorf("its %s: %w", what.name, err)
			}
			if err := gone(l.Engine.call(ctx, http.MethodDelete, "/containers/"+one.ID, url.Values{"force": {"1"}}, nil, nil)); err != nil {
				return fmt.Errorf("its %s: %w", what.name, err)
			}
		}
	}
	return nil
}
