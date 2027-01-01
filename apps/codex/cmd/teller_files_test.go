// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/repotest"
)

const otherHome = "anotheranotheran"

// brokenKeyrings and brokenFloors are texts the teller refuses to start on, by
// what is wrong with each, made of the scenarios' own.
var (
	brokenKeyrings = map[string]string{
		"none":                         "{}",
		"cut short":                    scenarioRing[:len(scenarioRing)-1],
		"with more after it":           scenarioRing + "{}",
		"text":                         "keys",
		"a list":                       "[" + scenarioRing + "]",
		"of another primary":           strings.Replace(scenarioRing, `"primary":"k1"`, `"primary":"k2"`, 1),
		"with no primary":              strings.Replace(scenarioRing, `"primary":"k1",`, "", 1),
		"with a member of no name":     strings.Replace(scenarioRing, `"primary"`, `"x":1,"primary"`, 1),
		"with a member twice":          strings.Replace(scenarioRing, `"primary"`, `"primary":"k1","primary"`, 1),
		"by another spelling":          strings.Replace(scenarioRing, `"primary"`, `"Primary"`, 1),
		"with an escape":               strings.Replace(scenarioRing, `"primary":"k1"`, `"primary":"\u006b1"`, 1),
		"of a label that is not UTF-8": strings.ReplaceAll(scenarioRing, `"k1"`, "\"k\xff\""),
		"of a short key":               strings.Replace(scenarioRing, scenarioMaster, scenarioMaster[:20], 1),
		"of a padded key":              strings.Replace(scenarioRing, scenarioMaster, scenarioMaster+"=", 1),
		"of a key that is no text":     strings.Replace(scenarioRing, `"`+scenarioMaster+`"`, "7", 1),
		"with two intake keys":         strings.Replace(scenarioRing, `"intake":{`, `"intake":{"x":"AA",`, 1),
		"with no intake key":           strings.Replace(scenarioRing, `"intake"`, `"previous"`, 1),
		"with another's intake key":    strings.Replace(scenarioRing, intakeOf(scenarioRing), intakeOf(tellerRing("k1", scenarioMaster, 2)), 1),
		"with an empty one before":     strings.Replace(scenarioRing, `"since"`, `"previous":{},"since"`, 1),
		"of a short key of the home's": strings.Replace(scenarioRing, `"since"`, `"home_key":"`+scenarioMaster[:20]+`","since"`, 1),
		"since no time":                strings.Replace(scenarioRing, `"since":1798000000`, `"since":-1`, 1),
	}
	brokenFloors = map[string]string{
		"a number":                    "7",
		"cut short":                   scenarioFloor[:len(scenarioFloor)-1],
		"of no opening":               strings.Replace(scenarioFloor, ":7", ":0", 1),
		"of no whole opening":         strings.Replace(scenarioFloor, ":7", ":7.5", 1),
		"of an opening in words":      strings.Replace(scenarioFloor, ":7", `:"7"`, 1),
		"of no home":                  strings.Replace(scenarioFloor, `"home":"scenarioscenario",`, "", 1),
		"of a home that is none":      strings.Replace(scenarioFloor, "scenarioscenario", "Scenario-1", 1),
		"with a member of no name":    strings.Replace(scenarioFloor, `"home"`, `"x":1,"home"`, 1),
		"of reductions below none":    strings.Replace(scenarioFloor, ":7", `:7,"authority_rev":-1`, 1),
		"of no reductions at all":     strings.Replace(scenarioFloor, ":7", `:7,"authority_rev":null`, 1),
		"of an answer that is no key": strings.Replace(scenarioFloor, ":7", `:7,"vouched":7`, 1),
		"with more after it":          scenarioFloor + scenarioFloor,
		"that is not UTF-8":           strings.Replace(scenarioFloor, "scenarioscenario", "scenarioscenari\xff", 1),
	}
)

// intakeOf is the name of ring's intake key.
func intakeOf(ring string) string {
	_, after, _ := strings.Cut(ring, `"intake":{"`)
	name, _, _ := strings.Cut(after, `"`)
	return name
}

// The teller's files are read as it reads them itself: what it writes is taken,
// the one contracts/vectors/teller_intake.json has among it, and what it
// refuses to start on is refused, saying nothing of what is in it.
func TestTheTellersFilesAreReadAsTheTellerReadsThem(t *testing.T) {
	raw := repotest.Vector(t, "teller_intake.json")
	var vector struct{ Keyring json.RawMessage }
	if err := json.Unmarshal(raw, &vector); err != nil || len(vector.Keyring) == 0 {
		t.Fatalf("the vector has no keyring (%v)", err)
	}
	before := tellerRing("k1", scenarioMaster, 2)
	_, one, _ := strings.Cut(before, `"intake":`)
	one, _, _ = strings.Cut(one, `,"since"`)
	for name, ring := range map[string]string{
		"the vector's":             string(vector.Keyring),
		"a new one":                scenarioRing,
		"one with a key before it": strings.Replace(scenarioRing, `"since"`, `"previous":`+one+`,"since"`, 1),
		"one with none before it":  strings.Replace(scenarioRing, `"since"`, `"previous":null,"since"`, 1),
		"one that knows its home":  strings.Replace(scenarioRing, `"since"`, `"home_key":"`+scenarioMaster+`","since"`, 1),
		"one of no known age":      strings.Replace(scenarioRing, `,"since":1798000000`, "", 1),
	} {
		if err := checkKeyring([]byte(ring), ""); err != nil {
			t.Errorf("%s: a keyring the teller reads is refused: %v", name, err)
		}
	}
	for name, ring := range brokenKeyrings {
		if ring == scenarioRing {
			t.Fatalf("%s: the keyring is whole", name)
		}
		if err := checkKeyring([]byte(ring), ""); err == nil {
			t.Errorf("a keyring %s is taken", name)
		} else if strings.Contains(err.Error(), "k1") || strings.Contains(err.Error(), scenarioMaster[:12]) {
			t.Errorf("%s: the refusal tells of it: %v", name, err)
		}
	}
	reduced := strings.Replace(scenarioFloor, ":7", `:7,"authority_rev":42`, 1)
	vouched := strings.Replace(reduced, ":42", `:42,"vouched":"`+scenarioMaster+`"`, 1)
	for _, floor := range []string{scenarioFloor, reduced, vouched} {
		if err := checkFloor([]byte(floor), "scenarioscenario"); err != nil {
			t.Errorf("a floor the teller writes is refused: %s: %v", floor, err)
		}
	}
	for name, floor := range brokenFloors {
		if floor == scenarioFloor {
			t.Fatalf("%s: the floor is whole", name)
		}
		if err := checkFloor([]byte(floor), "scenarioscenario"); err == nil {
			t.Errorf("a floor %s is taken", name)
		}
	}
	if err := checkFloor([]byte(scenarioFloor), otherHome); err == nil || !strings.Contains(err.Error(), `is of another CYFR, "scenarioscenario"`) {
		t.Errorf("the floor of another home answers %v", err)
	}
}

// spoiledTellers are what may be wrong with a teller's folder, as the files it
// is given, and what the refusal of each says.
var spoiledTellers = map[string]struct{ file, content, says string }{
	"a keyring that is none":      {keyringFile, brokenKeyrings["text"], "its teller/keyring.json is no keyring the teller reads"},
	"a keyring cut short":         {keyringFile, brokenKeyrings["cut short"], "its teller/keyring.json is no keyring the teller reads"},
	"a keyring without its key":   {keyringFile, brokenKeyrings["of another primary"], "its teller/keyring.json is no keyring the teller reads"},
	"a keyring that is not UTF-8": {keyringFile, brokenKeyrings["of a label that is not UTF-8"], "its teller/keyring.json is no keyring the teller reads"},
	"a floor that is none":        {floorFile, brokenFloors["a number"], "its teller/floor is no floor the teller reads"},
	"a floor cut short":           {floorFile, brokenFloors["cut short"], "its teller/floor is no floor the teller reads"},
	"another home's floor":        {floorFile, strings.Replace(scenarioFloor, "scenarioscenario", otherHome, 1), `its teller/floor is of another CYFR, "` + otherHome + `"`},
}
