#!/bin/bash

# Questo script importa un certificato client e la sua chiave privata nel portachiavi di macOS
# e apre Safari per la connessione al server locale.

USERNAME="$1"
BASE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CLIENTS_DIR="$BASE_DIR/certs/clients"
CA_CERT="$BASE_DIR/certs/myCA/ca.crt"
CERT_FILE="$CLIENTS_DIR/$USERNAME.crt"
KEY_FILE="$CLIENTS_DIR/$USERNAME.key"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; NC='\033[0m'

# === Controlli iniziali ===
if [ -z "$USERNAME" ]; then
  echo -e "${RED}[ERROR]${NC} Inserisci un nome utente"
  echo "Esempio: ./setup_client.sh stefano"
  exit 1
fi

if [ ! -f "$CERT_FILE" ] || [ ! -f "$KEY_FILE" ] || [ ! -f "$CA_CERT" ]; then
  echo -e "${RED}[ERROR]${NC} File mancanti. Assicurati che esistano:"
  echo "   - $CERT_FILE"
  echo "   - $KEY_FILE"
  echo "   - $CA_CERT"
  exit 1
fi

# === Importa certificato e chiave (idempotente: se già presenti, l'errore "duplicate" è innocuo) ===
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
  # === Aggiungi CA come trusted root ===
  sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain "$CA_CERT" && \
    echo -e "${GREEN}[OK]${NC} CA aggiunta con fiducia al sistema" || \
    echo -e "${YELLOW}[WARN]${NC} La CA potrebbe essere già fidata o servono permessi admin"
fi

# === Verifica che il server sia attivo prima di aprire il browser ===
PORT=5010
if nc -z -w 2 localhost "$PORT" 2>/dev/null; then
  echo -e "${CYAN}[INFO]${NC} Apro https://localhost:$PORT/ in Safari..."
  open -a Safari "https://localhost:$PORT/"
else
  echo -e "${YELLOW}[WARN]${NC} Nessun server in ascolto su localhost:$PORT"
  echo "    Avvialo in un altro terminale con: python3 server.py"
  echo "    Poi apri manualmente https://localhost:$PORT/ (o rilancia questo script)"
fi