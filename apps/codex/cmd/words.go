// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"strconv"
	"strings"

	"github.com/spf13/cobra"
)

// What the commands say of themselves, `--help`'s long text.
var (
	upShort = "Set CYFR up on this computer the first time, or start it"

	upLong = `Start CYFR from its folder, ~/cyfr or the absolute path CYFR_FOLDER names, as .env there says it is reached. Where that folder holds no CYFR yet, cyfr up sets one up first.

THE FIRST RUN lays down this cyfr's release: docker-compose.yml with every image by its digest, Caddyfile, the seccomp profiles CYFR's services run under and .env.example, all verified. It writes .env, with the keys CYFR and its services know each other by, the id that names this CYFR for good and its tunnel key. At a terminal it then asks how you want to reach this CYFR from other devices: with the CYFR app by a private link, which is Enter, the same and in a browser with Tailscale, at your domain or through your own proxy, or not at all. With no terminal it asks nothing, and CYFR is reached from this computer alone. It is asked until CYFR has started once, where no way is on, and 'cyfr access' asks it again any time. It pulls the images (--no-pull leaves that to the start), and then CYFR makes the link that sets up its first person, which is printed once CYFR runs. The link is told that once and kept nowhere; 'cyfr setup-link' makes another. It opens in a browser on this computer, and where you are here over SSH it comes with the ssh command that brings it to yours. With the private link on it comes for the CYFR app as well, on any computer: that one is good for an hour.

One computer holds one CYFR: where Docker holds another's, the first run is refused before it writes anything, naming its folder. The first run also names the folder's stack in Docker (COMPOSE_PROJECT_NAME in .env). A folder that is moved keeps that name and its stack: stop CYFR, move the folder, run cyfr up in its new place and say yes to its question whether CYFR was moved there. One that is a copy is refused by every command that would touch the stack, naming the folder the stack is of. A stack that nothing says the folder of is touched by none, and the refusal says how you tell it that it is this folder's. On Ubuntu 26.04 it offers to install Docker where it is missing, and loads the AppArmor profile Locus runs under, both through one sudo.

EACH START writes what CYFR is started with, from .env: its description (data/home/home.json), what its keys' holder may reach (data/teller/policy.json) and what its Locus knows it by (data/locus/homes). So change a setting in .env, or by 'cyfr access', and start CYFR again; an edit of any of the three does not last. A CYFR_* line in .env that nothing reads is refused by its name, and a keyring is never read from there: CYFR's is in data/teller, which one program alone opens.

What runs is cyfrd, which is CYFR; teller, which alone reads its keys; locus and locus-guard, where reagents, builds and programs run; link while the link is on; and caddy for a domain or tailscale for a tailnet address. The three folders under data/ belong to those programs' own users.

It takes the stack's lock, finishes a change an interrupted command left, and pulls the images this machine lacks. It is done once CYFR says it is open. With CYFR's private link on ('cyfr access link'), it then looks for it a few seconds, and up to a minute at the first start, and prints it; one that takes longer connects by itself. A start on a damaged database ends as soon as CYFR has said so again and again, naming the snapshots there are to put back. --force first lays docker-compose.yml, Caddyfile and the seccomp profiles down again from this cyfr's release, and is refused for a CYFR whose database another schema built.

Exit status 3: CYFR started, but Tailscale does not serve it, because the tailnet machine is not ready; the message says what to do. Exit status 4: CYFR runs, but its Locus did not come up as a whole, so nothing, or not everything, can run in it; the message says which, and why.`

	backupLong = `Take a snapshot of CYFR into backups/<UTC timestamp>/ in CYFR's folder, ~/cyfr or the absolute path CYFR_FOLDER names. 'cyfr restore' puts one back, and cyfr update takes one before it changes anything.

The snapshot holds everything of CYFR: data/home (the database, the files and the description), data/teller (the keyring, its floor and its policy), the folders programs keep with their sign-ins, the relay region the link runs on, the files the release manages, the file of certificates CYFR_CERTIFICATE_ROOTS names (one in CYFR's folder is a file itself, not a link), .env, docker-compose.yml, and where they are there Caddyfile, .env.locus and the override docker compose reads (docker-compose.override.yml, or another name it takes one by), then snapshot.json, written last. A file that an override names beside those is not in it. Whoever has it has CYFR, its keys among it: keep it as you keep the data, and a copy of it off this machine too. It stays until you remove it.

A running CYFR is stopped for the snapshot and started again afterwards, also when the snapshot fails; a stopped one stays stopped. It is refused before anything stops where the disk that holds backups/ has not the room for it. An interrupt while CYFR starts again ends the wait and says what still runs. A backup that is killed leaves the start to the next cyfr command, which says so.`

	restoreLong = `Put back a snapshot that 'cyfr backup' or 'cyfr update' took, in CYFR's folder, ~/cyfr or the absolute path CYFR_FOLDER names. It replaces everything CYFR holds now. With no snapshot named it lists the ones in backups/, newest first; one of those is named by its name alone.

The restore first copies the snapshot into .cyfr/ in CYFR's folder, which needs as much room again, and removes the copy when it ends. It checks the copy, and puts back nothing else: that it is whole, that its database is one, that its keys are beside it, that the folders programs keep are the ones its record has, and that its .env names the same CYFR. CYFR's folder is to end with the snapshot's configuration and no other, so where it holds a Caddyfile, a .env.locus or an override and the snapshot has none, the restore is refused until you have moved that file. At a terminal it then asks for the name of CYFR's folder. It stops CYFR, and bars it from starting (CYFR_RESTORE_INCOMPLETE, in .cyfr/restore.env and in .env) before the first part lands. It puts back the release's files, Caddyfile, .env.locus and the override with the permissions they had, the file of certificates its .env names in CYFR's folder, data/home, data/teller, the folders programs keep and the link's relay region, each whole, through the snapshot's own images, which it pulls where they are missing. Then the restore is declared to CYFR (cyfrd admin restore-declare), the bar is taken away, and CYFR starts (--no-start leaves it stopped).

What is put back is this folder's stack: it keeps its own name in Docker (COMPOSE_PROJECT_NAME), and never takes the snapshot's, which is that of the folder the snapshot was taken of. CYFR's private link stays the one it has now, where 'cyfr access link rotate' changed it since the snapshot. A folder that holds no CYFR, or that has lost its .env, takes a snapshot too. The first is refused where this computer has a CYFR in another folder. The CYFR a snapshot is of must not run anywhere else once it is put back: both would be one CYFR, with one link.

A DAMAGED DATABASE is restored over too. It cannot say whether another server has it open, so the restore asks whether to go on without that, or takes --force for the answer; one that another process on this machine has is refused all the same. The damaged files are moved to data/home.damaged-<UTC timestamp>, and never deleted. A database that cannot be checked for any other reason is left as it is, and the restore is refused.

A declared restore keeps the snapshot's people and what is theirs, and signs everyone out. Its shares and its Always allow answers are gone, and each device waits until its person confirms it with their passkey. Credentials, connected chats, API keys, schedules, webhooks and feeds are suspended until each person chooses Use again for their own, under Settings → Security. Someone removed since the snapshot was taken is admitted again until an administrator removes them anew, since nothing outside the snapshot says so.

A refusal undoes what the restore had changed in CYFR's folder, and leaves a file that somebody saved meanwhile as it is. A failure leaves CYFR stopped and says what to do. One cut short between the bar and the declaration stays barred, and 'cyfr restore <snapshot>' run again puts every part back from the start; until it has, no other snapshot is put back.

Exit status 3: the restore is declared and CYFR started, but Tailscale does not serve it, because the tailnet machine is not ready; the message says what to do. Exit status 4: CYFR runs, but its Locus did not come up as a whole, so nothing, or not everything, can run in it; the message says which, and why.`

	updateLong = `Update this program to the newest release, then CYFR, in CYFR's folder, ~/cyfr or the absolute path CYFR_FOLDER names, to the program's release, in one command.

THE PROGRAM. The newest release is the newest one published that is not a pre-release and, while none is, the newest pre-release; --version names another. This cyfr replaces its own file, once the download is verified against the release's signed checksums. Where a CYFR is set up here, it is asked first whether it can go on to the release; one that cannot leaves the program as it is too.

CYFR. A release runs only on a database its own schema built. So cyfr asks the running cyfrd, or the stopped one's image, which schema it has (cyfrd admin schema), and refuses another than the signed manifest names before anything stops. It then shows what changes and asks (--yes does not ask; with no terminal and no --yes it changes nothing). The release's docker-compose.yml and Caddyfile take the place of yours, which the snapshot keeps. Where you changed one of them it says which lines, and asks about it even with --yes: with no terminal to ask at, the update is refused. While CYFR still runs, it fetches and verifies the release's files, pulls its images by their digests and checks that nobody else holds the database (cyfrd admin roster).

Then it stops CYFR, reads that nobody holds the database any more (cyfrd admin holders), takes a snapshot as 'cyfr backup' does, writes the release's files and starts it. Settings the release no longer has are taken out of .env, and ones whose shipped value changed follow it where you had not set them. A failure before the new release is in place starts the old one again. One after that leaves CYFR stopped and prints how to put the snapshot back: an older release never opens what a newer one changed.

It holds the stack's lock throughout. Exit status 3: the update is done, but Tailscale does not serve CYFR, because the tailnet machine is not ready.`
)

// Parts of what `cyfr uninstall` and `cyfr access` say of themselves: the
// files CYFR's folder keeps, the ports a domain is served on, the form of
// CYFR's address on this computer, and whose forwarded headers are believed
// with proxy.
const (
	folderKeeps      = "the compose file, the Caddyfile, .env, .gitignore, .cyfr/, data/, backups/"
	domainPortsHelp  = "80 and 443, or the ones CYFR_HTTP_PORT and CYFR_HTTPS_PORT name in .env (a public certificate is issued only where the domain's own 80 and 443 reach them)"
	privateForm      = "http://localhost:<CYFR_PORT>"
	proxyTrustStated = "CYFR believes that proxy about who is calling, and none before it: state so with --proxy-hops 1, which the change writes to .env, or .env states it already; without it the change is refused."
)

// proxyTrustFlags is the flag that states whose forwarded headers are
// believed with proxy.
func proxyTrustFlags(c *cobra.Command) {
	c.Flags().String("proxy-hops", "", "With proxy, how many proxies stand in front of CYFR, whose forwarded headers it believes: 1, your proxy alone; written to .env as CYFR_TRUSTED_PROXY_HOPS")
}

// proxyTrustLimit is the limit of a proxy browser address, said when one is
// taken: the publication is on this machine's loopback, where CYFR cannot
// tell the person's proxy from any other program that connects to it.
func proxyTrustLimit(publish string) string {
	return "A stated limit: every program on this machine that can connect to " + publish + " counts as your proxy, and CYFR believes it about who is calling, which it counts tries by. Everyone still has to sign in."
}

// setupLinkLong is what `cyfr setup-link` says of itself.
const setupLinkLong = `Make a new setup link for the CYFR in CYFR's folder, ~/cyfr or the absolute path CYFR_FOLDER names, and print it once.

Whoever opens it signs in with their account and administers this CYFR; where nobody is set up yet, they are its first person. So it is also the way back in for an operator whose people have no administrator left. With CYFR's private link on it comes for the CYFR app too, which opens it from anywhere: so it is good there for an hour, and on this computer until it is used. The link before it opens nothing any more. It is told to nobody but whoever runs this command, and is written nowhere.

CYFR makes one only while nobody serves it (cyfrd admin setup-link), so a running CYFR is stopped for some seconds and started again: at a terminal it asks first, and --yes does not ask.`

// What cyfr up shows of itself beside its long text.
const (
	enterpriseUse = "Sets nothing up: says what a machine that hosts many CYFRs runs instead, cyfr-hostd, and how a CYFR is made there"
	upExample     = `  cyfr up
  cyfr up --no-interactive --no-pull
  cyfr up --force`
)

// What `cyfr access link` says of its show, its rotate and its relay.
const (
	linkShowHow = `  show    prints the link, with its QR code at a terminal; cyfr setup-link makes the link that sets up a first person
`
	linkRotateHow = `  rotate  gives CYFR a new tunnel key (CYFR_LINK_KEY), and with it a new link: the old one leads nowhere any more. Every computer that is let in stays let in, and those that are connected are told the new link before the old one ends. One that is off or locked is not, and needs the link sent: it says how many have it, and how many need it by hand. It is what helps where a snapshot or .env of this CYFR is in somebody else's hands: the link they have from it leads here no more. The addresses a browser opens CYFR at stay, on this computer and elsewhere, and so do the sign-ins there; a running CYFR (cyfrd) starts again with it
`
	linkExpectHow = `  expect [name]  has a computer of somebody who is in this CYFR ask to be let in by the link, for ten minutes, and prints the link: for whoever has no computer yet that is let in, and so cannot open it themselves. Nobody is let in by this: only they can do that, on the new computer, with their passkey. Without a name it is of the one person there is
`
	linkRelayHow = `  relay <relay>  has the link go through a relay of your own, 'cyfr access link relay relay.example.com', and nobody else's: one that runs Tailscale's derper, with a certificate that computers trust (CYFR_LINK_RELAY). Of one whose name leads into your own network alone the link gives the address too, as derp.lan@10.0.0.5, and the CYFR app reaches it in that network alone. 'cyfr access link relay tailscale' takes Tailscale's again. The link names its relay, so it changes, and the computers that are let in are told as by rotate
`
)

// toldOfNew is how the computers that are let in come by a new link.
const toldOfNew = "Every computer that is let in stays let in. Those that are connected are told the new link first. One that is off or locked is not: it needs another address of CYFR's, or the new link sent to it."

// rotateShown is what a new tunnel key changes and leaves, private among it,
// the address on this computer.
func rotateShown(private string) string {
	return "This gives CYFR a new tunnel key, and with it a new link: the old one leads nowhere any more. " + toldOfNew + " The addresses a browser opens CYFR at stay as they are, " + private + " on this computer among them."
}

// linkTold is how many of the computers that are let in have the new link, get
// it later and need it by hand, as the home counts them (cyfrd admin
// link-moves).
type linkTold struct {
	Told   int `json:"told"`
	Later  int `json:"later"`
	ByHand int `json:"by_hand"`
}

// says is that in words, at is where a browser opens CYFR, "" where none does.
func (t linkTold) says(at string) string {
	computers := func(n int, one, more string) string {
		if n == 1 {
			return "1 computer " + one
		}
		return strconv.Itoa(n) + " computers " + more
	}
	var lines []string
	if t.Told > 0 {
		lines = append(lines, computers(t.Told, "has the new link.", "have the new link."))
	}
	if t.Later > 0 {
		where := "; where it cannot, open the new link there."
		if t.Later > 1 {
			where = "; where one cannot, open the new link there."
		}
		lines = append(lines, computers(t.Later, "was off or locked and gets it when it next comes by ", "were off or locked and get it when they next come by ")+at+where)
	}
	if t.ByHand > 0 {
		lines = append(lines, computers(t.ByHand, "was off or locked and has no other way to CYFR: open the new link in the CYFR app there.", "were off or locked and have no other way to CYFR: open the new link in the CYFR app on each."))
	}
	if len(lines) == 0 {
		return "No computer is let in yet that would need it."
	}
	return strings.Join(lines, "\n")
}
