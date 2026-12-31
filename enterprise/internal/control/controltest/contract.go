// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package controltest reads contracts/vectors/host_control.json, the
// contract between cyfr-hostd and a home, for the tests of the one and for
// the fake of the other. What the file has and this does not is an error,
// and so is what this has and the file does not: a section that is added or
// goes is met here first. A name is one letter for letter, and there once.
package controltest

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
)

// Said is a status line as the contract has it beside its text.
type Said = control.Line

// Contract is the whole file.
type Contract struct {
	Comment string `json:"comment"`
	Version int    `json:"version"`
	Bounds  struct {
		DescriptionBytes int `json:"description_bytes"`
		LineBytes        int `json:"line_bytes"`
		SocketPathBytes  int `json:"socket_path_bytes"`
		Connections      int `json:"connections"`
		PeerConnections  int `json:"peer_connections"`
	} `json:"bounds"`
	Descriptors struct {
		Description int `json:"description"`
		Listener    int `json:"listener"`
		Status      int `json:"status"`
	} `json:"descriptors"`
	Command []string `json:"command"`
	Exits   []struct {
		Code int          `json:"code"`
		Then control.Then `json:"then"`
	} `json:"exits"`
	ExitsUnlisted struct {
		Code   control.Then `json:"code"`
		Signal control.Then `json:"signal"`
	} `json:"exits_unlisted"`
	Ends       []End `json:"ends"`
	HomeSocket []struct {
		Why   string `json:"why"`
		Home  int    `json:"home"`
		UID   int    `json:"uid"`
		LetIn bool   `json:"let_in"`
	} `json:"home_socket"`
	RestoreBar struct {
		Name  string `json:"name"`
		Code  int    `json:"code"`
		Cases []struct {
			Why    string  `json:"why"`
			Value  *string `json:"value"`
			Barred bool    `json:"barred"`
		} `json:"cases"`
	} `json:"restore_bar"`
	Lines []struct {
		Why  string `json:"why"`
		Line string `json:"line"`
		Said
	} `json:"lines"`
	LinesRefused []struct {
		Why  string `json:"why"`
		Line string `json:"line"`
	} `json:"lines_refused"`
	Descriptions []struct {
		Why         string          `json:"why"`
		Hosted      bool            `json:"hosted"`
		Opens       bool            `json:"opens"`
		Description json.RawMessage `json:"description"`
	} `json:"descriptions"`
	DescriptionsRefused []struct {
		Names       string          `json:"names"`
		Why         string          `json:"why"`
		CameBy      int             `json:"came_by,omitempty"`
		Description json.RawMessage `json:"description"`
	} `json:"descriptions_refused"`
	DescriptionsUnread []struct {
		Why  string `json:"why"`
		Text string `json:"text"`
	} `json:"descriptions_unread"`
}

// Name is the contract's file.
const Name = "host_control.json"

// Path is where this checkout has the contract.
func Path() string {
	_, here, _, _ := runtime.Caller(0)
	return filepath.Join(filepath.Dir(here), "../../../../contracts/vectors", Name)
}

// Read reads the contract from this checkout.
func Read() (*Contract, error) {
	text, err := os.ReadFile(Path())
	if err != nil {
		return nil, err
	}
	return Parse(text)
}

// Beside reads the contract from the folder this program is in, where it is
// put for a program that cannot read this checkout, or from the checkout.
func Beside() (*Contract, error) {
	own, err := os.Executable()
	if err != nil {
		return nil, err
	}
	text, err := os.ReadFile(filepath.Join(filepath.Dir(own), Name))
	if errors.Is(err, fs.ErrNotExist) {
		return Read()
	}
	if err != nil {
		return nil, err
	}
	return Parse(text)
}

// Parse reads the contract's text.
func Parse(text []byte) (*Contract, error) {
	whole, err := Document(text)
	if err != nil {
		return nil, err
	}
	if err := named(reflect.TypeFor[Contract](), whole, "the contract"); err != nil {
		return nil, err
	}
	contract := new(Contract)
	read := json.NewDecoder(bytes.NewReader(text))
	read.DisallowUnknownFields()
	if err := read.Decode(contract); err != nil {
		return nil, err
	}
	sections := reflect.ValueOf(contract).Elem()
	for i := range sections.NumField() {
		if section := sections.Field(i); section.IsZero() || section.Kind() == reflect.Slice && section.Len() == 0 {
			return nil, fmt.Errorf("the contract has no %s", sections.Type().Field(i).Tag.Get("json"))
		}
	}
	return contract, contract.holds()
}

// fakeEnds are the ends the fake home has by itself, which it asks for by
// name.
var fakeEnds = []string{
	"drained", "supervisor_gone", "stopped_before_open", "usage", "description_refused", "restore_barred", "corrupt", "panicked", "stalled", "behind", "rolled_back",
}

// holds is whether what the contract says of one thing agrees with what it
// says of another.
func (c *Contract) holds() error {
	whys, says := map[string]bool{}, 0
	for _, end := range c.Ends {
		if whys[end.Why] {
			return fmt.Errorf("the contract has two ends that are %s", end.Why)
		}
		if whys[end.Why] = true; end.ExitLine {
			says++
		}
		// It is said last, by a home that closed cleanly and is about to end so.
		if end.ExitLine && end.Code != 0 {
			return fmt.Errorf("a home that ends with %d, %s, said exit", end.Code, end.Why)
		}
	}
	for _, why := range fakeEnds {
		if !whys[why] {
			return fmt.Errorf("the contract has no end that is %s", why)
		}
	}
	if says != 1 || !c.SaysExit("drained") {
		return errors.New("a home that drained is the one that says exit")
	}
	opens := 0
	for _, one := range c.Descriptions {
		if one.Opens {
			opens++
		} else if one.Hosted {
			return fmt.Errorf("cyfr-hostd writes what no home opens by: %s", one.Why)
		}
	}
	if opens == 0 || opens == len(c.Descriptions) {
		return fmt.Errorf("%d of %d descriptions open a home", opens, len(c.Descriptions))
	}
	return nil
}

// named fails where an object of what was read has a name that is another
// than the one it is read for in as, lacks one, or has null for what is no
// pointer: encoding/json takes one in capitals for it too, and for the other
// two what a field is before it is read, which is also something to say. A
// name may be left out that is `omitempty` in as.
func named(as reflect.Type, read any, at string) error {
	switch as.Kind() {
	case reflect.Pointer:
		if read == nil {
			return nil
		}
		return named(as.Elem(), read, at)
	case reflect.Slice:
		items, _ := read.([]any)
		for _, item := range items {
			if err := named(as.Elem(), item, at); err != nil {
				return err
			}
		}
	case reflect.Struct:
		names := map[string]reflect.Type{}
		members, isObject := read.(map[string]any)
		if !isObject {
			return fmt.Errorf("%s is no object", at)
		}
		for _, field := range reflect.VisibleFields(as) {
			name, how, _ := strings.Cut(field.Tag.Get("json"), ",")
			if name == "" {
				continue
			}
			names[name] = field.Type
			member, there := members[name]
			if !there && how != "omitempty" {
				return fmt.Errorf("%s has no %q", at, name)
			}
			if there && member == nil && field.Type.Kind() != reflect.Pointer {
				return fmt.Errorf("%s has null for its %q", at, name)
			}
		}
		for name, member := range members {
			as, known := names[name]
			if !known {
				return fmt.Errorf("%s has a %q that nobody reads", at, name)
			}
			if err := named(as, member, at+", "+name); err != nil {
				return err
			}
		}
	}
	return nil
}

// Document reads one JSON document whole, in which no object has a member
// twice. A number is a json.Number.
func Document(text []byte) (any, error) {
	tokens := json.NewDecoder(bytes.NewReader(text))
	tokens.UseNumber()
	held, err := value(tokens)
	if err != nil {
		return nil, err
	}
	if _, err := tokens.Token(); !errors.Is(err, io.EOF) {
		return nil, errors.New("something follows the document")
	}
	return held, nil
}

func value(tokens *json.Decoder) (any, error) {
	token, err := tokens.Token()
	if err != nil {
		return nil, err
	}
	switch token {
	case json.Delim('{'):
		all := map[string]any{}
		for tokens.More() {
			name, err := tokens.Token()
			if err != nil {
				return nil, err
			}
			if _, twice := all[name.(string)]; twice {
				return nil, fmt.Errorf("%q is there twice", name)
			}
			if all[name.(string)], err = value(tokens); err != nil {
				return nil, err
			}
		}
		_, err := tokens.Token()
		return all, err
	case json.Delim('['):
		all := []any{}
		for tokens.More() {
			one, err := value(tokens)
			if err != nil {
				return nil, err
			}
			all = append(all, one)
		}
		_, err := tokens.Token()
		return all, err
	default:
		return token, nil
	}
}

// End is one way a home ends.
type End struct {
	Why      string `json:"why"`
	Code     int    `json:"code"`
	ExitLine bool   `json:"exit_line"`
	// Says is a part of the last line that it writes of itself, where somebody goes by that.
	Says string `json:"says,omitempty"`
}

func (c *Contract) end(why string) End {
	for _, end := range c.Ends {
		if end.Why == why {
			return end
		}
	}
	panic("the contract has no end that is " + why)
}

// Code is what a home ends with that ends for the reason why.
func (c *Contract) Code(why string) int { return c.end(why).Code }

// Says is what a home says of itself last that ends for the reason why, as far as that is pinned.
func (c *Contract) Says(why string) string { return c.end(why).Says }

// SaysExit is whether a home says exit before it ends for the reason why.
func (c *Contract) SaysExit(why string) bool { return c.end(why).ExitLine }
