// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"net/http"
	"time"

	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// pool serves the runtime role's report on the pool wire under the
// service's pool key (listener.ServePool), and answers its refusals in
// WorkerWire's words (locuspool.Refusal.Status): a header's 401 and its
// reason, the connection closed; a body declaring more than
// locuspool.MaxRequestBytes 413 malformed before any of it is read, closed;
// one that runs past the bound 413 malformed once a byte past it is read,
// and the rest dropped before the connection closes; one that cannot be
// read as any worker request's (unread); a body other than its hash's 401
// bad_mac; its version then its rev 400 unknown_version or malformed; a
// keeper that refuses or does not answer 503 unavailable.
func (l handler) pool(w http.ResponseWriter, r *http.Request, now time.Time) {
	refusal := listener.ServePool(w, r, now, listener.PoolOptions{
		Service: "runtime", Key: l.s.o.Credentials.Pool, Ask: l.s.o.Keeper.Ask,
	})
	switch {
	case refusal == nil:
		return
	case refusal.Unread != nil:
		l.unread(w, r, locuspool.Route, refusal.Unread)
		return
	case refusal.Unencodable != nil:
		l.s.o.Log.Error("the keeper's report is not one the pool wire carries: %v", refusal.Unencodable)
	}
	status, code, _ := refusal.Status()
	l.s.o.Log.Warn("%s %q refused: %s", r.Method, locuspool.Route, code)
	answer(w, status, workerwire.Error(code, nil))
	refusal.After(w, r)
}
