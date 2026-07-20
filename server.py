from flask import Flask, request, render_template, redirect, url_for, session, jsonify, send_file
import os
import re
import subprocess
import sqlite3
from datetime import datetime
from werkzeug.utils import secure_filename

# === Funzione per recuperare l'SSID Wi-Fi del Mac ===
def get_ssid():
    try:
        # Usa networksetup per trovare l'interfaccia Wi-Fi (di solito "en0")
        result = subprocess.run(["networksetup", "-listallhardwareports"],
                                capture_output=True, text=True)
        if result.returncode != 0:
            return None

        # Cerca la riga con "Wi-Fi" e trova il nome del device
        lines = result.stdout.splitlines()
        for i in range(len(lines)):
            if "Wi-Fi" in lines[i] or "AirPort" in lines[i]:
                device_line = lines[i + 1]
                if "Device" in device_line:
                    device = device_line.split(": ")[1].strip()

                    # Recupera l'SSID dal device
                    ssid_result = subprocess.run(["ipconfig", "getsummary", device],
                                                 capture_output=True, text=True)
                    for l in ssid_result.stdout.splitlines():
                        if " SSID" in l:
                            return l.split(": ")[1].strip()
    except Exception as e:
        print(f"[!] Errore nel recupero SSID: {e}")
        return None
    return None


# === Funzione per recuperare l'indirizzo IP locale della LAN ===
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

# === Percorsi di base ===
BASE_DIR = os.path.dirname(os.path.abspath(__file__))
UPLOAD_FOLDER = os.path.join(BASE_DIR, "serverStuff/uploads")
CHAT_LOG = os.path.join(BASE_DIR, "serverStuff/chat.txt")  # log legacy, migrato una tantum
DB_PATH = os.path.join(BASE_DIR, "serverStuff/chat.db")
USERS_FILE = os.path.join(BASE_DIR, "users.txt")
TEMPLATES_DIR = os.path.join(BASE_DIR, "serverStuff/templates")
SERVER_KEY = os.path.join(BASE_DIR, "certs/myServer/server.key")

GENERAL_CONV_ID = 1  # "Chat generale": aperta a chiunque sia in users.txt, nessuna riga in participants

# === Flask setup ===
app = Flask(__name__, template_folder=TEMPLATES_DIR)
app.secret_key = 'supersegreto'
os.makedirs(UPLOAD_FOLDER, exist_ok=True)
os.makedirs(os.path.dirname(DB_PATH), exist_ok=True)


# === Database: conversazioni (gruppo generale + DM 1:1), partecipanti, messaggi ===
def get_db():
    db = sqlite3.connect(DB_PATH)
    db.row_factory = sqlite3.Row
    return db


def init_db():
    db = get_db()
    db.executescript("""
        CREATE TABLE IF NOT EXISTS conversations (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            type TEXT NOT NULL CHECK(type IN ('group', 'dm')),
            name TEXT,
            created_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS participants (
            conversation_id INTEGER NOT NULL,
            username TEXT NOT NULL,
            PRIMARY KEY (conversation_id, username)
        );
        CREATE TABLE IF NOT EXISTS messages (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            conversation_id INTEGER NOT NULL,
            sender TEXT NOT NULL,
            text TEXT NOT NULL,
            created_at TEXT NOT NULL,
            attachment TEXT
        );
    """)
    existing_cols = [r['name'] for r in db.execute("PRAGMA table_info(messages)").fetchall()]
    if 'attachment' not in existing_cols:
        db.execute("ALTER TABLE messages ADD COLUMN attachment TEXT")
    db.execute(
        "INSERT OR IGNORE INTO conversations (id, type, name, created_at) VALUES (?, 'group', 'Chat generale', ?)",
        (GENERAL_CONV_ID, datetime.now().isoformat())
    )
    db.commit()
    migrate_legacy_chat(db)
    db.close()


def migrate_legacy_chat(db):
    """Importa una tantum le righe di chat.txt (vecchio formato a file) nella Chat generale."""
    already = db.execute(
        "SELECT COUNT(*) AS c FROM messages WHERE conversation_id = ?", (GENERAL_CONV_ID,)
    ).fetchone()['c']
    if already > 0 or not os.path.exists(CHAT_LOG):
        return
    with open(CHAT_LOG, 'r') as f:
        lines = [l.rstrip('\n') for l in f if l.strip()]
    for line in lines:
        m = re.match(r'^\[(.*?)\]\s(.*?):\s(.*)$', line)
        if m:
            time_str, sender, text = m.groups()
        else:
            time_str, sender, text = datetime.now().strftime('%d/%m/%Y %H:%M:%S'), 'sistema', line
        db.execute(
            "INSERT INTO messages (conversation_id, sender, text, created_at) VALUES (?, ?, ?, ?)",
            (GENERAL_CONV_ID, sender, text, time_str)
        )
    db.commit()


init_db()


def load_allowed_users():
    if not os.path.exists(USERS_FILE):
        return []
    with open(USERS_FILE, 'r') as f:
        return [line.strip() for line in f if line.strip()]


def can_access_conversation(db, conv_id, username):
    conv = db.execute("SELECT * FROM conversations WHERE id = ?", (conv_id,)).fetchone()
    if not conv:
        return False
    if conv_id == GENERAL_CONV_ID:
        return True
    row = db.execute(
        "SELECT 1 FROM participants WHERE conversation_id = ? AND username = ?",
        (conv_id, username)
    ).fetchone()
    return row is not None


# === Pagina principale con autenticazione del certificato ===
@app.route("/", methods=['GET', 'POST'])
def index():
    # Recupera il certificato client dalla connessione TLS
    cert_pem = request.environ.get('SSL_CLIENT_CERT')
    if not cert_pem:
        return "Certificato client mancante o non fornito correttamente", 403

    try:
        # Estrai il CN (Common Name) dal certificato X.509
        from OpenSSL import crypto
        x509 = crypto.load_certificate(crypto.FILETYPE_PEM, cert_pem)
        cn = x509.get_subject().CN
    except Exception as e:
        return f"Errore nella lettura del certificato: {e}", 500

    # Salva l'utente in sessione se non già autenticato
    if session.get('username') != cn:
        session['username'] = cn
        print(f"\033[0;36m[INFO]\033[0m Autenticato: {cn}")

    # Controlla se l'utente è autorizzato (presente nel file users.txt)
    allowed_users = load_allowed_users()
    if not allowed_users and not os.path.exists(USERS_FILE):
        return "File users.txt non trovato", 500
    if cn not in allowed_users:
        return f"Accesso negato: {cn} non è autorizzato", 403

    ssid = get_ssid()
    return render_template("index.html", username=session['username'], ssid=ssid)


# === Logout manuale ===
@app.route("/logout")
def logout():
    session.pop('username', None)
    return redirect(url_for('index'))


# === Elenco utenti autorizzati (per avviare una nuova chat privata) ===
@app.route("/api/users")
def api_users():
    if 'username' not in session:
        return jsonify([]), 403
    me = session['username']
    return jsonify([u for u in load_allowed_users() if u != me])


# === Elenco conversazioni visibili all'utente corrente (gruppo + DM) ===
@app.route("/api/conversations")
def api_conversations():
    if 'username' not in session:
        return jsonify([]), 403
    me = session['username']
    db = get_db()

    convs = [db.execute("SELECT * FROM conversations WHERE id = ?", (GENERAL_CONV_ID,)).fetchone()]
    convs += db.execute("""
        SELECT c.* FROM conversations c
        JOIN participants p ON p.conversation_id = c.id
        WHERE c.type IN ('dm', 'group') AND c.id != ? AND p.username = ?
        ORDER BY c.id DESC
    """, (GENERAL_CONV_ID, me)).fetchall()

    result = []
    for c in convs:
        last = db.execute(
            "SELECT sender, text, created_at FROM messages WHERE conversation_id = ? ORDER BY id DESC LIMIT 1",
            (c['id'],)
        ).fetchone()
        if c['type'] == 'dm':
            other = db.execute(
                "SELECT username FROM participants WHERE conversation_id = ? AND username != ?",
                (c['id'], me)
            ).fetchone()
            name = other['username'] if other else '?'
        else:
            name = c['name']
        result.append({
            'id': c['id'],
            'type': c['type'],
            'name': name,
            'last_message': f"{last['sender']}: {last['text']}" if last else None,
            'last_time': last['created_at'] if last else None,
        })
    db.close()
    return jsonify(result)


# === Avvia (o recupera) una chat privata 1:1 con un utente autorizzato ===
@app.route("/api/conversations/dm", methods=['POST'])
def api_start_dm():
    if 'username' not in session:
        return jsonify({'error': 'unauthorized'}), 403
    me = session['username']
    payload = request.get_json(silent=True) or {}
    target = (payload.get('username') or request.form.get('username') or '').strip()

    if target == me or target not in load_allowed_users():
        return jsonify({'error': 'invalid user'}), 400

    db = get_db()
    existing = db.execute("""
        SELECT conversation_id FROM participants WHERE username = ?
        INTERSECT
        SELECT p.conversation_id FROM participants p
        JOIN conversations c ON c.id = p.conversation_id
        WHERE p.username = ? AND c.type = 'dm'
    """, (target, me)).fetchone()

    if existing:
        conv_id = existing['conversation_id']
    else:
        cur = db.execute(
            "INSERT INTO conversations (type, name, created_at) VALUES ('dm', NULL, ?)",
            (datetime.now().isoformat(),)
        )
        conv_id = cur.lastrowid
        db.execute("INSERT INTO participants (conversation_id, username) VALUES (?, ?)", (conv_id, me))
        db.execute("INSERT INTO participants (conversation_id, username) VALUES (?, ?)", (conv_id, target))
        db.commit()
    db.close()
    return jsonify({'id': conv_id, 'name': target, 'type': 'dm'})


# === Crea un gruppo selettivo (solo alcuni utenti autorizzati, non "Chat generale") ===
@app.route("/api/conversations/group", methods=['POST'])
def api_create_group():
    if 'username' not in session:
        return jsonify({'error': 'unauthorized'}), 403
    me = session['username']
    payload = request.get_json(silent=True) or {}
    name = (payload.get('name') or '').strip()
    requested = payload.get('usernames') or []

    allowed = load_allowed_users()
    members = {u for u in requested if u in allowed and u != me}
    if not name or len(members) < 2:
        return jsonify({'error': 'invalid group'}), 400
    members.add(me)

    db = get_db()
    cur = db.execute(
        "INSERT INTO conversations (type, name, created_at) VALUES ('group', ?, ?)",
        (name, datetime.now().isoformat())
    )
    conv_id = cur.lastrowid
    for u in members:
        db.execute("INSERT INTO participants (conversation_id, username) VALUES (?, ?)", (conv_id, u))
    db.commit()
    db.close()
    return jsonify({'id': conv_id, 'name': name, 'type': 'group'})


# === Messaggi di una conversazione ===
@app.route("/api/conversations/<int:conv_id>/messages", methods=['GET'])
def api_get_messages(conv_id):
    if 'username' not in session:
        return jsonify([]), 403
    db = get_db()
    if not can_access_conversation(db, conv_id, session['username']):
        db.close()
        return jsonify({'error': 'forbidden'}), 403
    rows = db.execute(
        "SELECT sender, text, created_at, attachment FROM messages WHERE conversation_id = ? ORDER BY id ASC",
        (conv_id,)
    ).fetchall()
    db.close()
    return jsonify([
        {'sender': r['sender'], 'text': r['text'], 'time': r['created_at'], 'attachment': r['attachment']}
        for r in rows
    ])


@app.route("/api/conversations/<int:conv_id>/messages", methods=['POST'])
def api_send_message(conv_id):
    if 'username' not in session:
        return jsonify({'error': 'unauthorized'}), 403
    text = (request.form.get('message') or (request.get_json(silent=True) or {}).get('message') or '').strip()
    if not text:
        return jsonify({'error': 'empty'}), 400
    db = get_db()
    if not can_access_conversation(db, conv_id, session['username']):
        db.close()
        return jsonify({'error': 'forbidden'}), 403
    now = datetime.now().strftime("%d/%m/%Y %H:%M:%S")
    db.execute(
        "INSERT INTO messages (conversation_id, sender, text, created_at) VALUES (?, ?, ?, ?)",
        (conv_id, session['username'], text, now)
    )
    db.commit()
    db.close()
    return '', 204


# === Svuota una conversazione (gruppo o DM) ===
@app.route("/api/conversations/<int:conv_id>/clear", methods=['POST'])
def api_clear_conversation(conv_id):
    if 'username' not in session:
        return jsonify({'error': 'unauthorized'}), 403
    db = get_db()
    if not can_access_conversation(db, conv_id, session['username']):
        db.close()
        return jsonify({'error': 'forbidden'}), 403
    db.execute("DELETE FROM messages WHERE conversation_id = ?", (conv_id,))
    db.commit()
    db.close()
    return '', 204


# === Salva un file caricato nella cartella condivisa e lo firma con la chiave del server ===
def save_and_sign_file(file_storage):
    filename = secure_filename(file_storage.filename)
    filepath = os.path.join(UPLOAD_FOLDER, filename)
    file_storage.save(filepath)

    signature_path = filepath + '.sig'
    with open(filepath, 'rb') as f:
        subprocess.run([
            "openssl", "dgst", "-sha256",
            "-sign", SERVER_KEY,
            "-out", signature_path,
            "-"
        ], input=f.read())

    return filename


# === Upload di un file con firma digitale (condiviso, non per-conversazione) ===
@app.route("/upload", methods=['POST'])
def upload():
    if 'username' not in session:
        return redirect(url_for('index'))

    file = request.files['file']
    if file:
        save_and_sign_file(file)

    return redirect(url_for('index'))


# === Allegato inviato da una chat: salvato e firmato come i file globali, ma legato al messaggio ===
@app.route("/api/conversations/<int:conv_id>/attachments", methods=['POST'])
def api_send_attachment(conv_id):
    if 'username' not in session:
        return jsonify({'error': 'unauthorized'}), 403
    file = request.files.get('file')
    if not file or not file.filename:
        return jsonify({'error': 'no file'}), 400

    db = get_db()
    if not can_access_conversation(db, conv_id, session['username']):
        db.close()
        return jsonify({'error': 'forbidden'}), 403

    filename = save_and_sign_file(file)
    now = datetime.now().strftime("%d/%m/%Y %H:%M:%S")
    db.execute(
        "INSERT INTO messages (conversation_id, sender, text, created_at, attachment) VALUES (?, ?, '', ?, ?)",
        (conv_id, session['username'], now, filename)
    )
    db.commit()
    db.close()
    return jsonify({'sender': session['username'], 'text': '', 'time': now, 'attachment': filename})


# === Elenco dei file condivisi (per la drawer "File condivisi"), aggiornabile senza reload ===
@app.route("/api/files")
def api_files():
    if 'username' not in session:
        return jsonify([]), 403
    names = os.listdir(UPLOAD_FOLDER)
    result = []
    for f in sorted(names):
        if f.endswith('.sig'):
            continue
        result.append({
            'name': f,
            'has_sig': f + '.sig' in names,
            'is_audio': f.endswith('.wav'),
        })
    return jsonify(result)


# === Download di un file ===
@app.route('/files/<filename>')
def serve_file(filename):
    if 'username' not in session:
        return redirect(url_for('index'))
    file_path = os.path.join(UPLOAD_FOLDER, filename)
    if os.path.exists(file_path):
        return send_file(file_path, as_attachment=True)
    else:
        return "File non trovato", 404


# === Cancella tutti i file caricati ===
@app.route("/clear_files", methods=["POST"])
def clear_files():
    for filename in os.listdir(UPLOAD_FOLDER):
        file_path = os.path.join(UPLOAD_FOLDER, filename)
        if os.path.isfile(file_path):
            os.remove(file_path)
    return redirect(url_for('index'))


# === Server HTTPS con richiesta di certificato client ===
if __name__ == '__main__':
    from werkzeug.serving import WSGIRequestHandler

    # Custom handler per estrarre il certificato client nella request
    class PeerCertWSGIRequestHandler(WSGIRequestHandler):
        def make_environ(self):
            environ = super().make_environ()
            if self.connection and hasattr(self.connection, 'getpeercert'):
                cert = self.connection.getpeercert(True)
                if cert:
                    from OpenSSL import crypto
                    x509 = crypto.load_certificate(crypto.FILETYPE_ASN1, cert)
                    pem_cert = crypto.dump_certificate(crypto.FILETYPE_PEM, x509).decode('utf-8')
                    environ['SSL_CLIENT_CERT'] = pem_cert
            return environ

    # Setup TLS: certificato server, chiave e CA
    import ssl
    SERVER_CERT = os.path.join(BASE_DIR, "certs/myServer/server.crt")
    SERVER_KEY = os.path.join(BASE_DIR, "certs/myServer/server.key")
    CA_CERT = os.path.join(BASE_DIR, "certs/myCA/ca.crt")

    # Richiede certificato client (mutual TLS)
    context = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
    context.load_cert_chain(certfile=SERVER_CERT, keyfile=SERVER_KEY)
    context.load_verify_locations(cafile=CA_CERT)
    context.verify_mode = ssl.CERT_REQUIRED

    local_ip = get_lan_ip()
    print(f"\033[0;32m[OK]\033[0m Server in ascolto su https://{local_ip}:5010 (e su https://localhost:5010 in locale)")

    # Avvia il server Flask su HTTPS con autenticazione a 2 vie
    app.run(
        host='0.0.0.0',
        port=5010,
        ssl_context=context,
        request_handler=PeerCertWSGIRequestHandler
    )
