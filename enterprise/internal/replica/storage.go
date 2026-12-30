// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package replica is the hosting group's object storage, and what this node
// does with it: it holds the storage's key, and relays to each home what is
// that home's own there, which it does not read. The one thing it reads is a
// home's claim, which says whose the home is and names nobody and nothing
// that is in it.
//
// The storage has to hold a write to what has to be so for it: that nothing is
// there, or that very version. Two nodes would have one home otherwise, so one
// that does not is refused before any home is in it (Probe).
package replica

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"strings"
	"time"
)

// Is is what came of something that was asked of the storage.
type Is string

const (
	Done Is = "done"
	// Unmet is a write for which what had to be so was not.
	Unmet Is = "unmet"
	// Missing is a key there is nothing at.
	Missing Is = "missing"
	// Unknown is a write that may be done all the same, or be done later.
	Unknown Is = "unknown"
	// Refused is one that is not done and will not be.
	Refused Is = "refused"
)

// If is what has to be so of a key for a write: nothing where it is empty.
type If struct {
	// Absent is that nothing is there, and Is that this version is.
	Absent bool
	Is     string
}

// Body is so many bytes, that hash to Digest by SHA-256.
type Body struct {
	io.Reader
	Size   int64
	Digest string
}

// Listed is a key, and how long ago something was put there.
type Listed struct {
	Key string
	Age time.Duration
}

// Storage is where keys lead to bytes. A key is whole here, whosever it is.
type Storage interface {
	// Get is what is at the key, which whoever asked closes.
	Get(ctx context.Context, key string) (is Is, version string, body io.ReadCloser, size int64)
	// Put answers once nobody reads the body any more, however much of it was.
	Put(ctx context.Context, key string, body Body, when If) (is Is, version string)
	Delete(ctx context.Context, key string) Is
	// List is up to a page of the keys that begin so, in their order: those
	// after one, and whether there are more.
	List(ctx context.Context, under, after string) (is Is, page []Listed, more bool)
}

// ErrSilent is of a storage that did not answer, or not with what came of what
// it was asked: which was, is not known.
var ErrSilent = errors.New("the object storage does not answer")

// ErrUnheld is of a storage that takes a write whatever has to be so for it.
var ErrUnheld = errors.New("the object storage takes a write without what it asks to be so (If-None-Match and If-Match): two nodes would have one home by it, and none is kept there")

// Probe fails unless the storage holds every write to its condition, by a few
// at a key of this node's own.
func Probe(ctx context.Context, storage Storage, node string) (err error) {
	var random [8]byte
	_, _ = rand.Read(random[:])
	key := "probe/" + node + "-" + hex.EncodeToString(random[:])
	put := func(text string, when If) (Is, string) { return storage.Put(ctx, key, bodyOf([]byte(text)), when) }
	// What is written has nothing of anybody's, and is in nobody's way where it
	// stays: so that is waited for no longer than anything else, though the time
	// for all of it is over.
	cleans := func(key string) {
		clean, done := context.WithTimeout(context.WithoutCancel(ctx), smallWithin)
		defer done()
		_ = storage.Delete(clean, key)
	}
	if ctx.Err() != nil {
		return fmt.Errorf("%w: %w", ErrSilent, context.Cause(ctx)) // Nothing was written.
	}
	is, first := put("first", If{Absent: true})
	if is != Refused {
		defer cleans(key)
	}
	if is != Done {
		return failed("the first write to it", is)
	}
	for _, one := range []struct {
		what string
		when If
	}{{"a write where something is, that is to be where nothing is", If{Absent: true}}, {"a write in the place of a version that is not there", If{Is: `"00000000000000000000000000000000"`}}} {
		switch is, _ := put("wrong", one.when); is {
		case Unmet:
		case Done:
			return ErrUnheld
		default:
			return failed(one.what, is)
		}
	}
	is, second := put("second", If{Is: first})
	if is != Done {
		return failed("a write in the place of the version that is there", is)
	}
	if second == first {
		return ErrUnheld
	}
	switch is, _ := put("wrong", If{Is: first}); is {
	case Unmet:
	case Done:
		return ErrUnheld
	default:
		return failed("a write in the place of the version before", is)
	}
	is, version, body, _ := storage.Get(ctx, key)
	if is != Done {
		return failed("reading it", is)
	}
	defer body.Close()
	text, err := io.ReadAll(io.LimitReader(body, 16))
	if err != nil {
		return fmt.Errorf("%w: %w", ErrSilent, err) // It broke off, and says nothing.
	}
	if string(text) != "second" || version != second {
		return ErrUnheld
	}
	// And in the place of nothing, which is not to make it.
	gone := key + "-gone"
	if is, _ := storage.Put(ctx, gone, bodyOf([]byte("wrong")), If{Is: second}); is == Done {
		cleans(gone)
		return ErrUnheld
	} else if is != Missing && is != Unmet {
		return failed("a write in the place of nothing", is)
	}
	return nil
}

func failed(what string, is Is) error {
	if is == Refused {
		return fmt.Errorf("the object storage refuses %s: its key, its bucket or its region is not right", what)
	}
	return fmt.Errorf("%w: %s", ErrSilent, what)
}

// IsKey is whether a key is one: names with a slash between them, each of a
// letter, a digit, a dot, a dash or an underscore, and none that leads
// elsewhere.
func IsKey(key string) bool {
	for name := range strings.SplitSeq(key, "/") {
		if name == "" || name == "." || name == ".." || strings.ContainsFunc(name, func(r rune) bool {
			return !('a' <= r && r <= 'z' || 'A' <= r && r <= 'Z' || '0' <= r && r <= '9' || strings.ContainsRune("._-", r))
		}) {
			return false
		}
	}
	return true
}
