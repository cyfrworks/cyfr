// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !directlaunch

package role

import (
	"encoding/json"
	"fmt"
	"reflect"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/wire/locusbackends"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

// backendsRead is a read's settings as locus_settings.json's backends
// section writes them.
type backendsRead struct {
	ControlKey string `json:"control_key"`
	SealKey    string `json:"seal_key"`
	Bind       string `json:"bind"`
	Port       int    `json:"port"`
	AttachDir  string `json:"attach_dir"`
	LogLevel   string `json:"log_level"`
	LogFormat  string `json:"log_format"`
}

type backendsVectors struct {
	Backends struct {
		Comment     string            `json:"comment"`
		Variables   []json.RawMessage `json:"variables"`
		Environment map[string]string `json:"environment"`
		Reads       []struct {
			Environment map[string]string `json:"environment"`
			Settings    backendsRead      `json:"settings"`
			Why         string            `json:"why"`
		} `json:"reads"`
		Refusals []struct {
			Environment map[string]string `json:"environment"`
			Message     string            `json:"message"`
			Why         string            `json:"why"`
		} `json:"refusals"`
	} `json:"backends"`
}

func loadBackends(t *testing.T) backendsVectors {
	t.Helper()
	var v backendsVectors
	wiretest.Load(t, "locus_settings.json", &v)
	return v
}

func (s BackendsSettings) asBackendsRead() backendsRead {
	return backendsRead{
		ControlKey: string(s.Keys.Control().AppendHex(nil)), SealKey: string(s.Keys.Seal().AppendHex(nil)),
		Bind: s.Bind, Port: s.Port, AttachDir: s.AttachDir, LogLevel: s.LogLevel, LogFormat: s.LogFormat,
	}
}

// backendsRow is a row of the names the role reads as the vector writes
// one, decoded as encoding/json decodes any value.
func backendsRow(v Variable) any {
	row := map[string]any{"name": v.Name, "setting": v.Setting, "default": v.Default}
	if v.Values != nil {
		row["accepted"] = v.Values
	} else {
		row["accepted"] = v.Accepted
	}
	if v.Required {
		row["required"] = true
	}
	if v.Max != 0 {
		row["min"], row["max"] = v.Min, v.Max
	}
	if v.MaxLength != 0 {
		row["max_length"] = v.MaxLength
	}
	b, _ := json.Marshal(row)
	var out any
	_ = json.Unmarshal(b, &out)
	return out
}

// The names the backends role reads are the vector's, in its order, each
// with what it accepts, its default and its range.
func TestTheBackendsRolesVariablesAreTheVectors(t *testing.T) {
	v := loadBackends(t).Backends
	if len(v.Variables) != len(backendsVariables) {
		t.Fatalf("the backends role reads %d names, the vector %d", len(backendsVariables), len(v.Variables))
	}
	for i, raw := range v.Variables {
		var want any
		_ = json.Unmarshal(raw, &want)
		if got := backendsRow(backendsVariables[i]); !reflect.DeepEqual(got, want) {
			t.Errorf("row %d is %v, the vector's %v", i, got, want)
		}
	}
}

// Every environment the vector reads is the backends settings it names:
// the keys derived from the configured key, every default and edge.
func TestEveryBackendsReadOfTheVectorIsTheRolesSettings(t *testing.T) {
	v := loadBackends(t).Backends
	if len(v.Reads) < 10 {
		t.Fatalf("only %d reads", len(v.Reads))
	}
	for _, read := range v.Reads {
		s, err := Backends(environ(read.Environment))
		if err != nil {
			t.Errorf("%s: refused: %v", read.Why, err)
			continue
		}
		if got := s.asBackendsRead(); got != read.Settings {
			t.Errorf("%s: read as %+v, the vector %+v", read.Why, got, read.Settings)
		}
	}
	root, _ := macenvelope.DecodeRoot(v.Environment["LOCUS_BACKENDS_KEY"])
	keys := locusbackends.NewKeys(root)
	if want := string(keys.Control().AppendHex(nil)); v.Reads[0].Settings.ControlKey != want {
		t.Errorf("the control key read is not the one the configured key derives")
	}
}

// Every environment the vector refuses is refused with its message, and
// no message shows the key.
func TestEveryBackendsRefusalOfTheVectorIsItsMessage(t *testing.T) {
	v := loadBackends(t).Backends
	if len(v.Refusals) < 25 {
		t.Fatalf("only %d refusals", len(v.Refusals))
	}
	key := strings.ToLower(v.Environment["LOCUS_BACKENDS_KEY"])
	for _, refusal := range v.Refusals {
		_, err := Backends(environ(refusal.Environment))
		if err == nil || err.Error() != refusal.Message {
			t.Errorf("%s: Backends answers %v, the vector %q", refusal.Why, err, refusal.Message)
			continue
		}
		if strings.Contains(strings.ToLower(err.Error()), key[:16]) {
			t.Errorf("%s: the refusal shows the key", refusal.Why)
		}
	}
}

// BackendsSettings show no key, configured or derived, in any format or
// in JSON.
func TestBackendsSettingsFormatWithoutTheKey(t *testing.T) {
	key := strings.Repeat("ab", 32)
	s, err := Backends([]string{"LOCUS_BACKENDS_KEY=" + key, "KEEPER_RUN_DIR=/run/keeper/backends"})
	if err != nil {
		t.Fatal(err)
	}
	control := string(s.Keys.Control().AppendHex(nil))
	for _, verb := range []string{"%v", "%+v", "%#v", "%s"} {
		shown := strings.ToLower(fmt.Sprintf(verb, s))
		if strings.Contains(shown, "abab") || strings.Contains(shown, control[:16]) || !strings.Contains(shown, "/run/keeper/backends") {
			t.Errorf("%s shows %s", verb, shown)
		}
	}
	if written, err := json.Marshal(s); err == nil {
		t.Errorf("JSON writes the settings as %s", written)
	}
}
