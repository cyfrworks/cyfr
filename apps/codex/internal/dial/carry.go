// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package dial

import (
	"bufio"
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"

	"go4.org/mem"
	"tailscale.com/types/key"

	"github.com/cyfr/codex/internal/link"
)

// The pipe between the app and cyfr-dial, which is the program's standard
// input and output and nothing else.
//
// The app says one line, a JSON object with the link and the key of this
// installation at that CYFR, 32 bytes in lowercase hexadecimal:
//
//	{"key":"…","link":"cyfr://link/1/…"}
//
// and is told in one line where that leads and by which key the server's end
// knows this installation, or why it leads nowhere:
//
//	{"home":"http://h-….localhost:4000","own":"<public key>","server":"<public key>"}
//	{"refused":"newer"}, or "link", "relay" or "key"
//
// From then on both speak HTTP/2, the app as the client. A CONNECT to the
// host and port of home is one connection to that CYFR: 200 and its bytes
// both ways, 503 where this computer does not reach the relay, 504 where the
// CYFR does not answer. What the bytes say is nobody's here. The program ends
// with its input.

// maxLine is the longest line the app says: a link's text is a few hundred
// characters.
const maxLine = 8 << 10

// maxOpen is how many connections the app has at once.
const maxOpen = 64

// ErrRefused is a first line that leads nowhere, which the app was told.
var ErrRefused = errors.New("what the app said leads nowhere")

type asked struct {
	Key  string `json:"key"`
	Link string `json:"link"`
}

type leads struct {
	Home   string `json:"home"`
	Own    string `json:"own"`
	Server string `json:"server"`
}

type refused struct {
	Why string `json:"refused"`
}

// Carry serves the app over in and out until in ends.
func Carry(in io.ReadCloser, out io.WriteCloser) error {
	return carry(in, out, Open)
}

func carry(in io.ReadCloser, out io.WriteCloser, open func(link.Link, key.NodePrivate) (*Dialer, error)) error {
	from := bufio.NewReaderSize(in, maxLine)
	line, err := from.ReadSlice('\n')
	if errors.Is(err, io.EOF) && len(line) == 0 {
		return nil
	}
	if err != nil && !errors.Is(err, bufio.ErrBufferFull) {
		return fmt.Errorf("read the first line: %w", err)
	}
	l, k, why := read(line)
	var d *Dialer
	if why == "" {
		d, err = open(l, k)
		if errors.Is(err, ErrRelay) {
			why = "relay"
		} else if err != nil {
			return err
		}
	}
	if why != "" {
		say(out, refused{why})
		return fmt.Errorf("%w: %s", ErrRefused, why)
	}
	defer d.Close()
	public, own := l.Public(), link.Public(k.Public().Raw32())
	if err := say(out, leads{Home: public.Address(l.Port), Own: own.String(), Server: public.String()}); err != nil {
		return err
	}
	over := &pipe{Reader: from, Writer: out, in: in, out: out, over: make(chan struct{})}
	var protocols http.Protocols
	protocols.SetUnencryptedHTTP2(true)
	server := &http.Server{
		Handler:   &carrier{dialer: d, host: strings.TrimPrefix(address(l), "http://")},
		Protocols: &protocols,
		HTTP2:     &http.HTTP2Config{MaxConcurrentStreams: maxOpen},
		ErrorLog:  log.New(io.Discard, "", 0),
	}
	if err := server.Serve(&once{pipe: over}); !errors.Is(err, net.ErrClosed) {
		return err
	}
	// Whoever asked for a connection still is told of its end first.
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	server.Shutdown(ctx)
	return nil
}

// address is the one address l leads to, with its port in every case, as an
// HTTP/2 client says where it wants to go.
func address(l link.Link) string {
	return fmt.Sprintf("http://%s.localhost:%d", l.Public().Name(), l.Port)
}

// read is what the first line says, or the word for why it leads nowhere. What
// the line has is in no error: its key and its link let whoever has them knock.
func read(line []byte) (l link.Link, k key.NodePrivate, why string) {
	var said asked
	from := json.NewDecoder(bytes.NewReader(line))
	from.DisallowUnknownFields()
	if err := from.Decode(&said); err != nil {
		return l, k, "link"
	}
	l, err := link.ParseLink(said.Link)
	switch {
	case errors.Is(err, link.ErrNewer):
		return l, k, "newer"
	// What lets a person in is the app's to say to the CYFR, not to this.
	case err != nil || l.Role != link.Reach:
		return l, k, "link"
	}
	raw, err := hex.DecodeString(said.Key)
	if err != nil || len(raw) != 32 || hex.EncodeToString(raw) != said.Key || bytes.Count(raw, []byte{0}) == 32 {
		return l, k, "key"
	}
	raw[0] &= 248
	raw[31] = raw[31]&127 | 64
	return l, key.NodePrivateFromRaw32(mem.B(raw)), ""
}

func say(out io.Writer, it any) error {
	line, err := json.Marshal(it)
	if err != nil {
		return err
	}
	_, err = out.Write(append(line, '\n'))
	return err
}

// carrier answers each CONNECT with a connection through its dialer.
type carrier struct {
	dialer *Dialer
	host   string
}

func (c *carrier) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	switch {
	case r.Method != http.MethodConnect:
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	case r.Host != c.host:
		w.WriteHeader(http.StatusMisdirectedRequest)
		return
	}
	conn, err := c.dialer.Dial(r.Context())
	switch {
	case errors.Is(err, ErrUnreached):
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	case err != nil:
		w.WriteHeader(http.StatusGatewayTimeout)
		return
	}
	defer conn.Close()
	// The app lets go of it.
	defer context.AfterFunc(r.Context(), func() { conn.Close() })()
	to := http.NewResponseController(w)
	w.WriteHeader(http.StatusOK)
	if to.Flush() != nil {
		return
	}
	go func() {
		if _, err := io.Copy(conn, r.Body); err != nil {
			conn.Close()
			return
		}
		conn.(interface{ CloseWrite() error }).CloseWrite()
	}()
	if _, err := io.Copy(flushing{w, to}, conn); err != nil {
		// Its end is no end the CYFR made.
		panic(http.ErrAbortHandler)
	}
}

// flushing sends on what it is given as it comes.
type flushing struct {
	io.Writer
	to *http.ResponseController
}

func (f flushing) Write(b []byte) (int, error) {
	n, err := f.Writer.Write(b)
	if err == nil {
		err = f.to.Flush()
	}
	return n, err
}

// pipe is the program's input and output as one connection.
type pipe struct {
	io.Reader
	io.Writer
	in, out io.Closer
	over    chan struct{}
	ends    sync.Once
}

func (p *pipe) Close() error {
	p.ends.Do(func() { p.in.Close(); p.out.Close(); close(p.over) })
	return nil
}

func (p *pipe) LocalAddr() net.Addr              { return at{} }
func (p *pipe) RemoteAddr() net.Addr             { return at{} }
func (p *pipe) SetDeadline(time.Time) error      { return nil }
func (p *pipe) SetReadDeadline(time.Time) error  { return nil }
func (p *pipe) SetWriteDeadline(time.Time) error { return nil }

type at struct{}

func (at) Network() string { return "pipe" }
func (at) String() string  { return "pipe" }

// once is a listener that one connection comes to, and that ends with it.
type once struct {
	pipe  *pipe
	taken sync.Once
}

func (o *once) Accept() (conn net.Conn, err error) {
	o.taken.Do(func() { conn = o.pipe })
	if conn != nil {
		return conn, nil
	}
	<-o.pipe.over
	return nil, net.ErrClosed
}

func (o *once) Close() error   { return o.pipe.Close() }
func (o *once) Addr() net.Addr { return at{} }
