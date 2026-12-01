#!/usr/bin/env bash
# heal-units.sh — Muse Ultra systemd units self-heal (2026-12-01).
#
# The keeper and API unit files live in /etc/systemd/system, which does
# NOT survive a VM replacement (only the home directory persists). After
# every replacement both services were silently gone until someone
# re-registered them by hand (happened twice on 2026-12-01 alone).
#
# This script is the recovery procedure, mechanized: it rewrites either
# unit file when it is missing or differs from the canonical content
# (this tree's absolute path substituted in), reloads systemd when
# anything changed, and makes sure both services are enabled+active.
# It is idempotent and safe to run at any time.
#
# Output contract (for the watchdog cron):
#   OK                — everything was already in place (stay silent)
#   HEALED <details>  — something had to be restored
#   FAILED <details>  — a service is still not active afterwards
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UNIT_DIR=/etc/systemd/system
CHANGED=""

write_unit() { # name dest
  local name="$1" dest="$UNIT_DIR/$2" tmp
  tmp=$(mktemp)
  cat > "$tmp"
  if [ ! -f "$dest" ] || ! cmp -s "$tmp" "$dest"; then
    cp "$tmp" "$dest"
    CHANGED="$CHANGED $name"
  fi
  rm -f "$tmp"
}

write_unit keeper muse-ultra-keeper.service <<EOF
[Unit]
Description=Muse Ultra daemon keep-warm (resident, no cold start)
After=network.target

[Service]
Type=simple
WorkingDirectory=$HERE
Environment=PATH=/usr/bin:/home/hatch/.local/bin:/usr/local/bin:/bin
Environment=HOME=/home/hatch
ExecStart=$HERE/keep-warm.sh
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

write_unit api muse-ultra-api.service <<EOF
[Unit]
Description=Muse Ultra local HTTP API (127.0.0.1:18765)
After=network.target muse-ultra-keeper.service

[Service]
Type=simple
WorkingDirectory=$HERE
Environment=PATH=/usr/bin:/home/hatch/.local/bin:/usr/local/bin:/bin
Environment=HOME=/home/hatch
ExecStart=/usr/bin/node $HERE/api-server.mjs
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

[ -n "$CHANGED" ] && systemctl daemon-reload
systemctl enable --now muse-ultra-keeper.service muse-ultra-api.service >/dev/null 2>&1 || true

FAIL=""
for s in muse-ultra-keeper.service muse-ultra-api.service; do
  systemctl is-active --quiet "$s" || FAIL="$FAIL $s"
done

if [ -n "$FAIL" ]; then
  echo "FAILED not-active:$FAIL"
  exit 1
fi
if [ -n "$CHANGED" ]; then
  echo "HEALED re-registered:$CHANGED"
else
  echo "OK"
fi
