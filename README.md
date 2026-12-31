# Loon Tailscale 外部反射（替代 reflect 回环 / LocalDevVPN）

> 自维护版 v2.1.1：借鉴原思路，代码自己维护、自己适配，与上游断开，不再跟随上游更新。
> 这也是一个给个人 AI 助理用的 skill：把仓库链接发给助理，让它读 `SKILL.md` 按流程配置；你只需要跑 sudo 安装、在 Tailscale 后台批准路由。

Loon 3.5.4 起移除了 IP Rewrite，旧的 `10.7.0.1 = reflect` 本地回环不再生效。依赖回环的东西（SideStore 刷新最常见）只能切 LocalDevVPN，但 iOS 同一时间只有一个 VPN，切过去就失去 Loon 代理，且 LocalDevVPN 已下架。

本方案把回环反射移到 tailnet 里一台常开 Linux 服务器：Loon 保持唯一 VPN，`10.7.0.1` 流量经服务器反射回 iPhone 本身。

## 原理

1. **路由**（Tailscale）：反射主机通告 `10.7.0.1/32` 子网路由并在后台批准，iPhone 把发往 `10.7.0.1` 的包交给这台主机。子网路由只选下一跳、不改地址，iPhone 自己通告这条路由形不成回环。
2. **反射**（nftables）：DNAT 把目的 `10.7.0.1` 改成 iPhone 的 Tailscale IP，SNAT 把源改成反射主机 IP，包原路返回、回程对称。

必须有一台常开的 tailnet Linux 主机当反射器（NAS、软路由、云服务器均可）。

## 前提

- iPhone 装 Loon 3.5.4+，内置 Tailscale 节点在线并开启「允许入站连接」（`allow-inbound=true`）。
- 反射主机：Linux + Tailscale 已入网 + nftables + systemd + python3。
- SideStore：关本地回环、设备目标 IP 填 `10.7.0.1`（见下）。刷新仍需连 Wi-Fi，反射只替代回环、不替代 Wi-Fi 检查。

## 部署

### 1. 反射主机（不用填 IOS_IP，自动发现）

```bash
sudo ./install.sh
```

安装器会：校验 root/依赖/配置 → **先用新代码 `check` 预检规则语法（失败则什么都不动，现有反射不受影响）** → 备份被覆盖文件 → 安装脚本/服务/timer → 直接 `apply` 原子替换 nft 表（不走 `systemctl restart`，避免旧服务 ExecStop 先拆掉能用的反射）→ 回读 `status` 核对。

`apply` 本身保证：先生成并 `nft -c` 预检、原子换表，再通告路由；通告失败时路由与表一起回滚到之前状态，绝不留「路由指向黑洞」。主机已有通告路由（含待批准的）全部保留，不会被顶掉。

实例自动发现：按主机名前缀 `loon-iphone` 发现全部 Loon 内置 Tailscale 实例（含离线），每分钟 timer 对账；实例集合没变时不换表、保留计数。Loon 重连新建实例、源 IP 漂移不再失效。特殊情况改 `/etc/loon-reflect.conf`（前缀、反射地址、mark、超时等，默认值即常规行为）。

### 2. Tailscale 后台批准

Machines → 反射主机 → 子网路由，勾选批准 `10.7.0.1/32` 保存。回主机确认：

```bash
sudo loon-reflect.sh status   # route: APPROVED (primary) 即批准生效
```

注：`tailscale status --self --json` 返回的是完整状态，`PrimaryRoutes` 在 `.Self` 下一层；脚本已按真机结构解析。

### 3. Loon 配置（三处）

```ini
[General]
ipv6-vif = off
include-tun = 10.7.0.1/32

[Proxy]
# 在已有 tailscale 节点上补参数，auth-key/hostname 保持原样
你的节点名 = tailscale,allow-inbound=true,accept-routes=true,accept-dns=false,peer-passthrough-ports="49152-65535"

[Rule]
# 靠前放，不要让它走 DIRECT 或其他代理
IP-CIDR,10.7.0.1/32,你的节点名,no-resolve
```

- `ipv6-vif = off` 是全局关 IPv6 VIF：开着时 IPv4 回环流量可能绕过 `include-tun`。是否每个环境都必须关取决于 Loon 版本与 `bypass-tun`，可先只写 `include-tun` 试刷新看计数（待真机对照，结论标注 Loon 版本）。关了之后 IPv6 异常先怀疑它。
- `bypass-tun` 有 `10.0.0.0/8` 时，`include-tun` 的 `/32` 更精确、优先生效，必须写。
- `accept-routes` 默认 true，Loon 保存时省略默认值不代表没开。
- 缺 `peer-passthrough-ports` 时动态端口握手易被 RST。

### 4. SideStore 设置

中文版：设置 → 连接配置 → 关「使用本地回环 / VPN」，「设备目标 IP」填 `10.7.0.1`，RemotePair 端口默认 `49152`（SideStore 自带默认），点确认。英文版：`Use Local VPN` off，Device IP `10.7.0.1`。

### 5. 验证

Loon 断开重连一次，连 Wi-Fi 点「全部刷新」，再看：

```bash
sudo loon-reflect.sh status
```

计数只统计每条连接第一个包，一次成功刷新每链几包是正常的。连接配置页「可达 No」可能是旧探测结果，也可能是 SideStore 的 TCP 探测超时太短（实测约 150ms 取消、真实刷新却成功且计数涨）：去设置 → 高级设置底部「开发者选项」→「Device (TCP) Probe Timeout / 设备 TCP 探测超时」调到 1000ms，再回连接配置确认。reconcile 每分钟还会对在线实例做 Tailscale ping 保直连路径，减少冷启动走 DERP 的延迟。

## 排障（先跑 status，按计数分界）

- **prerouting 计数 0**：流量没到反射主机。查 `include-tun`、规则命中、路由批准（PrimaryRoutes）、Loon 节点在线、改完是否重连、按需连接是否开（重启自动连：iOS 设置 → 通用 → VPN 与设备管理 → VPN → Loon ⓘ → 按需连接；重启后先解锁一次）。
- **计数涨、刷新成功但可达 No**：探测超时太短，按上面把 Device (TCP) Probe Timeout 调到 1000ms；不要误判成反射不通。
- **计数涨但刷新失败**：回程/应用侧。查 postrouting 计数、`peer-passthrough-ports`、`allow-inbound`、SideStore 本地回环是否关、设备 IP、Wi-Fi、RemotePairing 端口是否漂移（设置 → 网络发现 mDNS 看 `_remotepairing._tcp` 端口）。
- **组网里多个 `loon-iphone-N`**：正常，自动全覆盖。
- **回环正常但代理下载失败**：Loon 代理本身问题，与反射无关。
- 已知限制：BariStore 探测据报过不了远程反射；本方案验证的是 SideStore。LocalDevVPN 已下架，已装的留作兜底别卸载。

## 回滚 / 卸载

```bash
sudo ./uninstall.sh            # 保留 /etc/loon-reflect.conf 加 --keep-config
```

恢复通告路由与 `ip_forward` 原值，删 nft 表、sysctl 文件、状态目录与服务文件（remove 只执行一次）。再删 Loon 三处改动，并在后台取消 `10.7.0.1/32` 批准。

## 开发与测试

```bash
bash tests/run-tests.sh        # 假 tailscale/nft + 合成 IP 样例，45 项
bash loon-reflect.sh --dry-run apply   # 只打印不执行
sudo loon-reflect.sh check     # 只生成并 nft -c 预检，不改任何东西
```

CI：shellcheck + 本地测试 + 真 nftables 对生成规则跑 `nft -c`（假 nft 测不出真机语法错误，如 comment 必须在规则末尾）。

## License

MIT。方法源自 NodeSeek 部署记录（https://www.nodeseek.com/post-1161328-1），本仓库为自维护实现。
