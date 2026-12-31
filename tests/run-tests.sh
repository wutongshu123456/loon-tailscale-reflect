#!/usr/bin/env bash
# Local tests: fake tailscale/nft/sysctl binaries + JSON fixtures.
# No root, no real tailscale/nft needed. Run: bash tests/run-tests.sh
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "ok   - $1"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL - $1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/state"
LOG="$TMP/calls.log"; : >"$LOG"

cat >"$TMP/bin/tailscale" <<EOF
#!/usr/bin/env bash
echo "tailscale \$*" >>"$LOG"
case "\$*" in
  "ip -4") echo "100.106.103.99" ;;
  "status --json") cat tests/fixtures/status.json ;;
  "status --self --json") python3 -c 'import json;print(json.dumps(json.load(open("tests/fixtures/status.json"))["Self"]))' ;;
  "debug prefs") cat tests/fixtures/prefs.json ;;
  set*) ;;
esac
EOF
cat >"$TMP/bin/nft" <<EOF
#!/usr/bin/env bash
echo "nft \$*" >>"$LOG"
case "\$*" in
  "list table"*) echo '        counter packets 6 bytes 312 comment "pre:100.91.148.64"' ;;
esac
exit 0
EOF
cat >"$TMP/bin/sysctl" <<EOF
#!/usr/bin/env bash
echo "sysctl \$*" >>"$LOG"
[[ "\$*" == *"-n"* ]] && echo 0
exit 0
EOF
chmod +x "$TMP/bin/"*

export TAILSCALE_BIN="$TMP/bin/tailscale" NFT_BIN="$TMP/bin/nft" SYSCTL_BIN="$TMP/bin/sysctl"
export STATE_DIR="$TMP/state" SYSCTL_FILE="$TMP/sysctl.conf" TS_IFACE="tailscale0"
export STATUS_JSON_FILE="tests/fixtures/status.json" PREFS_JSON_FILE="tests/fixtures/prefs.json"
export NAS_IP_OVERRIDE="100.106.103.99"
unset IOS_IP || true

echo "== syntax =="
for f in loon-reflect.sh install.sh uninstall.sh; do
  check "bash -n $f" "bash -n $f"
done
if command -v shellcheck >/dev/null 2>&1; then
  check "shellcheck" "shellcheck -S warning loon-reflect.sh install.sh uninstall.sh tests/run-tests.sh"
else
  echo "skip - shellcheck not installed (CI runs it)"
fi

echo "== discover: all loon-iphone instances, nobody else =="
OUT="$(bash loon-reflect.sh discover | sort | tr '\n' ' ')"
check "discovers 3 instances incl. offline" "[[ '$OUT' == '100.74.198.38 100.91.148.64 100.98.101.85 ' ]]"

echo "== explicit IOS_IP merged + deduped =="
OUT="$(IOS_IP=100.74.198.38,100.70.0.9 bash loon-reflect.sh discover | sort | tr '\n' ' ')"
check "merge+dedupe" "[[ '$OUT' == '100.70.0.9 100.74.198.38 100.91.148.64 100.98.101.85 ' ]]"

echo "== invalid IP rejected =="
check "non-CGNAT rejected" "! IOS_IP=192.168.1.5 bash loon-reflect.sh discover 2>/dev/null"
check "garbage rejected"   "! IOS_IP=hello bash loon-reflect.sh discover 2>/dev/null"

echo "== dry-run apply: rules for every instance, pending routes kept =="
OUT="$(bash loon-reflect.sh --dry-run apply)"
for ip in 100.74.198.38 100.91.148.64 100.98.101.85; do
  check "dnat rule $ip" "grep -q 'saddr $ip ip daddr 10.7.0.1' <<<\"\$OUT\""
  check "named counter $ip" "grep -q 'comment \"pre:$ip\"' <<<\"\$OUT\""
done
check "forward chain in own table" "grep -q 'chain forward' <<<\"\$OUT\""
check "snat gated by ct mark" "grep -q 'ct mark 0x00107001 counter comment \"post:' <<<\"\$OUT\""
check "pending route 10.99.0.0/24 preserved" "grep -q 'advertise-routes=192.168.1.0/24,10.99.0.0/24,10.7.0.1/32' <<<\"\$OUT\""
check "no iptables in apply path" "! grep -q 'iptables' <<<\"\$OUT\""

echo "== real apply with fakes: nft loaded BEFORE route advertised =="
: >"$LOG"
bash loon-reflect.sh apply >/dev/null
NFT_LINE="$(grep -n '^nft -f' "$LOG" | head -1 | cut -d: -f1)"
SET_LINE="$(grep -n '^tailscale set' "$LOG" | head -1 | cut -d: -f1)"
CHECK_LINE="$(grep -n '^nft -c' "$LOG" | head -1 | cut -d: -f1)"
check "syntax check before load" "[[ -n '$CHECK_LINE' && '$CHECK_LINE' -lt '$NFT_LINE' ]]"
check "nft load before advertise (no black hole)" "[[ '$NFT_LINE' -lt '$SET_LINE' ]]"
check "state recorded" "[[ -f '$TMP/state/ips' ]]"

echo "== status =="
OUT="$(bash loon-reflect.sh status)"
check "status shows instances" "grep -q '100.91.148.64' <<<\"\$OUT\""
check "status route approved" "grep -q 'APPROVED' <<<\"\$OUT\""
check "status judgement" "grep -q 'judgement' <<<\"\$OUT\""

echo "== remove restores =="
: >"$LOG"
bash loon-reflect.sh remove >/dev/null
check "route restored without reflect, pending kept" \
  "grep -q 'tailscale set --advertise-routes=192.168.1.0/24,10.99.0.0/24\$' '$LOG'"
check "sysctl file removed" "[[ ! -e '$TMP/sysctl.conf' ]]"
check "ip_forward restored to 0" "grep -q 'sysctl -w net.ipv4.ip_forward=0' '$LOG'"
check "state dir removed" "[[ ! -e '$TMP/state' ]]"

echo "== install dry-run =="
OUT="$(bash install.sh --dry-run 2>&1 || true)"
check "install uses restart not enable --now" "grep -q 'systemctl restart loon-reflect.service' <<<\"\$OUT\""

echo
echo "passed: $PASS  failed: $FAIL"
[[ "$FAIL" == "0" ]]
