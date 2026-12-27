// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package cmd

import "github.com/cyfr/codex/internal/access"

// endpointService is the compose service of the server the link reaches:
// CYFR itself, as internal/access starts and observes it.
const endpointService = access.CyfrService

// linkRead is the command that prints the endpoint's link in its container
// on a line that begins with linkMarker: the server asks its running home,
// described by the file it serves by. It exits 0 with an empty link before
// the link service has sent one, and otherwise while no home answers.
var linkRead = append([]string{access.Cyfrd}, access.Ask("link-text")...)

// livePath is where a CYFR's pages open their live connection. The home
// completes the upgrade before it asks who connects, so a connection that
// comes through shows the proxy passes it, with no session.
const livePath = "/sync"
