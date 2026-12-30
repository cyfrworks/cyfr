// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package control_test

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"reflect"
	"slices"
	"strings"
	"syscall"
	"testing"
	"testing/iotest"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/control/controltest"
)

func contract(t *testing.T) *controltest.Contract {
	t.Helper()
	c, err := controltest.Read()
	if err != nil {
		t.Fatal(err)
	}
	return c
}

// The sections a fake home is held to, and no others: every one that is not
// here is a test's of this package.
var fakeHomes = []string{"ends", "home_socket", "restore_bar", "descriptions_refused", "descriptions_unread"}

func TestTheContractHasNoSectionThatNobodyReads(t *testing.T) {
	here := []string{"comment", "version", "bounds", "descriptors", "command", "exits", "exits_unlisted", "lines", "lines_refused", "descriptions"}
	var sections []string
	for i := range reflect.TypeFor[controltest.Contract]().NumField() {
		sections = append(sections, reflect.TypeFor[controltest.Contract]().Field(i).Tag.Get("json"))
	}
	slices.Sort(sections)
	read := slices.Sorted(slices.Values(append(here, fakeHomes...)))
	if !slices.Equal(sections, read) {
		t.Errorf("the contract has %v, and %v are read", sections, read)
	}
}

func TestAContractThatIsNotTheOneKnownDoesNotRead(t *testing.T) {
	text, err := os.ReadFile("../../../contracts/vectors/host_control.json")
	if err != nil {
		t.Fatal(err)
	}
	var whole map[string]json.RawMessage
	if err := json.Unmarshal(text, &whole); err != nil {
		t.Fatal(err)
	}
	parse := func(change func(map[string]json.RawMessage)) error {
		changed := map[string]json.RawMessage{}
		for name, section := range whole {
			changed[name] = section
		}
		change(changed)
		text, err := json.Marshal(changed)
		if err != nil {
			t.Fatal(err)
		}
		_, err = controltest.Parse(text)
		return err
	}
	if err := parse(func(map[string]json.RawMessage) {}); err != nil {
		t.Fatal(err)
	}
	for name, section := range whole {
		// Compact, so that what is changed below is found as it is written.
		var short bytes.Buffer
		if err := json.Compact(&short, section); err != nil {
			t.Fatal(err)
		}
		whole[name] = short.Bytes()
		if parse(func(c map[string]json.RawMessage) { delete(c, name) }) == nil {
			t.Errorf("it reads without its %s", name)
		}
	}
	for what, change := range map[string]func(map[string]json.RawMessage){
		"a section it does not have": func(c map[string]json.RawMessage) { c["signals"] = json.RawMessage(`["SIGTERM"]`) },
		"a bound it does not have": func(c map[string]json.RawMessage) {
			c["bounds"] = bytes.Replace(c["bounds"], []byte("{"), []byte(`{"streams":1,`), 1)
		},
		"a section in capitals": func(c map[string]json.RawMessage) { c["Lines"] = c["lines"]; delete(c, "lines") },
		"a section in both":     func(c map[string]json.RawMessage) { c["Lines"] = c["lines"] },
		"a bound in capitals": func(c map[string]json.RawMessage) {
			c["bounds"] = bytes.Replace(c["bounds"], []byte("connections"), []byte("Connections"), 1)
		},
		"a member of a line in capitals": func(c map[string]json.RawMessage) {
			c["lines"] = bytes.Replace(c["lines"], []byte(`"activation":`), []byte(`"Activation":`), 1)
		},
		"a bound that is there twice": func(c map[string]json.RawMessage) {
			c["bounds"] = bytes.Replace(c["bounds"], []byte("{"), []byte(`{"line_bytes":4096,`), 1)
		},
		"a home that faults and says exit": func(c map[string]json.RawMessage) {
			c["ends"] = bytes.Replace(c["ends"], []byte("true"), []byte("false"), 1)
			c["ends"] = bytes.Replace(c["ends"], []byte(`"why":"stalled","code":70,"exit_line":false`), []byte(`"why":"stalled","code":70,"exit_line":true`), 1)
		},
		"the end that says exit by another name": func(c map[string]json.RawMessage) {
			c["ends"] = bytes.Replace(c["ends"], []byte(`"drained"`), []byte(`"emptied"`), 1)
		},
		"an end the fake home has by another name": func(c map[string]json.RawMessage) {
			c["ends"] = bytes.Replace(c["ends"], []byte(`"supervisor_gone"`), []byte(`"unheard"`), 1)
		},
		"an end that does not say whether it says exit": func(c map[string]json.RawMessage) {
			c["ends"] = bytes.Replace(c["ends"], []byte(`"code":70,"exit_line":false`), []byte(`"code":70`), 1)
		},
		"null for whether it does": func(c map[string]json.RawMessage) {
			c["ends"] = bytes.Replace(c["ends"], []byte(`"exit_line":false`), []byte(`"exit_line":null`), 1)
		},
		"a description that does not say whether it opens a home": func(c map[string]json.RawMessage) {
			c["descriptions"] = bytes.Replace(c["descriptions"], []byte(`"opens":false,`), nil, 1)
		},
		"null for whether that does": func(c map[string]json.RawMessage) {
			c["descriptions"] = bytes.Replace(c["descriptions"], []byte(`"opens":false`), []byte(`"opens":null`), 1)
		},
		"one that does not say whether it is hosted": func(c map[string]json.RawMessage) {
			c["descriptions"] = bytes.Replace(c["descriptions"], []byte(`"hosted":false,`), nil, 1)
		},
		"a user of whom it does not say whether they are let in": func(c map[string]json.RawMessage) {
			c["home_socket"] = bytes.Replace(c["home_socket"], []byte(`,"let_in":false`), nil, 1)
		},
		"an end that is no object": func(c map[string]json.RawMessage) {
			c["ends"] = bytes.Replace(c["ends"], []byte(`[`), []byte(`["drained",`), 1)
		},
		"nobody who says exit": func(c map[string]json.RawMessage) {
			c["ends"] = bytes.ReplaceAll(c["ends"], []byte("true"), []byte("false"))
		},
		"a second who says exit": func(c map[string]json.RawMessage) {
			c["ends"] = bytes.Replace(c["ends"], []byte(`"code":0,"exit_line":false`), []byte(`"code":0,"exit_line":true`), 1)
		},
		"two ends of one name": func(c map[string]json.RawMessage) {
			c["ends"] = bytes.Replace(c["ends"], []byte(`"stalled"`), []byte(`"held"`), 1)
		},
		"a hosted home that does not open": func(c map[string]json.RawMessage) {
			c["descriptions"] = bytes.Replace(c["descriptions"], []byte(`"hosted":true,"opens":true`), []byte(`"hosted":true,"opens":false`), 1)
		},
		"nothing that does not open": func(c map[string]json.RawMessage) {
			c["descriptions"] = bytes.ReplaceAll(c["descriptions"], []byte(`"opens":false`), []byte(`"opens":true`))
		},
		"a section that is empty": func(c map[string]json.RawMessage) { c["lines"] = json.RawMessage("[]") },
	} {
		// The change is one, or nothing would be tested.
		var changed bool
		err := parse(func(c map[string]json.RawMessage) {
			before := fmt.Sprintf("%s", c)
			change(c)
			changed = fmt.Sprintf("%s", c) != before
		})
		if err == nil || !changed {
			t.Errorf("it reads with %s: changed: %v", what, changed)
		}
	}
	// As text, since no map has a name twice.
	for what, twice := range map[string]string{
		"a section that is there twice": strings.Replace(string(text), "{", `{"version":1,`, 1),
		"something after it":            string(text) + "{}",
		"its end cut off":               strings.TrimRight(string(text), "}\n "),
	} {
		if _, err := controltest.Parse([]byte(twice)); err == nil {
			t.Errorf("it reads with %s", what)
		}
	}
}

func TestTheNumbersAreTheContracts(t *testing.T) {
	c := contract(t)
	for what, is := range map[string][2]int{
		"version":           {control.Version, c.Version},
		"description bytes": {control.MaxDescription, c.Bounds.DescriptionBytes},
		"line bytes":        {control.MaxLine, c.Bounds.LineBytes},
		"socket path bytes": {control.MaxSocketPath, c.Bounds.SocketPathBytes},
		"connections":       {control.MaxConnections, c.Bounds.Connections},
		"peer connections":  {control.MaxPeerConnections, c.Bounds.PeerConnections},
		"description":       {control.DescriptionFD, c.Descriptors.Description},
		"listener":          {control.ListenerFD, c.Descriptors.Listener},
		"status":            {control.StatusFD, c.Descriptors.Status},
	} {
		if is[0] != is[1] {
			t.Errorf("%s: %d, and the contract has %d", what, is[0], is[1])
		}
	}
	if !slices.Equal(control.Command(), c.Command) {
		t.Errorf("the command is %v, and the contract has %v", control.Command(), c.Command)
	}
}

func TestWhatComesAfterEachExitIsTheContracts(t *testing.T) {
	c := contract(t)
	listed := map[int]control.Then{}
	for _, exit := range c.Exits {
		listed[exit.Code] = exit.Then
	}
	for code := range 256 {
		then, ok := listed[code]
		if !ok {
			then = c.ExitsUnlisted.Code
		}
		if got := (control.Exit{Code: code}).Then(); got != then {
			t.Errorf("after %d: %s, and the contract has %s", code, got, then)
		}
		if got := (control.Exit{Code: code, Signal: syscall.SIGKILL}).Then(); got != c.ExitsUnlisted.Signal {
			t.Errorf("after a signal: %s, and the contract has %s", got, c.ExitsUnlisted.Signal)
		}
	}
}

func TestEveryLineAHomeWritesReads(t *testing.T) {
	for _, one := range contract(t).Lines {
		got, err := control.ReadLine([]byte(one.Line))
		if err != nil || !reflect.DeepEqual(got, one.Said) {
			t.Errorf("%s: read as %+v, %v", one.Why, got, err)
		}
	}
}

func TestWhatIsNoLineIsRefused(t *testing.T) {
	for _, one := range contract(t).LinesRefused {
		if got, err := control.ReadLine([]byte(one.Line)); err == nil {
			t.Errorf("%s: read as %+v", one.Why, got)
		}
	}
	for _, line := range []string{
		`{"t":"busy","t":"busy"}`, `{"T":"busy"}`, ` {"t":"busy"}`, `{"t": "busy"}`, `{"t":"busy","more":1}`,
		`{"next_wake":1,"t":"idle"}`, `{"t":"exit","generation":9223372036854775808}`, `null`,
		`{"t":"idle","generation":1}`, `{"t":"exit","activation":"act_01a09fee-045b-770b-b745-a62792bb8800","generation":1}`,
		`{"t":"ready","activation":"act_01A09FEE-045b-770b-b745-a62792bb8800"}`,
		`{"t":"ready","activation":"act_01a09fee-045b-470b-b745-a62792bb8800"}`,
	} {
		if got, err := control.ReadLine([]byte(line)); err == nil {
			t.Errorf("%s: read as %+v", line, got)
		}
	}
}

// heard is every kind that is handed on of what a home says, and how that
// ended.
func heard(said io.Reader) (kinds []control.Kind, err error) {
	err = control.Hear(said, func(line control.Line) { kinds = append(kinds, line.Kind) })
	return kinds, err
}

func TestAHomeIsHeardLineByLine(t *testing.T) {
	const ready = `{"t":"ready","activation":"act_01a09fee-045b-770b-b745-a62792bb8800"}` + "\n"
	const busy, idle, exit = `{"t":"busy"}` + "\n", `{"t":"idle","next_wake":5}` + "\n", `{"t":"exit","generation":7}` + "\n"
	all := []control.Kind{control.Ready, control.Idle, control.Busy, control.Idle, control.Exited}
	for _, one := range []struct {
		why, said string
		heard     int
		reads     bool
	}{
		{"nothing at all", "", 0, true},
		{"all there is", ready + idle + busy + idle + exit, 5, true},
		{"it stopped at some point", ready + idle, 2, true},
		{"busy before it is ready", busy + ready, 0, false},
		{"exit before it is ready", exit, 0, false},
		{"ready twice", ready + ready, 1, false},
		{"busy after it said exit", ready + idle + busy + idle + exit + busy, 5, false},
		{"exit twice", ready + idle + busy + idle + exit + exit, 5, false},
		{"what is no line, between two", ready + "hello\n" + idle, 1, false},
		{"an empty line", ready + "\n", 1, false},
		{"a line that is cut off", ready + `{"t":"idle"}`, 1, false},
		{"a line too long", ready + strings.Repeat(" ", control.MaxLine) + "\n", 1, false},
	} {
		// By whichever pieces it comes.
		for how, said := range map[string]io.Reader{
			"whole": strings.NewReader(one.said), "in bytes": iotest.OneByteReader(strings.NewReader(one.said)),
		} {
			kinds, err := heard(said)
			if !slices.Equal(kinds, all[:one.heard]) || (err == nil) != one.reads {
				t.Errorf("%s, %s: heard %v, %v", one.why, how, kinds, err)
			}
		}
	}
	broken := errors.New("broken")
	if _, err := heard(iotest.ErrReader(broken)); !errors.Is(err, broken) {
		t.Errorf("a pipe that cannot be read ends with %v", err)
	}
}

// A line has 4,096 bytes with its end, and one byte more is too many.
func TestTheLongestLineIsReadWhole(t *testing.T) {
	for bytes, why := range map[int]string{control.MaxLine: "does not read", control.MaxLine + 1: "more than 4096"} {
		_, err := heard(strings.NewReader(strings.Repeat("x", bytes-1) + "\n"))
		if err == nil || !strings.Contains(err.Error(), why) {
			t.Errorf("a line of %d bytes ends with %v", bytes, err)
		}
	}
}

// What a hosted home is told is what the contract says cyfr-hostd writes: it
// reads into a Description with nothing left over, and is written again as
// it was.
func TestTheHostedDescriptionsAreWrittenAsTheContractHasThem(t *testing.T) {
	hosted := 0
	for _, one := range contract(t).Descriptions {
		if !one.Hosted {
			continue
		}
		hosted++
		var told control.Description
		read := json.NewDecoder(bytes.NewReader(one.Description))
		read.DisallowUnknownFields()
		if err := read.Decode(&told); err != nil {
			t.Errorf("%s: %v", one.Why, err)
			continue
		}
		again, err := told.Encode()
		if err != nil {
			t.Errorf("%s: %v", one.Why, err)
		}
		var was, is any
		if err := errors.Join(json.Unmarshal(one.Description, &was), json.Unmarshal(again, &is)); err != nil || !reflect.DeepEqual(was, is) {
			t.Errorf("%s: written as %s, %v", one.Why, again, err)
		}
		least := control.Hosted(told.HomeID, told.Listeners.Home.Hosts[0], told.Folder, told.Teller, told.Witness, told.Directory)
		least.Prism, least.Seed, least.Locus, least.Replica, least.Place, least.Limits = told.Prism, told.Seed, told.Locus, told.Replica, told.Place, told.Limits
		if !reflect.DeepEqual(least, told) {
			t.Errorf("%s: Hosted has %+v", one.Why, least)
		}
	}
	if hosted < 2 {
		t.Errorf("the contract has %d descriptions of a hosted home", hosted)
	}
}

func TestADescriptionThatIsTooLongIsNotWritten(t *testing.T) {
	told := control.Hosted("abcdefghijklmnop", "home.example", "/srv/home", "/srv/run/teller.sock", "/srv/run/witness.sock", "https://accounts.example")
	text, err := told.Encode()
	if err != nil {
		t.Fatal(err)
	}
	// With "prism":"", and a comma.
	room := control.MaxDescription - len(text) - len(`,"prism":""`)
	for more, fits := range map[int]bool{0: true, 1: false} {
		told.Prism = strings.Repeat("a", room+more)
		if text, err := told.Encode(); (err == nil) != fits || fits && len(text) != control.MaxDescription {
			t.Errorf("one of %d bytes: %v", control.MaxDescription+more, err)
		}
	}
}

func TestASecretIsWrittenAndNeverPrinted(t *testing.T) {
	told := control.Hosted("abcdefghijklmnop", "home.example", "/srv/home", "/srv/run/teller.sock", "/srv/run/witness.sock", "https://accounts.example")
	told.Locus = &control.Locus{Secret: "0707"}
	text, err := told.Encode()
	if err != nil || !strings.Contains(string(text), `"secret":"0707"`) {
		t.Errorf("it is told as %s, %v", text, err)
	}
	shown := fmt.Sprintf("%v %+v %#v %s %q", *told.Locus, *told.Locus, *told.Locus, told.Locus.Secret, told.Locus.Secret)
	if strings.Contains(shown, "0707") {
		t.Errorf("it prints as %s", shown)
	}
}

// What a home says that refuses its own file for being an old one is known by the contract's words, by
// either of the two that it may be, and by nothing else that it ends for.
func TestAnOldFileIsKnownByTheContractsWords(t *testing.T) {
	c := contract(t)
	for _, end := range c.Ends {
		old := end.Why == "behind" || end.Why == "rolled_back"
		if is := (control.Exit{Code: end.Code}).Behind("cyfrd: why: " + end.Says); is != old {
			t.Errorf("%s: %t", end.Why, is)
		}
		for _, exit := range []control.Exit{{Code: 70}, {Code: 0}, {Signal: 9, Code: 78}} {
			if exit.Behind("cyfrd: why: " + end.Says) {
				t.Errorf("%s, by %v", end.Why, exit)
			}
		}
	}
}
