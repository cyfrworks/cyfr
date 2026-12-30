// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusbackends

import (
	"maps"
	"slices"
	"sort"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
)

// Pool is the keeper's pool every backends session's spawn draws from.
const Pool = "backends"

// Spawn is the keeper's spawn request of a session opened as o, of the
// program p of the owner's athanor, in place, with the program's opened
// environment env (Prima's text, "Opening a session"): its command run by
// /bin/sh with the open's arguments as its own, a terminal told
// TerminalType unless its environment names TERM and given its size, a
// kept program's home and cap and whether its sessions share, the program's
// hosts and, for an open naming packs, the person's packs. One that is apart is
// given none of env and shares nothing. Its id and attach are the keeper
// client's to add.
func Spawn(p Program, o *Open, env map[string]string, place, athanor string) protocol.Request {
	vars := make(map[string]string, len(env)+1)
	if !o.Apart {
		maps.Copy(vars, env)
	}
	req := protocol.Request{
		Place: place,
		Pool:  Pool,
		Argv:  append([]string{"/bin/sh", "-c", p.Command + ` "$@"`, "sh"}, o.Argv...),
		Env:   vars,
		Hosts: slices.Clone(p.Hosts),
	}
	if o.Mode == "terminal" {
		if _, named := vars["TERM"]; !named {
			vars["TERM"] = TerminalType
		}
		rows, cols := o.Rows, o.Cols
		req.Pty = &protocol.PtySize{Rows: &rows, Cols: &cols}
	}
	if p.Home == "kept" {
		req.HomeMode, req.Home, req.Shared = protocol.HomeKept, o.HomeID, p.Shared && !o.Apart
		req.Apart = o.Apart
		if p.HomeMaxBytes != nil {
			bound := *p.HomeMaxBytes
			req.HomeMaxBytes = &bound
		}
	}
	if o.Packs != "" {
		req.Packs = &protocol.SpawnPacks{Athanor: athanor, Digest: o.Packs}
	}
	return req
}

// spawnCodes are the keeper's spawn refusals a backends open answers as
// they are; every other is unavailable but no_memory.
var spawnCodes = []string{protocol.CodeHomeOverCap, protocol.CodeCapacity, protocol.CodeHostsUnresolved, protocol.CodeGuardUnavailable}

// SpawnRefusal is the backends code an open answers when the keeper
// refused its spawn with keeperCode: no_memory, a start in its person's VM
// that VM had no room for, is capacity carrying the keeper's held, as a
// place's is. None is a crash.
func SpawnRefusal(keeperCode string) string {
	if keeperCode == protocol.CodeNoMemory {
		return "capacity"
	}
	if slices.Contains(spawnCodes, keeperCode) {
		return keeperCode
	}
	return "unavailable"
}

// PlaceRefusal is the backends code an open answers when the keeper
// refused its place with keeperCode: capacity, carrying the keeper's held,
// for room, else unavailable.
func PlaceRefusal(keeperCode string) string {
	if keeperCode == protocol.CodeNoMemory {
		return "capacity"
	}
	return "unavailable"
}

// ReadEnvironment reads a sync's environment, opened or as it came, against its programs:
// a JSON object naming exactly the programs, each an object naming exactly
// that program's variables, every value a string. ok is false for any
// other, which refuses the sync bad_request.
func ReadEnvironment(plaintext []byte, programs []Program) (env map[string]map[string]string, ok bool) {
	v, err := wirejson.Read(plaintext)
	whole, isObject := v.(map[string]any)
	if err != nil || !isObject || len(whole) != len(programs) {
		return nil, false
	}
	env = make(map[string]map[string]string, len(programs))
	for _, p := range programs {
		block, isObject := whole[p.Name].(map[string]any)
		if !isObject || len(block) != len(p.EnvNames) {
			return nil, false
		}
		vars := make(map[string]string, len(block))
		for _, name := range p.EnvNames {
			value, isText := block[name].(string)
			if !isText {
				return nil, false
			}
			vars[name] = value
		}
		env[p.Name] = vars
	}
	return env, true
}

// Secrets are an opened environment's credential values, the values every
// answer of its owner is masked with: every variable's but those
// LiteralEnvNames names, in byte order.
func Secrets(env map[string]map[string]string) []string {
	var secrets []string
	for _, vars := range env {
		for name, value := range vars {
			if !slices.Contains(LiteralEnvNames, name) {
				secrets = append(secrets, value)
			}
		}
	}
	sort.Strings(secrets)
	return secrets
}
