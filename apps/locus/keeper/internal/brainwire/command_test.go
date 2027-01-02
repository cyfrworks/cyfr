// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package brainwire

import (
	"encoding/json"
	"reflect"
	"testing"
)

// Each member of a command reaches its driver, and one left out is none.
func TestACommandIsReadWhole(t *testing.T) {
	read := func(line string) map[string]json.RawMessage {
		_, members, err := ReadLine([]byte(line), Commands)
		if err != nil {
			t.Fatalf("%s: %v", line, err)
		}
		return members
	}
	access := "default"
	for line, want := range map[string]Start{
		`{"t":"start","gen":1,"config":{}}`: {},
		`{"t":"start","gen":1,"session":"s","system":"Be brief.","pending":["p"],"config":{"model":"m","effort":"high","access":"default"},"tools":[{"name":"files","description":"d","parameters":{}}]}`: {
			Session: "s", System: "Be brief.", Pending: []string{"p"}, Config: Config{Model: "m", Effort: "high", Access: &access},
			Tools: []Tool{{Name: "files", Description: "d", Parameters: json.RawMessage(`{}`)}}},
	} {
		if got := ReadStart(read(line)); !reflect.DeepEqual(got, want) {
			t.Errorf("%s reads as %+v", line, got)
		}
	}
	text := func(s string) Block { return Block{Type: "text", Text: s} }
	for line, want := range map[string]Post{
		`{"t":"post","id":"p","work":"w","content":[{"type":"text","text":"now"}]}`: {"p", "w", []Block{text("now")}},
		`{"t":"post","id":"p","work":"w","content":[{"type":"text","text":"now"},{"type":"image","media_type":"image/png","data":"AA=="}],"context":[{"type":"text","text":"before"}]}`: {
			"p", "w", []Block{text("before"), text("now"), {Type: "image", MediaType: "image/png", Data: "AA=="}}},
	} {
		if got := ReadPost(read(line)); !reflect.DeepEqual(got, want) {
			t.Errorf("%s reads as %+v", line, got)
		}
	}
	for line, want := range map[string]Answer{
		`{"t":"answer","id":"a","ask":"k","content":"No.","is_error":true}`:   {"a", "k", "No.", true},
		`{"t":"answer","id":"a","ask":"k","content":"Yes.","is_error":false}`: {"a", "k", "Yes.", false},
	} {
		if got := ReadAnswer(read(line)); got != want {
			t.Errorf("%s reads as %+v", line, got)
		}
	}
}
