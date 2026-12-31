---
name: loon-tailscale-reflect
description: Deploy, verify, troubleshoot or roll back a Tailscale external reflector that replaces Loon's removed IP Rewrite reflect loopback and LocalDevVPN, so 10.7.0.1 traffic (e.g. SideStore refresh) works while Loon stays the only VPN. Use when the user asks to set this up, fix loopback refresh, or remove it.
---

# Loon Tailscale External Reflector — Agent Skill

You are the user's personal AI assistant. This repository is a skill for you: read it, then configure the user's setup directly instead of only explaining. The human-facing explanation is in `README.md`; this file is your operating procedure.

Loon recently gained MCP support, which is what makes this skill practical: if the user's Loon MCP is connected to you, you can read the active profile and apply the Loon-side changes yourself (general settings, node params, rules, rule-match verification) instead of dictating taps. If MCP is not connected, offer to help connect it, or fall back to giving the user exact config lines to paste.

## What this solves

Loon 3.5.4+ removed IP Rewrite; the old `10.7.0.1 = reflect` loopback no longer works. Anything depending on the `10.7.0.1` loopback (SideStore refresh is the common case) otherwise needs LocalDevVPN, which takes the single iOS VPN slot away from Loon and is delisted from the App Store. The fix: an always-on Linux host on the same tailnet reflects `10.7.0.1` traffic back to the iPhone via nftables DNAT/SNAT, routed there by a Tailscale subnet route `10.7.0.1/32`.

Key mechanism to keep straight: Tailscale subnet routing only picks the next-hop device; it never rewrites addresses, and there is no NAT feature in the Tailscale admin console or ACL. The phone advertising its own `10.7.0.1/32` route does not form a loopback. The address rewrite on the Linux host is the essential part.

## Before changing anything

1. Confirm the user actually has: Loon 3.5.4+ on iPhone with its embedded Tailscale node online, and an always-on Linux host on the same tailnet with systemd and nftables. If either is missing, stop and tell the user what is needed; do not improvise substitutes.
2. Show the user the exact commands/config changes and get approval before modifying their server or Loon config, unless they have already told you to just do it. Sudo steps on their server are theirs to run if you do not have passwordless sudo; never ask them to send you a password.
3. Recon read-only first, never assume current state:
   - Reflector host: `tailscale ip -4`, current advertised routes (`tailscale status --self --json`, look at `PrimaryRoutes`), nftables installed, `sysctl net.ipv4.ip_forward`.
   - iPhone: its Tailscale IP (`IOS_IP`), Loon profile's existing `[General]` (`include-tun`, `ipv6-vif`, `bypass-tun`), the tailscale node's name and existing params, and the top local rules. Use whatever access you have (e.g. Loon MCP if connected, otherwise ask the user to paste the relevant lines — warn them to mask `auth-key`).
4. Merge with existing config. Never overwrite the reflector's advertised routes with only `10.7.0.1/32`, and never replace the user's Loon node line wholesale — append params, preserving `auth-key`/`hostname` verbatim and never printing the key back.

## Deploy

1. **Reflector host**: copy `loon-reflect.sh`, `loon-reflect.service`, `install.sh` to the host. Edit `IOS_IP` in the service file to the iPhone's Tailscale IP. User runs `sudo ./install.sh`. The script persists IPv4 forwarding, advertises `10.7.0.1/32` appended to already-approved routes (warn: routes advertised but not yet approved get dropped — approve those first), builds an independent nft table `ip loon_reflect` matching only this phone, and allows the hairpin through Docker's FORWARD DROP if present. `tailscale set --advertise-routes=...` needs no sudo when an operator is set.
2. **Tailscale admin**: the user approves `10.7.0.1/32` under Machines → reflector host → subnet routes. Verify `PrimaryRoutes` contains it before proceeding.
3. **Loon**: apply three changes, each shown to the user first:
   - `[General]`: `ipv6-vif = off` (flag that this is global), `include-tun = 10.7.0.1/32` (merge with existing entries; the /32 beats a `bypass-tun` 10.0.0.0/8 by specificity).
   - Tailscale node: append `accept-dns=false,peer-passthrough-ports="49152-65535"`, ensure `allow-inbound=true`. `accept-routes` defaults to true and Loon strips the default from the saved line — its absence is not a fault. If you write via Loon MCP, the node update may hang while the VPN restarts; verify by re-reading the profile instead of retrying blind.
   - `[Rule]` near the top: `IP-CIDR,10.7.0.1/32,<tailscale node name>,no-resolve`. Verify with a rule-match simulation if available.
4. **App side** (SideStore example): `Use Local VPN` off, Device IP `10.7.0.1`. Refresh still needs internet Wi-Fi; the reflector replaces loopback only.

## Verify

LocalDevVPN off, Loon reconnected once so new config and routes take effect, then trigger a loopback connection (e.g. SideStore Refresh All). On the reflector, `sudo nft list table ip loon_reflect` (root required). Counters only count the first packet per connection — conntrack handles the rest — so a successful refresh showing e.g. 2 packets / 104 bytes per chain is correct. Report the result to the user with the counter values; do not claim success from config writes alone.

## Troubleshoot by counter

- Refresh fails, prerouting counter 0: traffic never reached the reflector. Check `include-tun`, rule order/policy, route actually approved (`PrimaryRoutes`), phone node online, Loon reconnected after changes.
- Prerouting counts, refresh still fails: return path. Check postrouting counter, FORWARD DROP, `peer-passthrough-ports` (missing it RSTs the dynamic port handshake), `allow-inbound=true`, app-side loopback settings, phone on Wi-Fi.
- Loopback works, proxy downloads fail: separate Loon proxy problem, not the reflector.
- Known limit: BariStore's probe reportedly fails through a remote reflector (barismd/BariStore#91); SideStore is the verified case. Tell the user not to uninstall LocalDevVPN (delisted; keep as fallback).

## Rollback

```bash
sudo systemctl disable --now loon-reflect.service
sudo rm /etc/systemd/system/loon-reflect.service /usr/local/sbin/loon-reflect.sh /etc/sysctl.d/99-loon-reflect.conf
sudo systemctl daemon-reload
```

Then remove the three Loon changes and cancel the `10.7.0.1/32` approval in Tailscale admin. ExecStop runs the script's `remove` mode, deleting the nft table and restoring the previous advertised routes.

## References

- Loon official Telegram channel: https://t.me/LoonNews (group: https://t.me/Loon0x00)
- Loon docs: https://nsloon.app/docs/intro/
- Method source: https://www.nodeseek.com/post-1161328-1

---

## Self-maintained v2 (this fork; upstream detached)

This fork is maintained independently; do not sync from upstream. Key
differences an agent must know:

- **No IOS_IP editing**: instances are auto-discovered by hostname prefix
  `loon-iphone` (all of them, including offline) and reconciled every
  minute by `loon-reflect-reconcile.timer`. Instance drift after Loon
  reconnects is the #1 cause of "worked, then suddenly No" on the
  original single-IP version.
- **Install**: `sudo ./install.sh` (validates, backs up, restarts,
  readback-verifies). **Remove**: `sudo ./uninstall.sh` (restores routes,
  ip_forward, deletes sysctl/state). Config: `/etc/loon-reflect.conf`.
- **Diagnose first with** `sudo loon-reflect.sh status` — instances,
  route approval, per-instance named counters, judgement line. Counters
  count first packet per connection only.
- **"Reachable: No" but counters grow** = stale probe (the SideStore
  connection page probes once on open, during Loon reconnect/instance
  drift). Trust a real Refresh All + counter delta, not the No.
- **Chinese SideStore UI**: 设置 → 连接配置 → turn off
  「使用本地回环 / VPN」, 「设备目标 IP」= `10.7.0.1`, RemotePair port
  default `49152` (SideStore's own default), confirm.
- **iPhone reboot auto-connect**: iOS Settings → General → VPN & Device
  Management → VPN → Loon ⓘ → Connect On Demand. Unlock once after
  reboot. Side effect: manually stopping Loon gets relaunched.
- **ipv6-vif=off** is a global Loon-side switch; whether it is required
  in every environment is pending on-device A/B testing (try include-tun
  alone, watch counters). Record Loon version with any conclusion.
- **Tests**: `bash tests/run-tests.sh` locally (fakes + fixtures);
  `--dry-run` prints without changing anything. CI runs shellcheck.
- Never claim success from config writes: verify PrimaryRoutes contains
  `10.7.0.1/32`, counters move on a real refresh, and the app succeeds.
