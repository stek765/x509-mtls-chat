from flask import Flask, request, render_template, redirect, url_for, jsonify, send_from_directory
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


def current_user():
    """CN del certificato client di questa connessione, solo se è in users.txt.
    Niente cookie di sessione: l'identità si rilegge dal certificato a ogni richiesta,
    così togliere un nome da users.txt blocca l'utente alla richiesta successiva."""
    cn = request.environ.get('SSL_CLIENT_CN')
    return cn if cn and cn in load_allowed_users() else None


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
    cn = request.environ.get('SSL_CLIENT_CN')
    if not cn:
        return "Certificato client mancante", 403
    if cn not in load_allowed_users():
        return f"Accesso negato: {cn} non è autorizzato", 403
    return render_template("index.html", username=cn, ssid=get_ssid())


# === Elenco utenti autorizzati (per avviare una nuova chat privata) ===
@app.route("/api/users")
def api_users():
    me = current_user()
    if not me:
        return jsonify([]), 403
    return jsonify([u for u in load_allowed_users() if u != me])


# === Elenco conversazioni visibili all'utente corrente (gruppo + DM) ===
@app.route("/api/conversations")
def api_conversations():
    me = current_user()
    if not me:
        return jsonify([]), 403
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
    me = current_user()
    if not me:
        return jsonify({'error': 'unauthorized'}), 403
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
    me = current_user()
    if not me:
        return jsonify({'error': 'unauthorized'}), 403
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
    me = current_user()
    if not me:
        return jsonify([]), 403
    db = get_db()
    if not can_access_conversation(db, conv_id, me):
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
    me = current_user()
    if not me:
        return jsonify({'error': 'unauthorized'}), 403
    text = (request.form.get('message') or (request.get_json(silent=True) or {}).get('message') or '').strip()
    if not text:
        return jsonify({'error': 'empty'}), 400
    db = get_db()
    if not can_access_conversation(db, conv_id, me):
        db.close()
        return jsonify({'error': 'forbidden'}), 403
    now = datetime.now().strftime("%d/%m/%Y %H:%M:%S")
    db.execute(
        "INSERT INTO messages (conversation_id, sender, text, created_at) VALUES (?, ?, ?, ?)",
        (conv_id, me, text, now)
    )
    db.commit()
    db.close()
    return '', 204


# === Svuota una conversazione (gruppo o DM) ===
@app.route("/api/conversations/<int:conv_id>/clear", methods=['POST'])
def api_clear_conversation(conv_id):
    me = current_user()
    if not me:
        return jsonify({'error': 'unauthorized'}), 403
    db = get_db()
    if not can_access_conversation(db, conv_id, me):
        db.close()
        return jsonify({'error': 'forbidden'}), 403
    db.execute("DELETE FROM messages WHERE conversation_id = ?", (conv_id,))
    db.commit()
    db.close()
    return '', 204


# === Salva un file e lo firma con la chiave del server ===
def save_and_sign_file(file_storage, folder):
    filename = secure_filename(file_storage.filename or '')
    if not filename:
        return None
    os.makedirs(folder, exist_ok=True)
    # Stesso nome già presente: aggiunge _1, _2... invece di sovrascrivere il file (e la sua firma)
    base, ext = os.path.splitext(filename)
    n = 1
    while os.path.exists(os.path.join(folder, filename)):
        filename = f"{base}_{n}{ext}"
        n += 1
    filepath = os.path.join(folder, filename)
    file_storage.save(filepath)

    with open(filepath, 'rb') as f:
        subprocess.run(["openssl", "dgst", "-sha256", "-sign", SERVER_KEY,
                        "-out", filepath + '.sig', "-"], input=f.read())
    return filename


def conv_folder(conv_id):
    return os.path.join(UPLOAD_FOLDER, f"conv_{conv_id}")


# === Upload nella cartella condivisa (visibile a tutti gli utenti autorizzati) ===
@app.route("/upload", methods=['POST'])
def upload():
    if not current_user():
        return "Non autorizzato", 403
    file = request.files.get('file')
    if file:
        save_and_sign_file(file, UPLOAD_FOLDER)
    return redirect(url_for('index'))


# === Allegato di una chat: salvato in una cartella della conversazione, non in quella condivisa ===
@app.route("/api/conversations/<int:conv_id>/attachments", methods=['POST'])
def api_send_attachment(conv_id):
    me = current_user()
    if not me:
        return jsonify({'error': 'unauthorized'}), 403
    file = request.files.get('file')
    if not file or not file.filename:
        return jsonify({'error': 'no file'}), 400

    db = get_db()
    if not can_access_conversation(db, conv_id, me):
        db.close()
        return jsonify({'error': 'forbidden'}), 403

    filename = save_and_sign_file(file, conv_folder(conv_id))
    if not filename:
        db.close()
        return jsonify({'error': 'invalid filename'}), 400
    now = datetime.now().strftime("%d/%m/%Y %H:%M:%S")
    db.execute(
        "INSERT INTO messages (conversation_id, sender, text, created_at, attachment) VALUES (?, ?, '', ?, ?)",
        (conv_id, me, now, filename)
    )
    db.commit()
    db.close()
    return jsonify({'sender': me, 'text': '', 'time': now, 'attachment': filename})


# === Download di un allegato: solo per chi partecipa alla conversazione ===
@app.route("/api/conversations/<int:conv_id>/attachments/<filename>")
def api_get_attachment(conv_id, filename):
    me = current_user()
    if not me:
        return "Non autorizzato", 403
    db = get_db()
    allowed = can_access_conversation(db, conv_id, me)
    db.close()
    if not allowed:
        return "Non autorizzato", 403
    return send_from_directory(conv_folder(conv_id), filename, as_attachment=True)


# === Elenco dei file condivisi (per la drawer "File condivisi"), aggiornabile senza reload ===
@app.route("/api/files")
def api_files():
    if not current_user():
        return jsonify([]), 403
    names = [f for f in os.listdir(UPLOAD_FOLDER) if os.path.isfile(os.path.join(UPLOAD_FOLDER, f))]
    return jsonify([
        {'name': f, 'has_sig': f + '.sig' in names, 'is_audio': f.endswith('.wav')}
        for f in sorted(names) if not f.endswith('.sig')
    ])


# === Download di un file condiviso ===
@app.route('/files/<filename>')
def serve_file(filename):
    if not current_user():
        return "Non autorizzato", 403
    # send_from_directory rifiuta i percorsi che escono dalla cartella (../)
    return send_from_directory(UPLOAD_FOLDER, filename, as_attachment=True)


# === Cancella i file condivisi (gli allegati delle chat restano) ===
@app.route("/clear_files", methods=["POST"])
def clear_files():
    if not current_user():
        return "Non autorizzato", 403
    for filename in os.listdir(UPLOAD_FOLDER):
        file_path = os.path.join(UPLOAD_FOLDER, filename)
        if os.path.isfile(file_path):
            os.remove(file_path)
    return redirect(url_for('index'))


# === Server HTTPS con richiesta di certificato client ===
if __name__ == '__main__':
    from werkzeug.serving import WSGIRequestHandler

    # Mette nella request il CN del certificato client che il TLS ha già verificato con la CA
    class PeerCertWSGIRequestHandler(WSGIRequestHandler):
        def make_environ(self):
            environ = super().make_environ()
            cert = self.connection.getpeercert() if hasattr(self.connection, 'getpeercert') else None
            if cert:
                subject = dict(rdn[0] for rdn in cert['subject'])
                environ['SSL_CLIENT_CN'] = subject.get('commonName')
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
