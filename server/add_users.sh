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

  # garantisce newline finale prima di appendere, altrimenti l'ultima riga esistente
  # si concatenerebbe con lo username appena aggiunto
  [ -s "$BASE_DIR/users.txt" ] && [ -z "$(tail -c1 "$BASE_DIR/users.txt")" ] || echo >> "$BASE_DIR/users.txt"
  echo "$USERNAME" >> "$BASE_DIR/users.txt"
  rm "$CLIENTS_DIR/$USERNAME.csr"

  bash "$BASE_DIR/server/msg_for_client.sh" "$USERNAME"
  ADDED=$((ADDED + 1))
done

echo -e "${GREEN}[OK]${NC} Fatto. Amici aggiunti in questa sessione: $ADDED"
