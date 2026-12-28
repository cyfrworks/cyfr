// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

func (s *screen) mapNotice() string { return filepath.Join(s.dir, "mapped") }

// placeWindows picks up native windows that Chrome does not announce as new
// targets. It has no work until the window manager reports a map or a parent
// takes its desk. The turn keeps placement in order with a viewer change.
func (b *browser) placeWindows(ctx context.Context, s *screen) {
	tick := time.NewTicker(100 * time.Millisecond)
	defer tick.Stop()
	var until time.Time
	for {
		select {
		case <-ctx.Done():
			return
		case now := <-tick.C:
			if os.Remove(s.mapNotice()) == nil {
				until = now.Add(findWait)
			}
			if now.Before(until) {
				within, cancel := context.WithTimeout(ctx, opWait)
				if !s.placeMapped(within, b.pagesOnScreen()) {
					until = time.Time{}
				}
				cancel()
			}
		}
	}
}

// pagesOnScreen snapshots the targets already set up for this thread.
func (b *browser) pagesOnScreen() []page {
	b.mu.Lock()
	defer b.mu.Unlock()
	var pages []page
	if w := b.windows[b.shown]; w != nil && made(w) {
		pages = append(pages, page{b: b, target: w.target, thread: b.shown})
	}
	for target, o := range b.others {
		if o.name == b.shown && !o.placing {
			pages = append(pages, page{b: b, target: target, thread: o.name})
		}
	}
	return pages
}

// placeMapped puts a torn-off tab on its thread's desk, and a managed dialog
// on its native parent's desk. It reports whether a window still awaits placement.
func (s *screen) placeMapped(ctx context.Context, pages []page) bool {
	pending := false
	err := <-s.turn(func() error {
		list := filepath.Join(s.dir, "desks")
		_ = os.Remove(list)
		if err := s.tell(ctx,
			"All (!Transient, !Iconic) PipeRead 'echo Window $[w.id] $[w.desk] >> $[CYFR_SCREEN]/desks'",
			"All (Transient, !Iconic) PipeRead 'echo Dialog $[w.id] $[w.desk] >> $[CYFR_SCREEN]/desks'",
			"All (Transient, NoClass, Iconic, CirculateHitIcon) PipeRead 'echo Hidden $[w.id] $[w.desk] >> $[CYFR_SCREEN]/desks'",
		); err != nil {
			return err
		}
		raw, err := os.ReadFile(list)
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		if err != nil {
			return err
		}
		desks, dialogs := map[uint64]int{}, map[uint64]nativeDialog{}
		for line := range strings.Lines(string(raw)) {
			var kind string
			var id uint64
			var desk int
			if _, err := fmt.Sscan(line, &kind, &id, &desk); err != nil {
				return err
			}
			desks[id] = desk
			pending = pending || desk == 0
			if kind != "Window" {
				dialogs[id] = nativeDialog{parent: s.parentOf(ctx, id), hidden: kind == "Hidden"}
			}
		}
		var commands []string
		if pending {
			for _, p := range pages {
				w, _, err := p.stands(ctx)
				if err != nil {
					continue
				}
				id, _ := strconv.ParseUint(s.numbers[w], 0, 32)
				if id != 0 && desks[id] != 0 {
					continue
				}
				number, err := s.numberOf(ctx, p)
				if err != nil {
					continue
				}
				id, _ = strconv.ParseUint(number, 0, 32)
				if desk, known := desks[id]; known && desk == 0 {
					desk = s.desk(p.thread)
					desks[id] = desk
					commands = append(commands, fmt.Sprintf("WindowId %#x MoveToDesk 0 %d", id, desk),
						fmt.Sprintf("WindowId %#x Raise", id), fmt.Sprintf("WindowId %#x FlipFocus NoWarp", id))
				}
			}
		}
		commands = append(commands, followParents(desks, dialogs)...)
		if len(commands) == 0 {
			return nil
		}
		return s.tell(ctx, commands...)
	})
	return pending || err != nil
}

// parentOf reads the native relationship, whose only argument is an X window ID.
func (s *screen) parentOf(ctx context.Context, child uint64) uint64 {
	cmd := exec.CommandContext(ctx, "/usr/bin/xprop", "-id", fmt.Sprintf("%#x", child), "WM_TRANSIENT_FOR")
	cmd.Env = append(s.environment(), "DISPLAY="+s.name, "LC_ALL=C")
	out, err := cmd.Output()
	fields := strings.Fields(string(out))
	if err != nil || len(fields) == 0 {
		return 0
	}
	id, _ := strconv.ParseUint(fields[len(fields)-1], 0, 32)
	return id
}

type nativeDialog struct {
	parent uint64
	hidden bool
}

// followParents carries a dialog after its parent, including a chain of dialogs.
// Only a parent on a thread's desk can reveal a hidden dialog.
func followParents(desks map[uint64]int, dialogs map[uint64]nativeDialog) []string {
	var commands []string
	var follow func(uint64) (int, bool)
	follow = func(id uint64) (int, bool) {
		dialog, managed := dialogs[id]
		if !managed {
			desk, found := desks[id]
			return desk, found
		}
		desk := desks[id]
		delete(desks, id)
		delete(dialogs, id)
		parentDesk, found := follow(dialog.parent)
		if !found {
			return 0, false
		}
		show := dialog.hidden && parentDesk != 0
		if show {
			commands = append(commands, fmt.Sprintf("WindowId %#x Stick off", id))
		}
		if parentDesk != desk || show {
			commands = append(commands, fmt.Sprintf("WindowId %#x MoveToDesk 0 %d", id, parentDesk))
		}
		if show {
			commands = append(commands, fmt.Sprintf("WindowId %#x Iconify off", id))
		}
		if parentDesk != desk || show {
			commands = append(commands, fmt.Sprintf("WindowId %#x ThisWindow (Focused) WindowId %#x FlipFocus NoWarp", dialog.parent, id))
		}
		desks[id] = parentDesk
		return parentDesk, true
	}
	for id := range dialogs {
		follow(id)
	}
	return commands
}
