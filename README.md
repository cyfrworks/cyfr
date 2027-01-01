<p align="center">
  <img src=".github/logo.png" alt="CYFR" width="200" />
</p>

<p align="center"><strong>A secure alchemy lab for your circle — human and agent</strong></p>

<p align="center">CYFR is said <em>cipher</em>.</p>

CYFR is a workspace for working with AI, on a machine of your own. You talk there with the people you let in and with your assistant, Aqua. Each person has their own Aqua, and a private place for their threads, files, schedules, credentials and small programs.

- **Start your own CYFR:** [Quick start](#quick-start). It takes a computer with Docker.
- **Invited to someone's CYFR?** You need no Docker. Open the link they sent you: it opens in your browser, or leads you to [the CYFR app](#the-cyfr-app).

<p align="center">
  <img src="https://img.shields.io/badge/status-alpha-orange" alt="Status: alpha" />
</p>

CYFR works end to end and is tested hard, but it is still in alpha. Between releases a change of the database can mean starting over with a new one, behaviour changes without a compatibility layer, and there is no support promise. Read the release notes before you update.

## Prompts aren't permissions

A prompt can tell a model what not to do, but you can only hope it obeys. CYFR controls what a model can reach through it: the tools it is offered, the hosts it may call, and the keys it may use. A key stays with CYFR, which attaches it to the request that uses it and never gives it to the model.

**Models propose; CYFR decides.** Aqua can ask for an action. CYFR checks it against what you allowed, asks you on a card where you have not said, and only then does it. The brain is rented; the keys stay with you.

When a task becomes routine, it can become a small program that runs at once, instead of a question a model answers anew each time. **Pay for intelligence, not repetition.**

> **License:** the CYFR core, including authentication, policy and the vault, is open source under Apache-2.0. The hosting daemon is Fair Source. See [License](#license).

## Quick start

You need Docker on Linux, on a Mac with Apple silicon or on Windows, 4 GB of memory for it (8 GB with coding programs) and 10 GB of free disk space.

<details>
<summary>More on Docker: versions, Fedora and SELinux, and memory on a Mac and on Windows</summary>

- **On a Mac or on Windows,** Docker is [Docker Desktop](https://www.docker.com/products/docker-desktop/). On Linux it is Docker Engine 28 or later with the Compose plugin.
- **cgroup v2:** on Linux, `stat -fc %T /sys/fs/cgroup` has to print `cgroup2fs`.
- **SELinux:** a Docker daemon with `selinux-enabled` turned on is not supported. Fedora's own package, `moby-engine`, turns it on. [Docker's packages for Fedora](https://docs.docker.com/engine/install/fedora/) leave it off, and SELinux itself may stay enforcing. Turning the setting off takes SELinux's separation from every other container of that daemon, so you can also give CYFR a daemon of its own. `cyfr up` says how to turn it off.
- **Memory and disk** are starting estimates. Images and backups take more disk with time.
- **Memory in Docker Desktop,** on a Mac and on Windows with Hyper-V: **Settings → Resources → Memory limit**. It begins with half of the computer's memory.
- **On Windows with WSL 2** there is no such slider. Put this in `%UserProfile%\.wslconfig`, with `4GB` for a small start, then run `wsl --shutdown`. Docker Desktop itself asks for a computer with at least 8 GB.

  ```ini
  [wsl2]
  memory=8GB
  ```

</details>

### 1. Install `cyfr`

```bash
curl -fsSL https://raw.githubusercontent.com/cyfrworks/cyfr/main/scripts/install.sh | sh
```

On Windows, run it in a Unix shell such as Git Bash. That script is the one in this repository, as GitHub gives it out. Each release has its own beside it, `install.sh`, which you can check first: the release's signed `checksums.txt` names it.

The script downloads `cyfr`, verifies the release's signature with [cosign](https://docs.sigstore.dev/cosign/system_config/installation/) and then the download's checksum, and installs it for you alone, in `~/.local/bin`, on Linux and on a Mac. On Ubuntu 26.04 LTS at a terminal it installs cosign itself. Elsewhere it stops and says how to install it.

If your terminal doesn't find `cyfr` by its name afterwards, the script asks once whether to add it to your PATH, which is one line in your own shell file. It ends with a line to paste, which makes `cyfr` work in the terminal that is open.

| Variable | What it does |
|---|---|
| `CYFR_VERSION` | Installs this version. Without it, the newest release, or the newest pre-release while there is no other |
| `CYFR_INSTALL_DIR` | Installs into this folder instead of `~/.local/bin` |

### 2. Start CYFR

At a terminal the script goes on to `cyfr up` by itself. Otherwise run it:

```bash
cyfr up
```

The first `cyfr up` sets CYFR up in its folder, `~/cyfr`, or the full path that `CYFR_FOLDER` names. It lays down the release's files, writes `.env` with new keys, asks [how you want to open CYFR in a browser on your other devices](#reaching-it-from-other-devices), pulls the images and starts CYFR. After that, `cyfr up` starts the CYFR that is there. Every `cyfr` command acts on that folder, whichever folder you type it in. One computer holds one CYFR.

On Ubuntu 26.04 LTS at a terminal, `cyfr up` installs Docker if it is missing and loads CYFR's AppArmor profile. It shows the commands and runs them through `sudo`. On another Linux that uses AppArmor, load the profile once yourself: `cyfr apparmor-profile --help` prints the command.

### 3. Set up its first administrator

`cyfr up` ends on a **setup link**. At a terminal it prints two, for the same thing, unless the private link is off:

- **For the [CYFR app](#the-cyfr-app), on any computer.** It begins with `cyfr://`. Sign in to the app, and paste it under **Add a CYFR**. It works from anywhere, so it is good for an hour.
- **For a browser on the computer CYFR runs on.** It begins with `http://localhost:4000/setup#`. Open it there and press **Set up this CYFR**. It is good until it is used.

Either one is a key: whoever uses it first administers this CYFR. Your browser goes to the account pages at [cyfr.run](https://cyfr.run), where you sign in with your `@name` or get one. Its [terms](https://cyfr.run/legal/terms) and [privacy policy](https://cyfr.run/legal/privacy) are there to read first. A new `@name` comes with a passkey and a recovery code: keep the code somewhere safe, since it is the way back if you lose your passkeys. Then you are back in your CYFR as its first administrator.

The link is shown once and not saved. If you lost it, make a new one:

```bash
cyfr setup-link
```

A running CYFR is stopped for a few seconds while the link is made, so it asks first; `--yes` does not ask. Any earlier setup link stops working. Whoever opens a setup link becomes an administrator, also of a CYFR that has people already, so keep it to yourself. That makes it the way back in, too, when no administrator is left.

**Over SSH.** The address `http://localhost:4000` answers on the server alone. So in an SSH session `cyfr up` prints an `ssh` command like the one below, then the setup link:

```bash
ssh -L 4000:127.0.0.1:4000 you@your-server
```

Run that on your own computer, leave it open, and open the link in your browser there. With the private link you need none of this.

If you chose an address for a browser, `cyfr up` prints the setup link at it too, for once that address answers.

### 4. Give Aqua a model

CYFR does not bundle a free model; Aqua calls a model provider or coding program of your choice:

- **OpenAI (`r:local.openai`, paid):** billed per token by OpenAI through your API key for `api.openai.com`.
- **OpenRouter (`r:local.openrouter`, paid and free-tier models):** one API key for the models of many providers, [free ones](https://openrouter.ai/docs/guides/routing/model-variants/free) among them, within OpenRouter's limits and terms.
- **A coding program you already have a subscription or account for:** add it under **Automation → Programs**, as [Programs](#programs) says. Then in **Settings → Your Aqua** (**Change** on your Aqua, or **Add one to your crew**) set **Thinks with** to **A program of yours** and choose it under **For a program: its name**.

Aqua begins on an OpenAI model, through the reagent `r:local.openai`, and needs your key for it:

1. In **Settings → Credentials**, press **Add a credential**.
2. Give it a name, choose **API key**, paste the key, and name the host it may be sent to: `api.openai.com`.
3. CYFR asks you to sign for it: in a browser with your passkey, and you come back to the same tab; in the app as you unlock your computer.

Now write to Aqua in **Today**. The first time, a card asks whether the key may be used. **Always allow** ends the question for that use.

**With OpenRouter instead,** make an account there and add its API key in **Settings → Credentials**, for `openrouter.ai`. In **Settings → Your Aqua**, press **Change** on your Aqua or **Add one to your crew**, set **Thinks with** to **A model**, choose `r:local.openrouter` under **For a model: the reagent that asks it**, and type the model's full ID under **Which model**. [OpenRouter's free models](https://openrouter.ai/models?max_price=0) end in `:free`.

**With a service that answers as OpenAI's does,** open `r:local.openai` under **Entries**, press **Change its defaults**, and set `base_url` to its `https` address, without a port, like `{"base_url": "https://models.example.com"}`. The reagent adds `/v1/responses` and `/v1/models` to it. Your key has to be for that address. It then holds for all that uses that reagent.

To talk to a crew member, press **Begin a thread** and choose **With one of your crew**.

## The words

| Word | What it is |
|---|---|
| **Athanor** | One person's own place in a CYFR: their threads, files, credentials, schedules and Aqua. No one else reads it through CYFR, its administrators included. Whoever runs the computer it is on, or has [a copy of it](#backup-and-restore), has all of it: you trust them |
| **Aqua** | Your assistant. Each person has one, and it works for that person alone |
| **Thread** | Where you talk. Some are yours, and some you share with other people |
| **Canvas** | The page each thread has beside its messages: text, tables, charts, controls, a board and 3D scenes. What stands on it is an item |
| **Reagent** | A small program CYFR runs for you in a sealed sandbox. It reaches only what its manifest declares, and CYFR asks you at each guarded call |
| **Program** | A command of your own, such as a coding program, that runs in the same sandbox |
| **Card** | The question CYFR asks you before something happens that you have not allowed yet |
| **Prism** | The screen, in your browser or in the [CYFR app](#the-cyfr-app) |
| **Locus** | The part that runs reagents, builds and programs, apart from everything else |

## The CYFR app

The CYFR app opens your CYFRs in a window of its own, in place of a browser. It does not run one: [set one up](#quick-start), or join someone else's with an invitation.

### Download it

From the [release's page](https://github.com/cyfrworks/cyfr/releases), whose note says which systems it has the app for:

| System | File |
|---|---|
| macOS 14 or later, on Apple silicon, not Intel | `CYFR-<version>-macos-arm64.dmg` |
| Windows 10 or later | `CYFR-<version>-windows-x64.exe` |
| Ubuntu 24.04 or later, Debian 13 or later | `CYFR-<version>-linux-amd64.deb` |
| Fedora 44 or later | `CYFR-<version>-linux-amd64.rpm` |

Windows and Linux on an Arm processor take the one with `arm64`. Anywhere else, on a phone too, open your CYFR in a browser. It needs no app.

Before you install it, you can read [what it talks to and what it puts on your computer](#what-it-talks-to-and-what-it-puts-on-your-computer).

### Check it and install it

**On a Mac,** open it and drag CYFR to **Applications**. It is signed and notarised, and macOS checks that as you open it.

**On Windows and Linux** it is not signed, so check first that it is CYFR's own and nobody has changed it. Download two more files beside it:

- `checksums.txt` shows whether your download is whole. By itself it does not show whose it is.
- `checksums.txt.sigstore.json` is the signature of that list. It shows that CYFR's own release made the list.

`cosign` checks the signature. Get it:

| System | How |
|---|---|
| Windows | `winget install Sigstore.Cosign --rename cosign`, then open a new PowerShell |
| Ubuntu 26.04, Debian 13 | `sudo apt install cosign` |
| Any other | [Sigstore's page](https://docs.sigstore.dev/cosign/system_config/installation/) |

Then run these lines, with the name of your file in the second. On Windows, in PowerShell:

```powershell
cd ~\Downloads
$File = "CYFR-0.5.0-windows-x64.exe"
$Release = $File -replace '^CYFR-(.+)-windows-.+$', '$1'
cosign verify-blob checksums.txt --bundle checksums.txt.sigstore.json `
  --certificate-oidc-issuer https://token.actions.githubusercontent.com `
  --certificate-identity "https://github.com/cyfrworks/cyfr/.github/workflows/release.yml@refs/tags/$Release"; `
if ($?) { $Line = "$((Get-FileHash $File).Hash.ToLower())  $File"
  "${File}: $(if ((Get-Content checksums.txt) -ccontains $Line) { 'OK' } else { 'NOT CYFR''S' })" }
```

On Linux:

```bash
cd ~/Downloads
FILE=CYFR-0.5.0-linux-amd64.deb
RELEASE=${FILE#CYFR-} RELEASE=${RELEASE%-linux-*}
cosign verify-blob checksums.txt --bundle checksums.txt.sigstore.json \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity "https://github.com/cyfrworks/cyfr/.github/workflows/release.yml@refs/tags/$RELEASE" &&
awk -v file="$FILE" '$2 == file' checksums.txt | sha256sum --check
```

It is CYFR's if it says `Verified OK`, and then the name of your file and `OK`. Then install that very file. Where a command is given, run it in the same terminal:

- **Ubuntu:** open it, and press **Install** twice. App Center says of every package from a file "Unknown publisher", "Potentially unsafe", and that it "may threaten your system and personal data".
- **Debian,** or Ubuntu's terminal: `sudo apt install "./$FILE"`
- **Fedora:** `sudo dnf install "./$FILE"`
- **Windows:** open it. It says "Windows protected your PC": press **More info** and **Run anyway**. Where there is no **Run anyway**, leave the protection on and use CYFR in your browser. A few computers with Windows 10 have no Microsoft Edge WebView2, which the app needs: the installer then says so and opens Microsoft's page. Install it from there, come back, and press **Retry**.

### Sign in

1. Open CYFR and press **Sign in**. Your browser opens at [cyfr.run](https://cyfr.run). New to CYFR? Press **Get your @name** there first.
2. Press **Use your passkey** there, but only if you pressed **Sign in** in the app yourself just now. If the browser then asks to open CYFR, say yes.
3. Back in the app, under **Add a CYFR**, paste its address, its setup link or an invitation. A CYFR on this computer is at `http://localhost:4000`. One elsewhere has [a private link or an HTTPS address](#reaching-it-from-other-devices), such as `cyfr.example.com`.

If it says **Waiting to be let in**, that CYFR knows you and not this computer yet. Press **Confirm with your passkey**: your browser opens your account's page, which shows the same code. The CYFR opens in the app once you have confirmed there.

The name of your CYFR stands at the top left. Press it to go to another of your CYFRs, or to add one.

**On Linux** the app needs your desktop's keyring to sign you in, and polkit, by which the system asks for your password, to approve a change. Where one is missing it says so, and your browser is the way.

### Update it

As it starts, the app asks when a newer release is there. Press **Update**. On macOS and Windows it starts again as the new one. On Linux it checks the new package and shows the command that installs it. Run that, then quit CYFR and open it again.

On a Mac, CYFR updates itself in **Applications**, or in a folder of your own on the same disk. Elsewhere, or where another account put it there, it says so and changes nothing: an update that is interrupted could lose the app.

If you pressed **Not now**, or the release came while the app was open, press the name of your CYFR at the top left and choose **Update to \<version\>…**.

Keep the app and your CYFR at the same release. If it cannot open your CYFR, it says which one to update.

### Remove it

- **macOS:** drag CYFR from **Applications** to the Trash.
- **Windows:** **Settings → Apps → Installed apps**.
- **Linux:** in a terminal, `sudo apt remove cyfr`, or `sudo dnf remove cyfr`. Ubuntu's App Center does not list the app under **Installed apps**.

### What it talks to, and what it puts on your computer

The app connects to three places:

- **[cyfr.run](https://cyfr.run)**, as you sign in, each time it starts, and when a CYFR no longer lets it in, to see that this computer is still on your account.
- **The CYFRs in your list**, each at its own address. One with [a private link](#reaching-it-from-other-devices) it reaches through the relay that the link names.
- **GitHub**, as it starts and once a day, to see whether there is a newer release. It says only that it is CYFR, and nothing of you. An update comes from there too.

It sends no usage data and no crash reports, and it does not start with your computer.

| System | It installs | It keeps for you |
|---|---|---|
| macOS | `CYFR.app`, where you drag it | `~/Library/Application Support/works.cyfr.prism`, with its key, which only this Mac can open |
| Windows | `%LOCALAPPDATA%\CYFR`, shortcuts in the start menu and on the desktop, and its entries in your part of the registry. It needs no administrator | `%LOCALAPPDATA%\works.cyfr.prism`, with its key, sealed by the computer's TPM chip if it has one |
| Linux | `/usr/bin/prism`, an entry in the menu, and `/usr/share/polkit-1/actions/works.cyfr.prism.policy`. On Ubuntu and Debian also `/etc/apparmor.d/works.cyfr.prism` | `~/.local/share/works.cyfr.prism`, and its key in your keyring, as "CYFR: the key of this device" |

- **Links that begin with `cyfr:`** open the app: a private link that you press is put into its field, and you add it. On Windows and Linux, links that begin with `works.cyfr.prism:` do so too. By them your browser brings you back to the app, as after a sign-in. A Mac does that itself, without such a link.
- **The rule for polkit** lets the app have the system ask for your password before a change is approved. It gives the app no rights over the computer.
- **The AppArmor profile** lets the app put its pages in a sandbox, which Ubuntu does not allow without one.

### What only some need

- **What stays after a removal** is what the app keeps for you, as in the table above, unless you tick **Delete the application data** on Windows. So does its cache, on a Mac in `~/Library/Caches/works.cyfr.prism` and on Linux in `~/.cache/works.cyfr.prism`. To be rid of it all, delete it, and remove the computer from [your devices](https://cyfr.run/account/devices).
- **Giving the computer away?** First press **Sign out of this app** under **Settings → Security**, or **Sign out** under **Your CYFRs**, then **Forget this account**. That takes the app's key and the list of your CYFRs off it. Your passkey stays, in the browser or in the system. Sign the computer out of the Google or Apple account or the password manager that keeps it, or delete it there if it is on this computer alone. Then remove the app, and remove the computer from [your devices](https://cyfr.run/account/devices).
- **A lost or stolen computer:** [shut it out](#if-a-computer-is-lost-or-stolen).
- **The screen lockers `swaylock` and `hyprlock`** do not tell the app that the screen is locked: changes can be approved behind them.

## In Prism

Prism is one page at CYFR's address, or a window of the app. Your threads and the pages below stand at its left.

**Threads**

- **Today** is your daily thread with Aqua, one a day. Aqua is told when you wrote, by the clock of the device you write on. What comes from a paired chat or a script it is told in UTC, so say there whose time you mean.
- **Your threads** are for one piece of work each. **Begin a thread** makes one.
- **With your crew**: a crew member is another assistant beside Aqua, with instructions, tools and a model of its own. You begin a thread with one under **Begin a thread**, as **With one of your crew**, and it stands here from then on.
- **Shared threads** are for talking with other people, in a pair or a group. Everyone in one is equal: each can rename it and draw on its canvas, and in a group each can add or remove people. A pair stays the two of you. Whoever is added reads everything in the thread, also what was said before they came. No Aqua answers there. You can ask yours about a shared thread without anyone else there seeing it. It answers in **Today**, where only you read it. When Aqua would put something there that someone in the thread could not read before, CYFR asks you first.
- On a canvas's board, **Remove** above a thing takes it off, and **Undo** takes back what you or your Aqua did there since you opened it, the last first.
- A dot beside a thread, and before CYFR in the browser tab's title, says that there is something you have not seen.

**Pages**

- **Entries** holds your reagents and scrolls. You look one up, choose the version you use or switch it off, get one from a registry, or write and build your own. A reagent's functions are read and run there, and each file of a scroll is read there.
- **Automation** shows every run and what it returned. Below it are schedules, feeds, webhooks and programs. A schedule starts a reagent, or writes your Aqua a note: in one thread, or under **Today**, whichever day that is.
- **Files** holds your files. You can offer a copy to someone you share a thread with.
- **Settings** holds **Security**, which in a browser also stands in the bar at the top; how Prism looks, credentials, shares, paired chats, devices, your Aqua with its crew, their faces, memory and notes, tool servers, registries and usage; and **This CYFR**, with who you are here and what was decided. An administrator also has its limits there, and **People**.
- **?** beside a page's title says what to do there first.

**Cards.** CYFR asks on a card before a run reaches a new host, uses a credential, touches a file, or does what its reagent says needs a yes. You answer no, once, or always. Always is for that reagent and what the card names, in each version you choose that is from the same maker. What has the same name from another registry, or by another key, is another reagent, and asks anew. If you go back to an older version, a later one asks for everything again until you choose it once more. A card waits five minutes for you, and says until when. If you don't answer in time, what it asked about isn't done, and nothing is refused for good: your Aqua says what is left undone, and you can ask it again when you are back. A run's own time stands still while it waits for you.

**Later** sets a card aside without answering it. A count says how many cards are waiting, and pressing it asks again. Its five minutes go on. A card you sign for something you have just asked for in that tab has no Later: **Cancel** takes you back to where you asked. **Settings → Security** lists what you answered for good, and takes it back. A run that nobody watches, from a schedule or a webhook, stops at a question it has no answer for, and leaves its card for you, which waits until you look. That run is over as it leaves the card, so there is nothing to allow once: what you always allow there holds from the next one on.

**Credentials.** You type a secret into CYFR's own form, with the hosts it may be sent to and the one place in a request where it goes. It is sealed in your browser and opened only by the part of CYFR that keeps the keys. Nobody can read it back. You can share the use of one with a person, a thread or everyone here. They can use it, and read that it is yours, what you call it, what kind it is and the hosts it goes to, also when you change them. They never see what it holds.

When the provider gives you a new key, press **Replace** beside the old one there. The card you sign names each tool server, program, webhook and paired chat that has the old one, and says whether it goes on with the new one. Whatever else you had allowed with the old one, a card asks once more.

**Paired chats.** **Pair a chat** lets you talk to your Aqua from Telegram, Slack, Discord or WhatsApp, through a bot of yours. That chat app can read what you and Aqua write there. A card there says what it says in Prism, the page and the kind of a request too, and how long you have to answer. If you answer later, the chat tells you that the card has expired. A chat can say no to a card. It can say yes once only where you allowed that, and never always. What it cannot show whole can be refused there, and allowed in Prism alone.

**A script of yours.** In **Pair a chat**, choose *A script or app of your own*. You get a token, shown once. A script is a chat like any other: it talks with your Aqua, and Aqua decides which tools to use. It has three calls, `message.send`, `thread.stop` and `system.settle`, and two streams, `thread.events` and `system.cards`. With the token it writes as you, to your Aqua and in any thread you sit in. Of what is said there, it reads only what it wrote and what comes of that. It can stop your Aqua, and refuse whatever waits for your answer. It can allow something once only where you let it under **Settings → Security**, and never always. End it in **Settings → Chats**.

What it writes goes to your Daily thread of today, and your Aqua answers there. The answer also comes over `/sync`. This script asks, waits, and prints what your Aqua says. Where something waits for your answer first, it says so. Where no answer comes, it says why and ends with a code of 1. It needs Node 22 or later:

```js
// ask.mjs
const { CYFR, TOKEN } = process.env;
const headers = { authorization: `Bearer ${TOKEN}`, "content-type": "application/json" };
const body = JSON.stringify({ body: process.argv[2] });
const answer = await fetch(`${CYFR}/api/v2/call/message.send`, { method: "POST", headers, body });
if (!answer.ok) throw new Error(await answer.text());
const { thread, seq } = (await answer.json()).sent;

const sync = new WebSocket(`${CYFR.replace("http", "ws")}/sync`, { headers });
const say = (frame) => sync.send(JSON.stringify(frame));
let silence;
const end = (why) => {
  clearTimeout(silence);
  sync.onmessage = sync.onclose = null;
  if (why) console.error(why);
  process.stdout.write("", () => process.exit(why ? 1 : 0));
};
const cut = () => end("The connection was cut.");
// CYFR says something every 5 seconds.
const heard = () => {
  clearTimeout(silence);
  silence = setTimeout(cut, 20_000);
};
heard();
sync.onopen = () => say({ t: "hello", v: 1 });
sync.onclose = cut;
sync.onmessage = ({ data }) => {
  heard();
  const { t, reason, data: { message, turn, state, title } = {} } = JSON.parse(data);
  if (t === "ping") say({ t: "pong" });
  if (t === "ready") {
    say({ t: "sub", id: 1, stream: "thread.events", args: { thread }, cursor: seq, credit: 100 });
    say({ t: "sub", id: 2, stream: "system.cards", args: {} });
  }
  if (message?.author.aqua) console.log(message.body);
  if (state === "open") console.error(`Waits for your answer in CYFR: ${title}`);
  if (turn?.state === "answered") end();
  if (turn?.state === "stopped" || turn?.state === "failed") end(`No answer: your Aqua's turn ${turn.state}.`);
  if (t === "end" || t === "revoke") end(`CYFR ended this: ${reason}.`);
};
```

```bash
CYFR=https://your-cyfr.example TOKEN=the-token node ask.mjs "What is on my list today?"
```

### Programs

A program is a command of yours that Locus runs, each session in a sandbox of its own. Where the machine can run virtual machines, each person's programs run in a virtual machine of their own. A program is held to a bound of memory, whatever it asks for. There, all the programs of one person share at most 8 GiB by default, or less where the machine has less. Without one, each session may have half of the memory Locus has for its work, or 384 MiB where half is less. The memory a program sees is no promise. Add one under **Automation → Programs**, with a name, the command, and one of three uses:

| Use | For |
|---|---|
| **At its terminal** | A program you type to |
| **A server of tools** | An MCP server that runs as a command, which you then add under **Settings → Tool servers** |
| **What your Aqua thinks with** | A coding program as a brain. The command is its driver, then the program: `cyfr-claude-code claude` or `cyfr-codex codex`, say. The other drivers are `cyfr-antigravity`, `cyfr-opencode` and `cyfr-grok` |

Set **Megabytes of a folder it keeps, or 0** for how much its folder keeps (0 for a folder that goes when the session ends: a kept one that is set to 0 is erased with all that is in it). **Its folder** says how full it is while the program runs, and empties it. A program's sign-in lives in its folder, so one you sign in to needs a kept folder. Locus brings the drivers and none of the coding programs: for a program used as **What your Aqua thinks with** with a kept folder, press **Install or update** on its row once it is added—which runs its maker's own installer in its folder and with nothing else of yours—and then **Sign in** (if the installer asks you to sign in first, press **Sign in** and run **Install or update** again). Its maker's hosts have to be among those it may reach. Under **May reach**, choose **Every public host** or **Only these hosts**. A program that names its hosts sees any other as one there is not: **Hosts it did not reach** on its row, and below its terminal, says which it asked for and lets you add one. Never put a credential into the command: everything the program starts can read it there.

Claude Code, Codex, OpenCode, and Grok can use either an existing subscription or account sign-in in their kept folder, or a pay-as-you-go API key from your vault; Antigravity takes no vault key and uses **Sign in** alone. For those four, keep the key in your vault, where it need never be shown to code, then press **Add a key** under **Provider keys, which the program never sees**, pick the **Provider**, set **Its address** first if you ask that provider through a custom gateway (leave it empty for the provider's own address), and choose the key by its name: `anthropic` for Claude Code, `openai` for Codex, `xai` for Grok, and any of the three for OpenCode. CYFR attaches the key as each request leaves, so the program never has it.

On the program's row under **Automation → Programs**, end a terminal session by pressing **Watch the one opened \<time\>** and then **Close this terminal** (**Stop watching** leaves the session open). End a brain or a tool server with **End the one opened \<time\>**. A program that Aqua thinks with also has its own tools. CYFR's cards do not cover those: the sandbox is what bounds them.

### Reagents

A CYFR ships five: `r:local.http` reads the web, `r:local.files` finds, reads and changes your files, `r:local.github-actions` says how a build on GitHub stands, and `r:local.openai` and `r:local.openrouter` ask models. Aqua can build you others: ask for one in a thread. [The reagent guide](seed/entries/local/s/cyfr/1.2.6/skills/builder/references/reagent-guide.md) is the full guide.

### Tool servers

**Settings → Tool servers** adds an MCP server at an address, or a program of yours that is one. Disconnecting the last server that is such a program stops what runs of it as one, and leaves it and its folder under **Automation → Programs**. Where it ended by itself, **What it wrote as it ended** shows the end of its errors there, unless it keeps a folder or its errors could not be checked for credentials from your vault. A server at a private address is refused, unless `CYFR_PRIVATE_EGRESS_TARGETS` in `.env` names it.

## Reaching it from other devices

The [CYFR app](#the-cyfr-app) reaches your CYFR from anywhere by its **private link**. That is on by default: the first `cyfr up` turns it on when you run it at a terminal and have chosen nothing before. There is nothing to set up. Only members and people who were invited get through. A browser on another device needs an address, so `cyfr up` asks:

```
How do you want to open CYFR in a browser on your other devices?
  1. Not in a browser, only in the CYFR app
  2. With Tailscale
  3. At your own domain (CYFR sets up Caddy for it)
  4. Through your own proxy, such as nginx
```

Enter takes the first. On its own computer CYFR always answers, at `http://localhost:4000`.

| You choose | Who can open CYFR in a browser | What it takes |
|---|---|---|
| **1. Only the CYFR app** | Nobody on another device | Nothing |
| **2. Tailscale** | You on your devices on Tailscale, and people you share the machine with there | A Tailscale account |
| **3. A domain** | Anyone can open the page. Only members can sign in | A domain, and ports 80 and 443 open to the internet |
| **4. Your own proxy** | Anyone your proxy lets through. Only members can sign in | A proxy that you set up and run |

**Only on this computer?** Run `cyfr access link off`, and `cyfr access browser none` if you chose an address. Nothing on another device reaches your CYFR then. To keep the link off from the start, stop `cyfr up` at its question with Ctrl-C, run `cyfr access link off`, then run `cyfr up` again.

**To change it,** run `cyfr access`. It shows what is on and whom each way lets through, and asks the same again. It shows the change before it makes it, and Enter keeps everything as it is. The private link stays on or off as it was. In a script:

| Command | Does |
|---|---|
| `cyfr access link on`, `cyfr access link off` | Turns the private link on or off, and leaves the browser address as it is |
| `cyfr access browser tailnet` | A browser, at `https://<machine>.<tailnet>.ts.net` |
| `cyfr access browser domain --domain cyfr.example.com` | A browser, at `https://cyfr.example.com`, through Caddy |
| `cyfr access browser proxy --domain cyfr.example.com --proxy-hops 1` | A browser, at a domain your proxy serves |
| `cyfr access browser none` | No browser elsewhere |

Each asks before it makes the change; `--yes` does not ask. Without a terminal `cyfr up` asks nothing and turns nothing on, and CYFR is reached from its own computer only. `cyfr access status` shows how CYFR is reached and what runs, and changes nothing. **Settings → This CYFR** shows it too, under **How this CYFR is reached**. After an interruption, `cyfr access --resume` finishes the change.

**The private link.** A computer behind a router usually has no address that others can reach. So CYFR and the CYFR app both connect out to a *relay*, a server that passes their traffic between them until they reach each other directly, or for as long as they cannot. The traffic is encrypted end to end: the relay sees who connects, from where and how much, never what is sent. Tailscale runs the relays, and promises neither their speed nor that they stay. CYFR gets their list from `tailcat.dev`, Tailscale's too, and goes by the last one it got where that does not answer.

`cyfr access link show` prints the link. It begins with `cyfr://`, and you paste it in the app under **Add a CYFR**. It stays the same when CYFR restarts, updates, or moves to another machine. `cyfr access link rotate` makes a new one, and the old one stops working. Every computer that is let in stays let in: the ones that are connected are told the new link, and it says how many need it by hand. A computer that is off or locked is not told: send it the new link, unless it has another address of CYFR's. So do it while they are in use.

By the private link, a new computer of a member can ask to be let in only during a ten-minute window. Under **Settings → Security** they press **Add another computer of yours** and then **Get a link**. An administrator can do it for them there, under **People**: **Let someone add a new computer**, then **Get a link**. On the server, `cyfr access link expect <their name>` (for example `alice`) prints the same link. They open it on that computer, and confirm it there with their passkey.

**A relay of your own** takes the place of Tailscale's: `cyfr access link relay relay.example.com`. It has to run Tailscale's [`derper`](https://tailscale.com/docs/reference/derp-servers/custom-derp-servers), with a certificate that computers trust. One in your own network works too, and the app then reaches CYFR only from there. CYFR asks Tailscale and `tailcat.dev` for nothing from then on. That makes a new link, which the computers are told as with `rotate`: only your relay sees who connects once each of them has it, since one with the old link goes on asking Tailscale's. `cyfr access link relay tailscale` goes back.

Where the private link is the only way, no account at Google or GitHub can be connected under **Settings → Credentials**: those send your browser back to a web address, and CYFR then has none.

Choose a browser address once. Another one signs every browser out. Accounts and passkeys stay.

**Tailscale.** Turn on HTTPS certificates on the DNS page of the Tailscale admin console. `cyfr` prints a link by which you approve the machine; `--tailscale-auth-key-file` joins it without one. The machine is called `cyfr` there unless `--hostname` says another name. That name becomes public, since the certificate is listed in logs anyone can search.

**A domain.** Point the domain's DNS at the server and open ports 80 and 443. Caddy gets the certificate. `CYFR_HTTP_PORT` and `CYFR_HTTPS_PORT` in `.env` move the ports on this machine. A public certificate is still issued only where the domain's own 80 and 443 reach them.

**Your own proxy.** It runs on the same machine and forwards to `127.0.0.1:4001`, or where `--publish` says. Do not forward to CYFR's own port, `4000`: whoever it brings there can count as somebody at CYFR's own computer. It passes on `Host`, `X-Forwarded-For`, `X-Forwarded-Proto` and the WebSocket upgrade. Without `X-Forwarded-Proto`, or with `127.0.0.1:4001` as the `Host`, as nginx has it by itself, CYFR refuses everyone who comes through it, and says so there and in `docker compose logs cyfrd`. Where the scheme or the port in `Host` is another than the browser has, nobody can sign in: the CYFR app then names both addresses, and the log the one CYFR was told. `--proxy-hops 1` says that CYFR believes this one proxy about who is calling. For nginx, `cyfr` prints the site with your address filled in and writes it to `nginx-site.conf` in CYFR's folder. It changes nothing of nginx, and leaves that file as it is where you changed it. This is the site for `cyfr access browser proxy --domain cyfr.example.com:8443 --proxy-hops 1`:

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
        proxy_set_header Host $http_host;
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

HAProxy passes on `Host` and the WebSocket upgrade by itself, and neither `X-Forwarded` header until it is told to. This is its part for the same CYFR, in `haproxy.cfg`:

```haproxy
frontend cyfr_https
    mode http
    bind :8443 ssl crt /etc/ssl/private/cyfr.example.com.pem
    option forwardfor
    http-request set-header X-Forwarded-Proto https
    default_backend cyfr

backend cyfr
    mode http
    server cyfr 127.0.0.1:4001
```

Apache passes on the address and no scheme. Beside `ProxyPass / http://127.0.0.1:4001/ upgrade=websocket` it needs `ProxyPreserveHost On` and, by `mod_headers`, `RequestHeader set X-Forwarded-Proto https`. Traefik passes on all of it by itself.

A health check that the proxy makes has to send your domain as the `Host`, and `X-Forwarded-Proto`. Without them CYFR answers `503`, and the proxy takes it for down.

A proxy that passes on TCP alone, and not HTTP, can say none of this. CYFR serves nobody at your domain through it. Do not leave it there all the same: whoever comes through it can pose as somebody at CYFR's own computer.

## Letting people in

An administrator invites someone under **Settings → Security**: **Invite someone**, with a word for who it is for. It makes one link, shown once.

- One person can join with this link; someone already admitted or separately allowed signs in without using it up. The word you typed is a note for you and holds nobody to it, so send the link privately to that person alone.
- It works once, and for 7 days.
- With a domain or a proxy it opens in any browser. With the private link it is a page at [cyfr.run](https://cyfr.run) that opens the CYFR app, or says where to get it. With Tailscale alone it opens only for people in your network there, and with none of these for nobody: run `cyfr access` first.
- **Settings → People** lists the invitations nobody has used, and takes one back. When whoever gave it stops being an administrator, or CYFR is restored from a backup, it opens nothing.

The newcomer signs in with their own `@name` and has an athanor of their own. A sign-in lasts 14 days. **Settings → People** also makes someone an administrator, removes them, and lets back in whoever was removed. Removing someone signs them out everywhere, takes them out of every shared thread, closes their one-to-one threads for both, stops their schedules and shares, and ends for good what others shared with them by name. What they kept stays sealed until they are let back in, and can be erased, unread, after 30 days. A CYFR always keeps one administrator.

## If a computer is lost or stolen

From another computer or phone, in this order. Steps 1 and 2 take effect at once, 3 and 4 usually within five minutes. To **Sign** takes a passkey where you are, or the CYFR app. Without either, go to *Not sure what it had* below.

1. **If it ran the CYFR app:** in each of your CYFRs, open **Settings → Security**. Under **Devices**, press **Remove** beside it. On the card that comes, note the **Code**, and press **Sign**.
2. In **Settings → Security**, under **Where you are signed in**, press **Sign out everywhere else**, and **Sign**. If it is not there, no other browser is signed in. It does not shut out a computer that is still paired: step 1 does.
3. **If it ran the CYFR app:** at [cyfr.run/account/devices](https://cyfr.run/account/devices), press **Remove** beside the **Device** with the same code. If you missed it, go by the date it was added, or remove each **Device** you are unsure of.
4. **If it had a passkey of yours:**
   - Cut it off from your Google or Apple account, or whatever password manager keeps your passkeys. Otherwise your next one reaches it too. Leave the old passkey there until the end, or you may lock yourself out.
   - Press **Remove** beside the old one at [cyfr.run/account/devices](https://cyfr.run/account/devices). The one you are using has no **Remove**: **Add a passkey** on another device or a security key and open the page with that, or [use your recovery code](https://cyfr.run/account/recover) to add one and remove the old one.

Browsers that used the old passkey sign in again. If a computer of your own was shut out with it, the app on that one says **Waiting to be let in**: confirm there with a passkey you have left.

**Not sure what it had, or was your recovery code with it?** Do steps 1 and 2, and cut it off as in step 4. Then [use your recovery code](https://cyfr.run/account/recover) and press **Replace everything**, and again where it asks. It ends every passkey, device, recovery code and publishing key of your account. Save the new code, **Add a passkey**, and sign in again.

**Was it unlocked?** Some things go on after all this. Look through **Answered for good** in **Settings → Security**, the chats and scripts in **Settings → Chats**, unused invitations in **Settings → People**, and the schedules in **Automation**.

**Can you do none of this now?** An administrator can shut you out of the CYFR at once, and the thief with you: **Settings → People → Remove from this CYFR**. That stops your schedules, ends your shares and what others shared with you by name, and takes you out of shared threads. What you kept stays sealed until they let you back in.

**Did your CYFR itself run on it?** Then whoever has it may have all that is in it. End its credentials where you got them.

## Running it

What `cyfr up` starts:

| Service | Does |
|---|---|
| `cyfrd` | CYFR itself |
| `teller` | Keeps the keys, and is the only one that can open a credential |
| `locus`, `locus-guard` | Run reagents, builds and programs, and hold their way to the network |
| `link` | The tunnel of [the private link](#reaching-it-from-other-devices), while that is on |
| `caddy` or `tailscale` | HTTPS, for a domain or a tailnet address |

CYFR is published on `127.0.0.1` alone. `GET /api/health/ready` answers whether it is ready. Its logs are in `docker compose logs cyfrd`, run in CYFR's folder. Start, stop and change CYFR with `cyfr`, not with `docker compose up`: `cyfr` checks first, and holds a lock so that two commands never cross. `cyfr down` stops it.

A part of CYFR that fails at something ten times in a row gives up on it and goes on with the next. The log then says that it `gave up on a record`, why, and what that leaves undone. In CYFR's folder:

- `docker compose exec cyfrd cyfrd admin dump --description /srv/cyfr/home/home.json` lists such records, each with its number;
- `docker compose exec cyfrd cyfrd admin retry --description /srv/cyfr/home/home.json --record 12` has one tried again;
- `docker compose exec cyfrd cyfrd admin dismiss --description /srv/cyfr/home/home.json --record 12` lets go of one for good, and says what stays undone. A record by which something is being erased can only be tried again.

### Moving or copying its folder

To move or rename the folder, stop CYFR (`cyfr down`), move it, and run `cyfr up` in its new place with `CYFR_FOLDER` set to it. It cannot tell a moved folder from a copy, so it asks once whether you moved it there: say yes. Say no if the old folder is only away for now, as on a disk that is not plugged in: after a yes, that one is refused when it comes back. It needs a terminal to ask in. If you moved it while CYFR ran, stop it first with `docker compose -p <its COMPOSE_PROJECT_NAME> stop`, which works from any folder.

A copy of the folder is refused by every command that changes something, since both have one name for Docker (`COMPOSE_PROJECT_NAME` in `.env`). The refusal names the other folder, and says how the copy gets a name of its own.

### Settings

Settings are lines of `.env` in CYFR's folder. Each start reads them, so change a line, then run `cyfr up`. `.env.example` beside it explains every one.

| Setting | What it says |
|---|---|
| `CYFR_PORT` | The port on this computer. 4000 |
| `CYFR_BROWSER`, `CYFR_HOST`, `CYFR_LINK` | How CYFR is reached. `cyfr access` writes them |
| `CYFR_HTTP_PORT`, `CYFR_HTTPS_PORT` | Where Caddy listens, for a domain. 80 and 443 |
| `CADDY_ACME_EMAIL` | The address the certificates of a domain are registered under |
| `CYFR_PRIVATE_EGRESS_TARGETS` | The private hosts that CYFR, its programs and its credentials may reach, separated by commas. No other private address is reached |
| `CYFR_CERTIFICATE_ROOTS` | A PEM file of certificates to trust beside the public ones, for the account service and for every request that carries a credential. One that carries none trusts the public ones alone: for a tool server or a registry whose certificate is from your own authority, choose a credential even if it asks for none, or give it a public certificate |
| `CYFR_DIRECTORY_URL` | The account service people sign in through. `https://cyfr.run` |
| `LOCUS_CORE_RESERVE_BYTES`, `LOCUS_SERVICE_BYTES` | The memory kept for CYFR, and for Locus's own services |
| `LOCUS_RUNTIME_CPU_LIMIT`, `LOCUS_BUILDS_CPU_LIMIT` | The processors reagents and builds may use. 4 and 2 |

`data/home/home.json`, `data/teller/policy.json` and what is in `data/locus/homes` are written from `.env` at each start. An edit of any of them does not last.

**What stops CYFR from starting.** `cyfr up` says which it is, and starts nothing:

- a `CYFR_` line in `.env` that CYFR does not know, such as a misspelt one;
- a keyring in `.env` (`CYFR_CRYPTO_KEYRING`): the keys are in `data/teller` and nowhere else;
- no `CYFR_INSTANCE_ID`, the id of this CYFR, without which its database does not open. Each backup's `.env` has it;
- a folder that is a copy of another CYFR's, containers in Docker that nothing says the folder of (the refusal says how you tell it), or a `COMPOSE_PROJECT_NAME` in `.env` that is no name Docker takes;
- any other `COMPOSE_` line in `.env`, or a changed `docker-compose.yml` that publishes CYFR somewhere else;
- a port that is no port, or a trust in more than one proxy;
- a Docker with `selinux-enabled` on;
- an AppArmor profile this machine has not loaded, or a device in `.env` that it does not have. `cyfr update` corrects the devices;
- a restore that was cut short. Run the same `cyfr restore` again;
- a damaged database. [Restore a backup](#backup-and-restore).

`cyfr` ends with status 0 when it is done and 1 when it failed. Status 3 is for a CYFR that started, but that Tailscale does not serve, because it is not ready. Status 4 is for a CYFR that runs while its Locus did not start completely, so that reagents, programs or builds cannot run: `cyfr up` says which and why, and `cyfr access status` says it again. Status 130 means you interrupted a question.

### Backup and restore

```bash
cyfr backup
```

It stops CYFR, copies it into `backups/<UTC time>/` in CYFR's folder, and starts it again. A backup holds all of CYFR:

- `data/home`: the database and the files;
- `data/teller`: the keys;
- the programs' folders, with their sign-ins;
- `.env`, `docker-compose.yml`, the release's other files, `Caddyfile`, `.env.locus`, any Compose override file (`compose.override.yml`, `compose.override.yaml`, `docker-compose.override.yml`, or `docker-compose.override.yaml`) where present, and the file of certificates that `CYFR_CERTIFICATE_ROOTS` names. If `docker-compose.yml`, `Caddyfile`, `.env.locus`, or the override file is a link, the backup keeps the file behind it: a restore writes through a link that is already there and leaves the link in place, or creates a plain file where none exists.

A database without its keys opens no credential, so the two always go together. Anyone who has a backup has your CYFR, its keys, and its local settings: keep backups private, as you keep CYFR, and keep one on another machine too. No command deletes a backup: delete the old ones yourself.

**Is a backup lost or stolen?** Run `cyfr access link rotate`: until then, anyone who has it can pose as your CYFR at its [private link](#reaching-it-from-other-devices). That takes back nothing else in the backup: end its credentials at the services that gave them to you.

```bash
cyfr restore                       # lists the backups
cyfr restore 20261016T120000Z      # restores one
```

A restore replaces everything in your CYFR now, and goes back to the release the backup was made on. It needs free space on the disk holding CYFR's folder for the backup's size plus about 5%, and checks a copy of the backup before replacing anything. If CYFR's folder holds a `Caddyfile`, `.env.locus`, or Compose override that the backup lacks, move that file away first or the restore is refused (restoring the same folder from an update's backup removes an untouched release `Caddyfile` that the update added where there was none). At a terminal it asks you to type the name of CYFR's folder first. If `cyfr up` says a restore was cut short, run the same `cyfr restore` command again. Afterwards nothing acts for anyone by itself:

- everyone signs in again, and shared credentials and **Always allow** answers are gone. Each device waits until its person confirms it with their passkey;
- credentials, connected chats, API keys, schedules, webhooks and feeds are suspended until each person presses **Use again** for their own under **Settings → Security**;
- someone you removed after the backup was made can sign in again. Remove them again;
- a program is signed in as it was when the backup was made.

**A damaged database.** Restore a backup over it in the same way. The damaged files are not deleted: they are moved to `data/home.damaged-<UTC time>`. A damaged database cannot say whether another server still uses it, so `cyfr restore` asks you whether to restore over it. Without a terminal, `--force` says yes. A restore is refused if another process on this machine uses the database.

**On a new machine.** Install `cyfr`, run `cyfr up`, copy the backup into `backups/` in CYFR's folder, and run `cyfr restore` with its name. You can also restore into a folder that holds no CYFR: give the backup's full path. That is refused if this computer already has a CYFR in another folder. Keep CYFR off on the old machine: while both run, they take the [private link](#reaching-it-from-other-devices) from each other. For a tailnet address, run `cyfr access browser tailnet` afterwards.

### Updating

```bash
cyfr update
```

It updates the `cyfr` command to the newest release, then your CYFR to the same one. It shows what changes and asks. `--yes` does not ask, and without a terminal it changes nothing unless you give it. A `docker-compose.yml` or a `Caddyfile` you have edited is asked about even with `--yes`, and without a terminal the update is refused. It verifies the release's signature, pulls the images while CYFR still runs, stops CYFR, makes a backup and starts the new release. `--version <version>` chooses a release.

At the switch, `cyfr update` removes settings declared by the old release's verified `.env.example` and omitted by the new one. It lists the names it removes and keeps the original `.env` in the backup. If `.env` is saved while the update works, nothing is switched and CYFR starts again as it was; run `cyfr update` again. Use the old release's `cyfr` command to restore a backup with settings the new release does not know. An unknown `CYFR_*` name with no verified retirement still causes a refusal.

A release runs only on a database that its own version of the database's layout made. If the new release has another layout, `cyfr update` says so and refuses before anything stops. `docker-compose.yml` and `Caddyfile` are replaced by the release's; yours are in the backup. If the new release does not start, the command says how to restore the backup.

### Uninstalling

```bash
cyfr uninstall
```

It shows what it removes and what it leaves, and asks once. It stops CYFR and removes its containers, networks and images, and the `cyfr` command, with the line that the install script added to your shell file. CYFR's folder stays, with your data and backups, and so do CYFR's Docker volumes. A CYFR app on this computer stays too, with its data and key. The last lines name each, and how to remove it.

## Hosting many CYFRs

`cyfr-hostd` runs many CYFRs on one machine. Each has an address, a process, users and folders of its own. A request for its name wakes it, and it is closed again when it is quiet. `cyfr-hostd` reads nothing of what is in them. It is Fair Source ([License](#license)), and it is a service of the machine's own, apart from `cyfr`: `cyfr up --enterprise` sets nothing up and says so.

It comes in the image `ghcr.io/cyfrworks/cyfr-enterprise`, with the programs of a CYFR beside it. It runs as root, on Linux with cgroup v2, in a control group it may share out. `cyfr-hostd serve --help` lists every option with its default.

| Option of `cyfr-hostd serve` | What it says |
|---|---|
| `--directory https://cyfr.run` | The account service. Needed |
| `--root` | Where everything is kept. `/var/lib/cyfr-hostd` |
| `--mode` | `behind-proxy`: your proxy on the same machine has the certificates, and forwards to `127.0.0.1:4001` with the `Host` it got. `terminate`: `cyfr-hostd` ends HTTPS itself, on port 443, with a certificate it gets for each name or with yours |
| `--prism /usr/share/cyfr/prism`, `--seed /usr/share/cyfr/seed` | What each CYFR serves and begins with, from the image. Without them it serves no screen and begins with nothing |
| `--locus <host>` | Where the machine's one Locus is, which every CYFR on it runs its reagents, builds and programs in. Without it none runs any |
| `--locus-dir <folder>` | The folder that Locus and the CYFRs share. `locus` in `--root` |
| `--replica-bucket`, `--replica-region`, `--replica-credentials` | An S3 bucket to keep a CYFR in as well, once `home replicate` says which. The last is a file only root reads, with a line `AWS_ACCESS_KEY_ID=...` and a line `AWS_SECRET_ACCESS_KEY=...`. For an S3 storage that is not AWS, add `--replica-endpoint https://...` |
| `--most-open`, `--quiet`, `--home-memory` | How many are open at once (100), how long one is idle before it is closed (10 minutes), and the memory of each in MiB (2048) |

**The machine's Locus.** `cyfr-hostd` does not run it: you do, with Docker Compose, from the files that the image has in `/usr/local/share/cyfr/locus`. Start `cyfr-hostd serve --locus 172.16.241.3` first, which makes the folder, then start the Locus as the head of `locus.compose.yml` there says. One Locus serves every CYFR of the machine, each by a credential that is made as it opens and taken away as it closes. What one CYFR runs, builds and keeps there no other can see, change or end. They share its memory and its processors.

The commands, on the same machine as root:

| Command | Does |
|---|---|
| `cyfr-hostd home create --address https://acme.example.com` | Makes a CYFR, and prints its id and its setup link once |
| `cyfr-hostd home setup-link <id or name>` | Makes a new setup link. Whoever opens it administers that CYFR |
| `cyfr-hostd home list` | Lists each CYFR with its state, its size and when it wakes next |
| `cyfr-hostd home open`, `cyfr-hostd home close` | Opens one, or closes it until it is asked for or due |
| `cyfr-hostd home replicate <id or name>` | Keeps one in the bucket as well, from now on. It closes once, and the command answers when all of it is there |
| `cyfr-hostd home remove <id or name>` | Deletes one and all it holds, in the bucket too |
| `cyfr-hostd node status`, `cyfr-hostd node stop` | Says how the machine stands, or closes every CYFR and ends |

**Keeping a CYFR in a bucket.** What it commits is there about a second later. Whoever can read the bucket can read that CYFR, all but the secrets in its vault, so give it a bucket and a key of its own. A CYFR that cannot reach the bucket for 15 seconds closes, and opens again once it can. The bucket is no backup: what is deleted in the CYFR is deleted there within about eight days.

**Backing the machine up.** Stop it first. Then copy every path that `cyfr-hostd node parts` prints, with the folders they are in and with owners and modes as they are. In the parentheses the steps stop at the first that fails:

```bash
(
set -euo pipefail
cyfr-hostd node stop
mkdir -m 700 /backup
cyfr-hostd node parts --null | xargs -0 cp -a --parents -t /backup
)
```

**A CYFR that came here from another machine since the backup is not in it,** and the steps below delete it. If the machine still works, look at `cyfr-hostd home list` first, and move such a one away with `cyfr-hostd home transfer`. That is over only when `cyfr-hostd transfer list` says `done`: do not begin the restore before.

To restore, on the same machine or on a new one that has the same `--root`. This works after a crash too, and where `hostd.db` is damaged or gone. A new machine has nothing to stop or to delete, so leave the lines with `node stop` and `node parts` out there:

```bash
(
set -euo pipefail
cd /backup
cyfr-hostd node stop
cyfr-hostd node parts --on-disk --null | xargs -0 rm -rf --    # what is here now
tar -cS --numeric-owner -- * | tar -x -p --numeric-owner -C /
)
cyfr-hostd serve ...    # as before
cyfr-hostd node list    # the other machines, if there are any
cyfr-hostd node unbar
```

`cyfr-hostd` finds out by itself that its database was put back, and says so. Nobody can open a CYFR of it before `node unbar`, which declares the restore, with the effects described [above](#backup-and-restore). So nothing that was revoked since the backup can be used again. If you keep CYFRs in a bucket, `node unbar` asks the bucket first which machine each one is on by now, and has to reach it. One that went to another machine since the backup does not open here, and `node unbar` names it. `cyfr-hostd transfer list` then says whether that machine has it. If it does not, as where you restored both, or if that machine is gone for good, `cyfr-hostd transfer abandon` has it open here again. It asks for the name first if the other machine says nothing, since that machine may be well: the CYFR stays shut there from then on. If the CYFR is there and only the rest of it is left here, type `cyfr-hostd node trust` on the other machine: it then says that it has the CYFR, and the rest here is deleted. Leave `hostd.run` in `--root` out of your backups: it is how that is found out.

Other machines are not trusted before `node unbar` either. If you have stopped trusting one since the backup, type `cyfr-hostd node untrust` with its id first: `node unbar` has all the others be trusted again. Then start `cyfr-hostd` once more.

**A snapshot of the whole volume** works too, if the machine is stopped while you make it. It has `hostd.run` in it, so a restore cannot be found out. After you put the volume back, delete that file before `cyfr-hostd` starts, and go on from `serve` above:

```bash
rm /var/lib/cyfr-hostd/hostd.run    # or where your --root is
```

If the files of one CYFR are lost and it is kept in a bucket, `cyfr-hostd node unbar` has it open by what the bucket has, as long as its `teller` folder is there. That is as it was left, but for the last seconds, so nobody has to sign in again. If the bucket was put back too, type `cyfr-hostd node bar <id or name>` and then `cyfr-hostd node unbar <id or name>` once it has opened: that signs everybody out. Without a bucket its restore cannot be declared, and no new CYFR is made on the machine while it waits. `cyfr-hostd home remove <id or name>` takes it away, and the others go on. If another machine stands by for it, have that one take it over first (`cyfr-hostd standby takeover`), then type `cyfr-hostd standby clear` and `home remove` here. If it was on its way to another machine, `cyfr-hostd transfer abandon` comes first.

A CYFR that is kept in a bucket too belongs to the machine it was on, which the bucket knows by `node.key` in `--root`. Restore it there, with that file still in place. On a machine with another key it does not open.

To restore one CYFR while the others go on, run `cyfr-hostd node bar <id or name>`, put its own folders back and not the database, then run `cyfr-hostd node unbar <id or name>`.

## The repository

| Folder | What is in it |
|---|---|
| `crates/` | CYFR itself, in Rust: `cyfrd` puts it together, `sanctum` decides who may do what, `teller` keeps the keys, `opus` runs things, `aqua` is the assistant, `compendium` the reagents, `canvas` the canvas, `emissary` the outside protocols, `arca` the storage and `prima` what they share |
| `apps/codex/` | The `cyfr` command and the service of the private link, in Go |
| `apps/locus/` | Locus: its keeper in Go, and the runner of reagents in Rust |
| `apps/prism/` | Prism's native client, in Rust: the CYFR app for macOS, Windows and Linux |
| `web/prism/`, `web/account/` | Prism in the browser, and the account pages |
| `contracts/`, `wit/` | What the parts say to each other, written once, and what CYFR offers a reagent |
| `seed/` | What ships with CYFR: reagents, a scroll, and what Aqua is told. The tinctures in it are for tests |
| `enterprise/` | The hosting daemon. Fair Source |
| `scripts/`, `tests/` | The checks, the release, and the proofs on real containers |
| `architecture/` | How CYFR is built, and why |

| Document | For |
|---|---|
| [The reagent guide](seed/entries/local/s/cyfr/1.2.6/skills/builder/references/reagent-guide.md) | Building a reagent |
| [architecture/README.md](architecture/README.md) | The design: what each part owns, how the parts talk, and what is not built yet |
| [architecture/SECURITY.md](architecture/SECURITY.md) | What CYFR protects, how, and what it does not |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Working on CYFR: building it, checking it, sending a change |

## Verifying releases

The install script and `cyfr update` verify the cosign signature over the release's `checksums.txt`, made by the release workflow at that version's tag, then the download's SHA-256 against it, and refuse on any mismatch.

By hand, the lines for [the app on Linux](#check-it-and-install-it) check any one file of a release, `install.sh` too: name it as `FILE`, and set `RELEASE` to the release. On a Mac `cosign` comes by `brew install cosign`, and the last line ends with `shasum -a 256 --check`.

### Verifying the browser kernel a CYFR serves

1. Download `checksums.txt` and `checksums.txt.sigstore.json` from the release your CYFR runs. Set `RELEASE` to that release and run the `cosign verify-blob` command [for Linux](#check-it-and-install-it), without its last line. Continue only if the signature verifies.
2. Fetch the first page of your CYFR and read its HTML as text. Copy the script's `/_k/<hash>.js` path from the page, then fetch that path from the same CYFR and save it as `prism-kernel.js`.
3. Check the SHA-256 of the downloaded script against the verified release entry.

   ```bash
   awk '$2 == "prism-kernel.js"' checksums.txt | sha256sum --check --strict
   ```

4. Check that the top-level page contains exactly one script tag, that its `src` is the path you verified, and that there is no inline script. Reload with the browser's Network panel open and the cache disabled. Check the initiators to confirm the top-level page loads only that script. The application iframe has its own scripts.

## License

The CYFR core, including authentication, policy and the vault, is open source under the **[Apache License 2.0](LICENSES/Apache-2.0.txt)**: you may run, study, change, redistribute and offer it, for any purpose, keeping its license and notices. Third parties' code and media in the tree keep the licenses they carry.

The hosting daemon, in `enterprise/`, is Fair Source: the **Functional Source License 1.1** with **Apache 2.0** as the Future License ([`FSL-1.1-Apache-2.0`](LICENSES/FSL-1.1-Apache-2.0.txt)), which permits "any purpose other than a Competing Use" and grants each version an Apache 2.0 license two years after it is made available. The `cyfr-enterprise` image carries it, with both licences. The other images and `cyfr` carry none of it. [`FAIR_SOURCE.md`](FAIR_SOURCE.md) answers the practical questions.
