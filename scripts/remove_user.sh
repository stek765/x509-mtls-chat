#!/bin/bash

# Questo script rimuove un utente, i suoi certificati e la sua identità dal
# trust store del sistema operativo (macOS Keychain, o NSS su Linux).

USERNAME="$1"
BASE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CLIENTS_DIR="$BASE_DIR/certs/clients"
PACKAGES_DIR="$BASE_DIR/packages"
USERS_FILE="$BASE_DIR/users.txt"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; NC='\033[0m'

if [ -z "$USERNAME" ]; then
  echo -e "${RED}[ERROR]${NC} Inserisci un nome utente da rimuovere"
  echo "Esempio: ./remove_user.sh stefano"
  exit 1
fi

echo -e "${YELLOW}[WARN]${NC} Rimozione dell'utente: $USERNAME..."

# === Rimuovi certificati e chiavi ===
rm -f "$CLIENTS_DIR/$USERNAME.key"
rm -f "$CLIENTS_DIR/$USERNAME.crt"
rm -f "$CLIENTS_DIR/$USERNAME.p12"
rm -rf "$PACKAGES_DIR/$USERNAME"

echo -e "${CYAN}[INFO]${NC} File in $CLIENTS_DIR e $PACKAGES_DIR rimossi"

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