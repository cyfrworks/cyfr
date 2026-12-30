// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package vm

import (
	"bufio"
	"context"
	"crypto/hmac"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"time"

	"github.com/cyfr/locus/keeper/internal/checkpoint"
)

// A machine is saved and resumed by its VMM's own API: its processors stopped
// (Pause), its memory and its VMM's state written to two files of the folder it
// was given (Snapshot), and, once that VMM has ended, both loaded into another
// started for it (Config.Resume), which stands still until Go. The memory file
// is mapped, not read: the VMM takes each page from it as the guest touches it,
// and keeps what it changes to itself. So the file is not to change while the
// VMM lives, and once it is mapped it needs no name.

const (
	// loadWait bounds the loading of a checkpoint, which maps its memory.
	loadWait = 30 * time.Second
	// saveWait is past any saving: its caller's context bounds it.
	saveWait = 24 * time.Hour
	// snapshotScatterMiB allows for partly occupied hotplug slots beyond
	// the slots needed to hold the plugged blocks together.
	snapshotScatterMiB = 2 * PlugMiB
)

// Pause stops the guest's processors where they are.
func (m *Machine) Pause(ctx context.Context) error { return m.state(ctx, "Paused") }

// Go has them go on.
func (m *Machine) Go(ctx context.Context) error {
	m.started = time.Now()
	return m.state(ctx, "Resumed")
}

func (m *Machine) state(ctx context.Context, state string) error {
	_, err := m.call(ctx, http.MethodPatch, "/vm", map[string]any{"state": state})
	return err
}

// SnapshotMemoryMiB estimates the space for a full Firecracker snapshot from
// the boot and plugged memory. Firecracker writes partially plugged slots in
// full. The volume's reserve can absorb scattering beyond the allowance.
func SnapshotMemoryMiB(boot, ceiling, plugged int) int {
	if plugged == 0 {
		return boot
	}
	wholeSlots := (plugged + PlugMiB - 1) / PlugMiB * PlugMiB
	return min(ceiling, boot+wholeSlots+snapshotScatterMiB)
}

// Snapshot writes the paused machine whole into its folder, synced, within
// ctx: its memory takes as long as the volume needs to take it. The guest's
// vsock connections end as it next goes on, whatever comes of this.
func (m *Machine) Snapshot(ctx context.Context) error {
	if m.save == "" {
		return errors.New("vm: the machine has no folder to be saved in")
	}
	_, err := m.callWithin(ctx, saveWait, http.MethodPut, "/snapshot/create", map[string]any{"snapshot_type": "Full",
		"snapshot_path": checkpoint.State(m.save), "mem_file_path": checkpoint.Memory(m.save)})
	return err
}

// load gives the VMM the machine saved in folder in place of a boot, its vsock
// device at this machine's own socket.
func (m *Machine) load(ctx context.Context, folder string) error {
	_, err := m.callWithin(ctx, loadWait, http.MethodPut, "/snapshot/load", map[string]any{
		"snapshot_path":  checkpoint.State(folder),
		"mem_backend":    map[string]any{"backend_type": "File", "backend_path": checkpoint.Memory(folder)},
		"resume_vm":      false,
		"vsock_override": map[string]any{"uds_path": m.vsock()},
	})
	return err
}

// Rest is the host's end of a connection to RestPort, over which it has the
// guest's first process put the guest's programs to rest and wake them.
type Rest struct {
	conn  net.Conn
	lines *bufio.Reader
}

// Rest connects to RestPort within d.
func (m *Machine) Rest(d time.Duration) (*Rest, error) {
	conn, err := m.Dial(RestPort, d)
	if err != nil {
		return nil, err
	}
	return NewRest(conn), nil
}

// NewRest is the host's end of conn.
func NewRest(conn net.Conn) *Rest { return &Rest{conn: conn, lines: NewRestReader(conn)} }

// Close ends the connection, which changes nothing of what the guest does.
func (r *Rest) Close() error { return r.conn.Close() }

// ErrRefused is what the guest was asked and did not do, having said so, and
// ErrNoRest such a refusal of a guest that knows of no such rest and holds
// nothing for one.
var (
	ErrRefused = errors.New("vm: the guest refused")
	ErrNoRest  = fmt.Errorf("%w: it is at no such rest", ErrRefused)
)

// Ask sends q and reads its answer by deadline: one that names another, or that
// refuses (ErrRefused), is an error.
func (r *Rest) Ask(q RestAsk, deadline time.Time) (RestAnswer, error) {
	_ = r.conn.SetDeadline(deadline)
	line, err := json.Marshal(q)
	if err != nil {
		return RestAnswer{}, err
	}
	if _, err := r.conn.Write(append(line, '\n')); err != nil {
		return RestAnswer{}, fmt.Errorf("asking the guest to %s: %w", q.Ask, err)
	}
	said, err := r.lines.ReadSlice('\n')
	if err != nil {
		return RestAnswer{}, fmt.Errorf("the guest's answer to %s: %w", q.Ask, err)
	}
	var a RestAnswer
	if err := json.Unmarshal(said, &a); err != nil || a.Ask != q.Ask || a.ID != q.ID {
		return RestAnswer{}, fmt.Errorf("the guest answered %s with what is no answer to it", q.Ask)
	}
	if a.None {
		return RestAnswer{}, fmt.Errorf("%w, asked to %s", ErrNoRest, q.Ask)
	}
	if a.Refused != "" {
		return RestAnswer{}, fmt.Errorf("%w to %s: %q", ErrRefused, q.Ask, a.Refused)
	}
	return a, nil
}

// Seed gives the guest entropy no saved state of it holds, the time and its
// card's address, and answers once the guest has shown that its generator took
// the first: its proof is under that entropy and over bytes it drew after.
func (r *Rest) Seed(id string, n Network, now, deadline time.Time) error {
	entropy := make([]byte, SeedBytes)
	_, _ = rand.Read(entropy) // ends the process where it cannot
	a, err := r.Ask(RestAsk{Ask: AskSeed, ID: id, Entropy: entropy, Now: now.UnixNano(), Inner: n.Inner.String(), Gateway: n.Gateway.String()}, deadline)
	if err != nil {
		return err
	}
	if len(a.Drawn) != SeedBytes || !hmac.Equal(a.Proof, SeedProof(entropy, id, a.Drawn)) {
		return errors.New("the guest did not show that its generator is seeded anew")
	}
	return nil
}
