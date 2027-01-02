// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package brainwire

import "encoding/json"

// What the commands say, each read once from the members Serve hands a
// driver's Command, which ReadLine has held to the wire already. A `reply` is
// read by ReadReply, and the others say their id alone.

// Start is a `start` as read, but for its generation and its keys, which Serve
// takes. Session is "" for a new one.
type Start struct {
	Session string
	System  string
	Pending []string
	Tools   []Tool
	Config  Config
}

// ReadStart reads a `start` command's members.
func ReadStart(members map[string]json.RawMessage) Start {
	s := Start{Session: Str(members, "session"), System: Str(members, "system")}
	_ = json.Unmarshal(members["pending"], &s.Pending)
	_ = json.Unmarshal(members["tools"], &s.Tools)
	_ = json.Unmarshal(members["config"], &s.Config)
	return s
}

// Post is a `post` as read: the holder's id, the work it is of, and its
// blocks, the context before the content.
type Post struct {
	ID     string
	Work   string
	Blocks []Block
}

// ReadPost reads a `post` command's members.
func ReadPost(members map[string]json.RawMessage) Post {
	var context, content []Block
	_ = json.Unmarshal(members["context"], &context)
	_ = json.Unmarshal(members["content"], &content)
	return Post{ID: Str(members, "id"), Work: Str(members, "work"), Blocks: append(context, content...)}
}

// Answer is an `answer` as read: the holder's id, the ask it answers and what
// the call came to.
type Answer struct {
	ID      string
	Ask     string
	Content string
	IsError bool
}

// ReadAnswer reads an `answer` command's members.
func ReadAnswer(members map[string]json.RawMessage) Answer {
	a := Answer{ID: Str(members, "id"), Ask: Str(members, "ask"), Content: Str(members, "content")}
	_ = json.Unmarshal(members["is_error"], &a.IsError)
	return a
}
