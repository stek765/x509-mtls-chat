# Client/Server Restructure Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Split the repo's flat `scripts/` folder into role-scoped `server/` (host-only tooling) and `client/` (the one script a friend runs), replace one-name-at-a-time user creation with an interactive batch loop, fold CA setup and server startup into a single command, and eliminate every remaining manual step (`chmod +x`, moving files by hand) short of the physical out-of-band transfer.

**Architecture:** `server/setup.sh` creates the CA/server cert (idempotent) and starts `python3 server.py` (new terminal if available, backgrounded with the exact stop command otherwise). `server/add_users.sh` loops asking for friend names, creating each identity and calling `server/msg_for_client.sh <name>` to build `handoff/<name>/` — a self-contained folder containing a fresh copy of `client/setup_client.sh`. Everything is invoked via `bash <script>.sh`, so no executable bit is ever required. `server/remove_user.sh` stays a targeted, non-interactive single-name command. The README gets a short, role-scoped "Quick start" section; all deeper content moves below it, updated to the new paths.

**Tech Stack:** Bash (existing scripts, relocated/rewritten), Python 3 stdlib `socket` (IP detection, already established pattern), `osascript`/`gnome-terminal`/`konsole`/`xterm` (best-effort terminal spawning, new in this plan).

## Global Constraints

- No change to the PKI/mTLS trust model, CA hierarchy, or the `users.txt` authorization check.
- No change to `server.py`'s chat/file-sharing application logic — this plan does not modify `server.py` at all (it already prints its own LAN-IP banner from a prior redesign; `server/setup.sh` duplicates that detection independently in bash, an already-established intentional pattern in this codebase).
- Every script is invoked as `bash <script>.sh`, never `./<script>.sh` — no step in this plan may require `chmod +x` on a script handed to anyone.
- `server/remove_user.sh` stays single-name, non-interactive (`bash server/remove_user.sh <name>`) — removal is deliberately not part of the interactive batch loop.
- A friend must never need to clone this repository — `handoff/<name>/` stays fully self-contained (cert/key/p12/ca.crt/`server_address.txt`/a copy of `setup_client.sh`).
- No automated test suite exists in this project and none is introduced; verification is manual throughout, consistent with prior work on this repo.

---

### Task 1: `server/setup.sh` — CA/server-cert bootstrap + auto-start

**Files:**
- Create: `server/setup.sh`
- Delete: `scripts/init_ca.sh`

**Interfaces:**
- Produces: an idempotent script invoked as `bash server/setup.sh` with no arguments. On success it leaves `certs/myCA/ca.crt`/`ca.key` and `certs/myServer/server.crt`/`server.key` in place (creating them only if absent, after a confirm prompt if they already exist) and either has a new terminal window running `python3 server.py`, or has backgrounded it and printed the real PID plus the exact `kill <PID>` command. No later task depends on this script's internals — `server/add_users.sh` (Task 3) only depends on the CA files it leaves behind, which is the same file layout the current `scripts/init_ca.sh` already produces.

- [ ] **Step 1: Write `server/setup.sh`**

```bash
#!/bin/bash

# Crea la CA locale + il certificato del server (se non esistono già) e
# avvia il server: in un nuovo terminale grafico se possibile, altrimenti
# in background, stampando il comando esatto per fermarlo.
#
# Uso: bash server/setup.sh   (non serve chmod +x, safe da rilanciare)

BASE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CA_DIR="$BASE_DIR/certs/myCA"
CERTS_DIR="$BASE_DIR/certs"
PORT=5010

CA_KEY="$CA_DIR/ca.key"
CA_CERT="$CA_DIR/ca.crt"
SERVER_KEY="$CERTS_DIR/myServer/server.key"
SERVER_CSR="$CERTS_DIR/myServer/server.csr"
SERVER_CERT="$CERTS_DIR/myServer/server.crt"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; NC='\033[0m'

# === Crea la CA + certificato server, se non esistono già ===
if [ -f "$CA_KEY" ] || [ -f "$CA_CERT" ]; then
  echo -e "${YELLOW}[WARN]${NC} CA già esistente in $CA_DIR"
  read -p "Vuoi sovrascrivere la CA? Invalida TUTTI i certificati client esistenti [y/N]: " confirm
  if [[ "$confirm" == "y" || "$confirm" == "Y" ]]; then
    rm -f "$CA_KEY" "$CA_CERT" "$SERVER_KEY" "$SERVER_CSR" "$SERVER_CERT"
  else
    echo -e "${CYAN}[INFO]${NC} CA esistente mantenuta, salto la creazione."
  fi
fi

if [ ! -f "$CA_CERT" ]; then
  mkdir -p "$CA_DIR" "$CERTS_DIR/myServer"

  openssl genrsa -out "$CA_KEY" 4096
  openssl req -x509 -new -nodes -key "$CA_KEY" \
    -sha256 -days 3650 \
    -out "$CA_CERT" \
    -subj "/C=XX/ST=Cyberspace/L=Night City/O=Cypherpunk Collective/OU=Root Trust Authority/CN=GhostShell Root CA"
  echo -e "${GREEN}[OK]${NC} CA inizializzata in $CA_DIR"

  openssl genrsa -out "$SERVER_KEY" 2048
  openssl req -new -key "$SERVER_KEY" \
    -out "$SERVER_CSR" \
    -subj "/C=XX/ST=Cyberspace/L=Night City/O=Cypherpunk Collective/OU=Edge Node/CN=localhost"
  openssl x509 -req -in "$SERVER_CSR" \
    -CA "$CA_CERT" -CAkey "$CA_KEY" -CAcreateserial \
    -out "$SERVER_CERT" -days 825 -sha256
  echo -e "${GREEN}[OK]${NC} Certificato server firmato e generato in $CERTS_DIR"
fi

# === Rileva l'IP LAN e lo stampa ===
LOCAL_IP=$(python3 -c "
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
try:
    s.connect(('8.8.8.8', 80))
    print(s.getsockname()[0])
except OSError:
    print('127.0.0.1')
finally:
    s.close()
")
echo -e "${CYAN}[INFO]${NC} Server raggiungibile su https://$LOCAL_IP:$PORT"

# === Avvia il server, in un nuovo terminale se possibile ===
RUN_CMD="cd '$BASE_DIR' && python3 server.py"
OS="$(uname -s)"

start_in_terminal() {
  if [ "$OS" = "Darwin" ] && command -v osascript >/dev/null 2>&1; then
    osascript -e "tell application \"Terminal\" to do script \"$RUN_CMD\"" >/dev/null 2>&1 && return 0
    return 1
  elif [ "$OS" = "Linux" ]; then
    if command -v gnome-terminal >/dev/null 2>&1; then
      gnome-terminal -- bash -c "$RUN_CMD; exec bash" && return 0
    elif command -v konsole >/dev/null 2>&1; then
      konsole -e bash -c "$RUN_CMD; exec bash" && return 0
    elif command -v xterm >/dev/null 2>&1; then
      xterm -e bash -c "$RUN_CMD; exec bash" && return 0
    fi
  fi
  return 1
}

if start_in_terminal; then
  echo -e "${GREEN}[OK]${NC} Server avviato in un nuovo terminale."
else
  cd "$BASE_DIR"
  nohup python3 server.py >/dev/null 2>&1 &
  SERVER_PID=$!
  disown
  echo -e "${GREEN}[OK]${NC} Nessun terminale grafico disponibile: server avviato in background (PID $SERVER_PID)."
  echo -e "${CYAN}[INFO]${NC} Per fermarlo: kill $SERVER_PID"
fi
```

- [ ] **Step 2: Syntax check** (no `chmod +x` step here — invocation is always `bash server/setup.sh`, which needs no executable bit; create the `server/` directory if it doesn't exist yet)

```bash
mkdir -p server
bash -n server/setup.sh && echo "syntax OK"
```
Expected: `syntax OK`

- [ ] **Step 3: Verify the idempotent-CA path (non-destructive) — this machine already has a CA from prior work**

```bash
bash server/setup.sh
```
Expected: prints `[WARN] CA già esistente in .../certs/myCA`, prompts to overwrite — answer `n` (just press Enter). Confirms it does NOT delete the existing CA (`ls certs/myCA/ca.crt` still present afterward), then prints `[INFO] Server raggiungibile su https://<your-LAN-ip>:5010`, then either opens a new terminal running the server or prints `[OK] ... server avviato in background (PID <N>)` + `[INFO] Per fermarlo: kill <N>`. If it started in the background, actually run the printed `kill <N>` command and confirm the process is gone (`ps -p <N>` reports nothing).

- [ ] **Step 4: Delete the old script it replaces**

```bash
rm scripts/init_ca.sh
```

- [ ] **Step 5: Commit**

```bash
git add server/setup.sh
git add -u scripts/init_ca.sh
git commit -m "Add server/setup.sh: idempotent CA/server-cert bootstrap that also starts the server"
```

---

### Task 2: `server/msg_for_client.sh` — build/refresh a friend's handoff kit

**Files:**
- Create: `server/msg_for_client.sh`
- Delete: `scripts/package_client.sh`

**Interfaces:**
- Consumes: `certs/clients/<name>.crt/.key/.p12` and `certs/myCA/ca.crt` (already present on this machine from prior work), and `client/setup_client.sh` (Task 5 — for this task's own manual verification step, use the CURRENT `scripts/setup_client.sh` as the copy source if Task 5 hasn't run yet in your working order; the code below reads from `client/setup_client.sh`, so if you run this task before Task 5 exists, temporarily `mkdir -p client && cp scripts/setup_client.sh client/setup_client.sh` first just to unblock your own verification — Task 5 will overwrite it properly).
- Produces: `handoff/<name>/` containing `<name>.crt/.key/.p12`, `ca.crt`, `server_address.txt` (`host:port` format), a copy of `client/setup_client.sh`, and `README.txt`. Task 3's `add_users.sh` calls this script by name for every friend it creates; Task 5's `client/setup_client.sh` is what ends up copied into every kit.

- [ ] **Step 1: Write `server/msg_for_client.sh`**

```bash
#!/bin/bash

# Costruisce (o aggiorna) il kit autosufficiente da consegnare a un amico:
# handoff/<name>/ con certificati, CA, indirizzo del server e una copia
# dello script client, cosi' la cartella funziona ovunque venga spostata.
# Richiamato automaticamente da add_users.sh per ogni nome; rilancialo da
# solo per aggiornare l'indirizzo del server, senza toccare i certificati.

USERNAME="$1"
OVERRIDE_ADDRESS="$2"
BASE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CLIENTS_DIR="$BASE_DIR/certs/clients"
CA_CERT="$BASE_DIR/certs/myCA/ca.crt"
HANDOFF_DIR="$BASE_DIR/handoff/$USERNAME"
PORT=5010

RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; NC='\033[0m'

if [ -z "$USERNAME" ]; then
  echo -e "${RED}[ERROR]${NC} Inserisci un nome utente"
  echo "Esempio: bash server/msg_for_client.sh mario"
  exit 1
fi

if [ ! -f "$CLIENTS_DIR/$USERNAME.crt" ] || [ ! -f "$CLIENTS_DIR/$USERNAME.key" ] || [ ! -f "$CLIENTS_DIR/$USERNAME.p12" ] || [ ! -f "$CA_CERT" ]; then
  echo -e "${RED}[ERROR]${NC} Identita' '$USERNAME' non trovata. Aggiungila prima con:"
  echo "   bash server/add_users.sh"
  exit 1
fi

# === Determina l'indirizzo server:porta ===
if [ -n "$OVERRIDE_ADDRESS" ]; then
  SERVER_ADDRESS="$OVERRIDE_ADDRESS"
else
  LOCAL_IP=$(python3 -c "
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
try:
    s.connect(('8.8.8.8', 80))
    print(s.getsockname()[0])
except OSError:
    print('127.0.0.1')
finally:
    s.close()
")
  SERVER_ADDRESS="$LOCAL_IP:$PORT"
  if [ "$LOCAL_IP" = "127.0.0.1" ]; then
    echo -e "${CYAN}[INFO]${NC} Impossibile rilevare l'IP di rete, uso 127.0.0.1 (solo per test sulla stessa macchina)."
    echo "   Se serve un indirizzo specifico: bash server/msg_for_client.sh $USERNAME <ip>:<porta>"
  fi
fi

mkdir -p "$HANDOFF_DIR"
cp "$CLIENTS_DIR/$USERNAME.crt" "$HANDOFF_DIR/"
cp "$CLIENTS_DIR/$USERNAME.key" "$HANDOFF_DIR/"
cp "$CLIENTS_DIR/$USERNAME.p12" "$HANDOFF_DIR/"
cp "$CA_CERT" "$HANDOFF_DIR/"
cp "$BASE_DIR/client/setup_client.sh" "$HANDOFF_DIR/setup_client.sh"
echo "$SERVER_ADDRESS" > "$HANDOFF_DIR/server_address.txt"

cat > "$HANDOFF_DIR/README.txt" <<EOF
Welcome, $USERNAME.

You've received a secure authentication package. This folder is
self-contained: you can move it anywhere on your machine before using it.

It contains:
- $USERNAME.crt      : Your client certificate
- $USERNAME.key      : Your private key
- $USERNAME.p12      : Cert + key bundled together (empty password), for browsers
                        that only accept PKCS#12 import (Firefox, Chrome on Linux)
- ca.crt              : The CA certificate to authenticate the server
- server_address.txt  : Where the server is (host:port)
- setup_client.sh     : Run this from inside this folder, no arguments needed:
                            bash setup_client.sh
- README.txt          : This file

Need help? Contact your system administrator.
EOF

echo -e "${GREEN}[OK]${NC} Kit pronto in handoff/$USERNAME/ (indirizzo server: $SERVER_ADDRESS)"
```

- [ ] **Step 2: Syntax check** (no `chmod +x` — always invoked as `bash server/msg_for_client.sh`)

```bash
bash -n server/msg_for_client.sh && echo "syntax OK"
```
Expected: `syntax OK`

- [ ] **Step 3: Verify against an existing identity (this machine already has `marco` in `certs/clients/` from prior work)**

If `client/setup_client.sh` doesn't exist yet in your working order, unblock yourself first:
```bash
mkdir -p client && cp scripts/setup_client.sh client/setup_client.sh
```
Then:
```bash
bash server/msg_for_client.sh marco
ls handoff/marco/
cat handoff/marco/server_address.txt
```
Expected: `ls` lists `README.txt  ca.crt  marco.crt  marco.key  marco.p12  server_address.txt  setup_client.sh`, and `server_address.txt` contains a real LAN IP (not `localhost`), `:5010`.

- [ ] **Step 4: Verify the override argument**

```bash
bash server/msg_for_client.sh marco 10.0.0.99:5010
cat handoff/marco/server_address.txt
bash server/msg_for_client.sh marco
```
Expected: first `cat` shows `10.0.0.99:5010`; the final re-run restores the real detected IP.

- [ ] **Step 5: Delete the old script it replaces**

```bash
rm scripts/package_client.sh
```

- [ ] **Step 6: Commit**

```bash
git add server/msg_for_client.sh
git add -u scripts/package_client.sh
git commit -m "Add server/msg_for_client.sh: build/refresh a friend's handoff kit"
```

---

### Task 3: `server/add_users.sh` — interactive batch onboarding

**Files:**
- Create: `server/add_users.sh`
- Delete: `scripts/add_user.sh`

**Interfaces:**
- Consumes: `server/msg_for_client.sh <name>` (Task 2, already implemented).
- Produces: no interface consumed by later tasks in this plan — this is one of the two commands documented in Task 7's README rewrite as the host-facing onboarding step.

- [ ] **Step 1: Write `server/add_users.sh`**

```bash
#!/bin/bash

# Aggiunge amici in loop: chiede un nome, crea la sua identita' e il suo
# kit in handoff/<nome>/, poi richiede il prossimo nome. Invio vuoto per
# finire.

BASE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CLIENTS_DIR="$BASE_DIR/certs/clients"
CERTS_DIR="$BASE_DIR/certs/myCA"
CA_CERT="$CERTS_DIR/ca.crt"
CA_KEY="$CERTS_DIR/ca.key"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; NC='\033[0m'

if [ ! -f "$CA_CERT" ] || [ ! -f "$CA_KEY" ]; then
  echo -e "${RED}[ERROR]${NC} CA non trovata. Esegui prima:"
  echo "   bash server/setup.sh"
  exit 1
fi

mkdir -p "$CLIENTS_DIR"
ADDED=0

while true; do
  read -p "Nome del prossimo amico da aggiungere (invio vuoto per finire): " USERNAME
  [ -z "$USERNAME" ] && break

  if [ -f "$CLIENTS_DIR/$USERNAME.crt" ]; then
    echo -e "${YELLOW}[WARN]${NC} '$USERNAME' esiste già, salto."
    continue
  fi

  # === Crea chiave e richiesta di firma (CSR) ===
  openssl genrsa -out "$CLIENTS_DIR/$USERNAME.key" 2048
  openssl req -new -key "$CLIENTS_DIR/$USERNAME.key" \
    -out "$CLIENTS_DIR/$USERNAME.csr" \
    -subj "/C=XX/ST=Cyberspace/L=Night City/O=Cypherpunk Collective/OU=Field Operative/CN=$USERNAME"

  # === Firma la CSR con la CA (extendedKeyUsage = clientAuth, richiesto da browser/OS) ===
  EXT_FILE="$(mktemp)"
  echo "extendedKeyUsage = clientAuth" > "$EXT_FILE"
  openssl x509 -req -in "$CLIENTS_DIR/$USERNAME.csr" \
    -CA "$CA_CERT" -CAkey "$CA_KEY" -CAcreateserial \
    -out "$CLIENTS_DIR/$USERNAME.crt" -days 365 -sha256 \
    -extfile "$EXT_FILE"
  rm "$EXT_FILE"

  # === Esporta un bundle PKCS#12 (cert + chiave + CA), password vuota ===
  openssl pkcs12 -export \
    -inkey "$CLIENTS_DIR/$USERNAME.key" \
    -in "$CLIENTS_DIR/$USERNAME.crt" \
    -certfile "$CA_CERT" \
    -name "$USERNAME" \
    -out "$CLIENTS_DIR/$USERNAME.p12" \
    -passout pass:

  echo "$USERNAME" >> "$BASE_DIR/users.txt"
  rm "$CLIENTS_DIR/$USERNAME.csr"

  "$BASE_DIR/server/msg_for_client.sh" "$USERNAME"
  ADDED=$((ADDED + 1))
done

echo -e "${GREEN}[OK]${NC} Fatto. Amici aggiunti in questa sessione: $ADDED"
```

- [ ] **Step 2: Syntax check** (no `chmod +x` — always invoked as `bash server/add_users.sh`)

```bash
bash -n server/add_users.sh && echo "syntax OK"
```
Expected: `syntax OK`

- [ ] **Step 3: Verify the full interactive loop with fresh test names**

```bash
printf 'restructtest1\nrestructtest2\n\n' | bash server/add_users.sh
```
Expected output ends with `[OK] Fatto. Amici aggiunti in questa sessione: 2`. Then:
```bash
ls handoff/restructtest1/ handoff/restructtest2/
grep -c "restructtest1\|restructtest2" users.txt
```
Expected: both `ls` calls show the full 7-item kit; `grep -c` reports `2`.

- [ ] **Step 4: Verify the duplicate-name guard doesn't exit the loop**

```bash
printf 'restructtest1\nrestructtest3\n\n' | bash server/add_users.sh
```
Expected: prints `[WARN] 'restructtest1' esiste già, salto.` and continues to create `restructtest3` successfully, ending with `[OK] Fatto. Amici aggiunti in questa sessione: 1`.

- [ ] **Step 5: Clean up all three test identities**

```bash
for n in restructtest1 restructtest2 restructtest3; do bash scripts/remove_user.sh "$n" 2>/dev/null || bash server/remove_user.sh "$n"; done
ls handoff/ | grep restructtest || echo "clean"
```
(Use whichever of `scripts/remove_user.sh` or `server/remove_user.sh` exists at this point in your working order — Task 4 relocates it.)
Expected final line: `clean`.

- [ ] **Step 6: Delete the old script it replaces**

```bash
rm scripts/add_user.sh
```

- [ ] **Step 7: Commit**

```bash
git add server/add_users.sh
git add -u scripts/add_user.sh
git commit -m "Add server/add_users.sh: interactive batch onboarding loop"
```

---

### Task 4: `server/remove_user.sh` — relocate, point at `handoff/`

**Files:**
- Create: `server/remove_user.sh`
- Delete: `scripts/remove_user.sh`

**Interfaces:**
- Produces: `bash server/remove_user.sh <name>` — same behavior as the current `scripts/remove_user.sh`, just pointed at `handoff/<name>/` instead of `packages/<name>/`. No other task depends on this beyond Task 3's Step 5 cleanup (which falls back to whichever path exists).

- [ ] **Step 1: Write `server/remove_user.sh`**

```bash
#!/bin/bash

# Rimuove un utente, i suoi certificati e la sua identita' dal trust store
# del sistema operativo (macOS Keychain, o NSS su Linux).

USERNAME="$1"
BASE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CLIENTS_DIR="$BASE_DIR/certs/clients"
HANDOFF_DIR="$BASE_DIR/handoff"
USERS_FILE="$BASE_DIR/users.txt"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; NC='\033[0m'

if [ -z "$USERNAME" ]; then
  echo -e "${RED}[ERROR]${NC} Inserisci un nome utente da rimuovere"
  echo "Esempio: bash server/remove_user.sh stefano"
  exit 1
fi

echo -e "${YELLOW}[WARN]${NC} Rimozione dell'utente: $USERNAME..."

# === Rimuovi certificati e chiavi ===
rm -f "$CLIENTS_DIR/$USERNAME.key"
rm -f "$CLIENTS_DIR/$USERNAME.crt"
rm -f "$CLIENTS_DIR/$USERNAME.p12"
rm -rf "$HANDOFF_DIR/$USERNAME"

echo -e "${CYAN}[INFO]${NC} File in $CLIENTS_DIR e $HANDOFF_DIR rimossi"

# === Rimuovi dal file users.txt ===
if [ -f "$USERS_FILE" ]; then
  grep -v "^$USERNAME\$" "$USERS_FILE" > "$USERS_FILE.tmp" && mv "$USERS_FILE.tmp" "$USERS_FILE"
  echo -e "${CYAN}[INFO]${NC} Rimosso $USERNAME da $(basename "$USERS_FILE")"
fi

# === Rimuovi l'identità dal trust store del sistema operativo ===
OS="$(uname -s)"

if [ "$OS" = "Darwin" ]; then
  security delete-certificate -c "$USERNAME" ~/Library/Keychains/login.keychain-db 2>/dev/null && \
    echo -e "${CYAN}[INFO]${NC} Certificato $USERNAME rimosso dal portachiavi login"

  security delete-identity -s "$USERNAME" ~/Library/Keychains/login.keychain-db 2>/dev/null && \
    echo -e "${CYAN}[INFO]${NC} Chiave privata $USERNAME rimossa dal portachiavi login"

elif [ "$OS" = "Linux" ] && command -v certutil >/dev/null 2>&1; then
  NSSDB="$HOME/.pki/nssdb"
  certutil -D -d "sql:$NSSDB" -n "$USERNAME" 2>/dev/null && \
    echo -e "${CYAN}[INFO]${NC} Identità $USERNAME rimossa dal database NSS (Firefox/Chrome)"
fi

echo -e "${GREEN}[OK]${NC} Utente $USERNAME rimosso con successo"
```

- [ ] **Step 2: Syntax check** (no `chmod +x` — always invoked as `bash server/remove_user.sh`)

```bash
bash -n server/remove_user.sh && echo "syntax OK"
```
Expected: `syntax OK`

- [ ] **Step 3: Verify against a throwaway identity**

```bash
printf 'removaltest\n\n' | bash server/add_users.sh
ls handoff/ | grep removaltest
bash server/remove_user.sh removaltest
ls certs/clients/ handoff/ | grep removaltest || echo "clean"
grep removaltest users.txt || echo "not in users.txt"
```
Expected: the first `grep` shows `removaltest` present; the final two checks both confirm removal (`clean`, `not in users.txt`).

- [ ] **Step 4: Delete the old script it replaces**

```bash
rm scripts/remove_user.sh
```

- [ ] **Step 5: Commit**

```bash
git add server/remove_user.sh
git add -u scripts/remove_user.sh
git commit -m "Relocate remove_user.sh to server/, point it at handoff/ instead of packages/"
```

---

### Task 5: `client/setup_client.sh` (simplified) + `client/integrity_check.py`

**Files:**
- Create: `client/setup_client.sh`
- Create: `client/integrity_check.py`
- Delete: `scripts/setup_client.sh`
- Delete: `scripts/integrity_check.py`

**Interfaces:**
- Produces: `client/setup_client.sh` — the file every `handoff/<name>/` kit gets a copy of (Task 2's `msg_for_client.sh` already reads from `client/setup_client.sh`, so this task must land before any *real* kit is built for a friend, though Task 2's own verification worked around this with a temporary copy). `client/integrity_check.py` — unchanged logic, just relocated, and copied into every kit too so friends never depend on this repository.

- [ ] **Step 1: Write `client/setup_client.sh`** (the host-fallback path present in the prior redesign is removed here — the host now goes through `handoff/<their-own-name>/` exactly like any other friend, so `setup_client.sh` only ever resolves paths relative to its own directory)

```bash
#!/bin/bash

# Importa l'identita' client (certificato + chiave) nel trust store del
# sistema operativo (macOS Keychain, o NSS su Linux) e apre il browser
# sull'indirizzo del server. Lanciato SENZA ARGOMENTI da dentro la cartella
# ricevuta (handoff/<name>/): trova da solo il proprio certificato e
# l'indirizzo del server nei file accanto a se stesso.
#
# Uso: bash setup_client.sh   (non serve chmod +x)

KIT_DIR="$(cd "$(dirname "$0")" && pwd)"
PORT=5010

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; NC='\033[0m'

# === Determina il nome utente ===
USERNAME="$1"
if [ -z "$USERNAME" ]; then
  CRT_CANDIDATES=()
  for f in "$KIT_DIR"/*.crt; do
    [ -f "$f" ] || continue
    base="$(basename "$f")"
    [ "$base" = "ca.crt" ] && continue
    CRT_CANDIDATES+=("$base")
  done
  if [ ${#CRT_CANDIDATES[@]} -eq 1 ]; then
    USERNAME="${CRT_CANDIDATES[0]%.crt}"
  elif [ ${#CRT_CANDIDATES[@]} -eq 0 ]; then
    echo -e "${RED}[ERROR]${NC} Nessun certificato trovato in $KIT_DIR"
    echo "   Lancia questo script da dentro la cartella che hai ricevuto"
    echo "   (deve contenere <nome>.crt, <nome>.key, ca.crt)."
    exit 1
  else
    echo -e "${RED}[ERROR]${NC} Trovati piu' certificati in $KIT_DIR, specifica quale usare:"
    printf '   %s\n' "${CRT_CANDIDATES[@]}"
    echo "Esempio: bash setup_client.sh nome   (senza estensione .crt)"
    exit 1
  fi
fi

CERT_FILE="$KIT_DIR/$USERNAME.crt"
KEY_FILE="$KIT_DIR/$USERNAME.key"
P12_FILE="$KIT_DIR/$USERNAME.p12"
CA_CERT="$KIT_DIR/ca.crt"
ADDRESS_FILE="$KIT_DIR/server_address.txt"
SERVER_OVERRIDE="$2"

if [ ! -f "$CERT_FILE" ] || [ ! -f "$KEY_FILE" ] || [ ! -f "$CA_CERT" ]; then
  echo -e "${RED}[ERROR]${NC} File mancanti. Assicurati che esistano, accanto a questo script:"
  echo "   - $CERT_FILE"
  echo "   - $KEY_FILE"
  echo "   - $CA_CERT"
  echo ""
  echo "   Questo script va lanciato da DENTRO la cartella che hai ricevuto"
  echo "   (quella con dentro <nome>.crt, <nome>.key, ca.crt), senza spostarlo altrove."
  exit 1
fi

# === Determina l'indirizzo del server ===
if [ -n "$SERVER_OVERRIDE" ]; then
  SERVER_ADDRESS="$SERVER_OVERRIDE"
elif [ -f "$ADDRESS_FILE" ]; then
  SERVER_ADDRESS="$(cat "$ADDRESS_FILE")"
else
  echo -e "${YELLOW}[WARN]${NC} server_address.txt non trovato, uso localhost:$PORT"
  echo "   Se il server e' su un'altra macchina: bash setup_client.sh $USERNAME <ip>:<porta>"
  SERVER_ADDRESS="localhost:$PORT"
fi

# === Spiega l'azione, poi chiede conferma prima di ogni passo con password ===
confirm_step() {
  local message="$1"
  local default="$2"  # "Y" oppure "N"
  local prompt="[Y/n]"
  [ "$default" = "N" ] && prompt="[y/N]"
  echo -e "${CYAN}[INFO]${NC} $message"
  read -p "   Procedere? $prompt: " answer
  if [ "$default" = "Y" ]; then
    [[ "$answer" == "n" || "$answer" == "N" ]] && return 1 || return 0
  else
    [[ "$answer" == "y" || "$answer" == "Y" ]] && return 0 || return 1
  fi
}

# === Verifica se il server e' già in ascolto (con o senza netcat) ===
port_open() {
  local host="${SERVER_ADDRESS%%:*}"
  local port="${SERVER_ADDRESS##*:}"
  if command -v nc >/dev/null 2>&1; then
    nc -z -w 2 "$host" "$port" 2>/dev/null
  else
    (exec 3<>"/dev/tcp/$host/$port") 2>/dev/null && exec 3<&- 3>&-
  fi
}

# === macOS: rileva i browser installati e chiede quale usare con un popup nativo ===
pick_browser_macos() {
  local names=("Safari" "Google Chrome" "Brave Browser" "Firefox" "Microsoft Edge" "Arc" "Opera")
  local candidates=()
  for name in "${names[@]}"; do
    if [ -d "/Applications/$name.app" ] || [ -d "/System/Applications/$name.app" ]; then
      candidates+=("$name")
    fi
  done

  if [ ${#candidates[@]} -le 1 ] || ! command -v osascript >/dev/null 2>&1; then
    echo "${candidates[0]:-Safari}"
    return
  fi

  local as_list="" c choice
  for c in "${candidates[@]}"; do
    as_list+="\"$c\","
  done
  as_list="${as_list%,}"

  choice=$(osascript -e "choose from list {${as_list}} with prompt \"Quale browser vuoi aprire per l'utente $USERNAME?\" with title \"Local Sharing\" default items {\"Safari\"}" 2>/dev/null)

  if [ -z "$choice" ] || [ "$choice" = "false" ]; then
    echo "Safari"
  else
    echo "$choice"
  fi
}

open_browser() {
  if port_open; then
    if [ "$OS" = "Darwin" ]; then
      local browser
      browser="$(pick_browser_macos)"
      echo -e "${CYAN}[INFO]${NC} Apro https://$SERVER_ADDRESS/ in $browser..."
      open -a "$browser" "https://$SERVER_ADDRESS/"
    else
      echo -e "${CYAN}[INFO]${NC} Apro https://$SERVER_ADDRESS/ ..."
      xdg-open "https://$SERVER_ADDRESS/" >/dev/null 2>&1 || \
        echo -e "${CYAN}[INFO]${NC} Apri manualmente https://$SERVER_ADDRESS/ nel browser"
    fi
  else
    echo -e "${YELLOW}[WARN]${NC} Nessun server in ascolto su $SERVER_ADDRESS"
    echo "    Chiedi all'host di avviarlo con: bash server/setup.sh"
    echo "    Poi apri manualmente https://$SERVER_ADDRESS/ (o rilancia questo script)"
  fi
}

OS="$(uname -s)"

if [ "$OS" = "Darwin" ]; then

  if confirm_step "Importo $USERNAME.crt e $USERNAME.key nel Portachiavi di login (necessario perche' il browser possa presentare la tua identita'). Potrebbe chiedere la password del Mac." "Y"; then
    security import "$CERT_FILE" -k ~/Library/Keychains/login.keychain-db -T /Applications/Safari.app && \
      echo -e "${GREEN}[OK]${NC} Certificato $USERNAME.crt importato" || \
      echo -e "${CYAN}[INFO]${NC} Certificato $USERNAME.crt già presente o non importabile"

    security import "$KEY_FILE" -k ~/Library/Keychains/login.keychain-db -T /Applications/Safari.app && \
      echo -e "${GREEN}[OK]${NC} Chiave privata $USERNAME.key importata" || \
      echo -e "${CYAN}[INFO]${NC} Chiave privata $USERNAME.key già presente o non importabile"
  else
    echo -e "${YELLOW}[WARN]${NC} Import Keychain saltato: il browser non potra' presentare la tua identita'."
  fi

  CA_HASH=$(openssl x509 -noout -in "$CA_CERT" -fingerprint -sha1 | cut -d= -f2)
  IS_CA_TRUSTED=$(security find-certificate -a -Z /Library/Keychains/System.keychain | grep -i "$CA_HASH")

  if [ -n "$IS_CA_TRUSTED" ]; then
    echo -e "${CYAN}[INFO]${NC} CA già presente come trusted. Salto aggiunta."
  elif confirm_step "Aggiungo la CA al trust store di sistema (necessario perche' il browser fidi il server su macOS). Chiedera' la password di amministrazione." "Y"; then
    if sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain "$CA_CERT" 2>/dev/null; then
      echo -e "${GREEN}[OK]${NC} CA aggiunta con fiducia al sistema"
    else
      echo -e "${YELLOW}[WARN]${NC} Non e' stato possibile aggiungere la CA al trust store di sistema (permessi insufficienti?). Il browser potrebbe segnalare un certificato non fidato."
    fi
  else
    echo -e "${YELLOW}[WARN]${NC} Trust della CA saltato: il browser potrebbe segnalare un certificato non fidato."
  fi

  open_browser

elif [ "$OS" = "Linux" ]; then

  NSSDB="$HOME/.pki/nssdb"

  if ! command -v certutil >/dev/null 2>&1; then
    echo -e "${YELLOW}[WARN]${NC} 'certutil' non trovato: installa il pacchetto NSS tools"
    echo "    Debian/Ubuntu: sudo apt install libnss3-tools"
    echo "    Fedora:        sudo dnf install nss-tools"
    echo "    Arch:          sudo pacman -S nss"
    echo -e "${CYAN}[INFO]${NC} In alternativa importa manualmente $P12_FILE dal gestore certificati del browser"
  elif confirm_step "Importo la CA e la tua identita' ($USERNAME.p12) nel database NSS condiviso da Firefox e Chrome/Chromium (~/.pki/nssdb). Necessario perche' il browser funzioni." "Y"; then
    mkdir -p "$NSSDB"
    [ -f "$NSSDB/cert9.db" ] || certutil -N -d "sql:$NSSDB" --empty-password

    if certutil -L -d "sql:$NSSDB" -n "LocalCA" >/dev/null 2>&1; then
      echo -e "${CYAN}[INFO]${NC} CA già presente nel database NSS. Salto aggiunta."
    else
      certutil -A -d "sql:$NSSDB" -n "LocalCA" -t "C,," -i "$CA_CERT" && \
        echo -e "${GREEN}[OK]${NC} CA aggiunta come trusted nel database NSS (Firefox/Chrome)" || \
        echo -e "${YELLOW}[WARN]${NC} Impossibile aggiungere la CA al database NSS"
    fi

    if [ -f "$P12_FILE" ] && command -v pk12util >/dev/null 2>&1; then
      if certutil -L -d "sql:$NSSDB" -n "$USERNAME" >/dev/null 2>&1; then
        echo -e "${CYAN}[INFO]${NC} Identità client $USERNAME già presente nel database NSS"
      else
        pk12util -d "sql:$NSSDB" -i "$P12_FILE" -W "" && \
          echo -e "${GREEN}[OK]${NC} Identità client $USERNAME importata nel database NSS" || \
          echo -e "${YELLOW}[WARN]${NC} Import del bundle .p12 fallito — importalo manualmente dal browser"
      fi
    else
      echo -e "${YELLOW}[WARN]${NC} Bundle $USERNAME.p12 o 'pk12util' non trovati: importa manualmente $P12_FILE"
    fi
  else
    echo -e "${YELLOW}[WARN]${NC} Import NSS saltato: il browser non fidera' il server e non potra' presentare la tua identita'."
  fi

  if command -v update-ca-certificates >/dev/null 2>&1; then
    if confirm_step "Aggiungo la CA al trust store di sistema Linux. Serve SOLO a strumenti da riga di comando come curl/wget: il browser funziona gia' senza. Chiedera' la password sudo." "N"; then
      if sudo cp "$CA_CERT" /usr/local/share/ca-certificates/local-sharing-ca.crt 2>/dev/null && sudo update-ca-certificates >/dev/null 2>&1; then
        echo -e "${GREEN}[OK]${NC} CA aggiunta al trust store di sistema"
      else
        echo -e "${YELLOW}[WARN]${NC} Permessi sudo insufficienti per il trust store di sistema: saltato (il browser funziona comunque)."
      fi
    fi
  elif command -v update-ca-trust >/dev/null 2>&1; then
    if confirm_step "Aggiungo la CA al trust store di sistema Linux. Serve SOLO a strumenti da riga di comando come curl/wget: il browser funziona gia' senza. Chiedera' la password sudo." "N"; then
      if sudo cp "$CA_CERT" /etc/pki/ca-trust/source/anchors/local-sharing-ca.crt 2>/dev/null && sudo update-ca-trust >/dev/null 2>&1; then
        echo -e "${GREEN}[OK]${NC} CA aggiunta al trust store di sistema"
      else
        echo -e "${YELLOW}[WARN]${NC} Permessi sudo insufficienti per il trust store di sistema: saltato (il browser funziona comunque)."
      fi
    fi
  fi

  open_browser

else
  echo -e "${YELLOW}[WARN]${NC} Sistema operativo non riconosciuto ($OS): automazione non disponibile."
  echo "    Importa manualmente $P12_FILE (o $CERT_FILE + $KEY_FILE) nel browser"
  echo "    e marca $CA_CERT come CA trusted, poi apri https://$SERVER_ADDRESS/"
fi
```

- [ ] **Step 2: Write `client/integrity_check.py`** (identical logic to the current `scripts/integrity_check.py` — this is a pure relocation, no behavior change)

```python
# Integrity Check Script server a verificare l'integrità dei file scaricati:
# UTILIZZO: python3 integrity_check.py <file> <firma.sig> <certificato_server.crt>

import sys
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding
from cryptography import x509

GREEN = "\033[0;32m"
RED = "\033[0;31m"
NC = "\033[0m"

def verify_signature(file_path, sig_path, cert_path):
    # 1. Carica il contenuto del file
    with open(file_path, 'rb') as f:
        file_data = f.read()

    # 2. Carica la firma
    with open(sig_path, 'rb') as f:
        signature = f.read()

    # 3. Carica il certificato in formato PEM
    with open(cert_path, 'rb') as f:
        cert_data = f.read()
        cert = x509.load_pem_x509_certificate(cert_data)
        public_key = cert.public_key()

    # 4. Verifica la firma
    try:
        public_key.verify(
            signature,
            file_data,
            padding.PKCS1v15(),
            hashes.SHA256()
        )
        print(f"{GREEN}[OK]{NC} Firma valida: il file è integro e autentico.")
    except Exception as e:
        print(f"{RED}[ERROR]{NC} Firma NON valida!")
        print(f"   Dettagli: {e}")

if __name__ == "__main__":
    if len(sys.argv) != 4:
        print("Uso: python3 integrity_check.py <file> <firma.sig> <certificato.crt>")
        sys.exit(1)

    file_path = sys.argv[1]
    sig_path = sys.argv[2]
    cert_path = sys.argv[3]

    verify_signature(file_path, sig_path, cert_path)
```

- [ ] **Step 3: Syntax-check the shell script and byte-compile the Python one**

```bash
bash -n client/setup_client.sh && echo "setup_client.sh syntax OK"
python3 -m py_compile client/integrity_check.py && echo "integrity_check.py compiles OK"
```
Expected: both `OK` lines.

- [ ] **Step 4: Rebuild `marco`'s kit now that the real `client/setup_client.sh` exists, and confirm it picked up this version, not a placeholder**

```bash
bash server/msg_for_client.sh marco
diff client/setup_client.sh handoff/marco/setup_client.sh && echo "kit copy matches source"
```
Expected: `diff` produces no output, then `kit copy matches source`.

- [ ] **Step 5: Non-mutating logic check for the removed host-fallback (confirm it's actually gone)**

```bash
grep -n "certs/clients" client/setup_client.sh || echo "no host-fallback references remain"
```
Expected: `no host-fallback references remain`.

- [ ] **Step 6: Delete the old scripts and the now-empty `scripts/` directory**

```bash
rm scripts/setup_client.sh scripts/integrity_check.py
rmdir scripts 2>/dev/null || echo "scripts/ not empty yet — check for leftover files from other tasks"
```

- [ ] **Step 7: Commit**

```bash
git add client/setup_client.sh client/integrity_check.py
git add -u scripts/setup_client.sh scripts/integrity_check.py
git commit -m "Move client-facing scripts to client/, drop the host-fallback path from setup_client.sh"
```

---

### Task 6: `.gitignore` update

**Files:**
- Modify: `.gitignore`

**Interfaces:** None — this only affects what git tracks.

- [ ] **Step 1: Update the ignore entry**

In `.gitignore`, change:
```
/packages
```
to:
```
/handoff
```
(Every other line stays the same: `*.DS_Store`, `/serverStuff/uploads`, `/serverStuff/chat.txt`, `/serverStuff/chat.db`, `/users.txt`, `/certs`, `*.pyc`, `__pycache__/`.)

- [ ] **Step 2: Verify `handoff/` is actually ignored and `scripts/`/`packages/` are gone**

```bash
git check-ignore -v handoff/marco || echo "NOT ignored — bug, fix before continuing"
ls scripts/ 2>/dev/null && echo "scripts/ still exists — should be gone after Tasks 1-5" || echo "scripts/ correctly removed"
```
Expected: `git check-ignore` prints the matching `.gitignore` line (proving it's ignored); the second check prints `scripts/ correctly removed`.

- [ ] **Step 3: Commit**

```bash
git add .gitignore
git commit -m "Track handoff/ instead of packages/ in .gitignore"
```

---

### Task 7: README.md restructure

**Files:**
- Modify: `README.md` (full-file replacement — the new layout touches references scattered across nearly every section)

**Interfaces:** None — documentation only.

- [ ] **Step 1: Replace the entire contents of `README.md`**

```markdown
# Local Sharing CHAT&FILES — Secure LAN Communication

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
![Platform](https://img.shields.io/badge/platform-Linux_%7C_macOS-blue)
![Python](https://img.shields.io/badge/python-3-blue)

![CA-signed mutual TLS authorization flow](docs/screenshots/x509-chat.svg)

**Local Sharing** is a self-hosted, local-first web app for chatting and exchanging files over a LAN — with **no accounts, no passwords, and no third-party servers**.

Instead of a username/password, every person who can connect holds an **X.509 client certificate** issued by a **private Certificate Authority (CA)** that you run yourself. The server only speaks TLS to clients that present a certificate signed by that CA (**mutual TLS**), and every file that gets uploaded is **digitally signed** by the server so recipients can prove it wasn't tampered with in transit or at rest.

This README explains — in detail — *how* and *why* it's secure: the certificate hierarchy, the mutual TLS handshake, the digital signature/verification flow, and what "private" actually means here (spoiler: it's closer to a private PKI than SSH-style TOFU — see [below](#is-this-really-tofu-like-ssh)).

---

## Table of contents

- [Security model at a glance](#security-model-at-a-glance)
- [Quick start](#quick-start)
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

## Quick start

**Received a folder from someone?** You're a friend, not the host — this is all you need:

```bash
cd <the folder you were given>
bash setup_client.sh
```

That's it — no `chmod`, no arguments to type. It finds your certificate, sets up your browser, explains anything it needs a password for before asking, and opens the chat.

**Hosting?** Two commands, run from the project folder:

```bash
bash server/setup.sh       # once per machine: creates the CA + server cert, starts the server
bash server/add_users.sh   # add as many friends as you want, one name at a time
```

`add_users.sh` asks for a name, builds that friend's folder, then asks for the next name — press Enter on an empty name to stop. Hand each friend their `handoff/<name>/` folder out-of-band (USB, AirDrop, in person — never email or chat).

Everything below is for understanding *why* this is secure, or for less common tasks (removing a friend, running headless over SSH, verifying a file's signature).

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
        Chat["chat.db (SQLite)<br/>group chat + 1:1 DMs"]
        Uploads["uploads/<br/>shared files, each with<br/>a .sig signature"]
    end

    ClientA -- "mTLS handshake" --> Server
    ClientB -- "mTLS handshake" --> Server
    Server -- "checks CN" --> Users
    Server -- "chat messages" --> Chat
    Server -- "signs + stores files" --> Uploads
```

Nothing here talks to the internet. The CA, the server, and every client identity are generated *on your machine* with `openssl`, entirely offline.

Once a client's certificate clears the mTLS handshake, it's authorized against `users.txt`, and from there the app is really just two features living behind that same authenticated session: **chat** — one shared group ("Chat generale," open to everyone in `users.txt`) plus 1:1 DMs between any two authorized users, stored in `chat.db` (SQLite) and polled by every connected browser — and **a signed file-sharing area** (every upload gets signed server-side with `server.key`, producing the matching `.sig` next to it in `uploads/`) — detailed in their own sections below.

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
  <img src="docs/screenshots/signature-column.png" alt="File list showing a 'firma digitale' (digital signature) link next to each uploaded file" width="620">
</p>

Each row is a file (e.g. `menu.pdf`); the **Firma** column links to `<file>.sig` whenever a matching signature exists next to it (`serverStuff/templates/index.html` only renders that link if `f + '.sig'` is present in the uploads folder). Concretely:

- The signature is produced with `openssl dgst -sha256 -sign server.key`, i.e. **RSASSA-PKCS1-v1_5 over a SHA-256 digest of the raw file bytes**, using the **server's** private key (not the uploader's — the guarantee here is "this file passed through and was recorded by *this* server," not "this specific user signed it").
- Anyone who has `server.crt` (public, safe to share — it lives in `certs/myServer/` on the host where the server is running) can verify that signature **without ever contacting the server again**, offline, even after the file has been copied elsewhere.
- A mismatch (wrong signature, or a file byte flipped after signing) makes verification fail loudly — that's the **integrity** guarantee.

## Verifying a file's signature yourself

Download both the file and its `.sig` (the "firma digitale" link) from the web UI, then run:

```bash
python3 client/integrity_check.py <file> <file>.sig certs/myServer/server.crt
```

Example:

```bash
python3 client/integrity_check.py menu.pdf menu.pdf.sig certs/myServer/server.crt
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

Walkthrough for a realistic scenario: you're hosting, and you want to talk to three friends in the shared group chat plus have a private 1:1 with a fourth. You can have this running in under 5 minutes.

### 1. Create your CA + server certificate, and start the server (once per machine)

```bash
bash server/setup.sh
```

Creates `certs/myCA/ca.key` + `ca.crt` (the trust root) and a CA-signed `certs/myServer/server.crt`/`server.key` (`CN=localhost`) if they don't already exist, then starts `python3 server.py`: in a new terminal window when one's available (macOS Terminal, or `gnome-terminal`/`konsole`/`xterm` on Linux), otherwise backgrounded — printing the exact `kill <PID>` command to stop it. Either way it prints the address (`https://<your-LAN-ip>:5010`) that anyone not on the same machine will use. Safe to re-run later: it detects an existing CA and asks before overwriting (which would invalidate every certificate already issued).

### 2. Add an identity for yourself and for each friend

```bash
bash server/add_users.sh
```

It asks for one name at a time — five identities total here: you + the three friends who'll share the group chat + the fourth you'll DM privately.

```
Nome del prossimo amico da aggiungere (invio vuoto per finire): stefano
Nome del prossimo amico da aggiungere (invio vuoto per finire): marco
Nome del prossimo amico da aggiungere (invio vuoto per finire): luca
Nome del prossimo amico da aggiungere (invio vuoto per finire): giulia
Nome del prossimo amico da aggiungere (invio vuoto per finire): andrea
Nome del prossimo amico da aggiungere (invio vuoto per finire):
```

Each name gets a CA-signed certificate, a `.p12` bundle, an entry in `users.txt`, and a ready-to-hand-out folder in `handoff/<name>/` (`<name>.crt`, `<name>.key`, `<name>.p12`, `ca.crt`, `setup_client.sh`, `server_address.txt`, `README.txt`).

### 3. Hand each friend their folder, out-of-band

AirDrop, a USB stick, in person — **never** email or an untrusted channel, since `handoff/<name>/` contains that person's private key. Each friend gets *only* their own folder, never anyone else's.

`handoff/<name>/` is a **self-contained kit** — it already has its own copy of the setup script and the server's current address baked in. Your friend can drop it anywhere on their machine.

If your server's network address changes after you've already handed out kits (you moved, restarted the router, switched Wi-Fi), refresh them without touching certificates:

```bash
bash server/msg_for_client.sh <name>
```

and re-send the updated `handoff/<name>/` folder.

### 4. Each friend installs their own certificate

From *inside* the folder they received:

```bash
bash setup_client.sh
```

No `chmod`, no name to type — it finds its own certificate next to it. Before touching anything in your system's trust store, it explains what it's about to do and why, and asks before each step (defaulting to proceed, except the curl/wget-only Linux system-store step, which defaults to skip). The script detects the OS and does the right thing:

- **macOS**: imports `<name>.crt` + `<name>.key` into the login Keychain, trusts `ca.crt` as a root CA if needed, then — if more than one browser is installed — pops up a native macOS dialog asking which one to open.
- **Linux**: imports `<name>.p12` into the shared NSS certificate database at `~/.pki/nssdb` (read by Firefox and Chrome/Chromium) via `certutil`/`pk12util`, and trusts `ca.crt` in the system CA store too. Requires `libnss3-tools` (Debian/Ubuntu), `nss-tools` (Fedora), or `nss` (Arch).

### 5. Everyone opens the app and picks their identity

```
https://<server-local-ip>:5010
```

The browser will prompt for which client identity to present — each person picks their own. From inside the app: **"Chat generale"** is already shared automatically by everyone in `users.txt`, so that's where you talk to the three friends in the group. For the private 1:1 with the fourth friend, click **+** in the sidebar and pick their name to open a DM.

### Two things worth knowing before you start

- **This is LAN-only by design.** Everyone needs to be on the same Wi-Fi/local network as the machine running `server.py` (or reach it over a VPN you've set up yourself — port-forwarding it to the internet is not a supported or recommended use of this project).
- **"Chat generale" isn't selective.** Anyone you authorize with `server/add_users.sh` can see and use it — there's no way to give three people a group chat that's hidden from a fourth authorized user. Only 1:1 DMs are scoped to their two participants. If you need multiple *selective* group chats, that's a bigger change to the data model (see [Honest limitations](#honest-limitations)) — not built here.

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

- **`certs/` and `handoff/` contain real private keys once generated** and are excluded via `.gitignore` — if you fork/restructure this project, double-check they stay excluded before your first `git add`. Never commit real private keys to a public repo.
- **`app.secret_key = 'supersegreto'`** is hardcoded in `server.py`. Flask uses it to sign session cookies; a hardcoded secret means anyone with the source (i.e. anyone, since it's public on GitHub) could forge a session cookie. It doesn't bypass the mutual-TLS layer (you still need a valid client cert to reach any route), but it should be a random value from an environment variable in anything beyond a learning project.
- **No certificate revocation list (CRL/OCSP).** "Removing" a user only removes them from the `users.txt` authorization check — their certificate remains cryptographically valid until its 365-day expiry. Fine for a LAN tool among trusted people; not fine if you need instant, cryptographic revocation.
- **File signatures prove server provenance, not per-user authorship.** Every upload is signed with the *server's* key, so a signature tells you "this exact file passed through this server," not "user X uploaded it" (messages record the sender by session, but that claim isn't itself signed).
- **"Chat generale" is one shared group open to everyone in `users.txt`, not a selective multi-group system.** Every authorized user can see and use it — there's no way to carve out a group chat visible to only some of them. Only 1:1 DMs are scoped to their two participants. Supporting real, selective multi-person groups would mean extending `participants` beyond DMs to group conversations too (a moderate change, not built here).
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
```

- [ ] **Step 2: Read-through verification — every command/path matches the real new layout**

```bash
grep -n "scripts/\|packages/" README.md || echo "no stale references to scripts/ or packages/ remain"
```
Expected: `no stale references to scripts/ or packages/ remain`.

- [ ] **Step 3: Commit**

```bash
git add README.md
git commit -m "Restructure README around server/ + client/ + handoff/, add a role-scoped Quick start"
```

---

### Task 8: Final integration pass

**Files:** None new — verification only.

**Interfaces:** None.

- [ ] **Step 1: Syntax-check every shell script in the new layout**

```bash
for f in server/*.sh client/*.sh; do bash -n "$f" && echo "OK: $f" || echo "FAIL: $f"; done
```
Expected: `OK:` for every file, no `FAIL:`.

- [ ] **Step 2: Confirm `scripts/` no longer exists and `packages/` isn't referenced anywhere in tracked files**

```bash
[ -d scripts ] && echo "FAIL: scripts/ still exists" || echo "OK: scripts/ removed"
git grep -n "packages/" -- . ':!docs/superpowers' || echo "OK: no tracked file references packages/"
```
Expected: both `OK:` lines. (`docs/superpowers/` is excluded from the second check because the prior redesign's spec/plan documents legitimately describe the old `packages/` layout as history — that's fine, they're historical records, not live documentation.)

- [ ] **Step 3: Full clean-room run-through: bootstrap, add two friends, verify their kits, remove one**

```bash
printf 'finalfriend1\nfinalfriend2\n\n' | bash server/add_users.sh
ls handoff/finalfriend1/ handoff/finalfriend2/
diff client/setup_client.sh handoff/finalfriend1/setup_client.sh && echo "kit script matches source"
bash server/remove_user.sh finalfriend1
ls handoff/ | grep finalfriend1 || echo "finalfriend1 cleanly removed"
bash server/remove_user.sh finalfriend2
ls handoff/ | grep finalfriend2 || echo "finalfriend2 cleanly removed"
```
Expected: both `ls` calls early on show complete 7-item kits, the `diff` confirms an exact copy, and both cleanup checks report "cleanly removed".

- [ ] **Step 4 (human-run, not agent-run): live smoke test from inside a received folder**

This mutates a real OS Keychain/NSS trust store and requires answering real password prompts — run it yourself:
```bash
bash server/add_users.sh   # add one throwaway name if you don't already have a spare handoff/ folder
cd handoff/<name>
bash setup_client.sh
```
Confirm: no `chmod` was needed, it auto-detected the username with zero arguments, it explained each step before asking `[Y/n]`, and it tried to open the real LAN address rather than `localhost`.

- [ ] **Step 5 (human-run): confirm `server/setup.sh`'s terminal auto-start on your actual OS**

```bash
bash server/setup.sh
```
On macOS, confirm a new Terminal window opened running `python3 server.py`. If you have access to a Linux machine with a desktop environment, confirm the same there (`gnome-terminal`/`konsole`/`xterm`). On a headless/SSH session, confirm it backgrounds cleanly and the printed `kill <PID>` actually stops it.
