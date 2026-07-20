#!/bin/bash

# Questo script aggiunge un nuovo utente e genera i certificati necessari

USERNAME="$1"
BASE_DIR="$(cd "$(dirname "$0")/.." && pwd)"  # va nella cartella superiore rispetto a /scripts
CLIENTS_DIR="$BASE_DIR/certs/clients"
CERTS_DIR="$BASE_DIR/certs/myCA"
PKG_DIR="$BASE_DIR/packages/$USERNAME"
CA_CERT="$CERTS_DIR/ca.crt"
CA_KEY="$CERTS_DIR/ca.key"

RED='\033[0;31m'; GREEN='\033[0;32m'; NC='\033[0m'

# === Controlli iniziali ===
if [ -z "$USERNAME" ]; then
  echo -e "${RED}[ERROR]${NC} Inserisci un nome utente"
  echo "Esempio: ./add_user.sh mario"
  exit 1
fi

if [ ! -f "$CA_CERT" ] || [ ! -f "$CA_KEY" ]; then
  echo -e "${RED}[ERROR]${NC} CA non trovata in $CERTS_DIR"
  exit 1
fi

mkdir -p "$CLIENTS_DIR"

# === Crea chiave e richiesta di firma (CSR) ===
openssl genrsa -out "$CLIENTS_DIR/$USERNAME.key" 2048
openssl req -new -key "$CLIENTS_DIR/$USERNAME.key" \
  -out "$CLIENTS_DIR/$USERNAME.csr" \
  -subj "/C=XX/ST=Cyberspace/L=Night City/O=Cypherpunk Collective/OU=Field Operative/CN=$USERNAME"

# === Firma la CSR con la CA (con extendedKeyUsage = clientAuth, richiesto da browser/OS) ===
EXT_FILE="$(mktemp)"
echo "extendedKeyUsage = clientAuth" > "$EXT_FILE"
openssl x509 -req -in "$CLIENTS_DIR/$USERNAME.csr" \
  -CA "$CA_CERT" -CAkey "$CA_KEY" -CAcreateserial \
  -out "$CLIENTS_DIR/$USERNAME.crt" -days 365 -sha256 \
  -extfile "$EXT_FILE"
rm "$EXT_FILE"

# === Esporta anche un bundle PKCS#12 (cert + chiave + CA), password vuota ===
# Formato universale: importabile in Firefox/Chrome (via NSS su Linux), macOS Keychain, Windows.
# -name fissa il nickname NSS a "$USERNAME" (senza, pk12util lo deriva dal
# subject del certificato, es. "testuser - Cypherpunk Collective", rompendo import/rimozione).
openssl pkcs12 -export \
  -inkey "$CLIENTS_DIR/$USERNAME.key" \
  -in "$CLIENTS_DIR/$USERNAME.crt" \
  -certfile "$CA_CERT" \
  -name "$USERNAME" \
  -out "$CLIENTS_DIR/$USERNAME.p12" \
  -passout pass:

# === Aggiungi utente al file autorizzati ===
echo "$USERNAME" >> "$BASE_DIR/users.txt"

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

# === Cleanup ===
rm "$CLIENTS_DIR/$USERNAME.csr"

echo -e "${GREEN}[OK]${NC} User $USERNAME added and package created in packages/$USERNAME/"