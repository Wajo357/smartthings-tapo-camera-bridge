#!/usr/bin/env bash
set -e

cd "$(dirname "$0")"
echo "=== Unofficial LAN Bridge for Tapo Cameras & SmartThings ==="

PY_BIN=$(command -v python3.11 || command -v python3)
echo "Using Python: $PY_BIN"

if [ ! -d "venv" ]; then
  "$PY_BIN" -m venv venv
fi

./venv/bin/pip install --upgrade pip "setuptools<70" wheel
./venv/bin/pip install -r requirements.txt

# Fallback for older OS releases (e.g., Debian Buster / OpenSSL 1.1)
if ! ./venv/bin/python3 -c "import pytapo" >/dev/null 2>&1; then
  echo "Building cffi and cryptography 3.3.2 for OpenSSL 1.1 compatibility..."
  ./venv/bin/pip install --force-reinstall --no-binary cffi cffi
  ./venv/bin/pip install --no-build-isolation --no-binary cryptography "cryptography==3.3.2"
fi

if [ ! -f "tapo_secrets.json" ]; then
  read -rp "Enter your TP-Link / Tapo Cloud email: " TP_USER
  read -rsp "Enter your TP-Link / Tapo Cloud password: " TP_PASS
  echo ""
  echo "Optional: Enter your Tapo Camera Account (Device Settings -> Advanced -> Camera Account)"
  echo "for <1-2s local ONVIF instant Motion/Person alerts (or press Enter to skip):"
  read -rp "Camera Account username [optional]: " CAM_USER
  CAM_PASS=""
  if [ -n "$CAM_USER" ]; then
    read -rsp "Camera Account password: " CAM_PASS
    echo ""
  fi
  cat << JSON > tapo_secrets.json
{
  "username": "$TP_USER",
  "password": "$TP_PASS",
  "camera_username": "$CAM_USER",
  "camera_password": "$CAM_PASS"
}
JSON
  chmod 600 tapo_secrets.json
  echo "Saved credentials to tapo_secrets.json (chmod 600)."
fi

sudo tee /etc/systemd/system/tapo-bridge.service > /dev/null << SERVICE
[Unit]
Description=Tapo Camera LAN Bridge for SmartThings
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$USER
WorkingDirectory=$(pwd)
ExecStart=$(pwd)/venv/bin/python3 -u $(pwd)/tapo_bridge.py
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
SERVICE

sudo systemctl daemon-reload
sudo systemctl enable --now tapo-bridge.service
echo "Done! tapo-bridge.service is running on HTTP :5062 / UDP :5063."
