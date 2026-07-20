# Client Setup Redesign Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the friend-onboarding flow (`add_user.sh` → hand out a folder → `setup_client.sh`) actually work when the client is on a different machine than the server, with zero manual path/IP bookkeeping and clear, skippable password prompts.

**Architecture:** Extract packaging out of `add_user.sh` into a standalone `package_client.sh` that detects the host's LAN IP (via a Python UDP-socket trick, no root needed) and builds a fully self-contained `packages/<name>/` kit (certs + CA + a *copy* of `setup_client.sh` + `server_address.txt`). Rewrite `setup_client.sh` to resolve everything relative to its own location, auto-detect the username from the `.crt` file sitting next to it, read the server address from the kit, and explain every OS-trust-store change before asking to proceed. `server.py` gains the same IP detection to print a truthful startup banner.

**Tech Stack:** Bash (existing scripts), Python 3 (existing dependency, used here only for `socket` — no new packages), Flask (`server.py`, unchanged deps).

## Global Constraints

- No change to the PKI/mTLS trust model, CA hierarchy, or `users.txt` authorization logic — onboarding/UX only.
- No Windows automation — out of scope, already documented as a limitation.
- No new third-party dependencies. IP detection uses only Python's stdlib `socket` module, already available since the project requires `python3`.
- The self-contained kit (`packages/<name>/`) must work regardless of where it's moved on the filesystem — no assumption about being nested under a `scripts/` folder.
- Every OS-trust-store-mutating step must print what it does and why *before* asking `[Y/n]` to proceed. The Linux system-trust-store step (curl/wget only, not needed by browsers) defaults to **N**; every other step defaults to **Y**.
- Sudo failures must be caught and reported as a clean `[WARN]` line, never leak sudo's raw permission-denied output as the last thing printed.
- Steps that mutate a real OS trust store (macOS Keychain import, `sudo security add-trusted-cert`, Linux NSS/`certutil` import, `sudo update-ca-certificates`) require an interactive OS password prompt that cannot be driven by an automated agent — these are explicitly marked "human-run" in this plan, not agent-run.

---

### Task 1: LAN IP detection in `server.py`

**Files:**
- Modify: `server.py:1-8` (imports), `server.py:365-399` (`__main__` block)

**Interfaces:**
- Produces: a `get_lan_ip() -> str` function in `server.py`, returning the host's outbound LAN IP as a string, falling back to `"127.0.0.1"` if detection fails. Task 2's `package_client.sh` reimplements the same one-liner independently in bash (no shared code between Python and Bash), but the two must produce the same value on the same host — this task defines the canonical algorithm both use.

- [ ] **Step 1: Add `get_lan_ip()` next to the existing `get_ssid()` helper**

In `server.py`, right after the `get_ssid()` function (ends around line 35), add:

```python
def get_lan_ip():
    import socket
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("8.8.8.8", 80))
        return s.getsockname()[0]
    except OSError:
        return "127.0.0.1"
    finally:
        s.close()
```

- [ ] **Step 2: Verify it returns a real LAN address**

Run:
```bash
python3 -c "
import sys
sys.path.insert(0, '.')
from server import get_lan_ip
print(get_lan_ip())
"
```
Expected: prints your machine's actual LAN IP (e.g. `192.168.1.23`), not `127.0.0.1` (unless you're genuinely offline, in which case `127.0.0.1` is the correct fallback — that's fine).

- [ ] **Step 3: Print the address in the startup banner**

In `server.py`, inside the `if __name__ == '__main__':` block, right before the `app.run(...)` call (currently around line 393-399), add:

```python
    local_ip = get_lan_ip()
    print(f"\033[0;32m[OK]\033[0m Server in ascolto su https://{local_ip}:5010 (e su https://localhost:5010 in locale)")

    # Avvia il server Flask su HTTPS con autenticazione a 2 vie
    app.run(
        host='0.0.0.0',
        port=5010,
        ssl_context=context,
        request_handler=PeerCertWSGIRequestHandler
    )
```

(This replaces the existing `# === Avvia il server Flask ... ===` comment and `app.run(...)` call in place — don't duplicate them.)

- [ ] **Step 4: Manually confirm the banner prints correctly**

Run `python3 server.py`, confirm the new `[OK] Server in ascolto su https://<your-ip>:5010 ...` line prints before Flask's own startup log, then stop it with Ctrl-C.

- [ ] **Step 5: Commit**

```bash
git add server.py
git commit -m "Print the server's real LAN address on startup"
```

---

### Task 2: New `scripts/package_client.sh`

**Files:**
- Create: `scripts/package_client.sh`

**Interfaces:**
- Consumes: `certs/clients/<name>.crt/.key/.p12` and `certs/myCA/ca.crt`, produced by the existing `add_user.sh` (Task 3 wires them together).
- Produces: `packages/<name>/` containing `<name>.crt`, `<name>.key`, `<name>.p12`, `ca.crt`, `server_address.txt` (format `host:port`, e.g. `192.168.1.23:5010`), `setup_client.sh` (executable copy), `README.txt`. Task 4's `setup_client.sh` rewrite depends on exactly this file set and the `server_address.txt` format.

- [ ] **Step 1: Write `scripts/package_client.sh`**

```bash
#!/bin/bash

# Costruisce (o aggiorna) il kit autosufficiente da consegnare a un amico:
# packages/<name>/ con certificati, CA, indirizzo del server e una copia
# dello script di setup client, cosi' la cartella funziona ovunque venga
# spostata. Puoi rilanciarlo in qualsiasi momento per aggiornare solo
# l'indirizzo del server, senza toccare i certificati.

USERNAME="$1"
OVERRIDE_ADDRESS="$2"
BASE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CLIENTS_DIR="$BASE_DIR/certs/clients"
CA_CERT="$BASE_DIR/certs/myCA/ca.crt"
PKG_DIR="$BASE_DIR/packages/$USERNAME"
PORT=5010

RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; NC='\033[0m'

if [ -z "$USERNAME" ]; then
  echo -e "${RED}[ERROR]${NC} Inserisci un nome utente"
  echo "Esempio: ./scripts/package_client.sh mario"
  exit 1
fi

if [ ! -f "$CLIENTS_DIR/$USERNAME.crt" ] || [ ! -f "$CLIENTS_DIR/$USERNAME.key" ] || [ ! -f "$CLIENTS_DIR/$USERNAME.p12" ] || [ ! -f "$CA_CERT" ]; then
  echo -e "${RED}[ERROR]${NC} Identita' '$USERNAME' non trovata. Esegui prima:"
  echo "   ./scripts/add_user.sh $USERNAME"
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
    echo "   Se serve un indirizzo specifico: ./scripts/package_client.sh $USERNAME <ip>:<porta>"
  fi
fi

mkdir -p "$PKG_DIR"
cp "$CLIENTS_DIR/$USERNAME.crt" "$PKG_DIR/"
cp "$CLIENTS_DIR/$USERNAME.key" "$PKG_DIR/"
cp "$CLIENTS_DIR/$USERNAME.p12" "$PKG_DIR/"
cp "$CA_CERT" "$PKG_DIR/"
cp "$BASE_DIR/scripts/setup_client.sh" "$PKG_DIR/setup_client.sh"
chmod +x "$PKG_DIR/setup_client.sh"
echo "$SERVER_ADDRESS" > "$PKG_DIR/server_address.txt"

cat > "$PKG_DIR/README.txt" <<EOF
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
                            ./setup_client.sh
- README.txt          : This file

Need help? Contact your system administrator.
EOF

echo -e "${GREEN}[OK]${NC} Kit pronto in packages/$USERNAME/ (indirizzo server: $SERVER_ADDRESS)"
```

- [ ] **Step 2: Make it executable**

```bash
chmod +x scripts/package_client.sh
```

- [ ] **Step 3: Syntax check**

```bash
bash -n scripts/package_client.sh && echo "syntax OK"
```
Expected: `syntax OK`

- [ ] **Step 4: Run it against an existing test identity and verify the kit structure**

Using the `marco` identity that already exists in `certs/clients/` on this machine:

```bash
./scripts/package_client.sh marco
ls packages/marco/
cat packages/marco/server_address.txt
```
Expected: `ls` lists exactly `README.txt  ca.crt  marco.crt  marco.key  marco.p12  server_address.txt  setup_client.sh`, and `server_address.txt` contains a real LAN IP (matching what Task 1's `get_lan_ip()` prints) followed by `:5010` — not `localhost`.

- [ ] **Step 5: Verify the IP override argument works**

```bash
./scripts/package_client.sh marco 10.0.0.99:5010
cat packages/marco/server_address.txt
```
Expected: `10.0.0.99:5010`. Re-run once more with no override to restore the real IP before moving on:
```bash
./scripts/package_client.sh marco
```

- [ ] **Step 6: Commit**

```bash
git add scripts/package_client.sh
git commit -m "Add package_client.sh to build self-contained client kits"
```

---

### Task 3: Wire `add_user.sh` to `package_client.sh`

**Files:**
- Modify: `scripts/add_user.sh:8` (remove now-unused `PKG_DIR` variable), `scripts/add_user.sh` (remove the inline packaging block, currently the `# === Prepara pacchetto utente ===` and `# === Crea README.txt ===` sections), `scripts/add_user.sh` (final lines)

**Interfaces:**
- Consumes: `scripts/package_client.sh <name>` from Task 2.
- Produces: `add_user.sh <name>` still ends with a ready-to-hand-out `packages/<name>/`, same external behavior as before this whole redesign, now implemented by delegating to Task 2's script.

- [ ] **Step 1: Remove the unused `PKG_DIR` variable**

In `scripts/add_user.sh`, remove this line (currently line 8):
```bash
PKG_DIR="$BASE_DIR/packages/$USERNAME"
```

- [ ] **Step 2: Remove the inline packaging block**

Remove this entire block (the `# === Prepara pacchetto utente ===` and `# === Crea README.txt ===` sections, currently between the `users.txt` append and the cleanup):

```bash
# === Prepara pacchetto utente ===
mkdir -p "$PKG_DIR"
cp "$CLIENTS_DIR/$USERNAME.crt" "$PKG_DIR/"
cp "$CLIENTS_DIR/$USERNAME.key" "$PKG_DIR/"
cp "$CLIENTS_DIR/$USERNAME.p12" "$PKG_DIR/"
cp "$CA_CERT" "$PKG_DIR/"

# === Crea README.txt ===
cat > "$PKG_DIR/README.txt" <<EOF
Welcome, $USERNAME.

You've received a secure authentication package.

It contains:
- $USERNAME.crt : Your client certificate
- $USERNAME.key : Your private key
- $USERNAME.p12 : Cert + key bundled together (empty password), for browsers
                   that only accept PKCS#12 import (Firefox, Chrome on Linux)
- ca.crt        : The CA certificate to authenticate the server
- README.txt    : This file

To connect securely, ask the administrator for help with installation or use the provided setup tools if available.

Need help? Contact your system administrator.
EOF
```

- [ ] **Step 3: Replace the final echo with identity-only wording plus a call to `package_client.sh`**

Replace the last two lines of the file:
```bash
# === Cleanup ===
rm "$CLIENTS_DIR/$USERNAME.csr"

echo -e "${GREEN}[OK]${NC} User $USERNAME added and package created in packages/$USERNAME/"
```
with:
```bash
# === Cleanup ===
rm "$CLIENTS_DIR/$USERNAME.csr"

echo -e "${GREEN}[OK]${NC} User $USERNAME added"

# === Costruisci il kit da consegnare (certificati + IP server + script) ===
"$BASE_DIR/scripts/package_client.sh" "$USERNAME"
```

- [ ] **Step 4: Syntax check**

```bash
bash -n scripts/add_user.sh && echo "syntax OK"
```
Expected: `syntax OK`

- [ ] **Step 5: End-to-end run with a brand-new test identity**

```bash
./scripts/add_user.sh testfriend
ls packages/testfriend/
grep -c testfriend users.txt
```
Expected: `ls` shows the same six-file kit structure as Task 2's Step 4, `grep -c` returns `1` (exactly one line added to `users.txt`).

- [ ] **Step 6: Clean up the test identity**

```bash
./scripts/remove_user.sh testfriend
ls packages/ certs/clients/ 2>/dev/null | grep testfriend
```
Expected: no output from the `grep` (nothing named `testfriend` left anywhere).

- [ ] **Step 7: Commit**

```bash
git add scripts/add_user.sh
git commit -m "Delegate client-kit packaging from add_user.sh to package_client.sh"
```

---

### Task 4: Rewrite `scripts/setup_client.sh`

**Files:**
- Modify: `scripts/setup_client.sh` (full rewrite)

**Interfaces:**
- Consumes: the kit file set from Task 2 (`<name>.crt/.key/.p12`, `ca.crt`, `server_address.txt`), or, as a fallback for host-side testing, `certs/clients/<name>.*` + `certs/myCA/ca.crt` + `packages/<name>/server_address.txt` relative to the script's own parent directory.
- Produces: no interface consumed by later tasks — this is the terminal script users run.

- [ ] **Step 1: Replace the full contents of `scripts/setup_client.sh`**

```bash
#!/bin/bash

# Importa l'identita' client (certificato + chiave) nel trust store del
# sistema operativo (macOS Keychain, o NSS su Linux) e apre il browser
# sull'indirizzo del server. Pensato per essere lanciato SENZA ARGOMENTI da
# dentro la cartella del kit (packages/<name>/ sull'host, o la cartella
# ricevuta da un amico): trova da solo il proprio certificato e l'indirizzo
# del server nei file accanto a se stesso.

KIT_DIR="$(cd "$(dirname "$0")" && pwd)"
BASE_DIR="$(cd "$KIT_DIR/.." && pwd)"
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
    echo "   Se sei l'host e vuoi testare un'identita' creata con add_user.sh,"
    echo "   specifica il nome: ./scripts/setup_client.sh <nome>"
    echo "   Se hai ricevuto un pacchetto da un amico, lancia questo script da"
    echo "   dentro quella cartella (deve contenere <nome>.crt, <nome>.key, ca.crt)."
    exit 1
  else
    echo -e "${RED}[ERROR]${NC} Trovati piu' certificati in $KIT_DIR, specifica quale usare:"
    printf '   %s\n' "${CRT_CANDIDATES[@]}"
    echo "Esempio: ./setup_client.sh nome   (senza estensione .crt)"
    exit 1
  fi
fi

CERT_FILE="$KIT_DIR/$USERNAME.crt"
KEY_FILE="$KIT_DIR/$USERNAME.key"
P12_FILE="$KIT_DIR/$USERNAME.p12"
CA_CERT="$KIT_DIR/ca.crt"
ADDRESS_FILE="$KIT_DIR/server_address.txt"
SERVER_OVERRIDE="$2"

# Fallback per l'host: se lo script gira da scripts/ del progetto (non da
# dentro un kit), usa certs/clients/ + certs/myCA/ + packages/<name>/.
if { [ ! -f "$CERT_FILE" ] || [ ! -f "$KEY_FILE" ]; } && [ -f "$BASE_DIR/certs/clients/$USERNAME.crt" ]; then
  echo -e "${CYAN}[INFO]${NC} $USERNAME.crt non trovato accanto allo script, uso certs/clients/ del progetto"
  CERT_FILE="$BASE_DIR/certs/clients/$USERNAME.crt"
  KEY_FILE="$BASE_DIR/certs/clients/$USERNAME.key"
  P12_FILE="$BASE_DIR/certs/clients/$USERNAME.p12"
  [ -f "$CA_CERT" ] || CA_CERT="$BASE_DIR/certs/myCA/ca.crt"
  [ -f "$ADDRESS_FILE" ] || ADDRESS_FILE="$BASE_DIR/packages/$USERNAME/server_address.txt"
fi

if [ ! -f "$CERT_FILE" ] || [ ! -f "$KEY_FILE" ] || [ ! -f "$CA_CERT" ]; then
  echo -e "${RED}[ERROR]${NC} File mancanti. Assicurati che esistano, accanto a questo script:"
  echo "   - $CERT_FILE"
  echo "   - $KEY_FILE"
  echo "   - $CA_CERT"
  exit 1
fi

# === Determina l'indirizzo del server ===
if [ -n "$SERVER_OVERRIDE" ]; then
  SERVER_ADDRESS="$SERVER_OVERRIDE"
elif [ -f "$ADDRESS_FILE" ]; then
  SERVER_ADDRESS="$(cat "$ADDRESS_FILE")"
else
  echo -e "${YELLOW}[WARN]${NC} server_address.txt non trovato, uso localhost:$PORT"
  echo "   Se il server e' su un'altra macchina: ./setup_client.sh $USERNAME <ip>:<porta>"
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
    echo "    Chiedi all'host di avviarlo con: python3 server.py"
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

- [ ] **Step 2: Syntax check**

```bash
bash -n scripts/setup_client.sh && echo "syntax OK"
```
Expected: `syntax OK`

- [ ] **Step 3: Non-mutating logic check — username auto-detection and address resolution**

This checks the path-resolution logic without touching any real OS trust store. Using the `marco` kit built in Task 2:

```bash
cd packages/marco
../../scripts/setup_client.sh <<< $'n\nn\n' 2>&1 | head -20
cd ../..
```
Expected: the first printed lines show it correctly derived `USERNAME=marco` (no "Trovati più certificati" or "Nessun certificato" error) and are about to explain the first confirm step — you don't need to let it finish; Ctrl-C once you've confirmed the username/address resolution lines look right, or let the two `n` answers decline both prompts so nothing is actually imported.

- [ ] **Step 4 (human-run, not agent-run): full interactive smoke test**

Because this mutates your real OS Keychain/NSS trust store and requires answering real password prompts, run this yourself, not via an automated agent:

```bash
cd packages/marco
./setup_client.sh
```
Confirm: it explains each step before asking `[Y/n]`, the Linux system-trust-store step (or on macOS, none — that step doesn't exist on macOS) defaults to skip when you just press Enter, and it opens (or tries to open) `https://<your-real-LAN-IP>:5010/`, not `https://localhost:5010/`, unless you're testing on the same machine as the server.

- [ ] **Step 5: Commit**

```bash
git add scripts/setup_client.sh
git commit -m "Rewrite setup_client.sh: self-relative paths, auto-detected username, real server address, explain-then-confirm prompts"
```

---

### Task 5: Update `README.md`

**Files:**
- Modify: `README.md` (Setup section steps 4-5, Command reference table, Honest limitations)

**Interfaces:** None — documentation only.

- [ ] **Step 1: Replace the step 4/5 text added in the previous conversation turn**

Find the current step 4/5 block in `README.md` (added earlier in this project's history, starting at `### 4. Hand each friend their package, out-of-band` and ending right before `### 6. Everyone opens the app and picks their identity`) and replace its body with:

```markdown
AirDrop, a USB stick, in person — **never** email or an untrusted channel, since `packages/<name>/` contains that person's private key. Each friend gets *only* their own folder, never anyone else's.

`packages/<name>/` is a **self-contained kit** — it already has its own copy of the setup script and the server's current address baked in. Your friend can drop it anywhere on their machine; nothing needs to sit next to a `scripts/` folder.

If your server's network address changes after you've already handed out kits (you moved, restarted the router, switched Wi-Fi), refresh them without touching certificates:

```bash
./scripts/package_client.sh <name>
```
and re-send the updated `packages/<name>/` folder.

### 5. Each friend installs their own certificate

From *inside* their `packages/<name>/` folder:

```bash
./setup_client.sh
```

No name to type — it finds its own certificate next to it. Before touching anything in your system's trust store, it explains what it's about to do and why, and asks `[Y/n]`. The script detects the OS and does the right thing:
```

Keep the existing macOS/Linux bullet list that follows unchanged, then keep the existing final paragraph but replace its content with:

```markdown
If a friend is on a **different machine**, just send them the whole `packages/<name>/` folder (however you like — it doesn't need to be paired with the rest of the project) and have them run `./setup_client.sh` from inside it.
```

- [ ] **Step 2: Update the Command reference table**

In the `## Command reference` table, add a row after the `add_user.sh` row:

```markdown
| `./scripts/package_client.sh <name>` | (Re)build the self-contained kit in `packages/<name>/` — certs, CA, current server address, a copy of `setup_client.sh`. Called automatically by `add_user.sh`; re-run standalone to refresh the server address without touching certificates. |
```

- [ ] **Step 3: Add a limitation about IP staleness and detection accuracy**

In `## Honest limitations`, add:

```markdown
- **The server address baked into a kit is a snapshot at packaging time.** If the host's network changes after kits were already handed out, existing kits still point at the old address — re-run `./scripts/package_client.sh <name>` and redistribute. The IP is auto-detected via the OS routing table (works offline, no admin rights needed) but can pick the wrong interface on a multi-homed host (VPN active, multiple NICs); pass an explicit `host:port` as a second argument to override.
```

- [ ] **Step 4: Manually verify the rendered README makes sense end to end**

Read `README.md` from `## Setup` through `## Command reference` top to bottom and confirm every command mentioned matches a script that exists with that exact name and argument shape (`add_user.sh <name>`, `package_client.sh <name> [host:port]`, `setup_client.sh [name] [host:port]`, `remove_user.sh <name>`).

- [ ] **Step 5: Commit**

```bash
git add README.md
git commit -m "Document the self-contained client kit workflow"
```

---

### Task 6: Final integration pass

**Files:** None new — verification only.

**Interfaces:** None.

- [ ] **Step 1: Syntax-check every shell script in the project**

```bash
for f in scripts/*.sh; do bash -n "$f" && echo "OK: $f" || echo "FAIL: $f"; done
```
Expected: `OK:` for every file, no `FAIL:`.

- [ ] **Step 2: Full clean-room run-through with a fresh test identity**

```bash
./scripts/add_user.sh finaltest
ls packages/finaltest/
cat packages/finaltest/server_address.txt
./scripts/remove_user.sh finaltest
ls packages/ | grep finaltest
```
Expected: the `ls packages/finaltest/` in the middle shows the full 7-item kit (6 files + this listing itself counts the dir contents), `server_address.txt` has a real IP, and the final `grep` prints nothing (fully cleaned up).

- [ ] **Step 3 (human-run): re-verify on the machine that originally hit the bugs**

If you still have access to the corporate Linux machine (`edalab-dev07`) from the original bug report, pull these changes there and re-run the exact scenario that failed: copy a freshly-generated `packages/<name>/` kit over, run `./setup_client.sh` from inside it with no arguments, and confirm (a) it doesn't ask you to type a name, (b) declining the Linux system-trust-store prompt no longer produces the raw `Sorry, user ... is not allowed to execute ...` sudo error, and (c) it tries to open the real server address rather than `localhost`.

- [ ] **Step 4: Update memory / close out**

No repo action needed — this step is a reminder to report back to the user once Step 3 has been confirmed on real hardware, since that's the scenario that originally surfaced all five complaints.
