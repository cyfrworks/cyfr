// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"

	"github.com/cyfr/codex/internal/access"
)

// An update puts the release's Caddyfile in CYFR's folder where there was none.
// Once it has, it writes down beside its snapshot what it put there: a restore of
// the snapshot, which has no Caddyfile, takes that one away again, and any other is
// the person's own.

// laidRecord is that record, in the snapshot's folder: there only once the file is
// in place, and gone before the update takes the file back.
const laidRecord = "laid.json"

// laidFile is the Caddyfile an update put in the folder, as it stood then.
type laidFile struct {
	Folder string `json:"folder"`
	SHA256 string `json:"sha256"`
	Mode   string `json:"mode"`
	List   string `json:"list,omitempty"`
}

// asLaid is the Caddyfile f in the working directory as laidRecord has one.
func asLaid(f folderFile) (laidFile, error) {
	folder, err := os.Getwd()
	sum := sha256.Sum256(f.data)
	return laidFile{Folder: resolvedOr(folder), SHA256: hex.EncodeToString(sum[:]), Mode: fmt.Sprintf("%04o", f.mode), List: f.list}, err
}

// writeLaid records in the snapshot's folder dir that the update put f in place.
func writeLaid(dir string, f folderFile) error {
	laid, err := asLaid(f)
	if err != nil {
		return err
	}
	data, err := json.MarshalIndent(laid, "", "  ")
	if err != nil {
		return err
	}
	if err := writeNewFile(filepath.Join(dir, laidRecord), append(data, '\n')); err != nil {
		return err
	}
	return access.SyncDir(dir)
}

// dropLaid takes the record in dir back.
func dropLaid(dir string) error {
	if err := os.Remove(filepath.Join(dir, laidRecord)); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	return access.SyncDir(dir)
}

// laidStill reports whether the Caddyfile in the working directory is the one the
// update that took the snapshot put there, by its record, and is still as that
// left it: the bytes, the permissions and the access list, and no link.
func (s *snapshotFiles) laidStill() bool {
	data, err := os.ReadFile(s.path(laidRecord))
	if err != nil {
		return false
	}
	var laid laidFile
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&laid) != nil {
		return false
	}
	// It is the one record, and nothing is after it.
	if _, err := decoder.Token(); err != io.EOF {
		return false
	}
	if info, err := os.Lstat(caddyfile); err != nil || !info.Mode().IsRegular() {
		return false
	}
	f, err := folderFile{name: caddyfile, linked: true}.read()
	if err != nil {
		return false
	}
	now, err := asLaid(f)
	return err == nil && now == laid
}
