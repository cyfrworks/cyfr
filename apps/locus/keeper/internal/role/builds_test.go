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

	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

// buildsRead is a read's settings as locus_settings.json's builds section
// writes them.
type buildsRead struct {
	RequestKey    string  `json:"request_key"`
	Bind          string  `json:"bind"`
	Port          int     `json:"port"`
	TimeoutMs     int     `json:"timeout_ms"`
	MaxConcurrent int     `json:"max_concurrent"`
	CargoSeed     *string `json:"cargo_seed" wire:"required,null"`
	LogLevel      string  `json:"log_level"`
	LogFormat     string  `json:"log_format"`
}

// buildsVariable is a variables row, its accepted and its default read as
// encoding/json reads any value, so a row compares whole.
type buildsVariable struct {
	Name      string          `json:"name"`
	Setting   string          `json:"setting"`
	Accepted  json.RawMessage `json:"accepted"`
	Default   json.RawMessage `json:"default"`
	Required  bool            `json:"required" wire:"optional"`
	Min       *int            `json:"min"`
	Max       *int            `json:"max"`
	MaxLength *int            `json:"max_length"`
}

type buildsVectors struct {
	Builds struct {
		Comment     string            `json:"comment"`
		Variables   []buildsVariable  `json:"variables"`
		Environment map[string]string `json:"environment"`
		Reads       []struct {
			Environment map[string]string `json:"environment"`
			Settings    buildsRead        `json:"settings"`
			Why         string            `json:"why"`
		} `json:"reads"`
		Refusals []struct {
			Environment map[string]string `json:"environment"`
			Message     string            `json:"message"`
			Why         string            `json:"why"`
		} `json:"refusals"`
	} `json:"builds"`
}

func loadBuilds(t *testing.T) buildsVectors {
	t.Helper()
	var v buildsVectors
	wiretest.Load(t, "locus_settings.json", &v)
	return v
}

func (s BuildsSettings) asVector() buildsRead {
	r := buildsRead{RequestKey: string(s.RequestKey.AppendHex(nil)), Bind: s.Bind, Port: s.Port, TimeoutMs: s.TimeoutMs, MaxConcurrent: s.MaxConcurrent, LogLevel: s.LogLevel, LogFormat: s.LogFormat}
	if s.CargoSeed != "" {
		r.CargoSeed = &s.CargoSeed
	}
	return r
}

// asRow is a row as the vector writes it: a whole number's range, and its
// longest spelling where it has one.
func asRow(v Variable) map[string]any {
	accepted := any(v.Accepted)
	if v.Values != nil {
		list := make([]any, len(v.Values))
		for i, value := range v.Values {
			list[i] = value
		}
		accepted = list
	}
	def := v.Default
	if n, ok := def.(int); ok {
		def = float64(n)
	}
	row := map[string]any{"name": v.Name, "setting": v.Setting, "accepted": accepted, "default": def, "required": v.Required}
	if v.Max != 0 {
		row["min"], row["max"] = v.Min, v.Max
	}
	if v.MaxLength != 0 {
		row["max_length"] = v.MaxLength
	}
	return row
}

func (w buildsVariable) asRow(t *testing.T) map[string]any {
	var accepted, def any
	if err := json.Unmarshal(w.Accepted, &accepted); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(w.Default, &def); err != nil {
		t.Fatal(err)
	}
	row := map[string]any{"name": w.Name, "setting": w.Setting, "accepted": accepted, "default": def, "required": w.Required}
	if w.Min != nil || w.Max != nil {
		row["min"], row["max"] = deref(w.Min), deref(w.Max)
	}
	if w.MaxLength != nil {
		row["max_length"] = *w.MaxLength
	}
	return row
}

func deref(n *int) any {
	if n == nil {
		return nil
	}
	return *n
}

// The names the builds role reads are the vector's, in its order, each
// with what it accepts, its default and its range.
func TestTheBuildsRolesVariablesAreTheVectors(t *testing.T) {
	v := loadBuilds(t).Builds
	got := make([]map[string]any, len(BuildsVariables))
	for i, row := range BuildsVariables {
		got[i] = asRow(row)
	}
	want := make([]map[string]any, len(v.Variables))
	for i, row := range v.Variables {
		want[i] = row.asRow(t)
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("the builds role reads %v, the vector %v", got, want)
	}
}

// Every environment the vector reads is the builds settings it names,
// every default and range edge among them.
func TestEveryBuildsReadOfTheVectorIsTheRolesSettings(t *testing.T) {
	v := loadBuilds(t).Builds
	if len(v.Reads) < 20 {
		t.Fatalf("only %d reads", len(v.Reads))
	}
	for _, read := range v.Reads {
		s, err := Builds(environ(read.Environment))
		if err != nil {
			t.Errorf("%s: refused: %v", read.Why, err)
			continue
		}
		if got := s.asVector(); !reflect.DeepEqual(got, read.Settings) {
			t.Errorf("%s: read as %+v, the vector %+v", read.Why, got, read.Settings)
		}
	}
}

// Every environment the vector refuses is refused with its message, and
// no message shows the key.
func TestEveryBuildsRefusalOfTheVectorIsItsMessage(t *testing.T) {
	v := loadBuilds(t).Builds
	if len(v.Refusals) < 40 {
		t.Fatalf("only %d refusals", len(v.Refusals))
	}
	// Every key a refusal spells begins as the fixture's does.
	key := strings.ToLower(v.Environment["LOCUS_BUILDS_KEY"])
	for _, refusal := range v.Refusals {
		_, err := Builds(environ(refusal.Environment))
		if err == nil || err.Error() != refusal.Message {
			t.Errorf("%s: Builds answers %v, the vector %q", refusal.Why, err, refusal.Message)
			continue
		}
		if strings.Contains(strings.ToLower(err.Error()), key[:16]) {
			t.Errorf("%s: the refusal shows the key", refusal.Why)
		}
	}
}

// BuildsSettings keep the request key alone, and neither it nor the
// configured key shows in any format of them or in JSON.
func TestBuildsSettingsFormatWithoutTheKey(t *testing.T) {
	key := strings.Repeat("ab", 32)
	s, err := Builds([]string{"LOCUS_BUILDS_KEY=" + key, "LOCUS_BUILDS_CARGO_SEED=/opt/cyfr/cargo-seed"})
	if err != nil {
		t.Fatal(err)
	}
	derived := string(s.RequestKey.AppendHex(nil))
	if len(derived) != 64 || derived == key {
		t.Fatalf("the request key is %q", derived)
	}
	for _, verb := range []string{"%v", "%+v", "%#v", "%s"} {
		shown := strings.ToLower(fmt.Sprintf(verb, s))
		if strings.Contains(shown, "abab") || strings.Contains(shown, derived[:16]) || !strings.Contains(shown, "/opt/cyfr/cargo-seed") {
			t.Errorf("%s shows %s", verb, shown)
		}
	}
	if written, err := json.Marshal(s); err == nil {
		t.Errorf("JSON writes the settings as %s", written)
	}
}

// A bind that is not UTF-8 is refused as one that does not parse, as
// Prima.PinnedTarget.parse_ip/1 refuses it, and shown as inspect/1 shows
// it, its bytes: JSON carries no such text, so the vector holds no case
// of it.
func TestABindThatIsNotUTF8IsRefused(t *testing.T) {
	v := loadBuilds(t).Builds
	_, err := Builds(environ(map[string]string{"LOCUS_BUILDS_KEY": v.Environment["LOCUS_BUILDS_KEY"], "LOCUS_BUILDS_BIND": "fe80::1%" + "\xff"}))
	want := "LOCUS_BUILDS_BIND=<<102, 101, 56, 48, 58, 58, 49, 37, 255>> is not an IPv4 or IPv6 address."
	if err == nil || err.Error() != want {
		t.Errorf("Builds answers %v, Locus.Config %q", err, want)
	}
}
