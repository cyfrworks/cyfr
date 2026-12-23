// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cgroup

import (
	"fmt"
	"path/filepath"
	"time"

	"golang.org/x/sys/unix"
)

// Alarm tells of one group's own memory events (memory.events.local), its
// passing of memory.high among them. The kernel tells of a group's at most
// once in ten milliseconds, however many there are.
type Alarm struct{ fd int }

// OpenAlarm is the alarm of the group at dir, until its Close.
func OpenAlarm(dir string) (*Alarm, error) {
	fd, err := unix.Open(filepath.Join(dir, "memory.events.local"), unix.O_RDONLY|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, fmt.Errorf("the group's memory events: %w", err)
	}
	a := &Alarm{fd: fd}
	if err := a.seen(); err != nil {
		a.Close()
		return nil, err
	}
	return a, nil
}

// Alarm is the group's.
func (g *Group) Alarm() (*Alarm, error) { return OpenAlarm(g.path) }

// seen reads the events, which the next one is told from.
func (a *Alarm) seen() error {
	if _, err := unix.Pread(a.fd, make([]byte, 512), 0); err != nil {
		return fmt.Errorf("the group's memory events: %w", err)
	}
	return nil
}

// Wait returns once the group has had an event since the last Wait returned,
// or the alarm was opened, and after within, where that is not under 0,
// though it had none.
func (a *Alarm) Wait(within time.Duration) error {
	ms := -1
	if within >= 0 {
		ms = int(within.Milliseconds())
	}
	for {
		_, err := unix.Poll([]unix.PollFd{{Fd: int32(a.fd), Events: unix.POLLPRI}}, ms)
		switch err {
		case nil:
			return a.seen()
		case unix.EINTR:
		default:
			return fmt.Errorf("the group's memory events: %w", err)
		}
	}
}

// Close lets the group's events go.
func (a *Alarm) Close() { _ = unix.Close(a.fd) }
