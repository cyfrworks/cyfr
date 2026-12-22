// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

// Codex's own words for what it asks its person, as its terminal's approval
// overlay words each request and each of its choices (codex-rs/tui,
// bottom_pane/approval_overlay.rs, and core's mcp_tool_call.rs for its MCP
// tools' approval; the same at 0.167.0 and 0.179.0). They are the
// program's, not CYFR's, so this file alone holds them.
const (
	titleCommand        = "Would you like to run the following command?"
	titleStdin          = "Would you like to send input to the existing terminal?"
	titleNetwork        = "Do you want to approve network access to %q?"
	titleEdits          = "Would you like to make the following edits?"
	titlePermissions    = "Would you like to grant these permissions?"
	labelProceed        = "Yes, proceed"
	labelOnce           = "Yes, just this once"
	labelHostForNow     = "Yes, and allow this host for this conversation"
	labelCommandForNow  = "Yes, and don't ask again for this command in this session"
	labelDeclineCommand = "No, continue without running it"
	labelCancel         = "No, and tell Codex what to do differently"
	labelPrefix         = "Yes, and don't ask again for commands that start with `%s`"
	labelHostAllow      = "Yes, and allow this host in the future"
	labelHostBlock      = "No, and block this host in the future"
	// labelFilesDecline is the app-server's own word for its fourth answer to
	// a file change, which its terminal does not offer: its schema's
	// (`FileChangeApprovalDecision::Decline`, the same at both versions).
	labelFilesDecline = "User denied the file changes. The agent will continue the turn."
	labelFiles        = "Yes, and don't ask again for these files"
	labelGrantTurn    = "Yes, grant these permissions for this turn"
	labelGrantStrict  = "Yes, grant for this turn with strict auto review"
	labelGrantSession = "Yes, grant these permissions for this session"
	labelNoGrant      = "No, continue without permissions"
	labelAllow        = "Allow"
	labelAllowSession = "Allow for this session"
	labelAllowAlways  = "Allow and don't ask me again"
	labelToolCancel   = "Cancel"
)
