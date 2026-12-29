// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package locus gives each home of a node a Locus of its own: a keeper and
// its egress guard, on a network that nobody else is on, with the volume of
// what the home's programs keep. The home dials it, and it dials nobody.
//
// The network, the volume and the folder in which the two find each other are
// the home's for as long as it is there. The two containers are there while it
// is open, and it waits for neither: they are started and ended beside it.
package locus

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log/slog"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

const (
	// service is what the runtime calls itself to its home.
	service = "wrk_locus"
	// runtimePort is where the home dials its Locus.
	runtimePort = 4200
	// folder is where the home and its Locus find each other, beside the home's
	// own folders: what its Locus knows the home by, which is root's alone, and
	// what the home knows its Locus by, which its Locus writes. Both halves are
	// as contracts/vectors/locus_homes.json has them.
	folder = "locus"
	// label is what a container, a network and a volume of a home's has the
	// home's id by.
	label = "run.cyfr.home"
)

const (
	// islandSize is how much of a network's address is an island's: eight
	// addresses, of which the machine has one and the guard another.
	islandSize = 29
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
	// Image is the Locus image, or empty where homes have no Locus: then none
	// is given one, and what one had before is still found and taken away.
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
}

// island is one home's.
type island struct {
	store.Home
	// at has room for one at a time: whoever starts, ends or takes away.
	at chan struct{}

	// These are the Loci's mu's: whether it is to be there, how often that
	// was said, whether somebody sees to it, and whoever does is told by turned.
	there  bool
	turns  int
	busy   bool
	turned chan struct{}
	// gone is one that was taken away with its home.
	gone bool
}

// takes has nobody else at the island until done is called.
func (one *island) takes(ctx context.Context) (done func(), err error) {
	select {
	case one.at <- struct{}{}:
		return func() { <-one.at }, nil
	case <-ctx.Done():
		return nil, fmt.Errorf("its Locus is being seen to: %w", context.Cause(ctx))
	}
}

// New is the Loci of a node.
func New(config Config) (*Loci, error) {
	if !config.Net.IsValid() || !config.Net.Addr().Is4() || !config.Net.Addr().IsPrivate() || config.Net.Bits() > 24 || config.Net != config.Net.Masked() {
		return nil, fmt.Errorf("the homes' Loci are in a private IPv4 network of 256 addresses at the least, and not in %s", config.Net)
	}
	l := &Loci{Config: config, all: map[string]*island{}, last: make(chan struct{})}
	l.ended, l.end = context.WithCancel(context.Background())
	return l, nil
}

func (l *Loci) of(home store.Home) *island {
	l.mu.Lock()
	defer l.mu.Unlock()
	one := l.all[home.ID]
	if one == nil {
		one = &island{Home: home, at: make(chan struct{}, 1), turned: make(chan struct{}, 1)}
		l.all[home.ID] = one
	}
	return one
}

// Islands is how many homes may have a Locus: as many as there are islands in
// the network, or none where there is no image.
func (l *Loci) Islands() int {
	if l.Image == "" {
		return 0
	}
	return 1 << (islandSize - l.Net.Bits())
}

// addresses are the home's island, the machine's own address on it, which
// the home dials from, and the guard's, which it dials.
func (l *Loci) addresses(home store.Home) (island netip.Prefix, machine, guard netip.Addr) {
	first := l.Net.Addr().As4()
	number := uint32(first[0])<<24 | uint32(first[1])<<16 | uint32(first[2])<<8 | uint32(first[3])
	number += uint32(home.Island.V) << (32 - islandSize)
	at := netip.AddrFrom4([4]byte{byte(number >> 24), byte(number >> 16), byte(number >> 8), byte(number)})
	return netip.PrefixFrom(at, islandSize), at.Next(), at.Next().Next()
}

// fits fails unless the home has an island, and that is one of the network's:
// it may have been another network that it was given in.
func (l *Loci) fits(home store.Home) error {
	if !home.Island.Valid {
		return errors.New("the home has no island")
	}
	if home.Island.V >= int64(l.Islands()) {
		return fmt.Errorf("the home's island is number %d, and %s has %d", home.Island.V, l.Net, l.Islands())
	}
	return nil
}

func name(home store.Home, what string) string { return "cyfr-" + home.ID + "-" + what }

// The volumes of a home's Locus: what its programs keep, which is its own
// for good, the guard's socket, and what the keeper makes of its image.
const (
	kept   = "homes"
	socket = "guard-control"
	guest  = "guest"
)

// records is the folder among what is kept that a keeper has the record of each
// person's disk in, and makes before there is any.
const records = ".disks"

// Make makes the home's network, its volumes and its key.
func (l *Loci) Make(ctx context.Context, home store.Home) error {
	if l.Image == "" {
		return nil
	}
	if err := l.fits(home); err != nil {
		return err
	}
	if _, err := l.secret(home); err != nil {
		return err
	}
	if err := l.network(ctx, home); err != nil {
		return fmt.Errorf("the network of its Locus: %w", err)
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
	return l.Engine.call(ctx, http.MethodPost, "/networks/create", nil, map[string]any{
		"Name": name(home, "locus"), "Driver": "bridge", "Labels": map[string]string{label: home.ID},
		"IPAM": map[string]any{"Config": []any{map[string]string{"Subnet": at.String(), "Gateway": machine.String()}}},
	}, nil)
}

// Unmake takes all of it away, what the home's programs kept with it. The
// key goes with the home's folder.
func (l *Loci) Unmake(ctx context.Context, home store.Home) error {
	if !home.Island.Valid {
		return nil
	}
	one := l.of(home)
	done, err := one.takes(ctx)
	if err != nil {
		return err
	}
	defer done()
	if err := l.stop(ctx, home); err != nil {
		return fmt.Errorf("its Locus is there still: %w", err)
	}
	err = gone(l.Engine.call(ctx, http.MethodDelete, "/networks/"+name(home, "locus"), nil, nil, nil))
	for _, volume := range []string{kept, socket, guest} {
		err = errors.Join(err, gone(l.Engine.call(ctx, http.MethodDelete, "/volumes/"+name(home, volume), nil, nil, nil)))
	}
	if err != nil {
		return fmt.Errorf("what is left of its Locus: %w", err)
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	one.gone = true
	delete(l.all, home.ID)
	return nil
}

// known is what a Locus knows a home by, homes/<its id>.json: the secret that
// the two have, and what the home may have of the machine there, which is the
// container's to bound where the Locus is the home's own.
type known struct {
	MemoryBytes *int64 `json:"memory_bytes"`
	Processors  *int64 `json:"processors"`
	Secret      string `json:"secret"`
	Version     int    `json:"v"`
}

func (k known) text() []byte {
	text, _ := json.Marshal(k) // Of what it is made of, none fails.
	return text
}

// secret is the home's own, by which its Locus knows it. One that is not
// there is made, with the folders of the two.
func (l *Loci) secret(home store.Home) (string, error) {
	at := filepath.Join(home.Folder, folder)
	path := filepath.Join(at, "homes", home.ID+".json")
	text, err := ownFile(path)
	if errors.Is(err, fs.ErrNotExist) {
		var drawn [32]byte
		_, _ = rand.Read(drawn[:]) // It never fails.
		text = known{Secret: hex.EncodeToString(drawn[:]), Version: 1}.text()
		for of, mode := range map[string]fs.FileMode{at: 0o711, filepath.Dir(path): 0o700, filepath.Join(at, "public"): 0o755} {
			// Whatever this process's own mask is.
			if err := errors.Join(os.MkdirAll(of, 0o700), os.Chmod(of, mode)); err != nil {
				return "", err
			}
		}
		err = place(path, text)
	}
	if err != nil {
		return "", err
	}
	var is known
	if err := json.Unmarshal(text, &is); err != nil || !bytes.Equal(text, known{Secret: is.Secret, Version: 1}.text()) || !isSecret(is.Secret) {
		return "", fmt.Errorf("%s says no home", path)
	}
	return is.Secret, nil
}

// maxKnown is the most bytes the file of a home spans, as its Locus reads it.
const maxKnown = 4096

// ownFile is what the file at the path says, as the home's Locus reads it too:
// a regular file of this process's user's, which nobody else may open. What is
// no such file is only looked at, and neither followed nor waited for.
func ownFile(path string) ([]byte, error) {
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	about, err := file.Stat()
	if err != nil {
		return nil, err
	}
	of, _ := about.Sys().(*syscall.Stat_t)
	switch {
	case !about.Mode().IsRegular():
		return nil, fmt.Errorf("%s is no regular file", path)
	case of == nil || int(of.Uid) != os.Geteuid():
		return nil, fmt.Errorf("%s is another user's", path)
	case about.Mode().Perm()&0o077 != 0:
		return nil, fmt.Errorf("%s may be opened by others than its owner: its mode is %04o", path, about.Mode().Perm())
	}
	text, err := io.ReadAll(io.LimitReader(file, maxKnown+1))
	if err == nil && len(text) > maxKnown {
		err = fmt.Errorf("%s is longer than the file of a home", path)
	}
	return text, err
}

// isSecret is whether the text is 32 bytes in lowercase hexadecimal.
func isSecret(text string) bool {
	drawn, err := hex.DecodeString(text)
	return err == nil && len(drawn) == 32 && hex.EncodeToString(drawn) == text
}

// place has the file be there whole, or not at all, and be there after a power
// cut: whoever reads it reads it again while it is written.
func place(path string, text []byte) error {
	next := path + ".new"
	if err := removed(next); err != nil {
		return err
	}
	file, err := os.OpenFile(next, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o400)
	if err != nil {
		return err
	}
	_, err = file.Write(text)
	if err = errors.Join(err, file.Sync(), file.Close()); err == nil {
		err = os.Rename(next, path)
	}
	if err != nil {
		return errors.Join(err, removed(next))
	}
	in, err := os.Open(filepath.Dir(path))
	if err != nil {
		return err
	}
	return errors.Join(in.Sync(), in.Close())
}

// removed has nothing be at the path, where there may be nothing.
func removed(path string) error {
	if err := os.Remove(path); !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	return nil
}

// Endpoint is what the home is told of its Locus. One that has no island is
// told of none, and nor is one whose Locus would not know it, and both open all
// the same. The engine is not asked meanwhile: a home dials until it is
// answered.
func (l *Loci) Endpoint(home store.Home) *control.Locus {
	if l.Image == "" {
		return nil
	}
	secret, err := "", l.fits(home)
	if err == nil {
		secret, err = l.secret(home)
	}
	if err != nil {
		l.Log.Error("a home opens without a Locus", "home", home.ID, "why", err)
		return nil
	}
	_, _, guard := l.addresses(home)
	return &control.Locus{
		Address: netip.AddrPortFrom(guard, runtimePort).String(), Service: service, Secret: control.Secret(secret),
		Identities: filepath.Join(home.Folder, folder, "public", "locus.json"),
	}
}

// Begin has the home's Locus be there, and End has it be there no more.
func (l *Loci) Begin(home store.Home) { l.turn(home, true) }

func (l *Loci) End(home store.Home) {
	if home.Island.Valid {
		l.turn(home, false)
	}
}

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
		turns := one.turns
		l.mu.Unlock()
		last := l.isLast()
		err := l.be(one)
		l.mu.Lock()
		there, turned := one.there, one.turns != turns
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

// be has the island be as it is to be, by what was said last once nobody else is at
// it: whoever was before this may have ended it for good, and looked at what it
// left.
func (l *Loci) be(one *island) error {
	done, err := one.takes(l.ended)
	if err != nil {
		return err
	}
	defer done()
	l.mu.Lock()
	gone, there := one.gone, one.there
	l.mu.Unlock()
	if gone {
		return nil
	}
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

// Kept is the folder of what the home's programs keep, or nothing where no
// Locus of its ever had one. Nothing of its Locus is there any more that
// could change it.
func (l *Loci) Kept(ctx context.Context, home store.Home) (string, error) {
	if !home.Island.Valid {
		return "", nil
	}
	done, err := l.of(home).takes(ctx)
	if err != nil {
		return "", err
	}
	defer done()
	if err := l.stop(ctx, home); err != nil {
		return "", fmt.Errorf("its Locus is there still: %w", err)
	}
	var volume struct{ Mountpoint string }
	if err := gone(l.Engine.call(ctx, http.MethodGet, "/volumes/"+name(home, kept), nil, nil, &volume)); err != nil {
		return "", fmt.Errorf("what the home's programs keep: %w", err)
	}
	return volume.Mountpoint, nil
}

// Keeps is whether the home's programs keep anything: the volume of that has
// something in it beside the folder a keeper makes for its own records, or has a
// record there. It is asked of the disk. Of a home that is closed its Locus ends
// first, which may keep something until then; of any other nothing is ended for it,
// and there may be something a moment later.
func (l *Loci) Keeps(ctx context.Context, home store.Home, closed bool) (bool, error) {
	if !home.Island.Valid {
		return false, nil
	}
	if closed {
		done, err := l.of(home).takes(ctx)
		if err != nil {
			return false, err
		}
		defer done()
		if err := l.stop(ctx, home); err != nil {
			return false, fmt.Errorf("its Locus is there still: %w", err)
		}
	}
	var volume struct{ Mountpoint string }
	if err := gone(l.Engine.call(ctx, http.MethodGet, "/volumes/"+name(home, kept), nil, nil, &volume)); err != nil {
		return false, fmt.Errorf("what the home's programs keep: %w", err)
	}
	if volume.Mountpoint == "" {
		return false, nil
	}
	all, err := os.ReadDir(volume.Mountpoint)
	if err == nil && len(all) == 1 && all[0].Name() == records && all[0].IsDir() {
		all, err = os.ReadDir(filepath.Join(volume.Mountpoint, records))
	}
	if err != nil {
		return false, fmt.Errorf("what the home's programs keep is not to be looked at: %w", err)
	}
	return len(all) > 0, nil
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
	if _, err := l.secret(home); err != nil {
		return err
	}
	// An engine that was made anew has none of its networks.
	if err := l.network(ctx, home); err != nil && !isStatus(err, http.StatusConflict) {
		return fmt.Errorf("the network of its Locus: %w", err)
	}
	guard, err := l.run(ctx, home, "guard", l.guard(home))
	if err != nil {
		return err
	}
	// The keeper starts no role before the guard has every rule in place.
	if err := l.healthy(ctx, guard); err != nil {
		return err
	}
	_, err = l.run(ctx, home, "keeper", l.keeper(home, guard))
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
			if err := gone(l.Engine.callFor(ctx, what.within+answersWithin, http.MethodPost, "/containers/"+one.ID+"/stop", within, nil, nil)); err != nil {
				return fmt.Errorf("its %s: %w", what.name, err)
			}
			if err := gone(l.Engine.call(ctx, http.MethodDelete, "/containers/"+one.ID, url.Values{"force": {"1"}}, nil, nil)); err != nil {
				return fmt.Errorf("its %s: %w", what.name, err)
			}
		}
	}
	return nil
}
