// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"sort"
	"strings"

	"github.com/cyfr/codex/internal/ops"
	"github.com/cyfr/codex/internal/prompt"
)

// destroyAsk is how every command meets a call of an operation that
// declares what it destroys (ops.Destroys, generated from the catalog): no
// command keeps a list of its own. On a terminal it asks the operation's
// question (asked), its sentence beside it, and then for the value of the argument that names what goes,
// or for the value shown in its place (the name a person gave, where the
// call sends the id read for it: mcp.Client.CallToolShowing), typed;
// anything else typed, or the end of input, runs nothing. With no
// terminal (personAtTerminal) it runs the call unasked and prints what went
// (destroyed). An act only a signed-in person makes (ops.Destroy.Person)
// is asked nothing anywhere: the command line carries an API key, so the
// gate refuses it, and its refusal is the answer.
// Ctrl-C at the ask runs nothing and exits 130.
type destroyAsk struct {
	out         io.Writer
	interactive func() bool
	lines       func() <-chan []byte
}

func (a *destroyAsk) around(ctx context.Context, name string, args json.RawMessage, shown string, call func() (map[string]any, error)) (map[string]any, error) {
	var fields map[string]any
	if err := json.Unmarshal(args, &fields); err != nil {
		return call()
	}
	action, _ := fields["action"].(string)
	operation := ops.Name(name, action)
	mark, marked := ops.Destroys[operation]
	if !marked {
		return call()
	}
	sent, _ := fields[mark.Arg].(string)
	// What the line names is true of each value: the value sent under the
	// argument's label, the name the person gave beside it, never under it.
	value, called, target := sent, "the "+mark.Arg+", "+sent+",", "the "+mark.Arg+" "+sent
	acted := mark.Arg + " " + sent
	if shown != "" {
		value, called, target = shown, shown, shown
		if shown != sent {
			acted += " (" + shown + ")"
		}
	}

	if mark.Person || !a.interactive() {
		result, err := call()
		if err == nil {
			destroyed(a.out, operation, mark, acted, result)
		}
		return result, err
	}

	question := asked(mark, value)
	if mark.Sentence != "" {
		question += " " + mark.Sentence
	}
	fmt.Fprintf(a.out, "%s\n  Type %s to go on: ", question, called)
	select {
	case <-ctx.Done():
		fmt.Fprintln(a.out)
		return nil, prompt.ErrAborted
	case line, open := <-a.lines():
		typed := string(line)
		if !open || typed != value {
			return nil, fmt.Errorf("Nothing was destroyed: %q is not %s.", typed, target)
		}
	}
	return call()
}

// asked is the question a page asks of the act on name, from the title its
// operation declares (Prima.Operation.title): the name where the title
// holds {name}, else after it.
func asked(mark ops.Destroy, name string) string {
	if before, after, inside := strings.Cut(mark.Title, "{name}"); inside {
		return before + name + after + "?"
	}
	return mark.Title + " " + name + "?"
}

// destroyed is the line a call run unasked prints: the operation's own
// declared sentence of what goes, where it declares one, by what it acted on (the argument's
// label and the value sent, with the name the person gave beside it when
// they differ), then each field
// of the owner's answer the operation's words label, by its label: what
// the owner says it took. It never says "destroyed" of its own, as an act
// such as a reset keeps what it names. Any other field of the answer is
// the command's own output, never copied here.
func destroyed(out io.Writer, operation string, mark ops.Destroy, acted string, result map[string]any) {
	if mark.Sentence == "" {
		fmt.Fprintf(out, "%s %s\n", operation, acted)
	} else {
		fmt.Fprintf(out, "%s %s: %s\n", operation, acted, mark.Sentence)
	}
	fields := make([]string, 0, len(mark.Labels))
	for field := range mark.Labels {
		if _, ok := result[field]; ok {
			fields = append(fields, field)
		}
	}
	sort.Strings(fields)
	for _, field := range fields {
		fmt.Fprintf(out, "  %s: %v\n", mark.Labels[field], result[field])
	}
}
