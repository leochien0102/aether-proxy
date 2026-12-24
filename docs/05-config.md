# 05 配置模型

UCI 文件 `/etc/config/aetherproxy`。下面是**完整的字段表**，渲染器和 LuCI 只能使用这里列出的字段。
新增字段要先改本文档。

类型约定：`bool` 为 `0/1`；`list` 为 UCI list；`enum(a|b)` 表示只能取列出的值；校验失败即配置错误（退出码 2）。

## 独立界面配置 `/etc/config/aetherproxy_ui`

此文件由 `luci-app-aether-proxy` 管理并列为 conffile，不属于代理运行配置 `/etc/config/aetherproxy`，不会进入渲染、服务重载或配置快照。默认只有 `config ui 'main'`，没有名称选项。

| 段 / 字段 | 类型 | 默认值 | 说明 |
|---|---|---|---|
| `ui.main.display_name` | UTF-8 纯文本，最多 24 个 Unicode 码点 | 空 | 高级 → 界面设置 → 产品名称。中文、英文、数字、空格及 Emoji；去首尾 Unicode 空白，非空不追加产品后缀。拒绝非法 UTF-8、孤立代理项、C0/C1 控制字符、换行、双向文本控制与菜单保护标记，以及尖括号和 `&`，避免主题把名称解释为 HTML。Emoji 的 ZWJ 与变体选择符保留。空值恢复 Aether Proxy / 以太跃迁的 i18n 默认名 |

LuCI 保存规范化值；服务端应用 hook 再独立校验已提交配置，手改非法值不会出现在菜单中，而是回退默认入口并向 stderr 报告。只保存不发布名称；保存并应用后普通刷新一次，原子生成的本包菜单可在其他 LuCI 页面直接打开时显示。内部路径、包名、服务、日志和 ACL 标识不变；开机与包升级重新同步，名称随配置保留。详见 [10 界面显示名](10-cli-luci.md#产品显示名)。

## `config global 'main'`

| 字段 | 类型 | 默认值 | 说明 |
|---|---|---|---|
| `enabled` | bool | `0` | |
| `tcp_revoke` | bool | `0`（未设置不进入快照） | 原生精准撤销透明 TCP。关闭不枚举 socket；监督器仍在启动时仅固定子进程身份供以后启用。首版只处理无 MAC 条件、接口集合不变的 IP-only proxy→direct 失权；成功应用后提交，失败/回滚不提交。正常停服撤规则成功后、停止子进程前撤销本代透明连接。不支持内核明确报告，不降级为重启/包伪造。无 LuCI 开关；身份未在启动时取得则跳过，不从 pidfile 补认 |
| `mode` | enum(`gfw`\|`bypass_cn`\|`global`) | `bypass_cn` | **默认模式**（页面用语，2026-10-22 定）：绕过大陆 / 仅代理被墙网站（GFW）/ 全局（所有流量走代理）。全局只有这一个，换节点不改变它；访问控制的设备覆盖可以另选模式（02「主机策略模型」） |
| `port_scope` | enum(`all`\|`common`\|`common_extra`) | `all` | 全局 TCP 端口范围；含显式 proxy 主机。`all` 不加条件；`common` 为 22、53、80、143、443、465、587、853、993、995、9418（ssr-plus 口径）。UDP 仍按现有策略处理，DNS 劫持与 QUIC 不变 |
| `extra_ports` | 字符串 | 空 | 仅 `common_extra` 校验并生效；逗号分隔端口或 `a-b`（1–65535，a ≤ b），去重后最多 64 项；区间展开后与常用端口取并集。其余两档保留但忽略，不报错。高级页始终可见，仅 common_extra 可编辑；基础描述只讲格式「逗号分隔端口或区间，范围 1–65535，去重后最多 64 项。」；其余两档置灰时追加「当前端口范围为『<当前档位名>』，切换到『常用 + 补充端口』后生效。」 |
| `node` | 节点段名 | — | 当前节点。为空则无法启用 |
| `failover_nodes` | 节点 ID 列表 | 空 | 自动切换参与名单。去空、按首次出现顺序去重，最多 64 项；不存在的节点 ID 不生效。「节点与订阅」页的订阅列、订阅编辑框和节点列均编辑此名单，随页脚保存并应用 |
| `socks_enabled` / `http_enabled` | bool | `0`（未设置不进入快照） | 独立启用供 LAN 客户端主动使用的 SOCKS5 / HTTP 显式 TCP 代理；默认双关，不提供 UDP、TLS 到代理或 LuCI。仍受服务总开关控制 |
| `proxy_address` | 字符串 | 空 | 两协议共用的候选选择。运行时只从 netifd 逻辑 `lan` 接口当前可用本地 IPv4 中选择：一个候选自动使用，不把自动地址写入 UCI；多个候选时须选一次；非当前候选拒绝。无地址不回退通配地址。旧 `socks_listen` / `http_listen` 不再决定监听 |
| `socks_port` / `http_port` | int，1–65535 | `1080` / `8080` | 独立端口；双开端口不得相同，不得占用 53、31053、31080–31083 内部监听端口 |
| `proxy_auth_enabled` | bool | `0`（干净配置） | 两协议共享认证开关，只接受显式字符串 `0` / `1`；空或非法值拒绝。缺少字段的历史配置，只要共享或旧组存在任一凭据即保守推断开启（残缺/冲突须修复），不能因升级静默开放；首次有效保存将迁移结果显式写入。关闭历史认证必须显式保存 `0`，压住旧凭据推断 |
| `proxy_username` / `proxy_password` | 字符串 | 空 | 开启认证时两项均必填，与监听开关无关；清空不自动解除认证。关闭认证允许空对或保留完整对，渲染绝不带账号。单填仍拒绝。非空值各 1–255 字节，无 C0/DEL 控制字符，用户名不能含冒号。关闭监听不清空凭据；不借用上游凭据 |
| `socks_username` / `socks_password`、`http_username` / `http_password` | 旧兼容字段 | 空 | 仅读取兼容：两套相同或仅一套非空可无歧义沿用；不同则须显式选择旧来源或重新填写完整共用凭据。读取、打开页面、撤销或校验失败不迁移、不写回；成功保存共用凭据后删除旧字段。已有完整凭据或兼容旧凭据无编辑时继续认证，残缺组不能静默开放。LuCI 提供整体清空按钮（`type=button`），仅清表单，不保存、不改变认证开关。明确清空并关闭认证后有效保存时 unset 共享及全部旧凭据，避免复活；取消/复位/验证失败不改原值。开启认证时，即使双关也必须修复冲突或补齐凭据；显式关闭认证可保留未编辑的旧冲突组，但渲染无账号 |
| `lan_ifaces` | list | `br-lan` | 透明代理拦截哪些入接口（L3 设备名），不再作为显式代理地址来源；不代表可信接口或防火墙放行策略。名称 1–15 字节，不含双引号和 C0/DEL 控制字节；反斜线按字面保留（2026-10-30，T9.45） |
| `unlisted_policy` | enum(`follow`\|`direct`) | `follow` | 未列出主机的策略：跟随默认模式 / 直连（[02](02-dataplane.md)） |
| `quic_block` | bool | `1` | 代理目标的 UDP 443 拒绝（非游戏模式主机） |
| `dns_hijack` | bool | `1` | 劫持 LAN 的 53 端口到路由器（direct 主机除外） |
| `ipv6_filter` | bool | `1` | 过滤 AAAA |
| `filter_https_rr` | bool | `1` | 过滤 HTTPS RR（qtype 65） |
| `fail_open` | bool | `1` | Xray 不可用时摘除拦截规则 |
| `degrade_gfw` | bool | `1` | 节点不健康（Xray 存活、代理健康检测判为不健康）时，把绕过大陆（默认模式与设备覆盖）临时按「仅被墙」分流，全局不降，恢复健康后还原；不写配置（[02](02-dataplane.md)「节点不健康时的分流降级」，2026-10-27 定） |
| `sniffing` | bool | `1` | Xray 入站嗅探 http/tls/quic，`routeOnly=false`（由节点按域名连接） |
| `log_level` | enum(`error`\|`warn`\|`notice`\|`info`\|`debug`) | `notice` | aether-proxy 自身的日志等级（[09](09-logging.md)）。级别在启动与重载成功时从 `main.log_level` 应用；CLI 子命令（`check` / `render` / `log` 等）不加载此设置，始终用默认 `notice`。 |
| `xray_log_level` | enum(`error`\|`warning`\|`info`\|`debug`) | `warning` | |
| `boot_wait_timeout` | int 秒，0–600 | `120` | 0 = 开机不等待 |
| `boot_check_targets` | list `ip:port` | `223.5.5.5:53` `114.114.114.114:53` | |
| `xray_bin` / `chinadns_bin` | 路径 | 空 | 高级选项：显式指定二进制；`xray_bin` 留空时先找 `/usr/bin/aether-xray`，再回退 `/usr/bin/xray`（B24，2026-10-31）。显式路径不可执行时不回退，报告组件缺失；`chinadns_bin` 用于固定引擎或救急，留空按 `/usr/bin/aether-dns` → PATH `chinadns-ng` 的存在性选择，启动失败不回退（M4-03a） |

显式入站标签为 `explicit-socks` / `explicit-http`，始终路由到当前 `proxy` 出站，不随透明代理分流或 `fail_open` 直连。无节点沿用拒绝启动路径。内部 `31081` 诊断 HTTP 口保持原状，不是用户入站。配置和渲染文件包含认证信息，应仅由管理员读取；daemon/check 等使用的原子写入器以 `0600` 创建渲染文件。`render xray`（包括 `--json`）是原始配置导出，按现有接口保留凭据，不可作为公开诊断附件；校验诊断在存在入站凭据时不转发 Xray 原始输出。HTTP Basic 与 SOCKS 用户名密码本身不提供链路加密，应仅在受控 LAN 使用。免认证时，任何可达该端口的客户端均可使用代理。网络可达性由现有防火墙决定；本功能不识别可信/访客接口，不增删显式入口 nft 规则，不触发 fw4 reload，不改变透明代理策略。就绪判定要求本代 Xray 实际拥有指定 IPv4 和端口的 exact 监听，端口占用不得误报成功。

地址来自后端 `network.interface dump` 中精确匹配的逻辑 `lan`，必须在线且具有合格的本地 IPv4；不硬编码设备名，不从默认路由、WAN 或主机提示推断。`status.explicit_lan` 只返回 `{ interface: "lan", addresses: [...] }`，查询失败为空候选且不影响其他状态。表单直接消费后端候选，启动/应用重新查询，不能信任浏览器缓存。双关无需 LAN 在线或填写凭据。多候选选择失效时须重新选择，不自动扩大监听。地址变化后重新应用才能更新监听。

下例假定服务总开关与上游节点已配置，逻辑 LAN 有一个可用 IPv4；示例凭据为占位值，使用前须替换。HTTP 可独立启用，默认关闭。无需填写监听 IP：

```uci
config global 'main'
	option socks_enabled '1'
	option socks_port '1080'
	option http_enabled '0'
	option http_port '8080'
	option proxy_username 'REPLACE_WITH_USERNAME'
	option proxy_password 'REPLACE_WITH_PASSWORD'
```

## `config dns 'dns'`

| 字段 | 类型 | 默认值 | 说明 |
|---|---|---|---|
| `china_dns` | list：chinadns-ng 上游写法，或字面值 `wan` | `wan` `114.114.114.114` | `wan` = 运营商下发的 DNS（WAN 口取得的 IPv4 DNS，[03](03-dns.md)「运营商下发的 DNS」）。2026-10-22 起默认值由 `223.5.5.5` `114.114.114.114` 改为此值（仓库所有者定：运营商 DNS 离用户最近，国内 CDN 更准）；已安装设备的配置文件保留原值，不自动改。2026-10-15 起不再默认使用 `119.29.29.29`：真机上 chinadns-ng 走 TCP 访问它时被反复重置（03「真机验证」） |
| `trust_dns` | list：IPv4，可带 `tcp://` 或 `udp://` 前缀，**最多 2 个** | `8.8.8.8` `1.1.1.1` | T1：经节点访问 53 端口。不带前缀 = `tcp://`（默认，任何节点都能用）；`udp://` 用于不支持 TCP 查询的 DNS，**要求节点支持 UDP 转发**（节点那一端替你发出 UDP，客户端无法代替）。两项可以协议不同，互为备份（2026-10-22 定，[03](03-dns.md)「DNS 级别」） |
| `direct_dns_enabled` | bool | `0` | 是否启用直连境外 DNS（T2 与节点域名的引导解析）。**默认关**（2026-10-23 仓库所有者定，r13 窗口；已安装设备升级后同样为关）：直连境外 DNS 在国内多数网络里被重置，作用有限（[03](03-dns.md)「直连境外 DNS（可选）」） |
| `direct_dns` | list chinadns-ng 上游写法 | `tcp://9.9.9.9` | 只在 `direct_dns_enabled=1` 时使用（2026-10-23 起默认只留 `tcp://9.9.9.9`）。T2 与节点引导解析。原默认值 `tcp://9.9.9.9` `tcp://8.8.8.8` 的依据 2026-10-19 H28K 实测（[03](03-dns.md)「DNS 级别」）：直连 `tcp://9.9.9.9` 9 次成功 8 次且应答未被污染，`tcp://8.8.8.8` 1/9、`tcp://1.1.1.1` 0/9，DoT（8.8.8.8、1.1.1.1、9.9.9.9）全部不通 |
| `allow_china_fallback` | bool | `1` | 是否允许降到 T3 |
| `dns_probe_domain` | 域名 | `www.google.com` | T2/T3 探测用 |
| `dnsmasq_instance` | 字符串 | 空（自动） | 指定 dnsmasq 实例 |

## `config host`（匿名段，可多个）

| 字段 | 类型 | 默认值 | 说明 |
|---|---|---|---|
| `enabled` | bool | `1` | |
| `name` | 字符串 | — | 仅用于显示 |
| `ip` | list IPv4、CIDR 或地址范围 | — | `ip` 和 `mac` 至少填一个。地址范围写 `192.168.8.250-192.168.8.254`（起 ≤ 止，起 = 止时等同单个地址；2026-10-23 定，r14 窗口：小段连续地址按 CIDR 拆不直观）。nft 的主机集合本来就是区间集合，范围原样写入 |
| `mac` | list MAC | — | 统一转为小写冒号格式 |
| `policy` | enum(`follow`\|`direct`\|`bypass_cn`\|`gfw`\|`proxy`) | `follow` | 跟随默认模式 / 直连 / 绕过大陆 / 仅代理被墙网站 / 全局（`proxy`，所有流量走代理；值名沿用，旧配置不迁移）。`bypass_cn`、`gfw` 为 2026-10-22 加（r12 窗口，仓库所有者定：覆盖可以跳出默认模式），见 02 |
| `udp` | bool | `0` | 游戏模式。`policy=direct` 时必须为 0 |

## `config sub 'sub'`（订阅的通用设置，2026-10-22 加，r12 窗口）

各订阅没有单独设置时使用这里的值（仓库所有者定：通用设置，单个订阅可以覆盖）。段不存在（旧版升级上来的配置）时各项取默认值。
随包的默认配置**不写 `user_agent`**（不写与写空串都按默认值，即运行时版本的 `aether-proxy/<版本>`）：写死版本号会在升级后（配置文件保留）停在旧版本（2026-10-22 T9.17 复核定）。

| 字段 | 类型 | 默认值 | 说明 |
|---|---|---|---|
| `failover` | bool | `0` | 节点故障自动切换总开关，不由单个订阅继承或覆盖。「节点与订阅」页的「通用设置」默认关闭，未开启不写该选项；仅显式开启才生效；关闭不清除名单。频繁切换出口 IP 可能触发敏感应用/网站风控 |
| `user_agent` | 字符串 | `aether-proxy/<版本>` | 部分机场按 UA 决定返回格式，可改 |
| `fetch_via` | enum(`auto`\|`direct`\|`proxy`) | `auto` | `auto` = 先直连，失败再经代理；`proxy` 指**经当前节点**（本机 Xray 的 HTTP 入站），不是独立的代理（[06](06-nodes-subscription.md)） |
| `interval_hours` | int ≥ 0 | `24` | 0 = 只手动更新。LuCI 以下拉给出 0 / 12 / 24 / 72 / 168，命令行接受任意非负整数 |

## `config subscription`（命名段 `s_<8位十六进制>`，可多个）

| 字段 | 类型 | 默认值 | 说明 |
|---|---|---|---|
| `enabled` | bool | `1` | |
| `name` | 字符串 | — | |
| `url` | URL | — | 必填；格式与后端 `url` 校验相同，页面保存前即时检查（2026-10-27 定，复核 Q3） |
| `user_agent` | 字符串 | 空 = 跟随 `sub.user_agent` | 设了就只用于这个订阅 |
| `fetch_via` | enum(`auto`\|`direct`\|`proxy`) | 空 = 跟随 `sub.fetch_via` | 同上 |
| `interval_hours` | int ≥ 0 | 空 = 跟随 `sub.interval_hours` | 同上 |

**自动切换名单（T16.21）**：刷新订阅时，在写入节点的同一事务中先清除失效 ID，再追加新 ID。
仅刷新前已有节点且全部在名单内的订阅会自动追加；部分选中或未选中的不追加，匹配到同一 ID 的节点保留原选择。
总开关关闭时仍维护名单。订阅从 UCI 删除后，下一次成功刷新清理已删除节点及仍指向该订阅的节点 ID；
若已没有可刷新的订阅，运行一次全量更新也会清理。已转为手动且保留的节点仍是有效节点。
手动导入新节点仅在总开关打开时默认加入名单；达到 64 项时不挤掉已有项，重复导入不改名单。

**生效值**（2026-10-22）：这三项在读取配置时就合并为生效值（单独值，没有就用通用值，通用值没有就用上表默认值），调度、下载、`sub status` 等都只看生效值，不各自再判断一次。
2026-10-22 之前写下的显式值（LuCI 新建订阅时会写 `interval_hours='24'`、`fetch_via='auto'`）照旧生效，视为单独设置；页面可提供「改为跟随通用设置」（删除该选项）。

## `config node`（命名段 `n_<32位十六进制>`）

段名就是节点身份（UUID v4 去掉连字符），首次落地时生成，之后**永不改变**（[06](06-nodes-subscription.md)）。

| 字段 | 类型 | 说明 |
|---|---|---|
| `disabled` | 可选 bool | 仅当存在 `disabled=1` 的节点时节点表才显示「启用」列（只读），不提供停用入口。缺省或 `0` 为启用；`1` 时不触发自动切换，也不作为切换候选 |
| `label` | 字符串 | 显示名（订阅的 `#name` 或手填） |
| `source` | `manual` 或订阅段名 | |
| `stale` | bool | 订阅中已消失、但仍被引用而保留 |
| `match_strong` / `match_weak` | 字符串 | 身份匹配键（[06](06-nodes-subscription.md)），用户不可见 |
| `protocol` | enum(`vless`\|`vmess`\|`trojan`\|`shadowsocks`\|`socks`\|`http`\|`wireguard`\|`hysteria`) | |
| `address` | 域名或 IPv4 | |
| `port` | 1–65535 | |
| `hysteria_auth` | 字符串 | hysteria 必填认证；不得进入日志、事件、错误 detail |
| `hysteria_udp_idle_timeout` | int 秒，2–600 | hysteria 可选；不设不渲染 |
| `secret_key` | Base64 32 字节 | wireguard 私钥，必填；标准 Base64（44 字符，末尾 `=`），不含空白 |
| `peer_public_key` | Base64 32 字节 | wireguard Peer 公钥，必填，格式同 secret_key |
| `local_address` | list IPv4/CIDR | wireguard 本机隧道地址，至少 1 项；允许主机位，不当作路由网段；Xray 26.3.27 只接受裸 IPv4 或 `/32`，其他前缀由实际 Xray 预检兜底 |
| `preshared_key` | Base64 32 字节 | wireguard 可选 PSK，格式同 secret_key |
| `keepalive` | int 秒，0–65535 | wireguard 可选；不设置不渲染，显式 0 保留 |
| `uuid` | 字符串 | vless / vmess |
| `username` | 字符串 | socks / http；可选，与 password 同时设置或同时不设置 |
| `password` | 字符串 | trojan / shadowsocks 必填；socks / http 可选，与 username 成对 |
| `method` | 字符串 | shadowsocks 加密方式；vmess 的 `security`（默认 `auto`） |
| `flow` | enum(`xtls-rprx-vision`\|`xtls-rprx-vision-udp443`)，可空 | vless。Xray v26.9.30 / v26.10.31 只接受空与这两个值（`infra/conf/vless.go`），其他值 Xray 拒绝启动（规则 7）；`-udp443` 另放行 UDP/443，其余与 Vision 相同（2026-10-22 改为枚举，r12 窗口） |
| `encryption` | 字符串 | vless，默认 `none` |
| `transport` | enum(`raw`\|`ws`\|`grpc`\|`httpupgrade`\|`xhttp`\|`hysteria`) | hysteria 节点默认/固定 `hysteria`，其他默认 `raw`；URI 中的 `tcp` 映射为 `raw` |
| `host` / `path` | 字符串 | ws、httpupgrade、xhttp |
| `service_name` | 字符串 | grpc |
| `xhttp_mode` | 字符串 | xhttp |
| `header_type` | 字符串 | raw 的 `http` 伪装（首版只透传 `none`/`http`） |
| `security` | enum(`none`\|`tls`\|`reality`) | |
| `sni` / `alpn`(list) / `fingerprint` | 字符串 | tls / reality |
| `pinned_cert_sha256` | 字符串 | tls：证书 SHA-256 指纹固定（逗号分隔，可多个），原样渲染为 `pinnedPeerCertSha256`（Xray 自己按逗号拆分，已核实 v26.9.30 源码）。格式按校验规则 7 检查 |
| `verify_name` | 字符串 | tls：按指定名称校验证书，渲染为 `verifyPeerCertByName` |
| `reality_pbk` / `reality_sid` / `reality_spx` | 字符串 | reality |
| `reality_pqv` | 字符串 | reality：ML-DSA-65 公钥，渲染为 `realitySettings.mldsa65Verify`；分享链接参数 `pqv`（2026-10-22 加） |
| `ech_config_list` | 字符串 | tls：ECH 配置，原样渲染为 `tlsSettings.echConfigList`；分享链接参数 `ech`（2026-10-22 加） |
| `grpc_multi_mode` | bool | grpc：渲染为 `grpcSettings.multiMode`；分享链接 `mode=multi` 为真、`mode=gun` 或没有为假（2026-10-22 加） |
| `ws_heartbeat` | 整数（秒，1–3600） | ws：渲染为 `wsSettings.heartbeatPeriod`（2026-10-22 加）。**early data 不另设字段**：Xray 26 从 `path` 的 `?ed=<字节数>` 读取，写在 `path` 里即可 |
| `xhttp_extra` | 字符串（JSON 对象） | xhttp：原样作为 `xhttpSettings.extra`；必须能解析为 JSON 对象，否则配置无效；分享链接参数 `extra`（URL 编码的 JSON）（2026-10-22 加） |
| `mux` | bool | 渲染出站 `mux.enabled`；默认关。**与 `flow` 为 `xtls-rprx-vision` 或 `xtls-rprx-vision-udp443` 同时开 → 配置无效**（Vision 不支持 Mux；`-udp443` 在 Xray 中走同一段代码，r12 窗口补）（2026-10-22 加）。**只在 `protocol` 为 `vless` 时检查**（2026-10-24 补，r16 后 T10.54 复审发现：`flow` 只对 VLESS 渲染，节点从 VLESS 改成 Trojan 等协议后留下的 `flow` 不生效，不应让开 Mux 的节点判为无效；与 T9.14 定的「不在用的字段保留、不报错、不渲染」一致） |
| `mux_concurrency` / `mux_xudp_concurrency` | 整数（-1–1024） | `mux.concurrency` / `mux.xudpConcurrency`；不设则不渲染（用 Xray 的默认 8 / 16）；只在 `mux` 开时渲染 |
| `mux_xudp_udp443` | enum(`reject`\|`allow`\|`skip`) | `mux.xudpProxyUDP443`；不设则不渲染（Xray 默认 `reject`）；只在 `mux` 开时渲染 |
| `tcp_fast_open` / `tcp_mptcp` | bool | 渲染为出站 `streamSettings.sockopt.tcpFastOpen` / `tcpMptcp`；默认关，关时不渲染（2026-10-22 加） |

> 2026-10-22 新增的节点字段按 Xray **v26.9.30 与 v26.10.31** 的源码（`infra/conf/`）核实了 JSON 字段名；分享链接参数名与 helloworld（ssr-plus）的解析一致。
> 两处与 helloworld 不同：WebSocket 的 `maxEarlyData`/`earlyDataHeaderName` 在 Xray 26 已不存在（改为 `path` 中的 `?ed=`）；Shadowsocks 出站没有 `uot`、`ivCheck`（Xray 会静默忽略），所以不提供「UDP over TCP」。
> T9.14 复核定（2026-10-22）：① 字段属于没在用的传输或安全层时（例如 `ws_heartbeat` 而 `transport` 是 `grpc`）**保留、不报错、不渲染**，与已有字段一致；
> ② `ech_config_list`、`reality_pqv` 当作不透明字符串原样渲染，不校验编码（由 Xray 自己校验）；③ 分享链接 grpc 的 `mode` 只认 `multi` 与 `gun`，其他值 → 该链接跳过（`invalid_value`）。
> 注意 Xray 解析 JSON 时**忽略不认识的字段**，`xray run -test` 查不出字段名写错——新增字段必须对照源码，不能只靠 `run -test`。

> Xray 26.9.30 已**移除** `allowInsecure`（配置中出现即报错，2026-10-14 核实 `infra/conf/transport_security.go`），所以节点没有「跳过证书校验」字段。

必填与默认值：`protocol`、`address`、`port` 必填；`security` 默认 `none`（hysteria 默认/固定 `tls`）；`stale` 默认 `0`；`source` 未设置时视为 `manual`。

运行时状态（检测结果、最后错误）**不写 UCI**，放在 `/var/run/aether-proxy/`，避免反复写 flash。

## `config update 'update'`

| 字段 | 类型 | 默认值 | 说明 |
|---|---|---|---|
| `channel_urls` | list URL | `https://github.com/leochien0102/aether-proxy-channel/releases/download/channel-stable/` + 可选镜像 | 清单下载地址，按顺序尝试（[08](08-updates.md)「发布仓库」） |
| `data_auto` | bool | `1` | 自动更新规则数据 |
| `data_period` | enum(`daily`\|`weekly`\|`monthly`) | 缺省按 `daily` | 只影响规则数据；新安装出厂配置为 `weekly` + 周日，不迁移旧配置 |
| `data_weekday` | list 字符串 `0`–`6` | 空 | 0 为周日；自动更新开启且为每周时至少选一天，非当前周期的选择保留 |
| `data_monthday` | list 字符串 `1`–`31` 或 `last` | 空 | 月末独立；不存在的日期跳过，月末与数字日重合只执行一次；自动更新开启且为每月时至少选一天 |
| `data_hour` | 0–23 | `4` | 本地时间几点检查；版本检查仍每天按此时分执行 |
| `data_minute` | 0–59 | 空 | 安装时由 uci-defaults 随机生成并写入，用于把各设备的请求错开；为空时按 `30` 处理 |
| `xray_auto` | enum(`off`\|`notify`\|`auto`) | `notify` | `aether-xray` 独立软件包的更新策略（[08](08-updates.md)「调度」）；`aether-proxy` 自身只提示。chinadns-ng 不进发布通道，没有对应选项 |

周/月规则数据仅在选中当天到点后调度，不在非选中日补跑过去的周/月日期；每日模式保留原有补跑行为。启动时间与 `last_attempt` 去重、忙重试不变。缺少时分回退 04:30；安装脚本仍随机分钟错峰。

## `config probe 'probe'`

| 字段 | 默认值 | 说明 |
|---|---|---|
| `url` | `https://www.gstatic.com/generate_204` | 代理健康检测 |
| `expect_code` | `204` | |
| `timeout` | `5` | 秒，1–30（2026-10-27 定，复核 Q4：页面与 rpcd 的等待预算按 30 秒加余量，不再无上限） |
| `fail_threshold` | `3` | 连续失败几次判为不健康 |
| `recover_threshold` | `2` | 连续成功几次判为健康 |
| `node_timeout` | `3` | 节点 TCP 检测超时，秒 |
| `node_concurrency` | `8` | |

## `config stats 'stats'`（使用统计开关）

| 字段 | 类型 | 默认值 | 说明 |
|---|---|---|---|
| `heatmap_enabled` | bool | `0` | 是否记录每日代理流量与服务健康度，供「概览 → 流量与连接」使用；开关在「高级 → 实验性功能 → 使用热力图」。开启后 monitor 在现有轮询内采样，跨天/停止时写 `/etc/aether-proxy/usage.json`（最近 183 天，0600）；历史经 `aether-proxy stats history` 与 rpcd `stats_history` 只读查询（[10](10-cli-luci.md)「Dashboard」）；关闭时不采样、不写文件、不提供历史（API 返回 `enabled:false` 且不打开 usage 文件），已有文件保留但停止更新，重新开启继续累计。与其他 bool 不同，本项取值**缺省、空、非 `1` 均视为关闭且不报错**（手改的坏值不允许让整个配置失效）；升级旧配置没有此段时按关闭处理，不自动开启。开关走普通配置的 apply/reload，不新增 rpcd 写接口 |

## 文件

| 路径 | 格式 |
|---|---|
| `/etc/aether-proxy/custom/direct_domain.txt`、`proxy_domain.txt` | 每行一个域名（后缀匹配），`#` 开头为注释 |
| `/etc/aether-proxy/custom/direct_ip.txt`、`proxy_ip.txt` | 每行一个 IPv4 或 CIDR |
| `/etc/aether-proxy/data/*.txt`、`/usr/share/aether-proxy/data/*.txt` | 见 [08](08-updates.md) 数据格式 |

LuCI 用 textarea 编辑这些文件，保存前做逐行校验，非法行直接拒绝保存并标出行号。

列表文件的解析规则（`data.uc`，T1.2 实现，2026-10-14 确认）：

- 只有以 `#` 开头的整行是注释；**行内注释**（如 `1.2.3.4 # x`）是非法行。
- 容忍 UTF-8 BOM 和 CRLF 换行。域名统一转小写、去掉首尾的点；域名列表中形如 IPv4 地址的行是非法行。
- CIDR 带主机位为非法；`/32` 输出为裸地址 `1.2.3.4`，其余输出 `a.b.c.d/len`；IP 按网络地址、再按前缀长度数值排序，域名按字典序，规范化后去重。
- 任何文件中出现非法行，整次读取失败并报告行号，不会悄悄丢弃。
- 自定义列表文件不存在视为空列表；规则数据文件在 `/etc/aether-proxy/data/` 与包内基线中**都不存在**时报错（空的 chnroute4 会让所有流量走代理，不能静默接受）；文件存在但读取失败时报错，不回退到基线；`/etc/aether-proxy/data/` 中的空文件仍然优先于基线。

## 校验规则（`aether-proxy check` 必须全部实现）

1. `enabled=1` 时 `node` 必须指向存在的节点。指向 stale 节点**允许**，但要在结果的 `warnings` 中返回 `NODE_STALE_IN_USE`，由调用方记录。
2. host：`ip` 和 `mac` 至少一个；`direct` + `udp=1` 报错；不同 host 之间 IP、CIDR、地址范围、MAC 完全相同报错（范围先规范化：起 = 止写成单个地址；只比完全相同，部分重叠不报错，与 CIDR 现在的做法一致）。生成 nft 集合时，覆盖同一段地址的不同写法（如 `10.0.0.0/24` 与 `10.0.0.0-10.0.0.255`）只写一次，保留先出现的写法（T9.33 复核定）。
3. `trust_dns` 1–2 项，每项为合法 IPv4，可带 `tcp://` 或 `udp://` 前缀（不接受端口与其他协议）；`china_dns` 每项为上游写法或字面值 `wan`。
4. 所有 list 中的 IPv4/CIDR/MAC/域名语法合法。
5. `lan_ifaces` 中的接口存在（这一项属于前置检查，在 `check` 中同样执行）；名称 1–15 字节且不含双引号、C0/DEL 控制字节（nft 引号字符串不支持转义，双引号无法表示），否则 `invalid_value`。
6. 节点字段按协议检查必填项：vless/vmess 需要 `uuid`；trojan/ss 需要 `password`；ss 需要 `method` 在 Xray 支持列表内；
   `reality` 需要 `reality_pbk` 和 `sni`。
   SOCKS5（`protocol=socks`）和 HTTP（`protocol=http`）允许无认证，或用户名/密码认证（HTTP Basic）；`username`、`password` 必须同时有或同时没有。
   空字符串按未设置处理；只填一项时返回 `CONFIG_INVALID`，`required` 错误指向缺失字段，不在错误或事件中包含凭据值。
   WireGuard（支持手工节点及 `wireguard://` URI/订阅导入）要求 `secret_key`、`peer_public_key`、至少一个 `local_address`；
   密钥为标准 Base64 编码的 32 字节（含规范填充，不接受 hex/base64url/空白），可选 PSK 同规则。
   `address`/`port` 是 Peer endpoint；优先使用 `node_ip`。出站设置为
   `secretKey`、`address: local_address`、`peers: [{publicKey, endpoint, allowedIPs: ['0.0.0.0/0']}]`；
   PSK 使用真实 Xray 字段 **`preSharedKey`**（26.3.27/26.10.31 源码一致，不是 `presharedKey`），keepalive 为 `keepAlive`。
   Hysteria2 支持手工节点及 `hysteria2://` / `hy2://` URI/订阅导入：`hysteria_auth` 必填，必须 `transport=hysteria`、`security=tls`，否则 CONFIG_INVALID；认证不得进入诊断。
   出站 `protocol=hysteria`，`settings={version:2,address,port}`（node_ip 优先）；
   `streamSettings={network:'hysteria',security:'tls',tlsSettings:<现有 TLS 映射>,hysteriaSettings:{version:2,auth,...udpIdleTimeout}}`。
   可选超时 2–600，不设不渲染；不新增 up/down/obfs。Mux 不适用、不渲染；LuCI 隐藏不适用的传输/Mux 控件并保留旧值，显示认证、endpoint、SNI/证书。其他协议保留但不校验/渲染 Hysteria 字段；URI 的 auth → `hysteria_auth`、sni → `sni`，固定 transport/security，insecure 只告警（[06](06-nodes-subscription.md)）。
   WireGuard 不渲染通用 streamSettings/Mux，编辑框隐藏其设置；切换协议时保留旧值。
   WireGuard 字段在其他协议下保留、不校验、不渲染；任何凭据不得进入错误 detail、日志或事件。
   SOCKS / HTTP 出站使用 `settings.servers[0] = { address, port }`，认证时加 `users: [{ user, pass }]`；
   `address` 仍优先使用引导解析的 `node_ip`，未解析时使用原始地址。支持 `socks://` / `socks5://` / `http://` 分享链接及订阅：可选 userinfo（URL 编码或 Base64 的 `user:pass`）→ `username` / `password`；无 userinfo 时两项都不设，固定 `transport=raw` / `security=none`。
   WireGuard URI 的 private-key / publickey / address / presharedkey / keepalive 分别映射到 `secret_key` / `peer_public_key` / `local_address` / `preshared_key` / `keepalive`，address 支持逗号分隔；格式见 [06](06-nodes-subscription.md)。
7. 节点取值必须是 Xray v26.9.30 启动时能接受的（2026-10-14 用真实 Xray 校验夹具时发现，规则对照 `infra/conf/xray.go`、`transport_security.go`）：
   - `reality_pbk`：无填充 base64url 编码的 32 字节（恰好 43 个字符 `[A-Za-z0-9_-]`），否则 `invalid_reality_key`
   - `reality_sid`：十六进制、长度为偶数且不超过 16，否则 `invalid_short_id`
   - `pinned_cert_sha256`：逗号分隔的每一项去掉冒号后是 64 位十六进制，否则 `invalid_cert_hash`
   - `uuid`（vless / vmess）：按字节计 1–30 字节的任意字符串（Xray 用 UUIDv5 换算），或 32–36 字节且去掉 `-` 后恰好 32 位十六进制（不查版本、不查横线位置），其余（31 字节、超过 36 字节、32–36 字节里有非十六进制字符）报 `invalid_uuid`；订阅中这样的节点按 `invalid_value` 跳过（2026-10-25 r18 窗口，在 H28K 上用 Xray 26.9.30 `run -test` 逐项实测，对照 `common/uuid` 的 `ParseString`）
   - vmess 的 `method`（即 `security`）：Xray 对不认识的值一律按 `auto` 处理、不报错（同日实测 `legacy`、`aes-256-gcm` 都能启动），后端不查；页面给下拉框 `auto`、`aes-128-gcm`、`chacha20-poly1305`、`none`、`zero`
   - `flow`：只能为空、`xtls-rprx-vision` 或 `xtls-rprx-vision-udp443`（2026-10-22，核对 v26.9.30 与 v26.10.31 的 `infra/conf/vless.go`），否则按 enum 报错；订阅中带其他值的节点按 `invalid_value` 跳过
   - `fingerprint`（`security` 为 tls 或 reality 时）：按 v26.9.30 的 uTLS 名称表校验，大小写不敏感；tls 额外接受 `unsafe`，reality 不接受 `unsafe` 与 `hellogolang`；其他值 `invalid_value`。空串/缺省不报错（Xray 自己按默认指纹处理）。
   - vless 的 `encryption`：`none`，或 `mlkem768x25519plus.<native|xorpub|random>.<0rtt|1rtt>.<组件…>`；长度 ≥20 的组件按无填充 base64url 解码后必须是 32 或 1184 字节，<20 的组件按 padding 放行；至少要有一个公钥，否则 `invalid_value`。只有 padding 的形态 Xray 启动时会失败，本地按最保守行为拒绝（TODO(design)）。
   - `xhttp_mode`（`transport=xhttp` 时）：`auto`、`packet-up`、`stream-up`、`stream-one`，否则 `invalid_value`。
   - shadowsocks 的 `2022-blake3-*` 密码：按 Xray `ParsePSKList` 的语义，冒号分隔的每段先按 base64（忽略 CR/LF）解码，失败时回退原文；每段必须是 16 字节（aes-128）或 32 字节（aes-256 / chacha20）；chacha20-poly1305 只允许一段，AES 允许多段；否则 `invalid_value`。
   - 以上取值集合固定按 v26.9.30（2026-10-30 T9.41 补齐）。最低支持版 26.3.27 会接受 17/33 字节的 SS2022 密钥，且不认识 26.9.30 新增的部分指纹、不支持 raw 回退：切换节点时以实际二进制预检兜底，冷启动的版本差异由最低版闸门（G4）处理。
   - **明文禁令**：`trojan`，以及 `encryption` 为空或 `none` 的 `vless`，当 `security=none` 时，`address` 必须是私有 IPv4
     （`10/8`、`100.64/10`、`127/8`、`169.254/16`、`172.16/12`、`192.168/16`），否则 `insecure_transport`。
     Xray 对私有**域名**也放行，但它的私有域名表在 geodata 中，这里一律按公网处理（保守）。

## 默认配置文件（随包安装）

```
config global 'main'
	option enabled '0'
	option mode 'bypass_cn'
	list lan_ifaces 'br-lan'
	option unlisted_policy 'follow'

config dns 'dns'
	list china_dns 'wan'
	list china_dns '114.114.114.114'
	list trust_dns '8.8.8.8'
	list trust_dns '1.1.1.1'
	list direct_dns 'tcp://9.9.9.9'

config sub 'sub'
	option fetch_via 'auto'
	option interval_hours '24'

config update 'update'
	option data_auto '1'
	option xray_auto 'notify'

config probe 'probe'

config stats 'stats'
	option heatmap_enabled '0'
```
其余字段取上表默认值，不写入文件。
