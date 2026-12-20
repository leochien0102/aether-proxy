# 本地全量 gate 与隔离接口

## 标准本地全量

标准本地全量入口是 `python3 -B tests/ci/full.py --out <仓外新目录>`，
不是默认 review，也不是远端 CI。cli-orch 执行者按卡快测交回；主控对非纯展示代码
独立跑一次全量，不因执行者只跑快测而免验，也不默认要求执行者与主控各跑一遍全量。
纯展示 LuCI 保留专项；发版前的本地全量证据可按下文严格条件复用。
以下在待验 worktree 根目录执行；先提交改动，确认干净树，再运行：

```sh
export CHANNEL_WORKTREE=/workspace/openwrt/aether-proxy-channel
export CI_TOOLS_DIR=/workspace/openwrt/ci-spike/tools
# 只核对，不自动 fetch、checkout 或改动外仓。
git rev-parse HEAD
git status --porcelain
git rev-parse --verify origin/main
git -C "$CHANNEL_WORKTREE" rev-parse HEAD
# mktemp 只创建父目录，交给 --out 的子目录仍不存在。
EVIDENCE=$(mktemp -d /workspace/openwrt/aether-full.XXXXXX) || exit "$?"
python3 -B tests/ci/full.py --out "$EVIDENCE/parallel"
```

每次运行使用新目录，检查命令退出码与 `summary.json`，不要用管道掩盖失败。
脚本可用绝对路径从任意目录调用；上例的相对路径要求在仓库根目录。
`--out` 必须是尚不存在的仓外目录。
默认四槽，`-j 1` 严格串行，支持 1–5 槽。bootstrap、
`review --lint-only origin/main` 是两个独占、失败即停的前置屏障；
之后按原树实测耗时长任务优先派发（update、reload、cli、daemon Bash 等）。
保留旧 gate 全部 27 项，额外执行独立 Xray、`test_review.py`（165）、
`test_isolation.py`（166）、`test_full.py` 和 `test_daemon_plan.py`。
任何失败停止派发并回收正在运行的其他项，不重试。

`daemon_plan.py` 是共享清单：21 个 Python 脚本按真实 RAW_LOG_BUSYBOX/PATH
条件展开为 21 或 23 个独立工作项，`daemon` 项仅执行原 Bash 剩余场景。
所有工作项直接使用外层相同槽池和 isolation.Process；没有占槽等待子调度器。
每项独立日志、计数、条件和耗时，比较入口检查完整展开集合。
原 `bash tests/daemon/run.sh` 仍先串行执行全部 Python 变体，再执行全部 Bash
断言和原等待；`--bash-only` 仅供 full gate 内部拆分使用。各脚本使用自己的
临时 fixture，子进程归属清理不按进程名杀 sibling；未缩短生产周期或断言等待。
完整串行、并行的墙钟与等价验收仍须由主控在同一提交上实际执行。

### 环境与预热（不计入稳态全量耗时）

- 仅 Linux：Linux 5.3+、Python 3.9+，可用的 `/proc`、subreaper、pidfd、flock。
  需 Bash、Git（含本地 `origin/main`）、C 编译器、cmake、make、pkg-config、
  GNU coreutils（特别是真实 GNU timeout）、GNU grep/PCRE2、常用 sed/awk/find/tar/gzip、
  curl、Node.js（须支持 LuCI 使用的 node:test/mock timers 和 --test-timeout）。
  host 的 json-c 可用系统开发库，否则 bootstrap 从固定源码构建。
  契约测试 `test_release_paths.py` 需要 PyYAML（`python3 -B -c 'import yaml'` 可核对）；
  隔离/调度器本身无新增第三方 Python 依赖。联网预热 Xray 另需 unzip、sha256sum。
  缺依赖交由调用者准备，不在任务卡或 full 内用 sudo/pip 临时安装。
- 调用者预先准备本树 `tests/host/prefix`、源码/版本戳缓存；有授权联网的环境可提前执行
  `bash tests/host/bootstrap.sh`。full 仍会执行 bootstrap 前置屏障并重建本地 shim，
  不是跳过构建。缺源码缓存时 Git 的 file-only 限制会使远端获取失败，须先补齐再重跑。
- channel 使用 `.github/workflows/test.yml` 中配对的完整 SHA，当前为
  `6ddc117fca4d77d4edf24fb334e7738dcbfcf827`；以后以待验提交的 workflow 为准。
  调用者应预先准备匹配的 channel 检出及 `publish-channel.yml`，不要直接用浮动 main。
  gate 只读核对 HEAD 和文件存在，不替用户切换外仓；channel 的干净状态也应单独记录。
- `/workspace/openwrt/ci-spike/tools/xray-<version>/xray` 须已可执行且架构兼容。
  版本来自待验树 `const.uc` 的最低版及 `tests/ci/xray.sh` 的最新测试版（去重）；
  full 自行设置版本列表，不能用 `XRAY_CHECK_VERSIONS` 缩减覆盖。
  经授权的预热可单独运行 `CI_TOOLS_DIR=/workspace/openwrt/ci-spike/tools bash tests/ci/xray.sh`
  下载并校验上游摘要；这属于工具准备，不是本轮全量证据，不要每轮重复预热。
  full 缺任一缓存即失败，不调用下载补救，也不以 SKIP 通过。
- BusyBox 在 PATH 上或 `RAW_LOG_BUSYBOX=1` 时启用对应变体；缺少所强制要求的工具应失败，
  不得为了变绿删版本、降断言或隐藏跳过。保留 RAW_LOG_BUSYBOX、PATH、
  T128_CI_NETNS 等环境条件；不要在日常无特权本地全量中强开 netns。

### review、快测与专项各司其职

- 原快测仍保留：`CI_TOOLS_DIR=/workspace/openwrt/ci-spike/tools bash tests/review.sh`
  默认相对 `main`，执行 unit、CLI 和有缓存时的 Xray，再做静态检查；
  可用末尾参数指定 base。没有 Xray 缓存时只 WARN，**不是标准全量通过**。
- `bash tests/review.sh --lint-only origin/main` 仍保留 bootstrap/静态检查，但不跑
  unit、CLI、Xray，并明确 WARN 由调用者负责。full 已用此模式，三组测试另列独立任务，
  因此选全量时不要再前后各跑一次默认 review，也不要额外重复跑所有独立套件。
- 纯展示 LuCI 卡可按任务卡约定保留 `bash tests/luci/run.sh`、静态审查及
  **实包浏览器专项**：核对实际安装包对应源码、页面交互、截图/控制台与实际浏览器环境。
  Node 测试不等于实包浏览器验证，full 也不替代该专项；专项通过不得写成全量通过。
- 调度器替身快测不递归启动全量：

  ```sh
  python3 -B tests/ci/test_full.py
  python3 -B tests/ci/test_daemon_plan.py
  ```

### 串并行比较与计时

通常只跑默认四槽一次；`-j 1` 用于串行基准，不要求每张卡重复双跑。
调度器改动或需要证明串并行等价/提速时，主控在**同一完整提交 SHA**、相同环境与缓存
条件下分别实跑，沿用上例的环境与 EVIDENCE：

```sh
python3 -B tests/ci/full.py -j 1 --out "$EVIDENCE/serial"
python3 -B tests/ci/full.py --compare \
  "$EVIDENCE/serial/summary.json" "$EVIDENCE/parallel/summary.json"
```

任一次失败就不能宣称等价；`--compare` 只比较已有证据，不执行测试。
总 `seconds` 是创建输出目录之后到写 summary 之前的 monotonic 墙钟，包含校验、
bootstrap、调度等待及清理；每项 `seconds` 是启动到完成/取消的外层耗时，
不是 CPU 时间，也不能把并行各项耗时相加当总墙钟。预热/下载另记，冷缓存与暖缓存
不得混比；主控记录实际串行/并行墙钟、槽数、环境和缓存状态，不复用估值当实测。

本地默认四槽全量的稳态计时，以**同机、同环境、热缓存、无其他全量任务并行**时，
连续五轮完整成功的总墙钟**最慢值**为准；每轮使用新输出目录并保留证据。
≤7 分钟为目标，>7 至 10 分钟为正常，>10 至 15 分钟为预警，>15 分钟才进入
超标评估。单次耗时不触发整改，不作为功能失败，不调整超时、不降低覆盖，
也不自动升级 L2；测试本身的失败仍按原失败规则处理。

GitHub Actions `host-tests` 暂只观察，单列实际耗时、完整 SHA、缓存状态、重试次数、
排队时间及 runner 环境；区分排队与执行耗时，不套用上述本地阈值。
本地默认四槽并行与远端串行分别记录，不直接混比或据此触发整改。

### 证据与失败处理

保留整个仓外输出目录（`summary.json` 和所有逐项 `.log`），关联待验完整 HEAD SHA、
channel 完整 SHA、命令、退出码、环境/工具版本、起终态干净树与 HEAD 未变的检查。
full 自动检查本树起终态；channel 的状态、浏览器与远端证据需报告另外记录。
汇报逐项实际计数和 WARN/SKIP 原因，不把“命令退出 0”泛称成所有环境均已覆盖。
内部条件性跳过与未派发不同：前者须解释覆盖边界，后者（not reached、cancelled）
不能算通过；offline gate 对测试用例 skipped 本来就按失败处理。

失败立即停派发，清理已启动的归属进程与私有 TMPDIR，保留仓外日志；INT/TERM 与
超时语义见下文。缺工具、锁冲突、脏树或 SHA 不匹配也应如实交回失败，修正前置条件
后另用新输出目录重跑，不自动重试、不删除失败证据、不 reset 用户文件或按进程名杀进程。
同 canonical 树全生命周期只持一次锁，不能并发启动第二个 full；也不要在运行期间
另跑会写本树的测试、提交或切换 HEAD。异树可并行，但共享外部工具缓存应预先准备好。

### 与远端 CI 的边界

本地 full 覆盖 host/契约/真实 Xray 等已列任务，不包含远端 runner 的特权与构建环境。
`test.yml` 的 `validate-nft`、`validate-chinadns`（含 nft 表/集合准备）、
`T128_CI_NETNS=1` 的 namespace 实测，以及其他 workflow 的 SDK 构建、ipk/apk 安装
smoke、资产/发布与通道门禁，应在获授权的远端流程分别验收。它们不因本地全量成功而
自动通过；远端绿灯也不替代本地交回与主控独立复验。本入口不授权推送、发布或设备操作。

### 发版本地全量证据复用

不因升版产生新 SHA 就一律重跑。复用须同时满足：完整成功的 summary/逐项日志仍在、
测试与发版工作树均干净、依赖/工具/环境条件不变，且测试完整 SHA 是发版完整 SHA 的祖先
（同 SHA 可直接复用）。由主控记录两个完整 SHA，保留祖先检查与差异审查证据：

```sh
# TEST_SHA / RELEASE_SHA 由调用者设为实际完整提交 SHA。
git merge-base --is-ancestor "$TEST_SHA" "$RELEASE_SHA"
git diff --no-renames "$TEST_SHA" "$RELEASE_SHA"
git diff --no-renames --check "$TEST_SHA" "$RELEASE_SHA"
```

必须逐块审查完整 diff，不能只看文件名；只允许：
- `aether-proxy/Makefile`、`luci-app-aether-proxy/Makefile` 中
  `PKG_VERSION` / `PKG_RELEASE` 的字面值变更，不能夹带其他 Makefile 逻辑；
- `docs/releases/`、`docs/08-updates.md`、`docs/status.md` 中的发布文字。

祖先检查或 `--check` 失败、证据不完整、工具条件变化，或任何差异超出白名单，均须在
实际发版 SHA 补跑全量。复用时明确写“测试 SHA 的全量证据经审查复用于发版 SHA”，
不能修改 summary 的 SHA，也不能冒称已在发版 SHA 实跑；此复用不是 `--compare` 跨 SHA 等价。
即使允许复用，实际发版 SHA 的版本、契约窗口、正式说明、生成摘要与 preflight 仍须检查通过，
远端完整测试和构建也必须通过；远端门禁/资产复用仍按发版清单与 workflow 独立判断，
不把本地日志当作可发布资产。

### UCI 与临时夹具隔离

libuci 默认 savedir 和 delta 搜索路径是 `/tmp/.uci`，默认覆盖配置路径是
`/var/run/uci`，都不会随 confdir 或 TMPDIR 改变。指定 `cursor(confdir, savedir)`
也只是追加 delta 搜索路径，不会移除默认 `/tmp/.uci`。配置读取者和写入者因此
必须一起隔离；不能仅串行化 node 或只给显式 `save()` 换目录。

测试 host 的 `uci-isolate.c` 拦截原生 context 创建，移除初始共享 delta 路径，
将默认 savedir/read-path 设置为任务 TMPDIR 下 `uci-delta`，禁用默认 conf2dir。
显式传入的 savedir/conf2dir 仍由原生模块按原语义处理。host wrapper 首次使用
时在 flock 内针对固定 host ABI 编译并原子发布缓存；bootstrap 已调用 wrapper。
full 在 bootstrap 后通过 isolation supervisor 为**所有任务**启用同一隔离，
涵盖 node 等故障注入套件直接启动 `prefix/bin/ucode` 的路径。host wrapper
在有 TMPDIR 时也启用隔离，仍 exec 原生进程，不改变 PID/信号语义；没有
TMPDIR 的旧独立调用保持原行为，若需隔离请使用 isolation.py run 入口。
不修改或删除宿主 `/tmp/.uci`、`/var/run/uci`，不清扫用户文件。

Python TemporaryDirectory 和 Bash mktemp 创建的测试夹具不再指定仓内目录，
遵循任务 TMPDIR。失败/中断时即使测试自己的 finally/trap 没有运行，supervisor
仍先回收归属后代，再移除自己的整棵 TMPDIR。快测检查创建点，并用真实原生
UCI writer/reader 确定性重叠验证无跨任务 delta，检查显式 savedir 保留、默认
路径结构和中断遗留 engine/sub 夹具回收。

另有一次性真实重叠回归（不是 full 中的新重复任务，不重试）：

```sh
python3 -B tests/ci/check_daemon_interference.py
```

同时执行原 pending-requests、node、sub、engine-upstream-compat 和 unit，原断言
与等待不变；输出逐项退出码、耗时和实际计数，失败时回收仍在运行的任务。

全生命周期仅持一次 canonical-tree 锁；同树第二次调用拒绝。
要求起始及终态 `git status --porcelain` 干净，HEAD 不变；不替用户 reset、
删除或还原非测试产物。INT/TERM 分别退出 130/143，先清理归属进程和 TMPDIR，
再释放锁并写 summary。每项超时 3600 秒，退出 124。
忽略的 host 构建缓存可以保留；普通/未跟踪文件变更会使 gate 失败。

CHANNEL_WORKTREE 必须与 `.github/workflows/test.yml` 中固定完整 SHA 一致。
Xray 默认版本从 `const.uc` 和 `xray.sh` 读取，不接受调用者缩减版本列表；
每版缓存 `xray-<version>/xray` 必须已可执行，否则该项失败而非跳过。
只调用一次 `xray.sh`，验证实际版本输出、每版 checked/failed 和逐 fixture
`ok` 数一致且非零。git 仅允许 file protocol，避免 bootstrap 缺缓存时联网。
调用前应准备完整 host 缓存和 Xray 缓存；不运行下载/安装步骤。

每项独立 `.log`（未派发项为空），`summary.json` 记录完整 HEAD/channel SHA、
总墙钟、各项 argv/耗时/退出码/状态、未执行原因，以及从日志实际解析的
PASS/FAIL/WARN/SKIP/ok 行数、unittest 各子运行数、报告计数及原摘要。
这些口径可能重叠，**不相加伪造一个总用例数**。daemon 明确记录
RAW_LOG_BUSYBOX、busybox 可用性、host/BusyBox 变体及未启用原因；
另记录 T128_CI_NETNS 与 Xray 版本条件。
比较入口要求同 SHA、相同条件、完整成功且干净的串行/并行结果，逐项比较
命令、退出码、计数和跳过原因，不比较耗时/日志路径。非等价退出 1；
不能拿失败或不完整结果证明等价。串并行结果须在同一提交分别实际运行。

## 隔离快测

快测（已 bootstrap 的 host 环境）：

```sh
python3 -B tests/ci/test_isolation.py
# 主控可重复执行；每次失败独立退出，不用管道掩盖退出码。
for i in {1..10}; do python3 -B tests/ci/test_isolation.py || exit "$?"; done
```

快测真实执行 `sys_run_private` 七个单元用例，并制造同前缀 `/tmp`
并发噪声；覆盖真实 HTTP 端口竞争、重定向、启动失败、实际 update 入口的
INT/TERM、双 fork + setsid + 忽略信号的 daemon、超时、正常退出、异常退出、
旁路进程存活、临时目录清理及 canonical-tree 锁竞争/信号释放/崩溃释放。
不执行完整 update 回归，也不启动全量 gate。

## 隔离接口复用

将 `tests/ci` 加到 Python 导入路径，复用 `isolation.py`：

```python
from contextlib import ExitStack
from isolation import Process, signal_cleanup, tree_lock

with signal_cleanup(), tree_lock(root), ExitStack() as owned:
    # 此处示意单个命令；full.py 持有整个调度生命周期的上下文。
    # 日志使用文件，禁止不消费的 PIPE（会阻塞子进程）。
    with open(log_path, 'wb') as log:
        task = owned.enter_context(Process(argv, timeout=120, cwd=root,
                                           stdout=log, stderr=log))
        rc = task.wait()
```

- `tree_lock(root)`：按 canonical absolute path 做非阻塞 `flock`；同树（含
  symlink 别名）拒绝，异树可共存。锁位于固定 `/tmp/aether-test-locks-UID/`，
  与调用者 TMPDIR 无关。文件保留，不 unlink，避免不同 inode 的双持锁。
  锁由主控持有，子进程不继承；应覆盖整个调度生命周期，且仅在最外层取一次。
- `Process(argv, timeout=秒, **Popen参数)`：独立 session 的 supervisor，再为
  命令创建独立 session；正常完成也清理剩余后代。返回命令退出码；超时 124，
  supervisor 收到 INT/TERM 为 130/143，命令被信号杀死为 128+signal。
  `task.process` 是 supervisor 的 Popen，可检查 poll；`wait()` 返回退出码；
  `close()` 请求终止并等待所有归属后代清理，且支持 context manager。
- supervisor 是专用 Linux subreaper，通过自己的 `/proc/.../children` 归属链
  追踪和收养 daemon，不按进程名、全局 PID 快照、端口或路径杀进程。
  清理先 STOP 整棵树，再用 pidfd KILL 并 wait/reap；处理过程中新增的后代再次收敛。
  子进程不能仅靠 double fork、setsid 或忽略 INT/TERM 留在后台。
- 每条命令获得仓外私有 TMPDIR：优先沿用调用者 TMPDIR；若位于当前仓内则用
  `/tmp`。最后移除整棵私有目录。子命令须将其测试临时文件放入 TMPDIR；任意
  写到固定目录的文件无法由通用接口安全猜测并删除。`sys_run_private` 已遵循。
- `signal_cleanup()` 仅在主线程最外层安装 INT/TERM handler，转为 SystemExit
  以触发 context 清理，退出时恢复原 handler。ExitStack 应持有全部运行中任务。
- 简单 shell 可用 `python3 -B tests/ci/isolation.py run SECONDS COMMAND ARG...`。
  `tests/update/run.sh` 默认通过此入口自监督，不额外取树锁，支持被下卡再次监督。
  `--isolated` 是内部重入参数，不是公开绕过隔离的调用方式。

## update fixture

`tests/update/servers.sh` 的 `start_http httpN DIRECTORY [REDIRECT_PORT]` 需要
`ROOT`、私有 `T`、`PIDS` 数组。成功设置 `PORTN`；服务自身 bind 0 并持有到退出，
listen 后原子发布端口文件；同时检查进程存活和有界 HTTP 就绪（包括重定向服务）。
失败返回非零，调用者必须终止测试。`httpN` 日志格式保持不变。
update 不凭保存的数字 PID 做 EXIT 清理（服务提前退出后 PID 可能复用）；
外层 supervisor 先固定并清理全部归属后代，再移除目录。
`KEEP_TMP` 不再保留 scratch，以保证信号/超时下也无临时目录残留。
仓外 TMPDIR 下的相对 PATH 回归仍通过 relpath 测试真实的相对路径，不降为绝对路径。

## 边界

仅支持 Linux，需 `/proc`、subreaper、pidfd（Linux 5.3+、Python 3.9+）及 host
bootstrap 依赖。无新第三方 Python 依赖。接口不处理 supervisor 自身 SIGKILL、
主机断电、内核不可中断 D-state、需要特权的 namespace/cgroup 逃逸；此类情况不能
承诺有界回收。INT/TERM/超时会强制停止后代，不保证后代自己的退出钩子被执行。
持锁主控被 SIGKILL 会自动释放锁，但无法同时保证仍存活的任务已完成回收。
