# Aether Proxy · 以太跃迁

在 OpenWrt 路由器上管理局域网的 **IPv4 透明代理**。在 LuCI 里选择节点和分流模式后，接入路由器的设备通常不必逐台设置代理。需要例外时，可以为单台设备单独指定策略。

[下载稳定版](https://github.com/leochien0102/aether-proxy-channel/releases/tag/channel-stable) · [查看版本变更](https://github.com/leochien0102/aether-proxy/releases) · [阅读使用手册](docs/user-guide.md)

*An IPv4 transparent proxy manager for OpenWrt, with stock Xray, DNS routing and a LuCI interface.*

![局域网设备的 IPv4 流量经过 OpenWrt，按策略直连或经原厂 Xray 转发](assets/readme/ipv4-routing.svg)

## 我的路由器能用吗？

| 先确认 | 怎么选 |
| --- | --- |
| 固件和包格式 | OpenWrt 24.10 用 `opkg` / `.ipk`；25.12 用 `apk` / `.apk`。两者都要求 firewall4（nftables）。 |
| CPU 架构 | 正式包提供 `aarch64_generic` 和 `x86_64`。以固件的 `DISTRIB_ARCH` 为准，不按设备商品名猜测。 |
| 网络接管 | 本服务只接管 IPv4，**不代理 IPv6**。先停用其他会接管 dnsmasq 或透明代理规则的插件；仅临时停止进程并不够。 |

## 从安装到第一次连通

1. **选包。** 从[稳定通道](https://github.com/leochien0102/aether-proxy-channel/releases/tag/channel-stable)取与固件匹配的 `aether-proxy`、`luci-app-aether-proxy`；需要中文界面时再取 `luci-i18n-aether-proxy-zh-cn`。后端依赖原厂 Xray 的 OpenWrt 包 `aether-xray`，以及一个提供 `dns-engine` 的包：`aether-dns` 或 `chinadns-ng`。不要混用架构或包格式。
2. **安装并导入节点。** 安装依赖和应用后，打开 LuCI 的「服务 → aether-proxy → 节点与订阅」。可以手填一个节点、粘贴分享链接，或导入节点链接列表订阅（明文或 Base64，不是 Clash YAML）。首次安装不会立即接管网络。
3. **选好再启用。** 在概览页选择当前节点和默认模式，点「应用」，再启用服务。先看服务是否「运行中」，再用一台应走代理的设备检查实际访问；运行状态本身不是端到端连通证明。

[![LuCI 概览：运行状态、当前模式、流量热力图和组件版本](assets/readme/luci-overview-sanitized.jpg)](assets/readme/luci-overview-sanitized.jpg)

*LuCI 概览 · 脱敏示意。点击可查看大图；图中数值仅用于说明界面。*

通过 SSH 也可以做只读检查：

```sh
aether-proxy version        # 安装的后端版本
aether-proxy status --json  # 当前运行状态
aether-proxy stats history  # 已记录的每日用量
```

## 日常怎么用

| 我想…… | 从哪里开始 |
| --- | --- |
| 让不同设备走不同线路策略 | 设置全网默认模式，再按设备覆盖；只想接管部分端口时，调整透明代理端口范围。 |
| 换节点，不改每台设备 | 在「节点与订阅」管理手工节点或订阅，在概览切换当前节点。手工节点支持 VLESS、VMess、Trojan、Shadowsocks、SOCKS5、HTTP、WireGuard 和 Hysteria2。 |
| 判断是 DNS 故障还是节点不通 | 先看概览里的服务与 DNS 状态，再对照节点探测和事件记录。候选 IP 的端口探测与当前代理的健康检查是两件事。 |
| 更新到下一正式版 | 在 LuCI 更新页检查签名通道。应用后端、LuCI 和中文包按组更新；[发布记录](https://github.com/leochien0102/aether-proxy/releases)可用于核对版本变化。 |

## 给构建者

这里维护的是 OpenWrt 包源。流量转发使用**未经功能补丁修改的原厂 Xray**；路由策略、DNS 协调、健康检查和更新由应用管理，不需要定制 Xray。

- **阅读实现：** [系统架构](docs/01-architecture.md) → [后端](aether-proxy/) / [LuCI](luci-app-aether-proxy/)。
- **构建引擎：** [Xray](aether-xray/) · [Aether DNS](aether-dns/) · [ChinaDNS-NG](chinadns-ng/)。在已配置本 feed 的 OpenWrt 构建树中，`make package/aether-proxy/compile` 构建后端及所选依赖。
- **验证与贡献：** [设计文档索引](docs/README.md) · [测试套件](tests/) · [发布工具](tools/release/) · [项目状态](docs/status.md)。

许可证：[GPL-3.0-or-later](LICENSE)。
