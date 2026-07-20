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
