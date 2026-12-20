# 本地全量 gate 与隔离接口

## 全量入口

```sh
# 两个依赖目录由调用者准备；不访问远端或设备。
export CHANNEL_WORKTREE=/absolute/path/to/aether-proxy-channel
export CI_TOOLS_DIR=/absolute/path/to/cached-tools
python3 -B tests/ci/full.py --out /tmp/aether-full-parallel
python3 -B tests/ci/full.py -j 1 --out /tmp/aether-full-serial
python3 -B tests/ci/full.py --compare \
  /tmp/aether-full-serial/summary.json /tmp/aether-full-parallel/summary.json
# 本卡替身快测，不递归启动全量 gate：
python3 -B tests/ci/test_full.py
python3 -B tests/ci/test_daemon_plan.py
```

`--out` 必须是尚不存在的仓外目录；可从任意工作目录调用脚本。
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
