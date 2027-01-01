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

	upLong = `Start CYFR from its folder: ~/cyfr, or the full path that CYFR_FOLDER names. If that folder holds no CYFR yet, cyfr up sets one up first.

THE FIRST START
It puts the release's files in the folder, each of them verified, and writes .env with new keys. At a terminal it turns on the private link, by which the CYFR app reaches your CYFR from anywhere, and asks how you want to open CYFR in a browser on your other devices. Without a terminal it asks nothing and turns nothing on: CYFR is reached from this computer only. 'cyfr access' asks again at any time.

Then it pulls the images, starts CYFR and prints the setup link, which makes you its administrator and works once. First comes the way you chose: a browser at your address, or the CYFR app on any computer, where the link is good for an hour. The other ways to use it follow, a browser on this computer among them; over SSH with the ssh command that brings the link to your own computer. The link is shown once and not saved; 'cyfr setup-link' makes a new one.

One computer holds one CYFR. If Docker already has one from another folder, cyfr up names that folder and writes nothing.

On Ubuntu 26.04 it offers to install Docker if it is missing, and to load the AppArmor profile that CYFR needs. It shows the commands and runs them through sudo.

EVERY START
It reads .env. To change a setting, edit .env or run 'cyfr access', then run 'cyfr up' again. Do not edit data/home/home.json, data/teller/policy.json or data/locus/homes: each start writes them again. A CYFR_* line in .env that CYFR does not know is refused, and named.

It also finishes a change that an interrupted command left, and pulls missing images. It ends once CYFR is ready. If the database is damaged, it says so and lists the backups you can restore.

MOVING THE FOLDER
Stop CYFR with 'cyfr down', move the folder, run 'cyfr up' in its new place and answer yes when it asks whether CYFR was moved there. A copy of the folder is refused while the first one is in use.

--force puts docker-compose.yml, Caddyfile and the seccomp profiles of this cyfr command's release in place of yours first. It is refused if that release cannot open CYFR's database.

WHAT RUNS
  cyfrd               CYFR itself
  teller              keeps CYFR's keys, and is the only one that reads them
  locus, locus-guard  run programs, reagents and builds
  link                the private link, while it is on
  caddy               a domain's certificate and address
  tailscale           a Tailscale address

Exit status 3: CYFR started, but Tailscale does not serve it, because the tailnet machine is not ready. The message says what to do.
Exit status 4: CYFR runs, but locus did not start completely, so programs, reagents or builds cannot run. The message says which, and why.`

	backupLong = `Back up CYFR into backups/<UTC timestamp>/ in its folder: ~/cyfr, or the full path that CYFR_FOLDER names. 'cyfr restore' restores a backup, on the release it was made on: a backup leads back, not to a newer release. 'cyfr update' makes one before it changes anything.

A backup holds everything in CYFR: its database, files and keys, the programs' folders with their sign-ins, the private link, .env, docker-compose.yml, Caddyfile, .env.locus, an override file of Docker Compose's, and a certificate file that CYFR_CERTIFICATE_ROOTS names. A file that only the override names is not in it.

Anyone who has a backup has everything in your CYFR, its keys included. Keep it as safe as CYFR itself, and keep one on another machine too. A backup stays until you delete it.

If CYFR is running, it is stopped for the backup and started again afterwards, also if the backup fails. If it was stopped, it stays stopped. If the disk has too little room, the backup is refused before anything stops. If the command is killed, the next cyfr command says so and starts CYFR again.`

	restoreLong = `Restore CYFR from a backup that 'cyfr backup' or 'cyfr update' made, in CYFR's folder: ~/cyfr, or the full path that CYFR_FOLDER names. It replaces everything in CYFR now. Without a name it lists the backups in backups/, newest first.

BEFORE IT
It copies the backup into .cyfr/ in CYFR's folder, which needs as much room again, and checks the copy: that it is complete, and that its database, its keys and its .env belong together. If the folder has a Caddyfile, a .env.locus or an override file and the backup has none, move that file away first. At a terminal it asks you to type the name of CYFR's folder.

WHAT IT DOES
It stops CYFR, restores every part and starts CYFR again; with --no-start, CYFR stays stopped. If it refuses, nothing in the folder has changed. If it fails or is interrupted after it began to replace, CYFR cannot start until you run the same 'cyfr restore <backup>' again, which starts from the beginning.

AFTERWARDS
The people of the backup are back with everything of theirs, and everyone is signed out. Shared credentials and Always allow answers are gone. Each device waits until its owner confirms it with their passkey. Credentials, connected chats, API keys, schedules, webhooks and feeds are suspended until each person presses Use again for their own, under Settings → Security. Someone you removed after the backup was made can sign in again until an administrator removes them again.

The private link stays as it is now if you made a new one with 'cyfr access link rotate' after the backup.

ON ANOTHER MACHINE
A folder without a CYFR, or one that lost its .env, can be restored into as well. It is refused if this computer has a CYFR in another folder. Do not run the CYFR that the backup came from at the same time: both would be the same CYFR, with the same link.

A DAMAGED DATABASE
It can be restored over. It cannot show whether another server still uses it, so cyfr restore asks whether to continue without knowing; --force answers yes. The damaged files are not deleted: they move to data/home.damaged-<UTC timestamp>. If the database could not be checked for another reason, the restore is refused.

Exit status 3: CYFR is restored and started, but Tailscale does not serve it, because the tailnet machine is not ready. The message says what to do.
Exit status 4: CYFR runs, but locus did not start completely, so programs, reagents or builds cannot run. The message says which, and why.`

	updateLong = `Update the cyfr command to the newest release, then your CYFR to the same one. CYFR's folder is ~/cyfr, or the full path that CYFR_FOLDER names.

THE CYFR COMMAND
The newest release is the newest one that is not a pre-release, or the newest pre-release while there is no other. --version names another. The download is verified against the release's signature before it replaces the cyfr command. If your CYFR cannot go to that release, the command is not updated either.

YOUR CYFR
It shows what changes and asks; --yes does not ask, and without a terminal and without --yes nothing changes. While CYFR still runs, it downloads and verifies everything it needs. Then it stops CYFR, makes a backup as 'cyfr backup' does, puts the new release's files in place and starts CYFR.

The release's docker-compose.yml and Caddyfile replace yours. If you edited one of them, it shows which lines and asks, even with --yes; without a terminal the update is then refused. In .env, settings that the release no longer has are removed, and a setting you had not changed gets the release's new value. Your own files are in the backup.

If the new release cannot use the database of your CYFR, the update is refused before anything stops. Your CYFR can then stay on its release. Starting over on the new one deletes everything in it, also what everyone you invited has there.

If the update fails before the new release is in place, the old one is started again. If it fails later, CYFR stays stopped, and the command prints how to restore the backup.

Exit status 3: CYFR is updated and started, but Tailscale does not serve it, because the tailnet machine is not ready.`
)

// Parts of what `cyfr uninstall` and `cyfr access` say of themselves: the
// files CYFR's folder keeps, the ports a domain is served on, the form of
// CYFR's address on this computer, and whose forwarded headers are believed
// with proxy.
const (
	folderKeeps      = "the compose file, the Caddyfile, .env, .gitignore, .cyfr/, data/, backups/"
	domainPortsHelp  = "80 and 443, or the ones that CYFR_HTTP_PORT and CYFR_HTTPS_PORT in .env name (for a public certificate, the domain's own ports 80 and 443 must lead to them)"
	privateForm      = "http://localhost:<CYFR_PORT>"
	proxyTrustStated = "CYFR trusts what that proxy says about who is calling, and no proxy in front of it. Confirm that with --proxy-hops 1, which is written to .env; without it, or that line in .env, the change is refused."
)

// proxyTrustFlags is the flag that states whose forwarded headers are
// believed with proxy.
func proxyTrustFlags(c *cobra.Command) {
	c.Flags().String("proxy-hops", "", "With proxy, how many proxies in front of CYFR it trusts to say who is calling: 1, your own. It is written to .env as CYFR_TRUSTED_PROXY_HOPS")
}

// proxyTrustLimit is the limit of a proxy browser address, said when one is
// taken: the publication is on this machine's loopback, where CYFR cannot
// tell the person's proxy from any other program that connects to it.
func proxyTrustLimit(publish string) string {
	return "Note: CYFR takes every program on this machine that can connect to " + publish + " for your proxy, and trusts what it says about who is calling, which limits how often someone can try to sign in. Everyone still has to sign in."
}

// setupLinkLong is what `cyfr setup-link` says of itself.
const setupLinkLong = `Make a new setup link for the CYFR in CYFR's folder, ~/cyfr or the full path that CYFR_FOLDER names, and print it once.

Whoever opens it signs in with their account and becomes an administrator of this CYFR. So it is also the way back in if no administrator is left. The setup link before it stops working.

It opens in a browser, at CYFR's address if it has one and on this computer, and, with the private link on, in the CYFR app on any computer, where it is good for an hour. The way you chose is printed first. It works once and is not saved anywhere.

A running CYFR is stopped for a few seconds and started again. At a terminal it asks first; --yes does not ask.`

// What cyfr up shows of itself beside its long text.
const (
	enterpriseUse = "Changes nothing: says how to host many CYFRs on one machine with cyfr-hostd"
	upExample     = `  cyfr up
  cyfr up --no-interactive --no-pull
  cyfr up --force`
)

// What `cyfr access link` says of its show, its rotate and its relay.
const (
	linkShowHow = `  show    prints the link, with its QR code at a terminal. 'cyfr setup-link' makes a setup link instead
`
	linkRotateHow = `  rotate  gives CYFR a new link, and the old one stops working. Use it if someone else may have a backup or the .env of this CYFR. Every computer that is let in stays let in. The ones that are connected are told the new link. One that is off or locked is not: it says how many need the link by hand. CYFR's addresses for a browser stay, and so do the sign-ins there
`
	linkExpectHow = `  expect [name]  prints the link for a new computer of a member who has no other computer to let it in with. For ten minutes that computer can ask to be let in. Only the member can let it in, on that computer, with their passkey. Leave the name out if there is only one member
`
	linkRelayHow = `  relay <relay>  sends the link through your own relay, such as relay.example.com, which runs Tailscale's derper with a certificate that computers trust. If it is in your own network, the CYFR app reaches CYFR only from there, and the link also gives its address, as in derp.lan@10.0.0.5. 'cyfr access link relay tailscale' goes back to Tailscale's. This changes the link, and computers are told of it as with rotate
`
)

// toldOfNew is how the computers that are let in come by a new link.
const toldOfNew = "Every computer that is let in stays let in. The ones that are connected are told the new link first. One that is off or locked is not told: send it the new link, unless it has another address of CYFR's."

// rotateShown is what a new tunnel key changes and leaves, private among it,
// the address on this computer.
func rotateShown(private string) string {
	return "This gives CYFR a new private link, and the old one stops working. " + toldOfNew + " CYFR's addresses for a browser stay as they are, " + private + " on this computer included."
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
		where := ". If it cannot, open the new link there."
		if t.Later > 1 {
			where = ". If one cannot, open the new link there."
		}
		lines = append(lines, computers(t.Later, "was off or locked and gets it when it next connects through ", "were off or locked and get it when they next connect through ")+at+where)
	}
	if t.ByHand > 0 {
		lines = append(lines, computers(t.ByHand, "was off or locked and has no other way to CYFR. Open the new link in the CYFR app there.", "were off or locked and have no other way to CYFR. Open the new link in the CYFR app on each."))
	}
	if len(lines) == 0 {
		return "No computer that is let in needs it."
	}
	return strings.Join(lines, "\n")
}
