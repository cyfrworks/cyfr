// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package test

import (
	"bytes"
	"errors"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/homesock"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica/replicatest"
)

// hears is what a user hears who asks at a relay: the claim there, or how it
// ends without.
func hears(t *testing.T, uid, gid int, socket string) (heard string) {
	t.Helper()
	var asked bytes.Buffer
	_ = homesock.Write(&asked, []byte(`{"key":"claim","op":"get"}`), nil, 0)
	err := as(t, uid, gid, func() error {
		fd, err := unix.Socket(unix.AF_UNIX, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
		if err != nil {
			return err
		}
		defer unix.Close(fd)
		if err := unix.Connect(fd, &unix.SockaddrUnix{Name: socket}); err != nil {
			return err
		}
		_, _ = unix.Write(fd, asked.Bytes()) // Nobody may be there to read it.
		piece := make([]byte, 4096)
		for {
			n, err := unix.Read(fd, piece)
			if n <= 0 || err != nil {
				return nil
			}
			heard += string(piece[:n])
		}
	})
	if errors.Is(err, unix.EACCES) {
		return "it is not let in"
	}
	if err != nil {
		t.Fatal(err)
	}
	if heard == "" {
		return "it is not answered"
	}
	return heard
}

// Of two homes that are kept in one bucket each is relayed to what is its own,
// and to nobody but itself: not to the other's user, whatever that may reach,
// and not to root, whom no mode of a file keeps out.
func TestARelayAnswersItsOwnHomeAndNobodyElse(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("only as root does each home have users of its own")
	}
	key := filepath.Join(t.TempDir(), "bucket.env")
	if err := os.WriteFile(key, []byte(replicatest.KeyFile()), 0o600); err != nil {
		t.Fatal(err)
	}
	its, err := replica.ReadKey(key)
	if err != nil {
		t.Fatal(err)
	}
	bucket := replicatest.New(t)
	group := &replica.Group{
		Storage: &replica.S3{Bucket: replicatest.Name, Region: replicatest.Region, Endpoint: bucket.URL, Key: its, Client: replica.NewClient(), Now: time.Now},
		Node:    "0123456789abcdef", Log: slog.New(slog.DiscardHandler),
	}
	n := start(t, 2, func(_ *homes.Config, h *homes.Host) { h.Group, h.Node = group, group.Node })
	rows := n.Rows()
	for _, home := range n.Homes {
		if err := n.Replicate(t.Context(), home.ID); err != nil {
			t.Fatal(err)
		}
	}
	for i, home := range n.Homes {
		own, other := rows[home.ID], rows[n.Homes[1-i].ID]
		socket := filepath.Join(home.Folder, "run", "replica.sock")
		if said := hears(t, own.UIDCyfrd, own.UIDCyfrd, socket); !strings.Contains(said, `"home":"`+home.ID+`"`) {
			t.Errorf("%s hears %q", home.Host, said)
		}
		for who, said := range map[string]string{
			"the other's user": hears(t, other.UIDCyfrd, other.UIDCyfrd, socket), "its own teller": hears(t, own.UIDTeller, own.UIDCyfrd, socket),
			"the other's user in its group": hears(t, other.UIDCyfrd, own.UIDCyfrd, socket), "root": hears(t, 0, 0, socket),
		} {
			if want := map[bool]string{true: "it is not answered", false: "it is not let in"}[who == "root"]; said != want {
				t.Errorf("%s hears %q of %s", who, said, home.Host)
			}
		}
	}
}
