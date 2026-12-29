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
	"strconv"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homesock"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
)

// claimed is a home's claim as the fake one has it: of a log and a copy with
// nothing in them.
type claimed struct {
	socket, version string
	claim           replica.Claim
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
	next := c.claim
	change(&next)
	next.Write = rand.Text()
	text, err := json.Marshal(next)
	if err != nil {
		return err
	}
	of := sha256.Sum256(text)
	head := map[string]any{"op": "put", "key": "claim", "sha256": hex.EncodeToString(of[:]), "if": "absent"}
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

var errClaim = errors.New("it is not written")

// claims has the home be this node's, as cyfrd does before it opens its file,
// and is why it ends where it is not.
func (h *home) claims() (*claimed, string, error) {
	c := &claimed{socket: h.told.Replica.Socket, claim: replica.Claim{Home: h.told.HomeID, Runs: []replica.Run{}}}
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
			if c.claim.Base == nil && !c.claim.Fresh {
				return nil, "unrestorable", errors.New("there is no whole copy of it")
			}
		}
	}
	// One more than the file's last too, as cyfrd has it.
	last, _ := os.ReadFile(filepath.Join(h.told.Folder, "generation"))
	had, _ := strconv.ParseInt(string(last), 10, 64)
	err = c.writes(func(claim *replica.Claim) {
		claim.Owner, claim.Standby, claim.Open, claim.OfferedTo = h.told.Replica.Node, h.told.Replica.Standby, true, ""
		claim.Generation = max(claim.Generation, had) + 1
	})
	if err != nil {
		return nil, "claim_unknown", err
	}
	return c, "", nil
}

// copiedEach is how long after a copy the home is due for the next.
const copiedEach = 7 * 24 * time.Hour

// copies has a copy of the home be there, unless a test planted the fault
// `uncopied` in its folder. It says when the next is due.
func (c *claimed) copies() (due int64, err error) {
	const none = "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
	now := time.Now()
	return now.Add(copiedEach).UnixMilli(), c.writes(func(claim *replica.Claim) {
		claim.At, claim.Fresh = &replica.Place{Chain: none, Generation: claim.Generation}, false
		claim.Base = &replica.Base{Chain: none, Pieces: none, MadeAt: now.UnixMilli()}
	})
}
