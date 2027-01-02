// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package fakehome

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// How far the fake home has come is two files in its folder: how often it was
// opened, and how often something was taken away in it (/reduce). It asks its
// witness for both before it opens, and tells it of both, as cyfrd does
// (contracts/vectors/witness_wire.json), and is refused by what cyfrd is.
const (
	generationFile = "home.db"
	authorityFile  = "authority"
	// authorityKey is where a home that is kept in object storage has the second
	// too, for whichever node has the home next.
	authorityKey = "blobs/authority"
)

func numberAt(path string) (is int64, there bool) {
	text, err := os.ReadFile(path)
	if err != nil {
		return 0, false
	}
	is, _ = strconv.ParseInt(string(text), 10, 64)
	return is, true
}

func writesNumber(path string, is int64) error {
	return os.WriteFile(path, []byte(strconv.FormatInt(is, 10)), 0o600)
}

// errRefused is of a witness that says it is another home's, and errUnknown of one that does not know for now.
var (
	errRefused = errors.New("its witness is another home's")
	errUnknown = errors.New("its witness does not know")
)

// witnessed is how far the home's witness has it that the home has come, once it
// has that it came as far as told, where that is not nil.
func (h *home) witnessed(told *store.Mark) (is store.Mark, err error) {
	asked := map[string]any{"v": "cyfr-witness/v1", "home": h.told.HomeID, "op": "read"}
	if told != nil {
		asked["op"], asked["generation"], asked["authority_rev"] = "report", told.Generation, told.AuthorityRev
	}
	text, err := json.Marshal(asked)
	if err != nil {
		return is, err
	}
	conn, err := net.Dial("unix", h.told.Witness)
	if err != nil {
		return is, err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(drainWithin))
	if _, err := conn.Write(append(binary.BigEndian.AppendUint32(nil, uint32(len(text))), text...)); err != nil {
		return is, err
	}
	said, err := io.ReadAll(conn)
	if err != nil {
		return is, err
	}
	if len(said) < 4 || int(binary.BigEndian.Uint32(said)) != len(said)-4 {
		return is, fmt.Errorf("its witness answers %q", said)
	}
	var answer struct {
		V, Is        string
		Generation   int64 `json:"generation"`
		AuthorityRev int64 `json:"authority_rev"`
	}
	read := json.NewDecoder(bytes.NewReader(said[4:]))
	read.DisallowUnknownFields()
	if err := read.Decode(&answer); err != nil {
		return is, err
	}
	is = store.Mark{Generation: answer.Generation, AuthorityRev: answer.AuthorityRev}
	switch {
	case answer.V != "cyfr-witness/v1":
	case answer.Is == "refused":
		return is, errRefused
	case answer.Is == "unknown":
		return is, errUnknown
	case answer.Is == "nothing" && told == nil, answer.Is == "kept" && (told == nil || is.Covers(*told)):
		return is, nil
	}
	return is, fmt.Errorf("its witness answers %s", said)
}

// witnessedBy is witnessed, asked again until then for as long as its witness is not there, or does not know.
func (h *home) witnessedBy(until time.Time, told *store.Mark) (is store.Mark, err error) {
	for {
		is, err = h.witnessed(told)
		if !errors.Is(err, errUnknown) && !errors.As(err, new(*net.OpError)) || time.Now().After(until) {
			return is, err
		}
		time.Sleep(askedAgainAfter)
	}
}

// unwitnessed is why the home ends that asked its witness, and was not answered.
func unwitnessed(err error) string {
	if errors.Is(err, errRefused) {
		return "witness_refused"
	}
	return "witness_silent"
}

// comes has it be known how far the home is, by its files here, or by what the
// object storage has of it where that is what it opens with. It fails where the
// home's witness knows of more, unless a restore is declared: it goes on past both
// then.
func (h *home) comes(fetched *int64) error {
	had, there := numberAt(filepath.Join(h.told.Folder, generationFile))
	h.authority, _ = numberAt(filepath.Join(h.told.Folder, authorityFile))
	if fetched != nil {
		// It may be of an earlier opening than the last, which had nothing sent yet.
		had, there, h.authority = h.known.Generation, true, *fetched
	}
	if _, err := os.Stat(filepath.Join(h.told.Folder, declaredFile)); err == nil {
		h.authority = max(h.authority, h.known.AuthorityRev) + 1
		h.last = max(had, h.known.Generation)
		return nil
	}
	h.last = had
	if h.known != (store.Mark{}) && !there || !(store.Mark{Generation: had, AuthorityRev: h.authority}).Covers(h.known) {
		return fmt.Errorf("the home's file is of opening %d with %d taken away, and its witness knows of %+v: %s", had, h.authority, h.known, h.contract.Says("rolled_back"))
	}
	return nil
}

// reduces takes something away in the home, and answers once its witness knows.
func (h *home) reduces() error {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.authority++
	if err := writesNumber(filepath.Join(h.told.Folder, authorityFile), h.authority); err != nil {
		return err
	}
	if h.claim != nil && h.fault != "unshipped" {
		if err := h.claim.sends(authorityKey, h.authority); err != nil {
			return err
		}
	}
	_, err := h.witnessed(&store.Mark{Generation: h.generation, AuthorityRev: h.authority})
	return err
}

// sends has the object storage have the number at the key.
func (c *claimed) sends(key string, is int64) error {
	text := []byte(strconv.FormatInt(is, 10))
	said, _, _, err := c.relayed(map[string]any{"op": "put", "key": key, "sha256": digestOf(text)}, text)
	if err == nil && said != string(replica.Done) {
		err = fmt.Errorf("%s is %q", key, said)
	}
	return err
}

// fetches is the number that the object storage has at the key, or 0 where none is.
func (c *claimed) fetches(key string) (is int64, err error) {
	said, _, text, err := c.relayed(map[string]any{"op": "get", "key": key}, nil)
	switch {
	case err != nil:
		return 0, err
	case said == string(replica.Missing):
		return 0, nil
	case said != string(replica.Done):
		return 0, fmt.Errorf("%s is %q", key, said)
	}
	return strconv.ParseInt(string(text), 10, 64)
}
