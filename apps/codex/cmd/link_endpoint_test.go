// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

// linkReadLine is how the stand-in docker's log line of a read of the
// endpoint's link ends.
const linkReadLine = "exec -T cyfr bin/cyfr rpc " + linkExpr

// lockedAnswer is what a CYFR answers session.lock, and ticketedAnswer what
// it answers a session.unlock that carried its proof, with ticket.
func lockedAnswer() map[string]any { return map[string]any{"locked": true} }

func ticketedAnswer(ticket map[string]any) map[string]any { return ticket }
