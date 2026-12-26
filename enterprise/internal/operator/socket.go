// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package operator

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log/slog"
	"net"
	"os"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

const (
	// askWithin is how long whoever connects has to say what it asks for, and
	// mostAsked how much that may be: every id a node has is far less.
	askWithin = 10 * time.Second
	mostAsked = 1 << 20
)

// ErrNobody is of a root whose homes no cyfr-hostd serves.
var ErrNobody = errors.New("no cyfr-hostd serves these homes")

// Listen is the socket commands come by, in the place of one that was left
// there. It is this user's alone, from its first moment.
func Listen(path string) (net.Listener, error) {
	if err := os.Remove(path); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, err
	}
	config := net.ListenConfig{Control: func(_, _ string, raw syscall.RawConn) error {
		var failed error
		return errors.Join(raw.Control(func(fd uintptr) { failed = unix.Fchmod(int(fd), 0o600) }), failed)
	}}
	return config.Listen(context.Background(), "unix", path)
}

// Service does what is asked of the homes of one node.
type Service struct {
	Node     Node
	Database string
	Log      *slog.Logger
	// Stopped is called once the node was stopped by a command, and whoever
	// asked has been answered.
	Stopped func()

	mu sync.Mutex
	// until has whoever asked for the node's end be connected until this
	// process ends, by which it knows.
	until []net.Conn
}

// Serve answers every command that comes by the socket until that is closed.
func (s *Service) Serve(listener net.Listener) {
	for {
		conn, err := listener.Accept()
		if errors.Is(err, net.ErrClosed) {
			return
		}
		if err != nil {
			time.Sleep(10 * time.Millisecond)
			continue
		}
		go s.answer(conn)
	}
}

func (s *Service) answer(conn net.Conn) {
	if user, err := peer(conn); err != nil || user != os.Geteuid() {
		_ = conn.Close()
		return
	}
	var c Command
	_ = conn.SetReadDeadline(time.Now().Add(askWithin))
	from := json.NewDecoder(io.LimitReader(conn, mostAsked))
	if err := from.Decode(&c); err != nil {
		_ = conn.Close()
		return
	}
	_ = conn.SetReadDeadline(time.Time{})
	// Whoever asked says nothing more: what is read next is that they are gone,
	// and nobody waits for the answer.
	ctx, gone := context.WithCancel(context.Background())
	defer gone()
	go func() {
		_, _ = conn.Read(make([]byte, 1))
		gone()
	}()
	answer := Run(ctx, s.Node, s.Database, c)
	// The command, and never what it is answered.
	s.Log.Info("command", "do", c.Do, "homes", c.Homes, "exit", answer.Exit)
	_ = json.NewEncoder(conn).Encode(answer)
	if c.Do != "node stop" || c.check() != nil {
		_ = conn.Close()
		return
	}
	s.mu.Lock()
	s.until = append(s.until, conn)
	s.mu.Unlock()
	s.Stopped()
}

// peer is the user at the other end, whom the socket's mode has let in.
func peer(conn net.Conn) (uid int, err error) {
	raw, err := conn.(*net.UnixConn).SyscallConn()
	if err != nil {
		return 0, err
	}
	var is *unix.Ucred
	var failed error
	err = raw.Control(func(fd uintptr) { is, failed = unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED) })
	if err := errors.Join(err, failed); err != nil {
		return 0, err
	}
	return int(is.Uid), nil
}

// Ask has the cyfr-hostd at the socket do the command. It is ErrNobody where
// there is none.
func Ask(ctx context.Context, path string, c Command) (answer Answer, err error) {
	conn, err := new(net.Dialer).DialContext(ctx, "unix", path)
	if errors.Is(err, unix.ENOENT) || errors.Is(err, unix.ECONNREFUSED) {
		return answer, ErrNobody
	}
	if err != nil {
		return answer, err
	}
	defer conn.Close()
	defer context.AfterFunc(ctx, func() { _ = conn.Close() })()
	err = json.NewEncoder(conn).Encode(c)
	if err == nil {
		err = json.NewDecoder(conn).Decode(&answer)
	}
	if ctx.Err() != nil {
		return answer, ctx.Err()
	}
	if err != nil {
		return answer, fmt.Errorf("the cyfr-hostd that serves these homes ended before it answered: %w", err)
	}
	if c.Do == "node stop" {
		_, _ = conn.Read(make([]byte, 1)) // Its end.
	}
	return answer, nil
}
