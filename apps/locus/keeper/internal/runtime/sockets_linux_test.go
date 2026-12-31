// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"io"
	"net"
	"strconv"
	"testing"

	"golang.org/x/sys/unix"
)

// The first fetches a runner has open may have as much on its way as one from far
// away needs, as many as one run may have, and any more little: what a runner that
// takes nothing leaves with the service.
func TestARunnersFirstFetchesMayHaveMoreOnItsWay(t *testing.T) {
	windows, let := make(chan uint32), make(chan struct{})
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	serve := func(c net.Conn) {
		defer c.Close()
		_, _ = c.Read(make([]byte, 4096))
		raw, err := c.(*net.TCPConn).SyscallConn()
		if err != nil {
			t.Error(err)
			return
		}
		_ = raw.Control(func(fd uintptr) {
			info, err := unix.GetsockoptTCPInfo(int(fd), unix.IPPROTO_TCP, unix.TCP_INFO)
			if err != nil {
				t.Error(err)
				return
			}
			windows <- info.Snd_wnd
		})
		<-let
		_, _ = io.WriteString(c, "HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n")
	}
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go serve(c)
		}
	}()
	port := ln.Addr().(*net.TCPAddr).Port
	r := newFetchRig(t)
	open := func() (re uint64, window uint32) {
		re = r.fetch(r.pin("http://api.test:"+strconv.Itoa(port)+"/x", "fetch", ""), "GET", "/x", nil, nil)
		return re, <-windows
	}
	var refs []uint64
	for i := range farFetches + 2 {
		re, window := open()
		refs = append(refs, re)
		if far := i < farFetches; far != (window > farBytes/2) || !far && window > 2*nearBytes {
			t.Errorf("fetch %d may have %d bytes on its way", i+1, window)
		}
	}
	close(let)
	for _, re := range refs {
		r.read(re, true)
	}
	if _, window := open(); window <= farBytes/2 {
		t.Errorf("a fetch after those ended may have %d bytes on its way", window)
	}
}
