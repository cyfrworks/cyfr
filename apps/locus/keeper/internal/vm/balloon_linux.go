// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package vm

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
)

// balloon is the VMM's API's own path of the guest's balloon.
const balloon = "/balloon"

// balloonStatsSeconds is how often the VMM asks the guest what its memory
// holds.
const balloonStatsSeconds = 1

// Balloon is the guest's balloon as the VMM has it: the size it was last
// asked for and the size it has, and what the guest last said of its own
// memory.
type Balloon struct {
	TargetMiB int
	// HeldBytes is what the balloon holds now, by the guest's driver's word.
	HeldBytes uint64
	Guest     GuestMemory
}

// GuestMemory is the guest's own word of its memory, in bytes and in counts
// since its boot. Nothing says when it was given: the VMM repeats the last
// it heard, so only one that differs from the one before is known to be new.
// It decides what is asked of the guest and never what the guest is charged.
type GuestMemory struct {
	// Told says the guest gave Total, Available and Caches, without which it
	// says nothing.
	Told                           bool
	Total, Available, Caches, Free uint64
	MinorFaults, OOMKills          uint64
}

// Inflate asks the guest's balloon to hold mib of the guest's memory, which
// is the host's as each page of it is given up; less, or 0, gives the rest
// back. The guest does it in its own time, or never (Balloon.HeldBytes), and
// takes pages back by itself where it would else run out.
func (m *Machine) Inflate(ctx context.Context, mib int) error {
	if mib < 0 {
		return fmt.Errorf("vm: %s: a balloon of %d MiB", balloon, mib)
	}
	_, err := m.call(ctx, http.MethodPatch, balloon, map[string]any{"amount_mib": mib})
	return err
}

// Balloon reads the guest's balloon.
func (m *Machine) Balloon(ctx context.Context) (Balloon, error) {
	const path = balloon + "/statistics"
	answer, err := m.call(ctx, http.MethodGet, path, nil)
	if err != nil {
		return Balloon{}, err
	}
	var s struct {
		TargetMiB   *int    `json:"target_mib"`
		ActualPages *uint32 `json:"actual_pages"`
		Total       *uint64 `json:"total_memory"`
		Available   *uint64 `json:"available_memory"`
		Caches      *uint64 `json:"disk_caches"`
		Free        uint64  `json:"free_memory"`
		MinorFaults uint64  `json:"minor_faults"`
		OOMKills    uint64  `json:"oom_kill"`
	}
	if err := json.Unmarshal(answer, &s); err != nil {
		return Balloon{}, fmt.Errorf("vm: %s: %w", path, err)
	}
	if s.TargetMiB == nil || s.ActualPages == nil {
		return Balloon{}, fmt.Errorf("vm: %s says no size of the balloon", path)
	}
	b := Balloon{TargetMiB: *s.TargetMiB, HeldBytes: uint64(*s.ActualPages) << 12}
	if s.Total != nil && s.Available != nil && s.Caches != nil {
		b.Guest = GuestMemory{Told: true, Total: *s.Total, Available: *s.Available, Caches: *s.Caches, Free: s.Free,
			MinorFaults: s.MinorFaults, OOMKills: s.OOMKills}
	}
	return b, nil
}
