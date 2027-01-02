<p align="center">
  <img src=".github/logo.png" alt="CYFR" width="200" />
</p>

<p align="center"><strong>A secure alchemy lab for your circle — human and agent</strong></p>

<p align="center">CYFR is said <em>cipher</em>.</p>

CYFR is a workspace for working with AI, on a machine of your own. You talk there with the people you invite and with your assistant, Aqua. Each person has their own Aqua, and a private place for their threads, files, schedules, credentials and small programs.

- **Start your own CYFR:** [Quick start](#quick-start). It takes a computer with Docker.
- **Invited to someone's CYFR?** You need no Docker. Open the link they sent you: it opens in your browser, or takes you to [the CYFR app](#the-cyfr-app).

<p align="center">
  <img src="https://img.shields.io/badge/status-alpha-orange" alt="Status: alpha" />
</p>

CYFR works end to end and is tested hard, but it is still in alpha. A newer release may not be able to use your CYFR's database: you then stay on the release you have, or start over and lose everything in your CYFR, including invited members' private threads and files. Behaviour changes without a compatibility layer, and there is no support promise. Read the release notes before you update.

## Prompts are not permissions

A prompt can tell a model what not to do, but you can only hope it obeys. CYFR controls what a model can reach through it: the tools it is offered, the hosts it may call, and the keys it may use. A key stays with CYFR, which attaches it to the request that uses it and never gives it to the model.

**Models propose; CYFR decides.** Aqua can ask for an action. CYFR checks it against what you allowed, asks you on a card if you have not said, and only then does it. The brain is rented; the keys stay with you.

When a task becomes routine, it can become a small program that runs at once, instead of a question that a model answers from scratch each time. **Pay for intelligence, not repetition.**

> **License:** the CYFR core, including authentication, policy and the vault, is open source under Apache-2.0. The hosting daemon is Fair Source. See [License](#license).

## Quick start

You need Docker on Linux, on a Mac with Apple silicon or on Windows, 4 GB of memory for it (8 GB with coding programs) and 10 GB of free disk space.

<details>
<summary>More on Docker: versions, Fedora and SELinux, and memory on a Mac and on Windows</summary>

- **On a Mac or on Windows,** Docker is [Docker Desktop](https://www.docker.com/products/docker-desktop/). On Linux it is Docker Engine 28 or later with the Compose plugin.
- **cgroup v2:** on Linux, `stat -fc %T /sys/fs/cgroup` has to print `cgroup2fs`.
- **SELinux:** a Docker daemon with `selinux-enabled` turned on is not supported. Fedora's own package, `moby-engine`, turns it on. [Docker's packages for Fedora](https://docs.docker.com/engine/install/fedora/) leave it off, and SELinux itself may stay enforcing. Turning the setting off takes SELinux's separation from every other container of that daemon, so you can also give CYFR a daemon of its own. `cyfr up` says how to turn it off.
- **Memory and disk** are starting estimates. Images and backups take more disk over time.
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

On Windows, run it in a Unix shell such as Git Bash. This is the script in this repository. Each release has its own `install.sh` too, which you can check first: the release's signed `checksums.txt` names it.

The script downloads `cyfr`, verifies the release's signature with [cosign](https://docs.sigstore.dev/cosign/system_config/installation/) and then the download's checksum, and installs it for you alone, in `~/.local/bin`, on Linux and on a Mac. On Ubuntu 26.04 LTS at a terminal it installs cosign itself. Anywhere else it stops and says how to install it.

If your terminal does not find `cyfr` afterwards, the script asks once whether to add it to your PATH, which is one line in your own shell file. At the end it prints a line to paste, which makes `cyfr` work in the terminal that is open.

| Variable | What it does |
|---|---|
| `CYFR_VERSION` | Installs this version. Without it, the newest release, or the newest pre-release if there is no release yet |
| `CYFR_INSTALL_DIR` | Installs into this folder instead of `~/.local/bin` |

### 2. Start CYFR

At a terminal the script continues with `cyfr up` by itself. Otherwise run it:

```bash
cyfr up
```

The first `cyfr up` sets CYFR up in its folder, `~/cyfr`, or the full path that `CYFR_FOLDER` names. It puts the release's files there, writes `.env` with new keys, asks [how you want to open CYFR in a browser on your other devices](#reaching-it-from-other-devices), pulls the images and starts CYFR. After that, `cyfr up` starts that CYFR. Every `cyfr` command works on that folder, whichever folder you type it in. One computer holds one CYFR.

On Ubuntu 26.04 LTS at a terminal, `cyfr up` installs Docker if it is missing and loads CYFR's AppArmor profile. It shows the commands and runs them through `sudo`. On another Linux that uses AppArmor, load the profile once yourself: `cyfr apparmor-profile --help` prints the command.

### 3. Set up its first administrator

`cyfr up` ends on a **setup link**. It prints your chosen way first, and below it the other ways to use it:

- **In a browser at your address,** if you chose one. It begins with that address, such as `https://cyfr.example.com/setup#`. Open it once that address works, and press **Set up this CYFR**.
- **In the [CYFR app](#the-cyfr-app), on any computer,** unless the private link is off. It begins with `cyfr://`. Paste it in the app as you sign in, or under **Add a CYFR** if you are signed in. It works from anywhere, so it is good for an hour.
- **In a browser on the computer CYFR runs on.** It begins with `http://localhost:4000/setup#`. Open it there and press **Set up this CYFR**.

All of them use the same one-time key: the first person to use any of them becomes the administrator of this CYFR. Until then, nobody can sign in without the setup link. Your browser goes to the account pages at [cyfr.run](https://cyfr.run), where you sign in with your `@name` or get one. Its [terms](https://cyfr.run/legal/terms) and [privacy policy](https://cyfr.run/legal/privacy) are there to read first. A new `@name` comes with a passkey and a recovery code: keep the code on paper, apart from your computer and not in its bag. It is the way back if you lose your passkeys, and anyone who has it can open your account. Then you are back in your CYFR, signed in as its administrator.

The link is shown once and kept nowhere. If you lost it, make a new one:

```bash
cyfr setup-link
```

A running CYFR is stopped for a few seconds while the link is made, so it asks first; `--yes` does not ask. Any earlier setup link stops working. Anyone who opens a setup link becomes an administrator, even of a CYFR that already has members, so keep it to yourself. It is also the way back in when no administrator is left.

**Over SSH.** The address `http://localhost:4000` works only on the server itself. So in an SSH session `cyfr up` prints an `ssh` command like the one below, then the setup link:

```bash
ssh -L 4000:127.0.0.1:4000 you@your-server
```

Run that on your own computer, leave it open, and open the link in your browser there. With the private link you need none of this.

### 4. Give Aqua a model

CYFR does not include a model. Aqua uses a coding program or model provider of your choice, including a free option that needs no account:

- **OpenCode (free, no account):** a coding program whose free models work without signing in, within its maker's limits and terms. CYFR installs it.
- **A coding program you already have a subscription or account for:** Claude Code, OpenAI Codex, Antigravity or Grok Build. CYFR installs it, and you sign in to it with your own plan. You can also sign in to OpenCode with your own provider account.
- **OpenAI (`r:local.openai`, paid):** billed per token by OpenAI through your API key for `api.openai.com`.
- **OpenRouter (`r:local.openrouter`, paid and free-tier models):** one API key for the models of many providers, [free ones](https://openrouter.ai/docs/guides/routing/model-variants/free) among them, within OpenRouter's limits and terms.

A crew member is an assistant with a name you choose, a program or an API key, and a model. Aqua is the role one of them has. **Settings → Your Aqua** leads you in two steps until someone is your Aqua:

1. **Connect a program or a key.** One is enough. Press **Set up** beside a program: you sign once to add it, CYFR installs it, and you sign in on its maker's own page. OpenCode needs no sign-in. Or press **Add key** beside a service, check the host it shows, and paste your key. For another service that works like OpenAI's, read on below first.
2. **Add your first crew member:** a name, what you connected, and which of its models. The first one is your Aqua.

CYFR asks you to sign for what you add: in a browser with your passkey, and you come back to the same page; in the app as you unlock your computer.

The word at the top of that page then says **Ready**, and **Ask Aqua** takes you to **Today**. From then on the page lists your crew. Each row shows what that member uses and its status, with **Sign in**, **Update** or **Install** beside it when it needs one of them. **Add a crew member** adds another, **Change** changes one, and **Make Aqua** gives the role to another in one press. What your Aqua is told and may use stays with the role. In a thread, an answer carries the name of the member who wrote it. With a key, a card asks the first time whether it may be used. With **Always allow** you are not asked again for that use. A program that cannot tell whether it is signed in says **Sign-in unconfirmed**: your Aqua's first answer shows it.

**With an OpenRouter key,** type the model's full ID under **Model**. [OpenRouter's free models](https://openrouter.ai/models?max_price=0) end in `:free`.

**With a service that works like OpenAI's,** open **Entries**, press **Details** beside `r:local.openai`, then **Change its defaults**, and set `base_url` to its `https` address, without a port, like `{"base_url": "https://models.example.com"}`. The reagent adds `/v1/responses` and `/v1/models` to it. Your key has to be for that address. The change applies to everything that uses that reagent.

To talk to a crew member, press **New thread** and choose **With one of your crew**.

## The words

| Word | What it is |
|---|---|
| **Athanor** | One person's own place in a CYFR: their threads, files, credentials, schedules and Aqua. No one else reads it through CYFR, its administrators included. Anyone who runs the computer it is on, or has [a backup of it](#backup-and-restore), has all of it, so you trust them |
| **Aqua** | Your assistant: the role one member of your crew has. Each person has one, and it works for that person alone |
| **Crew member** | An assistant with a name you choose, a program or an API key, and a model. It can have its own instructions and tools |
| **Thread** | Where people and their Aquas write. Some are your own, and some you share with other people |
| **Canvas** | The page each thread has beside its messages: text, tables, charts, controls, drawings and 3D scenes. What lies on it is an item |
| **Entry** | Something that comes with CYFR, or that you build or get from a registry, in versions. You choose the version you use. The next two are its kinds |
| **Reagent** | An entry that runs: a small program, in a sealed sandbox. It reaches only what it declares, and CYFR asks you at each guarded call |
| **Scroll** | An entry that is read: instructions and files for your Aqua. The program your Aqua uses may run scripts in them |
| **Program** | A command installed on the server, such as a coding program, that runs in a sandbox of its own |
| **Card** | The question CYFR asks you before something happens that you have not allowed yet |
| **Credential** | An API key, a token or a sign-in that CYFR keeps for you |
| **Device** | A computer that uses this CYFR as you with [the CYFR app](#the-cyfr-app). It is let in once, and you can remove it |
| **Locus** | The part of CYFR on the server that runs reagents, builds and programs, apart from everything else |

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

Windows and Linux on an Arm processor take the one with `arm64`. On any other system, and on a phone, open your CYFR in a browser. You need no app for that.

Before you install it, you can read [what it talks to and what it puts on your computer](#what-it-talks-to-and-what-it-puts-on-your-computer).

### Check it and install it

**On a Mac,** open it and drag CYFR to **Applications**. It is signed and notarised, and macOS checks that as you open it.

**On Windows and Linux** it is not signed, so check first that it comes from CYFR and nobody has changed it. Download two more files beside it:

- `checksums.txt` shows whether your download is complete. By itself it does not show who made it.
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
- **Windows:** open it. It says "Windows protected your PC": press **More info** and **Run anyway**. If there is no **Run anyway**, leave the protection on and use CYFR in your browser. A few computers with Windows 10 have no Microsoft Edge WebView2, which the app needs: the installer then says so and opens Microsoft's page. Install it from there, come back, and press **Retry**.

### Sign in

1. Open CYFR and press **Sign in**.
2. Under **Where's your CYFR?**, paste its address, its setup link or an invitation, and press **Sign in**. A CYFR on this computer is at `http://localhost:4000`. One on another computer has [a private link or an HTTPS address](#reaching-it-from-other-devices), such as `cyfr.example.com`. No CYFR yet? Press **Sign in without one**.
3. On Windows and Linux your browser opens at [cyfr.run](https://cyfr.run). New to CYFR? Press **Get your @name** there first. Then press **Use your passkey**, but only if you pressed **Sign in** in the app yourself just now. If the browser asks to open CYFR, say yes. Back in the app, check that the code is the same and press **Let this computer in**.

If your CYFR **asks for your passkey**, press **Let this computer in**: your browser opens your account's page, which shows the same code. The CYFR opens in the app once you have confirmed there.

The name of your CYFR is at the top left. Press it to go to another of your CYFRs, or to add one.

As you sign out, the app asks whether your CYFRs stay on this computer for the next time. Its first page does not say who was signed in.

**On a Mac** the computer asks for your passkey itself, to sign in and to confirm, and your browser opens only if the Mac does not have it or you choose your browser. If you are new, you get your `@name` in the app.

**On Linux** the app needs your desktop's keyring to sign you in, and polkit, which lets the system ask for your password, to approve a change. If one is missing the app says so, and you can use your browser instead.

### Update it

When it starts, the app tells you if there is a newer release. Press **Update**. On macOS and Windows it restarts as the new one. On Linux it checks the new package and shows the command that installs it. Run that, then quit CYFR and open it again.

On a Mac, CYFR updates itself if you put it in **Applications** yourself, or in a folder of your own. Anywhere else, it says so and what to do instead, and changes nothing.

If you pressed **Not now**, or the release came while the app was open, press the name of your CYFR at the top left and choose **Update to \<version\>…**.

Keep the app and your CYFR at the same release. If it cannot open your CYFR, it says which one to update.

### Remove it

- **macOS:** drag CYFR from **Applications** to the Trash.
- **Windows:** **Settings → Apps → Installed apps**.
- **Linux:** in a terminal, `sudo apt remove cyfr`, or `sudo dnf remove cyfr`. Ubuntu's App Center does not list the app under **Installed apps**.

### What it talks to, and what it puts on your computer

The app connects to three places:

- **[cyfr.run](https://cyfr.run)**, as you sign in, to check your passkey against your account.
- **The CYFRs in your list**, each at its own address. It reaches one with [a private link](#reaching-it-from-other-devices) through the relay that the link names.
- **GitHub**, as it starts and once a day, to see whether there is a newer release. It says only that it is CYFR, and nothing about you. An update comes from there too.

It sends no usage data and no crash reports, and it does not start with your computer.

| System | It installs | It keeps for you |
|---|---|---|
| macOS | `CYFR.app`, where you drag it | `~/Library/Application Support/works.cyfr.prism`, with its key, which only this Mac can open |
| Windows | `%LOCALAPPDATA%\CYFR`, shortcuts in the start menu and on the desktop, and its entries in your part of the registry. It needs no administrator | `%LOCALAPPDATA%\works.cyfr.prism`, with its key, sealed by the computer's TPM chip if it has one |
| Linux | `/usr/bin/prism` and `/usr/bin/cyfr-dial`, its licences in `/usr/share/cyfr`, an entry in the menu, and `/usr/share/polkit-1/actions/works.cyfr.prism.policy`. On Ubuntu and Debian also `/etc/apparmor.d/works.cyfr.prism` | `~/.local/share/works.cyfr.prism`, and its key in your keyring, as "CYFR: the key of this device" |

- **Links that begin with `cyfr:`** open the app. A private link that you press is filled in for you, and you add it. On Windows and Linux, links that begin with `works.cyfr.prism:` open the app too. Your browser uses them to bring you back to it, for example after a sign-in. A Mac does that by itself, without such a link.
- **The rule for polkit** lets the app have the system ask for your password before a change is approved. It gives the app no rights over the computer.
- **The AppArmor profile** lets the app put its pages in a sandbox, which Ubuntu does not allow without one.

### What only some need

- **What stays after a removal** is what the app keeps for you, as in the table above, unless you tick **Delete the application data** on Windows. So does its cache, on a Mac in `~/Library/Caches/works.cyfr.prism` and on Linux in `~/.cache/works.cyfr.prism`. To delete all of it, delete these folders too, and remove the computer in each of your CYFRs, under **Settings → Security**.
- **Giving the computer away?** First press **Sign out of this app** in **Settings → Security**, then **Sign out and remove everything from this computer**. That deletes the app's key and its list of CYFRs, those of anyone else who signed in there too. Signed out already? Sign in once more for it. Your passkey stays, in the browser or in the system. Sign the computer out of the Google or Apple account or the password manager that keeps it, or delete it there if it is only on this computer. Then remove the app, and remove the computer in each of your CYFRs, under **Settings → Security**.
- **A computer that is lost, or that someone else had:** [what to do](#if-a-computer-is-lost-or-stolen).
- **The screen lockers `swaylock` and `hyprlock`** do not tell the app that the screen is locked: changes can be approved behind them.

## Using CYFR

Open CYFR's address in a browser, or open it in the app. Your threads and the pages below are on the left.

**Threads**

- **Today** is your daily thread with Aqua, one a day. Aqua is told when you wrote, by the clock of the device you write on. For a message from a connected chat or a script it is told the time in UTC, so say there which time zone you mean.
- **Your threads** are for one piece of work each. **New thread** makes one.
- **With your crew**: a crew member is an assistant with a name you choose, a program or an API key, and a model; Aqua is the role one of them has. Press **New thread** and choose **With one of your crew** to begin a thread with one, and it is listed here from then on. In that thread it follows its own instructions; in **Today** and **Your threads**, the member serving as Aqua follows Aqua's.
- **Shared threads** are for talking with other people, in a pair or a group. Everyone in one is equal: each can rename it and draw on its canvas, and in a group each can add or remove people. A pair stays the two of you. Someone who is added can read everything in the thread, including what was said before. No Aqua answers there. You can ask yours about a shared thread without anyone else there seeing it. It answers in **Today**, where only you read it. When Aqua would put something there that someone in the thread could not read before, CYFR asks you first.
- On a canvas, **Remove** above an item takes it off, and **Undo** takes back what you or your Aqua did there since you opened it, the last change first.
- A dot beside a thread, and before CYFR in the browser tab's title, means that there is something you have not seen.

**Pages**

- **Entries** holds your reagents and scrolls. You can look one up, choose the version you use or switch it off, get one from a registry, or write and build your own. You can also see and run a reagent's functions there, and read each file of a scroll.
- **Automation** shows every run and what it returned. Below it are schedules, feeds and webhooks. A schedule starts a reagent, or writes your Aqua a note: in one thread, or in that day's **Today**.
- **Files** holds your files. You can offer a copy to someone you share a thread with.
- **Settings** is a list of pages. The first is **Security**, which in a browser is also in the bar at the top. Then come how CYFR looks, credentials, shares, connected chats, devices, your Aqua with its crew, their faces, memory and notes, programs, tool servers, registries and usage; and **This CYFR**, with who you are here and what was decided. An administrator also has its limits there, and **People**.
- Some pages have a **?** beside the title. It says what to do there first.

**Cards.** CYFR asks on a card before a run reaches a new host, uses a credential, touches a file, or does what its reagent says needs a yes. When it asks about writing a file, the card shows what would be written, or what would change in the file that is already there, and says what it could not show. You answer no, once, or always. Always applies to that reagent and what the card names, in each version you choose from the same maker. A reagent of the same name from another registry, or signed with another key, is a different reagent, and CYFR asks again. If you go back to an older version, a later one asks for everything again until you choose it again. A card waits five minutes for you, and says until when. If you do not answer in time, what it asked about is not done, but nothing is refused permanently: your Aqua says what was not done, and you can ask it again when you are back. A run's own time limit is paused while it waits for you.

**Later** sets a card aside without answering it. A count says how many cards are waiting, and pressing it shows them again. The five minutes keep running. A card you sign for something you have just asked for in that tab has no Later: **Cancel** takes you back to where you asked. **Settings → Security** lists what you always allow, and you can remove it there. A run that nobody watches, from a schedule or a webhook, stops at a question it has no answer for, and leaves its card for you, which waits until you look. That run has ended by then, so you cannot allow it once: what you always allow there applies from the next run.

**Credentials.** You type an API key, a token or a password into CYFR's own form, with the hosts it may be sent to and the one place in a request where it goes. It is sealed in your browser or the app, where you type it, and opened only by the part of CYFR that keeps the keys. Nobody can read it back. You can let a person, a thread or everyone here use an API key that no program or reagent can read. Press **Change** beside it in **Settings → Credentials** and limit it to the paths they need, such as `/v1`. Then press **Share a credential** in **Settings → Shares**. They can use it, and see that it is yours, what you call it, what kind it is and the hosts it may be sent to, including when you change them. They never see the key itself.

When the provider gives you a new key, press **Replace** beside the old one in **Settings → Credentials**. The card you sign names each tool server, program, webhook and connected chat that has the old one, and says whether it continues with the new one. For everything else you had allowed with the old one, a card asks you again.

**Connected chats.** **Connect a chat** in **Settings → Chats** lets you talk to your Aqua from Telegram, Slack, Discord or WhatsApp, through a bot of yours. That chat app can read what you and Aqua write there. A card there says the same as in CYFR, including the page and the kind of a request, and how long you have to answer. If you answer too late, the chat tells you that the card has expired. In a chat you can say no to a card. You can allow once only if you turned that on for the chat (**Settings → Security**, under **Chats**), and never always. A card that a chat cannot show in full can be refused there, and allowed only in CYFR. That includes every card about writing a file: what would be written is shown only in CYFR.

**A script of yours.** Press **Connect a chat** in **Settings → Chats**, and choose *A script or app of your own*. You get a token, shown once. A script is a chat like any other: it talks with your Aqua, and Aqua decides which tools to use. It has three calls, `message.send`, `thread.stop` and `system.settle`, and two streams, `thread.events` and `system.cards`. With the token it writes as you, to your Aqua and in any thread you are in. There it can read only what it wrote and what comes of that. It can stop your Aqua, and refuse any card that waits for you. It can allow something once only if you turned that on for it in **Settings → Security**, under **Chats**, and never always. To end it, press **Disconnect this chat** beside it in **Settings → Chats**.

What it writes goes to your thread **Today**, and your Aqua answers there. The answer also comes over `/sync`. This script asks, waits, and prints what your Aqua says. If a card waits for you first, it says so. If no answer comes, it says why and ends with status 1. It needs Node 22 or later:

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

A program is a command installed on the server, which Locus runs, each session in a sandbox of its own. The programs your Aqua uses that keep a folder and may reach every public host share one network and their temporary files while they run, with each other and with no one else's. If the machine can run virtual machines and has enough memory for them, each person's programs run in a virtual machine of their own. If they do not, `cyfr up` says so. A program has a memory limit, whatever it asks for. In a virtual machine, all the programs of one person share at most 8 GiB by default, or less if the machine has less. Without one, each session may use half of the memory Locus has for its work, or 384 MiB if half is less. The memory a program sees is not guaranteed.

**Settings → Programs** lists your programs. Each program for your Aqua shows its status and a button for the next step (such as **Install**, **Update**, **Sign in**, **Refresh** or **Ask Aqua**). **Settings** on its row has the rest: its folder, its sessions, **Hosts it couldn’t reach**, **Change** and **Remove this program**. Under **Add a program** are the five that CYFR knows, and **Set up** beside each opens a window that installs it and signs you in. You can close the window at any time: an install continues without it. CYFR gives each of them a folder of up to 5,120 megabytes and lets it connect to every public host. **Change** sets other limits. A program is not installed or updated while its terminal is open or an Aqua is answering with it.

Under **Run your own command** you add any other program, with a name, the command, and one of three uses:

| Use | For |
|---|---|
| **A terminal you open** | A program you type to |
| **A tool server** | An MCP server that runs as a command, which you then add under **Settings → Tool servers** |
| **The program your Aqua uses** | Another copy of one of the five, with your own limits, variables or keys. The command is its driver, then the program: `cyfr-claude-code claude` or `cyfr-codex codex`, say. The other drivers are `cyfr-antigravity`, `cyfr-opencode` and `cyfr-grok` |

Under **Folder size in megabytes, or 0 for none**, set how large its kept folder may be. With 0, its folder is deleted when the session ends; if you set a kept folder to 0, it is erased with everything in it. **Its folder** shows how full it is while the program runs, and can empty it. A program's sign-in is stored in its folder, so a program you sign in to needs a kept folder. Locus comes with the drivers, but with none of the coding programs: **Install** runs the program's own installer, from its maker, in its folder, with no access to anything else of yours. The hosts of its maker have to be among those it may reach. Under **Can connect to**, choose **Every public host** or **Only these hosts**. With **Only these hosts**, any other host looks to the program as if it did not exist, except the private ones that `CYFR_PRIVATE_EGRESS_TARGETS` in `.env` names. **Hosts it couldn’t reach** under **Settings** on its row, and below its terminal, shows which hosts it asked for and lets you add one. Never put a credential into the command: everything the program starts can read it there.

Claude Code, Codex, OpenCode, and Grok can use either an existing subscription or account sign-in in their kept folder, or a pay-as-you-go API key from your credentials; Antigravity takes no key and uses **Sign in** alone. For those four, add the key under **Settings → Credentials**, where no program can read it. Then press **Change** on the program, open **Advanced**, press **Add a key** under **Provider keys, which the program never sees**, and pick the **Provider**: Anthropic for Claude Code, OpenAI for Codex, xAI for Grok, and any of the three for OpenCode. Set **Its address** first if you ask that provider through a custom gateway (leave it empty for the provider's own address), and choose the key by its name. CYFR adds the key to each request as it leaves, so the program never has it.

Under **Settings** on the program's row, end a session with **End the one opened \<time\>**. To look at one in a terminal first, press **Watch the one opened \<time\>**: **Close this terminal** then ends it, and **Stop watching** leaves it open. A program that Aqua thinks with also has tools of its own. CYFR shows no cards for those: the sandbox is what limits them.

### Reagents

A CYFR ships five: `r:local.http` reads the web, `r:local.files` finds, reads and changes your files, `r:local.github-actions` shows the state of a build on GitHub, and `r:local.openai` and `r:local.openrouter` ask models. Aqua can build you others: ask for one in a thread. [The reagent guide](seed/entries/local/s/cyfr/1.2.9/skills/builder/references/reagent-guide.md) is the full guide.

### Tool servers

**Settings → Tool servers** adds an MCP server at an address, or a program of yours that is one. If you disconnect the last server that uses a program, the program stops running as a server, and stays under **Settings → Programs** with its folder. If it ended by itself, **Its last errors** shows the last of its errors there, unless it keeps a folder or CYFR could not check the errors for your credentials. A server at a private address is refused, unless `CYFR_PRIVATE_EGRESS_TARGETS` in `.env` names it.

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

**Only on this computer?** Run `cyfr access link off`, and `cyfr access browser none` if you chose an address. Then nothing on another device can reach your CYFR. To keep the link off from the start, stop `cyfr up` at its question with Ctrl-C, run `cyfr access link off`, and run `cyfr up` again.

**To change it,** run `cyfr access`. It shows what is on and whom each way lets through, and asks the same again. It shows the change before it makes it, and Enter keeps everything as it is. The private link stays on or off as it was. In a script:

| Command | Does |
|---|---|
| `cyfr access link on`, `cyfr access link off` | Turns the private link on or off, and leaves the browser address as it is |
| `cyfr access browser tailnet` | A browser, at `https://<machine>.<tailnet>.ts.net` |
| `cyfr access browser domain --domain cyfr.example.com` | A browser, at `https://cyfr.example.com`, through Caddy |
| `cyfr access browser proxy --domain cyfr.example.com --proxy-hops 1` | A browser, at a domain your proxy serves |
| `cyfr access browser none` | No browser on another device |

Each asks before it makes the change; `--yes` does not ask. Without a terminal `cyfr up` asks nothing and turns nothing on, and CYFR is reached from its own computer only. `cyfr access status` shows how CYFR is reached and what runs, and changes nothing. An administrator also sees it in **Settings → This CYFR**, under **How this CYFR is reached**. After an interruption, `cyfr access --resume` finishes the change.

**The private link.** A computer behind a router usually has no address that others can reach. So CYFR and the CYFR app both connect out to a *relay*, a server that passes their traffic between them until they reach each other directly, or all the time if they cannot. The traffic is encrypted end to end: the relay sees who connects, from where and how much, never what is sent. Tailscale runs the relays, and guarantees neither their speed nor that they will stay available. CYFR gets their list from `tailcat.dev`, which is Tailscale's too, and uses the last one it got if that does not answer.

`cyfr access link show` prints the link. It begins with `cyfr://`, and you paste it in the app as you sign in, or under **Add a CYFR**. It stays the same when CYFR restarts, updates, or moves to another machine. `cyfr access link rotate` makes a new one, and the old one stops working. Members and their devices stay let in: the computers that are connected get the new link automatically, and the command says how many others need it by hand. A computer that is off or locked gets nothing: send it the new link, unless it has another address of CYFR's. So do it while they are in use.

Over the private link, a new computer of someone who is already a member can ask to be let in only during a ten-minute window, or while an invitation is open. In **Settings → Security**, below their devices, they press **Add another computer** and then **Get a link**. An administrator can do it for them: at the very end of the administrator's own **Settings → Security** is **Let someone add a computer**. Press it, say who it is for, and press **Get a link**. On the server, `cyfr access link expect <their name>` (for example `alice`) prints the same link. They open it on that computer, and confirm it there with their passkey.

**A relay of your own** replaces Tailscale's: `cyfr access link relay relay.example.com`. It has to run Tailscale's [`derper`](https://tailscale.com/docs/reference/derp-servers/custom-derp-servers), with a certificate that computers trust. One in your own network works too, and the app then reaches CYFR only from there. From then on CYFR no longer uses Tailscale or `tailcat.dev`. This makes a new link, which the computers get as with `rotate`. Once each of them has it, only your relay sees who connects: until then, a computer with the old link still asks Tailscale's. `cyfr access link relay tailscale` goes back.

If the private link is the only way, no account at Google or GitHub can be connected under **Settings → Credentials**: those send your browser back to a web address, and CYFR then has none.

Choose a browser address once. When CYFR starts without an address it had, every browser that signed in there is signed out for good, even if the address comes back later. That goes for a browser on CYFR's own computer too, unless it signed in at `localhost`. Another port is another address. Turning an address off and back on while CYFR is stopped does not sign anyone out. Accounts, passkeys and devices stay.

**Tailscale.** Turn on HTTPS certificates on the DNS page of the Tailscale admin console. `cyfr` prints a link where you approve the machine; with `--tailscale-auth-key-file` it joins without one. While the first `cyfr up` waits for you there, press Ctrl-C to start CYFR without Tailscale; you can add it later with `cyfr access`. The machine is called `cyfr` there unless you give another name with `--hostname`. That name becomes public, since the certificate is listed in logs anyone can search.

**A domain.** Point the domain's DNS at the server and open ports 80 and 443. Caddy gets the certificate. `CYFR_HTTP_PORT` and `CYFR_HTTPS_PORT` in `.env` move the ports on this machine. A public certificate is still issued only if the domain's own ports 80 and 443 lead to them.

**Your own proxy.** It runs on the same machine and forwards to `127.0.0.1:4001`, or to the address you give with `--publish`. Do not forward to CYFR's own port, `4000`: CYFR can take anyone it brings there for someone at its own computer. It has to pass on `Host`, `X-Forwarded-For`, `X-Forwarded-Proto` and the WebSocket upgrade. Without `X-Forwarded-Proto`, or with `127.0.0.1:4001` as the `Host`, which is what nginx sends unless told otherwise, CYFR serves nobody who comes through the proxy, and says so there and in `docker compose logs cyfrd`. If the scheme or the port in `Host` differs from what the browser uses, nobody can sign in: the CYFR app then names both addresses, and the log names the one CYFR was told. `--proxy-hops 1` means that CYFR trusts this one proxy to say who is calling. For nginx, `cyfr` prints the site with your address filled in and writes it to `nginx-site.conf` in CYFR's folder. It does not change nginx itself, and leaves that file alone once you have changed it. Copy it into nginx's configuration folder and replace the two `ssl_certificate` paths in the copy with your certificate and key: nginx will not start or reload if any site points to a missing file. Check with `nginx -t`, then reload nginx. This is the site for `cyfr access browser proxy --domain cyfr.example.com:8443 --proxy-hops 1`:

```nginx
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}

server {
    listen 8443 ssl;
    server_name cyfr.example.com;
    # Put the paths of your own certificate and its key here.
    ssl_certificate     /path/to/your/certificate.pem;
    ssl_certificate_key /path/to/your/certificate.key;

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

HAProxy passes on `Host` and the WebSocket upgrade by itself, but neither `X-Forwarded` header until you tell it to. This is the matching section in `haproxy.cfg`, with the path to a file containing your certificate and key after `crt`:

```haproxy
frontend cyfr_https
    mode http
    bind :8443 ssl crt /path/to/your/certificate-and-key.pem
    option forwardfor
    http-request set-header X-Forwarded-Proto https
    default_backend cyfr

backend cyfr
    mode http
    server cyfr 127.0.0.1:4001
```

Apache passes on the address and no scheme. Beside `ProxyPass / http://127.0.0.1:4001/ upgrade=websocket` it needs `ProxyPreserveHost On` and, by `mod_headers`, `RequestHeader set X-Forwarded-Proto https`. Traefik passes on all of it by itself.

A health check that the proxy makes has to send your domain as the `Host`, and `X-Forwarded-Proto`. Without them CYFR answers `503`, and the proxy thinks it is down.

A proxy that passes on only TCP, and not HTTP, cannot send any of this, so CYFR serves nobody at your domain through it. Even so, do not leave such a proxy in place: anyone who comes through it can pose as someone at CYFR's own computer.

## Inviting people

An administrator presses **Invite someone** at the end of **Settings → Security**, and adds a note of who it is for. That makes one link, shown once.

- One person can join with this link; someone who is a member already, or whom you allowed separately, signs in without using it up. The note is only for you, and does not limit who can use the link, so send it privately to that person alone.
- It works once, and for 7 days.
- With a domain or a proxy it opens in any browser. With the private link it is a page at [cyfr.run](https://cyfr.run) that opens the CYFR app, or says where to get it. With Tailscale alone it opens only for people in your network there, and with none of these, for nobody: run `cyfr access` first.
- **Settings → People** lists the invitations nobody has used yet. To take one back, press **Cancel this invitation** beside it. If the person who made it is no longer an administrator, or CYFR is restored from a backup, the link no longer works.

A new member signs in with their own `@name` and has an athanor of their own. A sign-in lasts 14 days, also when you close the browser. On a computer that isn't yours, tick **This isn't my computer** as you sign in: then it ends about ten minutes after its last page closes, and after four hours at the latest. In **Settings → People**, beside each member, an administrator finds **Make an administrator** and **Remove from this CYFR**. To allow someone again who was removed or blocked, an administrator presses **Allow someone again** at the end of **Settings → Security**. Removing someone signs them out everywhere, takes them out of every shared thread, closes their one-to-one threads for both, stops their schedules and shares, and permanently ends what others shared with them by name. Their threads, files, memory and credentials stay sealed until they are allowed again, and can be erased, unread, after 30 days. A CYFR always keeps one administrator.

## If a computer is lost or stolen

**You have it back, but somebody may have looked?**

1. [Use your recovery code](https://cyfr.run/account/recover), press **Replace everything**, and again where it asks. It ends every passkey, recovery code and publishing key of your account, and signs out every browser and computer of yours at every CYFR, usually within five minutes.
2. Save the new code, and **Add a passkey**.
3. Sign in again in each of your browsers and on each of your computers, once for each CYFR, with the new passkey.

Then see *Was it unlocked?* below.

A computer that you removed comes back when you confirm on it with your passkey, over the private link too. Nobody has to help you. You need somebody only if your one computer is gone or was wiped, and your CYFR has nothing but its private link: then do as in step 3 below.

**All you have is a new computer and your recovery code?** Nothing here needs a CYFR you are signed in to.

1. [Use your recovery code](https://cyfr.run/account/recover), and **Add a passkey**. If the lost computer is signed in to your Google or Apple account, or to your password manager, sign it out there first: the new passkey would reach it too.
2. On the same page, press **Remove** beside the old passkey. That signs out every browser and computer it let in, usually within five minutes. If the code was with the computer, press **Replace everything** instead, save the new code, and add a passkey again.
3. Open your CYFR. If it has an address for a browser, sign in there. If it has only the private link, get [the CYFR app](#the-cyfr-app) and sign in first. Then ask an administrator for a link to [add a computer](#reaching-it-from-other-devices): at the very end of their **Settings → Security** they press **Let someone add a computer**, and then **Get a link**. Paste it within ten minutes, and confirm with your passkey. If you run that CYFR yourself, `cyfr access link expect <your name>` on its computer prints one.
4. Remove the lost computer in **Settings → Security** as soon as you are in.

**It is gone, and you have another computer or phone.** In this order. Steps 1 and 2 take effect at once, and step 3 usually within five minutes. To **Sign** takes a passkey where you are, or the CYFR app. If you have neither, do as with a new computer, above.

1. **If it ran the CYFR app:** in each of your CYFRs, open **Settings → Security**. Under **Devices**, press **Remove** beside it. On the card that comes, press **Sign**.
2. In **Settings → Security**, under **Where you’re signed in**, press **Sign out everywhere else**, and **Sign**. If the button is not there, the page knows of no other browser. If it also says that the list may be out of date, could not be read, or may leave out older sign-ins, do what it says there first. It does not remove a computer with the CYFR app: step 1 does.
3. **If it had a passkey of yours:**
   - Sign it out of your Google or Apple account, or the password manager that keeps your passkeys, or remove it there. Otherwise your next passkey reaches it too. Leave the old passkey there until the end, or you may lock yourself out.
   - Press **Remove** beside the old one at [cyfr.run/account/passkeys](https://cyfr.run/account/passkeys). The one you are using has no **Remove**: **Add a passkey** on another device or a security key and open the page with that, or [use your recovery code](https://cyfr.run/account/recover) to add one and remove the old one.

Browsers that used the old passkey have to sign in again. So do the computers it let in: use a passkey you have left there.

**It is gone, and you are not sure what it had, or your recovery code was with it?** On another computer, do steps 1 and 2, and sign it out of the account that keeps your passkeys, as in step 3. Then [use your recovery code](https://cyfr.run/account/recover) and press **Replace everything**, and again where it asks. It ends every passkey, recovery code and publishing key of your account, and signs out every browser and computer of yours. Save the new code, **Add a passkey**, and sign in again.

**Was it unlocked?** Some things keep running after all this. Look through **Always allowed** in **Settings → Security**, the chats and scripts in **Settings → Chats**, and the schedules in **Automation**. An administrator also looks at the unused invitations in **Settings → People**.

**Can't do any of this now?** An administrator can remove you from the CYFR at once, and the thief with you: in **Settings → People**, by **Remove from this CYFR** beside your name. That stops your schedules, ends your shares and what others shared with you by name, and takes you out of shared threads. Your threads, files, memory and credentials stay sealed until they allow you again.

**Did your CYFR itself run on it?** Then the person who has it may have everything in it. Revoke its credentials where you got them.

## Running it

What `cyfr up` starts:

| Service | Does |
|---|---|
| `cyfrd` | CYFR itself |
| `teller` | Keeps the keys, and is the only one that can open a credential |
| `locus`, `locus-guard` | Run reagents, builds and programs, and control what they can reach on the network |
| `link` | The tunnel of [the private link](#reaching-it-from-other-devices), while that is on |
| `caddy` or `tailscale` | HTTPS, for a domain or a tailnet address |

CYFR is published on `127.0.0.1` only. `GET /api/health/ready` says whether it is ready. Its logs are in `docker compose logs cyfrd`, run in CYFR's folder. Start, stop and change CYFR with `cyfr`, not with `docker compose up`: `cyfr` checks first, and holds a lock so that two commands never run at once. `cyfr down` stops it.

If CYFR was running when the computer restarts, it starts again as soon as Docker runs. On Linux, enable the service with `sudo systemctl enable docker`; on macOS and Windows, turn on **Start Docker Desktop when you sign in to your computer** in Docker Desktop's settings.

If a part of CYFR fails at something ten times in a row, it gives up on it and continues with the next. The log then says that it `gave up on a record`, why, and what was not done because of it. In CYFR's folder:

- `docker compose exec cyfrd cyfrd admin dump --description /srv/cyfr/home/home.json` lists such records, each with its number;
- `docker compose exec cyfrd cyfrd admin retry --description /srv/cyfr/home/home.json --record 12` tries one again;
- `docker compose exec cyfrd cyfrd admin dismiss --description /srv/cyfr/home/home.json --record 12` drops one permanently, and says what stays undone. A record that is part of erasing something can only be tried again.

### Moving or copying its folder

To move or rename the folder, stop CYFR (`cyfr down`), move it, and run `cyfr up` in its new place with `CYFR_FOLDER` set to it. It cannot tell a moved folder from a copy, so it asks once whether you moved it there: say yes. Say no if the old folder is only out of reach, for example on a disk that is not plugged in: after a yes, that one is refused when it comes back. It needs a terminal to ask in. If you moved it while CYFR was running, stop it first with `docker compose -p <its COMPOSE_PROJECT_NAME> stop`, which works from any folder.

A copy of the folder is refused by every command that changes something, since both have the same name for Docker (`COMPOSE_PROJECT_NAME` in `.env`). The refusal names the other folder, and says how to give the copy a name of its own.

### Settings

Settings are lines of `.env` in CYFR's folder. Each start reads them, so change a line, then run `cyfr up`. `.env.example` beside it explains every one.

| Setting | What it sets |
|---|---|
| `CYFR_PORT` | The port on this computer. 4000 |
| `CYFR_BROWSER`, `CYFR_HOST`, `CYFR_LINK` | How CYFR is reached. `cyfr access` writes them |
| `CYFR_HTTP_PORT`, `CYFR_HTTPS_PORT` | Where Caddy listens, for a domain. 80 and 443 |
| `CADDY_ACME_EMAIL` | The address the certificates of a domain are registered under |
| `CYFR_PRIVATE_EGRESS_TARGETS` | The private hosts that CYFR, its programs and its credentials may reach, separated by commas, each as a name or a single address. No other private address is reached. A name is looked up once, as Locus starts: when its address changes, run `cyfr down` and `cyfr up`, or name the address |
| `CYFR_CERTIFICATE_ROOTS` | A PEM file of certificates to trust beside the public ones, for the account service and for every request that carries a credential. A request without one trusts only the public certificates: for a tool server or a registry whose certificate is from your own authority, choose a credential even if it asks for none, or give it a public certificate |
| `CYFR_DIRECTORY_URL` | The account service people sign in through. `https://cyfr.run` |
| `LOCUS_CORE_RESERVE_BYTES`, `LOCUS_SERVICE_BYTES` | The memory kept for CYFR, and for Locus's own services |
| `LOCUS_RUNTIME_CPU_LIMIT`, `LOCUS_BUILDS_CPU_LIMIT` | The processors reagents and builds may use. 4 and 2 |

`data/home/home.json`, `data/teller/policy.json` and what is in `data/locus/homes` are written from `.env` at each start, so an edit to any of them does not last.

**What stops CYFR from starting.** `cyfr up` says which it is, and starts nothing:

- a `CYFR_` line in `.env` that CYFR does not know, such as a misspelt one;
- a keyring in `.env` (`CYFR_CRYPTO_KEYRING`): the keys are in `data/teller` and nowhere else;
- no `CYFR_INSTANCE_ID`, the id of this CYFR, without which its database does not open. The `.env` in each backup has it;
- a folder that is a copy of another CYFR's, containers in Docker that nothing ties to a folder (the refusal says how to claim them), or a `COMPOSE_PROJECT_NAME` in `.env` that Docker does not accept;
- any other `COMPOSE_` line in `.env`, or a changed `docker-compose.yml` that publishes CYFR somewhere else;
- a port that is not valid, or trust in more than one proxy;
- a Docker with `selinux-enabled` on;
- an AppArmor profile this machine has not loaded, or a device in `.env` that it does not have. `cyfr update` corrects the devices;
- a restore that was interrupted. Run the same `cyfr restore` again;
- a damaged database. [Restore a backup](#backup-and-restore).

`cyfr` ends with status 0 when it is done and 1 when it failed. Status 3 means that CYFR started, but cannot be reached through Tailscale, because that is not ready. Status 4 means that CYFR runs but its Locus did not start completely, so that reagents, programs or builds cannot run: `cyfr up` says which and why, and `cyfr access status` says it again. Status 130 means you interrupted a question.

### Backup and restore

```bash
cyfr backup
```

It copies CYFR into `backups/<UTC time>/` in CYFR's folder. If CYFR is running, it is stopped for that and started again. A backup holds all of CYFR:

- `data/home`: the database and the files;
- `data/teller`: the keys;
- the programs' folders, with their sign-ins;
- `.env`, `docker-compose.yml`, the release's other files, `Caddyfile`, `.env.locus`, any Compose override file (`compose.override.yml`, `compose.override.yaml`, `docker-compose.override.yml`, or `docker-compose.override.yaml`) if there is one, and the file of certificates that `CYFR_CERTIFICATE_ROOTS` names. If `docker-compose.yml`, `Caddyfile`, `.env.locus`, or the override file is a link, the backup keeps the file it points to: a restore writes through a link that is already there and leaves the link in place, or creates a plain file if there is none.

**A backup restores the release it was made on, not a newer one.** A restore puts your CYFR back as it was, on the release the backup was made on. To go to a newer release, use [`cyfr update`](#updating).

A database without its keys opens no credential, so the two always go together. Anyone who has a backup has your CYFR, its keys, and its local settings: keep backups private, as you keep CYFR, and keep one on another machine too. No command removes a backup: delete the old ones yourself.

**Is a backup lost or stolen?** Run `cyfr access link rotate`: until then, anyone who has it can pose as your CYFR at its [private link](#reaching-it-from-other-devices). That protects nothing else in the backup: revoke its credentials at the services that gave them to you.

```bash
cyfr restore                       # lists the backups
cyfr restore 20261016T120000Z      # restores one
```

A restore replaces all that CYFR holds now, on the release the backup was made on. It needs free space on the disk holding CYFR's folder for the backup's size plus about 5%, and checks a copy of the backup before it replaces anything. If CYFR's folder holds a `Caddyfile`, `.env.locus`, or Compose override that the backup lacks, move that file aside first or the restore is refused (restoring the same folder from an update's backup removes an unchanged release `Caddyfile` that the update added when there was none). At a terminal it asks you to type the name of CYFR's folder first. If `cyfr up` says a restore was interrupted, run the same `cyfr restore` command again. After a restore, nothing runs for anyone by itself:

- everyone has to sign in again, and shares and **Always allow** answers are gone. Each device waits until its person confirms it with their passkey;
- credentials, connected chats and scripts, schedules, webhooks and feeds are suspended until each person presses **Use again** for their own under **Settings → Security**;
- someone you removed after the backup was made can sign in again. Remove them again;
- a program's sign-in works as it did when the backup was made.

**A damaged database.** Restore a backup over it in the same way. The damaged files are not deleted: they are moved to `data/home.damaged-<UTC time>`. With a damaged database CYFR cannot tell whether another server still uses it, so `cyfr restore` asks you whether to restore over it. Without a terminal, `--force` says yes. A restore is refused if another process on this machine has the database open.

**On a new machine.** Install `cyfr`, run `cyfr up`, copy the backup into `backups/` in CYFR's folder, and run `cyfr restore` with its name. You can also restore into a folder that holds no CYFR: give the backup's full path. That is refused if this computer already has a CYFR in another folder. A restore always starts this folder's own containers, never those of the CYFR the backup was made of. Keep CYFR off on the old machine: while both run, they take the [private link](#reaching-it-from-other-devices) from each other. For a tailnet address, run `cyfr access browser tailnet` afterwards.

### Updating

```bash
cyfr update
```

It updates the `cyfr` command to the newest release, then your CYFR to the same one. It shows what changes and asks. `--yes` does not ask, and without a terminal it changes nothing unless you give it. A `docker-compose.yml` or a `Caddyfile` you have edited is asked about even with `--yes`, and without a terminal the update is refused. It verifies the release's signature, pulls the images while CYFR still runs, stops CYFR, makes a backup and starts the new release. `--version <version>` chooses a release.

At the switch, `cyfr update` removes settings declared by the old release's verified `.env.example` and omitted by the new one. It lists the names it removes and keeps the original `.env` in the backup. If you save `.env` during the update, nothing is switched and CYFR starts again as it was; run `cyfr update` again. Use the old release's `cyfr` to restore a backup with settings the new release does not know. An unknown `CYFR_*` name with no verified retirement still causes a refusal.

`docker-compose.yml` and `Caddyfile` are replaced by the release's; yours are in the backup. If the new release does not start, the command says how to restore the backup.

**If the new release cannot use your CYFR's database,** `cyfr update` says so and refuses before anything stops. Nothing in your CYFR has changed, and it can stay on its release: you do not have to do anything. Starting over on the new one deletes everything in your CYFR, including invited members' private threads and files. Before you start over:

- While CYFR runs, everyone can download their own files, on their **Files** page. Threads cannot be downloaded.
- If you might want to go back, run `cyfr backup`, then move `backups/` out of CYFR's folder: everything in that folder is deleted. A backup restores the release it was made on, not a newer one.

### Uninstalling

```bash
cyfr uninstall
```

It shows what it removes and what it leaves, and asks once. It stops CYFR and removes its containers and networks, its images if no other container uses them, and `cyfr` itself, with the line that the install script added to your shell file. A `cyfr` that a system package installed, or that lies in CYFR's folder, stays. CYFR's folder stays, with your data and backups, and so do CYFR's Docker volumes. A CYFR app on this computer stays too, with its data and key. The last lines name each, and how to remove it.

## Hosting many CYFRs

`cyfr-hostd` runs many CYFRs on one machine. Each has an address, a process, users and folders of its own. A request for its name wakes it, and it is closed again when it is idle. `cyfr-hostd` reads nothing of what is in them. It is Fair Source ([License](#license)), and it is a service of the machine's own, apart from `cyfr`: `cyfr up --enterprise` sets nothing up and says so.

It comes in the image `ghcr.io/cyfrworks/cyfr-enterprise`, with the programs of a CYFR beside it. It runs as root, on Linux with cgroup v2, in a control group it may share out. `cyfr-hostd serve --help` lists every option with its default.

| Option of `cyfr-hostd serve` | What it sets |
|---|---|
| `--directory https://cyfr.run` | The account service. Required |
| `--root` | Where everything is kept. `/var/lib/cyfr-hostd` |
| `--mode` | `behind-proxy`: your proxy on the same machine has the certificates, and forwards to `127.0.0.1:4001` with the `Host` it got. `terminate`: `cyfr-hostd` ends HTTPS itself, on port 443, with a certificate it gets for each name or with yours |
| `--prism /usr/share/cyfr/prism`, `--seed /usr/share/cyfr/seed` | What each CYFR serves and begins with, from the image. Without them it serves no screen and begins with nothing |
| `--locus <host>` | Where the machine's one Locus is, which every CYFR on it runs its reagents, builds and programs in. Without it none runs any |
| `--locus-dir <folder>` | The folder that Locus and the CYFRs share. `locus` in `--root` |
| `--replica-bucket`, `--replica-region`, `--replica-credentials` | An S3 bucket to keep a CYFR in as well, once `home replicate` says which. The last is a file only root reads, with a line `AWS_ACCESS_KEY_ID=...` and a line `AWS_SECRET_ACCESS_KEY=...`. For an S3 storage that is not AWS, add `--replica-endpoint https://...` |
| `--most-open`, `--quiet`, `--home-memory` | How many are open at once (100), how long one is idle before it is closed (10 minutes), and the memory of each in MiB (2048) |

**The machine's Locus.** `cyfr-hostd` does not run it: you do, with Docker Compose, from the files that the image has in `/usr/local/share/cyfr/locus`. Start `cyfr-hostd serve --locus 172.16.241.3` first, which makes the folder, then start the Locus as the head of `locus.compose.yml` there says. One Locus serves every CYFR of the machine, each by a credential that is made as it opens and taken away as it closes. What one CYFR runs, builds and keeps there no other can see, change or end. They share its memory and its processors.

The commands, on the same machine as root. If you gave `serve` a `--root`, give each of them the same one: without it they look in `/var/lib/cyfr-hostd`.

| Command | Does |
|---|---|
| `cyfr-hostd home create --address https://acme.example.com` | Makes a CYFR, and prints its id and its setup link once |
| `cyfr-hostd home setup-link <id or name>` | Makes a new setup link. Anyone who opens it becomes an administrator of that CYFR |
| `cyfr-hostd home list` | Lists each CYFR with its state, its size and when it wakes next |
| `cyfr-hostd home open`, `cyfr-hostd home close` | Opens one, or closes it until it is asked for or due |
| `cyfr-hostd home replicate <id or name>` | Keeps one in the bucket as well, from now on. It closes once, and the command answers when all of it is there |
| `cyfr-hostd home remove <id or name>` | Deletes one and all it holds, in the bucket too |
| `cyfr-hostd node status`, `cyfr-hostd node stop` | Shows the state of the machine, or closes every CYFR and ends |

**Keeping a CYFR in a bucket.** What it saves is there about a second later. Anyone who can read the bucket can read that CYFR, all but its credentials, so give it a bucket and a key of its own. A CYFR that cannot reach the bucket for 15 seconds closes, and opens again once it can. The bucket is no backup: what is deleted in the CYFR is deleted there within about eight days.

**Backing the machine up.** Stop it first. Then copy every path that `cyfr-hostd node parts` prints, with the folders they are in and with owners and modes as they are. In the parentheses the steps stop at the first that fails:

```bash
root=/var/lib/cyfr-hostd    # or your own --root
(
set -euo pipefail
cyfr-hostd node stop --root "$root"
mkdir -m 700 /backup
cyfr-hostd node parts --root "$root" --null | xargs -0 cp -a --parents -t /backup
)
```

**A CYFR that came here from another machine since the backup is not in it,** and the steps below delete it. If the machine still works, look at `cyfr-hostd home list` first, and move such a one away with `cyfr-hostd home transfer`. That is finished only when `cyfr-hostd transfer list` says `done`: do not begin the restore before then.

To restore, on the same machine or on a new one that has the same `--root`. This works after a crash too, and if `hostd.db` is damaged or gone. A new machine has nothing to stop or to delete, so leave the lines with `node stop` and `node parts` out there:

```bash
root=/var/lib/cyfr-hostd    # or your own --root
whose=()    # your answer, if the steps stop and ask whose a folder is
stays=
(
set -euo pipefail
cd /backup
cyfr-hostd node stop --root "$root"
stays=$(cyfr-hostd node parts --root "$root" --on-disk --stays "${whose[@]}")    # of CYFRs on other machines
cyfr-hostd node parts --root "$root" --on-disk --null "${whose[@]}" | xargs -0 rm -rf --    # what is here now
tar -cS --numeric-owner --anchored --no-wildcards -X <(sed 's|^/||' <<<"$stays") -- * | tar -x -p --numeric-owner -C /
)
```

**If the steps stop and ask whose a folder is,** nothing has been deleted or put back yet. Programs of a CYFR on another machine can keep files on this one. If `hostd.db` is damaged or gone, or is from a backup itself, nothing here says whose such files are, and `cyfr-hostd` names each folder with the id of its CYFR. Look for that id in `cyfr-hostd home list` on your other machines:

- **Another machine lists it,** and not as `standby`, `moving` or `removed`: it belongs to that machine. Its folder stays as it is, and the backup is not put over it.
- **No other machine lists it,** or you have no other: it belongs to this one. Its folder is deleted, and what the backup has of it comes back.

If one of your machines does not answer, wait until it does: the CYFR may be on it. Then write the answer into `whose`, for example `whose=(--ours abcdefghijklmnop,bcdefghijklmnopq --theirs cdefghijklmnopqr)`, and run the steps again.

Go on only when the steps have ended without an error:

```bash
cyfr-hostd serve --root "$root" ...    # the rest as before
cyfr-hostd node list --root "$root"    # the other machines, if there are any
cyfr-hostd node unbar --root "$root"
```

`cyfr-hostd` notices by itself that its database was restored, and says so. Nobody can open a CYFR of it before `node unbar`, which declares the restore, with the effects described [above](#backup-and-restore). So nothing that was revoked since the backup can be used again. If you keep CYFRs in a bucket, `node unbar` asks the bucket first which machine each one is on by now, and has to reach it. One that went to another machine since the backup does not open here, and `node unbar` names it. `cyfr-hostd transfer list` then says whether that machine has it. If it does not, for example because you restored both, or if that machine is gone for good, `cyfr-hostd transfer abandon` lets it open here again. It asks for the name first if the other machine does not answer, since that machine may still be fine: the CYFR stays closed there from then on. If the CYFR is there and only the rest of it is left here, type `cyfr-hostd node trust` on the other machine: it then says that it has the CYFR, and the rest here is deleted. Leave `hostd.run` in `--root` out of your backups: `cyfr-hostd` notices a restore by it.

Other machines are not trusted before `node unbar` either. If you have stopped trusting one since the backup, type `cyfr-hostd node untrust` with its id first: `node unbar` trusts all the others again. Then start `cyfr-hostd` once more.

**A snapshot of the whole volume** works too, if the machine is stopped while you make it. It has `hostd.run` in it, so `cyfr-hostd` cannot notice the restore. After you restore the volume, delete that file before `cyfr-hostd` starts, and continue from `serve` above:

```bash
rm /var/lib/cyfr-hostd/hostd.run    # or where your --root is
```

If the files of one CYFR are lost and it is kept in a bucket, `cyfr-hostd node unbar` opens it from the bucket, as long as its `teller` folder is there. That is the state it was in, except for the last seconds, so nobody has to sign in again. If the bucket was restored too, type `cyfr-hostd node bar <id or name>` and then `cyfr-hostd node unbar <id or name>` once it has opened: that signs everybody out. Without a bucket its restore cannot be declared, and no new CYFR is made on the machine while it waits. `cyfr-hostd home remove <id or name>` removes it, and the others keep running. If another machine stands by for it, have that one take it over first (`cyfr-hostd standby takeover`), then type `cyfr-hostd standby clear` and `home remove` here. If it was on its way to another machine, `cyfr-hostd transfer abandon` comes first.

A CYFR that is kept in a bucket too belongs to the machine it was on, which the bucket knows by `node.key` in `--root`. Restore it there, with that file still in place. On a machine with another key it does not open.

To restore one CYFR while the others keep running, run `cyfr-hostd node bar <id or name>`, put its own folders back and not the database, then run `cyfr-hostd node unbar <id or name>`.

## The repository

| Folder | What is in it |
|---|---|
| `crates/` | CYFR itself, in Rust: `cyfrd` puts it together, `sanctum` decides who may do what, `teller` keeps the keys, `opus` runs things, `aqua` is the assistant, `compendium` the reagents, `canvas` the canvas, `emissary` the outside protocols, `arca` the storage and `prima` what they share |
| `apps/codex/` | The `cyfr` command and the service of the private link, in Go |
| `apps/locus/` | Locus: its keeper in Go, and the runner of reagents in Rust |
| `apps/prism/` | The CYFR app for macOS, Windows and Linux, in Rust. The code calls the app and the pages Prism |
| `web/prism/`, `web/account/` | CYFR's pages in the browser and the app, and the account pages |
| `contracts/`, `wit/` | What the parts say to each other, written once, and what CYFR offers a reagent |
| `seed/` | What ships with CYFR: reagents, a scroll, and what Aqua is told. The tinctures in it, a kind of entry that is a page, are for tests: CYFR shows none |
| `enterprise/` | The hosting daemon. Fair Source |
| `scripts/`, `tests/` | The checks, the release, and the proofs on real containers |
| `architecture/` | How CYFR is built, and why |

| Document | For |
|---|---|
| [The reagent guide](seed/entries/local/s/cyfr/1.2.9/skills/builder/references/reagent-guide.md) | Building a reagent |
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
