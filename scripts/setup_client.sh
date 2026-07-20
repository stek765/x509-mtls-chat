#!/bin/bash

# Questo script importa un certificato client + chiave nel trust store del
# sistema operativo (macOS Keychain, o NSS su Linux) e apre il browser sulla
# pagina del server locale. Funziona su macOS e Linux.

USERNAME="$1"
BASE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CLIENTS_DIR="$BASE_DIR/certs/clients"
PACKAGE_DIR="$BASE_DIR/packages/$USERNAME"
CA_CERT="$BASE_DIR/certs/myCA/ca.crt"
CERT_FILE="$CLIENTS_DIR/$USERNAME.crt"
KEY_FILE="$CLIENTS_DIR/$USERNAME.key"
P12_FILE="$CLIENTS_DIR/$USERNAME.p12"
PORT=5010

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; NC='\033[0m'

# === Controlli iniziali ===
if [ -z "$USERNAME" ]; then
  echo -e "${RED}[ERROR]${NC} Inserisci un nome utente"
  echo "Esempio: ./setup_client.sh stefano"
  exit 1
fi

# Su questa macchina (dove sono stati generati i certificati) i file vivono
# in certs/clients/ + certs/myCA/. Su una macchina che ha ricevuto solo il
# pacchetto packages/<name>/ (via AirDrop/USB/persona), quei file non
# esistono: in quel caso si usa direttamente il contenuto del pacchetto.
if { [ ! -f "$CERT_FILE" ] || [ ! -f "$KEY_FILE" ]; } && [ -f "$PACKAGE_DIR/$USERNAME.crt" ] && [ -f "$PACKAGE_DIR/$USERNAME.key" ]; then
  echo -e "${CYAN}[INFO]${NC} certs/clients/$USERNAME.* non trovato, uso il pacchetto in packages/$USERNAME/"
  CERT_FILE="$PACKAGE_DIR/$USERNAME.crt"
  KEY_FILE="$PACKAGE_DIR/$USERNAME.key"
  P12_FILE="$PACKAGE_DIR/$USERNAME.p12"
fi

if [ ! -f "$CA_CERT" ] && [ -f "$PACKAGE_DIR/ca.crt" ]; then
  CA_CERT="$PACKAGE_DIR/ca.crt"
fi

if [ ! -f "$CERT_FILE" ] || [ ! -f "$KEY_FILE" ] || [ ! -f "$CA_CERT" ]; then
  echo -e "${RED}[ERROR]${NC} File mancanti. Assicurati che esistano:"
  echo "   - $CERT_FILE"
  echo "   - $KEY_FILE"
  echo "   - $CA_CERT"
  echo ""
  echo "   Se sei un amico che ha ricevuto solo la cartella packages/$USERNAME/,"
  echo "   mettila accanto a questo script (scripts/setup_client.sh) dentro una"
  echo "   cartella packages/$USERNAME/ e riprova."
  exit 1
fi

# === Verifica se il server è già in ascolto (con o senza netcat) ===
port_open() {
  if command -v nc >/dev/null 2>&1; then
    nc -z -w 2 localhost "$PORT" 2>/dev/null
  else
    (exec 3<>"/dev/tcp/localhost/$PORT") 2>/dev/null && exec 3<&- 3>&-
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
      echo -e "${CYAN}[INFO]${NC} Apro https://localhost:$PORT/ in $browser..."
      open -a "$browser" "https://localhost:$PORT/"
    else
      echo -e "${CYAN}[INFO]${NC} Apro https://localhost:$PORT/ ..."
      xdg-open "https://localhost:$PORT/" >/dev/null 2>&1 || \
        echo -e "${CYAN}[INFO]${NC} Apri manualmente https://localhost:$PORT/ nel browser"
    fi
  else
    echo -e "${YELLOW}[WARN]${NC} Nessun server in ascolto su localhost:$PORT"
    echo "    Avvialo in un altro terminale con: python3 server.py"
    echo "    Poi apri manualmente https://localhost:$PORT/ (o rilancia questo script)"
  fi
}

OS="$(uname -s)"

if [ "$OS" = "Darwin" ]; then

  # === macOS: importa certificato e chiave nel login Keychain ===
  security import "$CERT_FILE" -k ~/Library/Keychains/login.keychain-db -T /Applications/Safari.app && \
    echo -e "${GREEN}[OK]${NC} Certificato $USERNAME.crt importato" || \
    echo -e "${CYAN}[INFO]${NC} Certificato $USERNAME.crt già presente o non importabile"

  security import "$KEY_FILE" -k ~/Library/Keychains/login.keychain-db -T /Applications/Safari.app && \
    echo -e "${GREEN}[OK]${NC} Chiave privata $USERNAME.key importata" || \
    echo -e "${CYAN}[INFO]${NC} Chiave privata $USERNAME.key già presente o non importabile"

  # === Verifica se la CA è già trusted ===
  CA_HASH=$(openssl x509 -noout -in "$CA_CERT" -fingerprint -sha1 | cut -d= -f2)
  IS_CA_TRUSTED=$(security find-certificate -a -Z /Library/Keychains/System.keychain | grep -i "$CA_HASH")

  if [ -n "$IS_CA_TRUSTED" ]; then
    echo -e "${CYAN}[INFO]${NC} CA già presente come trusted. Salto aggiunta."
  else
    sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain "$CA_CERT" && \
      echo -e "${GREEN}[OK]${NC} CA aggiunta con fiducia al sistema" || \
      echo -e "${YELLOW}[WARN]${NC} La CA potrebbe essere già fidata o servono permessi admin"
  fi

  open_browser

elif [ "$OS" = "Linux" ]; then

  # === Linux: Firefox e Chrome/Chromium leggono lo stesso database NSS ===
  NSSDB="$HOME/.pki/nssdb"

  if ! command -v certutil >/dev/null 2>&1; then
    echo -e "${YELLOW}[WARN]${NC} 'certutil' non trovato: installa il pacchetto NSS tools"
    echo "    Debian/Ubuntu: sudo apt install libnss3-tools"
    echo "    Fedora:        sudo dnf install nss-tools"
    echo "    Arch:          sudo pacman -S nss"
    echo -e "${CYAN}[INFO]${NC} In alternativa importa manualmente $P12_FILE dal gestore certificati del browser"
  else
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
  fi

  # === Trust anche nello store di sistema (curl, wget, tool da riga di comando) ===
  if command -v update-ca-certificates >/dev/null 2>&1; then
    sudo cp "$CA_CERT" /usr/local/share/ca-certificates/local-sharing-ca.crt && \
      sudo update-ca-certificates >/dev/null && \
      echo -e "${GREEN}[OK]${NC} CA aggiunta al trust store di sistema"
  elif command -v update-ca-trust >/dev/null 2>&1; then
    sudo cp "$CA_CERT" /etc/pki/ca-trust/source/anchors/local-sharing-ca.crt && \
      sudo update-ca-trust >/dev/null && \
      echo -e "${GREEN}[OK]${NC} CA aggiunta al trust store di sistema"
  fi

  open_browser

else
  echo -e "${YELLOW}[WARN]${NC} Sistema operativo non riconosciuto ($OS): automazione non disponibile."
  echo "    Importa manualmente $P12_FILE (o $CERT_FILE + $KEY_FILE) nel browser"
  echo "    e marca $CA_CERT come CA trusted, poi apri https://localhost:$PORT/"
fi
