#!/bin/bash
# Abel123 Mail (NEXUS MAILER) - deploy script
# Gebruik (vanuit de map met server.py, index.html, ...):
#   bash deploy.sh
# Optioneel:
#   CERTBOT_EMAIL=jij@mail.nl bash deploy.sh
#   BASIC_AUTH_USER=abel BASIC_AUTH_PASS=geheim bash deploy.sh
#   BASIC_AUTH=off bash deploy.sh        (site zonder wachtwoord, niet aanbevolen)
set -e

DOMAIN="mailserver.abelsoftware123.com"
SERVER_IP="95.98.49.233"
SERVICE="abel123mail"
PORT=5011
EMAIL="${CERTBOT_EMAIL:-}"
AUTH_MODE="${BASIC_AUTH:-on}"
AUTH_USER="${BASIC_AUTH_USER:-abel}"
AUTH_PASS="${BASIC_AUTH_PASS:-}"
HTPASSWD_FILE="/etc/nginx/.htpasswd-$SERVICE"

REPO_DIR=$(pwd)
USER_NAME=$(whoami)

echo "========================================"
echo " Abel123 Mail (NEXUS MAILER) Setup"
echo " Domein: $DOMAIN  ($SERVER_IP)"
echo "========================================"

echo ">>> 0. Controleren of alle bestanden aanwezig zijn..."
for f in server.py index.html style.css script.js requirements.txt; do
  if [ ! -f "$REPO_DIR/$f" ]; then
    echo "FOUT: $f ontbreekt in $REPO_DIR. Draai deploy.sh in de projectmap."
    exit 1
  fi
done

if ss -ltn "sport = :$PORT" | grep -q LISTEN && ! systemctl is-active --quiet $SERVICE; then
  echo "FOUT: poort $PORT is al in gebruik door iets anders. Pas PORT aan in deploy.sh en server.py."
  exit 1
fi

echo ">>> 1. Systeem-pakketten installeren..."
sudo apt-get update -y
sudo apt-get install -y python3 python3-venv python3-pip iproute2 curl nginx certbot python3-certbot-nginx dnsutils apache2-utils openssl

echo ">>> 2. DNS controleren..."
RESOLVED_IP=$(dig +short "$DOMAIN" | tail -n1 || true)
if [ "$RESOLVED_IP" = "$SERVER_IP" ]; then
  echo "DNS OK: $DOMAIN -> $RESOLVED_IP"
  DNS_OK=1
else
  DNS_OK=0
  echo "WAARSCHUWING: $DOMAIN wijst nu naar '${RESOLVED_IP:-niets}', verwacht $SERVER_IP."
  echo "Zet bij Strato een A-record: $DOMAIN -> $SERVER_IP (SSL wordt dan overgeslagen)."
fi

echo ">>> 3. Python omgeving..."
cd "$REPO_DIR"
python3 -m venv venv
source venv/bin/activate
pip install --upgrade pip
pip install -r requirements.txt
deactivate

echo ">>> 4. systemd service $SERVICE.service..."
sudo bash -c "cat > /etc/systemd/system/$SERVICE.service <<EOF
[Unit]
Description=Abel123 Mail (NEXUS MAILER, Flask backend + frontend)
After=network.target

[Service]
User=$USER_NAME
WorkingDirectory=$REPO_DIR
Environment=HOST=127.0.0.1
Environment=PORT=$PORT
ExecStart=$REPO_DIR/venv/bin/python server.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF"

sudo systemctl daemon-reload
sudo systemctl enable $SERVICE
sudo systemctl restart $SERVICE

echo ">>> 5. Wachten tot de backend antwoordt..."
for i in $(seq 1 20); do
  if curl -fs "http://127.0.0.1:$PORT/api/status" >/dev/null; then
    echo "Backend is online."
    break
  fi
  sleep 1
  if [ "$i" = "20" ]; then
    echo "FOUT: backend start niet. Zie: journalctl -u $SERVICE -n 50 --no-pager"
    exit 1
  fi
done

echo ">>> 6. nginx reverse proxy voor $DOMAIN..."
# Deze tool laat de server verbinden met willekeurige SMTP-servers en mails versturen,
# dus standaard staat er een wachtwoord op de site.
AUTH_LINES=""
GENERATED_PASS=""
if [ "$AUTH_MODE" != "off" ]; then
  if [ -z "$AUTH_PASS" ]; then
    if [ -f "$HTPASSWD_FILE" ]; then
      echo "Bestaand wachtwoord blijft gelden ($HTPASSWD_FILE)."
    else
      AUTH_PASS=$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-16)
      GENERATED_PASS="$AUTH_PASS"
    fi
  fi
  if [ -n "$AUTH_PASS" ]; then
    sudo htpasswd -bc "$HTPASSWD_FILE" "$AUTH_USER" "$AUTH_PASS"
  fi
  AUTH_LINES="auth_basic \"Abel123 Mail\"; auth_basic_user_file $HTPASSWD_FILE;"
  AUTH_ON=1
else
  AUTH_ON=0
  echo "WAARSCHUWING: wachtwoordbeveiliging staat UIT; iedereen kan via deze server mailen."
fi

sudo bash -c "cat > /etc/nginx/sites-available/$DOMAIN <<EOF
server {
    listen 80;
    server_name $DOMAIN;
    client_max_body_size 5m;
    $AUTH_LINES

    location / {
        proxy_pass http://127.0.0.1:$PORT;
        proxy_set_header Host \\\$host;
        proxy_set_header X-Real-IP \\\$remote_addr;
        proxy_set_header X-Forwarded-For \\\$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \\\$scheme;
        proxy_read_timeout 120s;
    }
}
EOF"
sudo ln -sf "/etc/nginx/sites-available/$DOMAIN" "/etc/nginx/sites-enabled/$DOMAIN"
sudo nginx -t
sudo systemctl reload nginx

echo ">>> 7. SSL-certificaat (Let's Encrypt)..."
if [ "$DNS_OK" = "1" ]; then
  if [ -n "$EMAIL" ]; then
    sudo certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos -m "$EMAIL" --redirect
  else
    sudo certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos --register-unsafely-without-email --redirect
  fi
else
  echo "SSL overgeslagen (DNS wijst nog niet naar $SERVER_IP). Draai later: sudo certbot --nginx -d $DOMAIN"
  echo "Let op: zonder SSL gaat het wachtwoord en je SMTP-login onversleuteld NIET over de lijn!"
fi

echo ">>> 8. Eindtest: alle statische bestanden en de API..."
FAIL=0
check() {
  local path="$1" expect="$2" code
  code=$(curl -s -o /dev/null -w "%{http_code}" -H "Host: $DOMAIN" "http://127.0.0.1$path" \
         ${AUTH_PASS:+-u "$AUTH_USER:$AUTH_PASS"})
  # Zonder bekend wachtwoord (bestaand .htpasswd) verwachten we 401 = beveiliging werkt
  if [ "$code" = "200" ] || [ "$code" = "301" ] || { [ "$AUTH_ON" = "1" ] && [ -z "$AUTH_PASS" ] && [ "$code" = "401" ]; }; then
    echo "  OK   $path ($code)"
  else
    echo "  FOUT $path ($code)"
    FAIL=1
  fi
}
for p in / /style.css /script.js /api/status; do
  check "$p"
done
# Directe test van de backend, los van nginx
for p in / /style.css /script.js /api/status; do
  code=$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:$PORT$p")
  if [ "$code" = "200" ]; then echo "  OK   backend $p ($code)"; else echo "  FOUT backend $p ($code)"; FAIL=1; fi
done

echo "========================================"
if [ "$FAIL" = "0" ]; then
  echo " Alles werkt! Site: https://$DOMAIN"
else
  echo " Sommige tests faalden. Zie: journalctl -u $SERVICE -n 50 --no-pager"
fi
if [ "$AUTH_ON" = "1" ]; then
  echo " Login: gebruiker '$AUTH_USER'"
  if [ -n "$GENERATED_PASS" ]; then
    echo " Wachtwoord (gegenereerd, bewaar dit nu): $GENERATED_PASS"
  elif [ -n "$AUTH_PASS" ]; then
    echo " Wachtwoord: het door jou opgegeven wachtwoord"
  else
    echo " Wachtwoord: ongewijzigd (bestaand)"
  fi
fi
echo " Status: sudo systemctl status $SERVICE"
echo " Logs:   journalctl -u $SERVICE -f"
echo "========================================"
