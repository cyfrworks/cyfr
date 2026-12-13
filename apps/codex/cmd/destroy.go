// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"encoding/json"
	"fmt"
	"io"

	"github.com/cyfr/codex/internal/ops"
	"github.com/cyfr/codex/internal/prompt"
)

// destroyAsk is how every command meets a call of an operation that
// declares what it destroys (ops.Destroys, generated from the catalog): no
// command keeps a list of its own. On a terminal it prints the operation's
// sentence and asks for the value of the argument that names what goes,
// typed; anything else typed, or the end of input, runs nothing. With no
// terminal (--no-interactive or CYFR_NO_INTERACTIVE say there is none) it
// runs the call unasked and prints what the owner answered it destroyed.
// Ctrl-C at the ask runs nothing and exits 130.
type destroyAsk struct {
	out         io.Writer
	interactive func() bool
	lines       func() <-chan []byte
}

func (a *destroyAsk) around(ctx context.Context, name string, args json.RawMessage, call func() (map[string]any, error)) (map[string]any, error) {
	var fields map[string]any
	if err := json.Unmarshal(args, &fields); err != nil {
		return call()
	}
	action, _ := fields["action"].(string)
	operation := name + "." + action
	mark, marked := ops.Destroys[operation]
	if !marked {
		return call()
	}
	value, _ := fields[mark.Arg].(string)

	if !a.interactive() {
		result, err := call()
		if err == nil {
			answer, _ := json.Marshal(result)
			fmt.Fprintf(a.out, "%s destroyed %s %s: %s\n", operation, mark.Arg, value, answer)
		}
		return result, err
	}

	fmt.Fprintf(a.out, "%s\n  Type the %s, %s, to go on: ", mark.Sentence, mark.Arg, value)
	select {
	case <-ctx.Done():
		fmt.Fprintln(a.out)
		return nil, prompt.ErrAborted
	case line, open := <-a.lines():
		typed := string(line)
		if !open || typed != value {
			return nil, fmt.Errorf("Nothing was destroyed: %q is not the %s %s.", typed, mark.Arg, value)
		}
	}
	return call()
}
