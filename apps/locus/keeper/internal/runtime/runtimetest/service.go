// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtimetest

import (
	"encoding/hex"
	"os"
	"path/filepath"
	"testing"

	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
)

// ServiceKey is a worker service as a home knows it: its id and the worker
// key the home derives for it from its secret, from which the key an
// attempt's keys are sealed to comes.
type ServiceKey struct {
	ID     string
	worker macenvelope.Key
}

// Key is the key the home has with the service id.
func (h *Host) Key(id string) ServiceKey {
	root, ok := macenvelope.DecodeRoot(h.Secret)
	if !ok {
		h.t.Fatal("the home's secret does not read")
	}
	return ServiceKey{ID: id, worker: locushomes.RoleKey(root, "runtime", id)}
}

// Worker is the worker key itself, as the keeper gives it.
func (s ServiceKey) Worker() macenvelope.Key { return s.worker }

// Secrets are the worker key and the key derived from it as text in every
// form a key is written, which nothing the service says may carry.
func (s ServiceKey) Secrets() []string {
	var out []string
	for _, k := range []macenvelope.Key{s.worker, workerauth.DispatchSealKey(s.worker)} {
		raw, _ := hex.DecodeString(string(k.AppendHex(nil)))
		out = append(out, textsOf(raw)...)
	}
	return out
}

// Known writes the home's file in folder, so that the Locus of that folder
// knows it.
func (h *Host) Known(folder locushomes.Folder) {
	h.t.Helper()
	path := homeFile(folder, h.Home)
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		h.t.Fatal(err)
	}
	text, err := wirejson.Canonical(map[string]any{"memory_bytes": nil, "processors": nil, "secret": h.Secret, "v": 1})
	if err != nil {
		h.t.Fatal(err)
	}
	if err := locushomes.WriteFile(path, text, 0o400); err != nil {
		h.t.Fatal(err)
	}
}

// Forgotten removes the home's file from folder.
func (h *Host) Forgotten(folder locushomes.Folder) {
	h.t.Helper()
	if err := os.Remove(homeFile(folder, h.Home)); err != nil {
		h.t.Fatal(err)
	}
}

func homeFile(folder locushomes.Folder, home string) string {
	return filepath.Join(string(folder), "homes", home+".json")
}

// attemptKeysLabel is the label CYFR seals an attempt's keys to
// (workerauth.OpenAttemptKeys opens nothing sealed to another).
const attemptKeysLabel = "cyfr-locus/v1/runtime/attempt-keys"

// SealedKeys are a's keys as CYFR seals them for the service s: its
// attempt in base64url, a dot, and its call key then its seal key sealed
// under s's dispatch seal key to that attempt.
func SealedKeys(t testing.TB, s ServiceKey, a Attempt) string {
	t.Helper()
	attempt := map[string]any{}
	for k, v := range a.Keys.Attempt {
		if n, isCount := v.(uint64); isCount {
			v = int(n)
		}
		attempt[k] = v
	}
	named, err := wirejson.Write(attempt)
	if err != nil {
		t.Fatal(err)
	}
	plain := append(append([]byte{}, a.keyBytes[0]...), a.keyBytes[1]...)
	box, err := macenvelope.Seal(workerauth.DispatchSealKey(s.worker), attemptKeysLabel, workerauth.AttemptFields(), a.Keys.Attempt, plain)
	if err != nil {
		t.Fatal(err)
	}
	return macenvelope.EncodeURL(named) + "." + box
}
