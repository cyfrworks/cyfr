// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

// endpointService is the compose service of the server the link reaches.
const endpointService = "cyfr"

// linkExpr prints the link the endpoint holds for its one open CYFR
// (Sanctum.Link.link/1) on a line that begins with linkMarker.
const linkExpr = `IO.puts("CYFR_LINK_TEXT=" <> (case Cyfr.Instances.open_instances() do [instance] -> Sanctum.Link.link(instance); _ -> nil end || ""))`

// linkRead is the command that prints the endpoint's link in its container:
// linkExpr, evaluated on the server's own node.
var linkRead = []string{"bin/cyfr", "rpc", linkExpr}

// livePath is where a CYFR's pages open their live connection.
const livePath = "/live/websocket?vsn=2.0.0"
