// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package frame is the codec of the attach connection between a relay and
// the keeper's client. A frame is a 1-byte stream id, a 4-byte big-endian
// payload length and the payload. A zero-length frame on a data stream
// marks the end of that stream.
package frame

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
)

// Stream ids.
const (
	// StreamStdin carries bytes for the backend's standard input (client to relay).
	StreamStdin byte = 0
	// StreamStdout carries the backend's standard output (relay to client).
	StreamStdout byte = 1
	// StreamStderr carries the backend's standard error (relay to client).
	StreamStderr byte = 2
	// StreamAttach is the relay's first frame; its payload is the attach token.
	StreamAttach byte = 3
	// StreamControl carries the bytes of a spawn's control channel, the
	// socket on the backend's file descriptor 3, in both directions; only a
	// spawn that asked for the channel has this stream. A zero-length frame
	// from the relay reports that the backend's end is closed; one from the
	// client closes the backend's reading side.
	StreamControl byte = 4
	// StreamRelay carries the bytes of a relay space's relay, the
	// socket on the backend's file descriptor 4 (package runnerwire's frames),
	// in both directions; only a spawn of a relay pool has this
	// stream. The relay sends nothing on it, its end frame included, until
	// the client has sent on it first, so a client that never uses the
	// stream never receives a frame on it. The client's first frame opens
	// it, a zero-length one included, which ends nothing; after that a
	// zero-length frame from the relay reports that the backend's end is
	// closed, and one from the client closes the backend's reading side.
	StreamRelay byte = 5
	// StreamTaken carries the relay's word, a zero-length frame, that the
	// backend took the bytes of the client's last frame on StreamRelay: the
	// client sends the next only then, so that what it sends on another stream
	// never waits behind what a backend does not take. A frame without bytes is
	// answered with none.
	StreamTaken byte = 6
)

const (
	// HeaderSize is the length of a frame header in bytes.
	HeaderSize = 5
	// MaxPayload bounds one frame's payload; writers split larger data.
	MaxPayload = 64 << 10
	// OwnPayload is the most the relay sends in one frame of a spawn that has a control
	// stream, whichever of its streams it is of: what a role holds of each of its runners, twice.
	OwnPayload = 16 << 10
)

var (
	// ErrTooLarge reports a frame whose declared length exceeds MaxPayload.
	ErrTooLarge = errors.New("frame: payload exceeds the maximum")
	// ErrUnknownStream reports a stream id outside the defined set.
	ErrUnknownStream = errors.New("frame: unknown stream id")
)

func validStream(stream byte) bool {
	return stream <= StreamTaken
}

// Append encodes one frame onto dst.
func Append(dst []byte, stream byte, payload []byte) ([]byte, error) {
	if !validStream(stream) {
		return dst, ErrUnknownStream
	}
	if len(payload) > MaxPayload {
		return dst, ErrTooLarge
	}
	var header [HeaderSize]byte
	header[0] = stream
	binary.BigEndian.PutUint32(header[1:], uint32(len(payload)))
	dst = append(dst, header[:]...)
	return append(dst, payload...), nil
}

// Write encodes one frame and writes it with a single call to w.
func Write(w io.Writer, stream byte, payload []byte) error {
	buf, err := Append(make([]byte, 0, HeaderSize+len(payload)), stream, payload)
	if err != nil {
		return err
	}
	_, err = w.Write(buf)
	return err
}

// Begins is the stream and the payload's length that a frame's header names.
func Begins(header [HeaderSize]byte) (stream byte, n int, err error) {
	if stream = header[0]; !validStream(stream) {
		return 0, 0, ErrUnknownStream
	}
	length := binary.BigEndian.Uint32(header[1:])
	if length > MaxPayload {
		return 0, 0, ErrTooLarge
	}
	return stream, int(length), nil
}

// Read reads one frame from r into buf, which must hold MaxPayload bytes.
// The returned payload aliases buf. A clean end of input before a header
// is io.EOF; an end inside a frame is io.ErrUnexpectedEOF.
func Read(r io.Reader, buf []byte) (byte, []byte, error) {
	if len(buf) < MaxPayload {
		return 0, nil, fmt.Errorf("frame: read buffer holds %d bytes, need %d", len(buf), MaxPayload)
	}
	var header [HeaderSize]byte
	if _, err := io.ReadFull(r, header[:]); err != nil {
		return 0, nil, err
	}
	stream, n, err := Begins(header)
	if err != nil {
		return 0, nil, err
	}
	if _, err := io.ReadFull(r, buf[:n]); err != nil {
		if err == io.EOF {
			err = io.ErrUnexpectedEOF
		}
		return 0, nil, err
	}
	return stream, buf[:n], nil
}
