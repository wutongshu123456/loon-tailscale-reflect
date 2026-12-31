# Loon Tailscale 外部反射（替代 reflect 回环 / LocalDevVPN）

> **这是一个给个人 AI 助理用的 skill。** Loon 已支持 MCP，助理可以直接读写 Loon 配置。把这个仓库链接发给你的 AI 助理，让它读 `SKILL.md`，它就能按流程帮你把反射主机和 Loon 配置好，你只需要跑 sudo 安装、在 Tailscale 后台批准路由。手动部署的说明在下面，原理和排障也都在。

Loon 3.5.4 起移除了 IP Rewrite，旧的 `10.7.0.1 = reflect` 本地回环配置导入不报错但已经不生效。依赖这个回环的东西——SideStore 刷新是最常见的——只能切 LocalDevVPN，但 iOS 同一时间只有一个 VPN，切过去就失去 Loon 代理（比如 SideStore 里直接从 GitHub 更新应用），而且 LocalDevVPN 已从 App Store 下架。

这个仓库把回环反射移到 tailnet 里一台常开的 Linux 服务器上：**Tailscale + 一台服务器**，Loon 保持唯一 VPN，`10.7.0.1` 的流量经服务器反射回 iPhone 本身。任何依赖 `10.7.0.1` 回环的场景都适用，不限于 SideStore。

实机验证：Loon 3.5.5 (1037) + Arch Linux 反射主机，SideStore Refresh All 成功。方法源自 NodeSeek 的部署记录（https://www.nodeseek.com/post-1161328-1），这里做了通用化：自动保留反射主机已有的通告路由、参数外置。

## 原理

两件事要分清：

1. **路由**（Tailscale 做）：反射主机通告 `10.7.0.1/32` 子网路由并在后台批准，iPhone 就知道发往 `10.7.0.1` 的包交给这台主机。Tailscale 的子网路由只选下一跳，不改包里的地址，后台和 ACL 里也没有 NAT 改写功能，iPhone 自己通告这条路由也形不成回环。
2. **反射**（nftables 做）：包到反射主机后，DNAT 把目的 `10.7.0.1` 改成 iPhone 的 Tailscale IP，SNAT 把源改成反射主机的 Tailscale IP，包原路返回手机，回程对称。`10.7.0.1` 在 tailnet 里不对应任何设备，没有这步改写包无处可去——这正是 Loon 旧版 reflect 在本地做的事。

所以必须有一台常开的 tailnet Linux 主机当反射器（家里的 NAS、软路由、云服务器都行）。

## 前提

- iPhone 装 Loon（3.5.4+），已配置内置 Tailscale 节点并在线，记下它的 Tailscale IP（下文 `IOS_IP`），节点开启「允许入站连接」。
- 反射主机：Linux + Tailscale 已入网 + nftables（Debian/Ubuntu `apt install nftables`，Arch `pacman -S nftables`）+ systemd。
- 以 SideStore 为例：设置里 `Use Local VPN` 关闭，Device IP 为 `10.7.0.1`。刷新仍需连着能上网的 Wi-Fi，反射只替代回环，不替代 SideStore 的 Wi-Fi 检查。

## 部署

### 1. 反射主机

编辑 `loon-reflect.service`，把 `IOS_IP=100.x.x.x` 改成 iPhone 的 Tailscale IP，然后：

```bash
sudo ./install.sh
```

脚本会：开启并持久化 IPv4 转发；通告 `10.7.0.1/32`（自动拼接主机已批准的通告路由，不会顶掉已有的；如果有通告了但还没批准的路由，先批准再跑，否则会被去掉）；建独立 nft 表 `ip loon_reflect` 只匹配这台 iPhone 的流量；Docker 导致 FORWARD 策略为 DROP 时自动放行 hairpin。

### 2. Tailscale 后台批准

Machines → 反射主机 → 子网路由，勾选批准 `10.7.0.1/32` 并保存。在反射主机上确认：

```bash
tailscale status --self --json | grep -A8 PrimaryRoutes
```

### 3. Loon 配置

```ini
[General]
ipv6-vif = off
include-tun = 10.7.0.1/32

[Proxy]
# 在已有的 tailscale 节点上补参数，auth-key/hostname 等保持原样
你的节点名 = tailscale,allow-inbound=true,accept-routes=true,accept-dns=false,peer-passthrough-ports="49152-65535"

[Rule]
# 靠前放，不要让它走 DIRECT 或其他代理
IP-CIDR,10.7.0.1/32,你的节点名,no-resolve
```

注意：

- `ipv6-vif = off` 是全局关 IPv6 VIF，之后若有 IPv6 场景异常，先怀疑它。
- 即使 `bypass-tun` 里有 `10.0.0.0/8`，`include-tun` 的 `/32` 更精确、优先生效，必须写。
- `accept-routes` 默认就是 `true`，Loon 保存时可能把默认值省略，配置里看不到不代表没开。
- 缺 `peer-passthrough-ports` 时，后续动态端口握手（如 SideStore 的 RSD）很容易被 RST 断开。

### 4. 验证

关掉 LocalDevVPN，Loon 断开重连一次让新配置和路由生效，然后触发一次回环连接（如 SideStore Refresh All）。在反射主机看计数：

```bash
sudo nft list table ip loon_reflect
```

计数只统计每条连接的第一个包，后续包走 conntrack，所以一次成功刷新显示类似 `packets 2 bytes 104` 是正常的。

## 排障

按计数分界：

- **连接失败，prerouting 计数为 0**：流量没到反射主机。查 Loon 的 `include-tun` 是否写了、规则是否命中 tailscale 节点、Tailscale 后台路由是否真的批准（看 PrimaryRoutes）、iPhone 节点是否在线、改完配置是否重连过 Loon。
- **prerouting 计数涨了但连接失败**：回程问题。查 postrouting 计数、FORWARD 是否 DROP、`peer-passthrough-ports` 和 `allow-inbound` 是否齐全、应用侧的回环设置（如 SideStore 的 Use Local VPN / Device IP）、手机是否在 Wi-Fi 上。
- **回环正常但代理下载慢或失败**：那是 Loon 代理本身的问题，与反射无关。

已知限制：BariStore 的探测据报过不了远程反射（barismd/BariStore#91），本方案验证的是 SideStore。LocalDevVPN 已从 App Store 下架，已装的不要卸载或开启「卸载未使用的 App」，留作兜底。

## 回滚

```bash
sudo systemctl disable --now loon-reflect.service
sudo rm /etc/systemd/system/loon-reflect.service /usr/local/sbin/loon-reflect.sh /etc/sysctl.d/99-loon-reflect.conf
sudo systemctl daemon-reload
```

再删掉 Loon 的三处改动，并在 Tailscale 后台取消 `10.7.0.1/32` 的批准。服务的 ExecStop 会自动删 nft 表并恢复原通告路由。

## License

MIT

## 相关链接

- Loon 官方 Telegram 频道：https://t.me/LoonNews（群组：https://t.me/Loon0x00）
- Loon 官方文档：https://nsloon.app/docs/intro/

---

## 自维护版 v2（本仓库与上游断开，自己维护）

借鉴原思路、代码自己维护自己适配，不再跟随上游更新。相比原版（单 IP 写死）的主要改进，全部来自实机踩坑：

1. **实例自动发现**：按主机名前缀 `loon-iphone` 自动发现全部 Loon 内置 Tailscale 实例（含离线的），每分钟 timer 对账。Loon 重连新建实例、源 IP 漂移不再失效——这是原版最常见的「装好没几天又 No」原因。
2. **无黑洞安装顺序**：先生成并 `nft -c` 预检规则、原子替换表，再通告路由；失败自动回滚。原版先通告路由后建表，中间失败包会被吸走无处可去。
3. **升级真生效**：install 用 `systemctl restart` 并回读 `status` 核对，不再 `enable --now` 假成功；覆盖前自动备份。
4. **路由解析正规化**：python3 解析 `AdvertiseRoutes`，待批准路由保留不丢；解析失败停下报错，不拿空列表覆盖。
5. **卸载干净**：`uninstall.sh` 恢复通告路由与 `ip_forward` 原值、删 sysctl 文件和状态目录。
6. **FORWARD 进自有 nft 表**：不再混搭 iptables，Docker 重启冲不掉。
7. **开机自愈**：脚本等 tailscaled 真正 online（超时上限），服务失败自动重试，timer 每分钟对账。
8. **排障一条命令**：`sudo loon-reflect.sh status` 输出实例、路由批准状态、每实例命名计数和判断结论。
9. **SNAT 精确匹配**：prerouting 打 conntrack mark，postrouting 只改带 mark 的包，不误伤其他手机流量。
10. **参数外置**：`/etc/loon-reflect.conf`（前缀、反射地址、接口自动探测、mark、超时），默认值即原行为。
11. **安装校验**：查 root/依赖/IP 格式与 CGNAT 段，填错当场报错。
12. **测试与 CI**：`bash tests/run-tests.sh`（假 tailscale/nft + JSON 样例，28 项），GitHub Actions 跑 shellcheck + 测试；`--dry-run` 只打印不执行。

### 部署（v2）

```bash
sudo ./install.sh
```

不用再编辑 IOS_IP（自动发现）；特殊情况改 `/etc/loon-reflect.conf`。其余步骤（后台批准 `10.7.0.1/32`、Loon 三处改动、SideStore 关本地回环填 `10.7.0.1`）同上文。回滚用 `sudo ./uninstall.sh`。

### `ipv6-vif = off` 说明

这是 Loon 侧全局开关，服务端改不了。原理：开着 IPv6 VIF 时，`10.7.0.1` 这类 IPv4 回环流量可能被 VIF 路径绕过 `include-tun`，包根本不进隧道、计数为 0。是否所有环境都必须关，取决于 Loon 版本与 `bypass-tun` 配置——**待真机对照测试**：可先只写 `include-tun` 不关 ipv6-vif 重连试刷新，看 `status` 计数；计数涨且刷新成功就不必关。结论请标注 Loon 版本再写回本文档。关了之后 IPv6 场景异常先怀疑它。

### 排障补充（实测分支）

- **中文版 SideStore 界面**：设置 → 连接配置 → 关「使用本地回环 / VPN」，「设备目标 IP」填 `10.7.0.1`，RemotePair 端口默认 `49152`（SideStore 自带默认，非本方案设定），点确认。
- **显示「可达 No」但计数已涨**：连接配置页的探测只在打开页面时跑一次，不自动刷新；No 可能是 Loon 重连未完成/实例漂移期间的旧结果。别被 No 吓住，直接点「全部刷新」实测，再看 `status` 计数涨幅。
- **实例漂移**：组网里出现多个 `loon-iphone-N` 是正常的（Loon 每次重连可能新建）。v2 自动全覆盖；原版写死单 IP 时活跃实例一换就失效。
- **iPhone 重启后自动连**：iOS 设置 → 通用 → VPN 与设备管理 → VPN → Loon ⓘ → 打开「按需连接」；重启后需先解锁一次。副作用：临时关代理会被系统拉回，要先关按需连接。
- **刷新仍需 Wi-Fi**：反射只替代回环，不替代 SideStore 的 Wi-Fi 检查；但先确认手机真连着 Wi-Fi 再下结论，别凭状态栏图标猜。
- **端口漂移**：RemotePairing 实际端口可能偏离 49152（设置 → 网络发现 mDNS 看 `_remotepairing._tcp` 广播端口），漂移就改连接配置里的端口。
