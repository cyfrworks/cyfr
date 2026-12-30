// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package guard

import (
	"strings"
	"sync"

	"github.com/cyfr/locus/keeper/internal/protocol"
)

// refusedNames is what one route's space asked for by name and was refused
// (control.go, `unnamed`): each told once, MaxUnnamed of them at most.
type refusedNames struct {
	tell func(name string)
	mu   sync.Mutex
	told []string
}

// add tells name where it is a hostname not told yet, and not a resolver's
// next try at one that was: the same below a search domain of its own.
func (r *refusedNames) add(name string) {
	if !protocol.ValidHost(name) || strings.HasSuffix(name, ".arpa") {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(r.told) == MaxUnnamed {
		return
	}
	for _, told := range r.told {
		if name == told || strings.HasPrefix(name, told+".") {
			return
		}
	}
	r.told = append(r.told, name)
	r.tell(name)
}
