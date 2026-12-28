// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package cmd

import "github.com/spf13/cobra"

// What the commands say of themselves, `--help`'s long text.
var (
	upShort = "Set CYFR up on this computer the first time, or start it"

	upLong = `Start CYFR from its folder, ~/cyfr or the absolute path CYFR_FOLDER names, as .env there says it is reached. Where that folder holds no CYFR yet, cyfr up sets one up first.

THE FIRST RUN lays down this cyfr's release: docker-compose.yml with every image by its digest, Caddyfile, the seccomp profiles CYFR's services run under and .env.example, all verified. It writes .env, with the keys CYFR and its services know each other by, the id that names this CYFR for good and its tunnel key. It asks nothing of how CYFR is reached: from this computer, and by the CYFR app through its link. It pulls the images (--no-pull leaves that to the start), and then CYFR makes the link that sets up its first person, which is printed once CYFR runs. The link is told that once and kept nowhere; 'cyfr setup-link' makes another. It is the CYFR app's while its link is up, and otherwise one for a browser on this computer, with the ssh command that brings it to yours where you are here over SSH.

One computer holds one CYFR: where Docker holds another's, the first run is refused before it writes anything, naming its folder. On Ubuntu 26.04 it offers to install Docker where it is missing, and loads the AppArmor profile Locus runs under, both through one sudo.

EACH START writes what CYFR is started with, from .env: its description (data/home/home.json) and what its keys' holder may reach (data/teller/policy.json). So change a setting in .env, or by 'cyfr access', and start CYFR again; an edit of either file does not last. A CYFR_* line in .env that nothing reads is refused by its name, and a keyring is never read from there: CYFR's is in data/teller, which one program alone opens.

What runs is cyfrd, which is CYFR; teller, which alone reads its keys; locus and locus-guard, where reagents, builds and programs run; link while the link is on; and caddy for a domain or tailscale for a tailnet address. The three folders under data/ belong to those programs' own users.

It takes the stack's lock, finishes a change an interrupted command left, and pulls the images this machine lacks. It is done once CYFR says it is open. The first start then waits up to a minute for the CYFR app's link; a later one looks for it a few seconds, since it connects by itself. A start on a damaged database ends as soon as CYFR has said so again and again, naming the snapshots there are to put back. --force first lays docker-compose.yml, Caddyfile and the seccomp profiles down again from this cyfr's release, and is refused for a CYFR whose database another schema built.

Exit status 3: CYFR started, but on this machine only, because the tailnet machine is not ready to serve it; the message says what to do.`

	backupLong = `Take a snapshot of CYFR into backups/<UTC timestamp>/ in CYFR's folder, ~/cyfr or the absolute path CYFR_FOLDER names. 'cyfr restore' puts one back, and cyfr update takes one before it changes anything.

The snapshot holds everything of CYFR: data/home (the database, the files and the description), data/teller (the keyring, its floor and its policy), the folders programs keep with their sign-ins, the relay region the link runs on, the files the release manages, the file of certificates CYFR_CERTIFICATE_ROOTS names (one in CYFR's folder is a file itself, not a link), .env and docker-compose.yml, then snapshot.json, written last. Whoever has it has CYFR, its keys among it: keep it as you keep the data, and a copy of it off this machine too. It stays until you remove it.

A running CYFR is stopped for the snapshot and started again afterwards, also when the snapshot fails; a stopped one stays stopped. It is refused before anything stops where the disk that holds backups/ has not the room for it. An interrupt while CYFR starts again ends the wait and says what still runs. A backup that is killed leaves the start to the next cyfr command, which says so.`

	restoreLong = `Put back a snapshot that 'cyfr backup' or 'cyfr update' took, in CYFR's folder, ~/cyfr or the absolute path CYFR_FOLDER names. It replaces everything CYFR holds now. With no snapshot named it lists the ones in backups/, newest first; one of those is named by its name alone.

The snapshot is read and checked first: that it is whole, that its database is one, that its keys are beside it and that its .env names the same CYFR. At a terminal it then asks for the name of CYFR's folder. It stops CYFR, and bars it from starting (CYFR_RESTORE_INCOMPLETE in .env) before the first part lands. It puts back the release's files, the file of certificates its .env names in CYFR's folder, data/home, data/teller, the folders programs keep and the link's relay region, each whole, through the snapshot's own images, which it pulls where they are missing. Then the restore is declared to CYFR (cyfrd admin restore-declare), the bar is taken away, and CYFR starts (--no-start leaves it stopped).

A DAMAGED DATABASE is restored over too. It cannot say whether another server has it open, so the restore asks whether to go on without that, or takes --force for the answer; one that another process on this machine has is refused all the same. The damaged files are moved to data/home.damaged-<UTC timestamp>, and never deleted. A database that cannot be checked for any other reason is left as it is, and the restore is refused.

A declared restore keeps the snapshot's people and what is theirs, and signs everyone out: every session, device, share, standing approval and paired chat it held is taken away. Someone removed since the snapshot was taken is admitted again until an administrator removes them anew, since nothing outside the snapshot says so.

A failure leaves CYFR stopped and says what to do. One cut short between the bar and the declaration stays barred, and 'cyfr restore <snapshot>' run again puts every part back from the start; until it has, no other snapshot is put back.

Exit status 3: the restore is declared and CYFR started, but on this machine only, because the tailnet machine is not ready to serve it; the message says what to do.`

	updateLong = `Update this program to the newest release, then CYFR, in CYFR's folder, ~/cyfr or the absolute path CYFR_FOLDER names, to the program's release, in one command.

THE PROGRAM. The newest release is the newest one published that is not a pre-release and, while none is, the newest pre-release; --version names another. A Homebrew install is updated through brew, the CYFR app by its own installer, and any other cyfr replaces its own file. Each download is verified against the release's signed checksums before anything changes. Where a CYFR is set up here, it is asked first whether it can go on to the release; one that cannot leaves the program as it is too.

CYFR. A release runs only on a database its own schema built. So cyfr asks the running cyfrd, or the stopped one's image, which schema it has (cyfrd admin schema), and refuses another than the signed manifest names before anything stops. It then shows what changes and asks (--yes does not ask; with no terminal and no --yes it changes nothing). A docker-compose.yml you edited is shown, and the release's takes its place: yours is in the snapshot. While CYFR still runs, it fetches and verifies the release's files, pulls its images by their digests and checks that nobody else holds the database (cyfrd admin roster).

Then it stops CYFR, reads that nobody holds the database any more (cyfrd admin holders), takes a snapshot as 'cyfr backup' does, writes the release's files and starts it. Settings the release no longer has are taken out of .env, and ones whose shipped value changed follow it where you had not set them. A failure before the new release is in place starts the old one again. One after that leaves CYFR stopped and prints how to put the snapshot back: an older release never opens what a newer one changed.

It holds the stack's lock throughout. Exit status 3: the update is done, but CYFR started on this machine only, because the tailnet machine is not ready to serve it.`
)

// Parts of what `cyfr uninstall` and `cyfr access` say of themselves: the
// files CYFR's folder keeps, the ports a domain is served on, the form of
// CYFR's address on this computer, what a hosting machine has of it, and whose
// forwarded headers are believed with proxy.
const (
	folderKeeps      = "the compose file, the Caddyfile, .env, .gitignore, .cyfr/, data/, backups/"
	domainPortsHelp  = "80 and 443, or the ones CYFR_HTTP_PORT and CYFR_HTTPS_PORT name in .env (a public certificate is issued only where the domain's own 80 and 443 reach them)"
	privateForm      = "http://localhost:<CYFR_PORT>"
	accessHosting    = ""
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

Whoever opens it signs in with their account and administers this CYFR; where nobody is set up yet, they are its first person. So it is also the way back in for an operator whose people have no administrator left. The link before it opens nothing any more. It is told to nobody but whoever runs this command, and is written nowhere.

CYFR makes one only while nobody serves it (cyfrd admin setup-link), so a running CYFR is stopped for some seconds and started again: at a terminal it asks first, and --yes does not ask.`

// What cyfr up shows of itself beside its long text.
const (
	enterpriseUse = "Sets nothing up: says what a machine that hosts many CYFRs runs instead, cyfr-hostd, and how a CYFR is made there"
	upExample     = `  cyfr up
  cyfr up --no-interactive --no-pull
  cyfr up --force`
)

// What `cyfr access link` says of its show and its rotate.
const (
	linkShowHow = `  show    prints the link, with its QR code at a terminal; cyfr setup-link makes the link that sets up a first person
`
	linkRotateHow = `  rotate  gives CYFR a new tunnel key (CYFR_LINK_KEY and CYFR_LINK_PUBLIC): its link changes, so every installation of the CYFR app that reaches it by its link must be given the new link, and by it is a new installation, which somebody in CYFR has to let in again before it opens; the addresses a browser opens it at stay, on this computer and elsewhere, and so do the sign-ins there; a running CYFR (cyfrd) starts again with it
`
)

// rotateMovesAddress is whether a new tunnel key gives CYFR another address
// on this computer: a home's there names no key.
const rotateMovesAddress = false

// linkTakers are who is given a new link: the app on the computer CYFR runs
// on opens it in its folder, by no link.
const linkTakers = "every installation of the CYFR app that reaches it by its link"

// rotateShown is what a new tunnel key changes and leaves, private among it,
// the address on this computer. The key an installation is on the device list
// by is of the address its link names (shell.Homes.Join), so by a new link it
// has another, which is on no list yet. rotateMade is what it changed.
func rotateShown(private, _ string) string {
	return "This gives CYFR a new tunnel key, and with it a new link, so " + linkTakers + " must be given the new link. By it each is a new installation to CYFR, which somebody there has to let in again before it opens. The addresses a browser opens CYFR at stay as they are, " + private + " on this computer among them."
}

func rotateMade(string) string { return "CYFR's link is new" }
