// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusdir

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"maps"
	"os"
	"slices"
	"strings"
	"sync"
	"syscall"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
)

// Loci is the file by which the teller of one home knows whose word it is that a key is
// a recipient's (homes.LociFile), for one opening of a home that may be placed on other
// nodes: their Loci are in no public/ of this machine. It names the node's own Locus, as
// public/ has it now, and that of every other node at which something of the home may be.
// Where that is nobody there is no file, by which the teller discloses nothing.
//
// The home's own word has no part in it. The folder is root's, and neither of the
// home's users writes in it: so neither makes the file, writes in it, puts another in
// its place or takes it away, also while there is none. It is there whole or not at all.
type Loci struct {
	folder string
	log    *slog.Logger

	mu sync.Mutex
	// own is who the node's Locus is, or empty, and at who that of each other node is.
	own string
	at  map[string]string
	// owes is whether what is on the disk may be another thing than these say, and over
	// whether the opening is.
	owes, over bool
}

var (
	// ErrTwo is of a Locus that has the name of another, and another key.
	ErrTwo = errors.New("its Locus has the name of another that the home knows, and another key")
	// errMany is of more Loci than a home may have.
	errMany = fmt.Errorf("the home would have more than %d Loci", mostLoci)
	errOver = errors.New("the home has closed")
)

// BeginLoci has a home that opens know the node's own Locus alone, if that is anybody.
// What an opening before this one left is gone once it answers, or it fails.
func BeginLoci(folder string, own func() string, log *slog.Logger) (*Loci, error) {
	l := &Loci{folder: folder, log: log, own: own(), at: map[string]string{}}
	in, err := l.enter()
	if err != nil {
		return nil, err
	}
	defer in.Close()
	all, err := names(in)
	if err != nil {
		return nil, err
	}
	for _, name := range all {
		if strings.HasPrefix(name, homes.LociFile) {
			err = errors.Join(err, removed(in, name))
		}
	}
	if err = errors.Join(err, synced(in)); err != nil {
		return nil, fmt.Errorf("who its Loci were is there still: %w", err)
	}
	if err := l.writes(); err != nil {
		l.log.Error("a home opens and its teller knows no Locus yet", "folder", folder, "why", err)
	}
	return l, nil
}

// enter is the home's folder, which nobody but this user may write in.
func (l *Loci) enter() (*os.Root, error) {
	about, err := os.Lstat(l.folder)
	if err != nil {
		return nil, err
	}
	in, err := os.OpenRoot(l.folder)
	if err != nil {
		return nil, err
	}
	if err := same(in, about); err != nil {
		return nil, err
	}
	if about.Mode().Perm()&0o022 != 0 {
		return nil, errors.Join(fmt.Errorf("%s is not this user's alone to write in", l.folder), in.Close())
	}
	return in, nil
}

// Own has the node's own Locus be who it says that it is now, or nobody where that is
// empty: who is asked while nobody else writes, so that nothing older is written after
// it. What failed before is tried again by it.
func (l *Loci) Own(who func() string) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.over {
		return nil
	}
	is := who()
	if l.own == is && !l.owes {
		return nil
	}
	l.own = is
	return l.writes()
}

// Place has the Locus of the node be one of the home's. Where it fails it is none, and
// the others are as they were: nobody is told of a place there then.
func (l *Loci) Place(node, who string) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.over {
		return errOver
	}
	had, is := l.at[node]
	if is && had == who && !l.owes {
		return nil
	}
	others := maps.Clone(l.at)
	delete(others, node)
	if disputed(who, l.own, others) {
		return ErrTwo
	}
	with := maps.Clone(others)
	with[node] = who
	if _, err := merged(l.own, with); err != nil {
		return err
	}
	l.at = with
	err := l.writes()
	if err != nil {
		if l.at = others; is {
			others[node] = had
		}
		err = errors.Join(err, l.writes())
	}
	return err
}

// Leave has the Locus of the node be none of the home's any more. Where that cannot be
// written there is no file, and the teller discloses nothing before it can (Own).
func (l *Loci) Leave(node string) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	if _, is := l.at[node]; l.over || !is && !l.owes {
		return nil
	}
	delete(l.at, node)
	return l.writes()
}

// End takes the file away with the opening: no word of it does anything from then on.
func (l *Loci) End() error {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.over {
		return nil
	}
	l.over = true
	return l.clears()
}

// writes has the file say who they are. Where it fails there is none. It is called with
// mu.
func (l *Loci) writes() error {
	text, err := merged(l.own, l.at)
	if errors.Is(err, errMany) {
		// The node's own came to be another meanwhile: those that were placed stay.
		l.log.Error("a home has too many Loci, and the node's own is none of them", "folder", l.folder)
		text, err = merged("", l.at)
	}
	if err == nil && text == "" {
		err = l.clears()
	} else if err == nil {
		err = l.puts([]byte(text))
	}
	l.owes = err != nil
	if err != nil && text != "" {
		err = errors.Join(err, l.clears())
	}
	return err
}

func (l *Loci) clears() error {
	in, err := l.enter()
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	defer in.Close()
	return errors.Join(removed(in, homes.LociFile), synced(in))
}

// puts has the text take the place of what the file says, in one step.
func (l *Loci) puts(text []byte) error {
	in, err := l.enter()
	if err != nil {
		return err
	}
	defer in.Close()
	var random [8]byte
	_, _ = rand.Read(random[:]) // It never fails.
	next := homes.LociFile + "." + hex.EncodeToString(random[:])
	file, err := in.OpenFile(next, os.O_WRONLY|os.O_CREATE|os.O_EXCL|syscall.O_NOFOLLOW, 0o400)
	if err != nil {
		return err
	}
	_, err = file.Write(text)
	// Whatever this process's own mask is, the teller is another user, and reads it.
	if err = errors.Join(err, file.Chmod(0o444), file.Sync(), file.Close()); err == nil {
		err = in.Rename(next, homes.LociFile)
	}
	if err != nil {
		return errors.Join(err, removed(in, next))
	}
	return synced(in)
}

// lociOf are the Loci that the text names, which IsIdentities holds of or is empty.
func lociOf(text string) (is loci) {
	if text != "" {
		_ = json.Unmarshal([]byte(text), &is)
	}
	return is
}

// disputed is whether the text gives a name to one Locus that any of the others gives to
// another.
func disputed(text, own string, at map[string]string) bool {
	mine := lociOf(text).Loci
	for _, other := range said(own, at) {
		for name, of := range lociOf(other).Loci {
			if is, both := mine[name]; both && is != of {
				return true
			}
		}
	}
	return false
}

// said is what each of them says.
func said(own string, at map[string]string) []string {
	return slices.AppendSeq([]string{own}, maps.Values(at))
}

// merged is all of them together, in the one form that a teller reads, or empty where
// they are none. A name that two of them have by two keys is nobody's: the node's own
// Locus may come to say so of itself at any time, and no key is taken for another's.
//
// So many as there may be are always within the bytes that a teller reads.
func merged(own string, at map[string]string) (string, error) {
	is, two := loci{Loci: map[string]locus{}, Version: 1}, map[string]bool{}
	for _, text := range said(own, at) {
		for name, of := range lociOf(text).Loci {
			if had, both := is.Loci[name]; both && had != of {
				two[name] = true
			}
			is.Loci[name] = of
		}
	}
	maps.DeleteFunc(is.Loci, func(name string, _ locus) bool { return two[name] })
	if len(is.Loci) == 0 {
		return "", nil
	}
	if len(is.Loci) > mostLoci {
		return "", errMany
	}
	text, err := json.Marshal(is)
	return string(text), err
}
