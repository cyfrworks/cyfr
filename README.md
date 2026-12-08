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

CYFR exposes reagents to agents as structured tools over [MCP](https://modelcontextprotocol.io/), and the runtime handles credentials, consent and the record of every run. A reagent is a small program CYFR runs for you in a sealed sandbox; it reaches only what you grant it.

- **Reagent** (`r:`): WebAssembly built from Rust that exports typed functions, which agents, pages and the command line call with JSON.
- **Tincture** (`t:`): A tincture is a page that runs in its own sealed frame on your screen, with only what you grant it. It is HTML, JavaScript and CSS, served by CYFR inside Prism.

The Compendium is the catalogue of everything you can run or open here. An entry is anything in the Compendium: a reagent or a tincture. An entry's name begins with its kind: r: for a reagent, t: for a tincture.

### Interfaces

- **Prism**, the web face, at CYFR's one address, which a phone installs with "Add to Home Screen". `/` opens your canvas, and every page opens over it. A canvas is the tincture beneath the others: what fills your screen.
- **The CYFR app** shows Prism in a window of its own on Linux, macOS and Windows, connected to a CYFR that runs elsewhere with no Docker on your computer, or sets CYFR up on the computer itself ([devices guide](devices-guide.md#the-cyfr-app)).
- **Codex**, the `cyfr` command line: it sets CYFR up and starts it, and calls a running CYFR to build, run and manage reagents and tinctures, from a terminal or CI.

## Quick Start

### Start CYFR on this computer

```bash
curl -fsSL https://raw.githubusercontent.com/cyfrworks/cyfr/main/scripts/install.sh | sh
```

The script installs `cyfr` from the newest release once cosign has verified the release's signature. On Ubuntu 26.04 LTS at a terminal it installs cosign itself, saying so first; elsewhere it stops and shows the commands that install cosign, or `CYFR_ALLOW_UNVERIFIED=1` checks the download's checksum alone. At a terminal it then runs `cyfr up`, which sets CYFR up in its folder, `~/cyfr` (`CYFR_FOLDER` names another), and starts it; run `cyfr up` yourself to start CYFR any later time.

CYFR runs in Docker. On Ubuntu 26.04 LTS at a terminal, `cyfr up` installs what the machine lacks, Docker and the AppArmor profile CYFR's sandbox runs under: it says so and shows the commands, then runs them through one `sudo`, which asks for your login password (Ctrl-C there changes nothing). Ubuntu's universe archive must be on (`sudo add-apt-repository universe`). Elsewhere, install Docker first: [Docker Desktop](https://www.docker.com/products/docker-desktop/) on macOS and Windows, where `cyfr up` offers its page and waits for Docker to answer, or your distribution's Docker packages on another Linux.

**Set up its first person.** Once CYFR has started, `cyfr up` prints the ways in, among them a setup link, `http://h-….localhost:4000/setup#…`. Open it in a browser on this computer and sign in with your account, or create one there (your name, a recovery code to keep, and a passkey). You become this CYFR's first person and its administrator, and Prism opens.

**Set Aqua up.** Aqua, your assistant, runs on a crew member: a brain, such as a coding program on your own plan or a model provider's key, with a model. On the **Aqua** page, **Set up Aqua** has three steps: **Programs and keys**, **Crew** and **Aqua**. The free way needs no key and no sign-in: tick OpenCode, press **install opencode**, confirm, and let its terminal install it; its own free models then answer, served by OpenCode's service under its terms. No crew member ships: in **Set up Aqua**, **New crew member** opens the form that makes one, where you choose a brain you connected and its model, then press **Make crew member**. Last, choose that member under **Which crew member does Aqua run on?**

**Run a reagent.** `cyfr` calls CYFR with an API key: make one on the **API Keys** page, behind the gear, then paste it at the first line here:

```bash
read -rs CYFR_TOKEN && export CYFR_TOKEN
cyfr run r:local.http api#read --args '{"url": "https://example.com"}'
cyfr -h
```

`r:local.http` is granted at your first sign-in. Any other reagent runs once you grant it: open it on the **Compendium** page and choose **Grant access**. Compendium is one of the developer views, which the administrator starts with; anyone else sets **Mode** to `dev` under **Settings → Preferences**. `cyfr -h` lists every command, and `cyfr <command> -h` explains one.

### Install the CYFR app

Each release carries the CYFR app, with its own `cyfr` inside. Download yours from the [release](https://github.com/cyfrworks/cyfr/releases); its signed `checksums.txt` lists each package ([Verifying Releases](#verifying-releases)).

- **macOS** (Apple silicon; CYFR does not run on Intel Macs): open `cyfr-desktop_<version>_darwin_arm64.dmg` and drag CYFR to Applications. `brew install --cask cyfrworks/cyfr/cyfr` installs it too, from the first release that is not a pre-release.
- **Windows**: open `cyfr-desktop_<version>_windows_amd64.msi` (Intel and AMD) or `cyfr-desktop_<version>_windows_arm64.msi` (Arm). It is not signed yet: where Windows says **Windows protected your PC**, choose **More info**, then **Run anyway**.
- **Linux** (Ubuntu): download `cyfr-desktop_<version>_linux_amd64.deb`, or the `_arm64.deb` on Arm, and in its folder run `sudo apt install ./cyfr-desktop_*.deb`.

### CYFR on a server, the CYFR app on your computer

The usual way: CYFR runs on a server, and you reach it from the CYFR app on your own computer by its link, with no browser address and no Tailscale account.

1. On the server, install `cyfr` and run `cyfr up`, as above. Among the ways in it prints the setup link for the CYFR app, `cyfr://link/…/setup#…`, with its QR code.
2. On your computer, install the CYFR app, press **Connect** and paste that link. It opens this CYFR's setup: sign in with your account, or create it, and you are its first person and its administrator, with this installation on your device list.
3. Set Aqua up, as above.
4. To let someone else in, send them this CYFR's link and an invitation their app alone can use ([identity guide](identity-guide.md#joining-by-an-invitation-link), [devices guide](devices-guide.md#the-link)). A browser needs a browser address, which [`cyfr access browser`](#how-cyfr-is-reached) adds on the server.

## Prism

Prism is one screen at CYFR's address: `/` is your canvas, and every page opens over it. The shelf along the bottom holds the chat, Aqua's panel and the gear, which opens the pages. Aqua answers in your daily thread, one a day on every device, and writes its work there as cards you answer or dismiss; it answers only once it runs on a crew member (**Set up Aqua**, above). People talk in shared threads, where nothing runs: Aqua reads one only when you ask, and what it reads goes to the provider of its model. The **Aqua** page holds Aqua's soul, its crew and its scrolls. A scroll is a set of written instructions Aqua follows.

## Using Reagents and Tinctures

An entry's reference is `kind:publisher.name:version`; leave the version out for the newest installed. A reagent is called by one of its functions, `api#read`, with its arguments as a JSON object, and `cyfr inspect` lists a reagent's functions with their arguments.

```bash
cyfr run r:local.http:2.0.4 api#metadata --args '{"url": "https://example.com"}'
cyfr inspect r:local.http
cyfr search weather
```

Each athanor gets its own copy of what CYFR ships under the `local` publisher: the files, http, openai and openrouter reagents and the canvas, weather-lookup and vault tinctures. `cyfr search` searches what is installed and the registry, and `cyfr pull` installs an entry from the registry with its dependencies.

A reagent you add runs once you grant it on the **Compendium** page (**Grant access**): the grant sheet shows what it asks for and binds a vault entry to each need. The **Vault** page keeps each credential with the hosts it may be sent to; CYFR attaches it to the reagent's request, and the reagent never reads it unless you disclose it. [integration-guide.md](integration-guide.md#granting-reagents-vault-entries--consent) has the rest.

## Build Your Own

### Reagents

```bash
cyfr new reagent my-api
cyfr build compile r:local.my-api:0.1.0
# then Grant access to r:local.my-api on the Compendium page, and run it:
cyfr run r:local.my-api api#greet --args '{"name": "world"}'
```

A reagent is a Cargo crate for `wasm32-wasip2`. `cyfr new` scaffolds it in your athanor's storage, and `cyfr build compile` builds it in Locus and registers it. Edit, compile, run: that is the loop. Compile with `--resolve` after you change a dependency.

**Push** on a version in Compendium publishes it to the registry under your name at cyfr.run (`r:local.my-api` becomes `r:<your-name>.my-api`), once **Sync push tokens** on the **Registry** page has stored your push tokens. [reagent-guide.md](reagent-guide.md) is the full guide.

### Tinctures

```bash
cyfr new tincture stock-dashboard                # HTML, JavaScript and CSS, no build
cyfr new tincture stock-chart --template react   # React, TypeScript and Vite
cyfr build compile t:local.stock-chart:0.1.0
```

A tincture opens from your canvas, private to the people signed in to your CYFR. It reaches only what its manifest declares, through the `cyfr` SDK that CYFR puts in its page:

```javascript
const quote = await cyfr.invoke("r:local.my-api", "api#quote", { symbol: "AAPL" });
```

[tincture-guide.md](tincture-guide.md) is the full reference, publishing included.

### Fork an Entry

```bash
cyfr pull r:acme.sentiment:1.0.0
cyfr fork r:acme.sentiment:1.0.0 --name my-sentiment
cyfr build compile r:local.my-sentiment:1.0.0
```

A fork copies a published entry into your `local` namespace for you to change. The entry must carry its source (`src/`). With a capable model, Aqua builds reagents and tinctures for you in Prism too.

## External MCP Servers

Add an outside MCP server on the **Programs** page as a tool server, its definition a JSON object such as `{"url":"https://api.githubcopilot.com/mcp/","headers":{"Authorization":"Bearer vault:github-token"}}`. A header names a credential as `vault:ENTRY_NAME`, and that vault entry's destination must cover the server's URL. Its tools appear as `github:tool_name`. A reagent's chain calls them once its grant covers the server; from outside a chain, by `cyfr call`, the API or `/mcp`, only when the definition sets `"console": true`. A server at a private address is refused unless the machine's `CYFR_PRIVATE_EGRESS_TARGETS` covers it ([configuration-guide.md](configuration-guide.md)).

```bash
cyfr mcp test github
cyfr mcp list
```

## Deploy to a Server

The same `cyfr up` sets CYFR up on a server, Linux or any Docker host. Its stack runs `cyfr` (Prism, the API and MCP on `:4000`), `locus` with its egress guard `locus-guard` (reagents, builds and programs, each in a sandbox of its own), `link` (the CYFR app's way in) and, for a browser address, `caddy` or `tailscale`.

Every CYFR answers on its own machine at its private address, `http://h-<16 letters and digits>.localhost:4000`. Its browser address, `CYFR_BROWSER` in `.env`, is one of four kinds:

- **none**, as the first run leaves it: this computer only.
- **tailnet**: your devices on Tailscale, at `https://<machine>.<tailnet>.ts.net/`.
- **domain**: anyone who signs in, at `https://<your domain>/`, through Caddy.
- **proxy**: a domain your own proxy serves (nginx, a tunnel, a NAS's proxy).

Beside any of them, the **link** is the CYFR app's way in from any network, through Tailscale's free relays, opening no port. The first `cyfr up` turns it on, and only installations on the server's device list (**Devices** in Prism) get through; removing one cuts it off ([devices guide](devices-guide.md#the-link)). `cyfr access link` shows the link, turns it off or on, or gives it a new key.

### Prerequisites

- Docker with the Compose plugin: **Docker Engine 28 or later on a cgroup v2 host**. Without it, Locus cannot bound its sandboxes, refuses to start, and nothing runs ([integration-guide.md](integration-guide.md#docker-requirement)).
- A host that allows unprivileged user namespaces.
- Size: 2 processor cores, 4 GB of memory and 20 GB of free disk run CYFR for a few people; building reagents while several programs run wants 8 GB or more. A release's images take about 3 GB, and `cyfr update` leaves the old ones for `docker image prune -a` to remove.
- For a domain address, a domain whose DNS names the server; for a tailnet address, a Tailscale account.
- Firewall: **domain** opens `80/tcp`, `443/tcp` (+ `443/udp` for HTTP/3). Whatever the kind, CYFR publishes `4000/tcp` on `127.0.0.1` only (`CYFR_PORT` changes it). With **proxy**, it also publishes its proxy listener on this machine's loopback, for your proxy. With **tailnet**, CYFR also publishes SOCKS5 `1055/tcp` on `127.0.0.1` only, for this machine's own browser. The link opens no port: it connects out over `443/tcp` and `3478/udp`.

### Setup

Run `cyfr up` as in the [Quick Start](#start-cyfr-on-this-computer). It sets CYFR up in its folder, `~/cyfr` or the absolute folder `CYFR_FOLDER` names: it downloads the release's files, writes `.env` from `.env.example` with every key the stack needs, pulls the images and starts CYFR. Every server command of `cyfr` acts on that folder from any directory, and one computer holds one CYFR. Run again, `cyfr up` starts CYFR with the files and keys it has. `.env` holds the keyring that seals CYFR's secrets: keep it private, and never lose it.

To build nothing, set `CYFR_LOCUS_BUILDS_KEY=` empty in `.env`, then run `cyfr down` and `cyfr up`. On Ubuntu 26.04 LTS, `cyfr access screen on` shows CYFR on the machine's own screen where no desktop holds it ([devices guide](devices-guide.md#the-boxs-own-screen)).

**Upgrading.** Read the [release notes](https://github.com/cyfrworks/cyfr/releases) first. `cyfr update` brings `cyfr`, and the CYFR app where it is installed, to the newest release, then the CYFR in its folder; the app's own **Update** runs the same update. It shows what changes and asks first (`--yes` answers). Once you confirm, it pulls the new images, stops CYFR and takes a snapshot into `backups/` in CYFR's folder before it changes anything. The release's `docker-compose.yml` replaces yours: the update names the lines you changed, and you carry them over by hand from the snapshot. A database another schema built is refused before anything stops: there is no upgrade path between schemas. For a `cyfr` from the install script or a release's package, `cyfr update --version <version>` installs exactly that release, a pre-release among them; a CYFR already on a newer release is refused. On Windows, close every other terminal that runs `cyfr` first. On Linux, an update cut off while `apt` installed the app can leave `dpkg` interrupted: run `sudo dpkg --configure -a`, then `cyfr update` again.

**Uninstalling.** `cyfr uninstall` shows what it removes and asks once, then stops CYFR as `cyfr down` does and takes the stack's networks and images and this `cyfr` off the machine. It leaves CYFR's folder with your data and backups, the stack's volumes, `~/.cyfr` and the AppArmor profile, and ends by printing the command that removes each.

### How CYFR is reached

`cyfr access browser` adds or changes the browser address. It shows the change and asks first (`--yes` answers), then starts CYFR again at the new address:

- `cyfr access browser tailnet`
- `cyfr access browser domain --domain cyfr.example.com`
- `cyfr access browser proxy --domain cyfr.example.com --proxy-hops 1`
- `cyfr access browser none`

`cyfr access status` shows how CYFR is reached and what runs. A change cut short, by a closed terminal or a restart, is finished by `cyfr access --resume`, or by the next `cyfr up`, `update`, `restore` or `access`.

**Choose the address once.** A new browser address signs out every browser signed in at the old one; your people's accounts and passkeys stay ([devices guide](devices-guide.md#when-cyfrs-address-changes)).

**A tailnet address.** In the Tailscale admin console's DNS page, turn on MagicDNS and HTTPS certificates. `cyfr access browser tailnet` joins this machine to your tailnet: open the link it prints and approve the machine. Its tailnet name becomes public in certificate logs, so use a randomized tailnet name and a neutral machine name (`cyfr`, unless `--hostname` gives another).

**A domain address.** Point the domain at this machine and open ports 80 and 443; Caddy obtains the certificate.

**Your own proxy.** Forward to `127.0.0.1:4001`, passing `Host`, `X-Forwarded-For`, `X-Forwarded-Proto` and the WebSocket upgrade, with buffers that hold CYFR's response headers: some reach about 4.7 KB, more than nginx's default buffer where that is 4 KB, and nginx then answers 502. The address you give is the one the browser shows, port included, and `--proxy-hops` is how many proxies stand in front of CYFR. This nginx site serves CYFR on port 8443, after `cyfr access browser proxy --domain cyfr.example.com:8443 --proxy-hops 1`:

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

The **Programs** page lists tool servers elsewhere and programs: commands CYFR runs in Locus, each session in a sandbox of its own, marked `mcp` (an MCP server, such as `npx -y @modelcontextprotocol/server-github`) or `driven` (a coding program a crew member runs as its brain, on your own plan). **Add program** takes a name, a command and an environment. A credential goes in the environment as a vault reference to a single-field entry disclosed to it, `GITHUB_PERSONAL_ACCESS_TOKEN=vault:github-token`, never in the command. You confirm every definition with your passkey or a device of yours ([integration-guide.md](integration-guide.md#programs)).

CYFR drives five coding programs, Claude Code, OpenAI Codex, Antigravity, OpenCode and Cursor, each added from **Set up Aqua**. The first time its terminal opens, the vendor's own installer installs the program in its folder, and you sign it in there as it asks: OpenCode's own free models need no sign-in (**Open** it with `auth login` to use a provider of yours), and Cursor signs in with **Open** and `login`. Each person's program folders and sign-ins are kept on the `homes` volume, which every snapshot holds.

On a Linux machine with `/dev/kvm` and `/dev/net/tun`, each person's programs run in a small computer of their own, a virtual machine. The first start that runs them so removes every program folder made before it, with its sign-in, so people sign their programs in again; for a CYFR that exists, `cyfr update` says so and asks before it turns this on.

### Reaching Prism on the server

With no browser address, CYFR answers on the server's loopback alone. Forward it over SSH, then open on your computer the private address `cyfr up` printed (with another `CYFR_PORT`, change both 4000s):

```bash
SERVER=you@cyfr.example.com
ssh -L 4000:127.0.0.1:4000 "$SERVER"
```

## Production Configuration

Everything has a default: accounts at cyfr.run, one SQLite database and local storage under `data/` in CYFR's folder. A deployment variable is set in `.env` and read at boot; a platform setting is stored in the database and changed live by an administrator on **Settings**. [configuration-guide.md](configuration-guide.md) lists each with its default.

### Signing in and invitations

A person signs in with their account, the same one at every CYFR that uses its account service (`CYFR_DIRECTORY_URL`, cyfr.run by default), by a passkey or by a device's key after its unlock ([identity-guide.md](identity-guide.md)). **Settings → Server allowlist** decides who gets in: it allows a name (`@name`) or `*`, and denies a name. An invitation lets one person in without opening sign-in to everyone: an administrator makes one under **Invitation links** in Settings, and anyone in a shared thread makes one from the thread's header that also seats the newcomer there. Each link works once, within seven days ([identity guide](identity-guide.md#joining-by-an-invitation-link)). A deny ends the person's sessions and API keys, archives their athanor and takes them out of every shared thread; their programs' disk stays until an administrator presses **Remove disk** beside the deny.

### Opening sign-in to everyone (`*`)

An allow of `*` admits every account of the account service. Bound it with the `tenancy` group's platform settings and `CYFR_MINT_PER_HOUR`, the athanors made per hour ([configuration-guide.md](configuration-guide.md)). The shipped `r:local.http` is granted every public host at each first sign-in, so on an open server each signed-in stranger has an HTTP relay: narrow its seed manifest first if that is too generous. Removing `*` in Settings on a running server ends the sessions and revokes the API keys of the people it alone let in; removed in the database, or while the server is down, it leaves them live.

### Rotating the keyring

Add the new key to `CYFR_CRYPTO_KEYRING` in `.env` and make it `primary`, keeping the old one. Then stop CYFR, read the spread, seal every secret again under the new key, and read it again:

```bash
cd "${CYFR_FOLDER:-$HOME/cyfr}"
cyfr down
docker compose run --rm --no-deps -T cyfr bin/cyfr eval "Cyfr.Release.cipher_audit() |> IO.inspect()"
docker compose run --rm --no-deps -T cyfr bin/cyfr eval "Cyfr.Release.rotate_cipher_keys() |> IO.inspect()"
docker compose run --rm --no-deps -T cyfr bin/cyfr eval "Cyfr.Release.cipher_audit() |> IO.inspect()"
```

Drop the old key only once the audit shows nothing left on it. The next start refuses the new keyring, naming its fingerprint: start once with `CYFR_CRYPTO_KEYRING_FINGERPRINT_ACCEPT` set to it in `.env`, then remove that line.

### S3-compatible object storage

```ini
CYFR_STORAGE=s3
CYFR_S3_BUCKET=...
CYFR_S3_REGION=us-east-1
CYFR_S3_ACCESS_KEY_ID=...
CYFR_S3_SECRET_ACCESS_KEY=...
```

All four must be set or the server refuses to start; MinIO and other stores than AWS also set `CYFR_S3_ENDPOINT` and `CYFR_S3_PATH_STYLE=on`. The bucket holds the stored objects alone, and no snapshot holds the bucket: back it up separately, with its versioning or replication.

### Backup and restore

```bash
cyfr backup
```

`cyfr backup` stops a running CYFR, copies it into `backups/<UTC timestamp>/` in CYFR's folder and starts it again: the database, the storage root, every person's program folders with their sign-ins, the link's relay region, the keyring, `.env` and `docker-compose.yml`. The snapshot holds every secret CYFR keeps, so copy it off the machine and keep it as you keep the data. It prints the `cyfr restore` line that puts it back:

```bash
SNAPSHOT=~/cyfr/backups/20261208T101500Z   # the folder cyfr backup made
cyfr restore "$SNAPSHOT"
```

`cyfr restore` puts the snapshot back with the stack stopped and declares the restore, so CYFR retires what the backup could still do: everyone signs in again, API keys and webhooks wait to be enabled again, every grant asks again, and each stored credential is rotated where it came from ([identity guide](identity-guide.md#when-a-cyfr-is-restored-from-a-backup)). Onto a new machine: install `cyfr`, run `cyfr up --no-interactive` (`cyfr up --enterprise` for a hosting machine's snapshot), copy the snapshot into `backups/` in CYFR's folder, and run `cyfr restore` on it. An S3 bucket is in no snapshot: restore it separately.

### Hosting many CYFRs

The hosting application runs many CYFRs on one machine, each with its own database, storage and secrets. It is Fair Source ([License](#license)). Set a hosting machine up where no CYFR is, at a terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/cyfrworks/cyfr/main/scripts/install.sh | sh -s -- --enterprise
```

With `cyfr` installed, `cyfr up --enterprise` does the same. A CYFR that exists never becomes a hosting machine in place: the command refuses it and names the way that works.

The machine has no browser address and no link. Each CYFR has an address of its own, `https://<its name>`, which your own proxy on this machine serves with a certificate for it and forwards to `127.0.0.1:4001`, passing on the `Host` that chooses the CYFR: the nginx site under **Your own proxy** does it with `listen 443 ssl`, `server_name *.example.com` and a certificate for `*.example.com`, which covers `acme.example.com` and no name a level below it. Then make a CYFR from CYFR's folder:

```bash
cd "${CYFR_FOLDER:-$HOME/cyfr}"
docker compose exec cyfr bin/cyfr rpc 'IO.inspect(Enterprise.Hosting.Operator.create(%{address: "https://acme.example.com"}))'
```

It answers the new CYFR's id and its setup link, shown once. Open the link in a browser to set up that CYFR's first person; a hosted CYFR has no link, so its people sign in from a browser. `Enterprise.Hosting.Operator`'s `setup_link(id)` issues a new setup link, and `close(id)`, `open(id)` and `remove(id)` act on one CYFR the same way; `remove` deletes it for good: its folder, its program disks and, on S3, its prefix.

## Glossary

Each part of CYFR has one name: its directory, its binary or image, its compose service and its environment prefix. [ARCHITECTURE.md](ARCHITECTURE.md) says what each part owns and how the parts talk.

| Name | Is | Directory | Binary or image | Compose service | Environment prefix |
|------|----|-----------|-----------------|-----------------|--------------------|
| Prima | pure contracts and the rostered runtime primitives | `apps/prima` | in every release | — | — |
| Arca | persistence: rows, files, cache, leases and retention | `apps/arca` | the `cyfr` release | — | — |
| Sanctum | decisions: identity, tenancy, authority, consent, the vault and admission | `apps/sanctum` | the `cyfr` release | — | — |
| Cyfr | the host: boot, ownership, configuration, the endpoint and wiring | `apps/cyfr/lib/cyfr`, `apps/cyfr/lib/cyfr_web` | the `cyfr` release, image `cyfr` | `cyfr`, `caddy`, `tailscale`, `link` | `CYFR_` |
| Compendium | entries: manifests, the registry, activation and builds | `apps/cyfr/lib/compendium` | the `cyfr` release | — | — |
| Aqua | the assistant: threads, crew, turns, notes and attachments | `apps/cyfr/lib/aqua` | the `cyfr` release | — | — |
| Opus | execution: admission, attempts, the host and worker APIs, schedules | `apps/cyfr/lib/opus` | the `cyfr` release | — | `CYFR_OPUS_`, `CYFR_HOST_API_` |
| Emissary | outside protocols: MCP both ways, the HTTP API, webhooks, tinctures' routes | `apps/cyfr/lib/emissary`, `apps/cyfr/lib/emissary/web` | the `cyfr` release | — | — |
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
| program | a command an athanor's admin defines, run in Locus, marked `mcp` or `driven` | — | — | — | — |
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

`checksums.txt` holds the SHA-256 of the CLI archives, the scaffold and the CYFR app's installers. To verify a file by hand, verify `checksums.txt` by its attestation or its signature, then the file against its line there (on a Mac `shasum -a 256 --check --strict` in place of `sha256sum --check --strict`; on Windows compare `Get-FileHash` with the line):

```bash
VERSION=0.6.0-alpha.18                         # the release you downloaded
FILE=cyfr-desktop_${VERSION}_linux_amd64.deb   # the file you install, beside checksums.txt

# The checksums' GitHub attestation
gh attestation verify checksums.txt --owner cyfrworks

# Or their signature, by the release workflow at that version's tag
cosign verify-blob \
  --bundle checksums.txt.sigstore.json \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity "https://github.com/cyfrworks/cyfr/.github/workflows/release.yml@refs/tags/$VERSION" \
  checksums.txt

# Then the file against its own line
awk -v f="$FILE" '$2 == f' checksums.txt | sha256sum --check --strict
```

## License

The CYFR core, including authentication, policy and the vault, is open source under the **[Apache License 2.0](LICENSES/Apache-2.0.txt)**: you may run, study, change, redistribute and offer it, for any purpose, keeping its license and notices. Third parties' code and media in the tree keep the licenses they carry.

The hosting application, in `apps/enterprise/`, is Fair Source: the **Functional Source License 1.1** with **Apache 2.0** as the Future License ([`FSL-1.1-Apache-2.0`](LICENSES/FSL-1.1-Apache-2.0.txt)), which permits "any purpose other than a Competing Use" and grants each version an Apache 2.0 license two years after it is made available. The `cyfr_enterprise` release and the `cyfr-enterprise` image carry it, with both licences' notices; the ordinary release and the `cyfr` image carry none of it. [`FAIR_SOURCE.md`](FAIR_SOURCE.md) answers the practical questions.
