// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package checkpoint

import (
	"bytes"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"reflect"
)

// Manifest is what a checkpoint is: whose, of what, on what, and what its
// files hold. Nothing of a checkpoint is given to a VMM but by a manifest
// whose every line is what the keeper finds now.
type Manifest struct {
	Version int `json:"version"`
	// Keeper is the start of the keeper that wrote it (its boot id), and
	// Sequence the checkpoint's own among its disk's, never given twice.
	Keeper   string `json:"keeper"`
	Sequence uint64 `json:"sequence"`
	// Athanor is the person's, their home's id before their own
	// (locushomes.In), and Homes the kept homes their disk recorded.
	Athanor string   `json:"athanor"`
	Homes   []string `json:"homes"`
	// Incarnation is the disk's own identity (home.Disk.Incarnation), and
	// Disk what it held (Digest).
	Incarnation string `json:"disk_incarnation"`
	Disk        string `json:"disk"`
	// Memory and State are what the two files hold (Digest).
	Memory string `json:"memory"`
	State  string `json:"vmstate"`
	// Machine is what ran and what it ran on.
	Machine Machine `json:"machine"`
	// VM is which VM it is of, by the name the keeper drew as that booted,
	// GuestBoot the guest's own boot id, and Sessions every session that was
	// in it, by its id there.
	VM        string    `json:"vm_id"`
	GuestBoot string    `json:"guest_boot"`
	Sessions  []Session `json:"sessions"`
}

// Machine is a VM and what it can be resumed on: the same image, so the same
// VMM and guest kernel, on the same host.
type Machine struct {
	Image     string `json:"image"`
	Host      string `json:"host"`
	VCPUs     int    `json:"vcpus"`
	MemoryMiB int    `json:"memory_mib"`
	BootMiB   int    `json:"boot_mib"`
}

// Session is one session of a checkpoint's, as the host held it.
type Session struct {
	Guest   string `json:"guest"`
	Spawn   string `json:"spawn"`
	Subject string `json:"subject"`
	Kind    string `json:"kind"`
	Home    string `json:"home"`
	Packs   string `json:"packs"`
}

const manifestVersion = 1

// maxManifestBytes bounds a manifest: the homes of one disk and some tens of
// sessions.
const maxManifestBytes = 4 << 20

// ErrTampered is a manifest the key does not stand for.
var ErrTampered = errors.New("not a manifest this keeper wrote")

// ErrMismatch is a checkpoint that is not of what is there now.
var ErrMismatch = errors.New("the checkpoint is not of what is there now")

// mac is data under key.
func mac(key, data []byte) []byte {
	h := hmac.New(sha256.New, key)
	_, _ = h.Write([]byte("cyfr checkpoint manifest 1\x00"))
	_, _ = h.Write(data)
	return h.Sum(nil)
}

// seal is the manifest as it is written, and its code under key.
func (m Manifest) seal(key []byte) (data, code []byte, err error) {
	m.Version = manifestVersion
	if data, err = json.Marshal(m); err != nil {
		return nil, nil, err
	}
	return data, []byte(hex.EncodeToString(mac(key, data)) + "\n"), nil
}

// open is the manifest data holds, once code stands for it under key: not a
// byte of it is read before.
func open(key, data, code []byte) (Manifest, error) {
	said, err := hex.DecodeString(string(bytes.TrimSuffix(code, []byte("\n"))))
	if err != nil || !hmac.Equal(said, mac(key, data)) {
		return Manifest{}, ErrTampered
	}
	var m Manifest
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&m); err != nil || dec.More() || m.Version != manifestVersion {
		return Manifest{}, fmt.Errorf("%w: it does not read (%v)", ErrTampered, err)
	}
	return m, nil
}

// Matches answers nil where m is of what now says is there, every line but what
// the files hold, and names the lines that differ.
func (m Manifest) Matches(now Manifest) error {
	a, b := reflect.ValueOf(m), reflect.ValueOf(now)
	var differ []string
	for i := range a.NumField() {
		f := a.Type().Field(i)
		switch f.Name {
		case "Version", "Disk", "Memory", "State":
			continue
		}
		if !reflect.DeepEqual(a.Field(i).Interface(), b.Field(i).Interface()) {
			differ = append(differ, f.Tag.Get("json"))
		}
	}
	if len(differ) > 0 {
		return fmt.Errorf("%w: its %v differ", ErrMismatch, differ)
	}
	return nil
}
