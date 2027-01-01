# Unlocking pass-sandbox from a browser

Status: proposal. Nothing described under "Design" exists yet.

Goal: when an agent needs a secret and the passphrase cache is cold, the user
approves it from any browser with a passkey, and the agent's command carries on.
The gpg passphrase is never typed into, sent to, or shown by a web page.

## 1. How unlocking works today

Every entry is a file encrypted to one gpg key. That key's private half is
protected by **the gpg passphrase**. Each launch directory (a *scope*) has its
own `gpg-agent` and its own copies of the entries granted to it, but the key and
passphrase are the same in every scope.

Two separate questions are asked before an agent gets a secret:

| Question | Answered by | Name here |
|---|---|---|
| *Can* the Mac decrypt it? | the passphrase, cached by gpg-agent for 1 h idle, 24 h at most | cold / warm |
| *May* this command have it? | the user, once per command | approval |

- **Warm cache:** the gate asks Allow/Deny, in the chat when a browser is
  listening. This is an approval only; no passphrase is involved.
- **Cold cache, no browser:** the passphrase dialog on the Mac answers both.
- **Cold cache, browser listening:** the read fails. The chat shows an
  `ssh … pass-sandbox unlock ENTRY -t 900` command; the agent has to retry.
- **Cold signing** (`git commit`): always a dialog on the Mac. A remote user
  cannot answer it.

Two properties matter for what follows:

1. **Warming is not per entry.** Measured with GnuPG 2.4.8: after one entry is
   decrypted with the passphrase, other entries *and the signing key* work
   without it. `unlock ENTRY -t 900` makes reads of one entry silent, but it
   also leaves the whole scope warm, where a chat "Allow" is enough.
2. **The gate is the only judge.** It is installed from the Nix store, its files
   are denied to every sandbox, and it reads who is asking from the kernel.

## 2. What we want

- **R1** The passphrase never reaches a browser, a phone or the chat daemon.
- **R2** The Mac's disk alone cannot unlock anything; an enrolled device is needed.
- **R3** One unlock opens one entry for one scope, and nothing else.
- **R4** The chat page cannot perform an unlock, even if it is modified.
- **R5** Any modern browser, on any system, with any passkey provider.
- **R6** The user stays in the chat and the agent's command resumes by itself.
- **R7** SSH and the Mac's own dialog keep working, and are the recovery path.

## 3. Design in one page

An enrolled device holds two things. The Mac holds the third:

| Piece | Where it lives | What it is for |
|---|---|---|
| **Passkey** | the user's passkey provider | proves the user approved *this* request |
| **Device key**, 32 random bytes | that browser's storage, for the unlock site only | opens the sealed passphrase |
| **Sealed passphrase** | the gate's private directory | useless without the device key |

```
 agent ──read──▶ gate ──cold──▶ chat shows a card from unlock.bitmunge.com
   ▲              ▲                         │ user taps Unlock
   │              │                         ▼
   │              └── signature + device key ── browser + passkey provider
   │              │
   └──the secret──┘  gate checks, opens the passphrase, decrypts one entry,
                     forgets the passphrase
```

The passphrase a user may type on the phone is the *passkey provider's* own. It
stays on the phone and is unrelated to the gpg passphrase.

## 4. The unlock, step by step

This is the security-critical part. "Gate" means `pass-sandbox-gate`.

1. **Ask.** An approved command reads entry E. The gate checks that E is granted
   to the scope and finds the cache cold.
2. **Hold.** The gate records a pending request and keeps the command waiting
   instead of failing it. The record holds the entry, a hash of its ciphertext,
   the scope and the command, all read by the gate itself.
3. **Show.** The chat gets a prompt id and embeds
   `https://unlock.bitmunge.com/r/<id>`. That page asks the gate what the
   request is. Nothing displayed comes from the chat.
4. **Challenge.** On tap, the gate issues a random 32-byte challenge, valid once,
   for 2 minutes, for this request and this device.
5. **Sign.** The browser asks for the passkey with user verification required.
6. **Submit.** The page sends the signature, the current device key and a freshly
   generated next device key.
7. **Verify.** The gate checks, in order, and stops at the first failure:
   1. the challenge exists, is unused and unexpired; it is consumed now
   2. the request is still waiting and its command is still alive
   3. type is `webauthn.get` and the origin is exactly the unlock origin
   4. if the browser reports an embedding page, it is the chat origin
   5. the relying-party hash is the unlock host's
   6. user presence and user verification are both set
   7. the signature verifies against the enrolled public key
   8. the signature counter moved forward, if the provider uses one
8. **Open.** The device key decrypts the sealed passphrase, in gate memory only.
9. **Decrypt one entry.** The gate runs gpg with the passphrase on a dedicated
   file descriptor (`--pinentry-mode loopback --passphrase-fd`), never in
   arguments, environment or a file. The ciphertext must match the recorded hash.
10. **Go cold again.** The gate clears gpg-agent's cached passphrase
    (`CLEAR_PASSPHRASE`) before serving any other request in that scope, and
    drops its own copy. If clearing fails, it restarts that agent.
11. **Re-seal.** The passphrase is sealed under the next device key and written
    atomically (section 6).
12. **Answer.** The waiting command gets the secret. The card says "Unlocked".

### What an unlock grants

- The gate keeps **E's decrypted content**, not the passphrase, in memory for
  15 minutes and serves reads of E in that scope without asking again. This
  matches `unlock E -t 900` from the command line.
- Another entry, another directory, or a commit signature is a new request.
- The window ends early on `lock`, `gpg lock`, `clear`, a change to the entry,
  or a gate restart.
- An entry that is *not granted* to the directory never reaches this flow.
  Granting still needs `pass-sandbox unlock` on the Mac or over SSH.

If the gate finds the cache already warm (the user unlocked on the Mac), today's
Allow/Deny applies unchanged and this flow is not used.

### Signing commits

The same flow with one difference: it covers **one signature, with no window**.
The request shows the commit's subject, tree and parent, taken from the bytes
being signed. The signing key's cache is cleared afterwards too.

### Refusal, timeout, and other ways out

- **Deny** in the chat or on the card ends the request.
- The request waits 1 hour, not the 5 minutes of warm prompts. The agent must
  allow as long in its own timeout.
- Unlocking over SSH or on the Mac releases the waiting command as well.
- If the last browser disconnects, the gate falls back to the Mac's dialog.

## 5. Enrolling a device

Enrolment decides who can unlock, so it starts and ends on the Mac.

1. On the Mac (or over SSH): `pass-sandbox web-unlock enrol "My phone"`. It
   refuses inside a sandbox, and prints a one-time code valid for 10 minutes.
2. In the browser: open `https://unlock.bitmunge.com/enrol` and type the code.
   The page creates the passkey and the device key, then signs a test challenge.
3. Both screens show the same six digits, derived from the new public key and a
   hash of the device key. The user confirms the match **on the Mac**.
4. The Mac asks for the gpg passphrase in its usual dialog. The gate proves it by
   a test decryption, seals it, and stores the device.

Each browser is enrolled separately and can be revoked separately:

```
pass-sandbox web-unlock list
pass-sandbox web-unlock revoke "My phone"
pass-sandbox web-unlock off            # removes every sealed passphrase
pass-sandbox web-unlock deny ENTRY     # this entry is never unlocked by browser
```

Changing the gpg passphrase, or `init --reset`, invalidates every enrolment.

Do not enrol a browser on the Mac that runs the gate: both halves would then sit
on one disk, which defeats R2.

## 6. Cryptography and storage

Stored under `~/.pass-sandbox/gate/web-unlock/` (0700), already denied to
sandboxes: one file per device with its name, credential id, public key, signature
counter, sealed passphrase, and timestamps.

- **Sealing:** AES-256-GCM. The key is HKDF-SHA256 over the device key with a
  random salt. The credential id, file version and a generation number are
  authenticated alongside, so a file cannot be swapped or altered unnoticed.
- **Rotation without lockout:** the browser saves the next key *before* sending
  it, and discards the old one only after the gate confirms. If the reply is
  lost, it holds both and offers both next time. The gate replaces its file with
  write, fsync, rename.
- **What rotation buys:** a device key copied earlier stops working. It does not
  help against someone who copied the device key *and* the matching sealed file.
- **Passkey algorithms:** ES256 and RS256, which together cover phones, security
  keys and Windows Hello. No attestation: the code and the six digits establish
  which device is being enrolled.
- **PRF:** Vanadium with Password Store returned none, so the design does not
  depend on it. Where a provider offers it, its output can be mixed into the
  sealing key, and the device key alone would no longer be enough.

Go cannot guarantee that secrets are erased from memory. The gate keeps them
briefly and never logs them, but a process able to read the gate's memory during
an unlock wins.

## 7. Browser independence

Only long-established web features are required: WebAuthn, IndexedDB and
`fetch`. There is no user-agent detection and no Android-specific path.

- **Any authenticator** is accepted: phone, password manager, security key,
  Touch ID, Windows Hello, or a phone scanned from a computer. What is required
  is user verification, not a particular kind of device.
- **Full page is the baseline.** "Unlock" can always open the unlock site and
  return to the chat. It works wherever passkeys do.
- **Embedded is an enhancement.** The frame is used when the browser allows
  passkeys in it and can see its stored device key. Otherwise the card becomes a
  link to the full page.
- **A synced passkey is not enough.** It may appear on a second device, but that
  device has no device key and must be enrolled.
- **Lost storage** (cleared site data, a private window, browser eviction) means
  enrolling again. The page requests persistent storage and explains this state
  rather than reporting a generic failure.

Measured: Vanadium with Password Store signs inside an embedded frame, and the
chat origin is refused use of the other site's passkey. Firefox, Safari, desktop
Chrome, and device-key storage inside the frame have not been tested.

## 8. Components and trust

| Component | Trusted with | If compromised |
|---|---|---|
| **Gate** (Nix store) | everything, as today | everything |
| **Unlock site** (Nix store, own process) | its page sees device keys | could mislead an approval, or keep a device key; has no sealed file |
| **Chat page and daemon** | the prompt id | can hide, cover or relabel the card; cannot sign |
| **Passkey provider** | the signing key | can sign; still needs the device key |

- The unlock site is a small separate program, so HTTP parsing stays out of the
  gate. It reaches the gate through its own socket, which offers only *describe*,
  *challenge*, *submit* and *enrol*, never the management operations.
- Its hostname is its relying-party id: `unlock.bitmunge.com`, **never**
  `bitmunge.com`, which every subdomain could use. It serves no
  `/.well-known/webauthn`, which would let other origins in.
- Its headers allow framing only by the chat origin, and only its own scripts.
- It is reachable on the tailnet only. Prompt ids are unguessable but not secret:
  knowing one reveals the entry name and command, and allows nothing.

### Prerequisite: the chat must not run from an editable checkout

Both chat daemons run from `~/nix/agente-86`, which agents launched in `~/nix`
can write. The daemons are **not sandboxed**, so an agent's edit runs with the
user's full rights at the next restart. That bypasses this design and today's
approvals alike. Before this ships:

- both daemons and their pages run from the Nix store
- development uses a second instance without approvals
- a rebuild is treated as what it is, the moment agent-written code becomes
  trusted: review the diff of `agente-86` and `flake` first

## 9. Threats

| Attacker | Outcome |
|---|---|
| Malicious agent in a sandbox | Can ask, with misleading reasons. Gets nothing without a passkey signature. Command, entry and directory shown are the gate's own. |
| Modified chat page | Can cover or relabel the card and trick the user into approving a real pending request. Cannot sign, and cannot learn the passphrase or device key. The full page removes the covering risk. |
| Someone on the tailnet | Can see a request if they have its id. Cannot sign. |
| Stolen Mac, powered off | The sealed passphrase does not open. |
| Stolen phone, locked | Protected by the phone's own encryption. Revoke it. |
| **Stolen phone, unlocked** | If the passkey provider still remembers its passphrase, one tap can approve a pending request. Revoke it. |
| Synced passkey account taken over | Can sign, but has no device key. |
| Old backup of the Mac | Opens only with the device key from that same moment. |
| Code running as the user outside a sandbox | Not defended, as today. It can capture the passphrase at the next unlock. |

Two limits to accept knowingly:

- **"User verified" is the provider's word.** In the phone test the embedded
  unlock took 2.5 s and was still reported as verified, which suggests the
  provider's passphrase was remembered. The gate cannot demand that it be typed.
- **`deny ENTRY` is a rule, not encryption.** One passphrase protects all
  entries, so this is enforced by the gate. An entry that must survive a gate
  compromise belongs outside pass-sandbox.

Every enrolment, unlock, denial and failed check goes to the audit log with the
device's name.

## 10. Changes by file

| Where | Change |
|---|---|
| `gate/…/ops.go` `decrypt` | wait on a cold cache; one-entry read; serve and expire the 15-minute copy |
| `gate/…/ops.go` `opGpg` | cold signing while a browser is listening |
| `gate/…/web.go` | let a cold prompt be completed by a verified unlock; `webdecide allow` on one stays refused |
| `gate/…/main.go` `execReal` | pass a passphrase on an extra file descriptor |
| `gate/…/unlock*.go` (new) | devices, challenges, verification, sealing, the restricted socket |
| `gate/cmd/pass-sandbox-unlock` (new) | the web program and its two pages |
| `pass-sandbox.nix` | `web-unlock` commands; new paths in the sealed-path checks |
| `pi-webchat` | prompt carries the unlock URL; card with frame and full-page link; store-only production |
| `flake` | `unlock.bitmunge.com`: DNS record, ACME record, certificate name, route, service |

The public wildcard record sends `unlock.bitmunge.com` to the Linode today, so
it needs its own record pointing at the Mac's tailnet address.

## 11. Order of work

1. **Close the prerequisite** (section 8). Worth doing even if the rest is dropped.
2. **Waiting reads.** A cold read waits, and the existing SSH unlock releases it.
   Useful alone, and has no new cryptography.
3. **Gate core** with tests, driven by a test client, no web page.
4. **Unlock site, full page,** plus enrolment.
5. **Embedded card.**
6. **Commit signing.**

Each step works on its own, and `web-unlock off` returns to today's behaviour.

Tests that must exist before step 4 is used with real entries:

- each check in step 7 of section 4 fails on its own; a challenge never works twice
- after an unlock, a second entry, a signature and another scope are still cold
- two requests racing: the second cannot use the first one's passphrase
- a lost reply during rotation does not lock the device out
- an entry replaced while the request waits is refused
- passphrase, device key and secret appear in no argument list, environment,
  log or temporary file
- the sandbox contract test: no sandbox can read the new directory or socket

To check before building the embedded card: device-key storage in a frame on
Firefox and Safari, and how long Safari keeps it.

## 12. Decisions needed

1. **Window:** 15 minutes per entry, as SSH does now, or only the command that
   asked? The second is stricter and means more taps. Proposed: 15 minutes.
2. **One tap on an unlocked phone:** acceptable for ordinary entries? Proposed:
   yes, with `deny` for the sensitive ones.
3. **Which entries are denied** from the start?
4. **Waiting time:** is 1 hour right?
