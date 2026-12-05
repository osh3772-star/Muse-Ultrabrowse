#!/usr/bin/env bash
# heal-units.sh — Muse Ultra systemd units self-heal (2026-12-01).
#
# The keeper and API unit files live in /etc/systemd/system, which does
# NOT survive a VM replacement (only the home directory persists). After
# every replacement the services were silently gone until someone
# re-registered them by hand (happened twice on 2026-12-01 alone).
#
# This script is the recovery procedure, mechanized: it rewrites any
# unit file that is missing or differs from the canonical content,
# reloads systemd when anything changed, and makes sure every service
# is enabled+active. Units: the keeper (which warms every instance in
# the instances.sh registry), the H255 SOCKS tunnel (Ultra's egress
# since 2026-12-05), plus one API unit per instance
# (muse-ultra-api.service = main, muse-ultra-api-w1.service, ...),
# each starting its instance through `instances.sh api <name>` so the
# env bundle has a single source of truth. Idempotent; safe anytime.
#
# Output contract (for the watchdog hook's poll script, watch-units.sh):
#   OK                — everything was already in place (stay silent)
#   HEALED <details>  — something had to be restored
#   FAILED <details>  — a service is still not active afterwards
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UNIT_DIR=/etc/systemd/system
CHANGED=""
# shellcheck source=instances.sh
source "$HERE/instances.sh"

write_unit() { # label dest
  local label="$1" dest="$UNIT_DIR/$2" tmp
  tmp=$(mktemp)
  cat > "$tmp"
  if [ ! -f "$dest" ] || ! cmp -s "$tmp" "$dest"; then
    cp "$tmp" "$dest"
    CHANGED="$CHANGED $label"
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

write_unit tunnel muse-ultra-tunnel.service <<EOF
[Unit]
Description=Muse Ultra H255 SOCKS tunnel (Ultra egress via home IP)
After=network.target

[Service]
Type=simple
Environment=HOME=/home/hatch
ExecStart=/usr/bin/ssh -N -D 1080 -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -o ConnectTimeout=30 -o ProxyCommand="python3 /home/hatch/.ssh/proxycmd_ts.py %%h %%p" -i /home/hatch/.ssh/id_muse_pc -o UserKnownHostsFile=/home/hatch/.ssh/known_hosts_pc -o StrictHostKeyChecking=yes eric5@100.82.121.55
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

UNITS="muse-ultra-keeper.service muse-ultra-tunnel.service"
for inst in main $UB_INSTANCES; do
  if [ "$inst" = main ]; then unit=muse-ultra-api.service; else unit="muse-ultra-api-$inst.service"; fi
  UNITS="$UNITS $unit"
  write_unit "api-$inst" "$unit" <<EOF
[Unit]
Description=Muse Ultra local HTTP API, instance $inst (see instances.sh for its port)
After=network.target muse-ultra-keeper.service

[Service]
Type=simple
WorkingDirectory=$HERE
Environment=PATH=/usr/bin:/home/hatch/.local/bin:/usr/local/bin:/bin
Environment=HOME=/home/hatch
ExecStart=$HERE/instances.sh api $inst
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
done

[ -n "$CHANGED" ] && systemctl daemon-reload
# shellcheck disable=SC2086
systemctl enable --now $UNITS >/dev/null 2>&1 || true

FAIL=""
# shellcheck disable=SC2086
for s in $UNITS; do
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
