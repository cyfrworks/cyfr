<p align="center">
  <img src="apps/cyfr/priv/static/images/logo.png" alt="CYFR" width="200" />
</p>

<p align="center">CYFR is said <em>cipher</em>.</p>

<p align="center">
  <img src="https://img.shields.io/badge/status-alpha-orange" alt="Status: alpha" />
</p>

Status: alpha. CYFR works end to end and is tested hard, but between releases a schema change can mean recreating your database, behaviour changes without a compatibility layer, and there is no support promise. Read the release notes before upgrading.

# Prompts aren't permissions

A prompt can tell a model what not to do, but you can only hope it obeys. CYFR controls what reaches a model through CYFR: the tools and servers you switch on. A key stays with CYFR, which attaches it to the request that uses it and never gives it to the model. A program brain also has its program's own tools, which CYFR does not limit.

# What is CYFR

CYFR is a self-hosted runtime and control plane for agents that call APIs, use data, and run workflows. If AI models are the new electricity (model proposes an action), CYFR is your electrical system that routes that power through controlled circuits (CYFR checks it against policies and permission granted by you) and run the appliances (a sandboxed program performs the action if allowed). **The brain is rented; the keys stay with you.**

When a task comes, search the registry or create your own reusable program for super fast execution instead of asking and waiting for a model to figure it out, especially when tasks become routine. **Pay for intelligence, not repetition.**

> **License:** the CYFR core, including authentication, policy and the vault, is open source under Apache-2.0. The hosting application and the hosting daemon are Fair Source. See [License](#license).

## How CYFR works

CYFR exposes reagents to agents as structured tools over [MCP](https://modelcontextprotocol.io/), and the runtime handles credentials, the questions a run asks you and the record of every run. A reagent is a small program CYFR runs for you in a sealed sandbox; it reaches only what its manifest declares, and CYFR asks you at each guarded call.

- **Reagent** (`r:`): WebAssembly built from Rust that exports typed functions, which agents, pages and the command line call with JSON.
- **Tincture** (`t:`): A tincture is a finished page you use and share; it runs in its own sealed frame on your screen, reaches only the reagents its manifest names, and CYFR asks you at each guarded call. It is HTML, JavaScript and CSS, served by CYFR inside Prism.

The Compendium is the catalogue of everything you can run or open here. An entry is anything in the Compendium: a reagent or a tincture. An entry's name begins with its kind: r: for a reagent, t: for a tincture.

### Interfaces

- **Prism**, the web face, at CYFR's one address, which a phone installs with "Add to Home Screen". `/` opens your canvas, and every page opens over it. A canvas is the page a thread shows.
- **The CYFR app** shows Prism in a window of its own on Linux, macOS and Windows, connected to a CYFR that runs elsewhere with no Docker on your computer, or sets CYFR up on the computer itself ([devices guide](devices-guide.md#the-cyfr-app)).
- **Codex**, the `cyfr` command line: it sets CYFR up and starts it, and calls a running CYFR to build, run and manage reagents and tinctures, from a terminal or CI.

## Quick Start

A **server** is a machine you reach over SSH, one with no screen, or one where you want the command line only. A **desktop** is a computer with a screen.

### On a server

```bash
curl -fsSL https://raw.githubusercontent.com/cyfrworks/cyfr/main/scripts/install.sh | sh
```

The script installs `cyfr` once cosign has verified the release's signature, and links it into `/usr/local/bin` with `sudo` where the folder it lands in is not on your `PATH`. On Ubuntu 26.04 LTS at a terminal it installs cosign itself; elsewhere it stops and shows how to install cosign, or `CYFR_ALLOW_UNVERIFIED=1` checks the download's checksum alone. At a terminal it then runs `cyfr up`, which sets CYFR up in its folder, `~/cyfr`, and starts it.

CYFR runs in Docker. On Ubuntu 26.04 LTS at a terminal, `cyfr up` installs what the machine lacks, Docker and the AppArmor profile that Locus, CYFR's sandbox, runs under: it shows the commands, then runs them with `sudo`, which asks for your login password once for the install and `cyfr up` together. Ubuntu's universe archive must be on (`sudo add-apt-repository universe`). Elsewhere, install Docker first: [Docker Desktop](https://www.docker.com/products/docker-desktop/) on macOS and Windows, or your distribution's packages on another Linux.

`cyfr up` ends on the next step: sign in to the CYFR app on your computer (below) and, under **Connect to CYFR Server**, scan the code it prints or paste its setup link, `cyfr://link/…/setup#…`. On the server's own screen it also prints a setup link for a browser there, `http://h-….localhost:4000/setup#…`, which it leaves out over SSH. At a terminal it then asks whether you want another way in: Tailscale, a domain, your own proxy or, where a monitor is connected to an Ubuntu 26.04 LTS machine with no desktop, that computer's own screen. Enter keeps the app alone, and [`cyfr access`](#how-cyfr-is-reached) asks again, any time. `cyfr access link show` prints the link again.

### On a desktop

Download the CYFR app from the [release](https://github.com/cyfrworks/cyfr/releases); its signed `checksums.txt` lists each package ([Verifying Releases](#verifying-releases)).

- **macOS** (Apple silicon; CYFR does not run on Intel Macs): open `cyfr-desktop_<version>_darwin_arm64.dmg` and drag CYFR to Applications. `brew install --cask cyfrworks/cyfr/cyfr` installs it too, from the first release that is not a pre-release.
- **Windows**: open `cyfr-desktop_<version>_windows_amd64.msi` (Intel and AMD) or `cyfr-desktop_<version>_windows_arm64.msi` (Arm). It is not signed yet: where Windows says **Windows protected your PC**, choose **More info**, then **Run anyway**.
- **Linux** (Ubuntu): download `cyfr-desktop_<version>_linux_amd64.deb`, or the `_arm64.deb` on Arm, and in its folder run `sudo apt install ./cyfr-desktop_*.deb`.

It opens on one sign-in, with your account or a new one ([devices guide](devices-guide.md#the-cyfr-app)). Every CYFR in it then opens with that sign-in. Signed in, it offers:

- **Connect to CYFR Server**, one that runs elsewhere: paste the link `cyfr up` gave you, or an invitation made for you, and press **Connect**. A plain link to a CYFR that has people waits for one of them to allow this computer ([devices guide](devices-guide.md#the-link)).
- **Don't have one? Set one up on this computer**: **Set up and start** does what `cyfr up` does, then opens CYFR with you as its first person. The app installs nothing itself: where this computer lacks Docker or, on Ubuntu 26.04, CYFR's AppArmor profile, its page says so and how to get it, with the commands to copy and run in a terminal on Ubuntu 26.04, and **Check again** looks again. There a first `cyfr up` in a terminal installs both and sets CYFR up instead; then the app's **Open CYFR** opens it.

The app includes the `cyfr` command, so the same commands work in a terminal: Homebrew, the `.msi` and the `.deb` put it on your `PATH`; after the `.dmg`, **Set up and start** links it for Terminal through macOS's administrator dialog, and a Mac that only connects to a CYFR elsewhere gets no link ([devices guide](devices-guide.md#the-cyfr-app), **Its `cyfr` in a terminal**).

### After either

**Set up its first person.** In the app that is the `@name` you signed in with. In a browser, on the setup page, sign in with your `@name` or get one (it comes with a recovery code to keep and a passkey). Your `@name` is kept at cyfr.run, so this step needs the internet. You become this CYFR's first person and its administrator, and Prism opens.

**Set Aqua up.** Aqua, your assistant, is the default member of your crew: a brain, such as a coding program on your own plan or a model provider's key, with a model. On the **Aqua** page, the first step, **Connect a program or a key**, has a row for each key and each program a crew member can run on, each with a button for its next step. The free way needs no key and no sign-in: press **Set up** on OpenCode's row, then **Install**, and confirm; once it is installed, its own free models answer, served by OpenCode's service under its terms, up to a limit that service sets. Then the second step, **Add a crew member**, stands filled in with what you connected: press **Add and make default**. A free model that stops at the limit answers again once OpenCode's service lifts it. Another free model may stop at the same limit or may still answer: to try one, press **Edit** on the crew member's row on the **Aqua** page. A program on a plan of your own, or a provider's key, has its own limits instead. No crew member ships, and more are made under **Crew**: **New crew member** opens the form that makes one, where you choose a brain you connected and its model, then press **Add crew member**; **Make default** on a row makes that member your assistant.

**Run a reagent.** `cyfr` calls the CYFR on its own computer, at port 4000 (with another `CYFR_PORT`, or once you chose another context, run `cyfr context add local http://127.0.0.1:<port>`, then `cyfr context set local`, first), so run it in a terminal there (on a server, its SSH session), with an API key: make one on the **API Keys** page, in **Settings**, at the foot of the strip on the left, with its default, **Run tools and read their runs**, then paste it at the first line here:

```bash
read -rs CYFR_TOKEN && export CYFR_TOKEN
cyfr run r:local.http api#read --args '{"url": "https://example.com"}'
cyfr -h
```

Nobody watches a key's run, so this first one stops before `r:local.http` reaches `example.com`, its card left on your screens in Prism, and says:

> The run stopped at a question: http wanted to reach example.com. Its card went to your screens in CYFR, where you answer it.

Answer the card **Always** and run it again. The **Compendium** page is in the **Developer** group of **Settings**.

**Let someone else in.** Under **Settings → People**, **Invite someone** makes one link, with its QR code: with their @name only they can use it, and left empty the first person to open it gets in. It works once, for seven days, in the CYFR app (**Connect**, then paste the link or show the code) and in a browser at this CYFR's browser address ([devices guide](devices-guide.md#the-link), **Inviting someone**; [identity guide](identity-guide.md#joining-by-an-invitation-link)). With no browser address and no link, until `cyfr access browser` gives it one, a browser opens an invitation link only on the computer that runs CYFR, as the link made says.

## Prism

Prism is one screen at CYFR's address: `/` is your canvas, and every page opens over it. Your threads and chats stand in a strip on the left: two tabs at its top choose between **Aqua**, today's thread and then your work, and **Chats**, the ones you share with people, the latest first. A row's two numbers say what is being worked on there and what is unread. **New** under Aqua starts a workspace thread for one piece of work, made when you send what you want done, and where more than one crew member can take work, **Runs on** chooses the one Aqua runs on there, which the thread's menu changes later; under Chats it starts a chat with a person or a group; the row at the list's foot unfolds earlier days and archived ones, and **Tinctures** and **Settings** stand at the strip's foot. A row opens in a panel beside the strip, which keeps a place of its own or lies over the canvas, as you choose. In a chat, **Ask Aqua about this chat** takes its name to today's thread, where Aqua answers you alone. On a phone the strip comes first, across the screen; a row opens its messages, with **Messages** and **Canvas** to turn between at the top. The dock at the bottom holds the tinctures you have open and tells what waits for your answer, and can be set to **Auto-hide** (**Settings → Preferences**, where **Appearance** sets light or dark, or follows your system). **Settings** is one window over the whole screen with every page listed at its left, the search on top, and the open page at its right; on a phone the list comes first, then the page. Aqua answers in your daily thread, one a day on every device, and writes its work there as cards you answer or dismiss; it answers only once your crew has a default member (**Set Aqua up**, above). People talk in shared threads, where nothing runs: Aqua reads one only when you ask, and what it reads goes to the provider of its model. The **Aqua** page holds Aqua's soul, its crew and its scrolls. A scroll is a set of written instructions Aqua follows.

## Using Reagents and Tinctures

An entry's reference is `kind:publisher.name:version`; leave the version out for the newest installed. A reagent is called by one of its functions, `api#read`, with its arguments as a JSON object, and `cyfr inspect` lists a reagent's functions with their arguments.

```bash
cyfr run r:local.http:2.0.4 api#metadata --args '{"url": "https://example.com"}'
cyfr inspect r:local.http
cyfr search weather
```

Each athanor, one person's own place in a CYFR, gets its own copy of what CYFR ships under the `local` publisher: the files, github-actions, http, openai and openrouter reagents and the canvas, kanban, overview, village and weather-lookup tinctures. `cyfr search` searches what is installed and the registry, and `cyfr pull` installs an entry from the registry with its dependencies.

A reagent you add runs at once, reaching only what its manifest declares, and CYFR asks you on a card before each request to a host, each file it touches and each credential it uses: this time only, for some minutes or always for whoever started the run, or no. A run nobody watches, from a key, a schedule or a webhook, stops at a question you have not answered and leaves its card for you. A no on a card a run left decides that run only, and the next run asks again. The **Vault** page keeps each credential with the hosts it may be sent to; CYFR attaches it to the reagent's request, and the reagent never reads it unless you disclose it. [integration-guide.md](integration-guide.md#vault-entries-and-questions) has the rest.

## Build Your Own

Building needs an API key made with the preset **Build reagents and tinctures**.

### Reagents

```bash
cyfr new reagent my-api
cyfr build compile r:local.my-api:0.1.0
```

Run it:

```bash
cyfr run r:local.my-api api#greet --args '{"name": "world"}'
```

A reagent is a Cargo crate for `wasm32-wasip2`. `cyfr new` scaffolds it in your athanor's storage, and `cyfr build compile` builds it in Locus and registers it. Edit its files on the **Files** page, or from a terminal ([reagent guide](reagent-guide.md#scaffold-with-cyfr-new) shows how): edit, compile, run, that is the loop. Compile with `--resolve` after you change a dependency.

**Push** on a version in Compendium publishes it to the registry under your name at cyfr.run (`r:local.my-api` becomes `r:<your-name>.my-api`), once **Get a push token** on the **Registry** page has stored one. [reagent-guide.md](reagent-guide.md) is the full guide.

### Tinctures

```bash
cyfr new tincture stock-dashboard                # HTML, JavaScript and CSS, no build
cyfr new tincture stock-chart --template react   # React, TypeScript and Vite
cyfr build compile t:local.stock-chart:0.1.0
```

A tincture opens from your canvas, private to the people signed in to your CYFR, and reaches only what its manifest declares, through the `cyfr` SDK in its page. [tincture-guide.md](tincture-guide.md) is the full reference, publishing included.

### Fork an Entry

`cyfr fork <reference>` copies a published entry that carries its source (`src/`) into your `local` namespace for you to change; `cyfr fork -h` shows its options. With a capable model, Aqua builds reagents and tinctures for you in Prism too.

## External MCP Servers

Add an outside MCP server on the **MCP servers** page as a connection: its name and, under **URL or command**, its URL, such as `https://api.githubcopilot.com/mcp/`. **Edit**, in its row's Settings, takes its headers, one `Name: value` per line, such as `Authorization: Bearer vault:github-token`, whether its tools may be called from the command line, the tools it offers and its timeout. A header names a credential as `vault:ENTRY_NAME`, and that vault entry's destination must cover the server's URL. A URL with a parameter named as a key, a token, a code or a password is (`?api_key=…`) is refused, since a URL is stored and shown as it is: give the key in a header. Its tools appear as `github:tool_name`, reached by `cyfr call`, the API or `/mcp` only when Edit's **Its tools may be called from the command line** is ticked. A server at a private address is refused unless the machine's `CYFR_PRIVATE_EGRESS_TARGETS` covers it ([configuration-guide.md](configuration-guide.md)).

## Deploy to a Server

The same `cyfr up` sets CYFR up on a server, Linux or any Docker host. Its stack runs `cyfr` (Prism, the API and MCP on `:4000`), `locus` with its egress guard `locus-guard` (reagents, builds and programs, each in a sandbox of its own), `link` (the CYFR app's way in) and, for a browser address, `caddy` or `tailscale`.

A CYFR that `cyfr up` sets up answers on its own machine at its private address, `http://h-<16 letters and digits>.localhost:4000`. Its browser address, `CYFR_BROWSER` in `.env`, is one of four kinds:

- **none**, as the first run leaves it: the computer that runs CYFR, and no other.
- **tailnet**: your devices on Tailscale, at `https://<machine>.<tailnet>.ts.net/`.
- **domain**: anyone who signs in, at `https://<your domain>/`, through Caddy.
- **proxy**: a domain your own proxy serves (nginx, a tunnel, a NAS's proxy).

Beside any of them, the **link** is the CYFR app's way in from any network, through Tailscale's free relays, opening no port. The first `cyfr up` turns it on, and once someone is set up, only installations on the server's device list (**Settings → Devices**) get through; removing one cuts it off ([devices guide](devices-guide.md#the-link)). `cyfr access link` shows the link, turns it off or on, or gives it a new key.

### Prerequisites

- Docker with the Compose plugin: **Docker Engine 28 or later on a cgroup v2 host** ([integration-guide.md](integration-guide.md#docker-requirement)).
- A host that allows unprivileged user namespaces.
- Size: 2 processor cores, 4 GB of memory and 20 GB of free disk run CYFR for a few people; building reagents while several programs run wants 8 GB or more. A release's images take about 3 GB, and `cyfr update` leaves the old ones for `docker image prune -a` to remove.
- For a domain address, a domain whose DNS names the server; for a tailnet address, a Tailscale account.
- Firewall: **domain** opens `80/tcp`, `443/tcp` (+ `443/udp` for HTTP/3). Whatever the kind, CYFR publishes `4000/tcp` on `127.0.0.1` only (`CYFR_PORT` changes it). With **proxy**, it also publishes its proxy listener on the server's loopback, for your proxy. With **tailnet**, CYFR also publishes SOCKS5 `1055/tcp` on `127.0.0.1` only, for the server's own browser. The link opens no port: it connects out over `443/tcp` and `3478/udp`.

### Setup

Run `cyfr up` as in the [Quick Start](#quick-start). It sets CYFR up in its folder, `~/cyfr` or the absolute folder `CYFR_FOLDER` names: it downloads the release's files, writes `.env` from `.env.example` with every key the stack needs, pulls the images and starts CYFR. Every server command of `cyfr` acts on that folder from any directory. Run again, `cyfr up` starts CYFR with the files and keys it has. `.env` holds the keyring that seals CYFR's secrets: keep it private, and never lose it.

To build nothing, set `CYFR_LOCUS_BUILDS_KEY=` empty in `.env`, then run `cyfr down` and `cyfr up`. On Ubuntu 26.04 LTS, `cyfr access screen on` shows CYFR on the machine's own screen, from its next boot, where no desktop holds it ([devices guide](devices-guide.md#the-boxs-own-screen)).

**Upgrading.** Read the [release notes](https://github.com/cyfrworks/cyfr/releases) first. `cyfr update` brings `cyfr`, and the CYFR app where it is installed, to the newest release, then the CYFR in its folder: it shows what changes there and asks, so where nobody is at a terminal to answer, it changes nothing without `--yes`. Once you confirm, it pulls the new images, stops CYFR, takes a snapshot into `backups/` in CYFR's folder and starts the new release with what your CYFR holds: its people, threads, files, keys and settings. A release that cannot open what your CYFR holds is refused before anything is replaced, as below. The release's `docker-compose.yml` replaces yours: the update names the lines you changed, and you carry them over by hand from the snapshot. The update ends by saying how many snapshots `backups/` holds and how much room they take: no update removes one, so remove those you do not need. For a `cyfr` from the install script or a release's package, `cyfr update --version <version>` installs exactly that release, a pre-release among them; a CYFR already on a newer release is refused. On Windows, close every other terminal that runs `cyfr` first. On Linux, an update cut off while `apt` installed the app can leave `dpkg` interrupted: run `sudo dpkg --configure -a`, then `cyfr update` again.

The CYFR app is updated on each computer that has it. It looks for a new release as it opens and once an hour, asking GitHub for CYFR's published releases as `cyfr` itself does and sending nothing of you, your account or your CYFRs; `CYFR_NO_UPDATE_CHECK` set to any value in its environment turns that off, and **Check for updates**, in the menu at the app's lower left, asks at any time. When there is one, **Update app** stands above that menu: press it and the app downloads the release, checks it, installs it and opens again on it. On Linux it closes once the new app is installed, on a Mac just before the new one takes its place, and on Windows, or where Homebrew installed it, before the installation begins. A message you are typing and have not sent is lost as it closes. Where the CYFR on the same computer is then behind the app, **Update CYFR** stands there instead, and asks before it stops anything. Where that CYFR cannot go on to the new release, or the app cannot tell, **Update app** replaces nothing and says why. Where the system wants a password, the app gives you the command to run.

**Upgrading from a release before 0.6.0-alpha.23.** The first start deletes, once, the stored detail of every call made until then, what each was given and what it answered, since a password or a key somebody typed could stand there. **Activities** still lists those calls. It then rebuilds the database, so that nothing of that detail stays in its file: that can take up to a minute for each gigabyte of it, and CYFR answers nothing meanwhile. Where the rebuild cannot finish, for want of free room say, CYFR starts all the same, the file may still hold some of that detail, and every later start tries again: `docker compose logs cyfr`, run in CYFR's folder, then says `the database was not rebuilt` and why. A copy in `backups/` holds the detail of the calls made before that copy, the one the update takes among them: once the database is rebuilt and you are sure you will not go back, make a new copy with `cyfr backup` and delete the older ones.

**A release that cannot open your CYFR's data.** Some releases change the database in a way an older CYFR's data cannot follow. `cyfr update` then says so and refuses before it replaces anything: your CYFR, its `cyfr` and the app go on at their release. A `cyfr` that is already newer goes back with the command the refusal names: `cyfr update --version <its release>`, or the install script's where Homebrew installed it. To move to the new release you start over, as the refusal says: your account and passkeys stay, and everything inside the old CYFR is lost. So first download the files you want to keep, one at a time, from its **Files** page.

**Uninstalling.** `cyfr uninstall` shows what it removes and asks once, then stops CYFR and takes its stack off the machine. It leaves CYFR's folder with your data and backups and the stack's volumes, and ends by printing the command that removes each.

### How CYFR is reached

`cyfr access`, at a terminal, says how CYFR is reached and asks whether you want another way in, as the first `cyfr up` does, then starts the one you choose. `cyfr access browser` with a kind adds or changes the browser address directly. Either shows the change and asks first (`--yes` answers for the second):

- `cyfr access browser tailnet`
- `cyfr access browser domain --domain cyfr.example.com`
- `cyfr access browser proxy --domain cyfr.example.com --proxy-hops 1`
- `cyfr access browser none`

`cyfr access status` shows how CYFR is reached and what runs. A change cut short, by a closed terminal or a restart, is finished by `cyfr access --resume`, or by the next `cyfr up`, `update`, `restore` or `access`.

**Choose the address once.** A new browser address signs out every browser signed in at the old one; your people's accounts and passkeys stay ([devices guide](devices-guide.md#when-cyfrs-address-changes)).

**A tailnet address.** In the Tailscale admin console's DNS page, turn on MagicDNS and HTTPS certificates. `cyfr access browser tailnet` joins the server to your tailnet: open the link it prints and approve the machine. Its tailnet name becomes public in certificate logs, so use a randomized tailnet name and a neutral machine name (`cyfr`, unless `--hostname` gives another).

**A domain address.** Point the domain at the server and open ports 80 and 443; Caddy obtains the certificate. Where another program, such as nginx, already holds one of those ports, `cyfr` says so and offers your own proxy instead.

**Your own proxy.** Forward to `127.0.0.1:4001`, passing `Host`, `X-Forwarded-For`, `X-Forwarded-Proto` and the WebSocket upgrade, with buffers that hold CYFR's response headers. The address you give is the one the browser shows, port included, and `--proxy-hops` is how many proxies stand in front of CYFR; `cyfr access` takes it as 1. The proxy runs on the server itself: one on another machine, or in a Docker network of its own, does not reach that address. For nginx, `cyfr` prints the site filled in with your address and writes it to `nginx-site.conf` in CYFR's folder, changing nothing of nginx; once nginx serves it, `cyfr` offers to check from the server that CYFR's sign-in page and its WebSocket come through. This nginx site serves CYFR on port 8443, after `cyfr access browser proxy --domain cyfr.example.com:8443 --proxy-hops 1`:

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

**The supported path.** `cyfr up`, `cyfr access`, `cyfr update` and `cyfr restore` run Docker Compose with checks of their own and hold the stack's lock; running `docker compose` yourself skips them.

### Programs

The **Programs** page lists programs: commands CYFR runs in Locus, each session in a sandbox of its own. A coding program CYFR sets up has no tag; the others are tagged with how CYFR talks to them: their terminal, MCP (an MCP server, such as `npx -y @modelcontextprotocol/server-github`) or the browser driver. **Add a program** sets up one of the coding programs below, or, under **Run your own command**, takes a name, a command and an environment for a program of your own. The **MCP servers** page lists your connections, MCP servers elsewhere, and the programs that talk MCP; it adds a remote server by its URL or an npx server by its command. A credential goes in the environment as a vault reference to a single-field entry disclosed to it, `GITHUB_PERSONAL_ACCESS_TOKEN=vault:github-token`, never in the command. Which of its tools a program may offer, and its timeout, change with no confirmation; its add, the other changes of its definition and its removal you confirm with your passkey or a device of yours ([integration-guide.md](integration-guide.md#programs)); a connection is added and changed by a person signed in, with no confirmation.

CYFR sets up five coding programs, Claude Code, OpenAI Codex, Antigravity, OpenCode and Grok Build, each from **Add a program** and from its row on the Aqua page. **Set up** installs a program in its folder with the vendor's own installer, then **Sign in** opens the program's own login in a terminal; CYFR never sees your password. OpenCode's own free models need no sign-in; **Sign in** on its row connects a provider of yours. Each person's program folders and sign-ins are kept on the `homes` volume, which every snapshot holds.

Where Locus can run virtual machines, each person's programs run in a small computer of their own. The first start that runs them so removes every program folder made before it, with its sign-in, so people sign their programs in again; for a CYFR that exists, `cyfr update` says so and asks before it turns this on.

### Reaching Prism on the server

With no browser address, CYFR answers on the server's loopback alone. Forward it over SSH, then open on your computer the private address `cyfr access status` prints (with another `CYFR_PORT`, change both 4000s):

```bash
SERVER=you@cyfr.example.com
ssh -L 4000:127.0.0.1:4000 "$SERVER"
```

That address opens a CYFR whose first person is set up. Before then its page asks for a setup link, and over SSH `cyfr up` prints one for the CYFR app alone. Set up in the app, or give CYFR an address your browser reaches: on the server, run `cyfr access` and choose one. That prints the setup link for your browser.

## Production Configuration

Everything has a default: accounts at cyfr.run, one SQLite database and local storage under `data/` in CYFR's folder. On Linux, CYFR closes `data/` to the machine's other accounts when it starts. Where the disk or the folder's owner does not let it, the log of the `cyfr` service says so. A deployment variable is set in `.env` and read at boot; a platform setting is stored in the database and changed live by an administrator under **Settings → Platform**. [configuration-guide.md](configuration-guide.md) lists each with its default.

### Signing in and invitations

A person signs in with their `@name`, the same one at every CYFR that uses its account service (`CYFR_DIRECTORY_URL`, cyfr.run by default), by a passkey or by a device's key after its unlock ([identity-guide.md](identity-guide.md)). Someone gets in because they were invited, or because **Anyone with this CYFR's link can join** is on, under **Settings → People**; nobody asks to be let in. An invitation lets one person in: an administrator makes one there, under **Invite someone**, and anyone in a shared thread makes one from the thread's header, or by adding someone's `@name`, that also seats the newcomer there ([identity guide](identity-guide.md#joining-by-an-invitation-link)). **Block**, in a person's menu there, ends their sessions and API keys, archives their athanor and takes them out of every shared thread; their programs' disk stays until an administrator presses **Remove disk** beside them under **Blocked**.

### Letting anyone with the link join

**Anyone with this CYFR's link can join**, under **Settings → People**, admits every account of the account service that nobody blocked, through the CYFR app's link and at the browser address alike; it is the allowlist's `*`. Bound it with the `people` group's platform settings and `CYFR_MINT_PER_HOUR`, the athanors made per hour ([configuration-guide.md](configuration-guide.md)). The shipped `r:local.http` declares every public host, so on an open server each signed-in stranger has an HTTP relay that asks only themselves: narrow its seed manifest first if that is too generous. Everyone who comes in keeps an allow of their own, so turning it off keeps everyone here and stops only those still joining. While it is on, someone removed can come straight back: block them instead.

### Rotating the keyring

Add the new key to `CYFR_CRYPTO_KEYRING` in `.env` and make it `primary`, keeping the old one. Then stop CYFR, read the spread, seal every secret again under the new key, and read it again (where `cyfr up` added your account to the docker group, `docker` works from your next login):

```bash
cd "${CYFR_FOLDER:-$HOME/cyfr}"
cyfr down
docker compose run --rm --no-deps -T cyfr bin/cyfr eval "Cyfr.Release.cipher_audit() |> IO.inspect()"
docker compose run --rm --no-deps -T cyfr bin/cyfr eval "Cyfr.Release.rotate_cipher_keys() |> IO.inspect()"
docker compose run --rm --no-deps -T cyfr bin/cyfr eval "Cyfr.Release.cipher_audit() |> IO.inspect()"
```

Drop the old key only once the audit shows nothing left on it. The next start refuses the new keyring, naming its fingerprint: start once with `CYFR_CRYPTO_KEYRING_FINGERPRINT_ACCEPT` set to it in `.env`, then remove that line.

### S3-compatible object storage

`CYFR_STORAGE=s3` and the `CYFR_S3_` settings keep stored objects in S3 or a compatible store ([configuration-guide.md](configuration-guide.md)).

### Backup and restore

```bash
cyfr backup
```

`cyfr backup` stops a running CYFR, copies it into `backups/<UTC timestamp>/` in CYFR's folder and starts it again: the database, the storage root, every person's program folders with their sign-ins, the link's relay region, the keyring, `.env` and `docker-compose.yml`. The snapshot holds every secret CYFR keeps, so copy it off the machine and keep it as you keep the data. It prints the `cyfr restore` command that puts that snapshot back.

`cyfr restore` puts the snapshot back with the stack stopped and declares the restore, so CYFR retires what the backup could still do: everyone signs in again, API keys and webhooks wait to be enabled again, every credential in the Vault waits to be entered again, CYFR asks again where somebody answered **Always**, and every shared key must be shared again ([identity guide](identity-guide.md#when-a-cyfr-is-restored-from-a-backup)). It replaces what is there, the programs' folders included: work made since the snapshot is gone. At a terminal it says so first and asks you to type the name of CYFR's folder; a script is asked nothing. A snapshot taken before an update brings back the release it was taken on, with the `cyfr` you have. On Linux with AppArmor, where an update since took that release's profile off the machine, `cyfr restore` says so and prints the command that loads it again with that release's own `cyfr`, and how to install that `cyfr`. Onto a new machine: install `cyfr` and run `cyfr up` (`cyfr up --enterprise` for a hosting machine's snapshot), copy the snapshot into `backups/` in CYFR's folder, and run `cyfr restore` with its path. After a restore onto a new machine, join a tailnet address again with `cyfr access browser tailnet`. An S3 bucket is in no snapshot: back it up separately.

### Hosting many CYFRs

The hosting application runs many CYFRs on one machine, each with its own database, storage and secrets. It is Fair Source ([License](#license)). Set a hosting machine up where no CYFR is, at a terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/cyfrworks/cyfr/main/scripts/install.sh | sh -s -- --enterprise
```

With `cyfr` installed, `cyfr up --enterprise` does the same. A CYFR that exists never becomes a hosting machine in place: the command refuses it and names the way that works.

The machine has no browser address and no link. Each CYFR has an address of its own, `https://<its name>`, which your own proxy on the same machine serves with a certificate for it and forwards to `127.0.0.1:4001`, passing on the `Host` that chooses the CYFR: the nginx site under **Your own proxy** does it with `listen 443 ssl`, `server_name *.example.com` and a certificate for `*.example.com`, which covers `acme.example.com` and no name a level below it. Then make a CYFR from CYFR's folder:

```bash
cd "${CYFR_FOLDER:-$HOME/cyfr}"
docker compose exec cyfr bin/cyfr rpc 'IO.inspect(Enterprise.Hosting.Operator.create(%{address: "https://acme.example.com"}))'
```

It answers the new CYFR's id and its setup link, shown once. Open the link in a browser to set up that CYFR's first person; a hosted CYFR has no link, so its people sign in from a browser. `Enterprise.Hosting.Operator`'s `setup_link(id)` issues a new setup link, and the one before it stops working; on a CYFR already set up, whoever signs in through the new link becomes one more administrator. `close(id)`, `open(id)` and `remove(id)` act on one CYFR the same way. `close` does not keep a CYFR shut: the next request to its address, or its next schedule, opens it again. `remove` deletes its folder, its program disks and, on S3, its prefix; a snapshot `cyfr backup` made before still holds it, and restoring that snapshot brings it back.

## Glossary

Each part of CYFR has one name: its directory, its binary or image, its compose service and its environment prefix. [ARCHITECTURE.md](ARCHITECTURE.md) says what each part owns and how the parts talk.

| Name | Is | Directory | Binary or image | Compose service | Environment prefix |
|------|----|-----------|-----------------|-----------------|--------------------|
| Prima | pure contracts and the rostered runtime primitives | `apps/prima` | in every release | — | — |
| Arca | persistence: rows, files, cache, leases and retention | `apps/arca` | the `cyfr` release | — | — |
| Sanctum | decisions: identity, tenancy, authority, lines and their answers, the vault and admission | `apps/sanctum` | the `cyfr` release | — | — |
| Cyfr | the host: boot, ownership, configuration, the endpoint and wiring | `apps/cyfr/lib/cyfr`, `apps/cyfr/lib/cyfr_web` | the `cyfr` release, image `cyfr` | `cyfr`, `caddy`, `tailscale`, `link` | `CYFR_` |
| Compendium | entries: manifests, the registry, activation and builds | `apps/cyfr/lib/compendium` | the `cyfr` release | — | — |
| Aqua | the assistant: threads, crew, turns, notes and attachments | `apps/cyfr/lib/aqua` | the `cyfr` release | — | — |
| Opus | execution: admission, attempts, the host and worker APIs, schedules, programs and the outside tool servers | `apps/cyfr/lib/opus` | the `cyfr` release | — | `CYFR_OPUS_`, `CYFR_HOST_API_` |
| Emissary | outside protocols: MCP inbound, the HTTP API, webhooks, tinctures' routes | `apps/cyfr/lib/emissary`, `apps/cyfr/lib/emissary/web` | the `cyfr` release | — | — |
| Prism | the screen | `apps/cyfr/lib/prism`, `apps/cyfr/lib/prism_web` | the `cyfr` release | — | — |
| Codex | the command line and the CYFR app | `apps/codex` | the `cyfr` binary | — | — |
| Locus | where untrusted things run: reagents, builds and programs, under the keeper `cyfr-locus` | `apps/locus` | the keeper binary `cyfr-locus`, image `cyfr-locus` | `locus`, `locus-guard` | `LOCUS_RUNTIME_`, `LOCUS_BUILDS_`, `LOCUS_BACKENDS_`, `LOCUS_LOG_`, `KEEPER_`, `RUNTIME_`, `CYFR_LOCUS_RUNTIME_`, `CYFR_LOCUS_BUILDS_`, `CYFR_LOCUS_BACKENDS_` |
| Enterprise | the hosting application, source available (Fair Source): many CYFRs in one server | `apps/enterprise` | the `cyfr_enterprise` release, image `cyfr-enterprise` | — | — |
| provider | the implementation of a tool's operations, `<Name>.Provider` or `<Name>.Providers.<Tool>` | — | — | — | — |
| facade | a part's own module, the one entry the parts above it call | — | — | — | — |
| port | one of five behaviours a lower part declares and a higher one implements, installed at boot | — | — | — | — |
| plane | the kind of caller an operation is admitted for: an outside caller, or a call inside a running chain | — | — | — | — |
| actor | the tenant and identity carrier | — | — | — | — |
| athanor | the tenancy unit: one person's own place, decided by the one CYFR that holds it | — | — | — | — |
| shared thread | where people talk, held by no athanor, with nothing running in it; a pair is one of two | — | — | — | — |
| lease | a control-plane server's database-held claim to its slot | — | — | — | — |
| fence | the lease row's renewal token, raised by each renewal and takeover ([`ARCHITECTURE.md` §6.3](ARCHITECTURE.md#63-publication)) | — | — | — | — |
| attempt | one try at running an execution on a worker service | — | — | — | — |
| program | a command an athanor's admin defines, run in Locus, with how CYFR talks to it: its terminal, MCP, the brain wire or the browser driver | — | — | — | — |
| account | a person's name, identifier and key log at one account service; no CYFR holds its keys | — | — | — | — |
| person identifier | `per_…`, the hash of the first entry of an account's log, naming it at every CYFR | — | — | — | — |
| account service | keeps each account's log and serves its account pages; cyfr.run unless `CYFR_DIRECTORY_URL` names another | — | — | — | — |
| account pages | `/account/new`, `/account/sign`, `/account/add`, `/account/devices` and `/account/recover` at the account service | — | — | — | — |
| recovery code | one line starting `CYFR-` whose key adds, removes or replaces any key of the account | — | — | — | — |
| passkey | an account's key that a phone or computer keeps for the account service's address | — | — | — | — |
| device key | the key a device makes and never exports, under its chip's PIN or a passphrase | — | — | — | — |
| device certificate | a CYFR's own short-lived statement that a device key is admitted there | — | — | — | — |
| paired client | a device or passkey as one CYFR knows it, revoked there on its own | — | — | — | — |
| fresh confirmation | a key of the person's account signing one pending confirmation | — | — | — | — |
| pending confirmation | one sensitive change waiting for its fresh confirmation | — | — | — | — |
| origin | how a run started, `interactive`, `programmatic`, `schedule` or `webhook`, for the record | — | — | — | — |

## Documentation

| Document | Description |
|----------|-------------|
| [Configuration Guide](configuration-guide.md) | Every deployment variable, machine setting and platform setting, with its default |
| [Integration Guide](integration-guide.md) | How to use CYFR as your application backend |
| [Reagent Guide](reagent-guide.md) | Practical guide to building reagents |
| [Tincture Guide](tincture-guide.md) | Practical guide to building tinctures |
| [Identity Guide](identity-guide.md) | Your account: its keys and recovery code, signing in, invitations, and what each loss costs |
| [Devices Guide](devices-guide.md) | The CYFR app, the link, a box's own screen, and confirming a change with a device |
| [Architecture](ARCHITECTURE.md) | What each part of CYFR owns, how the parts talk to each other, and why |

## Verifying Releases

The install script and `cyfr update` verify the cosign signature over the release's `checksums.txt`, made by the release workflow at that version's tag, then the download's SHA-256 against it, and refuse on any mismatch. `CYFR_ALLOW_UNVERIFIED=1` installs without cosign, checking the checksum alone; `CYFR_INSECURE_SKIP_VERIFY=1` skips both, which is not recommended.

`checksums.txt` holds the SHA-256 of the CLI archives, the scaffold and the CYFR app's installers. To verify a file by hand, verify the signature over `checksums.txt` as the install script does, then the file against its line there (on a Mac `shasum -a 256 --check --strict` in place of `sha256sum --check --strict`; on Windows compare `Get-FileHash` with the line):

```bash
VERSION=0.6.0-alpha.18                         # the release you downloaded
FILE=cyfr-desktop_${VERSION}_linux_amd64.deb   # the file you install, beside checksums.txt

cosign verify-blob \
  --bundle checksums.txt.sigstore.json \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity "https://github.com/cyfrworks/cyfr/.github/workflows/release.yml@refs/tags/$VERSION" \
  checksums.txt &&
awk -v f="$FILE" '$2 == f' checksums.txt | sha256sum --check --strict
```

## License

The CYFR core, including authentication, policy and the vault, is open source under the **[Apache License 2.0](LICENSES/Apache-2.0.txt)**: you may run, study, change, redistribute and offer it, for any purpose, keeping its license and notices. Third parties' code and media in the tree keep the licenses they carry.

The hosting application, in `apps/enterprise/`, and the hosting daemon, in `enterprise/`, are Fair Source: the **Functional Source License 1.1** with **Apache 2.0** as the Future License ([`FSL-1.1-Apache-2.0`](LICENSES/FSL-1.1-Apache-2.0.txt)), which permits "any purpose other than a Competing Use" and grants each version an Apache 2.0 license two years after it is made available. The `cyfr_enterprise` release and the `cyfr-enterprise` image carry the hosting application, with both licences' notices; the ordinary release and the `cyfr` image carry none of it, and no release carries the daemon. [`FAIR_SOURCE.md`](FAIR_SOURCE.md) answers the practical questions.
