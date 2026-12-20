# 隔离前置接口（尚无全量入口 / 并行调度）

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

## 下卡复用

将 `tests/ci` 加到 Python 导入路径，复用 `isolation.py`：

```python
from contextlib import ExitStack
from isolation import Process, signal_cleanup, tree_lock

with signal_cleanup(), tree_lock(root), ExitStack() as owned:
    # 此处仅示意单个命令；任务列表、依赖、并发额度由下卡实现。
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
