// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package store

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
)

// A restore of the whole machine is under way for as long as there is a mark that says
// so, in a file of its own beside hostd.db. That is what the restore puts back, and it
// says what was so before: the mark is no part of a snapshot, and holds each home that
// comes back, until the home's own restore is declared.

// restoring is what the mark says: whose restore was declared since it was made.
type restoring struct {
	Declared []string `json:"declared"`
}

// markOf is where the mark is of the hostd.db at path, wherever that may lead.
func markOf(path string) string { return filepath.Join(filepath.Dir(path), "restoring.json") }

// BeginRestore has a restore of the machine be under way whose hostd.db is at path, or is
// to be, and nobody's be declared yet. It is on the disk once this answers.
func BeginRestore(path string) error { return marks(markOf(path), restoring{Declared: []string{}}) }

// marks has the mark say that, whole or not at all.
func marks(at string, is restoring) error {
	text, err := json.Marshal(is)
	if err != nil {
		return err
	}
	file, err := os.OpenFile(at+".new", os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	_, err = file.Write(append(text, '\n'))
	if err := errors.Join(err, file.Sync(), file.Close()); err != nil {
		return err
	}
	if err := os.Rename(at+".new", at); err != nil {
		return err
	}
	return syncFolder(filepath.Dir(at))
}

// marked is what the mark says, or nil where there is none. One that does not read is no
// reason to take it that there is none.
func marked(at string) (*restoring, error) {
	text, err := os.ReadFile(at)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	is := new(restoring)
	if err == nil {
		err = json.Unmarshal(text, is)
	}
	if err != nil {
		return nil, fmt.Errorf("%s says that a restore is under way, and not of whom: %w; `cyfr-hostd node bar` begins it anew", at, err)
	}
	return is, nil
}

// Restoring is whether a restore of the whole machine is under way.
func (s *Store) Restoring() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.restoring != nil
}

// Held is whether a restore of the whole machine is under way, and that of the home is
// not declared.
func (s *Store) Held(id string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.restoring != nil && !slices.Contains(s.restoring.Declared, id)
}

// BeginRestore has a restore of the whole machine be under way from now on, and nobody's
// be declared.
func (s *Store) BeginRestore() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.says(restoring{Declared: []string{}})
}

// says has the mark say that. It is called with mu.
func (s *Store) says(is restoring) error {
	if err := marks(s.mark, is); err != nil {
		return err
	}
	s.restoring = &is
	return nil
}

// EndRestore has the restore of the machine be over.
func (s *Store) EndRestore() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := os.Remove(s.mark); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	if err := syncFolder(filepath.Dir(s.mark)); err != nil {
		return err
	}
	s.restoring = nil
	return nil
}

// Declared writes down that the restore of a home that was barred is declared: it is
// closed, and its next opening runs the restore. Where one of the whole machine is under
// way, the home is held by that no more.
func (s *Store) Declared(id string) error {
	if err := s.change(id, "state = ?, declared = 1", Closed); err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.restoring == nil || slices.Contains(s.restoring.Declared, id) {
		return nil
	}
	return s.says(restoring{Declared: append(slices.Clone(s.restoring.Declared), id)})
}
