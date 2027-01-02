// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package brainwire

// What a driver and CYFR's own MCP server for its program (cmd/cyfr-stub) go
// by.
const (
	// StubPath is that server in the image.
	StubPath = "/opt/cyfr/bin/cyfr-stub"
	// MaxToolLineBytes bounds one line the server reads, of its program's and
	// of the driver's (package toolsock), and one the driver reads of it: a
	// call's arguments or its answer, at most a line of the wire, and room
	// beyond.
	MaxToolLineBytes = 16 << 20
)
