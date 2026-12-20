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

版本不匹配或不能自证不是杀掉健康实例的许可。继续返回受保护的验证失败，不增加同一健康实例的重启权限，不改变 start/restart/回滚策略。`backend_diagnostic` 的运行版本仅输出字符串或 null，不输出状态对象或身份字段中的嵌套数据。

## 验证

- `tests/unit/runtime-version.uc`：实际状态写入、独立 CLI 模块、monitor 发布及 reload 完成路径，验证版本固化、字段传递和不冒充。
- `tests/update/backend-recovery.uc`：完整恢复模块的 fixture I/O；覆盖相同/不同版本、包修订号、旧版缺字段、无效版本、陈旧 PID/starttime 绑定、受控恢复、目标传递、标量诊断及既有不干预策略。
- 快测：`project.test` 配置的 `tests/host/ucode tests/run.uc` 与 backend-recovery 测试。设备/procd 真机集成和 `full.py` 留给主控复核。
