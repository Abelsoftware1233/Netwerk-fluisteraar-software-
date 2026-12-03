"""
NEXUS MAILER — Python Backend Server
Flask SMTP relay for bulk email transmission

Install:
    pip install flask flask-cors

Run:
    python server.py

Frontend + API draaien samen op http://HOST:PORT (standaard 127.0.0.1:5011)
"""

import os
import smtplib
import ssl
import re
import logging
from email.mime.text import MIMEText
from email.mime.multipart import MIMEMultipart
from email.utils import formataddr
from flask import Flask, request, jsonify, send_from_directory
from flask_cors import CORS

logging.basicConfig(
    level=logging.INFO,
    format='[%(asctime)s] %(levelname)s  %(message)s'
)

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
HOST = os.environ.get('HOST', '127.0.0.1')
PORT = int(os.environ.get('PORT', '5011'))

app = Flask(__name__)
CORS(app)

EMAIL_RE = re.compile(r'^[^@\s<>,;]+@[^@\s<>,;]+\.[^@\s<>,;]+$')


def clean_header(value) -> str:
    """Verwijder regeleinden zodat headers niet geïnjecteerd kunnen worden."""
    return re.sub(r'[\r\n]+', ' ', str(value or '')).strip()


# ─── STATISCHE BESTANDEN (frontend) ────────────────────────────────

STATIC_FILES = {'index.html', 'style.css', 'script.js'}


@app.route('/')
def index():
    return send_from_directory(BASE_DIR, 'index.html')


@app.route('/<path:filename>')
def static_files(filename):
    # Alleen de frontend-bestanden uitleveren (nooit server.py)
    if filename in STATIC_FILES:
        return send_from_directory(BASE_DIR, filename)
    return jsonify({'error': 'Not found'}), 404


# ─── SMTP HELPERS ──────────────────────────────────────────────────

def smtp_connect(cfg: dict):
    """Create and return an authenticated SMTP connection."""
    host     = cfg.get('host', 'smtp.gmail.com')
    port     = int(cfg.get('port', 587))
    user     = cfg.get('user', '')
    password = cfg.get('pass', '')

    ctx = ssl.create_default_context()

    if port == 465:
        server = smtplib.SMTP_SSL(host, port, context=ctx, timeout=10)
    else:
        server = smtplib.SMTP(host, port, timeout=10)
        server.ehlo()
        server.starttls(context=ctx)
        server.ehlo()

    server.login(user, password)
    return server


def build_mime(cfg: dict, recipient: dict, subject: str, body_html: str):
    """Build a MIME email message."""
    from_name  = cfg.get('fromName', '')
    from_email = cfg.get('fromEmail') or cfg.get('user', '')

    msg = MIMEMultipart('alternative')
    msg['Subject'] = clean_header(subject)
    msg['From']    = formataddr((clean_header(from_name), clean_header(from_email)))
    msg['To']      = clean_header(recipient.get('email', ''))

    # Strip tags for plain-text
    plain = re.sub(r'<[^>]+>', '', body_html).strip()
    msg.attach(MIMEText(plain,    'plain'))
    msg.attach(MIMEText(body_html, 'html'))
    return msg


# ─── ROUTES ────────────────────────────────────────────────────────

@app.route('/api/test', methods=['POST'])
def test_connection():
    """Test SMTP connectivity without sending."""
    data = request.get_json(force=True) or {}
    cfg  = data.get('cfg', data)  # allow flat or nested

    try:
        server = smtp_connect(cfg)
        server.quit()
        logging.info('SMTP test OK — %s:%s', cfg.get('host'), cfg.get('port'))
        return jsonify({'ok': True, 'message': 'Connection successful'})
    except Exception as e:
        logging.error('SMTP test FAILED — %s', e)
        return jsonify({'ok': False, 'error': str(e)}), 400


@app.route('/api/send', methods=['POST'])
def send_email():
    """Send a single personalised email."""
    data = request.get_json(force=True) or {}
    cfg       = data.get('cfg', {})
    recipient = data.get('recipient', {})
    subject   = data.get('subject', '')
    body      = data.get('body', '')

    if not recipient.get('email'):
        return jsonify({'ok': False, 'error': 'Missing recipient email'}), 400
    if not EMAIL_RE.match(recipient['email']):
        return jsonify({'ok': False, 'error': 'Invalid recipient email'}), 400

    try:
        msg    = build_mime(cfg, recipient, subject, body)
        server = smtp_connect(cfg)
        server.sendmail(
            cfg.get('fromEmail') or cfg.get('user', ''),
            [recipient['email']],
            msg.as_string()
        )
        server.quit()
        logging.info('SENT -> %s', recipient['email'])
        return jsonify({'ok': True})
    except Exception as e:
        logging.error('FAIL -> %s  error: %s', recipient.get('email'), e)
        return jsonify({'ok': False, 'error': str(e)}), 500


@app.route('/api/send_bulk', methods=['POST'])
def send_bulk():
    """
    Send to a full list in one call (opens one SMTP connection per batch).
    Body: { cfg, recipients:[{name,email}], subject, body }
    Returns: { ok, sent, failed, errors:[...] }
    """
    data       = request.get_json(force=True) or {}
    cfg        = data.get('cfg', {})
    recipients = data.get('recipients', [])
    subject    = data.get('subject', '')
    body_tpl   = data.get('body', '')

    sent   = 0
    failed = 0
    errors = []

    try:
        server = smtp_connect(cfg)
    except Exception as e:
        return jsonify({'ok': False, 'error': 'SMTP auth failed: ' + str(e)}), 500

    from_addr = cfg.get('fromEmail') or cfg.get('user', '')

    for r in recipients:
        email = r.get('email', '')
        if not EMAIL_RE.match(email):
            failed += 1
            errors.append({'email': email, 'error': 'Invalid email'})
            continue
        name  = r.get('name') or email.split('@')[0]
        msg   = None

        def personalise(tpl):
            return tpl.replace('{name}', name).replace('{email}', email)

        try:
            msg = build_mime(cfg, r, personalise(subject), personalise(body_tpl))
            server.sendmail(from_addr, [email], msg.as_string())
            sent += 1
            logging.info('BULK SENT -> %s', email)
        except smtplib.SMTPServerDisconnected:
            # Reconnect and retry
            try:
                server = smtp_connect(cfg)
                if msg is None:
                    msg = build_mime(cfg, r, personalise(subject), personalise(body_tpl))
                server.sendmail(from_addr, [email], msg.as_string())
                sent += 1
            except Exception as retry_err:
                failed += 1
                errors.append({'email': email, 'error': str(retry_err)})
        except Exception as e:
            failed += 1
            errors.append({'email': email, 'error': str(e)})
            logging.error('BULK FAIL -> %s  %s', email, e)

    try:
        server.quit()
    except Exception:
        pass

    logging.info('Bulk complete — sent:%d failed:%d', sent, failed)
    return jsonify({'ok': True, 'sent': sent, 'failed': failed, 'errors': errors})


@app.route('/api/status', methods=['GET'])
def status():
    return jsonify({'ok': True, 'service': 'NEXUS_MAILER', 'version': '3.7.1'})


# ─── RUN ───────────────────────────────────────────────────────────

if __name__ == '__main__':
    print(f"NEXUS MAILER - Python SMTP Backend op http://{HOST}:{PORT}")
    app.run(host=HOST, port=PORT, debug=False, threaded=True)
