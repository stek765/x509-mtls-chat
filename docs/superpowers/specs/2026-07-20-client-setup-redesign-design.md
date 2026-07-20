# Client setup redesign — design spec

Date: 2026-07-20

## Problem

The current friend-onboarding flow (`add_user.sh` → `packages/<name>/` → `setup_client.sh <name>`) breaks down as soon as it's used the way it's actually meant to be used: handing a package to a friend on a different machine.

Concrete failures observed:

1. `packages/` and `certs/` are gitignored, so a fresh `git clone` has neither. The friend has to be told, out of band, exactly what folder layout to recreate.
2. `setup_client.sh` resolves paths as `$(dirname "$0")/..`, assuming it lives inside a `scripts/` folder one level below the project root. If a friend is handed just the script + their package, without that exact nesting, path resolution silently breaks.
3. `setup_client.sh` always opens `https://localhost:5010/`. This only works when the client and the server are the same machine. For the actual target use case — a friend on a different machine — this is simply wrong; there's no way today for the client to know the server's LAN IP.
4. The Linux system-trust-store step (`sudo update-ca-certificates`) fails hard and ugly on machines with restricted sudo (e.g. corporate laptops), even though it's not required for the browser to work (the earlier NSS import already covers that).
5. No explanation is given before password/sudo prompts happen — confusing, feels intrusive, unclear what's actually being modified.
6. `README.md` claims `server.py` "prints" its local IP; it doesn't. The instruction to "note the local IP it prints" refers to nothing that exists.

## Goals

- A friend can be handed **one self-contained folder** and run one script from inside it, regardless of where they put it on their filesystem.
- The client automatically opens the server's actual LAN address — no manual IP typing, no `localhost` assumption.
- Every password/sudo prompt is preceded by a plain-language explanation of what it's for and why, with a yes/no confirmation; the noisy, non-essential one (Linux system trust store, needed only for CLI tools, not the browser) defaults to skip.
- Sudo failures are caught and reported cleanly, never left as a raw permission-denied dump.
- The one-shot admin flow (`./scripts/add_user.sh <name>` → ready-to-hand-out folder) still works exactly as before from the host's point of view.

## Non-goals

- No change to the PKI/mTLS trust model itself (CA hierarchy, cert issuance, `users.txt` authorization) — this is purely an onboarding/UX fix.
- No persistent "server registry" or multi-host discovery. One server, one LAN, IP captured at packaging time — documented as a known limitation (see below).
- No Windows automation (already an explicitly documented limitation, out of scope here).

## Design

### 1. New script: `scripts/package_client.sh <name>`

Extracted out of `add_user.sh`'s current packaging step so packaging can be re-run independently of identity creation (e.g. after the host's IP changes).

Responsibilities:
- Detect the host's current LAN IP. Implementation: a `python3` one-liner using a UDP socket `connect()` to a public IP (no packet actually sent — this only asks the OS routing table which local interface/address it would use) to read `sock.getsockname()[0]`. Works identically on macOS and Linux, requires no elevated privileges, no internet reachability, and no `ifconfig`/`ip`/`networksetup` parsing. Optional manual override: `./scripts/package_client.sh <name> [ip]`.
- Build/refresh `packages/<name>/` as a **self-contained kit**:
  ```
  packages/<name>/
  ├── setup_client.sh      # fresh copy of scripts/setup_client.sh — not a reference to it
  ├── <name>.crt
  ├── <name>.key
  ├── <name>.p12
  ├── ca.crt
  └── server_address.txt   # e.g. "192.168.1.23:5010"
  ```
  (`README.txt` inside the kit is regenerated too, with instructions matching the new zero-argument flow below.)
- Source certs/CA come from `certs/clients/<name>.*` and `certs/myCA/ca.crt`, same as today. Errors clearly if the identity doesn't exist yet (i.e. `add_user.sh <name>` hasn't been run).

`add_user.sh` calls `package_client.sh` at the end of identity creation, so `./scripts/add_user.sh mario` still produces a ready-to-hand-out `packages/mario/` in one step, same as today from the host's perspective.

### 2. `scripts/setup_client.sh` rewrite

- **Self-relative paths.** Resolves everything against its own directory (`KIT_DIR="$(cd "$(dirname "$0")" && pwd)"`), not against an assumed `scripts/..` project root. Works whether it's sitting inside `packages/<name>/` on the host, or inside a folder the friend dragged onto their Desktop.
- **Zero-argument identity detection.** If run with no arguments, globs `$KIT_DIR/*.crt` (excluding `ca.crt`); if exactly one match, derives the username from its filename. If run from the project's own `scripts/` folder against `certs/clients/`, an explicit `<name>` argument is still supported (keeps today's host-side "test as a user I created" workflow working, per prior conversation turn's fallback logic already in place).
- **Server address from the kit.** Reads `server_address.txt` next to it and opens the browser to that address instead of hardcoded `localhost`. A positional override argument is accepted for manual correction.
- **Explain-then-confirm before every credential prompt.** Each OS-trust-store-modifying step prints one line stating what it's about to do and why, then asks `[Y/n]`:
  - macOS Keychain import (cert + key) — needed for the browser to present the identity — **default Y**.
  - macOS system keychain trust (`sudo security add-trusted-cert`) — needed for the browser to trust the CA on macOS — **default Y**.
  - Linux NSS import (cert bundle + CA trust) — needed for Firefox/Chrome — **default Y**.
  - Linux system trust store (`sudo update-ca-certificates`/`update-ca-trust`) — only affects CLI tools (curl/wget), browsers already work via NSS — **default N**.
- **Clean sudo failure handling.** Wraps sudo calls so a permission denial (corporate policy, no sudo rights) prints one friendly `[WARN]` line explaining that step was skipped and why it's safe to skip, instead of leaking sudo's raw stderr as the last thing the user sees.

### 3. `server.py` startup banner

Adds the same LAN-IP detection (small shared snippet, not a new dependency) and prints `Server in ascolto su https://<ip>:5010` on startup — makes the existing README claim ("note the IP it prints") actually true, and gives the host the exact value that ends up in `server_address.txt`.

### 4. Documentation updates

- `README.md` Setup section: replace the current step 4/5 text (which already got a partial fix in this same conversation) with the new self-contained-kit flow: hand over `packages/<name>/` as-is, friend runs `./setup_client.sh` from inside it with no arguments.
- Command reference table: add `package_client.sh`.
- Honest limitations: document that the IP baked into a kit is a snapshot at packaging time — if the host's network changes after kits were handed out, re-run `package_client.sh <name>` and redistribute; also note the UDP-socket IP detection can pick the wrong interface on multi-homed hosts (VPN active, multiple NICs), with the manual-override argument as the escape hatch.

## Testing / verification

- Manual run of `add_user.sh newperson` on macOS and Linux (or the one available dev machine) confirming `packages/newperson/` contains all six expected files with a real (non-loopback) IP in `server_address.txt`.
- Manual run of `setup_client.sh` with zero arguments from inside a copy of `packages/newperson/` moved to an arbitrary directory (not nested under `scripts/`), confirming identity auto-detection and correct browser URL.
- Simulate a sudo-denied environment (or reuse the corporate machine that originally hit this) to confirm the Linux system-trust-store step fails gracefully with a clean `[WARN]`, not a raw sudoers error, and that NSS/browser trust still succeeds independent of it.
- `bash -n` syntax check on both modified/new shell scripts.
- Re-run `remove_user.sh` on the test identity, confirming it still correctly deletes `packages/<name>/` (now containing more files than before, but the existing `rm -rf` already handles that).
