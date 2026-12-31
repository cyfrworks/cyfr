// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package control

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"regexp"
)

// Kind is what a status line says.
type Kind string

const (
	// Ready is a home that is open, and at work until it says it rests.
	Ready Kind = "ready"
	// Busy is a home that is at work again.
	Busy Kind = "busy"
	// Idle is a home that rests, and may be closed.
	Idle Kind = "idle"
	// Exited is a home that closed cleanly, and is about to end.
	Exited Kind = "exit"
)

// Line is one status line. Its members are in the order they are written.
type Line struct {
	Kind Kind `json:"t"`
	// Activation is the opening's id, of a home that is ready.
	Activation string `json:"activation,omitempty"`
	// NextWake is when something of the home's own is due, in Unix
	// milliseconds: nil when nothing is.
	NextWake *int64 `json:"next_wake,omitempty"`
	// Generation is the highest the home held, said as it ends.
	Generation int64 `json:"generation,omitempty"`
}

var activation = regexp.MustCompile(`^act_[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}$`)

// ReadLine reads one line, without its end. A line is what a home writes
// byte for byte, so one that reads and would be written another way is none:
// neither a member twice nor one it should not have gets by.
func ReadLine(text []byte) (Line, error) {
	var line Line
	if err := json.Unmarshal(text, &line); err != nil {
		return Line{}, errors.New("a status line that does not read")
	}
	if again, err := json.Marshal(line); err != nil || !bytes.Equal(again, text) {
		return Line{}, errors.New("a status line that no home writes")
	}
	due := line.NextWake != nil
	var held bool
	switch line.Kind {
	case Ready:
		held = activation.MatchString(line.Activation) && !due && line.Generation == 0
	case Busy:
		held = line.Activation == "" && !due && line.Generation == 0
	case Idle:
		held = line.Activation == "" && line.Generation == 0
	case Exited:
		held = line.Activation == "" && line.Generation > 0
	}
	if !held || due && *line.NextWake < 0 {
		return Line{}, errors.New("a status line whose members are not its kind's")
	}
	return line, nil
}

// Hear hands on each line of a home's status pipe until the pipe ends, or
// until what is said is no line or comes out of turn: ready is first and
// once, and nothing follows exit. What was said is not repeated.
func Hear(pipe io.Reader, heard func(Line)) error {
	lines := bufio.NewReaderSize(pipe, MaxLine)
	var last Kind
	for {
		text, err := lines.ReadSlice('\n')
		switch {
		case errors.Is(err, bufio.ErrBufferFull):
			return fmt.Errorf("a status line of more than %d bytes", MaxLine)
		case errors.Is(err, io.EOF) && len(text) == 0:
			return nil
		case errors.Is(err, io.EOF):
			return errors.New("a status line that is cut off")
		case err != nil:
			return fmt.Errorf("the status pipe: %w", err)
		}
		line, err := ReadLine(text[:len(text)-1])
		if err != nil {
			return err
		}
		if (line.Kind == Ready) != (last == "") || last == Exited {
			return fmt.Errorf("a status line out of turn: %s", line.Kind)
		}
		last = line.Kind
		heard(line)
	}
}
