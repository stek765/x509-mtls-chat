# Client/server restructure — design spec

Date: 2026-07-20

## Problem

The previous redesign (see `2026-07-20-client-setup-redesign-design.md`) fixed the concrete bugs in the friend-onboarding flow, but a real end-to-end test on a second machine surfaced a deeper usability problem with the whole repo's shape:

1. **Manual steps that should be automatic.** Creating an identity, building the handoff kit, and making the received script executable (`chmod +x`) all required separate, individually-documented manual actions. Direct feedback: "non è possibile che devo fare tutte ste cose a mano... deve fare tutto in automatico con uno script."
2. **No role separation.** A single `scripts/` folder mixed host-only tooling (`init_ca.sh`, `add_user.sh`, `remove_user.sh`, `package_client.sh`) with the one script a friend actually runs (`setup_client.sh`) and a shared utility (`integrity_check.py`). Nothing in the layout tells a reader which files are "yours as host" vs. "theirs as a friend."
3. **The README explains everything to everyone.** A friend who just wants "what do I run" has to visually filter out the security deep-dive, the CA hierarchy diagrams, and the host-only setup steps to find their one relevant instruction.
4. **Adding users one at a time by re-invoking a script with an argument** doesn't match how onboarding actually happens (a batch of 3-5 friends at once, per the README's own walkthrough scenario).
5. **Starting the server is a separate, easy-to-forget manual step**, disconnected from the setup script that just created the CA/certs.

## Goals

- Two clearly separated, git-tracked entry points: `server/` (everything the host runs) and `client/` (the one script a friend runs, kept here as the source of truth that gets copied into every handoff kit).
- Zero manual filesystem operations for either role beyond the one out-of-band step that can't be automated: physically transferring a folder to a friend.
- No `chmod +x` ever required — every script is invoked via `bash <script>.sh`, which needs no executable bit.
- Adding friends is a single interactive loop, not one invocation per name.
- Starting the CA/server setup also starts the server itself, in a new terminal window when the OS supports one, falling back to a backgrounded process with the exact stop command printed.
- The README leads with a short, role-scoped quick start; the existing security deep-dive moves below it, unchanged in content.
- A friend never needs to clone this repository or have `git`/Python/anything beyond `bash` and a browser — the `handoff/<name>/` folder they receive is fully self-contained (already true after the prior redesign; this restructure preserves and documents it explicitly).

## Non-goals

- No change to the PKI/mTLS trust model, CA hierarchy, or the `users.txt` authorization check.
- No change to `server.py`'s chat/file-sharing application logic — only its startup wiring (which is invoked from, and how it's launched) is touched.
- No removal of the ability to remove a single named user (`server/remove_user.sh <name>` stays a targeted, non-interactive command per prior clarification — removal is rare and precise, unlike the batch nature of onboarding).
- No automated test suite introduced — this project has none, and verification stays manual as established in the prior redesign.

## Design

### 1. New repository layout

```
server/                        (git-tracked; host-only tooling)
├── setup.sh                   # CA + server cert (idempotent) + starts the server
├── add_users.sh                # interactive loop: add friends until told to stop
├── remove_user.sh              # single named removal (unchanged behavior, relocated)
└── msg_for_client.sh           # builds/refreshes one handoff/<name>/ kit

client/                        (git-tracked; the friend-facing source of truth)
├── setup_client.sh             # the one script a friend runs
└── integrity_check.py          # offline file-signature verification, for host or friend

handoff/<name>/                 (generated per friend; gitignored — contains secrets)
├── <name>.crt / .key / .p12
├── ca.crt
├── server_address.txt
├── setup_client.sh              # fresh copy of client/setup_client.sh
└── README.txt

certs/                          (unchanged: myCA/, myServer/, clients/ — gitignored)
server.py, serverStuff/, README.md, LICENSE, docs/
```

`scripts/` and `packages/` are removed entirely (their contents move as described above). `.gitignore`'s `/packages` entry becomes `/handoff`.

### 2. `server/setup.sh`

Idempotent CA/server-cert bootstrap (the logic currently in `scripts/init_ca.sh`, with its existing "already exists, overwrite?" confirmation preserved — regenerating the CA invalidates every issued client certificate, so this stays a deliberate, confirmed action, never silent).

After certs are in place (freshly created or already present), it:
1. Computes the host's LAN IP (same UDP-socket technique already used elsewhere in this codebase) and prints `Server raggiungibile su https://<ip>:5010`.
2. Attempts to open a new terminal window running `python3 server.py`:
   - macOS: `osascript -e 'tell application "Terminal" to do script "cd <dir> && python3 server.py"'`.
   - Linux: try `gnome-terminal -- bash -c '...'`, then `konsole -e bash -c '...'`, then `xterm -e bash -c '...'`, in that order, using the first one found on `PATH`.
3. If no GUI terminal could be used (headless/SSH session — the case explicitly called out), starts the server backgrounded instead: `nohup python3 server.py >/dev/null 2>&1 & echo $!`, capturing the real PID, and prints the **exact** stop command with that PID substituted in (e.g. `Per fermarlo: kill 48213`) — no log file, per explicit instruction that the IP/status must appear directly in `setup.sh`'s own terminal output rather than requiring the user to go find and tail a log.

### 3. `server/add_users.sh`

Interactive loop, the only way to add friends (no more single-shot `add_user.sh <name>` argument form — batch onboarding is the real usage pattern, per the README's own walkthrough scenario of 5 identities at once):

1. Guard: if `certs/myCA/ca.crt` doesn't exist, error out telling the host to run `server/setup.sh` first.
2. Loop: prompt `Nome del prossimo amico da aggiungere (invio vuoto per finire): `.
   - Empty input → break out of the loop.
   - Name already exists (`certs/clients/<name>.crt` present) → print a `[WARN]` and continue the loop (does not exit).
   - Otherwise: run the identity-creation logic (CSR, CA-signing, `.p12` export, `users.txt` append — the logic currently in `scripts/add_user.sh`, minus its packaging block) and then call `server/msg_for_client.sh <name>` to build the handoff kit.
3. On loop exit, print a one-line summary of how many friends were added this session.

### 4. `server/msg_for_client.sh`

Same responsibility as the prior redesign's `package_client.sh` (renamed per this task): given a name (and optional `host:port` override), builds/refreshes `handoff/<name>/` — copies `<name>.crt/.key/.p12`, `ca.crt`, a fresh copy of `client/setup_client.sh`, writes `server_address.txt` with the detected or overridden address, and regenerates `README.txt`. Invoked automatically by `add_users.sh` for each new name, and standalone for the "refresh an existing kit's IP after the host's network changed" case (unchanged use case from the prior redesign, just relocated and renamed).

### 5. `client/setup_client.sh`

Simplified relative to the prior redesign's version: the "host fallback" resolution mode (falling back to the project's own `certs/clients/`/`certs/myCA/`/`packages/<name>/` when run with an explicit name from inside the repo's script folder) is **removed**. It served the case of the host testing their own identity without moving files — which this restructure explicitly closes off: the host now goes through `handoff/<their-own-name>/` exactly like any other friend, per direct instruction ("al massimo nel mio pc locale... mi farò anch'io usando lo script del client/"). This drops roughly a third of the script's path-resolution logic.

What remains: zero-argument auto-detection of the username from the sole non-`ca.crt` `.crt` file next to the script, reading `server_address.txt` (with an optional override argument), the `confirm_step` explain-then-ask flow before every OS-trust-store mutation (unchanged defaults: proceed by default except the Linux system-trust-store step, which defaults to skip), and clean sudo-failure handling (unchanged from the prior redesign).

**Invocation changes from `./setup_client.sh` to `bash setup_client.sh`** everywhere in docs and generated `README.txt` — this needs no executable bit at all, closing the `chmod +x` pain point at the root regardless of how the transfer preserves (or loses) Unix permissions.

### 6. `client/integrity_check.py`

Relocated from `scripts/integrity_check.py`, logic unchanged. It's copied into every `handoff/<name>/` alongside `setup_client.sh` by `msg_for_client.sh`, so a friend can verify a downloaded file's signature entirely offline without any dependency on the repo.

### 7. README restructure

A new, short "Quick start" section is added near the top (right after the existing "Security model at a glance" table, before "Architecture"), with exactly two role-scoped blocks:

- **"Sei un amico che ha ricevuto una cartella?"** — three lines: `cd` into the folder you received, run `bash setup_client.sh`, done. No mention of the CA, the host's setup, or anything else.
- **"Sei tu che ospiti?"** — three lines: run `server/setup.sh` once, then `server/add_users.sh` whenever you want to add people (it'll ask for names in a loop).

Everything else in the current README (security model deep-dive, mTLS handshake sequence diagram, signature verification internals, honest limitations, etc.) is preserved as-is content-wise, just renumbered/relocated below this new section, and every file path/command it references is updated to the new `server/`/`client/`/`handoff/` layout.

## Testing / verification

No automated test suite exists in this project; verification stays manual, consistent with the prior redesign:

- Fresh run of `server/setup.sh` on a clean checkout (no `certs/`), confirming CA/server-cert creation, LAN IP printed, and the server actually starting (new terminal window on macOS; backgrounded with a real, working `kill <PID>` on a headless/SSH session).
- `server/add_users.sh` run with several names in one session, confirming each produces a complete `handoff/<name>/` kit and that a duplicate name warns without exiting the loop.
- A `handoff/<name>/` folder copied to a location with no relationship to the repo (a fresh directory, or ideally a second machine), confirming `bash setup_client.sh` (no `chmod +x`, no arguments) works end-to-end exactly as it did in the prior redesign's real-hardware test.
- `server/remove_user.sh <name>` still correctly removes the identity and its `handoff/<name>/` folder.
- `bash -n` syntax check on every new/modified shell script.
- A read-through of the restructured README confirming every command/path matches the real new layout, and that the Quick start section alone (without reading anything else) is sufficient for a friend to get running.
