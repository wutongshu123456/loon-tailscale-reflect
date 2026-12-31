---
name: loon-tailscale-reflect
description: Deploy, verify, troubleshoot or roll back a Tailscale external reflector that replaces Loon's removed IP Rewrite reflect loopback and LocalDevVPN, so 10.7.0.1 traffic (e.g. SideStore refresh) works while Loon stays the only VPN. Use when the user asks to set this up, fix loopback refresh, or remove it.
---

# Loon Tailscale External Reflector — Agent Skill (self-maintained v2.1.1)

This repository is maintained independently; do not sync from any upstream.
Human-facing explanation: `README.md`. This file is your operating procedure.
If the user's Loon MCP is connected, read the active profile and apply the
Loon-side changes yourself; otherwise give exact config lines to paste.

## What this solves

Loon 3.5.4+ removed IP Rewrite; the `10.7.0.1 = reflect` loopback is dead.
Loopback-dependent apps (SideStore refresh) otherwise need LocalDevVPN,
which takes the single iOS VPN slot and is delisted. Fix: an always-on
Linux tailnet host reflects `10.7.0.1` back to the iPhone via nftables
DNAT/SNAT, routed by a Tailscale subnet route `10.7.0.1/32`. Tailscale
routing only picks the next hop and never rewrites addresses; the nft
rewrite on the Linux host is the essential part.

## Before changing anything

1. Confirm: Loon 3.5.4+ with embedded Tailscale node online
   (`allow-inbound=true`), and an always-on Linux tailnet host with
   systemd, nftables, python3. Missing either: stop, say what is needed.
2. Show exact changes and get approval unless the user already said to
   just do it. Never ask for passwords/keys; never print `auth-key` back.
3. Recon read-only first: reflector `tailscale ip -4`, advertised routes
   (note: `tailscale status --self --json` returns the FULL status;
   `PrimaryRoutes` is nested under `.Self`), `sysctl net.ipv4.ip_forward`;
   Loon `[General]` (`include-tun`, `ipv6-vif`, `bypass-tun`), tailscale
   node name/params, top local rules.
4. Merge, never overwrite: keep the reflector's existing advertised
   routes (including pending-approval ones) and append node params,
   preserving `auth-key`/`hostname` verbatim.

## Deploy

1. **Reflector**: copy the whole repo to the host, user runs
   `sudo ./install.sh`. No IOS_IP editing: instances are auto-discovered
   by hostname prefix `loon-iphone` (all, incl. offline) and reconciled
   every minute; unchanged instance set keeps the table and counters.
   The installer pre-checks the new ruleset (`loon-reflect.sh check`,
   real `nft -c`) before overwriting anything, backs up replaced files,
   then applies directly (atomic table replace) instead of
   `systemctl restart`, whose ExecStop would first tear down a working
   reflection. Apply itself syntax-checks before replacing the table and
   advertises the route only after the table loads; on advertise failure
   route and table roll back together — never a route pointing at a
   black hole. Config overrides: `/etc/loon-reflect.conf`.
2. **Tailscale admin**: user approves `10.7.0.1/32` (Machines → reflector
   → subnet routes). Verify with `sudo loon-reflect.sh status`
   (`route: APPROVED (primary)`).
3. **Loon** (show each change first):
   - `[General]`: `ipv6-vif = off` (global switch — flag it; whether it
     is required in every environment is pending on-device A/B: try
     `include-tun` alone and watch counters, record Loon version),
     `include-tun = 10.7.0.1/32` (merge; /32 beats bypass-tun /8).
   - Node: append `accept-dns=false,peer-passthrough-ports="49152-65535"`,
     ensure `allow-inbound=true`. `accept-routes` defaults true; Loon
     strips the default when saving — absence is not a fault.
   - `[Rule]` near top: `IP-CIDR,10.7.0.1/32,<node name>,no-resolve`.
     Verify by rule-match simulation if available.
4. **App** (SideStore): Chinese UI 设置 → 连接配置 → off
   「使用本地回环 / VPN」, 「设备目标 IP」=`10.7.0.1`, RemotePair port
   default `49152` (SideStore's own), confirm. Refresh still needs Wi-Fi.

## Verify

Reconnect Loon once, real Refresh All on Wi-Fi, then
`sudo loon-reflect.sh status`. Counters count first packet per connection
only. "Reachable: No" on the connection page is a one-shot probe on page
open and may be stale (Loon reconnect / instance drift) — trust a real
refresh plus counter delta. If counters grow and refresh succeeds but the page still says No, the SideStore TCP probe timeout is too short (observed cancels at ~150ms): raise Settings > Developer Options > Device (TCP) Probe Timeout to 1000ms. Reconcile also warms direct paths to online instances every minute. Never claim success from config writes alone:
PrimaryRoutes approved + counters move + app succeeds.

## Troubleshoot by counter (status first)

- Prerouting 0: traffic never reached reflector — include-tun, rule
  order/policy, route approval, node online, Loon reconnected, Connect
  On Demand (iOS Settings → General → VPN & Device Management → VPN →
  Loon ⓘ; unlock once after reboot; side effect: manual stop relaunches).
- Counters grow + refresh succeeds + Reachable No: probe timeout, raise Device (TCP) Probe Timeout to 1000ms; do not call reflection broken.
- Prerouting grows, app fails: return path / app side — postrouting
  counter, peer-passthrough-ports, allow-inbound, local-loopback off,
  device IP, Wi-Fi (confirm, don't guess from status-bar icons),
  RemotePairing port drift (mDNS `_remotepairing._tcp`).
- Multiple `loon-iphone-N` devices: normal, all auto-covered.
- Known limit: BariStore probe reportedly fails via remote reflector;
  SideStore is the verified case. Keep delisted LocalDevVPN as fallback.

## Rollback

```bash
sudo ./uninstall.sh   # --keep-config keeps /etc/loon-reflect.conf
```

Restores routes and `ip_forward`, deletes table/sysctl/state/units
(remove runs exactly once). Then remove the three Loon changes and cancel
the `10.7.0.1/32` approval in Tailscale admin.

## Development

`bash tests/run-tests.sh` (fakes + synthetic-IP fixtures, 45 checks);
`--dry-run` prints only; `loon-reflect.sh check` = generate + real
`nft -c`, changes nothing. CI: shellcheck + tests + real nftables syntax
check (fake nft cannot catch real syntax errors, e.g. `comment` must be
at rule end on nftables 1.0.9).
