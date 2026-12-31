// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
)

// The descriptors a home is started with. 4 is kept for a listener that is
// bound for the home; until then it is /dev/null, so that the status pipe is
// 5 whichever it is.
const (
	descriptionFD = 3
	statusFD      = 5
)

// Description is what a home is told of itself when it starts: the closed
// document cyfrd reads once from descriptor 3.
type Description struct {
	Version   int       `json:"version"`
	HomeID    string    `json:"home_id"`
	Folder    string    `json:"folder"`
	Teller    string    `json:"teller"`
	Directory string    `json:"directory"`
	Prism     string    `json:"prism,omitempty"`
	StatusFD  int       `json:"status_fd"`
	Listeners Listeners `json:"listeners"`
}

type Listeners struct {
	Home Listener `json:"home"`
}

type Listener struct {
	Socket string   `json:"socket"`
	Hosts  []string `json:"hosts"`
}

// pipe is a pipe's read end, with d in it whole and nothing after.
func (d Description) pipe() (*os.File, error) {
	text, err := json.Marshal(d)
	if err != nil {
		return nil, err
	}
	// Less than any pipe holds, so writing it waits for no reader.
	if len(text) > 4096 {
		return nil, errors.New("the description is longer than a pipe is sure to hold")
	}
	read, write, err := os.Pipe()
	if err != nil {
		return nil, err
	}
	_, err = write.Write(text)
	if err = errors.Join(err, write.Close()); err != nil {
		read.Close()
		return nil, err
	}
	return read, nil
}

// Status is one line of a home's: `ready` with its activation, or `exit`
// with the highest generation it held. Of any other kind only T is read.
type Status struct {
	T          string `json:"t"`
	Activation string `json:"activation"`
	Generation uint64 `json:"generation"`
}

// statuses hands on each line of a home's status pipe until its end, or
// until one that does not read as a status. It closes the pipe either way,
// and a home whose pipe has no reader drains and exits.
func statuses(pipe io.ReadCloser, to chan<- Status) error {
	defer close(to)
	defer pipe.Close()
	lines := bufio.NewScanner(pipe)
	lines.Buffer(nil, 4096)
	for lines.Scan() {
		var status Status
		if err := json.Unmarshal(lines.Bytes(), &status); err != nil || status.T == "" {
			return errors.New("a status line that is none")
		}
		if status.T == "ready" && status.Activation == "" {
			return errors.New("a ready that names no activation")
		}
		to <- status
	}
	if err := lines.Err(); err != nil {
		return fmt.Errorf("its status pipe: %w", err)
	}
	return nil
}
