<p align="center">
  <img src="apps/cyfr/priv/static/images/logo.png" alt="CYFR" width="200" />
</p>

<p align="center">CYFR is said <em>cipher</em>.</p>

<p align="center">
  <img src="https://img.shields.io/badge/status-alpha-orange" alt="Status: alpha" />
</p>

Status: alpha. CYFR works end to end and is tested hard, but between releases a schema change can mean recreating your database, behaviour changes without a compatibility layer, and there is no support promise. Read the release notes before upgrading.

# Prompts aren't permissions

A prompt can tell a model what not to do, but you can only hope it obeys. CYFR controls what a model can actually reach.

# What is CYFR

CYFR is a self-hosted runtime and control plane for agents that call APIs, use data, and run workflows. If AI models are the new electricity (model proposes an action), CYFR is your electrical system that routes that power through controlled circuits (CYFR checks it against policies and permission granted by you) and run the appliances (a sandboxed program performs the action if allowed). **The brain is rented; the keys stay with you.**

When a task comes, search the registry or create your own reusable program for super fast execution instead of asking and waiting for a model to figure it out, especially when tasks become routine. **Pay for intelligence, not repetition.**

> **License:** the CYFR core, including authentication, policy and the vault, is open source under Apache-2.0. The hosting application is Fair Source. See [License](#license).

## How CYFR works

CYFR exposes reagents to agents as structured tools over [MCP](https://modelcontextprotocol.io/), avoiding brittle UI automation while the runtime handles credentials, consent enforcement, and execution records. A reagent is a small program CYFR runs for you in a sealed sandbox; it reaches only what you grant it.

- **Reagent** (`r:`) — WebAssembly built from Rust that exports typed functions, which agents, pages and the command line call with JSON: a pure transform, a call to an outside API with a credential CYFR attaches, or a workflow that runs other reagents side by side
- **Tincture** (`t:`) — A tincture is a page that runs in its own sealed frame on your screen, with only what you grant it. It is written in HTML, JavaScript and CSS and served by CYFR inside Prism

The Compendium is the catalogue of everything you can run or open here. An entry is anything in the Compendium: a reagent or a tincture. An entry's name begins with its kind: r: for a reagent, t: for a tincture.

A long-running reagent (an agentic loop, say) pushes intermediate events (`emit`) so frontends see progressive updates in real time via SSE or PubSub. What a reagent returns is its result, an error case of its own type included; only CYFR's own errors, a failed build, a trap, a timeout, a bound or a refusal, fail a run.

### Interfaces

CYFR exposes two surfaces over the same runtime:

- **Codex** — the `cyfr` command-line client. Scriptable; talks to a running CYFR instance over MCP. Run it locally (or on the box CYFR runs on) for project setup, builds, managing your reagents and tinctures, and CI.
- **Prism** — the web face, served by CYFR on its one endpoint (`:4000`, or `/` behind Tailscale Serve or Caddy) and installable as a PWA: what fills your screen and the tinctures over it, your own **Aqua** — your friendly assistant — in a panel beside it, the chat of the shared threads you talk in with other people, the settings behind a gear, your athanor's Aqua page, and the developer views — executions, the Compendium, builds, activities, enforcements, the vault, API keys, schedules, programs, tinctures.

The **CYFR app** shows Prism in a window of its own on Linux, macOS and Windows, connected to a CYFR that runs elsewhere, with no Docker on your computer: **Connect to a CYFR**, then sign in with your passkey (macOS and Windows) or with the computer's own key under its PIN or passphrase ([devices guide](devices-guide.md#the-cyfr-app)). Each release carries it for every system ([Install the CYFR app](#install-the-cyfr-app)). Its first screen also sets CYFR up on the computer itself, with Docker: it says what Docker needs and shows each step ([devices guide](devices-guide.md#the-cyfr-app)).

## Quick Start

Pick the way that fits.

### Install the CYFR app

Each release carries the CYFR app for Apple silicon Macs, and for Windows and Linux on Intel and AMD (amd64) and on Arm (arm64), with its own `cyfr` inside. CYFR does not run on Intel Macs: the install script and Homebrew refuse one. Every file is listed in the release's signed `checksums.txt` ([Verifying Releases](#verifying-releases)).

- **macOS** (Apple silicon): `brew install --cask cyfrworks/cyfr/cyfr` installs CYFR in Applications and puts its `cyfr` on your `PATH`; `brew upgrade --cask cyfr` takes the next release, and `brew uninstall --cask cyfr` removes both. Or download `cyfr-desktop_<version>_darwin_arm64.dmg` from the [release](https://github.com/cyfrworks/cyfr/releases), open it and drag CYFR to Applications. It is signed by CYFR Works Inc. and notarised by Apple, so the first time you open it, whether Homebrew or your browser downloaded it, macOS asks once whether to open an app downloaded from the internet: choose **Open**. Dragging the app puts no `cyfr` on your `PATH`; for that, run once in Terminal:

  ```bash
  sudo mkdir -p /usr/local/bin && sudo ln -s /Applications/CYFR.app/Contents/Resources/cyfr /usr/local/bin/cyfr
  ```

  It links the app's `cyfr` as `/usr/local/bin/cyfr` and never replaces a file already there: when another `cyfr` holds that name, such as the one the install script put there, `ln` says `File exists` and changes nothing. `ls -l /usr/local/bin/cyfr` shows what it is; to use the app's instead, remove that one (`sudo rm /usr/local/bin/cyfr`) and run the command again.

- **Windows**: download `cyfr-desktop_<version>_windows_amd64.msi` (Intel and AMD) or `cyfr-desktop_<version>_windows_arm64.msi` (Arm) from the [release](https://github.com/cyfrworks/cyfr/releases) and open it. It installs CYFR for your account alone, with no administrator, and puts its `cyfr` on your `PATH` for every terminal opened afterwards; **Installed apps** in Settings removes it. The installer is not signed yet, so Windows may say **Windows protected your PC**: choose **More info**, then **Run anyway**. A work computer's policy may refuse it.
- **Linux** (Ubuntu): download `cyfr-desktop_<version>_linux_amd64.deb` or `cyfr-desktop_<version>_linux_arm64.deb` and install it with `sudo apt install ./<file>`, which links its `cyfr` as `/usr/bin/cyfr`.

### CYFR on a server, the CYFR app on your computer

The usual way: CYFR runs on a server elsewhere, and you reach it from the CYFR app on your own computer, by its link, with no browser address and no Tailscale account.

1. On the server, install `cyfr` and run `cyfr up` ([Setup](#setup)): it ends on the setup link for the CYFR app.
2. On your computer, install the CYFR app (above), press **Connect** and paste that link. It opens this CYFR's setup: sign in with your account, or create it, and you are its first person and its administrator, with this installation on your device list.
3. Set Aqua up in **Set up Aqua** on the **Aqua** page: connect a program or a key, make a crew member on it, and choose that member for Aqua to run on. The free way to a first answer is OpenCode, which works with its own free models unsigned; OpenCode's own service serves them, so what Aqua sends on one goes to OpenCode under its terms ([Programs](#programs), **Installing a harness**).
4. To let someone else in, send them this CYFR's link and an invitation their app alone can use ([Signing in, and what a first sign-in needs](#signing-in-and-what-a-first-sign-in-needs)). A browser needs a browser address, which [`cyfr access browser`](#how-cyfr-is-reached) adds on the server.

### Deploy it for end users

Stand up the self-hosted stack on a server (see [Deploy to a Server](#deploy-to-a-server)) and your users just open `https://<your-domain>/`, sign in, and get their athanor's chat — no CLI on their side. "Add to Home Screen" installs it like a native app; it runs equally well on a phone.

### Develop with Codex + Prism

Run CYFR locally and drive it with the `cyfr` CLI.

On **Ubuntu 26.04 LTS**, at a terminal, nothing needs installing by hand. Ubuntu's universe archive must be enabled (`sudo add-apt-repository universe`).

- **cosign.** The install script installs cosign, which verifies the release, from Ubuntu's archive, asking nothing: it says so and shows the commands (`sudo apt-get update` and `sudo apt-get install -y cosign`), says whose password `sudo` asks for and that Ctrl-C at its prompt stops with nothing installed, and runs them. Without a terminal, or without `sudo`, it refuses, showing those commands.
- **`cyfr` itself.** It puts `cyfr` in `~/.local/bin`, or `/usr/local/bin` if you can write it; before each `sudo` that will ask for your password it says so, in the words `cyfr` uses below. From `~/.local/bin` it links `cyfr` into `/usr/local/bin` with `sudo ln -sf` when `~/.local/bin` is not on your `PATH`, so `cyfr` works in the same terminal. At a terminal it then runs `cyfr up`, which sets CYFR up.
- **Docker.** When your account cannot reach Docker, `cyfr up` says `CYFR needs Docker on this machine.`, shows the commands that install what is missing (`docker.io`, `docker-compose-v2` and `apparmor`, the running service and your membership of the `docker` group) and runs them through one `sudo`, asking nothing, since CYFR does not run without Docker.
- **Docker, without a terminal or on another Linux.** A first run whose Docker does not answer ends before it writes anything, saying so and why (`CYFR needs Docker on this machine: Docker is not installed here. Nothing was written.`) and what mends that:
  - where Docker is not installed: on Ubuntu 26.04 the same command at a terminal, which installs it, or the commands as root, and elsewhere Docker's install page;
  - where it is installed and does not answer: on Ubuntu 26.04 the commands it lacks, and elsewhere the cause alone.
- **Your password.** CYFR never asks for, reads or keeps a password: when `sudo` will ask, CYFR first says `Ubuntu will now ask for your password: the one you log in to this machine with.`, and `sudo` asks in its own prompt before any command runs, so a refused password changes nothing. An account outside the `sudo` and `admin` groups is told so before `sudo` is asked, with the commands as one `sudo` line for whoever administers the machine, and nothing is changed.
- **The `docker` group.** Members of the `docker` group control Docker, which is root's power over the machine. Joining the group takes effect in a new login, so every command that reaches Docker (`cyfr up`, `down`, `backup`, `restore`, `update`, `uninstall` and `access`) runs itself through `sg docker` in a terminal older than it.
- **The AppArmor profile.** Locus runs under the AppArmor profile `cyfr` carries, whose name carries its content: `cyfr-locus-` and the first 12 hex digits of its text's hash, which `.env`'s `CYFR_LOCUS_APPARMOR` names to the compose file.
  - Where the kernel has not loaded that name, `cyfr up` setting CYFR up, before it writes anything, shows the two commands that install and load it and runs them through one `sudo`, as above, asking nothing, since CYFR does not start without it, root reading the profile from `cyfr` itself. `cyfr update` does the same before it stops anything, and takes the profile it replaced off the machine once the new release runs; `cyfr up`, `cyfr restore` and `cyfr access` do the same before anything starts. Stopped at `sudo`'s password prompt (Ctrl-C), nothing is changed, and the sentence names the command to run again, as you typed it.
  - Without a terminal they refuse, naming the one command, `cyfr apparmor-profile | sudo sh -c 'cat > /etc/apparmor.d/<name> && apparmor_parser -r -W /etc/apparmor.d/<name>'`, which is also what to run on another Linux.
  - Docker starts the Locus container only under a loaded profile of that name, and its keeper proves at its own start that it runs under its release's, and otherwise refuses to start, naming that command.
  - On a Linux host whose kernel enforces no AppArmor, as on Docker Desktop, the option is ignored and nothing stands in the place of Docker's masks: the keeper starts, says so once in its log, and alone, never a space, may write `/proc/sys`.
  - `cyfr uninstall` leaves the profile, which every CYFR on the machine may share, and names the command that removes it.

On other systems, install Docker first. The install script installs the `cyfr` CLI only, and the Homebrew cask the CYFR app with its `cyfr`; Docker must be running before `cyfr up`:

- macOS / Windows: install [Docker Desktop](https://www.docker.com/products/docker-desktop/). At a terminal, while Docker does not answer, `cyfr up` setting CYFR up offers to open that page and says what the installer's prompt will be (on a Mac, its login password or Touch ID; on Windows, whether to allow the app to make changes to your device), or, with Docker Desktop installed, says to start it; it then waits, writing nothing, until Docker answers, and goes on. Answered no, it opens and writes nothing.
- Linux: your distribution's Docker packages, or Docker's convenience script for a quick dev install: `curl -fsSL https://get.docker.com | sh`. Then, **if you are not running as root**, add yourself to the `docker` group so the CLI can reach the daemon without `sudo`:

  ```bash
  sudo groupadd docker
  sudo usermod -aG docker $USER
  newgrp docker            # or log out and back in
  ```

```bash
# Install the cyfr CLI via shell script (Linux, macOS, WSL). It takes the
# newest release that is not a pre-release and, while none is published,
# the newest pre-release, and says which it took; CYFR_VERSION=<version>
# names an exact one instead. The installer needs cosign to verify the release's signature: on Ubuntu 26.04
# LTS at a terminal it installs it, saying so first; elsewhere it refuses,
# showing the commands it knows (`brew install cosign` on macOS); without
# it, CYFR_ALLOW_UNVERIFIED=1 verifies the archive's checksum alone.
curl -fsSL https://raw.githubusercontent.com/cyfrworks/cyfr/main/scripts/install.sh | sh

# Or via Homebrew (macOS): the CYFR app with its cyfr, at the newest release
# that is not a pre-release
brew install --cask cyfrworks/cyfr/cyfr

# Set CYFR up and start it (the install script runs this itself at a
# terminal): on Ubuntu 26.04 LTS it first installs Docker if the machine
# lacks it, after saying so and showing the commands, through one sudo,
# asking nothing. It starts CYFR on this computer, with the link for the
# CYFR app on, and prints the ways in:
# the setup link for the CYFR app, the one on this computer, and the
# commands that add a browser on your other devices. CYFR keeps its files
# in its folder, ~/cyfr, or the absolute folder CYFR_FOLDER names
cyfr up

# Set CYFR up: open the setup link and sign in with your account, or
# create it there (your name, your recovery code, your passkey); that
# makes you its first person and its administrator. Prism, your
# athanor's chat, is there from then on.

# Set Aqua up in Set up Aqua on the Aqua page: the way to a first answer
# with no key and no sign-in is in step 3 of "CYFR on a server, the CYFR
# app on your computer", above.

# Grant a reagent the vault entries it needs: on Compendium (a page
# of the dev view: Settings, Preferences, Mode), open r:local.openai and
# choose Grant access

# This command line calls CYFR with an API key: make one on the API Keys
# page (the preset "Build reagents and tinctures" also registers and builds)
export CYFR_TOKEN=cyfr_sk_...

# Scan bundled entries and auto-pull their dependencies
cyfr register

# Run what you granted: a reference, one of its functions, its arguments
cyfr run r:local.openai model:chat/chat@1.0.0#models

# Learn more about other commands
cyfr -h
```

`cyfr up`, where CYFR's folder holds no CYFR, is the first run: it downloads CYFR's files into its folder and pulls the server images: `docker-compose.yml`, `Caddyfile`, `keeper.seccomp.json` and `container.seccomp.json` (the seccomp profiles Locus and every other service run under), `.env.example` and Locus's own env example, WIT interface definitions, the `aqua/` soul and scrolls, and the included guides ([configuration-guide.md](configuration-guide.md), [integration-guide.md](integration-guide.md), [reagent-guide.md](reagent-guide.md), [tincture-guide.md](tincture-guide.md), [identity-guide.md](identity-guide.md), [devices-guide.md](devices-guide.md)). A scroll is a set of written instructions Aqua follows. It writes `.env` from `.env.example` and mints the stack's keys into it: `CYFR_SECRET_KEY_BASE`, the keyring `CYFR_CRYPTO_KEYRING` that seals CYFR's secrets at rest, `CYFR_LOCUS_BACKENDS_KEY`, the runtime root `CYFR_LOCUS_RUNTIME_ROOT` with the `LOCUS_RUNTIME_KEY` derived from it, and `CYFR_LOCUS_BUILDS_KEY`, so builds are on, and the setup token `CYFR_SETUP_TOKEN`. It asks nothing of how CYFR is reached: CYFR starts on this computer, with the link for the CYFR app on, and its ending shows the ways in (see [Setup](#setup)). It starts CYFR and prints the setup link, `<CYFR address>/setup#<token>`: the page signs you in with your account, or creates one, and that makes you its first person (see [Signing in, and what a first sign-in needs](#signing-in-and-what-a-first-sign-in-needs)). [`cyfr access browser`](#how-cyfr-is-reached) adds a browser address afterwards. On Ubuntu 26.04 LTS it installs Docker first when the machine lacks it, as above; on other systems it does not install Docker. The scaffolded `docker-compose.yml` is the full self-hosted stack — `cyfr` (the one endpoint on `:4000`: Prism, API, MCP, tinctures), `locus` (the one Locus: its runtime role runs reagents, its builds role is behind `cyfr build compile`, and its backends role runs programs: MCP servers and the harnesses people and brains drive) behind its egress guard `locus-guard`, and the proxy that lets other devices reach CYFR: `tailscale` (Tailscale Serve, for a tailnet address) or `caddy` (TLS and the reverse proxy at `:80`/`:443`, for a domain address); `cyfr up` brings up the first three, and the proxy CYFR's browser address selects. See [Deploy to a Server](#deploy-to-a-server) for the same stack on a VPS.

## Prism — the web face

**Prism** is CYFR's one web face, at CYFR's address, on its own machine `http://h-<16 letters and digits>.localhost:4000` (the same origin as the API — one endpoint, one login), and it is one screen: `/` lands on your canvas, and everything else opens over it without leaving it. A canvas is the tincture beneath the others: what fills your screen. Your athanor is your own place, and nobody else sits in it, though whoever runs the machine CYFR runs on can read what it keeps there (Legal → Privacy says who can read what): in your daily thread with Aqua, one a day, every message addresses Aqua — the same thread on your phone and your laptop. Aqua writes its work there as cards: tasks, notes and the questions it asks you. On the thread's canvas you answer a question or dismiss a card, and **Edit** changes a card's title and text; an answer once sent stands, so to change it, ask Aqua to ask again. A thread Aqua opens for a piece of work may take a better title and a canvas that fits the work, and you ask Aqua to change either. People talk in shared threads: a title, its people, each equal, and their messages with attachments. Nothing runs in a shared thread — no Aqua answers there. A pair is a shared thread of two, made by clicking a person in the chat (anyone you share a thread with is there); it ends when either person leaves, and clicking again starts a new, empty one. Your own Aqua opens from the shelf in a panel over whatever you are looking at — a private thread in your own athanor that reads your shared threads when you ask about them, or the one the chat has open with each message when you tick it; what it reads there, other people's words included, goes to your model provider — and a line from it reaches a shared thread only when you say it aloud — a deliberate, attributed copy. Sign in on a phone and "Add to Home Screen" — Prism installs like a native app.

Around the canvas:

- **Chat** — on the shelf along the bottom: your pairs and your shared threads, with how many hold messages you have not read: a panel on a desk, a sheet that fills the screen on a phone. A thread opens in place. **New thread with people** names a title and people. A shared thread's header holds its people, adding someone by name, an invitation link, rename, leave and archive. The athanor's **Aqua** page at `/a/<athanor>/aqua` holds the soul, its crew, its scrolls, the pinned page and the notes drawer. A scroll Aqua proposes waits in its thread as a card until you press **Save as scroll**, and a file it proposes beside a scroll of yours, a script or a reference, until you press **Save file**: the card shows the whole file, or a file that is not text by its size and digest, and marks a script as one that runs in your programs' sessions. What Aqua keeps out of a thread is a note — the `notes` tool's `keep`, `pin`, `list`, `read`, `search` and `forget` — and a schedule with `keep_outcome` in its metadata files each run's output as one.
- **The crew** — who Aqua hands a job to. A crew member is a file under `aqua/crew/`: a brain (a model reagent, or a coding harness such as Claude Code, which runs as itself in its program's folder on your own plan), what it is good at and what to avoid, and the brain's options from what the brain itself declares. It has no prompt of its own: CYFR tells every member how a job arrives and where its reply goes, and the job Aqua hands it names the scroll to follow. A crew file that still holds instructions below its header is refused, and Aqua's page says how to keep them as a scroll. A crew file's header takes these fields:
  - `title`, the name it shows;
  - `description`, what it is good at, which Aqua reads when it hands a job, and `avoid`, what never to hand it;
  - its brain, named once: `brain_ref`, a model reagent by its reference (`r:local.openrouter`), or `program`, the name of the athanor's program row it runs in;
  - `model`, the model it asks for (for a program, one its harness lists);
  - `options`, what the brain declares that every request sets (for a program, its `effort` and its `access`);
  - `disabled: true`, which takes a shipped member out of the crew;
  - and no `tools` list: one refuses the file, since every member is offered the soul's tools.

  Aqua's prompt lists the members whose brain is ready, and `crew.ask` hands one a job: the member works it in a thread of its own under yours, holding every tool Aqua holds, and what it replies comes back to Aqua on your thread. You speak to Aqua alone: name a member for a job and Aqua hands it to that member, and a member's thread is there to read, not to write in, and its **Stop** ends the job the member works and those waiting behind it: Aqua reads that you stopped them, and nothing starts because of it.

  Aqua and a crew member may make, change, pause and remove a schedule from a turn as you do on the **Schedules** page: one that holds a line for Aqua, at one time (`at`) or by cron, fires in the thread it was set from as Aqua's turn, whose line names who set it, and Aqua hands that member the job again; one set in a daily thread fires in the daily thread of the day it fires. The page offers repeating times and cron; a schedule at one time is set through the `schedule` tool's `create`, by Aqua, a crew member or your own call from a signed-in session. The **Schedules** page names who set each schedule and where it fires, and you change or remove it as your own.

  How a job is done is a scroll any of them reads, named by its pack and its name: CYFR's own pack, `cyfr`, ships `cyfr:builder`, `cyfr:artisan`, `cyfr:planner`, `cyfr:research` and `cyfr:web` beside `cyfr:canvas` and `cyfr:capability-acquisition` (**Scrolls**, below).

  No crew member ships, and connecting a brain makes none: in **Set up Aqua** on the Aqua page, **New crew member** opens the form that makes one, where you name it, choose a brain you connected, pick its model from that brain's own list, its effort where that model lists efforts and, for a coding harness that offers more than one, its **Access**, and press **Make crew member**; a member is its brain, model, effort and access together, and what it is good at and what to avoid are yours to write there or on its card; **New crew member** makes more, several on one brain if you like. Making a member and choosing the one Aqua runs on ask nothing: every member works under Aqua's grant.

  A member on Claude Code, OpenAI Codex, Antigravity, OpenCode or Cursor runs its program in the program row named `claude-code`, `openai-codex`, `antigravity`, `opencode` or `cursor` (**Installing a harness**, under Programs). OpenAI Codex takes CYFR's tools when it first works in a thread and keeps those for that thread: a tool added to the soul's list later reaches it in a thread it starts afresh, and one taken off is still refused. Once it starts a helper agent of its own, its usage is counted as partial, since Codex does not say whether its count holds the helper's. A post it had taken when it stopped may be missing from what it kept: the thread then says that post is not handed to it again.

  Aqua and every crew member are offered the tools the soul's file lists (`tools` in `aqua/aqua.md`), one action an entry (`files.read`, the provider's own search `native_search`, or an outside server's `server:tool`) and no wildcard: for every action of a tool, list each one, and add a new action yourself when a later release brings it. The Aqua page shows that list as **What Aqua may use**, in groups: each of your MCP servers with its tools, then its resources and its prompts, each off until you switch it on there, then each of CYFR's own tool families by its name, Browser, Search and Scrolls. A group's switch turns all of it on or off at once, an entry no brain would be handed says why, and any switch asks for Aqua's grant again before its next turn. Opening the page asks each MCP server that is on what it offers, starting one that is not running, and a server that does not answer says so in its group, with **Ask again**.

  An outside server's tool is offered like CYFR's own, to a member on an API brain or a coding harness alike, as `server__tool`, and each of its calls goes through CYFR, which holds the server's credentials: Aqua's grant names each server the list names, with exactly the tools listed of it, shown on its sheet and not chosen there. A server's tool is handed only while that server lists it and the grant covers the server as it is set up now, and only when every brain can carry it whole:
  - names of letters, digits, `_` and `-` (neither holding `__`, the server not ending in `_` nor named `mcp`, the tool not beginning with `_` nor named `resources` or `prompts`), 64 characters in all as `server__tool`;
  - a description of at most 16,384 characters and a definition of at most 131,071 bytes;
  - and no argument named `result`, `error`, `action` or one CYFR stamps on a call.

  A server's resources and prompts are two more of its entries, `server:@resources` and `server:@prompts`, offered as `server__resources`, which lists the server's resources with their templates and reads one by its uri, and `server__prompts`, which lists its prompts and gets one with its arguments: each is handed only while the server declares it, a binary resource is named by its type and size rather than read out, and each is granted only by naming it, whole, so a grant of a server's tools by `*` covers neither, and a server's resources are granted all or none, its prompts likewise.

  The **Aqua** page sets each member's brain, options and lines. A member on a coding harness has an **Access**, one of the choices the harness's driver offers, named in its words and shown only where the driver offers two or more; today each harness offers one (Claude Code its default mode, OpenAI Codex, Antigravity, OpenCode and Cursor full access with no approvals), so no Access is shown and the member runs with that one. Access is the harness's own setting, not a limit of CYFR's: CYFR answers the harness's permission questions with allow, and every member, on a harness or an API brain, can use every tool it is offered. A member on Claude Code, OpenAI Codex, Antigravity, OpenCode or Cursor also has the MCP servers you set up in that program itself, beside CYFR's tools: they are the program's own, so their calls do not go through CYFR, and neither the soul's list, a grant nor a member's access decides what they do.

  Aqua has no brain of its own: it runs on the crew member its card names under **Runs on**, with that member's brain, model and options, and a new athanor's Aqua runs on no one until you choose one there or in **Set up Aqua**. The member Aqua runs on still takes jobs of its own under its own name.
- **Scrolls** — A scroll is a set of written instructions Aqua follows. Scrolls are procedures kept in packs, each pack a folder under `aqua/scrolls/` as its author published it, in the Agent Skills layout (`skills/<name>/SKILL.md` and the files beside it), and each scroll named by its pack and its name, `mine:release-notes`. The Aqua page's **Scrolls**, a folded row among CYFR's own under **What Aqua may use**, opens to show the packs as cards: `cyfr`, CYFR's own, which follows CYFR's update and changes only with it; packs you bring in; and packs of your own, `mine` first, where the scrolls you made before packs now live. **Bring in a pack** takes a `.zip` or `.tar.gz` you upload, such as a skill pack from a GitHub repository, and shows one sheet first: its scrolls, scripts, hooks, agents, commands and the MCP servers it would start, and what its scripts can reach in your programs' sessions; **Bring in** keeps exactly the files the sheet showed, and a brought pack is kept as published until you bring in an update, which shows what changed, scripts and hooks first. **New pack** makes a pack of your own with its first scroll; in a pack of your own a scroll has **Edit** and **Delete**, files beside a scroll are written through Files (`aqua/scrolls/<pack>/…`, the same writes the page makes), and a file that begins with `#!` runs. A scroll of a brought pack has **Copy to my pack**. Each card has a switch: a pack switched off is in no index and no program's folder. **Download** gives any pack back as the archive it would be brought in by, to publish wherever you like. Aqua reads the scrolls of the packs switched on with `aqua.skill_get`, from an index in its instructions, and a scroll its author kept from the model (`disable-model-invocation: true`) is left out of Aqua's index and read when a job or another scroll names it. Aqua or a member on Claude Code or OpenAI Codex gets no index: its program loads the packs as its own skills (**Installing a harness**, under Programs).
- **The gear** — on the shelf: the settings, the Dashboard's pages, opened over the canvas while its tinctures keep running, with the drawer (the top bar's menu, on every screen size) listing them: **Aqua**, **Files**, **Vault**, **Schedules**, **Webhooks**, **API Keys**, **Programs**, **Settings**, **Tips**, **Legal**. The × goes back to the canvas. **Tips** holds short answers to what the first screen leaves out — Aqua's first answer, changing the canvas and asking Aqua to change it, Aqua's cards and workspace threads, the two modes, letting people in, API keys and scripts, where a failure is explained — each with a "Show me" that opens the page or the canvas it talks about. Connect a model to Aqua in **Aqua**'s setup, which opens while Aqua has none: it lists every installed brain with what it needs, a key someone shared with you first; each brain you tick is one step, its grant sheet taking your key, and CYFR then asks the brain for its models and shows what the provider answered. The shipped model reagents name their connection on each request; CYFR attaches the key in the host, and the reagent receives no key.
- **Canvases** — A canvas is the tincture beneath the others: what fills your screen. Prism's screen (`/a/<athanor>`) shows your canvases, each your own page, written in HTML, CSS and JavaScript like any tincture and showing what it reads, with the tinctures you open over them, each a window, a tile at an edge or full, arranged as you leave it. Each workspace thread opens as its own canvas, at its own address (`/a/<athanor>/workspace/<id>`), with Aqua's browser view of it in a window beside your tinctures. Move between canvases with Ctrl+Alt+←/→ while no tincture is active, a swipe on the shelf along the bottom, or a press on a thread in Aqua's panel; only the canvas you are looking at reads and acts. A canvas changes nothing in CYFR but its own preferences and what a control its grant names does, run as you on your tap, such as the standard canvas's **Pause** and **Resume** on a schedule and **Retry** on a failed run a schedule or a feed started; what it reads can leave your browser as any tincture's can. Ask Aqua for a canvas and it writes one (`canvas.write`) as a new version; your browser validates the version before it shows it, keeping the version it replaces. A **feed** runs one function of an installed reagent on an interval, and a canvas reads its results by the feed's name; Aqua can bind one, and the **Schedules** page lists and removes them. A canvas that does not start, or whose page stops, is replaced by the standard canvas while your windows and Aqua stay as they are, with one line offering to try it again or restore its last working version.
- **`lite` / `dev`** — a per-person preference in Settings, not an edition. `dev` adds the developer views — **Executions**, **Activities**, **Enforcements**, **Compendium**, **Builds**, **Registry**, **Reports** — in a sidebar with live indicators; in `lite` their pages open by their address alone (`/a/<athanor>/compendium`): its menu and Search leave them out. `lite` is everyone's default but the administrator's, who starts in `dev`.
- **⌘⇧K** — the command palette, also from the drawer's Search… row.

Tinctures are private by default: they open inside Prism, for the people signed in to your CYFR. No page in Prism, the CYFR app or the command line makes a tincture public yet. The `profile` tool's publish walk ([integration-guide.md](integration-guide.md)) does, under a person's own signed-in session, which none of them hands to a program; an API key cannot finish it. A public tincture is served at `<address>/t/@<namespace>/<publisher>/<name>` to anyone, and revoking its last active public profile makes it private again.

## Project Layout

After the first `cyfr up`, CYFR's folder looks like this:

```
~/cyfr/
├── configuration-guide.md # Every setting the server reads, with its default
├── integration-guide.md   # How to use CYFR as your app backend
├── reagent-guide.md        # Full guide to building reagents
├── tincture-guide.md       # Guide to building tinctures
├── identity-guide.md       # Your account at every CYFR: name, keys, recovery code, signing in
├── devices-guide.md        # Adding devices to your account and confirming sensitive changes
├── docker-compose.yml      # Self-hosted stack: cyfr, locus and its guard (+ tailscale for a tailnet address, caddy for a domain)
├── Caddyfile               # The reverse proxy of a domain address: everything → cyfr's proxy listener
├── keeper.seccomp.json     # The seccomp profile Locus runs under (see "Execution workers")
├── container.seccomp.json  # The seccomp profile every other service runs under (see "Execution workers")
├── .cyfr/                  # How CYFR is reached, as `cyfr` keeps it: the stack's lock, the change in flight and recent outcomes (git-ignored; no snapshot holds it)
├── .env                    # The stack's keys and config, written by `cyfr up` (do not commit)
├── .env.example            # The starting .env: the first run's keys and the deployment choices
├── .env.locus.example      # Locus's own settings, one file for every role (copy to .env.locus)
├── .gitignore
├── LICENSE, LICENSES/, FAIR_SOURCE.md   # The license notices
├── wit/                    # host.wit: cyfr:host, what CYFR offers a reagent (developer reference)
├── aqua/                   # The Aqua template every athanor is given: aqua.md (the soul), rules.md, scrolls/
└── data/                   # ALL runtime state — one directory, .gitignored
    ├── cyfr.db             # Vault entries, consents, execution records
    ├── cache/              # Immutable cached artifacts (OCI blobs)
    ├── system/             # Server-internal scratch (health probes)
    ├── shared/             # One tree per shared thread: its attachments
    └── athanors/           # One tree per athanor — each person's own
        └── <athanor id>/
            ├── entries/    # {publisher}/{kind}/{name}/{version}/, the kind its letter
            │   └── local/
            │       ├── r/       # Bundled reagents: files, http, openai, openrouter, and your own
            │       └── t/       # Bundled tinctures: the canvas, the examples, and your own
            ├── aqua/       # The athanor's own Aqua: the soul, its crew, its packs of scrolls
            ├── threads/  # Chat attachment files
            ├── notes/      # What was kept out of a thread — host-only, no guest scope
            ├── payloads/   # Retained execution inputs and results — host-only, by digest
            ├── staging/    # Content staged for a fenced publication — host-only, by digest
            ├── objects/    # Each guest object's generations — host-only, read through its row
            └── data/       # Files reagents store — their `data/` scope, and yours
```

> Every folder exists from the moment the athanor is provisioned. The Files
> page (and the `file` tool) shows the tree the way a phone shows its files:
> `data/` is yours to fill and clear, `entries/` and `aqua/` hold shaped
> units whose files you edit in place, `threads/` holds the files of Aqua's
> threads, which you may read and delete there, `notes/` is read there and
> managed on its own page, and the server's own storage
> (`payloads/`, `staging/`, `objects/`, the seed, the cache) is not a folder at all.

On **Files**, pick files under `data/` and choose **Send a copy** to offer
a snapshot to someone you share a thread with. They accept or decline
it in their **Inbox**, choosing a folder under `data/` in their focused
athanor (the default is `data/inbox/<sender slug>/`). Later edits do not
change the offered bytes. Outgoing offers can be withdrawn until accepted;
acceptance keeps the copy even if the sender later removes theirs. The
Inbox shows copies still landing and a notice when delivery fails.

> The seed bundle every athanor starts from rides inside the container image
> (under `CYFR_SEED_PATH`, mounted so `./aqua` replaces its `aqua/` root) and
> is copied into each athanor when it is provisioned — a scaffolded project
> carries no `entries/` directory. Your athanor's copies of the bundle and
> your own reagents and tinctures live together in its tree under `entries/`.

## Using Reagents and Tinctures

An entry's reference is `kind:publisher.name:version`. The kind is one letter, `r` for a reagent or `t` for a tincture, and there is no other spelling; a reagent and a tincture may share a name. The version is optional — omit it and the server resolves to the latest installed version.

A reagent is called by one of its functions, with its arguments as a JSON object. A function's name is the interface it is exported from, `#`, and the function: `api#read`, or `model:chat/chat@1.0.0#chat` for a function of a published interface. `cyfr inspect` lists a reagent's functions, each with the schema of its arguments and its result.

```bash
# Versionless (recommended) — resolves to latest installed version
cyfr run r:local.http api#read --args '{"url": "https://example.com"}'

# Tinctures use the same reference format
cyfr inspect t:local.weather-lookup:0.2.0

# Pinned to a specific version
cyfr run r:local.http:2.0.4 api#metadata --args '{"url": "https://example.com"}'

# Search for available reagents and tinctures in the registry
cyfr search <query>

# Pull an entry and its dependencies from the registry
cyfr pull r:acme.weather
```

Reagents and tinctures ship bundled under the `local` publisher: the files,
http, openai and openrouter reagents, the canvas and example tinctures. Each
athanor gets its own copy when it is provisioned, and a newer shipped
version is offered on the Compendium page and pulled with
`cyfr pull r:local.<name>`. Entries from other publishers arrive from the
registry with `cyfr pull`. Use `cyfr list` / `cyfr search` to see what's
available (`--kind r` or `--kind t` narrows either), then grant one on the
Compendium page: open it and choose **Grant access**.

```bash
# Run what you granted
cyfr run r:local.http api#links --args '{"url": "https://example.com"}'

# Install another reagent from the registry
cyfr pull r:acme.supabase
```

The grant sheet walks the consent flow: it shows what the reagent asks
for, lets you pick a vault entry for each need, renders exactly what you
are approving, and records it as an immutable consent revision. A grant
made to the reagent's line, with no version, covers each later release
that asks for nothing different; a release that does, or any other build
under a grant pinned to one version, asks for the grant again. Its grants are listed under it
on the Compendium page, each with **Revoke**, which takes it back,
effective on the next run; `cyfr profile list <ref>` shows them too.

The **Vault** page stores each entry with the hosts, scheme, port, methods
and paths it may be sent to. Entries are attach-only by default; disclose
one only when a reagent must read its fields. A provider's default
suggests a choice on the grant sheet and binds nothing by itself. Each
binding has its own lifetime: standing, until a time, or once under one
root run. **Share** offers an attach-only API key or bundle whose
destination names its methods and paths to everyone on this CYFR or to one
shared thread you sit in, with optional daily caps per person and in total. The
people it is offered to see it under **Shared with you** and pick it on
their own grant sheet, and CYFR attaches the key to their requests without
disclosing it. **Shared by you** lists your shares with today's use, where
you change a share's audience or caps or revoke it. A platform admin's key
shared with everyone is what a new person's Aqua uses at first sign-in when
it fits. Entering or rotating a key, sharing one, or widening who it is
shared with requires fresh confirmation.

## Build Your Own

CYFR builds reagents and tinctures. The fastest path is to scaffold and iterate locally, then push what you made to the registry.

### Reagents

```bash
# Scaffold a new reagent (creates directory, manifest, WIT, starter Rust source)
cyfr new reagent my-api
# Creates the scaffold inside your athanor's storage: data/athanors/<athanor>/entries/local/r/my-api/<version>

# Compile (auto-registers the reagent)
cyfr build compile r:local.my-api:0.1.0

# Run one of its functions
cyfr run r:local.my-api api#greet --args '{"name": "world"}'
```

The development loop is: **edit source → `cyfr build compile <ref>` → `cyfr run <ref> <function>`**. A reagent is a plain Cargo crate for `wasm32-wasip2` that imports what it uses of `cyfr:host` and exports typed functions of its own; each compile saves `reagent.wasm` with the crate's `wit/` folder, auto-registers the reagent with its functions, and cleans build artifacts; `cyfr pull` or `cyfr register` pulls a published dependency it lacks. A Rust build is locked to the reagent's `Cargo.lock` after its first build; compile with `--resolve` after changing a dependency.

A version's **Push** on the Compendium page pushes a local entry to the registry under your **personal namespace**, the name your account holds at cyfr.run ([identity-guide.md](identity-guide.md)) — `r:local.my-api` is pushed as `r:<your-name>.my-api`. **Sync push tokens** on the Registry page mints and stores your push tokens by a request you sign with your passkey in a new tab. A sign-in mints none: it asks the registry only for the name your account holds, while this CYFR has no name for you, and stands whatever the answer. A push whose namespace has no stored token, or whose token the registry revoked, refuses and says to sync your push tokens on the Registry page.

### Tinctures

Tinctures are CYFR's frontend kind of entry — sandboxed HTML/JS/CSS pages managed by the runtime. They run inside Prism (private, authenticated — over your canvases in **Canvas**).

```bash
# Scaffold a static HTML/JS/CSS tincture; it needs no build, and the scaffold registers it
cyfr new tincture stock-dashboard

# Scaffold a React + TypeScript + Vite tincture under a name of its own, and build it, which registers it
cyfr new tincture stock-chart --template react
cyfr build compile t:local.stock-chart:0.1.0

# Open it from your canvas in Prism (the athanor in focus is in the URL)
open http://h-xxxxxxxxxxxxxxxx.localhost:4000/a/@alice   # your CYFR's private address, as cyfr up prints it

# Check whether it is publicly reachable at /t/@alice/local/stock-dashboard
cyfr tincture visibility get local stock-dashboard
```

**Data.** Tinctures are self-contained frontends — CYFR serves their web content, not a database. Pull backend data at runtime by calling reagents through the injected `cyfr` SDK; if you need static seed data, ship a JSON file (or any served type) as a static asset and read it client-side.

**SDK.** The `cyfr` SDK is injected into every tincture's entry page — no script tag needed. The shell hands each frame a credential of its own; the SDK sends it to the endpoint as a bearer, and reaches only what the manifest declares:

```javascript
// Call a declared reagent's function with its arguments: it resolves with the
// function's result, an err case included; CYFR's own refusal rejects
const quote = await cyfr.invoke("r:local.my-api", "api#quote", { symbol: "AAPL" });

// A declared system action, and a declared stream (close() ends it)
await cyfr.action("tool.action", {});
const feed = await cyfr.stream("mcp_servers.changes", null, ({ event, data }) => console.log(event, data));
feed.close();

// Shell verbs: title, close, open another tincture; ready when loaded. A secret
// is typed into the shell, never the page: cyfr.credential(name) resolves with {saved}
cyfr.title("Stock Dashboard");
cyfr.ready();
```

The [Tincture Guide](tincture-guide.md) is the full reference.

Vanilla tinctures are simple static frontends; the React template gives you Vite + TypeScript out of the box. If you make file changes outside the normal build flow, run `cyfr register` to rescan local entries.

### Fork an Entry

```bash
# Pull a published reagent into your local cache
cyfr pull r:acme.sentiment:1.0.0

# Fork it into your local namespace
cyfr fork r:acme.sentiment:1.0.0 --name my-sentiment

# Same idea for tinctures
cyfr fork t:acme.stock-dashboard:1.0.0

# Rebuild your local fork
cyfr build compile r:local.my-sentiment:1.0.0
```

Forking is useful when you want to customize an existing reagent or tincture instead of starting from scratch. Pull it first, and make sure the published entry includes source code. For tinctures, the fork starts from the source files rather than any local runtime `data.db`.

If you prefer a guided workflow, you can also use **Prism**'s **Aqua chat** to build reagents and tinctures interactively. Aqua has access to the guides, file operations, build/execution tools, and setup flows, so with a capable model configured it can handle a large share of the scaffolding and iteration for you quickly.

> See [reagent-guide.md](reagent-guide.md) and [tincture-guide.md](tincture-guide.md) for the full guides on building reagents and tinctures. See [integration-guide.md](integration-guide.md) for app-backend patterns and tincture data flows.

## External MCP Servers

Connect external MCP-compatible servers (Context7, GitHub, custom tools) to make their tools available alongside CYFR's built-in tools. Add one on the **Programs** page: its definition is a JSON object, such as `{"url":"https://api.githubcopilot.com/mcp/"}` for GitHub or `{"url":"https://mcp.notion.com/mcp","headers":{"Authorization":"vault:notion-key"}}` for Notion. A server at a private address, this machine's own or one on its local network, is refused unless whoever runs the machine covers its address in `CYFR_PRIVATE_EGRESS_TARGETS`, as that setting's row in [configuration-guide.md](configuration-guide.md) says, and `localhost` there is CYFR's own container, not the machine.

```bash
# Test the connection
cyfr mcp test github

# List all connected servers
cyfr mcp list

# Server tools appear as github:tool_name in your tool list
```

A reagent's chain calls a server's tools by those names once its grant covers the server. From outside a chain, by `cyfr call github:tool_name`, the API or `/mcp`, a server's tools are reached only when its config sets `"console": true`; without it the call is refused and names the setting.

Header values support vault references (`vault:ENTRY_NAME`, or with a scheme,
`Bearer vault:ENTRY_NAME`) — the named vault entry's single field is resolved at request
time, after the scheme when there is one, so credentials stay encrypted at rest and never
appear in the server config. The entry's destination must cover the server's URL: a
definition whose header names an entry it does not cover is refused at create, at update
and again when it connects. A definition names only its own athanor's entries,
never a key shared with you.

## Deploy to a Server

CYFR is self-hosted as a small `docker compose` stack:

| service | what it is |
|---|---|
| `cyfr` | the one endpoint on `:4000`: Prism (chat + console, a PWA), API, MCP, tinctures; its host API on `:4300` takes the runtime's host calls, each signed with its attempt's call key, and its reports, signed with the worker service's dispatch key, from the `locus` network alone |
| `locus` | the one Locus, built from `Dockerfile.locus` as the `cyfr-locus` image: its keeper, `cyfr-locus`, starts a role process for each role whose key `.env` holds, each under a user of its own, in a space of its own, with its own run folder, its own memory and processor bounds and a channel to the keeper that reaches its own spawns alone. The **runtime** (`:4200`) runs reagents as cyfr assigns them, each subtree in a runner, the Rust program `cyfr-runner`, under a uid of its own, holding the keys of the attempts it runs and no tenant state; see [Execution workers](#execution-workers). The **builds** role (`:4100`) compiles reagents and tinctures, each build under a uid and a memory bound of its own, whenever `CYFR_LOCUS_BUILDS_KEY` is set, as the first `cyfr up` writes it; see [Builds](#builds). The **backends** role (`:4101`) runs the programs an athanor defines — `npx` MCP servers (filesystem, github, …) and the harnesses people and brains drive — each process under a uid and a memory bound of its own, its lines going to and from CYFR; the `homes` volume holds the folders programs keep; see [Programs](#programs). No role sees another's key, processes, files, port or spawns. A role that dies has its spawns retired and starts again alone; the keeper's own end, or its guard's loss, ends all three roles and every spawn, and the container starts again |
| `locus-guard` | Locus's egress guard: the same `cyfr-locus` image running `cyfr-locus guard-control`, holding `NET_ADMIN` alone, in a network namespace of its own that `locus` shares, and the one member of the `locus` network beside cyfr, under the name `locus`. It makes each role process's, each build's and each program session's one route out of its space before it starts, so a build reaches public hosts and the private hosts `CYFR_PRIVATE_EGRESS_TARGETS` names, a program the hosts its row names or, with none, public hosts and those private hosts, the runtime's role process cyfr's host API, and none of them another space; `locus` starts only once the guard is healthy, with every rule installed |
| `caddy` *(profile: `domain`)* | TLS terminator and reverse proxy of a domain address, forwarding to cyfr's proxy listener. Started only when `CYFR_BROWSER=domain` in `.env` |
| `tailscale` *(profile: `tailnet`)* | Tailscale Serve for a tailnet address: HTTPS at the machine's tailnet name, forwarding to cyfr's proxy listener; its loopback SOCKS5 proxy lets this device's own browser reach that address. Started only when `CYFR_BROWSER=tailnet` in `.env` |
| `link` *(profile: `link`)* | the link service, `cyfr-link` on the `cyfr` image: the server's end of the link, the private way in for the CYFR app from any network, through a relay, with no browser address and no Tailscale account. Only installations on the server's device list can open a connection. It shares a socket's directory with `cyfr` alone and no network, and keeps the relay region it first chose in a volume of its own, `link-state`, so the link stays the same. Started while `CYFR_LINK=on` in `.env`, as the first `cyfr up` writes it |

Every server has a private address, `http://h-<16 letters and digits>.localhost:<CYFR_PORT>`, which the public half of the tunnel key the first `cyfr up` mints names (`CYFR_LINK_PUBLIC` in `.env`): its own machine reaches it there whatever its browser address, the box's screen and the CYFR app on that machine among them, and a browser there resolves every `.localhost` name to the machine itself. A server's browser address, `CYFR_BROWSER` in `.env`, is one of four kinds:
- **none**: no browser address: this computer only, at its private address. Prism at `http://h-<16 letters and digits>.localhost:4000/`.
- **tailnet**: your devices on Tailscale; also runs tailscale (`--profile tailnet`). Prism at `https://<machine>.<tailnet>.ts.net/`.
- **domain**: a domain, for anyone who signs in; also runs caddy (`--profile domain`). Prism at `https://<your domain>/`.
- **proxy**: a domain your own proxy serves (nginx, a tunnel, a NAS's proxy), for anyone it lets through, who signs in; runs no Caddy, and publishes cyfr's proxy listener on this machine's loopback at `CYFR_PROXY_PUBLISH` (default `127.0.0.1:4001`) for your proxy to forward to. Prism at `https://<your domain>/`.

None is the base, and Tailscale, Caddy and your own proxy are add-ons: the first `cyfr up` writes none into `.env`, with every setting it implies, and [`cyfr access browser <kind>`](#how-cyfr-is-reached) adds or changes a browser address afterwards, with the address and the tailnet machine, the certificate email or the proxy listener's publication. `cyfr access status` shows it. `cyfr up` selects the proxy's profile from `CYFR_BROWSER`. Whatever the kind, cyfr serves on its loopback listener, `:4000` on this machine's loopback alone; a browser address adds the proxy listener its proxy forwards to, which only `proxy` publishes, on this machine's loopback.

Beside any of these, the **link** is the CYFR app's own way in from any network, with no browser address and no Tailscale account: the `link` service holds this server's end and reaches out through Tailscale's free relays, opening no port. The first `cyfr up` turns it on (`CYFR_LINK=on`), `cyfr up` prints the link, with its QR code at a terminal, `cyfr access link` turns it off or on, shows it or gives it a new key, and only installations on the server's device list, under **Devices** in Prism's shell, can open a connection through it; removing one cuts it off at once (see the [devices guide](devices-guide.md#the-link)). An admitted installation is told the public address and port the relay sees, never this machine's addresses on your network; the CYFR app offers its own, so one on the same network reaches this server directly where this machine can reach it. Paste the link into the CYFR app's **Connect** and allow the request it shows under **Devices**.

There is **no censorship-circumvention layer** here — Tailscale and Caddy give you TLS, not unblockability; if your network actively blocks endpoints, put this stack behind a separate obfuscated transport.

### Prerequisites

- A Linux VPS (or any Docker host) with Docker + the Compose plugin: **Docker Engine 28 or later on a cgroup v2 host**. On Ubuntu 26.04 LTS at a terminal, `cyfr up` setting CYFR up installs them from Ubuntu's archive when your account cannot reach Docker. Locus holds every runner, build and backend to bounds of its own, and all of them together to one memory bound, in cgroups `cyfr-locus` makes, which needs the container's `security_opt: writable-cgroups=true` (in the shipped `docker-compose.yml`; it adds no capability). Without it — an older engine, a cgroup v1 host, or the option removed — nothing runs unbounded and nothing runs: `cyfr-locus` refuses to start, saying it can make no cgroup group for a role, and the container restart-loops, so no reagent runs, every build is refused as `unavailable`, and no program starts.
- A core limit of 1 for every container: the shipped `docker-compose.yml` gives each service `ulimits: core: 1`, soft and hard, at which a crashing process's memory reaches neither a core file nor the host's core collector where the host's `kernel.core_pattern` is a pipe (Ubuntu's apport, systemd-coredump); at a limit of 0 a pipe is given its whole memory. `cyfr-locus` and its guard set the same limit first at their start. Where the container's hard core limit is 0, which they cannot raise (a `ulimits: core: 0` of your own, the engine's `default-ulimits` in `daemon.json`, or `LimitCORE=0` in the engine's unit), each refuses to start, saying so, and the container restart-loops: start the container with a core limit of 1. Where the host's `kernel.core_pattern` names a socket (`@…`), no core limit keeps a crashing program's memory from the host's collector: `cyfr-locus` warns of it at its start, and a pipe or file form of the host's pattern keeps it from the collector; a pattern it cannot read is logged as unread.
- A host that allows unprivileged user namespaces, and Locus under the shipped seccomp profile: every role process, runner, build and program session gets a user, network and IPC namespace of its own (see [Execution workers](#execution-workers)).
- Size: 2 processor cores, 4 GB of memory and 20 GB of free disk run CYFR for a few people. Idle, the stack holds under 1 GB of memory. Under load cyfr grows up to its bound of 2 GB, and all of Locus's work shares one bound: the machine's memory less a reserve of 2304 MiB for CYFR itself (the cyfr container and the screen) and 800 MiB for Locus's services, so a machine that builds reagents and runs several programs at once wants 8 GB or more ([configuration-guide.md](configuration-guide.md#compose-only-variables)). A machine of about 4 GB runs programs and reagents, and builds only where its kernel reports at least 3,944 MiB of memory (`MemTotal` in `/proc/meminfo`): a build needs 800 MiB, and one that reports 3,712 MiB has 568 MiB for builds and programs beside the warm runner. Their processor bounds are 4 cores for cyfr, 4 for the runtime and 2 for builds; more cores let more run at once. Each runner has one processor, which a run's children share; `LOCUS_RUNTIME_RUNNER_PROCESSORS` gives each runner more, up to what the machine and the runtime's share hold. A release's images take about 3 GB; `cyfr update` pulls the next release's beside them and leaves the old ones (`docker image prune -a` removes them once no container uses them), and the data grows with what people keep.
- For a domain address: a domain pointing at the VPS. For a tailnet address: a Tailscale account. For your own proxy: the proxy, on this machine, forwarding to CYFR's proxy listener. With no browser address: nothing extra.
- Firewall: **domain** opens `80/tcp`, `443/tcp` (+ `443/udp` for HTTP/3). Whatever the kind, CYFR publishes `4000/tcp` on `127.0.0.1` only (`CYFR_PORT` changes it). With **proxy**, it also publishes its proxy listener at `CYFR_PROXY_PUBLISH`, an IPv4 loopback address, and opens no port to other machines: your proxy does. With **tailnet**, CYFR also publishes SOCKS5 `1055/tcp` on `127.0.0.1` only, for the device's own browser; it opens no port to other machines. This is a general proxy on this machine's loopback for the device's own browser; a program on this machine can reach through it whatever the sidecar can reach. The link publishes and opens no port: it connects out to Tailscale's relays, over `443/tcp` and STUN on `3478/udp`.

### Setup

Use the `cyfr` CLI — `cyfr up` downloads `docker-compose.yml` + `Caddyfile`, writes `.env` with the stack's keys minted into it, and brings the stack up:

```bash
# Install the CLI (on Ubuntu 26.04 LTS the installer installs cosign to
# verify it, saying so first; elsewhere it installs the CLI only):
curl -fsSL https://raw.githubusercontent.com/cyfrworks/cyfr/main/scripts/install.sh | sh
#   …or, on a Mac, the CYFR app with its cyfr:  brew install --cask cyfrworks/cyfr/cyfr

cyfr up          # the installer runs it at a terminal: installs Docker on Ubuntu 26.04 LTS if missing,
                 # downloads compose + Caddyfile, writes .env and its keys,
                 # starts cyfr + locus and its guard (and the proxy of a tailnet or domain address)
```

CYFR keeps its files in its folder, `~/cyfr`, or the absolute folder `CYFR_FOLDER` names. `cyfr up`, `cyfr down`, `cyfr access`, `cyfr update`, `cyfr backup`, `cyfr restore`, `cyfr uninstall` and `cyfr access screen on` act on that folder whichever directory they run in. The folder holds a CYFR once it holds `docker-compose.yml` and a `.env` that says how CYFR is reached; where it holds none, or a first run not finished (the files the first run lays down first, its compose file and `keeper.seccomp.json`, with no `.env` that says how CYFR is reached), `cyfr up` is the first run, which goes on from what is there, `cyfr update` updates the program alone, `cyfr down` and `cyfr uninstall` act on a first run not finished, and every other command refuses, naming `cyfr up`. A folder that cannot be looked at, such as one under a file, is refused by every command, naming it and why, and nothing is written anywhere. A relative path you give one names a file in the directory you are in.

`cyfr up` where CYFR's folder holds no CYFR is the first run. It makes the folder when it first writes to it, so a first run refused before it writes, interrupted at sudo's password prompt or while it waits for Docker, or answered no where it offers Docker's installer page leaves no folder behind. One computer holds one CYFR: where Docker holds another CYFR's stack, running or stopped by `cyfr down`, the first run, `--enterprise` too, is refused before it writes anything, naming that CYFR's folder (or, when no container of it is left to name it, the name Docker gives that stopped CYFR after its folder) and saying that a `cyfr` command acts on that CYFR with `CYFR_FOLDER` set to its folder. Each image it pulls is one line, `Pulling <image> ...`. It asks nothing of how CYFR is reached, at a terminal or with none (`--no-interactive`, `CYFR_NO_INTERACTIVE` or no tty), nor does the CYFR app's **Set up and start** or a hosting machine's: `.env` says this computer only, with the link on, and [`cyfr access browser <kind>`](#how-cyfr-is-reached) adds a browser address afterwards. Then it starts CYFR.

An interrupt (Ctrl-C) before CYFR begins to start ends the first run, starting nothing: it says it was interrupted, that CYFR's setup in its folder is not finished and that `cyfr up` finishes it (once `.env` is written, that CYFR is set up there and `cyfr up` starts it). Until then, every command but `cyfr up`, `cyfr down`, `cyfr uninstall` and `cyfr update`, which updates the program alone, refuses with that sentence; `cyfr down` stops what the setup started, or says nothing of CYFR runs, and `cyfr uninstall` takes it off as it takes a finished one. Once CYFR has begun to start, an interrupt does not stop it: the start runs to its end, and the run ends saying so; while no one is set up on CYFR, that last line says to run `cyfr up` again, which prints the setup link. Run again, `cyfr up` keeps the files and keys there and pulls what is missing.

The first person is made in the CYFR app, in a browser or on the machine's own screen, never from the terminal alone: an account's key is a passkey or a device's key, and a terminal holds neither. With no browser address, as the first run leaves CYFR, the start ends on the ways in, the link first, the way in from any other computer:

```
CYFR server started.
From any other computer, with no account and no port opened, open CYFR in the CYFR app.
To set up its first person from the CYFR app, scan this code there or paste this setup link: cyfr://link/1/4000/<…>/setup#<token>
<its QR code>
  Prism on this computer: http://h-<16 letters and digits>.localhost:4000/
Open http://h-<16 letters and digits>.localhost:4000/setup#<token> to set up its first person.
To open CYFR in a browser on your other devices, run one of:
  cyfr access browser tailnet: your devices on Tailscale. Needs a Tailscale account.
  cyfr access browser domain --domain <domain>: anywhere on the internet. Needs the domain's DNS to name this computer, and its ports 80 and 443 open.
  cyfr access browser proxy --domain <domain> --proxy-hops <count>: through a proxy of your own. Needs it to forward to 127.0.0.1:4001 on this computer.
```

What a tailnet address needs of you is under **A tailnet address** below. Every start prints `CYFR server started.` and the ways in. With no browser address, every start says them as above: the link, Prism's address on this computer, how the first person is set up while no one is, and the three commands that add a browser address. With one, Prism's addresses on this computer and in a browser come first, then how the first person is set up while no one is (with a tailnet address, `Open <setup link> on your phone or laptop, with Tailscale on, to set up its first person.`), then the link. With the screen on, the setup line is `Now run sudo reboot. This screen opens setup at power-on.` until the screen runs, then `Setup is on this screen (Ctrl+Alt+F1).` While the link for the CYFR app is on, it comes with its QR code at a terminal, the setup link while no one is set up, or, when the link is not ready within a minute, as a line saying so, which names `cyfr access link show`. On a machine whose screen could show CYFR and does not, at a terminal, the last line is `To show CYFR on this machine's own screen, run cyfr access screen on.` Where CYFR is set up, `cyfr up` first prints `Added to .env: <names>.` when it added keys `.env` lacked. Every start, the first run's among them, pulls the images the stack starts that this machine lacks before anything starts, each said as the first run's pulls are, with Docker's progress at a terminal (`--no-pull` skips this), and so does `cyfr access browser` for the images its new address starts, such as Caddy's for a domain; where every image is there it says nothing more and reaches no network. The images are the ones the stack's configuration starts, `docker-compose.override.yml`'s included. A start whose pull fails ends there, before the start, naming the image in Docker's words and saying to check the network and run `cyfr up` again (in the CYFR app, to press **Try again**); a failed pull of an image a service builds (`build:`) is a warning, and the start builds it.

The first run mints every key the stack needs into `.env`: `CYFR_SECRET_KEY_BASE`, the keyring `CYFR_CRYPTO_KEYRING` (for a new `.env` alone: CYFR does not start without it, and nothing derives it), `CYFR_LOCUS_BACKENDS_KEY`, the [execution worker](#execution-workers)'s root `CYFR_LOCUS_RUNTIME_ROOT` with the `LOCUS_RUNTIME_KEY` derived from it for the worker's service id (`wrk_locus` unless `.env` names another `LOCUS_RUNTIME_SERVICE_ID`), the [builds](#builds) key `CYFR_LOCUS_BUILDS_KEY`, and the setup token `CYFR_SETUP_TOKEN`, which nothing removes. It also assigns [`CYFR_CORS_ALLOWED_ORIGINS`](#cors-allowlist) the empty allowlist, which admits no cross-origin caller and which the shipped stack's same-origin clients never notice. Where CYFR is set up, `cyfr up` adds only the keys `.env` lacks and never rewrites one: with no root and no service key it mints both, with a root alone it derives the service key from it. A service key with no root beside it, or one the root beside it does not derive, is refused with a sentence naming the fix, and nothing is written.

<details><summary>Prefer a source checkout?</summary>

```bash
git clone https://github.com/cyfrworks/cyfr ~/cyfr-checkout
# the checkout is CYFR's folder: every cyfr command acts on it, from any directory,
# while CYFR_FOLDER names it (set it in your shell's profile to keep it)
export CYFR_FOLDER=~/cyfr-checkout
cd "$CYFR_FOLDER"
cp .env.example .env
cp apps/locus/keeper/seccomp/keeper.json keeper.seccomp.json
cp apps/locus/keeper/seccomp/container.json container.seccomp.json
# edit .env:
#   CYFR_SECRET_KEY_BASE — `openssl rand -base64 48` (at least 64 bytes; a blank or shorter value refuses the boot)
#   CYFR_CRYPTO_KEYRING — `printf '{"primary":"k1","keys":{"k1":"%s"}}' "$(openssl rand -base64 32)"`
#   CYFR_BROWSER, CYFR_HOST — none and localhost, as .env.example has them;
#                          `cyfr access browser <kind>` writes another kind's settings
#   CYFR_LOCUS_BACKENDS_KEY — `openssl rand -hex 32`
#   CYFR_LOCUS_RUNTIME_ROOT      — `openssl rand -hex 32`
#   LOCUS_RUNTIME_KEY     — `env CYFR_LOCUS_RUNTIME_ROOT=… mix cyfr.locus.runtime_key wrk_locus`
#                          (see "Execution workers" for the openssl equivalent)
#   CYFR_LOCUS_BUILDS_KEY — `openssl rand -hex 32`
#   CYFR_SETUP_TOKEN      — `openssl rand -hex 32` (unset, no first person can be set up)
#   CYFR_LINK_KEY, CYFR_LINK_PUBLIC — the tunnel key, and on a host with AppArmor
#                          CYFR_LOCUS_APPARMOR with its profile loaded, which `cyfr up` writes:
#                          run `cyfr up` in place of the copy above, and .env gets every key here

# with the CLI, as for any CYFR:
cyfr up
# …or, with no browser address and without it, outside the supported path (see "How CYFR is reached"):
docker compose up -d
```
</details>

Once you are set up, open the address `cyfr up` prints (on the server's own machine its private address; from your other devices its browser address), sign in, and you're in your athanor's chat. "Add to Home Screen" installs it as a PWA (works on phones too). With a browser address the proxy forwards everything to cyfr's proxy listener — Prism, `/api`, `/mcp`, `/auth` and `/t` on the same origin. The `cyfr` endpoint (`:4000`) is always published on `127.0.0.1` so the `cyfr` CLI and a local browser work from the host.

**CYFR on the machine's own screen.** On Ubuntu 26.04 LTS on amd64 or arm64, where no display manager has the screen, `cyfr access screen on` shows CYFR on the machine's own screen: it runs the CYFR app on this machine, self-contained. The first run asks nothing of it: at a terminal, while the screen does not show CYFR, every start ends on `To show CYFR on this machine's own screen, run cyfr access screen on.` `cyfr access screen on` asks nothing, since you typed it: it says what it does and shows the commands that install labwc, wvkbd and swayidle from Ubuntu, the CYFR app of this cyfr's release unless the app's own cyfr already answers that release, its package's checksum read from the release's signed checksums before anything is shown and the package downloaded first and checked against it (`Downloading the CYFR app, release 0.6.0 for amd64, and checking it against the release's signed checksums.`), and a service that takes tty1 from the login prompt at the next boot; it runs them through one `sudo`, and Ctrl-C at `sudo`'s password prompt stops it with nothing changed. `cyfr access status` says whether this machine's own screen shows CYFR, now or from the next power-on. A first start then ends with `Now run sudo reboot. This screen opens setup at power-on.`, or, once the screen runs, `Setup is on this screen (Ctrl+Alt+F1).` At power-on the CYFR app, one frameless window covering the screen above an on-screen keyboard, opens the box's own pages, which the app's own cyfr serves on this machine's loopback alone, at `http://127.0.0.1:7340/`: until CYFR answers they say how to start it, and Ctrl+Alt+F2 gives a terminal; then they set the box up, with **Set up CYFR** or **Add this box to my account** ([devices-guide.md](devices-guide.md#the-boxs-own-screen)), and from then on ask the box's PIN or passphrase and open Prism with a one-time ticket, locking again after five minutes without input, whatever is playing on it. A lock hides the screen first, confirmed by the compositor's own list of windows: an app that has not hidden its windows 2 seconds after a lock is ended from outside and starts again on the lock page. The screen never starts or stops CYFR, so `cyfr down` stays effective across a reboot. `cyfr access screen off` gives tty1 back to the login prompt and leaves the packages and the app; `cyfr uninstall` removes the app where this cyfr may, and a cyfr the app's package owns leaves its removal to the system's package tool and says so. Where the app is another release than the folder is set to, the screen's pages say so, with the `cyfr update --version <release>` to run, which brings the app to the folder's release. `cyfr update` writes the folder's files that show CYFR on the screen again as its new release writes them, with no `sudo`, and says so; the screen takes them at its next start.

**Setting up from a terminal.** `cyfr setup` opens the CYFR app, whose **Or set up CYFR on this computer** sets CYFR up in CYFR's folder, `~/cyfr`, or the absolute folder `CYFR_FOLDER` names in the app's environment: **Set up and start** does there what `cyfr up` does on a computer with no CYFR and asks nothing ([devices guide](devices-guide.md#the-cyfr-app)); an app already open is shown as it is. It needs the app installed, the `cyfr-desktop` package on Linux, `CYFR.app` in `/Applications` on macOS, the CYFR installer's on Windows, and says `cyfr setup opens the CYFR app, which is not installed here. Run cyfr up at a terminal.` without it; on a Linux machine with no display it says `This machine has no display for the CYFR app. Run cyfr up here instead.`

**Upgrading.** `cyfr update` is the one command for it: it brings the `cyfr` program to the newest release, then the CYFR in its folder to the program's release, and two releases never run side by side on one database.

- **The program.** When the newest release is newer than this `cyfr`, `cyfr update` installs it: the newest published release that is not a pre-release and, while none is published, the newest pre-release, the rule the install script and the server's update notice follow too. It installs it through `brew` for a Homebrew cask install. Where the CYFR app is installed, whichever `cyfr` runs the command, the app is updated whole by its own installer, outside the app: the release's installer for this machine is downloaded and verified against the release's `checksums.txt` signed by the release workflow for that tag; then the elevation it needs is asked for (`sudo` for the DEB, before anything closes; see below for the DEB's update service, which asks none); then the running app is closed, or on the box's own screen the screen's service stopped, so its launcher cannot start the old app while it is replaced; then `apt` installs the DEB, the whole signed app replaces the one in `/Applications` on a Mac, or Windows Installer installs the MSI; then the release the app's own `cyfr` answers is checked, and the app opened again as it was (the box's screen comes back locked). A refused password, an installer that fails or another release installed leaves a working app at its release and the CYFR in the folder untouched, and says what to run again. A `cyfr` installed any other way, by the install script or a download, replaces its own file once the release's archive for this platform verifies the same way, so the command you type is never left behind the app; both downloads verify before anything changes, and the update then says `The CYFR app and this cyfr, <path>, are release <version>.` A `cyfr` inside an app's bundle is never rewritten alone. On Windows, close every other terminal that runs `cyfr` before you update: Windows Installer ends the programs of a terminal in which a file it replaces runs, and only the `cyfr` running the update steps aside for it. On Linux, an update run from a session with no display, such as a terminal over SSH, closes the app on the computer's desktop and cannot open it again from there: open CYFR on the desktop, then run `cyfr update` again. On Linux the app's package carries CYFR's update service, which installs a newer release of the app as root with no password, for an account in the `sudo` group, from a terminal, over SSH, and on the box's own screen alike: `cyfr update` names only the release, and the service refuses one that is not newer than the installed app, downloads the release's DEB itself and verifies it against the release's signed `checksums.txt`, and that it is the app's package at that release, before anything closes, then installs it with `apt` (stopping and starting the box's screen around it), and nothing else. A release it refuses, one that does not verify or is not newer than the installed app, is the update's answer: `cyfr update` says so and stops. Where the service cannot be used, because it is not on the machine, the account is outside the `sudo` group, root cannot download the release (through a proxy only your account knows, say) or the service ends without an answer, and for an older release `--version` names, which the service never installs, `cyfr update` says why and goes through `sudo` as above. A second update started the moment one ends can find the service still finishing the first and goes through `sudo`, saying so. On Linux, an update through `sudo` cut off while `apt` installed the app (a closed terminal, a lost connection, a restart) can leave `dpkg` interrupted, and `apt` then refuses every install, saying so: run `sudo dpkg --configure -a`, then `cyfr update` again. It then goes on as the new program, so the one command finishes the job. Once a release that is not a pre-release is published, pre-releases (`0.6.0-alpha.1`, `1.0.0-rc.2`) are no longer chosen this way: `cyfr update --version <version>` installs exactly the release it names, a pre-release or an older release included, and the install script does the same with `CYFR_VERSION=<version>`. A Homebrew install takes only its tap's release, the newest that is not a pre-release. Where CYFR's folder holds no CYFR, `cyfr update` stops after the program.
- **In the app.** On a desktop, and on the box's own screen while it is unlocked, **Update** at the foot of the app's list of CYFRs opens **Update CYFR** over the CYFR shown: it names the app's release and the newest, and what updating does. Its button runs the same `cyfr update`, by the app's own `cyfr`, apart from the app, which closes, is replaced and opens again at the new release, with **Update CYFR** showing what the update said, kept for this account alone in `~/.cyfr/device/update.log` until the next update; **Update CYFR** opened from the list shows it on request, with when it was last written. On Linux it goes through CYFR's update service where its socket takes your account, and says so; where it does not, and `sudo` would ask for a password, it says why and shows the line to run in a terminal instead. On the box's screen the service stops the screen, installs the new release and starts the screen again, which comes back locked; a lock closes **Update CYFR**. The app's update leaves the CYFR set up on this computer on its release, as `cyfr update` answered no leaves it: once the app has opened again, **Update CYFR** offers that CYFR's change as `cyfr update` shows it, and its button makes the change only where that CYFR's folder, its release and its `docker-compose.yml` are still as they were read for it.
- **CYFR.** In CYFR's folder it then fetches the release's `release.json` and its signature and verifies them: signed keyless by the release workflow of that version's tag, naming that version. Without network access to the release, or with a manifest that does not verify, it refuses and changes nothing more, as it refuses a `docker-compose.yml` without a service named `cyfr` and a service running `ghcr.io/cyfrworks/cyfr-locus` (`cyfr up --force` lays the file down again, keeps `.env` and starts CYFR). `docker-compose.yml` is the release's own: the update replaces yours with the new release's, so an edit of yours is carried over by hand from the snapshot. Before anything stops it compares your file with the one the release CYFR runs shipped, image lines aside; a file you changed is said, its differing lines (no environment value) and, in a sentence of its own, each managed service whose volumes differ, since the stack would start without the data the folders you mount there hold, and it asks `Replace docker-compose.yml with release <version>'s and update this CYFR?` (on a hosting machine, `…and update this machine? Every CYFR it serves stops until the update ends.`), the answer defaulting to no. `--yes` does not answer that question: with no terminal to ask on, the update refuses with the same words. It then shows the release CYFR is on, that the release's `docker-compose.yml` replaces yours, each managed image that changes, by its repository, each image line of yours it does not manage, which the new file does not keep, and where the release notes are, and asks before changing anything (`--yes` makes the change without asking; with no terminal and no `--yes` it shows the change and makes none; answered no, it changes nothing more and exits 0). On a hosting machine (`CYFR_ENTERPRISE=on` in `.env`) it asks `Update this machine? Every CYFR it serves stops until the update ends.`, and on any other `Update this CYFR?`. After the program step has replaced `cyfr`, a no or a refusal says so where it would say nothing changed: `Nothing changed` becomes `Nothing else changed (cyfr itself is now release <version>)`, and `nothing was stopped or changed` becomes `nothing was stopped, and nothing else was changed (cyfr itself is now release <version>)`. A CYFR already on the program's release is not switched again, with no stop and no snapshot: it is started as `cyfr up` starts it and waited for whole, so an update run again after one whose services did not come up waits again. A CYFR on a newer release than the program, by its compose file's tags or by the release its running cyfr reports, is refused before anything stops, since older code never starts over a database a newer release migrated: restore a snapshot of the older release instead. A CYFR whose database was built from another schema than the release's, which its manifest names by fingerprint, is refused before it asks and before it takes the stack's lock, so the refusal changes nothing more: the fingerprint is read through the running cyfr, or offline from its image while cyfr is stopped, in a one-off container that mounts nothing and never pulls, and the refusal says how to start over, since there is no upgrade path between schemas. An answer that does not read refuses as well. Once confirmed, in order, it:

1. fetches and verifies the release's scaffold files, its `docker-compose.yml` and `.env.example` among them, without writing them, and pulls every image the release's `docker-compose.yml` manages by the manifest's digest while the stack still runs; a failed pull changes nothing. It names the storage root it will snapshot as compose resolves it;
2. refuses while a server outside this stack holds a live slot on [its database](#one-server-per-database), whatever its release, naming it;
3. cancels a tailnet join waiting for approval, stops every service, printing how long each took (the update holds the stack's lock, `.cyfr/lock` in CYFR's folder, from before its first docker call to its end, as `cyfr restore` and `cyfr access` do, and `cyfr up` holds it across its own start: `cyfr up` refuses while an update runs, and an update refuses while a start runs), and reads the database's slots with the server stopped: any server still holding one after a lease (15 s) starts the old stack again and ends the update;
4. copies the CYFR into `backups/<timestamp>/`: the database's SQLite file, the storage root, every person's kept folders and `/work` with each program's sign-in (part `homes`, the `homes` volume whole), the relay region the link runs on (part `link-region`, once the link has started), every managed scaffold file the release replaces as it stood (part `scaffold`, the seccomp profiles among them), the keyring, `.env` and `docker-compose.yml` as it stood (part `compose`), with `snapshot.json` written last, so a backup without it is incomplete; before anything stops, the update refuses a snapshot the disk that holds `backups/` has not the room for. `backups/` ignores itself for git, since a snapshot holds the keyring and every program's sign-in; An object store (`CYFR_STORAGE=s3`) is outside the snapshot: it relies on the bucket's own versioning;
5. writes the managed scaffold files and changes `.env` by the two releases' `.env.example` (read from their verified scaffolds, never the folder's own copy, which the first `cyfr up` laid down and no update replaces): a line holding the old release's shipped value, where the new release ships another, takes the new value, a line you set that names a service of the old release's `docker-compose.yml` the new one does not run, as a URL, a host and port or an `id=URL` item of a list, is named by its key, its line and the service, never its value, with the exact edit (the release's host in that service's place, the rest of the line kept) and that CYFR cannot reach that host until each such line is changed and `cyfr up` is run, and left, and a setting assigned more than once is yours, none of its lines changed, and named with its lines. It then writes the release's `docker-compose.yml` in place of yours, its `image:` lines naming `ghcr.io/cyfrworks/cyfr` and `ghcr.io/cyfrworks/cyfr-locus` at the release's version and digest and the bundled caddy and tailscale at their tags and the digest, and says where the snapshot keeps the file it replaced; a failure of either puts the scaffold files and `.env` back from the snapshot and starts the old stack again. It then starts the stack and waits for cyfr's readiness, then, under the settings that start read, for every service of the stack within one 150 s deadline: healthy where it has a health check, running where it has none. A release that fails to start, or a service that does not come up, leaves the stack stopped, since old code never starts over migrated bytes, and the update prints the services that did not come up with `docker compose logs <service>`, the refusal a service's boot logged, the backup's path and `cyfr restore <backup>`.

A second server on the same database is refused at boot, naming the live one. `cyfr up` where CYFR is set up adds a key a newer stack needs that `.env` lacks before it starts, and changes nothing else. From a source checkout without the CLI: `docker compose pull && docker compose up -d` (add `--profile domain` or `--profile tailnet` for a domain or tailnet address; `proxy` cannot be started this way, since cyfr itself publishes its proxy listener), which is outside the supported path (below). Check the [release notes](https://github.com/cyfrworks/cyfr/releases) first: there is no compatibility layer for behaviour, and a release says what it changes for a running server. A database built from an earlier version of the schema is not carried forward: `cyfr update` refuses before it stops anything, and the server refuses to boot on it and names the database to recreate.

**Uninstalling.** `cyfr uninstall` takes CYFR's stack and this program off the machine: it stops CYFR as `cyfr down` does and removes nothing else from CYFR's folder. It shows what it removes and what it leaves, then asks once (`--yes` answers; with no terminal and no `--yes` it removes nothing). After the stop it removes the stack's networks, the tailnet join's among them, and the images its compose file names (one another container still uses stays), the screen service `cyfr access screen on` installed, the CYFR app's package (`cyfr-desktop`) where this program is no package's and the link in `/usr/local/bin` (all as root, through `sudo`: an account outside the `sudo` and `admin` groups is refused before anything is asked, and a refused password changes nothing), and this program, by the path it runs from, with its record of the newest release in `~/.cyfr`, and `~/.cyfr` itself where that record is all it holds (a link there goes as a link, leaving what it links to); a Homebrew install is left to `brew uninstall --cask cyfr`, and the `cyfr` inside the CYFR app's package to the system's package tool (`sudo apt remove cyfr-desktop`), which removes the app and its update service with it: a `cyfr` that is a package's, or may be, leaves the app's package alone and says which command removes it. On a Mac, the CYFR app installed from its disk image is closed and removed from `/Applications` whole, the `cyfr` inside it with it, and its link in `/usr/local/bin`; on Windows the app is Windows Installer's, and the uninstall names its removal (CYFR in Windows' Settings, Apps, Installed apps). A `cyfr` inside an app is never removed alone: it goes with its app. The program or its link stays when the folder holds it, or holds what it resolves to. It leaves every file in the folder as `cyfr down` leaves it (the compose file, the Caddyfile, `.env`, `.gitignore`, the guides, `.cyfr/`, `data/`, `backups/`), the stack's volumes, `~/.cyfr` with this program's settings and this account's device key, and the AppArmor profile, and ends by naming each by its path with the one command that removes it: `sudo rm -rf --` for the folder on Linux, whose `data/` is the containers' user's (on a Mac `rm -rf --`, on Windows `Remove-Item`), `rm -rf --` or `Remove-Item` for `~/.cyfr`, `docker volume rm` for the stack's volumes, by name, and the profile's `apparmor_parser -R`. Each step is said as it is done; when one fails, it says what is gone and what is still here.

### How CYFR is reached

CYFR reached from this machine alone, with no browser address, is the base: the first `cyfr up` makes it so, and `cyfr access browser` adds a browser address. `cyfr access browser <kind>` chooses the browser address of the CYFR in its folder: `cyfr access browser none`, `cyfr access browser tailnet`, `cyfr access browser domain --domain <your domain>` (and `--acme-email <email>` for the certificate authority's account, if you want one), or `cyfr access browser proxy --domain <your domain> --proxy-hops <n>` (or `--proxy-cidrs <addresses>` for whose forwarded headers CYFR trusts, and `--publish <address:port>` for where your proxy forwards to). It shows the change before making it: who will reach CYFR and at what address (`CYFR will be reached by your devices on Tailscale at https://cyfr.<tailnet>.ts.net.`), with the ports a domain opens, then each other setting that changes, before → after, with proxy the trust in its forwarded headers (the one `.env` states when you give none), and what changes when the address changes, unless no one is set up on CYFR yet: CYFR has never started in its folder, or cyfr's log since its start says no one is set up on it. Answering no changes nothing, says what stands (`Nothing changed.`, or after a join `Nothing changed. This machine stays on your tailnet as <name>; run cyfr access browser tailnet again when you want CYFR reached there.`) and exits 0. Once you confirm, or pass `--yes`, it stops the stack and checks it stopped, rewrites `.env`, and starts what was running with the new address, then prints CYFR's address on this computer and its browser address, when it has one, with its QR code (none on a Linux console, whose font cannot draw one). When that start fails, it stops what the new address started, writes the previous one back and starts it, and reports what it reached: CYFR running as before (on this machine only, when its tailnet machine is not ready to serve it), CYFR left stopped when the previous address does not start either, or, when a stop cannot be checked or a write fails, a change to finish with `cyfr access --resume`. `cyfr access status` shows how CYFR is reached, what runs, the proxy's health and the last change's outcome, and changes nothing. On the machine that runs CYFR, the CYFR app's **Ways in** shows and makes a change of the browser address for a CYFR set up there, except this machine's first join of a tailnet, which is this command's ([devices guide](devices-guide.md#the-cyfr-app)).

A change holds the stack's lock and keeps its progress in `.cyfr/` in CYFR's folder. When one is interrupted, by a closed terminal or a restart, run `cyfr access --resume`: it finishes the interrupted change under the lock and reports what happened. The next `cyfr up`, `cyfr update`, `cyfr restore` or `cyfr access` does the same before anything else.

A start that leaves CYFR answering on this machine only, because its tailnet machine is not the one `.env` names, has not joined, or has HTTPS certificates off, exits with status 3 and says what to do; Tailscale Serve stays closed until `cyfr access browser tailnet` serves CYFR on the tailnet again.

**Choose the address once.** A new browser address, from another tailnet name, another domain or another kind, means every browser signed in at the old one signs in again and each command line that named it connects to CYFR at the new one anew; what is signed in at the private address, on the server's own machine, stays; your people's accounts and passkeys stay as they are, since they live at the account service: [devices-guide.md](devices-guide.md#when-cyfrs-address-changes) lists what changes. On a CYFR that never started, the change ends on `Next: cyfr up. Then open <setup link at the new address> to set up its first person.`, and on a running CYFR no one is set up on, on the setup link at the new address as `cyfr up` says it. When CYFR shows on the machine's own screen, `cyfr access` changes nothing of the screen: the screen reads the folder each time it starts, and a running screen whose folder now names another address starts again there.

**A tailnet address.** These steps are yours, once:

1. Create a Tailscale account, and install the Tailscale app, signed in, on the phones and computers that will reach CYFR.
2. In the Tailscale admin console's DNS page, turn on MagicDNS and HTTPS certificates. Without HTTPS certificates the machine joins, but CYFR is not served on the tailnet, and `cyfr access browser tailnet` says what to turn on.

`cyfr access browser tailnet` then joins this machine to your tailnet, first pulling the image the join runs where this machine lacks it, said as every pull is (`--no-pull` on the first run skips it): open the link it prints and approve the machine within the 10 minutes the link's line names, which the join waits (on a machine with a display it opens it in the default browser, unless `--no-open` is given), or join it with an auth key, read from the file `--tailscale-auth-key-file` names and never written to `.env` or a log. CYFR is then at `https://<machine>.<tailnet>.ts.net/`, through the `tailscale` service, with no port opened to other machines. Its SOCKS5 proxy on `127.0.0.1:1055` lets this device's own browser reach the same address through the sidecar. That connection enters through Serve's proxy ingress and carries no loopback-ingress authority.

- **Certificate names are public.** Every HTTPS certificate's name, the machine's full tailnet name included, is published in public certificate logs. Before it asks `Join it?`, `cyfr access browser tailnet` says so: `This computer's name on Tailscale becomes public: its HTTPS certificate is listed in logs anyone can search.` Use a randomized tailnet name and a neutral machine name: `cyfr`, unless `--hostname` gives another.
- **The name is the address.** Renaming the machine gives CYFR a new address (above). `cyfr access browser tailnet --new-node` replaces this machine's tailnet identity, so CYFR can take another name; remove the old machine on the admin console's Machines page.
- **Tailscale's hosted service** hands out the tailnet's keys. Tailnet Lock limits that trust, and CYFR's own sign-in applies either way: CYFR reads no Tailscale identity header, so everyone who reaches CYFR still signs in.

**A domain address.** `cyfr access browser domain --domain <your domain>` serves CYFR at `https://<your domain>/` through the `caddy` service, which obtains its certificate over ACME. The domain must point at this machine, and ports 80 and 443 must be open (see [Prerequisites](#prerequisites)). Once the change is made, `cyfr access browser domain` resolves the domain from this machine and says `Done.` only when it resolves; otherwise it says that no one reaches CYFR there, and no certificate is issued, until the domain's DNS names this machine.

**Your own proxy.** `cyfr access browser proxy --domain <your domain>` is for a proxy you already run on this machine (nginx, a tunnel's client, a NAS's proxy), which serves `https://<your domain>/` and its certificate itself. The address you give is the one the browser shows, port included: a proxy on port 8443 is `--domain cyfr.example.com:8443`. A page at any other address cannot open CYFR's live connection, so its buttons do nothing, and CYFR's log says which address the page was at. CYFR starts no Caddy and publishes its proxy listener on this machine's loopback, at `127.0.0.1:4001` unless `--publish` names another IPv4 loopback address and port; point your proxy there, passing the `Host` it serves, the `X-Forwarded-For` and `X-Forwarded-Proto` headers, and the WebSocket upgrade (`Upgrade` and `Connection`), with buffers that hold CYFR's response headers: a canvas's run to about 4.7 KB, more than nginx's default buffer on a platform where it is 4 KB rather than 8 KB, and a response whose headers outgrow the buffer answers 502 Bad Gateway, as this nginx site on port 8443 does:

```nginx
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}

server {
    listen 8443 ssl;
    server_name cyfr.example.com;
    ssl_certificate     /etc/ssl/certs/cyfr.example.com.pem;
    ssl_certificate_key /etc/ssl/private/cyfr.example.com.key;

    location / {
        proxy_pass http://127.0.0.1:4001;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
        proxy_buffer_size 32k;
        proxy_buffers 8 32k;
        proxy_busy_buffers_size 64k;
    }
}
```

With that site, `cyfr access browser proxy --domain cyfr.example.com:8443 --proxy-hops 1` gives CYFR the address `https://cyfr.example.com:8443`; on port 443, leave the port out. The proxy listener is the only listener whose forwarded headers CYFR trusts, and only as you state: `--proxy-hops` is how many proxies stand in front of CYFR (1 for your proxy alone), and `--proxy-cidrs` lists the addresses they connect from instead; the command writes the one you give to `.env` as `CYFR_TRUSTED_PROXY_HOPS` or `CYFR_TRUSTED_PROXY_CIDRS`. Given neither, it takes the trust `.env` states already, and with none the change is refused, and so is a start. Your proxy reaches CYFR through Docker's published port, so CYFR sees Docker's address rather than your proxy's: the hops are the setting to state. **A stated limit:** every program on this machine that can connect to the published port counts as your proxy: CYFR sees Docker's gateway as the peer and cannot tell one local program from another. With `CYFR_TRUSTED_PROXY_HOPS=0` no forwarded address is believed, and every caller counts as one address. With one hop or more, or a `CYFR_TRUSTED_PROXY_CIDRS` that covers Docker's gateway, any such program chooses the client address CYFR uses for its per-address limits and for an API key's address allowlist. Credentials are still required either way, and the scheme is the listener's, not a header's. Any other kind publishes no proxy listener.

**The supported path.** `cyfr up`, `cyfr access`, `cyfr update` and `cyfr restore` run Docker Compose themselves, with checks of their own. They hold the stack's lock. They clear every `COMPOSE_*` variable from their environment, select the files and profiles from CYFR's settings, and refuse a `.env` that sets a `COMPOSE_*` variable, since Compose would read it to choose the stack's files, project or services behind cyfr's back. They refuse a compose file that sets an access setting in the `cyfr` service's `environment:` or drops its `env_file: .env`. They open Tailscale Serve only once the tailnet machine is the one `.env` names. And they make a change of browser address one journaled change, which the next of them recovers if it is interrupted. Running `docker compose` directly is outside that path and skips all of these. The server's own boot check stays either way: a release refuses to start on access settings in `.env` that contradict each other, with the sentence that names the fix.

### Programs

The **Programs** page lists two kinds of row. A **tool server** elsewhere (`"transport": "http"`) is an MCP server CYFR reaches at its URL. A **program** (`"transport": "program"`) runs in Locus's backends role instead: a command the athanor's admin defines (in your own athanor, that is you), run by the backends role as a process whose lines go to and from CYFR, which signs every message to the service. Every program is the same kind of row; its **mark** says how it is spoken to:

- **`mcp`** — an MCP server that launches with `npx -y …` or any command. CYFR's MCP client speaks to it over the process's lines, and its tools surface as `<row>:<tool>` — `github:search_repositories`, … — on CYFR's tool list.
- **`driven`** — a program a person or a brain runs: a coding harness such as Claude Code or OpenAI Codex, which a crew member runs as its brain with its own tools, on your own plan, its command starting with the harness's driver (`cyfr-claude-code`, `cyfr-codex`).

Adding a program from Prism:

1. Open **Programs** in the drawer and click **Add program**.
2. Give the program a name (e.g. `github`), the command (e.g. `npx -y @modelcontextprotocol/server-github`), how it is spoken to (MCP here), and its env, one `NAME=value` per line. A credential is always a vault template — `GITHUB_PERSONAL_ACCESS_TOKEN=vault:github-token`, naming a single-field disclosed entry on the **Vault** page (an attach-only entry is refused at create and when the program starts); only `NODE_ENV`, `LOG_LEVEL`, `TZ`, `LANG`, `LC_ALL`, `NO_COLOR` and `DEBUG` may hold a literal, and a command may never name a vault entry, because every process of the program's own session can read its command line.
3. Confirm the program: CYFR shows its whole definition — the command, the mark, the folder, the hosts, the bounds, and each environment name with the vault entry it names (`GITHUB_PERSONAL_ACCESS_TOKEN=vault:github-token`; a literal by its name alone) — and makes the row once you confirm it with your passkey or paired device. The confirmation is bound to that definition: it makes no other.
4. On first use the backends service starts the program and CYFR asks it for its tools. Aqua uses them like any other external MCP tool.

Over MCP, the same program is `mcp_servers.create` with `{"name":"github","config":{"transport":"program","mark":"mcp","command":"npx -y @modelcontextprotocol/server-github","env":{"GITHUB_PERSONAL_ACCESS_TOKEN":"vault:github-token"}}}`, in a session signed in on the screen, confirmed the same way. A program is one command and one environment: a package that bundles several MCP servers is a row for each server, each with its own name, folder and tools.

**Edit** on an expanded program replaces its whole definition, at the version it was read at, and keeps its folder. Every edit that changes the definition — its command, mark, folder, hosts, bounds, or any environment variable, a literal's value included — is confirmed as an addition is, and every grant that uses the program asks again; saving it unchanged asks nothing. Making a program a tool server elsewhere removes it as a program. **Remove** is confirmed too, and its confirmation says, before you give it, that the program's sessions end, its folder goes with it, and which grants that use it, to run it or to call its tools, will ask again.

A program a crew member runs as its brain shows its **Version** and **Sign-in** as its last start or update reported them, `—` while none has (OpenCode's Sign-in reads `No sign-in needed` until a report says it is signed out: its own free models need none), and its **Crew**, the members that run on it; opening the page asks the program nothing. **Update** on its row runs the program's own updater in its folder and says what it did: `Already the newest: 2.1.337`, `Updated from 2.1.323 to 2.1.337`, or the updater's own words when it failed. It asks no confirmation and ends no session: a turn already running finishes on the version it started with. An update whose answer did not come says so and claims nothing; the version shows again after the program's next start. **Reset folder** forgets the version and the sign-in with the folder. **Add program** starts with **Program**: None, or one of the five programs CYFR drives, which fills the form with that program's row; when a row already has its name, the name is left for you to give, so one program can have a second row.

**Installing a harness.** CYFR ships a driver for five programs a crew member can run as its brain, and names each one's row and command once, the driver and then the program where its vendor's installer leaves it:

- `claude-code`, which runs `cyfr-claude-code claude`;
- `openai-codex`, which runs `cyfr-codex codex`;
- `antigravity`, which runs `cyfr-antigravity agy`;
- `opencode`, which runs `cyfr-opencode ~/.opencode/bin/opencode`;
- `cursor`, which runs `cyfr-cursor cursor-agent`.

The first time the program's terminal opens, its vendor's own installer installs it into the program's folder there, in front of you, and then the program starts; a program that is missing when a crew member's turn starts it is not installed then, and the turn says to check its command on the Programs page. Each driver reads its program's version before it runs it, and a program older than the first version its driver was proved against does not start. The program's own updater updates it, as its vendor ships it. The programs are yours and each installs itself: CYFR's image carries none of them, only what CYFR runs itself, Aqua's browser among it. You may also define a row by hand.

The setup on the **Aqua** page lists them among the programs and keys: ticking one offers **install `<name>`** while the athanor has no row of that name, the Programs page's form with the row as it will run, its command shown and editable. Accepting asks you to confirm the program once, makes the driven program that keeps its folder and opens its terminal in that folder, where you sign it in as the program asks:

- Claude Code and Antigravity show an address and ask you to paste back the code its page shows.
- Codex shows its own choices there, and its Sign in with Device Code shows an address and a code to enter at it.
- OpenCode works with its own free models unsigned, which OpenCode's own service serves, so what Aqua or a member sends on one goes to OpenCode under its terms. To use a provider of yours, **Open** it with the words `auth login` and connect one: a key provider asks for its key, and ChatGPT shows an address and asks for the address your browser was sent back to.
- With Cursor, **Open** it with the word `login` and open the address it shows, in any browser, to sign in with your Cursor account.

**Back to Aqua** returns to the setup, where the program can be chosen for a crew member.

Opening the page asks each installed program once for its models, which says whether it is signed in (OpenCode's says neither, since its own free models answer with nothing signed in), and CYFR asks one again when you choose it under **New crew member**, where one that says it is signed out offers **Sign in**, or press **Edit** on a card. A program reads signed in or signed out only as it answered the page's own ask, installed when its answer said neither, and OpenCode then no sign-in needed, **Checking…** while it is asked, and **Not checked**, with **Try again**, when no answer came; an error or a busy CYFR never reads as a sign-out, and a **Sign in** you press goes ahead of the checks the page has not started. A member whose program is signed out is greyed, with **Sign in**, which shows the program's terminal on the Aqua page, the one still running when there is one, and asks the program again when that terminal ends, and **Change**.

In the sessions CYFR starts, Claude Code and OpenAI Codex load the packs you switch on (**Scrolls**) as their own skills, beside yours, from a read-only folder of the session: Claude Code each pack as a plugin, named by its `.claude-plugin/plugin.json` or else by the pack's name, and Codex each pack's `skills/`. The program and its model decide what to use, and a Claude Code plugin of yours named like a pack gives way to the pack in those sessions. A program's own terminal loads none of them, and Antigravity, OpenCode and Cursor read the packs through CYFR's index.

- **Antigravity** reaches CYFR's tools through a socket only its own session reaches, by a server named `cyfr`, or `cyfr-2` and on where a server of your own in the program already has that name, so none of yours loses its place, and has three lacks of its own:
  - its usage is counted as partial, since it does not count the title it asks its model for;
  - a message you send while it waits on one of CYFR's tools goes in when its turn ends;
  - and when a thread is deleted, its session's own files are removed but its title and summary stay in Antigravity's own index of sessions, which CYFR never writes.
- **OpenCode** reaches CYFR's tools the same way, and calls them, as it calls every MCP server's, from code it runs in its own tool `execute`: the thread shows what is running, each step as a sentence. Its lacks:
  - CYFR's instructions reach it as the opening of a thread's first message, not as its system text, and a change to them reaches a session already made the same way;
  - its usage is counted as partial, since it counts neither the title it asks for nor a helper agent's work;
  - when a helper agent of its own finishes after its turn, OpenCode works on by itself and the thread does not show that work, though its next turn knows it;
  - and when a thread is deleted, OpenCode deletes the session itself, though its words can stay in the free space of its database until it reuses it.

  A command you run on its terminal, `auth login` among them, leaves OpenCode's own background server running in that terminal's session, which ends with it.
- **Cursor** reaches CYFR's tools the same way. Cursor starts the servers of your own `~/.cursor/mcp.json` only once you approve each on its terminal, with the words `mcp enable <name>`, since the program works in its own folder, which Cursor reads as a project of its own; CYFR approves nothing for you, and CYFR's own server needs no approval. Its lacks:
  - CYFR's instructions reach it as the opening of a thread's first message, not as its system text, and a change to them reaches a session already made the same way;
  - its usage is unknown, since it reports none;
  - a message you send while it works goes in when its turn ends, since Cursor would stop the turn for it;
  - CYFR names its server when a thread first starts, so a server of yours added later under that very name gives way to CYFR's in that thread, and yours is back in the next one;
  - and a turn that failed, which Cursor ends as if it had answered, is shown as an error only when Cursor said nothing else in it, so a turn that failed after it began shows Cursor's own words as its answer, and a reply that is nothing but words of exactly that form is shown as an error.

**Kept folders.** A program's folder (its row's `home`) is `scratch` — made for each process and scrubbed when it is retired — or `kept`: the row's own folder, made when the program first runs and removed with the row, so a program stays signed in and keeps what it fetched. Each person has one disk on the `homes` volume, under one uid of theirs that no other person's disk or pool is given: every kept program of theirs has its folder on it, and all of them share its `/work`. The program runs with its folder as `HOME` and finds what it or you install first: its `PATH` is CYFR's drivers, then the folder's `.local/bin`, then `/work/.local/bin`, where `npm install -g` puts a tool for all the person's programs, then the image's. A person's programs trust one another: a tool one installs in `/work` runs with the sign-in of the program that uses it, and none sees another's folder. A program is signed in when it says so, and you sign it out and in again in its terminal. No CYFR process reads a kept folder but the snapshot's read, which archives every kept folder whole for `cyfr backup` and `cyfr update`, and the restore's write, which puts them back. A kept folder is removed with its row and by **Reset folder** (`mcp_servers.reset_home`), which leaves it empty; neither ends the person's other programs or touches `/work`, and the disk, its `/work` and its uid stay when every folder is gone. An archive removes nothing: a person denied keeps their disk whole, so when they are let in again they find their files and their programs still signed in. Every snapshot `cyfr backup` and `cyfr update` take holds every person's kept folders and `/work`, with each program's sign-in, and `cyfr restore` puts them back as they stood. The keeper refuses to start over a disk's record it cannot trust, naming its file in the `.disks` folder of the `homes` volume, which Docker names after CYFR's folder, `<folder>_homes` (`docker volume inspect <folder>_homes` shows where it lies, a folder only root reads). Each record there, `<name>.json`, names the athanor whose disk it is, and the disk lies beside the `.disks` folder under the same name: the folder `<name>`, or, on a machine that runs each person's programs in a computer of their own (below), the image `<name>.img`. With CYFR stopped (`cyfr down`), remove that record and that disk, then run `cyfr up`: that person's programs sign in again on a new disk. A disk holds every kept folder of its person's and their `/work`, and removing it removes all of them. An archived person's disk is removed whole from Settings instead (**Remove disk**, under the allowlist below). A record whose `form` is `none` is such a removal not yet finished, which the keeper tries again at its next start: never edit one by hand, since a record it cannot trust stops it from starting.

**A program's terminal.** **Open** on any expanded program runs its command, followed by the words you type after it, on a terminal in CYFR's own frame on the Programs page: the frame names the program, and nothing the program writes reaches beyond the terminal — it sets no title, writes no clipboard, rings no bell, and an address it prints opens only when you click it, an http or https one alone. The program belongs to you, not to the page: reload the page or open it in another tab and you see the same running screen, and leaving ends nothing. What reaches the program is what you type and the terminal's own answers to the program's standard queries, such as where the cursor is; nothing the program prints makes the terminal send text the program chose. It ends when it exits, when you **Close** it, after a day with nothing attached and nothing printed unless you mark it **Keep running when no one watches**, when its program is changed or removed, or when you no longer have access to the athanor; signing out of a browser ends nothing. When it ends, its screen stays as it was, to read, beside why it ended, until you close the frame. The expanded program lists your running sessions of it, to show again or close. CYFR stores nothing of what passes through it and logs none of it, not even the words you typed after its command.

**A program in a turn.** Aqua and its crew run a program for a turn on a terminal of the turn's own (`program.start`), and the run ends with the turn: the turn waits on it with `program.wait` as long as it takes, which answers once the program prints more and pauses, or ends, and `aqua.wait` waits until a time. A message you send while the turn waits ends the wait early: the turn reads it and may wait again, and the run goes on meanwhile. A wait holds its turn, and a crew member's program, in memory until it ends; a restart of CYFR ends the run, and the turn learns that it ended.

**Bounds.** Every program's process is held to the same memory bound, which no one sets or types: half of the memory CYFR keeps for the work it runs, and never under 384 MiB. A program's row may set a kept folder's disk bound (`home_max_bytes`; without one the `homes` volume is the only bound); `/work` has none but the volume's, which every person's disk shares. The programs share the pool's memory with all of Locus's work (`LOCUS_CORE_RESERVE_BYTES` in `.env`), which admits each in turn: a program is counted at the larger of what it uses and 384 MiB for its first ten seconds, then at what it uses (in a person's own computer, below, each program is held to half of the computer's memory, and the computer is counted for what it holds, as said there), and one athanor's within the `athanor_program_memory_bytes` setting (unset, no ceiling but the pool's). A program that finds no room waits up to 17 seconds, while idle work gives way, and is then refused as busy; one that could never fit is refused at once. A kept folder is measured every 10 s while its program runs: at its bound, or when it cannot be measured whole, its processes are ended and the folder refuses to start a program until it is reset.

Defining or changing a program — `mcp_servers.create` and `update` — takes a person signed in on the screen, in Prism or on the box, and a fresh confirmation as above. A definition decides what runs and where it sends the vault entries it names, which is a person's decision like granting a vault entry to a reagent. An API key holding `admin` can list, inspect, test, refresh, restart, enable, disable and delete programs and tool servers, but defines none; removing a program asks the key's person to confirm it, and only a person signs a program in.

How it holds together:

- **One key.** `CYFR_LOCUS_BACKENDS_KEY` (32 random bytes as 64 hex digits) is in `.env`; the first `cyfr up` generates it and compose gives it to `cyfr` and, as `LOCUS_BACKENDS_KEY`, to `locus`, whose backends role starts only with it, and cyfr refuses programs without it (and `CYFR_LOCUS_BACKENDS_URL`, which compose sets). The disks' uid range and root are the keeper's `--kept-homes` flag in the image's entrypoint (`Dockerfile.locus`), whose root must be the folder's own path: the keeper refuses to start over one that crosses a symbolic link, naming where it leads.
- **Nothing of CYFR's on disk.** The backends service persists nothing of CYFR's: no definition, no credential, no line. CYFR sends a server's definition when it is first used — its env resolved from the vault and sealed to that server and that service lifetime — and again for every running server when the service restarts. When CYFR restarts, the service releases what the previous boot ran, and each program starts again on its next use. Programs run only while CYFR keeps renewing their lease (30 s; `CYFR_LOCUS_BACKENDS_LEASE_MS` sets it). The kept folders on the `homes` volume are the programs' own.
- **Sessions.** Each running process is a session for one key, with a numbered buffer of the lines it writes (each at most 1 MiB, 8 MiB held), read again by number when an answer is lost. A session that ends — its program exited, was idle, or was retired — answers so, and the next use starts the program again; CYFR's MCP client then initializes it afresh.
- **Idle programs stop.** A session with no line sent or read for 15 minutes (`CYFR_LOCUS_BACKENDS_IDLE_MS` sets it) is ended and its pool slot freed; the next use starts it again — for an `npx -y` package, downloading it again unless it keeps its folder.
- **Isolation.** Each process of a scratch program runs under a pooled uid of its own (`locus-backend01`…`32`) with a private home directory that is scrubbed when it ends; a kept program's process runs under its person's disk's uid. Each runs with an environment built only from its server's env and no capability. A server's requests reach only its own programs, and every line is masked with that server's credentials. Each process is held to its memory bound, ended there alone, and may use two CPUs. Each session runs in a space of its own: its own loopback and one route out, its own processes, `/tmp` and home directory, and nothing of another session's; only its own session's processes read its command line, and none its environment. A credential the program reads from its env stays there; a command that expands a vault-bound env name places the value on its command line, and CYFR saves such a definition and warns about it (see the [integration guide](integration-guide.md#programs)).
- **A computer of each person's own.** On a Linux machine that can run virtual machines, each person's programs, kept and scratch, run in a small computer of their own, a virtual machine that holds their disk and runs on a kernel of its own: another person's programs and CYFR itself are outside it. Inside it each session has its space as on the machine, a kept one under the person's disk's uid and a scratch one under a uid of the computer's own, and the computer's one route out allows what the person's running sessions together may reach. It starts with the person's first program and ends once it has run none for ten minutes, or sooner when someone else's program needs its memory, and whenever Locus stops, as `cyfr down` and `cyfr update` stop it: before it ends it writes to the person's disk what their programs wrote. Where Locus is killed instead, or the machine loses power, what a program wrote in its last 40 seconds or so without syncing it can be lost. While it starts it is counted at 340 MiB and 20 MiB for each GiB of the memory CYFR keeps for the work it runs, beside its first program's 384 MiB, which is about 434 MiB on a machine with 8 GiB of memory (one whose kernel reports 7,936 MiB); then at what it holds: its own system, about 370 MiB on a machine with 8 GiB, and what its programs use. Of the files its programs read or write, it holds on to those a running program keeps loaded in its memory, its own code among them, until that program ends, and up to 64 MiB more, more again where a program maps shared memory, as a browser does; the rest it gives back to the machine within seconds. The computer as a whole has no bound of its own below the memory all of Locus's work shares, and it is counted within its athanor's `athanor_program_memory_bytes`. The person's Programs page shows it as a row of its own, Your computer, beside what their programs use, and a start refused for room names it as their computer. **Reset folder** and removing a program's row start the person's computer where none runs, even where the person's own ceiling is below its size, and from then on it counts toward that ceiling. Where the machine has no room for it, **Reset folder** is refused, changing nothing, and works when asked again once there is room, and a removed program's folder goes once there is room; the first of them after a new release may be refused while the programs the computer runs from are prepared, and works when asked again. The machine needs KVM's device `/dev/kvm`, read and written by a group other than root's, and the tun device `/dev/net/tun`, read and written by everyone, which cyfr finds and writes to `.env` (`CYFR_LOCUS_KVM`, `CYFR_LOCUS_TUN`): the first `cyfr up` for a CYFR it makes, `cyfr update` for one that exists, and `cyfr restore` as this machine ran them; the kernel modules `sch_ingress`, `cls_flower` and `act_gact`, which Linux loads when Locus first asks for them; and room for a first program and its computer beside the warm runner. Where any of these is missing, as on Docker Desktop, each program runs in its own space on the machine as above, and the keeper's start line in the `locus` service's log says why; on a machine that ran them before, a program whose folder was made in a person's computer does not start (below). Settings tells the administrator which of the two this machine gives, as Locus found it at its start. cyfr reads the devices of its own machine, so where Docker runs on another, as Docker Desktop on Linux does, or rootless, they may not be the ones Docker has. The first start that runs programs in these computers removes every kept folder made before it, with its sign-in and what it saved: each person's programs sign in again. In a CYFR that exists only `cyfr update` writes the devices that do so, and it says so and asks before it changes anything; `cyfr up` and `cyfr restore` never do, and say that `cyfr update` does. Where a person's disk was made for these computers already, as on a machine that ran them before, that start removes nothing of theirs, though `cyfr update` says it removes every kept folder. A machine that stops giving one of them (virtualisation turned off in its firmware, or KVM's module gone) does not start Locus, which runs every program and reagent, after a reboot until `cyfr update` has run, which writes what the machine has; `cyfr up`, `cyfr backup` and `cyfr access` refuse to start it meanwhile, naming `cyfr update`. From then on the kept programs of each person whose disk was made for a computer of their own are refused, with their **Reset folder** and removal, until the machine gives the devices again and `cyfr update` has run. To start them afresh on this machine instead, remove that person's disk as above, its record in `.disks` and its image beside it: their programs sign in again on a new disk. A person whose programs have all been scratch has no disk between their computers: their first program makes it and it goes when their computer ends. A person who has ever had a kept program keeps their disk, its work folder and its uid, and removing their athanor does not yet remove them.
- **Changes take effect at once.** Updating, disabling, deleting or restarting a server, or rotating, revoking or renaming a vault entry its env names, ends its sessions before anything else can reach them; the next use starts them again with the new definition. `mcp_servers.get` shows each program's status, sessions, crashes, a masked stderr tail (for a kept folder, only its length) and its folder's measured bytes; **Restart** on the expanded row starts an MCP program's processes afresh. A disabled program reads as stopped: nothing runs it until it is enabled.

### Execution workers

Reagents run on a worker service, not in `cyfr`: Locus's runtime role runs each in a runner, the WASM engine `cyfr-runner`, and `cyfr` reaches it over HTTP to start and kill runs while the service carries its runners' host calls to `cyfr`'s host API for everything a run needs (its attempt, its credentials, its stream, its children). Every request and host call is authenticated with keys derived from one root, which only `cyfr` holds.

- **Two keys.** `CYFR_LOCUS_RUNTIME_ROOT` (32 random bytes as 64 hex digits) is the root, in `.env` and read by `cyfr` alone. `LOCUS_RUNTIME_KEY` is the key derived from it for the worker's service id, `LOCUS_RUNTIME_SERVICE_ID` (`wrk_locus` by default; another id is named in `CYFR_LOCUS_RUNTIME_WORKERS` too), and compose hands the id and the key to `locus`, whose keeper hands them to the runtime's role process alone, from `.env`. The first `cyfr up` mints the root and derives the key; by hand, the root is `openssl rand -hex 32`, and `CYFR_LOCUS_RUNTIME_ROOT=… mix cyfr.locus.runtime_key wrk_locus` prints the key from a source checkout, or `printf 'cyfr-locus/v1/runtime\nwrk_locus' | openssl dgst -sha256 -mac HMAC -macopt hexkey:$CYFR_LOCUS_RUNTIME_ROOT` is the same HMAC without one. The runtime never sees the root, the keyring or the database; it refuses to start with any of them in its environment, or with the builds or backends key beside its own. Changing the root ends every run in flight and needs every service key derived again: remove `LOCUS_RUNTIME_KEY` beside the new root and `cyfr up` derives it.
- **Who is where.** `CYFR_LOCUS_RUNTIME_WORKERS` lists the worker services `cyfr` dispatches to as `<service_id>=<url>` entries, tried in order; compose sets `wrk_locus=http://locus:4200`. `cyfr`'s host API listens at `CYFR_HOST_API_BIND:CYFR_HOST_API_PORT` (default `127.0.0.1:4300`; compose binds `cyfr`'s own address on the `locus` network, so it answers on that network alone, and serves only host calls signed with their attempt's call key and reports signed with a worker service's dispatch key) and `LOCUS_RUNTIME_HOST_API_URL` tells the worker where that is. An attempt's host calls go to the server that admitted it: the assignment carries that server's address, `CYFR_HOST_API_URL`, and the worker posts them there. With one server the address is the worker's own `LOCUS_RUNTIME_HOST_API_URL` and nothing more is set. `cyfr` asks each worker for its status every `CYFR_LOCUS_RUNTIME_WATCH_POLL_MS` and, after `CYFR_LOCUS_RUNTIME_WATCH_MISSES` misses in a row or when a worker comes back as a new boot, closes the runs that boot held as lapsed. The runtime's own settings are in `.env.locus` (copy `.env.locus.example`), one file for every Locus role.
- **Runners.** In Locus, `cyfr-locus` — the keeper binary every Locus role runs under — starts the runtime's role process, its own `role runtime`, as the `locus-runtime` user with no capability, in a space of its own, and runs every subtree in a runner: the runner program `cyfr-runner` as a process of its own under a pooled uid (`locus-runner01`…`64`, the first `LOCUS_RUNTIME_RUNNERS` of them, 8 by default) with a private home directory on a tmpfs, reached by the service alone over a control channel. A runner never holds the service's key: for each attempt it runs, the service hands it that attempt's two keys, the call key, which signs the attempt's host calls, and the seal key, which seals their bodies and answers. The service runs only under `cyfr-locus`, which hands it the keeper channel: started any other way, it refuses to boot, naming `cyfr-locus`, and no setting chooses another launcher. The service keeps one fresh runner spawned ahead; a runner that completes cleanly is kept idle for its athanor for up to `LOCUS_RUNTIME_IDLE_TTL_MS` (15 minutes), and gives way sooner when the machine needs its memory or another run its uid; one that was killed, lost a host answer or exited with attempts open is tainted, never assigned again, and retired — every process of its uid killed and its home directory scrubbed before the uid is reused — with `LOCUS_RUNTIME_RELEASE_GRACE_MS` to report what it held; a guest is stopped at its deadline by its runner, and a runner still holding its subtree `LOCUS_RUNTIME_WATCHDOG_GRACE_MS` past the deadline, its close unanswered, is released by the service and reported. `tests/locus-runtime-image/` runs each of these against the shipped image.
- **No network in a runner.** `cyfr-locus` clones every runner into a user namespace that maps only its own uid and gid, holding no capability, an IPC namespace of its own, and a network namespace of its own whose loopback is down, with no resolver, and which has no route: a runner reaches neither `cyfr`, nor the service's listener, nor the container's loopback, nor anything outside. What a run needs from outside leaves through the runner's relay, a socket to the service: its host calls, which the service verifies against the run's attempt and posts to `cyfr`'s host API, and its guests' outbound requests, for which the service takes the request from the run's rate and connects to the address `cyfr` pinned. Its guard routes the runtime's role process to `cyfr`'s host API and the private addresses a run's egress may reach, and enters its port from the `locus` network alone.
- **The seccomp profile and the host.** Docker's default seccomp profile denies the clone that makes those namespaces, so Locus runs under `keeper.seccomp.json` (Docker's default with that clone allowed, `unshare`, `setns` and `socketcall` denied, `socket`'s and `socketpair`'s domain and `personality`'s persona compared by their low 32 bits, as the kernel reads them, and every 32-bit and x32 call killed; the image carries it as `/etc/cyfr/keeper.json`). No 32-bit program runs in Locus. The shipped `docker-compose.yml` names it as `security_opt: seccomp=./keeper.seccomp.json`, which compose reads from CYFR's folder: the first `cyfr up` and `cyfr update` write it there, and a source checkout copies `apps/locus/keeper/seccomp/keeper.json` there, and `container.json` beside it as `container.seccomp.json`. The host must allow unprivileged user namespaces: `user.max_user_namespaces` above 0, and where AppArmor restricts them (`kernel.apparmor_restrict_unprivileged_userns=1`, as on Ubuntu 24.04 and later) the container runs under the AppArmor profile above, which allows them and the mounts that build a space's files; an unconfined container, a privileged one included, gets a namespace without the ids its runner needs. Without the profiles or the host's allowance `cyfr-locus` refuses to start, naming what to check, the service never starts and the container restart-loops. Every other service, `cyfr`, the guard, `caddy` and `tailscale`, and the container `cyfr access` joins a tailnet with, run under `container.seccomp.json`, shipped beside the compose file and written there as the keeper's is: Docker's default (taken from Docker 29.1.3) with only those comparisons corrected, `socketcall` denied and every 32-bit and x32 call killed, since Docker's own compares a socket's domain whole and so makes an AF_VSOCK socket for a domain whose low 32 bits are AF_VSOCK's. `keeper.seccomp.json` is that profile and the keeper's three differences: the clone that makes a space's namespaces, the space's mounts, and `unshare` and `setns` denied.
- **Memory.** Every runner is held to half of the pool's memory, never under 416 MiB, which holds a reagent at the platform's memory ceiling beside its runner and the host's room for its calls in flight, and nothing sets it: its process, every guest's linear memory, its home directory and the kernel memory charged to it, together. A runner that reaches it is ended whole by the kernel, the runs it held are reported, and it is never reused; a sibling is untouched. Each runner has one processor unless `LOCUS_RUNTIME_RUNNER_PROCESSORS` gives it more ([configuration-guide.md](configuration-guide.md)). The runners share the pool's memory with all of Locus's work (`LOCUS_CORE_RESERVE_BYTES` in `.env`), beside the rest of it so builds and programs never reach the warm runner's memory. The bound needs the [Docker requirement](#prerequisites) above.
- **One versioned wire.** Every request, host call, answer and exit report carries the wire's version, `"v": 4`, as its first field, and every `x-cyfr-auth` header begins with its version token, `v1`. A listener refuses a header at another version as `unknown_version` before it reads the body, and a body without `v` or at another version as `unknown_version` before it reads the operation, so a worker and a `cyfr` at different versions of the wire refuse each other's work rather than misread it.
- **`cyfr` pins every outbound address.** The engine resolves no name. Before a run's outbound request its runner asks `cyfr` for the address (`egress_pin`), and `cyfr` resolves the host and decides the address under the run's admitted consent: a metadata address is refused before any policy, a private one only under the consent's `egress.private_ips`, and `CYFR_PRIVATE_EGRESS_TARGETS`, the server's own private targets, never applies to a run. The service connects to exactly the pinned address for the runner, keeping the host for TLS and the `Host` header, and streams the answer back through the relay. A redirect's next hop is pinned from the request it came from, and a hop to another scheme or host is refused (`redirect_credentials`), so a request's credentials never follow it to another origin.
- **Nothing on disk.** The worker keeps no state. A run's identity, budget, credentials and output live in `cyfr`; the worker holds only what it was assigned, sealed for its key, and reports a runner that exits. A worker restart ends its runs, which `cyfr` closes as lapsed.
- **A runner's operator events are its word.** The `[:cyfr, :locus, :runtime, …]` telemetry events, emitted by `cyfr` for your own handler, are what each runner reports and its worker forwards: an event only when every execution it names is of the subtree that runner holds or held last, one that names none (`http.request`, `storage.call`) only while the runner holds a subtree, and within the runner's budget, 256 at once regaining 128 a second, which the runner itself spends before it writes an event, logging once an attempt how many it did not write; the worker drops the rest, logging the first as it drops it and how many as each subtree begins and ends and as the runner ends. Their strings (an entry reference, a tool's action, a host name) are a guest's, cut to 256 bytes, and may hold any byte. The worker sends them in batches of 64, one at a time, and holds at most 1,024 while `cyfr` cannot take them, dropping the oldest and logging how many; a batch whose answer was lost is not sent again, so a handler may miss events.

### Builds

`cyfr build compile` runs in Locus's builds role, never in `cyfr`: `cyfr` sends a build's sources in a signed request and publishes the result it verifies, and the builder answers with the bytes, their digests and the build's diagnostics. With neither setting below, `cyfr` builds nothing and refuses every build, naming them; it runs no toolchain of its own.

Builds are on after the first `cyfr up`: it writes `CYFR_LOCUS_BUILDS_KEY` into `.env`, and the keeper starts the builds role with the rest of Locus. They need what the runtime needs anyway, **Docker Engine 28 or later on a cgroup v2 host** (see [Prerequisites](#prerequisites)).

- **One key.** `CYFR_LOCUS_BUILDS_KEY` (32 random bytes as 64 hex digits; the first `cyfr up` mints it, and by hand it is `openssl rand -hex 32`) in `.env`. With it set, `cyfr` builds in the Locus `CYFR_LOCUS_BACKENDS_URL` names, at its host on port 4100 (compose: `http://locus:4100`), and refuses to boot with the key and no backends URL, or with a malformed value. Compose hands the same key to Locus as `LOCUS_BUILDS_KEY`, which starts the builds role; the role refuses to start with any of `cyfr`'s own secrets in its environment.
- **Turning builds off.** Set `CYFR_LOCUS_BUILDS_KEY=` empty in `.env`, then `cyfr down` and `cyfr up`: the keeper starts no builds role, and `cyfr` refuses every build. `cyfr up` leaves an empty key empty.
- **Isolation.** In the builds role, `cyfr-locus` runs every build under a pooled uid of its own (`locus-build01`…`16`) with a private home directory on a tmpfs, and every process a build leaves behind is killed with its uid before the uid is reused. Only `cyfr` reaches the builds role, over the `locus` network; the network is not internal, because cargo and npm fetch from crates.io and the npm registry.
- **Memory.** Every build is held to 1 GiB, which nothing sets: its processes, its home directory and the kernel memory charged to it, together. A build that reaches it is ended and answered as having reached its bound; a sibling build is untouched. Each build may use one CPU. Builds share the pool's memory with all of Locus's work (`LOCUS_CORE_RESERVE_BYTES` in `.env`). The builder's other settings are in `.env.locus` (copy `.env.locus.example`). The bound needs the [Docker requirement](#prerequisites) above.

**`OOMKilled` is not the container's.** Docker marks the `locus` container `OOMKilled` whenever a runner or a build is ended at its own bound, though neither the container nor any of its roles was touched: the kernel reports the kill in the container's cgroup tree. Read it as a runner or a build that passed its bound — the service's log says which — not as the container running out of memory; alert on the container restarting instead.

### Operator notes for shared servers and open sign-in

- **The seed reagent `r:local.http` asks for wildcard egress** (`domains: ["*"]`, http+https; private IPs stay denied) and first-run provisioning consents the bundle automatically — on a server whose allowlist is `*`, that is a consented HTTP relay per signed-in stranger. The minted grant is pinned byte-for-byte by `apps/cyfr/test/sanctum/consent/bootstrap_golden_test.exs`, so widening or narrowing it is always a reviewed diff; narrow the seed manifest before opening sign-in to everyone if that posture is too generous for your deployment.
- **The audit trail carries identity fields.** The allowlist's refusal telemetry carries the person and the identifier it turned away (that is the audit content — who was turned away), and `Prima.Sanitizer` deliberately does not redact identity fields on the audit plane. Every entry is logged, and is also emitted once as the `[:cyfr, :audit, :recorded]` telemetry event carrying the sanitized `Arca.Audit.Event`: attach your own handler there to write the trail to a SIEM or an object store, and only to one that may hold PII.
- **Sign-in reads the account service; the registry serves what CYFR does not ship.** Every sign-in checks the account's keys at the account service this CYFR names (`CYFR_DIRECTORY_URL`, cyfr.run by default), within the freshness bound ([identity-guide.md](identity-guide.md#when-the-account-service-cannot-be-reached)). The person and their own athanor are minted at their first admission. The sign-in that follows copies in what CYFR ships and grants it, the standard canvas among it, before the person reaches the canvas; the athanor's fill then finishes in the background from the shipped bundle alone, since every dependency a shipped entry declares ships with it, so a fresh athanor's fill pulls nothing. The bundle sync that runs again at each boot also reads the entries installed since, and pulls from the registry a dependency one of them declares that is not present, such as one an interrupted install left behind. A fill that fails is retried on the next sign-in, with the cause in the server log and the `[:cyfr, :sanctum, :provisioning, :failed]` telemetry event, and Aqua stays unavailable until a retry succeeds. Every CYFR names a registry and calls it ([configuration-guide.md](configuration-guide.md)): an install cut off from the internet names one of its own. The registry is asked for a person's name at sign-in and for the entries a person installs or publishes; when the one a CYFR names cannot be reached, those answer that the registry is unavailable, and the fill does not wait on it. Push tokens are needed only to publish (a version's **Push**, above), never to sign in.
- **A webhook's replay store is part of its delivery.** A webhook configured with an idempotency key header runs a delivery only once its claim is recorded; when the store cannot answer the claim, the delivery answers 503 `unavailable` with `Retry-After: 5` and runs nothing, and the `[:cyfr, :emissary, :webhook, :dedup_unavailable]` telemetry event is the alarm for the outage. The sender's retry runs it once the store answers.

### Reaching Prism on the server

Prism is served by the same endpoint as everything else, at CYFR's address: `https://<machine>.<tailnet>.ts.net/` from any device on your tailnet, or `https://<your domain>/` with a domain address, through Caddy or your own proxy, and on the server's own machine at its private address. With no browser address, CYFR answers on the server's loopback alone; forward it over SSH from another computer (with none, give CYFR a tailnet address, **A tailnet address** above):

```bash
ssh -L 4000:127.0.0.1:4000 <user>@<server>
```

Then open its private address, `http://h-<16 letters and digits>.localhost:4000`, as `cyfr up` prints it, locally: a browser takes every
`.localhost` name to its own loopback, where the tunnel listens, and the
private address, with its port, is the one CYFR answers as on its loopback listener. With a browser address the same
tunnel reaches CYFR's loopback listener at its private address too.

## Production Configuration

Everything below is optional — the defaults (accounts at cyfr.run, SQLite,
local `./data` storage) run a full instance with zero extra configuration.
Each option below is a deployment variable, set in `.env` (`.env.example`
carries the common choices commented out) and read at boot, and fails
loud: if an option is enabled but incompletely configured, the server
refuses to start rather than silently falling back.

What acts on the whole machine is a **machine setting**, the operator's:
the log level, the execution slots, the worker watch's polling, the
backends' periods and the programs' memory ceiling, and the rate limits
that protect the machine from one client address, each set in `.env` and
read at boot. A CYFR's own limits and windows are **platform settings**:
stored in its database and changed by a platform admin on Prism's
**Settings** page, reaching new work at once.
[configuration-guide.md](configuration-guide.md) lists every deployment
variable, machine setting and platform setting with its default, and says
how to change a platform setting on a server with no console.

### CORS allowlist

`CYFR_CORS_ALLOWED_ORIGINS` is the browser CORS allowlist. `.env.example`
and the first `cyfr up` assign it empty:

```bash
CYFR_CORS_ALLOWED_ORIGINS=
```

Empty admits no cross-origin caller at all, which is what the shipped
stack needs: cyfr serves Prism, the API, `/mcp` and the tinctures from its
own origin, and behind Tailscale Serve or Caddy they are still that one
origin, so same-origin traffic never needs CORS. Set it to the origin(s) of a
frontend you serve elsewhere, comma-separated:

```bash
CYFR_CORS_ALLOWED_ORIGINS=https://app.example.com
```

With the line removed, the origins the server's own configuration names
stand: none, as shipped. A release refuses to boot while the allowlist
holds the wildcard `*`, and says to list the origins instead; a local `mix phx.server` run only
warns.

### Prometheus metrics

`/metrics` (Prometheus text format, on the endpoint's port) is disabled by
default. Opt in with:

```bash
CYFR_PROMETHEUS_METRICS=on
```

`CYFR_METRICS_TOKEN` makes the scrape require `Authorization: Bearer <token>`.
Without a token the endpoint is unauthenticated when enabled: allowlist the
path at your reverse proxy.

### Signing in, and what a first sign-in needs

A person signs in at a CYFR with their account, the same one at every
CYFR ([identity-guide.md](identity-guide.md)). **Sign in with your
account** on the sign-in page sends the browser to the account pages of
the account service this CYFR names (`CYFR_DIRECTORY_URL`, cyfr.run by
default), where the person's passkey signs this CYFR's request, and back;
a device signs the same request itself after its local unlock
([devices-guide.md](devices-guide.md)). The CYFR checks the signature
against the account's keys and asks its allowlist, which judges accounts,
never how they signed in: an account its setup or an invitation admitted
is let in by the allow of its identifier that admission wrote, and any
other by `*` or an allow naming its identifier, `per_…`, unless a deny
names it. **Settings → Server allowlist** allows or denies a name
(`@name`) or `*`. An entry given a name keeps the identifier the registry
answers for that name when the entry is written, shown with the name. With no person yet the sign-in page offers
nothing but the way to set up: it says the CYFR is not set up and points
to the setup link the first `cyfr up` printed, or Open CYFR in the CYFR app
that set it up.

An invitation admits someone without opening sign-in to everyone. The
platform administrator creates an invitation link to this CYFR on
**Settings**, under **Invitation links** (**Create an invitation link**); anyone in a shared thread creates
one that also seats the newcomer there, from the thread's header (or `cyfr
call invitation '{"action":"create","thread_id":"sth_…"}'`, with an
optional `"name"`, which the new account page fills in). The link is `<CYFR address>/invite#<code>`:
it is shown once, works once and expires after seven days, and this CYFR
keeps only the code's hash. Its page names who invited and to which thread,
if any, and offers **Sign in with your account** and **Create your
account**. Either redeems the invitation for the account that answers: it
makes the person here if this CYFR does not hold them yet, seats them and
writes an allow of their identifier, so they sign in later without the
link. That allow is written only where no deny names them, a
deny written later outranks it, and it shows in Settings' allowlist, where
it is removed like any other, except a platform
administrator's, which stays. The issuer or the
administrator revokes a link; a link whose issuer has since left the thread
or been denied, or whose issuer's standing has changed since it was made (a
restore from backup changes everyone's), admits no one.

Someone who uses the CYFR app is invited from the same forms. Send them
this CYFR's link, which the form shows; once they paste it into their
app's **Connect**, their app shows a request. Paste it into the form, make
the link only if the check the form shows is the one on their screen, and
send them the invitation link you get, which only that app can use. They
paste it into their app's **Connect** too; when this CYFR names an account
service other than cyfr.run, the app then asks them to **Check the account
service** before they sign in
([devices-guide.md](devices-guide.md#the-link)).

The first person of a CYFR is made by its setup, and is its platform
administrator. An administrator makes another person of this CYFR an
administrator, or takes the mark away again, in Settings' allowlist, each
with a fresh confirmation; marking also allows the person's account, and
the last administrator's mark always stays. The first `cyfr up` and the
CYFR app's setup write the setup token `CYFR_SETUP_TOKEN` into `.env`, and
`cyfr up` prints the setup link, `<CYFR address>/setup#<token>`, which
the app opens on macOS and Windows; the token travels
only in the link's fragment, which no server log records. The setup page
offers **Sign in with your account** and **Create your account**: the
account that answers is admitted under the token and administers this
CYFR, and from then on the link opens nothing. The box's own screen does
the same with **Set up CYFR**. A new account's recovery code is shown and
saved before anything is sent, and an account whose making stopped is
finished from the same browser or box with that code ([identity-guide.md](identity-guide.md)). This CYFR
records the person's name once the registry confirms it is their
account's: at a sign-in, which asks the registry for the name their
identifier holds; when they create their account from an invitation that
offered it; or with **Finish your name** in Settings.
Every admission at this server (setup, an invitation or the open admission)
makes the person with their own athanor, and an invitation adds the thread
seat it names. The athanor is seeded and baseline-consented
(the bundled `r:local.http`
is granted `egress.domains ["*"]` for public hosts, GET/POST/HEAD, 60/min;
private addresses it cannot reach at all — its manifest declares no
`egress.private_ips`, which is the only private-address grant `cyfr` reads
when it pins a running reagent's outbound address, so a LAN device is
reachable from a chain as an MCP server on `CYFR_PRIVATE_EGRESS_TARGETS`,
which is the server's own, and not as a URL to fetch). Signing in does not
need the registry: the athanor's registry pulls run in the background (see
[Operator notes](#operator-notes-for-shared-servers-and-open-sign-in)), and
push tokens are needed only to publish. A deny of a person in Settings'
allowlist revokes their sessions and keys, archives their own athanor, removes them from every shared
thread (archiving their pairs and every thread they leave empty) and withdraws the
invitations that identifier was still holding. Removing a deny removes
that entry alone: the person signs in again wherever an allow that
remains, of their identifier or `*`, admits them, and where none does,
their next sign-in is refused and waits in the allowlist as a request. A
deny of an identifier is written over that identifier's allow, so its
removal leaves none of it; an allow of the identifier written over the
deny lets them in. Removing the deny or allowing them reopens their own
athanor where the cap on athanors (**Opening sign-in to everyone**,
below) leaves room for it; where it does not, they stay denied (below).
Thread seats are not restored either way: someone in the thread adds them again. Work running in an athanor when it is
archived stops for good, whether or not the server heard:
a reopen admits only runs started after it.

An archive keeps the person's disk whole: their files in `/work`, every
program's folder with what they installed there, and those programs'
sign-ins, so a person let back in finds them. Until the disk is removed its
bytes stay on the `homes` volume and every snapshot `cyfr backup` and
`cyfr update` take carries them. **Remove disk**, beside **Remove** on a
deny that names a person of this CYFR, removes it while their athanor is
archived (`mcp_servers.remove_disk`, a platform administrator's alone). It
asks you to confirm with your passkey or protected device, saying what goes
and that it cannot be undone, and its answer can take minutes, since the
person's programs are stopped first. It answers that the disk is removed;
that it is being removed and is not finished yet, while nothing of theirs
can start, which CYFR goes on with and tries again each time it starts;
that nothing was removed, while something of theirs is still starting or
changing, or when the removal could not be sent; or, when no answer came,
that CYFR cannot say whether it is removed: if the removal began, CYFR goes
on with it and tries again each time it starts; ask again to see whether it
is done. Snapshots that contain the disk keep their copy until you delete
them, and restoring one brings back the athanor and the disk as they were
then. A person let in again after it starts with an empty disk: their
programs are still listed, and each is signed in again. Let in while the
removal is not finished, before CYFR could say, or by an allow that lands
after CYFR last read their athanor archived and before the removal reaches
the programs' machine, they may find it empty too, and nothing says so when
you allow them. A person can stay denied with no deny naming them: after a
removal of their deny, or an allow, that could not let them back in, or
when their deny's entry was removed while they were still let in and that
same deny then archived them. They have no **Remove disk**: deny them again,
or call `mcp_servers.remove_disk` with their id, to reach it.

### Opening sign-in to everyone (`*`), and the caps that bound it

An allow of `*` in Settings' allowlist admits every account of the account
service this CYFR names — that is the public-hosting configuration, and it is the one where the limits
matter. They are platform settings in
[configuration-guide.md](configuration-guide.md): the `tenancy` group's
athanors on the server, shared threads one person creates, pairs one
person holds, people in one shared thread, schedules, feeds and external
servers in an athanor, the bytes one athanor holds, and the athanors
minted per hour (`CYFR_MINT_PER_HOUR`, a rate). The athanor counts ship
with a generous default — 10,000 athanors, and 1,000 each of schedules,
feeds and external servers in one — and each is turned off with `0`;
the shared-thread counts and the bytes one athanor holds have no ceiling
until you set one. The mint rate is a bound
that is never 0: `CYFR_MINT_PER_HOUR=0` refuses the boot, and unset is no
bound.

A new athanor is provisioned with its own copy of the shipped bundle and
Aqua tree, so the athanor cap bounds tenancy and the storage cap each
athanor's whole tree; copying a shipped version in is never refused by the
storage cap, but its bytes count from then on. A specific deny always
beats `*`.

Closing sign-in to everyone again — removing the `*` entry — ejects
everyone it was the only reason for: their sessions end and the API keys they
created are revoked. Their standing is untouched (nothing is archived, no
thread seat is lost); that is what `deny` is for. The eject happens when the
entry is removed, so an allowlist row edited directly in the database, or a
`*` removed while the server is down, leaves live credentials behind — remove
it in Settings' allowlist on a running server.

### A CYFR for a household or a team

A household, a team or two people can keep their shared threads on one
always-on CYFR. Each person signs in there with the account they use at
every CYFR, as on any server; no key of theirs is held there, and nothing
of theirs elsewhere moves:

- **Letting them in.** The platform admin allows their name (`@name`) in
  Settings' allowlist, and anyone in a shared thread adds them to it the
  same way from the thread's header, each keeping the identifier the name
  belongs to; an invitation link from a thread does both at once. An
  identifier this CYFR has not admitted yet holds the seat until their first sign-in, and leaves a request for
  the operator while the allowlist would refuse them.
- **Signing in.** **Sign in with your account** on its sign-in page, with
  the passkey they use everywhere, or on a CYFR box of theirs; the first
  sign-in makes them an athanor of their own there, as it does for anyone
  it admits.
- **Confirming.** Their passkey, or a device of theirs after its unlock,
  confirms their sensitive changes there, as at any CYFR; nobody else's
  authorization is needed.
- **Leaving.** Leaving a shared thread, or being removed from it, ends that
  seat and nothing else: their athanor there, and its sessions and devices,
  are untouched. A deny is the one way out of the CYFR.

CYFR reads its people's accounts at the account service `CYFR_DIRECTORY_URL`
names, `https://cyfr.run` by default, or a registry its operator runs; no
CYFR keeps accounts itself. Who runs the account service decides how long
the accounts it keeps last: [identity-guide.md](identity-guide.md) says
what each loss costs, and what a CYFR with no account service it can reach
cannot do.

### The database

The database is one SQLite file, `./data/cyfr.db` unless
`CYFR_DATABASE_PATH` names another. The server makes the schema of a fresh
file at its boot and refuses a file built from another schema, naming it.
To make a fresh file with no server running, from the release (a file
already there is refused, since its opening checks it):

```bash
bin/cyfr eval "Cyfr.Release.migrate()"
```

### Rotating the keyring

Key rotation and the cipher audit run with CYFR stopped: each holds the
database while it runs, so a running CYFR refuses them, and CYFR does not
start while one runs. Add the new key to `CYFR_CRYPTO_KEYRING` and make it
`primary`, keeping the old label among the keys; stop CYFR (`cyfr down`);
read the spread, re-seal every secret onto the new key, and read it again:

```bash
docker compose run --rm --no-deps -T cyfr bin/cyfr eval "Cyfr.Release.cipher_audit() |> IO.inspect()"
docker compose run --rm --no-deps -T cyfr bin/cyfr eval "Cyfr.Release.rotate_cipher_keys() |> IO.inspect()"
```

Only once the audit shows nothing left on the old label is the old key
safe to drop. The first start after names the new keyring's fingerprint
and refuses it: start once with `CYFR_CRYPTO_KEYRING_FINGERPRINT_ACCEPT`
set to it, then unset it.

### One server per database

One server runs on a database. A second one pointed at the same database
refuses to boot, naming the live one, rather than quietly running every
sweep twice. A server's lease on its database is 15 s, renewed every 5 s,
so a server that stops without releasing is taken over within **20 s**; a
clean stop releases at once.

Before it admits any work, the server applies a declared restore under
its own slot, and a transition that fails refuses the boot. The same holds
after a restart inside a running server: when the database checks,
the server's claim, the bus or anything else before that step
restarts, it runs again before anything that admits work comes back, and
the web tier, whose crashes restart it alone, never restarts the rest.

### Storage paths

File storage defaults to the local `./data` volume — the one root holding
every athanor's tree, the caches, and (on SQLite) the database itself.
These variables move the pieces (dev and releases alike; tests pin their
own tmp roots):

```bash
CYFR_DATA_PATH=data                     # the one storage root
CYFR_SEED_PATH=seed                     # the seed tree, read in place: the
                                        # entry bundle under entries/ and
                                        # the Aqua template under aqua/
                                        # (the image points it at /app/seed)
CYFR_DATABASE_PATH=data/cyfr.db         # the SQLite file; defaults to
                                        # cyfr.db inside the storage root
```

### S3-compatible object storage

For S3 (or MinIO and other S3-compatible stores):

```bash
CYFR_STORAGE=s3
CYFR_S3_BUCKET=...
CYFR_S3_REGION=us-east-1
CYFR_S3_ACCESS_KEY_ID=...
CYFR_S3_SECRET_ACCESS_KEY=...
# MinIO / non-AWS: also set CYFR_S3_ENDPOINT and CYFR_S3_PATH_STYLE=on
```

All four required vars must be set or the server refuses to start.

> On S3 the bucket holds the Arca objects only — the `data/` volume still
> holds the database (`cyfr.db`), so backing up an S3 deployment means both.

> A built tincture's compile (one whose manifest declares `tincture.build`)
> saves on S3 as it does on disk: what publishes a version is its database
> pointer and the journal entry beside it, not the objects, so the commit
> needs nothing of the store that an object store lacks. What differs is
> what a reader can see while the new `dist/` is moved into place. On disk
> the tree is swapped, so a reader sees the whole previous build and then
> the whole new one. An object store has no rename, so the move is object
> by object: between its first object and its last, a reader can be served
> some files of the new build and some of the previous one. Each file is
> whole, the version reads complete throughout, and the mixture lasts only
> as long as the move.

### Proxy trust and rate limits

- `CYFR_TRUSTED_PROXY_HOPS` (default `1`, 0 to 16) — how many reverse-proxy
  hops sit in front of cyfr's proxy listener, with a browser address,
  when `CYFR_TRUSTED_PROXY_CIDRS` is unset. The shipped stack sets the CIDRs
  to its two proxies' addresses on the edge network (Caddy and Tailscale)
  instead, except with `proxy`, where neither runs and the trust is what
  `.env` states, with no default: a `proxy` server refuses to start until
  `.env` sets one of the two. Stack a CDN or another proxy in front and you must
  raise it (or list the proxies in `CYFR_TRUSTED_PROXY_CIDRS`), otherwise
  client IPs resolve to the proxy address and API-key IP allowlists fail
  closed. A count outside 0 to 16, or a `CYFR_TRUSTED_PROXY_CIDRS` entry
  that is neither an address nor a CIDR, refuses the boot, naming it.
- The rate limits keyed by a client address and the execution
  concurrency caps are machine settings, set in `.env`; the stream limits
  are platform settings ([configuration-guide.md](configuration-guide.md)
  has each with its default and range). The container CPU quota
  (`CYFR_CPU_LIMIT`, default 4) bounds the `cyfr` container's CPU use; reagents run
  in Locus's runtime role, which has its own bound (`LOCUS_RUNTIME_CPU_LIMIT`).

### Backup and restore

What to back up depends on the backends you configured:

| Backend | What holds state | Backup |
|---|---|---|
| SQLite (default) | `./data` (database, encrypted secrets, every athanor's entries and files, caches) | `cyfr backup`, which stops a running stack for the snapshot and starts it again. Copying `./data` while the stack runs risks a torn SQLite snapshot. |
| S3 | the bucket, the database and the host's state (`./data/host`) | enable bucket versioning/replication; `cyfr backup` holds the database and the host's state (`./data/host`) but not the bucket |

A restore needs the **same `CYFR_CRYPTO_KEYRING`** — secrets are encrypted
under it, so a restored data directory is unreadable under another keyring.
The session cookie's and the LiveView socket's signing
salts, `CYFR_SESSION_SALT` and `CYFR_LIVE_SALT`, are derived from the key base
unless `.env` sets them. Treat `.env` as part of the backup (it holds the keyring), store it
separately from the data backup if you can, and exclude `erl_crash.dump` and
`tmp/` from backup jobs — a crash dump can contain decrypted key material
from process memory.

**`cyfr backup`** takes the snapshot `cyfr update` takes before it changes
anything, into `backups/<UTC timestamp>/`: the database's SQLite file, the
local storage root, every person's kept
folders and `/work` with each program's sign-in (the `homes` volume whole),
the managed scaffold files the folder holds, the keyring, `.env` and
`docker-compose.yml`, with `snapshot.json` written last. It takes the
stack's lock first, and before anything stops it refuses a snapshot the
disk that holds `backups/` has not the room for, saying what it needs and
what is free. A running
CYFR is stopped for it as an update stops it, on a hosting machine every CYFR it serves, and started again afterwards,
also when the snapshot fails; a stopped one stays stopped. It refuses while
a server outside this stack still holds a slot of its database. A snapshot
holds the keyring, the database and every program's sign-in: keep it as
you keep the data. `cyfr backup`'s last line names the restore command.

**Onto a new machine.** A snapshot is its folder, `backups/<timestamp>/`
in CYFR's folder: copy it off the machine and keep it as you keep the
data. On the new machine, install `cyfr`, run `cyfr up --no-interactive`
(`cyfr up --enterprise` for a hosting machine's snapshot), which sets CYFR
up and starts it, copy the snapshot to `backups/<timestamp>/` in CYFR's folder, and run
`cyfr restore ~/cyfr/backups/<timestamp>`, naming the snapshot by its
path. `cyfr restore` refuses where CYFR's folder holds no
`docker-compose.yml`. It gives people's programs
a computer of their own only where the `.env` it replaces named both
devices, `/dev/kvm` and `/dev/net/tun`, as the first `cyfr up` writes them on a
machine that has both. On a machine that has both, a `.env` that did not
name them takes them from `cyfr update`, which says first what it
removes. On a machine without them, each person's programs run in a
space of their own, and a program whose folder was made in a computer of
its own does not start until the machine has both and `cyfr update` has
run.

**Restore is declared.** `cyfr restore ~/cyfr/backups/<timestamp>` puts a snapshot
`cyfr backup` or `cyfr update` took back: it refuses an incomplete snapshot or one whose
layout it cannot put back, stops the stack and bars the server from starting
before anything lands: it sets `CYFR_RESTORE_INCOMPLETE` in `.env`, which
the image's entrypoint, `cyfr up` and `cyfr update` refuse, and removes the
stopped `cyfr` container. It refuses while any server of its database still
runs, on any host and of any release, and otherwise puts back the managed
scaffold files as they stood when the snapshot was taken, the database, the storage
root (each nested mount's bytes at its own source), every person's kept
folders and `/work` (the `homes` volume emptied, then written back whole,
its owners, modes and links as they were), the keyring, `.env`
and `docker-compose.yml`, and declares the restore before anything starts,
in a one-off container that sets the bar empty for itself alone:

```sh
docker compose run --rm --no-deps -T -e CYFR_RESTORE_INCOMPLETE= cyfr bin/cyfr eval 'Cyfr.Release.mark_restore()'
```

It prints a line `CYFR_RESTORE_ID=<CYFR id>:<restore id>` for each CYFR it
declared the restore in, then `CYFR_RESTORE_DECLARED=<count>`; a run that
prints no count did not declare every CYFR, and is run again.

and only then takes the bar out of `.env` and starts the stack
(`--no-start` leaves it stopped). It runs as you, with no sudo, also on
native Linux, where the server's container owns the storage root once the
stack has run: the storage root, the kept folders and the SQLite file are written through
the stack, as `cyfr update` and `cyfr backup` read them, by one-off
containers of the snapshot's image (pulled first when this machine has
none), the binds they replace writable and every other mount of the
`cyfr` service read only, with no network, from what `cyfr` streams them
of the snapshot; the declaration's run hands what they wrote to the
image's user, as every start does. A bind that is a parent of the storage
root (say `./:/app` with the storage root at `/app/data`) is writable to
those containers whole, and only their arguments keep the write inside
the storage root; on kernels before 5.12 Docker's read-only does not
reach a read-only mount's submounts. `.env`, `docker-compose.yml`, the
scaffold files and `.cyfr/` are written as you, and CYFR's folder is
refused before anything stops when you cannot write it. A restore cut short anywhere leaves the
bar up; `cyfr restore <backup>` run again puts every part back and
declares it. While that bar is up, the restore of another backup refuses a
database that does not answer, which the one cut short may have left half
written, and names that restore to run again first. A backup put back by hand, with no bar in `.env`, is declared
by the same command, with every server of the database stopped, before its first start.
A snapshot taken before snapshots held the kept folders is refused once
the stack is stopped, with `.env` and `docker-compose.yml` put back as they
were: putting it back would leave every program's folder and its sign-in
as they are now.
The next boot retires what the backup's authority
could still do before it admits anything: every session ends; API keys
and webhook secrets are suspended until their person re-enables each from
the system layer's checklist under a fresh confirmation; every device
connected there is suspended and its certificate revoked, and comes back
by connecting again as it did the first time; every grant of an entry asks
for consent again; reagents' standing permissions, unused once-bindings and pending
confirmations are dropped; every invitation link still open and every
share are revoked; the setup link is spent; every stored credential is unusable until it is rotated
where it came from and entered again; and runs open at the backup end
uncertain and none resumes. A program's own sign-in is the exception: no
CYFR holds it, so none can suspend it, and it comes back live with its kept
folder, one signed out since the backup included; where the backup's copy
may be known, sign the program out at its provider and reset its folder
(**Reset folder**), then sign it in again. No CYFR holds an account's keys, so people
sign in again with their passkeys and devices. A CYFR restored with no one set up
on it needs a new setup link: take `CYFR_SETUP_TOKEN` out of `.env`, then
run `cyfr down` and `cyfr up`, which writes a new one and prints its link.
[identity-guide.md](identity-guide.md) has the person's side. The
registry push tokens stay as the backup restored them. An object store (`CYFR_STORAGE=s3`) is
outside the snapshot: objects written since it stay in the bucket.

A snapshot holds the relay region the link runs on, and a restore puts it
back in the link service's volume, `link-state`, onto this machine or
another, so the link every CYFR app saved stays good. A snapshot with no
region restores none and leaves the machine's as it is.

A snapshot holds neither this machine's tailnet identity (the
`tailscale_state` volume) nor `.cyfr/`, so a restore leaves the machine on
the tailnet as it is. When the restored `.env` names a tailnet address and
names another machine than this one, or this machine has joined no
tailnet, as on a new server, CYFR starts answering on this machine
only and `cyfr restore` exits with status 3, saying so. `cyfr access browser tailnet` then joins the machine, or offers
to move CYFR to the machine's current tailnet name. A new name is a new
address: everyone signs in again there, and each command line connects
there anew ([devices-guide.md](devices-guide.md#when-cyfrs-address-changes)).

A restore that is not declared keeps the backup's authority, and CYFR
cannot tell it was restored: sessions, keys and grants the backup holds
still work, and a revocation made after the backup was taken is not seen.
Declare every restore.

A backup restores the server, and an account only where the server serves
its account service: an account lives at its account service, and the
person recovers it with their recovery code at `/account/recover`. A CYFR lost with no backup to put back is set up anew,
and its people, admitted again by its setup and its invitations, sign in
with the accounts they have, with new athanors there; their athanors and
thread seats at every other CYFR stand. [identity-guide.md](identity-guide.md)
says what each loss costs.

### Hosting many CYFRs

The hosting application runs many CYFRs in one server, each with a database
file, a storage root and secrets of its own. It is Fair Source
(FSL-1.1-Apache-2.0, `apps/enterprise/`) and ships only in the
`cyfr_enterprise` release. Each release publishes two images of CYFR's
server, scanned and signed alike, each named by its digest in the
release's signed `release.json`:

| image | what it runs |
|---|---|
| `ghcr.io/cyfrworks/cyfr` | the open-source core (Apache-2.0): one CYFR on a machine. It, the `cyfr` release and the scaffold carry nothing of `apps/enterprise` |
| `ghcr.io/cyfrworks/cyfr-enterprise` | the core with the hosting application, labelled `Apache-2.0 AND FSL-1.1-Apache-2.0`: many CYFRs on a hosting machine. Its `bin/cyfr` is the `cyfr_enterprise` release's |

A hosting machine is set up afresh in CYFR's folder; a CYFR that exists
does not become one in place. `cyfr up --enterprise` over one names the
way that works: `cyfr uninstall`, then the folder and the volumes it
leaves removed by the commands it prints. `cyfr backup` writes its
snapshot under `backups/` in that folder, so one taken to keep the CYFR's
data is moved out of the folder before it is removed. The install script hands its arguments to
the `cyfr up` it runs (with `cyfr` installed, `cyfr up --enterprise` does
the same):

```bash
curl -fsSL https://raw.githubusercontent.com/cyfrworks/cyfr/main/scripts/install.sh | sh -s -- --enterprise
```

`cyfr up --enterprise`, where CYFR's folder holds no CYFR, writes
`CYFR_ENTERPRISE=on` into `.env` and starts the machine; where the folder holds an
ordinary CYFR it is refused and nothing is written, and the refusal says
the way that works: take that CYFR off with `cyfr uninstall` (`cyfr
backup` first keeps its data), remove what it leaves, its folder and its
volumes, by the commands it prints, then install again with the line
above. It and `cyfr update` pin the `cyfr` and `link` services of
`docker-compose.yml` to the enterprise image by its digest in the verified
`release.json`. `.env` holds the machine's keys (`CYFR_SECRET_KEY_BASE`
and the Locus keys) and none of one CYFR's: no keyring, instance id, setup
token or tunnel key, which `create` makes for each CYFR. The machine has no
browser address of its own and no link: `CYFR_BROWSER=proxy` with
`CYFR_HOST=localhost` and no `CYFR_PUBLIC_URL` or `CYFR_LINK`, and the
proxy listener published at `CYFR_PROXY_PUBLISH=127.0.0.1:4001`, trusting
one proxy in front (`CYFR_TRUSTED_PROXY_HOPS=1`). So `cyfr access browser`,
`cyfr access link` and `cyfr access screen` are refused there, before they
ask or change anything: each CYFR is reached at the address your proxy
serves; `cyfr access status` shows how the machine is reached. `cyfr up
--enterprise` says `Starting the hosting machine...` as its start begins,
and ends with no setup link, naming the `create` command that makes the
first CYFR, whose answer is that CYFR's setup link; a later `cyfr up`
prints none.

A CYFR is made in three steps:

1. **A name and your proxy.** Each CYFR has an address of its own,
   `https://<its name>`. Point each name's DNS at this machine, and have
   your own proxy serve each name with a certificate for it (one wildcard
   certificate serves every name under a domain) and forward it to the
   proxy listener, passing on the client's `Host`, which chooses the CYFR,
   and `X-Forwarded-For` with the client's address as the one trusted hop.
   CYFR installs no proxy: install one on this machine yourself, since the
   proxy listener answers on its loopback alone. One nginx site serves
   every name under `example.com`, and sends plain http to https:

   ```nginx
   map $http_upgrade $connection_upgrade {
       default upgrade;
       ''      close;
   }

   server {
       listen 80;
       server_name *.example.com;
       return 301 https://$host$request_uri;
   }

   server {
       listen 443 ssl;
       server_name *.example.com;
       ssl_certificate     /etc/ssl/certs/example.com.pem;
       ssl_certificate_key /etc/ssl/private/example.com.key;

       location / {
           proxy_pass http://127.0.0.1:4001;
           proxy_http_version 1.1;
           proxy_set_header Host $host;
           proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
           proxy_set_header X-Forwarded-Proto $scheme;
           proxy_set_header Upgrade $http_upgrade;
           proxy_set_header Connection $connection_upgrade;
           proxy_buffer_size 32k;
           proxy_buffers 8 32k;
           proxy_busy_buffers_size 64k;
       }
   }
   ```

   A name the index holds no CYFR for is answered 404.
2. **Create.** The operator's commands run inside the running `cyfr`
   container, from CYFR's folder (`~/cyfr`, or the absolute folder
   `CYFR_FOLDER` names), where Docker Compose finds the stack; no
   operator command is reached through the proxy listener. The line
   `cyfr up --enterprise` ends on enters the folder itself, so it runs
   from anywhere:

   ```bash
   cd ~/cyfr && docker compose exec cyfr bin/cyfr rpc 'IO.inspect(Enterprise.Hosting.Operator.create(%{address: "https://acme.example.com"}))'
   ```
3. **The setup link.** `create` answers the new CYFR's id and its setup
   link, `https://acme.example.com/setup#<token>`; opened in a browser,
   it sets up that CYFR's first person. Everyone else comes in from a
   browser too, by an invitation link made on that CYFR: a hosted CYFR has
   no link, so the
   [Quick Start](#cyfr-on-a-server-the-cyfr-app-on-your-computer)'s
   invitation for someone's CYFR app cannot be made there.

Under the release's `CYFR_DATA_PATH`, each CYFR lies in `cyfrs/<id>/`:
`cyfr.db`, `storage/` (or, with `CYFR_STORAGE=s3`, the bucket's prefix
`<prefix>/<id>`) and `secrets/` (mode 0700: `keyring.json` and
`setup_token`, each mode 0600). The list of the CYFRs this server holds,
their addresses and states, is the index, `host/index.db`. A CYFR opens at
its first request or its next due time and is closed once nobody has used
it for 15 minutes; an opening that fails is asked again 5 seconds later,
the wait doubling up to 5 minutes.

The operator's commands run in the running release, from CYFR's folder,
each acting on one CYFR and leaving the others serving:

```bash
cd ~/cyfr   # or the folder CYFR_FOLDER names
docker compose exec cyfr bin/cyfr rpc 'IO.inspect(Enterprise.Hosting.Operator.create(%{address: "https://acme.example.com"}))'
# or, in place of the line above, to make it without opening it:
docker compose exec cyfr bin/cyfr rpc 'IO.inspect(Enterprise.Hosting.Operator.create(%{address: "https://acme.example.com"}, open: false))'
docker compose exec cyfr bin/cyfr rpc 'IO.inspect(Enterprise.Hosting.Operator.setup_link("<id>"))'
docker compose exec cyfr bin/cyfr rpc 'IO.inspect(Enterprise.Hosting.Operator.open("<id>"))'
docker compose exec cyfr bin/cyfr rpc 'IO.inspect(Enterprise.Hosting.Operator.close("<id>"))'
docker compose exec cyfr bin/cyfr rpc 'IO.inspect(Enterprise.Hosting.Operator.remove("<id>"))'
```

- `create` answers the new CYFR's id and its setup link
  (`https://<address>/setup#<token>`), opening it unless given
  `open: false` as a second argument, a keyword list, as the line marked "or" does in place of the one above it. Two CYFRs cannot share a host name:
  a `create` asked again is refused `{:address_taken, host}`, and the
  operator finds the id in the index's rows (below) and asks
  `setup_link(id)` for a link.
- **The setup link is a credential.** It is shown once, as the command's
  answer, and nowhere else: never in a log line or an error. `setup_link`
  issues a new one; from then on every older link admits no one.
- `close` closes a CYFR as an operator's close, waiting up to 30 seconds
  for its work; `{:error, :busy}` leaves it serving. A closed CYFR opens
  again at its next request.
- `remove` deletes a CYFR for good: its program disks, its folder (or its
  S3 prefix) and its row. It is refused with `{:error, :pending_work}`
  while the CYFR has work due now: the due opening finishes it, and the
  removal is asked again.
- One command runs on a CYFR at a time: a second command on a CYFR whose
  command, or whose recovery at a start, is still under way is refused
  with `{:error, :command_under_way}`, and is asked again once the first
  has answered. A command answers `{:error, :ended}` and no link when a
  restart of the release, or of its hosting tree inside a running release,
  ended it, or when it crashed. After a restart, the start finishes or
  undoes what it left; after a crash nothing does until the release's
  next start (a create's address stays taken until then), so the
  operator asks again.

**Seeing and clearing a CYFR that failed.**
`docker compose exec cyfr bin/cyfr rpc 'IO.inspect(Enterprise.Hosting.Index.rows())'`,
from CYFR's folder, lists every CYFR with its state and, while one is being made or removed,
its `operation`. A CYFR whose database or description a start's
recovery found broken is `failed` and answers no request; the log line
`[Enterprise.Hosting.Recovery] CYFR <id> failed its recovery` names its
id and the kind of fault, never a key or a path. Once the fault is
mended, `open` turns it `closed` and opens it, running its checks again. A creation or a removal that a crash
stopped is finished at the release's next start; one whose finishing
fails keeps its state and its `operation`, is logged with its id, and is
tried again at each start, so the operator mends the cause (a folder's
permissions, the bucket's reach) and restarts the release, or asks
`remove` again for a removal. A failed CYFR whose keyring cannot be
read refuses the machine's restore until that CYFR is mended or removed.

## CLI Reference

Commands marked with `[i]` support interactive selection when run without arguments.

### Server

| Command | Description |
|---------|-------------|
| `cyfr up` | Where CYFR's folder holds no CYFR, the first run: on Ubuntu 26.04 LTS at a terminal first installs the Docker, Docker service and `docker` group membership the machine lacks, after saying so and showing the commands, through one `sudo`, asking nothing (Ctrl-C at its password prompt changes nothing and exits 130); makes the folder at its first write, downloads `docker-compose.yml` + `Caddyfile`, writes `.env` with the stack's keys and the setup token minted into it, creates dirs and pulls the images (`--no-pull`); asks nothing of how CYFR is reached, which is this computer only, with the link on; then starts CYFR; an interrupt before the start ends it, starting nothing, and `cyfr up` goes on from there, and one once the start has begun lets the start run to its end; `--enterprise` sets up a hosting machine instead, its `cyfr` and `link` services on the enterprise image (see [Hosting many CYFRs](#hosting-many-cyfrs)), refused where an ordinary CYFR exists. Where CYFR is set up: adds only the keys `.env` lacks, naming them (`--force` lays the deploy files down again; never replaces `.env`), then starts the stack under its lock, every start first pulling the images it starts that this machine lacks (`--no-pull` skips it): cyfr, locus and its guard, and the proxy `CYFR_BROWSER` selects (tailscale for tailnet, caddy for domain, none for none and proxy); refuses a `.env` that contradicts its access settings with the server's own sentence, and ends on the ways in: the link for the CYFR app, Prism's addresses, on a first start with no one set up yet how the first person is set up (the setup link, from a phone or laptop with Tailscale on for a tailnet address, or this machine's screen, a reboot away until it runs), with no browser address the commands that add one, and, where this machine's screen could show CYFR and does not, `cyfr access screen on` |
| `cyfr setup` | Open the CYFR app, which sets CYFR up in its folder on this computer, a running app shown as it is; refuses without the app installed or, on Linux, without a display, naming `cyfr up` |
| `cyfr access browser <kind>` | Choose CYFR's browser address, `none`, `tailnet`, `domain` or `proxy`: asks first about a tailnet join the change needs, saying the name it joins as becomes public, shows who will reach it and at what address, then each other setting that changes, before → after (the certificate email, the ports opened, a tailnet machine replaced, the port on this computer), and what an address change costs unless no one is set up on CYFR yet; a no changes nothing and exits 0; then stops the stack, rewrites `.env` and starts what ran (`--domain`, `--acme-email`, `--publish`, `--tailscale-auth-key-file`, `--hostname`, `--new-node`, `--yes`; a join's approval link opens in the default browser on a machine with a display, `--no-open` not; `--tailscale-auth-key-file` and `--hostname` apply to a new join, so a machine already on the tailnet refuses them without `--new-node`); when CYFR has a tailnet address and its Serve is closed (HTTPS off, say), `cyfr access browser tailnet` serves it on the tailnet again; after a change it prints the address and its QR code, and after a change of address the setup link at the new address, which sets up the first person of a CYFR no one is set up on; `cyfr access --resume` finishes a change an interruption left |
| `cyfr access link <on\|off\|show\|rotate>` | Turn the link for the CYFR app on or off, showing the change and asking first; show the link, with its QR code at a terminal (the setup link's while no one is set up); or give CYFR a new tunnel key, which is a new private address and a new link to give every installation, listing first what an address change breaks |
| `cyfr access screen <on\|off>` | Show CYFR on this machine's own screen at power-on, alone on it with no login prompt, on Ubuntu 26.04 LTS on amd64 or arm64: says what it does, shows the commands and runs them through one `sudo`, asking nothing (Ctrl-C at its password prompt changes nothing); run it again to rewrite what shows it; or give the screen back to its login prompt, leaving the packages and the CYFR app |
| `cyfr access status` | Show how CYFR is reached, whether this machine's own screen shows CYFR, what runs and the last change, without the lock and changing nothing |
| `cyfr down` | Stop the stack under its lock: stops and removes every container of the project and keeps its networks; refuses where CYFR's folder holds no compose file |
| `cyfr update` | Update the installed CYFR app by its own installer and this program to the newest release (through brew for a Homebrew install), then the CYFR in its folder to it: shows what changes and asks (`--yes`), verifies the release's signed manifest, pulls every image of the release's `docker-compose.yml` by digest, stops the stack, snapshots it into `backups/`, writes the release's `docker-compose.yml` in place of yours, its images pinned to the release's digests (the snapshot keeps yours), and starts it, done once every service of the stack is up (see **Upgrading**); `--version <version>` installs exactly that release, a pre-release or an older one included; removes from `.env` each setting the release this CYFR ran shipped in its `.env.example` that the new release's `.env.example` does not declare, sets each line holding the old `.env.example`'s value to the new one's where it changed, names both, and names the lines you set that name a service the release no longer runs, leaving every value you set and `Caddyfile` alone, asks before it replaces a `docker-compose.yml` you changed (`--yes` does not answer that), starts a CYFR already on the release and waits for its stack, refuses a CYFR on a newer release and a `docker-compose.yml` without a `cyfr` service and a service running the `cyfr-locus` image |
| `cyfr backup` | Take a snapshot of CYFR into its folder's `backups/`, the one `cyfr update` takes, which `cyfr restore` puts back; a running stack is stopped for it and started again; see **Backup and restore** |
| `cyfr restore <snapshot>` | Put a snapshot from `backups/` back with the stack stopped (refused while any server of its database runs), declare the restore and start the stack (`--no-start` leaves it stopped); see **Backup and restore** |
| `cyfr uninstall` | Take CYFR's stack and this program off this machine (see **Uninstalling**): stops CYFR as `cyfr down` does and removes nothing else from CYFR's folder; shows what it removes and leaves, asks once (`--yes`), removes the stack's networks and images, the screen service, the CYFR app's package (on a Mac its bundle; on Windows it names Windows Installer's removal), the link in `/usr/local/bin` and this program, never the `cyfr` inside an app alone, keeping either when the folder holds it or its target; removes the tailnet join's network and the record of the newest release in `~/.cyfr`, with `~/.cyfr` where it held only that; leaves the folder, the volumes, `~/.cyfr` (settings and device key) and the AppArmor profile, naming each by its path with the one command that removes it |
| `cyfr apparmor-profile` | Print the AppArmor profile built into this `cyfr`, under its name, the one Locus runs under on a host with AppArmor, for root to install and load: `cyfr apparmor-profile \| sudo sh -c 'cat > /etc/apparmor.d/<name> && apparmor_parser -r -W /etc/apparmor.d/<name>'` |

> `cyfr --version` and `cyfr status` print a one-line hint when a newer release is available. The check only runs in an interactive terminal and is cached for a day; set `CYFR_NO_UPDATE_CHECK=1` (e.g. in your shell profile) to turn it off.

### Identity

| Command | Description |
|---------|-------------|
| `cyfr whoami` | Show who this command line calls CYFR as: the API key's name, its person's name and role (administrator or person), the address it called, their name at the registry this CYFR is configured with, or that it is not finished yet (Settings' **Finish your name**), when this CYFR holds their push tokens (dev mode's **Registry** page makes them), their athanor, their publisher memberships and their id here (`usr_…`) |
| `cyfr status` | Check system health (includes CLI version) |
| `cyfr athanor get` | Your athanor: show it (whether it is provisioned, its settings, which you change on the **Settings** page, and the step a failed provisioning stopped at, which the Aqua panel's **Retry** retries) |

### Entries

| Command | Description |
|---------|-------------|
| `cyfr new reagent\|tincture <name>` | Scaffold a new reagent or tincture project |
| `cyfr build compile <ref>` | Compile a reagent or tincture (auto-registers) |
| `cyfr build validate <base64>` | Validate a base64-encoded WASM binary |
| `cyfr build toolchains` | List available build toolchains |
| `cyfr search <query>` | Search the registry, `--kind r` or `--kind t` for one kind, `--embeddable` for this athanor's reagents another may embed as a library |
| `cyfr list` | List installed entries, `--kind r` or `--kind t` for one kind, `--embeddable` for the reagents another may embed as a library |
| `cyfr inspect <ref>` | Show an entry's details, a reagent's functions with their schemas, declared needs/caps, and dependency tree `[i]` |
| `cyfr pull <ref>` | Fetch an entry and its dependencies from the registry |
| `cyfr register` | Scan and register all local entries (auto-pulls dependencies) |
| `cyfr profile list <ref>` | Show an entry's profiles and consent revisions; **Revoke** on a grant in **Compendium** takes one back |
| `cyfr run <ref> <function> --args <json>` | Run one function of a reagent with its arguments, a JSON object `[i]` |
| `cyfr fork <reference>` | Copy a published entry into your local namespace for customization |
| `cyfr remove <ref>` | Remove an entry `[i]` |
| `cyfr schedule list/get/update/pause/resume/delete` | Manage cron schedules for recurring execution, which the **Schedules** page makes `[i]`; `"keep_outcome": true` in a schedule's metadata files each run's output as a note in its athanor |

### Tinctures

| Command | Description |
|---------|-------------|
| `cyfr tincture visibility get <publisher> <name>` | Check whether a tincture is private to Prism or publicly reachable |

### MCP Servers

| Command | Description |
|---------|-------------|
| `cyfr mcp remove <name>` | Remove an external MCP server `[i]` |
| `cyfr mcp list` | List all connected MCP servers |
| `cyfr mcp get <name>` | Show server details and tools `[i]` |
| `cyfr mcp test <name>` | Test connectivity to a server `[i]` |
| `cyfr mcp enable/disable <name>` | Enable or disable a server |
| `cyfr mcp refresh [name]` | Refresh tool list from one or all servers |
| `cyfr mcp restart <name>` | Restart a program's processes |

### Security

| Command | Description |
|---------|-------------|
| `cyfr call vault '{"action":"list",…}'` | Manage vault entries (encrypted credentials): create/rename/rotate/rebind/revoke/delete, `authorize` for OAuth — an API key lists them and is refused every change, which a person makes signed in, on the console's Vault page or from a paired device |
| `cyfr key create/list/get/revoke/rotate` | Manage API keys `[i]` |
| `cyfr call oauth '{"action":"set_client",…}'` | Store an OAuth app's client credentials per provider; user grants run through the grant sheet on **Compendium** and the console's Vault page |

### Administration

| Command | Description |
|---------|-------------|
| `cyfr log list/get/correlate` | View and inspect MCP request logs |
| `cyfr decision list/get/correlate` | View the athanor's admission decisions, and cross-reference a request's decisions with its logs and executions; a platform admin reads the host's own on the **Settings** page |
| `cyfr retention show/set/cleanup` | Manage data retention policies |
| `cyfr aqua list/get/status/skills` | Read the Aqua soul, crew, guides and scrolls, and see which files are shipped, edited or yours; Aqua's restore puts the shipped files back `[i]` |
| `file offer/offers/accept/decline/withdraw` (MCP) | Offer a snapshot of a file to someone you share a thread with, list the offers, and accept, decline or withdraw them |
| `cyfr call file '{"action":"list"}'` | The athanor's files as the Files page shows them, by the `action` `list`, `read`, `write` or `delete` and a `path` — `data/` open, `entries/` and `aqua/` shaped, `threads/` read and delete, `notes/` read-only; `write` takes binary content base64-encoded with `"encoding":"base64"`, and `read` answers a file that is not text in base64 |
| `cyfr registry whoami` | Show registry identity (push tokens, claimed namespaces) |
| `cyfr registry get-namespace <slug>` | Inspect a namespace at the registry this CYFR is configured with |
| `cyfr registry tokens list <ns>` | List a namespace's push tokens; the **Registry** page issues and revokes them |
| `cyfr registry members list <ns>` | List a publisher namespace's members; the **Registry** page adds, changes and removes them |
| `cyfr registry discover <namespace>` | List a publisher's entries on the registry |
| `cyfr webhook get/list/update/revoke/rotate` | Manage inbound HMAC-signed webhooks that call a reagent's function, which the **Webhooks** page makes `[i]` |
| `cyfr notify <event> <target>` | Send a webhook notification |
| `cyfr context list/set/add` | Manage server connections (local only) |
| `cyfr call <tool> [json-args]` | Invoke any MCP tool directly |

> Run `cyfr --help` or `cyfr <command> --help` for full usage details.

### Interactive Mode

Commands marked `[i]` support interactive selection — run them without arguments to get a picker. For example, `cyfr run` with no ref will prompt you to choose from installed reagents.

Use `--no-interactive` or set `CYFR_NO_INTERACTIVE=1` to disable interactive prompts (useful for scripts and CI).

### Non-interactive credentials (CI)

`cyfr` calls CYFR with an API key: the one `--token <cyfr_sk_…>` names on any command, else `CYFR_TOKEN`'s from the environment. Make one on CYFR's **API Keys** page, or with `cyfr key create` from a key that may manage keys; a command with neither says so and asks for one. A CI job or container passes it the same way. `~/.cyfr/config.json` keeps each context's address and never a credential.

CLI environment variables: `CYFR_FOLDER` (CYFR's folder, an absolute path; `~/cyfr` when unset), `CYFR_TOKEN` (credential), `CYFR_NO_INTERACTIVE=1` (no prompts), `CYFR_NO_UPDATE_CHECK=1` (no release check — air-gapped installs; set in the CYFR's `.env`, the server makes none either).

## Glossary

Each part of CYFR has one name, and the name is its directory, its binary or image, its compose service, its environment variable prefix, its MAC domain, its provider's service label and its log label. Words for a role inside a part stay English. What each part is responsible for, how the parts talk to each other and what must always hold are in [ARCHITECTURE.md](ARCHITECTURE.md).

| Name | Is | Directory | Binary or image | Compose service | Environment prefix | MAC domain | Service label | Log label |
|------|----|-----------|-----------------|-----------------|--------------------|------------|---------------|-----------|
| Prima | pure contracts and the rostered runtime primitives | `apps/prima` | in every release | — | — | — | — | `[Prima…]` |
| Arca | persistence: rows, blobs, cache, leases, retention kinds, the records and file entry points | `apps/arca` | the `cyfr` release | — | — | — | `arca` | `[Arca…]` |
| Sanctum | decisions and the gate: identity, tenancy, authority, consent, vault, caps, the operation table, admission and dispatch, the request log and decision record | `apps/sanctum` | the `cyfr` release | — | — | — | `sanctum` | `[Sanctum…]` |
| Cyfr | the host: boot, ownership, bus, telemetry, configuration and settings, the endpoint and every other admission path, wiring | `apps/cyfr/lib/cyfr`, `apps/cyfr/lib/cyfr_web` | the `cyfr` release, image `cyfr` | `cyfr`, with `caddy` in front for a domain address and `tailscale` in front for a tailnet address, with a loopback SOCKS5 proxy for this device's browser, and `link` beside it for the CYFR app | `CYFR_` | — | — | `[Cyfr…]` |
| Compendium | entries: reagents and tinctures, manifests, registry, activation, provenance, builds over Locus, the tincture rules | `apps/cyfr/lib/compendium` | the `cyfr` release | — | — | — | `compendium` | `[Compendium…]` |
| Aqua | the assistant: a person's own threads, its crew and their child threads, turns, notes, attachments, memory, saying a line aloud into a shared thread, its providers | `apps/cyfr/lib/aqua` | the `cyfr` release | — | — | — | `aqua` | `[Aqua…]` |
| Opus | execution: admission, attempts, HostAPI, WorkerAPI, guest egress, schedules | `apps/cyfr/lib/opus` | the `cyfr` release | — | `CYFR_OPUS_`, `CYFR_HOST_API_` | — | `opus` | `[Opus…]` |
| Emissary | external application protocol adapters: MCP in both directions (external MCP servers over HTTP or through Locus), the HTTP API and its event streams, health, webhooks, the vault's OAuth callback, tinctures' files and data routes | `apps/cyfr/lib/emissary`, `apps/cyfr/lib/emissary/web` | the `cyfr` release | — | — | — | `emissary` | `[Emissary…]` |
| Prism | the screen: the console | `apps/cyfr/lib/prism`, `apps/cyfr/lib/prism_web` | the `cyfr` release | — | — | — | — | `[Prism…]` |
| Codex | the CLI | `apps/codex` | the `cyfr` binary | — | — | — | — | — |
| Locus | where untrusted things run: the roles runtime (WASM), builds and programs, under the keeper `cyfr-locus` | `apps/locus` | the keeper binary `cyfr-locus`, which runs every role, image `cyfr-locus` | `locus`, `locus-guard` | `LOCUS_RUNTIME_`, `LOCUS_BUILDS_`, `LOCUS_BACKENDS_`, `LOCUS_LOG_`, `KEEPER_`, `RUNTIME_`, `CYFR_LOCUS_RUNTIME_`, `CYFR_LOCUS_BUILDS_`, `CYFR_LOCUS_BACKENDS_` | `cyfr-locus/v1`, with its `runtime`, `builds` and `backends` services, each under a key of its own | — | `[Locus…]`, `[cyfr-locus]` |
| Enterprise | the hosting application, source available (Fair Source, FSL-1.1-Apache-2.0): many CYFRs in one BEAM, each in a file and folders of its own, listed in the host's index, opened on a request or a due time and closed when idle | `apps/enterprise` | the `cyfr_enterprise` release, image `cyfr-enterprise` | — | — | — | — | `[Enterprise…]` |
| provider | the implementation of a tool's operations, `<Name>.Provider` or `<Name>.Providers.<Tool>`; its service label is its part's name | — | — | — | — | — | — | — |
| facade | a part's own module, the one entry the parts above it call | — | — | — | — | — | — | — |
| port | one of four behaviours a lower part declares and a higher one implements, installed at boot | — | — | — | — | — | — | — |
| plane | the kind of caller an operation is admitted for: an external caller, or a call inside a running chain | — | — | — | — | — | — | — |
| actor | the tenant and identity carrier | — | — | — | — | — | — | — |
| athanor | the tenancy unit, one person's own place, with no organization or project above it; the one CYFR that holds it decides everything about it | — | — | — | — | — | — | — |
| shared thread | a place people talk, which no athanor holds: a title, its people, each equal, and their messages and attachments, with nothing running in it; a pair is a shared thread of two, fixed at its birth | — | — | — | — | — | — | — |
| lease | a control-plane server's database-held claim to its slot | — | — | — | — | — | — | — |
| fence | the lease row's renewal token, which each renewal and takeover of the row names and raises; never a publication's identity ([`ARCHITECTURE.md` §6.3](ARCHITECTURE.md#63-publication)) | — | — | — | — | — | — | — |
| attempt | one try at running an execution on a worker service | — | — | — | — | — | — | — |
| program | a command an athanor's admin defines, run by the Locus backends service as a process whose lines go to and from CYFR, marked `mcp` (CYFR speaks MCP to it) or `driven` (a person or a brain runs it); what Prism's **Programs** page lists beside the tool servers elsewhere | — | — | — | — | — | — | — |
| account | a person: their name, their identifier and the log of their keys at one account service; every CYFR admits accounts by name and holds none of their keys | — | — | — | — | — | — | — |
| person identifier | `per_…`, the hash of the first entry of an account's log: it names the account at every CYFR, its name at the registry names it, and it admits it nowhere by itself | — | — | — | — | — | — | — |
| account service | the service that keeps each account's log in one order and serves the account pages its passkeys live on, cyfr.run unless `CYFR_DIRECTORY_URL` names another; it holds no private key and no address of any CYFR | — | — | — | — | — | — | — |
| account pages | `/account/new`, `/account/sign`, `/account/add`, `/account/devices` and `/account/recover` at the account service: an account is made there, signs a CYFR's request, adds a device, lists and removes its keys, and is recovered with its recovery code | — | — | — | — | — | — | — |
| recovery code | one line starting `CYFR-` that spells an account's identifier and a recovery secret, whose key adds or removes any key of the account or replaces every one; only a code adds another | — | — | — | — | — | — | — |
| passkey | a key of an account that the person's phone or computer keeps for the account service's address, which signs them in and confirms their changes at every CYFR that uses that service | — | — | — | — | — | — | — |
| device key | the key a device makes and never exports, under its chip's PIN or a passphrase, one per machine for every CYFR, listed in its account's log | — | — | — | — | — | — | — |
| device certificate | a CYFR's own short-lived statement, signed with its installation key and read by no other CYFR, that a device key of an account is admitted there, naming the key, its client, the account, the head it was issued under and the athanor | — | — | — | — | — | — | — |
| paired client | a device or a passkey of an account as one CYFR knows it, by its key, from its first sign-in there; revoked there on its own, and ended at every CYFR by removing its key from the account | — | — | — | — | — | — | — |
| fresh confirmation | a key of the person's account signing one pending confirmation, a passkey at the account pages or a device after its unlock; each sensitive change needs one | — | — | — | — | — | — | — |
| pending confirmation | one sensitive change waiting for its fresh confirmation, with the preview CYFR stores and shows on every device of the person's | — | — | — | — | — | — | — |
| origin | how a run started, `interactive`, `programmatic`, `schedule` or `webhook`, set by the path that admitted it, for the record; a run stands on its person's grant whatever started it | — | — | — | — | — | — | — |

Every setting of the control plane is a `CYFR_` variable; a part named with a prefix of its own beneath it owns those settings. A setting an island reads carries the island's own prefix, and the control plane's copy of an island's key carries `CYFR_` before it: `CYFR_LOCUS_BACKENDS_KEY` in `.env` is `LOCUS_BACKENDS_KEY` in the `locus` service. `HostAPI` and `WorkerAPI` are protocol names, and `CYFR_HOST_API_` serves the first.

## Documentation

| Document | Description |
|----------|-------------|
| [Configuration Guide](configuration-guide.md) | Every deployment variable, machine setting and platform setting, with its default |
| [Integration Guide](integration-guide.md) | How to use CYFR as your application backend |
| [Reagent Guide](reagent-guide.md) | Practical guide to building reagents |
| [Tincture Guide](tincture-guide.md) | Practical guide to building tinctures |
| [Identity Guide](identity-guide.md) | Your account at every CYFR: its name, identifier, keys and recovery code, the account pages, signing in and invitations, and what each loss costs |
| [Devices Guide](devices-guide.md) | Adding a device to your account by approval, how it stays connected at each CYFR, and confirming a sensitive change with a key of yours |
| [Architecture](ARCHITECTURE.md) | What each part of CYFR owns, how the parts talk to each other, and why |

## Verifying Releases

The install script verifies the cosign signature over the release's
`checksums.txt` as the release workflow's for the version it installs
(identity exactly `release.yml@refs/tags/<version>`, as `cyfr update` checks
it in process), then the SHA-256 checksum of the download against it, and
**fails closed** on any mismatch or missing tooling: without `cosign` on your
PATH it refuses, showing the commands that install it on Ubuntu 26.04 and
macOS (at a terminal on Ubuntu 26.04 it installs it first). Two knobs adjust the policy:

- `CYFR_ALLOW_UNVERIFIED=1` — install without cosign or without the
  signature bundle: the checksum is still verified, the signature is not.
- `CYFR_INSECURE_SKIP_VERIFY=1` — skip verification entirely (not
  recommended; for airgapped/bootstrap edge cases).

A release signs and attests its `checksums.txt`, which holds the SHA-256 of
each download, the CYFR app's five installers among them. To verify manually,
verify `checksums.txt`, by its attestation or its signature, and then the
download against it (on a Mac `shasum -a 256 --check --strict` in place of
`sha256sum --check --strict`; on Windows compare `Get-FileHash <file>` with
the file's line):

```bash
# GitHub Attestation of the checksums (just needs gh CLI)
gh attestation verify checksums.txt --owner cyfrworks

# The file you install, beside checksums.txt, against its own line there:
# this fails unless checksums.txt lists exactly that file and it matches
FILE=cyfr-desktop_0.9.0_linux_amd64.deb
awk -v f="$FILE" '$2 == f' checksums.txt | sha256sum --check --strict

# Full Sigstore verification (maximum rigor): the release workflow at the
# tag of the version you downloaded, as install.sh and cyfr update verify it
VERSION=0.9.0
cosign verify-blob \
  --bundle checksums.txt.sigstore.json \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity "https://github.com/cyfrworks/cyfr/.github/workflows/release.yml@refs/tags/$VERSION" \
  checksums.txt
```

## License

The CYFR core, including authentication, policy and the vault, is open
source under the **[Apache License 2.0](LICENSES/Apache-2.0.txt)**. You may
run, study, change, redistribute and offer it, for any purpose, keeping its
license and notices. The source files the `license-lint` workflow checks
carry `SPDX-License-Identifier` headers;
third parties' code and media in the tree keep the licenses they carry. See
[`LICENSE`](LICENSE) for the top-level pointer and
[`FAIR_SOURCE.md`](FAIR_SOURCE.md) for the practical Q&A.

The hosting application, which runs many CYFRs for others, lives in
`apps/enterprise/` and is Fair Source: the **Functional Source License 1.1**
with **Apache 2.0** as the Future License
([`FSL-1.1-Apache-2.0`](LICENSES/FSL-1.1-Apache-2.0.txt)), which permits
"any purpose other than a Competing Use", as that text defines it, and
grants each version an additional Apache 2.0 license two years after it is
made available. The ordinary release and the public images carry none of
it; the `cyfr_enterprise` release carries it with both licences' notices.
