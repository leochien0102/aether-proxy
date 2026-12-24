# 10 命令行、rpcd 与 LuCI

## 产品显示名

高级页「界面设置」仅有「产品名称」一项，写入独立 `aetherproxy_ui.main.display_name`；沿用原生保存、应用、撤销。空值恢复默认 i18n；非空使用去首尾空白后的纯文本，最多 24 个 Unicode 码点，不加后缀。中文、英文、数字、空格、Emoji 均可，禁止控制字符、非法 Unicode、双向文本控制、尖括号与 `&`。前后端分别校验，服务端拒绝非法配置的显示值并回退默认名称，不改写用户配置。

- 表单以 `Map.chain('aetherproxy_ui')` 和选项的 `uciconfig` 隔离存储，ACL 只增加该文件的 read/write，没有文件系统执行或通配授权。只改名称不会改动 `aetherproxy`，因此不会触发代理启停或重载。若同次应用还包括真实代理配置变更，那些变更仍按原有流程生效。
- 包内 `aether-proxy-ui` 是只有触发器、没有常驻实例的独立 procd 服务，只订阅 `aetherproxy_ui`。配置应用经 `reload_config` 的 `config.change` 调用 `reload_service()`；仅保存的 rpcd session delta 不可见。开机、首次固件启动及包 postinst 同步已提交名称，升级保留独立 conffile。
- 构建时从原始菜单生成包内只读模板；同步器只原子替换本包 `/usr/share/luci/menu.d/luci-app-aether-proxy.json` 的产品标题，其他节点、路径、动作和 ACL 不变。内容未变不写；替换改变 inode，真实 SDK dispatcher 的 inode/mtime/size 文件列表缓存键自然失效，无需手清缓存。生成或改名失败保留原有有效入口。
- 自定义菜单标题仅在生成的标题键前加 U+2060 WORD JOINER，避免四主题再次翻译 `System`、`Network`、`Aether Proxy` 等撞名；标记不进入 UCI、概览标题、提示或浏览器标题。空值使用无标记的默认菜单标题，恢复翻译。名称不会作为格式串；相关提示先翻译带占位符的模板，再一次性替换参数。
- 插件公共层监听 document 的 `uci-applied`，调用原生 `ui.menu.flushCache()` 清掉浏览器持久菜单，随后 LuCI 的普通刷新会重新请求菜单；其他页面不需要加载插件视图即可显示服务端生成的菜单。不能只改当前页 DOM。名称读取复用 `ui.menu.load()` 与主题共享的现有 promise 和 `scrubMenu` 处理后的菜单树，不新增整棵菜单请求、定时器或独立五秒等待；UCI 与菜单并行读取，不从含待应用变更的浏览器 UCI 缓存推断名称。读取失败降级默认名。概览标题按文本节点渲染，浏览器标题只追加一次名称，不猜测或改写任何已有片段，因此兼容 Proton 的「页面 | 主机 | LuCI」顺序，也不误改名为 Aether Proxy 的主机。

常规快测不需要 SDK、实包参考目录或任何外部绝对路径，独立 clone 按现有宿主机测试引导准备后即可执行 `bash tests/luci/run.sh`。常规测试编译实际 `sync.uc` 并保留 `./name.uc` 相对导入执行临时安装树，覆盖 Unicode（含 Emoji/非法 UTF-8）、原子替换与幂等、失败保护、UI-only 保存/清空、仅 apply 清理持久缓存及下一页面重读。无 SDK 的模拟测试保留菜单 promise 复用、撞译名文本边界、Map 权限/保存异常，以及 checkbox 的 raw `value='1'` 与真实勾选态不一致的回归；未设置或为 `0` 的关闭/只读项不阻塞名称保存，未知能力仍拒绝新开启。RPC 测试精确约束两个 UCI grant，postinst 中 UI hook 的 enable/start 与 rpcd reload 分别重定向到独立 mock，保留离线、失败、缺失 rpcd 和未知宿主路径拒绝等断言，绝不执行宿主 hook。

真实 SDK 的 8 个专项测试已独立放到非自动发现的 `tests/luci/product-name-sdk.cjs`，不加入常规门禁，也不新增 skip。显式执行方式：

```sh
AP_LUCI_SDK_RESOURCES="<含 form.js、ui.js、validation.js 的只读 SDK 资源目录>" \
AP_LUCI_THEME_RESOURCES="<含四个 menu-*.js 的实包资源目录>" \
node --test tests/luci/product-name-sdk.cjs
```

专项包含 3 个原生 Flag / Checkbox / Validator 场景、1 个原生菜单 promise / scrubMenu / 持久缓存场景，以及 bootstrap/design/proton2025/argon-plus 四个实际菜单脚本场景。仅该专项需要明确提供两个环境变量；缺环境或参考文件时报错，不自动探测外部路径、不静默跳过。常规快测及显式专项均不替代完整 SDK 构建、浏览器交互、开机/升级和设备服务 PID 验收。

## 更新页同标签任务恢复（T16.152）

更新页仅在当前标签的 `sessionStorage` 键 `aether-proxy.updates.task` 保存一个任务：ID、类型、包名、开始时间（毫秒）和四个受管包的已装 / 可用 / 上一版摘要。摘要每个版本最多 128 字符；恢复记录最多 4096 字符、最长 620 秒，拒绝非法 ID、类型、包名、未来时间和损坏记录。不会保存通道 URL、资产地址、路径、凭据或后端诊断；存储不可用时降级为当前页跟踪，不能保证离页恢复。

离开后再进入先显示上一次版本摘要并标为仅供参考，恢复期间禁用检查、安装与回滚；仅按保存 ID 调用已有 `job_status`，不重发 `job_start`、安装或回滚。累计耗时从原开始时间计算，实际状态返回后以作业的 `started` 秒值校准。BUSY 先保存待识别任务，再以 `kind` / `argv` 附着真实类型，不能把正在安装、回滚或更新规则数据的任务误报成检查。SPA 移除根节点或真正卸载时停止该页进度计时和后续作业轮询；在途回复不得改写离开的页面或新一轮渲染，后端任务不被取消。接受作业 ID 的回复即使晚于离页也尽量保存，但不得覆盖另一任务记录。

完成或明确的跟踪失败后清理本任务记录，读取 `status` 刷新库存而不重建策略表单；刷新失败保留旧版本、隐藏旧安装 / 回滚入口，只允许手动检查恢复。过期或损坏记录直接清除，走正常首屏状态读取。正常桥接安装仍保留既有自动检查下一步；该检查有自己的可恢复任务 ID。恢复到已完成的桥接安装则只刷新状态并提示刷新页面，不自动发起新的检查或下一步安装。

已核对源码链路：rpcd `aetherproxy.uc` 原样转发 CLI JSON；`cmd/job.uc` 的 status 直接输出作业对象，不是 `{ job: {...} }` 包装；`lib/job.uc` 提供 `id / kind / argv / started / state / result / error`，其中 CLI 业务错误位于 `result.code / result.detail`，`error` 是错误码字符串。`UPDATE_VERIFY_FAILED` 且 `detail` 精确以 `INSTANCE_UNCHANGED:` 开头时优先显示「更新未生效，原服务仍正常运行，未重启、未回滚，请检查安装结果」，不套用泛化的校验失败或已回滚文案。恢复无需新增 RPC 或后端修改；该特定服务状态结论依赖后端只在已确认上述事实时返回这一前缀。

回归覆盖版本摘要边界、同标签恢复、原始累计起点、BUSY 真实类型、桥接恢复不重发、旧按钮不可操作、存储拒绝、失效记录、SPA 取消和在途旧回复隔离、原始错误结构及专用中文提示。快测同时运行源码与准备后的控制器；不替代真实浏览器切页 / BFCache 和设备安装验收。

## 热力图本月已用（T16.145）

月额度与配色下拉之间显示「本月已用」，按热力图相同的本地自然月（月初至今天）日记录去重，直接汇总上传与下载，以十进制 GB 显示两位小数，不推算缺失时段。无当月记录显示 `—`，有记录的真实零显示 `0.00 GB`。有额度时显示一位小数占比，原始占比达到 80% 为橙色、达到 100% 为红色，无额度不显示占比；不显示进度条或余额。宽屏保持同排，窄屏用量移至第二行。

独立 ⓘ 沿用公共提示的点击、焦点及键盘行为，说明本月日期范围、有记录天数 / 截至今天日数、上传和下载，以及统计缺口和服务商账单差异。记录存在不代表全天采集完整，服务商账单为准。复用已有历史读取及刷新节奏；额度保存或清除成功后立即重算，失败保留原占比；跨月以新月份重新汇总，即使读取失败也不把上月用量标成本月。无新增 RPC、定时器或存储。月度提示按原生 DOM 的 `lastChild` 定位气泡（图标为文本节点，不属于 `children`），保留说明换行；气泡限高并可纵向滚动，避免长说明被热力图横向滚动容器裁掉。渲染复用 `heatmapGood`，仅新历史、成功额度变更或本地日期变化时重算；跨月读取失败也将旧记录重定位到新月份并缓存结果。DOM 回归覆盖原生 `children` 排除文本节点的语义，但不替代真实浏览器宽窄屏、滚动、主题及设备验收。

## 显式代理可选认证（T16.117）

高级页的 SOCKS5 / HTTP 共用 `proxy_auth_enabled` 认证开关及 `proxy_username` / `proxy_password`。干净默认关闭；开启认证时两项均必填，即使监听双关也不能保存空对或残缺对。清空凭据不能自动关闭认证。关闭认证可保留完整凭据，但渲染绝不带账号；空对也允许，单填仍拒绝。免认证意味着任何可达该端口的客户端均可使用代理；端口、绑定、TCP-only、路由与防火墙边界不变，监听默认双关。

历史缺少认证开关且存在共享/旧组凭据时保守推断开启，冲突/残缺不会因升级静默开放；只认显式 `0` / `1`，关闭必须保存 `0`，防止后续回退重新启用。旧组冲突可选整个旧来源或输入完整共享组。整体「清空凭据」按钮必须为 `type=button`，仅清两个字段及旧来源表单选择，不保存、不切换认证；保持认证开启时保存必须失败，显式关闭认证再保存才删除共享及全部旧凭据。关闭认证未主动清空可保留旧冲突。取消、复位或任何字段验证失败不改原凭据。沿用原生保存/应用/撤销流程及待应用摘要提示。

## 文档导航与只读请求

插件公共层 `common.js` 统一管理跨文档导航，不改 LuCI 框架、全局 RPC 或 `uci.changes()`：

- 优先监听 Navigation API `navigate`，只处理真正离开当前文档的导航；同文档、hash、下载不暂停读取，新标签页不触发当前文档离开。支持此 API 时不注册全局 `beforeunload`，旧浏览器才使用不取消事件的兼容监听。
- 导航开始即暂停插件观察性 RPC 的排队发送、空响应恢复和结果投递，即使旧文档仍 visible；节点页无 view lifetime 的初始化读取也受同一规则约束。`ap.poll()` 不继续运行背景读取。成功旧样本与导航取消造成的失败一样不能污染恢复后的页面。
- 导航 abort、preventDefault、失败或 BFCache `pageshow` 恢复后重新排队读取，仍使用两并发与 FIFO；已发送 RPC 不延长其硬超时，导航作废的样本（包括冻结期间到期的超时）不交付，恢复后的新读取按正常预算计时。独立空响应的一次恢复仍共享同一次发送的原始 deadline。未确认离开的临时 hold 最多 10 秒，避免被阻止且未发送取消事件的导航让页面永久卡住；`pagehide` 后则保持冻结直到 `pageshow`。
- 写入、手动动作与作业跟踪不 hold、不丢弃、不重放，也不被 hold 的读取挡在队首。只有观察性 RPC 可以在恢复时重读；新增方法须明确分类，默认仍走不可重放路径。真实停留时的权限、业务、HTTP、传输与超时失败照常反馈；`status`/`stats` 独立空响应的一次恢复仍保留，不扩散成逐方法重试。
- 节点表、订阅块、高级、访问控制、更新、规则/DNS 的原生表单首次渲染统一通过 `ap.render_form(map)` 调用原生 `map.render()`。原生 `Map.load()` 的 `session.access` 权限检查仍完整执行：导航期间的渲染拒绝不传到 `LuCI.view` 的 `L.error()`，取消/失败恢复后重新执行只读渲染；正常拒绝仍由 LuCI 报错，权限返回 false 仍保持原生 readonly，绝不默认允许。成功结果只延迟交付，不重复渲染。该入口不修改 form 原型或实例方法，不包裹/重放 `save()`、`reset()`、应用和框架自身的 `uci.changes()`；框架自身的独立错误不在插件层吞掉。
- 插件 `ap.load_config()` 同样推迟导航期间的交付和缓存失败恢复，高级页与订阅块也使用此入口。成功的配置读取只延迟交付，不因导航卸载或重新加载，保留未保存的新增、修改和删除；导航期间的旧失败恢复后先重读当前缓存，只有仍然失败才沿用原有的一次卸载恢复，并发调用共享这次恢复，不卸载它建立的较新缓存。不改变概览页的 60 秒配置同步节奏或保存/应用路径。SPA 的 view disposal、刷新偏好和 BFCache 的原 view 保持原有语义。

## 七页轻量入口与受控模块加载（T16.144）

七页 `overview / nodes / access / rules / advanced / updates / logs` 的路由与业务源码保持原样。包的 `Build/Prepare/luci-app-aether-proxy` 在版本盖章后运行 `tools/build-pages.py`：从准备目录的原视图生成 `aether-proxy/<page>-page.js` 控制器和原路径的轻量入口。控制器只用 `baseclass` 承载原页面对象，不启动第二个 `view` 生命周期；入口始终在同一个 view 实例上执行原 load、render 和辅助方法，保留原生默认按钮、自定义 save/apply/reset 和显式 null。翻译域、表单、未保存编辑与既有 SPA 轮询生命周期不变。入口按 view 实例缓存一次初始化（含失败），并发首次调用共用模块请求和监听安装；每次业务 `load(...args)` 仍各执行一次，并完整透传参数与原 view 的 `this`。初始化后直接返回业务调用的原始返回值，不再重挂监听、请求模块或覆盖已有辅助方法。`render(...args)` 同样完整透传，即使 LuCI 在初始化前已绑定该入口方法也保持有效。概览页业务 `load(lifetime)` 单独识别 LuCI 冷启动 Promise 传入的原生 `luci-loaded` Event，将其作为无 lifetime 的首次加载；后续合法 lifetime 仍原样传给公共层，入口不筛除参数，其他事件或形似事件的无效对象也不静默放行。源码视图与生成入口均以真实 `common.load_config()` 回归冷启动、无参热启动及有效/失效 lifetime，旧实现两条冷启动回归均实跑报 `lifetime.active is not a function`。

- 七个入口内联同一份 `tools/page-entry.js`，只有框架 `view` 是静态依赖；安装导航监听后才并行请求控制器及完整插件依赖闭包。共享加载代码不产生额外的未保护模块请求，不修改全局 LuCI、主题或请求层。
- 真正离页时只延迟 `XHR request aborted by browser` 的拒绝；留页时同样的错误立即可见，其他真实错误即使离页也照常拒绝。不重试 LuCI 已缓存的模块拒绝，不返回成功的空页面。导航取消、preventDefault、十秒未确认离开后恢复原始拒绝；pagehide 后冻结至 pageshow。成功模块只延迟交付，不重载或重放业务 load。
- 构建依赖包含生成器与入口模板；不要直接把源码视图覆盖到设备上来验收此功能，必须使用准备后的资源。需要本地检查生成物时，将整个 `htdocs/luci-static/resources` 复制到仓外临时目录，再以该目录为唯一参数运行生成器；不要对源码目录运行生成器。
- `bash tests/luci/run.sh` 保留原源码门禁，再在仓外生成七页、检查生成 JS，并通过 `AP_LUCI_RESOURCES` 对生成控制器重跑同一套业务断言。`page-entry.test.js` 单独执行真实生成入口，覆盖请求并行、导航中止/恢复、BFCache、超时恢复、真实错误与七页方法/按钮委派；原 `parallel-load.test.js` 断言不变。返工回归还通过生成入口执行概览页 `readSwitchConfig / refreshConfig` 与节点页 `rebuild`，验证 lifetime、方法覆盖与单次初始化；同时覆盖并发首次加载、完整参数/返回值、预绑定 render 和失败缓存。旧入口实跑重现丢参数、并发重复请求与概览回调再次请求模块，修正后同一门禁重跑。此快测不替代完整 SDK 构建、浏览器切页和设备验收。

## 分层

```
LuCI（JS 视图） ──ubus──▶ rpcd 插件 `aetherproxy`（薄层，只做参数校验和转发）──exec──▶ aether-proxy <子命令> --json
init.d / hotplug / daemon ─────────────────────────────────────────────────▶ aether-proxy
```

**所有业务逻辑都在 `aether-proxy` 中**。rpcd 插件不实现任何逻辑。这样不论后端用什么语言，LuCI 这一层都不受影响，
命令行也能完成 LuCI 能做的所有事情（方便排障和自动化测试）。

## `aether-proxy` 约定

- 带 `--json` 时，stdout 输出**恰好一个** JSON 对象，**stderr 为空**（事件照常写 syslog）；不带 `--json` 时输出人读文本。
- 退出码：`0` 成功；`1` 运行时错误；`2` 配置错误；`3` 忙（拿不到锁或已有同类作业）；`4` 校验或验签失败。
  具体对应（T1.7 实现，2026-10-14 确认）：配置校验错误与规则数据缺失/非法 → `CONFIG_INVALID`，退出码 2；前置检查失败 → `PRECHECK_FAILED`，退出码 1；产物未通过 `nft -c` / `xray run -test` → `RENDER_INVALID`，退出码 4；参数用法错误 → JSON 中 `code` 为 `USAGE`（不是事件码，不写日志），退出码 2。
- `check` 找不到 Xray 时不算失败：在结果中注明跳过 `xray run -test`，并返回 `COMPONENT_MISSING` 警告；真正启动时（04 第 3 步）缺组件才是错误。
- `check` 发现组件版本可识别且低于最低版时，在 `warnings` 里加 `COMPONENT_TOO_OLD`（`component`/`version`/`min`），仍成功；版本未知不加。真正启动时低于最低版是错误（04「启动」）。
- 失败时的 JSON：`{"ok": false, "code": "<事件码>", "detail": "..."}`。
- 未知的子命令，以及本表列出但尚未实现的子命令，一律按用法错误处理（`USAGE`，退出码 2），不另设「未实现」码（2026-10-17 定，backlog B9）。

| 子命令 | 作用 | 是否长任务 |
|---|---|---|
| `daemon [--boot]` | procd 实例入口（[04](04-lifecycle.md)） | 常驻 |
| `check` | 校验配置并完成全部渲染，不改动系统状态。渲染到**自己独占的临时目录** `<run-dir>/check.<pid>`，结束时删除；`<run-dir>/staging` 只归 daemon 的重载使用（2026-10-19 真机发现：init 的 reload 与 daemon 并发写同一个 staging，互相删文件，backlog B10） | 否 |
| `cleanup [--wait <秒>]` | 幂等清理。`--wait`：锁被占用时每秒重试、最多等这么久（0–120，默认 0 即不等，init 的 `service_stopped` 用 35，04「启停」） | 否 |
| `status` | 人读格式与 `--json` 都包含 `mode`（2026-10-23，r13 窗口脚本按人读格式读不到）；输出 `state.json`（含 `wan_dns`：已应用的观测值，`status` 不重新查询 ubus，见 04「状态」），并附带 `probe`（`probe.json` 摘要：`{ "at", "total", "reachable" }`，没有就为 `null`）、`updates_available`（`updates.json` 内容；缓存过期时为 `null`，见 [08](08-updates.md)「检查」）和 `notices`（见「概览页」） | 否 |
| `components` | 现场查找 Xray、DNS 引擎并读取版本（M4-02：JSON 双写 `dns` 与兼容别名 `chinadns-ng`）。M4-19：`version` 改为**已安装包版本**（LEDE 的 `<ver>-<n>` 归一为 `<ver>-r<n>`），并给出 `installed`、`banner`（二进制自报核心）与 `mismatch`；概览页显示已装版本，核心不一致时显示告警。不依赖服务是否在运行；见下方「概览页真机修正」，2026-10-20，T10.4） | 否 |
| `render <xray\|nft\|chinadns\|dnsmasq>` | 把渲染结果输出到 stdout（排障、测试用） | 否 |
| `probe nodes [<id>...]` | 节点 TCP 可达性检测 | 是 |
| `probe results` | 读取最近的节点检测结果（[07](07-probe.md)） | 否 |
| `sub update [<sub>]` | 更新订阅（不带参数时更新全部） | 是 |
| `sub status` | 读取各订阅最近一次更新的记录（`sub.json`） | 否 |
| `node import <uri>` | 导入单个 URI 作为手动节点 | 否 |
| `node use <id> [--mode <模式>]` | 切换当前节点：写 `main.node` 并提交，服务在运行时立即触发重载，**不等重载完成**（见下方「切换节点」，2026-10-21）；带 `--mode` 时同时改默认模式，只重载一次（2026-10-22） | 否 |
| `mode use <模式>` | 只切换默认模式（`main.mode`），做法同 `node use`（见下方「切换默认模式」，2026-10-22） | 否 |
| `dns sync-wan` | 运营商下发的 DNS 变了且服务在运行时触发重载（由 hotplug 调用，[03](03-dns.md)「运营商下发的 DNS」，2026-10-22）；输出 `{ "ok": true, "wan_dns": [...], "reload": <bool> }`。`china_dns` 不含 `wan` 或服务没在运行时不查询，`wan_dns` 为 `null`；`state.json` 损坏 → `FS_FAILED`（退出 1），不猜测、不重载（T9.23 复核定） | 否 |
| `probe url <站点>` | 经代理请求一个预设站点一次，返回耗时（「真实延迟」，[07](07-probe.md)「真实延迟」，2026-10-21） | 否 |
| `probe sites` | 列出 `probe url` 可用的预设站点 | 否 |
| `update check` | 检查新版本 | 是 |
| `update package <包> [--previous]` | 从发布通道安装软件包（`aether-xray`、`aether-proxy`、`luci-app-aether-proxy`），`--previous` 安装上一个版本，**只对 `aether-xray`**（2026-10-23，[08](08-updates.md)「取消三包手动回滚」） | 是 |
| `dns test-direct` | 检测直连境外 DNS（[03](03-dns.md)「直连境外 DNS（可选）」，2026-10-23） | 是 |
| `update data` | 更新规则数据 | 是 |
| `data status` | 各规则数据的来源、版本、行数与可用更新（见「规则与 DNS 页」） | 否 |
| `job start <子命令...>` | 以后台作业方式运行一个长任务，立即返回 `{"job": "<id>"}` | 否 |
| `job status <id>` | 输出作业状态 | 否 |
| `events [--since ts] [--level l]` | 读取结构化事件。`--since` 包含边界（`ts >= since`）；`--level` 表示**该等级及以上**（例如 `warn` 返回 warn 与 error） | 否 |
| `log [--source aether-proxy\|xray\|dns] [--lines n]` | 读取应用 tmpfs 原始日志副本 | 否 |
| `custom get <名称>` / `custom set <名称> --content <文本>` | 读取 / 校验并保存自定义列表（`direct_domain`、`proxy_domain`、`direct_ip`、`proxy_ip`） | 否 |

### 按子命令加载模块（2026-10-20 定，T10.8；跨页面问题 X5）

页面的每个 rpc 都是一次 `aether-proxy <子命令> --json` 进程。入口原来在文件开头静态 `import` 全部 16 个子命令模块，**任何子命令（包括 `version`）都要先把所有模块加载一遍**。
2026-10-20 在 H28K（aarch64）上实测：裸 `ucode` 启动 4 毫秒；只加载 `const` 10 毫秒；单个子命令模块连同它的依赖 55–85 毫秒（`status` 84、`custom` 84、`data` 78、`stats` 60、`events` 54）；
完整入口 254 毫秒。在 `/tmp` 里用下面的写法做的原型：`status` 从 278 毫秒降到 106 毫秒，输出不变。

- 入口只静态导入 `aetherproxy.const`（`version`、`--help` 用得到）。其余子命令用一张「子命令名 → 模块名」的表，**命中后才加载**：
  `loadstring("import * as m from '<模块名>'; return m;")()`（12「ucode 2025.07.18 的语法限制」第 3 条：`require()` 不能加载带 `export` 的模块），然后调用它的 `run(args)`。
  模块名只取自这张常量表，不拼接用户输入。
- 行为完全不变：同样的参数、输出、退出码、事件；`--help` 与 `version` 不加载任何子命令模块；未知子命令照旧是 `USAGE`、退出码 2。
- 附带的好处：某个子命令模块损坏（语法错误、缺依赖）时，只有这个子命令失败，`version`、`status` 等仍可用（原来整个命令行都无法运行）。加载失败时异常照常抛出（ucode 打印错误、非 0 退出），不另包装。
- daemon 进程照旧只加载一次，不受影响。子命令模块自身的依赖链（例如 `cmd.status` 依赖的模块）本次不动；还要更快时再看（例如预编译字节码），先量再定。

### 仅供测试的选项

`check`、`render`、`status`、`events`、`probe`、`daemon`、`cleanup` 接受下列选项中与自己相关的部分，用于在宿主机上脱离真实系统运行测试。rpcd 插件**不准**传递这些选项：

| 选项 | 作用 |
|---|---|
| `--confdir <目录>` | UCI 配置目录（默认 `/etc/config`），其中的文件名为 `aetherproxy` |
| `--data-dir <目录>` / `--baseline-dir <目录>` / `--custom-dir <目录>` | 覆盖规则数据、包内基线、自定义列表目录 |
| `--run-dir <目录>` | 覆盖 `/var/run/aether-proxy`（staging 与 `boot.txt` 所在位置） |
| `--no-precheck` | 跳过前置检查与外部工具校验（`nft -c`、`xray run -test`），只做配置校验与渲染 |
| `--sys-root <目录>` | 系统路径前缀（`/etc/init.d/*`、`/var/etc`、`/tmp/dnsmasq.d`、`/proc/net/tcp`、`/sys/class/net`、`/var/lock`、`/etc/aether-proxy/state`），即 T2.3 的 `ctx.root`。用于 `daemon`、`cleanup`、`sub`、`job`、`probe` |
| `--bin-dir <目录>` | 外部命令从该目录取（命令替身），即 T2.3 的 `ctx.bin_dir`；子进程（xray、chinadns-ng）的可执行文件同样从这里找。用于 `daemon`、`cleanup`、`check`、`sub`、`job`、`probe` |

`job start` 把这些选项原样转给子命令，同时经环境变量 `AETHER_PROXY_JOB_RUN_DIR`、`AETHER_PROXY_JOB_SYS_ROOT`、`AETHER_PROXY_JOB_BIN_DIR` 交给后台的 `job run`（它自己的作业文件位置要跟着变）。
若干测试专用的环境变量只用于缩短集成测试中的等待：`AETHER_PROXY_TEST_RETRY_DELAY`（启动重试间隔）、`AETHER_PROXY_TEST_SCHEDULE_INTERVAL_MS`、`AETHER_PROXY_TEST_SCHEDULE_HOUR_SECS`（订阅调度）；正式环境不设置。

### `log`、`node import`、`custom`（2026-10-16 定，T8.2）

**`log [--source all|aether-proxy|xray|dns] [--lines n]`**
- 按旧段 `/var/run/aether-proxy/raw.log.1` → 当前段 `raw.log` 顺序读取（T13.2），不执行 `logread`，不清理系统 logd。文件由 daemon 的受监管 collector 从启动后的 `logread -f -e aether-proxy` 新行追加，不做历史回填（容量、权限、轮转见 [09](09-logging.md)「应用原始日志」）。只保留标签为 `aether-proxy` 的行（`<日期> <设施>.<等级> aether-proxy[<pid>]: <消息>`）。
  Xray 与 chinadns-ng 继承 daemon 的输出、共用这个标签（[09](09-logging.md)「子进程日志」），按消息内容区分来源：
  消息匹配 `^[0-9]{4}/[0-9]{2}/[0-9]{2} [0-9:.]+ \[(Debug|Info|Warning|Error)\]` → `xray`；匹配 `\[[A-Za-z0-9_]+\.(zig|c):[0-9]+` → `dns`；其余 → `aether-proxy`。
  （2026-10-19 真机核对：Xray 规则正确；chinadns-ng 也有来自 C 源文件的行，如 `[dnl.c:541 dnl_init]`，故 `dns` 规则加上 `.c`。chinadns-ng 的行带 ANSI 颜色码，匹配前先去掉 `\x1b[…m` 序列；`text` 字段原样保留。）
  两个格式按上游源码推定，**真机验收（T8.13）时核对**，不符就改这两条规则。
- `--source` 默认 `all`；`--lines` 为 1–2000，默认 200，取过滤后的**最后** n 行，按时间先后排列。
- 输出：`{ "ok": true, "source": "<来源>", "lines": [ { "source": "xray", "text": "<原始整行>" }, … ] }`。文件缺失或为空 → 空 `lines`；已有文件读取失败 → `FS_FAILED`，退出码 1。测试可用 `--run-dir` 覆盖目录，rpcd 不传递该选项；`--json` 与人读输出契约不变。

**`node import <uri>`**（手动添加一个节点）
- 用订阅同一套解析（`lib/uri.uc` 的 `parse_line`）。解析不了或协议不支持 → `{"ok": false, "code": "CONFIG_INVALID", "detail": "<原因：malformed、unsupported_scheme 等>"}`，退出码 2，不写任何东西。
- 已有节点（不论来源）用 `identity.keys()` 现算的 strong 键与它相同（不读存储的 `match_strong`：手填的节点可能没有）→ 不重复添加：`{"ok": true, "node": "<已有段名>", "duplicate": true}`。
- 否则新建段 `n_<32 位十六进制>`（与订阅相同的生成方式），`source manual`，字段取解析结果，`match_strong`/`match_weak` 由 `lib/identity.uc` 计算；
  `label` 取 URI 的 `#名称`，没有就用 `<地址>:<端口>`。写入方式与订阅相同（在工作目录里用改名的包修改，提交后**仅当原文件期间未变**时整体替换，见 [06](06-nodes-subscription.md)），
  原文件期间被改过 → `CONFIG_INVALID`（detail 说明「配置被同时修改，请重试」），退出码 2。
  成功：`{"ok": true, "node": "<新段名>", "duplicate": false}`。解析时的警告（例如 `NODE_INSECURE_IGNORED`）照常记事件。
- 不 reload：新节点不是当前节点，运行中的配置不受影响。设为当前节点由 LuCI 改 `main.node` 后走正常的保存并应用。
- 与订阅更新共用订阅锁（两者都整体替换同一个配置文件）：拿不到锁 → `BUSY`，退出码 3，不写任何东西（T8.2 复审确认，2026-10-16）。

**`node parse <uri>`**（只解析、不写入；2026-10-21 定，r10 窗口第 9 条，供节点页「添加节点」填表；**后端实现，前端 T10.26 依赖它**）
- 与 `node import` 同一套解析（`lib/uri.uc` 的 `parse_line`），保证两边结果一致；**不读写配置、不拿锁、不记事件**（解析警告也不记）。
- 成功：`{"ok": true, "node": { <05「config node」的选项名>: <值>, … } }`——只含解析得到的协议字段与 `label`（规则同 `node import`：`#名称`，没有就 `<地址>:<端口>`）；
  列表型选项为数组，其余为字符串；不含 `source`、`stale`、`match_*`。
- 失败：与 `node import` 相同（`CONFIG_INVALID` + `detail` 为原因，退出码 2）。参数限制（≤ 4096 字节、以 `<协议>://` 开头，否则 `USAGE`）与 rpcd `node_import` 的入口相同；这两项是 **rpcd 边界**的限制（防止被当作命令行选项），
  `node parse` 在命令行也照样检查；命令行的 `node import` 维持原样（不带协议前缀的输入照旧报 `CONFIG_INVALID`），不为此改变它的行为（2026-10-21 T9.13 复核定）。
- rpcd 方法 `node_parse`（`uri`，read，10 秒）；`common.js` 的方法表由 T10.26 加入。

**`custom get <名称>` / `custom set <名称> --content <文本>`**
- 名称与文件：`direct_domain` → `direct_domain.txt`、`proxy_domain` → `proxy_domain.txt`、`direct_ip` → `direct_ip.txt`、`proxy_ip` → `proxy_ip.txt`，目录 `/etc/aether-proxy/custom/`（`--custom-dir` 可替换）。
- `get`：`{"ok": true, "name": "<名称>", "content": "<文件内容>"}`；文件不存在时 `content` 为空字符串。
- `set`：内容不超过 65536 字节（超过 → `USAGE`）。按 [05](05-config.md)「列表文件的解析规则」逐行校验（域名类 `data.parse_domains`，IP 类 `data.parse_cidrs`）。
  有非法行 → `{"ok": false, "code": "CONFIG_INVALID", "detail": "…", "errors": [ { "line": <行号>, "text": "<原文>" }, … ]}`（最多 20 条），退出码 2，文件不变。
  合法：将要写入的内容（补上末尾换行之后）与现有文件相同 → 不写（不写 flash），也不 reload；否则 `sys.write_atomic` 写入（内容末尾补一个换行）。
  写入后服务在运行（`state` 为 `starting`/`running`/`degraded`）→ 执行一次 `/etc/init.d/aether-proxy reload`（失败不回滚文件，`reload` 字段报告）。
  输出 `{"ok": true, "name": "<名称>", "changed": <bool>, "reload": <true|false|"failed">}`。
- 内容经命令行参数传递（rpcd 不写临时文件）：65536 字节远小于 Linux 单个参数的上限（131072）。

## 作业机制

LuCI 发起的长任务**必须**通过 `job start` 执行，原因：

- uhttpd 默认 `network_timeout` 为 30 秒，长请求会被掐断；`max_requests 3` 只限制 cgi/ucode/lua 脚本请求（超出的排队），经 `/ubus` 的 rpcd 调用不计入，但 rpcd 串行处理调用，长调用会挡住其他调用。
- LuCI 25.12 起 `XHR.get/post` 落到 `LuCI.prototype.poll()`，该 promise 链没有 `.catch()`：请求失败（超时、连接中断）时回调永远不会执行，长请求一断，界面就会永久卡住。

作业状态文件 `/var/run/aether-proxy/jobs/<id>.json`：

```json
{"id": "j_1760400000_1234", "cmd": "sub update", "state": "running|ok|failed", "started": 0, "finished": 0, "result": {}, "error": null}
```

- 同一时间每种作业只允许运行一个（订阅、检测、更新各自互斥）。重复发起返回退出码 3，并附带正在运行的作业 ID。
- 前端每 2 秒轮询一次 `job status`。轮询使用 settle-once 写法：回调、`.catch()`、硬超时三条路径谁先到谁生效。
- 作业文件保留 1 小时。

实现约定（2026-10-15 定，T6.2）：

- **允许的作业**（`job start` 后面跟的子命令，按前两个词识别种类）：`probe nodes [<id>...]` → 种类 `probe_nodes`；`sub update [<sub>]` → `sub_update`。
  M7 再加 `update check` → `update_check`、`update package …` → `update_package`、`update data` → `update_data`（三者共用一把「更新」锁，同时只跑一个）。2026-10-23 再加 `dns test-direct` → `dns_test`（自己一把锁）。其他子命令一律拒绝（`USAGE`，退出码 2）。
- **作业 ID**：`j_<启动时间秒>_<发起进程 pid>`，满足正则 `^j_[0-9]+_[0-9]+$`。
- **作业文件**在 `<run-dir>/jobs/<id>.json`，字段：`id`、`kind`、`cmd`（显示用字符串）、`argv`（数组，工作进程据此执行，不经 shell 拼接）、`state`、`pid`（工作进程）、
  `started`、`finished`、`exit`（子命令退出码）、`result`（子命令 `--json` 输出解析后的对象）、`error`（失败时的 `code`，没有就为 `CMD_FAILED`）。全部经 `sys.write_atomic` 写。
- **启动**：`job start` 先检查同种类是否有 `running` 且 pid 仍存活（核对 `/proc/<pid>/cmdline` 含 `job run`）的作业，有就退出码 3（`{"ok": false, "code": "BUSY", "job": "<id>"}`）；
  否则写作业文件（`running`），以 `sh -c '"$@" </dev/null >/dev/null 2>&1 &' sh <自身> job run <id>` 的方式放到后台后**立即返回** `{"job": "<id>"}`。
  后台进程被 init 收养，不依赖发起者存活（rpcd 调用结束、daemon 重启都不影响）。
- **工作进程** `job run <id>`（内部子命令，不出现在用法说明里）：取种类锁 `/var/lock/aether-proxy-job-<kind>.lock`（拿不到 → 作业记为 `failed`、`error: BUSY`），
  把自身 pid 写进作业文件，经 `sys.run` 执行 `<自身> <argv…> --json`（超时 600 秒，作业进程不受 daemon 的 10 秒限制），解析输出，写 `ok`/`failed`。
  子命令非 0 退出时记 `CMD_FAILED`：除 `cmd`、`rc`、`stderr` 外，输出能解析为带 `code` 的 JSON 时另带 `code`、`detail`（09；2026-10-22 加，r11 窗口）。
- **自身路径**：`/usr/bin/aether-proxy`；指定了 `--bin-dir` 时用 `<bin-dir>/aether-proxy`（测试放一个包装脚本）。`job start` 收到的测试选项（`--confdir`、`--run-dir`、`--sys-root`、`--bin-dir`）原样传给子命令。
- **工作进程消失**：`job status` 读到 `running` 但 pid 已不存在（或命令行不再匹配）→ 改写为 `failed`、`error: JOB_LOST`，记 WARN `JOB_LOST`。
- **清理**：每次 `job start` 删除 `finished` 早于 1 小时的作业文件；内容损坏的作业文件（原子写入下只可能来自外部破坏）记 `FS_FAILED` 后删除，不阻止新作业。
- `job status <id>`：输出作业文件（`--json` 时原样，否则人读格式）；ID 格式不对 → `USAGE`（退出码 2）；文件不存在 → `JOB_NOT_FOUND`（退出码 2，不是事件码）。

### 切换节点（`node use`，2026-10-21 定，r9 窗口）

r9 窗口中从点「使用此节点」到切换完成约 25 秒：页面先走 LuCI 的「应用」（`ui.changes.apply(true)`，带回滚确认，转圈约 10 秒），之后 daemon 重载约 15–18 秒。
切换节点不会让局域网连不上设备，LuCI 的回滚保护在这里没有作用；而 LuCI 的应用还会把会话里**所有**暂存的改动一起提交。所以改为由后端直接切换：

- `node use <id>`：`<id>` 必须是已存在的 `node` 段，否则 `USAGE`（退出码 2）。读当前 `main.node`；相同 → `{ "ok": true, "node": <id>, "previous": <id>, "reload": false }`，什么都不做。
  不同 → **先预检**（2026-10-27 定，交叉审查 B-F1、复核 Q5）：用目标节点生成 Xray 配置并 `xray run -test`，失败 → 不写配置，返回 `{ "ok": false, "code": "CONFIG_INVALID", "detail": <Xray 的错误摘要> }`（退出码 1）；Xray 不存在或版本未知时跳过预检、照旧写入（服务启动时的检查兜底）。预检通过才在隔离临时包中修改 `main.node`，校验完整配置后原子替换真实文件（见下方原子语义；LuCI 会话和 `/tmp/.uci` 暂存改动不会被带上），
  服务在运行（`state.json` 的 `state` 为 `starting`/`running`/`degraded`/`failsafe`）时执行 `/etc/init.d/aether-proxy reload`（init 只发 SIGHUP，04「重载」），**不等重载完成**就返回
  `{ "ok": true, "node": <id>, "previous": <原值>, "reload": true }`；服务没在运行时只写配置，`reload: false`（下次启动用新节点）。不记事件（重载本身记 `RELOAD_APPLIED`，失败照 04 记）。
- 写配置失败 → `FS_FAILED`（`op: uci-commit`），退出码 1；发重载失败 → `CMD_FAILED`，退出码 1（配置已改，下次重载或启动会生效）。
  `state.json` 读不了或损坏 → `FS_FAILED`（`op: read`），退出码 1，**不改配置**：猜成「服务没在运行」会悄悄漏掉该做的重载（2026-10-21 T9.10 复核定）。
  只读 `/etc/config/aetherproxy` 本身，不带上 `/tmp/.uci` 或会话里暂存的改动（libuci 用绝对路径加载时不回放暂存改动）。
- 页面（前端，T10.71）：唯一切换入口为概览页「下拉 + 应用」，调用 rpcd `node_use` / `mode_use`，不应用其它会话暂存配置。节点页不再切换。结果与回滚见下方「概览页切换遮罩」。

### 切换默认模式（`mode use`、`node use --mode`，2026-10-22 定，r12 窗口）

仓库所有者提出：概览页要能选默认模式，可以只换节点、只换模式，或一起换。原来模式只能在规则与 DNS 页改、走 LuCI 的「保存并应用」。

- `mode use <模式>`：`<模式>` 必须是 `gfw`、`bypass_cn`、`global` 之一，否则 `USAGE`。与 `main.mode` 相同 → `{ "ok": true, "mode": <模式>, "previous": <模式>, "reload": false }`，什么都不做；
  不同 → 只写 `main.mode` 并提交，服务在运行时发重载、不等完成，返回 `{ "ok": true, "mode": <模式>, "previous": <原值>, "reload": true }`。是否在运行、只读 `/etc/config/aetherproxy`、失败的错误码与退出码，**全部与 `node use` 相同**（同一个函数实现）。
- `node use <id> --mode <模式>`：节点与模式在**同一次**原子替换里写入，最多发一次重载（两项都没变 → `reload: false`）。带 `--mode` 时另加目标 `mode`；所有选择结果都增加下方的完整性字段。
  `<模式>` 不合法 → `USAGE`，节点也不改；`--mode` 给了不止一次 → `USAGE`，什么都不写（意图不明确，不取第一个或最后一个；2026-10-22 T9.20 复核定）。
**原子语义（T10.70）**：`node use`、`mode use`（包括调用它们的回滚）、`sub update`、`node import` 共用非阻塞 config 锁 `/var/lock/aether-proxy-config.lock`，占用返回 `BUSY`、退出码 3，不等待。锁顺序为 sub → config 或 daemon 全局 → config；请求 reload 前释放应用锁，不从 config 获取全局锁。持锁后读取完整原文（以逐字节比较作为无碰撞 CAS），在隔离 confdir stage，再 `config.normalize`（节点切换另做既有 Xray 预检），CAS 确认真实文件未变，备份当前已校验配置，用同目录临时文件原子 rename、逐字节回读，最后更新备份。禁止 commit 真实配置；保留权限/属主。备份路径与启动恢复见 04。

`node use` / `mode use` 保留原字段（`mode use.previous` 仍为旧模式，`node use.previous` 为旧节点或 null），**所有正常选择结果**增加 `committed` 与 `previous_mode`（原文件未设置时为 null）。校验/预检/CAS/写入失败为 `committed:false`；只有逐字节回读成功才为 true（同值请求校验并确认原文不变后也为 true，不触发写入/reload）。发 reload 失败仍为 `committed:true`。回读或更新备份失败会原子恢复旧配置并返回 `FS_FAILED`；恢复也失败时 `committed:null`，detail 明确写出 restore failed，调用方不得当作未提交。参数无效或未能读到旧配置时旧值字段为 null。订阅/导入保留既有 wire shape 和错误语义。

- 只换模式的重载不重启 Xray（Xray 配置与模式无关），r11/r12 实测约 8 秒（`nft_replace` + `restart_chinadns`）。
- 页面（前端）：概览页节点下拉旁加「默认模式」下拉，「应用」按两者是否变化调 `node_use`（带或不带 `mode`）或 `mode_use`；切换中的横幅与按钮变灰沿用切换节点的做法。

## rpcd 插件

升级后 rpcd 会自动 reload 插件方法，无需重启设备。

形式：`/usr/share/rpcd/ucode/aetherproxy.uc`（rpcd 的 ucode 插件机制，与后端语言选择无关，24.10 起可用）。
插件只做两件事：校验参数（白名单 + 正则），然后执行 `aether-proxy … --json` 并原样返回。
**判断参数时一律忽略 `ubus_rpc_session`**：经 uhttpd 从 LuCI 发来的调用，uhttpd 会在参数里自动加上这个键（2026-10-21 r9 窗口发现：`components` 因「参数不为空」拒绝了页面的每一次调用，
概览页组件表从 T10.4 起就没显示过；测试和窗口脚本都只用 `'{}'` 调，没发现）。测试中每个方法都要有一条带 `ubus_rpc_session` 的调用。

| ubus 方法 | 参数 | 对应命令 |
|---|---|---|
| `version` | — | `version` |
| `status` | — | `status` |
| `service` | `action: start\|stop\|restart` | `/etc/init.d/aether-proxy <action>` |
| `check` | — | `check` |
| `job_start` | `kind: probe_nodes\|sub_update\|update_check\|update_package\|update_data\|dns_test`，`args`（按 kind 校验） | `job start …` |
| `job_status` | `id`（正则 `^j_[0-9]+_[0-9]+$`） | `job status` |
| `events` | `since`、`level` | `events` |
| `probe_results` | — | `probe results`（read） |
| `components` | — | `components`（read，超时 15 秒，T10.4） |
| `node_use` | `id`（正则 `^n_[0-9a-f]{32}$`）；可选 `mode`（`gfw\|bypass_cn\|global`，2026-10-22） | `node use <id> [--mode <mode>]`（write，10 秒） |
| `mode_use` | `mode`（`gfw\|bypass_cn\|global`） | `mode use <mode>`（write，10 秒，2026-10-22） |
| `probe_url` | `site`（`probe sites` 列出的名称之一，正则 `^[a-z0-9]{1,16}$`） | `probe url <site>`（write，超时 = `probe.timeout` + 5 秒） |
| `probe_sites` | — | `probe sites`（read） |
| `sub_status` | — | `sub status`（read） |
| `data_status` | — | `data status`（read） |
| `log` | `source: all\|aether-proxy\|xray\|dns`、`lines`（1–2000），都可省略 | `log` |
| `node_import` | `uri`（≤ 4096 字节，须以 `<协议>://` 开头，防止被当作命令行选项） | `node import <uri>` |
| `list_file` / `save_file` | `name: direct_domain\|proxy_domain\|direct_ip\|proxy_ip`；`save_file` 另有 `content`（≤ 65536 字节） | `custom get <name>` / `custom set <name> --content <content>`（校验与保存都在命令行） |

ACL：`/usr/share/rpcd/acl.d/luci-app-aether-proxy.json`。读方法（`status`、`events`、`log`、`job_status`、`list_file`）归 read，
其余归 write；同时授予 UCI `aetherproxy` 配置的读写权限。

文件上传使用 LuCI 自带的 `cgi-upload`，目标路径固定在 `/tmp/aether-proxy-upload/`。

实现约定（2026-10-16 定，T8.1）：

- **转发**：执行 `/usr/bin/aether-proxy <子命令…> --json`（`sys.run`，参数数组，不经 shell）。stdout 能解析为 JSON 对象 → **原样返回，不论退出码**
  （命令行的 JSON 已带 `ok`/`code`，例如 `job start` 忙时的 `{"ok": false, "code": "BUSY", "job": …}`）；
  否则返回 `{"ok": false, "code": "CMD_FAILED", "detail": "exit <退出码>: <stderr 前 512 字节>"}`，超时的 `detail` 为 `timeout after <秒>s`。
- **参数错误**：不执行任何命令，返回 `{"ok": false, "code": "USAGE", "detail": "…"}`。缺省的可选参数等同于不传。
- **超时**：`check`、`save_file` 30 秒（`save_file` 可能触发 reload），`components` 15 秒（T10.4），其余 10 秒（rpcd 串行处理调用，每个调用必须很快；长任务一律走 `job_start`）。
- **`service`**：重启可能超过 30 秒（停止要等子进程退出），所以放到后台执行后立即返回 `{"ok": true, "action": "<action>"}`：
  `sh -c '"$0" "$1" </dev/null >/dev/null 2>&1 &' /etc/init.d/aether-proxy <action>`。结果由前端轮询 `status` 得知。
- **`job_start` 的参数**（`args` 为字符串数组，缺省为空数组）：

  | `kind` | `args` | 执行 |
  |---|---|---|
  | `probe_nodes` | 0–256 个节点段名（`^n_[0-9a-f]{32}$`，不得重复） | `job start probe nodes [<id>…]` |
  | `sub_update` | 空，或 1 个订阅段名（`^s_[0-9a-f]{8}$`） | `job start sub update [<sub>]` |
  | `update_check`、`update_data` | 必须为空 | `job start update check` / `job start update data` |
  | `update_package` | `[<包>]` 或 `["aether-xray", "--previous"]`，包名属于 `aether-xray`、`aether-proxy`、`luci-app-aether-proxy`、`luci-i18n-aether-proxy-zh-cn`（`--previous` 只允许 `aether-xray`，2026-10-23） | `job start update package <包> [--previous]` |
  | `dns_test` | `[]` | `job start dns test-direct`（2026-10-23） |

- **`events`**：`since` 为非负整数，`level` 为 `error|warn|notice|info|debug`，都可省略。
- 每个方法在插件中声明 `args`。**值是示例，rpcd 按值的类型生成 ubus 参数规则**（`''` 字符串、`0` int32、`[]` 数组、`{}` 对象、`true` 布尔；rpcd `ucode.c`），
  写成 `'int'`、`'array'` 这样的字符串会被当作字符串类型。类型不符或参数名不在声明中 → rpcd 直接返回 `INVALID_ARGUMENT`，不进插件（T8.1 复审时核对源码，2026-10-16）。
  插件里仍按上面的规则再校验一遍。
- **仅供测试**：环境变量 `AETHER_PROXY_TEST_RPCD_CLI`、`AETHER_PROXY_TEST_RPCD_INIT` 分别替换命令行与 init 脚本的路径（与其他 `AETHER_PROXY_TEST_*` 一样，生产环境不设置）。
- `log`、`node_import`、`list_file`/`save_file` 在 T8.2 加入（命令行先实现 `log`、`node import`、`custom`，见上方「`log`、`node import`、`custom`」）；ACL：`log`、`list_file` 归 read，`node_import`、`save_file` 归 write。

## LuCI 页面

菜单路径：服务 → Aether Proxy（中文界面为「以太跃迁」，显示名见 [README](README.md)「命名」）。全部使用 JS 视图（`form.Map` + `uci`），禁止 Lua。

| 页面 | 内容 |
|---|---|
| 概览 | 状态（`state`、DNS 级别、当前节点、最近一次健康检测、各组件版本）、启停按钮、待处理提示（组件缺失、有可用更新、IPv6 提示、dnsmasq 额外上游）。每 5 秒刷新 |
| 节点 | 节点表格（名称、地址、协议/传输/安全层、来源、stale 标记、TCP 可达/延迟）；设为当前节点；检测（选中的/全部）；编辑节点；导入 URI |
| 订阅 | 订阅列表与编辑；「立即更新」；最近一次结果（时间、节点数、按原因统计的跳过数） |
| 访问控制 | `unlisted_policy`；主机表（名称、IP、MAC、策略、游戏模式）。MAC 输入框提供 DHCP 租约下拉。冲突在保存前校验 |
| 规则与 DNS | 模式；自定义直连/代理的域名与 IP（四个 textarea）；DNS 设置；数据版本与「立即更新」 |
| 高级 | `lan_ifaces`、`quic_block`、`dns_hijack`、`ipv6_filter`、`filter_https_rr`、`fail_open`、`sniffing`、日志等级、开机等待、健康检测参数、二进制路径 |
| 更新 | 组件版本（当前、previous、最新）、安装/回滚按钮、更新策略（不提供手动上传，见 [08](08-updates.md)「软件包安装」） |
| 日志 | 事件页（默认）+ 原始日志页（[09](09-logging.md)） |

### 公共模块与菜单（2026-10-16 定，T8.3）

页面共用的逻辑放在一个 LuCI 类模块里：`htdocs/luci-static/resources/aether-proxy/common.js`，页面用 `'require aether-proxy.common as ap'` 引入。
页面里不再直接 `rpc.declare`，也不直接用 LuCI 的 `poll`（它的 promise 链没有 `.catch()`，见上方「作业机制」）。

- **`ap.call(method, params)`**：声明并调用 rpcd 插件的方法（10「rpcd 插件」表中的全部 11 个）。**永不 reject**，只 resolve 一次（settle-once）：
  rpc 的结果、rpc 的失败、硬超时三者谁先到用谁，后到的忽略。失败 → `{ ok: false, code: "RPC_FAILED", detail: "<错误信息>" }`；
  超时 → `{ ok: false, code: "TIMEOUT", detail: "<方法> did not answer in <秒>s" }`。硬超时：`check`、`save_file` 35 秒，`components` 20 秒（T10.4），其余 15 秒（比插件的 30/10 秒各多 5 秒），
  取自 `ap.TIMEOUTS`（对象，测试可改小）。
- **同时在途 ≤ 2**：模块内对 `ap.call` 计数，超出的调用按先后排队；一个调用 settle 后（包括超时），队首的下一个才发出（UI 规则「同时发出的请求不超过 2 个」）。
- **`ap.poll(fn, interval_ms)`** → `{ stop() }`：每隔 `interval_ms`（小于 2000 按 2000）调用一次 `fn`（返回 promise）。
  上一次还没 settle → 本次跳过；`document.hidden` 为真时暂停，变为可见后立即执行一次再继续；`stop()` 之后不再调用。
- **`ap.run_job(kind, args, on_update)`** → promise：`job_start` 后每 2 秒 `job_status`，直到 `state` 为 `ok`/`failed`，resolve 最终的作业对象；每次拿到状态都调用 `on_update(job)`。
  `job_start` 返回 `BUSY` 且带 `job` → 改为轮询那个正在运行的作业（结果中 `attached: true`），不报错；
  其他失败（`USAGE`、`RPC_FAILED`、`TIMEOUT`、`job_status` 返回 `JOB_NOT_FOUND` 等）→ resolve 该失败对象并停止；总时长超过 `ap.TIMEOUTS.job`（默认 620 秒，作业上限 600 秒）→ `{ ok: false, code: "TIMEOUT" }`。
- **菜单**：服务 → Aether Proxy（显示名，2026-10-20 起；之前为 `aether-proxy`）为父节点（`firstchild`），下设 8 个子页面：概览 `overview`、节点 `nodes`、订阅 `subscriptions`、访问控制 `access`、
  规则与 DNS `rules`、高级 `advanced`、更新 `updates`、日志 `logs`（顺序同 10「LuCI 页面」表；2026-10-25 r18 起高级在更新之前、日志最后，T10.64），视图 `aether-proxy/<名称>`，都依赖 ACL `luci-app-aether-proxy`。
  T8.3 只建空页面（标题 + 「此页面尚未实现」），各页面的卡再填内容；概览保留现在的版本显示，改用 `ap.call('version')`。
- 写法跟随 LuCI 自身代码（`'use strict'`、`'require …'`、`baseclass.extend`/`view.extend`）。界面文字一律 `_()`，中文翻译写进 `po/zh_Hans/aether-proxy.po`。

### 页面脚本过期检测（2026-10-20 定，T10.12；跨页面问题 X9）

**问题**：LuCI 给 `L.require` 的模块地址加 `?v=<资源版本>`，uhttpd 对静态文件不发 `Cache-Control`。官方主题的资源版本含包数据库的修改时间，装包后会变；
第三方主题自己定这个参数（H28K 的 proton2025 写死主题版本，argon-plus 只用 luci 版本），**升级本应用后浏览器会继续用旧脚本**。
r8 窗口（2026-10-20）中概览页组件两行一直「–」、更新页「检查更新」一直置灰且请求没到 rpcd，都与旧脚本吻合（后端经 ubus 直接调用正常）。仓库所有者定（2026-10-20）：不绕过 LuCI 的缓存机制，**检测并提示**。

- **版本写进两个文件**：`luci-app-aether-proxy/Makefile` 定义 `Build/Prepare/luci-app-aether-proxy`（luci.mk 在 `Build/Prepare` 中调用 `Build/Prepare/$(LUCI_NAME)`，24.10 与 25.12 的 luci.mk 都有，2026-10-20 核对），
  在构建目录中把 `@@VERSION@@` 替换为 `$(PKG_VERSION)-r$(PKG_RELEASE)`，两个文件：`htdocs/luci-static/resources/aether-proxy/common.js`（模块常量）与新文件 `htdocs/luci-static/resources/aether-proxy/build.json`（`{ "version": "@@VERSION@@" }`）。
  源码里保留占位符（与 `aether-proxy` 包的 `const.uc` 同一做法）。
- **比较的是同一个包里的两个文件**，不和后端 `version` 比：更新页可以分别升级 `aether-proxy` 与 `luci-app-aether-proxy`，两者版本不同是正常的；而 `common.js` 与 `build.json` 总是一起安装，不一致只可能是浏览器缓存了旧的 `common.js`。
- **检测**（`common.js` 在模块加载时做一次，每次打开页面都会经过它，各页面不用改）：
  - 常量仍是占位符（源码直接拷贝、宿主机测试、开发预览）→ 不检测。
  - 否则用 `fetch(<build.json 的地址>, { cache: 'no-store' })` 取 `build.json`（静态文件，不经 rpcd，不占 `ap.call` 的并发名额；地址用 `L.resource('aether-proxy/build.json')`）。
  - 取不到、不是 JSON、没有 `version` → 不提示、不报错（只 `console.warn`）。
  - 两个版本不同 → `ui.addNotification(null, E('p', …), 'warning')` 一次：
    「页面脚本已过期：已安装 <build.json 的版本>，浏览器仍在使用 <常量的版本>。请清除浏览器缓存后刷新页面（部分第三方主题升级后不会自动更新页面脚本）。」
- 更新页升级 luci 包成功后的提示（「页面文件可能已变化，请刷新浏览器」）不变；刷新后若仍是旧脚本，本检测会给出上面的横幅。
- 检测代码本身在 `common.js` 里，所以**从带有它的版本开始**才有效：浏览器里缓存的若是 r8 及以前的 `common.js`，它没有这段代码，不会提示（这些版本升级时仍需手动清缓存）。
- 这只能发现 `common.js` 本身过期的情况；其他脚本单独过期而 `common.js` 是新的，概率很低（同一次升级、同一个缓存策略），不另做。

### 页面卡的写法（2026-10-16 定，T8.4 起）

- 页面要显示的内容由**纯函数**计算：每个页面一个模型模块 `resources/aether-proxy/model/<页面>.js`（`baseclass.extend`，不发请求、不碰 DOM），
  输入是 rpc 的返回值与 UCI 数据，输出是页面直接渲染的「视图模型」（文字已翻译、状态已分类、按钮是否可用已算好）。用 `tests/luci/` 的加载器在 node 中测试。
- 视图 `view/aether-proxy/<页面>.js` 只做三件事：取数据（经 `ap`）、调用模型、用 LuCI 的 `E()`/`ui` 渲染。视图里不写判断业务含义的逻辑。
- 自动刷新一律 `ap.poll`，长任务一律 `ap.run_job`，所有 rpc 经 `ap.call`。
- **先出页面，后填数据**（2026-10-20 定，跨页面问题 X4；T10.10 起逐页套用，看到哪一页改哪一页）。
  依据（H28K，规则与 DNS 页，DevTools 实测）：页面框架约 0.3 秒就绪，之后 `load()` 里的 5 个 rpc 分 4 轮依次完成，共约 1 秒才开始渲染；
  LuCI 会把同一时刻发出的 rpc 合成一个 HTTP 请求，但 rpcd 逐个处理，加上 `ap.call` 同时在途 ≤ 2，慢的调用会挡住整页。规则：
  1. `load()` 只取**决定页面结构与表单内容**的数据：UCI（`uci.load`）、少量必须先知道才能画出页面的值。其余 rpc（列表内容、状态表、清单之类）不放进 `load()`。
  2. `render()` 立即返回完整结构；每个后填的区域先放占位文字「读取中…」（与概览页组件表相同的 msgid）。`render()` 返回后再按**页面上从上到下的顺序**经 `ap.call` 取数，
     每个回复到达只更新自己的区域（不重建整页、不动用户正在操作的控件）。
  3. **依赖后填数据才能安全操作的控件**，在数据到达前不可用：例如名单的文本框与「保存名单」——还没读到原内容就保存，会用空内容覆盖用户已有的名单。读取失败时保持不可用，并在该区域显示失败文字（原有的错误显示），刷新页面可重试。
  4. 不依赖这些数据的控件（表单、作业按钮）照常立即可用。
  5. 占位文字、失败文字由模型给出；视图只负责「先放占位、回来再填」。


### 概览页（2026-10-16 定，T8.4）

**`status` 新增 `notices`**（命令行在每次调用时现场检测，只读、不记事件；`status` 为此读取配置，接受 `--confdir`、`--sys-root`、`--bin-dir` 测试选项）：
`notices` 是数组，每项 `{ "code": "<事件码>", "args": { … } }`，没有就是空数组：

| code | 条件 | args |
|---|---|---|
| `COMPONENT_MISSING` | `xray` 或 DNS 引擎（id `dns`）按 01「组件二进制的查找顺序」找不到（与 `check` 用同一个查找函数） | `component` |
| `UPDATE_AVAILABLE` | `updates.json` 中某个包 `newer == true`；`aether-xray` 在 `update.xray_auto == 'off'` 时不提示 | `package`、`available` |
| `IPV6_PRESENT` | `main.lan_ifaces` 中某个接口在 `/proc/net/if_inet6` 有全局地址（scope 字段为 `00`） | `iface` |
| `DNSMASQ_EXTRA_SERVERS` | dnsmasq 生成的配置与 confdir 中（除自己的片段外）存在 `server=` 行——与启动时 `apply` 的检测相同，把检测部分抽成不记事件的共用函数 | `servers`（数组） |
| `CONFLICT_ENABLED` | `main.enabled=1`，且 04「与其他代理插件的冲突」表中某插件没在运行、init 脚本存在且「配置里启用」（2026-10-24 加；r16 后不再看开机自启，04） | `plugin`（冲突名）、`boot`（开机自启是否开着，bool）、`configured`（配置里是否启用，bool） |

`notices` 沿用已有的事件码（`UPDATE_AVAILABLE` 原本是 `update check` 的事件），但 `status` 只返回、不写事件日志；`notices` 中的 args 以上表为准。

**页面内容**（模型 `model/overview.js` 计算，视图渲染）：
- 状态：`state` 的中文名（`stopped` 已停止、`starting` 启动中——`waiting_network` 为真时显示「等待网络」、`running` 运行中、`degraded` 降级、`failsafe` 故障放行、`error` 启动失败、`stopping` 停止中——2026-10-23 r14 加，2026-10-24 r16 由「正在停止」改为「停止中」），
  `dns_failsafe` 为真时另显示「DNS 已回退到原配置」；进入当前状态的时间（`since`，显示为「x 分钟前」之类的相对时间）；`last_error` 不为空时显示事件码。
- DNS 级别 `dns_tier`；当前节点：用 UCI 中该节点的 `label`，找不到就显示段名，另附 `node_ip`。
- 最近一次健康检测：`last_probe.ok` 为真显示「正常，<latency_ms> ms」，为假显示「失败」，没有就显示「尚未检测」，附相对时间。
- 组件版本：固定显示本程序、`xray`、逻辑组件 `dns` 三行的名称、版本、路径；DNS 行显示「DNS 引擎」。
  `dns` 优先，旧后端没有该键时回退 `chinadns-ng` 兼容别名；不把引擎名当组件名。
  `engine` 表示物理引擎（`aether-dns` / `chinadns-ng` / `null`），字段缺失时才按 path 的 basename 兜底，
  仍无法识别则为未知。aether-proxy 自身版本取 `version` 方法，页面加载时取一次。
- 待处理提示：`notices` 每项一条中文提示（`IPV6_PRESENT` 用 03 的原话；其余各写一句并带上 args）。
- 按钮：启动、重启、停止，按状态决定是否可用（`stopped`/`error` 时只有启动可用；其他状态启动不可用）。停止用 `cbi-button-negative` 并要求确认（「停止后所有流量直连」）。
  点击后经 `ap.call('service', …)`，1.5 秒后立即刷新一次，其余靠定时刷新；返回 `ok: false` 时用 `ui.addNotification` 显示 `code` 与 `detail`。
- 每 5 秒经 `ap.poll` 刷新 `status`；`version` 与 UCI 只在页面加载时取一次。
- 本页之后升级为 Dashboard（见下方「Dashboard：概览页升级」，2026-10-17 定），历史曲线不做。

**启用开关**（2026-10-16 补，T8.11a）：T8.4 漏了 `main.enabled`（默认 `0`）。init 的 `start_service` 在它为 `0` 时直接返回成功，所以全新安装后点「启动」没有任何效果，页面也没有提示。
- 状态区上方加「启用」开关（复选框或 `ui.Checkbox`），值取页面加载时读到的 UCI `main.enabled`。切换后 `uci.set('aetherproxy', 'main', 'enabled', '1'|'0')`、`uci.save()`、
  `ui.changes.apply(true)`（与节点页「设为当前」相同，带回滚确认）。init 已注册 reload 触发器：打开即启动、关闭即停止（04「重载」），页面不另调 `service`。
  开关下方一句说明：「启用后开机自动启动；关闭会立即停止服务，所有流量直连」。
- `enabled` 为 `0` 时「启动」「重启」不可用，显示下述启用提示；「停止」仍按状态决定（服务可能是在关闭开关前就在运行的）。
  `enabled` 为 `1` 时按钮规则与原来相同。
- 「停止」的确认文字改为：「停止后所有流量直连。这只是暂时停止：重启路由器或下次保存本服务的设置时会再次启动；要长期停用请关闭『启用』。」
  （服务没在运行时，reload 触发器会执行 `start`，见 04「重载」。）
- 模型的按钮函数增加 `enabled` 参数；提示文字与确认文字也由模型给出。

**启用开关的三档提示（T16.44）**：服务未启用时，概览页根据已有节点和已应用的节点显示横幅：

- **无节点**：「还没有节点：先在『节点与订阅』添加订阅或导入分享链接，然后启用服务」。点「打开节点与订阅」进入节点页。
- **有节点、未选择并应用**：「已有 N 个节点：请先选择一个节点并应用，再启用服务」。可直接在概览页选择节点并点「应用」，也可点「打开节点与订阅」进入节点页。
- **已选择并应用节点**：「服务未启用：打开『启用』开关后会自动启动」。直接打开开关即可，不显示入口链接。

前两档的禁用开关使用与横幅相同的悬停提示。开关可用性判定不变；服务已启用时不显示此横幅。

### 概览页切换遮罩（T10.71）

以下取代本文历史段落中的节点页「设为当前」及概览页切换后的通知流程，后端原子/锁语义不变。

- 无当前节点时，节点下拉显示空值「未选择」，应用禁用；服务未启用时，「启用」禁用并显示上面的分档提示。服务未运行时，应用只保存节点/模式，之后可启用。
- 仅概览页「应用」创建遮罩；外部切换仍只用原横幅。遮罩期间禁用所有动作（含 Stop、Refresh、下拉、启用及重试按钮）。
- `switching` 不可关闭；本次匹配的 reload 成功 → `success`，刷新 UCI/status，2 秒后关闭。预检/提交失败（`committed:false`）→ `preflight-failed`，可关闭、不回滚。`committed:null` 或缺失按结果不确定处理。
- 已提交且重载失败 → `rolling-back`；仅使用返回的 `previous` / `previous_mode`。回滚前重新读 UCI，节点/模式不是本次目标时不覆盖。回滚调用 `node_use` / `mode_use`，并等待自己的 reload 结果；成功 → `rolled-back`，2 秒关闭；失败 → `rollback-failed`，可关闭、保留横幅。
- 60 秒期限独立于 RPC/轮询。超时可关闭并保留横幅，不根据超时猜测失败、不盲目回滚；关闭后恢复动作。当前 RPC 无法恢复未设置的旧节点/模式时保守报回滚失败，不猜旧值。页面关闭或断网不保证恢复。
- 每次 reload 完成在 `state.json` 发布 `last_reload { at, target_node, target_mode, ok, error }`。`at` 为含小数的 Unix 秒；失败 `error` 为非空诊断字符串，成功为 null。页面只接受开始之后、target 两项匹配的本次结果，且仅 `ok === true` 判成功；既有记录、失败的 status 读取均不算成功。读配置前已失败时 target 无法确定，写 null，页面保守超时。运行态字段不被 completion 替换。
- **端口范围纳入一次应用事务（T16.70）**：`node use <id> [--mode <mode>] [--port-scope <all|common|common_extra>]` 与 `mode use [<mode>] [--port-scope <all|common|common_extra>]`（仅改范围可直接 `mode use --port-scope <scope>` / `mode_use({ port_scope })`，不借用当前运行节点或模式凑参）在同一次隔离暂存与原子发布中仅写入实际变化的 `main.node`、`main.mode`、`main.port_scope`，未变化字段不额外写入，运行中仅重载一次，不触碰、不提交也不清理无关 LuCI 会话草稿。概览页「应用」不再调用 `uci.set`/`uci.save`/`ui.changes.apply(true)`；带 `port_scope` 调用返回 `port_scope` 与 `previous_port_scope`（原值未设置时按默认 `all` 返回），失败回滚前同步校验三项归属并按返回旧值仅恢复本次修改项；不传 `port_scope` 时保持原有 CLI/RPC 返回结构完全兼容。

### 节点页（2026-10-16 定，T8.5；T10.71 移除切换入口）

- 列表用 LuCI 的 `form.GridSection`（`aetherproxy` 的 `node` 段），一行一个节点，列：名称（`label`）、地址（`address:port`）、协议/传输/安全层（如 `vless / ws / tls`）、
  来源（`手动` 或订阅的 `name`，找不到订阅就显示段名）、标记（当前节点、`stale`）、**TCP 可达／延迟**（[07](07-probe.md) 的列名）。
  检测结果的文字：段名在 `pending` 中 → 「检测中」；有结果且 `ok > 0` → 「<median_ms> ms（<ok>/3）」；`ok == 0` → 按 `error` 显示「解析失败」「超时」「拒绝连接」「不可达」「其他错误」；没有结果 → 「未检测」。
  TCP 成功结果按 `median_ms` 独立着色：`0 ≤ ms < 100` 绿（`ok`）、`100 ≤ ms < 200` 黄（`warn`）、`ms ≥ 200` 红（`error`）；无效值仍为未知，加载、检测中、失败的处理不变。概览真实延迟（自动与手动）仍为 `≤200` 绿、`≤800` 黄、`>800` 红；同一 `200 ms` 在节点页为红、概览为绿。
- 每行的操作：「检测」（只测这一个）、编辑（GridSection 自带的模态框）、删除（`cbi-button-remove`，要确认；**当前节点不能删除**，提示先在概览页切换）。保留「使用中」标记，表格上方提示“切换节点请到概览页选择后点『应用』”。
  列表上方：「检测全部」、导入 URI。
- 检测：`ap.run_job('probe_nodes', [<段名>…])`（全部检测时为空数组）；作业进行中每次 `on_update` 后取一次 `probe_results` 并刷新检测列，同时显示进度「检测中 <done>/<total>」；
  作业期间两个检测按钮不可用。页面加载时取一次 `probe_results`。
- 编辑模态框：`label`、`protocol`、`address`、`port`，以及按 `protocol`、`transport`、`security` 显示的字段（05「`config node`」，用 `depends`）；`source`、`stale`、`match_*` 不显示、不可改。
  来自订阅的节点在模态框顶部提示「此节点来自订阅，下次更新订阅时修改会被覆盖」。保存走 `form.Map` 的标准流程。
- 导入 URI：一个多行文本框，每个非空行一个 URI，逐个调用 `ap.call('node_import', { uri })`（顺序执行），完成后汇总「新增 x 个，已存在 y 个，失败 z 个」，失败的列出行号与原因；
  有新增时重新加载页面数据。
- 模型 `model/nodes.js` 负责：每行的显示文字、标记、可用的操作（设为当前、删除是否允许）、检测列文字、进度文字、导入文本的拆行与结果汇总。

**节点页修正**（2026-10-21 定，T10.19；r9 窗口前端第 7、8、9 条）：
- **每行操作**：不再按下标取 LuCI 自带的按钮（原来假定「[0] 编辑、[1] 删除」，而这个表格自带的只有「删除」——普通行多出 `undefined` 文字，当前节点行留下的正是「删除」）。
  改为按 class 找：`cbi-button-remove` 是删除，其余自带按钮原样保留；当前节点行去掉删除按钮。测试替身照 LuCI 的真实结构（自带按钮放在 `td` 最后一个子元素里，只有删除）。
- **检测时立即显示**：点某行「检测」后，该行检测列立即显示「检测中…」，不等第一次轮询（TCP 检测很快时作业会在第一次轮询前结束，原来看不到「检测中」）。「检测全部」同样先把所有行设为「检测中…」。
- **去掉段名列**：节点是具名段，LuCI 会在最前面多画一列（表头「名称」，内容是 `n_…` 段名），与节点名「名称」列重名，段名对用户也没有用处 → `s.anonymous = true` 不显示该列（编辑、删除、导入不受影响）。
- **操作列不折行**：操作列的按钮放在 `display:flex; flex-wrap:nowrap; gap:0.25em; align-items:center` 的容器里（按钮文字 `white-space:nowrap`），「设为当前」「检测」「删除」排成一行。

### 订阅页（2026-10-16 定，T8.6）

**`sub status`**：只读，输出 `{ "ok": true, "subs": { "<段名>": <sub.json 中该订阅的记录> } }`（[06](06-nodes-subscription.md) 第 7 步的格式）；读不到配置 → `{ "ok": false, "code": "CONFIG_INVALID", "detail": "cannot load configuration" }`，退出码 2（只输出配置中仍存在的订阅，没有配置就无从判断，2026-10-17 定）；
`sub.json` 不存在或损坏 → `{ "ok": true, "subs": {} }`，不记事件（页面会在更新后读取）。只输出配置中仍存在的订阅。

**页面**（模型 `model/subscriptions.js`，视图 `view/aether-proxy/subscriptions.js`）：
- 列表用 `form.GridSection`（`subscription` 段），列：名称（`name`，没有就显示段名）、地址（默认遮蔽为 `协议://主机/…`，避免截图或投屏时泄露令牌）、启用、更新间隔
  （`interval_hours`，0 显示「仅手动」）、经由（`fetch_via`）、最近一次结果。
- 点击订阅的地址单元格（或聚焦后按 Enter / 空格），会在原处以纯文本显示完整 URL；再次操作即收起。
  切换不保存、不发送请求；表格重绘或刷新页面后恢复遮蔽。节点列表不受影响。
- 最近一次结果（来自 `sub_status`）：没有记录 →「尚未更新」；`error` 为空 →「成功，<nodes> 个节点」；否则显示事件码对应的文字（`SUB_FETCH_FAILED` 下载失败、`SUB_DECODE_FAILED` 解码失败、
  `SUB_FORMAT_UNSUPPORTED` 格式不支持、`SUB_NO_VALID_NODES` 没有可用节点、`SUB_APPLY_INVALID` 应用后配置无效、`SUB_PROXY_UNAVAILABLE` 代理不可用、`SUB_SHRANK` 节点数骤减；未知码原样显示）；
  附相对时间（`last_attempt`）。`skipped` 不为空时另起一行「跳过 <总数> 个：<原因> <数量>、…」，原因用中文（`malformed` 格式错误、`unsupported_scheme` 不支持的协议、
  `unsupported_transport` 不支持的传输、`unsupported_security` 不支持的安全层、`ss_plugin` 带插件的 SS、`vmess_alterid` VMess alterId 非 0；未知原因原样显示）。
- 操作：每行「立即更新」（`ap.run_job('sub_update', [<段名>])`）、编辑、删除；列表上方「全部更新」（`ap.run_job('sub_update', [])`）。作业进行中两类更新按钮都不可用，
  结束后显示作业结果中每个订阅的「新增 / 更新 / 失效 / 恢复 / 移除」数量（[06](06-nodes-subscription.md) `sub update --json` 的字段），并重新读取 `sub_status` 与页面数据。
- 编辑模态框：`name`、`url`（`password` 样式，可点开查看）、`enabled`、`interval_hours`、`fetch_via`、`user_agent`。
- **新增**：GridSection 自带的添加会生成匿名段，不符合 `^s_[0-9a-f]{8}$`。改为自定义「添加」：用 `crypto.getRandomValues` 取 4 字节生成段名（与已有段名冲突就重取），新建段后打开编辑模态框。
  生成段名的逻辑在模型里（随机字节由视图传入，便于测试）。
- **删除**（`cbi-button-remove`，要确认，确认框写明会一并删除多少个节点）：同时删除 `source` 为该订阅的节点；其中被 `main.node` 引用的那个**不删**，改为 `source manual`、`stale 0`，
  并在确认框中说明。删除计划（要删的节点、要改为手动的节点）由模型计算，视图按计划调用 `uci.remove`/`uci.set`，之后由用户「保存并应用」。

### 访问控制页（2026-10-16 定，T8.7）

- 页面是一个 `form.Map('aetherproxy')`：上方 `main` 段的 `unlisted_policy`（「跟随全局模式」/「直连」），附 [02](02-dataplane.md)「主机策略模型」中与 helloworld 三种方式的对照说明；
  下方 `form.GridSection('host')`（匿名段，可增删），列：启用、名称、IP（`DynamicList`，IPv4 或 CIDR）、MAC（`DynamicList`）、策略（`follow` 跟随 / `direct` 直连 / `proxy` 代理）、游戏模式（`udp`，`policy` 为 `direct` 时不显示）。
- **MAC 下拉**：用 LuCI 的 `network.getHostHints()`（`'require network'`）取 DHCP 租约与邻居表，作为 MAC 输入框的候选（显示「MAC（主机名，IP）」）。ACL 的 read 增加 `luci-rpc` 的 `getHostHints`。
- **保存前校验**：LuCI 未应用的修改保存在 rpcd 的会话目录里，命令行看不到，所以页面自己做一次与命令行**相同规则**的预检；最终仍以命令行（daemon 启动、`check`）的校验为准。
  在「保存」「保存并应用」时先 `map.parse()`，再用 `uci.sections('aetherproxy', 'host')` 取全部主机交给模型；有错误就用 `ui.addNotification` 列出并**中止保存**。规则与 `lib/config.uc` 的 `check_hosts` 一致：
  1. `ip` 与 `mac` 至少填一个；2. `policy=direct` 时 `udp` 必须为 0；3. 不同主机之间出现完全相同的 IP/CIDR（`x` 与 `x/32` 视为相同）或 MAC（不区分大小写，`-` 与 `:` 视为相同）→ 错误；**停用的主机也参与**；
  4. 格式：IP 为 IPv4 或 CIDR（前缀 0–32），MAC 为 6 组十六进制。
- **重叠提示**（不阻止保存）：不同主机的 CIDR 互相包含、且策略不同 → 提示「<A> 与 <B> 重叠，按 直连 → 代理 → 跟随 的顺序生效」（02「冲突校验」）。
- 模型 `model/access.js` 负责：规则 1–4 的校验（返回带主机名称或序号、字段的错误列表）、重叠提示、MAC 候选的显示文字与去重、策略与 `unlisted_policy` 的中文。

### 规则与 DNS 页（2026-10-16 定，T8.8）

**`data status`**：只读，不记事件。输出 `{ "ok": true, "checked": <updates.json 的 checked，没有为 null>, "items": { "<名称>": { … } } }`，五个数据项（[08](08-updates.md)「数据格式」）各一项：
`source`（`downloaded`：`/etc/aether-proxy/data/<名称>.txt` 存在；否则 `baseline`）、`version`（本机内容哈希的前 12 位，哈希按 08「本机数据的哈希」）、`lines`（非空、非注释行数）、
`updated_at`（`downloaded` 时为数据文件的修改时间，`baseline` 时为 `null`）、`changed`（`updates.json` 中该项有 `sha256` 时，**现场**比较本机数据的哈希（08「本机数据的哈希」那个函数）与它，不同为 `true`；
没有 `sha256`（旧版本写的文件）时退回该项的 `changed`；没有检查过为 `null`。2026-10-21 改，r9 窗口：原来只用检查时算好的 `changed`，数据更新后仍显示「有更新」）。

**先出页面**（2026-10-20 定，T10.10；按「页面卡的写法」中的「先出页面，后填数据」）：
- `load()` 只 `uci.load('aetherproxy')`。模式、DNS 表单照常渲染。
- 四个名单：文本框先不可用、占位文字「读取中…」，「保存名单」不可用；`list_file` 回来后填入内容、两者变为可用。失败 → 文本框与按钮保持不可用，按钮下显示原有的失败文字（`save_result` 的错误显示）。
- 规则数据表：先显示「读取中…」，`data_status` 回来后按原规则填表；「立即更新」按钮一开始就可用（作业结束后照旧重新取 `data_status`）。
- 取数顺序：`list_file` 四次（按页面顺序），然后 `data_status`（它最慢，约 0.4 秒，放最后不挡名单）。
- 预期（H28K）：页面约 0.4 秒出现，名单约 0.6 秒可编辑，规则数据表约 1.1 秒填好。

**名单改为标签页**（2026-10-21 定，T10.21；r9 窗口前端第 5、6 条）：
- 四个名单（直连域名、代理域名、直连 IP、代理 IP）放进一组标签页，用 LuCI 的标准写法：每页一个 `E('div', { 'data-tab': <名称>, 'data-tab-title': <标题> })`，插入文档后调用 `ui.tabs.initTabGroup(<这组 div>)`。
  每页里是该名单的文本框、「保存名单」按钮与保存结果（「先出页面」的读取中、失败、可用规则不变）。模式与 DNS 表单、规则数据表、「立即更新」在标签页之外。
- 「立即更新」的结果中，已更新、未变化、失败三类里为空的那一类不显示（原来会出现单独一行「失败：」）。

**`data status` 的行数改用 grep**（2026-10-20 定，T10.7）：仓库所有者反映本页载入慢。H28K 实测（0.2.0-r6，服务未启用）：`data_status` 约 1.45 秒，`list_file` 每次约 0.28 秒，
本页载入共约 2.6 秒（rpcd 串行处理）。`data_status` 的时间几乎全在用 ucode 逐行数 `chnlist.txt`（1.36 MB、约 10 万行，单这一项约 1 秒）；同一台机器上 `grep`/`wc -l` 约 40 毫秒、5 个文件的 `sha256sum` 共约 30 毫秒。
- 行数改为**一次** `sys.run`：`grep -H -c '^[ <TAB><CR>]*[^ <TAB><CR>#]' <5 个文件的完整路径>`（`<TAB>`、`<CR>` 是实际的制表符与回车字符；超时 5 秒、`quiet`）。
  直接匹配数据行，而不是 `-v -E '^[ <TAB><CR>]*(#|$)'`：busybox 的正则对后者慢一倍（H28K 上 chnlist 180 对 370 毫秒，T10.7 复审实测后改）。
  语义与原来相同：去掉行首的空格、制表符、回车后为空或以 `#` 开头的行不计（原实现是 `trim` 后判断；行尾的空白不影响结果）。
- 输出每行 `<路径>:<数>`，按路径对回各数据项（用 `-H`，单个文件时也带路径）。退出码 0、1 都是成功（1 表示所有文件都没有计入的行）；其他退出码、超时、输出缺项或不是数字 →
  整个调用返回 `{ "ok": false, "code": "CMD_FAILED", "detail": "grep exit <码>" }`（退出码 1，不记事件，与本命令其他失败一样只返回）。
- 其余字段（来源、版本、更新时间、`changed`）不变。H28K 实测（2026-10-20，T10.7 合并后）：`data status` 1.42 秒 → 0.76 秒（`-v -E` 写法），改为直接匹配后约 0.58 秒；
  剩下的主要是整个入口的模块加载（约 0.25 秒，X5）、5 个文件的哈希（约 0.1 秒）与 grep（约 0.2 秒）。
- 不合并 4 次 `list_file`（仓库所有者定，2026-10-20）：每次调用的固定开销由 X5 统一处理。

**页面**（`form.Map('aetherproxy')`，模型 `model/rules.js`）：
- **模式**：`main.mode`（`bypass_cn` 绕过大陆、`gfw` 仅代理被墙网站、`global` 全局代理），各附一句说明。
- **自定义名单**：四个文本框——直连域名、代理域名、直连 IP、代理 IP（`list_file` 读取）。每个文本框下有自己的「保存名单」按钮（`save_file`；与表单的保存分开，名单不进 UCI）。
  保存返回 `CONFIG_INVALID` 时，在该文本框下列出 `errors` 的行号与原文；成功时显示「已保存」或「内容未变化」，`reload` 为 `failed` 时提示「已保存，但重载失败」。
- **DNS**：`dns` 段的 `china_dns`、`trust_dns`（1–2 个）、`direct_dns`、`allow_china_fallback`、`dns_probe_domain`（`dnsmasq_instance` 放在高级页）。
  这几个字段用模型做与命令行**相同规则**的格式校验（`lib/config.uc` 的 `upstream`、`lib/net.uc` 的 `ipv4`、`domain`），作为 LuCI 选项的 `validate`；理由同访问控制页。
- **可信 DNS 行对齐**（T16.153）：两个内部行标签左对齐并共用相同列宽，地址和协议各自起点一致；内部 flex 按字段实际可用宽度换行，输入与下拉不超过容器，不改外层原生表单标签和保存逻辑。兼容目标为 Proton2025、Argon、Design、Bootstrap；宿主机 DOM / 样式契约回归不替代四主题的真实浏览器和设备验收。
- **规则数据**：表格列出五项的名称（中文）、来源（「下载」/「包内」）、版本、行数、更新时间（相对时间）、状态（`changed` 为真 →「有更新」，假 →「最新」，`null` →「未检查」），以及上次检查时间；
  「立即更新」按钮 → `ap.run_job('update_data', [])`，结束后显示作业结果（`updated`/`unchanged`/`failed` 各项）并重新读取 `data_status`。

### 更新页（2026-10-16 定，T8.9b）

**T11.14 兼容链**：当应用条目 `bridge_required` 为真时，表中的可用版本与操作均只指向
`next_step.version`，按钮显示「先更新到 X（第 1/N 步）」（N 为 `steps_remaining`）。
页面/翻译入口也发起后端下一步，不下载 target 页面包；没有“一键最新”入口。
成功后再运行一次 `update_check` 并读取 `status`，提示刷新页面后继续下一步，不自动连装。
检查失败时清除旧按钮，允许用户重新检查；安装失败不继续任何步骤。
`BRIDGE_UNAVAILABLE` 或缺失下一步/资产时显示错误与原因，并禁用目标按钮。
无 compatibility 时保持下述原有行为。协议与 publisher 部署要求见 [08](08-updates.md)「有序 bridge 链」。

**B24 迁移（2026-10-31）**：软件包行、安装作业、确认框与唯一可手动回滚的包改为 `aether-xray`。
表下说明“旧 xray-core 不再由本应用更新，也不会自动卸载”；无新二进制时回退 `/usr/bin/xray`，显式 `main.xray_bin` 优先。
运行组件的键仍为 `xray`，概览现场组件与本页运行组件的路径/版本均按实际二进制显示，不以新包名推断运行路径。
旧页面仍可更新本应用与 LuCI 三包，但其 `xray-core` 行不再由新后端提供更新；无需修改冻结的兼容页面。

**`update check` 新增 `packages.<包>.previous`**：清单中该包 `previous` 对本机架构与包管理器有资产时为它的版本字符串，否则（`previous` 为 `null`、没有本机资产）为 `null`。
取法与 `update package --previous` 选资产相同（共用 `lib/update.uc` 已有的选资产函数），页面据此决定回滚按钮是否可用、显示回滚到哪个版本。

**数据来源**：只用已有接口，不加 rpcd 方法。页面加载时取一次 `status`（`updates_available` 即 `updates.json`，`components` 为运行中组件的版本）与 UCI；
每个作业结束后再取一次 `status`。不定时刷新。

**页面**（`form.Map('aetherproxy')`，模型 `model/updates.js`）：
- **软件包表**：`aether-xray`、`aether-proxy`、`luci-app-aether-proxy`、`luci-i18n-aether-proxy-zh-cn` 四行，列：名称、已安装（`installed`，`null` 显示「未安装」）、最新（`available`）、上一版（`previous`，`null` 显示「–」）、状态、操作。
  - 状态：`updates_available` 为 `null` →「未检查」（其余列显示「–」）；该包不在 `packages` 中 →「通道中没有」；`asset` 为 `null` →「本机不可用」（附 `arch`）；
    `installed` 为 `null` →「未安装」；`newer` 为真 →「有更新」；否则「最新」（按这个顺序判断，第一个成立的生效）。
  - 操作：「安装」（`installed` 为 `null` 且 `asset` 不为空）或「更新」（`installed` 不为空且 `newer` 为真）→ `ap.run_job('update_package', [<包>])`；
    「回滚到 <previous>」（`previous` 不为空且 `installed` 不为空且 `installed` 不等于 `previous`）→ 确认后 `ap.run_job('update_package', [<包>, '--previous'])`，按钮用 `cbi-button-remove`。
    确认框写明「将安装 <previous>，替换当前的 <installed>」；`aether-proxy` 与两个 luci 包另加一句「服务会重启」。
  - 更新 `aether-proxy` 或 luci 包成功后提示「页面文件可能已变化，请刷新浏览器」（luci 包换了视图与翻译，旧页面继续用缓存的脚本）。2026-10-25 起 `aether-proxy` 与 `luci-app-aether-proxy` 一起更新，结果文字与刷新提示见「B17：更新页显示「一起更新」的结果」（T10.67）。
  - 「组件更新」的**标题行**在标题右侧以较小字号显示手动安装和降级说明，窄屏换到标题下一行。块主体依次为：
    **状态行**（上次检查时间或「尚未检查」；进度、结果或错误同行，右侧为「检查更新」；窄屏可换行）→ **软件包表**。
    T16.120：状态行彻底移除通道链接，不重复显示 URL；后端 `updates_available.url` 保持原契约，页面模型不再透传。
- **运行中的组件**：`status.components` 中 `xray`、逻辑组件 `dns` 的版本（`null` 显示「未知」）与路径；
  DNS 行显示「DNS 引擎」，优先读 `dns`，旧后端没有该键时回退 `chinadns-ng`。
  `engine` 为物理引擎标识；仅字段缺失时按 path basename 兜底，无法识别或显式 `null` 为未知。
  说明按提供组件的软件包区分，不把逻辑组件名当作引擎或包名：
  - `aether-dns`：显示「由 aether-dns 包提供：本应用的发布通道不更新它。」，不插入 arch。
  - `chinadns-ng`：保留「不经发布通道自动更新：请在软件包页面从软件源安装或更新，或从发布页下载
    `chinadns-ng` 包（本机架构 <arch>）手工安装。」；没有 `updates_available` 时省略架构部分。
  - 未知：无说明。
  M4-02b2：概览页 `COMPONENT_MISSING` 的组件名与日志页共用 `model/conflicts.js` 导出的映射：
  `dns` 与历史 `chinadns-ng` 均显示「DNS 引擎」（复用 msgid `DNS engine`），
  `xray` 与未知 id 原样显示。两种 DNS id 都追加 chinadns-ng 包下载引导。
  文案参数来自 `status.notices[].args.component`，不按位置或引擎猜测；日志页两类组件事件同样映射
  `{component}`，`PRECHECK_FAILED` 的 `component:<id>` 去前缀后映射，仍归入「缺少」而非冲突/检查。
- **「检查更新」按钮** → `ap.run_job('update_check', [])`，结束后重新取 `status`。
- **作业期间**所有安装、更新、回滚、检查按钮都不可用（共用一把更新锁，[08](08-updates.md)「调度」）。
- **作业结果的文字**（模型计算）：
  - 检查：成功 →「检查完成」，附有更新的包数；失败按 `code`：`UPDATE_FETCH_FAILED` 连不上发布通道、`MANIFEST_BAD_SIGNATURE` 签名校验失败、`CONFIG_INVALID` 没有可用的通道地址；`BUSY` 另一个更新作业正在运行；`JOB_LOST` 作业进程意外退出；其他码原样显示并附 `detail`。
  - 安装/回滚（`update package` 的结果 `{ ok, package, from, to, rolled_back, code, detail }`）：`ok` 为真 →「<包> 已从 <from> 更新到 <to>」（`from` 为 `null` 时「已安装 <to>」）；
    `rolled_back` 为真 →「安装后检查失败，已回滚到 <from>」；`ok` 为假且未回滚 → 按 `code` 显示（`UPDATE_VERIFY_FAILED` 校验失败——有 `detail` 时附上、`NO_SPACE` 空间不足、`ARCH_UNSUPPORTED` 本机不可用，以及上面检查用的几个码），其他码原样显示。
  - `UPDATE_UP_TO_DATE` 优先于版本、companions 和刷新提示显示「已是最新：<包>」（msgid `Already up to date: %s`）；使用结果中的 `package`，缺失时使用发起更新的包名。
  - `PREREQ_MANUAL_REQUIRED` 显示「无法自动满足 DNS 引擎前置」（msgid `Cannot satisfy the DNS engine prerequisite automatically`），有 `detail` 时沿用失败原因的追加规则，不声称已安装。
  - 前置事务结果追加到原结果之后、刷新提示之前，成功、失败及 companions 均适用：
    - `installed` →「已先安装 DNS 引擎 aether-dns <version>」（msgid `DNS engine installed first: aether-dns %s`）。
    - `rolled_back` 且 `version` 非空 →「DNS 引擎已回滚到 <version>」（msgid `DNS engine rolled back to %s`）。
    - `rolled_back` 且 `version` 为 `null`（撤销首次安装）→「已撤销本次新装的 DNS 引擎」（msgid `New DNS engine install was undone`），不显示字面量 `null`。
    - `skipped` 或没有 `prerequisite` → 不增加文字，保留旧结果；`manual_required` 仅按上述失败码显示原因，未知 action 不追加文字。
- **升级事务作业结果契约**（M4-03b 后端字段；M4-03c 展示规则见上）：
  - `BRIDGE_INSTALLED`：本次桥接 backend 已安装成功，`steps_remaining` 是剩余步数；只处理一跳。
  - `PREREQ_MANUAL_REQUIRED`：`ok:false`，作业失败、退出码 1；前置引擎不能安全自动迁移，
    `detail` 包含备份二进制/已装元数据及验证恢复路径的人工指引，在任何安装之前拒绝。
  - `UPDATE_UP_TO_DATE`：`ok:true`，作业成功、退出码 0；引擎双条件满足且组内全部跳过，
    不安装、不重启、不产生 `UPDATE_INSTALLED`。
  - 只有**本次要安装的 backend 版本** ≥ `PREREQ_ENGINE_FROM_VERSION`（1.0.0）才产生前置事务；
    桥接取本次 `plan.next.version`，不取链终点。触发后成功或失败的 `result` 都有
    `prerequisite: { package, version, action }`，action 为
    `installed | skipped | rolled_back | manual_required`。含义及失败恢复见 [08「DNS 引擎前置事务」](08-updates.md)。
    下载/校验失败仍沿用既有码，必须同时看 `ok`、`code`、`detail`，不能只凭 action 判断成功。
    低于门槛的旧版更新完全保持原流程，**不产生 prerequisite 字段**；未知新增字段仍可被旧页面忽略。
- **更新策略**（`update` 段）：`xray_auto`（`off` 不提示、`notify` 只提示、`auto` 自动安装，各附一句说明；`auto` 的说明写明「只在运行正常时安装，同一版本只尝试一次，检查失败自动回滚」）、
  `data_auto`、`data_period`（daily / weekly / monthly，默认 daily）、`data_weekday` / `data_monthday`（原生 `MultiValue`）、`data_hour`（0–23）、`data_minute`（0–59，空表示 30，占位文字写「30」）、`channel_urls`（`DynamicList`）。
  T16.153：周期、日期、时间各保留原生 LuCI 表单行，不使用外层自定义列布局或固定标签宽度；标签与字段起点由当前主题决定。日期保持紧凑多选、摘要换行与有界滚动；daily 隐藏日期，关闭自动更新隐藏全部调度字段，未保存编辑和 retain / 校验语义不变。
  时间仅合并小时 / 分钟的展示，两项仍由原生选项校验和保存；分钟原生行始终隐藏。按钮与周期下拉共用紧凑宽度，并在挂载、重新启用和打开时从实际 select 同步高度、边框、圆角及主题外观。滚轮项明确使用 border-box 和零外边距 / 内边距 / 边框，保持两列等步长，00 与末项也能居中；键盘、触摸、保存与重置流程不变。不按主题名称分支。
  `channel_urls` 每项用模型做与命令行**相同规则**的校验（`lib/config.uc` 的 `url`：`http://` 或 `https://` 开头、主机部分非空、不含空白），作为 `validate`。列表删空时 LuCI 会删除该选项，命令行回到默认通道（05「`config update`」），所以不阻止保存，只在说明中写「留空则使用默认的发布通道」。
  T16.120：上方保留原生 `DynamicList` 编辑，自定义项沿用列表的原生编辑/复制操作，不生成通道超链接。
  默认 URL 在该字段已有说明处以可选中复制、可换行的纯文本展示，不只依赖无法选中的 placeholder；不新增只读配置字段。
  留空不设置 `default`，不改保存不写入，清空自定义列表则删除该项并回到默认通道；不因展示默认 URL 而写死地址。
  保存走 `form.Map` 的标准流程。

### 日志页（2026-10-16 定，T8.10）

只用 `events`、`log`、`log_clear` 与 T16.9 新增的 `log_truncate` 方法（后两者见下面的「页级工具栏」）。页面分两个标签：「事件」（默认）与「原始日志」（`ui.Tabs` 或两个按钮切换均可）。模型 `model/logs.js`。

**事件**：
- 取数：`ap.call('events', {})` 取全部（`events.jsonl` 最多 500 行，只含 notice 及以上），由模型在前端过滤，不按等级重复请求。
  勾选「自动刷新」（默认勾选）时经 `ap.poll` 每 5 秒重取一次；切到「原始日志」标签时停止轮询，切回再开始。
- 显示：**新的在上**。每行：时间（本地 `YYYY-MM-DD HH:MM:SS`）、等级（`error` 错误、`warn` 警告、`notice` 通知，三种颜色用 LuCI 现有的 `label` 样式区分）、事件码、中文说明。
  原始 `args` 不直接显示，放在该行的 `title`（悬停可见），便于排查。
- 过滤：等级（全部 / 错误 / 警告及以上 / 通知及以上，语义与命令行 `--level` 相同：该等级及以上）；事件码（下拉，选项为当前数据中出现过的事件码，按字母排序，外加「全部」）。两个过滤同时生效。
- `skipped` 大于 0 时在列表上方提示「有 <n> 行记录损坏，已跳过」。返回 `ok: false` 时显示 `code` 与 `detail`，列表保持上一次的内容。
- **中文说明**：每个事件码一个模板，`{参数名}` 换成 `args` 中的值。模板覆盖 [09](09-logging.md)「事件码目录」中等级为 notice、warn、error 的**全部**事件码（`CHILD_STARTED`、`CMD_RUN` 只在 syslog 出现，不需要）。
  参数值的显示：缺失 → `?`；数组 → 用「、」连接；对象 → `键 值` 用「、」连接（例如 `skipped` 的按原因计数、`steps`）；其他 → 原样。
  T16.14：`NODE_IP_UNREACHABLE`（warn）显示「节点 {node}：{address} 的候选地址 {ip}:{port} 不可达，保留当前 IP（来源：{source}，原始输出：{raw}）」；`NODE_IP_CHANGED` 显示「节点 {node} 的 IP 已从 {old} 变为 {new}（来源：{source}，原始输出：{raw}）」。两者新增 `source`（dns/lkg/literal）与 `raw`（最后一次 resolveip 原始 stdout，最多 512 字节），节点 ID 仍映射为名称，全部原始参数保留在悬停内容中。
  T16.17 事件表：`NODE_FAILOVER`（notice，`from/to/ip/reason`）→「节点故障自动切换：{from} → {to}（{ip}，原因：{reason}）」；`NODE_FAILOVER_FAILED`（warn，`reason`）→「节点故障自动切换失败：{reason}」。本卡仅增加事件模板，不增加界面控件。
  T16.85 事件表：`SUB_TOO_MANY_NODES`（error，`sub/detail`）→「订阅 {sub} 节点数超限：{detail}」（仅说明整份订阅超过节点上限，不回显原始链接或凭据）。本卡仅增加事件模板，不增加界面控件。
  模板只用参数，不另外翻译参数的值（例如 `reason`、`mode` 原样显示）。未知事件码 → 「<事件码> <args 的 JSON>」。
  `SERVICE_STARTED` 只显示耗时，不展开 `steps`（`steps` 仍在悬停的 `args` 里）。

**原始日志**：
- 来源下拉（全部 / aether-proxy / Xray / DNS，对应 `source` 的 `all`、`aether-proxy`、`xray`、`dns`）、行数下拉（100、200、500、1000、2000，默认 200）、「刷新」按钮。
  打开标签与点「刷新」时 `ap.call('log', { source, lines })`；不自动刷新（日志多时一次可能有几百 KB）。
- 内容用 `<pre>` 按原样显示 `text`，不做着色；失败显示 `code` 与 `detail`。
- UCI `main.log_level` 为 `debug` 时，在标签顶部显示 [09](09-logging.md)「logd 容量」的提示。

运维自检 `aether-proxy log stats [--json] [--run-dir <dir>]` 汇总子进程日志过滤器的会话计数，不读取或修改原始日志；详见 [日志设计](09-logging.md)「限流自检」。

**页级工具栏**（T16.10/T16.13，2026-11-17）：标题下方、标签行右端固定放「清空日志」与「截断到上次启动」两个按钮（两个标签下都可见，切标签不重建）。点击先弹确认框，然后分别调用 rpcd `log_clear` 与 `log_truncate`（无参数）；成功后让两个标签的在途请求失效并按当前标签刷新，失败在按钮下方显示一行错误。「截断到上次启动」只保留 `ts >= state.json.started_at` 的记录（旧状态文件没有该字段时退回 `since`），三个文件（`events.jsonl`、`raw.log`、`raw.log.1`）都处理，原地重写、不换 inode；命令行为 `aether-proxy log truncate [--since <epoch>]`。

### 高级页（2026-10-16 定，T8.11b）

`form.Map('aetherproxy')`，模型 `model/advanced.js`。字段以 [05](05-config.md) 为准，校验规则以 `lib/schema.uc` 与 `lib/config.uc` 为准（页面做与命令行**相同规则**的预检，理由同访问控制页；
测试逐个与 `check --no-precheck` 交叉核对）。不改命令行与 rpcd。分六个标签（`s.tab`）：

- **拦截**（`main` 段）：`lan_ifaces`（LuCI `tools.widgets` 的 `DeviceSelect`，`multiple`，至少一个；说明「拦截哪些入接口，通常是 br-lan」）、
  `quic_block`、`dns_hijack`、`ipv6_filter`、`filter_https_rr`、`fail_open`、`degrade_gfw`（2026-10-27 加，T10.68，见「B19」）、`sniffing`（`Flag`，默认值按 05）。每个开关一句说明，取自 05 的「说明」列；另外：
  - `extra_ports`（补充端口）：高级页始终可见，仅 common_extra 可编辑；其余两档置灰，已有值保留，切换档位后刷新页面生效。
  - `fail_open`：「关闭后，Xray 不可用时被代理的流量会中断，而不是改为直连」；
  - `dns_hijack`：「关闭后，自己指定了 DNS 的设备会绕过分流」；
  - `ipv6_filter`：「所有 AAAA 查询返回空结果，让设备只用 IPv4 访问；LAN 侧的 IPv6 地址分配不受影响」（03「IPv6」）。
- **LAN 显式代理**（T16.112，`main` 段）：SOCKS5 / HTTP 使用独立开关和端口（默认 1080 / 8080），共用 `proxy_username` / `proxy_password`。监听 IP 不手填：只读显示后端 `status.explicit_lan` 返回的逻辑 LAN 来源与当前候选；单地址自动使用，不存自动地址；多个候选只选一次 `proxy_address`，两协议共用。查询失败或无地址时双关仍能保存，任一启用则明确报错；启动/应用再次查询并校验，拒绝展示后已失效地址，不回退 `0.0.0.0`。旧两套凭据相同或只有一套非空可沿用；不同则不显示旧密码，要求显式选择来源或重新填写完整共用凭据。仅成功保存时收敛为一份，读取、校验失败和撤销不写回；关闭一项不清空共用凭据。密码默认遮蔽，保存前常显提示：「点击『保存』后、应用或撤销前，有权查看 LuCI『待应用更改』的人可能看到已修改的代理用户名和密码。」保留原生「保存 / 保存并应用 / 撤销」语义，不包装系统摘要、不提前提交密码、不使用全局 preload。插件自己的校验错误、日志和证据不回显凭据；不声称原生全局待应用摘要已脱敏。客户端主动填写路由器 LAN IPv4 和对应端口；HTTP 支持 CONNECT 到 HTTPS 目标，并非到代理的 TLS。仅供受控网络使用，可达性由现有防火墙决定。复用已有 status 方法增加最小只读字段，不新增 RPC 方法、不扩大 ACL，不改防火墙、透明代理和配置事务。
- **日志**：`log_level`（`error` 错误、`warn` 警告、`notice` 通知（默认）、`info` 信息、`debug` 调试；选 `debug` 时说明中带上 09「logd 容量」的提示）、`xray_log_level`（`error`、`warning`（默认）、`info`、`debug`）。
- **开机与检测**：`boot_wait_timeout`（0–600 秒，0 = 不等待）、`boot_check_targets`（`DynamicList`，`IPv4:端口`）；`probe` 段的 `url`（与更新页 `channel_urls` 相同的 URL 规则）、
  `expect_code`（100–599）、`timeout`、`fail_threshold`、`recover_threshold`、`node_timeout`、`node_concurrency`（都是不小于 1 的整数，与命令行一致，不另加上限）。
- **组件与 DNS 实例**：`xray_bin`、`chinadns_bin`（绝对路径、不含空白，留空 = 按 01「组件二进制的查找顺序」自动查找）、`dns` 段的 `dnsmasq_instance`（非空字符串，留空 = 自动）。

- **实验性功能**（T16.4，排在「组件与 DNS 实例」之后）：顶部说明功能仍在验证中、可能变化或移除，默认关闭；关闭时界面与正式版一致。清单来自纯函数 `model.advanced.experimental_features()`，当前只有「使用热力图」，写入原有 `stats.heatmap_enabled`，默认 `0`；不迁移旧值、不补写默认值。缺少 `stats` 节时保存先创建该节，切换开关只写该选项。

数值与列表项的校验由模型给出（作为各选项的 `validate`）：整数按命令行的规则（`lib/config.uc`：`^-?[0-9]{1,9}$`，前导零允许，空白与小数不允许）与上下限；`hostport`、`url`、`path`、非空字符串同命令行。
留空的可选字段（删掉选项 = 用默认值）不报错。

### Dashboard：概览页升级（2026-10-17 定，T8.12）

需求见 [backlog](backlog.md) B2。仓库所有者确认（2026-10-17）：**在现有概览页上升级**（菜单不变）；自动刷新间隔存在**浏览器 localStorage**（各浏览器各自记，不进 UCI）；**不做历史曲线**（留在 B2）。
原则不变：数据由命令行按需读取（不在后台采样），速率由前端用相邻两次读数相减得到。

**1. 流量计数（T8.12a）**：nft 表增加两个具名计数器与两条只计数的链（`render/nft.uc`）：

```
counter proxy_tx {}
counter proxy_rx {}
chain traffic_out { type filter hook output priority filter; policy accept; ip daddr @node_ip4 counter name proxy_tx }
chain traffic_in { type filter hook input priority filter - 2; policy accept; ip saddr @node_ip4 counter name proxy_rx }
```

路由器发往节点、节点发回路由器的全部流量（Xray 与节点之间的连接，含 UDP）分别计入。整表替换（启动、节点 IP 变化的 reload）会把计数清零，前端按「计数变小」处理。

**`aether-proxy stats`**（只读、不记事件；接受 `--run-dir`、`--sys-root`、`--bin-dir`）：

```json
{ "ok": true, "at_ms": 123456789,
  "proxy": { "tx_bytes": 0, "rx_bytes": 0 },
  "wan": { "dev": "eth1", "tx_bytes": 0, "rx_bytes": 0 },
  "connections": { "proxy": 0, "total": 0 } }
```

- `at_ms`：单调时钟毫秒（ucode `clock(true)`），只用于前端求差，不是时间戳。
- `proxy`：`nft -j list counters table inet aetherproxy`（`sys.run`，5 秒，`quiet`）中 `proxy_tx`/`proxy_rx` 的 `bytes`；表不存在、命令失败或缺计数器 → `null`。
- `wan`：`/proc/net/route` 中目的为 `00000000`、`Metric` 最小的那一行的接口（IPv4 默认路由），在 `/proc/net/dev` 中取它的接收字节（第 1 个数）与发送字节（第 9 个数）；没有默认路由或读不到 → `null`。
- `connections.proxy`：`state.json` 的 `node_ip` 不为空时，统计 `/proc/net/tcp` 中远端地址等于它、状态为 `01`（ESTABLISHED）的行，加上 `/proc/net/tcp6` 中远端为对应 `::ffff:` 映射地址的行；`node_ip` 为空或文件读不到 → `null`。
  （文件中的 IPv4 是小端序十六进制，如 `1.2.3.4` 写作 `04030201`。）
- `connections.total`：`/proc/sys/net/netfilter/nf_conntrack_count`；读不到 → `null`。
- 某一项读不到只让该项为 `null`，整个调用仍 `ok: true`；`--sys-root` 下的 `/proc/...` 路径按 sys-root 拼接（测试用）。
- rpcd 方法 `stats`（无参数，read，10 秒）。

**`aether-proxy stats history`**（B25 使用热力图的历史查询，T12.5；只读、不记事件、**不进入 5 秒轮询**，仅热力图卡片按需调用；接受 `--days N`、`--json`、`--confdir`、`--run-dir`、`--sys-root` 测试选项）：

```json
{ "ok": true, "enabled": true, "updated_at": 1790000000,
  "quota": { "bytes": 100000000000, "set_at": 1790000000 },
  "days": [ { "date": "2026-11-01", "tx": 123, "rx": 456, "observed": 3600, "healthy": 3500 } ] }
```

- 先读配置 `stats.heatmap_enabled`：关闭 → 恰好 `{ "ok": true, "enabled": false, "days": [], "quota": { "bytes": null, "set_at": null } }`（无 `updated_at`），且**不打开** `usage.json`；配置缺 `stats` 段同关闭。配置本身无效 → `CONFIG_INVALID`（退出码 2，与 `status` 相同）。
- `days`：只返回最近 N 个**有数据的日期**，按日期升序；条目只含 `date/tx/rx/observed/healthy` 五个字段。`--days` 取 1–183（缺省 183）；0、184、负数、非正整数、重复给出 → `USAGE`（退出码 2）。
- `updated_at`：`usage.json` 的写入时间（墙钟秒，来自 `usage.load`）。文件缺失、损坏或不可读 → `days: []`、`updated_at: null`，仍 `ok: true`（docs/b25-heatmap.md §5/§8：损坏按空历史处理，不报错、不阻塞；rpcd 不会因此失败）。
- 只读：不修改 `usage.json`、不触发 monitor/采样；`--run-dir` 仅接受不使用（与其他只读命令的参数面一致）。
- rpcd 方法 `stats_history`（参数 `{ days?: number }`，read，10 秒；`days` 非 1–183 的整数 → `USAGE`，缺省同 CLI 的 183；响应原样转发 CLI JSON）。
- T16.2：顶层增加 `quota: { bytes: <整数>|null, set_at: <epoch 秒>|null }`。旧文件缺字段、
  `quota:null`、`bytes:null` 或文件不可读时返回未设置；关闭时仍不读取文件，返回未设置的 quota。

**`aether-proxy stats quota [set <值>|clear]`**（T16.2，额度不进 UCI、不触发 reload）：

- 无动作参数显示当前额度；`set` 接受整数字节，或整数后缀 `G`/`GB`/`T`/`TB`。
  十进制 1 GB = 10^9 字节，1 TB = 10^12 字节；范围 1 GB–100000 GB（含端点），
  小数（如 `1.5G`）、非数字及越界值返回 `USAGE`，退出 2。
- `clear` 写入 `{ bytes: null, set_at: null }`；`set` 的 `set_at` 为当前 epoch 秒。
- 三类调用均支持 `--json`、`--sys-root`、`--run-dir`；成功输出
  `{ "ok": true, "quota": { "bytes": <整数>|null, "set_at": <epoch 秒>|null } }`，退出 0；
  写失败输出 `FS_FAILED`，退出 1。文件损坏/不可读按未设置返回并记录一次既有 `FS_FAILED` warn。
- 写入只改 `usage.json` 的 quota，保留 days、updated_at 和未知字段，使用 `sys.write_atomic`、0600。
  monitor 每次 flush 前重读文件，保留最新 quota 和其余顶层字段，只更新 days/updated_at。
- rpcd `stats_quota` 按复审决定移到 T16.3，与实际前端调用方一并接入；T16.2 不增加 rpcd 或 ACL。


**2. 立即检测与换节点后自动检测（T8.12b）**：
- **`aether-proxy probe now`**：读 `state.json`，`state` 不是 `starting`、`running`、`degraded`、`failsafe` → `{ "ok": false, "code": "NOT_RUNNING", "detail": "…" }`，退出码 1，不记事件；
  否则经 procd 向 daemon 发 SIGUSR1（`ubus call service signal '{"name":"aether-proxy","signal":10}'`，与 08 的 SIGUSR2 写法相同），失败 → `CMD_FAILED`（记事件），退出码 1；
  成功 → `{ "ok": true, "requested_at": <秒> }`。monitor 立即跑一轮代理健康检测，`last_probe.at` 随后更新。rpcd 方法 `probe_now`（无参数，write，10 秒）。
- **daemon**：reload 成功、且当前节点（`main.node`）或节点 IP 变了 → reload 结束后立即跑一轮 monitor（等同收到 SIGUSR1），切换节点后几秒内就有新节点的健康检测结果。

**3. 页面（T8.12c，在概览页上加，原有内容与规则不变）**：
- **刷新间隔（现行 T16.140）**：下拉「5 秒、10 秒、15 秒（默认）、30 秒、60 秒、关闭」，存 `localStorage` 的 `aether-proxy.refresh`（读写都包在 try/catch 中，读不到就用默认值）。旧 2 秒偏好仍显示并保留，其它有效旧值不变；新选择不提供 2 秒。改了立即按新间隔重建 `ap.poll`；「关闭」时停止常规轮询，另有「刷新」按钮手动刷新一次，启动与切换期间的 2 秒操作轮询不受影响。
  每次刷新先读 `status`，再发出 `stats`，统计请求不等配置同步完成才发出；手动与自动刷新共用在途请求以防重入。两种只读请求均用 `rpc.declare({ nobatch: true })`，保留公共最多两个并发的队列；仅对坏 JSON/无效消息帧最多恢复一次，沿用原 15 秒期限，离页不再恢复。写、权限和业务错误不重试，不修复框架自身的 `uci.changes`。
- **流量**：代理 ↑/↓、直连 ↑/↓、合计 ↑/↓ 的速率（↑ = 发送，`tx`）。速率 = 两次读数的字节差 ÷ `at_ms` 差；直连 = WAN − 代理（小于 0 按 0）。
  第一次读数、某项为 `null`、字节差为负（计数被清零或接口重置）、`wan.dev` 变了、`at_ms` 差不大于 0 → 该项显示「–」。单位按 1024 进位：`B/s`、`KB/s`、`MB/s`（保留一位小数）。
- **统计读取失败（现行 T16.140）**：有限恢复完成前保留前次有效显示；持续失败后流量区域显示本地化提示，速率与连接数显示「–」，不把旧统计伪装成实时数据，也不升级为全局 status 故障。保留最后有效采样基准，恢复成功后的首个样本按完整间隔计算平均速率，提示自动消失。
- **连接数**：代理连接、总连接（conntrack），`null` 显示「–」。
- **切换节点**：节点下拉（显示 `label`，当前节点预选）加「切换」按钮 → `uci.set('aetherproxy', 'main', 'node', <段名>)`、`uci.save()`、`ui.changes.apply(true)`（与节点页「设为当前」相同）。之后的健康检测由 daemon 自动完成。
- **测当前节点延迟**：`ap.call('probe_now')` → 成功后每秒取一次 `status`，直到 `last_probe.at` 不早于 `requested_at`（最多 15 秒），显示「正常，<latency_ms> ms」或「失败」；超时显示「检测未在 15 秒内完成」。
  进行中按钮不可用；`NOT_RUNNING` 显示「服务未运行」；其他失败显示 `code` 与 `detail`。
- ~~**更新订阅**~~（2026-10-20 起不在概览页，见下方「概览页重排」）：`ap.run_job('sub_update', [])`，结束后显示「订阅更新完成：成功 <n> 个，失败 <m> 个」（按结果 `subs` 中各项的 `ok` 计数），失败的列出订阅名与事件码；作业期间按钮不可用。
- 「停用/启用」即已有的「启用」开关（持久），「重启」即已有按钮；不新增。
- 模型 `model/overview.js` 增加：速率计算与格式化、连接数文字、刷新间隔的选项与解析、检测结果文字、订阅更新结果汇总。

### 概览页重排（2026-10-20 定，T10.3）

仓库所有者看过 0.2.0-r6 的概览页后的意见：状态文字偏小；「DNS 级别 T2」、节点名后的 IP 等含义不清；控件挤在一行，整页没有主次。
按 2026-10-20 确认的示意图重排。**本节与上面「概览页」「启用开关」「Dashboard」冲突的地方以本节为准**；没提到的规则（按钮可用性、停止确认、启用开关的保存流程、
刷新间隔与 localStorage、速率算法、测延迟的完成判断、切换节点的保存流程）全部不变。

**从上到下的分块**（视图中按此顺序排列，每块一个 `cbi-section`；第 0 块不是 section）：

0. **标题行**：左边页面标题（显示名，T10.2）；右边「自动刷新」下拉（选项与原来相同）和「刷新」按钮。删除标题下的说明「服务状态、待处理提示与启停控制。」。
1. **待处理提示**：读取状态失败的错误（`alert-message error`）、「服务未启用」提示、`notices` 各条（`alert-message warning`，一条一个列表项）都放在这里，没有就不显示这一块。
2. **状态**：
   - 第一行左边是**状态词**，字号 1.6 倍（`font-size: 1.6em`）、加粗，按状态着色（见下方「着色」）；后面跟持续时间「已持续 <时长>」（`since` 到现在，时长写成「x 秒」「x 分钟」「x 小时」「x 天」，进位同原来的相对时间）；`dns_failsafe` 为真时同一行再显示「DNS 已回退到原配置」（警告色）。
     右边是「启用」开关，开关的说明文字（原来的 `enabled_note`）放在开关下方，用小字。开关与说明是一个**靠右对齐**的紧凑组（不用 `cbi-value` 表单行：它的标题列让开关和说明与页面其他靠右的控件对不齐，2026-10-20 真机预览后改）。
   - `last_error` 不为空时，第一行下方显示「原因：<文字>」（失败色）。上面「概览页」本来就要求显示它，T8.4 漏了（2026-10-20 复查发现），这次补上。
     文字：`NODE_RESOLVE_FAILED` 节点地址解析失败；`CONFIG_INVALID` 配置无效，详见日志页；`START_FAILED` 启动失败，详见日志页；其他值原样显示（这三个是 daemon 目前会写入的全部取值）。
   - 第二行「境外域名解析」：服务处于 `starting`、`running`、`degraded`、`failsafe` 且 `dns_tier` 不为空时才显示，文字按级别（[03](03-dns.md)「DNS 级别」）：
     `T1` 经节点解析（正常）；`T2` 直连境外 DNS（启动中，或代理不健康）；`T3` 仅用国内 DNS（境外 DNS 都不通，结果可能被污染）；其他值原样显示。T1/T2/T3 这几个代号不出现在页面上。
   - 第三行：启动、重启、停止三个按钮（可用性与停止确认不变）。
3. **当前节点**：
   - 节点名（UCI `label`，找不到用段名；没有当前节点显示「未选择节点」），字号 1.2 倍；后面用小字显示 `node_ip`，悬停提示「节点地址」。
   - 同一行右边：最近一次健康检测的结果（「正常，<n> ms」成功色、「检测失败」失败色、「尚未检测」默认色）、相对时间、「测延迟」按钮；测延迟的结果文字显示在按钮旁边（原来的规则不变）。
   - 第二行：节点下拉（当前节点的选项后加「（当前）」）+「使用此节点」按钮；下拉选中的就是当前节点时按钮不可用（避免一次没有变化的保存并应用）。
4. **流量与连接**：表格三列「（空）| 上传 | 下载」，三行「代理」「直连」「合计」，取代原来「代理 ↑ / ↓」的写法（速率算法与「–」的规则不变）。表下一行「代理连接 <n>」「总连接 <n>」，
   「总连接」悬停提示「系统连接跟踪表（conntrack）中的连接总数」；页面上不再出现「conntrack」字样。
5. **组件版本**：小字（`font-size: 0.9em`）表格「组件 | 版本 | 路径」。第一行是本程序自身：名称 `aether-proxy`（指向具体程序，按 [README](README.md)「命名」不写显示名）、版本取 `version` 方法、路径「–」，
   取不到版本显示「–」；之后是 `components` 各项（原样）。原来状态表里单独的「aether-proxy 版本」一行删除。

**删除**：「更新订阅」按钮及其结果显示（仓库所有者定：订阅本来会定时更新，手动更新留在节点页与订阅页）。

**着色**（各主题通用的写法，见下方「UI 规则」中的「样式」）：模型给出等级 `ok`、`warn`、`error`、`neutral`，视图按等级取颜色：
`ok` → `var(--success-color-high, #2f855a)`；`warn` → `var(--warning-color, #b7791f)`；`error` → `var(--error-color-high, #c53030)`；`neutral` → 不设颜色。
**r16 起（2026-10-24，仓库所有者定方案 A）**：另加等级 `busy` → `var(--primary-color-high, #2b6cb0)`（蓝，用于 `starting`、`stopping` 与页面的等待态）；`stopped` 用 `neutral` 并降低不透明度（`opacity:0.7`，灰）。运行中绿、降级与故障放行黄、启动失败红不变。见「r16 修正：状态文字与颜色」。
状态词：`running` 为 `ok`；`degraded`、`failsafe` 为 `warn`；`error` 为 `error`；`stopped`、`starting`（含等待网络）及未知状态为 `neutral`。健康检测结果：成功 `ok`、失败 `error`、尚未检测 `neutral`。

**模型 `model/overview.js` 的变化**：`build()` 增加 `state_level`、`state_duration_text`（替代 `state_since_text`）、`dns_text`（不该显示时为 `null`，替代 `dns_tier_text`）、`probe_level`、
`error_text`（`last_error` 的文字，没有为 `null`）、`node_text` 没有当前节点时为「未选择节点」、`components` 的第一项为本程序自身；增加 `node_options(labels, current)` → `[{ value, text }]`（按 `labels` 的键排序，当前节点带「（当前）」）
与 `can_switch(selected, current)`；删除 `subscription_result`、`own_version` 不再单独渲染。所有文字、等级、显示与否都由模型决定，视图只把等级映射成颜色。

### 概览页真机修正（2026-10-20 定，T10.4）

T10.2、T10.3 在 H28K（主题 `proton2025`，服务未启用）上预览时仓库所有者发现的问题。**与「概览页重排」冲突处以本节为准。**

1. **标题行**：「刷新」按钮被拉伸成与「自动刷新」整块（标签在上、下拉在下）一样高；标题行与下方第一块贴在一起。
   → 标题行与其中的控件容器加 `align-items: center`；「自动刷新」的标签文字与下拉放在同一行（`label` 内 `display:flex; align-items:center; gap:0.5em`）；标题行下方留 `margin-bottom: 1em`。
2. **当前节点块**：「尚未检测。」与「测延迟」按钮上下错位。→ 该块所有 flex 行加 `align-items: center`。
   检测结果是短语，不是句子，去掉句号：「正常，<n> ms」「检测失败」「尚未检测」（测延迟后的结果文字同样）；「检测未在 15 秒内完成」之类的整句不变。
3. **服务未运行时的当前节点**：页面显示「未选择节点」，而下拉里写着「xxx（当前）」，互相矛盾。原因是 `status.node_id` 只在服务运行时才有。
   → 节点名：`status.node_id` 不为空时用它；为空时用页面加载时读到的 UCI `main.node`（取 `label`，找不到用段名）；两者都为空才显示「未选择节点」；读取状态失败仍显示「–」。
   节点地址（`node_ip`）只来自 `status`，服务未运行时不显示。健康检测结果照旧来自 `last_probe`。
4. **「服务未启用」提示**：原文是「打开上方的『启用』」，重排后开关不在提示上方了。→ 改为「服务未启用：打开『启用』开关后会自动启动」。
5. **组件版本只有 aether-proxy 一行**：`status.components` 由 daemon 在启动时写入 `state.json`，服务没运行就没有。概览页要的是「装了什么」，与服务是否运行无关，所以改为现场查找：
   - **命令行 `aether-proxy components --json`**（只读、不记事件；接受 `--confdir`、`--bin-dir` 测试选项）：
     `{ "ok": true, "components": { "xray": { "found": true, "path": "/usr/bin/xray", "version": "26.9.30" }, "dns": { "found": false, "path": null, "version": null, "engine": null }, "chinadns-ng": { "found": false, "path": null, "version": null, "engine": null } } }`。
     M4-02 阶段 1：`dns` 是权威逻辑键，`chinadns-ng` 是兼容别名，两项深度相等；冲突以 `dns` 为准。
     DNS 项的 `engine` 仅按路径 basename 输出 `aether-dns`、`chinadns-ng` 或 `null`；缺失组件仍 `ok:true`、退出 0。
     人读输出仅两行：`xray: <version> (<path>)`、`dns: <version> (<path>, engine <engine>)`；
     未知版本为 `–`，未知 engine 省略 `, engine …`，缺失则 `dns: not found`。
     `status` 在输出中规范化旧状态组件表，文件字节与 mtime 不变；停止态未带 `components` 时不造字段。
     M4-02b 阶段 2a 已迁移 LuCI 展示；M4-02b2 阶段 2b 已将 DNS 事件、check warnings
     与 status notices 的 `component` 迁为 `dns`，历史 `chinadns-ng` 仍兼容显示；
     概览页仍取现场 `components`，更新页仍取 `status.components`；别名删除条件见 04。
     查找用 `cmd/check.uc` 的 `find_component`（与 `check`、`status` 的 `notices` 相同；配置中的 `xray_bin`、`chinadns_bin` 作为 `configured`，读不到配置时按未配置处理）；
     版本按 daemon 已有的读法（`xray version`、`chinadns-ng -V`，取第一行第二个字段，`component_version.parse_version`），每个组件超时 3 秒、`quiet`，失败或超时版本为 `null`。
     把 daemon 中的 `read_component_version` 挪到可共用的位置，不要复制一份。
   - **rpcd 方法 `components`**（无参数，read，超时 15 秒；`ap` 的硬超时 20 秒），ACL 的 read 增加它。
   - **页面**：`load()` 中调用一次（与其他请求一样经 `ap.call`），不随刷新重复调用。组件表三行：`aether-proxy`（版本取 `version`，路径「–」）、`xray`、「DNS 引擎」（逻辑 `dns`，旧后端回退别名）
     （`found` 为真 → 版本，取不到为「–」，以及路径；`found` 为假 → 版本「–」、路径列写「未找到」；整个调用失败 → 这两行版本与路径都为「–」）。概览页不再使用 `status.components`。
   - 更新页「运行中的组件」**不改**：它要的就是正在运行的版本。
6. **节点下拉为空**（T10.3 的 `TODO(design)`）：没有节点、或下拉没有选中项时，「使用此节点」不可用。定为设计，删掉该 `TODO`。
7. **样式规则补一条**（10「UI 规则」的「样式」）：flex 容器一律写 `align-items`（一般为 `center`），不要依赖默认的 `stretch`——按钮会被拉高。

### 概览页第二轮修正（2026-10-20 定，T10.5）

T10.4 在 H28K 上预览后仓库所有者的意见，以及复核时的实测。**与前几节冲突处以本节为准。**

1. **「自动刷新」被折成两行**（flex 收缩了标签文字）。→ 标签文字放在自己的 `span` 里，`white-space: nowrap`；下拉与「刷新」按钮照旧。
2. **当前节点块里节点名重复显示**（上面一行大字节点名，下面下拉里又是「xxx（当前）」）。仓库所有者提议只保留下拉。采纳，块内改为两行：
   - 第一行：节点下拉 +「使用此节点」。下拉的预选项与「（当前）」后缀都按**生效中的当前节点**：服务运行时取 `status.node_id`，否则取 UCI `main.node`（与 T10.4 第 3 条节点名的取法相同）；
     「使用此节点」在选中项等于它时不可用。没有任何节点时不显示下拉和按钮，显示「还没有节点，请到节点页添加或导入」。读取状态失败时按 UCI `main.node` 预选。
   - 第二行：「节点地址 <node_ip>」（只在服务运行、有 `node_ip` 时显示）、健康检测结果（颜色同前）与相对时间、「测延迟」按钮及其结果文字。
   - 删除原来的大字节点名一行（`node_text` 只用于上面「没有节点」的情形，或改名，由模型决定字段名）。节点地址的悬停提示随之删除：文字里已经写了「节点地址」。
3. **组件版本拖慢首屏**：2026-10-20 在 H28K 上实测 `ubus call aetherproxy components` 约 1.6 秒（主要是 `xray version` 的启动开销），`status` 约 0.3 秒。
   它放在 `load()` 里，整页要等它才出来。→ `components` 不再放进 `load()`：页面渲染后再调用一次，回来后只更新组件表；回来之前 xray、chinadns-ng 两行的版本与路径显示「读取中…」，
   调用失败按 T10.4 的规则显示「–」。这只是概览页的局部改动，不是跨页面的「先出骨架」（X4）。

### 概览页第三轮修正（2026-10-20 定，T10.6）

T10.5 在 H28K 上预览后仓库所有者的意见（服务未启用）。**与前几节冲突处以本节为准。**

1. **流量表的口径**：「合计」有值而「代理」「直连」都是「–」，看起来像故障。三行来源不同：合计是 WAN 口（默认路由接口）在 `/proc/net/dev` 的计数，系统一直在统计，
   包含路由器自身以及其他代理应用（例如正在运行的 ssr-plus）转发的流量；代理是本服务 nft 表里的计数器，服务没运行时表不存在；直连 = 合计 − 代理，没有代理就算不出来。
   - 「合计」一行的名称改为「合计（WAN 口）」，悬停提示「WAN 接口 <接口名> 的全部流量，含路由器自身」（接口名取 `stats.wan.dev`，没有时提示里省略接口名：「WAN 接口的全部流量，含路由器自身」）。
   - 服务不在 `starting`、`running`、`degraded`、`failsafe` 时，在「合计（WAN 口）」那一格里、名称下方换行加小字「服务未运行，无法区分代理与直连」（2026-10-20 仓库所有者看过预览后改：原先放在表下）；代理、直连两行仍为「–」。
     **不要**在这时把合计当成直连：流量可能正由别的代理应用转发。
   - 文字与是否显示由模型给出（`build()` 已有状态；`traffic()` 的结果或 `build()` 的结果中加字段均可，测试要能单独断言）。
2. **当前节点块的排版**：第二轮修正后，检测结果与「测延迟」排在下拉框正下方、与上一行没有间距，位置显得不对。→ 合并成**一行**：
   左边一组是节点下拉与「使用此节点」，右边一组是「节点地址 <node_ip>」（规则不变：只在服务运行且有地址时）、检测结果（颜色不变）与相对时间、「测延迟」按钮及其结果文字；
   外层 `display:flex; align-items:center; justify-content:space-between; flex-wrap:wrap; gap:0.5em 1em`（`gap` 的第一个值是换行后的行距），窄屏放不下时右边一组整体换到下一行。
   没有节点时左边一组换成「还没有节点……」的提示文字，右边一组照常。
   - **地址脱敏（2026-10-30 仓库所有者需求，T10.69）**：真实延迟测试那一侧的节点地址只显示 IPv4 的最后一段，前三段改为 `***`（`192.168.1.23` → `***.***.***.23`）；`node_ip` 来自 `resolveip -4`，异常值显示 `***`。**不提供悬停显示完整地址**；位置不变，仍在「测延迟」按钮那一组，不挪到节点下拉块。

### 概览页第四轮修正（2026-10-20 定，T10.9）

T10.6 及其后的小修在 H28K 上预览后，仓库所有者提议并确认（2026-10-20）。**与前几节冲突处以本节为准。**

1. **「启用」移到标题旁**：它是整个应用的持久设置（开机是否启动），不属于某一块状态。标题行左边是页面标题与「启用」开关（标签与开关在同一行，`align-items: center`），右边照旧是「自动刷新」与「刷新」。
   - 原来开关下方的说明（`enabled_note`）不再显示在页面上，改为开关的悬停提示（`title`）。
   - **关闭时先确认**：说明不在页面上了，关闭又有立即生效的后果，所以从开到关时先弹出确认「关闭后服务立即停止，所有流量直连，开机也不再自动启动。确定关闭吗？」（文字由模型给出）；
     取消 → 开关恢复为开、不改 UCI；确定 → 照旧 `uci.set` → `uci.save()` → `ui.changes.apply(true)`。从关到开不确认。
2. **待处理提示不成块**：不再用 `cbi-section` 与「待处理提示」标题，提示横幅（`alert-message`，种类与顺序不变）直接放在标题行与下面的块之间；没有提示时什么都不显示。
3. **「状态」与「当前节点」合并为一块「运行状态」**（两块回答的是同一件事：在不在运行、走哪个节点）：
   - 第一行：左边状态词（字号与着色不变）、持续时间、DNS 已回退；右边启动、重启、停止按钮（可用性与停止确认不变）。这样按钮与第三行的「测延迟」在同一条右边线上。
   - 第二行（有内容才显示）：原因、境外域名解析（规则不变）。
   - 第三行：原「当前节点」块那一行（T10.6 的结构与规则不变）。
   - 原「状态」「当前节点」两块及其标题删除。

### 切换节点未生效时提示（2026-10-20 定，T10.11）

M10 回归窗口（backlog B13 第 1 条）：仓库所有者切换节点后页面仍显示原节点，没有任何提示，重复几次才切过去。后端原因（新节点域名解析只试一次、LKG 只存一个节点）由 T9.5 修；
但 reload 失败总是可能的（配置无效、组件缺失、解析失败），页面必须让用户知道。reload 失败时 daemon 不改 `state.json`（`node_id` 仍是原节点、`last_error` 不变），只记一条 error 事件。
所以前端用「配置的节点 ≠ 正在用的节点」来发现，不改后端：

- **判断**（模型）：服务处于 `starting`、`running`、`degraded`、`failsafe`，且页面加载时读到的 UCI `main.node` 不为空、`status.node_id` 不为空、两者不同 → 「切换未完成」。服务不在这几个状态时不判断（下次启动自然用配置的节点）。
- **原因**：处于「切换未完成」时，每次刷新额外调用 `ap.call('events', { since: <现在 − 600>, level: 'error' })`，取其中**最新**一条属于下列事件码的：
  `NODE_RESOLVE_FAILED`、`CONFIG_INVALID`、`PRECHECK_FAILED`、`RENDER_INVALID`、`START_FAILED`（只算 `args.step` 以 `reload:` 开头的）。
  中文说明复用日志页模型（`model/logs.js`）的事件模板，不另写一套。不处于「切换未完成」时不调用 `events`（不给每次刷新加请求）。
- **显示**：在提示横幅区（与其他提示同一处，种类 `alert-message warning`）：
  - 找到原因：「切换到「<配置的节点名>」未生效，服务仍在使用「<正在用的节点名>」。原因：<事件说明>（<相对时间>）。可以点「重启」用配置的节点重新启动（会短暂中断代理），或到日志页查看详情。」
  - 没找到原因（重载可能还在进行，例如正在解析域名）：「正在切换到「<配置的节点名>」…」。
  节点名用 UCI `label`，找不到用段名。
- 节点下拉的预选与「（当前）」仍按 T10.5（生效中的节点，即 `status.node_id`），失败后下拉显示的是原节点。**不能**靠再选一次配置的节点来重试：UCI 里已经是这个值，LuCI 没有改动可应用，不会触发重载；所以提示里给的重试办法是「重启」。
- 不改后端：T9.5 会让解析失败少很多，但本节的提示与它无关、任何 reload 失败都适用。
- **换节点重试**（2026-10-21 T10.24 复审补）：失败后用「使用此节点」换成另一个节点时，10 分钟窗口里还留着上一个目标的失败事件，不能把它当成新目标的原因。
  页面在 `node_use` 成功时记下当时已显示的失败原因的 `ts`，之后只认 `ts` 比它新的事件（只与事件时间比较，不用浏览器时间）。
  每次刷新先用 `status` 画一遍、`events` 回来后再更新提示：中间这一遍沿用上一次读到的事件，不要当作「没找到原因」，否则每次刷新控件都会被短暂锁住。

### 概览页第五轮修正（2026-10-20 定，T10.13）

r8 窗口（`h28k-test` 中的 r8 结论，前端第 1、2 条）。**与前几节冲突处以本节为准。**

1. **「测延迟」的结果只显示一处**：原来按钮旁的文字（「正常，208 ms」）与左边健康检测那一项（「正常，208 ms 0 秒前」）重复。
   - 等待期间按钮不可用，按钮旁显示「检测中…」。
   - 检测完成（`last_probe.at` 不早于 `requested_at`，不论成功或「检测失败」）→ 按钮旁的文字清空，并立即刷新一次状态，结果只在健康检测那一项显示（颜色规则不变）。
   - 只有没拿到结果时才在按钮旁显示文字：「检测未在 15 秒内完成」、「服务未运行」、其他错误码与说明（原有文字不变）。
2. **组件版本读取失败要看得出来，并可重试**：原来 `components` 调用失败时 xray、chinadns-ng 两行只显示「–」，与「找到了但读不到版本」分不清。
   - 调用失败（`ap.call` 返回 `ok: false`，含超时、rpc 失败）→ 两行的版本列显示「读取失败」，路径列显示错误码与说明（`<code>: <detail>`，没有 detail 只显示 code）。
   - 失败时组件表下方显示「重试」按钮（`cbi-button-action`）：点击后两行回到「读取中…」并重新调用一次 `components`；成功后按钮消失。成功时不显示该按钮。
   - 找到组件但版本命令失败（`found: true`、`version: null`）仍显示「–」，与调用失败区分。
   - 浏览器用着旧脚本时（X9）调用会以 `RPC_FAILED` 失败；此时页面顶部还会有「页面脚本已过期」横幅（T10.12，从带有它的版本起）。

### 其余页面先出页面（2026-10-21 定，T10.16、T10.17；X4 推广）

仓库所有者要求所有页面的载入速度统一按规则与 DNS 页的做法提高（2026-10-20）。按「页面卡的写法」中的「先出页面，后填数据」逐页套用；各页 `load()` 之后只剩 UCI（和本节另说的例外）：

| 页面 | 从 `load()` 移出、改为渲染后再取 | 回来之前的显示 | 回来之前不可用的控件 |
|---|---|---|---|
| 节点（T10.16） | `probe_results` | 检测列每格「读取中…」 | 无（检测按钮不依赖已有结果） |
| 订阅（T10.16） | `sub_status` | 「最近一次结果」列每格「读取中…」 | 无 |
| 更新（T10.16） | `status` | 软件包表与「运行中的组件」处显示「读取中…」 | 「检查更新」与各行安装/更新/回滚（它们依赖表格内容）；失败 → 显示原有错误文字，「检查更新」变为可用（检查本身不依赖读取结果） |
| 日志（T10.16） | `events` | 事件列表处「读取中…」 | 过滤下拉在第一次回复前不可用 |
| 概览（T10.17） | `status`→`stats`、`version`、切换未生效时的 `events` | 状态词处「读取中…」，境外域名解析、原因等行不显示，流量表各格「–」，组件表第一行版本「读取中…」 | 启动、重启、停止（依赖状态）、「测延迟」；节点下拉在状态回来前按 UCI `main.node` 预选 |
| 访问控制 | 不改 | — | `network.getHostHints()` 是 luci-rpc 的调用，H28K 实测约 10 毫秒，且 MAC 输入框的候选要在建表单时给出，留在 `load()` |

- 高级页本来不调 rpc，不改；规则与 DNS 页已完成（T10.10）。
- 概览页：第一次 `status` 回来后照常开始自动刷新（`ap.poll`），定时器不在 `load()` 期间启动；「启用」开关只依赖 UCI，一开始就可用；组件表已经是渲染后取（T10.5），不变。
- 每页回复失败时显示原有的错误文字，不出现永久的「读取中…」。
- 节点页第一次读取检测结果失败（原来没有对应文字，T10.16 的 `TODO(design)`，2026-10-21 定）：检测列每格显示「读取失败」，原因只在进度行显示一次「读取检测结果失败：<code>: <detail>」；之后的读取失败照旧保留已显示的结果。

### 概览页第六轮修正（2026-10-21 定，T10.20；r9 窗口前端第 1、2 条）

**与前几节冲突处以本节为准。**
1. **组件表读取失败的显示**（r9 中组件表一直「读取失败：USAGE: components takes no arguments」，原因是 rpcd 插件不认 uhttpd 附加的 `ubus_rpc_session`，由后端 T9.10 修；本节只管显示，仓库所有者确认）：
   - 读取失败时 xray、chinadns-ng 两行的版本列「读取失败」，**路径列留空**（不再把错误码与英文原文放进路径列）。
   - 表下一行中文原因「读取组件信息失败（<code>）」，旁边是「重试」按钮（规则同 T10.13）；`detail` 放进该行的 `title`（悬停可见）。
   - aether-proxy 一行的路径显示 `/usr/bin/aether-proxy`（包的固定安装位置，见 12「目录布局」；原来是「–」），三行一致。
2. **读取状态失败的横幅只显示一句**：`status` 返回 `ok: false`（含 `CMD_FAILED`、`TIMEOUT`、`RPC_FAILED`）→ 横幅「读取状态失败（<code>），稍后自动重试」；`detail` 原文（可能是多行的 ucode 报错，例如 r9 换包瞬间）放进横幅里的
   `E('details', {}, [ E('summary', {}, '详情'), E('pre', {}, detail) ])`，默认收起；没有 `detail` 时不显示详情。

### 关闭「启用」前提示其他未应用的更改（2026-10-21 定，T10.22；r9 窗口前端第 10 条的一部分）

LuCI 的「应用」会把会话里**所有**暂存的改动一起提交。概览页关闭「启用」仍走 `uci.save()` → `ui.changes.apply(true)`（关闭有立即的后果，需要 LuCI 的回滚保护）。
- 关闭前（在 T10.14 的确认框之前）读取会话里暂存的改动（`uci.changes()`，返回 `{ <配置名>: [ 改动… ] }`）。除了本次要写的 `aetherproxy.main.enabled` 之外还有改动 →
  先用 `ap.confirm` 提示：标题「还有未应用的更改」，正文「还有 <N> 项未应用的更改（<配置名，用「、」连接>），会和本次操作一起应用。」，确认按钮「一起应用」（非破坏性），取消则什么都不做（开关恢复为开）。
  没有其他改动时不提示，直接进入原来的关闭确认。
- 读取暂存改动失败（T10.22 的 `TODO(design)`，2026-10-21 定）→ `ui.addNotification` 错误「读取未应用的更改失败，没有关闭『启用』：<原因>」，不写 UCI、不应用，开关恢复为开（绝不在没读到会话改动时应用）。
- 访问控制等页面的「保存并应用」是 LuCI 标准的页面操作，本来就应用全部暂存改动，**不加**这个提示（与其他 LuCI 页面一致；仓库所有者同意，2026-10-21）。
- 名单（文件，不在 UCI）保存即生效，不受影响。

### 检测真实延迟与切换节点（2026-10-21 定，T10.23；r9 窗口前端第 3 条与第 10 条的另一部分；依赖后端 T9.10）

**与前几节冲突处以本节为准。**
1. **「测延迟」改为「检测真实延迟」，可选站点**（仓库所有者提出）：语义见 07「真实延迟」——经代理请求所选站点一次、只报告耗时，与健康检测互不影响。
   - 按钮左侧加站点下拉：页面渲染后调用一次 `ap.call('probe_sites')`，选项为 `label`，值为 `name`，第一项预选；取到之前下拉与按钮不可用；失败 → 下拉不可用，按钮旁显示「读取站点列表失败（<code>）」。
     返回 `ok: true` 但列表为空或格式不对（缺 `name`/`label`）按读取失败处理（`RPC_FAILED`），不猜测站点、不发请求（T10.23 的 `TODO(design)`，2026-10-21 定）。
   - 按钮常态文字「检测真实延迟」；点击后按钮不可用、文字变为「检测中…」，调用 `ap.call('probe_url', { site })`；结束后恢复文字与可用状态。
   - 结果显示在按钮旁：成功「<label> <latency_ms> ms」；`PROBE_TIMEOUT`「<label> 超时」；`PROBE_FAILED`「<label> 连接失败」（有 `http_code` 时「<label> 返回 HTTP <http_code>」）；`NOT_RUNNING`「服务未运行」；其他「<code>: <detail>」。
   - 健康检测那一项照旧显示 monitor 的结果；不再像原「测延迟」那样等 `last_probe` 更新（T10.13 的完成判断随之删除），也不额外刷新状态。
   - 按钮在服务不在 `running`/`degraded` 时不可用（与后端 `NOT_RUNNING` 一致）。
2. **「使用此节点」与节点页「设为当前」改调 `node_use`**（10「切换节点（`node use`）」）：不再 `uci.set`/`uci.save`/`ui.changes.apply`。
   - 点击后按钮不可用，调用 `ap.call('node_use', { id })`；返回 `ok: true` → 重新 `uci.load('aetherproxy')`（先 `uci.unload`）并立即刷新一次 `status`，T10.11 的「正在切换到…」随即出现；`reload: false` 且服务没在运行时提示「已设为当前节点，下次启动时使用」。
   - 返回 `ok: false` → `ui.addNotification` 显示「切换节点失败（<code>）」与 `detail`；按钮恢复。
   - `node_use` 已成功、之后刷新 UCI 或页面出错（T10.23 的 `TODO(design)`，2026-10-21 定）→ 警告「已切换节点，但刷新页面数据失败：<原因>。请刷新页面。」——后端已经切换，不能说成切换失败；不重试写操作，按钮恢复。概览页与节点页相同。
   - 会话里暂存的 UCI 改动不受影响，也不提示（`node use` 不碰它们）。
3. `common.js` 的方法表加入 `node_use`（`id`）、`probe_url`（`site`）、`probe_sites`（无参数）；`probe_url` 归入长超时档（与 `check`、`save_file` 相同的 35 秒）：插件超时是 `probe.timeout` + 5 秒，`probe.timeout` 默认 5 秒（05）但可以调大，固定的短超时会先于插件到期。

### 概览页第七轮修正（2026-10-21 定，T10.24；r10 窗口第 1–4 条）

**与前几节冲突处以本节为准。**
1. **服务重启后重读版本与组件**（仓库所有者同意）：刷新时发现 `status.since` 与上一次读到的不同（不含页面第一次读到时），就重新调用一次 `version` 与 `components`（组件表回到「读取中…」再填上），规则同页面打开时。
   原因：更新页回滚或升级会重启服务，组件表原来停在页面打开时的版本。
2. **真实延迟的结果并进健康检测那一项**（仓库所有者提出）：只改显示，07「真实延迟」的语义不变（手动结果不计入健康判定、DNS 级别与服务状态）。
   - 健康检测那一项显示**最新的一次**：monitor 的 `last_probe` 或最近一次手动 `probe_url`。浏览器与路由器的时钟可能不一致，所以不比较时间戳：
     手动结果出现时记下当时的 `last_probe.at`，之后只要读到的 `last_probe.at` 变了（monitor 有了新一轮结果）就换回 monitor 的结果。
   - 手动结果的写法：成功「正常，<n> ms（<站点显示名>，手动）」，`PROBE_TIMEOUT`「检测超时（<站点>，手动）」，`PROBE_FAILED`「检测失败（<站点>，手动）」（有 `http_code` 时「返回 HTTP <码>（<站点>，手动）」），颜色同健康检测；
     相对时间按浏览器时间从结果到达时算起。其他错误（`NOT_RUNNING`、`RPC_FAILED` 等）不是检测结果，用 `ui.addNotification` 显示「检测真实延迟失败（<code>）」，健康检测一项不变。
   - 站点下拉与「检测真实延迟」按钮放在这一项的右侧；按钮旁不再单独显示结果。运行中按钮文字为「检测中…」。
3. **站点下拉在清单回来之前**：下拉里只有一个不可选的「读取中…」选项且整体不可用，按钮不可用；回来后若 `localStorage` 的 `aether-proxy.probe-site`（读写包在 try/catch 中，同刷新间隔）在清单里就选它，否则选第一项；改选时写回。
   读取失败或清单为空/格式不对 → 下拉显示「读取失败」，旁边「重试」按钮（规则同组件表），检测按钮不可用。
4. **切换进行中锁住换节点的控件**：处于「正在切换到…」（T10.11：服务在运行、配置的节点 ≠ 正在用的节点、且没找到失败原因）时，节点下拉与「使用此节点」不可用，悬停提示「正在切换节点，请稍候」；
   切换完成或横幅变为「未生效…原因」后恢复（便于换节点重试）。「重启」「停止」不受影响（用来处理卡住的切换）。

### 节点页第二轮修正（2026-10-21 定，T10.25；r10 窗口第 4、5、6、7、10 条）

1. **进度行**：没在检测时（模型返回 `null`）不显示这一行，原来会把 `null` 当文字画出来。
2. **去掉「地址」列**：用户不用看地址和端口，编辑框里有。
3. **每行「编辑」**：10「节点页」本来就有编辑（GridSection 的模态框），一直没生成——视图覆盖 `renderRowActions` 时只把 `section_id` 传给父类，丢了 LuCI 用来生成编辑按钮的第二个参数。
   改为把第二个参数传成「编辑」（`_('Edit')`），按钮顺序「设为当前」「检测」「编辑」「删除」。模态框字段按「节点页」原有设计；来自订阅的节点（`source` 不是 `manual`）在模态框最上方显示一行提示「来自订阅的节点，修改会在下次更新订阅时被覆盖」（06 第 87、96 行），手动节点不显示。
4. **「标记」列改为「选用」**：当前节点显示一个勾「✔」（颜色 `var(--success-color-high, #2f855a)`，`title`「当前节点」），其他行为空。原来列里的「已失效」移到名称：名称后加「（已失效）」并降低不透明度（`opacity: 0.6`）。
5. **多选删除**：每行最前一列是选择框，表头是全选框（只选中可删除的行）；当前节点的选择框不可用（`title`「当前节点不能删除」）。表格上方「删除所选」（`cbi-button-remove`），没选中时不可用；
   点击后 `ap.confirm`（标题「删除节点」，正文「确定删除选中的 <N> 个节点？删除后需要「保存并应用」才生效。」，确认按钮「删除」、破坏性）→ 对每个节点 `uci.remove`，与单行删除一样之后由用户「保存并应用」。
6. **切换进行中**：节点页渲染后读一次 `status`；服务在运行且 `node_id` ≠ UCI `main.node` 时，各行「设为当前」不可用（提示「正在切换节点，请稍候」），并每 3 秒读一次 `status`，直到两者相同或已过 60 秒，然后恢复。
   节点页不判断失败原因（概览页有），60 秒后一律恢复，便于重试。`node_use` 成功返回后同样进入这个状态。
   读 `status` 失败时不提示：已锁住的保持到 60 秒截止，没锁的不加锁（2026-10-22 T10.25 复审定）。

### 节点表的协议列（2026-10-22 定，T10.26；r10 窗口第 11 条）

仓库所有者提出、定为「拆开」：原来的「协议 / 传输 / 安全层」一列换成两列，**与前几节冲突处以本节为准**。
- 「协议」：取节点的 `protocol`，显示名 `vless` → VLESS、`vmess` → VMess、`trojan` → Trojan、`shadowsocks` → Shadowsocks；其他值原样显示，没有值显示「–」。
  不支持 SSR（Xray 不支持，导入与订阅都跳过 SSR 链接），表里不会出现，不预留。
- 「传输 / 安全层」：`<transport> / <security>`，没设时按 05 的默认值显示 `raw`、`none`（如 `raw / reality`、`ws / tls`），排查问题时用。
- 列顺序：选择框、名称、协议、传输 / 安全层、来源、选用、TCP 可达／延迟。列头与显示名都用 `_()`（上下文 `aether-proxy`）并进 po，显示名的译文与原文相同。
- 只改显示，后端不改。

### 添加节点（2026-10-21 定，T10.26；r10 窗口第 9 条；依赖后端 `node parse`）

- 节点表格上方加「添加节点」（`cbi-button-add`）：前端生成新段名（`n_` + 32 位小写十六进制，`crypto.getRandomValues` 取 16 字节，按 UUID v4 设第 7 字节高 4 位为 `4`、第 9 字节高 2 位为 `10`，与已有段名重复则重取，06「原子应用」第 2 步；
  生成逻辑放在模型里、随机字节由视图传入，同订阅页），`uci.add`/`uci.set` 建段（`source manual`），打开与「编辑」相同的模态框。
- 模态框最上方是「从分享链接填写」：一个单行输入框与「解析」按钮。点「解析」→ `ap.call('node_parse', { uri })`：成功 → 把返回的各项写进这个新段（`uci.set`，先清掉该段已有的协议字段，`source` 保持 `manual`）并重画模态框，用户可以再改；
  失败 → 输入框下显示「无法解析：<detail>」，表单不变。不粘贴也可以直接逐项手填。
- 「取消」（关闭模态框而不保存）→ 删除这个新段（`uci.remove`），什么都不留；「保存」→ 段留在会话暂存区，之后由用户「保存」/「保存并应用」。字段校验按 05「`config node`」（与编辑相同）。
- 解析只在后端做（`node parse` 与 `node import` 同一套），前端不另写解析，两边结果不会不一致。
- 「保存」校验进行中才回来的解析结果丢弃，不在 LuCI 保存途中改数据；取消或保存完成后才回来的也丢弃（2026-10-22 T10.26 复审定）。
- 原有的批量「导入 URI」文本框保留（多行一次导入多个，直接落地，行为不变）。

### 订阅页修正（2026-10-22 定，T10.28；r11 窗口前端第 1 条）

1. **不显示段名列**：`s.anonymous = true`（同节点页 T10.19），表头只剩一列「名称」。
2. **名称等列读 UCI 当前值**：表格各列在 `textvalue` 里按段名现取 `uci.get('aetherproxy', <段名>)` 交给模型（`uci.get` 含会话里暂存的值），不用渲染前算好的行表——新加的订阅在模态框「保存」后、「保存并应用」前就显示用户填的名字。
   找不到这个段（刚删掉、或渲染期间被改）时该行各列显示「–」，不抛错。
3. **未应用的订阅不能「立即更新」**：后端只认 `/etc/config` 里的订阅，新加或改过、还没「保存并应用」的订阅更新不了（新加的返回 `USAGE`），改过的会按旧配置更新。
   页面渲染后与每次重画后调用 `uci.changes()`（LuCI 会话里已保存、未应用的改动；模态框「保存」会写进会话），其中涉及某个订阅段的（新增、改选项、删除），该行「立即更新」不可用，悬停提示「请先保存并应用」。
   页面里还没「保存」到会话的删除（删除按钮只做 `uci.remove`）不用管：行已经不在表里。`uci.changes()` 失败 → 不挡（按原规则可用），由下一条兜底。
   「全部更新」不挡：后端只更新已应用的订阅；有未应用的订阅时在按钮旁说明「未应用的订阅不会更新」。
4. **作业失败的兜底**：`model.job_result` 至少返回一行文字，按错误码给中文：`USAGE` →「订阅尚未应用，请先保存并应用」，其他码 →「更新失败：<code>（<detail>）」（没有 `detail` 不带括号）；
   单个订阅的失败沿用最近一次结果的事件码文字。只按作业结果里有的订阅 ID 出行，名字用 UCI 当前值，找不到用段名；不读不存在的行。没有可显示的行时不弹通知（不出现只有关闭按钮的空横幅）。
5. **「添加」后「取消」不留下空订阅**（2026-10-22 T10.28 复审补）：「添加」建段后像 GridSection 自带的添加一样登记为新加的段（`map.addedSection`），不先重画表格；模态框「取消」删掉它，「保存」后表格重画出这一行。
6. **跳过原因补全**：06 的固定枚举里页面还缺 5 个，补上中文：`ipv6_address`「IPv6 地址」、`missing_field`「缺少必填项」、`duplicate`「重复」、`insecure_transport`「不安全的传输」、`invalid_value`「取值无效」（T9.14 起 grpc 的 `mode` 取值不对也归这一类）。

### 节点页第三轮修正（2026-10-22 定，T10.29；r11 窗口前端第 2、3 条）

1. **批量导入改名并移到表格下方**：「导入 URI」改为「批量导入分享链接」，放在节点表格之后，默认折叠：用 HTML 标准的 `<details>`/`<summary>`（摘要文字即标题），展开后是原来的说明、文本框与「导入」按钮行（T10.27 的块内按钮规则）。
   导入结果显示在这一块里（原来是全局通知）；导入后重画页面时保持展开状态、文本框内容与结果。与「添加节点」的区别写在说明里一句：「一次导入多行，每行一个链接，直接加入节点列表。」
2. **选择框显示成开关**：proton2025 的样式表给所有 `input[type="checkbox"]` 画成开关（2026-10-22 在 H28K 上查到 `cascade.css` 的全局规则），bootstrap 下是普通复选框；与 X12 同类。按 X7 不写自定义样式对抗主题，**记为已知**（仓库所有者 2026-10-22 定，见 m10 X12）。

### 节点编辑框新字段（2026-10-22 定，T10.30；r11 窗口前端第 4 条；依赖后端 T9.14）

编辑与添加节点共用的模态框按 05「`config node`」2026-10-22 新增的十行加字段，依赖照 05 的适用范围（`depends`），空值即「不设」（后端不渲染）：
- `transport` = `grpc`：`grpc_multi_mode`（Flag「gRPC 多路模式（multiMode）」）。
- `transport` = `ws`：`ws_heartbeat`（Value「WebSocket 心跳间隔（秒）」，`range(1,3600)`）。`path` 的说明加一句「WebSocket 的 early data 写在路径里，如 `/path?ed=2048`」。
- `transport` = `xhttp`：`xhttp_extra`（TextValue「XHTTP 额外设置（JSON）」）；前端校验能 `JSON.parse` 且结果是对象（不是数组、不是 null），否则「须为 JSON 对象」。
- `security` = `tls`：`ech_config_list`（Value「ECH 配置」）。`security` = `reality`：`reality_pqv`（Value「REALITY 抗量子验证公钥（mldsa65Verify）」）。
- 所有协议：`mux`（Flag「多路复用（Mux）」），`flow` 为 `xtls-rprx-vision` 时不显示（`depends` 用 `!reverse`），`flow` 的说明加一句「Vision 不支持多路复用」；
  另在 `mux` 的校验中拒绝与 Vision 同开（防止经分享链接或旧配置带进来），文字「Vision 流控不能同时开启多路复用」。
  `mux` 开时显示：`mux_concurrency`（「Mux 并发数」，占位 8）、`mux_xudp_concurrency`（「XUDP 并发数」，占位 16），两者 `range(-1,1024)`；`mux_xudp_udp443`（ListValue「XUDP 处理 UDP/443」：空 = 默认（拒绝）、`reject` 拒绝、`allow` 允许、`skip` 不经多路复用）。
- 所有协议：`tcp_fast_open`（Flag「TCP Fast Open」）、`tcp_mptcp`（Flag「MPTCP」）。
- 不提供 Shadowsocks「UDP over TCP」（05：Xray 的 SS 出站没有这一项）。
- 添加节点的「解析」先清掉的字段清单（`model` 的节点字段表）加上这些字段（05 的十行展开为 11 个选项）。节点表的列不变。

### ~~更新页：回滚一起回滚~~（2026-10-22 定，T10.31；r11 窗口前端第 5 条；依赖后端 T9.16）

**2026-10-23 废止**：后端 T9.29 已取消三包手动回滚，页面部分由下文「r13：取消三包手动回滚」（T10.46）取代；下面保留原文备查。

08「回滚一起回滚」：回滚 `aether-proxy` 或 `luci-app-aether-proxy` 时后端把三个包（`aether-proxy`、`luci-app-aether-proxy`、`luci-i18n-aether-proxy-zh-cn`）一起回滚。页面：
- 这两行的「回滚」调用不变（各自 `update package <包> --previous`，后端处理同组）；`luci-i18n-aether-proxy-zh-cn` 与 `aether-xray` 的回滚只回滚自己，确认框与结果都不变。
- **确认框**（`ap.confirm`，标题「回滚 Aether Proxy」，确认按钮「回滚」、破坏性）：正文先说明「这三个软件包会一起回滚，页面与后端保持同一版本：」，然后逐行列出三个包「<包>：<当前版本> → <旧版本>」；
  某个包没装或没有可用的旧版本 → 「<包>：跳过（未安装或没有可用的旧版本）」。版本取页面已读到的各包 `installed`/`previous`（与各行「回滚到 …」同一来源）。
- **结果**：作业成功时，`aether-proxy` 一行「已回滚到 <版本>」，`companions` 中每个包一行：`rolled_back`「已回滚」、`skipped`「已跳过」、`failed`「失败」；
  作业失败（如 `UPDATE_VERIFY_FAILED`）照原样显示失败原因，并说明「两个页面包没有改动」（后端在 `aether-proxy` 检查失败时不动它们；只在结果带 `companions` 时这么说，读不到作业结果时不说，2026-10-22 T10.31 复审补）；luci 包失败（`CMD_FAILED`）时如实列出，说明「后端已回滚，页面仍是新版，可再点一次回滚或重新安装」。
- **刷新页面**：任一页面包（`luci-app-aether-proxy`、`luci-i18n-…`）`rolled_back` 时，在页面顶部提示区放一条警告「页面已换成旧版本，请刷新页面（必要时清除浏览器缓存）」，带「刷新页面」按钮（`location.reload()`）；
  不自动刷新（用户要先看结果）。刷新后若浏览器仍用缓存的旧脚本，T10.12 的脚本过期横幅会接着提示。

### r12 缺陷修正（2026-10-22 定，T10.32；r12 窗口前端第 1–3 条）

1. **`uci.unload` 是同步的**：LuCI 的 `uci.unload()` 不返回值，订阅页「立即更新」后的 `uci.unload(...).then(...)` 抛错（「操作失败」，列表停在「尚未更新」），节点页导入后的刷新同样写法。
   一律写成先 `uci.unload('aetherproxy')`、再 `await uci.load('aetherproxy')`（同概览页与节点页「设为当前」）。订阅更新成功后表格显示新的结果。
2. **订阅行补「编辑」**：订阅页覆盖 `renderRowActions` 时把第二个参数传成 `_('Edit', 'aether-proxy')`（同节点页 T10.25；原因见「节点页第二轮修正」第 3 条）。
3. **节点页切换通知会收尾**：「设为当前」后弹出的「正在切换到「<名>」…」保留 `ui.addNotification` 返回的元素；切换监视（「节点页第二轮修正」第 6 条）发现完成时把它改成「已切换到「<名>」」，5 秒后移除；
   60 秒截止仍未完成 → 改成「切换到「<名>」还没有完成，可到概览页或日志页查看原因」，保留（用户自己关）。节点页仍不读事件、不判断失败原因。再次切换或重画页面时，先移除上一次的这条通知。

### 节点编辑框：长字段与下拉（2026-10-22 定，T10.33；r12 窗口前端第 4、5 条）

1. **长字段多行**：`reality_pqv`（mldsa65Verify 公钥，base64 约 2600 字符）与 `ech_config_list` 改为多行文本框（`TextValue`，4 行、自动折行）；保存时去掉其中所有空白与换行；
   框下方显示「<n> 个字符」（按去掉空白后的长度，输入时更新）。后端不变（仍是一个字符串）。
2. **「流控」改下拉**：无（空）/ `xtls-rprx-vision` / `xtls-rprx-vision-udp443`（05，T9.18 后为枚举）。
3. **「指纹」改下拉**：不设（空）/ `chrome` / `firefox` / `safari` / `ios` / `android` / `edge` / `random` / `randomized`（不放 ssr-plus 的 `360`、`qq`、`unsafe`；`unsafe` 会关掉伪装）。
4. 两个下拉：该节点已有的值不在列表里（旧配置、订阅或分享链接带来的）时，下拉多显示这一项（原样），编辑时不丢。
5. **Mux 的隐藏与校验**认两个 Vision 值：`depends` 用正则 `^xtls-rprx-vision(-udp443)?$` 加 `!reverse`（LuCI 的 `isEqual` 支持正则），校验文字不变；与后端 T9.18 一致（前端不必等它合并）。

### 订阅：通用设置、获取方式与行首开关（2026-10-22 定，T10.34；r12 窗口前端第 6–8 条；依赖后端 T9.17）

1. **通用设置块**（05「`config sub 'sub'`」）：「节点与订阅」页顶部「通用设置」：更新间隔、获取方式、User-Agent、自动切换，用 `NamedSection('sub', 'sub')`。段不存在（旧配置升级上来）时页面在 `load` 后 `uci.add('aetherproxy', 'sub', 'sub')` 建一个空段（不写任何选项，生效值即默认值），之后随「保存」写入。
   - 更新间隔：下拉 `0` 不自动更新 / `12` 12 小时 / `24` 1 天 / `72` 3 天 / `168` 7 天；已有值不在列表里时多显示「<N> 小时」。
   - User-Agent：空 = 默认，占位文字「默认（aether-proxy/<版本>）」，版本取后端 `version`；读不到时「默认（aether-proxy/…）」（2026-10-22 T10.34 复审定）。
2. **单个订阅可以覆盖**：编辑框里可覆盖更新间隔、获取方式、User-Agent 这三项；下拉框第一项是「跟随通用设置（<通用的生效值>）」，如「跟随通用设置（1 天）」；选它 = 删除该订阅的这一选项（空值，`rmempty`）。UA 是输入框：空 = 跟随，占位「跟随通用设置（<通用 UA 或默认>）」。
   **新建订阅不再写** `interval_hours`、`fetch_via` 的默认值（去掉 `o.default`）。已有订阅里的显式值照旧显示为单独设置。表格「更新间隔」「获取方式」两列显示生效值，跟随通用的后面加「（通用）」。
3. **「获取方式」**（原列名「经由」）的选项改为：`auto`「自动（先直连，失败经当前节点）」/ `direct`「直连」/ `proxy`「经当前节点」（06：`proxy` 指本机 Xray，不是独立代理）。通用块与编辑框相同。
4. **行首「启用」开关**：表格第一列是可直接改的开关（`Flag`，`editable`）。改了开关 → 该行立刻按「未应用」处理（「立即更新」不可用、悬停「请先保存并应用」，同「订阅页修正」第 3 条），不必等到「保存」写进会话；之后照常由「保存并应用」生效。
   编辑框里不再重复「启用」。

### 节点与订阅合并为一页（2026-10-22 定，T10.37；r12 窗口前端第 9 条）

- 菜单「节点」改名「节点与订阅」（`Nodes & Subscriptions`）；去掉「订阅」菜单项，旧地址 `admin/services/aether-proxy/subscriptions` 保留为不显示的别名（`menu.d` 里不写 `title`，`action` 为 `alias` 指向 `…/nodes`），旧书签仍能打开。
- T16.23 后从上到下是 **通用设置**（不可折叠）、**订阅**（标题独立，订阅清单默认展开，收起不影响使用工具）、**节点**（表格与可折叠的批量导入均在块内）。后两块标题下方，说明与靠右的工具按钮同排，窄屏可换行。订阅清单与批量导入的展开状态在原位重绘时保留。
- 节点列：选择 / 启用（条件列，只读：仅在有 `disabled=1` 的节点时显示） / 名称 / 协议 / 传输·安全层 / 来源 / 自动切换 / TCP 可达·延迟 / 操作。选择列只用于「删除所选」；「适用」列由当前节点名称前的绿点取代；绿点独占标记位，所有名称与表头左对齐。系统要求减少动态效果时显示静态绿点。
- 订阅列：启用 / 名称 / 地址 / 更新间隔 / 获取方式 / 自动切换 / 最近一次结果 / 操作。两个表格的自动切换列均为表头和复选框居中对齐。订阅结果占位「尚未更新」单行显示；节点表和订阅表的窄屏行为见「块结构规则」。
- 订阅相关代码从订阅页视图搬进一个共用模块（如 `aether-proxy/subscriptions-block.js`），节点页视图引入它；订阅页视图文件删除。行为与订阅页相同（T10.28、T10.32、T10.34 的全部规则）。
- 页面上有两个 `form.Map`（订阅、节点）：页脚「保存」依次保存节点与订阅 Map，避免两者同时重载共享的 UCI 缓存；名单草稿随订阅 Map 保存。名单状态在原位重画，不重建这两个块。
- 订阅更新成功后节点表也要重画（新节点出现），不影响订阅块与批量导入框里的输入。
- 翻译：菜单名改了，`po` 去掉不再使用的条目；ACL 不变（方法相同）。
- 在 T10.32–T10.34 合并之后做：先修好再搬，搬的时候不混进行为改动。

### 节点故障自动切换（T16.18）

- 「通用设置 → 自动切换」是总开关（`sub.failover`），默认关闭，未改动不会写入默认值。「自动切换」标签旁的 ⚠ 图标提示：频繁切换出口 IP 可能导致部分网站/应用触发风控，建议只在必要时开启；警示图标悬停或点击显示说明（移动端可点），也可通过键盘聚焦。高级页不设入口。
- T16.22 使用 `main.failover_nodes` 作为共享名单。总开关开启时，只有名单中仍存在且未停用的节点参与自动切换。关闭总开关不清名单，下方控件淡显，悬停提示「总开关未开启，当前不生效」，仍可编辑。
- T16.25 在总开关右侧即时预览草稿状态。总开关关闭时保留「当前节点不可达时自动切换。」并淡显，悬停保留总开关关闭提示；开启时，当前节点已停用优先显示「当前节点已停用，自动切换暂不生效。」。否则当前节点不在名单（包括空名单）时显示「当前节点未加入名单，自动切换暂不生效。」，悬停提示当前节点名和两种操作：把当前节点加入名单，或关闭总开关。当前节点已入选且未停用时显示「当前节点不可达时自动切换。」。当前节点不参与时，故障切换逻辑不为其触发探测或切换；此规则不因页面预览而改变。
- **订阅表**「获取方式」之后的「自动切换」使用三态控件：全在名单时显示实心带勾；全不在或没有节点时显示空框；其余为半选：外框用主题主色、内部不填充、中间画一条主色短横，右侧显示「已选/总数」，悬停同样显示「半选 · 已选/总数」。点击控件或单元格，或聚焦控件后按空格键或 Enter，均可从未选或半选补为全选；全选时先确认再全移除。空订阅操作不改名单。
- **订阅编辑框**同名开关仅在该订阅所有节点均入选时打开；修改并保存会批量加入或移除节点。半选时开关初始关闭，未操作不会改变名单；如需清空半选，先打开再关掉后保存。
- **节点表**的「自动切换」复用同一控件，仅显示空框和实心带勾两态；勾选加入名单，取消勾选移出名单；仅当前节点未勾选时，悬停追加「当前节点；未加入名单时不会触发自动切换。」，勾选后恢复普通提示。没有节点编辑框三选一。两个表格和订阅编辑框使用同一份名单草稿，状态原位更新；页脚「保存并应用」后生效。导入分享链接后的名单以重新读取的后端配置为准，页面不另写默认值。

### DNS 常用地址与协议（2026-10-22 定，T10.35；r12 窗口前端第 10 条；依据 03「运营商下发的 DNS」「DNS 级别」中「可信 DNS 的协议」、05「`config dns`」与校验规则 3）

- **预设表**放在规则与 DNS 页的模型里，一个字段一组，每项 `{ value, name }`；显示「<名称>（<地址>）」，名称进 po。以后加项只改这张表。
- **国内 DNS**（`china_dns`，`DynamicList`，预设可选、可手填）：
  - 预设：`wan`「运营商下发的 DNS」（显示不带地址）；阿里 `223.5.5.5`、`223.6.6.6`；114 DNS `114.114.114.114`、`114.114.115.115`；百度 `180.76.76.76`（不放 `119.29.29.29`：03「真机验证」）。
  - 校验同后端：每项是 chinadns-ng 上游写法，或字面值 `wan`。页面不改已有的值（新装默认 `wan` + `114.114.114.114` 由默认配置给出，已安装设备保留原值）。
  - 说明：「部分运营商 DNS 会把不存在的域名解析到广告页；介意的话改用公共 DNS。」
  - 当前值（可选显示）：页面渲染后读一次 `status`；服务在运行且 `status.wan_dns` 是数组时，在说明下加一行：非空 →「运营商下发的 DNS 当前为 <x>、<y>」；空数组 →「运营商下发的 DNS 暂未取得，临时使用 223.5.5.5」。`null`、服务没在运行或读取失败 → 不显示这一行。
- **可信 DNS**（`trust_dns`，最多 2 项）：不用 `DynamicList`，改成固定两行「可信 DNS 1」「可信 DNS 2（可选）」，每行一个地址框（LuCI `ui.Combobox`：预设可选、可手填）加一个协议下拉「TCP（默认）/ UDP」。
  - 预设：Google `8.8.8.8`、`8.8.4.4`；Cloudflare `1.1.1.1`、`1.0.0.1`；Quad9 `9.9.9.9`；OpenDNS `208.67.222.222`。
  - 读：`IP` 与 `tcp://IP` 显示为 TCP，`udp://IP` 显示为 UDP。写：TCP 写不带前缀的 `IP`，UDP 写 `udp://IP`；第二行地址为空 → 只写一项。
  - 校验同后端：1–2 项，每项为 IPv4（不接受端口与其他协议）；第一行不能为空。
  - 说明：「UDP 用于不支持 TCP 查询的 DNS，需要节点支持 UDP 转发；两项可以用不同协议互为备份。」
- **直连 DNS**（`direct_dns`，`DynamicList`）：预设 `tcp://9.9.9.9`、`tcp://8.8.8.8`、`tcp://1.1.1.1`；说明「部分网络里 8.8.8.8、1.1.1.1 的 TCP 查询会被重置，可优先试 tcp://9.9.9.9」。
- `wan` 与 `status.wan_dns` 依赖后端 T9.23；T9.22（可信 DNS 协议）已合并。页面可以先做，两张后端卡都合并后再上真机。

### 访问控制页定案（2026-10-22 定，T10.36；r12 窗口前端第 11、12 条；依赖后端 T9.19，已合并）

仓库所有者 2026-10-22 定案（02「主机策略模型」、05「`config host`」）。**与前几节冲突处以本节为准**（取代「访问控制页」T8.7 中的策略写法与重叠提示的顺序）。
1. **用语**：`main.mode` 在页面上叫「默认模式」：`bypass_cn`「绕过大陆」/ `gfw`「仅代理被墙网站（GFW）」/ `global`「全局（所有流量走代理）」。「全局」专指所有流量走代理。
2. **未列出的设备**（`main.unlisted_policy`）：「跟随默认模式」（`follow`，默认）/「直连」（`direct`）。选「跟随默认模式」且默认模式为绕过大陆或全局时，下方提示（`alert-message warning` 之外的普通说明色即可）：
   「所有未列出的设备（包括物联网设备）都会走代理；只想让部分设备走代理，选『直连』并在下面列出这些设备。」默认模式取 UCI `main.mode`。
3. **主机表**：`s.anonymous = true`（`host` 是匿名段，「添加」直接打开模态框，不再先要求输入段名）。
   - 策略下拉：`follow`「跟随默认模式」/ `direct`「直连」/ `bypass_cn`「绕过大陆」/ `gfw`「仅代理被墙网站（GFW）」/ `proxy`「全局（所有流量走代理）」；说明「DNS 按默认模式解析；网页和大多数 App 由节点按域名连接，基本不受影响」。
   - 游戏模式：策略不是直连时都能开（`depends` 去掉直连；校验照旧拒绝 `direct` + `udp=1`）。
   - **不起作用的规则**：与未列出的设备效果相同的启用规则——未列出为跟随时的「跟随 + 游戏模式关」，未列出为直连时的「直连」——在表格该行策略后标「（与未列出的设备相同，不起作用）」，淡显（`opacity: 0.6`）；不阻止保存。
   - **按策略分组排列**：表格按 `direct` → `proxy` → `bypass_cn` → `gfw` → `follow` 排（02「冲突校验」的 nft 判定顺序），同组内保持配置里的顺序；只改显示顺序，不改 UCI 里段的顺序。
4. **「设备」与「IP / 网段」**（编辑框里，`modalonly`）：
   - MAC 字段改名「设备」，放在编辑框最前，候选来自 `network.getHostHints()`（ACL 已有，T8.7），显示「<主机名>（<IP>，<MAC>）」（没有主机名就只显示 IP 与 MAC），值是 MAC；仍可手填、可选多个。
   - 名称为空时，保存时用第一个所选设备的主机名填上（查不到就留空）。
   - IP 字段改名「IP / 网段（可选）」，说明：「按 MAC 或 IP 匹配，任一命中即生效；同一设备一般只选设备。IP 用于固定地址、整个网段或经过另一台路由器的设备。」**选设备不自动带入 IP**（DHCP 地址会变）。
5. **表格只显示摘要**：列为 启用、名称（只显示）、设备、策略、游戏模式。「设备」列：MAC 按 `getHostHints` 显示成主机名（查不到显示 MAC），IP/网段原样；超过两项显示「A、B 等 <N> 项」，悬停（`title`）列出全部；每行一行高。
   启用、策略、游戏模式在表格里直接改（`editable`）。
6. **重叠提示**的顺序文字改为「按 直连 → 全局 → 绕过大陆 → 仅被墙 → 跟随 的顺序生效」；保存前校验规则不变。
7. rpcd 插件与 ACL 不改（`getHostHints` 的读权限 T8.7 已有）。

### 概览页：默认模式下拉（2026-10-22 定，T10.38；r12 窗口前端第 12 条；依赖后端 T9.20，以及 `status` 带出当前生效的模式）

- 节点下拉旁加「默认模式」下拉（绕过大陆 / 仅代理被墙网站（GFW）/ 全局（所有流量走代理）），预选**当前生效**的模式（`status.mode`；服务没在运行时用 UCI `main.mode`），与节点下拉预选「生效中的节点」同理。
- 「使用此节点」改为「应用」：节点与模式都没变 → 不可用；只换节点 → `node_use`（`{ id }`）；只换模式 → `mode_use`（`{ mode }`）；两者都变 → `node_use`（`{ id, mode }`，同一次重载）。返回后同「切换节点」：重读 UCI 与 `status`，不走 LuCI 的「保存并应用」。
- **切换中**：沿用「切换节点未生效时提示」与「概览页第七轮修正」第 4 条，判断扩展为「配置的节点 ≠ 生效中的节点，**或**配置的模式（UCI `main.mode`）≠ `status.mode`」。横幅：只换模式时「正在切换默认模式到「<模式>」…」，
  两者都换时「正在切换到「<节点>」，默认模式「<模式>」…」；找到失败原因时的写法与节点相同（原因事件码的范围不变）。切换中两个下拉与「应用」都不可用，「重启」「停止」不受影响。
- 服务没在运行时：`reload: false` →「已设为默认，下次启动时使用」（节点、模式各自或合在一起的写法同现有「已设为当前节点，下次启动时使用」）。
- **依赖**：后端 T9.20（`mode_use`、`node_use` 带 `mode`，已合并），以及 `state.json`/`status` 增加 `mode`（启动或重载成功应用后写入当前模式；需后端出卡）。没有 `status.mode` 就无法判断只换模式的切换何时完成。

### 日志页：事件里显示名称而不是 ID（2026-10-22 定，T10.39；仓库所有者定）

- 日志页载入时读 UCI（已经在读），建两张对照表：节点段名 → `label`（没有 `label` 用段名），订阅段名 → `name`（没有用段名）。
- `model/logs.js` 的 `message(event, names)` 填模板时，`node`、`from_node`、`to_node` 换成节点名称，`sub` 换成订阅名称；涉及 `RELOAD_APPLIED`、`SERVICE_STOPPED`、`NODE_RESOLVE_*`、`NODE_IP_CHANGED`、`NODE_STALE*`、`NODE_INSECURE_IGNORED` 与全部 `SUB_*` 模板。
  名称的取法：`node` 有事件自带的 `label` 时优先用它（事件发生时的名称；09 中只有节点事件带 `label`，它不用于 `sub`、`from_node`、`to_node`）；否则查对照表；都查不到（节点或订阅已删除）→「已删除的节点」/「已删除的订阅」。参数缺失时照旧显示「?」（2026-10-22 T10.39 复审定）。
- 「节点 {node}（{label}）」一类模板改成只显示一次名称：`NODE_STALE`「节点 {node} 已失效」、`NODE_STALE_IN_USE`「当前节点 {node} 已失效」、`NODE_INSECURE_IGNORED`「已忽略节点 {node} 的不安全设置」。
- 悬停（`title`）照旧是原始参数的 JSON（含 ID），方便排查。
- `names` 省略时行为与现在相同（显示 ID），模型保持纯函数。概览页「切换未生效」横幅里的原因（`logs.message(reason)`）也传入它已有的节点名称表（订阅表为空）。
- 已知限制：旧事件只存了 ID，节点改名后显示的是新名称；「原始日志」标签页是 syslog 原文，仍是 ID。要解决需后端在事件与 syslog 中写入当时的名称（如 `RELOAD_APPLIED` 加 `from_label`/`to_label`），先不做，r13 窗口看实际体验再定。

### r13 修正：订阅编辑框与启用开关（2026-10-23 定，T10.40；r13 窗口第 2 条，缺陷）

1. **显式值必须原样预选**：编辑框的「更新间隔」「获取方式」对显式值（`0`/`12`/`24`/`72`/`168`、列表外的值；`auto`/`direct`/`proxy`）都选中对应项；只打开不改，点「保存」或「取消」都**不产生任何暂存改动**。
   r13 实测 PadDock 显式 `24` 打开编辑框后保存变成了 `0`（仓库所有者决定 PadDock 保持「不自动更新」，不改回）。按 LuCI `ui.Select` 的实际行为（`choices` 含 `''` 时自动 `optional`、`sort` 数组决定顺序、`cloneOptions` 复制自有属性）复现并查明原因，写进报告。
2. **「启用」开关按实际改动判断**：该行是否「未应用」= 会话里有该订阅的暂存改动（`uci.changes()`），或表格里开关的当前值与 UCI 中的值不同；不记住「拨过」。拨走再拨回 → 「立即更新」恢复可用。
3. **禁用按钮的提示**：禁用的按钮在部分浏览器不显示 `title`；把「请先保存并应用」放在包裹按钮的 `span` 上（按钮可用时去掉）。

**复审结论（2026-10-23，T10.40 已合并）**：第 2、3 条已修。第 1 条在宿主机上**没有复现**：用 SDK 24.10.8 原码的 `ui.Select`、`ListValue.renderWidget`、`cloneOptions` 跑合并前的代码，六种间隔与三种获取方式都原样预选，保存与取消都不写入。原因仍未查明（H28K 是 24.10.5 的 luci-base、proton2025 主题都可能有关），留到下一个真机窗口在浏览器里查：打开显式 `24` 的订阅编辑框后，看下拉的选中项与 `<select>` 的值。
顺带修了一处：继承的选项本来就没写时，编辑框「保存」不再调用 `uci.unset`。

### r13 修正：页面默认值与 schema 一致（2026-10-23 定，T10.41；r13 窗口第 11 条，缺陷）

- 配置里没写的选项，页面要显示后端的默认值（`lib/schema.uc`）：`Flag` 的 `default` 与 schema 相同；`Value` 有默认值的，`default` 或占位文字写 schema 的值（只作显示，不因此写入）。r13 发现规则与 DNS 页「允许国内兜底」显示为关（实际默认开）、「DNS 探测域名」为空（默认 `www.google.com`）；保存时可能把它们写成关和空。
- 逐页对照所有表单选项（概览的启用、访问控制、规则与 DNS、订阅通用设置、更新、高级）。
- **静态测试**：用宿主机 ucode 把 `schema.uc` 的各段默认值导出为 JSON，载入各页视图（测试替身记录每个选项的 `default`），凡选项名与 schema 字段对得上、页面写了 `default` 的必须相等；`Flag` 与 schema 默认为 `true`/`false` 的字段必须写 `default`。以后 schema 改默认值，测试会提醒同步页面。
- **列表的默认值**（复审补充，2026-10-23；**r16 起保存规则由「r16 修正：不改保存不写默认值」取代**，显示规则不变）：页面要求必填的列表（国内 / 可信 / 直连 DNS）用 `default`，保存时写入后端的默认值；「留空即用后端默认」的列表（更新页的发布通道）只用占位文字，不写 `default`，否则一保存就把当时的默认地址写死进配置。静态测试按这条检查。
- 复审结论（T10.41 已合并）：规则与 DNS 页两项缺陷已修；高级页、更新页的输入框改用占位文字，留空不写入；直连 DNS 暂按当前 schema（两个地址），T10.45 随 T9.28 改。

### r13 修正：访问控制页（2026-10-23 定，T10.42；r13 窗口第 4 条）

1. **编辑框字段顺序**：启用 → 名称 → 设备 → IP / 网段 → 策略 → 游戏模式（设备与 IP / 网段都是指定受控端，放在一起）。
2. **顶部说明改成白话**（仓库所有者定：不引用别的应用、不出现 UCI 原名）：删掉 helloworld 对照，改为：
   「想让所有设备走代理：未列出的设备选『跟随默认模式』，个别不需要代理的设备在下面设为『直连』。只想让部分设备走代理：未列出的设备选『直连』，再在下面列出要走代理的设备。」
3. **「添加」放到表格上方右侧**（块内按钮规则，T10.27）：不用 GridSection 自带的左下角按钮（`renderSectionAdd` 返回空），在表格上方的右对齐行里放「添加」（`cbi-button-add`），行为与自带的相同（直接打开编辑框）。
4. **「不起作用」标记按页面当前值算**：含表格里改了未保存的、编辑框「保存」后暂存未应用的。r13 实测编辑框把策略改为「跟随默认模式」并保存后没有标记；查明原因（如编辑框保存后的重画没有重新计算）并修正。

**复审结论（2026-10-23，T10.42 已合并）**：第 4 条的原因：编辑框保存后，SDK 先对父 Map `load()`、`reset()`，`renderContents()` 先生成各块的新节点，再替换 `map.root` 的内容；原代码在生成新节点时就计算标记，`formvalue()` 从旧的 root 里找控件，读到的是旧表格的值。现在等 `renderContents()` 完成（新控件已装进 root）后再计算。

### r13 修正：概览页启动反馈与节点下拉（2026-10-23 定，T10.43；r13 窗口第 6、7、16 条）

1. **点「启用」或「启动」后立即反馈**：状态处显示「正在启动…」，「启动」按钮不可用；同时每 2 秒读一次 `status`（不等自动刷新），直到状态变为 `starting`/`running`/`degraded`/`failsafe`（交给正常显示）、变为 `error`（显示原有的错误）、或 60 秒仍未变化
   → 「启动没有完成，可到日志页查看原因」，按钮恢复。「重启」同理（先看到 `stopped` 不算结束，要等到上面几种状态之一）。「启用」走 LuCI 的保存并应用，应用完成后开始计时。
   后端 T9.27 让 daemon 一启动就写 `starting`、init 不再先跑 `check`；前端这一条不依赖它，但 T9.27 合并后反馈会更早结束。
2. **节点下拉加宽**：长节点名能看全——`min-width: 16em`（相对单位，X7），在窄屏上仍能换行，不出现横向滚动。

**复审结论（2026-10-23，T10.43 已合并）**：
- 「启用」：LuCI 应用成功时只发 `uci-applied` 事件，应用被取消或失败没有事件。所以页面只在收到 `uci-applied` 后才开始等待；取消、失败、撤销、再拨一次开关或离开页面都不进入等待，也不靠延时猜。
- 已知限制：LuCI 发出 `uci-applied` 后约 `apply_display` 秒（默认 1.5 秒）会整页重新加载，「启用」后的「正在启动…」只显示这一小会。重新加载后页面按 `status` 正常显示；T9.27 之后 daemon 一启动就写 `starting`，所以一般直接看到「启动中」。要在重新加载后接着等，需要把等待状态存进 `sessionStorage`、加载时恢复，留待以后（真机上看效果再定）。
- 「启动」「重启」不再经 `createHandlerFn`（它结束后会把按钮重新设为可用，与等待期间按钮不可用冲突），按钮状态由等待逻辑管理。

### r13 修正：块内行与表格操作列（2026-10-23 定，T10.44；r13 窗口第 2、13、14 条；跨页面）

1. **结果文字与按钮同一行、垂直居中**：订阅块右下（结果、进度与「全部更新 / 添加」）——文字与按钮放在同一个右对齐的 flex 行（`align-items:center`），文字元素去掉自带的上下外边距（`p` 换成 `span`/`div`，或 `margin:0`）。更新页按上文「更新页」：状态、进度、结果与按钮共用一行，窄屏可换行。
2. **表格操作列不竖排**：访问控制、订阅的操作列按钮文字不换行（`white-space:nowrap`），操作列按内容取宽度（不压到比按钮还窄）；窄屏卡片布局保持原样。与节点页（T10.19 已做）一致。

### r13：直连境外 DNS 的开关与检测（2026-10-23 定，T10.45；r13 窗口第 10 条；依赖后端 T9.28）

依据 03「直连境外 DNS（可选）」、05 `dns.direct_dns_enabled`、10 `dns_test` 作业。
- 规则与 DNS 页「直连 DNS」上方加开关「启用直连境外 DNS」（`Flag`，默认关）；关时「直连 DNS」列表照旧可编辑、可检测（检测不看开关）。
- 说明：「直连境外 DNS 由路由器直接向境外 DNS 查询：被墙域名一定解析不了，常见境外 DNS 的直连查询在国内多数网络里会被重置。只在节点域名被污染、或代理不可用时仍需解析未被墙的境外域名时打开，打开前先用『检测』看看。」
- 「检测」按钮（列表下方、按块内按钮规则）：`ap.run_job('dns_test', [])`，进度「正在检测直连 DNS…（已用 N 秒）」；结果每个地址一行：
  未被墙的「<地址>：<域名> 3 次成功 2 次，约 120 毫秒」（0 次成功写「3 次全部失败」）；被墙的全失败写「被墙域名无法直连解析（正常）」，有成功如实写「被墙域名 3 次成功 1 次」；`unsupported` 写「这种写法不支持检测」。
  结果下加一句：「路由器自己的流量若经过其他代理插件（例如 ssr-plus 开着），结果反映的是那条路径。」
- 作业失败照「UI 规则」的长作业做法显示原因并恢复按钮。

**复审结论（2026-10-23，T10.45 已合并）**：作业成功但结果里没有 `results` 时显示「直连 DNS 检测未返回结果。」，不当作空的成功。每行的分隔符可翻译，中文用全角「：」「；」。检测用的是已应用的配置（作业读 UCI），不是表单里未保存的值。

### r13：取消三包手动回滚（2026-10-23 定，T10.46；r13 窗口第 15 条；依赖后端 T9.29）

依据 08「取消三包手动回滚」。**取代**「更新页：回滚一起回滚」（T10.31）的页面部分：
- 更新页只有 `aether-xray` 一行保留「回滚」（确认框与结果照 T10.31 之前的单包写法）；`aether-proxy`、`luci-app-aether-proxy`、`luci-i18n-aether-proxy-zh-cn` 三行不再有「回滚」。三包一起回滚的确认框、`companions` 结果与「刷新页面」提示删除（模型与翻译里不再用到的条目一并删）。
- 软件包表下方加说明：「如需安装其他版本：从发布页下载对应版本的三个包，在系统的『软件包』页面上传安装，或用 opkg install。降级前注意：新版本的设置旧版本可能不认识，必要时先恢复默认配置。」
- 安装、立即更新照旧；安装后检查失败的自动恢复（「安装后检查失败，已回滚到 …」）照旧显示。

### r14 修正：列表的自定义校验放过空的添加框（2026-10-23 定，T10.47；r14 窗口前端第 4 条，缺陷；跨页面 X14）

- 现象：规则与 DNS 页、更新页什么都不改点「保存」报错（「选项『国内 DNS』包含无效的输入值。DNS 上游格式无效。」「选项『通道地址』包含无效的输入值…」），直连 DNS 空的「-- 请选择 --」下方直接显示「▲ DNS 上游格式无效。」。
- 原因（对照 SDK 24.10.8 核实）：`ui.DynamicList` 的添加框（有预设时是 `Dropdown` 的 `create-item-input`，没有时是文本框）用 `addValidator(…, optional=true, validate)` 挂上选项的校验；`validation.js` 的 `validate()` 对空值只做「可选」检查，之后**仍调用**自定义校验函数。添加框平时是空的，所以我们的校验函数收到 `''` 并报错，整个选项算无效。宿主机的 LuCI 替身不这样调用，所以没测出来。
- 修法：所有 `form.DynamicList`（含 `widgets.DeviceSelect` 等子类）上的自定义 `validate` 对 `''` 返回 `true`；列表是否为空由 `rmempty=false`（LuCI 自己的「不能为空」）或保存前的整体校验判断，不靠单项校验。涉及 `china_dns`、`direct_dns`、`channel_urls`；`boot_check_targets`、`lan_ifaces` 现在已放过 `''`，保持。
- 测试替身照 SDK 的 `ui.DynamicList` 补上：渲染后对每一项**和**空的添加框各调用一次校验（以 SDK 源码为准）。加静态检查：各页带 `validate` 的 DynamicList，用 `''` 调用其校验必须返回 `true`。
- UI 规则加一条（见下）。

### r14 修正：概览页自动刷新、重启的状态顺序、「应用」按钮（2026-10-23 定，T10.48；r14 窗口前端第 1、2、7 条；依赖后端 T9.32，已合并）

1. **自动刷新连启用状态一起更新**：页面开着时服务在别处被启用（或停用、换节点、换模式），横幅「服务未启用」、「启用」开关、节点与模式下拉的当前值、组件表都要跟着更新，不用重开页面。
   做法（**现行 T16.140 替代原每刷重载约定**）：首读配置成功后首刷不重复 unload；自动刷新读 `status` 后，仅在配置同步的 60 秒期限到期时重新读 UCI（`uci.unload('aetherproxy')` 同步、再 `uci.load`）。期限沿既有 60 秒时间基准推进，不从 RPC 完成时间重新计时，避免耗时与轮询抖动把 60 秒档拖到 120 秒；59999ms 尚未到首个期限不触发读取，不增加独立定时器。手动刷新及切换等必要操作及时同步，更新启用、当前节点、当前模式与节点名称；正在保存启用开关、正在切换节点或模式时普通刷新不读。
   用户在下拉里改了还没点「应用」的选择不被覆盖。组件表一直「读取中…」的原因先复现再修（怀疑：打开页面时服务停着，之后第一次读到运行状态时没有触发组件表重读——原条件只在 `since` 变化且之前读到过运行状态时重读）。
2. **重启的状态顺序**：仓库所有者要「正在停止 → 正在启动 → 启动中 → 运行中」（「已停止」一瞬可以略过）。（**文字由 r16 改为「停止中 → 启动中 → 运行中」**，等待态与状态名同一个词，见「r16 修正：状态文字与颜色、冲突提示」；判断规则不变。）
   - 点「重启」时记下当时 `status` 的 `since`（基准）。先显示「正在停止…」，「启动」「重启」不可用。
   - 等待期间读到 `stopping`，或读到 `starting`/`running`/`degraded`/`failsafe` 但 `since` 仍等于基准（旧进程）→ 仍显示「正在停止…」。
   - 读到 `stopped`，或服务操作已返回且状态不再是旧进程 → 改显示「正在启动…」（T10.43 的等待）。
   - 读到 `since` 不等于基准的 `starting`/`running`/`degraded`/`failsafe`/`error` → 结束等待，按正常显示（启动中 → 运行中，或错误）。60 秒仍未结束 → T10.43 的超时文字。
   - 状态名 `stopping` 显示「正在停止」（docs/10 状态名，后端已加）；点「停止」时读到 `stopping` 也照常显示。「启动」的流程不变。
3. **「应用」不被挤到第二行**：节点下拉、默认模式（标签 + 下拉）与「应用」：模式标签、模式下拉与「应用」放进一个不换行的组；节点下拉 `max-width: 24em`（太长的名字由浏览器截断，完整名字放在 `title`），保留 T10.43 的 `min-width`。桌面宽度下三者在一行；窄屏时整个模式组一起换到下一行，「应用」不单独掉行。

**复审结论（2026-10-23，T10.48 已合并）**：
- 刷新时重读 UCI 失败：保留上一次完整的页面内容，不提示、不写入，下次刷新再读（控制台记一条）。
- 组件表「读取中…」：宿主机能复现的一种情况是服务从停止到运行时 `since` 在同一秒、原条件只比较 `since`，没有重读；现在从停止进入运行也重读。r14 现场是否就是这个原因要真机复验。
- 重启时服务操作还没返回、先读到 `stopped`，也改显示「正在启动…」（复审补了测试）。

### r14 修正：订阅已停用时「立即更新」不可用、窄屏卡片（2026-10-23 定，T10.49；r14 窗口前端第 5 条、第 8 条之一）

1. **已保存为停用**（UCI 里 `enabled=0`）的订阅，「立即更新」不可用，包裹元素提示「订阅已停用」（仓库所有者定）。有未应用的改动时仍提示「请先保存并应用」（优先）。表格里把开关拨开但没保存 → 仍按「有未应用的改动」处理。「全部更新」不变（后端本来就跳过停用订阅）。
2. **窄屏卡片样式**（不急）：订阅卡片的「启用:」开关与标签同一行（同其他字段）；「最近一次结果」的多行内容（结果、时间、跳过）对齐到值那一列，第二行不顶到最左。只改订阅块自己的元素样式（如结果包在 `display:inline-block; vertical-align:top` 的块里、开关外层 `display:inline-flex`），不改主题。

### r14 修正：事件文字（2026-10-23 定，T10.50；r14 窗口前端第 6 条）

- `SUB_UPDATED`：`skipped` 为空（`{}`、缺失或各项为 0）时不写「跳过」那一段。
- `RELOAD_APPLIED`：`from_node` 等于 `to_node` 时不写「已从节点 X 重载到 X」，改为「已重载配置（节点未变：X），用时 N 毫秒」。事件里没有模式字段，页面分不出是不是换模式，所以不写「换模式」；以后要区分需后端在事件里加模式。
- `SERVICE_STOPPED`（以及带 `mode` 的其他事件文字）：`mode` 显示中文名（`bypass_cn` → 绕过大陆，与概览页、访问控制页同一套名字）；悬停仍是原始参数。

### r14 修正：访问控制 IP 范围与说明（2026-10-23 定，T10.51；r14 窗口前端第 7 条、第 8 条之一；依赖后端 T9.33，已合并）

1. 「IP / 网段」接受地址范围 `192.168.8.250-192.168.8.254`（05 `config host` 的 `ip`，起 ≤ 止）。保存前校验与冲突检查照后端（`lib/net.uc` 的 `ip_or_range`、`range_parts` 与 `config.uc` 的冲突检查）同步：模型里照搬的那几个函数一起改，范围与单个、网段之间的重叠照后端算。
2. 「IP / 网段」的说明加格式示例：「单个 192.168.8.250、范围 192.168.8.250-192.168.8.254、网段 192.168.8.0/24」。标签改为「IP / 范围 / 网段（可选）」。表格「设备」摘要里的范围原样显示。
3. 去掉重复（不急）：「未列出的设备」下方的提示只留前半句「所有未列出的设备（包括物联网设备）都会走代理。」，后半句与顶部说明重复。

**复审结论（2026-10-23，T10.51 已合并）**：重复检查照后端，在规范后的值上比较（`x`、`x/32`、`x-x` 算同一项）；重叠提示改为按区间求交集（范围之间可以部分重叠，网段只会互相包含），仍只提示、不拦保存（02）。

### r15：启动失败时写明冲突的插件、`CONFLICT_ENABLED` 提示（2026-10-24 定，T10.52；r15 窗口；依赖后端 T9.34，已合并）

依据 04「与其他代理插件的冲突」、09 `PRECHECK_FAILED`/`START_RETRY`、本章「概览页」`notices` 表的 `CONFLICT_ENABLED`。r15 里 ssr-plus 被重新拉起，aether-proxy 每次启动都被拒，页面只写「启动失败，详见日志页」，仓库所有者看不出原因。

- **显示名**（一处定义，概览页与日志页共用；新建模型文件 `aether-proxy/model/conflicts.js`）：`ssr-plus` → ShadowSocksR Plus+、`passwall` → PassWall、`passwall2` → PassWall 2、`homeproxy` → HomeProxy、`openclash` → OpenClash、`nikki` → Nikki；`clash`、`mihomo` 与未知的名字原样显示。显示名是产品名，不翻译。
1. **概览页：启动失败的原因**。`state` 为 `error` 时，`last_error` 只有 `START_FAILED`，原因在事件里：页面读最近 10 分钟 `warn` 及以上的事件（与切换原因共用一次 `events` 读取，同时只发一个），取最近一轮尝试：最近的 `START_FAILED`，以及它之前、上一条 `START_RETRY` 之后的 `PRECHECK_FAILED`。
   - `missing` 里有 `conflict:<名>` →「检测到 <显示名> 正在运行，请先在它的页面停用，再启动。」多个插件用「、」连接，「它的」改为「它们的」。
   - `missing` 里有 `conflict-check:<原因>` →「无法检查其他代理插件：<原因>」。
   - `missing` 的其他项（如缺组件）→「启动前检查未通过：<各项>」。
   - 不是 `precheck` 那一步失败，或找不到对应事件、事件读取失败 → 照旧「启动失败，详见日志页」。
   - **自动重试**：这轮之后有 `START_RETRY`（`attempt`、`in_secs`）→ 在原因后接一句「将在约 N 秒后第 K 次重试」，N = 事件时间 + `in_secs` − 现在，向上取整；N ≤ 0 时写「即将第 K 次重试」。每次刷新重算。
2. **`CONFLICT_ENABLED`**（概览页待处理提示，一个插件一条，替换现在的「Unhandled notice」兜底）：
   「<显示名> 没在运行，但仍处于启用状态，配置变化或重启路由器时可能被重新拉起，与 Aether Proxy 冲突。」（程序名照 T10.2 写「Aether Proxy」，不写包名）后面按实际成立的项接：
   `boot` 为真 →「请在『系统 → 启动项』里关闭它的开机自启。」；`configured` 为真 →「请在它的页面里停用。」两项都真就两句都写，都不真就只写前一句。（**r16 起去掉开机自启那句**，见「r16 修正：状态文字与颜色、冲突提示」第 3 条。）
   与后端建议文案的不同：分开写成两条做法，因为开机自启要在 LuCI 的启动项页面关，不在插件自己的页面。
3. **日志页**：`PRECHECK_FAILED` 的 `{missing}` 里，`conflict:<名>` 显示为「与 <显示名> 冲突」，`conflict-check:<原因>` 显示为「无法检查其他代理插件（<原因>）」，其他项原样；模板不改，悬停仍是原始参数。概览页切换原因复用日志模型的地方跟着变。

**复审结论（2026-10-24，T10.52 已合并；实现者 GPT 5.6-Sol）**：「最近一轮尝试」按事件在 `events` 返回数组里的位置配对（三条事件可能同一秒；事件按写入顺序返回），以前一条 `START_RETRY` 为界。复审改了三处：程序名改回「Aether Proxy」并去掉显示名闸门里的例外（设计原稿照抄了包名）；多句拼接改用可翻译的分隔（下条 UI 规则），中文不再在句号后多一个空格，原有的「缺少组件 chinadns-ng」提示同样改了；补了「最近一轮没有自己的 `PRECHECK_FAILED`」的边界测试。

### r16 修正：访问控制编辑框里的校验与重叠提示（2026-10-24 定，T10.53；r16 窗口前端第 4、5 条，缺陷）

- 现象：编辑框里加 `192.168.8.200-192.168.8.100`（起 > 止），「保存」后直接进了表格，没有报错；之后「保存并应用」会让整份配置无效。新加与另一条规则地址重叠、策略不同的条目，也没有重叠提示。
- 原因：页面的预检（`model.validate`）只挂在页面底部的「保存」「保存并应用」上；编辑框的「保存」走 GridSection 自己的 `handleModalSave`，直接暂存到会话，不经过预检。页面右上角 LuCI 自带的「应用」同样不经过。
- 修法：
  1. 「IP / 范围 / 网段」（`ip`）选项加单项校验：用模型里照搬后端的那个格式检查，非法项在编辑框里就标红、报「… 不是合法的 IPv4 地址、范围或 CIDR。」，LuCI 自己会拦住编辑框保存（对 `''` 返回 `true`，X14）。
  2. 覆盖 GridSection 的 `handleModalSave`：保存前用编辑框里的当前值替换该段，与会话里其他规则一起跑 `model.validate`；有错误 → 编辑框不关、显示错误、不暂存；只有重叠提示（warnings）→ 照常保存，再用页面同样的 `warning` 通知显示。
  3. 页面底部两个按钮的预检保留。
- 「IP / 范围 / 网段」说明的两句改用 T10.52 的可翻译分隔拼接（中文句号后不留空格）。

**复审结论（2026-10-24，T10.53 已合并）**：编辑框保存被拦时，错误显示在编辑框顶部（同一时间一个错误框，再次保存先换掉）。LuCI 的 `ui.addNotification` 插在 `#maincontent` 最上面，编辑框开着时被遮罩挡住，用户只会觉得「保存没反应」——复审改的。重叠提示在保存成功、编辑框关上后用页面通知显示（看得见）；页面底部按钮的报错照旧用页面通知。

### r16 修正：不改保存不写默认值（2026-10-24 定，T10.54；r16 窗口前端第 2 条，缺陷；跨页面）

- 现象：规则与 DNS 页什么都不改点「保存」，写出 `direct_dns_enabled='0'`、`allow_china_fallback='1'`。
- 原因（对照 SDK 24.10.8 核实）：`form.Flag.parse` 不和原值比较——值等于 `default` 且 `rmempty`/`optional` 为真才删除，否则一律写入；这两个开关设了 `rmempty=false`，所以每次都写。列表（`DynamicList`）显示 `default` 时，`AbstractValue.parse` 拿显示出来的默认值和原值（空）比较，也会写入。
- 规则：**保存时，值与当前生效值（配置里的值，没有就是 schema 默认）相同 → 什么都不做；改成 schema 默认 → 删除该项；改成别的值 → 写入。** 配置里本来显式写着默认值、没改，也不动它。
- 做法：新建一个共用的小模块（如 `aether-proxy/form-defaults.js`），给 `Flag`、`Value`、`ListValue`、`DynamicList` 包一层 `parse`/`write` 实现上面的规则；各页面的表单选项都用它（规则与 DNS、更新、高级、订阅通用设置与订阅行、访问控制、节点编辑框）。必填的列表（国内 / 可信 / 直连 DNS）在列表被清空时仍按「不能为空」报错。
- 测试替身照真 LuCI 的 `Flag`：未改动时 `formvalue` 是显示出来的值（缺省即 `default`），`parse` 不比较原值。加跨页面静态检查：各页面用默认配置渲染、不改任何控件、`parse` 全部选项，`uci.set`/`unset` 调用为零。

**复审结论（2026-10-24，T10.54 已合并）**：
- **被隐藏的选项**（依赖不满足）：保存时保留原值，不删——原来 SDK 会删掉，这本身就是「没改却产生改动」，也会让切换传输方式再切回来时丢值（与 05 T9.14「不生效的字段保留、不报错、不渲染」一致）。
  **例外：后端会拿来做冲突检查的字段，被隐藏时照 LuCI 原来的做法删掉**：`host.udp`（直连）、`node.mux`（Vision 流控）、`node.flow`（非 VLESS）。否则例如 VLESS+Vision 改成 Trojan 后，留着的 `flow` 会让这个节点永远开不了 Mux。仓库所有者定（方案 A）；后端同时出 T9.36，把「Mux 与 Vision 冲突」只对 VLESS 检查。以后新增后端冲突检查的字段，要同步加进这份名单。
- Mux 的单项校验只在流控显示着（VLESS）时看它的值。
- 列表的顺序算改动（可信 DNS 有主备之分）。

### r16 修正：状态文字与颜色、冲突提示（2026-10-24 定，T10.55；r16 窗口前端第 1、8 条；`CONFLICT_ENABLED` 随后端 T9.35）

1. **状态文字统一用「…中」**（仓库所有者定）：`stopping` 停止中、`starting` 启动中、`running` 运行中。页面点击后的等待态与服务上报的状态用同一个词：点「重启」立即「停止中」，点「启动」或拨开「启用」后的等待显示「启动中」；不再有「正在停止…」「正在启动…」。T10.48 的顺序与判断不变（停止中 → 启动中 → 运行中，旧进程的「运行中」不算数）；超时文字不变。
2. **颜色（方案 A）**：运行中绿；停止中、启动中（含等待态）蓝；降级、故障放行黄；启动失败红；已停止灰。写法见「概览页」着色一节的 r16 补充（新等级 `busy`；灰用 `opacity`）。
3. **`CONFLICT_ENABLED`**：后端 T9.35 起只在「配置里启用」时给出。提示只写前一句与「请在它的页面里停用。」；不再写开机自启那句（LuCI「启动项」页列不出 shadowsocksr 这类传统 rc 脚本）。`boot` 仍在参数里，不显示。T9.35 合并前收到只有 `boot` 为真的提示时，只写前一句。

**复审结论（2026-10-24，T10.55 已合并）**：等待态直接用状态名（`STATE_TEXT`），颜色等级 `busy`；「已停止」的灰用独立的表现字段（只在 `stopped` 时为真，等待态覆盖时不继承）。`waiting_network` 仍显示「等待网络」，颜色同启动中。

### r16 修正：日志页筛选行与事件文字（2026-10-24 定，T10.56；r16 窗口前端第 6、7 条）

1. **筛选行**：左边「等级 [下拉]」「事件码 [下拉]」两组，组与组之间留间距；右边单独放「自动刷新」开关（同概览页右上角的写法）；窄屏时换行，不出现横向滚动。
2. 只换模式的 `RELOAD_APPLIED` 文字里「用时」改为「耗时」，与其他事件一致。
3. `CMD_FAILED`：`stderr` 为空时写「命令 X 退出码 2」，不带末尾冒号；有内容照旧。

### r16 修正：窄屏卡片里开关与标签同一行（2026-10-24 定，T10.57；r16 窗口前端第 3 条；跨页面）

- r14 提过，T10.49 给开关外面加了 `inline-flex` 的一层，没生效。
- 已知的结构：SDK 的表格单元格是 `td[data-title]` > 块级 `div[data-field]` > 控件；proton2025（源码在本地 `/workspace/openwrt/luci-extras/luci-theme-proton2025`，`css/cascade.css` 的 `@media (max-width: 800px)` 一节）把标签画成 `td[data-title]::before` 的行内块。块级的 `div` 因而落到标签下一行。为什么其他字段看起来与标签同行、只有开关掉下去，先照这份 CSS 查清，写进报告，再改。
- 要求：所有表格（订阅、访问控制，以及有可编辑开关的其他表格）的卡片样式下，开关与「启用:」标签同一行；只改我们自己的元素（单元格里的外层与控件的内联样式），不改主题，不影响桌面表格与 bootstrap 的卡片（bootstrap 的标签本来就在上一行，保持）。
- 下次窗口在浏览器里核对（清单附控制台命令，读这个单元格各层的 `display`）。

**复审结论（2026-10-24，T10.57 已合并）**：原因——SDK 的可编辑列（`opt.render` → `renderFrame`）在单元格里多两层块级元素（`div[data-field]` 与 `ui.Checkbox` 的 `div.cbi-checkbox`），只读列直接写进 `td`，所以只有可编辑开关落到 proton2025 的行内标签下一行；proton2025 并没有给普通字段设行内样式。修法：包一层 `renderFrame`，只在表格里把这两层设为 `inline` / `inline-flex`；访问控制的游戏模式有依赖，`setActive` 同步内联的显示与隐藏（bootstrap 的 `.hidden` 没有 `!important`）。编辑框里的开关不改。

### r17 修正：必填项的标注与保存前提示（2026-10-24 定，T10.58；r17 窗口前端第 1 条，缺陷）

- 现象：新建节点只填名称、协议 Trojan，编辑框「保存」成功，改动里没有 `address`、`port`、`password`；「保存并应用」后整份配置 `CONFIG_INVALID`。
- **依据以后端 `lib/schema.uc` 为准**（`required`、`protocols`、`requires_when`）。节点：`protocol`、`address`、`port` 必填；`uuid`（VLESS、VMess）、`password`（Trojan、Shadowsocks）、`method`（只 Shadowsocks；VMess 显示但不必填）；`security=reality` 时 `sni`、`reality_pbk` 必填。订阅：`url` 必填。
- **标注**：必填项的标题后加一个「*」（颜色用 `var(--error-color-high, #c53030)`，X7），编辑框顶部写一句「带 * 的为必填项」。标注随协议、安全层变化：切换后立即更新（例如 `method` 在 Shadowsocks 下带「*」，在 VMess 下不带）。
- **保存前提示**：编辑框「保存」前检查当前显示着的必填项，空的 → 编辑框不关、不暂存，在编辑框顶部的错误框里列出「<字段名> 为必填项」（T10.53 的做法：一个错误框，再次保存先换掉）；对应输入框同时标红（自己设内联边框色，不依赖主题的 `cbi-input-invalid`，proton2025 下它不显示）。被隐藏的字段不检查。
- 必填规则在模型里写成一张表，加静态测试：用宿主机 ucode 导出 schema 的 `required`/`protocols`/`requires_when`，与页面的表逐项对照；schema 改了，测试提醒同步。如果发现 schema 必填、页面却没有对应输入（或反过来），停下来报告（交接要求先告诉后端）。

**复审结论（2026-10-24，T10.58 已合并）**：必填表与 schema 逐项对照一致，没有发现页面与 schema 对不上的字段。节点与订阅两个编辑框共用订阅块里的一组函数（同一页面），保存前先查完所有必填项、一项都不解析。

### r17 修正：访问控制的反馈、措辞与名称不重复（2026-10-24 定，T10.59；r17 窗口前端第 2、3 条）

1. **「+」被拒时要有反馈**（仓库所有者定）：添加框输入不合法值点「+」（或回车）没被加进列表时，输入框抖一下、边框变红，并在输入框下方显示原因文字；输入改动后恢复。不依赖主题对 `cbi-input-invalid` 的样式（proton2025 下不标红）。抖动用 Web Animations（`element.animate`，约 300 毫秒左右的水平位移），不加样式表（X7）；颜色用 `var(--error-color-high, #c53030)`。做成访问控制页里一个小函数，`ip`、`mac` 两个列表都用。
2. **重叠提示里未命名的规则用地址称呼**：不写配置序号「#3」（与表格顺序对不上）；没名字时写「<第一个地址>（未命名）」，如「与 192.168.8.252（未命名）重叠」。重复、冲突等其他提示同理。
3. **重复的错误从正在编辑的规则说起**：编辑框保存时，涉及这条规则的重复写成「<值> 已被主机 <另一条> 使用」；页面底部按钮的整页预检保持原写法。
4. **添加框里有没提交的内容**：编辑框「保存」时，`ip`、`mac` 任一添加框（文本框或下拉的输入框）有非空白文字 → 不保存、编辑框不关，错误框写「<字段名> 还有未添加的内容「<文字>」：点「+」添加，或清空」，该输入框同 1 的反馈。（SDK 对普通文本框会把合法的未提交值顺带存进去，对带下拉的会丢掉；统一拦下来。）
5. **名称不允许重复**（仓库所有者定：名称用来区分给不同设备 / 地址分配的策略）：编辑框保存时，非空名称（去掉首尾空白后）与其他规则相同 → 报错「名称「<名称>」已被另一条规则使用」、不暂存，名称输入框同 1 的反馈；未命名的规则不算重名。只在编辑框保存时检查：后端不报这个错（已有重名的配置升级后不会整份无效），页面底部按钮的整页预检也不因已有的重名拦保存。

**复审结论（2026-10-24，T10.59 已合并）**：「设备」（MAC）也加了单项校验（对空白放行，X14）；「+」与回车在 SDK 处理之前截住。下拉形式的「设备」添加框，原因文字插在下拉列表里那一项下方，proton2025 下的观感待真机看。

### r17 修正：日志事件文字（2026-10-24 定，T10.60；r17 窗口前端第 4 条）

1. `PRECHECK_FAILED`：`missing` 全是冲突项时写「预检失败：与 <显示名> 冲突」（多个用「、」）；有冲突也有其他缺项时写「预检失败：与 X 冲突；缺少 Y」；没有冲突项照旧「预检失败：缺少 …」。旧事件里的 nft 表名（T9.34 之前的 `conflict:ss_spec`、`conflict:ss_spec_mangle` 等）也映射到插件显示名（`ss_spec`、`ss_spec_mangle` → ShadowSocksR Plus+），映射放在 `model/conflicts.js`。
2. `START_FAILED`：步骤名译成中文（`precheck` 预检、`config` 读取配置、`render` 生成配置……，以 `lib/daemon.uc` 里实际出现的步骤为准逐个列出；`reload:<步骤>` 写「重载时<步骤>」、`monitor:<步骤>` 写「监控时<步骤>」；未知步骤原样）；`detail` 里的冲突项用 1 的写法。悬停仍是原始参数。

**复审结论（2026-10-24，T10.60 已合并）**：「无法检查其他代理插件（原因）」也不写「缺少」，与冲突项同一组（实现时留了 TODO(design)，复审定）；例：「预检失败：无法检查其他代理插件（…）；缺少 component:xray」。参数里的 `$&` 等替换字符原样显示。

### r18：节点编辑框的加密方式下拉与格式检查（2026-10-25 定，T10.61；r18 窗口前端第 4、5 条，仓库所有者提）

1. **加密方式按协议给下拉框**。现在是一个 Shadowsocks 与 VMess 共用的文本框，切到 Shadowsocks 时还显示 VMess 的「auto」占位。改为两个 `ListValue`，都设 `ucioption = 'method'`（SDK 的 `remove` 认这种别名：另一个同名选项在显示时不删），一个只在 Shadowsocks 下显示、一个只在 VMess 下显示：
   - Shadowsocks：后端 `SS_METHODS` 的 9 种，顺序照抄；必选、没有默认值，首项「-- 请选择 --」（值 `''`），必填标注与保存前提示沿用 T10.58（`method` 在必填表里的键不变，表里的字段名对应到这个选项）。
   - VMess：`auto`、`aes-128-gcm`、`chacha20-poly1305`、`none`、`zero`，默认 `auto`；按 X15，没设过的节点选 `auto` 不写、改回 `auto` 删除该项。
   - 已保存的值不在列表里：照 `renderPreservedList` 原样显示为一项，不改不写。Shadowsocks 下这样的值同时报「不支持的加密方式」（后端 `unsupported_method`，配置会无效）；VMess 下不报（Xray 把不认识的值当 `auto`，后端不查，docs/05 校验规则 7）。
   - 切协议后：隐藏的那个不动配置（T9.14「不在用的字段保留」）；显示出来的那个读同一个 `method`，值不在它的列表里就按上一条显示。
   - 页面的 `SS_METHODS` 写在节点模型里，加静态测试：用宿主机 ucode 导出后端的 `SS_METHODS`，与页面的列表逐项、按顺序对照（同 T10.58 的做法）。
2. **格式检查，同「端口」一样即时提示**：用选项的 `validate`（与 `datatype` 同一套机制，输入时、离开时提示，和端口一致）。**页面只查后端查的、不比后端严**：比后端严会让订阅导入的、后端认可的节点在页面上存不了。逐项：
   - `address`：照后端 `config.uc` 的 `address`——全是数字和点时必须是 IPv4；否则按 `net.uc` 的 `domain`（总长 1–253，每段 1–63 个 `[A-Za-z0-9_-]`、首尾不是 `-`，不接受末尾的点）。替换现在的 `datatype = 'host'`（LuCI 的 `host` 接受 IPv6 和末尾的点，后端不接受）。**不接受 IPv6**：按设计只支持 IPv4（docs/05 `address` 为「域名或 IPv4」；节点 IP 要进 nft 的 `node_ip4` 集合，见 `render/nft.uc`）。r18 结论里的「含 IPv6」是笔误，后端已更正。
   - `uuid`（VLESS、VMess）：按 docs/05 校验规则 7 的 UUID 一项，按 UTF-8 字节计长度（`TextEncoder`）：1–30 字节任意；32–36 字节时去掉 `-` 后恰好 32 位十六进制；其余报错。不等后端 T9.37 合并。
   - `reality_pbk`：恰好 43 个 `[A-Za-z0-9_-]`；`reality_sid`：十六进制、偶数长度、不超过 16（空不报）；`pinned_cert_sha256`：逗号分隔，每项去掉首尾空白与冒号后是 64 位十六进制（空项跳过）。都照 `config.uc` 的 `check_node`。
   - 已有的不变：端口、`ws_heartbeat`、Mux 两个并发数（范围）、`xhttp_extra`（JSON 对象）、Mux 与 Vision。
   - **不加检查**：SNI、Host、路径、gRPC 服务名、XHTTP 模式、按名称校验证书、spiderX、ALPN、ECH、PQV。后端对它们只要求是字符串（ECH、PQV 是 T9.14 定的不透明字符串），由 Xray 判断。要查得先改后端与 docs/05。
   - 错误文字说清格式，例如「不是合法的 IPv4 地址或域名」「REALITY 公钥应为 43 个字符的 base64url」「UUID 应为 32 位十六进制（可带 -），或不超过 30 字节的字符串」「short ID 应为十六进制，长度为偶数且不超过 16」「每项应为 64 位十六进制（可带冒号）」。
   - 空值不在这里报（X14 的精神；必填交给 T10.58 的保存前提示）。被隐藏的字段不检查（`isActive`）。
3. **编辑框「保存」也列出格式错误**：T10.58 的保存前检查只查必填；现在一并收集显示着且 `isValid` 为假的选项，把 `getValidationError` 列进同一个错误框（与访问控制 `validateModal` 的做法一致），编辑框不关、不暂存。否则 SDK 解析失败的提示走 `ui.addNotification`，被编辑框的遮罩挡住。

**复审结论（2026-10-25，T10.61 已合并）**：两个加密方式选项照设计用 `ucioption` 共用 `method`。复审改了三处：编辑框错误里「字段名：原因」改用可翻译的 `_('%s: %s')`（中文全角冒号）；T9.37 已合并，UUID 也和其他格式一样逐例对照后端 `config.normalize`，前后端结果一致；补了地址 `1.2.3.256`、37 字节（32 位十六进制加 5 个横线）的 UUID、格式错误字段红框三处测试。

### r18：概览页的检测结果、组件读取与站点列表（2026-10-25 定，T10.62；r18 窗口前端第 1–3 条）

1. **延迟与节点 IP 一起显示、一起隐藏**：只在 `running`、`degraded`、`failsafe` 下显示最近一次检测（延迟或失败）和节点地址；`starting`、`stopping`、`stopped`、`error` 下两者都不显示（检测栏显示「–」，不显示「多久之前」）。现在 `node_ip` 只在运行中给、`last_probe` 一直给，启动中约 20 秒里出现「有延迟、无 IP」，而那个延迟是上一次运行的。运行中但 `node_ip` 暂缺时只是不显示地址，不连带隐藏检测。手动检测的结果（`manual`）同样只在这三种状态下显示。
2. **组件读取超时后自动重试一次**：`components` 返回 `TIMEOUT` 时（设备忙，重启后重读可能超过 20 秒）不立即显示错误，界面保持「读取中…」，自动再发一次；第二次仍失败才显示现在的错误与「重试」。只对 `TIMEOUT`，其他失败照旧立即显示；每一代读取（页面加载、重启后、点「重试」）各自最多自动重试一次。重试期间如果又开始了新一代读取，旧的那次的结果丢弃（沿用 `componentRequest` 的判断）。
3. **站点列表先取**：`probe_sites` 只要 0.12 秒，但排在 status、version、components 后面（同时最多 2 个请求），每次进页都先看到「读取中」。改为 `render` 里第一个发出（站点 → 状态 → 版本 → 组件），页面出来时下拉基本已填好。不放进 `load()`：`load()` 等它的话，rpcd 卡住时整页要白屏到超时（15 秒）。

**复审结论（2026-10-25，T10.62 已合并）**：照设计实现，没有改动。自动重试在发出前和收到回复后都核对是否还是当前这一代读取。

### r18：访问控制的未添加内容与设备下拉（2026-10-25 定，T10.63；r18 窗口前端第 6–8 条）

1. **未添加的内容不合法时直接说不合法**：编辑框保存时 `ip`、`mac` 添加框有非空白文字，先用该列表自己的单项校验（`validate_ip`、`validate_mac`）判断：不合法 → 错误框写校验的原文（如「192.168.8.200-192.168.8.100 不是合法的 IPv4 地址、范围或 CIDR。」），前面带字段名；合法 → 照旧「点「+」添加，或清空」。输入框的反馈（抖动、红框、原因文字）同 T10.59。
2. **提示里的字段名**：不用选项标题（`IP / 范围 / 网段（可选）`，带「（可选）」），用不带「（可选）」的短名「IP / 范围 / 网段」「设备」，放在书名号里，不留空格：「「IP / 范围 / 网段」里还有未添加的内容「…」：点「+」添加，或清空」「「设备」里的「zz:zz」不是合法的 MAC 地址。」。英文原文同样改写，字段名作为参数传入（不再 `%s has …`）。编辑框标题本身不改。
3. **设备下拉框的自定义输入放到最上面**（仓库所有者提）：设备多时要拉到底才能输入。SDK 的 `Dropdown` 把输入框那一项（`li[data-value="-"]`）放在列表最后，并且多处依赖它是最后一个（新建项 `insertBefore(ul.lastElementChild)`、键盘导航），所以**不移动 DOM**，只在显示上提前：展开的列表是 flex 列（两个主题里 `.cbi-dropdown > ul` 本来就是 `display:flex`，展开时的方向以实际为准，必要时同时写 `flex-direction:column`），给这一项 `order:-1`。只作用于访问控制页的「设备」字段（页面自己的 class 或内联样式，X7 只用排版类）。键盘方向键仍按 DOM 顺序走（输入框在最后一个设备之后），可以接受。用 bootstrap 与 proton2025 的展开样式核对：列表展开后滚动位置在顶部（没有选中项时 SDK 滚到 0），输入框可见。

**复审结论（2026-10-25，T10.63 已合并）**：第 3 条的前提写错了——bootstrap 与 proton2025 展开时都把列表改成 `display:block`（`.cbi-dropdown[open] > ul.dropdown`），只加 `order:-1` 不起作用。实现在这个控件的 `openDropdown` 之后给列表内联 `display:flex; flex-direction:column`，`closeDropdown` 时还原，输入框那一项仍是 DOM 里最后一个。复审把实现写的 `align-items:center` 改为 `stretch`：竖排列表要和原来的 block 一样每行占满宽度，「flex 容器写 align-items（一般为 center）」那条是针对横排按钮行的。提示文字里的原因取自单项校验的译文（去掉开头的值），所以 `validate_ip`/`validate_mac` 的译文要保持「值在最前」。

### r18：日志事件的启动失败与标签页顺序（2026-10-25 定，T10.64；r18 窗口前端第 9、10 条）

1. `START_FAILED`：「启动在 预检 失败：…」改为「启动失败（预检）：与 ShadowSocksR Plus+ 冲突」。英文 `Start failed ({step}): {detail}`。`reload:`、`monitor:` 前缀照 T10.60 的写法放在括号里（「启动失败（重载时生成配置）：…」——以现有译文为准，括号里不再套括号）。悬停仍是原始参数。概览页启动失败原因如果用到同一模板，跟着变。
2. **标签页顺序**（仓库所有者定）：概览 → 节点与订阅 → 访问控制 → 规则与 DNS → 高级 → 更新 → 日志。改 `menu.d` 的 `order`（`advanced` 排在 `rules` 后、`updates` 前，`logs` 最后）与 `tests/luci/menu.test.js` 的顺序；本文「LuCI 页面」表与「公共模块与菜单」里的顺序同步。以后的 `rN-frontend-checklist.md` 按这个顺序（概览因要停启服务仍放最后）。

**复审结论（2026-10-25，T10.64 已合并）**：照设计实现，没有改动。

### r19：概览页运行状态的行距与「延迟：–」（2026-10-25 定，T10.65；r19 窗口前端第 1、2 条）

1. **行与行之间固定间距**：「运行状态」块里，状态与按钮行、原因 / 境外域名解析（可能不显示）、节点与检测行，三者放进一个竖排 flex 容器（`display:flex; flex-direction:column; align-items:stretch; gap:0.75em`），间距只由 `gap` 决定。中间一块不显示时直接不放进去（不要放空元素，否则会多一份间距）；中间那块里的文字用 `div`，不用带主题外边距的 `p`。现在停止时没有「境外域名解析」那一行，按钮行和检测行贴在一起。
2. **检测栏的「–」改为「延迟：–」**（仓库所有者定）：T10.62 起非运行状态下 `probe_text` 为空，页面只显示一个「–」；改为可翻译的整句「延迟：–」（原文 `Latency: –`，X3 不在原文首尾留空格）。其他文字不变：「健康，N 毫秒」「检测失败」，运行中还没检测过时的「尚未检测」。

**复审结论（2026-10-25，T10.65 已合并）**：照设计实现，没有改动。

### r19：访问控制设备下拉的顺序与校验提示（2026-10-25 定，T10.66；r19 窗口前端第 3、4 条）

1. **设备下拉顺序**（仓库所有者定）：「-- 请选择 --」→ 自定义输入框 → 已知设备。展开时 SDK 会把选中项（没选时就是「-- 请选择 --」）滚到可见处：`ul.scrollTop = 选中项.offsetTop - 选中项.offsetHeight`，置顶的输入框因此被滚出去一截。占位项（`li[data-value=""]`）用 `order:-2`、输入框那一项沿用 `order:-1`，DOM 顺序仍不动（T10.63）。占位项排第一时，滚动值算出来是 0，列表停在顶部，两项都看得见。
2. **不出现 LuCI 的「▲」浮层，统一用红字**：保存时盖住下一行的「▲ zz:zz 不是合法的 MAC 地址。」不是浏览器原生气泡，是 LuCI 的提示浮层。校验失败时 `validation.js` 给输入框设 `data-tooltip`，`ui.js` 在聚焦或鼠标悬停时把它显示成浮在页面上的「▲ …」。在访问控制页的 `ip`、`mac` 添加框上监听 `validation-failure`（会冒泡）和 `validation-success`：
   - 失败时去掉 `data-tooltip`、`data-tooltip-style`，把同一句原因放进 T10.59 的红字位置，边框变红。只是输入时不抖动；抖动仍只在点「+」或回车被拒、保存被拦时出现。
   - 成功时清掉红字、恢复边框。
   - 已经显示着的浮层要一并收起。用 `ui.js` 的 `hideTooltip`，以实际代码为准。
   - 只作用于这两个添加框，别的输入框和别的页面仍用 LuCI 的浮层。

**复审结论（2026-10-25，T10.66 已合并）**：第 1 条写的占位项选择器不对——SDK 的 `Dropdown.bind()` 生成的是 `li[placeholder]`（没有 `data-value`），实现两种都认。第 2 条：「▲」浮层不是保存直接弹出的。保存经 `checkDepends()` 重新校验，又打上 `data-tooltip`，之后聚焦或悬停就会显示；实现在失败事件里去掉属性，并用 `ui.hideTooltip({ target })` 收起已经显示的浮层。复审没有改动。

### B17：更新页显示「一起更新」的结果（2026-10-25 定，T10.67；交接 `frontend-entry-b17.md`，依赖后端 T9.38、T9.39，已合并）

后端（08「更新一起更新」）：点 `aether-proxy` 或 `luci-app-aether-proxy` 的「更新」，一次作业装整组——先 `aether-proxy`（有新版才装，装后检查），再两个页面包。结果的 `package`、`from`、`to`、`rolled_back` 仍描述 `aether-proxy` 主事务（跳过时 `from` = `to`），另有 `companions: { "luci-app-aether-proxy": "installed" | "skipped" | "failed", "luci-i18n-aether-proxy-zh-cn": … }`。某个页面包失败时整体 `ok` 为假，`code`/`detail` 取第一个失败的；`aether-proxy` 检查失败而回滚时页面包不动。

1. **结果文字**（模型 `job_result`，只对带 `companions` 的结果；没有 `companions` 的照旧，例如 `aether-xray`、翻译包单独更新）。按顺序拼成一段：同一句里的几个分句用可翻译的 `_('%s; %s')`（中文 `%s；%s`）连接，末尾加句号；第 2 条的刷新提示是另一句，用 UI 规则「多句拼接」的 `_('%s %s')` 接在后面：
   - `rolled_back` 为真 → 照旧「安装后检查失败，已回滚到 <from>」，页面包没动，不再说别的。
   - 主事务：`from` 不等于 `to` →「aether-proxy 已从 <from> 更新到 <to>」（沿用原句）；`from` = `to`（后端没有新版、被跳过）→ **不写这一句**。
   - 页面包：`installed` 的按「界面」（`luci-app-aether-proxy`）、「翻译」（`luci-i18n-aether-proxy-zh-cn`）列出，用「、」连接；主事务更新了写「界面、翻译已同时更新」，主事务被跳过写「界面、翻译已更新」。`failed` 的写「界面更新失败：<原因>」（原因用 `failure()` 对 `code`/`detail` 的写法；多个失败只有第一个有原因，其余只写「翻译更新失败」）。`skipped` 不写。
   - 什么都没装（主事务跳过、页面包全 `skipped`，`ok` 不为假）→「已是最新」。
   - 主事务本身失败（下载、校验等，`ok` 为假且没有 `failed` 的页面包）→ 照旧只显示 `failure()`。
   - 例：「aether-proxy 已从 0.3.0-r1 更新到 0.3.1-r1；界面、翻译已同时更新。请刷新页面。」「界面已更新；翻译更新失败：校验失败。请刷新页面。」
2. **刷新提示**：有页面包 `installed` 时，末尾加「请刷新页面。」（复审改：原写「界面已更新，请刷新页面。」，界面包失败、只有翻译装上时前后矛盾）——正在运行的就是旧脚本，换掉的视图与翻译要刷新才生效。只更新了 `aether-proxy`（页面包都 `skipped`）时不加。没有 `companions` 的结果沿用原来的「页面文件可能已变化，请刷新浏览器。」规则。不在这里调用 T10.12 的过期检测：刚更新完时旧脚本是预期的，那条横幅的措辞（「请清除浏览器缓存」）不适合；刷新后仍是旧脚本时由 T10.12 照常提示。
3. **进度文字**：点 `aether-proxy` 或 `luci-app-aether-proxy` 的「更新」时写「正在更新 aether-proxy 及其界面…」；表格里 `aether-proxy` 那一行 `newer` 为真（后端有新版）时再加一句「服务会短暂中断」。翻译包、`aether-xray` 照旧「正在安装 <包>…」。
4. **错误原因的冒号**：`failure()` 里的 `code` 与 `detail` 现在用写死的 `': '` 拼接，中文页面上是半角冒号；改用可翻译的 `_('%s: %s')`（已有条目，中文「%s：%s」）。同一类问题 T10.61 复审改过。
5. **兼容**：`companions` 是 08「更新接口（固定）」允许新增的字段，旧页面不认识它、照旧只显示主事务。**不改 `tests/compat/fixtures/`**（冻结的 0.3.0-r1 页面文件，发正式版后由后端会话替换）；`tests/compat/` 的测试照常要通过。

**复审结论（2026-10-25，T10.67 已合并）**：结果的形状与 `update.uc` 逐项对照一致（页面包按后端顺序认第一个失败的）。复审改了刷新提示（见第 2 条）。`tests/compat/` 没动，冻结的 0.3.0-r1 页面仍能经当前命令行更新自己。

### B19：节点不健康时的分流降级——概览提示、高级页开关、事件文案（2026-10-27 定，T10.68；交接 `frontend-entry-b19.md`，依赖后端 T9.40，已合并）

后端（02「节点不健康时的分流降级」）：节点不健康、Xray 存活、`main.degrade_gfw` 开着时，**只有绕过大陆**临时按「仅被墙」分流（默认模式为 `bypass_cn` 的，以及设备覆盖为 `bypass_cn` 的设备）；全局、仅被墙、直连不变；恢复健康后还原；不写 UCI。`status` 多了 `degraded_mode`（`"gfw"` 或 `null`）与 `degraded_since`（秒）。

1. **概览页提示**：`status.degraded_mode === 'gfw'` 时，在状态那一行（与「DNS 已回退到原来的上游配置」同一处、同样用警告色）显示「节点不可用，绕过大陆已临时按「<仅被墙的模式名>」分流」，后面括号里接持续时间（`state_duration(now, degraded_since)`，「（已持续 N 分钟）」，同一句话、一个原文条目；`degraded_since` 不是数字时不写括号）。模式名用页面现有的 `MODE_TEXT.gfw`（与默认模式下拉一致）。`degraded_mode` 为 `null` 或没有该字段（旧后端）时不显示。状态读取失败（`ok === false`）时不显示。
   - **不参与「正在切换默认模式」的判断**：`status.mode` 降级时不变，仍是配置并已应用的默认模式；`mode_changed` 照旧只比 `mode` 与 `main.mode`，不看 `degraded_mode`。测试要覆盖「降级中、`mode` = `main.mode`」时没有切换提示。
   - 默认模式下拉、节点下拉不因降级变化。
2. **高级页开关**：`main.degrade_gfw`，`Flag`，默认 1（schema `default: true`，X15：没设过的不改不写），放在「拦截」标签、`fail_open` 之后。标题「节点不可用时只代理被墙网站」；说明「节点不可用时，绕过大陆临时只代理被墙网站，其余直连；恢复后自动还原。全局模式不受影响。」。同时加进模型的 `BOOL_FIELDS`、默认值表与说明表；`tests/luci/schema-defaults.test.js` 的对照随之覆盖它。
3. **事件**：docs/09「事件码目录」加一行 `MODE_DEGRADED` / `MODE_RESTORED`｜warn / notice｜`from`、`to`；`mode`。页面模板（`model/logs.js`），模式参数都显示成模式名：
   - `MODE_DEGRADED`：「节点不可用，绕过大陆临时按「{to}」分流（默认模式：{from}）」——`from` 是默认模式，默认模式为全局而只有设备覆盖被降级时，它会是「全局」，所以写成括号里的「默认模式」，不写成「从 {from} 改为 {to}」。
   - `MODE_RESTORED`：「节点已恢复，分流已还原（默认模式：{mode}）」。
   - `from`、`to` 只对这个事件按模式名显示（`DNS_TIER_CHANGED` 的 `from`/`to` 是 T1/T2，不能套用）；`mode` 沿用现有的映射。悬停仍是原始参数。
4. 09 的目录行与页面模板必须在同一个提交里加（logs 测试要求目录里每个码都有模板，先加目录会让 main 的测试失败）。所以 T10.68 破例允许实现者改 docs/09，只限「事件码目录」里这一行。

**复审结论（2026-10-27，T10.68 已合并）**：事件参数与 `reload.uc` 一致；09 目录行按例外与模板在同一提交里加。复审改了一处：提示和持续时间原来按两句拼接，中文译文末尾没有句号，读成「…分流已持续 5 分钟」，改为一句、持续时间放进括号（见第 1 条）。补了两项测试：`degraded_mode` 是别的值时不显示提示；09 目录里有这两个码的一行（原有测试只查「目录里的码都有模板」，不查反方向）。

### B25：概览页使用热力图

在「高级 → 实验性功能」启用「使用热力图」并保存应用；默认关闭。关闭时不采样、不写历史，概览也不显示热力图或请求历史。

在「概览 → 流量与连接」查看最近 183 天。没有记录的日期留空（不会补零）；已有记录但流量为零的日期仍可查看详情。升级不会补回此前未保留的数据。固定大小的日期格在窄屏可横向滚动。网格上方左侧是月额度和说明，右侧直接选择色阶，不必打开设置面板，也没有格子尺寸开关。

- **颜色**：有额度时 r=(tx+rx)/(quota.bytes/该格日期所在月天数)，以数值日期构造器
  `new Date(y,m,0).getDate()` 得天数，不用 Date.parse。0 流量档 0；正数按
  `<0.25 / <0.5 / <0.75 / <1 / ≥1` 分档 1–5（0.25→2、1→5）。
  空/0/1/2/3/4/5 共 7 档；无额度按
  `min(4,1+floor(4*r/n))` 分位数分档：`n` 为 183 天窗口内有记录且流量 > 0 的天数，
  `r` 为其中流量严格小于当天的天数；相同流量同档，窗口外条目不参与排名。
  正流量仅用 1–4 档，蓝→蓝→黄→橙、不出现红色；`n=1` 为档 1，`n=0` 时已记录日均为档 0，
  0 流量日为档 0 且不参与排名，无记录仍为空档。
  配色使用设计 §4 的 CSS 变量，`prefers-color-scheme: dark` 覆盖；健康度不再改变边框或角标。
- **额度交互**：不限 / 50 GB / 100 GB / 200 GB / 500 GB / 1 TB / 自定义…。
  自定义在同一槽位内变为整数 GB 输入（1–100000），单位同行，保留下拉箭头以切回预设；
  无第二行输入、无确定按钮。回车/失焦提交；Esc/空值/非法值回退上次选择并显示一行错误。
  回车后紧接失焦不会重复提交。1 GB=10^9 字节。不限调用 `stats_quota {action:'clear'}`，
  其余调用 `{action:'set',bytes}`。初始额度匹配预设则选预设，否则填自定义；null 为不限。
  成功只重着色，不刷新页面、不写 UCI、不重载服务；失败在 caption 下方显示
  「保存额度失败（code）」，保留当前选择/输入与原配色，不弹通知。旧的在途历史回复不得覆盖刚保存的额度。
- **持久 DOM**：5 秒轮询不重建 caption、额度控件、网格或实时表格；
  更新表格数值文本及现有格子的 class/title。不会重设正在编辑的选择/输入。
- **tooltip**：日期、代理流量（1024 进位自动单位）、健康占比（百分比及 healthy/observed 秒）、
  观测时长、有额度时的占日均额度百分比，共四/五行。observed=0 显示「—」，仍按流量着色；
  超额比例不裁剪。动态内容仅用文本节点和 title，不传 HTML。
- **说明与失败**：月额度旁的信息提示说明保留近 183 天、颜色越浓用量越大、缺失日期留空。历史读取失败保留最后网格并显示错误。
- **RPC**：`common.js` 声明 `stats_quota(action,bytes)`，ACL 属 write。rpcd 校验 action 为
  show/set/clear；set 的 bytes 为整数 1 GB–100000 GB，以 int64 policy 接收大额度。
  show → 裸 `stats quota`（没有 show 子命令），set/clear → 对应 CLI；JSON 包括错误原样返回。
  参数业务逻辑仍只在 CLI；不新增测试白名单。

### 块结构规则

- 页级标题用 `h2`，放在块外。每个内容块用 `ap.section({ title, description, actions, body, stacked: true })`，顺序为
  可选 `h3` → 一句短说明（可省）→ 右对齐的 `.aether-section-actions`（可省）→ 主体。块标题不重复页标题；由 `h2` 承担标题时，不渲染空 `h3`。
  概览页例外：`h2` 和页头控制行保留在块外，内容块用本地 `section()` 生成 `div.cbi-section > h3`。
  SDK 表单保留原控件与标签结构，用 `ap.form_section` 包装；
  节点与订阅页沿用 T16.23 的紧凑排版，短说明与其右侧的工具行可同处一行，窄屏可换行。
- 表格、加载、空状态、错误和分页/汇总都留在同一块；重绘不把状态挂到页面根。日志按 T16.13 保留块内共享标签行：
  左侧切换标签，右侧清空/截断，切标签不卸载工具栏。
- `title` 只补充原文长解释，不替代按钮名称、操作结果、错误、必需的表单校验或破坏性操作确认。可见短语沿用原文；触屏不能依赖悬停才能完成操作。
- 节点表、订阅表在窄屏均保留表头和列对齐，超宽时只在各自的容器内横向滚动。两张表都含跨行比较与操作列；保留真表格能让用户在同一列比较状态，
  避免主题卡片挤散一行的字段与操作。保持原列定义、行控件和事件，不推广到访问控制等其他表格。

UI 规则：

- 破坏性按钮（删除节点、删除订阅、回滚组件）使用 `cbi-button-remove`，并要求确认；不要使用 `cbi-button-reset`（那是中性的「撤销表单修改」）。
- **长作业的进度与失败恢复**（2026-10-21 定，T10.15；跨页面问题 X11）：r8 窗口中规则与 DNS 页「立即更新」跑了 52 秒，页面没有任何变化，仓库所有者以为没反应就离开了；更新页「检查更新」出过一直置灰的情况。规则：
  1. `common.js` 提供 `ap.job_progress(target, text)` → `{ stop() }`：立即在 `target` 显示「<text>（已用 N 秒）」，每秒更新 N（从调用时算起）；`stop()` 停止计时并清空 `target`。
  2. 每个发起作业的按钮（规则与 DNS 页「立即更新」；更新页「检查更新」「安装」「立即更新」「回滚」；订阅页「立即更新」「全部更新」）：点下后按原规则禁用相关按钮，在按钮旁的提示区开始 `ap.job_progress`，
     文字分别是「正在更新规则数据…」「正在检查更新…」「正在安装 <包>…」「正在回滚 <包>…」「正在更新订阅…」。作业结束 → `stop()`，显示原有的结果文字，按原规则刷新数据。
  3. **失败一定恢复**：作业链上任何一步抛出异常（不只是作业返回失败）→ 显示「操作失败：<异常说明>」，并且**按钮、`busy` 等状态一律在 `finally` 里复原**，页面不会停在置灰状态。节点页的检测作业已有自己的进度（「检测中 n/m」），只按这一条补上 `finally` 复原。
  4. 不做「重新打开页面后接着显示正在跑的作业」：需要后端先提供列出正在运行的作业的接口，留待以后。
- **增删页面文件时同步安装冒烟测试**（2026-10-22，T10.37 删掉 `subscriptions.js` 后 CI 才发现）：`tests/ci/smoke.sh` 逐个检查 `view/aether-proxy/*.js` 是否装上，只在 CI 里跑；`tests/luci/static.test.js` 检查它的列表与包里的页面文件一致。
- **原文首尾不带空格**（2026-10-22 定，T10.36 复审；X3）：`po2lmo` 把空格留在原文里，LuCI 的 `_()` 却先去掉首尾空格再查，带空格的条目在真机上永远不翻译。需要空格时在代码里拼接；`tests/luci/static.test.js` 检查（只放过 X3 本身的 `", "`）。
- **`status` 成功时没有 `ok` 字段**（2026-10-22，T10.35 复审）：成功的 `status` 就是 `state.json` 本身；判断失败用 `ok === false`，不要要求 `ok === true`。替身照真实形态写，不加 `ok: true`。
- **不改保存不写默认值**（2026-10-24 定，r16 窗口；X15）：值与当前生效值相同就不动；改成默认值删除该项；改成其他值才写。见「r16 修正：不改保存不写默认值」。
- **编辑框的「保存」也要过页面预检**（2026-10-24 定，r16 窗口）：GridSection 的编辑框保存直接暂存，不经过页面按钮；有跨段校验的页面要在 `handleModalSave` 里也跑一遍。编辑框开着时的错误显示在编辑框里，不用 `ui.addNotification`（会被遮罩挡住）。
- **多句拼接用可翻译的分隔**（2026-10-24 定，T10.52 复审）：几句话拼成一段时用 `_('%s %s', 'aether-proxy')`（中文译文 `%s%s`），不要直接 `' '` 拼接：英文句子之间要空格，中文全角句号后面不要空格。
- **列表的自定义校验对 `''` 返回 `true`**（2026-10-23 定，r14 窗口；X14）：真 LuCI 的 `ui.DynamicList` 会拿空的添加框（值 `''`）调用选项的 `validate`，报错就保存不了。列表是否为空交给 `rmempty=false` 或保存前的整体校验。测试替身照 SDK 也这样调用。
- **自定义控件要覆盖 `triggerValidation`**（2026-10-22，T10.35 复审）：`Map.checkDepends` 对每个选项调用它；默认实现经 `getUIElement()` 往上找到的是选项自己的外框，会无限递归。
- **测试替身与 LuCI 的同步/异步一致**（2026-10-22 定，r12 窗口）：`uci.unload()` 同步、不返回值；`uci.load()`、`uci.save()`、`uci.changes()` 返回 Promise。替身照 luci-base 写，否则 `uci.unload(...).then` 这类错误测试抓不到（r12 第 1 条就是这样漏掉的）。
- **`ui.createHandlerFn` 不返回任何值**（2026-10-22 定，T10.25 复审）：它在处理函数结束后把按钮重新设为可用，返回值是 `undefined`。不要在它的返回值上接 `.then`/`.finally`；
  处理函数自己管按钮状态（例如切换进行中要保持不可用）时直接绑定处理函数。测试替身照 luci-base 写：不返回值，结束后恢复 `disabled`。
- **布尔属性只传 `null` 或真值**（2026-10-21 定，T10.18；r9 窗口前端第 4 条）：LuCI 的 `E()`/`dom.attr` 只跳过 `null`、`undefined`，其余一律 `setAttribute`，
  所以 `disabled: false` 照样生成 `disabled="false"`——布尔属性只要存在就生效，按钮被禁用。r9 中更新页「检查更新」一打开就点不了，r8 那次「一直置灰」的真正原因也是它。
  写法：`disabled`、`checked`、`selected`、`readonly`、`hidden`、`multiple` 传给 `E()` 时必须是 `条件 || null` 或字面量 `true`/`null`；运行中改状态用 DOM 属性（`btn.disabled = x`）。
  测试：`tests/luci/loader.js` 提供共用的 `E()` 替身，语义与 LuCI 相同（`false` 也会设属性；`disabled` 等的读取等于该属性是否存在，除非之后改过 DOM 属性），各页测试一律用它；
  静态检查：视图中 `E(` 的属性里上述键的值不得是可能为 `false` 的表达式（只允许 `… || null`、`true`、`null`、`cond ? '<值>' : null`）。
- **块内操作按钮的位置与间距**（T10.27，T16.24 更新）：见「块结构规则」。操作反馈放在按钮左侧，不借用 `cbi-page-actions`（一些主题把它画成页脚栏）。降低不透明度（`opacity`）可用于弱化文字，不算写死颜色。
- **确认框用 `ui.showModal`，不用 `window.confirm`**（2026-10-20 定，T10.14；跨页面问题 X10）：浏览器原生的确认框样式跟浏览器、不跟主题（r8 窗口在 proton2025 下截图）。
  统一经 `common.js` 的 `ap.confirm({ title, text, ok, destructive })` → `Promise<boolean>`：用 `ui.showModal(title, [ E('p', text), 按钮行 ])` 显示，按钮行按 LuCI 自己的写法放在 `E('div', { class: 'right' })` 里，
  依次是「取消」（`cbi-button`）与确认按钮（文字为 `ok`；`destructive` 为真时 `cbi-button-remove`，否则 `cbi-button-action`）；点任一按钮先 `ui.hideModal()` 再 resolve（取消为 `false`、确认为 `true`）。
  页面中不得再出现 `confirm(`（静态检查）。各处的标题与按钮：
  | 位置 | 标题 | 确认按钮 | 正文 |
  |---|---|---|---|
  | 概览页关闭「启用」 | 关闭「启用」 | 关闭（destructive） | 原 `disable_confirmation` |
  | 概览页「停止」 | 停止服务 | 停止（destructive） | 原 `stop_confirmation` |
  | 节点页删除 | 删除节点 | 删除（destructive） | 原「确定删除这个节点？」 |
  | 订阅页删除 | 删除订阅 | 删除（destructive） | 原删除计划的确认文字 |
  | 更新页回滚 | 回滚 <包名> | 回滚（destructive） | 原 `row.confirmation` |
  确认框是异步的：调用处等 `ap.confirm` 的结果再继续；取消时的行为与原来相同（概览页关闭「启用」时取消 → 开关恢复为开、不改 UCI）。
- 前端同时发出的请求不超过 2 个（为 uhttpd 的 `max_requests 3` 留出余量）。
- **权限边界**（2026-10-27，复核 6.2）：ACL 给 LuCI 会话 `uci aetherproxy` 写权限，配置里的组件路径（`xray_bin`、`chinadns_bin`）会被以 root 执行，所以**能登录 LuCI 管理本应用 = root**。OpenWrt 默认只有 root 能登录，现状接受；按用户拆分权限记 backlog B22。
- **动态文本一律按文本渲染**（2026-10-27 定，交叉审查 luci F1/F3、复核 D-疑问2）：LuCI 的 `E(tag, attrs, <字符串>)` 与 `dom.content(node, <字符串>)` 把**单个字符串当 HTML**（`innerHTML`），只有数组里的字符串才成为文本节点（luci-base `luci.js`）。所以凡是来自配置、订阅、分享链接、DHCP、事件参数、日志、后端回复的字符串，传给 `E()`/`dom.content()` 时必须放进数组（`E('td', {}, [ name ])`）或用 `textContent`；只有页面自己写死的标记才允许单值字符串。`form` 控件的 `textvalue`/`cfgvalue` 返回字符串时同样当 HTML，要先转义或返回节点。测试替身必须照真实语义（单值字符串 = HTML），并有用例断言 `<img src=x onerror=…>` 之类的名称显示为原文、不产生元素。
- **样式**（2026-10-20 定，T10.3 起；跨页面问题 X7）：页面要在用户的任意主题下可用（H28K 用第三方主题 `proton2025`，另装 bootstrap、argon-plus），所以：
  布局与组件只用 LuCI 标准类名（`cbi-section`、`cbi-value`、`cbi-button-*`、`alert-message <等级>`、`table`）；内联样式只用于排版（`display:flex`、`gap`、`flex-wrap`、`justify-content`、`margin`）
  和**相对**字号（`em`），不写 `px` 字号；颜色只用主题的 CSS 变量，并带上回退值：`var(--success-color-high, #2f855a)`、`var(--warning-color, #b7791f)`、`var(--error-color-high, #c53030)`
  （bootstrap 与 proton2025 都定义了前两个 success/error 变量，warning 只有 proton2025 有，2026-10-20 核对）。**不要用 `label success` 之类的修饰类着色**：proton2025 只有 `.label`，没有这些修饰类。
  控件多的行用 `flex-wrap: wrap`，窄屏时自动换行。flex 容器一律写 `align-items`（一般为 `center`）：默认的 `stretch` 会把按钮拉高（2026-10-20 真机发现，T10.4）。竖排（`flex-direction:column`）的列表用 `stretch`，每行占满宽度（2026-10-25，T10.63 复审）。
  放在 flex 行里的 `select` 写 `width:auto`：主题会把它设成 `width: 100%`（proton2025），在 flex 行里会占满整行、把同一行的按钮挤到下一行（2026-10-20 真机发现，T10.6 之后补）。
- 翻译包 `luci-i18n-aether-proxy-zh-cn` 与功能包分开生成。修改 po 后两个包要一起安装。
- **翻译一律带上下文 `aether-proxy`**（2026-10-20 定，T10.1）：界面文字写成 `_('Refresh', 'aether-proxy')`，po 中对应条目带 `msgctxt "aether-proxy"`。
  原因：LuCI 把设备上**所有**已安装应用的翻译目录（`/usr/lib/lua/luci/i18n/*.zh-cn.lmo`）并成一张表，按「上下文 + 原文」的哈希查找，
  同一原文在多个目录里都有时，用哪一份取决于 `readdir` 的顺序（`lmo.c` 的 `lmo_load_catalog`），不可预测。
  2026-10-20 在 H28K 上逐条核对（用 `cbi.js` 的 `sfh` 算我们每条原文的键，到其他 16 个 lmo 的索引里查）：18 条原文与别的目录撞车且译文不同，
  页面上实际显示的是别人的译文，例如概览页的「Switch」显示成「交换机」（luci-base）、「Refresh」显示成「更新」（ssr-plus），访问控制页的「Follow」显示成「跟随活动接口」。
  只改撞车的原文治标不治本：用户装别的应用（尤其是同类代理应用）随时会带来新的撞车。带上下文后键里含 `aether-proxy`，不会与任何其他应用相同；
  设备上的 `cbi.js`（`_(s, c)`）与 `po2lmo`（`msgctxt`）都支持，已核对 24.10 与 25.12 的源码和 H28K 上的 `cbi.js`。
  - **例外：菜单标题**（`menu.d` 的 `title`）由主题用 `_(child.title)` 翻译，传不了上下文，po 中这几条**不带** `msgctxt`。
    菜单标题仍可能与别的应用撞车（2026-10-20 在 H28K 上核对：目前没有），选词时避开过于通用的词，无法根除。
  - 翻译闸门（`tests/luci/i18n.test.js`）检查：每个 `_()` 都带字面量上下文 `'aether-proxy'`；po 按「上下文 + 原文」查找；
    不带上下文的条目只能是菜单标题；没有被引用的条目算失败。

### B26：TCP 端口范围

概览页默认模式旁新增「端口范围」三档：所有端口 / 常用端口 / 常用与补充端口，
与默认模式使用相同的 label/select 样式和间距，同一行末尾只有一个「应用」按钮。
「端口范围」文字后、下拉前的可聚焦信息图标 `ⓘ` 带「端口范围说明」无障碍标签；
悬停通过 title 显示「只影响 TCP；UDP 始终按原策略代理。」，点击/点按切换内联气泡，
键盘聚焦同样显示（失焦隐藏，Enter/空格可切换）。气泡绝对定位，不占用行内下拉空间；行尾不再常驻提示。
节点或模式变化时先保存端口范围 UCI，再调用
node_use/mode_use，由切换 reload 读取新范围，不额外应用；仅范围变化时保存 UCI 并走
ui.changes.apply(true)，无变化不动作。切换、启用或启动忙碌时范围下拉与应用按钮一并禁用。
范围不混入 node_use/mode_use 参数，不做动态联动，切换档位刷新页面生效。
高级页拦截标签新增「补充端口」；高级页始终可见，仅 common_extra 可编辑并校验，其余两档置灰并提示生效条件；
端口与区间规则见 05，非法输入显示字段错误。
