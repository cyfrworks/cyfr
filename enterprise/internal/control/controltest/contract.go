// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package controltest reads contracts/vectors/host_control.json, the
// contract between cyfr-hostd and a home, for the tests of the one and for
// the fake of the other. What the file has and this does not is an error,
// and so is what this has and the file does not: a section that is added or
// goes is met here first.
package controltest

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"runtime"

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
	Ends []struct {
		Why      string `json:"why"`
		Code     int    `json:"code"`
		ExitLine bool   `json:"exit_line"`
	} `json:"ends"`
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
		CameBy      int             `json:"came_by"`
		Description json.RawMessage `json:"description"`
	} `json:"descriptions_refused"`
	DescriptionsUnread []struct {
		Why  string `json:"why"`
		Text string `json:"text"`
	} `json:"descriptions_unread"`
}

// Read reads the contract from this checkout.
func Read() (*Contract, error) {
	_, here, _, _ := runtime.Caller(0)
	text, err := os.ReadFile(filepath.Join(filepath.Dir(here), "../../../../contracts/vectors/host_control.json"))
	if err != nil {
		return nil, err
	}
	return Parse(text)
}

// Parse reads the contract's text.
func Parse(text []byte) (*Contract, error) {
	contract := new(Contract)
	read := json.NewDecoder(bytes.NewReader(text))
	read.DisallowUnknownFields()
	if err := read.Decode(contract); err != nil {
		return nil, err
	}
	if _, err := read.Token(); !errors.Is(err, io.EOF) {
		return nil, errors.New("the contract goes on after its end")
	}
	sections := reflect.ValueOf(contract).Elem()
	for i := range sections.NumField() {
		if section := sections.Field(i); section.IsZero() || section.Kind() == reflect.Slice && section.Len() == 0 {
			return nil, fmt.Errorf("the contract has no %s", sections.Type().Field(i).Tag.Get("json"))
		}
	}
	return contract, nil
}

// Code is what a home ends with that ends for the reason why.
func (c *Contract) Code(why string) int {
	for _, end := range c.Ends {
		if end.Why == why {
			return end.Code
		}
	}
	panic("the contract has no end that is " + why)
}
