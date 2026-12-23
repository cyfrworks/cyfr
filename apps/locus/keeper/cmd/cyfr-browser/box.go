// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"context"
	"encoding/json"
	"errors"
)

// A page that shows a box, an alert, a question or Chrome's own asking
// whether to leave the page, runs nothing until it is answered. A person
// answers it on the screen. An action of Aqua's that meets one, standing
// before it or shown while it runs, in its window or in one opened from
// it, is answered at once by a refusal that carries the box; its next key
// Enter accepts the box and Escape dismisses it.
//
// A window, or a put, that such an action made stands: its page has come
// and waits for the box. Only the box that asks whether to leave a page
// fails a put, whose page has not come.
type box struct {
	kind, message, given string
	// gone closes when the box has been answered or its page has gone.
	gone chan struct{}
}

// boxCode is the refusal's code.
const boxCode = "dialog"

// leaving is the kind of the box that asks whether to leave the page.
const leaving = "beforeunload"

// maxWords bounds what a refusal carries of a box's words, in runes.
const maxWords = 500

// said is a box as a refusal carries it: its kind, Chrome's name for it, and
// the page's own words, which are the page's content and no part of what the
// driver says.
type said struct {
	Kind  string `json:"kind"`
	Words string `json:"words"`
}

// refusal says that the box stands and how it is answered, and carries what
// it says beside that.
func (x *box) refusal() *failure {
	words := []rune(x.message)
	if len(words) > maxWords {
		words = append(words[:maxWords], '…')
	}
	what := "The page shows a box that asks for a yes or a no."
	switch x.kind {
	case "alert":
		what = "The page shows a box with something to read."
	case "prompt":
		what = "The page shows a box that asks for a text."
	case leaving:
		what = "The page asks whether to leave it: what was entered there may be lost."
	}
	return &failure{Code: boxCode, Message: what + " The key Enter accepts it and the key Escape dismisses it.",
		Box: &said{Kind: x.kind, Words: string(words)}}
}

// boxFailure is err as a box's refusal, nil for any other.
func boxFailure(err error) *failure {
	var f *failure
	if errors.As(err, &f) && f.Code == boxCode {
		return f
	}
	return nil
}

// boxed takes what session, one of w's, says of its page's boxes.
func (w *window) boxed(session, method string, params json.RawMessage) {
	var said struct {
		Type          string `json:"type"`
		Message       string `json:"message"`
		DefaultPrompt string `json:"defaultPrompt"`
	}
	if json.Unmarshal(params, &said) != nil {
		return
	}
	w.unboxed(session)
	if method != "Page.javascriptDialogOpening" {
		return
	}
	x := &box{kind: said.Type, message: said.Message, given: said.DefaultPrompt, gone: make(chan struct{})}
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.boxes == nil {
		w.boxes = map[string]*box{}
	}
	w.boxes[session] = x
	if w.interrupt != nil {
		w.interrupt(x.refusal())
	}
}

// unboxed forgets the box of session, which has gone.
func (w *window) unboxed(session string) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if x := w.boxes[session]; x != nil {
		delete(w.boxes, session)
		close(x.gone)
	}
}

// standing answers a box that stands in w and the session that shows it.
func (w *window) standing() (string, *box) {
	w.mu.Lock()
	defer w.mu.Unlock()
	for session, x := range w.boxes {
		return session, x
	}
	return "", nil
}

// answerBox accepts or dismisses a box, a question for a text with the
// text it already holds, and waits until it has gone.
func (b *browser) answerBox(ctx context.Context, session string, x *box, accept bool) error {
	params := map[string]any{"accept": accept}
	if accept && x.kind == "prompt" {
		params["promptText"] = x.given
	}
	err := b.c.call(ctx, session, "Page.handleJavaScriptDialog", params, nil)
	var refused *cdpError
	if err != nil && !errors.As(err, &refused) {
		return err
	}
	// Chrome refuses to answer a box the person has just answered.
	select {
	case <-x.gone:
		return nil
	case <-ctx.Done():
		return context.Cause(ctx)
	}
}

// asksToLeave says whether a box that stands in w asks whether to leave its
// page; w's mu is held.
func (w *window) asksToLeave() bool {
	for _, x := range w.boxes {
		if x.kind == leaving {
			return true
		}
	}
	return false
}
