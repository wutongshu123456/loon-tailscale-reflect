#!/usr/bin/env bash
# Loon loopback external reflector via Tailscale — self-maintained edition.
#
# Reflects traffic destined for 10.7.0.1 (SideStore & similar loopback
# tools) back to the iPhone through an always-on Linux tailnet host.
# Replaces Loon IP Rewrite reflect (removed in Loon 3.5.4)/LocalDevVPN.
#
# Highlights vs. the original single-IP version:
#   * auto-discovers every Loon embedded-Tailscale instance by hostname
#     prefix (loon-iphone, loon-iphone-2, ...), so instance drift after
#     Loon reconnects no longer silently breaks reflection;
#   * builds + syntax-checks the nft table BEFORE advertising the route,
#     atomically replaces it, and rolls back on failure (no black hole);
#   * parses routes with python3 from AdvertiseRoutes (pending-approval
#     routes are preserved, never silently dropped);
#   * FORWARD hairpin lives in our own nft table (no iptables mixing,
#     immune to Docker restarting and flushing iptables);
#   * SNAT only touches packets we marked in prerouting (conntrack mark),
#     never unrelated phone->phone traffic;
#   * per-instance named counters + `status` one-shot diagnosis;
#   * waits for tailscaled to be truly online, `reconcile` mode for the
#     systemd timer self-heals drift every minute;
#   * clean remove: restores routes, ip_forward and deletes sysctl file.
#
# Usage:
#   loon-reflect.sh [apply]       install rules + advertise route (default)
#   loon-reflect.sh reconcile     same as apply (timer entry point)
#   loon-reflect.sh remove        tear down and restore original state
#   loon-reflect.sh status        one-shot diagnosis with judgement
#   loon-reflect.sh discover      print discovered iPhone instance IPs
#   loon-reflect.sh check         generate + nft -c syntax-check only, change nothing
#   loon-reflect.sh --dry-run …   print what would run, change nothing
#
# Config (environment or /etc/loon-reflect.conf via systemd):
#   IOS_IP            comma list of extra iPhone IPs (optional; merged
#                     with auto-discovered ones)
#   IOS_HOST_PREFIX   hostname prefix to auto-discover (default loon-iphone)
#   IOS_DISCOVER      1/0 auto-discovery on/off (default 1)
#   REFLECT_IP        loopback address to reflect (default 10.7.0.1)
#   TS_IFACE          tailscale interface (default: auto-detect)
#   CT_MARK           conntrack mark (default 0x00107001; change if another
#                     service on this host already uses it)
#   WAIT_TIMEOUT      seconds to wait for tailscale online (default 60)
#   WARM_PEERS        1/0 keep direct paths warm in reconcile (default 1)
#   WARM_TIMEOUT      per-ping timeout for warm-up (default 1s)
#   STATE_DIR         state dir (default /var/lib/loon-reflect)
set -euo pipefail

VERSION="2.1.1"
REFLECT_IP="${REFLECT_IP:-10.7.0.1}"
IOS_HOST_PREFIX="${IOS_HOST_PREFIX:-loon-iphone}"
IOS_DISCOVER="${IOS_DISCOVER:-1}"
CT_MARK="${CT_MARK:-0x00107001}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-60}"
WARM_PEERS="${WARM_PEERS:-1}"
WARM_TIMEOUT="${WARM_TIMEOUT:-1s}"
STATE_DIR="${STATE_DIR:-/var/lib/loon-reflect}"
SYSCTL_FILE="${SYSCTL_FILE:-/etc/sysctl.d/99-loon-reflect.conf}"
TABLE="${TABLE:-loon_reflect}"
TAILSCALE_BIN="${TAILSCALE_BIN:-tailscale}"
NFT_BIN="${NFT_BIN:-nft}"
SYSCTL_BIN="${SYSCTL_BIN:-sysctl}"
DRY_RUN=0
MODE="apply"

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    apply|reconcile|remove|status|discover|check) MODE="$arg" ;;
    --help|-h)
      sed -n '2,45p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    --version) echo "loon-reflect $VERSION"; exit 0 ;;
    *) echo "unknown argument: $arg (try --help)" >&2; exit 2 ;;
  esac
done
[[ "${DRY_RUN_ENV:-0}" == "1" ]] && DRY_RUN=1

log() { printf '%s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# Run a mutating command, or just print it in dry-run mode.
run() {
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '[dry-run] %s\n' "$*"
  else
    "$@"
  fi
}

valid_ipv4() {
  local ip="$1" IFS=. parts
  read -ra parts <<<"$ip"
  [[ ${#parts[@]} -eq 4 ]] || return 1
  local p
  for p in "${parts[@]}"; do
    [[ "$p" =~ ^[0-9]{1,3}$ ]] && ((10#$p <= 255)) || return 1
  done
}

# Tailscale CGNAT range 100.64.0.0/10.
is_cgnat() {
  valid_ipv4 "$1" || return 1
  local a b
  IFS=. read -r a b _ _ <<<"$1"
  [[ "$a" == "100" ]] && ((b >= 64 && b <= 127))
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

# --- tailscale data access (overridable for tests) -------------------------
ts_status_json() {
  if [[ -n "${STATUS_JSON_FILE:-}" ]]; then cat "$STATUS_JSON_FILE"
  else "$TAILSCALE_BIN" status --json; fi
}
# Real `tailscale status --self --json` returns the FULL status object with
# PrimaryRoutes nested under .Self (verified on tailscale 1.106). Normalize
# every source to the Self object so callers read top-level fields.
ts_self_json() {
  if [[ -n "${SELF_JSON_FILE:-}" ]]; then cat "$SELF_JSON_FILE"
  elif [[ -n "${STATUS_JSON_FILE:-}" ]]; then cat "$STATUS_JSON_FILE"
  else "$TAILSCALE_BIN" status --self --json; fi |
  python3 -c 'import json,sys; d=json.load(sys.stdin); print(json.dumps(d.get("Self", d) if isinstance(d, dict) else {}))'
}
ts_prefs_json() {
  if [[ -n "${PREFS_JSON_FILE:-}" ]]; then cat "$PREFS_JSON_FILE"
  else "$TAILSCALE_BIN" debug prefs 2>/dev/null || echo '{}'; fi
}

nas_ip() {
  if [[ -n "${NAS_IP_OVERRIDE:-}" ]]; then echo "$NAS_IP_OVERRIDE"; return; fi
  "$TAILSCALE_BIN" ip -4 2>/dev/null | head -n 1
}

detect_iface() {
  if [[ -n "${TS_IFACE:-}" ]]; then echo "$TS_IFACE"; return; fi
  local ip dev
  ip="$(nas_ip)"
  if [[ -n "$ip" ]] && command -v ip >/dev/null 2>&1; then
    dev="$(ip -o -4 addr show 2>/dev/null | awk -v ip="$ip" '$4 ~ "^"ip"/" {print $2; exit}')"
    [[ -n "$dev" ]] && { echo "$dev"; return; }
  fi
  echo "tailscale0"
}

# Discover every Loon instance IP by hostname prefix. Offline instances are
# included on purpose: Loon may flip back to them on the next reconnect.
discover_ips() {
  [[ "$IOS_DISCOVER" == "1" ]] || return 0
  ts_status_json | IOS_HOST_PREFIX="$IOS_HOST_PREFIX" python3 -c '
import json, os, sys
prefix = os.environ["IOS_HOST_PREFIX"]
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
peers = data.get("Peer") or {}
for peer in peers.values():
    names = [peer.get("HostName") or "",
             (peer.get("DNSName") or "").split(".")[0]]
    if any(n == prefix or n.startswith(prefix + "-") for n in names):
        for ip in peer.get("TailscaleIPs") or []:
            if ":" not in ip:
                print(ip)
'
}

# Final IP set: explicit IOS_IP merged with discovered, validated, deduped.
collect_ips() {
  local -a raw=() out=()
  if [[ -n "${IOS_IP:-}" ]]; then
    local IFS=,
    read -ra raw <<<"$IOS_IP"
  fi
  local ip
  while IFS= read -r ip; do [[ -n "$ip" ]] && raw+=("$ip"); done < <(discover_ips)
  for ip in "${raw[@]}"; do
    ip="${ip//[[:space:]]/}"
    [[ -n "$ip" ]] || continue
    is_cgnat "$ip" || die "iPhone IP '$ip' is not a Tailscale CGNAT address (100.64.0.0/10)"
    local seen=0 o
    for o in "${out[@]}"; do [[ "$o" == "$ip" ]] && seen=1; done
    [[ "$seen" == "0" ]] && out+=("$ip")
  done
  [[ ${#out[@]} -gt 0 ]] && printf '%s\n' "${out[@]}"
  return 0
}

# Advertised routes (including pending approval) minus our reflect route.
# Source of truth: `tailscale debug prefs` AdvertiseRoutes; falls back to
# PrimaryRoutes from self status. Parse failure is fatal — never advertise
# a guessed/empty list over the user's existing routes.
base_routes() {
  local prefs self
  prefs="$(ts_prefs_json)"
  self="$(ts_self_json)"
  PREFS="$prefs" SELF="$self" REFLECT_IP="$REFLECT_IP" python3 -c '
import json, os, sys
reflect = os.environ["REFLECT_IP"] + "/32"
routes = None
try:
    prefs = json.loads(os.environ.get("PREFS") or "{}")
    if isinstance(prefs.get("AdvertiseRoutes"), list):
        routes = prefs["AdvertiseRoutes"]
except Exception:
    pass
if routes is None:
    try:
        routes = json.loads(os.environ.get("SELF") or "{}").get("PrimaryRoutes") or []
    except Exception as e:
        print(f"cannot parse tailscale routes: {e}", file=sys.stderr); sys.exit(1)
for r in routes:
    if r != reflect:
        print(r)
'
}

primary_routes() {
  ts_self_json | python3 -c '
import json, sys
try:
    for r in json.load(sys.stdin).get("PrimaryRoutes") or []:
        print(r)
except Exception:
    pass
'
}

join_csv() { local IFS=,; echo "$*"; }

wait_online() {
  [[ -n "${NAS_IP_OVERRIDE:-}" ]] && return 0  # test/CI hook: no real tailscaled
  [[ "$DRY_RUN" == "1" && -n "${STATUS_JSON_FILE:-}" ]] && return 0
  local waited=0 ip
  while :; do
    ip="$(nas_ip || true)"
    [[ -n "$ip" ]] && is_cgnat "$ip" && return 0
    ((waited >= WAIT_TIMEOUT)) && die "tailscale not online after ${WAIT_TIMEOUT}s (logged in?)"
    sleep 2; waited=$((waited + 2))
  done
}

# Generate the nft ruleset. One named counter per instance per chain so
# `status` can tell which instance/port class actually carried traffic.
gen_nft() {
  local nas="$1" iface="$2"; shift 2
  local ip
  cat <<EOF
table ip ${TABLE}
delete table ip ${TABLE}
table ip ${TABLE} {
    chain prerouting {
        type nat hook prerouting priority dstnat - 10; policy accept;
EOF
  for ip in "$@"; do
    echo "        iifname \"${iface}\" ip saddr ${ip} ip daddr ${REFLECT_IP} ct mark set ${CT_MARK} counter dnat to ${ip} comment \"pre:${ip}\""
  done
  cat <<EOF
    }
    chain forward {
        type filter hook forward priority filter - 10; policy accept;
EOF
  for ip in "$@"; do
    echo "        iifname \"${iface}\" oifname \"${iface}\" ip saddr ${ip} ip daddr ${ip} ct mark ${CT_MARK} counter accept comment \"fwd:${ip}\""
  done
  cat <<EOF
    }
    chain postrouting {
        type nat hook postrouting priority srcnat - 10; policy accept;
EOF
  for ip in "$@"; do
    echo "        oifname \"${iface}\" ip saddr ${ip} ip daddr ${ip} ct mark ${CT_MARK} counter snat to ${nas} comment \"post:${ip}\""
  done
  echo "    }"
  echo "}"
}

state_get() { [[ -f "$STATE_DIR/$1" ]] && cat "$STATE_DIR/$1" || true; }
state_put() {
  [[ "$DRY_RUN" == "1" ]] && { printf '[dry-run] state %s=%s\n' "$1" "$2"; return; }
  mkdir -p "$STATE_DIR"
  printf '%s\n' "$2" >"$STATE_DIR/$1"
}

# Keep a direct (non-DERP) path warm to online instances. SideStore's
# reachability probe has a short TCP timeout (~150-250ms); a cold DERP
# path can exceed it and show "Reachable: No" even though the real
# refresh (longer timeout) succeeds and counters grow. Warming in the
# minute reconcile keeps NAT traversal established. Best-effort only:
# never fail apply/reconcile because a peer did not answer.
warm_peers() {
  [[ "$WARM_PEERS" == "1" && "$DRY_RUN" != "1" ]] || return 0
  local -a online=()
  while IFS= read -r ip; do [[ -n "$ip" ]] && online+=("$ip"); done < <(
    ts_status_json | IOS_HOST_PREFIX="$IOS_HOST_PREFIX" python3 -c '
import json, os, sys
prefix = os.environ["IOS_HOST_PREFIX"]
try: data = json.load(sys.stdin)
except Exception: sys.exit(0)
for peer in (data.get("Peer") or {}).values():
    names = [peer.get("HostName") or "", (peer.get("DNSName") or "").split(".")[0]]
    if peer.get("Online") and any(n == prefix or n.startswith(prefix + "-") for n in names):
        for ip in peer.get("TailscaleIPs") or []:
            if ":" not in ip: print(ip)
' 2>/dev/null || true)
  local ip
  for ip in "${online[@]}"; do
    "$TAILSCALE_BIN" ping --c=3 --timeout="$WARM_TIMEOUT" "$ip" >/dev/null 2>&1 &
  done
  wait 2>/dev/null || true
}

apply() {
  need_cmd python3
  [[ "$DRY_RUN" == "1" ]] || need_cmd "$NFT_BIN"
  valid_ipv4 "$REFLECT_IP" || die "REFLECT_IP '$REFLECT_IP' is not a valid IPv4 address"
  wait_online
  local nas iface
  nas="$(nas_ip)"; [[ -n "$nas" ]] || die "no Tailscale IPv4 found; is tailscaled logged in and online?"
  iface="$(detect_iface)"
  mapfile -t ips < <(collect_ips)
  [[ ${#ips[@]} -gt 0 ]] || die "no iPhone instance found (prefix '${IOS_HOST_PREFIX}'); set IOS_IP or check Loon Tailscale node is online"
  mapfile -t base < <(base_routes)

  # Was our route already advertised before we touch anything? Rollback
  # must restore exactly that prior state: route and table together.
  local was_advertised=0
  if ts_prefs_json | REFLECT_IP="$REFLECT_IP" python3 -c '
import json,os,sys
try: routes=json.load(sys.stdin).get("AdvertiseRoutes") or []
except Exception: routes=[]
sys.exit(0 if os.environ["REFLECT_IP"]+"/32" in routes else 1)'; then
    was_advertised=1
  fi

  # 1) Build + syntax-check the ruleset BEFORE touching routes or the
  #    existing table, so a bad ruleset can never tear down a working
  #    reflection or leave an advertised route pointing at a black hole.
  local tmp
  tmp="$(mktemp)"
  # shellcheck disable=SC2064
  trap "rm -f '$tmp'" RETURN
  gen_nft "$nas" "$iface" "${ips[@]}" >"$tmp"
  if [[ "$MODE" == "check" ]]; then
    if [[ "$DRY_RUN" == "1" ]]; then
      log "[dry-run] nft ruleset:"; sed 's/^/    /' "$tmp"
    else
      "$NFT_BIN" -c -f "$tmp" || die "nft ruleset failed syntax check; nothing changed"
      log "check OK: ruleset for ${ips[*]} passes nft -c; nothing changed"
    fi
    return 0
  fi
  if [[ "$DRY_RUN" == "1" ]]; then
    log "[dry-run] nft ruleset:"; sed 's/^/    /' "$tmp"
  else
    "$NFT_BIN" -c -f "$tmp" || die "nft ruleset failed syntax check; nothing changed"
  fi

  # Reconcile fast path: nothing changed -> do not replace the table.
  # Replacing it every minute would zero the named counters and destroy
  # the very evidence `status` uses to judge whether traffic arrived.
  if [[ "$MODE" == "reconcile" && "$DRY_RUN" != "1" \
        && "$(state_get ips)" == "$(join_csv "${ips[@]}")" \
        && "$(state_get nas_ip)" == "$nas" \
        && "$(state_get iface)" == "$iface" \
        && "$was_advertised" == "1" ]] \
     && "$NFT_BIN" list table ip "$TABLE" >/dev/null 2>&1; then
    log "reconcile: instances unchanged (${ips[*]}); table and counters kept"
    warm_peers
    return 0
  fi

  # 2) IPv4 forwarding (record original value once, for clean remove).
  if [[ -z "$(state_get ip_forward.orig)" ]]; then
    state_put ip_forward.orig "$("$SYSCTL_BIN" -n net.ipv4.ip_forward 2>/dev/null || echo 0)"
  fi
  if [[ "$DRY_RUN" == "1" ]]; then
    log "[dry-run] write $SYSCTL_FILE and sysctl -w net.ipv4.ip_forward=1"
  else
    printf 'net.ipv4.ip_forward = 1\n' >"$SYSCTL_FILE"
    "$SYSCTL_BIN" -w net.ipv4.ip_forward=1 >/dev/null
  fi

  # 3) Atomically replace the nft table, then advertise the route.
  #    nft -f is one transaction: if the load fails the OLD table stays,
  #    so rollback must not delete it. If advertising fails, restore the
  #    prior pair: previously advertised -> keep the (new, checked) table
  #    so the route still has a reflector; not advertised -> withdraw
  #    the route and delete the table. Never route-without-table.
  if [[ "$DRY_RUN" == "1" ]]; then
    log "[dry-run] nft -f <ruleset>  (atomic replace of table ip ${TABLE})"
    log "[dry-run] tailscale set --advertise-routes=$(join_csv "${base[@]}" "${REFLECT_IP}/32")"
  else
    "$NFT_BIN" -f "$tmp" || die "failed to load nft table; previous table and routes untouched"
    if ! "$TAILSCALE_BIN" set --advertise-routes="$(join_csv "${base[@]}" "${REFLECT_IP}/32")"; then
      if [[ "$was_advertised" == "1" ]]; then
        die "failed to re-advertise ${REFLECT_IP}/32; route was already advertised, checked table kept (no black hole)"
      fi
      "$TAILSCALE_BIN" set --advertise-routes="$(join_csv "${base[@]}")" 2>/dev/null || true
      "$NFT_BIN" delete table ip "$TABLE" 2>/dev/null || true
      die "failed to advertise ${REFLECT_IP}/32; route and table rolled back together"
    fi
  fi

  state_put ips "$(join_csv "${ips[@]}")"
  state_put nas_ip "$nas"
  state_put iface "$iface"
  log "Reflecting ${REFLECT_IP} for: ${ips[*]} via ${nas} (${iface})"
  log "Approve ${REFLECT_IP}/32 in the Tailscale admin console if not yet approved."
  [[ "$DRY_RUN" == "1" ]] || "$NFT_BIN" list table ip "$TABLE"
}

remove_all() {
  need_cmd python3
  mapfile -t base < <(base_routes)
  run "$NFT_BIN" delete table ip "$TABLE" 2>/dev/null || true
  # Legacy cleanup: original version used an iptables FORWARD rule.
  if command -v iptables >/dev/null 2>&1; then
    local ip
    for ip in $(state_get ips | tr ',' ' '); do
      run iptables -D FORWARD -i "$(detect_iface)" -o "$(detect_iface)" -s "$ip" -d "$ip" -j ACCEPT 2>/dev/null || true
    done
  fi
  run "$TAILSCALE_BIN" set --advertise-routes="$(join_csv "${base[@]}")" \
    || log "WARNING: could not withdraw ${REFLECT_IP}/32 advertisement; withdraw it in the Tailscale admin console" >&2
  if [[ "$DRY_RUN" == "1" ]]; then
    log "[dry-run] rm -f $SYSCTL_FILE; restore ip_forward=$(state_get ip_forward.orig)"
  else
    rm -f "$SYSCTL_FILE"
    local orig; orig="$(state_get ip_forward.orig)"
    # Only restore if we were the ones who turned it on.
    if [[ "$orig" == "0" ]]; then "$SYSCTL_BIN" -w net.ipv4.ip_forward=0 >/dev/null || true; fi
    rm -rf "$STATE_DIR"
  fi
  log "Removed ${TABLE} rules, ${REFLECT_IP}/32 advertisement, sysctl file; restored original state."
}

status() {
  need_cmd python3
  local nas; nas="$(nas_ip || true)"
  log "== loon-reflect $VERSION status =="
  log "reflector IP : ${nas:-<tailscale offline>}"
  log "interface    : $(detect_iface)"
  log "reflect addr : ${REFLECT_IP}/32"
  mapfile -t ips < <(collect_ips 2>/dev/null || true)
  log "instances    : ${ips[*]:-<none discovered>}"
  log "applied IPs  : $(state_get ips)"
  local primary; primary="$(primary_routes | tr '\n' ' ')"
  log "primary routes: ${primary:-<none>}"
  if [[ " $primary " == *" ${REFLECT_IP}/32 "* ]]; then
    log "route        : APPROVED (primary)"
  else
    log "route        : NOT primary — approve ${REFLECT_IP}/32 in Tailscale admin, or Loon has not picked it up"
  fi
  log "ip_forward   : $("$SYSCTL_BIN" -n net.ipv4.ip_forward 2>/dev/null || echo '?')"
  log "-- counters (first packet per connection only) --"
  if "$NFT_BIN" list table ip "$TABLE" 2>/dev/null | grep -E 'comment|counter' ; then
    log "judgement    : prerouting counter 0 = traffic never reached reflector (check include-tun/rule/route approval/Loon reconnect); counters grow + refresh works but SideStore says Reachable No = short TCP probe timeout (raise Settings > Developer Options > Device (TCP) Probe Timeout to 1000ms); counters grow but refresh fails = return path (allow-inbound, peer-passthrough-ports, app loopback settings, Wi-Fi)."
  else
    log "<table ip ${TABLE} not loaded — run apply>"
  fi
}

case "$MODE" in
  apply|reconcile|check) apply ;;
  remove) remove_all ;;
  status) status ;;
  discover) collect_ips ;;
esac
