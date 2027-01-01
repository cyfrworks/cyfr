// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"
)

// dialer is where a computer has the app's cyfr-dial.
const dialer = "/cyfr-dial"

// opensWithin bounds what cyfr-dial may take to say that a connection stands
// or does not: it waits for a client that was let through before, and then once
// more for a new one (apps/codex/internal/dial, standingWithin and
// announcedWithin).
const opensWithin = 30 * time.Second

// program is a cyfr-dial that runs, and the app's end of its pipe: one line
// each way, and HTTP/2 from then on, where a CONNECT is one connection to the
// CYFR.
type program struct {
	it   *exec.Cmd
	home string // the host and port it says the link leads to
	own  string // the key it says the CYFR's end knows it by
	over *http.ClientConn
}

// notOpened is what cyfr-dial answers in place of a connection: 503 where this
// computer does not reach the relay, 504 where the CYFR does not answer.
type notOpened int

func (n notOpened) Error() string { return fmt.Sprintf("cyfr-dial answered %d", int(n)) }

// begins starts cyfr-dial as the app does, with nothing of this program's
// environment but the authority the proof's relay is trusted by.
func begins(secret, link string) (*program, error) {
	it := exec.Command(dialer)
	for _, name := range []string{"SSL_CERT_FILE", "SSL_CERT_DIR"} {
		it.Env = append(it.Env, name+"="+os.Getenv(name))
	}
	it.Stderr = os.Stderr
	in, err := it.StdinPipe()
	if err != nil {
		return nil, err
	}
	out, err := it.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err := it.Start(); err != nil {
		return nil, err
	}
	p := &program{it: it}
	line, err := json.Marshal(map[string]string{"key": secret, "link": link})
	if err != nil {
		return nil, err
	}
	if _, err := in.Write(append(line, '\n')); err != nil {
		return nil, err
	}
	from := bufio.NewReader(out)
	said, err := from.ReadBytes('\n')
	if err != nil {
		return nil, fmt.Errorf("cyfr-dial said nothing: %w", err)
	}
	var leads struct{ Home, Own, Server, Refused string }
	if err := json.Unmarshal(said, &leads); err != nil {
		return nil, fmt.Errorf("what cyfr-dial said does not read: %w", err)
	}
	if leads.Refused != "" || leads.Home == "" {
		p.ends()
		return nil, fmt.Errorf("cyfr-dial refuses the link: %q", leads.Refused)
	}
	p.home, p.own = strings.TrimPrefix(leads.Home, "http://"), leads.Own
	var protocols http.Protocols
	protocols.SetUnencryptedHTTP2(true)
	by := &http.Transport{Protocols: &protocols, DisableCompression: true, DialContext: func(context.Context, string, string) (net.Conn, error) {
		return &pipe{Reader: from, WriteCloser: in}, nil
	}}
	if p.over, err = by.NewClientConn(context.Background(), "http", "the-pipe:80"); err != nil {
		return nil, err
	}
	return p, nil
}

// ends lets go of the program, which is over with its input.
func (p *program) ends() error {
	if p.over != nil {
		p.over.Close()
	}
	ended := make(chan error, 1)
	go func() { ended <- p.it.Wait() }()
	select {
	case err := <-ended:
		return err
	case <-time.After(10 * time.Second):
		p.it.Process.Kill()
		return errors.New("cyfr-dial outlives its input")
	}
}

// opens is one connection to the CYFR, or notOpened.
func (p *program) opens(ctx context.Context) (net.Conn, error) {
	whole, over := context.WithCancel(context.Background())
	isOpen := context.AfterFunc(ctx, over)
	body, send := io.Pipe()
	ask := &http.Request{Method: http.MethodConnect, URL: &url.URL{Scheme: "http", Host: p.home}, Host: p.home, Body: body, Header: http.Header{}}
	got, err := p.over.RoundTrip(ask.WithContext(whole))
	if err != nil {
		over()
		return nil, err
	}
	if got.StatusCode != http.StatusOK || !isOpen() {
		over()
		got.Body.Close()
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		return nil, notOpened(got.StatusCode)
	}
	ours, its := net.Pipe()
	go func() {
		io.Copy(send, its)
		send.Close()
	}()
	go func() {
		io.Copy(its, got.Body)
		its.Close()
	}()
	return &connection{Conn: ours, over: over}, nil
}

// connection is one that its CONNECT ends with.
type connection struct {
	net.Conn
	over context.CancelFunc
	once sync.Once
}

func (c *connection) Close() (err error) {
	c.once.Do(func() { err = c.Conn.Close(); c.over() })
	return err
}

// pipe is the program's output and input as one connection.
type pipe struct {
	io.Reader
	io.WriteCloser
}

func (p *pipe) LocalAddr() net.Addr              { return &net.UnixAddr{} }
func (p *pipe) RemoteAddr() net.Addr             { return &net.UnixAddr{} }
func (p *pipe) SetDeadline(time.Time) error      { return nil }
func (p *pipe) SetReadDeadline(time.Time) error  { return nil }
func (p *pipe) SetWriteDeadline(time.Time) error { return nil }
