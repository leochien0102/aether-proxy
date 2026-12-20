# daemon 运行版本自证（T16.176）

## state.json 所有权

- daemon 获得实例锁后，从自身已加载的 `C.VERSION` 固化 `version`，与 `started_at` 一起发布。`C.VERSION` 是含包修订号的版本，不是磁盘上另一个 CLI 的版本。
- `daemon_pid`（整数）和 `daemon_start`（字符串，`/proc/<pid>/stat` 第 22 字段的 starttime ticks）将版本绑定到当前实例；不要与墙钟秒 `started_at` 混用。PID 可重用，因此两者都必须匹配。
- 实例身份读取失败则启动失败，不发布无归属的新版本。状态模块的绑定仅在 daemon 进程内生效，覆盖完整状态替换、monitor、reload、规则刷新和停止写入；内存状态也保留这些字段。CLI/更新器的读改写保留已有字段，不能以自身 `C.VERSION` 补写运行版本。

## 后端更新与恢复

`backend_verify(ctx, opts, before, admissible, target)` 的第五参数可省略，保持旧四参数调用兼容。正向安装（含每一个 bridge hop）、包回滚、仅依赖更新及已知原版本的依赖恢复分别传入其确切运行目标，而非更新器本身的版本。

新实例成功仍需通过原有 PID/starttime 身份检查、健康探测和 `started_at` / `last_probe.at` 新鲜度检查；同时：

1. **旧 daemon 完全缺少 `version`**：沿用原有 fresh 检查，保持旧版兼容。此路径无法证明精确运行版本，是明确保留的兼容限制。
2. **存在 `version`**：必须为非空字符串，且 `daemon_pid`、`daemon_start` 与被 procd 和 `/proc` 验证的实例匹配；显式 null、错误类型、空白串、缺失/错误绑定均不能通过。
3. **有确切目标**：运行版本必须等于目标。仅包修订号的 `-N` 与 `-rN` 表示法等价，不能忽略修订号或只比较上游版本。

版本不匹配或不能自证不是杀掉健康实例的许可。继续返回受保护的验证失败。`backend_diagnostic` 的运行版本仅输出字符串或 null，不输出状态对象或身份字段中的嵌套数据。

## 正向安装的受控激活（T16.177）

`backend_verify` 第六参数是独立的正向 restart 授权；省略时维持旧恢复保护，`admissible=true` 本身不授予此权限。只有后端从已知包版本严格升版、安装返回成功且安装数据库精确等于目标，事务调用点才显式传入。安装前必须确认配置有效且服务启用。普通更新、LuCI 联装和每一跳 bridge 共用该调用点；同版、降级、回滚、仅引擎和依赖收尾不传此授权。

受控 restart 还必须满足：

- 安装前是已知、已注册且 running 的同一 PID/starttime，运行状态健康，没有手停标记；安装后仍是同一健康实例。
- 使用单调钟完整观察至少 2 秒；每次采样均检查身份、注册、运行/健康状态、启用、手停、链预算和动作预算。任何注销、stopping、换实例或其他不稳定信号取消本次健康 restart 权限，不重新累计窗口。
- 发命令前立即再次采样并复查上述条件及剩余观察预算。窗口不足、睡眠失败、未知身份或禁用均不授权。IPK/APK 包钩子已经交接时只观察，不追加健康 restart。
- 同一更新上下文所有 start/restart（含包回滚、仅引擎和依赖恢复）共用一次动作预算，派发前消耗，失败或超时也不返还。不会通过后续恢复调用重复启动；这些调用仍保留各自的有界观察时间。
- 命令成功不等于激活成功：必须确认新 PID/starttime、新鲜启动和健康探测，并继续通过上文 T16.176 目标版本校验。健康但版本不符的实例不能被再次重启或包回滚。

超时后仍采样并保护存活健康实例；已经派发过动作的结果不得标成 `INSTANCE_UNCHANGED`。原有真正不健康实例的恢复策略保留，不借正向授权扩展到未知、手停或禁用服务。包钩子、全局配置和发布逻辑均不修改。

## 验证

- `tests/unit/runtime-version.uc`：实际状态写入、独立 CLI 模块、monitor 发布及 reload 完成路径，验证版本固化、字段传递和不冒充。
- `tests/update/backend-recovery.uc`：完整恢复模块的 fixture I/O；覆盖相同/不同版本、包修订号、旧版缺字段、无效版本、陈旧 PID/starttime 绑定、受控恢复、目标传递、标量诊断及既有不干预策略。
- `tests/update/backend-recovery.uc` 新增完整恢复模块的 2 秒窗口与最终复查竞争、注销/stopping/换实例、手停/禁用/预算、共享动作额度、超时及运行版本不符测试；并连接实际入口选择 → 普通/LuCI/bridge 联装 → 安装事务 → 完整恢复模块，分别覆盖 opkg/apk 的无钩子激活、自动交接、安装失败和目标不符。外部包管理器、网络及 procd 使用确定性 fixture，不等同设备验收。
- 快测：`project.test` 配置的 `tests/host/ucode tests/run.uc` 与 backend-recovery 测试。设备/procd 真机集成和 `full.py` 留给主控复核。
