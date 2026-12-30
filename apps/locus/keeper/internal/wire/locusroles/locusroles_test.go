// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusroles

import (
	"encoding/json"
	"reflect"
	"testing"

	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

// Each Go role's row of contracts/vectors/locus_roles.json, found by its
// name and named once, is its Role as encoding/json writes it under Role's
// own tags, compared as JSON trees whose numbers are kept as written: a
// member either has and the other lacks, a null for a value, a number of
// another spelling, or a name of another case fails. Prima's test holds
// the table's order and the other rows.
func TestEachGoRoleIsTheTablesRow(t *testing.T) {
	var table struct {
		Roles []json.RawMessage `json:"roles"`
	}
	wiretest.Load(t, "locus_roles.json", &table)
	for _, role := range []Role{Runtime, Builds, Backends} {
		written, err := json.Marshal(role)
		if err != nil {
			t.Fatal(err)
		}
		want, err := wirejson.Read(written)
		if err != nil {
			t.Fatal(err)
		}
		rows := 0
		for _, raw := range table.Roles {
			row, err := wirejson.Read(raw)
			if err != nil {
				t.Fatal(err)
			}
			if named, _ := row.(map[string]any); named["name"] != role.Name {
				continue
			}
			rows++
			if !reflect.DeepEqual(row, want) {
				t.Errorf("the table's %s row %s\nthe package's %s", role.Name, raw, written)
			}
		}
		if rows != 1 {
			t.Fatalf("locus_roles.json names %d %s rows", rows, role.Name)
		}
		if role.Name != Backends.Name && (role.Memory.Unread != nil || role.KeptRoot != nil || role.GuestRoot != nil) {
			t.Errorf("%s keeps no unread bound, no kept folders and no machines: %+v", role.Name, role)
		}
	}
	if Backends.Memory.Unread == nil || Backends.KeptRoot == nil || Backends.GuestRoot == nil {
		t.Errorf("the backends role keeps an unread bound, kept folders and machines: %+v", Backends)
	}
	for _, role := range []Role{Runtime, Builds, Backends} {
		m := role.Memory
		if (m.BodiesShare == nil) != (m.Bodies == nil) || m.AnsweringShare != nil && m.Answering == nil {
			t.Errorf("%s bounds what it holds for its homes and no home's part of it, or the other way about: %+v", role.Name, m)
			continue
		}
		if m.BodiesShare != nil && 2**m.BodiesShare > *m.Bodies || m.AnsweringShare != nil && 2**m.AnsweringShare > *m.Answering {
			t.Errorf("one home may hold more than half of what %s has for every home: %+v", role.Name, m)
		}
	}
	if Backends.Memory.AnsweringShare == nil || Runtime.Memory.Answering != nil || Runtime.Memory.AnsweringShare != nil {
		t.Error("the backends role bounds a home's answers, and the runtime counts none, since it holds none whole")
	}
	if Builds.Memory.BodiesShare == nil || Backends.Memory.BodiesShare == nil || Runtime.Memory.BodiesShare == nil || 4**Runtime.Memory.BodiesShare > *Runtime.Memory.Bodies {
		t.Error("the builds and backends roles bound a home's requests, and the runtime what a home's runs ask, at a quarter")
	}
	if Builds.Memory.FetchReadBytes != nil || Backends.Memory.FetchReadBytes != nil || Runtime.Memory.FetchReadBytes == nil ||
		Builds.Memory.GoBytes != nil || Backends.Memory.GoBytes != nil || Runtime.Memory.GoBytes == nil {
		t.Error("only the runtime has the fetch's figures and what Go keeps its memory to")
	}
}
