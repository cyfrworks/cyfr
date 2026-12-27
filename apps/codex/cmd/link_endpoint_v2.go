// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package cmd

// endpointService is the compose service of the server the link reaches,
// by the name internal/access starts and observes it under. deploy/v2
// names that service cyfrd: once internal/access names it so, as
// access.CyfrService, this is that name and nothing of its own.
const endpointService = "cyfr"

// linkRead is the command that prints the endpoint's link in its container
// on a line that begins with linkMarker: the server asks its running home,
// described by the file it serves by. It exits 0 with an empty link before
// the link service has sent one, and otherwise while no home answers.
var linkRead = []string{"cyfrd", "admin", "link-text", "--description", "/srv/cyfr/home/home.json"}

// livePath is where a CYFR's pages open their live connection. The home
// completes the upgrade before it asks who connects, so a connection that
// comes through shows the proxy passes it, with no session.
const livePath = "/sync"
