// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"bytes"
	"cmp"
	"fmt"
	"os"
	"slices"
	"strconv"
	"strings"
	"time"
)

// A program goes on past its answer: a server it started, a build it left
// running, a word it says once that build is done. Its driver has two states
// for that. While the program has a work, everything it does is of that work.
// Without one, from its start to its first work and from the idle that names
// the last of a work's posts to the next, it waits, and then:
//
//   - what runs on is told, each time it changes, as `background`: what the
//     program itself names, and each command it let go of (looked);
//   - what the program begins by itself, a turn, a question or a call of
//     CYFR's tools, is held whole and unread, and `woke` said once. The next
//     work takes it, and it is read as if it had just come.
//
// Whether a line begins something is judged on the line alone (Driver's
// Begins), so nothing is read twice; and nothing more of the program's is read
// while something is held, so what waits is a line and the calls that came
// beside it.

// lookEvery is how often a driver looks at what the program let go of, while
// it waits. A var, so a test can shorten it.
var lookEvery = time.Second

// QuietWait is how long a program is given to go on in a work it began by
// itself, once nothing is under way whose end it will tell: then the work is
// over. A var, so a test can shorten it.
var QuietWait = 30 * time.Second

// Left is something a program left running: its words, and its process where
// the program names one, whose end is then the thing's.
type Left struct {
	Words string
	PID   int
	of    process
}

type rest struct {
	gen  uint64
	work string
	// asked are the posts of the work that no idle has named yet.
	asked   map[string]bool
	waiting bool
	// held is what the program began by itself, and woke that it was said.
	held []func() error
	woke bool
	// left is what the program says it left running, by its driver's keys, in
	// the order they came, and said what of all that runs was told last.
	left []left
	said []string
	// own are the processes that had lost their parent before the first work,
	// nil until then: the program's own helpers.
	own  map[process]bool
	look <-chan time.Time
	// heard is when the program or the holder last said anything.
	heard time.Time
}

type left struct {
	key  string
	runs []Left
}

// Work is the work the program was given last, "" for none: a post is of it
// or is refused.
func (c *Conn) Work() string { return c.rest.work }

// Begun does `f`, which the program began, in the work it has, or once it is
// given one.
func (c *Conn) Begun(f func() error) error {
	if !c.rest.waiting {
		return f()
	}
	c.rest.held = append(c.rest.held, f)
	return nil
}

// Behind says what the program left running under `key`, nothing for what
// has ended.
func (c *Conn) Behind(key string, runs ...Left) error {
	r := &c.rest
	for n := range runs {
		_, runs[n].of, _ = statOf(runs[n].PID)
	}
	i := slices.IndexFunc(r.left, func(l left) bool { return l.key == key })
	switch {
	case i < 0 && len(runs) > 0:
		r.left = append(r.left, left{key, runs})
	case i >= 0 && len(runs) > 0:
		r.left[i].runs = runs
	case i >= 0:
		r.left = slices.Delete(r.left, i, i+1)
	}
	if !r.waiting {
		return nil
	}
	return c.looked()
}

// Left says whether something the program named as left running still is.
func (c *Conn) Left() bool { return len(c.rest.left) > 0 }

// given ends the wait: `work` is the program's.
func (c *Conn) given(work string) {
	r := &c.rest
	r.work, r.waiting, r.woke, r.look = work, false, false, nil
	if r.own == nil {
		r.own = letGo()
	}
}

// goOn does what is held, once the program has a work, and says that
// something is, while it has none.
func (c *Conn) goOn() error {
	r := &c.rest
	for !r.waiting && len(r.held) > 0 {
		f := r.held[0]
		r.held = r.held[1:]
		if err := f(); err != nil {
			return err
		}
	}
	if len(r.held) == 0 || r.woke {
		return nil
	}
	r.woke = true
	return c.Emit(NewEvent("woke"))
}

// quiet is when a work nobody waits for an answer in is over, or nil while it
// is not known to be: something of it is under way, or a post is unanswered.
func (c *Conn) quiet(d Driver) <-chan time.Time {
	r := &c.rest
	if r.waiting || r.work == "" || len(r.asked) > 0 || d.Process() == nil || !d.Quiet() {
		return nil
	}
	return time.After(time.Until(r.heard.Add(QuietWait)))
}

// looked tells what runs on, where that changed, and looks again in a while.
func (c *Conn) looked() error {
	r := &c.rest
	on := []string{}
	for i := range r.left {
		r.left[i].runs = slices.DeleteFunc(r.left[i].runs, func(l Left) bool { return l.PID != 0 && !l.of.runs() })
		for _, l := range r.left[i].runs {
			on = append(on, nameOf(l.Words, "a task"))
		}
	}
	r.left = slices.DeleteFunc(r.left, func(l left) bool { return len(l.runs) == 0 })
	if r.own != nil {
		for p := range letGo() {
			if !r.own[p] {
				on = append(on, nameOf(p.words(), "a command"))
			}
		}
		r.look = time.After(lookEvery)
	}
	slices.Sort(on)
	on = on[:min(len(on), MaxList)]
	if slices.Equal(on, r.said) {
		return nil
	}
	r.said = on
	return c.Emit(NewEvent("background").Set("on", on))
}

// SetFrom says on an idle that its turn answered a message of another session
// of the program's: the name that one gave itself, and its words.
func (e *Event) SetFrom(name, text string) *Event {
	text = strings.ToValidUTF8(text, "\uFFFD")
	if cut := cutAt(text, MaxLineBytes/8); cut != text {
		text = cut + TextCutNote
	}
	return e.Set("from", map[string]string{"name": nameOf(name, "another session"), "text": text})
}

// nameOf is words of the program's as the wire takes a name: their first
// line, within an id's bound, or `none` where it says nothing.
func nameOf(words, none string) string {
	words, _, _ = strings.Cut(strings.TrimSpace(plain(strings.ToValidUTF8(words, "\uFFFD"))), "\n")
	return cutAt(cmp.Or(words, none), MaxIDBytes)
}

// of makes `e` the event of the work the program has, where it is a native
// one, and says whether it is to be written: of what a program that waits says
// without beginning anything, a count alone is, and is of no work. The
// idle that names the last of the work's posts begins the wait, once what
// runs on is told.
func (c *Conn) of(e *Event) (bool, error) {
	r := &c.rest
	t, _ := e.get("t").(string)
	switch {
	case t == "started":
		r.waiting = true
	case t == "later" || t == "refused":
		id, _ := e.get("id").(string)
		delete(r.asked, id)
	case !slices.Contains(nativeEvents, t):
	case r.waiting && t != "usage":
		return false, nil
	case r.waiting:
		c.stamp(e, "")
	default:
		c.stamp(e, r.work)
	}
	if t != "idle" {
		return true, nil
	}
	answered, _ := e.get("answered").([]string)
	for _, id := range answered {
		delete(r.asked, id)
	}
	if len(r.asked) > 0 {
		return true, nil
	}
	r.waiting = true
	return true, c.looked()
}

// Carries says whether `e`, a native event of the program's, fits a line of
// the wire, whatever work it comes to be of.
func (c *Conn) Carries(e *Event) bool {
	whole := &Event{members: slices.Insert(slices.Clone(e.members), 1, member{"gen", c.rest.gen}, member{"work", strings.Repeat("w", MaxIDBytes)})}
	_, err := EncodeEvent(whole)
	return err == nil
}

// stamp gives a native event its generation and its work, "" for none.
func (c *Conn) stamp(e *Event, work string) {
	of := []member{{"gen", c.rest.gen}}
	if work != "" {
		of = append(of, member{"work", work})
	}
	e.members = slices.Insert(slices.Clip(e.members), 1, of...)
}

// process is one process of the space: its id, and when it started, so an id
// used again is another's.
type process struct {
	id      int
	started string
}

// words are the command line of a process.
func (p process) words() string {
	line, _ := os.ReadFile(fmt.Sprintf("/proc/%d/cmdline", p.id))
	return string(bytes.ReplaceAll(bytes.TrimRight(line, "\x00"), []byte{0}, []byte{' '}))
}

// Marked, when it is not "", keeps the look to processes started with this
// `NAME=value` in their environment: a test's, whose processes share a machine
// with others. A driver's own space holds its session's alone.
var Marked = ""

// letGo are the processes of the space that lost their parent, as a command
// left running does (`&` in a shell that ended, `nohup`, `setsid`), each
// without what it started itself: the parent they have then is one the driver
// itself runs under. A program's own helpers, its tool servers and language
// servers, stay its descendants however late they start. One that such a server
// lets go of itself after the first work reads as a command does, and is told
// as one: the process table does not say who began it.
func letGo() map[process]bool {
	entries, _ := os.ReadDir("/proc")
	parents, all := map[int]int{}, map[int]process{}
	for _, e := range entries {
		id, err := strconv.Atoi(e.Name())
		if err != nil {
			continue
		}
		if parent, p, ok := statOf(id); ok {
			parents[id], all[id] = parent, p
		}
	}
	over := map[int]bool{}
	for id := parents[os.Getpid()]; id != 0 && !over[id]; id = parents[id] {
		over[id] = true
	}
	gone := map[process]bool{}
	for id, p := range all {
		if id != os.Getpid() && !over[id] && over[parents[id]] && marked(id) {
			gone[p] = true
		}
	}
	return gone
}

func marked(id int) bool {
	if Marked == "" {
		return true
	}
	environ, _ := os.ReadFile(fmt.Sprintf("/proc/%d/environ", id))
	return slices.ContainsFunc(bytes.Split(environ, []byte{0}), func(v []byte) bool { return string(v) == Marked })
}

// runs says whether the process still does.
func (p process) runs() bool {
	_, now, ok := statOf(p.id)
	return ok && now == p
}

// statOf is the running process of that id and its parent.
func statOf(id int) (parent int, p process, ok bool) {
	stat, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", id))
	if err != nil {
		return 0, process{}, false
	}
	// The fields after the name, which is in brackets and may hold any: the
	// state is the first, the parent the second and the start the twentieth.
	fields := bytes.Fields(stat[bytes.LastIndexByte(stat, ')')+1:])
	if len(fields) < 20 || fields[0][0] == 'Z' || fields[0][0] == 'X' {
		return 0, process{}, false
	}
	parent, err = strconv.Atoi(string(fields[1]))
	return parent, process{id, string(fields[19])}, err == nil
}
