#!/usr/bin/env bash
# Install loon-reflect (self-maintained edition). Run with sudo.
#   sudo ./install.sh [--dry-run]
# Auto-discovers Loon instances by hostname prefix; no IOS_IP editing
# needed unless discovery does not fit your setup (see loon-reflect.conf).
set -euo pipefail
cd "$(dirname "$0")"
DRY_RUN=0
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=1

die() { echo "ERROR: $*" >&2; exit 1; }
run() { if [[ "$DRY_RUN" == "1" ]]; then printf '[dry-run] %s\n' "$*"; else "$@"; fi; }

# --- validation (fail early, before touching anything) --------------------
if [[ "$DRY_RUN" != "1" && "$(id -u)" != "0" ]]; then
  die "run with sudo (root required to install systemd units and nft rules)"
fi
if [[ "$DRY_RUN" != "1" ]]; then
  for cmd in bash python3 tailscale nft systemctl; do
    command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
  done
fi
bash -n loon-reflect.sh || die "loon-reflect.sh has a syntax error"

# Validate any explicitly configured IOS_IP (format + CGNAT range + peer).
if [[ -f loon-reflect.conf ]]; then
  # shellcheck disable=SC1091
  set -a; . ./loon-reflect.conf; set +a
fi
if [[ -n "${IOS_IP:-}" ]]; then
  IFS=, read -ra _ips <<<"$IOS_IP"
  for ip in "${_ips[@]}"; do
    ip="${ip//[[:space:]]/}"
    python3 -c 'import ipaddress,sys; a=ipaddress.ip_address(sys.argv[1]); sys.exit(0 if a in ipaddress.ip_network("100.64.0.0/10") else 1)' "$ip" 2>/dev/null \
      || die "IOS_IP '$ip' is not a valid Tailscale CGNAT address (100.64.0.0/10); fix loon-reflect.conf or leave IOS_IP empty for auto-discovery"
  done
fi

# --- pre-check the new ruleset before overwriting anything ----------------
# (skipped in dry-run: CI machines may lack tailscale/nft and any instances)
if [[ "$DRY_RUN" != "1" ]]; then
  bash ./loon-reflect.sh check \
    || die "new ruleset failed pre-check; nothing installed, existing reflection untouched"
fi

# --- install with backup of anything we overwrite -------------------------
backup() {
  [[ -e "$1" ]] || return 0
  local bak
  bak="$1.bak.$(date +%Y%m%d%H%M%S)"
  run cp -a "$1" "$bak"
  echo "backed up $1 -> $bak"
}
backup /usr/local/sbin/loon-reflect.sh
backup /etc/systemd/system/loon-reflect.service
backup /etc/systemd/system/loon-reflect-reconcile.service
backup /etc/systemd/system/loon-reflect-reconcile.timer

run install -m 0755 loon-reflect.sh /usr/local/sbin/loon-reflect.sh
run install -m 0644 loon-reflect.service /etc/systemd/system/loon-reflect.service
run install -m 0644 loon-reflect-reconcile.service /etc/systemd/system/loon-reflect-reconcile.service
run install -m 0644 loon-reflect-reconcile.timer /etc/systemd/system/loon-reflect-reconcile.timer
# Config: install once, never overwrite the user's copy.
if [[ ! -e /etc/loon-reflect.conf ]]; then
  run install -m 0644 loon-reflect.conf.example /etc/loon-reflect.conf
else
  echo "keeping existing /etc/loon-reflect.conf"
fi

run systemctl daemon-reload
run systemctl enable loon-reflect.service loon-reflect-reconcile.timer
# Apply the NEW rules directly (atomic table replace) instead of
# `systemctl restart`: restart would first run the old unit's ExecStop
# (remove: delete table + withdraw route) and only then apply — if the
# new apply failed, a working reflection would already be torn down.
# Direct apply syntax-checks before replacing anything; on failure the
# old table and route stay exactly as they were.
if [[ "$DRY_RUN" == "1" ]]; then
  echo "[dry-run] source /etc/loon-reflect.conf; /usr/local/sbin/loon-reflect.sh check && /usr/local/sbin/loon-reflect.sh apply"
  echo "[dry-run] systemctl start loon-reflect.service (no-op if already active)"
else
  # shellcheck disable=SC1091
  [[ -f /etc/loon-reflect.conf ]] && { set -a; . /etc/loon-reflect.conf; set +a; }
  /usr/local/sbin/loon-reflect.sh check \
    || die "new ruleset failed pre-check; existing reflection untouched"
  /usr/local/sbin/loon-reflect.sh apply \
    || die "apply failed; previous table/route state preserved by loon-reflect.sh"
  systemctl start loon-reflect.service
fi
run systemctl restart loon-reflect-reconcile.timer

# --- readback verification -------------------------------------------------
if [[ "$DRY_RUN" != "1" ]]; then
  systemctl --no-pager status loon-reflect.service || true
  /usr/local/sbin/loon-reflect.sh status
  nft list table ip loon_reflect >/dev/null \
    || die "nft table missing after install — check: journalctl -u loon-reflect"
  echo "OK. Approve 10.7.0.1/32 in the Tailscale admin console if status says NOT primary."
fi
