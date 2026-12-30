// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package guard

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"reflect"
	"strings"
	"testing"
)

// vectors is testdata/control.json, the control's one vector file, which
// the keeper's side (client_linux_test.go) and the guard's side
// (server_linux_test.go) both read.
type vectors struct {
	Comment string          `json:"comment"`
	Hello   json.RawMessage `json:"hello"`
	// HelloRoutingNoMachine is the hello of a guard whose kernel
	// cannot hold a machine's route to whole IPv4 packets.
	HelloRoutingNoMachine json.RawMessage `json:"hello_routing_no_machine"`
	Requests              []struct {
		Descriptors int             `json:"descriptors"`
		Message     json.RawMessage `json:"message"`
	} `json:"requests"`
	Refused []struct {
		Why         string          `json:"why"`
		Descriptors int             `json:"descriptors"`
		Message     json.RawMessage `json:"message"`
	} `json:"refused"`
	Unreached    json.RawMessage `json:"unreached"`
	NotUnreached []struct {
		Why     string          `json:"why"`
		Message json.RawMessage `json:"message"`
	} `json:"not_unreached"`
	Answers []struct {
		Asked   string          `json:"asked"`
		SpawnID string          `json:"spawn_id"`
		Message json.RawMessage `json:"message"`
	} `json:"answers"`
	NotAnswers []struct {
		Why     string          `json:"why"`
		Asked   string          `json:"asked"`
		SpawnID string          `json:"spawn_id"`
		Message json.RawMessage `json:"message"`
	} `json:"not_answers"`
}

func loadVectors(t *testing.T) vectors {
	t.Helper()
	data, err := os.ReadFile("testdata/control.json")
	if err != nil {
		t.Fatal(err)
	}
	var v vectors
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&v); err != nil {
		t.Fatal(err)
	}
	if len(v.Requests) == 0 || len(v.Refused) == 0 || len(v.Answers) == 0 || len(v.NotAnswers) == 0 {
		t.Fatal("a section of the vectors is empty")
	}
	return v
}

// sameJSON reports whether two encodings hold the same value.
func sameJSON(t *testing.T, a, b []byte) bool {
	t.Helper()
	var x, y any
	if err := json.Unmarshal(a, &x); err != nil {
		t.Fatalf("%s: %v", a, err)
	}
	if err := json.Unmarshal(b, &y); err != nil {
		t.Fatalf("%s: %v", b, err)
	}
	return reflect.DeepEqual(x, y)
}

func TestTheGuardTakesEveryRequestOfTheVectorsAndRefusesTheRest(t *testing.T) {
	v := loadVectors(t)
	for _, r := range v.Requests {
		m, err := ParseRequest(r.Message, r.Descriptors)
		if err != nil {
			t.Errorf("%s: %v", r.Message, err)
			continue
		}
		out, err := Encode(m)
		if err != nil || !sameJSON(t, out, r.Message) {
			t.Errorf("%s encodes again as %s (%v)", r.Message, out, err)
		}
	}
	for _, r := range v.Refused {
		if _, err := ParseRequest(r.Message, r.Descriptors); err == nil {
			t.Errorf("%s was accepted: %s", r.Why, r.Message)
		}
	}
	// The largest a request may be is taken and fits a message; one host or
	// one address past it is refused.
	label := strings.Repeat("a", 63)
	largest := func(hosts, addresses int) []byte {
		m := Message{Type: TypeAdmit, SpawnID: "00112233445566778899aabbccddeeff", Reach: ReachHosts}
		for i := range hosts {
			m.Hosts = append(m.Hosts, Host{Name: fmt.Sprintf("%s.%s.%s.%061d", label, label, label, i)[:252] + "a"})
			m.Hosts[i].Name = fmt.Sprintf("a%03d", i) + m.Hosts[i].Name[4:]
		}
		for i := range addresses {
			h := &m.Hosts[i%hosts]
			h.Addresses = append(h.Addresses, fmt.Sprintf("2001:db8:1111:1111:1111:1111:1111:%x", 0x1000+i))
		}
		packet, err := Encode(m)
		if err != nil {
			t.Fatal(err)
		}
		return packet
	}
	packet := largest(MaxHosts, MaxAddresses)
	if _, err := ParseRequest(packet, AdmitDescriptors); err != nil {
		t.Errorf("an admit of MaxHosts and MaxAddresses was refused: %v", err)
	}
	if len(packet) > MaxMessageBytes {
		t.Errorf("an admit of MaxHosts and MaxAddresses does not fit a message: %d bytes", len(packet))
	}
	for name, packet := range map[string][]byte{"MaxHosts": largest(MaxHosts+1, MaxAddresses), "MaxAddresses": largest(MaxHosts, MaxAddresses+1)} {
		if _, err := ParseRequest(packet, AdmitDescriptors); err == nil {
			t.Errorf("an admit of more than %s was accepted", name)
		}
	}
}

func TestTheKeeperTakesEveryAnswerOfTheVectorsAndNoOther(t *testing.T) {
	v := loadVectors(t)
	for _, a := range v.Answers {
		if _, err := ParseAnswer(a.Message, a.Asked, a.SpawnID); err != nil {
			t.Errorf("%s to a %s: %v", a.Message, a.Asked, err)
		}
	}
	for _, a := range v.NotAnswers {
		if _, err := ParseAnswer(a.Message, a.Asked, a.SpawnID); err == nil {
			t.Errorf("%s was taken: %s", a.Why, a.Message)
		}
	}
	hello, err := Decode(v.Hello)
	if err != nil || hello.Type != TypeHello || hello.Netns == "" || hello.Machines != "" {
		t.Errorf("the hello %s: %+v %v", v.Hello, hello, err)
	}
	hello, err = Decode(v.HelloRoutingNoMachine)
	if err != nil || hello.Type != TypeHello || hello.Netns == "" || hello.Machines == "" {
		t.Errorf("the hello of a guard routing no machine %s: %+v %v", v.HelloRoutingNoMachine, hello, err)
	}
}

func TestParseRange(t *testing.T) {
	if p, err := ParseRange("10.213.0.0/16"); err != nil || p.String() != "10.213.0.0/16" {
		t.Fatalf("%v %v", p, err)
	}
	for _, bad := range []string{"", "10.213.0.0/24", "10.213.1.0/16", "10.213.0.0", "fd00::/16", "10.213.000.0/16"} {
		if _, err := ParseRange(bad); err == nil {
			t.Errorf("%q was accepted", bad)
		}
	}
}
