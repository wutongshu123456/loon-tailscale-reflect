#!/usr/bin/env bash
# Fully uninstall loon-reflect and restore original state. Run with sudo.
#   sudo ./uninstall.sh [--keep-config]
set -euo pipefail
[[ "$(id -u)" == "0" ]] || { echo "ERROR: run with sudo" >&2; exit 1; }

systemctl disable --now loon-reflect-reconcile.timer 2>/dev/null || true
# Remove exactly once: if the unit is active, disable --now runs ExecStop
# (loon-reflect.sh remove); only run remove directly when it is not.
if systemctl is-active --quiet loon-reflect.service 2>/dev/null; then
  systemctl disable --now loon-reflect.service 2>/dev/null || true
else
  systemctl disable loon-reflect.service 2>/dev/null || true
  [[ -x /usr/local/sbin/loon-reflect.sh ]] && /usr/local/sbin/loon-reflect.sh remove || true
fi

rm -f /etc/systemd/system/loon-reflect.service \
      /etc/systemd/system/loon-reflect-reconcile.service \
      /etc/systemd/system/loon-reflect-reconcile.timer \
      /usr/local/sbin/loon-reflect.sh \
      /etc/sysctl.d/99-loon-reflect.conf
if [[ "${1:-}" != "--keep-config" ]]; then
  rm -f /etc/loon-reflect.conf
fi
systemctl daemon-reload
echo "Uninstalled. Also remove the Loon-side changes and cancel the 10.7.0.1/32 approval in the Tailscale admin console."
