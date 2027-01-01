// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"errors"
	"fmt"
	"os"
	"strconv"
	"sync"
	"time"
)

// holderRecord is who holds the lock, as access_busy reports it: the
// command, the host or container it runs in, its pid in its own
// namespace and when it took the lock; and, once it has started a docker
// child, the watchdog that holds the lock's descriptor for that child and
// when the child's deadline ends.
type holderRecord struct {
	Command     string     `json:"command"`
	Host        string     `json:"host"`
	PID         int        `json:"pid"`
	Started     time.Time  `json:"started"`
	WatchdogPID int        `json:"watchdog_pid,omitempty"`
	Until       *time.Time `json:"until,omitempty"`
}

func (h holderRecord) String() string {
	return fmt.Sprintf("cyfr %s on %s, since %s", h.Command, h.Host, h.Started.UTC().Format(time.RFC3339))
}

func (e *Engine) lockFolder(command string) (func(), error) {
	if e.lock != nil {
		return nil, errors.New("access: this engine already holds the lock")
	}
	if err := e.ensureState(); err != nil {
		return nil, err
	}
	f, err := os.OpenFile(e.path(lockFile), os.O_RDWR|os.O_CREATE, 0o600)
	if err != nil {
		return nil, fmt.Errorf("access: open the lock: %w", err)
	}
	host, _ := os.Hostname()
	// A lock another handle holds while no live holder record names its
	// holder is tried again, within recordWait: a holder that has taken
	// the lock and not yet written its record is named once it has, and a
	// lock a holder that exited or closed still holds is taken once the
	// kernel lets it go, which Windows does some time after the close
	// (LockFileEx: "the time it takes for the operating system to unlock
	// these locks depends upon available system resources").
	end := time.Now().Add(recordWait)
	for {
		busy, err := lockExclusive(f)
		if err != nil {
			f.Close()
			return nil, fmt.Errorf("access: take the lock: %w", err)
		}
		if !busy {
			break
		}
		if b := e.liveHolder(host); b != nil {
			f.Close()
			return nil, b
		}
		if !time.Now().Before(end) {
			f.Close()
			return nil, &ErrBusy{Holder: "a cyfr command that did not say which", PID: lockOwner(e.path(lockFile))}
		}
		time.Sleep(5 * time.Millisecond)
	}
	locked, err := f.Stat()
	if err != nil {
		f.Close()
		return nil, fmt.Errorf("access: take the lock: %w", err)
	}
	e.mu.Lock()
	e.lock = f
	e.locked.Store(&locked)
	e.holder = holderRecord{Command: command, Host: host, PID: os.Getpid(), Started: time.Now().UTC()}
	err = e.writeJSON(e.path(holderFile), e.holder)
	e.mu.Unlock()
	if err != nil {
		e.unlock()
		return nil, err
	}
	return sync.OnceFunc(e.unlock), nil
}

// LockFile takes an exclusive lock of the file at path without waiting,
// as the stack's lock is taken (lockExclusive), and makes no file where
// there is none: busy while another open file holds it. The
// lock ends with release or with the process, and no child process
// inherits it.
func LockFile(path string) (release func(), busy bool, err error) {
	f, err := os.OpenFile(path, os.O_RDWR, 0)
	if err != nil {
		return nil, false, err
	}
	if busy, err = lockExclusive(f); err != nil || busy {
		f.Close()
		return nil, busy, err
	}
	return sync.OnceFunc(func() {
		unlockExclusive(f)
		f.Close()
	}), false, nil
}

// unlock ends the lock's operation: the materialized files it made that
// no unfinished journal names are removed, the holder record goes, the
// lock is let go and its descriptor is closed. A docker child still
// holding the descriptor keeps the lock until it exits (unlockExclusive). In
// another folder that is at the path by then nothing is removed (still).
func (e *Engine) unlock() {
	e.dropFiles(nil, false)
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.lock == nil {
		return
	}
	if e.still() == nil {
		os.Remove(e.path(holderFile))
		SyncDir(e.path())
	}
	unlockExclusive(e.lock)
	e.lock.Close()
	e.lock = nil
	e.locked.Store(nil)
}

// recordWait bounds how long a refused taker keeps trying while no live
// holder record names a holder: a holder writes its record right after it
// takes the lock, so a taker refused in between reads it again before
// naming the holder, and a lock a dead holder still holds is tried again
// until the kernel lets it go. The record is a durable write (writeDurable),
// which a loaded Windows runner has been seen to take longer than 250 ms
// over for a holder's first record, so the bound is the seconds such a
// runner needs, not the milliseconds an idle one does.
const recordWait = 2 * time.Second

// liveHolder is the lock's refusal from the holder record a live holder
// wrote, and nil while the record is missing, empty or a dead holder's: a
// record on this host whose holder and watchdog have both died is an
// earlier holder's, not this one's. A holder that wrote none (a process
// taking the lock some other way) is named by its caller, once recordWait
// has passed, from the kernel's lock table where it has one.
func (e *Engine) liveHolder(host string) *ErrBusy {
	var h holderRecord
	ok, err := readJSON(e.path(holderFile), &h)
	live := err == nil && ok && h.Command != "" &&
		(h.Host != host || processAlive(h.PID) || h.WatchdogPID > 0 && processAlive(h.WatchdogPID))
	if !live {
		return nil
	}
	b := &ErrBusy{Holder: h.String(), PID: h.PID, WatchdogPID: h.WatchdogPID}
	if h.Until != nil {
		b.Until = *h.Until
	}
	return b
}

// noteWatchdog records, durably, the watchdog now holding the lock's
// descriptor for a docker child and when its deadline ends; doneWatchdog
// records that it ended. The record names the running child whose
// deadline ends last, and none between calls. A watchdog starts docker
// only after noteWatchdog has answered nil (systemDocker.run), so a
// docker child that runs is one the record names.
func (e *Engine) noteWatchdog(pid int, until time.Time) error {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.lock == nil {
		return errors.New("access: the engine's lock was let go before its docker call was recorded")
	}
	if e.watchdogs == nil {
		e.watchdogs = map[int]time.Time{}
	}
	e.watchdogs[pid] = until.UTC().Truncate(time.Second).Add(time.Second)
	return e.writeHolder()
}

func (e *Engine) doneWatchdog(pid int) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.lock == nil {
		return
	}
	delete(e.watchdogs, pid)
	e.writeHolder()
}

// writeHolder writes the holder record with its latest running child;
// e.mu is held.
func (e *Engine) writeHolder() error {
	e.holder.WatchdogPID, e.holder.Until = 0, nil
	for pid, until := range e.watchdogs {
		if e.holder.Until == nil || until.After(*e.holder.Until) {
			u := until
			e.holder.WatchdogPID, e.holder.Until = pid, &u
		}
	}
	return e.writeJSON(e.path(holderFile), e.holder)
}

// still refuses where the folder at the engine's path is no longer the one that it
// holds the lock of: a link on the way there may lead to another since, whose lock
// is somebody else's. Every file the engine writes or removes, every docker call
// under the lock and every mark is behind it, so that no wait for Docker comes
// between the question and what is done.
func (e *Engine) still() error {
	locked := e.locked.Load()
	if locked == nil {
		return nil
	}
	if now, err := os.Stat(e.path(lockFile)); err != nil || !os.SameFile(*locked, now) {
		return fmt.Errorf("access: %s is no longer the folder that this command locked, so nothing was changed there. Run it again", e.dir)
	}
	return nil
}

// requireLock refuses a method that changes the stack without the lock, or in
// another folder than the one that is locked.
func (e *Engine) requireLock() error {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.lock == nil {
		return errors.New("access: the engine's lock is not held; take it with Lock first")
	}
	return e.still()
}

// refusal is access_busy: the watchdog and its deadline while a docker
// child holds the lock, else the holder's own pid, or "unknown" for a
// holder neither its record nor the kernel names.
func (b *ErrBusy) refusal() *Refusal {
	if b.WatchdogPID > 0 && !b.Until.IsZero() {
		return Refuse("access_busy", map[string]string{"holder": b.Holder, "pid": strconv.Itoa(b.WatchdogPID), "until": b.Until.UTC().Format(time.RFC3339)})
	}
	if b.PID > 0 {
		return Refuse("access_busy", map[string]string{"holder": b.Holder, "pid": strconv.Itoa(b.PID)})
	}
	return Refuse("access_busy", map[string]string{"holder": b.Holder})
}

// joinBusy is access_busy for a join still waiting for its approval.
func joinBusy(joinID string, until time.Time) *Refusal {
	return Refuse("access_busy", map[string]string{"join_id": joinID, "until": until.UTC().Format(time.RFC3339)})
}
