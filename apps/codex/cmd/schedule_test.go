// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/ops"
	"github.com/spf13/cobra"
)

// The arguments a schedule command sends for its missed-run flags, as the
// tool receives them.
func missedRunsSent(t *testing.T, argv ...string) map[string]any {
	t.Helper()
	cmd := &cobra.Command{Use: "probe"}
	addMissedRunsFlags(cmd)
	if err := cmd.ParseFlags(argv); err != nil {
		t.Fatalf("parse %v: %v", argv, err)
	}

	args := ops.ScheduleUpdateArgs{ScheduleId: "sched_x"}
	args.MissedRuns, args.CatchUpLimit = missedRunsFlags(cmd)

	raw, err := json.Marshal(args)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	var sent map[string]any
	if err := json.Unmarshal(raw, &sent); err != nil {
		t.Fatalf("unmarshal: %v", err)
	}
	return sent
}

func TestScheduleMissedRunsFlags_SentAsSet(t *testing.T) {
	sent := missedRunsSent(t, "--missed-runs", "catch_up", "--catch-up-limit", "3")
	if sent["missed_runs"] != "catch_up" || sent["catch_up_limit"] != float64(3) {
		t.Errorf("want missed_runs=catch_up catch_up_limit=3, got %v", sent)
	}

	// A limit of 0 is sent as given: the tool refuses it, not the CLI.
	sent = missedRunsSent(t, "--missed-runs", "catch_up", "--catch-up-limit", "0")
	if sent["catch_up_limit"] != float64(0) {
		t.Errorf("want catch_up_limit=0 sent, got %v", sent)
	}

	sent = missedRunsSent(t, "--missed-runs", "skip")
	if _, ok := sent["catch_up_limit"]; ok || sent["missed_runs"] != "skip" {
		t.Errorf("want missed_runs=skip and no limit, got %v", sent)
	}
}

func TestScheduleMissedRunsFlags_UnsetSendsNothing(t *testing.T) {
	sent := missedRunsSent(t)
	for _, key := range []string{"missed_runs", "catch_up_limit"} {
		if _, ok := sent[key]; ok {
			t.Errorf("an update naming no policy sent %s: %v", key, sent)
		}
	}
}

// What a schedule runs is a person's to set, on the Schedules page: update
// offers no flag for it, nor the profile a schedule no longer has, and keeps
// the ones a key may use.
func TestScheduleUpdate_NoRepointFlags(t *testing.T) {
	for _, name := range []string{"ref", "profile"} {
		if scheduleUpdateCmd.Flags().Lookup(name) != nil {
			t.Errorf("cyfr schedule update still declares --%s", name)
		}
	}
	for _, name := range []string{"name", "cron", "input", "missed-runs", "catch-up-limit"} {
		if scheduleUpdateCmd.Flags().Lookup(name) == nil {
			t.Errorf("cyfr schedule update lost --%s", name)
		}
	}

	help := scheduleUpdateCmd.UsageString() + scheduleUpdateCmd.Long + scheduleUpdateCmd.Example
	for _, flag := range []string{"--ref", "--profile"} {
		if strings.Contains(help, flag) {
			t.Errorf("cyfr schedule update's help names %s:\n%s", flag, help)
		}
	}

	cmd := &cobra.Command{Use: "probe"}
	cmd.Flags().AddFlagSet(scheduleUpdateCmd.Flags())
	for _, flag := range []string{"--ref=r:local.x", "--profile=prof_x"} {
		if err := cmd.ParseFlags([]string{flag}); err == nil {
			t.Errorf("%s was accepted", flag)
		}
	}
}

// cyfr schedule get --json prints the schedule as JSON, as every command
// does under the global flag.
func TestScheduleGet_JSONPrintsJSON(t *testing.T) {
	srv := newCLIServer(t, "", `{"id":"sched_x","name":"nightly","cron_expression":"* * * * *"}`)
	out, err := runCLI(t, srv, "schedule", "get", "nightly", "--json")
	if err != nil {
		t.Fatalf("schedule get --json: %v\n%s", err, out)
	}
	var got map[string]any
	if err := json.Unmarshal([]byte(out), &got); err != nil || got["name"] != "nightly" {
		t.Fatalf("schedule get --json printed %q, not the schedule as JSON (%v)", out, err)
	}
}

// cyfr schedule delete asks as every destroying call does, from the
// catalog's mark, and is bound to what it read: it reads the schedule by
// the name given, as an update does, asks at a terminal for that name
// typed, and sends the schedule_id it read, so a schedule made under the
// name while the question stands is left. Each road says what went:
// with no terminal the act once, by the name given, then the
// owner's answer; at a terminal the owner's answer after the ask.
func TestScheduleDelete_AsksForTheNameTypedAndSendsTheIdItRead(t *testing.T) {
	mark, marked := ops.Destroys["schedule.delete"]
	if !marked || mark.Arg != "schedule_id" || mark.Person {
		t.Fatalf("schedule.delete is not marked as a key's act destroying its schedule_id: %+v", mark)
	}
	read := contractAnswer(t, "schedule.get", "schedule", "least",
		map[string]any{"schedule_id": "sched_1", "name": "nightly", "definition": "DEF"})
	answer := `{"deleted":true,"schedule_id":"sched_1","name":"nightly"}`

	term := onDestroyTerminal(t, true)
	srv := newCLIServer(t, "", read, answer)
	term.lines <- []byte("nightyl")
	out, err := runCLI(t, srv, "schedule", "delete", "nightly")
	if err == nil || !strings.Contains(err.Error(), "Nothing was destroyed") || srv.count() != 1 {
		t.Fatalf("a wrong name: err = %v, %d calls, want the read alone", err, srv.count())
	}
	if mark.Sentence != "" || !strings.HasPrefix(out, "Delete the schedule nightly?\n  Type nightly to go on: ") {
		t.Errorf("the ask is not the page's question: %q", out)
	}
	// The ask names the value asked for as what it is: the name given,
	// never under the id's label (the walk's S70).
	if !strings.Contains(out, "Type nightly to go on: ") || strings.Contains(out, "schedule_id, nightly") {
		t.Errorf("the ask calls the name given an id: %q", out)
	}
	if !strings.Contains(err.Error(), `"nightyl" is not nightly.`) {
		t.Errorf("the refusal calls the name given an id: %v", err)
	}

	// The name typed is the one given; the delete carries the id read. A
	// schedule made since under the name has another id, which the call
	// does not name.
	srv = newCLIServer(t, "", read, answer)
	term.lines <- []byte("nightly")
	out, err = runCLI(t, srv, "schedule", "delete", "nightly")
	if err != nil || srv.count() != 2 {
		t.Fatalf("the right name: err = %v, %d calls, want the read and the delete", err, srv.count())
	}
	if name, sent := srv.call(0); name != "schedule" || sent["action"] != "get" || sent["schedule_id"] != "nightly" {
		t.Errorf("the read was %s %v", name, sent)
	}
	if name, sent := srv.call(1); name != "schedule" ||
		!reflect.DeepEqual(sent, map[string]any{"action": "delete", "schedule_id": "sched_1"}) {
		t.Errorf("the delete was %s %v, not the id read", name, sent)
	}
	if !strings.Contains(out, "sched_1") {
		t.Errorf("at a terminal the delete said nothing of what went: %q", out)
	}

	onDestroyTerminal(t, false)
	srv = newCLIServer(t, "", read, answer)
	out, err = runCLI(t, srv, "schedule", "delete", "nightly")
	if err != nil || srv.count() != 2 {
		t.Fatalf("with no terminal: err = %v, %d calls", err, srv.count())
	}
	if _, sent := srv.call(1); sent["schedule_id"] != "sched_1" {
		t.Errorf("with no terminal the delete sent %v, not the id read", sent)
	}
	for _, line := range []string{
		// The id it sent under the id's label, the name given beside it.
		"schedule.delete schedule_id sched_1 (nightly)\n",
		mark.Labels["name"] + ": nightly",
		mark.Labels["schedule_id"] + ": sched_1",
	} {
		if !strings.Contains(out, line) {
			t.Errorf("with no terminal it printed %q, without %q", out, line)
		}
	}
	if strings.Count(out, "schedule.delete") != 1 || strings.Contains(out, "Deleted the schedule") {
		t.Errorf("with no terminal it said what went more than once: %q", out)
	}
}

// cyfr schedule update reads the schedule first and sends the definition
// it read against the schedule's id it read, never the name again, so a
// change made since, or a schedule made since under the name, is refused,
// never overwritten.
func TestScheduleUpdate_SendsTheDefinitionItRead(t *testing.T) {
	srv := newCLIServer(t, "", contractAnswer(t, "schedule.get", "schedule", "least",
		map[string]any{"schedule_id": "sched_1", "name": "nightly", "definition": "DEF-READ"}))
	if _, err := runCLI(t, srv, "schedule", "update", "nightly", "--cron", "0 * * * *"); err != nil {
		t.Fatalf("schedule update: %v", err)
	}
	if srv.count() != 2 {
		t.Fatalf("%d calls, want a get then an update", srv.count())
	}
	if _, read := srv.call(0); read["action"] != "get" {
		t.Errorf("first call %v, want the get", read)
	}
	if _, sent := srv.call(1); sent["action"] != "update" || sent["definition"] != "DEF-READ" ||
		sent["schedule_id"] != "sched_1" {
		t.Errorf("update sent %v, want the definition and the id read", sent)
	}
}

// cyfr schedule list says when more schedules remain past the page.
func TestScheduleList_SaysWhenMoreRemain(t *testing.T) {
	srv := newCLIServer(t, "", contractAnswer(t, "schedule.list", "page", "least",
		map[string]any{"more": true, "next_offset": 25}))
	out, err := runCLI(t, srv, "schedule", "list")
	if err != nil {
		t.Fatalf("schedule list: %v", err)
	}
	if !strings.Contains(out, "--offset 25") {
		t.Errorf("list printed %q, saying nothing of the rest", out)
	}
}

// cyfr schedule list says when there are none, where raw fields stood, and
// when a page starts past the last one.
func TestScheduleList_SaysWhenThereAreNone(t *testing.T) {
	empty := contractAnswer(t, "schedule.list", "page", "least", map[string]any{"schedules": []any{}, "more": false, "next_offset": nil})
	for _, c := range []struct {
		argv []string
		want string
	}{
		{[]string{"schedule", "list"}, "No schedules. Make one on CYFR's Schedules page.\n"},
		{[]string{"schedule", "list", "--offset", "25"}, "No more schedules.\n"},
	} {
		forgetFlags(t, "schedule", "list")
		out, err := runCLI(t, newCLIServer(t, "", empty), c.argv...)
		if err != nil || out != c.want {
			t.Errorf("%v with none printed %q (%v), want %q", c.argv, out, err, c.want)
		}
	}
}

// A read cyfr schedule update or delete needs before it acts, which the
// command line cannot read as schedule.get's answer, stops the command
// before any write: nothing is updated or deleted under an id or a
// definition it did not read.
func TestScheduleUpdateAndDelete_StopOnAReadTheyCannotRead(t *testing.T) {
	onDestroyTerminal(t, false)
	for _, argv := range [][]string{
		{"schedule", "update", "nightly", "--cron", "0 * * * *"},
		{"schedule", "delete", "nightly"},
	} {
		// The get's answer without schedule_id, and one without definition.
		for _, read := range []string{
			`{"name":"nightly","definition":"DEF"}`,
			`{"schedule_id":"sched_1","name":"nightly"}`,
		} {
			srv := newCLIServer(t, "", read, `{"deleted":true,"schedule_id":"sched_1","name":"nightly"}`)
			out, err := runCLI(t, srv, argv...)
			if err == nil || srv.count() != 1 {
				t.Fatalf("%v after %s: err = %v, %d calls, want the read alone and an error\n%s", argv, read, err, srv.count(), out)
			}
			if !strings.Contains(err.Error(), "CYFR's answer to schedule.get is not the shape this command line reads; nothing was changed.") {
				t.Errorf("%v after %s: %v", argv, read, err)
			}
		}
	}
}

// A page cyfr schedule list cannot read is the command's error, never a
// line that offers an offset it did not read.
func TestScheduleList_APageItCannotReadIsAnError(t *testing.T) {
	srv := newCLIServer(t, "", `{"schedules":[],"more":true}`)
	out, err := runCLI(t, srv, "schedule", "list")
	if err == nil || strings.Contains(out, "--offset") {
		t.Fatalf("list read a page without next_offset: err = %v\n%s", err, out)
	}
}

// A read cyfr schedule update or delete cannot use stops the command before
// any write, under either output: an empty schedule_id names no schedule, an
// empty definition is none to send, and a quoted run_count is no integer.
func TestScheduleUpdateAndDelete_StopOnAReadThatIsNotTheirs(t *testing.T) {
	onDestroyTerminal(t, false)
	for name, set := range map[string]map[string]any{
		"an empty id":         {"schedule_id": "", "definition": "DEF"},
		"an empty definition": {"schedule_id": "sched_1", "definition": ""},
		"a quoted run_count":  {"schedule_id": "sched_1", "definition": "DEF", "run_count": "25"},
	} {
		read := contractAnswer(t, "schedule.get", "schedule", "least", set)
		for _, argv := range [][]string{
			{"schedule", "update", "nightly", "--cron", "0 * * * *"},
			{"schedule", "update", "nightly", "--cron", "0 * * * *", "--json"},
			{"schedule", "delete", "nightly"},
			{"schedule", "delete", "nightly", "--json"},
		} {
			srv := newCLIServer(t, "", read, `{"deleted":true,"schedule_id":"sched_1","name":"nightly"}`)
			if _, err := runCLI(t, srv, argv...); err == nil || srv.count() != 1 {
				t.Errorf("%v after %s: err = %v, %d calls", argv, name, err, srv.count())
			}
		}
	}
}

// A field the declaration does not name is ignored whatever its spelling:
// Schedule_id beside schedule_id does not stop the command.
func TestScheduleDelete_IgnoresAnUnknownFieldSpelledLikeADeclaredOne(t *testing.T) {
	onDestroyTerminal(t, false)
	read := contractAnswer(t, "schedule.get", "schedule", "least",
		map[string]any{"schedule_id": "sched_1", "definition": "DEF", "Schedule_id": []string{"x"}})
	srv := newCLIServer(t, "", read, `{"deleted":true,"schedule_id":"sched_1","name":"nightly"}`)
	if _, err := runCLI(t, srv, "schedule", "delete", "nightly"); err != nil || srv.count() != 2 {
		t.Fatalf("err = %v, %d calls", err, srv.count())
	}
	if _, sent := srv.call(1); sent["schedule_id"] != "sched_1" {
		t.Errorf("deleted %v", sent)
	}
}
