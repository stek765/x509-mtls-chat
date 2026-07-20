# Local Sharing CHAT&FILES — Secure LAN Communication

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
![Server](https://img.shields.io/badge/server-Linux_%7C_macOS-blue)
![Client_setup](https://img.shields.io/badge/client_setup-macOS_only-lightgrey)
![Python](https://img.shields.io/badge/python-3-blue)

![CA-signed mutual TLS authorization flow](docs/screenshots/x509-chat.svg)

**Local Sharing** is a self-hosted, local-first web app for chatting and exchanging files over a LAN — with **no accounts, no passwords, and no third-party servers**.

Instead of a username/password, every person who can connect holds an **X.509 client certificate** issued by a **private Certificate Authority (CA)** that you run yourself. The server only speaks TLS to clients that present a certificate signed by that CA (**mutual TLS**), and every file that gets uploaded is **digitally signed** by the server so recipients can prove it wasn't tampered with in transit or at rest.

This README explains — in detail — *how* and *why* it's secure: the certificate hierarchy, the mutual TLS handshake, the digital signature/verification flow, and what "private" actually means here (spoiler: it's closer to a private PKI than SSH-style TOFU — see [below](#is-this-really-tofu-like-ssh)).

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
        Chat["chat.txt<br/>live group chat log"]
        Uploads["uploads/<br/>shared files, each with<br/>a .sig signature"]
    end

    ClientA -- "mTLS handshake" --> Server
    ClientB -- "mTLS handshake" --> Server
    Server -- "checks CN" --> Users
    Server -- "chat messages" --> Chat
    Server -- "signs + stores files" --> Uploads
```

Nothing here talks to the internet. The CA, the server, and every client identity are generated *on your machine* with `openssl`, entirely offline.

Once a client's certificate clears the mTLS handshake, it's authorized against `users.txt`, and from there the app is really just two features living behind that same authenticated session: **a live group chat** (messages appended to `chat.txt`, polled by every connected browser) and **a signed file-sharing area** (every upload gets signed server-side with `server.key`, producing the matching `.sig` next to it in `uploads/`) — detailed in their own sections below.

---

## The trust root: your own private CA

Every certificate in this system — the server's and every client's — is signed by **one private Certificate Authority** that `init_ca.sh` creates locally:

```mermaid
flowchart TD
    CAKey["ca.key — CA private key (4096-bit RSA)<br/>never leaves the host running init_ca.sh"]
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

1. `ca.key` / `ca.crt` — the **root of trust**. Whoever holds `ca.key` can mint identities. `add_user.sh` never touches this key directly except to sign a CSR.
2. For the **server**, `init_ca.sh` generates `server.key` + a CSR + `server.crt` signed by the CA, with `CN=localhost`.
3. For each **client** (`add_user.sh <name>`), the same happens with `CN=<name>` and `extendedKeyUsage = clientAuth` — this extension is what makes Safari/macOS Keychain treat the certificate as usable for *client authentication* rather than just decoration.
4. The client package (`packages/<name>/`) ships `<name>.crt`, `<name>.key`, and a copy of `ca.crt` — everything needed to both authenticate *as* that user and to trust the server.

Because both server and clients are signed by the *same* CA, they can validate each other without any external authority.

---

## Is this really TOFU, like SSH?

Not quite — and the difference matters, so it's worth being precise about it.

- **SSH TOFU**: the first time you connect, you accept the *server's raw public key* on faith and pin it in `known_hosts`. There's no third party vouching for it — trust is established purely by "I saw it first and nothing looked wrong."
- **This project**: trust is established by an explicit **PKI hierarchy**, not by first-contact pinning. The client doesn't trust the server because it happened to see its certificate first — it trusts it because the certificate is **signed by a CA it was explicitly configured to trust** (`ca.crt`, delivered out-of-band in the `packages/<name>/` folder, imported into Keychain by `setup_client.sh`).

Where the two models *do* rhyme: in both cases, the very first act of trust happens **out-of-band** (you `scp` a key, or here you hand someone their `packages/<name>/` folder in person / over an already-trusted channel), and after that, the protocol enforces it automatically. If someone else's traffic shows up presenting a different key/cert, both systems reject it outright.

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

That two-step split matters operationally: if you need to revoke someone immediately, you don't have to touch certificates or CRLs — deleting their line from `users.txt` (what `remove_user.sh` does) locks them out on their very next request, even though their certificate is technically still valid until it expires.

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
  <img src="docs/screenshots/signature-column.png" alt="File list showing a 'firma digitale' (digital signature) link next to each uploaded file" width="620">
</p>

Each row is a file (e.g. `menu.pdf`); the **Firma** column links to `<file>.sig` whenever a matching signature exists next to it (`serverStuff/templates/index.html` only renders that link if `f + '.sig'` is present in the uploads folder). Concretely:

- The signature is produced with `openssl dgst -sha256 -sign server.key`, i.e. **RSASSA-PKCS1-v1_5 over a SHA-256 digest of the raw file bytes**, using the **server's** private key (not the uploader's — the guarantee here is "this file passed through and was recorded by *this* server," not "this specific user signed it").
- Anyone who has `server.crt` (public, safe to share — it's already in every `packages/<name>/` folder) can verify that signature **without ever contacting the server again**, offline, even after the file has been copied elsewhere.
- A mismatch (wrong signature, or a file byte flipped after signing) makes verification fail loudly — that's the **integrity** guarantee.

## Verifying a file's signature yourself

Download both the file and its `.sig` (the "firma digitale" link) from the web UI, then run:

```bash
python3 scripts/integrity_check.py <file> <file>.sig certs/myServer/server.crt
```

Example:

```bash
python3 scripts/integrity_check.py menu.pdf menu.pdf.sig certs/myServer/server.crt
```

```
[OK] Firma valida: il file è integro e autentico.
```

If the file was altered after upload, or the signature/certificate don't match, you get:

```
[ERROR] Firma NON valida!
   Dettagli: ...
```

Under the hood (`scripts/integrity_check.py`) this loads `server.crt`, pulls its public key, and calls `public_key.verify(signature, file_bytes, padding.PKCS1v15(), hashes.SHA256())` via the `cryptography` library — the same operation `openssl dgst -verify` would do, just scripted for convenience.

> Equivalent one-liner with the OpenSSL CLI, if you don't want to install `cryptography`:
> ```bash
> openssl dgst -sha256 -verify <(openssl x509 -in certs/myServer/server.crt -pubkey -noout) -signature menu.pdf.sig menu.pdf
> ```

---

## Setup

You can have this running in under 5 minutes.

### 1. Clone the repository

```bash
git clone https://github.com/stek765/Local_sharing_CHATeFILES.git
cd Local_sharing_CHATeFILES
```

### 2. Initialize your private CA + server certificate

```bash
./scripts/init_ca.sh
```

Creates `certs/myCA/ca.key` + `ca.crt` (the trust root) and a CA-signed `certs/myServer/server.crt`/`server.key` (`CN=localhost`).

### 3. Add a user (e.g. `mario`)

```bash
./scripts/add_user.sh mario
```

Generates `mario.key` + a CA-signed `mario.crt` (`extendedKeyUsage=clientAuth`), adds `mario` to `users.txt`, and bundles everything a client needs into `packages/mario/` (`mario.crt`, `mario.key`, `ca.crt`, `README.txt`). Hand this folder to `mario` over a channel you already trust (AirDrop, USB, in person) — this is the out-of-band trust bootstrap described [above](#is-this-really-tofu-like-ssh).

### 4. Start the HTTPS server (mutual TLS)

```bash
python3 server.py
```

Listens on `https://0.0.0.0:5010` and will reject any connection that doesn't present a certificate signed by your CA.

### 5. Install the certificate and open the app (macOS)

```bash
./scripts/setup_client.sh mario
```

Imports `mario.crt` + `mario.key` into the macOS login Keychain (so Safari/Chrome can use them for client auth), trusts `ca.crt` as a root CA if it isn't already, then opens `https://localhost:5010/` in Safari — the browser will prompt you to pick the `mario` identity for the connection.

### 6. From any other device on the LAN

```
https://<server-local-ip>:5010
```

...will only work if that device has already imported a valid client certificate + key issued by your CA (steps 3 and 5, run for that device/user).

---

## Command reference

| Script | Purpose |
|---|---|
| `./scripts/init_ca.sh` | Create the CA (`ca.key`/`ca.crt`) and the server certificate. Run once. |
| `./scripts/add_user.sh <name>` | Issue a new client certificate, authorize `<name>` in `users.txt`, build `packages/<name>/` |
| `./scripts/setup_client.sh <name>` | Import `<name>`'s cert/key into macOS Keychain, trust the CA, open Safari |
| `./scripts/remove_user.sh <name>` | Revoke access: delete certs, delete `packages/<name>/`, remove from `users.txt`, remove from Keychain |
| `python3 scripts/integrity_check.py <file> <sig> <cert>` | Verify a downloaded file's signature offline |
| `python3 server.py` | Start the HTTPS server with mutual TLS enforced |

---

## Removing a user

```bash
./scripts/remove_user.sh mario
```

This deletes `mario`'s certificate/key/`.p12`, removes `packages/mario/`, strips `mario` from `users.txt`, and removes the identity from the macOS login Keychain. Note: `mario`'s certificate is not cryptographically revoked (no CRL/OCSP is maintained — see [limitations](#honest-limitations)) — access is cut via the `users.txt` authorization check on the very next request, not via certificate revocation.

---

## Project structure

```
Local_sharing_CHATeFILES/
├── certs/                    # PKI material — CA, server, and client keys/certs (NEVER commit real keys)
│   ├── myCA/                 # ca.key (trust root, keep offline), ca.crt
│   ├── myServer/              # server.key, server.crt (CN=localhost)
│   └── clients/               # <user>.key, <user>.crt per authorized user
├── packages/                 # Ready-to-hand-out bundles: <user>.crt + .key + ca.crt + README.txt
├── scripts/                  # init_ca.sh, add_user.sh, remove_user.sh, setup_client.sh, integrity_check.py
├── serverStuff/
│   ├── templates/            # index.html — chat + file list + signature/preview UI
│   ├── uploads/              # uploaded files + their <file>.sig signatures
│   └── chat.txt              # plaintext chat log
├── docs/screenshots/         # README images
├── server.py                 # Flask app + mutual-TLS HTTPS server
├── users.txt                 # authorization allow-list (CN values)
├── LICENSE                   # MIT
└── README.md
```

---

## Honest limitations

This is a hands-on security learning project, not a hardened production system. Worth knowing before you trust it with anything sensitive:

- **`certs/` and `packages/` contain real private keys once generated** and are excluded via `.gitignore` — if you fork/restructure this project, double-check they stay excluded before your first `git add`. Never commit real private keys to a public repo.
- **`app.secret_key = 'supersegreto'`** is hardcoded in `server.py`. Flask uses it to sign session cookies; a hardcoded secret means anyone with the source (i.e. anyone, since it's public on GitHub) could forge a session cookie. It doesn't bypass the mutual-TLS layer (you still need a valid client cert to reach any route), but it should be a random value from an environment variable in anything beyond a learning project.
- **No certificate revocation list (CRL/OCSP).** "Removing" a user only removes them from the `users.txt` authorization check — their certificate remains cryptographically valid until its 365-day expiry. Fine for a LAN tool among trusted people; not fine if you need instant, cryptographic revocation.
- **File signatures prove server provenance, not per-user authorship.** Every upload is signed with the *server's* key, so a signature tells you "this exact file passed through this server," not "user X uploaded it" (the chat log records the uploader by session, but that claim isn't itself signed).
- **The automation scripts (`setup_client.sh`, Keychain import/trust) are macOS-only.** Linux/Windows clients can still connect — you'd just import `<name>.crt`/`<name>.key` into the browser's certificate store manually.
- **`ca.key` sits on disk in `certs/myCA/`**, not in an HSM or offline vault. Anyone who reads that file can mint valid identities for this CA. Fine for a LAN among people you already trust; not a model to copy for anything bigger.

---

## Requirements

- Python 3 (`pip install flask pyopenssl cryptography`)
- OpenSSL (CLI)
- macOS (for the Keychain-based automation in `setup_client.sh` / `remove_user.sh`) — the server and manual client setup work anywhere
- A shared LAN/Wi-Fi network

---

## License

MIT — see [LICENSE](LICENSE).
