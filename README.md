# Local Sharing CHAT&FILES — Secure LAN Communication

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
![Platform](https://img.shields.io/badge/platform-Linux_%7C_macOS-blue)
![Python](https://img.shields.io/badge/python-3-blue)

![CA-signed mutual TLS authorization flow](docs/screenshots/x509-chat.svg)

**Local Sharing** is a self-hosted, local-first web app for chatting and exchanging files over a LAN — with **no accounts, no passwords, and no third-party servers**.

Instead of a username/password, every person who can connect holds an **X.509 client certificate** issued by a **private Certificate Authority (CA)** that you run yourself. The server only speaks TLS to clients that present a certificate signed by that CA (**mutual TLS**), and every file that gets uploaded is **digitally signed** by the server so recipients can prove it wasn't tampered with in transit or at rest.

This README explains — in detail — *how* and *why* it's secure: the certificate hierarchy, the mutual TLS handshake, the digital signature/verification flow, and what "private" actually means here (spoiler: it's closer to a private PKI than SSH-style TOFU — see [below](#is-this-really-tofu-like-ssh)).

<p align="center">
  <img src="docs/screenshots/app-chat-demo.png" alt="Two authorized clients (claudia and stefano) chatting 1:1 over mutual TLS, each with a shared file" width="820">
</p>

---

## Table of contents

- [Security model at a glance](#security-model-at-a-glance)
- [Architecture](#architecture)
- [The trust root: your own private CA](#the-trust-root-your-own-private-ca)
- [Is this really TOFU, like SSH?](#is-this-really-tofu-like-ssh)
- [Mutual TLS: how a connection is authenticated](#mutual-tls-how-a-connection-is-authenticated)
- [Digital signatures on uploaded files](#digital-signatures-on-uploaded-files)
- [Verifying a file's signature yourself](#verifying-a-files-signature-yourself)
- [Setup](#setup)
- [Command reference](#command-reference)
- [Removing a user](#removing-a-user)
- [Project structure](#project-structure)
- [Honest limitations](#honest-limitations)
- [Requirements](#requirements)
- [License](#license)

---

## Security model at a glance

| Property | How it's achieved |
|---|---|
| **Confidentiality** (nobody on the LAN can read the traffic) | Everything runs over **TLS** (HTTPS), including the client cert exchange |
| **Client authentication** (only invited people can connect at all) | **Mutual TLS** — the server requires and verifies a client certificate signed by the local CA before the TLS handshake even completes |
| **Authorization** (a valid cert isn't automatically "in") | The certificate's **CN (Common Name)** must also be listed in `users.txt` — revoking access is a one-line removal, independent of certificate expiry |
| **File authenticity & integrity** | Every uploaded file is **signed with the server's private RSA key** (SHA-256 + PKCS#1 v1.5); the `.sig` gives recipients cryptographic proof of *what was uploaded, unmodified* |
| **No passwords, ever** | Identity = possession of a private key + the matching signed certificate. Nothing secret is ever sent over the wire |

There is no login form, no password database, no cookies-as-identity. **The TLS layer itself *is* the login.**

---

## Architecture

```mermaid
flowchart TB
    subgraph LAN["Local network"]
        subgraph ClientA["Client: mario"]
            KA["mario.key (private)"]
            CA_A["mario.crt (public, CA-signed)"]
        end
        subgraph ClientB["Client: giulia"]
            KB["giulia.key (private)"]
            CB["giulia.crt (public, CA-signed)"]
        end
        subgraph Server["server.py — Flask over HTTPS :5010<br/>group chat + file sharing"]
            SK["server.key (private)"]
            SC["server.crt (CA-signed)"]
            CAroot["ca.crt (trust anchor)"]
        end
        Users["users.txt<br/>who's allowed in"]
        Chat["chat.db (SQLite)<br/>Chat generale + custom groups + 1:1 DMs"]
        Uploads["uploads/<br/>shared files, each with<br/>a .sig signature"]
    end

    ClientA -- "mTLS handshake" --> Server
    ClientB -- "mTLS handshake" --> Server
    Server -- "checks CN" --> Users
    Server -- "chat messages" --> Chat
    Server -- "signs + stores files" --> Uploads
```

Nothing here talks to the internet. The CA, the server, and every client identity are generated *on your machine* with `openssl`, entirely offline.

Once a client's certificate clears the mTLS handshake, it's authorized against `users.txt`, and from there the app is really just two features living behind that same authenticated session: **chat** — one shared group ("Chat generale," open to everyone in `users.txt`), plus custom groups and 1:1 DMs scoped to whichever authorized users you pick, all stored in `chat.db` (SQLite) and polled by every connected browser — and **a signed file-sharing area** (every upload gets signed server-side with `server.key`, producing the matching `.sig` next to it in `uploads/`) — detailed in their own sections below.

---

## The trust root: your own private CA

Every certificate in this system — the server's and every client's — is signed by **one private Certificate Authority** that `server/setup.sh` creates locally:

```mermaid
flowchart TD
    CAKey["ca.key — CA private key (4096-bit RSA)<br/>never leaves the host running server/setup.sh"]
    CACert["ca.crt — CA certificate (self-signed, 10 years)"]
    CAKey -->|self-signs| CACert

    CACert -->|signs CSR| ServerCert["server.crt<br/>CN=localhost, extendedKeyUsage=serverAuth"]
    CACert -->|signs CSR| MarioCert["mario.crt<br/>CN=mario, extendedKeyUsage=clientAuth"]
    CACert -->|signs CSR| GiuliaCert["giulia.crt<br/>CN=giulia, extendedKeyUsage=clientAuth"]

    ServerKey["server.key"] --> ServerCert
    MarioKey["mario.key"] --> MarioCert
    GiuliaKey["giulia.key"] --> GiuliaCert
```

This mirrors exactly how a corporate/internal PKI works (or how HTTPS works on the public internet, minus the commercial CAs like Let's Encrypt) — just scoped to your LAN:

1. `ca.key` / `ca.crt` — the **root of trust**. Whoever holds `ca.key` can mint identities. `server/add_users.sh` never touches this key directly except to sign a CSR.
2. For the **server**, `server/setup.sh` generates `server.key` + a CSR + `server.crt` signed by the CA, with `CN=localhost`.
3. For each **client** (added via `server/add_users.sh`), the same happens with `CN=<name>` and `extendedKeyUsage = clientAuth` — this extension is what makes browsers/OS trust stores (Safari on macOS, Firefox/Chrome on Linux) treat the certificate as usable for *client authentication* rather than just decoration.
4. The client folder (`handoff/<name>/`) ships `<name>.crt`, `<name>.key`, `<name>.p12` (the same cert+key bundled together, for tools that only accept PKCS#12), and a copy of `ca.crt` — everything needed to both authenticate *as* that user and to trust the server.

Because both server and clients are signed by the *same* CA, they can validate each other without any external authority.

---

## Is this really TOFU, like SSH?

Not quite — and the difference matters, so it's worth being precise about it.

- **SSH TOFU**: the first time you connect, you accept the *server's raw public key* on faith and pin it in `known_hosts`. There's no third party vouching for it — trust is established purely by "I saw it first and nothing looked wrong."
- **This project**: trust is established by an explicit **PKI hierarchy**, not by first-contact pinning. The client doesn't trust the server because it happened to see its certificate first — it trusts it because the certificate is **signed by a CA it was explicitly configured to trust** (`ca.crt`, delivered out-of-band in the `handoff/<name>/` folder, imported into the OS trust store by `setup_client.sh`).

Where the two models *do* rhyme: in both cases, the very first act of trust happens **out-of-band** (you `scp` a key, or here you hand someone their `handoff/<name>/` folder in person / over an already-trusted channel), and after that, the protocol enforces it automatically. If someone else's traffic shows up presenting a different key/cert, both systems reject it outright.

So: **private PKI with an explicit trust anchor**, TOFU-*flavored* only in the sense that bootstrapping the first trust still relies on a secure out-of-band handoff — same as it would with `known_hosts`, a GPG keysigning party, or literally any web-of-trust system.

---

## Mutual TLS: how a connection is authenticated

Normal HTTPS only proves *the server's* identity to the browser. Here, the server also demands proof of *the client's* identity before the handshake completes — that's what "mutual" (or "two-way") TLS means.

```mermaid
sequenceDiagram
    participant C as Client (browser + mario.crt/mario.key)
    participant S as Server (server.py, port 5010)

    C->>S: ClientHello
    S->>C: ServerHello + server.crt
    Note over C: Verify server.crt against ca.crt<br/>(imported as trusted root)
    S->>C: CertificateRequest (ssl.CERT_REQUIRED)
    C->>S: mario.crt (public cert)
    C->>S: CertificateVerify (proves possession of mario.key)
    Note over S: Verify mario.crt against ca.crt<br/>(context.load_verify_locations)
    S-->>C: Reject, TLS handshake fails
    Note over C,S: — only reached if the cert chain is invalid —
    S->>C: TLS handshake complete, HTTP begins
    C->>S: GET /
    Note over S: Extract CN from client cert (peer cert)<br/>Check CN ∈ users.txt
    S->>C: 200 OK — chat + file UI (session bound to CN)
```

What this looks like in the code (`server.py`):

- `ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)` + `context.verify_mode = ssl.CERT_REQUIRED` — the TLS layer itself refuses to complete a handshake with any client that can't present a certificate signed by `ca.crt`. **This happens before a single line of Flask/HTTP code runs.**
- A custom `PeerCertWSGIRequestHandler` pulls the verified peer certificate out of the raw socket and exposes it to Flask as `SSL_CLIENT_CERT`.
- The `/` route then parses the certificate's **CN** with `pyOpenSSL` and cross-checks it against `users.txt` — this is the **authorization** step, separate from (and after) the **authentication** the TLS handshake already guaranteed.

That two-step split matters operationally: if you need to revoke someone immediately, you don't have to touch certificates or CRLs — deleting their line from `users.txt` (what `server/remove_user.sh` does) locks them out on their very next request, even though their certificate is technically still valid until it expires.

---

## Digital signatures on uploaded files

Every file that gets uploaded is signed **server-side**, right after it's saved:

```mermaid
sequenceDiagram
    participant U as User (browser)
    participant S as Server (server.py)
    participant FS as serverStuff/uploads/

    U->>S: POST /upload (menu.pdf)
    S->>FS: save menu.pdf
    Note over S: openssl dgst -sha256<br/>-sign server.key<br/>-out menu.pdf.sig  < menu.pdf
    S->>FS: save menu.pdf.sig
    S-->>U: redirect to file list

    Note over U: UI shows a "firma digitale" link<br/>next to any file that has a matching .sig
```

This is exactly what you see in the file list of the web UI:

<p align="center">
  <img src="docs/screenshots/signature-verify-menu.png" alt="Shared files drawer showing the signature shield icon with 'Scarica firma (.sig)' and 'Copia comando di verifica' options" width="480">
</p>

Every uploaded file with a matching `.sig` gets a shield icon in the shared files drawer, with a menu to download the raw signature or copy the ready-to-run verification command.

## Verifying a file's signature yourself

Download the file, then click its shield icon in the shared files drawer and pick **Copia comando di verifica** — it copies the exact command below (pre-filled for `~/Downloads/`, since that's where browsers save files by default):

```bash
python3 client/integrity_check.py ~/Downloads/<file> ~/Downloads/<file>.sig certs/myServer/server.crt
```

Example:

```bash
python3 client/integrity_check.py ~/Downloads/menu.pdf ~/Downloads/menu.pdf.sig certs/myServer/server.crt
```

```
[OK] Firma valida: il file è integro e autentico.
```

If the file was altered after upload, or the signature/certificate don't match, you get:

```
[ERROR] Firma NON valida!
   Dettagli: ...
```

A friend who received a `handoff/<name>/` folder already has their own copy of this script and doesn't need this repository at all — same command, just `integrity_check.py` instead of `client/integrity_check.py` if run from inside that folder.

Under the hood (`client/integrity_check.py`) this loads `server.crt`, pulls its public key, and calls `public_key.verify(signature, file_bytes, padding.PKCS1v15(), hashes.SHA256())` via the `cryptography` library — the same operation `openssl dgst -verify` would do, just scripted for convenience.

> Equivalent one-liner with the OpenSSL CLI, if you don't want to install `cryptography`:
> ```bash
> openssl dgst -sha256 -verify <(openssl x509 -in certs/myServer/server.crt -pubkey -noout) -signature menu.pdf.sig menu.pdf
> ```

---

## Setup

1. **Create the CA + server cert, start the server** (once per machine)
   ```bash
   bash server/setup.sh
   ```
2. **Add an identity for yourself and each friend**
   ```bash
   bash server/add_users.sh
   ```
   One name at a time, empty name to stop.
3. **Hand each friend their `handoff/<name>/` folder** — out-of-band only (AirDrop, USB, in person — never email/chat, it contains their private key)
4. **Each friend installs their certificate**, from inside the folder they received:
   ```bash
   bash setup_client.sh
   ```
5. **Everyone opens the app and picks their identity**
   ```
   https://<server-local-ip>:5010
   ```

If the server's address changes after kits were handed out:
```bash
bash server/msg_for_client.sh <name>
```
then re-send the refreshed folder.

---

## Command reference

| Script | Purpose |
|---|---|
| `bash server/setup.sh` | Create the CA + server certificate if missing (asks before overwriting an existing CA), then start the server — new terminal window if possible, backgrounded with an exact stop command otherwise. Safe to re-run. |
| `bash server/add_users.sh` | Interactively add friends in a loop (empty name to stop): issues each certificate, authorizes them in `users.txt`, builds their `handoff/<name>/` kit. |
| `bash server/msg_for_client.sh <name> [host:port]` | (Re)build the self-contained kit in `handoff/<name>/` — certs, CA, current server address, a copy of `setup_client.sh`. Called automatically by `add_users.sh`; re-run standalone to refresh the server address without touching certificates. |
| `bash setup_client.sh [name] [host:port]` | Run from *inside* the folder you received. Import identity into the OS trust store (Keychain on macOS, NSS on Linux), trust the CA, open the browser. Zero-arg auto-detects the username from the `.crt` file. `[host:port]` overrides the bundled `server_address.txt`. |
| `bash server/remove_user.sh <name>` | Revoke access: delete certs, delete `handoff/<name>/`, remove from `users.txt`, remove the identity from the OS trust store |
| `python3 client/integrity_check.py <file> <sig> <cert>` | Verify a downloaded file's signature offline |
| `python3 server.py` | Start the HTTPS server directly, manually — what `server/setup.sh` already does for you |

---

## Removing a user

```bash
bash server/remove_user.sh mario
```

This deletes `mario`'s certificate/key/`.p12`, removes `handoff/mario/`, strips `mario` from `users.txt`, and removes the identity from the OS trust store (macOS login Keychain, or the NSS database on Linux). Note: `mario`'s certificate is not cryptographically revoked (no CRL/OCSP is maintained — see [limitations](#honest-limitations)) — access is cut via the `users.txt` authorization check on the very next request, not via certificate revocation.

---

## Project structure

```
X-509_authorized_websocket_chat/
├── certs/                    # PKI material — CA, server, and client keys/certs (NEVER commit real keys)
│   ├── myCA/                 # ca.key (trust root, keep offline), ca.crt
│   ├── myServer/              # server.key, server.crt (CN=localhost)
│   └── clients/               # <user>.key, <user>.crt, <user>.p12 per authorized user
├── handoff/                   # Ready-to-hand-out folders: <user>.crt + .key + .p12 + ca.crt + setup_client.sh + server_address.txt + README.txt
├── server/                    # Host-only tooling: setup.sh, add_users.sh, remove_user.sh, msg_for_client.sh
├── client/                    # The friend-facing source of truth: setup_client.sh, integrity_check.py
├── serverStuff/
│   ├── templates/            # index.html — landing, chat UI, files drawer
│   ├── uploads/              # uploaded files + their <file>.sig signatures
│   └── chat.db               # SQLite: conversations, participants, messages
├── docs/screenshots/         # README images
├── server.py                 # Flask app + mutual-TLS HTTPS server
├── users.txt                 # authorization allow-list (CN values)
├── LICENSE                   # MIT
└── README.md
```

---

## Honest limitations

This is a hands-on security learning project, not a hardened production system. Worth knowing before you trust it with anything sensitive:

- **This is LAN-only by design.** Everyone needs to be on the same Wi-Fi/local network as the machine running `server.py` (or reach it over a VPN you've set up yourself — port-forwarding it to the internet is not a supported or recommended use of this project).
- **`certs/` and `handoff/` contain real private keys once generated** and are excluded via `.gitignore` — if you fork/restructure this project, double-check they stay excluded before your first `git add`. Never commit real private keys to a public repo.
- **`app.secret_key = 'supersegreto'`** is hardcoded in `server.py`. Flask uses it to sign session cookies; a hardcoded secret means anyone with the source (i.e. anyone, since it's public on GitHub) could forge a session cookie. It doesn't bypass the mutual-TLS layer (you still need a valid client cert to reach any route), but it should be a random value from an environment variable in anything beyond a learning project.
- **No certificate revocation list (CRL/OCSP).** "Removing" a user only removes them from the `users.txt` authorization check — their certificate remains cryptographically valid until its 365-day expiry. Fine for a LAN tool among trusted people; not fine if you need instant, cryptographic revocation.
- **File signatures prove server provenance, not per-user authorship.** Every upload is signed with the *server's* key, so a signature tells you "this exact file passed through this server," not "user X uploaded it" (messages record the sender by session, but that claim isn't itself signed).
- **The trust-store automation covers macOS and Linux only.** Windows clients can still connect — just import `<name>.p12` into the browser/OS certificate store manually (double-clicking a `.p12` launches the Windows certificate import wizard).
- **The Linux path assumes NSS-based cert storage** (`~/.pki/nssdb`, shared by Firefox and Chrome/Chromium). Browsers that manage certificates differently (e.g. some Chromium builds configured to use a different backend) may need manual import of `<name>.p12` instead.
- **`ca.key` sits on disk in `certs/myCA/`**, not in an HSM or offline vault. Anyone who reads that file can mint valid identities for this CA. Fine for a LAN among people you already trust; not a model to copy for anything bigger.
- **The server address baked into a kit is a snapshot at packaging time.** If the host's network changes after kits were already handed out, existing kits still point at the old address — re-run `bash server/msg_for_client.sh <name>` and redistribute. The IP is auto-detected via the OS routing table (works offline, no admin rights needed) but can pick the wrong interface on a multi-homed host (VPN active, multiple NICs); pass an explicit `host:port` as a second argument to override.
- **`server/setup.sh`'s auto-start only tries GUI terminal emulators it knows about** (Terminal.app on macOS; `gnome-terminal`, `konsole`, `xterm` on Linux, in that order). On a headless machine or over plain SSH with none of those available, it falls back to running the server backgrounded with `nohup`, prints the real PID, and gives you the exact `kill` command — there's no log file, so if you need to see the server's own output, run `python3 server.py` directly instead.

---

## Requirements

- Python 3 (`pip install flask pyopenssl cryptography`)
- OpenSSL (CLI)
- Linux or macOS — `server.py` and everything in `server/` is pure Python/OpenSSL/bash and runs on either
- On Linux, `setup_client.sh`/`server/remove_user.sh` need the NSS command-line tools for automatic browser trust: `libnss3-tools` (Debian/Ubuntu), `nss-tools` (Fedora), or `nss` (Arch) — without them you can still import `<name>.p12` into the browser manually
- A shared LAN/Wi-Fi network

---

## License

MIT — see [LICENSE](LICENSE).
