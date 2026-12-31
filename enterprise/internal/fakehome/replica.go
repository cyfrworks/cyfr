// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package fakehome

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homesock"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// claimed is a home's claim as the fake one has it: of a log and a copy with
// nothing in them.
type claimed struct {
	socket string

	mu      sync.Mutex
	version string
	claim   replica.Claim
}

// relayed asks the relay one thing.
func (c *claimed) relayed(head map[string]any, body []byte) (is string, version string, text []byte, err error) {
	asked, err := json.Marshal(head)
	if err != nil {
		return "", "", nil, err
	}
	conn, err := net.Dial("unix", c.socket)
	if err != nil {
		return "", "", nil, err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(drainWithin))
	if err := homesock.Write(conn, asked, bytes.NewReader(body), int64(len(body))); err != nil {
		return "", "", nil, err
	}
	said, _, err := homesock.Read(conn, 4096)
	if err != nil {
		return "", "", nil, err
	}
	var answer struct{ Is, Version string }
	if text, err = io.ReadAll(conn); err == nil {
		err = json.Unmarshal(said, &answer)
	}
	return answer.Is, answer.Version, text, err
}

// writes has the claim be as change has it, in the place of what was read.
func (c *claimed) writes(change func(*replica.Claim)) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	next := c.claim
	change(&next)
	next.Write = rand.Text()
	text, err := json.Marshal(next)
	if err != nil {
		return err
	}
	head := map[string]any{"op": "put", "key": "claim", "sha256": digestOf(text), "if": "absent"}
	if c.version != "" {
		head["if"] = map[string]string{"is": c.version}
	}
	is, version, _, err := c.relayed(head, text)
	if err != nil || is != string(replica.Done) {
		return fmt.Errorf("the claim is %q: %w", is, errors.Join(err, errClaim))
	}
	c.claim, c.version = next, version
	return nil
}

func digestOf(text []byte) string {
	of := sha256.Sum256(text)
	return hex.EncodeToString(of[:])
}

var errClaim = errors.New("it is not written")

// claims has the home be this node's, as cyfrd does before it opens its file,
// and is why it ends where it is not. Nothing is written of a home that is behind
// what its witness knows.
func (h *home) claims() (*claimed, string, error) {
	c := &claimed{socket: h.told.Replica.Socket, claim: replica.Claim{Home: h.told.HomeID, Runs: []replica.Run{}}}
	var fetched *int64
	is, version, text, err := c.relayed(map[string]any{"op": "get", "key": "claim"}, nil)
	switch {
	case err != nil || is != string(replica.Done) && is != string(replica.Missing):
		return nil, "claim_unknown", fmt.Errorf("its claim is %q: %w", is, errors.Join(err, errClaim))
	case is == string(replica.Done):
		if c.claim, err = replica.ReadClaim(text); err != nil {
			return nil, "unrestorable", err
		}
		own, right := h.told.Replica.Node, c.claim.Owner
		switch {
		case c.claim.OfferedTo != "":
			right = c.claim.OfferedTo
		case c.claim.Standby == own && h.told.Replica.Takeover == version:
			right = own
		}
		if c.version = version; right != own || c.claim.Retired {
			return nil, "claim_lost", errors.New("the home is another node's")
		}
		if c.claim.Owner != own {
			// What was restored here is not written over by what another node has.
			if _, err := os.Stat(filepath.Join(h.told.Folder, declaredFile)); err == nil {
				return nil, "denied", errors.New("a restore of this home is declared")
			}
			if c.claim.Base == nil {
				return nil, "unrestorable", errors.New("there is no whole copy of it")
			}
		}
		_, undeclared := os.Stat(filepath.Join(h.told.Folder, declaredFile))
		had, here := numberAt(filepath.Join(h.told.Folder, generationFile))
		switch at := c.claim.At; {
		case c.claim.Owner != own || !here:
			has, err := c.fetches(authorityKey)
			if err != nil {
				return nil, "claim_unknown", err
			}
			fetched = &has
		case undeclared != nil && at != nil && had < at.Generation && h.covers(had):
			// Its own is not fetched where a file is here, whatever that has. What its witness knows is
			// asked first, as cyfrd does (Arca's claims_once): of a file that has less than that it says so.
			return nil, "behind", errors.New(h.contract.Says("behind") + ": it was put back without saying so")
		}
	}
	if err := h.comes(fetched); err != nil {
		return nil, "rolled_back", err
	}
	if fetched != nil && c.claim.At != nil {
		// What was fetched is in its place before the claim is written.
		if err := errors.Join(writesNumber(filepath.Join(h.told.Folder, generationFile), c.claim.At.Generation), writesNumber(filepath.Join(h.told.Folder, authorityFile), *fetched)); err != nil {
			return nil, "corrupt", err
		}
	}
	// One more than the file's last too, as cyfrd has it.
	err = c.writes(func(claim *replica.Claim) {
		claim.Owner, claim.Standby, claim.Open, claim.OfferedTo = h.told.Replica.Node, h.told.Replica.Standby, true, ""
		claim.Generation = max(claim.Generation, h.last) + 1
	})
	if err != nil {
		return nil, "claim_unknown", err
	}
	return c, "", nil
}

// renewsFile says how often a home writes its claim anew while it is open, where a test has less
// time than renewsEach: it is in the hosting root, which has the home's folder three below it.
const (
	renewsFile = "renews"
	renewsEach = 5 * time.Second
)

// Renews has the homes of the hosting root write their claims so often.
func Renews(root string, each time.Duration) error {
	return os.WriteFile(filepath.Join(root, renewsFile), []byte(each.String()), 0o644)
}

// renews writes the claim anew now and then for as long as the home is open, as cyfrd does: by
// that whoever watches it knows that somebody is at work. It says so once the claim is another's.
func (c *claimed) renews(folder string, stop <-chan struct{}) <-chan error {
	each, lost := renewsEach, make(chan error, 1)
	if text, err := os.ReadFile(filepath.Join(folder, "..", "..", "..", renewsFile)); err == nil {
		each, _ = time.ParseDuration(string(text))
	}
	go func() {
		ticks := time.NewTicker(each)
		defer ticks.Stop()
		for {
			select {
			case <-stop:
				return
			case <-ticks.C:
				if err := c.writes(func(*replica.Claim) {}); err != nil && strings.Contains(err.Error(), string(replica.Unmet)) {
					lost <- err
					return
				}
			}
		}
	}()
	return lost
}

// copiedEach is how long after a copy the home is due for the next.
const copiedEach = 7 * 24 * time.Hour

// copies has a copy of the home be there, unless a test planted the fault
// `uncopied` in its folder. It says when the next is due.
func (h *home) copies() (due int64, err error) {
	const none = "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
	now := time.Now()
	// Whoever is in the home may take something away at this moment, and what is sent of that is the last.
	h.mu.Lock()
	err = h.claim.sends(authorityKey, h.authority)
	h.mu.Unlock()
	if err != nil {
		return 0, err
	}
	return now.Add(copiedEach).UnixMilli(), h.claim.writes(func(claim *replica.Claim) {
		claim.At, claim.Fresh = &replica.Place{Chain: none, Generation: claim.Generation}, false
		claim.Base = &replica.Base{Chain: none, Pieces: none, MadeAt: now.UnixMilli()}
	})
}

// covers is whether the file here, which has come so far, has all that the witness knows of.
func (h *home) covers(had int64) bool {
	authority, _ := numberAt(filepath.Join(h.told.Folder, authorityFile))
	return (store.Mark{Generation: had, AuthorityRev: authority}).Covers(h.known)
}
