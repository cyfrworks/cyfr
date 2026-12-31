// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package homesock is a socket of this node's that one user is answered at
// and nobody else: a home's, for what cyfr-hostd does for that home alone, or
// root's own, for its commands. It is that user's from its first moment, and
// each time somebody connects the kernel is asked who it is.
//
// What a home and cyfr-hostd say to each other is a frame each: a head, which
// is of whoever reads it, and a body, which may be long and is not kept here.
package homesock

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net"
	"os"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

// Listen makes the socket at path, in the place of one that was left there,
// for the user and the group alone.
func Listen(path string, user, group int) (net.Listener, error) {
	if err := os.Remove(path); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, err
	}
	// Bound, it has the mode it has now, so nobody connects before it is as it
	// is to be. Given away it is after: until then it is this user's own.
	config := net.ListenConfig{Control: func(_, _ string, raw syscall.RawConn) error {
		var failed error
		return errors.Join(raw.Control(func(fd uintptr) { failed = unix.Fchmod(int(fd), 0o600) }), failed)
	}}
	listener, err := config.Listen(context.Background(), "unix", path)
	if err != nil {
		return nil, err
	}
	if err := os.Lchown(path, user, group); err != nil {
		return nil, errors.Join(err, listener.Close())
	}
	return listener, nil
}

// Peer is the user at the other end, by the kernel's word.
func Peer(conn net.Conn) (user int, err error) {
	unixConn, is := conn.(*net.UnixConn)
	if !is {
		return 0, errors.New("it is no connection of this machine's own")
	}
	raw, err := unixConn.SyscallConn()
	if err != nil {
		return 0, err
	}
	var peer *unix.Ucred
	var failed error
	err = raw.Control(func(fd uintptr) { peer, failed = unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED) })
	if err := errors.Join(err, failed); err != nil {
		return 0, err
	}
	return int(peer.Uid), nil
}

// AcceptAgain is how long after no connection could be taken the next is.
const AcceptAgain = 10 * time.Millisecond

// Socket is one that a home is answered at until it is closed.
type Socket struct {
	listener net.Listener
	ends     context.CancelFunc
	all      sync.WaitGroup
}

// Open answers whoever connects at path, if it is the user: each by itself,
// most at once, and any more once one of those is over. answers has the
// connection until it returns, and ctx is over once the socket is closed.
func Open(path string, user, group, most int, answers func(ctx context.Context, conn net.Conn)) (*Socket, error) {
	listener, err := Listen(path, user, group)
	if err != nil {
		return nil, err
	}
	ctx, ends := context.WithCancel(context.Background())
	s := &Socket{listener: listener, ends: ends}
	places := make(chan struct{}, most)
	s.all.Go(func() {
		for {
			select {
			case places <- struct{}{}:
			case <-ctx.Done():
				return
			}
			conn, err := listener.Accept()
			if errors.Is(err, net.ErrClosed) {
				return
			}
			if err != nil {
				<-places
				time.Sleep(AcceptAgain)
				continue
			}
			s.all.Go(func() {
				defer func() { <-places }()
				defer conn.Close()
				// Whoever waits at it waits no longer than the socket is there.
				defer context.AfterFunc(ctx, func() { _ = conn.Close() })()
				if peer, err := Peer(conn); err == nil && peer == user {
					answers(ctx, conn)
				}
			})
		}
	})
	return s, nil
}

// Close takes the socket away, and answers once nobody is answered any more.
func (s *Socket) Close() error {
	s.ends()
	err := s.listener.Close()
	s.all.Wait()
	return err
}

// prefix is how long what comes before a head is: the head's length and the
// body's, each with its greatest byte first.
const prefix = 12

// mostHead is the longest head that anybody says here.
const mostHead = 64 << 10

// ErrFrame is of what is no frame, or has a longer head than one may.
var ErrFrame = errors.New("it is no frame")

// Read is the next frame's head, of most bytes at the most, and how long the
// body is that follows it.
func Read(from io.Reader, most int) (head []byte, body int64, err error) {
	var lengths [prefix]byte
	if _, err := io.ReadFull(from, lengths[:]); err != nil {
		return nil, 0, err
	}
	long, body := binary.BigEndian.Uint32(lengths[:4]), int64(binary.BigEndian.Uint64(lengths[4:]))
	if int64(long) > int64(most) || body < 0 {
		return nil, 0, ErrFrame
	}
	head = make([]byte, long)
	if _, err := io.ReadFull(from, head); err != nil {
		return nil, 0, err
	}
	return head, body, nil
}

// Write writes a frame, whose body is the next so many bytes of from.
func Write(to io.Writer, head []byte, from io.Reader, body int64) error {
	if len(head) > mostHead || body < 0 {
		return ErrFrame
	}
	var lengths [prefix]byte
	binary.BigEndian.PutUint32(lengths[:4], uint32(len(head)))
	binary.BigEndian.PutUint64(lengths[4:], uint64(body))
	// Both in one write, where that is a socket.
	both := net.Buffers{lengths[:], head}
	if _, err := both.WriteTo(to); err != nil {
		return err
	}
	if body == 0 {
		return nil
	}
	written, err := io.CopyN(to, from, body)
	if err != nil {
		return fmt.Errorf("%d of %d bytes: %w", written, body, err)
	}
	return nil
}
