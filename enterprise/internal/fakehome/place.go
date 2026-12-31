// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package fakehome

import (
	"encoding/json"
	"errors"
	"net"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homesock"
)

// mostPlace is the longest that an answer is (contracts/vectors/place_wire.json).
const mostPlace = 16 << 10

// places asks for a place on another node, by what the test has the home ask, and is
// the answer as it came.
func (h *home) places(asked string) ([]byte, error) {
	if h.told.Place == "" {
		return nil, errors.New("it is told of nobody who places it")
	}
	var ask map[string]any
	if err := json.Unmarshal([]byte(asked), &ask); err != nil {
		return nil, err
	}
	if ask["home"] == nil {
		ask["home"] = h.told.HomeID
	}
	ask["v"] = "cyfr-place/v1"
	text, err := json.Marshal(ask)
	if err != nil {
		return nil, err
	}
	conn, err := net.Dial("unix", h.told.Place)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(2 * drainWithin))
	if _, err := conn.Write(homesock.WithLength(text)); err != nil {
		return nil, err
	}
	return homesock.ReadText(conn, mostPlace)
}
