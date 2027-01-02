// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package protocol

import (
	"bytes"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/frame"
)

type frameVector struct {
	Stream     byte   `json:"stream"`
	PayloadHex string `json:"payload_hex"`
	EncodedHex string `json:"encoded_hex"`
}

type vectors struct {
	ReservedEnvPrefixes []string `json:"reserved_env_prefixes"`
	ReservedEnv         []string `json:"reserved_env"`
	Signals             []string `json:"signals"`
	Bounds              struct {
		MaxFramePayloadBytes int `json:"max_frame_payload_bytes"`
		MaxLineBytes         int `json:"max_line_bytes"`
	} `json:"bounds"`
	RequestBounds map[string]uint64 `json:"request_bounds"`
	Rlimits       map[string]struct {
		Least uint64 `json:"least"`
		Most  uint64 `json:"most"`
	} `json:"rlimits"`
	KeptUnbounded   []string          `json:"kept_unbounded_rlimits"`
	Frames          []frameVector     `json:"frames"`
	ControlFrames   []frameVector     `json:"control_frames"`
	RelayFrames     []frameVector     `json:"relay_frames"`
	TakenFrames     []frameVector     `json:"taken_frames"`
	ValidRequests   []json.RawMessage `json:"valid_requests"`
	InvalidRequests []struct {
		Why     string          `json:"why"`
		Code    string          `json:"code"`
		ID      string          `json:"id"`
		SpawnID string          `json:"spawn_id"`
		Request json.RawMessage `json:"request"`
	} `json:"invalid_requests"`
	Replies       []json.RawMessage `json:"replies"`
	HomeRequests  []json.RawMessage `json:"home_requests"`
	HomeReplies   []json.RawMessage `json:"home_replies"`
	HomeElsewhere struct {
		Made, Again, Reply json.RawMessage
		Asks               []askVector
	} `json:"home_elsewhere"`
	HomesNoDiskHolds []askVector       `json:"homes_no_disk_holds"`
	PacksRequests    []json.RawMessage `json:"packs_requests"`
	PacksReplies     []json.RawMessage `json:"packs_replies"`
	// InvalidReplies are lines every reader of a reply refuses.
	InvalidReplies []struct {
		Why  string `json:"why"`
		Line string `json:"line"`
	} `json:"invalid_replies"`
	AthanorIDs athanorIDVectors `json:"athanor_ids"`
}

// athanorIDVectors are the athanor id's grammar, each id its bytes in hex.
type athanorIDVectors struct {
	Valid, Invalid []struct {
		Why string `json:"why"`
		Hex string `json:"hex"`
	}
}

func loadVectors(t *testing.T) vectors {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "..", "contracts", "vectors", "keeper_protocol.json"))
	if err != nil {
		t.Fatal(err)
	}
	var v vectors
	if err := json.Unmarshal(data, &v); err != nil {
		t.Fatal(err)
	}
	return v
}

// athanorPattern holds the shared grammar of an athanor's id, which the
// cyfr command and Prima hold too.
func TestAthanorIDsAreTheSharedGrammar(t *testing.T) {
	ids := loadVectors(t).AthanorIDs
	if len(ids.Valid) == 0 || len(ids.Invalid) == 0 {
		t.Fatal("the vectors hold no athanor ids")
	}
	for _, want := range []bool{true, false} {
		list := ids.Valid
		if !want {
			list = ids.Invalid
		}
		for _, id := range list {
			raw, err := hex.DecodeString(id.Hex)
			if err != nil {
				t.Fatal(err)
			}
			if got := athanorPattern.Match(raw); got != want {
				t.Errorf("athanorPattern matches %s (%q): %v, want %v", id.Why, raw, got, want)
			}
		}
	}
}

// The frame and line bounds are each side's own constants; the vectors pin
// both sides to the same numbers.
func TestSharedBounds(t *testing.T) {
	v := loadVectors(t)
	if v.Bounds.MaxFramePayloadBytes != frame.MaxPayload {
		t.Fatalf("frame.MaxPayload is %d, the vectors pin %d", frame.MaxPayload, v.Bounds.MaxFramePayloadBytes)
	}
	if v.Bounds.MaxLineBytes != MaxLineBytes {
		t.Fatalf("MaxLineBytes is %d, the vectors pin %d", MaxLineBytes, v.Bounds.MaxLineBytes)
	}
}

func TestSharedFrameVectors(t *testing.T) {
	scratch := make([]byte, frame.MaxPayload)
	v := loadVectors(t)
	if len(v.ControlFrames) == 0 {
		t.Fatal("no control frame vectors")
	}
	for _, f := range v.ControlFrames {
		if f.Stream != frame.StreamControl {
			t.Fatalf("control frame vector on stream %d, want %d", f.Stream, frame.StreamControl)
		}
	}
	if len(v.RelayFrames) == 0 {
		t.Fatal("no relay frame vectors")
	}
	for _, f := range v.RelayFrames {
		if f.Stream != frame.StreamRelay {
			t.Fatalf("relay frame vector on stream %d, want %d", f.Stream, frame.StreamRelay)
		}
	}
	if len(v.TakenFrames) != 1 || v.TakenFrames[0].Stream != frame.StreamTaken {
		t.Fatalf("the relay's word of what was taken: %+v", v.TakenFrames)
	}
	for _, f := range slices.Concat(v.Frames, v.ControlFrames, v.RelayFrames, v.TakenFrames) {
		payload, _ := hex.DecodeString(f.PayloadHex)
		encoded, err := frame.Append(nil, f.Stream, payload)
		if err != nil {
			t.Fatal(err)
		}
		if got := hex.EncodeToString(encoded); got != f.EncodedHex {
			t.Errorf("stream %d: encoded %s, want %s", f.Stream, got, f.EncodedHex)
		}
		stream, decoded, err := frame.Read(bytes.NewReader(encoded), scratch)
		if err != nil || stream != f.Stream || !bytes.Equal(decoded, payload) {
			t.Errorf("stream %d: decoded %d %x %v", f.Stream, stream, decoded, err)
		}
	}
}

// The request ceilings, the signals, the reserved names and the rlimits
// are each side's own; the vectors pin both sides to the same ones.
func TestSharedRequestBounds(t *testing.T) {
	v := loadVectors(t)
	want := map[string]uint64{
		"max_args":              MaxArgs,
		"max_env":               MaxEnv,
		"max_value_bytes":       MaxValueBytes,
		"max_spec_bytes":        MaxSpecBytes,
		"max_grace_ms":          MaxGraceMs,
		"max_socket_path_bytes": MaxSocketPath,
		"max_home_bytes":        MaxHomeBytes,
		"max_hosts":             MaxHosts,
		"max_pty_size":          MaxPtySize,
		"max_pack_part_bytes":   MaxPackPartBytes,
		"max_pack_seq":          MaxPackSeq,
	}
	if !reflect.DeepEqual(v.RequestBounds, want) {
		t.Fatalf("the request bounds are %v, the vectors pin %v", want, v.RequestBounds)
	}
	if !reflect.DeepEqual(signals, v.Signals) {
		t.Fatalf("signals = %q, the vectors say %q", signals, v.Signals)
	}
	if !reflect.DeepEqual(reservedEnv, v.ReservedEnv) {
		t.Fatalf("reservedEnv = %q, the vectors say %q", reservedEnv, v.ReservedEnv)
	}
	limits := map[string][2]uint64{
		"nofile": {floors.Nofile, ceilings.Nofile},
		"nproc":  {floors.Nproc, ceilings.Nproc},
		"core":   {floors.Core, ceilings.Core},
		"fsize":  {floors.Fsize, ceilings.Fsize},
	}
	if len(v.Rlimits) != len(limits) {
		t.Fatalf("the vectors pin the rlimits %v, the keeper has %v", v.Rlimits, limits)
	}
	for name, r := range v.Rlimits {
		if got, ok := limits[name]; !ok || got != [2]uint64{r.Least, r.Most} {
			t.Fatalf("rlimits.%s is %v here, the vectors pin %d..%d", name, got, r.Least, r.Most)
		}
	}
	if !slices.Equal(v.KeptUnbounded, keptUnbounded) {
		t.Fatalf("keptUnbounded = %q, the vectors say %q", keptUnbounded, v.KeptUnbounded)
	}
}

func TestReservedEnvPrefixesAreTheSharedList(t *testing.T) {
	shared := loadVectors(t).ReservedEnvPrefixes
	if len(shared) == 0 {
		t.Fatal("no reserved_env_prefixes in the vectors")
	}
	if !reflect.DeepEqual(reservedEnvPrefixes, shared) {
		t.Fatalf("reservedEnvPrefixes = %q, the vectors say %q", reservedEnvPrefixes, shared)
	}
	// A spawn can never name the channel variable its client is given.
	if err := ValidateEnvName(ChannelEnv); err == nil {
		t.Fatalf("%s is not reserved", ChannelEnv)
	}
}

func TestSharedValidRequestsParse(t *testing.T) {
	for _, raw := range loadVectors(t).ValidRequests {
		if _, err := ParseRequest(raw); err != nil {
			t.Errorf("%s: refused: %v", raw, err)
		}
	}
}

// The keeper accepts every home request as valid: a kept spawn, one that is
// shared, a pty spawn, the three home requests and a disk list with and
// without after, and of one home.
func TestSharedHomeRequestsParse(t *testing.T) {
	requests := loadVectors(t).HomeRequests
	types := map[string]int{}
	for _, raw := range requests {
		req, err := ParseRequest(raw)
		if err != nil {
			t.Errorf("%s: refused: %v", raw, err)
			continue
		}
		types[req.Type]++
	}
	want := map[string]int{TypeSpawn: 3, TypeHomeMake: 1, TypeHomeMeasure: 1, TypeHomeRetire: 1, TypeDiskList: 3, TypeDiskRemove: 1}
	if !reflect.DeepEqual(types, want) {
		t.Fatalf("vectors: request types %v, want %v", types, want)
	}
}

// askVector is a request the keeper's state answers, with its answer.
type askVector struct {
	Request, Reply json.RawMessage
}

// sameJSON fails t where the reply encodes to other members than want.
func sameJSON(t *testing.T, reply any, want json.RawMessage) {
	t.Helper()
	line, err := json.Marshal(reply)
	if err != nil {
		t.Fatal(err)
	}
	var got, wanted map[string]any
	_ = json.Unmarshal(line, &got)
	_ = json.Unmarshal(want, &wanted)
	if !reflect.DeepEqual(got, wanted) {
		t.Fatalf("reply %s, want %s", line, want)
	}
}

// Each home request of a home another athanor's disk holds is a valid
// request, refused bad_request by the keeper's state
// (TestAHomeOnOneDiskIsRefusedToAnother in package serve), whose reply
// encodes to the vector's bytes: a home_make, and a home_measure and
// a home_retire of the home made.
func TestTheHomeElsewhereVectorsParse(t *testing.T) {
	v := loadVectors(t).HomeElsewhere
	made, err := ParseRequest(v.Made)
	if err != nil {
		t.Fatal(err)
	}
	again, err := ParseRequest(v.Again)
	if err != nil {
		t.Fatal(err)
	}
	if made.Home != again.Home || made.Athanor == again.Athanor {
		t.Fatalf("the two makes: %+v, %+v", made, again)
	}
	sameJSON(t, NewError(again.ID, "", CodeBadRequest), v.Reply)
	types := map[string]bool{}
	for _, ask := range v.Asks {
		req, err := ParseRequest(ask.Request)
		if err != nil {
			t.Fatal(err)
		}
		if req.Home != made.Home || req.Athanor != again.Athanor {
			t.Fatalf("an ask of another athanor: %+v", req)
		}
		types[req.Type] = true
		sameJSON(t, NewError(req.ID, "", CodeBadRequest), ask.Reply)
	}
	if want := map[string]bool{TypeHomeMeasure: true, TypeHomeRetire: true}; !reflect.DeepEqual(types, want) {
		t.Fatalf("the asks under another athanor are %v, want %v", types, want)
	}
}

// Each home request of a home no disk holds is valid, and is answered by
// the keeper's state (TestAHomeNoDiskHoldsIsAnsweredAndNothingIsMade in
// package serve) as the vector says: a measure refused home_absent, a
// retirement home_retired.
func TestTheHomesNoDiskHoldsVectorsParse(t *testing.T) {
	want := map[string]any{TypeHomeMeasure: NewError("", "", CodeHomeAbsent), TypeHomeRetire: NewHomeRetired("")}
	seen := map[string]bool{}
	for _, ask := range loadVectors(t).HomesNoDiskHolds {
		req, err := ParseRequest(ask.Request)
		if err != nil {
			t.Fatal(err)
		}
		seen[req.Type] = true
		switch reply := want[req.Type].(type) {
		case ErrorReply:
			reply.ID = req.ID
			sameJSON(t, reply, ask.Reply)
		case HomeRetired:
			reply.ID = req.ID
			sameJSON(t, reply, ask.Reply)
		default:
			t.Fatalf("a %s of a home no disk holds", req.Type)
		}
	}
	if len(seen) != len(want) {
		t.Fatalf("the vector asks %v, want one of each of %v", seen, want)
	}
}

// A kept spawn's home fields and a spawn's pty size are decoded; a spawn
// that names scratch and no pty is today's spawn.
func TestHomeFieldsAreDecoded(t *testing.T) {
	v := loadVectors(t)
	kept, err := ParseRequest(v.HomeRequests[0])
	if err != nil {
		t.Fatal(err)
	}
	if kept.HomeMode != HomeKept || kept.Home != "0f1e2d3c4b5a69788796a5b4c3d2e1f0" ||
		kept.HomeMaxBytes == nil || *kept.HomeMaxBytes != 1<<30 || kept.Pty != nil || kept.Shared || kept.Apart {
		t.Fatalf("kept spawn decoded to %+v", kept)
	}
	shared, err := ParseRequest(v.HomeRequests[len(v.HomeRequests)-1])
	if err != nil {
		t.Fatal(err)
	}
	if !shared.Shared || shared.Home != kept.Home {
		t.Fatalf("shared spawn decoded to %+v", shared)
	}
	pty, err := ParseRequest(v.HomeRequests[1])
	if err != nil {
		t.Fatal(err)
	}
	if pty.Pty == nil || pty.Pty.Rows == nil || *pty.Pty.Rows != 40 || pty.Pty.Cols == nil || *pty.Pty.Cols != 120 || pty.HomeMode != "" {
		t.Fatalf("pty spawn decoded to %+v", pty)
	}
	home, err := ParseRequest(v.HomeRequests[2])
	if err != nil {
		t.Fatal(err)
	}
	if home.Type != TypeHomeMake || home.ID != "22" || home.Home != kept.Home || home.Athanor != "ath_01a09fee-2c3d-7e4f-8a5b-6c7d8e9f0a1b" {
		t.Fatalf("home_make decoded to %+v", home)
	}
	list, err := ParseRequest(v.HomeRequests[6])
	if err != nil {
		t.Fatal(err)
	}
	if after, _ := list.After.Disk(); list.Type != TypeDiskList || list.ID != "27" || after != (DiskEntry{Athanor: "ath_one", Home: kept.Home}) {
		t.Fatalf("disk_list decoded to %+v", list)
	}
	disk, err := ParseRequest(v.HomeRequests[8])
	if err != nil {
		t.Fatal(err)
	}
	if disk.Type != TypeDiskRemove || disk.ID != "28" || disk.Athanor != home.Athanor || disk.Home != "" {
		t.Fatalf("disk_remove decoded to %+v", disk)
	}
	var scratch int
	for _, raw := range v.ValidRequests {
		req, err := ParseRequest(raw)
		if err != nil {
			t.Fatal(err)
		}
		if req.HomeMode == HomeScratch && req.Pty == nil {
			scratch++
		}
	}
	if scratch == 0 {
		t.Fatal("no valid spawn names home_mode scratch and no pty")
	}
}

// The home requests carry only their own members, and a kept home's id
// holds its grammar at both ends.
func TestHomeRequestBounds(t *testing.T) {
	longest := strings.Repeat("a", 64)
	for _, c := range []struct {
		line string
		ok   bool
	}{
		{`{"v":22,"type":"home_retire","id":"1","athanor":"ath_a","home":"vlt_a-1"}`, true},
		{`{"v":22,"type":"home_retire","id":"1","athanor":"ath_a","home":"` + longest + `"}`, true},
		{`{"v":22,"type":"home_retire","id":"1","athanor":"ath_a","home":"` + longest + `a"}`, false},
		{`{"v":22,"type":"home_retire","id":"1","athanor":"ath_a","home":"_a"}`, false},
		{`{"v":22,"type":"home_retire","id":"1","athanor":"ath_a","home":"a.b"}`, false},
		{`{"v":22,"type":"home_retire","id":"1","athanor":"ath_a","home":""}`, false},
		{`{"v":22,"type":"home_retire","id":"1","athanor":"ath_a"}`, false},
		{`{"v":22,"type":"home_retire","id":"1","athanor":"ath_a","home":"k","pool":"backends"}`, false},
		{`{"v":22,"type":"home_retire","id":"1","athanor":"ath_a","home":"k","home_mode":"kept"}`, false},
		{`{"v":22,"type":"home_retire","id":"1","athanor":"ath_a","home":"k","uid":1}`, false},
		{`{"v":22,"type":"home_make","home":"k"}`, false},
		{`{"v":22,"type":"disk_list","id":"1"}`, true},
		{`{"v":22,"type":"disk_list","id":"1","after":{"athanor":"ath_a"}}`, true},
		{`{"v":22,"type":"disk_list","id":"1","after":{"athanor":"ath_a","home":"k"}}`, true},
		{`{"v":22,"type":"disk_list","id":"1","after":{"athanor":"ath_a","home":"k"},"home":"k"}`, false},
		{`{"v":22,"type":"pool","id":"1","pool":"backends","home":"k"}`, false},
		{`{"v":22,"type":"pool","id":"1","pool":"backends","pty":{"rows":24,"cols":80}}`, false},
	} {
		req, err := ParseRequest([]byte(c.line))
		if c.ok != (err == nil) {
			t.Errorf("%s: request %+v, refusal %+v", c.line, req, err)
		}
	}
	spawn := `{"v":22,"type":"spawn","id":"1","place":"pl-1","pool":"backends","argv":["x"],"attach":{"path":"/run/a.sock","token":"` + strings.Repeat("a", 64) + `"}`
	for _, c := range []struct {
		fields string
		ok     bool
	}{
		{``, true},
		{`,"home_mode":"scratch"`, true},
		{`,"pty":{"rows":1,"cols":1000}`, true},
		{`,"pty":{"rows":1000,"cols":1}`, true},
		{`,"pty":{}`, false},
		{`,"pty":{"rows":-1,"cols":80}`, false},
		{`,"home_mode":"kept","home":"k","home_max_bytes":1125899906842624`, true},
		{`,"home_mode":"kept","home":"k","home_max_bytes":1125899906842625`, false},
		{`,"home_mode":"kept","home":"/var/lib/locus/kept/k"`, false},
		{`,"home_mode":"kept"`, false},
		{`,"home_mode":"scratch","home":"k"`, false},
		{`,"home_mode":"scratch","home_max_bytes":1`, false},
	} {
		req, err := ParseRequest([]byte(spawn + c.fields + "}"))
		if c.ok != (err == nil) {
			t.Errorf("spawn with %s: request %+v, refusal %+v", c.fields, req, err)
		}
	}
}

// A full page of disks of the longest athanors, each with one home of the longest
// id, fits one frame's payload.
func TestAPageOfDisksFitsAFrame(t *testing.T) {
	entries := make([]DiskEntry, MaxDiskList)
	for i := range entries {
		entries[i] = DiskEntry{Home: strings.Repeat("a", 64), Athanor: strings.Repeat("~", 252) + fmt.Sprintf("%04d", i)}
	}
	line, err := Encode(NewDisks(strings.Repeat("i", 64), entries, true))
	if err != nil {
		t.Fatal(err)
	}
	if len(line) > frame.MaxPayload {
		t.Fatalf("a full page of disks is %d bytes, past a frame's %d", len(line), frame.MaxPayload)
	}
	if empty, _ := Encode(NewDisks("1", nil, false)); string(empty) != `{"v":22,"type":"disks","id":"1","disks":[]}`+"\n" {
		t.Fatalf("an empty page is %s", empty)
	}
}

// The page after another begins after its last entry, a home of a disk or a disk
// that has none.
func TestAPageOfDisksEndsInItsLastEntry(t *testing.T) {
	last := DiskEntry{"ath_a", "vlt_b"}
	for _, entries := range [][]DiskEntry{{{"ath_a", "vlt_a"}, last}, {last, {Athanor: "ath_b"}}} {
		page := NewDisks("1", entries, true)
		if got, is := page.Last().Disk(); !is || got != entries[1] {
			t.Errorf("%+v ends in %+v", page, got)
		}
	}
}

func TestSharedInvalidRequestsAreRefusedWithTheirCode(t *testing.T) {
	for _, c := range loadVectors(t).InvalidRequests {
		_, err := ParseRequest(c.Request)
		if err == nil {
			t.Errorf("%s: accepted", c.Why)
			continue
		}
		reply := err.Reply()
		if reply.Code != c.Code || reply.ID != c.ID || reply.SpawnID != c.SpawnID {
			t.Errorf("%s: reply %+v, want code %s id %q spawn_id %q", c.Why, reply, c.Code, c.ID, c.SpawnID)
		}
	}
}

func TestSharedRepliesMatchTheEncoders(t *testing.T) {
	code, signal := 1, "SIGKILL"
	atCap, byMachine, byEither := MemoryCap, MemoryMachine, MemoryEither
	retired := NewExited("00112233445566778899aabbccddeeff", nil, &signal, nil)
	retired.Retired = true
	// A spawn in a person's VM its guest found no room for, refused once
	// made with the guest's held: the person's own work in the VM alone.
	vmNoMemory := NewNoMemory("sp-9", Held{Need: 384 << 20, Free: 128 << 20,
		Mine: []Holding{{Kind: KindProgram, Subject: "mcp_one", Bytes: 4608 << 20}, {Kind: KindTerminal, Subject: "mcp_two", Bytes: 3 << 30}}})
	vmNoMemory.SpawnID = "00112233445566778899aabbccddeeff"
	// The first of locus_homes.json's.
	certificate, _ := hex.DecodeString("308201453081f8a00302010202106a6e2281a6ccb070b879d01a553d38b3300506032b6570302f312d302b06035504030c246c6f635f6335366265636436623432356635343337323530303763386333643334343063301e170d3236313233313233353930305a170d3237303130323030303030305a3011310f300d060355040313066275696c6473302a300506032b65700321004fd099ccd47d7893dfe9ec24414ecb0d9b5420232aad30d91c465be33cbe65c4a3483046300e0603551d0f0101ff04040302078030130603551d25040c300a06082b06010505070301300c0603551d130101ff0402300030110603551d11040a300882066275696c6473300506032b6570034100400788ecb1b3cb3bb54d2e06365da88b2f2fe5b6f807f419a84ea0f7caa2ab595329f603a73f4fa2a106646c24760c7e56909c44ec6e9a7de9d0136424f80c00")
	built := []any{
		NewSpawned("7", "00112233445566778899aabbccddeeff", 20007, 41),
		NewError("8", "", CodeCapacity),
		NewError("8", "00112233445566778899aabbccddeeff", CodeExecFailed),
		NewError("", "00112233445566778899aabbccddeeff", CodeUnknownSpawn),
		NewExited("00112233445566778899aabbccddeeff", &code, nil, nil),
		NewExited("00112233445566778899aabbccddeeff", nil, &signal, nil),
		retired,
		NewReleased("00112233445566778899aabbccddeeff"),
		NewPoolReply("9", "backends", 32, 30, 1),
		NewExited("00112233445566778899aabbccddeeff", nil, &signal, &atCap),
		NewError("12", "", CodeMemoryUnavailable),
		NewError("31", "", CodeHostsUnresolved),
		NewError("31", "", CodeGuardUnavailable),
		NewExited("00112233445566778899aabbccddeeff", nil, &signal, &byMachine),
		NewPlaced("pl-1", 384<<20),
		NewAssigned("as-1"),
		NewMeasured("26", Whose{Kind: KindBuild, Athanor: "family@example"}, Reading{Bytes: 1 << 20}, 3),
		NewError("pl-1", "", CodeBadRequest),
		NewMeasured("25", Whose{Kind: KindProgram, Athanor: "ath_01a09fee-2c3d-7e4f-8a5b-6c7d8e9f0a1b", Subject: "mcp_01a09fee-2c3d-7e4f-8a5b-6c7d8e9f0a1c"}, Reading{Bytes: 256 << 20, CPUUs: 1_500_250}, 412),
		NewMeasured("25", Whose{Kind: KindWarm}, Reading{Bytes: 192 << 20, Lesser: true, CPUUs: 75}, 0),
		NewReported("rp-1", Report{Boot: "5f0c3a9e1b7d4c2a8e6f0b3d5a7c9e1f", Budget: 5888 << 20, Work: 4832 << 20, Floor: 40 << 20, Used: 640 << 20, Wall: WallGiven,
			Counters: []Counter{
				{Rev: 7, Day: "2026-11-27", Athanor: "ath_01a09fee-2c3d-7e4f-8a5b-6c7d8e9f0a1b", Kind: KindProgram, Subject: "mcp_01a09fee-2c3d-7e4f-8a5b-6c7d8e9f0a1c",
					Bytes: 256 << 20, MiBMs: 512_000, MeasuredMs: 2000, CPUMs: 1500, PeakBytes: 288 << 20, Machine: 1},
				{Rev: 8, Day: "2026-11-27", Athanor: "ath_01a09fee-2c3d-7e4f-8a5b-6c7d8e9f0a1b", Kind: KindComputer,
					Bytes: 360 << 20, MiBMs: 720_000, MeasuredMs: 2000, CPUMs: 310, PeakBytes: 784 << 20},
				{Rev: 9, Day: "2026-11-26", Athanor: "ath_01a09fee-2c3d-7e4f-8a5b-6c7d8e9f0a1b", Kind: KindTerminal, Subject: "mcp_01a09fee-2c3d-7e4f-8a5b-6c7d8e9f0a1c", Cap: 1},
			},
			Next: 9}),
		NewReported("rp-2", Report{Boot: "5f0c3a9e1b7d4c2a8e6f0b3d5a7c9e1f", Wall: WallLacking,
			Counters: []Counter{{Rev: 1, Day: "2026-11-27", Kind: KindWarm, Bytes: 192 << 20, MiBMs: 384, MeasuredMs: 2, CPUMs: 1, PeakBytes: 192 << 20}}}),
		NewReported("rp-3", Report{Boot: "5f0c3a9e1b7d4c2a8e6f0b3d5a7c9e1f", Budget: 5888 << 20, Work: 4832 << 20, Wall: WallNoRoom}),
		NewError("25", "", CodeUnmeasured),
		NewExited("00112233445566778899aabbccddeeff", nil, &signal, &byEither),
		NewPlaced("pl-5", 2416<<20),
		NewNoMemory("pl-3", Held{Need: 800 << 20, Free: 256 << 20,
			Mine:   []Holding{{Kind: KindProgram, Subject: "mcp_one", Bytes: 384 << 20}, {Kind: KindComputer, Bytes: 368 << 20}, {Kind: KindRun, Bytes: 144 << 20}},
			Others: 1536 << 20}),
		NewNoMemory("pl-4", Held{Need: 800 << 20}),
		vmNoMemory,
		NewGiveWay("pl-2"),
		NewHostRefused("00112233445566778899aabbccddeeff", RefusedHost{Host: "raw.githubusercontent.com", Reason: ReasonNotNamed}),
		NewHostRefused("00112233445566778899aabbccddeeff", RefusedHost{Host: "six.example.com", Reason: ReasonNoIPv4}),
		NewIdentified("60", "loc_c56becd6b425f543725007c8c3d3440c", "8c8c196285b4e61cb38cc4e715e6026f9f770712a1fcb1bd8abf5b2a338a496f"),
		NewHomeKeyed("61", "6f57f476c56fa5b23d3b6002a8d59c7866659a80e942550a69fe97f962822799"),
		NewError("62", "", CodeUnknownHome),
		NewError("62", "", CodeUnreadHome),
		NewVouched("63", "loc_c56becd6b425f543725007c8c3d3440c", "S98eHtBTnD6d05PHSmyLWcQvsCSC4FlZ11ataCJtEgNRU3vE6s6Lvb5bRkVBoU6tsDccgpRLd20K70BUwtWDBw"),
		NewAttested("64", &AttestedVM{Incarnation: "0f1e2d3c4b5a69788796a5b4c3d2e1f0", Checkpoint: 3, ID: "a1b2c3d4e5f60718293a4b5c6d7e8f90",
			Signature: "tmvGWqbLcYw9wcYINcIuBOuGmMRQnxWf9D6YOJnISyy5e2zPzPU7PNtq1NRMoGNRgk1wO1jGjUuTQ5yxfzoMBg"}),
		NewAttested("65", nil),
		NewCertified("66", certificate),
	}
	want := loadVectors(t).Replies
	if len(want) != len(built) {
		t.Fatalf("%d vectors for %d encoders", len(want), len(built))
	}
	for i, reply := range built {
		line, err := Encode(reply)
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.HasSuffix(line, []byte("\n")) || bytes.Count(line, []byte("\n")) != 1 {
			t.Fatalf("reply %d is not one line: %q", i, line)
		}
		var got, expected map[string]any
		_ = json.Unmarshal(line, &got)
		_ = json.Unmarshal(want[i], &expected)
		if !reflect.DeepEqual(got, expected) {
			t.Errorf("reply %d = %s, want %s", i, line, want[i])
		}
	}
}

// A report's after is a whole number, decoded as its rev, and a disk_list's an
// entry of its list: neither takes the other's.
func TestAReportsAfterIsARev(t *testing.T) {
	var revs []uint64
	for _, raw := range loadVectors(t).ValidRequests {
		req, err := ParseRequest(raw)
		if err != nil {
			t.Fatal(err)
		}
		if req.Type != TypeReport {
			continue
		}
		rev, ok := req.After.Rev()
		if _, is := req.After.Disk(); !ok || is {
			t.Fatalf("a report's after decoded to %+v", req.After)
		}
		revs = append(revs, rev)
	}
	if !slices.Equal(revs, []uint64{0, MaxRev, 0}) {
		t.Fatalf("the vectors' reports are after %v", revs)
	}
	for _, line := range []string{
		`{"v":22,"type":"report","id":"r","after":1.0}`,
		`{"v":22,"type":"report","id":"r","after":1e3}`,
		`{"v":22,"type":"report","id":"r","after":true}`,
		`{"v":22,"type":"report","id":"r","after":null}`,
		`{"v":22,"type":"disk_list","id":"r","after":{"id":"k"}}`,
		`{"v":22,"type":"disk_list","id":"r","after":5}`,
		`{"v":22,"type":"report","id":"r","after":{"athanor":"ath_a"}}`,
	} {
		if _, err := ParseRequest([]byte(line)); err == nil || err.Reply() != NewError("r", "", CodeBadRequest) {
			t.Errorf("%s: refusal %+v", line, err)
		}
	}
}

// A full page of counters of the longest athanors and subjects, every
// number at its most, fits one line of the channel.
func TestAPageOfCountersFitsALine(t *testing.T) {
	most := ^uint64(0)
	page := make([]Counter, admission.ReportCounters)
	for i := range page {
		page[i] = Counter{Rev: MaxRev, Day: "2026-11-27", Athanor: strings.Repeat("a", 256), Kind: KindTerminal, Subject: strings.Repeat("s", 64),
			Bytes: most, MiBMs: most, MeasuredMs: most, CPUMs: most, PeakBytes: most, Cap: most, Machine: most, Either: most}
	}
	line, err := Encode(NewReported(strings.Repeat("i", 64), Report{Boot: strings.Repeat("b", 32), Budget: most, Work: most, Floor: most,
		Used: most, Wall: WallLacking, Counters: page, Next: MaxRev}))
	if err != nil {
		t.Fatal(err)
	}
	if len(line) > MaxLineBytes {
		t.Fatalf("a full page of counters is %d bytes, past a line's %d", len(line), MaxLineBytes)
	}
}

// The keeper accepts every packs request: a hold, a put's first and last
// parts, their parts decoded, and a kept spawn naming its generation.
func TestSharedPacksRequestsParse(t *testing.T) {
	var parts [][]byte
	var spawn *Request
	for _, raw := range loadVectors(t).PacksRequests {
		req, err := ParseRequest(raw)
		if err != nil {
			t.Fatalf("%s: refused: %v", raw, err)
		}
		switch req.Type {
		case TypePacksPut:
			parts = append(parts, req.Part())
		case TypeSpawn:
			spawn = req
		}
	}
	if len(parts) != 2 || string(parts[0]) != "hello" || len(parts[1]) != 0 {
		t.Fatalf("parts %q", parts)
	}
	if spawn == nil || spawn.Packs == nil || spawn.Packs.Digest != "sha256:"+strings.Repeat("0123456789abcdef", 4) {
		t.Fatalf("the spawn's packs: %+v", spawn)
	}
}

func TestSharedPacksRepliesMatchTheEncoders(t *testing.T) {
	built := []any{
		NewPacksReply("40", PacksHeld),
		NewPacksReply("40", PacksMissing),
		NewPacksReply("41", PacksTaken),
		NewPacksReply("42", PacksHeld),
		NewError("42", "", CodePacksRefused),
		NewError("40", "", CodeUnavailable),
		NewError("41", "", CodePacksBusy),
	}
	want := loadVectors(t).PacksReplies
	if len(want) != len(built) {
		t.Fatalf("%d vectors for %d encoders", len(want), len(built))
	}
	for i, reply := range built {
		line, err := Encode(reply)
		if err != nil {
			t.Fatal(err)
		}
		var got, expected map[string]any
		_ = json.Unmarshal(line, &got)
		_ = json.Unmarshal(want[i], &expected)
		if !reflect.DeepEqual(got, expected) {
			t.Errorf("packs reply %d = %s, want %s", i, line, want[i])
		}
	}
}

// A put's largest part, in base64, fits one line with room for the rest
// of the request.
func TestAPacksPutsLargestPartFitsALine(t *testing.T) {
	data := base64.StdEncoding.EncodeToString(make([]byte, MaxPackPartBytes))
	line := `{"v":22,"type":"packs_put","id":"` + strings.Repeat("i", 64) + `","athanor":"` + strings.Repeat("a", 256) +
		`","lifetime":"` + strings.Repeat("l", 128) + `","digest":"sha256:` + strings.Repeat("0", 64) + `","seq":65536,"last":true,"data":"` + data + `"}`
	if len(line) > MaxLineBytes {
		t.Fatalf("the largest put is %d bytes, past a line's %d", len(line), MaxLineBytes)
	}
	req, err := ParseRequest([]byte(line))
	if err != nil || len(req.Part()) != MaxPackPartBytes {
		t.Fatalf("%v", err)
	}
	over := base64.StdEncoding.EncodeToString(make([]byte, MaxPackPartBytes+1))
	if _, err := ParseRequest([]byte(strings.Replace(line, data, over, 1))); err == nil {
		t.Fatal("a part past the bound parsed")
	}
}

func TestSharedHomeRepliesMatchTheEncoders(t *testing.T) {
	built := []any{
		NewHomeMade("22", 40001),
		NewHomeMeasured("23", 1<<20),
		NewHomeRetired("24"),
		NewError("20", "", CodeHomeOverCap),
		NewError("21", "", CodeUIDBusy),
		NewHomeMeasured("23", 0),
		NewError("23", "", CodeHomeAbsent),
		NewError("22", "", CodeUnavailable),
		NewHomeMade("25", 40001),
		NewDisks("26", []DiskEntry{{"ath_a", "0f1e2d3c4b5a69788796a5b4c3d2e1f0"}, {"ath_a", "vlt_a"}, {Athanor: "ath_b"}, {"i.0123.ath_b", "vlt_b"}}, true),
		NewDisks("27", nil, false),
		NewDiskReply("28", DiskRemoved),
		NewDiskReply("28", DiskRemoving),
		NewError("28", "", CodeInternal),
	}
	want := loadVectors(t).HomeReplies
	if len(want) != len(built) {
		t.Fatalf("%d vectors for %d encoders", len(want), len(built))
	}
	for i, reply := range built {
		line, err := Encode(reply)
		if err != nil {
			t.Fatal(err)
		}
		var got, expected map[string]any
		_ = json.Unmarshal(line, &got)
		_ = json.Unmarshal(want[i], &expected)
		if !reflect.DeepEqual(got, expected) {
			t.Errorf("home reply %d = %s, want %s", i, line, want[i])
		}
	}
}

func TestSpawnRequestFieldsAreDecoded(t *testing.T) {
	req, err := ParseRequest(loadVectors(t).ValidRequests[1])
	if err != nil {
		t.Fatal(err)
	}
	if req.Pool != "backends" || !reflect.DeepEqual(req.Argv, []string{"node", "probe.mjs"}) || req.Attach.Path != "/run/locus/attach.sock" {
		t.Fatalf("request %+v", req)
	}
	if got := req.Rlimits.Resolve(); got != (Limits{Nofile: 256, Nproc: 32, Core: 0, Fsize: 1 << 20}) {
		t.Fatalf("limits %+v", got)
	}
}

// A resize names its spawn and the terminal's new size.
func TestResizeIsDecoded(t *testing.T) {
	var resizes int
	for _, raw := range loadVectors(t).ValidRequests {
		req, err := ParseRequest(raw)
		if err != nil {
			t.Fatal(err)
		}
		if req.Type != TypeResize {
			continue
		}
		resizes++
		if req.SpawnID != "00112233445566778899aabbccddeeff" || req.Rows == nil || *req.Rows != 50 || req.Cols == nil || *req.Cols != 132 {
			t.Fatalf("resize decoded to %+v", req)
		}
	}
	if resizes != 1 {
		t.Fatalf("%d valid resizes in the vectors, want 1", resizes)
	}
}

func TestControlIsDecodedAndDefaultsToNone(t *testing.T) {
	v := loadVectors(t)
	var withControl, without, plain int
	for _, raw := range v.ValidRequests {
		req, err := ParseRequest(raw)
		if err != nil {
			t.Fatal(err)
		}
		if req.Type != TypeSpawn {
			continue
		}
		switch {
		case req.Control:
			withControl++
			if req.Pool != "runner" || req.Env["RUNTIME_RUNNER_ID"] != "run_01a09fee-1c2d-7e3f-8a4b-5c6d7e8f9a0b" {
				t.Fatalf("the runner vector decoded to %+v", req)
			}
		case bytes.Contains(raw, []byte(`"control"`)):
			without++
		default:
			plain++
		}
	}
	if withControl == 0 || without == 0 || plain == 0 {
		t.Fatalf("vectors: %d with control, %d with control false, %d without the field", withControl, without, plain)
	}
}

// A spawn names no bound of its own, whatever its pool: the keeper sets
// its memory and processors by its place's kind, so one naming either is
// refused.
func TestASpawnNamesNoBound(t *testing.T) {
	for _, pool := range []string{"build", "backends", "runner"} {
		for member, value := range map[string]any{"memory_bytes": 1 << 30, "cpu_quota": 100_000} {
			message := map[string]any{
				"v": Version, "type": TypeSpawn, "id": "bound-check", "place": "pl-1", "pool": pool,
				"argv": []string{"true"}, "env": map[string]string{}, member: value,
				"attach": Attach{Path: "/run/a.sock", Token: strings.Repeat("a", 64)},
			}
			line, err := json.Marshal(message)
			if err != nil {
				t.Fatal(err)
			}
			req, refused := ParseRequest(line)
			// An unknown member is refused before any id is read.
			if req != nil || refused == nil || refused.Reply() != NewError("", "", CodeBadRequest) {
				t.Errorf("%s spawn naming %s: request %+v, refusal %+v", pool, member, req, refused)
			}
		}
	}
}

func TestAKeptSpawnTakesNoFileSizeLimitUnlessItAsks(t *testing.T) {
	var none *Rlimits
	kept := none.ResolveKept()
	if kept.Fsize != Unlimited || kept.Nofile != ceilings.Nofile || kept.Nproc != ceilings.Nproc {
		t.Fatalf("a kept spawn's defaults %+v", kept)
	}
	fsize := uint64(1 << 20)
	if got := (&Rlimits{Fsize: &fsize}).ResolveKept(); got.Fsize != 1<<20 {
		t.Fatalf("a kept spawn's own fsize is %d", got.Fsize)
	}
	nproc := uint64(8)
	if got := (&Rlimits{Nproc: &nproc}).ResolveKept(); got.Fsize != Unlimited || got.Nproc != 8 {
		t.Fatalf("a kept spawn lowering nproc alone: %+v", got)
	}
	if none.Resolve().Fsize != ceilings.Fsize {
		t.Fatal("a scratch spawn lost its file-size ceiling")
	}
}

func TestRlimitsDefaultToTheCeilings(t *testing.T) {
	var none *Rlimits
	if none.Resolve() != ceilings {
		t.Fatal("absent rlimits do not resolve to the ceilings")
	}
	if ceilings != (Limits{Nofile: 1024, Nproc: 1024, Core: 0, Fsize: 256 << 20}) {
		t.Fatalf("ceilings %+v", ceilings)
	}
	nproc := uint64(8)
	if got := (&Rlimits{Nproc: &nproc}).Resolve(); got.Nproc != 8 || got.Nofile != 1024 {
		t.Fatalf("partial override %+v", got)
	}
}

func TestMalformedJSONIsRefusedWithoutEchoingInput(t *testing.T) {
	for _, line := range []string{
		`not json`,
		`{"v":22,"type":"pool","id":"1","pool":"backends"} {"v":2}`,
		`{"v":22,"type":"spawn","id":"1","pool":"backends","argv":"secret-value"}`,
		`[]`,
		``,
	} {
		_, err := ParseRequest([]byte(line))
		if err == nil {
			t.Errorf("%q accepted", line)
			continue
		}
		if err.Code != CodeBadRequest {
			t.Errorf("%q: code %s", line, err.Code)
		}
		if strings.Contains(err.Detail, "secret-value") {
			t.Errorf("%q: detail echoes the input: %s", line, err.Detail)
		}
	}
}

func TestEnvValueNeverAppearsInARefusal(t *testing.T) {
	line := `{"v":22,"type":"spawn","id":"1","pool":"backends","argv":["x"],"env":{"TOKEN":"secret-value\u0000"},"memory_bytes":536870912,"attach":{"path":"/run/a.sock","token":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}}`
	_, err := ParseRequest([]byte(line))
	if err == nil {
		t.Fatal("a NUL in an env value was accepted")
	}
	if strings.Contains(err.Detail, "secret-value") {
		t.Fatalf("detail echoes the value: %s", err.Detail)
	}
}

func TestValidateCommandBounds(t *testing.T) {
	if err := ValidateCommand(make([]string, MaxArgs+1), nil); err == nil {
		t.Error("too many arguments accepted")
	}
	if err := ValidateCommand([]string{""}, nil); err == nil {
		t.Error("empty argv[0] accepted")
	}
	env := map[string]string{}
	for i := 0; i <= MaxEnv; i++ {
		env["V"+strings.Repeat("A", i%100)+string(rune('A'+i%26))+hex.EncodeToString([]byte{byte(i)})] = "x"
	}
	if err := ValidateCommand([]string{"x"}, env); err == nil {
		t.Error("too many variables accepted")
	}
	big := map[string]string{}
	for i := 0; i < 9; i++ {
		big["BIG_"+string(rune('A'+i))] = strings.Repeat("x", MaxValueBytes)
	}
	if err := ValidateCommand([]string{"x"}, big); err == nil {
		t.Error("a command above MaxSpecBytes was accepted")
	}
	if err := ValidateCommand([]string{"x"}, map[string]string{"V": strings.Repeat("x", MaxValueBytes+1)}); err == nil {
		t.Error("an oversize value was accepted")
	}
	for _, name := range []string{"HOME", "TMPDIR", "CYFR_KEY", "LOCUS_BACKENDS_PORT", "1ABC", "", "A-B"} {
		if err := ValidateEnvName(name); err == nil {
			t.Errorf("env name %q accepted", name)
		}
	}
	for _, name := range []string{"GITHUB_TOKEN", "NODE_ENV", "_x", "lower"} {
		if err := ValidateEnvName(name); err != nil {
			t.Errorf("env name %q refused: %v", name, err)
		}
	}
}

func TestLineReaderSplitsAndDiscardsOversizeLines(t *testing.T) {
	long := strings.Repeat("x", MaxLineBytes+1)
	input := "first\n" + long + "\nsecond\n" + strings.Repeat("y", MaxLineBytes) + "\npartial"
	lr := NewLineReader(strings.NewReader(input))

	line, tooLong, err := lr.Next()
	if err != nil || tooLong || string(line) != "first" {
		t.Fatalf("first: %q %v %v", line, tooLong, err)
	}
	line, tooLong, err = lr.Next()
	if err != nil || !tooLong || line != nil {
		t.Fatalf("oversize: %d bytes %v %v", len(line), tooLong, err)
	}
	line, tooLong, err = lr.Next()
	if err != nil || tooLong || string(line) != "second" {
		t.Fatalf("second: %q %v %v", line, tooLong, err)
	}
	line, tooLong, err = lr.Next()
	if err != nil || tooLong || len(line) != MaxLineBytes {
		t.Fatalf("a line of exactly the maximum: %d %v %v", len(line), tooLong, err)
	}
	if _, _, err := lr.Next(); !errors.Is(err, io.EOF) {
		t.Fatalf("end: %v", err)
	}
}

// Every reply the vectors hold decodes, as a client reads it, into the
// reply its type names, and that reply encodes back to the vector's line:
// no member is lost or added on the client's side.
func TestSharedRepliesParseAsTheirTypes(t *testing.T) {
	v := loadVectors(t)
	for _, set := range [][]json.RawMessage{v.Replies, v.HomeReplies, v.PacksReplies} {
		for i, line := range set {
			reply, err := ParseReply(line)
			if err != nil {
				t.Fatalf("reply %d %s: %v", i, line, err)
			}
			again, err := Encode(reply)
			if err != nil {
				t.Fatal(err)
			}
			var got, want map[string]any
			_ = json.Unmarshal(again, &got)
			_ = json.Unmarshal(line, &want)
			if !reflect.DeepEqual(got, want) {
				t.Errorf("reply %d decoded as %T encodes %s, want %s", i, reply, again, line)
			}
			if got["type"] != reflect.ValueOf(reply).FieldByName("Type").String() {
				t.Errorf("reply %d decoded as %T of type %v", i, reply, got["type"])
			}
		}
	}
}

// A line of another version, of a type no reply has, carrying a member its
// type lacks, or followed by more is no reply, and the refusal never
// quotes a value of the line.
func TestALineThatIsNoReplyIsRefusedWithoutEchoingIt(t *testing.T) {
	secret := "planted-0b1c2d3e"
	for _, line := range []string{
		`{"v":8,"type":"released","spawn_id":"` + secret + `"}`,
		`{"type":"released","spawn_id":"` + secret + `"}`,
		`{"v":22,"type":"` + secret + `"}`,
		`{"v":22,"type":"spawn","id":"` + secret + `"}`,
		`{"v":22,"type":"released","spawn_id":"00112233445566778899aabbccddeeff","extra":"` + secret + `"}`,
		`{"v":22,"type":"released","spawn_id":"00112233445566778899aabbccddeeff"} {}`,
		`{"v":22,"type":"placed","id":"` + secret + `","memory_bytes":"` + secret + `"}`,
		`not json ` + secret,
	} {
		reply, err := ParseReply([]byte(line))
		if err == nil {
			t.Errorf("%s parsed as %#v", line, reply)
			continue
		}
		if strings.Contains(err.Error(), secret) {
			t.Errorf("the refusal of %s quotes it: %v", line, err)
		}
	}
}

// A report's cursor encodes as its rev and a disk list's as its entry, each read
// back by the keeper as the cursor it was.
func TestACursorEncodesAsTheCursorItIs(t *testing.T) {
	for _, c := range []struct {
		req  Request
		want string
	}{
		{Request{V: Version, Type: TypeReport, ID: "rp-1", After: AfterRev(7)}, `"after":7`},
		{Request{V: Version, Type: TypeReport, ID: "rp-1", After: AfterRev(0)}, `"after":0`},
		{Request{V: Version, Type: TypeDiskList, ID: "dl-1", After: AfterDisk(DiskEntry{"ath_a", "vlt_a"})}, `"after":{"athanor":"ath_a","home":"vlt_a"}`},
		{Request{V: Version, Type: TypeDiskList, ID: "dl-1", After: AfterDisk(DiskEntry{Athanor: "ath_a"})}, `"after":{"athanor":"ath_a"}`},
	} {
		line, err := json.Marshal(c.req)
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Contains(line, []byte(c.want)) {
			t.Fatalf("%s carries no %s", line, c.want)
		}
		req, rerr := ParseRequest(line)
		if rerr != nil {
			t.Fatalf("%s: %s", line, rerr.Detail)
		}
		if !reflect.DeepEqual(req.After, c.req.After) {
			t.Fatalf("%s reads back as %+v", line, req.After)
		}
	}
	if line, _ := json.Marshal(Request{V: Version, Type: TypeReport, ID: "rp-1", After: &Cursor{}}); !bytes.Contains(line, []byte(`"after":null`)) {
		t.Fatalf("a cursor of neither form encodes %s", line)
	} else if _, rerr := ParseRequest(line); rerr == nil {
		t.Fatalf("%s parsed", line)
	}
}

// Every line the shared vectors' invalid_replies hold is refused, as
// Prima's reader refuses it, and the refusal names no value of it.
func TestSharedInvalidRepliesAreRefused(t *testing.T) {
	refused := loadVectors(t).InvalidReplies
	if len(refused) < 60 {
		t.Fatalf("only %d invalid replies", len(refused))
	}
	for _, c := range refused {
		reply, err := ParseReply([]byte(c.Line))
		if err == nil {
			t.Errorf("%s: %s read as %#v", c.Why, c.Line, reply)
		} else if len(c.Line) > 8 && strings.Contains(err.Error(), c.Line) {
			t.Errorf("%s: the refusal quotes the line: %v", c.Why, err)
		}
	}
}

// A line past the protocol's bound is no reply, whatever it holds.
func TestAReplyPastTheLineBoundIsRefused(t *testing.T) {
	pad := strings.Repeat(" ", MaxLineBytes)
	if _, err := ParseReply([]byte(`{"v":22,"type":"released","spawn_id":"00112233445566778899aabbccddeeff"}` + pad)); err == nil {
		t.Fatal("a reply past the line bound was read")
	}
}
