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
