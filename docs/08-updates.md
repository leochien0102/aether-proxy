# 08 更新

## 范围

### B24 包名迁移（2026-10-31）

- 本应用只管理 `aether-xray`，纯上游基版本当前为 **26.10.31**，不带补丁；安装到 `/usr/bin/aether-xray`。最低运行版本仍为 26.3.27。
- 已有的通道版或 feeds 版 `xray-core` **不自动卸载，也不再由本应用更新**，它可能属于 feeds 或 ssr-plus。
  运行时按显式 `main.xray_bin` → `/usr/bin/aether-xray` → `/usr/bin/xray` 选择，组件信息显示实际路径与版本。
- 新客户端忽略清单中的旧 `xray-core`，不查询它的安装版本、不下载安装或删除它；旧清单只有该条目时不提供 Xray 更新。
  通道可继续保留旧条目供旧客户端使用；新旧条目同时存在且版本不同时也只比较 `aether-xray` 的包管理器版本。
- `--previous` 只接受 `aether-xray`。停止服务时的安装验证只执行新包的二进制并对比上游基版本（去掉 `-rN` / `-N`），
  不能以 `/usr/bin/xray` 的补丁版或显式运行路径代替新包验证。运行时组件版本仍如实显示，不冒充新包版本。
- `tools/channel/build.py` 只收集新包；软件包发布时原样保留上一份清单的 `xray-core` 条目供旧客户端使用，
  仅发布数据时保留整个旧清单（含 `xray-core`），不做旧条目重命名或版本继承。
  本卡不发布通道、不更改 `AETHER_PROXY_REF`，合并须等待 T10.72。

| 对象 | 方式 | 默认策略 |
|---|---|---|
| `aether-xray` | **软件包**：发布仓库按 Makefile 从源码编译，**先过我们的测试再改 Makefile 的版本**，产物（ipk/apk）随签名清单发布；设备经包管理器安装 | `notify`：发现新版本只提示，用户点击后安装；可改为 `auto` |
| `aether-proxy`、`luci-app-aether-proxy` | **软件包**：同上，由仓库所有者决定何时把新版本放进通道 | `notify`（不提供自动安装） |
| `chinadns-ng` | **不进更新流程**：DNS 出问题影响全网解析，代价远大于 Xray（2026-10-15 定，与 helloworld 一致）。但发布仓库**为没有它的固件打包上游的静态二进制**（wolfssl 版，按 `PKG_HASH` 固定；aarch64 用 `wolfssl_noasm`，x86_64 用基线版），随 Release 发布、写进签名清单，供用户手工安装；设备端只处理 `UPDATE_PACKAGES` 中的四个包，清单里的 `chinadns-ng` 被忽略（2026-10-20 定） | 手工安装、手工升级 |
| 规则数据 | `gfwlist`、`chnlist`、`apple`、`chnroute4`、`gfw_static4`，经签名清单每天更新 | 每天自动 |

（2026-10-15 改为软件包方案，取代此前的「下载官方预编译二进制、自管版本目录」。参照 helloworld 的发布方式——用官方 SDK 编译软件包发到 GitHub Release、设备下载后用包管理器安装——并补上它缺少的两点：**签名与哈希校验**（它直接安装下载的包，apk 还加了 `--allow-untrusted`）和**安装后检查与回滚**。）

## 应用仓库内的核心包与本地构建（T11.5）

- 应用仓库现提供 `aether-xray/Makefile`：纯上游 Xray **26.10.31**，无补丁；源码归档由 `PKG_HASH` 固定，使用固定哈希的官方 Go **1.27.2** 工具链（linux-amd64 构建主机），交叉编译静态二进制。目前支持 `aarch64_generic` 与 `x86_64`。
- 新包使用独立的 `build_dir/.../aether-xray-<版本>/Xray-core-<版本>` 源码/产物目录，避免与 feeds 的同版本 patched `xray-core` 共用目录或构建标记。
- `aether-proxy` 的 runtime `DEPENDS` 包含 `+aether-xray`；全量固件选中应用时带入核心。核心仍为**独立 ipk**，唯一数据文件是 `/usr/bin/aether-xray`，不嵌入 `aether-proxy` ipk。helloworld 的 patched `xray-core` 继续安装 `/usr/bin/xray`，包名和路径均不冲突。
- 将本仓库的 `aether-proxy/`、`aether-xray/` 注册到构建树（例如分别链接为 `package/aether-proxy`、`package/aether-xray`），刷新包元数据并用 `make defconfig` 确认目标架构与包选择。不要同时注册 channel 的同名包。
- 本地 OpenWrt 24.10.8 x86_64 SDK 实测：注册两个包并选中为 `m` 后，`make package/aether-proxy/compile` **自动带出** `aether-xray`（生成的 `.packagedeps` 有相应 compile 依赖边，且实际生成两个独立 ipk）。这不是对未注册依赖包、未刷新元数据或其他构建树配置的承诺。单独构建行为及双架构验证见 [T11.5 报告](../reports/T11.5.md)。为明确要求两个独立产物，可使用：
  ```sh
  make package/aether-xray/compile package/aether-proxy/compile
  ```
  设备用包管理器安装应用时也必须有可解析的 `aether-xray` 软件源或先安装本地产出的核心 ipk；依赖元数据不会把核心二进制塞进应用包。
- **channel 已完成单源切换（2026-11-01）**：channel 从 `AETHER_PROXY_REF` 复制 `aether-xray/` 和 `chinadns-ng/`，不再维护同名 Makefile；0.6.3 已随通道发布 26.10.31。发布仓库只负责构建、签名与发布。

## 更新通道兼容契约 v1（T11.13）

### schema、包键与安全边界

本节冻结**兼容契约 v1**。注意它不是 wire 值 `manifest.schema = 1`：当前
生成器和客户端实际使用 **`manifest.schema = 2`**，本卡不改协议、不宣称旧客户端
能接受 schema 1。下文清单示例与下载流程中的 schema 2 保持有效。
删除、改名、改变字段/包键含义等破坏性变更，必须另立新 schema 并写出迁移方案；
不能借“只加字段”改变既有字段语义。

- 清单保持 `generated`、`packages`、`data`；包条目保持 `current` / `previous`，
  各版本保持 `version` / `assets.<架构|all>.<ipk|apk>.{url,sha256,size}`。
- 当前客户端 `UPDATE_PACKAGES` 固定为 `aether-xray`、`aether-proxy`、
  `luci-app-aether-proxy`、`luci-i18n-aether-proxy-zh-cn`。通道另发布
  `chinadns-ng` 供手工安装；“通道管理/发布的包”不等于“客户端自动更新的包”。
  `xray-core` 是旧客户端包键，不得重命名为或冒充 `aether-xray`。
- 必须先验 `manifest.json.sig`（usign、公钥轮换规则不变），再按清单校验资产
  SHA-256 和 size；manual 与 bridge 资产也不能绕过验证。不承诺防旧清单重放。
- `previous` 是通道保存的上一份资产，不是本机更新前的备份，也不是 bridge step。
  安装验证失败时自动恢复的既有行为不变；分组事务和自动恢复可能安装更旧的版本，
  **不保证恢复版本一定不低于更新前版本**。下文早期“取消三包手动回滚”段落中的
  相反表述由这里和“版本保证的边界”更正。
- 显式 `--previous` 只允许 `aether-xray`；应用/页面/翻译包仍拒绝该参数。
  本契约不新增应用手动降级入口，不改变已有回滚、签名或发布流程。

### 硬依赖闭包与支持窗口

[1.3.6-r3](releases/1.3.6-r3.md) 增加自定义产品显示名并修正原生 LuCI 表单兼容：在「高级 → 界面设置 → 产品名称」修改后保存并应用、刷新一次，留空恢复默认译名；仅影响显示，不改变包名或更新标识。r3 仅增加修订号，核心契约窗口仍为 **1.3.6 / 1.3.5**，不改变既有下载与运行实例激活边界。r3 已完成本地全量结果复用预检、远端门禁、正式发布、通道核验与 feeds 钉版，详见 [r3 发布验收](validation/1.3.6-r3-release-20261224.md)；本地复用祖先 `66df848d69b79249423ce02aa7570f26f47ec32a` 的 clean **55/55**，并非在 r3 标签上重跑全量。用户 H28K 测试前端产品名验证通过，发版前已恢复正式 r2、配置保留且 DNS 正常；**未安装正式 r3**，不据此宣称正式 r3 整包升级已验证。本次文档收尾未操作远端或设备。

[1.3.6-r2](releases/1.3.6-r2.md) 修复本机回环下载直连与资产重复回退；上一正式版 [1.3.6-r1](releases/1.3.6-r1.md) 的运行版本自证、受控激活及显式补激活边界保持不变，r1 发布结果见[发布验收](validation/1.3.6-r1-release-20261220.md)。r2 仅增加修订号，不改变核心依赖兼容窗口。
**r1 → r2 的本次下载、安装与实例切换仍由 r1 更新器执行**，本机直连和去重回退修复从使用已加载的 r2 更新器执行后续更新时生效，不追溯改变旧更新器。r2 已完成独立本地全量、远端门禁、正式发布与通道核验，详见 [r2 发布验收](validation/1.3.6-r2-release-20261221.md)；本轮未操作设备，不据此宣称设备升级问题已解决。
核心依赖契约 `tests/compat/update-contract.json` 按 **`PKG_VERSION` 而非 `PKG_RELEASE`** 建窗，当前为 **1.3.6 + 1.3.5**；1.3.4 及更早版本为 **manual-only**，不承诺通道直升。
从 1.3.5 升级到 1.3.6-r1 的本次切换仍由设备上已加载的旧更新器负责；新逻辑从使用 1.3.6-r1 更新器执行后续升级时生效，不能追溯改变旧更新器。若提示 `INSTANCE_UNCONFIRMED` / `INSTANCE_UNCHANGED`，先核对精确安装版本与服务健康状态，不将文件已更新当作实例已切换，也不要反复强制重启或降级。确认后端已生效且健康后，再重新检查并补齐页面与翻译包。
页面/RPC 的兼容与包安装的兼容是两件事：T9.39 中旧页面调用新后端成功，
不代表旧更新器有能力安装新后端的硬依赖。

检查 `aether-proxy/Makefile` 的 `DEPENDS` 中所有 `+` 硬依赖（含条件包），
但闭包约束仅作用于**通道发布/管理的依赖**，以 `tools/channel/build.py` 的
`PACKAGE_NAMES` 为来源，新增 managed package 自动进入检查。`kmod-*`、
`ip-full`、ucode、`coreutils-timeout` 等系统包由固件/软件源负责，不作为更新通道依赖误报。
虚拟硬依赖必须先按契约 `provides`（`dns-engine → aether-dns`）解析，再与通道集合求交集；
当前受保护的依赖是 `aether-xray`、`aether-dns`。缺失映射、提供者未登记在 managed 集合、
客户端既不认识提供者又无手工前置时，契约测试必须失败。

`dns-engine` 由 `aether-dns`（默认变体）与 `chinadns-ng` 共同提供，设备只需满足其一；
`chinadns-ng` 不设默认变体。旧客户端手工前置的 `chinadns-ng` 仅在其 Makefile
明确声明 `PROVIDES:=dns-engine` 时，才可覆盖解析后的引擎依赖；不扩大旧客户端已知包快照。
升级事务负责先装 `aether-dns`，不会把虚拟名当作可下载的实体包。

每个支持客户端必须认识所需通道依赖，或在迁移表明确登记 bridge / 手工前置包。
新依赖不能因“不在 UPDATE_PACKAGES”被静默忽略；加入 managed package 和硬依赖后，
若冻结客户端闭包/迁移表没有覆盖，契约测试必须失败。表中的手工前置条件不等于
产品已具备自动拦截功能，尤其 chinadns-ng 不会被当前更新器自动补装。

下表与 `tests/compat/update-contract.json` 一起冻结（包列按名称排序）；
`PKG_VERSION` 变化时同步滚动核心契约窗口、登记已核实的已知包与迁移说明；仅增加 release 不新增虚构的版本快照，也不扩大旧客户端能力。页面/RPC 冻结件另按下文「更新接口（固定）」从实际正式 tag 提取，不能用未发布工作树冒充：

| 客户端 | 路径 | 必须手工安装/核实的通道依赖 |
|---|---|---|
| 1.3.6 | direct | — |
| 1.3.5 | direct | — |
| 1.3.4 | manual-only | — |
| 1.3.3 | manual-only | — |
| 1.3.2 | manual-only | — |
| 1.3.1 | manual-only | — |
| 1.3.0 | manual-only | — |
| 1.2.2 | manual-only | — |
| 1.2.1 | manual-only | — |
| 1.2.0 | manual-only | — |
| 1.1.3 | manual-only | — |
| 1.1.2 | manual-only | — |
| 1.1.1 | manual-only | — |
| 1.1.0 | manual-only | — |
| 1.0.0 | manual-only | — |
| 0.7.0 | manual-only | chinadns-ng |
| 0.6.3 | manual-only | chinadns-ng |
| 0.6.2 | manual-only | chinadns-ng |
| 0.3.1 | manual-only | aether-xray, chinadns-ng |

1.3.6、1.3.5 的契约已知包与 1.0.0 相同，都是四个 `UPDATE_PACKAGES` 加 `aether-dns`（前置事务管理，不加入更新页主列表）。1.3.4 及更早版本已滑出窗口，为 **manual-only**；保留其已知包快照，不追溯扩大旧客户端能力。
0.6.3 / 0.7.0 的冻结已知包仍是上述四个 `UPDATE_PACKAGES`。
0.x 不能跨过迁移步骤直升 1.0.0：先满足手工前置并升级到 0.7.0，再由其前置事务升级到 1.0.0。
**0.3.1 只认识 `xray-core` 和三个应用/页面包，不认识 `aether-xray`、
`chinadns-ng`，所以绝不能声称可直接升 0.6.3。** 其他窗口外版本同为 manual-only；
没有专属冻结条目不表示获得直升授权。

0.3.1 手工迁移到 0.6.3 的包清单/顺序：

1. 备份配置，核实固件、包格式（opkg/ipk 或 apk/apk）、架构与可用空间，
   先满足 Makefile 中的系统依赖；没有匹配资产就停止，不强制忽略依赖。
2. 从可信发布清单取得并验签，核对下载资产 hash/size；先安装对应架构的
   `aether-xray`（当前上游基版 26.10.31）和 `chinadns-ng`，已有后者也需核实可用。
   保留可能被其他应用使用的 `xray-core`，不自动卸载、不用它冒充新依赖。
3. 由包管理器手工安装匹配的 `aether-proxy` 0.6.3-r6、
   `luci-app-aether-proxy` 0.6.3-r6 和该次发布配套的
   `luci-i18n-aether-proxy-zh-cn`（翻译包版本不必等于应用版本）。
   可用 LuCI 软件包上传或相应 opkg/apk 本地包安装；不要用旧更新器直接安装目标应用。
4. 检查配置与服务健康并刷新页面。没有发布过可用 bridge，不能杜撰中间版替代手工迁移。

### 运行自证与受控激活（1.3.6-r1）

- daemon 固化自身已加载的完整版本，并以 PID/starttime 绑定实例；CLI 和更新器不能以磁盘版本补写运行版。有自证字段的新实例须匹配真实身份与精确目标版本（含修订号，仅 `-N` / `-rN` 等价），并通过新鲜启动与健康探测。旧 daemon 完全缺少 `version` 时，普通安装验证保留原 fresh 检查，但不能证明精确运行版本；更新页仍显示未知，不授权显式补激活。
- 正向受控激活仅授予从已知版本严格升版的后端安装：安装成功、包数据库精确等于目标，安装前配置有效且启用，安装前后为同一已知、已注册 running、健康且无手停标记的实例。完整两秒单调钟稳定窗和派发前复核均须通过，链预算与动作预算也须足够。同版、降级、回滚、仅引擎和依赖收尾不获得此健康实例重启授权；包钩子已交接时只观察，控制窗内注销、stopping 或换实例后用原观察窗剩余时间等待，不追加重启。
- 一次实际后端安装后的验证及随后依赖恢复共用一次 start/restart 额度，失败或超时不返还；真正重装旧后端包后才有独立故障恢复预算，因此不能笼统承诺整个事务最多一次动作。新实例须通过身份、新鲜健康及目标版本验证，健康但版本不符不构成再次重启或回滚的许可。已派发动作的结果不能称为 `INSTANCE_UNCHANGED`。
- 更新页独立诊断安装版与当前实例绑定运行版，包「最新」仅指安装库存。只有两版均可信、已知且不一致，当前 CLI 与安装版一致、服务启用且健康、无手停标记并有尝试资格时，才提供「补激活已安装后端」。必须由用户确认一次重启及连接短暂中断；首屏、诊断、检查更新和任务恢复不会自动派发，恢复只跟踪原任务。
- 显式补激活复核安装版、身份、健康与完整两秒稳定窗；手停、禁用、不健康、未知或身份变化均取消授权，外部交接只观察。派发前将安装版和旧身份原子记入运行目录，同一组合不重复尝试，失败或超时不返还资格；记录损坏或不可写则拒绝。记录随运行目录清理失效，不是持久化升级状态。显式模式不进入故障恢复分支，也不下载、重装、回滚或自动重试。
- 显式成功必须验证新 PID/starttime、新鲜启动与健康探测、绑定运行版等于目标，并复核启用、手停及安装版，不沿用旧版缺字段兼容成功。`ACTIVATION_VERIFIED` 表示验证成功，`ACTIVATION_REFUSED` 表示未派发，`ACTIVATION_UNCONFIRMED` 表示已派发但未验证；实际动作另由 `action: none|restart` 描述。实现边界见 [运行版本说明](runtime-version.md)。

### 有序 bridge 链（T11.14，已停用的历史设计）

这套设计解决的是旧更新器不认识新硬依赖、无法直接安装目标版本的问题。方案是在新增硬依赖前
先发布一个**不要求该新硬依赖、但更新器已认识新包**的 bridge：旧客户端先装 bridge，
再由新更新器安装依赖与目标版本；没有可用的 bridge 时只能显式手工迁移。

清单的 `compatibility.aether-proxy.steps` 为**有序列表**；每步有
`version`、`min_from`、`assets`（沿用架构/格式/url/sha256/size 结构）及非空 `reason`。
同级 `required_steps` 是独立审核的必经版本数组，必须与 steps 的版本序列完全一致；
不能通过删除步骤并重接 `min_from` 来绕过它。版本含包 release 后缀时必须精确匹配，
例如设备安装 `0.6.3-r1` 时首步 `min_from` 也必须是 `0.6.3-r1`。
所有步骤资产必须保留并随清单签名；无架构/格式匹配资产就停止，不能跳级。
本实现不追溯赋予已发布的 0.6.3 更新器解析新字段的能力，也不代表合成链已发布。

测试用链是 **0.6.3 → 0.6.4 → 0.6.6 → 0.6.8**（仅合成 fixture，
不是已发布版本或实际可用升级路径）。steps 依次为 0.6.4/min_from=0.6.3、
0.6.6/min_from=0.6.4、0.6.8/min_from=0.6.6，最后一步就是目标。
当前 0.6.3 只能选 0.6.4，装完后只能选 0.6.6，再装 0.6.8；已达目标无下一步。
`min_from` 在这条链中是精确前驱，而不是允许跨步的宽松版本下界。
版本严格递增，无重复；首步接来源、末步接目标、每步接前一步。
独立冻结必经版本列表，以防删除中间步后修改 `min_from` 掩盖断档；
缺步、乱序、重复、不衔接、缺资产或无有效 hash 都拒绝。

#### 历史发布方式与重启约束

当时由 RC 携带受审的 `compatibility.json`，通道写入流程再验证链与历史包，
将它们纳入签名清单。RC 撤下后，这条受审文件与资产的交接路径也随之停用：
现在的正式 Release 不携带 `compatibility.json`，常规写通道不会引入新链。
生成器和设备侧的兼容能力不等于当前发布支持 bridge；本仓库没有登记真实链。

如果将来重启，需要同时满足三条约束：

1. **逐步满足依赖闭包**：中间包必须能由前一版客户端安装，不要求尚未就绪的新硬依赖；
   无法提供可走通的中间路径时，明确给出手工迁移方案。
2. **审核并绑定完整版本链**：独立审核的 `required_steps` 必须与 `steps` 顺序一致；
   版本严格递增，`min_from` 精确接前驱（含 release 后缀），终点精确匹配本次发布的应用包版本，
   不得在换目标时静默丢链或重接前驱以跳步。
3. **校验并保留全部签名引用**：每步都须有可下载的 ipk 和 apk，逐件验证 SHA-256 和大小；
   预检与正式发布使用同一份审核输入，上传、存在性检查与清理都保护签名清单引用的链资产。

#### 历史链的检查、安装与页面行为

`update check` 的应用条目在链上只提供下一步：`available` / `asset` 指向它，
新增 `bridge_required: true`、`next_step: {version,reason}`、`steps_remaining`（含本次）。
链无效时 `newer: false`、`asset: null`、`next_step: null`，并返回条目级
`code: BRIDGE_UNAVAILABLE` / `detail`；不影响独立 Xray 与数据检查。
页面/翻译条目同样受 bridge 门禁约束，不单独提供跨步安装按钮。

自 M4-07（目标 1.1.0）起，每次 `update package aether-proxy` 或应用/页面/翻译安装入口
重新验签并计算下一步。中间步仅安装后端、按下文实例策略验证生效，记录 `BRIDGE_INSTALLED`，再调用刚安装的
`/usr/bin/aether-proxy update package <包> --json` 续步；新 CLI 必须重新下载并验签清单，
不能复用旧进程的内存链。终点步执行引擎前置事务与分组更新；最终结果向上传递。
所有步骤共享 `JOB_TIMEOUT_SECS`（600 秒）的单调时钟准入预算，续步不能延长预算。
每步安装前及 handoff 前要求至少剩余 180 秒（等于阈值可开始），不足即停止调度；
预算只决定是否开始，不截断已准入的 flash 写入、检查或恢复。装包命令保留原本的
`JOB_TIMEOUT_SECS` 超时上限，handoff 不设置可能中断子进程写入的祖先截止计时器；
因此已准入步骤可以越过调度截止时间完成，完成后不再准入新步骤。
预算不足或耗尽返回 `BRIDGE_INCOMPLETE`（退出 1），文案为“Update chain incomplete: time budget exhausted;
retry to continue from the installed version”。已成功步骤不回滚，重试从已装版本继续。
步数受首次签名链剩余 `required_steps` 限制，新清单只能收紧该预算；每步必须严格前进。
已经达到或超过签名链终点时返回 `UPDATE_UP_TO_DATE`，不安装、不重启。
上述内部调度通过环境传递截止时间、剩余步数与前驱版本，不新增公开必选参数，也不改变链格式。
已发布的 0.6.3 等旧二进制行为不变，仍可能需要手动再次点击。
失败停止；资产下载/hash/size
失败返回 `BRIDGE_UNAVAILABLE`，安装或健康验证失败保留既有失败码。
验证失败仅尝试恢复精确匹配更新前版本的前驱 bridge 或 `previous`；不能把 target 当恢复包。
没有可验证的恢复资产时明确报失败，不擅自安装其他版本。
`--previous` 仍只允许 `aether-xray`，不影响 bridge 路径。

更新页显示「先更新到 X（第 1/N 步）」；自动续步作业完成后重新 check 并刷新状态。
无效链显示原因且禁用按钮。没有 compatibility 时维持原有直升/分组更新行为。

### 包版本写法（canonical version）

包的 canonical version 就是**包文件名里的版本串**，也是包管理器报告的已安装版本；
manifest 的 `packages.<name>.current.version`、compatibility 步骤的 `version` 与
`min_from`、设备端的版本比较全部使用它，**不会从 Makefile 重新拼装**。真实发布里
release 后缀有两种渲染：标准包（aether-proxy、aether-xray、chinadns-ng）是
`<PKG_VERSION>-<PKG_RELEASE>`（如 `0.6.3-1`），经 `luci.mk` 构建的
luci-app-aether-proxy 是 `-r<PKG_RELEASE>`（如 `0.6.3-r1`）；翻译包带自己的动态
版本、没有 release。同一包的 ipk 与 apk 文件名版本必须一致（生成器按「一包一
版本」拒绝分歧）。正式组装和写通道共用 `tools/channel/build.py` 的
`canonical_version()`：按 Makefile 接受两种渲染、原样返回文件名版本，不匹配任一
渲染即失败。正式 tag（`v<PKG_VERSION>-r<PKG_RELEASE>`，如 v0.6.3-r1）绑定完整提交，
其写法不等于包版本串。release 后缀必须精确匹配（`0.6.3-1` 不是 `0.6.3-r1` 的别名，
设备端 `exact-release-alias` 场景冻结了这一点）。

## 发布通道（服务端）

**编译、测试、数据转换都在 CI 中完成**，设备只负责下载、验签、校验哈希、调用包管理器。

发布仓库是 `leochien0102/aether-proxy-channel`（见「发布仓库」），生成发布目录与清单的代码在应用仓库的 `tools/channel/`。常规软件包发布先由应用仓库组装正式 Release，再由发布仓库取正式 Release 的包、签名并写通道；发布仓库不重新编包：

1. **软件包**：应用 `build.yml` 用 OpenWrt 官方 SDK 一次编译，矩阵为「SDK 版本 × 目标」——24.10.8（ipk）与 25.12.5（apk）各编 `aarch64_generic`、`x86_64`。
   使用应用仓库的 Makefile，产出 `aether-xray`、`chinadns-ng`、`aether-dns`、`aether-proxy`、`luci-app-aether-proxy`、`luci-i18n-aether-proxy-zh-cn`。四组产物经六组 smoke 后供正式发布复用。
2. **Xray 版本闸门**：定时任务发现上游有新版本（含 prerelease）时，在发布仓库开一个改 Makefile 版本与 `PKG_HASH` 的 PR；PR 的检查用新版本对 aether-proxy 仓库全部 golden 配置跑 `xray run -test`（用官方 linux-64 二进制或本次编译出的 x86_64 包中的二进制）。
   **检查通过、仓库所有者合并后**才进入发布。PR 上的检查拿不到签名私钥，也不发布。
3. **数据**：每天拉取上游 → 转换 → 合理性检查 → 与上一版比较，没有变化就不发布。
4. 生成 `manifest.json`，用 **usign** 私钥签名得到 `manifest.json.sig`，与所有资产一起发布到固定 tag `channel-stable` 的 GitHub Release。

### 一次构建 → 正式 tag → release-assets（同版本复用已发布字节）→ 写 channel-stable

1. **先过门禁，再打正式 tag**：在目标提交完成 `build.yml` 的四格 packages 和六格 smoke，
   再将 `v<PKG_VERSION>-r<PKG_RELEASE>` 指向同一完整 commit SHA。`release-assets.yml`
   解析正式 tag（包括 annotated tag），只接受该 SHA 上成功的 `push` / `workflow_dispatch`
   门禁，不接受 PR 产物，也不重新编包。按门禁 run ID 和精确 artifact IDs 下载四组产物，
   校验 run/SHA 绑定及完整矩阵，并检查包文件名、架构和版本。
2. **组装正式 Release，保持同版本字节不可变**：`stage.py` 读取 `channel-stable/manifest.json`。
   与 `current` 版本相同的包复用已发布字节，校验 SHA-256 和清单给出的大小；版本不同或尚未
   发布的包才用门禁构建字节。清单不可读、下载失败或同版本资产缺失/不符均停止，不回退到新字节。
   正式 Release 有 **20 件包资产**：两份架构无关包（LuCI 与中文包）每格式各一件（选 `aarch64_generic` 的门禁构建槽位），
   四份架构相关包（`aether-proxy`、`aether-xray`、`aether-dns`、`chinadns-ng`）每架构、每格式各一件，即 `2 × 2 + 4 × 2 × 2 = 20`。组装后校验 `SHA256SUMS`，将绑定 commit、版本与哈希的
   inventory 写进 Release 正文；不得覆盖已有同版本资产或手工改哈希绕过冲突。
3. **正式 Release 成功后写通道**：`release.sh` 派发 channel 仓的 `publish-channel.yml`，
   输入已发布的正式 tag。工作流下载并验证 20 件包资产，预览 `current/previous` 后签名并写入
   `channel-stable`；不 checkout 应用、不运行 SDK、不重新编包。最后核对 Release 与通道的下载字节。

**保留期与失败处理**：门禁上传名固定为 `packages-<SDK>-<package_arch>`，`retention-days: 90`
（不得低于 90 天，仓库/组织设置也须允许；调整不追溯延长旧产物）。产物不存在、已删除、过期或矩阵不全，
以及 API、权限或下载错误均阻止发布，不静默重建或用其他提交的产物替补。若该 SHA 无可用门禁，维护者须
显式在同一 SHA 手动 dispatch `build.yml` 并确认全绿，再重跑正式资产工作流；重建产物须重新核验，
同版本仍不得覆盖已发布字节。通道 `packages.yml` 仅用于维护者显式指定固定源 ref 的回退，不是常规发布路径。

### 数据格式与来源（初始选择，CI 中可替换）

| 文件 | 格式 | 上游 | 合理性检查 |
|---|---|---|---|
| `gfwlist.txt` | 每行一个域名 | gfwlist/gfwlist（Base64 解码后抽取域名规则） | ≥ 3000 行；必须包含 `google.com` |
| `chnlist.txt` | 每行一个域名 | felixonmars/dnsmasq-china-list `accelerated-domains.china.conf` | ≥ 50000 行；必须包含 `baidu.com` |
| `apple.txt` | 每行一个域名 | 同上 `apple.china.conf` | ≥ 50 行；至少包含一个以 `.apple.com` 结尾的域名。**不准补入 `apple.com` 根域名**：上游只列有国内 CDN 的子域名，chinadns-ng 按后缀匹配，补入根域名会让所有 `*.apple.com` 都改用国内 DNS |
| `chnroute4.txt` | 每行一个 CIDR | APNIC delegated（CN, ipv4），或 misakaio/chnroutes2 | ≥ 3000 行；必须覆盖 `223.5.5.5`、`114.114.114.114`，不得覆盖 `8.8.8.8`、`1.1.1.1` |
| `gfw_static4.txt` | 每行一个 CIDR | Telegram 官方网段（`core.telegram.org/resources/cidr.txt`）＋生成器内置的常见境外公共 DNS：`8.8.8.8` `8.8.4.4` `1.1.1.1` `1.0.0.1` `9.9.9.9` `149.112.112.112` `208.67.222.222` `208.67.220.220`（2026-10-22 加，02「各模式」gfw 一行） | Telegram 来源可以为空；内置的公共 DNS 必须全部在内 |

合理性检查不通过 → CI 失败，不发布。设备会继续使用上一版数据。

**生成器只做格式转换，不增删条目**（唯一例外：`gfw_static4` 中内置的公共 DNS 是有意加入的固定条目，2026-10-22）。合理性检查用来发现上游异常（例如下载到错误页、列表被清空），检查不通过时应当失败，而不是改数据去迎合检查。

**数据来源的再分发**（2026-10-14 确认）：gfwlist 为 LGPL-2.1、dnsmasq-china-list 为 WTFPL，按许可证在 `SOURCES.md` 中注明即可；
APNIC 的 delegated 统计文件是公开发布的注册数据，被大量 chnroute 项目再分发，转换后的 CIDR 列表可以随包分发；
Telegram 公布的网段是事实性的 IP 地址列表，同样可以随包分发。这些数据不受 README 规则 8（不准复制第三方代码）约束。

### `manifest.json`

```json
{
  "schema": 2,
  "generated": "2026-10-15T04:00:00Z",
  "packages": {
    "aether-xray": {
      "current": {
        "version": "26.10.31-r1",
        "assets": {
          "aarch64_generic": {
            "ipk": { "url": "aether-xray_26.10.31-r1_aarch64_generic.ipk", "sha256": "…", "size": 0 },
            "apk": { "url": "aether-xray-26.10.31-r1_aarch64_generic.apk", "sha256": "…", "size": 0 }
          }
        }
      },
      "previous": { "version": "26.7.28-r1", "assets": { } }
    },
    "aether-proxy": { "current": { "version": "0.2.0-r1", "assets": { "all": { "ipk": { }, "apk": { } } } }, "previous": null }
  },
  "data": {
    "chnroute4": { "version": "3f2a…", "url": "chnroute4-3f2a….txt.gz", "sha256": "<gz 文件>", "size": 0, "content_sha256": "<解压后内容>", "lines": 0 }
  }
}
```

- 数据项的 `size`、`sha256` 描述**下载的 .gz 文件**（与其他资产一样在下载时校验）；`content_sha256` 是解压后列表的哈希，用来和本机的数据比较是否变化。
- 软件包：`aether-xray`、`aether-proxy`、`luci-app-aether-proxy`、`luci-i18n-aether-proxy-zh-cn`。
- 资产文件名：ipk 原样（`<名>_<版本>_<架构>.ipk`）；25.12 SDK 输出的 apk 文件名**不带架构**（`<名>-<版本>.apk`），架构相关的 apk 发布时改名为 `<名>-<版本>_<架构>.apk`，否则各目标的同名文件在 Release 里互相覆盖。
  `tools/channel/build.py` 按 SDK 的输出布局 `<目标架构>/<feed>/<文件>` 取架构；架构无关的包每个 SDK 都会再编一份，只取第一份。
- `assets` 的键直接是 OpenWrt 的包架构（设备 `/etc/openwrt_release` 的 `DISTRIB_ARCH`，与 `opkg print-architecture` 一致），`all` 用于架构无关的包。不再需要额外的架构映射表。
- 每个包保留 `current` 与 `previous` 两个版本的资产：回滚时安装 `previous`（opkg/apk 本身不保留旧包）。
- `url` 是相对路径，相对于下载清单所用的那个 `channel_urls` 地址，镜像只需整体镜像目录。
- 设备的 `DISTRIB_ARCH` 不在某个包的 `assets` 中 → 该包对本机不可用（`ARCH_UNSUPPORTED`），提示用户自行从软件源安装。

### 签名

- 使用 OpenWrt 自带的 `usign`（Ed25519）。公钥随 `aether-proxy` 包安装在 `/etc/aether-proxy/keys/`，文件名为密钥指纹。
- 允许同时存在多个公钥（用于轮换），任一公钥验签通过即可。
- 私钥只由仓库所有者持有（D3，2026-10-15 定）：在所有者本机用 `usign -G` 生成；私钥放进发布仓库的 Actions Secret `USIGN_SECRET_KEY`，离线备份放在所有者的密码管理器中；
  **不进任何仓库，也不进笔记库**。公钥提交到 aether-proxy 仓库 `aether-proxy/files/keys/<指纹>`，随包安装。
- 轮换：先发布同时带新旧两个公钥的包，等用户升级后再改用新私钥签名。私钥丢失时同样走这条路（新公钥随包发出）；私钥泄露时还要尽快发布去掉旧公钥的包。
- **验签不通过的清单一律丢弃**，即使是从主地址下载的也一样。正因为有签名，镜像地址才可以不受信任。

### 发布仓库（D3）

发布 CI 与 Release 放在单独的仓库 `leochien0102/aether-proxy-channel`，不放在代码仓库里。理由：

- 设备写死的默认下载地址指向 Release 所在的仓库。代码仓库以后会新开、旧仓库改名归档（仓库规划），发布仓库独立，已装好的设备不受影响；
  Secrets 与 Release 也不必随代码仓库迁移。
- 发布仓库只有 CI 与产物，提交记录干净，Secret 的暴露面小（只有它的 workflow 能读）。

约定：

- 默认 `channel_urls` 为 `https://github.com/leochien0102/aether-proxy-channel/releases/download/channel-stable/`（[05](05-config.md)），镜像地址追加在其后。
- 数据生成器（`tools/data/`）与 `gfw_static4.txt` 仍在 aether-proxy 仓库：发布 CI 每次 checkout aether-proxy 的 `main` 来运行生成器，生成器改动不需要同步两个仓库。
- 发布仓库是公开仓库，只有仓库所有者可以写入。发布（读私钥、签名、上传）只在定时、手动触发与 `main` 上的推送运行；PR 上只跑编译与 golden 检查（拿不到 Secret，也不发布）。
- 发布仓库维护 `aether-xray` 的 Makefile（自己编写，不复制 helloworld 或 openwrt/packages 的文件，README 规则 8），以及要打包的 aether-proxy 提交（一个版本文件）。

### 发布仓库的实现（T7.2，2026-10-16）

- **`aether-xray` 不用 feeds 里的 golang**：OpenWrt 24.10 packages feed 的 Go 是 1.23，Xray 26.x 的 `go.mod` 要求 1.27。
  Makefile 像源码包一样固定一个官方 Go 工具链（`GO_TOOLCHAIN_VERSION` + sha256，linux-amd64），用它交叉编译静态二进制（`CGO_ENABLED=0`、`-trimpath -ldflags "-s -w -buildid="`），
  两个 SDK、所有目标用同一个工具链。目前只支持 `aarch64`、`x86_64`（ARCH→GOARCH 映射写在 Makefile，其他架构直接失败）。本地 24.10.8 SDK 实测：ipk 约 12.8MB，`xray version` 输出正确。
- 仓库内容：`aether-xray/Makefile`、`AETHER_PROXY_REF`（要打包的 aether-proxy 完整提交哈希）、`keys/<指纹>`（与 aether-proxy 中相同的公钥，发布前验签用）、
  `scripts/usign.sh`（从固定提交编译 usign）、`scripts/publish.sh`、三个 workflow：
  - `packages`：`gate`（Makefile 的 Go 版本 ≥ Xray `go.mod` 要求；用该 Xray 版本对 `AETHER_PROXY_REF` 的全部 golden 跑 `xray run -test`，即 `XRAY_CHECK_VERSIONS=<版本> tests/ci/xray.sh`）
    → `build`（`openwrt/gh-action-sdk` 固定提交，2 个 SDK × 2 个目标；检查 4 个包都产出；x86_64 的 xray 实际运行并核对版本）→ `publish`（只在 `main`）。
  - `data`：每天 04:00（北京时间）只发布数据，不编译包；`build.py` 不带 `--packages` 时沿用已发布清单的软件包条目。
  - `xray-bump`：每天检查上游最新版本（含 prerelease），有更新就改 `PKG_VERSION`/`PKG_HASH`（`go.mod` 要求更高时同时改 Go 工具链）并开 PR。
    用 `GITHUB_TOKEN` 开的 PR 不会触发 workflow，所以接着在该分支上 `workflow_dispatch` 一次 `packages`（非 `main` 分支不发布）。
- **`aether-dns` 包定义单源**（M4-20 + C1，2026-11-14）：`aether-dns` 的 ipk/apk 由本仓库的
  `aether-dns/Makefile` 按架构下载 DNS Release 的裸二进制（sha256 钉在 Makefile 里）后打包；
  固件 feed 与通道构建同源。通道不再从 DNS Release 下载/stage ipk/apk，`AETHER_DNS_RELEASE` 与
  `AETHER_DNS_SHA256SUMS` 已删除；DNS 仓库的 Release 只服务人工下载。
  清单仍由 channel 签名，设备只信任签名清单；`aether-dns` 与其它包一样走 `build.py` 的 `current/previous` 滚动。
- **`publish.sh` 的资产规则**：Release 中已有的文件**一律不覆盖**。版本不变时 `build.py` 沿用旧条目（旧的 sha256），而重新编译出的包字节不同，覆盖就会让所有设备校验失败。
  顺序：下载并验签已发布的清单 → 生成数据与清单（`unchanged` 则结束）→ 签名并用 `keys/` 验签 → 上传清单引用而 Release 缺少的文件 → 核对引用的文件都在（GitHub 会改名含特殊字符的文件）
  → 上传 `manifest.json.sig`、`manifest.json` → 删除不再被引用的旧资产。
- **资产文件名**只用 `[A-Za-z0-9._-]`，其他字符换成 `.`（`build.py`）：LuCI 翻译包的版本带 `~`（`26.287.20981~ba764d5`），上传后会被 GitHub 改名。包管理器读包内元数据，文件名不影响安装。设备端同样按此校验清单里的包资产 `url`：只能是单个文件名、只含这些字符、不是 `.`/`..`，否则拒绝（2026-10-27 交叉审查 security F2、复核 6.1）。
- **旧清单重放**（2026-10-27，复核 6.3）：签名清单没有防重放，镜像可以回放已签过的旧清单。接受这个风险：**主更新路径**按版本比较只安装比已装版本**新**的包，回放装不回旧版本；最多让规则数据退回较旧的一版。
  **版本保证的边界**（2026-10-30，D1 定）：分组事务中的其他包、独立组件更新与自动回退使用清单 `previous`，可能安装比更新前更旧的版本。文档不承诺“软件绝不回旧版”；需要更强保证时另立提案，给所有入口加版本门槛并提供可验证的恢复版本策略。单调发布序号记 backlog B22。
- 清单中资产按**包格式**取键（`ipk`/`apk`）。设备端按包管理器选格式：opkg → `ipk`，apk → `apk`。

### S7 探针结论（2026-10-15）

**usign**
- 源码只有 7 个 C 文件，不依赖任何库，`gcc` 一条命令即可编译（不定义 `USE_LIBUBOX` 时自带 base64）。宿主机测试与发布 CI 都从 `git.openwrt.org/project/usign.git` 的固定提交 `c4c72b1b` 编译，与测试路由器固件中的版本一致；
  OpenWrt 24.10 的 `f1f65026` 与它之间只差一个改 CMake 最低版本的提交，签名与验签代码完全相同。不用 signify。
- `usign -V -m <文件> -P <目录>`：从签名中读出签名密钥的指纹，只在目录中找名为 `<16 位小写十六进制指纹>` 的公钥文件（与 `/etc/opkg/keys/` 相同的约定）。
  实测：正确签名 rc=0；篡改内容 rc=1；签名用的公钥不在目录中 rc=1；目录中放多个公钥、换另一把私钥签名仍然通过（轮换可行）。`-q` 只用退出码。

**上游资产**
- Xray：`Xray-linux-<键>.zip` 与 `.zip.dgst`（含 `MD5=`、`SHA1=`、`SHA2-256=`、`SHA2-512=` 行）。arch 键示例：`arm64-v8a`、`64`、`32`、`arm32-v7a`、`arm32-v5/v6`、`mips32le`、`mips32`、`mips64le`、`riscv64`、`loong64`。
  **近期版本几乎都标为 prerelease**（2026-10 时 GitHub 的 latest 仍是 26.3.27），通道按「最新版本含 prerelease」跟踪，见上方「发布通道」。
- chinadns-ng：**未压缩的单个二进制**，命名 `chinadns-ng+wolfssl@<三元组>@<cpu>@fast+lto`（如 `aarch64-linux-musl@generic+v8a`、`x86_64-linux-musl@x86_64`、`mipsel-linux-musl@mips32+soft_float`），
  **没有摘要文件**。（chinadns-ng 后来决定不进通道，此条仅作记录。）

**测试路由器**（aarch64，自建 lede）
- `DISTRIB_ARCH='aarch64_generic'`（与官方 armsr/armv8 SDK 的包架构一致，helloworld 的发布也用它）。
- 有 `usign`、`gunzip`、`sha256sum`，**没有 `unzip`**（印证「CI 解压后改用 gzip」）。
- 空间：`/tmp` 约 1 GB，overlay 剩约 390 MB。
- 试运行输出：`Xray 26.9.30 (Xray, Penetrates Everything.) …`、`ChinaDNS-NG 2025.06.20 be347b5 | …`——版本号都是第二个字段。

## 设备端流程

### 下载（所有更新共用）

1. 依次尝试 `channel_urls`。每个地址：Xray 正在运行时先经代理（`-x http://127.0.0.1:31081`），失败再直连。例外：初始 HTTP(S) URL 的主机精确为 `localhost`（不区分大小写）、标准十进制四段 `127.0.0.0/8`（每段 0–255、无多余前导零）或 `[::1]`，且无 userinfo、端口省略或为 1–65535 时，只走一次直连，失败不重复尝试。域名后缀、路径伪装、其他 IP 写法及一般 LAN 不享受此例外。清单、签名和资产共用此规则。
   仅上述精确回环初始 URL 显式使用空代理 `-x ''`，不继承环境代理，也不设置全局 `--noproxy '*'`；非回环维持原有 curl 参数和环境代理兼容行为。资产每条路由最多下载一次，代理传输失败或返回错误大小 / 哈希时仍可直连兜底。重定向沿用初始 URL 选定的路由策略，不重新按跳转地址判定回环；初始与跳转协议仍限 HTTP(S)，跳转次数、超时、大小限制、验签与哈希校验不变。
2. 下载 `manifest.json` 和 `.sig` 到 `/tmp/aether-proxy-dl/`，用 `usign -V -m manifest.json -P /etc/aether-proxy/keys` 验签。
3. 按需下载资产，校验 `size` 和 `sha256`，任一不符就删除临时文件，先按上述规则尝试剩余路由，再换下一个地址。
4. 空间预检：下载前 `/tmp` 可用空间 ≥ `size + 1MB`，不足 → `NO_SPACE`，不下载。软件包安装所需的 overlay 空间由包管理器自己检查，它报空间不足时同样记 `NO_SPACE`。
5. 清单 `schema` 不是 2，或 JSON 解析失败 → 视同验签失败，换下一个地址。

### 检查（`aether-proxy update check`，T7.3）

客户端只使用正式通道 `channel-stable`（或 `update.channel_urls` 配置的正式通道镜像）。
检查、安装、回滚和规则数据更新共用这条通道。预发布 Release 不进入通道，只能手动下载和安装。

下载并验签清单后，对比本机状态，结果原子写入 `/var/run/aether-proxy/updates.json`，`status` 的 `updates_available` 直接取它（没有该文件时为 `null`）：

```json
{
  "checked": 1760400000,
  "url": "<实际取到清单的 channel_urls 地址>",
  "arch": "aarch64_generic", "pm": "opkg",
  "packages": {
    "aether-xray": { "installed": "26.9.30-r1", "available": "26.10.31-r1", "newer": true },
    "aether-proxy": { "installed": "0.1.0-r1", "available": "0.2.0-r1", "newer": true }
  },
  "data": { "chnroute4": { "changed": true, "sha256": "<清单的 content_sha256>" }, "gfwlist": { "changed": false, "sha256": "…" } }
}
```

- `data.<名称>.sha256`（2026-10-21 加，r9 窗口）：检查时清单中该项的 `content_sha256`。`data status` 用它**现场**判断是否有更新（见 10「`data status`」），
  不再只看检查时算好的 `changed`——那个值在 `update data` 写入新数据后不会变，r9 窗口中刚更新完的数据项仍显示「有更新」。`changed` 照旧保留，供旧版本读取。
- `packages.<包>.asset`：本机架构与包管理器对应的资产文件名，包对本机不可用时为 `null`。
- `packages.<包>.previous`：清单中 `previous` 对本机可用时为它的版本，否则为 `null`（2026-10-16 加，T8.9b；更新页据此显示回滚按钮）。
- `channel_urls` 为空 → `CONFIG_INVALID`（退出码 2）。至少一个地址返回了清单但都没通过验签 → `MANIFEST_BAD_SIGNATURE`（退出码 4）；所有地址都连不上 → `UPDATE_FETCH_FAILED`（退出码 1）。
  两种失败分开报，LuCI 才能分别提示「连不上发布通道」与「签名校验失败」。
- `pm`：有 `apk` 命令为 `apk`，否则有 `opkg` 为 `opkg`。「有命令」指在 `PATH` 的各目录中找到可执行文件（`PATH` 为空时用 `/usr/sbin:/usr/bin:/sbin:/bin`）；指定 `--bin-dir` 时只看该目录。OpenWrt 的 opkg 在 `/bin/opkg`（2026-10-19 真机发现：之前只检查了相对路径，检查更新完全不可用，backlog B10）。`installed` 取自包管理器（`opkg status <包>` 的 `Version:`、`apk list -I <包>`）；没装为 `null`。
- 版本比较：先按 `-r` 前的上游版本逐段比较数字，相同再比 `r` 后的数字（`26.10.10-r1` > `26.9.30-r5`）。release 后缀写成 `-rN` 或 `-N` 都认（不同固件与 SDK 两种都有：2026-10-19 H28K 上 ssr-plus 的 xray-core 为 `26.9.30-5`，之前被当成上游版本的一部分、release 记为 0，于是当时通道的 `26.9.30-r1` 被误判为更新，backlog B10）。
- 包对本机架构不可用 → `available` 照常填、`newer: false`，记 `ARCH_UNSUPPORTED`。
- 有包 `newer: true` 时记 `UPDATE_AVAILABLE`（每个包、每个新版本只记一次）。
- **缓存过期**（2026-10-20 定，backlog B14 第 1 条）：`updates.json` 的 `installed` 是检查那一刻的。之后若有人用包管理器直接装、删包（opkg/apk 命令、LuCI 软件包页面），它就不再可信——
  r8 窗口中缓存写于装着 r5 时，装回 r8 后更新页仍显示「已安装 r5」并给出「立即更新」到 r6 的按钮，点了会降级。
  判断：包管理器数据库（`pm` 为 `opkg` 时 `/usr/lib/opkg/status`，`apk` 时 `/lib/apk/db/installed`）的修改时间**晚于** `checked` → 过期。
  只做一次 `stat`，不运行包管理器（`status` 每次刷新都要读它）。数据库文件不存在或读不到修改时间 → 不算过期（无从判断时不隐藏）。任何包的变动都会让它过期（宁可多检查一次）。
  过期的效果：`status` 的 `updates_available` 为 `null`、不产生 `UPDATE_AVAILABLE` 提示（LuCI 因此显示「尚未检查」、不给安装与回滚按钮）；`xray_auto=auto` 不据此自动安装。
  不删除文件，下一次 `update check`（每天的调度或用户点「检查更新」）照常覆盖。`update package` 装完会重新检查并写 `updates.json`（T7.4），它写入的 `checked` 晚于这次安装，不会被判为过期。
  `data status` 只用其中的 `data` 部分，与软件包无关，不受影响。判断写成一个函数，`status` 与 daemon 的自动安装共用。

### 软件包安装（`aether-proxy update package <包> [--previous]`，T7.4）

1. 下载并验签清单；取本机架构与包管理器对应的资产（`--previous` 时取 `previous`），按清单校验 `size` 与 `sha256`。
2. 记下当前已装版本（用于回滚判断）。 后端有签名回退资产时，先下载并校验该包，失败则不安装后端。回退前再次核对大小和 SHA-256，不依赖届时的网络。紧邻后端安装前，快照 procd 中具名 daemon 的真实存活 PID、`/proc/<PID>/stat` 的 starttime、命令行、服务状态、探测和安装前的手动停止标记；命令行前后复读 starttime 防 PID 复用。procd 注册消失时仍定点复核快照中的旧 PID/starttime，不能把“取消注册”当成“旧进程已退出”。不枚举 `/proc`，实例判断不读取 `/proc/net`。
3. 开始安装前记 `UPDATE_STARTED {package, version}`（下载与校验失败不记）；每个包独立记录，包括 companions 与引擎前置 aether-dns。安装：opkg 用 `opkg install <文件>`；apk 用 `apk add --allow-untrusted <文件>`。**只在第 1 步的验签与哈希都通过之后**才这样调用——
   完整性由我们的签名清单保证，`--allow-untrusted` 只是跳过 apk 对 SDK 临时构建密钥的签名检查。
4. 安装后检查（失败 → 安装清单中的 `previous` 资产回滚，记 ERR `UPDATE_ROLLED_BACK`）：
   - `aether-xray`：服务在运行时向 daemon 发 SIGUSR2（只重启 Xray，04「信号一览」；经 procd：`ubus call service signal '{"name":"aether-proxy","signal":12}'`，`signal` 必须是整数，不带 `instance`），之后 60 秒内 `state.json` 的 `last_probe` 出现一次晚于安装时刻的成功；更新前就不健康（`state` 不是 `running`）时，只检查 TPROXY 端口在 5 秒内进入监听。服务未运行时只检查 `/usr/bin/aether-xray version` 输出的版本等于清单版本的上游部分。
   - `aether-proxy`：opkg/apk 同策，先核对安装返回码与包管理器中的**精确目标版本**，再判断实例是否生效。新 PID/starttime 配合晚于旧实例的 `started_at` 和成功探测（`last_probe.at >= started_at` 且晚于旧探测）才算新鲜健康；包钩子已完成健康切换时不再 restart，也不要求采到 stop 事件。新实例仍在启动时有界轮询；没有实例先短暂观察，再按需 start。新实例失败或旧实例有更新的失败探测证据时，最多一次受控恢复，再验证；观察与恢复后的轮询共用原 120 秒窗口，启动观察最多占一半，init 命令仍独立保留 90 秒安全超时。禁用、手动停止、原停止/错误状态或缺失状态不主动启动，只运行配置检查。停止意图使用安装前快照，不能因包卸载 stop 临时写入 `stopped-by-user` 而跳过新实例启动验证或阻止原运行服务在无 PID 时按需 start。受控恢复返回失败/超时后仍重新采样；还要定点检查原健康旧 PID 是否存活，避免随后回滚误伤。
   - **健康旧实例未切换通常是保护性失败，不是回滚条件**：仅在上文 1.3.6-r1 正向受控激活条件全部满足时允许一次健康实例 restart；不满足或受控激活后仍未验证时，不追加 restart、不回滚、不安装 companions、不继续 bridge 链。沿用 `UPDATE_VERIFY_FAILED`，退出 1，只有确定健康同实例且未执行运行时恢复、未回滚时，`detail` 才以 `INSTANCE_UNCHANGED:` 开头。未知采样、新实例健康但新鲜性不足、已尝试恢复或已经回滚时使用 `INSTANCE_UNCONFIRMED:` 或准确的普通失败信息，绝不冒称“未切换且未干预”。诊断只白名单提取前后 PID/starttime、状态名、探测 ok、安装前/目标/实际版本与 rc；禁止把完整 state（可能包含敏感信息和大对象）写进日志或 detail；版本已匹配也只表示文件已安装，不能冒充运行实例已生效。采样不确定、PID 复用竞态或新进程仍读到旧健康状态时同样保守失败，不以不确定性为由破坏健康实例。秒级状态时间戳无法证明新鲜时也采用此策略。
   - luci 包：不做检查（页面文件在下次加载时生效）。
   - **回滚之后要让旧版生效**（2026-10-20 T7.7）：后端写回前再次检查实例，若旧实例已恢复健康则放弃回滚。回退后先核对精确安装版本，再复用上述实例判断；回退包钩子已完成健康切换时不重复 restart，原停止/禁用状态仍只校验配置。失败时 detail 明示包已回退但服务恢复失败。引擎前置事务的失败收尾也不能绕过健康实例保护；`INSTANCE_UNCHANGED:` 与保护性 `INSTANCE_UNCONFIRMED:` 时都不回退引擎、不额外激活服务，保留实际 prerequisite 结果。`aether-xray` 保持原策略：更新前 `running`、`degraded` 或 `starting` 时发一次 SIGUSR2，不追加检查；结果仍为 `UPDATE_VERIFY_FAILED`（`rolled_back: true`），信号失败记 `CMD_FAILED`。内部降级恢复与 bridge 各步复用同一后端判断；不新增应用 `--previous` 入口，也不接管用户在外部运行的 opkg/apk。
5. 安装并校验通过后才记 `UPDATE_INSTALLED {package, version}`（严格保留这两个字段的旧事件契约），日志页显示「已完成更新」。后端以实例新鲜健康或原停止状态下配置检查通过为准，不再要求必须发生一次重启。

兼容：0.7.0 及更早的日志页不认识 `UPDATE_STARTED`，会显示原始 `code {json}`，属于可接受过渡；前后端一起升级完成后不会出现。仍保持下文「更新一起更新」的先后端、后页面顺序。

~~**回滚一起回滚**~~（2026-10-22 定，r11 窗口；**2026-10-23 随「取消三包手动回滚」废止**，见下文，保留原文备查）：只回滚 `aether-proxy` 而页面（`luci-app-aether-proxy`）仍是新版时，新页面用到的新接口（`probe_sites`、`node_use`、`node_parse` 等）在旧后端上一律 `USAGE`，
页面长期处于半坏状态（r11 窗口 R7 回滚期间实际看到「站点列表读取失败（USAGE）」）。所以：
- `update package aether-proxy --previous` 与 `update package luci-app-aether-proxy --previous` 都回滚**同一组三个包**：`aether-proxy`、`luci-app-aether-proxy`、`luci-i18n-aether-proxy-zh-cn`。
- 顺序：先 `aether-proxy`，照上面第 3、4 步安装并检查；**检查通过之后**才依次安装两个 luci 包的 `previous` 资产（不做检查，同上）。`aether-proxy` 检查失败而恢复原版时，luci 包不动——页面与后端始终同一版。
- 某个 luci 包本机没装、或清单中没有它对本机可用的 `previous` → 跳过它；某个 luci 包安装失败 → 记 `CMD_FAILED`，不再回滚已装好的 `aether-proxy`（旧后端配新页面会报 `USAGE`，但服务本身正常），在结果中如实报告。
- 有 luci 包失败（安装、下载或校验）时：整体退出码 1，`code`/`detail` 取第一个失败的；其余 luci 包照常各自处理；已检查通过的 `aether-proxy` 不回退（2026-10-22 T9.16 复核定）。
  从 `luci-app-aether-proxy` 发起时，结果的 `package`、`from`、`to` 仍描述 `aether-proxy` 这一主事务，两个 luci 包写在 `companions` 里。
- 结果在原有字段之外加 `companions: { "<包>": "rolled_back" | "skipped" | "failed", … }`；`update package luci-i18n-aether-proxy-zh-cn --previous` 与 `aether-xray` 的回滚不变（只回滚自己）。
- 正向的安装（不带 `--previous`）不变：新后端配旧页面时，旧页面只调用旧接口，能正常工作。

**取消三包手动回滚**（2026-10-23 仓库所有者定，r13 窗口）：r13 R7 实测，用过新配置项（`udp://` 可信 DNS、`wan`、设备覆盖模式、`config sub`）后回滚到 r5，旧版读不懂配置、检查失败、自动恢复，期间服务停止；手动回滚也只能回到通道里的上一版、不能选版本。所以：
- `update package <包> --previous` **只接受 `aether-xray`**；`aether-proxy`、`luci-app-aether-proxy`、`luci-i18n-aether-proxy-zh-cn` 带 `--previous` → `USAGE`（退出码 2）。三包一起回滚的逻辑与结果中的 `companions` 删除。
- **保留**：安装后检查失败时的自动恢复（上面第 4 步）——恢复到的版本不低于原来装的版本，配置兼容；保留 `aether-xray` 的手动回滚（新版 Xray 偶有运行时问题，回滚它不涉及我们的配置格式）。
- `updates.json` 的 `packages.<包>.previous` 照旧写出（页面只对 `aether-xray` 显示回滚按钮）。
- 需要别的版本时：从发布页下载对应版本的三个包，在 LuCI 的「软件包」页面上传安装或 `opkg install`；降级前注意新版本的设置旧版本可能不认识，必要时先恢复默认配置（用户文档第 6 节、更新页说明）。

**更新一起更新**（2026-10-25 定，仓库所有者；backlog B17）：0.3.0-r1 发布后在更新页逐个点「立即更新」，仓库所有者担心先更新的一个与另一个不匹配，最坏时页面坏掉、无法再更新另一个。所以正向更新也按组处理（与上面已废止的「回滚一起回滚」同一结构，方向相反）：
- 组：`aether-proxy`、`luci-app-aether-proxy`、`luci-i18n-aether-proxy-zh-cn`。`update package aether-proxy` 与 `update package luci-app-aether-proxy`（不带 `--previous`）都处理**整组**，主事务是 `aether-proxy`；`update package luci-i18n-aether-proxy-zh-cn` 与 `aether-xray` 只装自己。
- 顺序：先 `aether-proxy`——清单里它比已装的新时，照上面第 1–4 步安装并检查；不比已装的新（只有页面改了）就跳过它。**`aether-proxy` 装好且检查通过（或被跳过）之后**，才依次安装两个 luci 包的 `current` 资产（不做检查，同上）。`aether-proxy` 检查失败而自动恢复原版时，luci 包不动——页面与后端始终同一版。
  先后端、后页面的理由：新后端必须继续服务上一个正式版的页面（下面「更新接口」），反过来不保证。
- luci 包本机没装、清单里没有它对本机可用的 `current`、或 `current` 不比已装的新（08「版本比较」）→ 跳过它；某个 luci 包下载、校验或安装失败 → 记 `CMD_FAILED`，不回退已装好的 `aether-proxy`，其余 luci 包照常处理；整体退出码 1，`code`/`detail` 取第一个失败的。
- 结果：`package`、`from`、`to`、`rolled_back` 等原有字段仍描述 `aether-proxy` 主事务（被跳过时 `from` = `to` = 已装版本）；新增 `companions: { "<包>": "installed" | "skipped" | "failed", … }`。旧页面不认识 `companions`，照旧只显示主事务——这是下面「更新接口」允许的「只加字段」。
- 组里没有一个包需要更新时，结果与现在「已是最新」相同（退出码 0）。
- 清单里没有本机可用的 `aether-proxy` `current` 资产（`ARCH_UNSUPPORTED`）时整组拒绝、页面包也不装，`companions` 全为 `skipped`：不在后端未知的情况下改页面（2026-10-25 T9.38 复核定，原为实现中的 TODO(design)）。

**DNS 引擎前置事务**（M4-03b，0.7.0 实现，触发规则以
[engine-dependency-20261109 §4.3–§4.6](design/engine-dependency-20261109.md) 为准）：

- **先确定本次 backend 目标，再判断是否触发**：桥接分支取 `plan.next.version`，普通组更新取所选 backend
  资产的版本。只有 `version_cmp(target, PREREQ_ENGINE_FROM_VERSION) >= 0` 才进入事务；
  `PREREQ_ENGINE_FROM_VERSION = '1.0.0'`。不能拿桥接链的最终 `current` 版本代替本次桥接步。
  低于门槛的更新完全保持原流程：不解析引擎、不执行 `-V`、不查询前置包元数据、不安装引擎，
  结果不含 `prerequisite`。原因是 0.7.x 仍依赖 `chinadns-ng`，其生产清单不必含 `aether-dns`。
- 触发后，在任何 backend（含桥接步）安装之前判断 `skip = run_ok && pkg_ok`：
  `run_ok` 复用 daemon 的引擎解析顺序及按引擎版本下限（未知自定义引擎无下限）；
  `pkg_ok` 依据已装包元数据的 `Provides: dns-engine`，不能用版本够新代替。
  opkg 同次 `status` 读取版本和 Provides；apk 无法可靠取得 Provides，按未知、不满足处理（25.x 未验证）。
- 双条件不满足时，只从签名清单 `packages['aether-dns'].current` 读取前置资产，不把它加入更新页主列表。
  首装按 size/sha256 校验后安装并校验版本；后续 backend 失败时卸载本次新增的引擎。
  替换已有引擎前，必须取得清单 `previous` 中与已装版本及 `-rN` 精确一致、架构/包格式匹配且校验通过的恢复资产；
  新包安装及恢复都使用 opkg `--force-downgrade`（例如 `2026.11.04-1` → `1.0.0-r1` 是降级）。
  apk 保持 `add --allow-untrusted <本地资产>`，不加 `--allow-downgrade`：25.12.5 SDK 的 apk-tools 3.0.5
  中 `app_add.c:add_main()` 对本地包调用 `apk_dep_from_pkg()`，`package.c` 将其固定为
  `APK_DEPMASK_CHECKSUM` 精确依赖，允许替换成较旧资产；`add` 没有 `--allow-downgrade` 选项。
  源码依据：上游 apk-tools `v3.0.5` 的 `src/app_add.c`、`src/package.c`（SDK 版本见 `spikes/S5/README.md`）。
  失败时回装精确资产并校验原版本，**不卸载**原有引擎。页面包失败不撤销已验证 backend 所需的引擎。
- 没有可自动安装来源、已装状态无法确定或无法取得精确恢复资产时，返回
  `{ ok:false, code:'PREREQ_MANUAL_REQUIRED' }`，退出码 1；在任何安装之前拒绝，
  `detail` 提示先备份二进制和包安装元数据、验证精确恢复路径，再人工迁移。
- 产生事务时，成功或失败的安装结果都新增
  `prerequisite: { package: 'aether-dns', version, action }`。
  `action` 为 `installed | skipped | rolled_back | manual_required`；`version` 为已安装、跳过时保留、
  回滚后恢复的版本（首装撤销后为 null），人工处理时为原库存版本或 null。
  下载/校验等安装前失败沿用原失败码；因 action 没有 failed/not_started，暂用 `manual_required` 表示前置未完成，
  不把它误报为已安装。只有实际恢复成功才用 `rolled_back`；恢复失败的 `detail` 明确说明。
- 双条件满足则前置 `skipped`；若 backend 目标和已装相同、组内也无其它安装，返回
  `UPDATE_UP_TO_DATE`（`ok:true`，退出码 0），不安装、不重启、不写 `UPDATE_INSTALLED`。
  失败后重试只补缺的步骤；此前已回滚卸载的首装引擎仍属缺失步骤。
  引擎实际安装前记 `UPDATE_STARTED`，校验成功沿用 `UPDATE_INSTALLED`，不改变事件字段；`--previous` 的适用范围不变。

**更新接口（固定）**（2026-10-25 定，backlog B17）：页面与 rpcd 插件都在 `luci-app-aether-proxy` 里，只有它们调用的命令行属于 `aether-proxy`。为保证「先更新了后端，旧页面仍能把自己更新掉」，下面这些对**上一个正式版**的页面与插件保持兼容：以后的后端**只能加字段、加可选参数，不能删除、改名或改变含义**。
- 命令：`aether-proxy status`（JSON）、`aether-proxy job start update check`、`aether-proxy job start update package <包>`、`aether-proxy job status <id>`，以及它们的退出码含义。
- `status` 中更新页用到的字段：`components`、`updates_available` 及其下的 `checked`、`arch`、`packages.<包>.installed` / `available` / `previous` / `newer`；失败时的 `ok: false`、`code`。
- 作业：`job start` 成功时输出 `{ "job": <id> }`（不带 `ok`），失败时带 `ok: false`、`code`；`job status` 成功时输出**平铺**的作业记录，其中 `state`（`running` / `ok` / `failed`）、`code`、`error`、`result`；`update package` 结果（即 `result`）的 `ok`、`package`、`code`、`detail`、`from`、`to`、`rolled_back`；`update check` 结果的 `packages`。
  成功时不带 `ok` 的写法也是接口的一部分：上一正式版的页面按 `ok !== false` 判断成功（2026-10-25 T9.39 复核按实际输出更正，原写「`ok`」「`job` 对象」有误）。
- 检查办法：发布正式版时，把**这一版**的 `luci-app-aether-proxy` 中更新页用到的文件（`view/aether-proxy/updates.js`、`aether-proxy/model/updates.js`、`aether-proxy/common.js` 的作业部分所在文件、rpcd 插件 `aetherproxy.uc` 与 ACL）冻结到 `tests/compat/fixtures/<版本>/`（不放 `tests/fixtures/`：那里每个子目录都是渲染夹具，2026-10-25 T9.39 开工时发现），替换上一版的冻结件；兼容测试用冻结的旧插件调用当前命令行、用冻结的旧模型解析当前输出，走一遍「读状态 → 检查更新 → 更新 `luci-app-aether-proxy`」。CI 的检出不带标签，所以不在运行时从标签取旧文件。
- 确实要改这些接口时，先在设计里写明迁移办法（例如新旧两种输出并存一个版本），再改。

更新 `aether-proxy` 自身时，执行更新的是作业进程：ucode 在启动时就加载完了全部模块，安装过程中替换磁盘上的文件不影响它跑完。
不提供「手动上传二进制」：没有通道时，用户可以在 LuCI 的软件包页面或 `opkg install` 直接安装软件源里的包。

### 数据更新（`aether-proxy update data`）

> 包内基线（`/usr/share/aether-proxy/data/`）必须包含全部 5 个数据文件，内容可以为空（例如 `gfw_static4.txt`），但文件必须存在。下载的数据中只要有一行不符合 [05](05-config.md)「列表文件的解析规则」，就拒绝本次更新、保留旧数据（记 `UPDATE_VERIFY_FAILED`）。

1. 下载清单，对比本地各数据项的 `sha256`（`/etc/aether-proxy/data/*.sha256`）。没有变化就结束。
2. 下载变化的数据项，校验 `sha256`，解压后再做一次设备端合理性检查（行数 ≥ 清单中 `lines` 的 90%）。
3. 写入 `/etc/aether-proxy/data/<名称>.txt.tmp` → `mv` 为正式文件，同时更新 `.sha256`。
4. 应用：服务在运行时执行一次 reload（`/etc/init.d/aether-proxy reload`），**不另写一套应用逻辑**（2026-10-15 改）。
   增量重载会按产物哈希判断（04「重载」）：`chnroute4`、`gfw_static4` 写在 nft 产物里 → 整表原子替换（先导出动态集合，不中断流量）；
   `gfwlist`、`chnlist`、`apple` 由 `chinadns.conf` 按路径引用、其内容已计入哈希 → 重启 chinadns-ng 并 HUP dnsmasq。
**本机数据的哈希**（2026-10-16 定，T8.8）：`/etc/aether-proxy/data/<名称>.sha256` 存在就用它，否则用包内基线文件的 sha256。`update check` 判断 `changed`、
`update data` 判断是否要下载、`data status` 显示版本，**三处用同一个函数**（之前 `update check` 在没有 `.sha256` 时一律判为有变化，刚装好的设备会永远提示数据可更新）。

5. 读取数据的顺序：`/etc/aether-proxy/data/` 中存在就用它，否则使用包内的 `/usr/share/aether-proxy/data/` 基线。

清单本身取不到或验签失败时，`update data` 与 `update check` 用同样的结果码和退出码（`UPDATE_FETCH_FAILED` 退出 1、`MANIFEST_BAD_SIGNATURE` 退出 4）。清单中本版本不认识的数据项（以后的通道新增的）直接忽略，不算失败。

flash 写入量：数据只在内容变化时写，按每天最多一次计，每次约 1–2MB，可以接受。

### 调度

daemon 内部计时，不修改 crontab：

- 数据：每天 `data_hour:data_minute`。
- 软件包：每天检查一次新版本（`update check`），结果写 `updates.json`，由 LuCI 显示；`xray_auto=auto` 时对 `aether-xray` 直接发起安装作业。`aether-proxy` 自身只提示。
- 所有更新都以作业方式执行（[10](10-cli-luci.md)），同一时间只运行一个更新作业。

细节（2026-10-16 定，T7.6）：

- **时间点**：每天本地时间 `data_hour:data_minute`（`data_minute` 为空按 30；本地时间取 ucode `localtime()`，即设备的 `/etc/TZ`）。
  「最近一次时间点」= 不晚于现在的最近一个 `hh:mm`。数据更新与软件包检查用同一个时间点（`data_minute` 已在安装时随机，各设备的请求本来就错开）。
- **到期**：某项（`data`、`check`）的 `last_attempt` 早于最近一次时间点 → 到期。没有记录时以 daemon 启动时刻代替 `last_attempt`（与订阅一致）：
  刚安装或记录丢失时不会在启动时立即执行，等下一个时间点。关机错过时间点的设备，开机后（daemon 进入 `running`/`degraded`）补做一次，每天最多一次。
- **顺序**：同一分钟只发起一个更新作业；`data` 先于 `check`（`data_auto=0` 时跳过 `data`）。两者共用更新锁，`data` 作业未结束时发起 `check` 得到退出码 3，下一分钟再试，自然先后执行。
- **记录**：`/etc/aether-proxy/state/update-schedule.json`：`{ "data": { "last_attempt": <秒> }, "check": { "last_attempt": <秒> }, "auto_install": { "version": "<版本>", "at": <秒> } }`。
  `job start` 退出码 3 时不记录（下一分钟再试）；其他结果（含失败）都记录 `last_attempt`，避免每分钟重试。每天最多写几次 flash。文件损坏或字段格式不对按「没有记录」处理，损坏只记一次 `FS_FAILED`。
- **`xray_auto=auto`**：每分钟检查 `updates.json`：`packages["aether-xray"].newer == true` 且 `asset` 不为空，且 `auto_install.version` 不等于该 `available` 版本 →
  发起 `job start update package aether-xray`，成功发起后记录 `auto_install`。**同一个版本只自动安装一次**：安装后检查失败会回滚（T7.4），不会每分钟重装；下一个新版本再试。
  只在状态为 `running` 时发起（`degraded` 时健康检测本身不可信，不做无人值守的升级）。
- `xray_auto` 为 `off`/`notify` 时设备端行为相同：照常每天 `check`、写 `updates.json`；`off` 只影响 LuCI 是否提示 `aether-xray` 的新版本。`aether-proxy` 自身永远只提示。
- daemon 不在 `running`/`degraded` 时不发起任何更新作业；reload 后按新的配置快照计算（改了 `data_hour` 等立即生效）。
- 与订阅调度共用同一个 60 秒定时器（[06](06-nodes-subscription.md)「调度」）：订阅锁与更新锁互不影响，同一分钟可以各发起一个。

## 首次安装引导

新包由包管理器通过 `aether-xray` 依赖安装 Xray；旧版安装、手工复制文件或组件被删除时仍可能缺失 Xray。chinadns-ng 仍须另装。组件缺失时（`COMPONENT_MISSING`），LuCI 首页提示：

1. Xray：「从发布通道安装 `aether-xray`」（`update package aether-xray`，会依次尝试 `channel_urls` 中的镜像地址）；也可以在软件包页面从软件源安装。
2. chinadns-ng：从软件源安装，或从发布页手工下载通道打包的 `chinadns-ng`（只有 `aarch64_generic`、`x86_64`）；设备不会替用户安装或更新它。显示本机的 `DISTRIB_ARCH`，方便用户找到对应的包。
