// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

// Package packview keeps each person's packs as the keeper's own
// read-only copy, one generation for each set digest the control plane
// names, which a space binds at /run/cyfr/scrolls (package stage).
//
// A generation is <dir>/<a>/<d>/, where dir is .packs in the kept root of the
// athanor's home (home.Kept.PacksOf), so that one home's packs are in no other's
// folder, <a> the athanor's folder name, its disk's too (home.Person), and <d> the
// set digest's hex. Its files are mode 0444, or 0555 with the executable bit; its
// folders 0555. dir and each <a> are 0711: a
// space's first process builds its files as the session's uid, which
// passes through them by name and lists neither. Everything is the
// keeper's own.
//
// A generation is written by a put: a stream of parts, in order, of a
// ustar archive whose first entry is the manifest, ManifestName, read
// before any file: one line for each file of the generation, {path, size,
// sha256, executable}, path being <pack>/<path inside the pack>. The
// keeper extracts as the parts land into a folder of that put's own,
// .<d>.<random>.part, and refuses at once, from the manifest before a file
// lands and from each file as it lands: a first entry that is not the
// manifest, a manifest past MaxManifestBytes or that does not read or
// names a path twice, a set past MaxSetFiles or MaxSetBytes, a pack past
// MaxPackFiles, a file past MaxFileBytes (each size checked
// before it is added: a negative one, or one that would carry a sum past
// its bound, is refused), a pack's name past MaxNameBytes, a path inside
// its pack past MaxPathBytes, as the store counts it, or with an empty, "."
// or ".." segment, a pack's record (RecordName at a pack's root), an entry
// that is not a regular file (a link, a folder, a device), a mode beyond
// the executable bit, a file the manifest does not name or names otherwise
// (size, SHA-256, executable bit), a file named twice, and a byte after the
// archive's end. At the last part every manifest line must have been
// written; the files and folders are made read only, the filesystem synced
// and the folder renamed to <d>/, which records the generation complete. A
// refused put leaves nothing.
//
// The keeper recomputes neither a pack's revision digest nor the set's:
// the manifest proves the files written are the files the control plane
// sent, and the generation is named by the digest the control plane gave.
//
// A hold names an athanor, a start's lifetime and a digest, and holds that
// generation for HoldFor from when it is taken, whether or not that
// start's session has ended since; a live spawn that names a generation
// holds it from its Acquire to its release. At each hold the keeper
// removes every generation of that athanor but the one named that no hold
// and no live spawn holds: a generation goes at the first start after its
// last session has ended and its start's hold has passed, and every
// generation of a person goes with their disk (Remove): from the removal's
// first step (Close) to its record's removal (Open) the store takes no put,
// hold or acquire of theirs. At most one put of an athanor is in progress, and MaxPuts
// in all, a put counting from its first part until it has settled: its
// folder gone or renamed to its generation. A put is dropped with its
// folder IdleFor after its last part, HoldFor after its first, or at its
// owner's end, a put being finished among them, or one whose folder is still
// being made. A put is registered before its folder is made and leaves the
// register after that is gone, so the keeper's start removes every one an
// earlier keeper left by its name alone (Sweep).
//
// A home's packs' folder is made by the first put of one of its people, not at
// the keeper's start: a kept root that cannot take it leaves the keeper serving
// every program that loads no packs, each hold answered missing and each put
// refused (ErrNoStore), which the start it was for takes as packs not made ready.
package packview

import (
	"archive/tar"
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
)

// Bounds of a generation, a home's own (crates/opus/src/core/packs.rs), which
// the shared vectors' pack_bounds pin on both sides: what a home
// hands a program is within them, so the keeper's own count can only agree
// with it.
const (
	MaxSetFiles  = 8192
	MaxSetBytes  = 128 << 20
	MaxPackFiles = 2048
	// MaxFileBytes bounds one file, the store's bound on a write.
	MaxFileBytes = 20_000_000
	// MaxNameBytes bounds a pack's name, a segment of the store's path.
	MaxNameBytes = 240
	// MaxPathBytes bounds a path inside its pack, as the store counts it.
	MaxPathBytes = 255
	// MaxPuts is the most puts in progress at once, of every home's people.
	MaxPuts = 16
)

// MaxManifestBytes bounds the manifest by the set's bounds alone:
// MaxSetFiles lines, each as long as a line can be, with the longest pack
// name and path and a size of MaxFileBytes's digits, in the object around
// them.
var MaxManifestBytes = func() int64 {
	longest, err := json.Marshal(Line{
		Path:   strings.Repeat("a", MaxNameBytes) + "/" + strings.Repeat("b", MaxPathBytes),
		Size:   MaxFileBytes,
		SHA256: "sha256:" + strings.Repeat("0", 64),
	})
	empty, err2 := json.Marshal(Manifest{Files: []Line{}})
	if err != nil || err2 != nil {
		panic("the manifest's bound does not marshal")
	}
	// Each line but the last carries its comma.
	return int64(len(empty) + MaxSetFiles*(len(longest)+1) - 1)
}()

// ManifestName is the stream's first entry; RecordName a pack's record,
// which never leaves the store.
const (
	ManifestName = ".cyfr-packs.json"
	RecordName   = ".cyfr-pack.json"
)

// HoldFor is how long a hold holds its generation: beyond the open's
// preparation bound (a home waits 310 s for an open, Operation::within_ms of
// crates/opus/src/locus/backends/mod.rs). IdleFor is how long a put may go
// without a part: a start sends its parts one after another, each within
// milliseconds of the last's answer, and another start of the person's that met
// the put waits up to 60 s, holding again every 500 ms
// (crates/opus/src/programs/packs.rs), so a put its start abandoned is dropped,
// and that start puts, well inside its wait. The shared vectors' pack_waits pin
// IdleFor and both of that start's waits.
const (
	HoldFor = 10 * time.Minute
	IdleFor = 10 * time.Second
)

// Put answers.
const (
	Taken = "taken"
	Held  = "held"
)

// ErrRefused refuses a put: its stream, a bound, its order or its state.
var ErrRefused = errors.New("packs refused")

// ErrNoStore refuses a put whose store's folder cannot be made or is no
// folder of the keeper's own.
var ErrNoStore = errors.New("the packs' folder cannot be made")

// ErrUnderWay refuses a put's first part while another put of its athanor
// is under way: its start holds again once that put has ended.
var ErrUnderWay = errors.New("a put of its athanor is under way")

// ErrFull refuses a put's first part while MaxPuts are under way, each
// ending within its own bound, so no person holds another's start past it.
var ErrFull = errors.New("the most puts at once are under way")

// ErrAbsent refuses an Acquire of a generation that is not complete.
var ErrAbsent = errors.New("no such generation")

// ErrInUse refuses a Remove while a live spawn holds a generation of the
// person's.
var ErrInUse = errors.New("a generation of the person's packs is in use")

// ErrClosed refuses a put, a hold or an acquire of a person whose disk is
// being removed (Close).
var ErrClosed = errors.New("the person's disk is being removed")

var (
	hexDigest = regexp.MustCompile(`^[0-9a-f]{64}$`)
	partName  = regexp.MustCompile(`^\.[0-9a-f]{64}\.[0-9a-f]{16}\.part$`)
)

// Line is one file of the manifest.
type Line struct {
	Path       string `json:"path"`
	Size       int64  `json:"size"`
	SHA256     string `json:"sha256"`
	Executable bool   `json:"executable"`
}

// Manifest is the stream's first entry.
type Manifest struct {
	Files []Line `json:"files"`
}

// Owner is whose puts are whose: a role's connection. Its End drops every
// put it has and refuses every put it begins after; Store.mu guards it.
type Owner struct{ ended bool }

type hold struct {
	digest string
	until  time.Time
}

type putKey struct{ athanor, digest, lifetime string }

// put is one put in progress. Its folder is made and it is registered in
// one step under Store.mu. Whichever comes first of its commit and its drop
// claims it, once, under Store.mu, and it leaves the register, under
// Store.mu too, once its claimant has settled it: its folder gone or the
// generation. So every put folder is a registered put's, or an earlier
// keeper's (Sweep). settled closes once it has left the register.
type put struct {
	// mu serializes its parts.
	mu    sync.Mutex
	key   putKey
	owner *Owner
	dir   string
	// made says dir is there, the put's to remove: from its making (prepare)
	// until it is its generation (place).
	made    bool
	next    uint64
	pipe    *io.PipeWriter
	result  chan error
	exited  chan struct{}
	settled chan struct{}
	// idle drops it IdleFor after its last part, until drops it HoldFor
	// after its first whether or not parts keep arriving.
	idle    *time.Timer
	until   *time.Timer
	touched atomic.Int64
	// gone says it is claimed; Store.mu guards it.
	gone bool
}

// Store is the keeper's packs.
type Store struct {
	kept home.Kept
	now  func() time.Time
	// putFor is how long a put may run from its first part: HoldFor.
	putFor time.Duration

	// finishing, when set, is called once a put's commit has claimed it,
	// before it syncs: a test's pause.
	finishing func()
	// preparing, when set, is called once a put is in the register, before its
	// folders are made: a test's pause.
	preparing func()
	// remove is removeTree, which a test holds.
	remove func(path string) error

	// mu is never held while a home's folder is made, a folder emptied or the
	// volume synced, which a slow disk makes as slow as it is: the keeper takes
	// it under its own lock (package serve). A put is registered under it and
	// its folders made after (begin); what goes is taken from its place under it
	// (away) and removed after (empty).
	mu    sync.Mutex
	holds map[string]map[string]hold // athanor -> lifetime -> hold
	live  map[string]map[string]int  // athanor -> <d> -> live spawns
	// puts is the register: every put from its registration until it has
	// settled, claimed or not.
	puts map[*put]struct{}
	// left are the folders of no put and no generation that could not be
	// removed, by whose they are: the person's next Hold tries again (clean).
	left map[string]map[string]struct{}
	// closed holds each person, by their athanor, whose disk is being removed
	// (Close): their put, hold and acquire are refused under mu, the lock
	// under which Remove takes their puts and holds, so a put either is
	// registered before the close, and Remove drops it, or is refused.
	closed map[string]bool
}

// New is the store of the packs under the kept root, of which it touches
// nothing: a home's folder is made by the first put that needs it (ensure), so a
// keeper whose kept root cannot take it boots and serves every program that loads
// no packs, and only a put is refused.
func New(kept home.Kept) *Store {
	return &Store{kept: kept, now: time.Now, putFor: HoldFor, remove: removeTree, holds: map[string]map[string]hold{}, live: map[string]map[string]int{}, puts: map[*put]struct{}{}, left: map[string]map[string]struct{}{},
		closed: map[string]bool{}}
}

// Sweep removes every put folder an earlier keeper left, and all it had taken
// from its place and not yet removed (away), at the keeper's start; a home whose packs' folder is not there has none to remove. One whose
// is no folder of the keeper's own is passed over, and is its error.
func (s *Store) Sweep() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	homes, err := s.kept.Homes()
	for _, of := range append([]string{""}, homes...) {
		err = errors.Join(err, s.sweep(of))
	}
	return err
}

// sweep is Sweep of the home of's; s.mu is held.
func (s *Store) sweep(of string) error {
	if err := s.usable(of); err != nil {
		if absent(err) {
			return nil
		}
		return err
	}
	dir := s.dir(of)
	people, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	for _, p := range people {
		if partName.MatchString(p.Name()) {
			if err := s.remove(filepath.Join(dir, p.Name())); err != nil {
				return err
			}
			continue
		}
		if !hexDigest.MatchString(p.Name()) {
			continue
		}
		entries, err := os.ReadDir(filepath.Join(dir, p.Name()))
		if err != nil {
			return err
		}
		for _, e := range entries {
			if partName.MatchString(e.Name()) {
				if err := s.remove(filepath.Join(dir, p.Name(), e.Name())); err != nil {
					return err
				}
			}
		}
	}
	return nil
}

// dir is the packs' folder of the home of.
func (s *Store) dir(of string) string { return filepath.Join(s.kept.Of(of).Root, home.PacksDir) }

// usable answers why the packs' folder of the home of cannot be read now: it or
// the home's is absent, or no folder of the keeper's own (a link, or an entry
// another uid made in the kept root first), which is no store.
func (s *Store) usable(of string) error {
	if err := s.kept.CheckFolder(of); err != nil {
		return err
	}
	dir := s.dir(of)
	var st unix.Stat_t
	if err := unix.Lstat(dir, &st); err != nil {
		return err
	}
	if st.Mode&unix.S_IFMT != unix.S_IFDIR || int(st.Uid) != os.Geteuid() {
		return fmt.Errorf("%s is not a folder of the keeper's own", dir)
	}
	return nil
}

// ensure makes the packs' folder of the home of, 0711, when it is not there yet,
// and answers why it cannot be one. It waits for the disk where it makes the
// home's own folder: s.mu is not held.
func (s *Store) ensure(of string) error {
	dir := s.dir(of)
	if err := s.kept.MakeFolder(of); err != nil {
		return fmt.Errorf("%w: %v", ErrNoStore, err)
	}
	if err := os.Mkdir(dir, 0o711); err != nil && !errors.Is(err, fs.ErrExist) {
		return fmt.Errorf("%w: %v", ErrNoStore, err)
	}
	if err := s.usable(of); err != nil {
		return fmt.Errorf("%w: %v", ErrNoStore, err)
	}
	if err := os.Chmod(dir, 0o711); err != nil {
		return fmt.Errorf("%w: %v", ErrNoStore, err)
	}
	return nil
}

// homeOf is the home whose packs' folder athanor's are in.
func homeOf(athanor string) string {
	of, _ := locushomes.Of(athanor)
	return of
}

// absent says err finds nothing there: no entry, or a path through one
// that is no folder.
func absent(err error) bool {
	return errors.Is(err, fs.ErrNotExist) || errors.Is(err, unix.ENOTDIR)
}

// digestHex is a set digest's folder name, <d>: "sha256:" and its hex.
func digestHex(digest string) (string, bool) {
	h, ok := strings.CutPrefix(digest, "sha256:")
	return h, ok && hexDigest.MatchString(h)
}

// Path is the generation's folder.
func (s *Store) Path(athanor, digest string) string {
	d, _ := digestHex(digest)
	return filepath.Join(s.kept.PacksOf(athanor), d)
}

// Hold holds the generation athanor and digest name for lifetime when it
// is complete, and answers whether it is, once every generation of athanor
// that the cleanup rule lets go is removed.
func (s *Store) Hold(athanor, lifetime, digest string) (bool, error) {
	d, ok := digestHex(digest)
	if !ok {
		return false, ErrRefused
	}
	s.mu.Lock()
	held, gone, err := s.hold(athanor, lifetime, d)
	s.mu.Unlock()
	for _, path := range gone {
		err = errors.Join(err, s.empty(athanor, path))
	}
	return held && err == nil, err
}

// empty removes the folder at path, athanor's and no generation or put, and
// remembers one it could not (left). s.mu is not held.
func (s *Store) empty(athanor, path string) error {
	err := s.remove(path)
	if err != nil {
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.left[athanor] == nil {
			s.left[athanor] = map[string]struct{}{}
		}
		s.left[athanor][path] = struct{}{}
	}
	return err
}

// hold is Hold but for the removals, whose folders it answers, taken from
// their places; s.mu is held.
func (s *Store) hold(athanor, lifetime, d string) (held bool, gone []string, err error) {
	if s.closed[athanor] {
		return false, nil, ErrClosed
	}
	s.expire()
	if s.usable(homeOf(athanor)) != nil {
		return false, nil, nil
	}
	if gone, err = s.clean(athanor, d); err != nil {
		return false, gone, err
	}
	path := filepath.Join(s.kept.PacksOf(athanor), d)
	info, err := os.Lstat(path)
	switch {
	case absent(err):
		return false, gone, nil
	case err != nil:
		return false, gone, err
	case !info.IsDir():
		return false, gone, fmt.Errorf("%s is not a folder", path)
	}
	s.holdLocked(athanor, lifetime, d)
	return true, gone, nil
}

func (s *Store) holdLocked(athanor, lifetime, d string) {
	if s.holds[athanor] == nil {
		s.holds[athanor] = map[string]hold{}
	}
	s.holds[athanor][lifetime] = hold{digest: d, until: s.now().Add(HoldFor)}
}

// expire forgets every hold past its time; s.mu is held.
func (s *Store) expire() {
	now := s.now()
	for athanor, byLifetime := range s.holds {
		for lt, h := range byLifetime {
			if !now.Before(h.until) {
				delete(byLifetime, lt)
			}
		}
		if len(byLifetime) == 0 {
			delete(s.holds, athanor)
		}
	}
}

// away takes the generation or the person's folder at path from its place,
// into a put folder's name beside it, which no hold and no put finds and the
// next keeper's start removes, and answers where it is; s.mu is held.
func away(path string) (string, error) {
	to, err := partOf(path)
	if err != nil {
		return "", err
	}
	return to, os.Rename(path, to)
}

// partOf is a name of a put folder's form for what goes to or leaves path,
// beside it and nothing's yet.
func partOf(path string) (string, error) {
	var suffix [8]byte
	if _, err := rand.Read(suffix[:]); err != nil {
		return "", err
	}
	return filepath.Join(filepath.Dir(path), "."+filepath.Base(path)+"."+hex.EncodeToString(suffix[:])+".part"), nil
}

// clean takes from its place every generation of athanor's but named that no
// hold and no live spawn holds, and answers where each is, with those left that
// an earlier removal could not remove, its caller's to remove (empty); s.mu is
// held. A put folder is never its: each is a registered put's or its
// claimant's to remove (put).
func (s *Store) clean(athanor, named string) (gone []string, err error) {
	for path := range s.left[athanor] {
		gone = append(gone, path)
	}
	delete(s.left, athanor)
	person := s.kept.PacksOf(athanor)
	entries, err := os.ReadDir(person)
	if absent(err) {
		return gone, nil
	}
	if err != nil {
		return gone, err
	}
	kept := map[string]bool{named: true}
	for _, h := range s.holds[athanor] {
		kept[h.digest] = true
	}
	for d, n := range s.live[athanor] {
		if n > 0 {
			kept[d] = true
		}
	}
	for _, e := range entries {
		if name := e.Name(); hexDigest.MatchString(name) && !kept[name] {
			path, err := away(filepath.Join(person, name))
			if err != nil {
				return gone, err
			}
			gone = append(gone, path)
		}
	}
	return gone, nil
}

// Acquire holds a complete generation for a live spawn: its folder, whether
// it holds no pack, and the release the spawn's end calls once.
func (s *Store) Acquire(athanor, digest string) (path string, empty bool, release func(), err error) {
	d, ok := digestHex(digest)
	if !ok {
		return "", false, nil, ErrAbsent
	}
	path = s.Path(athanor, digest)
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed[athanor] {
		return "", false, nil, ErrClosed
	}
	if s.usable(homeOf(athanor)) != nil {
		return "", false, nil, ErrAbsent
	}
	f, err := os.Open(path)
	if absent(err) {
		return "", false, nil, ErrAbsent
	}
	if err != nil {
		return "", false, nil, err
	}
	names, err := f.Readdirnames(1)
	_ = f.Close()
	if err != nil && !errors.Is(err, io.EOF) {
		return "", false, nil, err
	}
	if s.live[athanor] == nil {
		s.live[athanor] = map[string]int{}
	}
	s.live[athanor][d]++
	var once sync.Once
	release = func() {
		once.Do(func() {
			s.mu.Lock()
			defer s.mu.Unlock()
			if s.live[athanor][d]--; s.live[athanor][d] <= 0 {
				delete(s.live[athanor], d)
			}
			if len(s.live[athanor]) == 0 {
				delete(s.live, athanor)
			}
		})
	}
	return path, len(names) == 0, release, nil
}

// Put applies one part of the put of athanor's digest for lifetime, made
// by owner: seq 0 begins it, every later seq must follow the last, and the
// last ends it. A seq 0 of a key in progress begins it again, its first
// put dropped; one of an athanor with another put under way is refused
// ErrUnderWay, and one while MaxPuts are under way ErrFull. It answers Taken, or Held once
// the generation is complete and held for lifetime.
func (s *Store) Put(owner *Owner, athanor, lifetime, digest string, seq uint64, last bool, part []byte) (string, error) {
	d, ok := digestHex(digest)
	if !ok {
		return "", ErrRefused
	}
	key := putKey{athanor, digest, lifetime}
	var p *put
	if seq == 0 {
		var err error
		if p, err = s.begin(owner, key, d); err != nil {
			return "", err
		}
	} else {
		// Every part reads the closed set under mu, as begin does for the
		// first: a put registered before its person was closed takes no
		// part after it (Close).
		s.mu.Lock()
		closed := s.closed[athanor]
		p = s.current(key)
		s.mu.Unlock()
		if closed {
			return "", ErrClosed
		}
		if p == nil || p.owner != owner {
			return "", ErrRefused
		}
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	s.mu.Lock()
	gone := p.gone
	s.mu.Unlock()
	if gone || p.next != seq {
		s.drop(p, ErrRefused)
		return "", ErrRefused
	}
	defer func() { p.touched.Store(s.now().UnixNano()) }()
	if len(part) > 0 {
		if _, err := p.pipe.Write(part); err != nil {
			s.drop(p, err)
			return "", ErrRefused
		}
	}
	p.next++
	if !last {
		return Taken, nil
	}
	_ = p.pipe.Close()
	if err := <-p.result; err != nil {
		s.drop(p, err)
		return "", ErrRefused
	}
	if err := s.commit(p, d); err != nil {
		if errors.Is(err, ErrClosed) {
			return "", ErrClosed
		}
		return "", ErrRefused
	}
	return Held, nil
}

// begin registers a put of key, in one step under s.mu; a put of the same key
// in progress, not yet claimed, is claimed in that step, and begin goes on once
// it has settled. Any other put of the athanor in the register, one being
// finished or dropped among them, refuses it ErrUnderWay. Its folders are made
// after, s.mu let go, and only then, unless it was claimed, its owner ended or
// its person was closed meanwhile, does it take its stream: whoever claims it
// before waits for that (settle), so no folder of it is made after its end.
func (s *Store) begin(owner *Owner, key putKey, d string) (*put, error) {
	person := s.kept.PacksOf(key.athanor)
	dir, err := partOf(filepath.Join(person, d))
	if err != nil {
		return nil, err
	}
	r, w := io.Pipe()
	p := &put{
		key: key, owner: owner, pipe: w,
		dir:    dir,
		result: make(chan error, 1), exited: make(chan struct{}), settled: make(chan struct{}),
	}
	p.touched.Store(s.now().UnixNano())
	s.mu.Lock()
	old := s.current(key)
	err = func() error {
		if owner.ended {
			return ErrRefused
		}
		if s.closed[key.athanor] {
			return ErrClosed
		}
		for q := range s.puts {
			if q != old && q.key.athanor == key.athanor {
				return ErrUnderWay
			}
		}
		if old == nil && len(s.puts) >= MaxPuts {
			return ErrFull
		}
		return nil
	}()
	replaced := err == nil && old != nil && s.claim(old)
	if err == nil {
		s.puts[p] = struct{}{}
	}
	s.mu.Unlock()
	if replaced {
		s.settle(old, errors.New("begun again"))
	}
	if err != nil {
		return nil, err
	}
	if s.preparing != nil {
		s.preparing()
	}
	if err := s.takes(p, s.prepare(p)); err != nil {
		// Nothing extracts: whoever claimed it settles it now.
		close(p.exited)
		s.drop(p, err)
		return nil, err
	}
	go func() {
		// A refusal, a byte after the archive's end among them, ends the
		// writer's next write at once.
		err := Extract(r, p.dir)
		_ = r.CloseWithError(err)
		p.result <- err
		close(p.exited)
	}()
	return p, nil
}

// prepare makes p's folder, and the person's and the home's where they are not
// there yet. s.mu is not held.
func (s *Store) prepare(p *put) error {
	if err := s.ensure(homeOf(p.key.athanor)); err != nil {
		return err
	}
	// A space's first process passes through the person's folder as the
	// session's uid, whatever the keeper's umask.
	person := filepath.Dir(p.dir)
	if err := os.Mkdir(person, 0o711); err != nil && !errors.Is(err, fs.ErrExist) {
		return err
	}
	if err := os.Chmod(person, 0o711); err != nil {
		return err
	}
	if err := os.Mkdir(p.dir, 0o700); err != nil {
		return err
	}
	p.made = true
	return nil
}

// takes starts p's clocks, its folders made as err says, and answers why it
// takes no stream.
func (s *Store) takes(p *put, err error) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	switch {
	case s.closed[p.key.athanor]:
		return ErrClosed
	case p.gone || p.owner.ended:
		return ErrRefused
	case err != nil:
		return err
	}
	p.touched.Store(s.now().UnixNano())
	p.idle = time.AfterFunc(IdleFor, func() { s.idled(p) })
	p.until = time.AfterFunc(s.putFor, func() { s.drop(p, errors.New("past its bound")) })
	return nil
}

// idled drops p once IdleFor has passed since its last part.
func (s *Store) idled(p *put) {
	if left := IdleFor - s.now().Sub(time.Unix(0, p.touched.Load())); left > 0 {
		p.idle.Reset(left)
		return
	}
	s.drop(p, errors.New("idle"))
}

// current is the put of key in progress that no one has claimed; s.mu is
// held.
func (s *Store) current(key putKey) *put {
	for p := range s.puts {
		if p.key == key && !p.gone {
			return p
		}
	}
	return nil
}

// claim claims p, once, and answers whether this call did: the claimant
// settles it, and it stays in the register until then; s.mu is held.
func (s *Store) claim(p *put) bool {
	if p.gone {
		return false
	}
	p.gone = true
	return true
}

// leave takes settled p out of the register and closes its settled; it
// needs s.mu not held.
func (s *Store) leave(p *put) {
	s.mu.Lock()
	delete(s.puts, p)
	s.mu.Unlock()
	close(p.settled)
}

// drop ends p and removes its folder, and returns once that is done,
// whoever ended it; it needs neither lock held.
func (s *Store) drop(p *put, why error) {
	s.mu.Lock()
	mine := s.claim(p)
	s.mu.Unlock()
	if mine {
		s.settle(p, why)
	}
	<-p.settled
}

// settle ends what p claimed has running: its clocks, where it has begun to
// take its stream, its writer and, once its folders are made and its extraction
// has returned, its folder.
func (s *Store) settle(p *put, why error) {
	if p.idle != nil {
		p.idle.Stop()
		p.until.Stop()
	}
	_ = p.pipe.CloseWithError(why)
	<-p.exited
	s.unmake(p)
	s.leave(p)
}

// unmake removes p's folder where it has one (made): its claimant's, once
// nothing makes it or writes to it.
func (s *Store) unmake(p *put) {
	if p.made {
		_ = s.empty(p.key.athanor, p.dir)
	}
}

// commit claims p, makes its files read only, syncs, and renames its
// folder to the generation, which it then holds for p's lifetime; a
// generation another put made first is kept and p's folder removed, and a
// put whose owner ended meanwhile is dropped. p leaves the register once
// that is done. Its extraction has returned. p.mu is held.
func (s *Store) commit(p *put, d string) error {
	s.mu.Lock()
	mine := s.claim(p)
	s.mu.Unlock()
	if !mine {
		<-p.settled
		return ErrRefused
	}
	defer s.leave(p)
	p.idle.Stop()
	p.until.Stop()
	if s.finishing != nil {
		s.finishing()
	}
	err := readOnly(p.dir)
	if err == nil {
		err = syncDir(p.dir)
	}
	if err == nil {
		err = s.place(p, d)
	}
	s.unmake(p)
	return err
}

// place renames p's folder, whole, to its generation and holds that for p's
// lifetime. Where another put made it first that one is held, and p's folder
// is left for its caller to remove, as at any error.
func (s *Store) place(p *put, d string) error {
	athanor := p.key.athanor
	s.mu.Lock()
	defer s.mu.Unlock()
	if p.owner.ended {
		return errors.New("its role ended")
	}
	// A person closed since the part's own reading takes no generation.
	if s.closed[athanor] {
		return ErrClosed
	}
	err := os.Rename(p.dir, s.Path(athanor, p.key.digest))
	if err != nil && !errors.Is(err, fs.ErrExist) && !errors.Is(err, unix.ENOTEMPTY) {
		return err
	}
	// Renamed, it is the generation's; beside another's it is still p's.
	p.made = err != nil
	s.holdLocked(athanor, p.key.lifetime, d)
	return nil
}

func syncDir(dir string) error {
	f, err := os.Open(dir)
	if err != nil {
		return err
	}
	err = unix.Syncfs(int(f.Fd()))
	_ = f.Close()
	return err
}

// End drops every put owner made, one being finished among them, and
// refuses every put it begins from now: its role's process ended. It
// returns once no put of owner is in the register and none of their
// folders is left.
func (s *Store) End(owner *Owner) {
	s.mu.Lock()
	owner.ended = true
	var mine []*put
	for p := range s.puts {
		if p.owner == owner {
			mine = append(mine, p)
		}
	}
	s.mu.Unlock()
	for _, p := range mine {
		s.drop(p, errors.New("its role ended"))
	}
}

// Close refuses every put, every part of one, every hold and every acquire
// of athanor's from now until Open: the keeper's index closes a person
// whose record it takes marked as being removed (package serve). A put
// already registered takes no part after it, and is Remove's to drop.
func (s *Store) Close(athanor string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.closed[athanor] = true
}

// Open takes athanor's puts, holds and acquires again: their disk's record
// is gone, so the removal is over.
func (s *Store) Open(athanor string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.closed, athanor)
}

// Remove removes every generation of athanor's packs and forgets their
// holds, closing them first (Close) and dropping every put of theirs in
// the register: the person's disk goes with them (package serve). Closed,
// none registers after, so once the drops have returned none is left. It
// is refused as ErrInUse, and removes nothing, while a live spawn holds a
// generation of the person's. A person with no packs, and a store not yet
// made, have none to remove.
func (s *Store) Remove(athanor string) error {
	s.mu.Lock()
	s.closed[athanor] = true
	var theirs []*put
	for p := range s.puts {
		if p.key.athanor == athanor {
			theirs = append(theirs, p)
		}
	}
	s.mu.Unlock()
	for _, p := range theirs {
		s.drop(p, errors.New("the person's disk is removed"))
	}
	person := s.kept.PacksOf(athanor)
	if err := s.takeAway(athanor, person); err != nil {
		if absent(err) {
			return nil
		}
		return err
	}
	// What an earlier removal of theirs had taken away and did not remove
	// goes with it.
	dir := filepath.Dir(person)
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	for _, e := range entries {
		if strings.HasPrefix(e.Name(), "."+filepath.Base(person)+".") {
			if err := s.remove(filepath.Join(dir, e.Name())); err != nil {
				return err
			}
		}
	}
	return syncDir(dir)
}

// takeAway forgets athanor's holds and takes their folder of packs from its
// place, where they have one: it is refused ErrInUse while a live spawn holds a
// generation in it.
func (s *Store) takeAway(athanor, person string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.live[athanor]) > 0 {
		return ErrInUse
	}
	delete(s.holds, athanor)
	delete(s.left, athanor)
	if err := s.usable(homeOf(athanor)); err != nil {
		return err
	}
	if _, err := away(person); err != nil && !absent(err) {
		return err
	}
	return nil
}

// Extract reads a generation's stream from r into dir, as the package
// doc says, and answers why it refused it.
func Extract(r io.Reader, dir string) error {
	tr := tar.NewReader(r)
	hdr, err := tr.Next()
	if err != nil {
		return fmt.Errorf("the stream holds no manifest: %w", err)
	}
	if hdr.Typeflag != tar.TypeReg || hdr.Name != ManifestName || hdr.Size > MaxManifestBytes {
		return errors.New("the stream's first entry is not its manifest")
	}
	lines, err := readManifest(tr, hdr.Size)
	if err != nil {
		return err
	}
	for {
		hdr, err := tr.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return err
		}
		if hdr.Typeflag != tar.TypeReg {
			return fmt.Errorf("%q is not a regular file", hdr.Name)
		}
		line, ok := lines[hdr.Name]
		if !ok {
			return fmt.Errorf("%q is not in the manifest, or is there twice", hdr.Name)
		}
		delete(lines, hdr.Name)
		if hdr.Mode&^0o755 != 0 {
			return fmt.Errorf("%q has a mode beyond the executable bit", hdr.Name)
		}
		if hdr.Size != line.Size || (hdr.Mode&0o100 != 0) != line.Executable {
			return fmt.Errorf("%q is not its manifest line", hdr.Name)
		}
		if err := writeFile(dir, line, tr); err != nil {
			return err
		}
	}
	if len(lines) > 0 {
		return fmt.Errorf("%d files of the manifest are not in the stream", len(lines))
	}
	var after [1]byte
	switch _, err := io.ReadFull(r, after[:]); {
	case err == nil:
		return errors.New("bytes follow the archive's end")
	case !errors.Is(err, io.EOF):
		return err
	}
	return nil
}

func readManifest(r io.Reader, size int64) (map[string]Line, error) {
	data, err := io.ReadAll(io.LimitReader(r, size))
	if err != nil {
		return nil, err
	}
	var m Manifest
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&m); err != nil || dec.More() || m.Files == nil {
		return nil, errors.New("the manifest does not read")
	}
	if len(m.Files) > MaxSetFiles {
		return nil, fmt.Errorf("the set holds %d files, past %d", len(m.Files), MaxSetFiles)
	}
	lines := make(map[string]Line, len(m.Files))
	packFiles := map[string]int{}
	var setBytes int64
	for _, l := range m.Files {
		pack, err := checkPath(l.Path)
		if err != nil {
			return nil, err
		}
		if _, dup := lines[l.Path]; dup {
			return nil, fmt.Errorf("the manifest names %q twice", l.Path)
		}
		if !strings.HasPrefix(l.SHA256, "sha256:") || !hexDigest.MatchString(l.SHA256[7:]) {
			return nil, fmt.Errorf("the manifest's line of %q does not read", l.Path)
		}
		// Each size is checked against what its sums have left before it
		// is added, so no sum passes its bound or wraps.
		switch {
		case l.Size < 0:
			return nil, fmt.Errorf("the manifest's line of %q has a negative size", l.Path)
		case l.Size > MaxFileBytes:
			return nil, fmt.Errorf("the file %q is past %d bytes", l.Path, MaxFileBytes)
		case packFiles[pack] >= MaxPackFiles:
			return nil, fmt.Errorf("pack %q holds more than %d files", pack, MaxPackFiles)
		case l.Size > MaxSetBytes-setBytes:
			return nil, fmt.Errorf("the set holds more than %d bytes", MaxSetBytes)
		}
		lines[l.Path] = l
		packFiles[pack]++
		setBytes += l.Size
	}
	return lines, nil
}

// checkPath checks a manifest path, <pack>/<path inside the pack>, and
// answers its pack. The bounds are a home's own: on the path inside the pack
// and on the pack's name, one segment.
func checkPath(path string) (string, error) {
	if !utf8.ValidString(path) || strings.ContainsRune(path, 0) {
		return "", fmt.Errorf("the path %q does not read", path)
	}
	segments := strings.Split(path, "/")
	if len(segments) < 2 {
		return "", fmt.Errorf("the path %q names no file of a pack", path)
	}
	if len(segments[0]) > MaxNameBytes {
		return "", fmt.Errorf("the pack's name of %q is past %d bytes", path, MaxNameBytes)
	}
	if inside := len(path) - len(segments[0]) - 1; inside > MaxPathBytes {
		return "", fmt.Errorf("the path %q is past %d bytes inside its pack", path, MaxPathBytes)
	}
	for _, seg := range segments {
		if seg == "" || seg == "." || seg == ".." {
			return "", fmt.Errorf("the path %q has an empty, \".\" or \"..\" segment", path)
		}
	}
	if len(segments) == 2 && segments[1] == RecordName {
		return "", fmt.Errorf("the path %q is a pack's record", path)
	}
	return segments[0], nil
}

// writeFile writes one file under dir, made new, its folders made as it
// needs them, and checks its bytes against its line.
func writeFile(dir string, line Line, r io.Reader) error {
	target := filepath.Join(dir, filepath.FromSlash(line.Path))
	if err := os.MkdirAll(filepath.Dir(target), 0o700); err != nil {
		return err
	}
	f, err := os.OpenFile(target, os.O_WRONLY|os.O_CREATE|os.O_EXCL|unix.O_NOFOLLOW, 0o600)
	if err != nil {
		return fmt.Errorf("%q: %w", line.Path, err)
	}
	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(f, h), io.LimitReader(r, line.Size))
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		return err
	}
	if n != line.Size || "sha256:"+hex.EncodeToString(h.Sum(nil)) != line.SHA256 {
		return fmt.Errorf("%q is not its manifest line", line.Path)
	}
	mode := os.FileMode(0o444)
	if line.Executable {
		mode = 0o555
	}
	return os.Chmod(target, mode)
}

// readOnly makes every folder under dir, dir itself among them, 0555.
func readOnly(dir string) error {
	var dirs []string
	err := filepath.WalkDir(dir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			dirs = append(dirs, path)
		}
		return nil
	})
	if err != nil {
		return err
	}
	sort.Sort(sort.Reverse(sort.StringSlice(dirs)))
	for _, d := range dirs {
		if err := os.Chmod(d, 0o555); err != nil {
			return err
		}
	}
	return nil
}

// removeTree removes path and everything under it, making each folder
// writable first, since a generation's are 0555 and a keeper that is not
// root cannot remove from them.
func removeTree(path string) error {
	err := filepath.WalkDir(path, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			if errors.Is(err, fs.ErrNotExist) {
				return nil
			}
			return err
		}
		if d.IsDir() {
			if err := os.Chmod(p, 0o700); !errors.Is(err, fs.ErrNotExist) {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return err
	}
	return os.RemoveAll(path)
}

// Stream writes the complete generation at path as a put's stream, which
// Extract reads back to the same files: its manifest first, then every
// file in the manifest's order, each of mode 0644, or 0755 with the
// executable bit. A keeper puts its own copy of a generation into a
// person's VM so, over that VM's control connection (package serve): the
// guest's keeper checks the stream as this one checks a role's.
func Stream(path string, w io.Writer) error {
	var lines []Line
	err := filepath.WalkDir(path, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			return nil
		}
		info, err := d.Info()
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() {
			return fmt.Errorf("%s is not a regular file", p)
		}
		rel, err := filepath.Rel(path, p)
		if err != nil {
			return err
		}
		f, err := os.Open(p)
		if err != nil {
			return err
		}
		h := sha256.New()
		n, err := io.Copy(h, f)
		_ = f.Close()
		if err != nil {
			return err
		}
		lines = append(lines, Line{Path: filepath.ToSlash(rel), Size: n, SHA256: "sha256:" + hex.EncodeToString(h.Sum(nil)),
			Executable: info.Mode().Perm()&0o100 != 0})
		return nil
	})
	if err != nil {
		return err
	}
	if lines == nil {
		lines = []Line{}
	}
	sort.Slice(lines, func(i, j int) bool { return lines[i].Path < lines[j].Path })
	manifest, err := json.Marshal(Manifest{Files: lines})
	if err != nil {
		return err
	}
	tw := tar.NewWriter(w)
	if err := tw.WriteHeader(&tar.Header{Name: ManifestName, Mode: 0o644, Size: int64(len(manifest)), Typeflag: tar.TypeReg, Format: tar.FormatPAX}); err != nil {
		return err
	}
	if _, err := tw.Write(manifest); err != nil {
		return err
	}
	for _, line := range lines {
		mode := int64(0o644)
		if line.Executable {
			mode = 0o755
		}
		if err := tw.WriteHeader(&tar.Header{Name: line.Path, Mode: mode, Size: line.Size, Typeflag: tar.TypeReg, Format: tar.FormatPAX}); err != nil {
			return err
		}
		f, err := os.Open(filepath.Join(path, filepath.FromSlash(line.Path)))
		if err != nil {
			return err
		}
		_, err = io.Copy(tw, io.LimitReader(f, line.Size))
		_ = f.Close()
		if err != nil {
			return err
		}
	}
	return tw.Close()
}
