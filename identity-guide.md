# Identity and Recovery

How a person has one `@name` for every CYFR they use, and the account behind it: their identifier, the keys their devices keep and their recovery code; how a CYFR admits them; what each loss costs and how they come back. The account itself lives at an account service, cyfr.run unless the operator names another, and is changed on its account pages or from a device: a CYFR's setup link or an invitation link, opened in a browser, and **Get your @name** on the box's screen or in the CYFR app make one, and `/account/add` adds a device to it. No CYFR holds any of its keys: **Settings → Account** shows the name and identifier that CYFR knows you by, **Settings → Devices** lists your account's keys and your sessions at that CYFR, and the devices guide ([devices-guide.md](devices-guide.md)) covers devices and confirming changes.

---

## Your Account

You have one account, and every CYFR you use admits that same account:

- **Your @name** (`@mira`) is how people find you: an administrator or someone in a shared thread adds you by it, and it is your personal namespace for what you publish. It is 1 to 39 lowercase letters and digits joined by single hyphens, it is yours for life, and nobody else can take it. It is never released and never changes: someone who wants another gets a new one, with an account of its own.
- **Your identifier** (`per_…`) is the hash of the first entry of your account's log, and never changes. **Settings → Account** shows it; no other page asks for it.
- **Your keys** are the passkeys your phones and computers keep for you and the keys your devices hold under their own PIN or passphrase, or in the CYFR app on a Mac or Windows under that computer's own key store. They live only there: no CYFR holds a key of yours, and the account service holds only their public halves.
- **Your recovery code** holds one more key, which replaces any of the others. You keep it, apart from your devices.

The account service keeps your account's log: every change to its keys, in one order, each signed by a key the log already lists. The log is public. A key in it carries no name or address; a passkey added from the account pages also names its maker when your browser reports one, such as Apple Passwords or a YubiKey model, so a CYFR can show which passkey is which. It serves the account pages, where your passkeys live, and answers your name with your identifier. It stores nothing else: no address of any CYFR you use, no email, no session and no list of where you sign in. Each CYFR reads your keys there and decides for itself whether to let you in.

### The account pages

The account service serves these pages, `https://cyfr.run/account/…` unless your CYFR names another. The box's screen and the CYFR app also get you one ([Getting Your @name](#getting-your-name)), and add themselves to an account through `/account/add` ([devices-guide.md](devices-guide.md)):

| Page | What you do there |
|---|---|
| `/account/new` | Get your `@name`, with your recovery code and your first passkey |
| `/account/sign` | Sign in to a CYFR, or confirm a change there, with your passkey; a CYFR sends you here |
| `/account/add` | Add a device to your account, from the code the device shows |
| `/account/devices` | See the passkeys and devices on your account, and remove one |
| `/account/recover` | With your recovery code: go on to the CYFR that sent you with a new passkey, or, opened by itself, add a passkey, remove a key, add another recovery code, or replace everything |

A CYFR sends your browser to `/account/sign` and `/account/new` with its request in the address's fragment, which no server receives, and they send you back only to the CYFR that asked. For a sign-in or a confirmation the page tells the account service nothing: it never learns where you sign in. Your browser keeps the pages from your first visit, so they still open while the account service cannot be reached (see [When the Account Service Cannot Be Reached](#when-the-account-service-cannot-be-reached)).

### Which account service

A CYFR sends its people to one account service, the one `CYFR_DIRECTORY_URL` names, `https://cyfr.run` unless the operator names another, and reads every account it admits there. An account lives at one account service, and signs in at the CYFRs that use that one.

No CYFR keeps accounts itself: every account lives at an account service outside the CYFRs that admit it, cyfr.run or a registry its operator runs at an address of their own, and a CYFR reads accounts there and serves none. That registry program is not published for operators yet, so a CYFR with no internet, or a household that wants no outside service, cannot be set up today: a CYFR admits its first person with their account. Closing an account for good is the account service operator's act: every CYFR that admitted it then ends its sessions and devices, and its name stays reserved.

The account service is trusted to keep each log in one order and to answer honestly. Signatures stop it forging a change, but a dishonest service could withhold a change or keep answering an old log as current, and nothing detects that.

### Updating a CYFR

`cyfr update` removes from `.env` each setting the release the CYFR leaves shipped in its `.env.example` that the new release's `.env.example` does not declare, and names them; a setting still holding the old `.env.example`'s value takes the new one's where it changed, and is named with it. A `CYFR_` setting added to `.env` by hand that the new release does not read refuses the boot, which names it: remove it.

---

## Getting Your @name

### In a browser

A CYFR's setup link and its invitation links offer **Get your @name** beside **Sign in with your @name**. It opens `/account/new`, carrying that CYFR's sign-in request:

1. **What should we call you?** Type your name after the `@`, and accept the terms when the account service names them. **That's me** checks the name there and says when it is taken, then makes your passkey: you are asked where to keep it. A browser that cannot make a usable passkey stops here, before you have saved anything, and says so.
2. **Your recovery code.** The page draws your recovery secret in the browser and shows your code: one line, `CYFR-` followed by fourteen groups of eight letters and digits. It spells your identifier and your recovery secret, with a check that catches a typo. **Copy** it into your password manager, or **Print** it.
3. **I saved it** sends everything: the page registers your account, adds the passkey to it and claims your name. Nothing is sent before it.
4. **Open your CYFR** asks for your passkey once more, and takes you back to the CYFR that sent you, signed in.

A tab closed before **I saved it** sent nothing and kept nothing; the passkey it made stays in your passkey manager on no account, and you can remove it there. One closed after it keeps what it signed in this browser for 24 hours: open the page again, and **Finish getting your @name** asks for the recovery code you saved and goes on from where it stopped, without making anything twice. If someone took your name a moment before, the page says so, says that your recovery code still works, and asks for another name; if the terms changed meanwhile, it asks you to accept them again. Your account and your code never depend on the name.

Your recovery code never passes through an address, a server or the browser's storage; the page holds it in memory until it is done and drops it.

### On a box or in the CYFR app

A CYFR box with its own screen makes your account at setup: **Get your @name** takes the name you want and the terms, then a PIN (or the passphrase it shows), and shows your recovery code as a QR code to scan or print; **I saved it** makes the account with the box as its first device, and **Open CYFR** opens it. The CYFR app makes one the same way, before it connects to any CYFR, with the computer as its first device; on a Mac, and on Windows with Windows Hello, it asks for no PIN ([devices-guide.md](devices-guide.md#the-cyfr-app)). It makes no passkey: a browser that wants one asks, and the app approves it ([below](#signing-in-at-a-cyfr)).

---

## Your Recovery Code

The code is everything a recovery needs: your identifier and a secret that is a key of your account. Use it at `/account/recover`. Type it, and the page shows the passkeys and devices on your account, a passkey by its maker and the day it was added ("Apple Passwords passkey, added 8 Nov 2026") and a device by its code and that day, two that would read alike each with its code, and offers:

- **Add a passkey**: your browser makes a new passkey on your account, shown as your name, and the page says it is added.
- **Remove** next to any passkey or device: it stops signing for you.
- **Add another recovery code**: a new code, shown and saved before it is added. Either code then works alone. Only a recovery code adds another.
- **Replace everything**: removes every passkey, device and recovery code from your account and gives you one new code, shown and saved before anything is sent. Then add a passkey on the same page.

Opened on the way to a CYFR, the page goes there instead ([Signing In at a CYFR](#signing-in-at-a-cyfr)).

Each change is signed in the page by the key your code holds and sent to the account service; one whose answer is lost is sent again unchanged, and lands once. The code stays in page memory and is dropped when the page closes.

### Every copy is a key

Anyone holding a copy of your recovery code can do everything above, at once and without asking you: the account service cannot tell your copy from theirs. A code you lose stays valid until you replace everything with a code you still hold. Keep it as you would keep the deed to something, apart from your devices, and add a second code before you rely on one.

---

## Signing In at a CYFR

**Sign in with your @name** on a CYFR's sign-in page sends your browser to `/account/sign`, which says "Sign in to" that CYFR's address, or "Sign in to your CYFR" where that is its [private address](devices-guide.md#when-cyfrs-address-changes). Wherever the page says what is asked, it names under it the CYFR that asks, where your answer goes: close the page if you did not expect that address. Your passkey signs that CYFR's request, and the browser returns there; the CYFR checks the signature against your account's keys, asks its own allowlist, and signs you in. The request is that CYFR's own, bound to the browser that asked, used once, and gone after five minutes: a page whose request has run out, while a prompt waited too, says so and sends nothing, and **Start again**, which names that CYFR, takes you back to its sign-in page. The box's screen and the CYFR app sign in the same way on their own, with their own key ([devices-guide.md](devices-guide.md)).

The CYFR app is signed in once, for every CYFR in it. For your passkey its window shows `/account/add`, which asks for the passkey as it opens, adds that computer's key to your account and ends; your recovery code is typed on the app's own page, and the app adds its key with it. No CYFR asks for a sign-in there, and none learns of the others. Opened in a browser, `/account/add` is the ordinary page, so a link sent to you signs no app in. Signing out of the app signs out of every CYFR in it ([devices-guide.md](devices-guide.md#the-cyfr-app)).

A browser that holds no passkey of yours, as one does when you made your account on a CYFR box, has two ways on, on the sign page from the start under "No passkey on this device?". **Use your recovery code** is one: type the code, and the page greets you by your name, or by your identifier when your account has none, and says what the CYFR asked. **Add a passkey** makes one in this browser, adds it to your account and takes you back to the CYFR signed in with it. For anything but a sign-in, such as a change to confirm, the page then says what it is and waits for you to press **Use your passkey**. **Create a passkey**, which a sign-in offers, is the other, where your account is signed in already in the CYFR app or on a CYFR box: it asks your `@name`, makes a passkey for that account in this browser and returns it to the CYFR, which shows its code. On your box's screen, or in the CYFR app, **Settings → Devices** shows "A browser asks to add a passkey" with that code: check it is the same, press **Approve**, and confirm as that device asks; its key adds the passkey to your account. Then sign in again in the browser with the new passkey. With neither a box nor the CYFR app signed in to your account, use the recovery code instead. A passkey nobody approves adds nothing and is forgotten after five minutes; signing in with it before then is refused, saying it waits for approval.

A sign-in with a passkey lasts until you sign out, until it goes unused for the CYFR's `session_ttl_hours` (30 days unless its administrator changed it), or until about 30 days after you signed in, however much you use it, whichever comes first.

Each CYFR decides who it admits:

- **Its setup** admits its first person, who administers it, through the setup link or the box's own screen, and the link then opens nothing. The host of a hosted CYFR can issue a new one at any time: it admits whoever signs in through it, once, as one more administrator.
- **An invitation** admits whoever redeems it, once (below).
- **Its switch**, **Anyone with this CYFR's link can join** under **Settings → People**, admits anyone with its link while it is on. Nobody asks to be let in, and a block always wins.

Your first sign-in at a CYFR makes you a person there, with an athanor of your own. Your passkeys and devices sign you in at every CYFR that admits you, and you register nothing at each one.

### Your @name at a CYFR

A CYFR records your name once the account service confirms the name is your account's: at a sign-in, it asks the account service which name your identifier holds, so your first sign-in there names you; when you get your `@name` from an invitation link and keep the name it offered; or when you type it under **Settings → Account → Finish getting your @name**, which is the way back when the account service could not be reached at sign-in. Until then that CYFR has no name for you.

### Confirming a change

A change that needs a fresh confirmation, such as making an API key, is confirmed by a key of your account: **Confirm with a passkey** opens `/account/sign` in a new tab, which says "Confirm a change to your CYFR", and your passkey signs that one request; a device of yours confirms on its own page. A sign-in, however recent, confirms nothing. The [devices guide](devices-guide.md#fresh-confirmation) lists what needs one.

### Joining by an invitation link

An invitation link admits someone to a CYFR without opening it to everyone. The platform administrator creates one under **Settings → People**, **Invite someone** (**Create link**); anyone in a shared thread creates one that also seats the newcomer there, from the thread's header. With an @name typed, only that person can use it; left empty, the first person to open it gets in. The link is this CYFR's link with `/invite#<code>` for the CYFR app, and `<browser address>/invite#<code>` for a browser or a phone, which the CYFR app takes too, one code for both; it is shown once with its QR code, works once, expires after seven days, and the CYFR keeps only the code's hash.

The page names who invited you, to which thread, and whom it is for. **Sign in with your @name** signs you in with the one you have; **Get your @name** gets you one first, with the name it is for filled in. Either redeems the invitation: it makes you a person there, with your own athanor, if you are not one yet, seats you in the thread, and lets your identifier in from then on, so you sign in later without the link; you land in that thread, in a browser as in the CYFR app, where you sit in it; its administrator can remove you under **Settings → People**. An invitation for an @name asks the account service, as it is used, which account holds that name, and admits only that one: another account reads "This invitation is for @ada, and you are signed in as @ben.", an @name nobody has yet reads that you get it first, and an account service that does not answer reads that the CYFR could not check you; each leaves the invitation unspent. A link that names no thread, opened in a browser by someone already on the CYFR, is not used up: it stays pending for the person it was meant for. A block always wins: an account the CYFR blocks is refused, and the invitation stays unspent. A chat that filled before the link was used reads "This chat is full. Ask whoever invited you.", and the invitation stays unspent.

A link that has expired, been used or been revoked, whose issuer has since left the thread or been denied, or that was made before the CYFR was restored from a backup, says "This invitation can no longer be used."

- **Everyone in a shared thread is equal**: each may add and remove people, the one who made it too.
- **Leaving a shared thread**, or being removed from it, ends that seat and nothing else. Your athanor there and its sessions and devices are untouched.
- **A new browser or device** starts with no saved addresses: you open each CYFR by its address or an invitation, and sign in there with the same account.

---

## When the Account Service Cannot Be Reached

A CYFR reads your account's keys again once `identity_freshness_seconds` (five minutes by default) have passed since it last read them, and at once for a key it has not seen on your account before, so a passkey or device you just added signs in straight away. Removing a key reaches each CYFR at its next read: within that bound it ends there every session, certificate and pending confirmation the key signed for, and replacing everything ends all of yours.

When the account service cannot be reached past that bound, what a CYFR does follows its browser address (`CYFR_BROWSER`):

- **A CYFR at a domain**, through Caddy or your own proxy, pauses your protected work there, with a sentence saying so, and a new sign-in waits, until the account service answers again.
- **A CYFR with no browser address or a tailnet one** keeps admitting the people it holds on the keys it last read, and reads them again the next time the account service answers, so a key removed meanwhile keeps working there until then. A device signs in as always. A browser signs in only if it opened the account pages before, since it keeps them from that visit. An account that CYFR never read is refused until the service answers.

---

## When a CYFR Is Restored from a Backup

Putting a backup back is the operator's `cyfr restore`, which declares it, and the CYFR retires the authority the backup carried before it admits anything. No CYFR holds a key of yours, so your passkeys and devices still sign you in. When you next open it:

- **You sign in again.** Every session there ended.
- **Your devices connect again.** Every device connected there when the backup was made was suspended and its certificate revoked, and one added since is not known there. Each comes back at its next unlock, with the same key and the same PIN or passphrase, as long as that CYFR admits your account. A CYFR app that reached that CYFR by its link when the backup was made comes back the same way by itself; one installed since is allowed under Devices first ([The Link](devices-guide.md#the-link)).
- **Re-enable your API keys and webhooks** from the restore checklist on your pages, each under a fresh confirmation.
- **People blocked or removed after this backup are in again. Look through People.** The CYFR admits whom the backup admitted, and its administrator's restore checklist says so once, until they put it away.
- **Answer again, and rotate.** Every answer of always was dropped, so CYFR asks again at each guarded call, and every stored credential needs rotating where it came from and entering again, since the backup's copy may be known. The restore revokes every key you shared: share it again once you have rotated it. Every invitation link still open was revoked. A run open at the backup ended uncertain and is never resumed; start it again.
- **Your programs come back signed in.** A program's sign-in lives in its kept folder, which the backup holds and the restore puts back as it was, so it works again, also one you signed out of after the backup. Where the backup's copy may be known, sign the program out at its provider, press **Reset folder** on it, and sign it in again.

---

## Your Saved Addresses Are Your Device's

The address of each CYFR you use, saved as a tab, a bookmark, a command line's context or the CYFR app's last connection, belongs to the device that saved it. No CYFR and no account service stores, synchronizes or backs up your list, and a new browser starts with none. Saving an address grants no access, and forgetting one revokes nothing: you add each address again from a device that still holds it, from your bookmarks or from an invitation, and sign in at each CYFR with your account.

---

## What Each Loss Costs

| You lost | What still works | How you come back |
|---|---|---|
| A passkey, or the phone or computer that kept it | Your other passkeys, your devices and your recovery code | Remove it at `/account/devices` with another passkey, or at `/account/recover` with your recovery code, and add a new passkey at `/account/recover`. A passkey your platform synced to your other phones and computers is still there. Until you remove it, whoever unlocks the phone or computer that keeps it signs in as you. |
| A device | Your passkeys, your other devices and your recovery code | Remove its key at `/account/devices` or `/account/recover`: until then it signs, at every CYFR that admits you, for whoever knows its PIN or passphrase. |
| Every passkey and device | Your account and your name, through your recovery code | At `/account/recover`: add a passkey, and remove the lost keys. |
| A recovery code, with another one | Everything | Add a new code with the one you hold. The lost code stays valid until you replace everything with a code you hold: until then, whoever finds it can take your account. |
| Your only recovery code | Your passkeys and devices | Nothing adds a code without one. Your account stands on its passkeys and devices alone: keep more than one, on more than one machine. |
| A CYFR you use | Your account, your name and every other CYFR | Your account was never there. The CYFR's own data comes back only from its backup; a CYFR made anew admits you again by its setup or an invitation, with a new athanor. |
| The account service, for good | A local or tailnet CYFR's work, on the keys it last read | No key can be added, removed or recovered, and a public CYFR pauses your work. Make a new account at another account service, and be admitted again by each CYFR. |
| Every passkey, every device and every recovery code at once | Nothing of the account | Start again as a new person, with a new name: a new account, admitted again by each CYFR. |
