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
  echo ""
  echo "   Se hai ricevuto una cartella da un amico (es. packages/$USERNAME/), quella"
  echo "   cartella ha GIA' una sua copia di setup_client.sh dentro: entra li' ed"
  echo "   esegui quella copia, senza passare nomi:"
  echo "     cd packages/$USERNAME && ./setup_client.sh"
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
