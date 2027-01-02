// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package operator is what a node's operator has done with its homes: the
// commands as they are typed, what each does, and what it prints. A command
// is done by the cyfr-hostd that serves the node, which it reaches by a
// socket that is root's alone, and where none serves by itself.
//
// testdata/commands.json pins every command's name, flags and output, for
// whoever builds on them.
package operator

import (
	"bufio"
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/identity"
	"github.com/cyfrworks/cyfr/enterprise/internal/locusdir"
	"github.com/cyfrworks/cyfr/enterprise/internal/transfer"
)

// The exits a command has.
const (
	Done    = 0
	NotDone = 1
	Misused = 64
)

// DefaultRoot is the hosting root where nobody names another.
const DefaultRoot = "/var/lib/cyfr-hostd"

// Command is one thing an operator asks for.
type Command struct {
	// Do is its name, of two words.
	Do string `json:"do"`
	// Host is the name of a new home.
	Host string `json:"host,omitempty"`
	// Homes are the homes it is of, each by its id or by its hostname, as it
	// was typed.
	Homes []string `json:"homes,omitempty"`
	// JSON is an answer for a program to read.
	JSON bool `json:"json,omitempty"`
	// OnDisk is of what is on the disk, whatever hostd.db says or whether it reads.
	OnDisk bool `json:"on_disk,omitempty"`
	// Stays is of where nothing of a backup is put, since another node has the home, and Ours and Theirs the word of
	// the operator on whose homes are of which hostd.db does not say it, by their ids.
	Stays  bool     `json:"stays,omitempty"`
	Ours   []string `json:"ours,omitempty"`
	Theirs []string `json:"theirs,omitempty"`
	// Null is an answer of paths alone, each ended by a NUL: whatever a path has in it, a
	// shell hands it on whole.
	Null bool `json:"null,omitempty"`
	// Yes is the word of whoever has a home deleted, or taken from another node, that
	// it is meant, and Confirm the hostname they typed for it when they were asked.
	Yes     bool   `json:"yes,omitempty"`
	Confirm string `json:"confirm,omitempty"`
	// Last is the second word of whoever has a home removed whose keyring may be the last that opens it.
	Last bool `json:"last_keyring,omitempty"`
	// Node is the id of another node of the hosting group, and Key the one that it
	// is known by.
	Node string `json:"node,omitempty"`
	Key  string `json:"key,omitempty"`
	// Home is the id of a home that is another node's.
	Home string `json:"home,omitempty"`
	// At is where that node is asked, a host and a port, or empty where nobody says.
	At string `json:"at,omitempty"`
	// Transfer is the id of a home's way from one node to another.
	Transfer string `json:"transfer,omitempty"`
	// Without is the word that what a home's programs keep may be left behind.
	Without bool `json:"without_programs,omitempty"`
}

// command is one there is: how it is typed, what follows it, and what it
// does, in a line and in full.
type command struct {
	name, typed string
	// least and most are how many homes follow it, and names what does where that
	// is no home: a node, its key or a transfer.
	least, most int
	names       []string
	// to is whether it is of a node that a home goes to or that stands by for it, and
	// leaves whether something of the home may be left behind by that.
	to, leaves bool
	// way is whether it may be said where the node is asked, and found whether it may be of
	// what is on the disk.
	way, found bool
	// address is a new home's, asked an answer for a program, and sure the
	// word that a home is to be deleted. takes is whether it may take a home from
	// another node, for which the same word is asked where it comes to that.
	address, asked, sure, takes bool
	// changes is whether it does anything to a home, or to whom this node trusts,
	// which is written down by whoever does it.
	changes    bool
	does, more string
	// first is what an operator is told before it is done.
	first string
}

const every = 1 << 30

var all = []command{
	{
		name: "home create", typed: "home create --address https://NAME", address: true, changes: true,
		does: "make a home, and print its id and a link that sets it up",
		more: `Makes a new home at the name, closed, and prints its id (CYFR_HOME_ID=) and
a link that sets it up (CYFR_SETUP_LINK=). Whoever opens the link first is the
home's first person and administers it: give it to them alone.

NAME is the hostname the home is reached at, in lower case, with no port and
no path after it. It has a dot in it, is no IP address, and is neither
localhost nor under it. No two homes have one name.`,
	},
	{
		name: "home setup-link", typed: "home setup-link HOME", least: 1, most: 1, changes: true,
		does: "print a new link that sets the home up; whoever opens it administers the home",
		more: `Prints a new link that sets the home up (CYFR_SETUP_LINK=). With it the
link before is void. Whoever opens the link administers the home, also where
the home has people already: it is printed once and kept nowhere, so give it
to them alone.

The home is closed while the link is made, and opens again as it is asked
for. A home whose restore was declared opens once before its link is made,
which takes a cyfr-hostd that serves the homes: start it first. A barred home
has no link: ` + "`node unbar`" + ` ends that.`,
	},
	{
		name: "home open", typed: "home open HOME", least: 1, most: 1, changes: true,
		does: "open the home, whatever closed it, unless it is barred",
		more: `Opens the home and answers once it is open, whatever it ended with before.
A home that is reported, which stays shut after a fault until its operator
has seen to it, is released by this. Where the home does not open, why is
said. It takes a cyfr-hostd that serves the homes.

A barred home is not opened: ` + "`node unbar`" + ` ends that.`,
	},
	{
		name: "home close", typed: "home close HOME", least: 1, most: 1, changes: true,
		does: "close the home until it is asked for or due",
		more: `Drains the home and answers once no process of it is left. The next request
for its name opens it again, and so does work of its own that is due: ` + "`home list`" + `
shows when.`,
	},
	{
		name: "home replicate", typed: "home replicate HOME", least: 1, most: 1, changes: true,
		does: "keep the home in object storage as well, from now on",
		more: `Keeps the home in the object storage that serve --replica-bucket names, as
well as on this machine, and answers once a whole copy of it is there. From
then on what the home commits is sent there within a second or so, and the
home is claimed there: only the node that the claim names opens it.

A home that cannot reach the storage for 15 seconds stops, and opens again once
it can: another node might have it by then. A node that takes a home over has
all but what was committed in those last seconds.

Whoever can read the bucket reads all of the home but the secrets in its
vault, which its teller alone opens. What is erased from the home is gone from
the bucket within eight days or so.

The home is closed for this once, and goes on while it is copied. Interrupted,
the copy goes on by itself. It takes a cyfr-hostd that serves the homes.`,
	},
	{
		name: "home transfer", typed: "home transfer HOME --to NODE [--without-programs]", least: 1, most: 1, to: true, leaves: true, changes: true,
		does: "have the home go to another node of the hosting group",
		more: `Has the home go to another node, with all it has but what its programs keep on
this machine, and prints the transfer's id (CYFR_TRANSFER_ID=) once that is
written down. It goes on by itself from there, also after either node was
started again: ` + "`transfer list`" + ` says how far it is, and what it waits for.

NODE is the other node's id. Each of the two nodes has to trust the other
(` + "`node trust`" + `) and to be started with the same --replica-bucket, and the home has
to be kept there (` + "`home replicate`" + `).

The home is closed once the other node has a place for it, and answers nobody
until it is open there: for as long as its files take to get there. From then on
its name has to lead to the other node, in your DNS or your proxy. What is here
of it is deleted.

Files that the home's programs keep, and what they signed in with, do not go
with it, and are deleted here. A home that has any is not sent before
--without-programs says that this is meant.

` + "`transfer abandon`" + ` takes it back until the home was handed over. It takes a
cyfr-hostd that serves the homes, on both nodes.`,
	},
	{
		name: "home remove", typed: "home remove HOME [--yes [--last-keyring]]", least: 1, most: 1, sure: true, changes: true,
		does: "delete the home and all it has",
		more: `Deletes the home with all it has: its folders, what its programs kept, what
object storage has of it, its users and its certificate. Nothing but a snapshot brings it back. A home that
is open is closed for it first.

What its programs kept on other nodes, which it was placed on, is deleted there first,
then what object storage has, then what they kept here. Where one of those nodes is not
trusted, does not answer or refuses, that node is named, and where object storage does
not, that is said: the rest of the home stays, removed, until this is typed again. A node
that knows the home by the word of another one, which was lost before it could sign the
home over, refuses until ` + "`node rebind`" + ` is typed there.

At a terminal it asks for the home's hostname before anything is deleted.
--yes is that answer where a program asks, and without either nothing is
removed. It prints the id and the hostname of the home it removed.

A home whose keyring came here by an import that was cut off is told as one that does not
open, and that keyring may be the last that opens it. So its hostname is asked for once more,
with what goes, before it is removed. --last-keyring is that answer where a program asks.
` + "`node unbar`" + ` does the import again first, and has the home open, where that can be.

A barred home is removed as any other is: that is the way out where its files are lost,
and no other home waits for it any more. What it keeps here stays, where hostd.db was
put back and the home is another node's by now: that may be the other node's since.

A home that is on its way to another node or from one is not removed: ` + "`transfer list`" + `
says which. Once it has been open on the other, by its claim, that node is asked whether
it has the home, and waited for. If it says so, only what is here of the home is deleted,
and that node is named. If it says that it does not, or nothing within 15 seconds, nothing
is deleted, since what is here may be the last of the home. A node that does not trust
this one says nothing before ` + "`node trust`" + ` is typed there.

Nor is a home removed that a node stands by for: ` + "`standby clear`" + ` ends that.`,
	},
	{
		name: "home list", typed: "home list [--json]", asked: true,
		does: "print every home, its state, its size and when it wakes next",
		more: `Prints every home by its hostname: its id, its state, what its folders hold
on the disk, and when it wakes next.

STATE is closed, waking, open, draining, barred (held for a restore), moving
(on its way from one node to another: ` + "`transfer list`" + ` says how far it is),
standby (another node's, which this one stands by for: ` + "`standby list`" + ` says how
that is), or removed (not all of it is gone yet: ` + "`home remove`" + ` takes the rest
away, and where a transfer or a standby is not over that does, by itself).
"reported" beside it is a home that ended in a way its operator has to see
to: it stays shut for everybody until ` + "`home open`" + ` releases it.

NEXT WAKE is when the home opens by itself for work of its own that is due
then, as a schedule is, and "-" where nothing is due.

--json prints the same for a program: id, host, state, reported, disk_bytes
(null where that cannot be had, and the reason as disk_why), and next_wake in
Unix milliseconds or null.`,
	},
	{
		name: "node status", typed: "node status [--json]", asked: true,
		does: "print whether a cyfr-hostd serves, the homes by state and whether the account directory answers",
		more: `Prints whether a cyfr-hostd serves the homes or none does, how many homes
are in each state, whether the account directory answers, and how many
requests came for a hostname that no home has.

The account directory is asked by cyfr-hostd itself as it starts and every
minute after, with nothing of any home. While it does not answer, no home
learns anything new of an account: nobody is set up, nobody signs in whom
their home does not know yet, and who it knows is let in only for as long as
it believes what it read last. A node that serves nobody does not ask.

The requests for an unknown hostname are counted since cyfr-hostd began to
serve, and which names they asked for is kept nowhere. A count that grows
fast is a proxy or a name that leads here by mistake.

--json prints the same for a program.`,
	},
	{
		name: "node stop", typed: "node stop",
		does: "close every home and end the cyfr-hostd that serves them",
		more: `Closes every home, ends the cyfr-hostd that serves them and answers once it
is gone. Where none serves it says so, and changes nothing.`,
	},
	{
		name: "node bar", typed: "node bar HOME [HOME ...]", least: 1, most: every, changes: true,
		does: "hold these homes, whose files are to be put back",
		more: `Closes the homes and holds each for a restore of its files from a snapshot, while
the others go on. Nobody opens a barred home, and it has no setup link. Put back the
folders of those homes, and not hostd.db.

The way out is ` + "`node unbar`" + `, which declares a restore. Where a home's files are lost that
cannot be, and ` + "`home remove`" + ` takes it away instead. A declared restore signs
every person of the home out, and suspends their credentials, paired chats,
schedules, webhooks and feeds until each person turns them on again. Bar a
home only to restore it.

To restore the whole machine nothing is barred first: whichever cyfr-hostd or
command opens a hostd.db that was put back finds that out, says so, and holds every home
and the trust in every other node.`,
	},
	{
		name: "node unbar", typed: "node unbar [HOME ...]", most: every, changes: true,
		does: "declare the restore of every home that is held, or of these: it signs everybody out",
		more: `Declares that each home that is held, or each one named, was restored, and lets
it be opened again. It prints the restore's id for each
(CYFR_RESTORE_ID=home:restore), and last how many were declared
(CYFR_RESTORE_DECLARED=). Where there are homes and nothing is held, it fails.

The object storage is asked first whose each home is by now, also one that was put
there only since the backup, and has to answer. One that is another node's is not
declared and does not open here, and is named. That node is asked whether it has it, at
once or as cyfr-hostd is started again: ` + "`transfer list`" + ` says what it waits for, and how
the home opens here again. Named by itself a home that is closed is asked for too.

A home that is this node's, and that nothing here opens, stays barred, and is named with
what leads out of that. It holds up no other. Nor does one whose restore cannot be
declared for a reason of its own: the others are, and that one is named, and waits.

If what opens the home came from another node, and its import here was cut off, that is done
again first, by what is beside the teller's folder. Where that is not there the home stays
barred, and what is missing is named. If the home has no file here, none is declared: it
opens by what object storage has, which is later than any backup, and is named.

Held are the homes that ` + "`node bar`" + ` barred, and every home of a hostd.db that was
put back, one too that was on its way to another node: it is on it still, and this
is run if it stays. Held too is the trust in every node that such a hostd.db names: one
of them may have been trusted no more since the backup. ` + "`node list`" + ` shows them, and
` + "`node untrust`" + ` takes one out. With no home named, this has the others be trusted again once
every home is declared, and names them.

Before all of that no home is made, and no other node has to do with this one's. A
cyfr-hostd that started before has to be started again for it.

A declared restore is run as the home opens next. It signs every person out,
ends their devices, shares, invitations and setup links, and suspends every
credential, paired chat, schedule, webhook and feed until its person turns
it on again. That is so whether or not the home's files were changed while it
was barred, which cyfr-hostd cannot know.`,
	},
	{
		name: "node parts", typed: "node parts [--on-disk [--stays] [--ours ID,ID] [--theirs ID,ID]] [--null | --json]", asked: true, found: true,
		does: "print the paths a snapshot is made of, once nothing serves the homes",
		more: `Prints the paths a snapshot of the node is made of: hostd.db and, for each
home, its folder, its teller's, and what its programs kept. Beside a teller's folder there is a
bundle where an import into it is not over: that goes on by both. It answers only
while no cyfr-hostd serves the homes and none of it can change: ` + "`node stop`" + `
first.

--on-disk is for deleting what is here before a snapshot is put back. It goes by what is
on the disk, so it answers where hostd.db is damaged or gone too. It prints what is
beside hostd.db and beside each home's folders as well, and "-" for each hostname. It is
no list for a snapshot.

What programs keep is in that list only for this node's own homes. Programs of another
node's home may run here too, and hostd.db alone says whose a home is. Where it does not
say that, the command prints no list: it names each such folder, and asks. --ours answers
for homes that are this node's, whose folders go into the list, and --theirs for another
node's, whose folders stay.

--stays prints, each on a line, where programs of other nodes' homes keep something, or
may: no snapshot is to be put there. It asks of the homes of the snapshot too, so type it
in the folder that the snapshot is in. Type --ours and --theirs there as well.

--null prints the paths alone, each ended by a NUL, as xargs -0 reads them. A path may have a
space in it, so nothing else is to be cut into words. --json prints the same for a program.`,
	},
	{
		name: "node identity", typed: "node identity",
		does: "print this node's id and its key, by which another node trusts it",
		more: `Prints what the other nodes of the hosting group know this node by: its id
(CYFR_NODE_ID=) and its public key (CYFR_NODE_KEY=). Neither is a secret. Type
both after ` + "`cyfr-hostd node trust`" + ` at a node that is to trust this one, and take
them there by a way that nobody else writes to: whoever is trusted by a key
sends homes to that node and is sent its own.

The key is made once and is this machine's alone. A copy of hostd.db, as a
snapshot has one, is not this node.`,
	},
	{
		name: "node trust", typed: "node trust NODE KEY [--at HOST:PORT]", names: []string{"NODE", "KEY"}, way: true, changes: true,
		does: "trust another node of the hosting group, by its id and its key",
		more: `Has this node trust another one: it takes homes from that node, and sends homes
to it where you say so. Whoever runs that node can read all that such a home has,
the keys of its vault too. Where either of the two runs virtual machines
(serve --kvm-listen), the other may have those of its homes' people run there.

NODE and KEY are what ` + "`cyfr-hostd node identity`" + ` prints on that node. The id is
worked out of the key, so one that was typed wrong is refused. What a node is
trusted by never changes, whatever it says of itself.

--at is where that node is asked for room if it runs virtual machines: what it was
started with as --kvm-listen, as this machine reaches it. Whoever answers there is
heeded only by that key. Typed again with another, it is asked there from then on.`,
	},
	{
		name: "node untrust", typed: "node untrust NODE", names: []string{"NODE"}, changes: true,
		does: "trust another node no more",
		more: `Has this node heed nothing that the other one says from now on, and send no home
to it. It is refused while a home is on its way between the two, which ` + "`transfer list`" + `
says, and while one stands by for a home of the other's: ` + "`standby list`" + ` says which.
One that is held for a restore goes all the same: no home goes to it by what was under way
then, it stands by for none, and one that it was handed is gone from here by its claim.

What runs here of that node's homes ends within seconds, and what runs there of this
one's is that node's to end: type it there too. The disks that are kept stay. Those that
are here by that node's word are nobody's from then on, whatever it signed: each home that
has some is named, and ` + "`node rebind`" + ` says whose they are.

If homes of this node's were placed there, have that node drained first, and type
` + "`node drained`" + ` with its id here too. Otherwise such a home cannot be removed while the
node is not trusted, since nobody says that what it keeps there is deleted.`,
	},
	{
		name: "node rebind", typed: "node rebind HOME-ID NODE", names: []string{"HOME-ID", "NODE"}, changes: true,
		does: "have a home that keeps something here be another node's to place here",
		more: `Has a home of another node, whose virtual machines run here or did, be placed here
by the word of NODE from now on, and by no other's. What the home keeps here stays, and
is what it has as that node places it here next.

A node that had a home signs it over to the next one, which shows that here by itself. Type
this where it cannot: the node that had the home was lost before it signed, or is not
trusted here any more, or something is kept here and nothing says whose it is. Until then
the home is not placed here, does not come here and is not stood by for. It is typed on the
node that keeps the disks.

HOME-ID is the home's id, as ` + "`cyfr-hostd home list`" + ` prints it on NODE. This node has
to trust NODE (` + "`node trust`" + `), and whoever runs that one can reach all that the home keeps
here by this: be sure that it has the home. A home that is this node's own is refused, and
so is one of which nothing is here. One that this node stands by for, or that is on its way
here, is that node's which has it, and is made no other's before that is over.

If the home is known here by the old node's word still, all that it runs here ends
first, which takes a few seconds. Nothing that the old node says of it is heeded after, and
nothing that it said before is in the way of NODE.

Typed with the node that places the home here already it changes nothing. The one exception
is where that node says to type it: what it says of the home is numbered, no number is left
after the last, and this has it begin anew.`,
	},
	{
		name: "node list", typed: "node list [--json]", asked: true,
		does: "print the nodes that this one trusts, and the room that each has",
		more: `Prints every node of the hosting group that this one trusts: its id, the key it
is known by, where it is asked, and what it said last of itself, if it has said
anything.

STATE is ready, draining (nothing new comes to it) or offline, which is also one that
has said nothing. It is held where hostd.db was put back: the node is not trusted before
` + "`node unbar`" + `. MEMORY is how much was left there for all homes together, of which one
gets half of what the node has at the most. RUN and ASLEEP are how many virtual
machines there are, and DISKS how many it keeps. HEARD is how long ago it was asked
for that, by this machine's own clock: every 5 seconds by a cyfr-hostd that was started
with --place, and no home is placed on a node that was not heard for 15.

--json prints the same for a program: id, public_key, at, held, state, kvm, capacity_bytes,
available_bytes, reserved_bytes, cpu_capacity, active_vms, hibernated_vms,
hibernated_bytes, kept_disks, disk_free_bytes, reported_at in Unix milliseconds or
null, by the node's own clock, and heard_ms or null.`,
	},
	{
		name: "node drain", typed: "node drain", changes: true,
		does: "have nothing new come to this node, which runs virtual machines",
		more: `Has this node, which runs virtual machines for the group, get none that is new, also
after it was started again, until ` + "`node undrain`" + `. A person whose disk is here may go on
working with it: that is until their work is elsewhere or removed.

It is typed on the node itself: no other node has a say in it. ` + "`node drained`" + ` says
when the machine may be taken away.`,
	},
	{
		name: "node undrain", typed: "node undrain", changes: true,
		does: "have this node be as any other again, once it was drained",
		more: `Has this node be given homes to run virtual machines for again. A home of its own
that opened meanwhile has its Locus once it opens next.`,
	},
	{
		name: "node drained", typed: "node drained NODE", names: []string{"NODE"}, changes: true,
		does: "say whether a node is rid of all it had, before its machine is taken away",
		more: `Prints the node's id (CYFR_NODE_DRAINED=) if the node says that it is drained and that
nothing of any home is left on it, signed by the key that it is trusted by. It fails
for any other, and says what is left.

Typed on the node itself, with its own id, it has the node be drained if it drains
and is empty: no virtual machine runs there or sleeps, no disk is kept, no room is
promised, and no home of that node's own is open. It takes a few seconds, in which it
waits for its Locus to end what it had. From then on no home has anything there, of
that node or another, until ` + "`node undrain`" + `.

Typed on another node that trusts it, once that was done, it asks for the same word
and changes nothing there. Take a machine out of the group only after this printed its
id, and ask again right before if it was long ago.

The Locus on that machine has to run each time: how many virtual machines there are is
known by it alone. Stop it once this is done.`,
	},
	{
		name: "transfer list", typed: "transfer list [--json]", asked: true,
		does: "print the homes that go from one node to another, and how far each is",
		more: `Prints every transfer of a home from this node or to it, the oldest first, those
that are over too.

STATE is preparing (the other node makes a place for the home, which serves here
still), draining and shipped (the home is closed, and what it has is sent),
handed_off (it is the other node's, and there is no way back), claimed (the other
node has it), routed (it is open there), done, or abandoned.

WHY is what a transfer waits for that does not go on, or why it was given up. It
is known to the cyfr-hostd that serves, for as long as it does.

--json prints the same for a program: id, home, host, from, to, state, started_at
in Unix milliseconds, and why.`,
	},
	{
		name: "transfer abandon", typed: "transfer abandon TRANSFER [--yes]", names: []string{"TRANSFER"}, takes: true, changes: true,
		does: "have a home stay that was to go to another node",
		more: `Has nothing come of a transfer: the home is the node's that it was to leave, closed
until it is asked for, and the other one deletes what it made for it. It is typed on
either of the two.

On the node that the home was to leave it has the home back, once that was handed over,
only from a node that says that it does not have it, or that is gone for good. It waits
until the home's claim has stood still for 20 seconds, so that nobody is at work on the
home, and takes it then: the home opens here again by what object storage has of it. The
other machine must not come back with this home. Where it does, the home stays shut
there. If that node says meanwhile that the home is there, nothing is taken. And if the
claim does not stand still, somebody is at work on the home: what is here of it is
barred, and ` + "`home remove`" + ` takes it away.

A node that says nothing may be well, with the home closed, and trust this one no more.
So before the home is taken from it a terminal asks for the home's hostname. --yes is
that answer where a program asks, and without either nothing is done. Where the home is
there, ` + "`node trust`" + ` there has that node say so, and what is here is deleted then.

The same is asked where this node was put back to before it had what opens the home, and
has handed it on since: the other node opens it by what was sent, and this one cannot. It
is for where that machine is gone for good. The home is barred here then: a later backup
may have what opens it, and ` + "`home remove`" + ` takes it away.

On the node that the home was to come to, once it was handed over, the other node is asked
first whether it has the home still. If it does, it has it back. If it says that it does
not, nothing is done: what was sent here may be the last that opens the home, which stays here. If it says nothing within 15 seconds, the hostname or --yes is asked for in
the same way. What is given up by that is said before: the home is barred here, and opens
nowhere if the other node has nothing of it either.

` + "`transfer list`" + ` says what a transfer waits for. A home that the other node took over, or
that went there long ago, has a transfer by itself where that node says that it has
nothing of it, and by ` + "`node unbar`" + ` with its name where that node is gone.

On the node that the home was to come to it is refused once the home was claimed there.
Before that the home is given back, and what was made of it here is deleted.

Where hostd.db was put back, and nothing says whose the home is, this ends the
transfer: the home is this node's if its claim names this one, and is barred until
` + "`node unbar`" + ` declares its restore. Else ` + "`home remove`" + ` takes away what is here of it.
What becomes of the home is printed.

TRANSFER is the transfer's id, as ` + "`home transfer`" + ` and ` + "`transfer list`" + ` print it. It
takes a cyfr-hostd that serves the homes, and object storage that answers. It is done
while a restore is under way too: the home is held as before then, or, where it was
handed over, waited for no more.`,
	},
	{
		name: "standby set", typed: "standby set HOME --to NODE", least: 1, most: 1, to: true, changes: true,
		does: "have another node stand by for the home, so that it may take it over",
		more: `Has another node of the hosting group stand by for the home, and answers once the
home's claim in the object storage names that node. From then on what the home's
teller keeps is sent there, sealed, each time that it changes: that node can take
the home over where this one fails, with all but what the home committed in the
last seconds. Files that the home's programs keep on this machine, and what they
signed in with, are not sent.

NODE is the other node's id. Each of the two nodes has to trust the other
(` + "`node trust`" + `) and to be started with the same --replica-bucket, and the home has
to be kept there (` + "`home replicate`" + `). A home has one node that stands by for it.

The home is closed for this once, and opens again as it is asked for. Whoever runs
the other node can read all that the home has by this, the keys of its vault too.
It takes a cyfr-hostd that serves the homes.

No node takes a home over by itself: ` + "`standby takeover`" + ` is typed there.`,
	},
	{
		name: "standby clear", typed: "standby clear HOME", least: 1, most: 1, changes: true,
		first: "the node that stands by for the home %s deletes its copy by this, the home's keys too, once the home's own node has said that it has them. If that node is lost or put back before the copy is deleted, nothing opens the home any more",
		does:  "have no node stand by for the home any more",
		more: `Has no node stand by for the home any more, and answers once the home's claim says
so: from then on no other node can take it over. The other node deletes what was made
of the home there, the home's keys too, once it hears of it: also where it is off now, or
is trusted here no more by then. That may be the last copy, if this machine is lost or
put back before it is deleted there. The home is closed for this once. It waits 15
seconds for that copy to go, and says what is there still where it has not, and what is
to be typed there. ` + "`standby list`" + ` says so until it has gone, or until ` + "`node untrust`" + ` of
that machine, as where it is gone for good.

Typed on the node that stands by it does the same from there, once the home's own node
has said that it has the home and what opens it, and that node clears the home's claim.
Where it does not say so within 15 seconds, or this node was put back and does not hear
it, nothing is deleted: the home is barred, and the answer says why, and what leads out
of that. It is refused there while a takeover that began may still come to something.
Where not all of it can be deleted it goes on by itself, also once cyfr-hostd is
started again.

What the home's programs keep on the node that stands by is the home's, which was
placed there: it stays, and goes with the home.

It takes a cyfr-hostd that serves the homes, and object storage that answers. It is done
while a restore is under way too. Where the files of the home are lost here, have the
other node take it over first: this is over by that then, and ` + "`home remove`" + ` takes away
what is here. Typed on the node that stands by, for a home that this one took over
before hostd.db was put back, it has the home be this node's, and barred.`,
	},
	{
		name: "standby list", typed: "standby list [--json]", asked: true,
		does: "print which node stands by for which home, and whether it could take it over",
		more: `Prints every home of this node that another stands by for, and every one of
another node that this one does, the oldest first, those that are over too.

STATE is, on the node that has the home, naming (its claim does not name the other
node yet), named (it does), or clearing (it names it still). On the node that
stands by it is standing, or taking from when a takeover began until the home is
open there: ` + "`standby takeover`" + ` again goes on with one that failed. It is leaving
while that node takes away what it made for a home that it stands by for no more.
Afterwards it is taken (that node took the home over) or cleared.

KEYS is whether the node that stands by has what the home's teller keeps: current,
behind (what that keeps is another by now), or none. UNCHANGED is how long the
home's claim has stood as it is, on the node that stands by, by its own clock: one
that is at work changes it every few seconds.

WHY is what it waits for, or why it is over. It is known to the cyfr-hostd that
serves, for as long as it does.

--json prints the same for a program: home, host, primary, standby, state, keys,
unchanged_ms, started_at in Unix milliseconds, and why.`,
	},
	{
		name: "standby takeover", typed: "standby takeover HOME", least: 1, most: 1, changes: true,
		does: "take a home over that this node stands by for, whose own node is silent",
		more: `Has the home be this node's, and answers once it is open here. It is typed on the
node that stands by, once the other one is lost. A home that this node took over
before hostd.db was put back is opened again by it: its claim names this node then.

It is done only while the home's claim names this node, and has stood unchanged for
20 seconds by this node's own clock: the other one has stopped the home by then,
whatever it is at. That is counted anew each time cyfr-hostd is started. And only
with what the home's teller kept last: where that has not come here, or may not
have, nothing is done. Why is said each time, and nothing is changed by asking.

Nor is the home opened with less than its own node knew it to have: where something
was taken away in it that its copy in the object storage lacks, it is refused with
78 and stays the other node's. That is so where the other node was lost in the
second after. Start it again: it has all of it, and sends it.

What the home committed in the last seconds, and 15 at the most, is lost where the
other node had not sent it yet, and so is what the home's programs kept there. That
node never opens the home again: it is told that the home is another's, and
` + "`home remove`" + ` takes away what it has there. The home's name has to lead here from
then on, in your DNS or your proxy.`,
	},
}

// commands are those there are, by name.
var commands = func() map[string]command {
	named := make(map[string]command, len(all))
	for _, one := range all {
		named[one.name] = one
	}
	return named
}()

// others are what is typed with one word, which this package does none of.
var others = [][2]string{
	{"serve --directory URL [...]", "serve the homes: `cyfr-hostd serve --help` says how"},
	{"version", "print which cyfr-hostd this is"},
	{"help [COMMAND]", "print this, or what one command does"},
}

// What a text of help ends with: how a home is named, where the command is
// of one, and the option that every command has.
const (
	namedBy = "HOME is a home's id, or its hostname.\n"
	rootIs  = "--root FOLDER is the folder of hostd.db and of the homes (default " + DefaultRoot + ").\n"
)

// Usage is what there is to type.
var Usage = func() string {
	var text strings.Builder
	text.WriteString("usage: cyfr-hostd <command> [--root FOLDER]\n")
	line := func(typed, does string) { fmt.Fprintf(&text, "  %-36s %s\n", typed, does) }
	group := ""
	for _, one := range all {
		if of, _, _ := strings.Cut(one.name, " "); of != group {
			group = of
			text.WriteString("\n")
		}
		line(one.typed, one.does)
	}
	text.WriteString("\n")
	for _, other := range others {
		line(other[0], other[1])
	}
	text.WriteString("\n" + namedBy + rootIs + "`cyfr-hostd COMMAND --help` says more of one command.\n")
	return text.String()
}()

// usage is how the command is typed, with the option that each has.
func (c command) usage() string { return c.typed + " [--root FOLDER]" }

// help is what is said of one command.
func (c command) help() Help {
	ends := rootIs
	if c.most > 0 {
		ends = namedBy + rootIs
	}
	return Help("usage: cyfr-hostd " + c.usage() + "\n\n" + c.more + "\n\n" + ends)
}

// version is what is said of the one command that is of no home.
const version = Help(`usage: cyfr-hostd version

Prints which cyfr-hostd this is, in one line: the release it is of, or that
it is of none, the commit where the build knows it, and the Go and the system
it was built by and for. It reads nothing of the homes, and anybody may ask.
`)

// ErrVersion is what was typed where it asks which cyfr-hostd this is, which
// the program itself knows.
var ErrVersion = errors.New("which cyfr-hostd this is, is asked")

// which is `version` as it was typed: the question, what is said of it, or a
// mistake.
func which(after []string) error {
	switch {
	case len(after) == 0:
		return ErrVersion
	case len(after) == 1 && isHelp(after[0]):
		return version
	}
	return &misuse{"`version` is followed by nothing", "version"}
}

// follows are the second words there are after a first, as they are listed.
func follows(group string) (words []string) {
	for _, one := range all {
		if of, word, _ := strings.Cut(one.name, " "); of == group {
			words = append(words, word)
		}
	}
	return words
}

// groupHelp is what is said of the commands that begin with one word.
func groupHelp(group string) Help {
	var text strings.Builder
	ends := rootIs
	text.WriteString("usage: cyfr-hostd " + group + " <" + strings.Join(follows(group), "|") + "> [--root FOLDER]\n\n")
	for _, one := range all {
		if strings.HasPrefix(one.name, group+" ") {
			fmt.Fprintf(&text, "  %-36s %s\n", one.typed, one.does)
			if one.most > 0 {
				ends = namedBy + rootIs
			}
		}
	}
	text.WriteString("\n" + ends + "`cyfr-hostd " + group + " COMMAND --help` says more of one command.\n")
	return Help(text.String())
}

// Help is what was asked for in the place of a command: the text that says
// how one command is typed and what it does, or all of them. It is that text
// however it is printed.
type Help string

func (h Help) Error() string { return string(h) }

// misuse is what was typed that is no command, and how the command it was
// meant for is typed, where it was meant for one.
type misuse struct{ why, usage string }

func (m *misuse) Error() string { return m.why }

// ErrNotMeant is of a home that is not deleted, since whoever was asked for
// its hostname did not type one to the end of its line.
var ErrNotMeant = errors.New("nothing is removed")

// errNotDone is the same of a transfer that is not ended.
var errNotDone = errors.New("nothing is done")

// Changes is whether the command does anything to a home, which is written
// down where it is done.
func (c Command) Changes() bool { return commands[c.Do].changes }

// isHelp is whether the word asks what there is to type.
func isHelp(word string) bool { return slices.Contains([]string{"--help", "-help", "-h"}, word) }

// Read is the command that was typed, and the hosting root it is of. It is a
// Help where that is what was asked for.
func Read(args []string) (c Command, root string, err error) {
	if len(args) == 0 {
		return c, "", &misuse{why: "nothing is asked for"}
	}
	if args[0] == "help" || isHelp(args[0]) {
		return c, "", asked(args[1:])
	}
	if args[0] == "version" || args[0] == "--version" {
		return c, "", which(args[1:])
	}
	if len(follows(args[0])) == 0 {
		return c, "", &misuse{why: fmt.Sprintf("there is no command %q", args[0])}
	}
	if len(args) == 1 {
		return c, "", &misuse{why: fmt.Sprintf("`%s` is followed by one of %s", args[0], strings.Join(follows(args[0]), ", "))}
	}
	if isHelp(args[1]) {
		return c, "", groupHelp(args[0])
	}
	c.Do = args[0] + " " + args[1]
	about, known := commands[c.Do]
	if !known {
		return c, "", &misuse{why: fmt.Sprintf("there is no command %q: `%s` is followed by one of %s", c.Do, args[0], strings.Join(follows(args[0]), ", "))}
	}
	if slices.ContainsFunc(args[2:], isHelp) {
		return c, "", about.help()
	}
	wrong := func(why error) (Command, string, error) { return c, "", &misuse{Dashes(why).Error(), about.usage()} }
	flags := flag.NewFlagSet(c.Do, flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	flags.StringVar(&root, "root", DefaultRoot, "")
	var address string
	if about.address {
		flags.StringVar(&address, "address", "", "")
	}
	if about.asked {
		flags.BoolVar(&c.JSON, "json", false, "")
	}
	if about.found {
		flags.BoolVar(&c.OnDisk, "on-disk", false, "")
		flags.BoolVar(&c.Null, "null", false, "")
		flags.BoolVar(&c.Stays, "stays", false, "")
		for name, ids := range map[string]*[]string{"ours": &c.Ours, "theirs": &c.Theirs} {
			flags.Func(name, "", func(typed string) error {
				*ids = append(*ids, strings.Split(typed, ",")...)
				return nil
			})
		}
	}
	if about.sure || about.takes {
		flags.BoolVar(&c.Yes, "yes", false, "")
	}
	if about.sure {
		flags.BoolVar(&c.Last, "last-keyring", false, "")
	}
	if about.to {
		flags.StringVar(&c.Node, "to", "", "")
	}
	if about.way {
		flags.StringVar(&c.At, "at", "", "")
	}
	if about.leaves {
		flags.BoolVar(&c.Without, "without-programs", false, "")
	}
	var words []string
	// A flag may come before a home and after it.
	for rest := args[2:]; ; {
		if err := flags.Parse(rest); err != nil {
			return wrong(err)
		}
		if rest = flags.Args(); len(rest) == 0 {
			break
		}
		words, rest = append(words, rest[0]), rest[1:]
		if len(rest) == 0 {
			break
		}
	}
	if len(about.names) == 0 {
		c.Homes = words
	} else if len(words) != len(about.names) {
		return wrong(fmt.Errorf("`%s` is followed by %s, and by nothing else", c.Do, strings.Join(about.names, " and ")))
	}
	for i, name := range about.names {
		*map[string]*string{"HOME-ID": &c.Home, "NODE": &c.Node, "KEY": &c.Key, "TRANSFER": &c.Transfer}[name] = words[i]
	}
	if about.address {
		if c.Host, err = hostOf(address); err != nil {
			return wrong(err)
		}
	}
	if err := c.check(); err != nil {
		return wrong(err)
	}
	if !filepath.IsAbs(root) {
		return wrong(errors.New("--root is a path from the root"))
	}
	return c, filepath.Clean(root), nil
}

// asked is what `help` is answered with, whatever follows it: all there is
// to type, what one command does, or that there is no such command.
func asked(of []string) error {
	switch {
	case len(of) == 0:
		return Help(Usage)
	case len(of) == 1 && len(follows(of[0])) > 0:
		return groupHelp(of[0])
	case len(of) == 1 && of[0] == "version":
		return version
	}
	if about, known := commands[strings.Join(of, " ")]; known {
		return about.help()
	}
	return &misuse{why: fmt.Sprintf("there is no command %q", strings.Join(of, " "))}
}

// What the flag package says of an option that was typed wrong, which names
// it with one dash.
var (
	unknown  = regexp.MustCompile(`^flag provided but not defined: -(.+)$`)
	unvalued = regexp.MustCompile(`^flag needs an argument: -(.+)$`)
	misread  = regexp.MustCompile(`^invalid (?:boolean )?value (".*") for (?:flag )?-([a-z-]+): (.*)$`)
)

// Dashes is what the flag package says of an option that was typed wrong, in
// this program's words, and with the option spelled as the help spells it:
// with two dashes.
func Dashes(why error) error {
	said := why.Error()
	said = unknown.ReplaceAllString(said, "there is no option --$1 here")
	said = unvalued.ReplaceAllString(said, "--$1 is followed by its value")
	said = misread.ReplaceAllString(said, "--$2 is not $1: $3")
	return errors.New(said)
}

// check fails unless it is a command there is, of as many homes as that is
// of, whoever has sent it.
func (c Command) check() error {
	about, known := commands[c.Do]
	if !known {
		return fmt.Errorf("there is no command %q", c.Do)
	}
	if len(c.Homes) < about.least || len(c.Homes) > about.most {
		of := "no home"
		if about.least == 1 {
			of = "one home, by its id or its hostname"
		}
		if about.most > 1 {
			of = "one home or more, each by its id or its hostname"
		}
		return fmt.Errorf("`%s` is of %s", c.Do, of)
	}
	for _, named := range c.Homes {
		if !homes.IsID(named) && !homes.IsName(named) {
			return fmt.Errorf("%q is neither a home's id, which is 16 letters and digits as abcdefghijklmnop is, nor a hostname, as home.example is", named)
		}
	}
	if c.JSON && !about.asked {
		return fmt.Errorf("`%s` has no answer for a program", c.Do)
	}
	if c.OnDisk && !about.found {
		return fmt.Errorf("`%s` is not of what is on the disk", c.Do)
	}
	if c.Null && (!about.found || c.JSON) {
		return fmt.Errorf("`%s` prints no paths alone", c.Do)
	}
	if (c.Stays || c.Ours != nil || c.Theirs != nil) && !c.OnDisk {
		return errors.New("--stays, --ours and --theirs are of what is on the disk: type --on-disk with them")
	}
	for _, id := range slices.Concat(c.Ours, c.Theirs) {
		if !homes.IsID(id) {
			return fmt.Errorf("%q is no home's id, which is 16 letters and digits as abcdefghijklmnop is", id)
		}
		if slices.Contains(c.Ours, id) && slices.Contains(c.Theirs, id) {
			return fmt.Errorf("the home %s is either this node's or another's: type it after one of --ours and --theirs", id)
		}
	}
	if c.Last && !about.sure {
		return fmt.Errorf("`%s` deletes no keyring", c.Do)
	}
	if (c.Yes || c.Confirm != "") && !about.sure && !about.takes {
		return fmt.Errorf("`%s` asks for no word that it is meant", c.Do)
	}
	if !about.address && c.Host != "" {
		return fmt.Errorf("`%s` is of no new home's name", c.Do)
	}
	if c.Without && !about.leaves {
		return fmt.Errorf("`%s` leaves nothing of a home's programs behind", c.Do)
	}
	if c.At != "" && !about.way {
		return fmt.Errorf("`%s` is of no address", c.Do)
	}
	if c.At != "" && !isDialled(c.At) {
		return fmt.Errorf("--at is a host and a port, as 10.0.0.2:7443 is, and %q is not", c.At)
	}
	for name, one := range map[string]struct {
		text  string
		is    func(string) bool
		wants string
	}{
		"HOME-ID":  {c.Home, homes.IsID, "no home's id, which is 16 characters, each a letter from a to z or a digit from 2 to 7: `cyfr-hostd home list` prints it on the node that has the home"},
		"NODE":     {c.Node, identity.IsID, "no node's id, which is 32 digits, each from 0 to 9 or a letter from a to f: `cyfr-hostd node identity` prints it there"},
		"KEY":      {c.Key, isKey, "no node's key, which is 64 digits, each from 0 to 9 or a letter from a to f: `cyfr-hostd node identity` prints it there"},
		"TRANSFER": {c.Transfer, transfer.IsID, "no transfer's id, which is 32 digits, each from 0 to 9 or a letter from a to f: `cyfr-hostd transfer list` prints it"},
	} {
		switch wanted := slices.Contains(about.names, name) || about.to && name == "NODE"; {
		case !wanted && one.text != "":
			return fmt.Errorf("`%s` is of no %s", c.Do, name)
		case wanted && about.to && one.text == "":
			return errors.New("--to is needed: the id of the other node")
		case wanted && !one.is(one.text):
			return fmt.Errorf("%q is %s", one.text, one.wants)
		}
	}
	if about.address {
		return homes.NewName(c.Host)
	}
	return nil
}

// isDialled is whether the text is a host, by its number or its name, and a port.
func isDialled(text string) bool {
	host, port, err := net.SplitHostPort(text)
	if err != nil {
		return false
	}
	number, err := strconv.ParseUint(port, 10, 16)
	return err == nil && number > 0 && locusdir.IsHost(host) && net.JoinHostPort(host, strconv.FormatUint(number, 10)) == text
}

func isKey(text string) bool {
	_, err := identity.ReadPublic(text)
	return err == nil
}

// hostOf is the name in a new home's address, which is https:// and that
// name. What is wrong with another is said, by the rule it breaks.
func hostOf(address string) (string, error) {
	host, isHTTPS := strings.CutPrefix(address, "https://")
	switch {
	case address == "":
		return "", errors.New("--address is needed: https:// and the home's name, as https://home.example is")
	case !isHTTPS:
		return "", fmt.Errorf("--address begins with https://, and %q does not", address)
	case strings.ContainsAny(host, "/?#"):
		return "", fmt.Errorf("--address ends with the home's name, and %q has a path after it", address)
	case strings.Contains(host, "@"):
		return "", fmt.Errorf("--address names no user, and %q does", address)
	case strings.ContainsAny(host, ":[]"):
		return "", fmt.Errorf("--address is a name with no port, and no IP address, and %q is not", address)
	}
	if err := homes.NewName(host); err != nil {
		return "", fmt.Errorf("--address: %w", err)
	}
	return host, nil
}

// Confirmed has whoever deletes a home say that it is meant, before anything
// is asked of the node: by --yes, or at a terminal by the home's hostname,
// which is asked for at says and read from in. The node holds what was typed
// to the home's own. Where nobody can be asked the command is none.
//
// What is typed counts once its line is ended: a line that is cut short, by
// the end of what is read or by a fault, is no answer, and nor is one that
// ctx ends before, as a signal to the program does. Each is ErrNotMeant.
func (c *Command) Confirmed(ctx context.Context, terminal bool, in io.Reader, says io.Writer) error {
	about := commands[c.Do]
	if about.first != "" {
		fmt.Fprintf(says, "cyfr-hostd: "+about.first+"\n", c.Homes[0])
	}
	if !about.sure || c.Yes {
		return nil
	}
	if !terminal {
		return &misuse{fmt.Sprintf("`%s` deletes the home and all it has: --yes says that it is meant, where no terminal asks", c.Do), about.usage()}
	}
	fmt.Fprintf(says, "cyfr-hostd: `%s %s` deletes the home and all it has, and nothing but a snapshot brings it back. Of a home that is on another node by its claim only what is here goes.\nType the home's hostname to delete it: ", c.Do, c.Homes[0])
	return c.typed(ctx, in, says, ErrNotMeant)
}

// Meant has whoever takes a home from another node, or keeps it from there, say that it is meant, as the
// node that was asked to do it says what that comes to: at a terminal by the home's hostname, as Confirmed.
// So does whoever has a home removed, once more, whose keyring may be the last that opens it.
func (c *Command) Meant(ctx context.Context, answer Answer, in io.Reader, says io.Writer) error {
	fmt.Fprintf(says, "cyfr-hostd: %s.\nType the home's hostname if this is meant: ", answer.Asks)
	if err := c.typed(ctx, in, says, errNotDone); err != nil {
		return err
	}
	c.Last = commands[c.Do].sure
	return nil
}

// typed reads the hostname that was asked for. nothing is what becomes of it without one.
func (c *Command) typed(ctx context.Context, in io.Reader, says io.Writer, nothing error) error {
	type line struct {
		typed string
		err   error
	}
	read := make(chan line, 1)
	// Nothing ends a read of a terminal but what is typed there: so it is
	// waited for beside ctx, and left behind where that ends first.
	go func() {
		typed, err := bufio.NewReader(in).ReadString('\n')
		read <- line{typed, err}
	}()
	select {
	case <-ctx.Done():
		fmt.Fprintln(says)
		return fmt.Errorf("it was interrupted before a hostname was typed, and %w", nothing)
	case answer := <-read:
		if answer.err != nil {
			fmt.Fprintln(says)
			return fmt.Errorf("no hostname was typed to the end of its line, and %w", nothing)
		}
		if c.Confirm = strings.TrimSpace(answer.typed); c.Confirm == "" {
			return fmt.Errorf("no hostname was typed, and %w", nothing)
		}
		return nil
	}
}
