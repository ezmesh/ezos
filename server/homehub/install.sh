#!/bin/sh
# Install or upgrade the home hub on a Debian / Raspberry Pi OS host.
# Run as root from this directory: sudo sh install.sh
# Keeps an existing /etc/homehub/homehub.ini, database and secrets.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
id homehub >/dev/null 2>&1 || useradd --system --home /var/lib/homehub --shell /usr/sbin/nologin homehub
install -d -m 0755 /opt/homehub /opt/homehub/static /etc/homehub
install -m 0644 "$here/homehub.py" /opt/homehub/homehub.py
install -m 0644 "$here"/static/* /opt/homehub/static/
install -d -m 0700 -o homehub -g homehub /var/lib/homehub /var/lib/homehub/secrets
if [ ! -f /etc/homehub/homehub.ini ]; then
    install -m 0640 -g homehub "$here/homehub.example.ini" /etc/homehub/homehub.ini
    echo "edit /etc/homehub/homehub.ini, then run this script again"
fi
install -m 0644 "$here/homehub.service" /etc/systemd/system/homehub.service
runuser -u homehub -- python3 /opt/homehub/homehub.py -c /etc/homehub/homehub.ini init
systemctl daemon-reload
systemctl enable homehub.service
systemctl restart homehub.service
systemctl --no-pager --lines=3 status homehub.service || true
