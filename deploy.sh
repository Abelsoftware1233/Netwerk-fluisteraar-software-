#!/bin/bash
# Netwerkverkeer Fluisteraar - deploy script
# Gebruik (vanuit de map met server.py, monitor.py, index.html, ...):
#   bash deploy.sh
# Optioneel:
#   CERTBOT_EMAIL=jij@mail.nl bash deploy.sh
#   BASIC_AUTH_USER=abel BASIC_AUTH_PASS=geheim bash deploy.sh   (wachtwoord op de site)
set -e

DOMAIN="fluisteraarserver.abelsoftware123.com"
SERVER_IP="95.98.49.233"
SERVICE="netwerkfluisteraar"
PORT=5005
EMAIL="${CERTBOT_EMAIL:-}"
AUTH_USER="${BASIC_AUTH_USER:-}"
AUTH_PASS="${BASIC_AUTH_PASS:-}"

REPO_DIR=$(pwd)
USER_NAME=$(whoami)

echo "========================================"
echo " Netwerkverkeer Fluisteraar Setup"
echo " Domein: $DOMAIN  ($SERVER_IP)"
echo "========================================"

echo ">>> 0. Controleren of alle bestanden aanwezig zijn..."
for f in server.py monitor.py index.html style.css script.js ui.js requirements.txt; do
  if [ ! -f "$REPO_DIR/$f" ]; then
    echo "FOUT: $f ontbreekt in $REPO_DIR. Draai deploy.sh in de projectmap."
    exit 1
  fi
done

if ss -ltn "sport = :$PORT" | grep -q LISTEN && ! systemctl is-active --quiet $SERVICE; then
  echo "FOUT: poort $PORT is al in gebruik door iets anders. Pas PORT aan in deploy.sh en geef PORT mee in de service."
  exit 1
fi

echo ">>> 1. Systeem-pakketten installeren..."
sudo apt-get update -y
sudo apt-get install -y python3 python3-venv python3-pip net-tools lsof iproute2 curl nginx certbot python3-certbot-nginx dnsutils apache2-utils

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
Description=Netwerkverkeer Fluisteraar (Flask backend + frontend)
After=network.target

[Service]
User=$USER_NAME
WorkingDirectory=$REPO_DIR
Environment=HOST=127.0.0.1
Environment=PORT=$PORT
Environment=LOCAL_COUNTRY=NL
Environment=SCAN_INTERVAL=60
ExecStart=$REPO_DIR/venv/bin/python server.py
# Nodig zodat lsof de procesnamen van alle verbindingen kan zien
AmbientCapabilities=CAP_SYS_PTRACE CAP_DAC_READ_SEARCH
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
AUTH_LINES=""
if [ -n "$AUTH_USER" ] && [ -n "$AUTH_PASS" ]; then
  sudo htpasswd -bc /etc/nginx/.htpasswd-fluisteraar "$AUTH_USER" "$AUTH_PASS"
  AUTH_LINES='auth_basic "Fluisteraar"; auth_basic_user_file /etc/nginx/.htpasswd-fluisteraar;'
  echo "Wachtwoordbeveiliging aan voor gebruiker $AUTH_USER."
else
  echo "Let op: site is openbaar (geen wachtwoord). Gebruik BASIC_AUTH_USER/BASIC_AUTH_PASS om af te schermen."
fi

sudo bash -c "cat > /etc/nginx/sites-available/$DOMAIN <<EOF
server {
    listen 80;
    server_name $DOMAIN;
    $AUTH_LINES

    location /api/stream {
        proxy_pass http://127.0.0.1:$PORT;
        proxy_http_version 1.1;
        proxy_set_header Connection '';
        proxy_buffering off;
        proxy_cache off;
        proxy_read_timeout 1h;
    }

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
fi

echo ">>> 8. Eindtest: alle statische bestanden en de API..."
FAIL=0
check() {
  local path="$1"
  local code
  if [ -n "$AUTH_USER" ]; then
    code=$(curl -s -o /dev/null -w "%{http_code}" -u "$AUTH_USER:$AUTH_PASS" -H "Host: $DOMAIN" "http://127.0.0.1$path")
  else
    code=$(curl -s -o /dev/null -w "%{http_code}" -H "Host: $DOMAIN" "http://127.0.0.1$path")
  fi
  # 200 = direct OK, 301 = nginx redirect naar https (certbot)
  if [ "$code" = "200" ] || [ "$code" = "301" ]; then
    echo "  OK   $path ($code)"
  else
    echo "  FOUT $path ($code)"
    FAIL=1
  fi
}
for p in / /style.css /script.js /ui.js /api/status /api/scan /api/devices /api/connections/foreign /api/connections/high-risk; do
  check "$p"
done

echo "========================================"
if [ "$FAIL" = "0" ]; then
  echo " Alles werkt! Site: https://$DOMAIN"
else
  echo " Sommige tests faalden. Zie: journalctl -u $SERVICE -n 50 --no-pager"
fi
echo " Status: sudo systemctl status $SERVICE"
echo " Logs:   journalctl -u $SERVICE -f"
echo "========================================"
