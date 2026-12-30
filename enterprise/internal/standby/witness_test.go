// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package standby

import (
	"bufio"
	"bytes"
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io/fs"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// How far a home had come where it was is known where it is taken over, and the home
// is held to it there.

// reduces takes something away in the home on this node, which has its witness know.
func (s *side) reduces() {
	s.Helper()
	visit, err := s.Enter(s.Context(), host, netip.IPv6Loopback())
	if err != nil {
		s.Fatal(err)
	}
	defer visit.Leave()
	request, err := http.NewRequest(http.MethodGet, "http://"+host+"/reduce", nil)
	if err == nil {
		err = request.Write(visit.Conn)
	}
	if err != nil {
		s.Fatal(err)
	}
	_ = visit.Conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	got, err := http.ReadResponse(bufio.NewReader(visit.Conn), request)
	if err != nil {
		s.Fatal(err)
	}
	defer got.Body.Close()
	if got.StatusCode != http.StatusOK {
		s.Fatalf("it answers %d", got.StatusCode)
	}
}

// kept is how far this node's witness has it that the home has come.
func (s *side) kept(home string) store.Mark {
	s.Helper()
	is, err := s.witness.Kept(home)
	if err != nil {
		s.Fatal(err)
	}
	return is
}

// knows waits until the node that stands by has its witness know what that of the
// home's own node does, and all else.
func knows(t *testing.T, a, b *side, home string) {
	t.Helper()
	eventually(t, "it knows how far the home has come", func() bool {
		return b.kept(home) == a.kept(home) && b.stand(home).WitnessSeq == a.stand(home).WitnessSeq
	}, a, b)
}

func witnessKey(s *side, home string) string { return saidAt + s.stand(home).ID + "/" + witness }

// What was taken away in a home is known to the node that stands by as soon as it is
// to the home's own, and nobody has it back by the home's being taken over.
func TestAHomeIsHeldToWhatItsOwnNodesWitnessKnew(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	was := a.is()
	for range 3 {
		a.reduces()
	}
	if is := a.kept(home); is != (store.Mark{Generation: was.Generation, AuthorityRev: 3}) {
		t.Fatalf("its own witness has %+v", is)
	}
	knows(t, a, b, home)
	hearsOf(t, a, b, home, was.Generation)
	a.stops()
	b.again() // It is on the disk there, and not in the memory of whoever heard it.
	if is := b.kept(home); is.AuthorityRev != 3 {
		t.Errorf("the next one has %+v", is)
	}
	b.stands(bucket, home, replica.SilentFor)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	is := b.is()
	if is.Authority != 3 || is.Generation <= was.Generation || b.kept(home) != (store.Mark{Generation: is.Generation, AuthorityRev: 3}) {
		t.Errorf("it is %+v, by %+v", is, b.kept(home))
	}
	if slices.Contains(lettersIn(bucket), witnessKey(b, home)) {
		t.Error("what was said of it is there still")
	}
}

// Nobody waits for the next look at the home to say how far it has come: that is said
// as the home's witness has it.
func TestHowFarAHomeHasComeIsSaidAsItIsKept(t *testing.T) {
	t.Parallel()
	_, a, b, home := pair(t)
	a.is()
	a.change = func(_ *homes.Config, c *Config) { c.Looks = time.Hour }
	a.again()
	a.is()
	for range 3 {
		a.reduces()
		knows(t, a, b, home)
	}
	if is := b.kept(home); is.AuthorityRev != 3 {
		t.Errorf("it knows of %+v", is)
	}
}

// It is said at once, whatever the storage has of the home's files by then. Where that
// is less, the home is not taken over: nothing is written, of the home or of its
// claim, its operator is told why for as long as it is so, and its own node opens it
// again as it was. Once that has sent all there is, it is taken over as any.
func TestAHomeWhoseStorageHasLessThanItsWitnessKnewIsNotTakenOver(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	if err := a.Node.Close(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	plants(t, filepath.Join(a.root, "homes", home, "home", "fault"), "once unshipped")
	was := a.is()
	a.reduces()
	knows(t, a, b, home)
	hearsOf(t, a, b, home, was.Generation)
	if sent := bucket.Get("group/homes/" + home + "/blobs/authority"); string(sent) != "0" {
		t.Fatalf("the storage has %q", sent)
	}
	a.stops()
	b.stands(bucket, home, replica.SilentFor)
	before := b.kept(home)
	const why = "rolled_back"
	for range 2 {
		b.tries(bucket, home, "with less than was known", "it ended with 78", why)
		eventually(t, "its operator is told", func() bool {
			is := b.listed(home)
			return is.State == store.StandbyTaking && strings.Contains(is.Why, why)
		}, b)
	}
	if is := b.kept(home); is != before {
		t.Errorf("its witness has %+v, and had %+v", is, before)
	}
	for _, name := range []string{"generation", "authority"} {
		if _, err := os.Lstat(filepath.Join(b.root, "homes", home, "home", name)); !errors.Is(err, fs.ErrNotExist) {
			t.Errorf("its %s is there: %v", name, err)
		}
	}
	// Its own node comes back, and has all of it.
	a.starts()
	if is := a.is(); is.Authority != 1 || is.Generation <= was.Generation {
		t.Errorf("it is %+v where it was", is)
	}
	eventually(t, "it stands by as before", func() bool {
		is := b.listed(home)
		return is.State == store.StandbyStanding && is.Why == ""
	}, a, b)
	is := a.is()
	knows(t, a, b, home)
	hearsOf(t, a, b, home, is.Generation)
	a.stops()
	b.stands(bucket, home, replica.SilentFor)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	if is := b.is(); is.Authority != 1 {
		t.Errorf("it is %+v", is)
	}
}

// How far a home had come is taken from its own node's last word alone, which is asked
// for as it is taken over. What was put back, taken away, changed or written by
// another has the home stay where it is, and takes down nothing that is known.
func TestWhatIsSaidOfHowFarAHomeCameIsNotTakenForLess(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	third := at(t, bucket)
	if err := b.rows.Trust(third.key.ID(), third.key.Public()); err != nil {
		t.Fatal(err)
	}
	was := a.is()
	a.reduces()
	knows(t, a, b, home)
	key := witnessKey(b, home)
	old := bytes.Clone(bucket.Get(key))
	a.reduces()
	knows(t, a, b, home)
	hearsOf(t, a, b, home, was.Generation)
	a.stops()
	b.stands(bucket, home, replica.SilentFor)
	row, before, last := b.stand(home), b.kept(home), bytes.Clone(bucket.Get(key))
	message := identity.Message{From: a.key.ID(), To: b.key.ID(), Of: "standby", Kind: witness, About: row.ID}
	says := func(by *side, m identity.Message, generation, authority, seq int64) func() {
		return func() {
			speaks(t, bucket, by.key, m, said{Home: home, Host: host, Generation: generation, AuthorityRev: &authority, Seq: seq})
		}
	}
	but := func(change func(*identity.Message)) identity.Message {
		m := message
		change(&m)
		return m
	}
	const less, unsaid = "less than this node knows", "is not in the object storage"
	for what, one := range map[string]struct {
		does func()
		says string
	}{
		"the one before it, put back":    {func() { bucket.Put(key, old) }, less},
		"fewer things taken away, later": {says(a, message, before.Generation, before.AuthorityRev-1, row.WitnessSeq+1), less},
		"an earlier opening, later":      {says(a, message, before.Generation-1, before.AuthorityRev, row.WitnessSeq+1), less},
		"more, by what was said already": {says(a, message, before.Generation, before.AuthorityRev+1, row.WitnessSeq), less},
		"more, by what is older":         {says(a, message, before.Generation, before.AuthorityRev+1, row.WitnessSeq-1), less},
		"nothing at all": {func() {
			if err := b.box.Delete(t.Context(), row.ID, witness); err != nil {
				t.Error(err)
			}
		}, unsaid},
		"another trusted node's as its":   {says(third, message, before.Generation, before.AuthorityRev, row.WitnessSeq+1), unsaid},
		"another trusted node's own":      {says(third, but(func(m *identity.Message) { m.From = third.key.ID() }), before.Generation, before.AuthorityRev, row.WitnessSeq+1), unsaid},
		"one of a transfer":               {says(a, but(func(m *identity.Message) { m.Of = "transfer" }), before.Generation, before.AuthorityRev, row.WitnessSeq+1), unsaid},
		"one to another node":             {says(a, but(func(m *identity.Message) { m.To = third.key.ID() }), before.Generation, before.AuthorityRev, row.WitnessSeq+1), unsaid},
		"one that was changed on its way": {func() { bucket.Put(key, bytes.Replace(last, []byte(a.key.ID()), []byte(third.key.ID()), 1)) }, unsaid},
		"what its teller keeps":           {func() { bucket.Put(key, bucket.Get(saidAt+row.ID+"/"+current)) }, unsaid},
	} {
		one.does()
		b.tries(bucket, home, what, one.says)
		if is := b.kept(home); is != before {
			t.Errorf("%s: its witness has %+v, and had %+v", what, is, before)
		}
	}
	bucket.Put(key, last)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	if is := b.is(); is.Authority != 2 {
		t.Errorf("it is %+v", is)
	}
}

// The home was open by more than its claim says: the storage was put back, and what
// it has is not what the home was.
func TestAHomeThatCameFurtherThanItsClaimIsNotTakenOver(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	knows(t, a, b, home)
	a.stops()
	b.stands(bucket, home, replica.SilentFor)
	row, is := b.stand(home), b.kept(home)
	speaks(t, bucket, a.key, identity.Message{From: a.key.ID(), To: b.key.ID(), Of: "standby", Kind: witness, About: row.ID},
		said{Home: home, Host: host, Generation: is.Generation + 1, AuthorityRev: &is.AuthorityRev, Seq: row.WitnessSeq + 1})
	b.tries(bucket, home, "of an opening since", "its claim is of opening", "the storage was put back")
}

// Whoever has the bucket keeps what was said of an earlier opening where all that is
// said later goes, and puts the home's files back to before something was taken away in
// the last one. What its teller keeps came, and is of that last one: so more was said
// than is there, and the home is not taken over by the word from before.
func TestAWordFromAnEarlierOpeningIsNotTheLast(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	was := a.is()
	knows(t, a, b, home)
	hearsOf(t, a, b, home, was.Generation)
	key, files := witnessKey(b, home), "group/homes/"+home+"/blobs/authority"
	old, before := bytes.Clone(bucket.Get(key)), b.kept(home)
	// The other node hears nothing of what is said until that is not there any more.
	b.stops()
	if err := a.Node.Close(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	last := a.is()
	a.reduces()
	eventually(t, "it is said", func() bool {
		is := heard(t, bucket.Get(key))
		return is.mark() == store.Mark{Generation: last.Generation, AuthorityRev: 1}
	}, a)
	said, all := bytes.Clone(bucket.Get(key)), bytes.Clone(bucket.Get(files))
	bucket.Put(key, old)
	b.starts()
	hearsOf(t, a, b, home, last.Generation)
	a.stops()
	bucket.Put(files, []byte("0"))
	b.stands(bucket, home, replica.SilentFor)
	b.tries(bucket, home, "by the word from before", fmt.Sprintf("open by %d, as what its teller keeps shows", last.Generation), fmt.Sprintf("is of opening %d", was.Generation))
	if is := b.kept(home); is != before || b.stand(home).State != store.StandbyStanding {
		t.Errorf("its witness has %+v, and had %+v, by %+v", is, before, b.stand(home))
	}
	// With what was said last there, the files are held to it, and then are all there.
	bucket.Put(key, said)
	b.tries(bucket, home, "with its files put back", "rolled_back")
	bucket.Put(files, all)
	if err := b.Standbys.TakeOver(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	if is := b.is(); is.Authority != 1 {
		t.Errorf("it is %+v", is)
	}
}

// What the home's own node said and nobody read before this one had the home comes too
// late: the home is not held here to what it was never sent, and opens again.
func TestWhatIsSaidOnceAHomeIsTakenOverIsNotHeeded(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	was := a.is()
	knows(t, a, b, home)
	hearsOf(t, a, b, home, was.Generation)
	a.stops()
	b.stands(bucket, home, replica.SilentFor)
	row, late := b.stand(home), int64(7)
	plants(t, filepath.Join(b.root, "homes", home, "home", "fault"), "once silent-claimed")
	opened := make(chan error, 1)
	go func() { opened <- b.Standbys.TakeOver(t.Context(), home) }()
	eventually(t, "it is claimed", func() bool { return claimOf(t, bucket, home).Owner == b.key.ID() }, b)
	b.stops()
	<-opened
	speaks(t, bucket, a.key, identity.Message{From: a.key.ID(), To: b.key.ID(), Of: "standby", Kind: witness, About: row.ID},
		said{Home: home, Host: host, Generation: was.Generation, AuthorityRev: &late, Seq: row.WitnessSeq + 1})
	b.starts()
	eventually(t, "it is this node's", func() bool { return b.stand(home).State == store.StandbyTaken }, b)
	if err := b.Node.Close(t.Context(), home); err != nil {
		t.Fatal(err)
	}
	if is := b.is(); is.Authority != 0 || b.kept(home).AuthorityRev != 0 {
		t.Errorf("it is %+v, by %+v", is, b.kept(home))
	}
}

// Nor while it is being taken over, whoever waits for that: the home may have asked by
// then. It is held to it by the next one who has it taken over.
func TestWhatIsSaidAsAHomeIsTakenOverIsForTheNextTry(t *testing.T) {
	t.Parallel()
	bucket, a, b, home := pair(t)
	was := a.is()
	knows(t, a, b, home)
	hearsOf(t, a, b, home, was.Generation)
	a.stops()
	b.stands(bucket, home, replica.SilentFor)
	row, before, late := b.stand(home), b.kept(home), int64(7)
	fault := filepath.Join(b.root, "homes", home, "home", "fault")
	plants(t, fault, "silent")
	ctx, leaves := context.WithCancel(t.Context())
	left := make(chan error, 1)
	go func() { left <- b.Standbys.TakeOver(ctx, home) }()
	eventually(t, "it opens", func() bool { return b.Opening(home) }, b)
	leaves()
	if err := <-left; err == nil {
		t.Error("it says that it is open")
	}
	speaks(t, bucket, a.key, identity.Message{From: a.key.ID(), To: b.key.ID(), Of: "standby", Kind: witness, About: row.ID},
		said{Home: home, Host: host, Generation: was.Generation, AuthorityRev: &late, Seq: row.WitnessSeq + 1})
	// It is looked at from then on, once whole at the least, while the home opens.
	looked := func() time.Duration {
		is := b.only()
		b.Standbys.mu.Lock()
		defer b.Standbys.mu.Unlock()
		return is.watch.Stood()
	}
	for range 3 {
		last := looked()
		eventually(t, "it is looked at", func() bool { return looked() != last }, b)
	}
	if is, now := b.kept(home), b.stand(home); is != before || now.WitnessSeq != row.WitnessSeq || !b.Opening(home) {
		t.Errorf("its witness has %+v, and had %+v, by %+v", is, before, now)
	}
	b.stops()
	if err := os.Remove(fault); err != nil {
		t.Fatal(err)
	}
	b.starts()
	b.stands(bucket, home, replica.SilentFor)
	b.tries(bucket, home, "by what was said since", "rolled_back")
	if is := b.kept(home); is.AuthorityRev != late {
		t.Errorf("its witness has %+v", is)
	}
}

// The home's own node was put back, hostd.db with it. What it says is later than all it
// ever said, and where that is less than it said, the node that stands by goes by what
// it knows until the home has come past that.
func TestANodeWhoseWitnessWasPutBackIsNotBelievedForLess(t *testing.T) {
	t.Parallel()
	_, a, b, home := pair(t)
	was := a.is()
	a.reduces()
	a.reduces()
	knows(t, a, b, home)
	known, last := b.kept(home), b.stand(home).WitnessSeq
	a.stops()
	db, err := sql.Open("sqlite", filepath.Join(a.root, "hostd.db"))
	if err != nil {
		t.Fatal(err)
	}
	for _, change := range []string{"UPDATE standbys SET witness_seq = 1", "UPDATE homes SET witness_authority_rev = 1"} {
		if _, err := db.Exec(change); err != nil {
			t.Fatal(err)
		}
	}
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}
	a.starts()
	eventually(t, "the other is told so", func() bool { return strings.Contains(b.listed(home).Why, "less than this node knows") }, a, b)
	if is := b.kept(home); is != known {
		t.Errorf("it knows of %+v, and did of %+v", is, known)
	}
	// Its file has it all, which its witness is told as it opens.
	if is := a.is(); is.Generation <= was.Generation || is.Authority != 2 {
		t.Errorf("it is %+v", is)
	}
	knows(t, a, b, home)
	eventually(t, "it is heeded", func() bool { return b.listed(home).Why == "" }, a, b)
	if row := b.stand(home); row.WitnessSeq <= last {
		t.Errorf("it is %+v, after %d", row, last)
	}
}
