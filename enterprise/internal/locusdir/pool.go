// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusdir

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// What is here is of a Locus that homes of other nodes are in as well: each is
// known by a credential that the node which has the home draws, and is told who the
// Locus is by that node, since it is not on this machine to read it.

// IsSecret is whether the text is a credential as a home's is drawn: 32 bytes, as 64 digits, each from 0
// to 9 or a letter from a to f.
func IsSecret(text string) bool {
	of, err := hex.DecodeString(text)
	return err == nil && len(of) == 32 && text == strings.ToLower(text)
}

// At is where a home dials the Locus that is at the host, and what the home knows
// it by.
func At(host, identities, secret string) *control.Locus {
	of := Locus{At: host}
	return &control.Locus{
		Address: of.dials(runtimePort), Builds: of.dials(buildsPort), Backends: of.dials(backendsPort),
		Service: service, Identities: identities, Secret: control.Secret(secret),
	}
}

// ErrShut is of a Locus that no home is to be known to any more.
var ErrShut = errors.New("the node is drained, and no home is known to its Locus")

// Give has the home of that id, which another node has, be known to the Locus by
// the secret, and by no other. It is there after a power cut once this answers.
func (l *Locus) Give(id, secret string) error {
	if !IsSecret(secret) || !homes.IsID(id) {
		return errors.New("it is no credential of a home")
	}
	l.gate.RLock()
	defer l.gate.RUnlock()
	if l.shut {
		return ErrShut
	}
	text, _ := json.Marshal(known{Secret: secret, Version: 1}) // Of what it is made of, none fails.
	return l.admit(store.Home{ID: id}, text)
}

// Take has the home of that id be known here no more, whoever has it.
func (l *Locus) Take(id string) error {
	if !homes.IsID(id) {
		return errors.New("it is no home's id")
	}
	return l.dismiss(store.Home{ID: id})
}

// Ends answers once the Locus can have nothing that runs of the home of that id, which is
// known here no more (Take).
func (l *Locus) Ends(ctx context.Context, id string) error {
	if !homes.IsID(id) {
		return errors.New("it is no home's id")
	}
	return l.ends(ctx, store.Home{ID: id})
}

// Shut has no home be known here from now on that is not yet, or lets homes in
// again. Whatever was on its way in is in once this answers.
func (l *Locus) Shut(is bool) {
	l.gate.Lock()
	defer l.gate.Unlock()
	l.shut = is
}

// mostText is how long a file of this folder is at the most that is read.
const mostText = 16 << 10

// reads is the text of the file of that name in the folder: a file itself, and no
// link to one, which an os.Root follows within itself whatever it is told.
func reads(folder *os.Root, name string) ([]byte, error) {
	is, err := folder.Lstat(name)
	if err != nil {
		return nil, err
	}
	wrong := fmt.Errorf("%s is no file that is read here", filepath.Join(folder.Name(), name))
	if !is.Mode().IsRegular() || is.Size() > mostText {
		return nil, wrong
	}
	from, err := folder.OpenFile(name, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	defer from.Close()
	// What was looked at is what is read.
	about, err := from.Stat()
	if err != nil {
		return nil, err
	}
	if !os.SameFile(is, about) {
		return nil, wrong
	}
	return io.ReadAll(io.LimitReader(from, mostText))
}

// Own is where a home of this node's dials its Locus, by the credential of the
// opening it is in, with the Locus's identities as their text. It is nil where the
// home has none.
func (l *Locus) Own(id string) (*control.Locus, error) {
	if l.At == "" || !homes.IsID(id) {
		return nil, nil
	}
	folder, err := l.enter(homesPart.name)
	if err != nil {
		return nil, err
	}
	defer folder.Close()
	text, err := reads(folder, credential(id))
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var is known
	if json.Unmarshal(text, &is) != nil || !IsSecret(is.Secret) {
		return nil, fmt.Errorf("the credential of the home %s does not read", id)
	}
	who, err := l.Who()
	if err != nil {
		return nil, err
	}
	return At(l.At, who, is.Secret), nil
}

// loci is who a home takes for its Locus, as public/locus.json has it.
type loci struct {
	Loci    map[string]locus `json:"loci"`
	Version int              `json:"v"`
}

type locus struct {
	Key string `json:"tls_key"`
}

// mostLoci is how many one file names at the most.
const mostLoci = 64

var isLocus = regexp.MustCompile(`^loc_[a-z0-9_-]{1,64}$`)

// IsIdentities is whether the text says whom a home takes for its Locus, in the one
// form that a home reads.
func IsIdentities(text string) bool {
	var is loci
	if len(text) > mostText || json.Unmarshal([]byte(text), &is) != nil || is.Version != 1 || len(is.Loci) == 0 || len(is.Loci) > mostLoci {
		return false
	}
	for name, of := range is.Loci {
		key, err := base64.RawURLEncoding.Strict().DecodeString(of.Key)
		if err != nil || len(key) != 32 || !isLocus.MatchString(name) {
			return false
		}
	}
	again, err := json.Marshal(is)
	return err == nil && bytes.Equal(again, []byte(text))
}

// Who is who the node's Locus is, by its own word, as the text that a home
// reads. It fails until the Locus has started once.
func (l *Locus) Who() (string, error) {
	folder, err := l.enter(publicPart.name)
	if err != nil {
		return "", err
	}
	defer folder.Close()
	text, err := reads(folder, identities)
	if errors.Is(err, fs.ErrNotExist) {
		return "", errors.New("the node's Locus has not said who it is yet: it has not started")
	}
	if err != nil {
		return "", err
	}
	if !IsIdentities(string(text)) {
		return "", errors.New("the node's Locus does not say who it is as a home reads it")
	}
	return string(text), nil
}

// Disks is how many disks the Locus keeps of all homes together, whoever has them.
// What is in the folder and is no home's counts as one: nobody says of it that it is
// not to be kept.
func (l *Locus) Disks() (count int64, err error) {
	kept, err := l.enter(privatePart.name, keptPart.name)
	if err != nil {
		return 0, err
	}
	defer kept.Close()
	all, err := names(kept)
	if err != nil {
		return 0, err
	}
	for _, name := range all {
		if !homes.IsID(name) {
			count++
			continue
		}
		disks, err := l.DisksOf(name)
		if err != nil {
			return 0, err
		}
		count += disks
	}
	return count, nil
}

// DisksOf is how many disks the Locus keeps of the home of that id, each of which
// has a record: whichever there are more of, since each is made and goes before the
// other.
func (l *Locus) DisksOf(id string) (int64, error) {
	kept, err := l.enter(privatePart.name, keptPart.name, id)
	if errors.Is(err, fs.ErrNotExist) {
		return 0, nil
	}
	if err != nil {
		return 0, err
	}
	defer kept.Close()
	all, err := names(kept)
	if err != nil {
		return 0, err
	}
	var disks, recorded int64
	for _, name := range all {
		switch name {
		case packs:
		case records:
			folder, err := enter(kept, name)
			if err != nil {
				return 0, err
			}
			in, err := names(folder)
			if err = errors.Join(err, folder.Close()); err != nil {
				return 0, err
			}
			recorded = int64(len(in))
		default:
			disks++
		}
	}
	return max(disks, recorded), nil
}

// KeepsOf is whether anything is kept here at the home's name, whatever it is.
func (l *Locus) KeepsOf(id string) (bool, error) {
	if !homes.IsID(id) {
		return false, errors.New("it is no home's id")
	}
	kept, err := l.enter(privatePart.name, keptPart.name)
	if err != nil {
		return false, err
	}
	defer kept.Close()
	if _, err := kept.Lstat(id); errors.Is(err, fs.ErrNotExist) {
		return false, nil
	} else if err != nil {
		return false, err
	}
	return true, nil
}

// KeptAt is the folder of what is kept here at the home's name, or empty where nothing is.
func (l *Locus) KeptAt(id string) (string, error) {
	if kept, err := l.KeepsOf(id); errors.Is(err, fs.ErrNotExist) || err == nil && !kept {
		return "", nil
	} else if err != nil {
		return "", err
	}
	return filepath.Join(l.Folder, privatePart.name, keptPart.name, id), nil
}

// Erase takes away what the programs of a home kept here, and answers once that is so after
// a power cut too. Whoever asks knows whose it is, and that the Locus has ended all it had
// of the home (GoneWithin): of one that is known to it still nothing is taken.
//
// While is asked to have what is kept be at the home's name no more, which takes no time
// however much there is, and does it unless the home is another's by then. It is deleted
// after that, when nobody finds it by the home's id.
func (l *Locus) Erase(id string, while func(do func() error) error) error {
	if !homes.IsID(id) {
		return errors.New("it is no home's id")
	}
	kept, err := l.enter(privatePart.name, keptPart.name)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	defer kept.Close()
	deletes := func() error { return errors.Join(kept.RemoveAll(gone+id), synced(kept)) }
	// What an earlier one was ended over.
	if err := deletes(); err != nil {
		return err
	}
	err = while(func() error {
		if knows, err := l.knows(id); err != nil {
			return err
		} else if knows {
			return errors.New("its Locus knows the home still")
		}
		if err := kept.Rename(id, gone+id); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return err
		}
		return nil
	})
	if err != nil {
		return err
	}
	return deletes()
}

// gone is what the name begins with of what is being deleted of a home.
const gone = ".gone-"

// knows is whether the Locus knows the home of that id.
func (l *Locus) knows(id string) (bool, error) {
	folder, err := l.enter(homesPart.name)
	if errors.Is(err, fs.ErrNotExist) {
		return false, nil // No home was ever known here.
	}
	if err != nil {
		return false, err
	}
	defer folder.Close()
	if _, err := folder.Lstat(credential(id)); errors.Is(err, fs.ErrNotExist) {
		return false, nil
	} else if err != nil {
		return false, err
	}
	return true, nil
}

// Free is how many bytes there is room for where disks are kept.
func (l *Locus) Free() (int64, error) {
	kept, err := l.enter(privatePart.name, keptPart.name)
	if err != nil {
		return 0, err
	}
	defer kept.Close()
	in, err := kept.Open(".")
	if err != nil {
		return 0, err
	}
	defer in.Close()
	var about unix.Statfs_t
	if err := unix.Fstatfs(int(in.Fd()), &about); err != nil {
		return 0, err
	}
	return int64(about.Bavail) * about.Bsize, nil
}

// Knows are the ids of the homes that the Locus knows, whoever has them.
func (l *Locus) Knows() (ids []string, err error) {
	folder, err := l.enter(homesPart.name)
	if err != nil {
		return nil, err
	}
	defer folder.Close()
	all, err := names(folder)
	if err != nil {
		return nil, err
	}
	for _, name := range all {
		if id, is := strings.CutSuffix(name, ".json"); is && homes.IsID(id) {
			ids = append(ids, id)
		}
	}
	return ids, nil
}

// Known is of homes that the Locus knows still.
type Known int

func (k Known) Error() string {
	return fmt.Sprintf("%d homes are known to its Locus still: those of this node that are open, each until it is closed", int(k))
}

// Empty waits until the Locus can have nothing of any home that runs or sleeps: it
// knows none, and has not for as long as it takes to end all it had of one. It is
// Known where it knows one. Whoever asks has it Shut.
func (l *Locus) Empty(ctx context.Context) error {
	folder, err := l.enter(homesPart.name)
	if err != nil {
		return err
	}
	defer folder.Close()
	all, err := names(folder)
	if err != nil {
		return err
	}
	if len(all) > 0 {
		return Known(len(all))
	}
	about, err := folder.Stat(".")
	if err != nil {
		return err
	}
	select {
	case <-time.After(l.left(about.ModTime(), func(string) bool { return true })):
		return nil
	case <-ctx.Done():
		return fmt.Errorf("its Locus is ending what it has: %w", context.Cause(ctx))
	}
}
